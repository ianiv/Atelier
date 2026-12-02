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
/// Runs on the calling thread; call it on the engine's queue.
nonisolated struct KandinskyImageSRUpscaler {
  enum Phase {
    case loading, upscaling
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
  /// MFA attention's Neural Accelerator path off while it runs (`ReCaVSRConfig.withAttentionWorkaround`).
  var attentionWorkaround = KandinskyImageSRUpscaler.attentionWorkaroundByDefault

  /// Whether runs turn the Neural Accelerator path off. On an M5 Max (2026-12-01) that path gave
  /// no zeros or NaN in this DiT, unlike ReCaVSR's, and ran about 2.5 s a tile against about 4 s,
  /// but about 3× further from the float32 reference (worst block 6.4e-3 relative L2 against
  /// 3.0e-3, past the 5e-3 the port is held to; finished images 50 dB against 68 dB, both well
  /// above the bf16 reference's 41–47 dB). So the workaround stays on, as the thresholds ask.
  static let attentionWorkaroundByDefault = true

  /// The loaded networks, which a run can be handed so consecutive runs share one load.
  final class Models {
    let graph: DynamicGraph
    let vae: KandinskyImageSRVAE
    let transformer: KandinskyImageSRTransformer

    init(graph: DynamicGraph, vae: KandinskyImageSRVAE, transformer: KandinskyImageSRTransformer) {
      self.graph = graph
      self.vae = vae
      self.transformer = transformer
    }
  }

  /// The VAE and the DiT from `files`, after checking its configs describe the bundle Atelier
  /// supports. 8-bit reads the 8-bit copy, which isn't written yet.
  static func load(_ files: KandinskyImageSRFiles, attentionWorkaround: Bool = attentionWorkaroundByDefault) throws -> Models {
    try KandinskyImageSRConfig.verify(in: files.root)
    let graph = DynamicGraph()
    return try ReCaVSRConfig.withAttentionWorkaround(attentionWorkaround) {
      try graph.withNoGrad {
        let vae = try KandinskyImageSRVAE(graph: graph, vae: files.vae)
        let transformer: KandinskyImageSRTransformer
        switch files.weights {
        case .full:
          transformer = try KandinskyImageSRTransformer(
            graph: graph, source: ReCaVSRCheckpoint(files.transformer, label: "Kandinsky ImageSR"))
        case .eightBit:
          throw KandinskyImageSRFiles.Failure.missingEightBit
        }
        graph.garbageCollect()
        return Models(graph: graph, vae: vae, transformer: transformer)
      }
    }
  }

  /// `image` upscaled, `[1, height·scale, width·scale, 3]` in −1…1 (alpha dropped). `progress(phase,
  /// done, total)` counts tiles; returning false from `shouldContinue` cancels between tiles.
  /// `models` skips the load. `inspect` sees each tile's `tile_N.lq`, `tile_N.x0` and
  /// `tile_N.decoded` (`[1, H, W, C]`, the decoded tile clamped to 0…1) and the finished `image`
  /// in 0…1, on the CPU.
  func run(
    image: CGImage, models: Models? = nil, progress: (Phase, Int, Int) -> Void, shouldContinue: () -> Bool,
    inspect: ((String, Tensor<Float>) -> Void)? = nil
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
    let models = try models ?? Self.load(files, attentionWorkaround: attentionWorkaround)
    let graph = models.graph

    // The source in 0…1, planar, replicate-padded at the bottom and right (`pad_to_min_tile`).
    let padded = KandinskyImageSRTiling.paddedSize(width: width, height: height, scale: scale)
    let Wp = padded.width, Hp = padded.height
    var source = [Float](repeating: 0, count: 3 * Hp * Wp)
    rgb.pixels.withUnsafeBufferPointer { pixels in
      for y in 0..<Hp {
        let sy = min(y, height - 1)
        for x in 0..<Wp {
          let sx = min(x, width - 1)
          for c in 0..<3 { source[(c * Hp + y) * Wp + x] = Float(pixels[(sy * width + sx) * 3 + c]) / 255 }
        }
      }
    }
    let side = KandinskyImageSRTiling.sourceTile(scale: scale)
    let size = KandinskyImageSRConfig.tileSize
    let outWidth = Wp * scale, outHeight = Hp * scale
    var accumulator = [Float](repeating: 0, count: 3 * outHeight * outWidth)
    var weights = [Float](repeating: 0, count: outHeight * outWidth)
    var windows: [[Bool]: [Float]] = [:]

    progress(.upscaling, 0, tiles.count)
    try ReCaVSRConfig.withAttentionWorkaround(attentionWorkaround) {
      try graph.withNoGrad {
        for (i, tile) in tiles.enumerated() {
          guard shouldContinue() else { throw CancellationError() }
          // The crop, enlarged to the tile (not at 1×) and clamped, as −1…1 NHWC.
          var crop = [Float](repeating: 0, count: 3 * side * side)
          for c in 0..<3 {
            for y in 0..<side {
              let from = (c * Hp + tile.top + y) * Wp + tile.left
              for x in 0..<side { crop[(c * side + y) * side + x] = source[from + x] }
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
          let lq = models.vae.encode(graph.variable(pixels.toGPU(0)))
          let v = try models.transformer.velocity(lq, timestepIndex: index)
          try KandinskyImageSRTransformer.checkFinite(v)
          let x0 = lq - Float(timestep) * v
          let decoded = models.vae.decode(x0).rawValue.toCPU()
          if let inspect {
            inspect("tile_\(i).lq", lq.rawValue.toCPU())
            inspect("tile_\(i).x0", x0.rawValue.toCPU())
          }
          // (clamp(x, −1, 1) + 1) / 2, weighted into the accumulator (`_decode`,
          // `boundary_aware_window`).
          let key = [tile.isTop, tile.isBottom, tile.isLeft, tile.isRight]
          let window = windows[key] ?? KandinskyImageSRTiling.window(size: size, for: tile)
          windows[key] = window
          var clamped = inspect == nil ? nil : Tensor<Float>(.CPU, .NHWC(1, size, size, 3))
          decoded.withUnsafeBytes { raw in
            let values = raw.bindMemory(to: Float.self)
            let top = tile.top * scale, left = tile.left * scale
            for y in 0..<size {
              for x in 0..<size {
                let w = window[y * size + x]
                let o = (top + y) * outWidth + left + x
                weights[o] += w
                for c in 0..<3 {
                  let value = (min(max(values[(y * size + x) * 3 + c], -1), 1) + 1) / 2
                  accumulator[c * outHeight * outWidth + o] += value * w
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
          progress(.upscaling, i + 1, tiles.count)
        }
      }
    }

    // Divided by the weights and cropped to the source's size times the scale.
    let finalWidth = width * scale, finalHeight = height * scale
    var image = Tensor<Float>(.CPU, .NHWC(1, finalHeight, finalWidth, 3))
    image.withUnsafeMutableBytes { raw in
      let out = raw.bindMemory(to: Float.self)
      for y in 0..<finalHeight {
        for x in 0..<finalWidth {
          let o = y * outWidth + x
          let w = max(weights[o], 1e-6)
          for c in 0..<3 { out[(y * finalWidth + x) * 3 + c] = accumulator[c * outHeight * outWidth + o] / w }
        }
      }
    }
    inspect?("image", image)
    var output = Tensor<FloatType>(.CPU, .NHWC(1, finalHeight, finalWidth, 3))
    output.withUnsafeMutableBytes { raw in
      let out = raw.bindMemory(to: FloatType.self)
      image.withUnsafeBytes { raw in
        for (i, value) in raw.bindMemory(to: Float.self).enumerated() { out[i] = FloatType(2 * value - 1) }
      }
    }
    return output
  }

  /// `image` (`[1, H, W, 3]` in 0…1) as the reference's `tensor_to_pil` makes its bytes: times 255,
  /// clamped, truncated.
  static func bytes(_ image: Tensor<Float>) -> [UInt8] {
    image.withUnsafeBytes { raw in raw.bindMemory(to: Float.self).map { $0.isFinite ? UInt8(min(max($0 * 255, 0), 255)) : 0 } }
  }
}
