@preconcurrency import Diffusion
import Foundation
@preconcurrency import NNC

/// Kandinsky VSR's latent upscaler (kandinsky-video-sr `latent_upscaler/model`
/// `multi_scale_model.py`, the bank's `multi_scale` models): a tile's source latent times the KVAE
/// scale in, the tile's latent at the DiT's base size out, ×2 or ×4, already in the DiT's space.
///
/// Plain 3D convolutions, each 3×3×3 repeating one frame at each end in time (non-causal, so it
/// runs on exactly a window's frames) and zero-padding space; residual blocks whose two RMS norms
/// are modulated by 1×1×1 convolutions of the input latent itself, nearest-resized to the block's
/// size (`ModulatedRMSNorm`: `norm(x)·conv_y(zq) + conv_b(zq)`); upsampling as nearest ×2 plus a
/// 1×3×3 residual then a 1×1×1 mix (`PXSv2UpsampleND`).
///
/// - ×4 (`_models.1`, `forward(entry="x4")`): `input_proj` → 5 `pre_blocks` (2048) → `upsample_1` →
///   3 `mid_blocks` (→1024) → `upsample_2` → 3 `post_blocks` (→512) → `output_proj` (→64).
///   `mid_output_head` is training-only.
/// - ×2 (`_models.0`, `entry="x2"`, `x2_tail_mode` `private_full`, `x2_finisher` `pxs_residual`):
///   `mid_input_proj` → 2 `x2_branch.adapter` blocks (2048) → `x2_branch.finisher` (the residual
///   1×3×3 and the mix without resizing) → 3 `x2_branch.mid_blocks` (→1024) → `x2_branch.upsample`
///   → 3 `x2_branch.blocks` (→512) → `x2_branch.output_proj`. `_models.0` also holds a copy of the
///   ×4 trunk, which the ×2 path never runs.
///
/// One model per tile shape (every tile of a job has the same), weights read before it first runs.
final nonisolated class KandinskyVSRLatentUpscaler {
  let scale: Int
  let frames: Int
  let height: Int
  let width: Int

  private let model: Model
  let inspects: Bool
  /// The taps' names, in the order the model outputs them after the result (the harness's).
  let tapNames: [String]

  /// Builds the upscaler for `scale` (2 or 4) on tiles of `frames` × `height` × `width` source
  /// latents, reading its weights from `source` (the bank's checkpoint).
  init(
    graph: DynamicGraph, source: KandinskyWeightSource, scale: Int, frames: Int, height: Int, width: Int,
    inspect: Bool = false
  ) throws {
    precondition(scale == 2 || scale == 4)
    self.scale = scale
    self.frames = frames
    self.height = height
    self.width = width
    inspects = inspect
    let slots = KandinskyVSRLayers.Slots(prefix: scale == 2 ? "_models.0." : "_models.1.")
    let T = frames
    let C = KandinskyVSRConfig.latentChannels
    let z = Input()
    // The conditioning at each size the blocks run at.
    var conditions: [Int: Model.IO] = [1: z]
    func zq(_ factor: Int) -> Model.IO {
      if let made = conditions[factor] { return made }
      let made = Upsample(.nearest, widthScale: Float(factor), heightScale: Float(factor))(z)
      conditions[factor] = made
      return made
    }
    func modulatedNorm(_ x: Model.IO, channels: Int, factor: Int, name: String) -> Model.IO {
      let h = height * factor, w = width * factor
      let normalized = KandinskyVSRLayers.rmsNorm(x, gamma: "\(name).norm.gamma", slots: slots)
      let y = KandinskyVSRLayers.pointwise(
        zq(factor), frames: T, height: h, width: w, in: C, out: channels, half: false, name: "\(name).conv_y", slots: slots)
      let b = KandinskyVSRLayers.pointwise(
        zq(factor), frames: T, height: h, width: w, in: C, out: channels, half: false, name: "\(name).conv_b", slots: slots)
      return normalized .* y + b
    }
    func conv(_ x: Model.IO, in inC: Int, out outC: Int, factor: Int, name: String) -> Model.IO {
      KandinskyVSRLayers.conv3d(
        x, frames: T, height: height * factor, width: width * factor, in: inC, out: outC, temporal: .replicate, name: name,
        slots: slots)
    }
    // A modulated residual block (`ResBlock.forward_modulated_path`).
    func block(_ x: Model.IO, in inC: Int, out outC: Int, factor: Int, name: String) -> Model.IO {
      var h = modulatedNorm(x, channels: inC, factor: factor, name: "\(name).norm1").swish()
      h = conv(h, in: inC, out: outC, factor: factor, name: "\(name).conv1")
      h = modulatedNorm(h, channels: outC, factor: factor, name: "\(name).norm2").swish()
      h = conv(h, in: outC, out: outC, factor: factor, name: "\(name).conv2")
      let shortcut =
        inC == outC
          ? x
          : KandinskyVSRLayers.pointwise(
            x, frames: T, height: height * factor, width: width * factor, in: inC, out: outC, name: "\(name).shortcut",
            slots: slots)
      return shortcut + h
    }
    // `PXSv2UpsampleND`: nearest ×2, plus a 1×3×3 residual, then a 1×1×1 mix; `resize` false is the
    // ×2 finisher (the same on the unchanged grid).
    func upsample(_ x: Model.IO, channels: Int, factor: Int, resize: Bool, name: String) -> Model.IO {
      let up = resize ? Upsample(.nearest, widthScale: 2, heightScale: 2)(x) : x
      let outFactor = resize ? factor * 2 : factor
      let residual = up + KandinskyVSRLayers.spatialConv(up, in: channels, out: channels, name: "\(name).spatial_conv", slots: slots)
      return KandinskyVSRLayers.pointwise(
        residual, frames: T, height: height * outFactor, width: width * outFactor, in: channels, out: channels,
        name: "\(name).linear", slots: slots)
    }
    func head(_ x: Model.IO, factor: Int, name: String) -> Model.IO {
      let h = modulatedNorm(x, channels: 512, factor: factor, name: "\(name).norm").swish()
      return conv(h, in: 512, out: C, factor: factor, name: "\(name).conv")
    }

    var taps: [(String, Model.IO)] = []
    var x: Model.IO
    if scale == 2 {
      x = conv(z, in: C, out: 2048, factor: 1, name: "mid_input_proj.0")
      taps.append(("lu_stem", x))
      for i in 0..<2 { x = block(x, in: 2048, out: 2048, factor: 1, name: "x2_branch.adapter.\(i)") }
      taps.append(("lu_adapter", x))
      x = upsample(x, channels: 2048, factor: 1, resize: false, name: "x2_branch.finisher")
      taps.append(("lu_finisher", x))
      for i in 0..<3 { x = block(x, in: i == 0 ? 2048 : 1024, out: 1024, factor: 1, name: "x2_branch.mid_blocks.\(i)") }
      taps.append(("lu_mid", x))
      x = upsample(x, channels: 1024, factor: 1, resize: true, name: "x2_branch.upsample")
      taps.append(("lu_up", x))
      for i in 0..<3 { x = block(x, in: i == 0 ? 1024 : 512, out: 512, factor: 2, name: "x2_branch.blocks.\(i)") }
      taps.append(("lu_post", x))
      x = head(x, factor: 2, name: "x2_branch.output_proj")
    } else {
      x = conv(z, in: C, out: 2048, factor: 1, name: "input_proj.0")
      taps.append(("lu_stem", x))
      for i in 0..<5 { x = block(x, in: 2048, out: 2048, factor: 1, name: "pre_blocks.\(i)") }
      taps.append(("lu_pre", x))
      x = upsample(x, channels: 2048, factor: 1, resize: true, name: "upsample_1")
      taps.append(("lu_up1", x))
      for i in 0..<3 { x = block(x, in: i == 0 ? 2048 : 1024, out: 1024, factor: 2, name: "mid_blocks.\(i)") }
      taps.append(("lu_mid", x))
      x = upsample(x, channels: 1024, factor: 2, resize: true, name: "upsample_2")
      taps.append(("lu_up2", x))
      for i in 0..<3 { x = block(x, in: i == 0 ? 1024 : 512, out: 512, factor: 4, name: "post_blocks.\(i)") }
      taps.append(("lu_post", x))
      x = head(x, factor: 4, name: "output_proj")
    }
    tapNames = inspect ? taps.map(\.0) : []
    model = Model([z], [x] + (inspect ? taps.map(\.1) : []))
    let input = graph.variable(.GPU(0), format: .NHWC, shape: [frames, height, width, C], of: Float.self)
    input.full(0)
    model.compile(inputs: input)
    try KandinskyVSRLayers.SlicedSource(source).load(model, slots: slots.slots)
  }

  /// The tile's latent at the base size `[T, s·h, s·w, 64]` float32 from its source latent `lr`
  /// `[T, h, w, 64]` float32 (the KVAE's raw mode, not yet scaled). `inspect`, on a model built
  /// with `inspect`, sees the harness's taps (`tapNames`), `[T, H, W, C]`.
  func callAsFunction(
    _ lr: DynamicGraph.Tensor<Float>, inspect: ((String, DynamicGraph.Tensor<Float>) -> Void)? = nil
  ) -> DynamicGraph.Tensor<Float> {
    let outputs = model(inputs: KandinskyVSRConfig.vaeScale * lr).map { $0.as(of: Float.self) }
    if inspects, let inspect {
      for (i, name) in tapNames.enumerated() { inspect(name, outputs[1 + i]) }
    }
    return outputs[0]
  }
}
