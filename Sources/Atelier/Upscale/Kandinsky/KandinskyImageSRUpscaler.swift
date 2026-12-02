import CoreGraphics
@preconcurrency import Diffusion
import Foundation
@preconcurrency import NNC

/// Upscales (or at 1× enhances) an image with Kandinsky ImageSR 2.0, tile by tile as the reference
/// pipeline does (pipeline.py `__call__`, `_infer_tiles`): the source padded and cut into tiles
/// (`KandinskyImageSRTiling`), each enlarged to 1024 × 1024 with PyTorch's bicubic, encoded
/// (`KandinskyImageSRVAE`), corrected in one step by the DiT (`x0 = lq − t·v`,
/// `KandinskyImageSRTransformer`), decoded, and blended into a float32 accumulator on the CPU with
/// its boundary-aware Hann window; the sums divided by the weights and cropped to the source's size
/// times the scale.
///
/// It runs in three passes over the tiles, encoder, DiT, decoder, each network loaded for its pass
/// and let go after (the latents between them are 1 MB a tile, on the CPU), so the encoder's and
/// the decoder's activations (1.6 GB each at 1024², float32 scores over 16,384 positions) never
/// sit beside the DiT's weights. The result is the same as tile by tile: every tile goes through
/// the same computations. Measured on a 48 GB M5 Max, Release, 1024² at 4× (25 tiles,
/// 2026-12-01): tile by tile with everything loaded peaked at 16.2 GB at full precision; see
/// `ImageUpscale.kandinskyImagePixelLimit` for this way's numbers.
///
/// Images with alpha are flattened over black first (`FlashVSRImages.rgb`, as Atelier's other
/// upscalers take them); the reference drops alpha instead (`convert("RGB")`), which differs only
/// where the image is transparent.
///
/// Runs on the calling thread; call it on the engine's queue.
nonisolated struct KandinskyImageSRUpscaler {
  enum Phase {
    case loading, encoding, upscaling, decoding
  }

  enum Failure: LocalizedError {
    case badSettings(scale: Int, creativity: Int)

    var errorDescription: String? {
      switch self {
      case .badSettings(let scale, let creativity):
        "Kandinsky ImageSR can't run at \(scale)× with creativity \(creativity)."
      }
    }
  }

  var files: KandinskyImageSRFiles
  /// 1, 2 or 4.
  var scale: Int
  /// 0…8 (`KandinskyImageSRConfig.creativityTimesteps`).
  var creativity: Int = KandinskyImageSRConfig.defaultCreativity
  /// Whether the run starts with MFA attention's Neural Accelerator path off
  /// (`ReCaVSRConfig.withAttentionWorkaround`). A run that starts with it on turns it off by
  /// itself when a tile comes out broken (`run`'s `fallback`).
  var attentionWorkaround = KandinskyImageSRUpscaler.attentionWorkaroundByDefault
  /// Tiles whose velocity is taken as broken on their first try, so checks can see the fallback
  /// work (`--kandinsky-image-check --inject-nonfinite`). Empty in the app.
  var injectNonFinite: Set<Int> = []

  /// Whether runs start with the Neural Accelerator path off. They don't: on an M5 Max
  /// (2026-12-01) that path ran this DiT at about 2.5 s a tile against 3.7 s, with no zeros or NaN
  /// (ReCaVSR's DiT got zeros from it), about 3× further from the float32 reference than the
  /// plain kernels (worst block 6.4e-3 relative L2 against 3.0e-3; finished images 50 dB against
  /// 68 dB, both well above the bf16 reference's own 41–47 dB). A tile whose velocity or decoded
  /// pixels come out non-finite, or whose velocity is mostly exact zeros (ReCaVSR's symptom), is
  /// run again with the path off, and the rest of the job keeps it off.
  static let attentionWorkaroundByDefault = false

  /// Loaded networks, which a run can be handed so consecutive runs share one load (checks). The
  /// VAE is only its converted weights: each run builds the encoder and the decoder for its own
  /// passes. Without a `transformer`, a run loads the DiT for its DiT pass and lets it go before
  /// decoding, which is what the app does.
  final class Models {
    let graph: DynamicGraph
    let vae: KandinskyImageSRVAE
    let transformer: KandinskyImageSRTransformer?

    init(graph: DynamicGraph, vae: KandinskyImageSRVAE, transformer: KandinskyImageSRTransformer?) {
      self.graph = graph
      self.vae = vae
      self.transformer = transformer
    }
  }

  /// The VAE's weights and, with `transformer`, the DiT from `files`, after checking that the files
  /// its weights read are there and its configs describe the bundle Atelier supports.
  static func load(_ files: KandinskyImageSRFiles, transformer: Bool = true) throws -> Models {
    if let failure = KandinskyImageSRFiles.missing(files.weights, in: files.root) { throw failure }
    try KandinskyImageSRConfig.verify(in: files.root)
    let graph = DynamicGraph()
    return try graph.withNoGrad {
      let vae = try KandinskyImageSRVAE(graph: graph, vae: files.vae)
      let dit = transformer ? try loadTransformer(files, graph: graph) : nil
      graph.garbageCollect()
      return Models(graph: graph, vae: vae, transformer: dit)
    }
  }

  /// The DiT from `files`: the published checkpoint, or for 8-bit the 8-bit copy
  /// (`KandinskyImageSRQuantizer`), whose matrices stay 8-bit in memory.
  static func loadTransformer(_ files: KandinskyImageSRFiles, graph: DynamicGraph) throws -> KandinskyImageSRTransformer {
    switch files.weights {
    case .full:
      return try KandinskyImageSRTransformer(
        graph: graph, source: ReCaVSRCheckpoint(files.transformer, label: "Kandinsky ImageSR"))
    case .eightBit:
      var result: Result<KandinskyImageSRTransformer, Error> = .failure(KandinskyImageSRFiles.Failure.missingEightBit)
      graph.openStore(files.eightBitTransformer.path, flags: .readOnly) { store in
        result = Result { try KandinskyImageSRTransformer(graph: graph, source: KandinskyImageSRQuantizedSource(store: store)) }
      }
      return try result.get()
    }
  }

  /// `image` upscaled, `[1, height·scale, width·scale, 3]` in −1…1 (alpha flattened).
  /// `progress(phase, done, total)` counts each pass's tiles; returning false from
  /// `shouldContinue` cancels between tiles. `models` skips loading what it has. `fallback(tile,
  /// what)` hears when a tile is run again with the Neural Accelerator path off (once a job).
  /// `inspect` sees each tile's `tile_N.lq`, `tile_N.x0` and `tile_N.decoded` (`[1, H, W, C]`, the
  /// decoded tile clamped to 0…1) and the finished `image` in 0…1, on the CPU.
  func run(
    image: CGImage, models: Models? = nil, progress: (Phase, Int, Int) -> Void, shouldContinue: () -> Bool,
    fallback: ((Int, String) -> Void)? = nil, inspect: ((String, Tensor<Float>) -> Void)? = nil
  ) throws -> Tensor<FloatType> {
    guard let timestep = KandinskyImageSRConfig.timestep(scale: scale, creativity: creativity),
          let index = KandinskyImageSRConfig.timestepIndex(timestep)
    else { throw Failure.badSettings(scale: scale, creativity: creativity) }
    guard let rgb = FlashVSRImages.rgb(image), rgb.width > 0, rgb.height > 0,
          rgb.pixels.count == rgb.width * rgb.height * 3
    else { throw ProjectError.badImage }
    let width = rgb.width, height = rgb.height
    let tiles = KandinskyImageSRTiling.tiles(width: width, height: height, scale: scale)
    progress(.loading, 0, tiles.count)
    let models = try models ?? Self.load(files, transformer: false)
    let graph = models.graph
    var workaround = attentionWorkaround
    func reportFallback(_ tile: Int, _ what: String) {
      Log.once(
        Log.engine, site: "Kandinsky ImageSR attention fallback",
        "tile \(tile)'s \(what) came out broken; running on with MFA's Neural Accelerators off")
      fallback?(tile, what)
    }

    return try graph.withNoGrad {
      // Encoder pass: each tile's latent, on the CPU.
      var latents = try ReCaVSRConfig.withAttentionWorkaround(workaround) {
        try encode(
          rgb, tiles: tiles, vae: models.vae, graph: graph, progress: progress, shouldContinue: shouldContinue,
          inspect: inspect)
      }

      // DiT pass: each latent replaced by its x0.
      do {
        if models.transformer == nil { progress(.loading, 0, tiles.count) }
        let transformer = try models.transformer ?? Self.loadTransformer(files, graph: graph)
        for i in tiles.indices {
          guard shouldContinue() else { throw CancellationError() }
          let lq = graph.variable(latents[i].toGPU(0))
          var x0: DynamicGraph.Tensor<Float>?
          while x0 == nil {
            let v = try ReCaVSRConfig.withAttentionWorkaround(workaround) {
              try transformer.velocity(lq, timestepIndex: index)
            }
            if Self.isBroken(velocity: v.rawValue.toCPU()) || (!workaround && injectNonFinite.contains(i)) {
              guard !workaround else { throw KandinskyImageSRTransformer.Failure.nonFinite }
              workaround = true
              reportFallback(i, "velocity")
              continue
            }
            x0 = lq - Float(timestep) * v
          }
          latents[i] = x0!.rawValue.toCPU()
          inspect?("tile_\(i).x0", latents[i])
          graph.garbageCollect()
          progress(.upscaling, i + 1, tiles.count)
        }
      }
      graph.garbageCollect()

      // Decoder pass: (clamp(x, −1, 1) + 1) / 2 weighted into the accumulator (`_decode`,
      // `boundary_aware_window`).
      let padded = KandinskyImageSRTiling.paddedSize(width: width, height: height, scale: scale)
      let size = KandinskyImageSRConfig.tileSize
      let outWidth = padded.width * scale, outHeight = padded.height * scale
      let plane = outHeight * outWidth
      var accumulator = [Float](repeating: 0, count: 3 * plane)
      var weights = [Float](repeating: 0, count: plane)
      var windows: [[Bool]: [Float]] = [:]
      do {
        let decoder = try models.vae.decoder()
        for (i, tile) in tiles.enumerated() {
          guard shouldContinue() else { throw CancellationError() }
          let x0 = graph.variable(latents[i].toGPU(0))
          var decoded: Tensor<Float>?
          while decoded == nil {
            let made = ReCaVSRConfig.withAttentionWorkaround(workaround) { decoder.decode(x0).rawValue.toCPU() }
            if !Self.isFinite(made) {
              guard !workaround else { throw KandinskyImageSRTransformer.Failure.nonFinite }
              workaround = true
              reportFallback(i, "decoded pixels")
              continue
            }
            decoded = made
          }
          let key = [tile.isTop, tile.isBottom, tile.isLeft, tile.isRight]
          let window = windows[key] ?? KandinskyImageSRTiling.window(size: size, for: tile)
          windows[key] = window
          var clamped = inspect == nil ? nil : Tensor<Float>(.CPU, .NHWC(1, size, size, 3))
          decoded!.withUnsafeBytes { raw in
            let values = raw.bindMemory(to: Float.self)
            let top = tile.top * scale, left = tile.left * scale
            for y in 0..<size {
              for x in 0..<size {
                let w = window[y * size + x]
                let o = (top + y) * outWidth + left + x
                weights[o] += w
                for c in 0..<3 {
                  let value = (min(max(values[(y * size + x) * 3 + c], -1), 1) + 1) / 2
                  accumulator[c * plane + o] += value * w
                }
              }
            }
            clamped?.withUnsafeMutableBytes { raw in
              let out = raw.bindMemory(to: Float.self)
              for j in 0..<(size * size * 3) { out[j] = (min(max(values[j], -1), 1) + 1) / 2 }
            }
          }
          if let inspect, let clamped { inspect("tile_\(i).decoded", clamped) }
          graph.garbageCollect()
          progress(.decoding, i + 1, tiles.count)
        }
      }
      latents = []

      // Divided by the weights and cropped to the source's size times the scale; written straight
      // into the result, and into a 0…1 image only for a check that wants it.
      let finalWidth = width * scale, finalHeight = height * scale
      var output = Tensor<FloatType>(.CPU, .NHWC(1, finalHeight, finalWidth, 3))
      var image = inspect == nil ? nil : Tensor<Float>(.CPU, .NHWC(1, finalHeight, finalWidth, 3))
      output.withUnsafeMutableBytes { raw in
        let out = raw.bindMemory(to: FloatType.self)
        for y in 0..<finalHeight {
          for x in 0..<finalWidth {
            let o = y * outWidth + x
            let w = max(weights[o], 1e-6)
            for c in 0..<3 { out[(y * finalWidth + x) * 3 + c] = FloatType(2 * (accumulator[c * plane + o] / w) - 1) }
          }
        }
      }
      image?.withUnsafeMutableBytes { raw in
        let out = raw.bindMemory(to: Float.self)
        for y in 0..<finalHeight {
          for x in 0..<finalWidth {
            let o = y * outWidth + x
            let w = max(weights[o], 1e-6)
            for c in 0..<3 { out[(y * finalWidth + x) * 3 + c] = accumulator[c * plane + o] / w }
          }
        }
      }
      if let image { inspect?("image", image) }
      return output
    }
  }

  /// The encoder pass: each tile cut from `rgb` (replicate-padded at the bottom and right where the
  /// image is smaller than a source tile, `pad_to_min_tile`), enlarged to the tile (not at 1×),
  /// clamped, encoded; the latents on the CPU. The encoder is let go when it's done.
  private func encode(
    _ rgb: (pixels: [UInt8], width: Int, height: Int), tiles: [KandinskyImageSRTiling.Tile],
    vae: KandinskyImageSRVAE, graph: DynamicGraph, progress: (Phase, Int, Int) -> Void, shouldContinue: () -> Bool,
    inspect: ((String, Tensor<Float>) -> Void)?
  ) throws -> [Tensor<Float>] {
    let side = KandinskyImageSRTiling.sourceTile(scale: scale)
    let size = KandinskyImageSRConfig.tileSize
    let encoder = try vae.encoder()
    var latents: [Tensor<Float>] = []
    latents.reserveCapacity(tiles.count)
    for (i, tile) in tiles.enumerated() {
      guard shouldContinue() else { throw CancellationError() }
      // The crop, planar 0…1.
      var crop = [Float](repeating: 0, count: 3 * side * side)
      rgb.pixels.withUnsafeBufferPointer { pixels in
        for y in 0..<side {
          let sy = min(tile.top + y, rgb.height - 1)
          for x in 0..<side {
            let sx = min(tile.left + x, rgb.width - 1)
            for c in 0..<3 { crop[(c * side + y) * side + x] = Float(pixels[(sy * rgb.width + sx) * 3 + c]) / 255 }
          }
        }
      }
      let enlarged =
        scale == 1
          ? crop
          : KandinskyImageSRTiling.bicubicTorch(
            crop, channels: 3, width: side, height: side, outputWidth: size, outputHeight: size)
      var pixels = Tensor<Float>(.CPU, .NHWC(1, size, size, 3))
      pixels.withUnsafeMutableBytes { raw in
        let out = raw.bindMemory(to: Float.self)
        let plane = size * size
        for p in 0..<plane {
          for c in 0..<3 { out[p * 3 + c] = 2 * min(max(enlarged[c * plane + p], 0), 1) - 1 }
        }
      }
      let lq = encoder.encode(graph.variable(pixels.toGPU(0))).rawValue.toCPU()
      latents.append(lq)
      inspect?("tile_\(i).lq", lq)
      graph.garbageCollect()
      progress(.encoding, i + 1, tiles.count)
    }
    return latents
  }

  /// Whether a velocity is broken: an infinity or a NaN (the half-precision matrices overflowed,
  /// or attention went wrong), or more than 1% exact zeros, which a real velocity never has and
  /// which is what MFA's Neural Accelerator attention returned for some of ReCaVSR's calls.
  static func isBroken(velocity: Tensor<Float>) -> Bool {
    velocity.withUnsafeBytes { raw in
      let values = raw.bindMemory(to: Float.self)
      var zeros = 0
      for value in values {
        if !value.isFinite { return true }
        if value == 0 { zeros += 1 }
      }
      return zeros * 100 > values.count
    }
  }

  /// Whether every value is finite.
  static func isFinite(_ tensor: Tensor<Float>) -> Bool {
    tensor.withUnsafeBytes { raw in raw.bindMemory(to: Float.self).allSatisfy(\.isFinite) }
  }

  /// `image` (`[1, H, W, 3]` in 0…1) as the reference's `tensor_to_pil` makes its bytes: times 255,
  /// clamped, truncated.
  static func bytes(_ image: Tensor<Float>) -> [UInt8] {
    image.withUnsafeBytes { raw in raw.bindMemory(to: Float.self).map { $0.isFinite ? UInt8(min(max($0 * 255, 0), 255)) : 0 } }
  }
}
