@preconcurrency import Diffusion
import Foundation
@preconcurrency import NNC

/// Where Kandinsky's transformers read their weights: the published checkpoint
/// (`ReCaVSRCheckpoint`) or, later, an 8-bit copy. Shaped like `ReCaVSRWeightSource`.
nonisolated protocol KandinskyWeightSource {
  /// The tensor, float32 on the CPU, in its checkpoint shape.
  func tensor(_ name: String) throws -> Tensor<Float>
  /// Reads `slots` (parameters of `model`, compiled and not yet run, each named as the
  /// checkpoint's tensor) into place.
  func load(_ model: Model, slots: [KandinskyDiT.Slot]) throws
}

nonisolated extension ReCaVSRCheckpoint: KandinskyWeightSource {
  func load(_: Model, slots: [KandinskyDiT.Slot]) throws {
    for slot in slots {
      let tensor = try tensor(slot.name)
      if slot.isFloat {
        slot.parameter.copy(from: tensor)
      } else {
        slot.parameter.copy(from: Tensor<FloatType>(from: tensor))
      }
    }
  }
}

/// Kandinsky ImageSR's baked DiT (baked_transformer.py `KandinskyImageSRBakedTransformer3DModel`):
/// a 1024-pixel tile's latent `[128, 128, 16]` patchified to 4096 tokens, the patch embedding,
/// 50 blocks (`KandinskyDiT.block`) and the head, to the velocity. The bundle has no text: each
/// block's modulation and the zero-text cross-attention's output were baked per timestep into
/// tables (`visual_modulation_table`, `xattn_bias_table`, `time_embed_table`), so a run picks a
/// row by the timestep's index (`KandinskyImageSRConfig.timestepIndex`).
///
/// One model, compiled once for the fixed 4096 tokens with every block in it, its weights read
/// before it first runs (s4nnc binds parameters at the first run; they're never moved in or out
/// after). The patch embedding and the head run in float32; the blocks as `KandinskyDiT.block`.
final nonisolated class KandinskyImageSRTransformer {
  enum Failure: LocalizedError {
    case unsupported, nonFinite

    var errorDescription: String? {
      switch self {
      case .unsupported: "This Kandinsky ImageSR download isn't the version Atelier supports."
      case .nonFinite: "Kandinsky ImageSR's network overflowed on this image."
      }
    }
  }

  static let D = KandinskyImageSRConfig.hidden
  static let layers = KandinskyImageSRConfig.layers
  static let tokens = KandinskyImageSRConfig.tokens
  /// Patchified channels: 2 × 2 × 16.
  static let patchChannels = KandinskyImageSRConfig.patch * KandinskyImageSRConfig.patch
    * KandinskyImageSRConfig.latentChannels
  /// A block's conditioning row: 6 modulation vectors, then the baked cross-attention bias.
  static let condWidth = 7 * D

  private let graph: DynamicGraph
  private let model: Model
  /// Whether `model` outputs every block's stream and block 0's insides too (the check).
  let inspects: Bool
  private let rot: DynamicGraph.Tensor<Float>
  /// The baked tables, per block, read once: modulation `[26, 6·2560]`, bias `[26, 2560]`.
  private var modulationTables: [Tensor<Float>] = []
  private var biasTables: [Tensor<Float>] = []
  private let timeTable: Tensor<Float>
  private let headWeight: Tensor<Float>
  private let headBias: Tensor<Float>
  /// The conditioning for a timestep index, made the first time it's used.
  private var conditioning: [Int: (cond: DynamicGraph.Tensor<Float>, head: DynamicGraph.Tensor<Float>)] = [:]

  /// Builds the DiT and reads its weights from `source`. With `inspect`, the model also outputs
  /// what `velocity`'s `inspect` hands out (more memory; for the check).
  init(graph: DynamicGraph, source: KandinskyWeightSource, inspect: Bool = false) throws {
    self.graph = graph
    inspects = inspect
    let D = Self.D
    let N = Self.tokens
    let timesteps = KandinskyImageSRConfig.timesteps.count

    var slots: [KandinskyDiT.Slot] = []
    let patches = Input()
    let rotInput = Input()
    let cond = Input()
    let head = Input()
    let embed = Dense(count: D, name: "visual_embeddings.in_layer")
    slots.append((embed.weight, "visual_embeddings.in_layer.weight", true))
    slots.append((embed.bias, "visual_embeddings.in_layer.bias", true))
    let embedded = embed(patches)
    var x = embedded
    var outputs: [Model.IO] = []
    var taps: [Model.IO] = []
    for layer in 0..<Self.layers {
      let block = KandinskyDiT.block(
        dim: D, heads: KandinskyImageSRConfig.heads, headDimension: KandinskyImageSRConfig.headDimension,
        feedForward: KandinskyImageSRConfig.feedForward, crossBias: true, tokens: N,
        prefix: "visual_transformer_blocks.\(layer).", taps: inspect && layer == 0, slots: &slots)
      let out = block(x, rotInput, cond.reshaped([1, Self.condWidth], offset: [layer, 0], strides: [Self.condWidth, 1]))
      if inspect, layer == 0 {
        x = out[0]
        taps = (1...KandinskyDiT.tapNames.count).map { out[$0] }
      } else {
        x = out
      }
      if inspect { outputs.append(x) }
    }
    // The head (`Kandinsky5OutLayer`): LayerNorm, the time modulation (shift, then scale, folded
    // on the CPU), the projection to the patch's 64 channels.
    let norm = LayerNorm(epsilon: 1e-5, axis: [1], elementwiseAffine: false)
    let shift = head.reshaped([1, D], offset: [0, 0], strides: [D, 1])
    let scale = head.reshaped([1, D], offset: [1, 0], strides: [D, 1])
    let project = Dense(count: Self.patchChannels, name: "out_layer.out_layer")
    slots.append((project.weight, "out_layer.out_layer.weight", true))
    slots.append((project.bias, "out_layer.out_layer.bias", true))
    let velocity = project(norm(x) .* (1 + scale) + shift)
    model = Model([patches, rotInput, cond, head], [velocity] + (inspect ? [embedded] + outputs + taps : []))

    func zeros(_ shape: TensorShape) -> DynamicGraph.Tensor<Float> {
      let tensor = graph.variable(.GPU(0), format: .NHWC, shape: shape, of: Float.self)
      tensor.full(0)
      return tensor
    }
    let grid = KandinskyImageSRConfig.latentSize / KandinskyImageSRConfig.patch
    rot = graph.variable(
      KandinskyDiT.ropeTable(
        axes: KandinskyImageSRConfig.ropeAxes, positions: (0..<N).map { (0, $0 / grid, $0 % grid) },
        base: Float(KandinskyImageSRConfig.ropeBase)
      ).toGPU(0))
    model.compile(inputs: zeros([N, Self.patchChannels]), rot, zeros([Self.layers, Self.condWidth]), zeros([2, D]))
    try source.load(model, slots: slots)

    // The tables, checked against the shapes this bundle has.
    func table(_ name: String, _ shape: [Int]) throws -> Tensor<Float> {
      let tensor = try source.tensor(name)
      guard Array(tensor.shape) == shape else { throw Failure.unsupported }
      return tensor
    }
    for layer in 0..<Self.layers {
      let prefix = "visual_transformer_blocks.\(layer)."
      modulationTables.append(try table("\(prefix)visual_modulation_table", [timesteps, 6 * D]))
      biasTables.append(try table("\(prefix)xattn_bias_table", [timesteps, D]))
    }
    let time = KandinskyImageSRConfig.timeDimension
    timeTable = try table("time_embed_table", [timesteps, time])
    headWeight = try table("out_layer.modulation.out_layer.weight", [2 * D, time])
    headBias = try table("out_layer.modulation.out_layer.bias", [2 * D])
  }

  /// The conditioning for baked row `index`: each block's `[shift, scale, gate] × 2 | bias` row
  /// `[50, 7·2560]` (baked_transformer.py's `visual_modulation_table` and `xattn_bias_table`
  /// lookups), and the head's shift and scale `[2, 2560]`, `Linear(SiLU(time_embed_table[index]))`
  /// in float32 on the CPU (`Kandinsky5Modulation`; the first half is the shift).
  func conditioning(_ index: Int) -> (cond: DynamicGraph.Tensor<Float>, head: DynamicGraph.Tensor<Float>) {
    if let made = conditioning[index] { return made }
    let D = Self.D
    var cond = Tensor<Float>(.CPU, .WC(Self.layers, Self.condWidth))
    cond.withUnsafeMutableBytes { raw in
      let out = raw.bindMemory(to: Float.self)
      for layer in 0..<Self.layers {
        modulationTables[layer].withUnsafeBytes { raw in
          let table = raw.bindMemory(to: Float.self)
          for i in 0..<(6 * D) { out[layer * Self.condWidth + i] = table[index * 6 * D + i] }
        }
        biasTables[layer].withUnsafeBytes { raw in
          let table = raw.bindMemory(to: Float.self)
          for i in 0..<D { out[layer * Self.condWidth + 6 * D + i] = table[index * D + i] }
        }
      }
    }
    let time = KandinskyImageSRConfig.timeDimension
    var head = Tensor<Float>(.CPU, .WC(2, D))
    timeTable.withUnsafeBytes { raw in
      let embedding = raw.bindMemory(to: Float.self)
      let activated = (0..<time).map { i -> Float in
        let value = embedding[index * time + i]
        return value / (1 + Foundation.exp(-value))
      }
      headWeight.withUnsafeBytes { raw in
        let weight = raw.bindMemory(to: Float.self)
        headBias.withUnsafeBytes { raw in
          let bias = raw.bindMemory(to: Float.self)
          head.withUnsafeMutableBytes { raw in
            let out = raw.bindMemory(to: Float.self)
            for o in 0..<(2 * D) {
              var sum = bias[o]
              for i in 0..<time { sum += weight[o * time + i] * activated[i] }
              out[o] = sum
            }
          }
        }
      }
    }
    let made = (graph.variable(cond.toGPU(0)), graph.variable(head.toGPU(0)))
    conditioning[index] = made
    return made
  }

  /// The velocity for a tile's latent `lq` `[1, 128, 128, 16]` float32 at baked row
  /// `timestepIndex`, `[1, 128, 128, 16]` float32. Patchify puts patch pixel (ph, pw)'s channel c
  /// at column `(ph·2+pw)·16+c` (`Kandinsky5VisualEmbeddings`); the head's column `c·4+ph·2+pw`
  /// goes back (`Kandinsky5OutLayer`'s channel-major order). `inspect`, on a model built with
  /// `inspect`, sees the patch embedding, every block's stream (`block_N`) and block 0's insides
  /// (`block_0_` + `KandinskyDiT.tapNames`), by the reference harness's names.
  func velocity(
    _ lq: DynamicGraph.Tensor<Float>, timestepIndex: Int,
    inspect: ((String, DynamicGraph.Tensor<Float>) -> Void)? = nil
  ) throws -> DynamicGraph.Tensor<Float> {
    let side = KandinskyImageSRConfig.latentSize
    let grid = side / KandinskyImageSRConfig.patch
    let C = KandinskyImageSRConfig.latentChannels
    let patches = lq.reshaped(format: .NHWC, shape: [grid, 2, grid, 2, C]).permuted(0, 2, 1, 3, 4).copied()
      .reshaped(.WC(Self.tokens, Self.patchChannels))
    let (cond, head) = conditioning(timestepIndex)
    let outputs = model(inputs: patches, rot, cond, head).map { $0.as(of: Float.self) }
    if inspects, let inspect {
      inspect("patch_embed", outputs[1])
      for layer in 0..<Self.layers { inspect("block_\(layer)", outputs[2 + layer]) }
      for (i, name) in KandinskyDiT.tapNames.enumerated() { inspect("block_0_\(name)", outputs[2 + Self.layers + i]) }
    }
    return outputs[0].reshaped(format: .NHWC, shape: [grid, grid, C, 2, 2]).permuted(0, 3, 1, 4, 2).copied()
      .reshaped(.NHWC(1, side, side, C))
  }

  /// Throws when `tensor` has an infinity or a NaN: the half-precision matrices overflowed.
  static func checkFinite(_ tensor: DynamicGraph.Tensor<Float>) throws {
    let values = tensor.rawValue.toCPU()
    let finite = values.withUnsafeBytes { raw in raw.bindMemory(to: Float.self).allSatisfy(\.isFinite) }
    if !finite { throw Failure.nonFinite }
  }
}
