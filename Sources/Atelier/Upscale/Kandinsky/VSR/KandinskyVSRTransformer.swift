import Accelerate
@preconcurrency import Diffusion
import Foundation
@preconcurrency import NNC

/// Kandinsky VSR's SR DiT (kandinsky-video-sr `DXDiTWrapper(DiffusionTransformer3D)`; Diffusers
/// `Kandinsky6SRTransformer3DModel`), 1.41B parameters, with π-Flow's two calls on the GPU.
///
/// A tile of one window is `T'·h·w` tokens in raster order (t, y, x), one per latent pixel (patch
/// 1×1×1): the 129 inputs `[x | anchor | mask]` (the anchor and mask are zero: the bundle runs
/// anchor-free) go through the embedding, 32 blocks (`KandinskyDiT.block`, 28 heads of 64, no
/// cross-attention bias, dense attention) and the head to 640 outputs, π-Flow's 10 velocity grids
/// of 64 (channel `grid·64 + c`). There's no text: the time MLP's output plus `pooled_bias`
/// modulates every block. Only two timesteps ever occur (1000 and 714.28564453125), so each block's
/// modulation and the head's for both calls are computed once at load, on the CPU in float32.
///
/// RoPE: per head t | h | w = 8 | 12 | 12 frequency pairs, each axis dividing by its own pair count,
/// rows' and columns' angles halved (`scale_factor` (1, 2, 2)); positions within the tile and
/// window.
///
/// One model per token shape, compiled once with every block in it, its weights read before it
/// first runs (s4nnc binds parameters at the first run; they're never moved in or out after).
/// Every tile of a job has the same shape. The embedding and the head run in float32; the blocks as
/// `KandinskyDiT.block` (fp16 matrices, float32 stream, norms, modulation and RoPE).
final nonisolated class KandinskyVSRTransformer {
  enum Failure: LocalizedError {
    case unsupported, nonFinite

    var errorDescription: String? {
      switch self {
      case .unsupported: "This Kandinsky VSR download isn't the version Atelier supports."
      case .nonFinite: "Kandinsky VSR's network overflowed on this clip."
      }
    }
  }

  /// Whether MFA attention's Neural Accelerator path is turned off by default
  /// (`ReCaVSRConfig.withAttentionWorkaround`). Off: the fast path, with the upscaler redoing a
  /// tile with the workaround on when its output looks broken (`looksBroken`).
  static let attentionWorkaroundByDefault = false

  static let D = KandinskyVSRConfig.hidden
  static let layers = KandinskyVSRConfig.layers
  /// A block's conditioning row: 6 modulation vectors (no cross-attention bias).
  static let condWidth = 6 * D

  /// The block names: `Kandinsky6SR`'s feed-forward is `net.0.proj` / `net.2`.
  static let names = KandinskyDiT.Names(
    query: "self_attention.to_query", key: "self_attention.to_key", value: "self_attention.to_value",
    out: "self_attention.out_layer", queryNorm: "self_attention.query_norm", keyNorm: "self_attention.key_norm",
    feedForwardIn: "feed_forward.net.0.proj", feedForwardOut: "feed_forward.net.2")

  /// What a tile is: latent frames, rows and columns.
  let frames: Int
  let height: Int
  let width: Int
  var tokens: Int { frames * height * width }

  private let graph: DynamicGraph
  private let model: Model
  /// Whether `model` outputs every block's stream and block 0's insides too (the check).
  let inspects: Bool
  private let rot: DynamicGraph.Tensor<Float>
  /// Per call: the blocks' conditioning `[32, 6·1792]`, the head's shift and scale `[2, 1792]`, and
  /// the closed form's matrix `[640, 64]` (`KandinskyPiFlow.coefficients`), on the GPU.
  private var conditioning: [(cond: DynamicGraph.Tensor<Float>, head: DynamicGraph.Tensor<Float>)] = []
  private var policies: [(x: Float, v: DynamicGraph.Tensor<Float>)] = []
  /// The time embedding and the CPU conditioning per call, for the check.
  private(set) var timeEmbeddings: [[Float]] = []
  private(set) var blockModulations: [[Float]] = []
  private(set) var headModulations: [[Float]] = []

  /// Builds the DiT for tiles of `frames` × `height` × `width` latents and reads its weights from
  /// `source`. With `inspect`, the model also outputs what `velocity`'s `inspect` hands out (more
  /// memory; for the check).
  init(
    graph: DynamicGraph, source: KandinskyWeightSource, frames: Int, height: Int, width: Int, inspect: Bool = false
  ) throws {
    let limit = KandinskyVSRConfig.ropePositions
    guard frames > 0, height > 0, width > 0, frames <= limit, height <= limit, width <= limit else {
      throw Failure.unsupported
    }
    self.graph = graph
    self.frames = frames
    self.height = height
    self.width = width
    inspects = inspect
    let D = Self.D
    let N = frames * height * width

    var slots: [KandinskyDiT.Slot] = []
    let tokensInput = Input()
    let rotInput = Input()
    let cond = Input()
    let head = Input()
    let embed = Dense(count: D, name: "visual_embeddings.in_layer")
    slots.append((embed.weight, "visual_embeddings.in_layer.weight", true))
    slots.append((embed.bias, "visual_embeddings.in_layer.bias", true))
    let embedded = embed(tokensInput)
    var x = embedded
    var outputs: [Model.IO] = []
    var taps: [Model.IO] = []
    for layer in 0..<Self.layers {
      let block = KandinskyDiT.block(
        dim: D, heads: KandinskyVSRConfig.heads, headDimension: KandinskyVSRConfig.headDimension,
        feedForward: KandinskyVSRConfig.feedForward, crossBias: false, tokens: N,
        prefix: "visual_transformer_blocks.\(layer).", names: Self.names, taps: inspect && layer == 0, slots: &slots)
      let out = block(x, rotInput, cond.reshaped([1, Self.condWidth], offset: [layer, 0], strides: [Self.condWidth, 1]))
      if inspect, layer == 0 {
        x = out[0]
        taps = (1...KandinskyDiT.tapNames(crossBias: false).count).map { out[$0] }
      } else {
        x = out
      }
      if inspect { outputs.append(x) }
    }
    // The head (`OutLayer`): LayerNorm, the time modulation (shift, then scale), the projection to
    // the 10 grids.
    let norm = LayerNorm(epsilon: 1e-5, axis: [1], elementwiseAffine: false)
    let shift = head.reshaped([1, D], offset: [0, 0], strides: [D, 1])
    let scale = head.reshaped([1, D], offset: [1, 0], strides: [D, 1])
    let project = Dense(count: KandinskyVSRConfig.outputChannels, name: "out_layer.out_layer")
    slots.append((project.weight, "out_layer.out_layer.weight", true))
    slots.append((project.bias, "out_layer.out_layer.bias", true))
    let velocity = project(norm(x) .* (1 + scale) + shift)
    model = Model([tokensInput, rotInput, cond, head], [velocity] + (inspect ? [embedded] + outputs + taps : []))

    func zeros(_ shape: TensorShape) -> DynamicGraph.Tensor<Float> {
      let tensor = graph.variable(.GPU(0), format: .NHWC, shape: shape, of: Float.self)
      tensor.full(0)
      return tensor
    }
    rot = graph.variable(Self.ropeTable(frames: frames, height: height, width: width).toGPU(0))
    model.compile(inputs: zeros([N, KandinskyVSRConfig.inputChannels]), rot, zeros([Self.layers, Self.condWidth]), zeros([2, D]))
    try source.load(model, slots: slots)

    // The time MLP and the modulation, for both calls, on the CPU in float32.
    func table(_ name: String, _ shape: [Int]) throws -> [Float] {
      let tensor = try source.tensor(name)
      guard Array(tensor.shape) == shape else { throw Failure.unsupported }
      return tensor.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }
    let time = KandinskyVSRConfig.timeDimension
    let linear1 = try table("time_embeddings.timestep_embedder.linear_1.weight", [time, D])
    let bias1 = try table("time_embeddings.timestep_embedder.linear_1.bias", [time])
    let linear2 = try table("time_embeddings.timestep_embedder.linear_2.weight", [time, time])
    let bias2 = try table("time_embeddings.timestep_embedder.linear_2.bias", [time])
    let pooled = try table("pooled_bias", [time])
    let embeddings = KandinskyPiFlow.calls.map { call in
      Self.timeEmbedding(
        call.timestep, linear1: linear1, bias1: bias1, linear2: linear2, bias2: bias2, pooledBias: pooled)
    }
    timeEmbeddings = embeddings
    let activated = embeddings.map { $0.map { $0 / (1 + Foundation.exp(-$0)) } }
    blockModulations = activated.map { _ in [Float](repeating: 0, count: Self.layers * Self.condWidth) }
    for layer in 0..<Self.layers {
      let prefix = "visual_transformer_blocks.\(layer).visual_modulation.out_layer."
      let weight = try table("\(prefix)weight", [Self.condWidth, time])
      let bias = try table("\(prefix)bias", [Self.condWidth])
      for call in activated.indices {
        let row = Self.linear(activated[call], weight: weight, bias: bias)
        blockModulations[call].replaceSubrange((layer * Self.condWidth)..<((layer + 1) * Self.condWidth), with: row)
      }
    }
    let headWeight = try table("out_layer.modulation.out_layer.weight", [2 * D, time])
    let headBias = try table("out_layer.modulation.out_layer.bias", [2 * D])
    headModulations = activated.map { Self.linear($0, weight: headWeight, bias: headBias) }
    for call in activated.indices {
      conditioning.append(
        (
          graph.variable(Self.tensor(blockModulations[call], [Self.layers, Self.condWidth]).toGPU(0)),
          graph.variable(Self.tensor(headModulations[call], [2, D]).toGPU(0))
        ))
      // x_end = c_x·x + v·C, C[k·64 + c, c] = c_k.
      let c = KandinskyPiFlow.coefficients(KandinskyPiFlow.calls[call])
      let C = KandinskyVSRConfig.latentChannels
      var matrix = [Float](repeating: 0, count: KandinskyVSRConfig.outputChannels * C)
      for k in 0..<KandinskyVSRConfig.grids {
        for channel in 0..<C { matrix[(k * C + channel) * C + channel] = Float(c.v[k]) }
      }
      policies.append((Float(c.x), graph.variable(Self.tensor(matrix, [KandinskyVSRConfig.outputChannels, C]).toGPU(0))))
    }
  }

  /// The sinusoidal time embedding through the MLP (`TimeEmbeddings`, float32): frequencies
  /// `exp(−ln(10000)·i/896)`, `[cos(t·f) | sin(t·f)]`, `linear_2(SiLU(linear_1(·)))`, plus
  /// `pooled_bias` (which takes the place of pooled text: `use_text` false).
  static func timeEmbedding(
    _ t: Float, linear1: [Float], bias1: [Float], linear2: [Float], bias2: [Float], pooledBias: [Float]
  ) -> [Float] {
    let half = D / 2
    let frequencies = (0..<half).map { Foundation.exp(-Foundation.log(Float(10000)) * Float($0) / Float(half)) }
    let arguments = frequencies.map { t * $0 }
    let sinusoid = arguments.map { Foundation.cos($0) } + arguments.map { Foundation.sin($0) }
    let hidden = linear(sinusoid, weight: linear1, bias: bias1).map { $0 / (1 + Foundation.exp(-$0)) }
    return zip(linear(hidden, weight: linear2, bias: bias2), pooledBias).map { $0 + $1 }
  }

  /// `weight·input + bias` for a row-major `[out, in]` weight (BLAS, float32).
  static func linear(_ input: [Float], weight: [Float], bias: [Float]) -> [Float] {
    var out = bias
    let rows = bias.count
    let columns = input.count
    precondition(weight.count == rows * columns)
    cblas_sgemv(
      CblasRowMajor, CblasNoTrans, Int32(rows), Int32(columns), 1, weight, Int32(columns), input, 1, 1, &out, 1)
    return out
  }

  static func tensor(_ values: [Float], _ shape: [Int]) -> Tensor<Float> {
    var tensor = Tensor<Float>(.CPU, format: .NHWC, shape: TensorShape(shape))
    tensor.withUnsafeMutableBytes { raw in
      let out = raw.bindMemory(to: Float.self)
      for i in values.indices { out[i] = values[i] }
    }
    return tensor
  }

  /// The RoPE table for a tile: token (t, y, x) in raster order at positions (t, y, x).
  static func ropeTable(frames: Int, height: Int, width: Int) -> Tensor<Float> {
    var positions: [(t: Int, h: Int, w: Int)] = []
    positions.reserveCapacity(frames * height * width)
    for t in 0..<frames {
      for y in 0..<height {
        for x in 0..<width { positions.append((t, y, x)) }
      }
    }
    return KandinskyDiT.ropeTable(
      axes: KandinskyVSRConfig.ropeAxes, positions: positions, scale: KandinskyVSRConfig.ropeScale,
      base: Float(KandinskyVSRConfig.ropeBase))
  }

  /// The velocity grids `[tokens, 640]` float32 for call `call` (0 or 1) on the latent `x`
  /// `[tokens, 64]` float32 (the anchor and mask zero). `inspect`, on a model built with `inspect`,
  /// sees the embedding (`patch_embed`), every block's stream (`block_N`) and block 0's insides
  /// (`block0_` + `KandinskyDiT.tapNames(crossBias:)`), by the reference harness's names.
  func velocity(
    _ x: DynamicGraph.Tensor<Float>, call: Int, inspect: ((String, DynamicGraph.Tensor<Float>) -> Void)? = nil
  ) -> DynamicGraph.Tensor<Float> {
    let zeros = graph.variable(.GPU(0), format: .NHWC, shape: [tokens, KandinskyVSRConfig.inputChannels - KandinskyVSRConfig.latentChannels], of: Float.self)
    zeros.full(0)
    let input = Functional.concat(axis: 1, x, zeros)
    let (cond, head) = conditioning[call]
    let outputs = model(inputs: input, rot, cond, head).map { $0.as(of: Float.self) }
    if inspects, let inspect {
      inspect("patch_embed", outputs[1])
      for layer in 0..<Self.layers { inspect("block_\(layer)", outputs[2 + layer]) }
      for (i, name) in KandinskyDiT.tapNames(crossBias: false).enumerated() { inspect("block0_\(name)", outputs[2 + Self.layers + i]) }
    }
    return outputs[0]
  }

  /// One π-Flow call in closed form: `x_end = c_x·x + Σ_k c_k·v_k` for this call's velocity grids
  /// `v` `[tokens, 640]` and its input `x` `[tokens, 64]`.
  func policy(_ x: DynamicGraph.Tensor<Float>, velocity v: DynamicGraph.Tensor<Float>, call: Int) -> DynamicGraph.Tensor<Float> {
    let (cx, matrix) = policies[call]
    return cx * x + Functional.matmul(left: v, right: matrix)
  }

  /// Both calls from the start latent `[tokens, 64]` (the degraded upscaled latent), to x0.
  /// `inspect` sees each call's velocity (`call0_v`, `call1_v`) and output (`call0_x_after`, …).
  func sample(
    _ start: DynamicGraph.Tensor<Float>, inspect: ((String, DynamicGraph.Tensor<Float>) -> Void)? = nil
  ) -> DynamicGraph.Tensor<Float> {
    var x = start
    for call in KandinskyPiFlow.calls.indices {
      let v = velocity(x, call: call)
      inspect?("call\(call)_v", v)
      x = policy(x, velocity: v, call: call)
      inspect?("call\(call)_x_after", x)
    }
    return x
  }

  /// Whether `tensor` has an infinity or a NaN, or is all zeros: what MFA's Neural Accelerator path
  /// was seen to give (`ReCaVSRConfig.withAttentionWorkaround`), so the upscaler redoes the tile with
  /// the workaround on.
  static func looksBroken(_ tensor: DynamicGraph.Tensor<Float>) -> Bool {
    let values = tensor.rawValue.toCPU()
    return values.withUnsafeBytes { raw in
      let floats = raw.bindMemory(to: Float.self)
      var nonZero = false
      for value in floats {
        if !value.isFinite { return true }
        if value != 0 { nonZero = true }
      }
      return !nonZero
    }
  }
}
