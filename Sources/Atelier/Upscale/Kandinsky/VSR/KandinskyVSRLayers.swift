@preconcurrency import Diffusion
import Foundation
@preconcurrency import NNC

/// The convolution pieces Kandinsky VSR's latent upscaler and KVAE share, on activations laid out
/// `[T, H, W, C]` (frames as the batch). A 3D convolution pads, then runs as NNC's 5D convolution
/// `[1, T, H, W, C]` with no border of its own, as the engine's Wan VAE does (`WanVAE.swift`
/// `NHWCResnetBlockCausal3D`). Matrices run in half precision; everything around them (norms,
/// modulation, residual sums) in float32.
nonisolated enum KandinskyVSRLayers {
  /// Whether 3×3×3 convolutions run as three 2D convolutions (see `conv3d`).
  /// Set only by automation, before any model is built.
  nonisolated(unsafe) static var splitsTime = true

  /// A weight source that also hands out one time slice of a 3D kernel, `[O, I, kh, kw]` from
  /// `[O, I, kt, kh, kw]`, for slots named `<name>#t<dt>`.
  struct SlicedSource: KandinskyWeightSource {
    static let marker = "#t"
    let base: KandinskyWeightSource

    init(_ base: KandinskyWeightSource) { self.base = base }

    func tensor(_ name: String) throws -> Tensor<Float> {
      guard let range = name.range(of: Self.marker, options: .backwards), let dt = Int(name[range.upperBound...]) else {
        return try base.tensor(name)
      }
      let full = try base.tensor(String(name[..<range.lowerBound]))
      let shape = Array(full.shape)
      precondition(shape.count == 5 && dt < shape[2])
      let (O, I, K, plane) = (shape[0], shape[1], shape[2], shape[3] * shape[4])
      var slice = Tensor<Float>(.CPU, format: .NCHW, shape: [O, I, shape[3], shape[4]])
      full.withUnsafeBytes { raw in
        let source = raw.bindMemory(to: Float.self)
        slice.withUnsafeMutableBytes { raw in
          let out = raw.bindMemory(to: Float.self)
          for oi in 0..<(O * I) {
            for p in 0..<plane { out[oi * plane + p] = source[(oi * K + dt) * plane + p] }
          }
        }
      }
      return slice
    }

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

  /// How a 3×3×3 convolution extends time: one frame repeated at each end (the latent upscaler's
  /// `TemporalReplicateConv3d`), or `kt − 1` repeats of the first frame in front (the KVAE's
  /// `CachedCausalConv3d` on a clip's first segment); `none` when the caller already put the frames
  /// it needs in front (a later segment, its cache).
  enum TemporalPadding { case replicate, causal, none }

  /// Collects the parameters a model reads and their checkpoint names (`KandinskyDiT.Slot`), and
  /// whether its convolutions run in half precision (`half`) or float32, and whether the
  /// activations between them stay in half precision too (`halfStream`: the caller converts around
  /// its norms; the convolutions take and give half precision).
  final class Slots {
    var slots: [KandinskyDiT.Slot] = []
    let prefix: String
    let half: Bool
    let halfStream: Bool

    init(prefix: String, half: Bool = true, halfStream: Bool = false) {
      self.prefix = prefix
      self.half = half
      self.halfStream = half && halfStream
    }

    /// The type convolutions take their input in.
    var dataType: DataType { half ? .Float16 : .Float32 }

    func add(_ parameter: Model.Parameters, _ name: String, float: Bool) {
      slots.append((parameter, prefix + name, float))
    }
  }

  /// `x` `[T, H, W, C]` with `before` copies of its first frame in front and `after` of its last
  /// behind.
  static func padFrames(_ x: Model.IO, frames: Int, height: Int, width: Int, channels: Int, before: Int, after: Int) -> Model.IO {
    guard before > 0 || after > 0 else { return x }
    let strides: TensorShape = [height * width * channels, width * channels, channels, 1]
    // A view per copy: one IO twice in an op's inputs breaks ccv's graph walk.
    let first = (0..<before).map { _ in x.reshaped([1, height, width, channels], offset: [0, 0, 0, 0], strides: strides) }
    let last = (0..<after).map { _ in x.reshaped([1, height, width, channels], offset: [frames - 1, 0, 0, 0], strides: strides) }
    let parts = first + [x] + last
    return Concat(axis: 0)(parts)
  }

  /// A 3D convolution, `k`×`s`×`s` (`k` frames; `s` 3 with spatial zero padding 1, or 1), stride
  /// 1 in space and `temporalStride` in time, on `x` `[T, H, W, inC]` float32; `T` counts any
  /// frames the caller put in front. Returns `[T', H, W, outC]` float32 (`T'` the valid outputs of
  /// the frames given, after `temporal` padding).
  static func conv3d(
    _ x: Model.IO, frames: Int, height: Int, width: Int, in inC: Int, out outC: Int, kernel k: Int = 3,
    spatialKernel s: Int = 3, temporalStride: Int = 1, temporal: TemporalPadding, inputInHalf: Bool = false, name: String,
    slots: Slots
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
    let outFrames = (T - k) / temporalStride + 1
    if splitsTime, s == 3, k > 1, temporalStride == 1 {
      // As `k` 2D convolutions of the frames `dt` later, summed: a 3D convolution's im2col
      // workspace is `k`·9 times its input (about 11 GB for the decoder's 4-frame segment at
      // 512×768), a 2D one's isn't. The weights are the 3D kernel's time slices (`SlicedSource`).
      let typed = slots.half && !inputInHalf && !slots.halfStream ? padded.to(.Float16) : padded
      let strides: TensorShape = [height * width * inC, width * inC, inC, 1]
      var sum: Model.IO?
      for dt in 0..<k {
        let frames = typed.reshaped([outFrames, height, width, inC], offset: [dt, 0, 0, 0], strides: strides)
        let conv = Convolution(
          groups: 1, filters: outC, filterSize: [3, 3], noBias: dt > 0,
          hint: Hint(stride: [1, 1], border: Hint.Border(begin: [1, 1], end: [1, 1])), format: .OIHW, name: "\(name)_t\(dt)")
        slots.add(conv.weight, "\(name).weight\(SlicedSource.marker)\(dt)", float: !slots.half)
        if dt == 0 { slots.add(conv.bias, "\(name).bias", float: !slots.half) }
        let out = conv(frames)
        sum = sum.map { $0 + out } ?? out
      }
      return slots.half && !slots.halfStream ? sum!.to(.Float32) : sum!
    }
    // The 3D convolution, created only on this path: one created and left unused would have
    // parameters no compiled model owns.
    let conv = Convolution(
      groups: 1, filters: outC, filterSize: [k, s, s],
      hint: Hint(stride: [temporalStride, 1, 1], border: Hint.Border(begin: [0, 0, 0], end: [0, 0, 0])), format: .OIHW,
      name: name)
    slots.add(conv.weight, "\(name).weight", float: !slots.half)
    slots.add(conv.bias, "\(name).bias", float: !slots.half)
    let pad = s / 2
    // Only real conversions: a same-type conversion is an alias, and an alias of an alias doesn't
    // compile.
    let typed = slots.half && !inputInHalf && !slots.halfStream ? padded.to(.Float16) : padded
    let input = (pad > 0 ? typed.padded(.zero, begin: [0, pad, pad, 0], end: [0, pad, pad, 0]) : typed)
      .reshaped([1, T, height + 2 * pad, width + 2 * pad, inC])
    let out = conv(input).reshaped([outFrames, height, width, outC])
    return slots.half && !slots.halfStream ? out.to(.Float32) : out
  }

  /// A 1×3×3 convolution (per frame), spatial zero padding 1, stride 1 or 2, on `[T, H, W, inC]`.
  static func spatialConv(
    _ x: Model.IO, in _: Int, out outC: Int, stride: Int = 1, name: String, slots: Slots
  ) -> Model.IO {
    let conv = Convolution(
      groups: 1, filters: outC, filterSize: [3, 3],
      hint: Hint(stride: [stride, stride], border: Hint.Border(begin: [1, 1], end: [1, 1])), format: .OIHW, name: name)
    slots.add(conv.weight, "\(name).weight", float: !slots.half)
    slots.add(conv.bias, "\(name).bias", float: !slots.half)
    if slots.halfStream { return conv(x) }
    return slots.half ? conv(x.to(.Float16)).to(.Float32) : conv(x)
  }

  /// A 1×1×1 convolution, as a matrix on the channels of `[T, H, W, inC]`. `half`: in half
  /// precision; otherwise float32 (small ones on the conditioning).
  static func pointwise(
    _ x: Model.IO, frames: Int, height: Int, width: Int, in inC: Int, out outC: Int, half: Bool = true, name: String,
    slots: Slots
  ) -> Model.IO {
    let dense = Dense(count: outC, name: name)
    let inHalf = half && slots.half
    slots.add(dense.weight, "\(name).weight", float: !inHalf)
    slots.add(dense.bias, "\(name).bias", float: !inHalf)
    let flat = x.reshaped([frames * height * width, inC])
    let out = inHalf ? (slots.halfStream ? dense(flat) : dense(flat.to(.Float16)).to(.Float32)) : dense(flat)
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
