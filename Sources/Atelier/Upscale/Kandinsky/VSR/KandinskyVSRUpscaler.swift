import CoreGraphics
@preconcurrency import Diffusion
import Foundation
import Metal
@preconcurrency import NNC

/// Upscales a clip with Kandinsky 6.0 VSR 2.0 as one stream (the reference's
/// `Kandinsky6SRPipeline.__call__` with the latent-upscaler path, per window): for each window of
/// frames (`KandinskyVSRSchedule.windows`), the source enlarged for ×2.25 and padded
/// (`KandinskyVSRSchedule.geometry`), the KVAE encoder over the whole padded frame, then per tile the
/// latent upscaler, noise, π-Flow's two DiT calls and the KVAE decoder, each decoded tile cut to
/// bytes and weighted into the window by its Hann window; the window's frames cut to bytes again
/// and cropped, then crossfaded with the next window's where they overlap. Frames are read on
/// demand, in order, and handed out in order as soon as every window covering them has run.
///
/// The DiT starts on MFA attention's fast path; a tile whose velocity comes out broken
/// (`KandinskyVSRTransformer.looksBroken`) is redone with the workaround on, and the job keeps it
/// on. The decoder (which has no attention) starts in half precision; a tile it decodes to
/// infinities or NaN (a half-precision overflow) is redone with the decoder rebuilt in float32, and
/// the job keeps that.
///
/// Each window runs in three passes, one set of networks loaded at a time and let go after (as
/// ImageSR's upscaler does), so the peak is the largest pass's, not all of them together: the
/// encoder over the window; the latent upscaler and the DiT for every tile, keeping each tile's x0
/// (small latents); the decoder for every tile into the window's accumulator.
///
/// Runs on the calling thread; call it on the engine's queue.
nonisolated struct KandinskyVSRUpscaler {
  enum Phase {
    case loading, upscaling
  }

  enum Failure: LocalizedError {
    case nonFinite, badFrame, fullPrecisionTooLarge
    /// Why a queued job can't run here after all (`ClipUpscale.problem`): its files went, or it
    /// came from a device whose limits aren't this Mac's.
    case cantRun(String)

    var errorDescription: String? {
      switch self {
      case .cantRun(let message): message
      case .nonFinite: "Kandinsky VSR's network overflowed on this clip."
      case .badFrame: "Couldn't read a frame of the clip."
      case .fullPrecisionTooLarge:
        "Kandinsky VSR couldn't decode this clip in half precision, and a full-precision decode needs more memory than this Mac has."
      }
    }
  }

  var files: KandinskyVSRFiles
  /// The source's frame size.
  var width: Int
  var height: Int
  var scale: KandinskyVSRSchedule.Scale
  /// The job's seed: every tile's noise comes from it (`noise`), so a rerun is the same. Required,
  /// so a caller can't forget it.
  var seed: UInt64
  /// Start with MFA attention's Neural Accelerator path off (the fallback turns it on anyway).
  var attentionWorkaround = KandinskyVSRTransformer.attentionWorkaroundByDefault
  var encoderInHalf = KandinskyVSRKVAE.encoderInHalfByDefault
  var decoderInHalf = KandinskyVSRKVAE.decoderInHalfByDefault
  /// The longest encoder segment (`encoderSegment`). 4: longer ones gained nothing (33 frames at
  /// 768×512: 33.5 s with 4 or 16) and cost memory (encoder pass 5.0 GB with 4, 11.3 GB with 16,
  /// 20.8 GB with 32, against the DiT pass's 7.6 GB).
  var encoderSegmentLimit = 4
  /// For the check: treat the first decoded tile as broken, to run the float32 fallback.
  var breaksFirstDecode = false
  /// Whether the caller holds the whole clip meanwhile (a clip upscale into History,
  /// `GenerationEngine.upscale`), which the float32 fallback's memory check counts too.
  var holdsClip = false

  var geometry: KandinskyVSRSchedule.Geometry { KandinskyVSRSchedule.geometry(width: width, height: height, scale: scale) }

  /// The result's frame size.
  static func outputSize(width: Int, height: Int, scale: KandinskyVSRSchedule.Scale) -> (width: Int, height: Int) {
    let size = KandinskyVSRSchedule.outputSize(width: width, height: height, scale: scale)
    return (size.width, size.height)
  }

  /// What `progress` counts, weighted by measured time (768×512 ×2, 121-frame windows: encode
  /// about 5 s a window, DiT about 45 s and decode about 36 s a tile): per window 1 unit for the
  /// encode, then `ditUnits` per tile for the DiT pass and `decodeUnits` per tile for the decode pass.
  static let ditUnits = 9
  static let decodeUnits = 7

  /// Every unit `progress` counts for a job.
  static func work(frames: Int, width: Int, height: Int, scale: KandinskyVSRSchedule.Scale) -> Int {
    let tiles = KandinskyVSRSchedule.geometry(width: width, height: height, scale: scale).tileCount
    return KandinskyVSRSchedule.windows(frames: frames).count * (1 + tiles * (ditUnits + decodeUnits))
  }

  // MARK: - Memory and time

  /// The job's estimated peak memory in bytes: the largest pass plus what lives across passes.
  /// Fitted to measurements on an M5 Max (2026-12-02, Release, 768×512 → 1536×1024 unless noted):
  ///
  /// - Decode pass: peak 19.3 GB at 33 frames and 22.3 GB at 121 (one full window), with their
  ///   accumulators (0.6 and 2.3 GB). Without them it grows 15.2 MB a frame of the window, 38.7 bytes
  ///   a base pixel: the tile's decoded frames as float RGB on the CPU (12 bytes, `tileBuffer`) and
  ///   the decoded frames on their way there (the other 26.7). The rest, 18.2 GB at 512×768 base
  ///   tiles, is weights, process and MPS baseline (about 4.5 GB) and what scales with the tile.
  /// - The float32 decoder's pass (the fallback): peak 30.6 GB at 9 frames (one measurement), the
  ///   same per-frame terms and 4.5 GB fixed, the rest scaled with the tile's base pixels.
  /// - DiT pass: 6.6 GB at 9 latents and 12.9 GB at 31 (×1536 tokens), so 4.0 GB plus 0.186 MB a
  ///   token.
  /// - Encode pass: 4.5–4.8 GB for a 768×512 source (4-frame segments), about 1.5 GB plus 8.4 kB a
  ///   padded source pixel.
  /// - Across passes: the window's accumulator (float RGB of the padded output for every frame of
  ///   the window, and its weights) during the decode pass, the overlap's bytes (RGB of the cropped
  ///   output for each frame a later window still covers) and the source frames the next window
  ///   reads (padded RGB).
  /// - A clip upscale into History (`holdsClip`) holds the whole clip throughout: every source frame
  ///   (`GenerationEngine.upscale` takes them as images, 4 bytes a pixel) and every result frame
  ///   (half-precision RGB tensors, 6 bytes a pixel) until it's saved. An export streams instead.
  struct MemoryEstimate: Equatable {
    var encodePass: Double
    var ditPass: Double
    var decodePass: Double
    var accumulator: Double
    var overlap: Double
    var clip: Double = 0
    /// The largest of the passes, each with what lives alongside it, plus `safetyMargin`.
    var peak: Double {
      max(encodePass + overlap, ditPass + overlap, decodePass + accumulator + overlap) + clip
        + KandinskyVSRUpscaler.safetyMargin
    }
  }

  static func estimatedMemory(
    width: Int, height: Int, scale: KandinskyVSRSchedule.Scale, frames: Int, decoderInFloat32: Bool = false,
    holdsClip: Bool = false
  ) -> MemoryEstimate {
    let g = KandinskyVSRSchedule.geometry(width: width, height: height, scale: scale)
    let windows = KandinskyVSRSchedule.windows(frames: frames)
    let P = windows.first?.paddedCount ?? 1
    let latents = windows.first?.latentFrames ?? 1
    let gb = 1e9
    let basePixels = Double(g.base.width * g.base.height)
    let decodePass = decodeMemory(basePixels: basePixels, frames: P, float32: decoderInFloat32)
    let tokens = Double(latents * g.latentBase.width * g.latentBase.height)
    let ditPass = 4.0 * gb + 186e3 * tokens
    let sourcePixels = Double(g.padded.width * g.padded.height)
    let encodePass = 1.5 * gb + 8.4e3 * sourcePixels
    let outPixels = Double(g.padded.width * g.scale.tiling * g.padded.height * g.scale.tiling)
    let accumulator = outPixels * (Double(P) * 3 * 4 + 4)
    // The most frames two neighbouring windows share.
    let shared = zip(windows, windows.dropFirst()).map { $0.end - $1.start }.max() ?? 0
    let overlap = Double(shared) * (Double(g.output.width * g.output.height * 3) + sourcePixels * 3)
    let clip = holdsClip ? Double(frames) * (Double(width * height) * 4 + Double(g.output.width * g.output.height) * 6) : 0
    return MemoryEstimate(
      encodePass: encodePass, ditPass: ditPass, decodePass: decodePass, accumulator: accumulator, overlap: overlap,
      clip: clip)
  }

  /// The decode pass's memory without the accumulator, for base tiles of `basePixels` and windows
  /// of `frames` (see `estimatedMemory`).
  static func decodeMemory(basePixels: Double, frames: Int, float32: Bool = false) -> Double {
    // A tile's decoded frames as float RGB on the CPU, before they're weighted in.
    let tileBuffer = Double(frames) * basePixels * 3 * 4
    // The decoded frames on their way there.
    let inFlight = Double(frames) * basePixels * 26.7
    let measuredTile: Double = 512 * 768
    // Measured without the per-frame terms: 13.67 GB in half precision, 25.76 GB in float32 (30.4 GB
    // less 4.5 GB fixed and 9 frames' 0.14 GB).
    let scaled: Double = float32 ? 25.76e9 : 13.67e9
    return 4.5e9 + scaled * basePixels / measuredTile + tileBuffer + inFlight
  }

  /// Added to every estimate's peak, for what the measurements didn't vary.
  static let safetyMargin = 0.5e9

  /// The memory a job may use: Metal's recommended working set for this device (what the GPU can
  /// keep resident without paging), or 70% of the physical memory without one. CPU-side buffers
  /// (the window's accumulator, the overlap's bytes) count against it too: Apple silicon's memory is
  /// one pool shared with the GPU's working set.
  static var memoryBudget: Double {
    if let device = MTLCreateSystemDefaultDevice() { return Double(device.recommendedMaxWorkingSetSize) }
    return 0.7 * Double(ProcessInfo.processInfo.physicalMemory)
  }

  /// Whether a job fits `budget` (`memoryBudget`); `holdsClip` for a clip upscale into History.
  static func fits(
    width: Int, height: Int, scale: KandinskyVSRSchedule.Scale, frames: Int, holdsClip: Bool = false,
    budget: Double = memoryBudget
  ) -> Bool {
    estimatedMemory(width: width, height: height, scale: scale, frames: frames, holdsClip: holdsClip).peak <= budget
  }

  /// The most frames a clip upscale into History (`holdsClip`) can have within `budget`; 0 when
  /// not even a frame fits.
  static func clipFrameLimit(
    width: Int, height: Int, scale: KandinskyVSRSchedule.Scale, budget: Double = memoryBudget
  ) -> Int {
    var low = 0, high = 100_000
    while low < high {
      let middle = (low + high + 1) / 2
      if fits(width: width, height: height, scale: scale, frames: middle, holdsClip: true, budget: budget) {
        low = middle
      } else {
        high = middle - 1
      }
    }
    return low
  }

  /// The most output pixels a frame may have within `budget`, for a clip of full 121-frame windows
  /// sharing up to 120 frames (the worst case), at the largest base tile: the sheet's limit, like
  /// ReCaVSR's `pixelLimit`.
  static func outputPixelLimit(budget: Double = memoryBudget) -> Int {
    let window = KandinskyVSRConfig.windowFrames
    let fixed = decodeMemory(basePixels: 512 * 768, frames: window) + safetyMargin
    // Per output pixel: the accumulator (121 frames of float RGB, the weight) and 120 overlap frames
    // of RGB bytes (the source frames are a quarter of that at ×2 and less above; counted at ×2).
    let perPixel = Double(window * 12 + 4) + Double(window - 1) * 3 * 1.25
    return max(0, Int((budget - fixed) / perPixel))
  }

  /// Estimated seconds for a job, from the measured times (M5 Max, Release, 512×768 base tiles,
  /// 121-frame windows: DiT 40–51 s a tile, decode about 36 s a tile, encode about 5 s and the
  /// networks' loading about 7 s a window): the DiT grows with its tokens (about linearly plus
  /// quadratically from attention: 6.8 s a tile at 16,896 tokens, 45 s at 47,616), the decoder and
  /// encoder with their frames and pixels.
  static func estimatedSeconds(width: Int, height: Int, scale: KandinskyVSRSchedule.Scale, frames: Int) -> Double {
    let g = KandinskyVSRSchedule.geometry(width: width, height: height, scale: scale)
    let windows = KandinskyVSRSchedule.windows(frames: frames)
    guard let first = windows.first else { return 0 }
    let tokens = Double(first.latentFrames * g.latentBase.width * g.latentBase.height)
    let dit = 1.04e-4 * tokens + 1.766e-8 * tokens * tokens
    let decode = 36 * Double(first.paddedCount) / 121 * Double(g.base.width * g.base.height) / (512 * 768)
    let encode = 5 * Double(first.paddedCount) / 121 * Double(g.padded.width * g.padded.height) / (768 * 512)
    return Double(windows.count) * (7 + encode + Double(g.tileCount) * (dit + decode + 1))
  }

  /// The DiT pass's networks.
  final class Denoiser {
    let upscaler: KandinskyVSRLatentUpscaler
    let transformer: KandinskyVSRTransformer

    init(upscaler: KandinskyVSRLatentUpscaler, transformer: KandinskyVSRTransformer) {
      self.upscaler = upscaler
      self.transformer = transformer
    }
  }

  /// Runs `body` with the weights a network is read from: the published checkpoint at `url`, or
  /// for 8-bit the 8-bit copy (`KandinskyVSRQuantizer`), open while `body` loads.
  func withWeights<R>(
    graph: DynamicGraph, _ url: URL, label: String, _ body: (KandinskyWeightSource) throws -> R
  ) throws -> R {
    guard files.weights == .eightBit else { return try body(ReCaVSRCheckpoint(url, label: label)) }
    var result: Result<R, Error> = .failure(KandinskyVSRFiles.Failure.missingEightBit)
    graph.openStore(files.eightBit.path, flags: .readOnly) { store in
      result = Result { try body(KandinskyVSRQuantizedSource(store: store)) }
    }
    return try result.get()
  }

  /// The encoder for this job's padded frames, taking `segment` frames per call after the first.
  func loadEncoder(graph: DynamicGraph, segment: Int) throws -> KandinskyVSRKVAE.Stream {
    let g = geometry
    return try withWeights(graph: graph, files.vae, label: "Kandinsky VSR KVAE") { source in
      try KandinskyVSRKVAE.encoder(
        graph: graph, source: source, height: g.padded.height, width: g.padded.width, half: encoderInHalf, segment: segment)
    }
  }

  /// The latent upscaler for the scale and the DiT, for windows of `latentFrames` latents.
  func loadDenoiser(graph: DynamicGraph, latentFrames: Int, workaround: Bool) throws -> Denoiser {
    let g = geometry
    let upscaler = try withWeights(graph: graph, files.latentUpscaler, label: "Kandinsky VSR latent upscaler") { source in
      try KandinskyVSRLatentUpscaler(
        graph: graph, source: source, scale: scale.tiling, frames: latentFrames, height: g.latentTile.height,
        width: g.latentTile.width)
    }
    let transformer = try withWeights(graph: graph, files.transformer, label: "Kandinsky VSR") { source in
      try ReCaVSRConfig.withAttentionWorkaround(workaround) {
        try KandinskyVSRTransformer(
          graph: graph, source: source, frames: latentFrames, height: g.latentBase.height, width: g.latentBase.width)
      }
    }
    return Denoiser(upscaler: upscaler, transformer: transformer)
  }

  /// The decoder for this job's tiles.
  func loadDecoder(graph: DynamicGraph, half: Bool) throws -> KandinskyVSRKVAE.Decoder {
    let g = geometry
    return try withWeights(graph: graph, files.vae, label: "Kandinsky VSR KVAE") { source in
      try KandinskyVSRKVAE.decoder(
        graph: graph, source: source, height: g.latentBase.height, width: g.latentBase.width, half: half)
    }
  }

  /// The encoder's segment length for a window of `frames` (`1 + 4k`) frames: the longest multiple
  /// of 4 up to `limit` that divides `frames − 1`, so one compiled model takes every segment after
  /// the first (frame 0).
  static func encoderSegment(frames: Int, limit: Int) -> Int {
    let rest = frames - 1
    guard rest > 0 else { return 4 }
    return Swift.stride(from: min(limit, rest) / 4 * 4, through: 4, by: -4).first { rest % $0 == 0 } ?? 4
  }

  /// Normal noise for tile `tile` of window `window`, `[count]` floats, from the job's seed: the
  /// same job reruns the same. (The reference seeds tile i with 42 + i on the run device's
  /// generator, which no other device reproduces; the checks feed its dumped noise.)
  static func noise(count: Int, seed: UInt64, window: Int, tile: Int) -> [Float] {
    var state = seed ^ (0x9e37_79b9_7f4a_7c15 &* UInt64(window + 1)) ^ (0xc2b2_ae3d_27d4_eb4f &* UInt64(tile + 1))
    func next() -> UInt64 {
      state &+= 0x9e37_79b9_7f4a_7c15
      var z = state
      z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
      z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
      return z ^ (z >> 31)
    }
    func uniform() -> Double { (Double(next() >> 11) + 0.5) / Double(1 << 53) }
    var values = [Float](repeating: 0, count: count)
    var i = 0
    while i < count {
      let r = (-2 * Foundation.log(uniform())).squareRoot()
      let theta = 2 * Double.pi * uniform()
      values[i] = Float(r * Foundation.cos(theta))
      if i + 1 < count { values[i + 1] = Float(r * Foundation.sin(theta)) }
      i += 2
    }
    return values
  }

  /// Upscales `count` frames, each read with `frame(i)` (in order) as RGB bytes at the source size,
  /// handing each to `output` as `[1, H', W', 3]` in [-1, 1], in order. `progress(phase, done,
  /// total)` counts tiles over all windows; returning false from `shouldContinue` cancels.
  /// `noise(window, tile)`, for the checks, replaces a tile's noise; `inspect` sees each window's
  /// finished bytes (`window_N`, `[frames, H', W', 3]`) and timings.
  func run(
    count: Int, frame: (Int) -> (pixels: [UInt8], width: Int, height: Int)?,
    progress: (Phase, Int, Int) -> Void, shouldContinue: () -> Bool,
    noise noiseOverride: ((Int, Int) -> [Float]?)? = nil,
    inspect: ((String, [UInt8], [Int]) -> Void)? = nil,
    timing: ((String, Double) -> Void)? = nil,
    passFinished: ((String) -> Void)? = nil,
    output: (Tensor<FloatType>) throws -> Void
  ) throws {
    precondition(width > 0 && height > 0 && count > 0)
    let g = geometry
    let windows = KandinskyVSRSchedule.windows(frames: count)
    let latentFrames = windows[0].latentFrames
    let total = Self.work(frames: count, width: width, height: height, scale: scale)
    let graph = DynamicGraph()
    let s = scale.tiling
    let C = KandinskyVSRConfig.latentChannels
    let Hp = g.padded.height, Wp = g.padded.width
    let outH = Hp * s, outW = Wp * s
    let cropH = g.output.height, cropW = g.output.width
    let baseH = g.base.height, baseW = g.base.width
    let window2D: [Float] = {
      let rows = KandinskyVSRSchedule.hann(baseH), columns = KandinskyVSRSchedule.hann(baseW)
      return rows.flatMap { r in columns.map { r * $0 } }
    }()
    var workaround = attentionWorkaround
    var decoderHalf = decoderInHalf
    var breakDecode = breaksFirstDecode
    // Stage timings, named by window ("w0 dit").
    var timedWindow: Int?
    func time<R>(_ name: String, _ body: () throws -> R) rethrows -> R {
      let started = Date()
      let result = try body()
      timing?(timedWindow.map { "w\($0) \(name)" } ?? name, Date().timeIntervalSince(started))
      return result
    }

    try graph.withNoGrad {
      // Whatever ends the job (finished, cancelled, a broken tile, an unreadable frame), its
      // networks' memory goes back.
      defer {
        graph.garbageCollect()
        DynamicGraph.vacuum()
      }
      try KandinskyVSRConfig.verify(in: files.root)
      var done = 0
      // `.loading` only while a pass's networks load.
      func loading<R>(_ body: () throws -> R) rethrows -> R {
        progress(.loading, done, total)
        defer { progress(.upscaling, done, total) }
        return try body()
      }
      // The source frames prepared (enlarged, padded bytes), kept while a later window needs them.
      var prepared: [Int: [UInt8]] = [:]
      var nextToRead = 0
      func preparedFrame(_ index: Int) throws -> [UInt8] {
        while nextToRead <= index {
          guard let rgb = frame(nextToRead), rgb.pixels.count == rgb.width * rgb.height * 3,
                rgb.width == width, rgb.height == height
          else { throw Failure.badFrame }
          var pixels = rgb.pixels
          if scale == .twoAndAQuarter {
            pixels = KandinskyVSRSchedule.bilinear(
              pixels, width: width, height: height, outputWidth: g.enlarged.width, outputHeight: g.enlarged.height)
          }
          prepared[nextToRead] = Self.pad(pixels, width: g.enlarged.width, height: g.enlarged.height, to: g.padded, mode: g.padMode)
          nextToRead += 1
        }
        guard let pixels = prepared[index] else { throw Failure.badFrame }
        return pixels
      }
      // Lets a pass's networks go: the graph's freed buffers and MPSGraph's compiled executables
      // (which keep buffers of their own) both.
      func release() {
        graph.garbageCollect()
        DynamicGraph.vacuum()
      }
      // Frames some window has finished but a later one still covers: the weighted sums so far.
      // Kept as each window's bytes and weight, not a float sum: 4 times smaller (the overlap can be
      // nearly a whole window), and summed in the same order when the frame is handed out.
      var pending: [Int: [(weight: Float, bytes: [UInt8])]] = [:]
      var emitted = 0
      let lh = Hp / 16, lw = Wp / 16
      let th = g.latentTile.height, tw = g.latentTile.width
      let latentSize = g.latentBase.height * g.latentBase.width * C

      for (w, window) in windows.enumerated() {
        timedWindow = w
        let P = window.paddedCount
        // Pass 1, the encoder alone: the window's latent.
        var latent = [Float]()
        latent.reserveCapacity(latentFrames * lh * lw * C)
        try time("encode") {
          let segment = Self.encoderSegment(frames: P, limit: encoderSegmentLimit)
          let encoder = try time("load encoder") { try loading { try loadEncoder(graph: graph, segment: segment) } }
          var firstSegment = true
          for frames in KandinskyVSRKVAE.encoderSegments(frames: P, segment: segment) {
            guard shouldContinue() else { throw CancellationError() }
            var input = Tensor<Float>(.CPU, .NHWC(frames.count, Hp, Wp, 3))
            let plane = Hp * Wp * 3
            for (i, f) in frames.enumerated() {
              let bytes = try preparedFrame(window.frame(f))
              input.withUnsafeMutableBytes { raw in
                let out = raw.bindMemory(to: Float.self)
                for j in 0..<plane { out[i * plane + j] = Float(bytes[j]) / 128 - 1 }
              }
            }
            let segmentStarted = Date()
            let (mean, _) = encoder(graph.variable(input.toGPU(0)))
            latent += mean.rawValue.toCPU().withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            timing?(
              "w\(w) encode \(firstSegment ? "first segment" : "later segments")", Date().timeIntervalSince(segmentStarted))
            firstSegment = false
          }
          passFinished?("w\(w) encode (segments of \(segment))")
        }
        release()
        done += 1
        progress(.upscaling, done, total)
        // Frames no later window needs any more.
        let keepFrom = w + 1 < windows.count ? windows[w + 1].start : count
        prepared = prepared.filter { $0.key >= keepFrom }

        // Pass 2, the latent upscaler and the DiT: every tile's x0, kept on the CPU (12 MB a tile
        // at 512×768).
        var x0s: [[Float]] = []
        try time("dit pass") {
          let denoiser = try time("load denoiser") {
            try loading { try loadDenoiser(graph: graph, latentFrames: latentFrames, workaround: workaround) }
          }
          var tile = 0
          for top in g.tops {
            for left in g.lefts {
              guard shouldContinue() else { throw CancellationError() }
              // The tile's source latent.
              var cut = [Float](repeating: 0, count: latentFrames * th * tw * C)
              let (lt, ll) = (top / 16, left / 16)
              for t in 0..<latentFrames {
                for y in 0..<th {
                  let source = ((t * lh + lt + y) * lw + ll) * C
                  let destination = (t * th + y) * tw * C
                  for i in 0..<(tw * C) { cut[destination + i] = latent[source + i] }
                }
              }
              let lq = time("latent upscaler") {
                denoiser.upscaler(graph.variable(KandinskyVSRTransformer.tensor(cut, [latentFrames, th, tw, C]).toGPU(0)))
              }
              let tokens = denoiser.transformer.tokens
              let epsilon = noiseOverride?(w, tile) ?? Self.noise(count: tokens * C, seed: seed, window: w, tile: tile)
              precondition(epsilon.count == tokens * C)
              let start =
                KandinskyVSRConfig.signalScale * lq.reshaped(.WC(tokens, C))
                  + KandinskyVSRConfig.noiseScale
                  * graph.variable(KandinskyVSRTransformer.tensor(epsilon, [tokens, C]).toGPU(0))
              var x0: DynamicGraph.Tensor<Float>?
              while x0 == nil {
                x0 = try time("dit") {
                  try ReCaVSRConfig.withAttentionWorkaround(workaround) {
                    var x = start
                    for call in KandinskyPiFlow.calls.indices {
                      let v = denoiser.transformer.velocity(x, call: call)
                      if KandinskyVSRTransformer.looksBroken(v) {
                        // MFA's fast path gave a broken velocity: this tile again with the
                        // workaround on, and the job keeps it on.
                        guard !workaround else { throw Failure.nonFinite }
                        workaround = true
                        return nil
                      }
                      x = denoiser.transformer.policy(x, velocity: v, call: call)
                    }
                    return x
                  }
                }
              }
              x0s.append(x0!.rawValue.toCPU().withUnsafeBytes { Array($0.bindMemory(to: Float.self)) })
              graph.garbageCollect()
              tile += 1
              done += Self.ditUnits
              progress(.upscaling, done, total)
            }
          }
          passFinished?("w\(w) dit")
        }
        release()

        // Pass 3, the decoder alone: every tile a latent at a time (frame 0 alone, then 4 per
        // latent), cut to bytes as `decode_latent_to_uint8` and weighted into the window.
        var accumulator = [Float](repeating: 0, count: P * outH * outW * 3)
        var weights = [Float](repeating: 0, count: outH * outW)
        try time("decode pass") {
          var decoder: KandinskyVSRKVAE.Decoder? = try time("load decoder") {
            try loading { try loadDecoder(graph: graph, half: decoderHalf) }
          }
          var tile = 0
          for top in g.tops {
            for left in g.lefts {
              guard shouldContinue() else { throw CancellationError() }
              var frames: [Float] = []
              while true {
                guard let active = decoder else { throw Failure.nonFinite }
                frames = time("decode") {
                  active.reset()
                  var out: [Float] = []
                  out.reserveCapacity(P * baseH * baseW * 3)
                  for t in 0..<latentFrames {
                    let z = x0s[tile][(t * latentSize)..<((t + 1) * latentSize)].map { $0 / KandinskyVSRConfig.vaeScale }
                    out += active(
                      graph.variable(
                        KandinskyVSRTransformer.tensor(z, [1, g.latentBase.height, g.latentBase.width, C]).toGPU(0))
                    ).pixels
                  }
                  return out
                }
                // MPSGraph's compiled executables keep their own buffers (about 4 GB for the
                // decoder's segments at 512×768); dropped after each tile, recompiled cheaply.
                release()
                var broken = frames.contains { !$0.isFinite }
                if breakDecode {
                  broken = true
                  breakDecode = false
                }
                if !broken { break }
                // Infinities or NaN from the decoder are a half-precision overflow: this tile
                // again with the decoder in float32, and the job keeps it.
                guard decoderHalf else { throw Failure.nonFinite }
                // The float32 decoder's pass needs more memory: refused rather than swapping.
                guard Self.estimatedMemory(
                  width: width, height: height, scale: scale, frames: count, decoderInFloat32: true, holdsClip: holdsClip
                ).peak <= Self.memoryBudget
                else { throw Failure.fullPrecisionTooLarge }
                decoderHalf = false
                passFinished?("w\(w) decoder falls back to float32")
                // The half-precision decoder goes before the float32 one loads.
                decoder = nil
                release()
                decoder = try time("load decoder") { try loading { try loadDecoder(graph: graph, half: false) } }
              }
              try time("stitch") {
                guard frames.count == P * baseH * baseW * 3 else { throw Failure.nonFinite }
                let (oy, ox) = (top * s, left * s)
                for y in 0..<baseH {
                  for x in 0..<baseW { weights[(oy + y) * outW + ox + x] += window2D[y * baseW + x] }
                }
                for f in 0..<P {
                  for y in 0..<baseH {
                    let row = ((f * outH + oy + y) * outW + ox) * 3
                    let source = (f * baseH + y) * baseW * 3
                    for x in 0..<baseW {
                      let weight = window2D[y * baseW + x]
                      for c in 0..<3 {
                        let value = min(max((frames[source + x * 3 + c] + 1) * 128 / 255, 0), 1) * 255
                        accumulator[row + x * 3 + c] += value.rounded(.towardZero) * weight
                      }
                    }
                  }
                }
              }
              tile += 1
              done += Self.decodeUnits
              progress(.upscaling, done, total)
            }
          }
          passFinished?("w\(w) decode")
        }
        release()

        // The window's frames: normalized, cut to bytes, cropped; then crossfaded into `pending`.
        let finishStarted = Date()
        let crop = cropH * cropW * 3
        var windowBytes = inspect == nil ? [] : [UInt8](repeating: 0, count: window.count * crop)
        for i in 0..<window.count {
          let f = window.start + i
          let weight = KandinskyVSRSchedule.blend(frame: f, windows: windows).first { $0.window == w }?.weight ?? 0
          var bytes = [UInt8](repeating: 0, count: crop)
          for y in 0..<cropH {
            for x in 0..<cropW {
              let norm = max(weights[y * outW + x], 1e-6)
              for c in 0..<3 {
                let value = min(max(accumulator[((i * outH + y) * outW + x) * 3 + c] / norm, 0), 255).rounded(.towardZero)
                bytes[(y * cropW + x) * 3 + c] = UInt8(value)
              }
            }
          }
          if inspect != nil { windowBytes.replaceSubrange((i * crop)..<((i + 1) * crop), with: bytes) }
          pending[f, default: []].append((weight, bytes))
        }
        inspect?("window_\(w)", windowBytes, [window.count, cropH, cropW, 3])
        accumulator = []
        timing?("w\(w) finish", Date().timeIntervalSince(finishStarted))
        let emitStarted = Date()
        // Hand out every frame no later window covers.
        for f in KandinskyVSRSchedule.finished(after: w, windows: windows, frames: count) {
          guard let parts = pending.removeValue(forKey: f) else { continue }
          var tensor = Tensor<FloatType>(.CPU, .NHWC(1, cropH, cropW, 3))
          tensor.withUnsafeMutableBytes { raw in
            let out = raw.bindMemory(to: FloatType.self)
            for i in 0..<crop {
              var sum: Float = 0
              for part in parts { sum += part.weight * Float(part.bytes[i]) }
              out[i] = FloatType(sum / 255 * 2 - 1)
            }
          }
          try output(tensor)
          emitted += 1
        }
        timing?("w\(w) emit (with the caller's output)", Date().timeIntervalSince(emitStarted))
        release()
        // Memory at rest between windows: what this window still keeps (its overlap's bytes, the
        // source frames the next window reads) and anything left behind.
        passFinished?("w\(w) end")
      }
      precondition(emitted == count)
    }
  }

  /// `pixels` (`width` × `height` RGB) padded at the bottom and right to `size` (`_pad_bottom_right`).
  static func pad(
    _ pixels: [UInt8], width: Int, height: Int, to size: KandinskyVSRSchedule.Size, mode: KandinskyVSRSchedule.PadMode?
  ) -> [UInt8] {
    guard let mode, size.width != width || size.height != height else { return pixels }
    var out = [UInt8](repeating: 0, count: size.width * size.height * 3)
    for y in 0..<size.height {
      let sy = KandinskyVSRSchedule.sourceIndex(y, length: height, mode: mode)
      for x in 0..<size.width {
        let sx = KandinskyVSRSchedule.sourceIndex(x, length: width, mode: mode)
        for c in 0..<3 { out[(y * size.width + x) * 3 + c] = pixels[(sy * width + sx) * 3 + c] }
      }
    }
    return out
  }
}
