@preconcurrency import Diffusion
import Foundation
@preconcurrency import NNC

/// Kandinsky VSR's video autoencoder, KVAE-3D-2.0 (kandinsky-video-sr `core/components/video_kvae`
/// `cached_enc_dec.py`, `cached_layers.py`): 16× in space, 4× in time, 64 latent channels, causal
/// in time, run streaming in segments with each causal convolution's last frames carried from one
/// segment to the next (the reference's cache), so memory is one segment's activations whatever the
/// window's length. The reference measured any split `1 + 4a, 4b, …` exact (`CachedCausalVAE`).
///
/// - Every causal convolution (`CachedCausalConv3d`) pads space with zeros and puts `kt − 1` frames
///   in front: copies of its first input frame on a clip's first segment, the previous segment's
///   last frames after. The stride-2 one (the encoder's temporal downsample, `fix_pxs`) pairs frame
///   0 with itself on the first segment and carries nothing.
/// - Norms are channel RMS norms (`WanRMS_norm`); the decoder's are modulated by 1×1×1
///   convolutions of the latent, nearest-resized to each level (`CachedSpatialNorm3D`).
/// - Down- and upsampling are PXS v2 (`CachedPXSDownsample`, `CachedPXSUpsample`): a strided or
///   nearest-resized spatial 1×3×3 convolution plus a pixel (un)shuffle-style mean or copy, temporal
///   averaging or repetition on the levels that change time, then a 1×1×1 mix.
///
/// The encoder runs a first segment of one frame, then segments of 4 (one latent each); the decoder
/// one latent per segment (1 frame first, 4 after: the reference's 4-frame segments, which keep the
/// 256-channel full-resolution level small). Each is two compiled models, first and later, sharing
/// one copy of the weights.
nonisolated enum KandinskyVSRKVAE {
  /// Whether the encoder's and the decoder's convolutions run in half precision by default (norms,
  /// modulation and residual sums are float32 either way). The reference check passes both ways:
  /// encoder latent 1.4e-3 relative L2 (half) against 1.25e-3; decoder above 64 dB in half.
  static let encoderInHalfByDefault = true
  static let decoderInHalfByDefault = true

  /// The causal-convolution state one segment hands the next, and the taps a check reads.
  final class Segment {
    let model: Model
    let caches: Int
    /// The caches' shapes, in order (`[k − 1, H, W, C]` of each causal convolution's input).
    let cacheShapes: [TensorShape]
    let tapNames: [String]

    init(model: Model, cacheShapes: [TensorShape], tapNames: [String]) {
      self.model = model
      caches = cacheShapes.count
      self.cacheShapes = cacheShapes
      self.tapNames = tapNames
    }
  }

  /// Builds one segment's graph pieces: causal convolutions take their front frames from copies of
  /// the first (`first`) or from cache inputs, and hand their last frames on as outputs.
  final class Builder {
    let first: Bool
    let slots: KandinskyVSRLayers.Slots
    var cacheInputs: [Input] = []
    var cacheOutputs: [Model.IO] = []
    var cacheShapes: [TensorShape] = []
    var taps: [(String, Model.IO)] = []

    init(first: Bool, slots: KandinskyVSRLayers.Slots) {
      self.first = first
      self.slots = slots
    }

    /// A causal convolution `k`×`s`×`s` on `x` `[T, H, W, inC]`: `k − 1` frames in front (the first
    /// frame repeated, or the cache), the last `k − 1` frames of what it saw handed on. With
    /// `temporalStride` 2 (`fix_pxs`): one repeat in front on the first segment, nothing carried.
    func causal(
      _ x: Model.IO, frames T: Int, height: Int, width: Int, in inC: Int, out outC: Int, kernel k: Int = 3,
      spatialKernel s: Int = 3, temporalStride: Int = 1, inputInHalf: Bool? = nil, name: String
    ) -> Model.IO {
      // Converted unless it's already half precision (the half stream's activations).
      let converts = slots.half && !(inputInHalf ?? slots.halfStream)
      let typed = converts ? x.to(.Float16) : x
      let front = k - 1
      var stream = typed
      var frames = T
      if temporalStride == 1 || first {
        if first {
          // Its own copy unless just converted: the repeats are views of it, and a view of a view
          // (`x` may be a reshape) doesn't compile. One frame, so cheap.
          stream = KandinskyVSRLayers.padFrames(
            converts ? typed : typed.copied(), frames: T, height: height, width: width, channels: inC, before: front, after: 0)
        } else {
          let cache = Input()
          cacheInputs.append(cache)
          stream = Functional.concat(axis: 0, cache, typed)
        }
        frames = T + front
      }
      if temporalStride == 1 {
        let strides: TensorShape = [height * width * inC, width * inC, inC, 1]
        cacheShapes.append([front, height, width, inC])
        cacheOutputs.append(stream.reshaped([front, height, width, inC], offset: [frames - front, 0, 0, 0], strides: strides).copied())
      }
      return KandinskyVSRLayers.conv3d(
        stream, frames: frames, height: height, width: width, in: inC, out: outC, kernel: k, spatialKernel: s,
        temporalStride: temporalStride, temporal: .none, inputInHalf: slots.half, name: name, slots: slots)
    }
  }

  // MARK: - Encoder

  /// The encoder (`CachedEncoder3D`: ch 128, ch_mult [0.125, 1, 2, 4, 8], 2 blocks per level,
  /// downsample v2, time halved after levels 1 and 2) for one segment of `frames` pixel frames
  /// `[T, H, W, 3]` (`x/128 − 1`) at `height` × `width` (multiples of 16), to the latents' mean
  /// `[T', H/16, W/16, 64]` (`[:64]` of `conv_out`, the regularizer's mode).
  ///
  /// `stop`, for profiling, ends the model at a stage instead (a tap's name, or
  /// `enc_level<N>_blocks` after a level's blocks), its output that stage's.
  static func encoderSegment(
    first: Bool, frames: Int, height: Int, width: Int, half: Bool, inspect: Bool, stop: String? = nil
  ) -> (Segment, KandinskyVSRLayers.Slots) {
    let slots = KandinskyVSRLayers.Slots(prefix: "encoder.", half: half)
    let b = Builder(first: first, slots: slots)
    let x = Input()
    var T = frames, H = height, W = width
    func block(_ x: Model.IO, in inC: Int, out outC: Int, name: String) -> Model.IO {
      var h = KandinskyVSRLayers.rmsNorm(x, gamma: "\(name).norm1.gamma", slots: slots).swish()
      h = b.causal(h, frames: T, height: H, width: W, in: inC, out: outC, name: "\(name).conv1.conv")
      h = KandinskyVSRLayers.rmsNorm(h, gamma: "\(name).norm2.gamma", slots: slots).swish()
      h = b.causal(h, frames: T, height: H, width: W, in: outC, out: outC, name: "\(name).conv2.conv")
      let shortcut =
        inC == outC
          ? x
          : KandinskyVSRLayers.pointwise(x, frames: T, height: H, width: W, in: inC, out: outC, name: "\(name).nin_shortcut", slots: slots)
      return shortcut + h
    }
    // `CachedPXSDownsample` v2: the strided 1×3×3 convolution plus the unshuffled pixels averaged
    // in pairs along each row (channel 2c + dy = mean of the two columns of row dy), then, on the
    // temporal levels, the frames averaged in pairs (the first alone on the first segment) plus two
    // causal (2, 1, 1) convolutions, the second strided; then a 1×1×1 mix.
    func downsample(_ x: Model.IO, channels C: Int, temporal: Bool, name: String) -> Model.IO {
      // The columns' mean as a reduction over a reshape, and the rows moved behind the channels
      // (2c + dy) by one transpose: strided views of these sizes ran at a fraction of a second per
      // frame (`--bench --network encoder`).
      let columns = ReduceMean(axis: [3])(x.reshaped([T * H / 2, 2, W / 2, 2, C]))
      let pixels = columns.reshaped([T * H / 2, 2, W / 2, C]).permuted(0, 2, 3, 1).contiguous()
        .reshaped([T, H / 2, W / 2, 2 * C])
      var y = KandinskyVSRLayers.spatialConv(x, in: C, out: 2 * C, stride: 2, name: "\(name).spatial_conv", slots: slots) + pixels
      H /= 2
      W /= 2
      let C2 = 2 * C
      if temporal {
        let average: Model.IO
        let outFrames: Int
        if first {
          // A first segment of one frame keeps it alone.
          precondition(T == 1)
          average = y
          outFrames = 1
        } else {
          precondition(T % 2 == 0)
          average = ReduceMean(axis: [1])(y.reshaped([T / 2, 2, H * W * C2])).reshaped([T / 2, H, W, C2])
          outFrames = T / 2
        }
        let c0 = b.causal(y, frames: T, height: H, width: W, in: C2, out: C2, kernel: 2, spatialKernel: 1, name: "\(name).temporal_conv.0.conv")
        let c1 = b.causal(
          c0, frames: T, height: H, width: W, in: C2, out: C2, kernel: 2, spatialKernel: 1, temporalStride: 2,
          name: "\(name).temporal_conv.1.conv")
        T = outFrames
        y = c1 + average
      }
      return KandinskyVSRLayers.pointwise(y, frames: T, height: H, width: W, in: C2, out: C2, name: "\(name).linear", slots: slots)
    }

    func stopped(_ name: String, _ h: Model.IO) -> (Segment, KandinskyVSRLayers.Slots)? {
      guard name == stop else { return nil }
      let model = Model([x] + b.cacheInputs, [h.copied()] + b.cacheOutputs)
      return (Segment(model: model, cacheShapes: b.cacheShapes, tapNames: []), slots)
    }
    var h = b.causal(x, frames: T, height: H, width: W, in: 3, out: 16, name: "conv_in.conv")
    b.taps.append(("enc_conv_in", h))
    if let made = stopped("enc_conv_in", h) { return made }
    let outs = [16, 128, 256, 512, 1024]
    var channels = 16
    for level in 0..<5 {
      for i in 0..<2 {
        h = block(h, in: channels, out: outs[level], name: "down.\(level).block.\(i)")
        channels = outs[level]
      }
      if let made = stopped("enc_level\(level)_blocks", h) { return made }
      if level < 4 {
        h = downsample(h, channels: channels, temporal: level == 1 || level == 2, name: "down.\(level).downsample")
        channels *= 2
        b.taps.append(("enc_down\(level)", h))
        if let made = stopped("enc_down\(level)", h) { return made }
      } else {
        b.taps.append(("enc_level4", h))
      }
    }
    h = block(h, in: 1024, out: 1024, name: "mid.block_1")
    h = block(h, in: 1024, out: 1024, name: "mid.block_2")
    b.taps.append(("enc_mid", h))
    if let made = stopped("enc_mid", h) { return made }
    h = KandinskyVSRLayers.rmsNorm(h, gamma: "norm_out.gamma", slots: slots).swish()
    h = b.causal(h, frames: T, height: H, width: W, in: 1024, out: 128, name: "conv_out.conv")
    b.taps.append(("enc_conv_out", h))
    let mean = h.copied().reshaped([T, H, W, 64], offset: [0, 0, 0, 0], strides: [H * W * 128, W * 128, 128, 1]).copied()
    let model = Model([x] + b.cacheInputs, [mean] + b.cacheOutputs + (inspect ? b.taps.map(\.1) : []))
    return (Segment(model: model, cacheShapes: b.cacheShapes, tapNames: inspect ? b.taps.map(\.0) : []), slots)
  }

  // MARK: - Decoder

  /// The decoder (`CachedDecoder3D`: ch 256, ch_mult [0.0625, 1, 2, 4, 8], 3 blocks per level, time
  /// doubled at levels 3 and 2) for one latent `[1, h, w, 64]` (x0 over the KVAE scale) to its
  /// frames `[1 or 4, 16h, 16w, 3]`, about −1…1 (1 frame for the first latent).
  ///
  /// In half precision the activations stay half precision between layers (only the norms run in
  /// float32), which halves the working memory of the full-resolution levels.
  ///
  /// `part` builds only a stretch, so the high-resolution levels can run a frame at a time
  /// (`Decoder`): `low`, the latent-resolution levels through level 2's upsample (to
  /// `[T, 8h, 8w, 512]`); `middle`, level 1's blocks on one frame of those (`[1, 8h, 8w, 512]`
  /// after the latent, to 256 channels); `high`, level 1's upsample, level 0 and the output on one
  /// frame of level 1's features, to its pixels.
  static func decoderSegment(
    first: Bool, height h: Int, width w: Int, half: Bool, inspect: Bool, part: DecoderPart = .whole
  ) -> (Segment, KandinskyVSRLayers.Slots) {
    let slots = KandinskyVSRLayers.Slots(prefix: "decoder.", half: half, halfStream: true)
    let stream = slots.halfStream
    let b = Builder(first: first, slots: slots)
    let z = Input()
    var T = 1, factor = 1
    var conditions: [Int: Model.IO] = [1: z]
    func zq(_ factor: Int) -> Model.IO {
      if let made = conditions[factor] { return made }
      let made = Upsample(.nearest, widthScale: Float(factor), heightScale: Float(factor))(z)
      conditions[factor] = made
      return made
    }
    // `CachedSpatialNorm3D`: RMS norm times `conv_y(zq')` plus `conv_b(zq')`, zq' the latent
    // nearest-resized to the level (one latent per segment, so the same for all its frames).
    func norm(_ f: Model.IO, channels C: Int, name: String) -> Model.IO {
      // In float32 even in the half stream: a half-precision norm and modulation took the
      // decoded tiles from 65 to 16 dB.
      let normalized = KandinskyVSRLayers.rmsNorm(stream ? f.to(.Float32) : f, gamma: "\(name).norm_layer.gamma", slots: slots)
      let y = KandinskyVSRLayers.pointwise(zq(factor), frames: 1, height: h * factor, width: w * factor, in: 64, out: C, half: false, name: "\(name).conv_y", slots: slots)
      let b = KandinskyVSRLayers.pointwise(zq(factor), frames: 1, height: h * factor, width: w * factor, in: 64, out: C, half: false, name: "\(name).conv_b", slots: slots)
      let modulated = normalized .* y + b
      return stream ? modulated.to(.Float16) : modulated
    }
    func block(_ x: Model.IO, in inC: Int, out outC: Int, name: String) -> Model.IO {
      let H = h * factor, W = w * factor
      var hh = norm(x, channels: inC, name: "\(name).norm1").swish()
      hh = b.causal(hh, frames: T, height: H, width: W, in: inC, out: outC, name: "\(name).conv1.conv")
      hh = norm(hh, channels: outC, name: "\(name).norm2").swish()
      hh = b.causal(hh, frames: T, height: H, width: W, in: outC, out: outC, name: "\(name).conv2.conv")
      let shortcut =
        inC == outC
          ? x
          : KandinskyVSRLayers.pointwise(x, frames: T, height: H, width: W, in: inC, out: outC, name: "\(name).nin_shortcut", slots: slots)
      return shortcut + hh
    }
    // `CachedPXSUpsample`: on the temporal levels each frame twice (the first segment drops the
    // first copy) plus a causal (3, 1, 1) convolution of that; then nearest ×2 plus a 1×3×3
    // convolution of it, then a 1×1×1 mix.
    func upsample(_ x: Model.IO, channels C: Int, temporal: Bool, name: String) -> Model.IO {
      var x = x
      let H = h * factor, W = w * factor
      if temporal {
        var tail = x
        if !first {
          tail = Functional.concat(axis: 1, x.reshaped([T, 1, H, W, C]), x.reshaped([T, 1, H, W, C])).reshaped([2 * T, H, W, C])
          T *= 2
        }
        x = tail + b.causal(tail, frames: T, height: H, width: W, in: C, out: C, kernel: 3, spatialKernel: 1, name: "\(name).temporal_conv.conv")
      }
      let up = Upsample(.nearest, widthScale: 2, heightScale: 2)(x)
      factor *= 2
      let sum = up + KandinskyVSRLayers.spatialConv(up, in: C, out: C, name: "\(name).spatial_conv", slots: slots)
      return KandinskyVSRLayers.pointwise(sum, frames: T, height: h * factor, width: w * factor, in: C, out: C, name: "\(name).linear", slots: slots)
    }

    // Taps in float32, made only when inspecting: an unused node hanging off a tensor stops ccv's
    // walk back from the outputs.
    func tap(_ x: Model.IO) -> Model.IO { inspect && stream ? x.to(.Float32) : x }
    let outs = [16, 256, 512, 1024, 2048]
    var x: Model.IO
    var channels: Int
    var features: Input?
    // Each level's blocks, then (above level 0) its upsample; a part runs a stretch of them.
    var stages: [(level: Int, upsample: Bool)] = [4, 3, 2, 1, 0].flatMap { level in
      level > 0 ? [(level, false), (level, true)] : [(level, false)]
    }
    switch part {
    case .whole, .low:
      x = b.causal(z, frames: 1, height: h, width: w, in: 64, out: 2048, inputInHalf: false, name: "conv_in.conv")
      b.taps.append(("dec_conv_in", tap(x)))
      x = block(x, in: 2048, out: 2048, name: "mid.block_1")
      x = block(x, in: 2048, out: 2048, name: "mid.block_2")
      b.taps.append(("dec_mid", tap(x)))
      channels = 2048
      // The low part ends after level 2's upsample.
      if part == .low { stages = Array(stages.prefix { !($0.level == 1) }) }
    case .middle:
      // Level 1's blocks, on one frame of level 2's upsampled features.
      let input = Input()
      features = input
      x = input
      channels = outs[2]
      factor = 8
      stages = [(1, false)]
    case .high:
      // Level 1's upsample onwards, on one frame of level 1's features.
      let input = Input()
      features = input
      x = input
      channels = outs[1]
      factor = 8
      stages = [(1, true), (0, false)]
    }
    for stage in stages {
      let level = stage.level
      if !stage.upsample {
        for i in 0..<3 {
          x = block(x, in: channels, out: outs[level], name: "up.\(level).block.\(i)")
          channels = outs[level]
        }
        if level == 0 { b.taps.append(("dec_level0", tap(x))) }
      } else {
        x = upsample(x, channels: channels, temporal: level == 3 || level == 2, name: "up.\(level).upsample")
        b.taps.append(("dec_up\(level)", tap(x)))
      }
    }
    if part == .low || part == .middle {
      let model = Model([z] + (features.map { [$0] } ?? []) + b.cacheInputs, [x] + b.cacheOutputs + (inspect ? b.taps.map(\.1) : []))
      return (Segment(model: model, cacheShapes: b.cacheShapes, tapNames: inspect ? b.taps.map(\.0) : []), slots)
    }
    x = norm(x, channels: 16, name: "norm_out").swish()
    x = b.causal(x, frames: T, height: h * factor, width: w * factor, in: 16, out: 3, name: "conv_out.conv")
    if stream { x = x.to(.Float32) }
    // The output is the harness's `dec_conv_out` too (a model can't output one tensor twice).
    let model = Model([z] + (features.map { [$0] } ?? []) + b.cacheInputs, [x] + b.cacheOutputs + (inspect ? b.taps.map(\.1) : []))
    return (Segment(model: model, cacheShapes: b.cacheShapes, tapNames: inspect ? b.taps.map(\.0) : []), slots)
  }

  /// Which part of the decoder a segment model holds (`decoderSegment`).
  enum DecoderPart { case whole, low, middle, high }

  // MARK: - Streaming

  /// A streaming encoder or decoder: the later-segment model, which holds the weights, and the
  /// caches between calls. The first-segment model runs once per clip, so it's built for that
  /// call, shares the later one's weights, and is let go after: kept, its scratch memory (4.6 GB
  /// for the decoder at 512×768) would stay allocated for nothing.
  final class Stream {
    private let makeFirst: () -> (Segment, KandinskyVSRLayers.Slots)
    private let firstInput: DynamicGraph.Tensor<Float>
    private let extraInputs: [DynamicGraph_Any]
    private let laterSegment: Segment
    private var caches: [DynamicGraph.AnyTensor] = []
    private var started = false

    /// `later` built by `encoderSegment` or `decoderSegment`, compiled on `laterInput` and cache
    /// placeholders of its shapes, its weights read from `source`; `makeFirst` builds the first
    /// segment's model, compiled on `firstInput` when a clip starts.
    init(
      first makeFirst: @escaping () -> (Segment, KandinskyVSRLayers.Slots), later: (Segment, KandinskyVSRLayers.Slots),
      firstInput: DynamicGraph.Tensor<Float>, laterInput: DynamicGraph.Tensor<Float>, extraInputs: [DynamicGraph_Any] = [],
      source: KandinskyWeightSource
    ) throws {
      self.makeFirst = makeFirst
      self.firstInput = firstInput
      self.extraInputs = extraInputs
      laterSegment = later.0
      let graph = laterInput.graph
      let placeholders: [DynamicGraph_Any] = later.0.cacheShapes.map { shape in
        if later.1.half {
          let t = graph.variable(.GPU(0), format: .NHWC, shape: shape, of: FloatType.self)
          t.full(0)
          return t
        }
        let t = graph.variable(.GPU(0), format: .NHWC, shape: shape, of: Float.self)
        t.full(0)
        return t
      }
      later.0.model.compile(inputs: [laterInput] + extraInputs + placeholders)
      try KandinskyVSRLayers.SlicedSource(source).load(later.0.model, slots: later.1.slots)
    }

    /// Runs the next segment on `input` (the first call after `reset` runs the first-segment
    /// model). Returns its output and, with taps, the taps by name.
    func callAsFunction(_ input: DynamicGraph.Tensor<Float>) -> (DynamicGraph.Tensor<Float>, [(String, DynamicGraph.Tensor<Float>)]) {
      let (output, taps) = run(input)
      return (output.as(of: Float.self), taps)
    }

    /// The next segment on `input` and `extra` (the decoder's high part takes the features after
    /// the latent), its output in whatever type the model gives.
    func run(_ input: DynamicGraph.Tensor<Float>, extra: [DynamicGraph_Any] = []) -> (DynamicGraph.AnyTensor, [(String, DynamicGraph.Tensor<Float>)]) {
      let segment: Segment
      let outputs: [DynamicGraph.AnyTensor]
      if started {
        segment = laterSegment
        outputs = segment.model(inputs: input, extra + caches.map { $0 as DynamicGraph_Any })
      } else {
        segment = makeFirst().0
        precondition(segment.caches == laterSegment.caches)
        segment.model.compile(inputs: [firstInput] + extraInputs)
        segment.model.parameters.share(from: laterSegment.model.parameters)
        outputs = segment.model(inputs: input, extra)
      }
      started = true
      caches = Array(outputs[1..<(1 + segment.caches)])
      let taps = segment.tapNames.enumerated().map { ($0.element, outputs[1 + segment.caches + $0.offset].as(of: Float.self)) }
      return (outputs[0], taps)
    }

    /// The scratch memory the later-segment model has allocated (`Model.runtimeMemorySize`).
    var memorySize: UInt64 { laterSegment.model.runtimeMemorySize }

    /// Starts over at a new clip's first segment.
    func reset() {
      caches = []
      started = false
    }
  }

  /// The streaming encoder for padded frames `height` × `width`: one frame, then `segment` (a
  /// multiple of 4) per call.
  static func encoder(
    graph: DynamicGraph, source: KandinskyWeightSource, height: Int, width: Int, half: Bool, segment: Int = 4,
    inspect: Bool = false
  ) throws -> Stream {
    precondition(segment >= 4 && segment % 4 == 0)
    func zeros(_ frames: Int) -> DynamicGraph.Tensor<Float> {
      let t = graph.variable(.GPU(0), format: .NHWC, shape: [frames, height, width, 3], of: Float.self)
      t.full(0)
      return t
    }
    return try Stream(
      first: { encoderSegment(first: true, frames: 1, height: height, width: width, half: half, inspect: inspect) },
      later: encoderSegment(first: false, frames: segment, height: height, width: width, half: half, inspect: inspect),
      firstInput: zeros(1), laterInput: zeros(segment), source: source)
  }

  /// Whether the decoder runs split (`Decoder`): its full-resolution part a frame at a time.
  /// Set only by automation, before any model is built.
  nonisolated(unsafe) static var splitsDecoder = true

  /// The streaming decoder, one latent per call: whole, or split at level 1 (`decoderSegment`'s
  /// `part`) with the full-resolution part run a frame at a time. Split, the full-resolution
  /// levels' working memory is a frame's instead of four's; the frames are the same.
  final class Decoder {
    private let whole: Stream?
    private let low: Stream?
    private let middle: Stream?
    private let high: Stream?
    private let half: Bool

    init(whole: Stream?, low: Stream?, middle: Stream?, high: Stream?, half: Bool) {
      self.whole = whole
      self.low = low
      self.middle = middle
      self.high = high
      self.half = half
    }

    func reset() {
      whole?.reset()
      low?.reset()
      middle?.reset()
      high?.reset()
    }

    /// The frames for latent `z` `[1, h, w, 64]`, `[n, 16h, 16w, 3]` float32 on the CPU, and the
    /// taps (per frame for the high part's, in order).
    func callAsFunction(_ z: DynamicGraph.Tensor<Float>) -> (pixels: [Float], frames: Int, taps: [(String, DynamicGraph.Tensor<Float>)]) {
      func values(_ tensor: DynamicGraph.Tensor<Float>) -> [Float] {
        tensor.rawValue.toCPU().withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
      }
      if let whole {
        let (frames, taps) = whole(z)
        return (values(frames), frames.shape[0], taps)
      }
      guard let low, let middle, let high else { return ([], 0, []) }
      let (features, lowTaps) = low.run(z)
      var taps = lowTaps
      var pixels: [Float] = []
      let n = features.shape[0]
      for i in 0..<n {
        let frame: DynamicGraph_Any
        if half {
          let typed = DynamicGraph.Tensor<FloatType>(features)
          let s = typed.shape
          frame = typed[i..<(i + 1), 0..<s[1], 0..<s[2], 0..<s[3]].copied()
        } else {
          let typed = features.as(of: Float.self)
          let s = typed.shape
          frame = typed[i..<(i + 1), 0..<s[1], 0..<s[2], 0..<s[3]].copied()
        }
        let (level1, middleTaps) = middle.run(z, extra: [frame])
        taps += middleTaps
        let (out, highTaps) = high.run(z, extra: [level1])
        pixels += values(out.as(of: Float.self))
        taps += highTaps
      }
      return (pixels, n, taps)
    }

    /// The scratch memory its later-segment models have allocated.
    var memorySize: UInt64 {
      (whole?.memorySize ?? 0) + (low?.memorySize ?? 0) + (middle?.memorySize ?? 0) + (high?.memorySize ?? 0)
    }
  }

  /// The streaming decoder for latents `height` × `width`: one latent per call (`Decoder`).
  static func decoder(
    graph: DynamicGraph, source: KandinskyWeightSource, height: Int, width: Int, half: Bool, inspect: Bool = false,
    split: Bool = splitsDecoder
  ) throws -> Decoder {
    let input = graph.variable(.GPU(0), format: .NHWC, shape: [1, height, width, KandinskyVSRConfig.latentChannels], of: Float.self)
    input.full(0)
    guard split else {
      let whole = try Stream(
        first: { decoderSegment(first: true, height: height, width: width, half: half, inspect: inspect) },
        later: decoderSegment(first: false, height: height, width: width, half: half, inspect: inspect),
        firstInput: input, laterInput: input, source: source)
      return Decoder(whole: whole, low: nil, middle: nil, high: nil, half: half)
    }
    let low = try Stream(
      first: { decoderSegment(first: true, height: height, width: width, half: half, inspect: inspect, part: .low) },
      later: decoderSegment(first: false, height: height, width: width, half: half, inspect: inspect, part: .low),
      firstInput: input, laterInput: input, source: source)
    func zeros(_ channels: Int) -> DynamicGraph_Any {
      let shape: TensorShape = [1, 8 * height, 8 * width, channels]
      if half {
        let t = graph.variable(.GPU(0), format: .NHWC, shape: shape, of: FloatType.self)
        t.full(0)
        return t
      }
      let t = graph.variable(.GPU(0), format: .NHWC, shape: shape, of: Float.self)
      t.full(0)
      return t
    }
    let middle = try Stream(
      first: { decoderSegment(first: true, height: height, width: width, half: half, inspect: inspect, part: .middle) },
      later: decoderSegment(first: false, height: height, width: width, half: half, inspect: inspect, part: .middle),
      firstInput: input, laterInput: input, extraInputs: [zeros(512)], source: source)
    let high = try Stream(
      first: { decoderSegment(first: true, height: height, width: width, half: half, inspect: inspect, part: .high) },
      later: decoderSegment(first: false, height: height, width: width, half: half, inspect: inspect, part: .high),
      firstInput: input, laterInput: input, extraInputs: [zeros(256)], source: source)
    return Decoder(whole: nil, low: low, middle: middle, high: high, half: half)
  }

  /// The pixel frames each encoder call takes for a `1 + 4k`-frame clip: frame 0, then `segment`
  /// at a time (`segment` dividing `frames − 1`).
  static func encoderSegments(frames: Int, segment: Int = 4) -> [Range<Int>] {
    precondition(frames >= 1 && (frames - 1) % segment == 0 && segment % KandinskyVSRConfig.temporalFactor == 0)
    return [0..<1] + Swift.stride(from: 1, to: frames, by: segment).map { $0..<($0 + segment) }
  }
}
