@preconcurrency import Diffusion
import Foundation
@preconcurrency import NNC

/// The convolution pieces Kandinsky VSR's latent upscaler and KVAE share, on activations laid out
/// `[T, H, W, C]` (frames as the batch). A 3D convolution pads, then runs as NNC's 5D convolution
/// `[1, T, H, W, C]` with no border of its own, as the engine's Wan VAE does (`WanVAE.swift`
/// `NHWCResnetBlockCausal3D`). Matrices run in half precision; everything around them (norms,
/// modulation, residual sums) in float32.
nonisolated enum KandinskyVSRLayers {
  /// How a 3×3×3 convolution extends time: one frame repeated at each end (the latent upscaler's
  /// `TemporalReplicateConv3d`), or `kt − 1` repeats of the first frame in front (the KVAE's
  /// `CachedCausalConv3d` on a clip's first segment); `none` when the caller already put the frames
  /// it needs in front (a later segment, its cache).
  enum TemporalPadding { case replicate, causal, none }

  /// Collects the parameters a model reads and their checkpoint names (`KandinskyDiT.Slot`).
  final class Slots {
    var slots: [KandinskyDiT.Slot] = []
    let prefix: String

    init(prefix: String) { self.prefix = prefix }

    func add(_ parameter: Model.Parameters, _ name: String, float: Bool) {
      slots.append((parameter, prefix + name, float))
    }
  }

  /// `x` `[T, H, W, C]` with `before` copies of its first frame in front and `after` of its last
  /// behind.
  static func padFrames(_ x: Model.IO, frames: Int, height: Int, width: Int, channels: Int, before: Int, after: Int) -> Model.IO {
    guard before > 0 || after > 0 else { return x }
    let strides: TensorShape = [height * width * channels, width * channels, channels, 1]
    let first = x.reshaped([1, height, width, channels], offset: [0, 0, 0, 0], strides: strides)
    let last = x.reshaped([1, height, width, channels], offset: [frames - 1, 0, 0, 0], strides: strides)
    let parts = Array(repeating: first, count: before) + [x] + Array(repeating: last, count: after)
    return Concat(axis: 0)(parts)
  }

  /// A 3D convolution, `k`×3×3 (`k` frames), stride 1 in time and space, spatial zero padding 1,
  /// on `x` `[T, H, W, inC]` float32; `T` counts any frames the caller put in front. Returns
  /// `[T', H, W, outC]` float32 (`T' = T − (k − 1)` after the caller's frames, or `T` with
  /// `temporal` padding).
  static func conv3d(
    _ x: Model.IO, frames: Int, height: Int, width: Int, in inC: Int, out outC: Int, kernel k: Int = 3,
    temporal: TemporalPadding, name: String, slots: Slots
  ) -> Model.IO {
    let padded: Model.IO
    let T: Int
    switch temporal {
    case .replicate:
      padded = padFrames(x, frames: frames, height: height, width: width, channels: inC, before: (k - 1) / 2, after: (k - 1) / 2)
      T = frames + k - 1
    case .causal:
      padded = padFrames(x, frames: frames, height: height, width: width, channels: inC, before: k - 1, after: 0)
      T = frames + k - 1
    case .none:
      padded = x
      T = frames
    }
    let conv = Convolution(
      groups: 1, filters: outC, filterSize: [k, 3, 3],
      hint: Hint(stride: [1, 1, 1], border: Hint.Border(begin: [0, 0, 0], end: [0, 0, 0])), format: .OIHW, name: name)
    slots.add(conv.weight, "\(name).weight", float: false)
    slots.add(conv.bias, "\(name).bias", float: false)
    let input = padded.to(.Float16).padded(.zero, begin: [0, 1, 1, 0], end: [0, 1, 1, 0])
      .reshaped([1, T, height + 2, width + 2, inC])
    let outFrames = T - (k - 1)
    return conv(input).reshaped([outFrames, height, width, outC]).to(.Float32)
  }

  /// A 1×3×3 convolution (per frame), spatial zero padding 1, stride 1 or 2, on `[T, H, W, inC]`.
  static func spatialConv(
    _ x: Model.IO, in _: Int, out outC: Int, stride: Int = 1, name: String, slots: Slots
  ) -> Model.IO {
    let conv = Convolution(
      groups: 1, filters: outC, filterSize: [3, 3],
      hint: Hint(stride: [stride, stride], border: Hint.Border(begin: [1, 1], end: [1, 1])), format: .OIHW, name: name)
    slots.add(conv.weight, "\(name).weight", float: false)
    slots.add(conv.bias, "\(name).bias", float: false)
    return conv(x.to(.Float16)).to(.Float32)
  }

  /// A 1×1×1 convolution, as a matrix on the channels of `[T, H, W, inC]`. `half`: in half
  /// precision; otherwise float32 (small ones on the conditioning).
  static func pointwise(
    _ x: Model.IO, frames: Int, height: Int, width: Int, in inC: Int, out outC: Int, half: Bool = true, name: String,
    slots: Slots
  ) -> Model.IO {
    let dense = Dense(count: outC, name: name)
    slots.add(dense.weight, "\(name).weight", float: !half)
    slots.add(dense.bias, "\(name).bias", float: !half)
    let flat = x.reshaped([frames * height * width, inC])
    let out = half ? dense(flat.to(.Float16)).to(.Float32) : dense(flat)
    return out.reshaped([frames, height, width, outC])
  }

  /// Channel RMS norm with a learned gain (`x / ‖x‖_C · √C · γ`, `F.normalize` and the KVAE's
  /// `WanRMS_norm`), float32. `gamma` is the gain's checkpoint name.
  static func rmsNorm(_ x: Model.IO, gamma: String, slots: Slots) -> Model.IO {
    let norm = RMSNorm(epsilon: 1e-24, axis: [3], name: gamma)
    slots.add(norm.weight, gamma, float: true)
    return norm(x)
  }
}
