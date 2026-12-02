import CoreGraphics
@preconcurrency import Diffusion
import Foundation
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
/// The DiT starts on MFA attention's fast path; a tile whose velocity or decoded pixels come out
/// broken (`KandinskyVSRTransformer.looksBroken`, or non-finite pixels) is redone with the
/// workaround on, and the job keeps it on.
///
/// Every network stays loaded for the job (about 8 GB of weights): the encoder, the latent upscaler
/// for the scale, the DiT and the decoder, each built for the job's shapes.
///
/// Runs on the calling thread; call it on the engine's queue.
nonisolated struct KandinskyVSRUpscaler {
  enum Phase {
    case loading, upscaling
  }

  enum Failure: LocalizedError {
    case nonFinite, badFrame

    var errorDescription: String? {
      switch self {
      case .nonFinite: "Kandinsky VSR's network overflowed on this clip."
      case .badFrame: "Couldn't read a frame of the clip."
      }
    }
  }

  var files: KandinskyVSRFiles
  /// The source's frame size.
  var width: Int
  var height: Int
  var scale: KandinskyVSRSchedule.Scale
  var seed: UInt64 = 0
  /// Start with MFA attention's Neural Accelerator path off (the fallback turns it on anyway).
  var attentionWorkaround = KandinskyVSRTransformer.attentionWorkaroundByDefault
  var encoderInHalf = KandinskyVSRKVAE.encoderInHalfByDefault
  var decoderInHalf = KandinskyVSRKVAE.decoderInHalfByDefault

  var geometry: KandinskyVSRSchedule.Geometry { KandinskyVSRSchedule.geometry(width: width, height: height, scale: scale) }

  /// The result's frame size.
  static func outputSize(width: Int, height: Int, scale: KandinskyVSRSchedule.Scale) -> (width: Int, height: Int) {
    let size = KandinskyVSRSchedule.outputSize(width: width, height: height, scale: scale)
    return (size.width, size.height)
  }

  /// Tiles per window times windows: the units `progress` counts.
  static func work(frames: Int, width: Int, height: Int, scale: KandinskyVSRSchedule.Scale) -> Int {
    KandinskyVSRSchedule.windows(frames: frames).count * KandinskyVSRSchedule.geometry(width: width, height: height, scale: scale).tileCount
  }

  /// The networks for a job.
  final class Models {
    let encoder: KandinskyVSRKVAE.Stream
    let upscaler: KandinskyVSRLatentUpscaler
    let transformer: KandinskyVSRTransformer
    let decoder: KandinskyVSRKVAE.Stream

    init(
      encoder: KandinskyVSRKVAE.Stream, upscaler: KandinskyVSRLatentUpscaler, transformer: KandinskyVSRTransformer,
      decoder: KandinskyVSRKVAE.Stream
    ) {
      self.encoder = encoder
      self.upscaler = upscaler
      self.transformer = transformer
      self.decoder = decoder
    }
  }

  /// Loads every network for windows of `latentFrames` latents at this job's geometry.
  func load(graph: DynamicGraph, latentFrames: Int) throws -> Models {
    try KandinskyVSRConfig.verify(in: files.root)
    let g = geometry
    let vae = try ReCaVSRCheckpoint(files.vae, label: "Kandinsky VSR KVAE")
    let encoder = try KandinskyVSRKVAE.encoder(
      graph: graph, source: vae, height: g.padded.height, width: g.padded.width, half: encoderInHalf)
    graph.garbageCollect()
    let upscaler = try KandinskyVSRLatentUpscaler(
      graph: graph, source: ReCaVSRCheckpoint(files.latentUpscaler, label: "Kandinsky VSR latent upscaler"), scale: scale.tiling,
      frames: latentFrames, height: g.latentTile.height, width: g.latentTile.width)
    graph.garbageCollect()
    let transformer = try ReCaVSRConfig.withAttentionWorkaround(attentionWorkaround) {
      try KandinskyVSRTransformer(
        graph: graph, source: ReCaVSRCheckpoint(files.transformer, label: "Kandinsky VSR"), frames: latentFrames,
        height: g.latentBase.height, width: g.latentBase.width)
    }
    graph.garbageCollect()
    let decoder = try KandinskyVSRKVAE.decoder(
      graph: graph, source: vae, height: g.latentBase.height, width: g.latentBase.width, half: decoderInHalf)
    graph.garbageCollect()
    return Models(encoder: encoder, upscaler: upscaler, transformer: transformer, decoder: decoder)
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
    output: (Tensor<FloatType>) throws -> Void
  ) throws {
    precondition(width > 0 && height > 0 && count > 0)
    let g = geometry
    let windows = KandinskyVSRSchedule.windows(frames: count)
    let latentFrames = windows[0].latentFrames
    let total = windows.count * g.tileCount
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
    // Stage timings, named by window ("w0 dit").
    var timedWindow: Int?
    func time<R>(_ name: String, _ body: () throws -> R) rethrows -> R {
      let started = Date()
      let result = try body()
      timing?(timedWindow.map { "w\($0) \(name)" } ?? name, Date().timeIntervalSince(started))
      return result
    }

    try graph.withNoGrad {
      progress(.loading, 0, total)
      let models = try time("load") { try load(graph: graph, latentFrames: latentFrames) }
      progress(.upscaling, 0, total)
      var done = 0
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
      // Frames some window has finished but a later one still covers: the weighted sums so far.
      var pending: [Int: [Float]] = [:]
      var emitted = 0

      for (w, window) in windows.enumerated() {
        timedWindow = w
        let P = window.paddedCount
        // Encode the window, a segment at a time.
        models.encoder.reset()
        var latent = [Float]()
        let latentPlane = (Hp / 16) * (Wp / 16) * C
        latent.reserveCapacity(latentFrames * latentPlane)
        try time("encode") {
          for segment in KandinskyVSRKVAE.encoderSegments(frames: P) {
            guard shouldContinue() else { throw CancellationError() }
            var input = Tensor<Float>(.CPU, .NHWC(segment.count, Hp, Wp, 3))
            let plane = Hp * Wp * 3
            for (i, f) in segment.enumerated() {
              let bytes = try preparedFrame(window.frame(f))
              input.withUnsafeMutableBytes { raw in
                let out = raw.bindMemory(to: Float.self)
                for j in 0..<plane { out[i * plane + j] = Float(bytes[j]) / 128 - 1 }
              }
            }
            let (mean, _) = models.encoder(graph.variable(input.toGPU(0)))
            latent += mean.rawValue.toCPU().withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
          }
        }
        // Frames no later window needs any more.
        let keepFrom = w + 1 < windows.count ? windows[w + 1].start : count
        prepared = prepared.filter { $0.key >= keepFrom }
        graph.garbageCollect()
        DynamicGraph.vacuum()

        // Each tile: upscale, denoise, decode, weight into the window.
        var accumulator = [Float](repeating: 0, count: P * outH * outW * 3)
        var weights = [Float](repeating: 0, count: outH * outW)
        let lh = Hp / 16, lw = Wp / 16
        let th = g.latentTile.height, tw = g.latentTile.width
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
            var frames: [Float] = []
            var attempt = 0
            while true {
              let lq = time("latent upscaler") {
                models.upscaler(graph.variable(KandinskyVSRTransformer.tensor(cut, [latentFrames, th, tw, C]).toGPU(0)))
              }
              let tokens = models.transformer.tokens
              let epsilon = noiseOverride?(w, tile) ?? Self.noise(count: tokens * C, seed: seed, window: w, tile: tile)
              precondition(epsilon.count == tokens * C)
              let start =
                KandinskyVSRConfig.signalScale * lq.reshaped(.WC(tokens, C))
                  + KandinskyVSRConfig.noiseScale
                  * graph.variable(KandinskyVSRTransformer.tensor(epsilon, [tokens, C]).toGPU(0))
              var broken = false
              let x0 = try time("dit") {
                try ReCaVSRConfig.withAttentionWorkaround(workaround) {
                  var x = start
                  for call in KandinskyPiFlow.calls.indices {
                    let v = models.transformer.velocity(x, call: call)
                    if KandinskyVSRTransformer.looksBroken(v) {
                      broken = true
                      return x
                    }
                    x = models.transformer.policy(x, velocity: v, call: call)
                  }
                  return x
                }
              }
              if !broken {
                // Decode a latent at a time: frame 0 alone, then 4 per latent.
                frames = time("decode") {
                  models.decoder.reset()
                  var out: [Float] = []
                  out.reserveCapacity(P * baseH * baseW * 3)
                  let latentSize = g.latentBase.height * g.latentBase.width * C
                  let x0Values = x0.rawValue.toCPU().withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
                  for t in 0..<latentFrames {
                    let z = x0Values[(t * latentSize)..<((t + 1) * latentSize)].map { $0 / KandinskyVSRConfig.vaeScale }
                    let (decoded, _) = models.decoder(
                      graph.variable(
                        KandinskyVSRTransformer.tensor(z, [1, g.latentBase.height, g.latentBase.width, C]).toGPU(0)))
                    out += decoded.rawValue.toCPU().withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
                  }
                  return out
                }
                broken = frames.contains { !$0.isFinite }
              }
              graph.garbageCollect()
              // MPSGraph's compiled executables keep their own buffers (about 4 GB for the
              // decoder's segments at 512×768); dropped after each tile, recompiled cheaply.
              DynamicGraph.vacuum()
              if !broken { break }
              guard !workaround, attempt == 0 else { throw Failure.nonFinite }
              workaround = true
              attempt += 1
            }
            // `decode_latent_to_uint8`: trunc(clamp((y + 1)·128/255, 0, 1)·255), then the Hann weight.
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
            done += 1
            progress(.upscaling, done, total)
          }
        }

        // The window's frames: normalized, cut to bytes, cropped; then crossfaded into `pending`.
        let finishStarted = Date()
        let crop = cropH * cropW * 3
        var windowBytes = inspect == nil ? [] : [UInt8](repeating: 0, count: window.count * crop)
        for i in 0..<window.count {
          let f = window.start + i
          let weight = KandinskyVSRSchedule.blend(frame: f, windows: windows).first { $0.window == w }?.weight ?? 0
          var sum = pending[f] ?? [Float](repeating: 0, count: crop)
          for y in 0..<cropH {
            for x in 0..<cropW {
              let norm = max(weights[y * outW + x], 1e-6)
              for c in 0..<3 {
                let value = min(max(accumulator[((i * outH + y) * outW + x) * 3 + c] / norm, 0), 255).rounded(.towardZero)
                sum[(y * cropW + x) * 3 + c] += weight * value
                if inspect != nil { windowBytes[i * crop + (y * cropW + x) * 3 + c] = UInt8(value) }
              }
            }
          }
          pending[f] = sum
        }
        inspect?("window_\(w)", windowBytes, [window.count, cropH, cropW, 3])
        accumulator = []
        timing?("w\(w) finish", Date().timeIntervalSince(finishStarted))
        let emitStarted = Date()
        // Hand out every frame no later window covers.
        for f in KandinskyVSRSchedule.finished(after: w, windows: windows, frames: count) {
          guard let sum = pending.removeValue(forKey: f) else { continue }
          var tensor = Tensor<FloatType>(.CPU, .NHWC(1, cropH, cropW, 3))
          tensor.withUnsafeMutableBytes { raw in
            let out = raw.bindMemory(to: FloatType.self)
            for i in 0..<crop { out[i] = FloatType(sum[i] / 255 * 2 - 1) }
          }
          try output(tensor)
          emitted += 1
        }
        timing?("w\(w) emit (with the caller's output)", Date().timeIntervalSince(emitStarted))
        graph.garbageCollect()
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

extension KandinskyVSRUpscaler: StreamingVideoUpscaler {
  func stream(
    count: Int, frame: (Int) -> CGImage?, shouldContinue: () -> Bool, output: (Tensor<FloatType>) throws -> Void
  ) throws {
    try run(
      count: count, frame: { frame($0).flatMap(FlashVSRImages.rgb) }, progress: { _, _, _ in }, shouldContinue: shouldContinue,
      output: output)
  }
}
