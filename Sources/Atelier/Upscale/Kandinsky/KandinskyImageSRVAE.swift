@preconcurrency import Diffusion
import DiffusionMappings
import Foundation
@preconcurrency import NNC

/// Kandinsky ImageSR's VAE: FLUX.1's autoencoder (see `KandinskyImageSRFiles`), built with the
/// engine's own `Encoder` / `Decoder` for one 1024-pixel tile, with the settings `FirstStage` uses
/// for FLUX.1 (`FirstStage.decode` and `encode`, `.flux1`: channels 128, 256, 512, 512, two
/// blocks a level, 16 latent channels, no quant convs). It isn't routed through `FirstStage`: the
/// pipeline scales latents by 0.3611 and uses no `shift_factor` (pipeline.py `_encode`, `_decode`),
/// and the engine's FLUX.1 path shifts.
///
/// The weights are the published diffusers file, converted the way the engine imports a diffusers
/// VAE (ModelImporter.swift, `ModelImporter.import`'s autoencoder branch: each tensor written as
/// `__encoder__[name]` / `__decoder__[name]` under the builders' `ModelWeightMapper` `.diffusers`
/// names), into a temporary store that lives as long as this does; nothing is written beside the
/// download. The encoder and the decoder are built from it when a run needs them (`encoder()`,
/// `decoder()`) and let go after, as the engine's `FirstStage` builds them for each use: a compiled
/// model keeps its activation memory (s4nnc's arena) for as long as it's around, 1.6 GB for each
/// at 1024² (about 5 GB of the process's memory while either runs, measured on an M5 Max), so the
/// upscaler never holds the encoder, the DiT and the decoder at once.
///
/// The encoder runs in float32, the decoder in half precision with float32 keys and values in
/// its mid-block attention (the engine's `highPrecisionKeysAndValues`), measured against the
/// harness's float32 reference (`--kandinsky-image-check --stage vae`, 2026-12-01, M5 Max): all
/// half, the encoder's mean was 2–3.5e-2 off (relative L2) and decoded tiles 35–48 dB; float32
/// encoder 1e-4 at 0.4 s a tile against 0.25 s; the half decoder with float32 keys and values
/// above 71 dB at 0.85 s (all float32: 81 dB at 1.1 s). MFA's flash attention (the engine turns
/// it on only above 256 × 176 latents) was 8e-2 off in float32 here, so neither half uses it.
final nonisolated class KandinskyImageSRVAE {
  enum Failure: LocalizedError {
    case unexpected(String)

    var errorDescription: String? {
      switch self {
      case .unexpected(let detail): "Kandinsky ImageSR's VAE isn't as expected (\(detail))."
      }
    }
  }

  /// Which half runs in float32 by default (see the type's comment).
  static let defaultEncoderInFloat32 = true
  static let defaultDecoderInFloat32 = false

  let encoderInFloat32: Bool
  let decoderInFloat32: Bool
  private let graph: DynamicGraph
  /// The converted weights, removed with this.
  private let store: URL

  /// Converts `vae` (the published `vae/diffusion_pytorch_model.safetensors`) for the encoder and
  /// the decoder of a 1024 × 1024 tile.
  init(
    graph: DynamicGraph, vae: URL, encoderInFloat32: Bool = defaultEncoderInFloat32,
    decoderInFloat32: Bool = defaultDecoderInFloat32
  ) throws {
    self.graph = graph
    self.encoderInFloat32 = encoderInFloat32
    self.decoderInFloat32 = decoderInFloat32
    let file = TemporaryFiles.newFile(in: .weights, extension: "ckpt")
    store = file
    // Built only for their parameters' names, which the mappers give once the models are compiled
    // (compiling allocates nothing yet).
    let encoder = Self.makeEncoder(graph: graph, inFloat32: encoderInFloat32)
    let decoder = Self.makeDecoder(graph: graph, inFloat32: decoderInFloat32)
    let checkpoint = try ReCaVSRCheckpoint(vae, label: "Kandinsky ImageSR VAE")
    let halves: [(key: String, mapping: ModelWeightMapping, isFloat: Bool)] = [
      ("encoder", encoder.mapper(.diffusers), encoderInFloat32),
      ("decoder", decoder.mapper(.diffusers), decoderInFloat32),
    ]
    // Every tensor in the file must go somewhere, and every parameter must come from it.
    let mapped = Set(halves.flatMap(\.mapping.keys))
    let names = Set(checkpoint.names)
    guard mapped == names else {
      let extra = names.subtracting(mapped).sorted().prefix(3)
      let absent = mapped.subtracting(names).sorted().prefix(3)
      throw Failure.unexpected("unmapped \(extra.joined(separator: ", ")); missing \(absent.joined(separator: ", "))")
    }
    do {
      try graph.openStore(file.path) { store in
        try store.withTransaction {
          for half in halves {
            for (key, element) in half.mapping {
              guard let name = element.first else { continue }
              let tensor = try checkpoint.tensor(key)
              if half.isFloat {
                store.write("__\(half.key)__[\(name)]", tensor: tensor)
              } else {
                store.write("__\(half.key)__[\(name)]", tensor: Tensor<FloatType>(from: tensor))
              }
            }
          }
        }
      }.get()
    } catch {
      Self.remove(file)
      throw error
    }
  }

  deinit {
    Self.remove(store)
  }

  private static func remove(_ file: URL) {
    for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: file.path + suffix) }
  }

  /// The encoder, compiled, its weights not read yet. A model's parameters take the precision of
  /// its input.
  private static func makeEncoder(graph: DynamicGraph, inFloat32: Bool) -> (model: Model, mapper: ModelWeightMapper) {
    let latent = KandinskyImageSRConfig.latentSize
    let tile = KandinskyImageSRConfig.tileSize
    let (encoder, _, mapper) = Encoder(
      channels: [128, 256, 512, 512], numRepeat: 2, batchSize: 1, startWidth: latent, startHeight: latent,
      usesFlashAttention: false, format: .NHWC, quantLayer: false, outputChannels: KandinskyImageSRConfig.latentChannels)
    if inFloat32 {
      encoder.compile(inputs: graph.variable(.GPU(0), .NHWC(1, tile, tile, 3), of: Float.self))
    } else {
      encoder.compile(inputs: graph.variable(.GPU(0), .NHWC(1, tile, tile, 3), of: FloatType.self))
    }
    return (encoder, mapper)
  }

  /// The decoder, compiled, its weights not read yet.
  private static func makeDecoder(graph: DynamicGraph, inFloat32: Bool) -> (model: Model, mapper: ModelWeightMapper) {
    let latent = KandinskyImageSRConfig.latentSize
    let channels = KandinskyImageSRConfig.latentChannels
    let (decoder, _, mapper) = Decoder(
      channels: [128, 256, 512, 512], numRepeat: 2, batchSize: 1, startWidth: latent, startHeight: latent,
      inputChannels: channels, highPrecisionKeysAndValues: true, usesFlashAttention: false,
      paddingFinalConvLayer: false, format: .NHWC, quantLayer: false)
    if inFloat32 {
      decoder.compile(inputs: graph.variable(.GPU(0), .NHWC(1, latent, latent, channels), of: Float.self))
    } else {
      decoder.compile(inputs: graph.variable(.GPU(0), .NHWC(1, latent, latent, channels), of: FloatType.self))
    }
    return (decoder, mapper)
  }

  /// Reads `key`'s converted weights into `model`.
  private func read(_ key: String, into model: Model) throws {
    try graph.openStore(store.path, flags: .readOnly) { store in
      try store.read(key, model: model, strict: true)
    }.get()
  }

  /// The encoder with its weights, for a run's tiles; its memory goes when it's let go.
  func encoder() throws -> Encoding {
    let encoder = Self.makeEncoder(graph: graph, inFloat32: encoderInFloat32).model
    try read("encoder", into: encoder)
    return Encoding(model: encoder, inFloat32: encoderInFloat32)
  }

  /// The decoder with its weights, for a run's tiles; its memory goes when it's let go.
  func decoder() throws -> Decoding {
    let decoder = Self.makeDecoder(graph: graph, inFloat32: decoderInFloat32).model
    try read("decoder", into: decoder)
    return Decoding(model: decoder, inFloat32: decoderInFloat32)
  }

  final class Encoding {
    let model: Model
    let inFloat32: Bool

    fileprivate init(model: Model, inFloat32: Bool) {
      self.model = model
      self.inFloat32 = inFloat32
    }

    /// The latent of a tile: `pixels` `[1, 1024, 1024, 3]` in −1…1 (the tile's 0…1 pixels times 2
    /// minus 1) to the encoder's mean (`latent_dist.mode()`, its first 16 channels) times 0.3611,
    /// `[1, 128, 128, 16]` float32 (pipeline.py `_encode`).
    func encode(_ pixels: DynamicGraph.Tensor<Float>) -> DynamicGraph.Tensor<Float> {
      mean(pixels) * KandinskyImageSRConfig.vaeScale
    }

    /// The encoder's mean, unscaled.
    func mean(_ pixels: DynamicGraph.Tensor<Float>) -> DynamicGraph.Tensor<Float> {
      let latent = KandinskyImageSRConfig.latentSize
      let channels = KandinskyImageSRConfig.latentChannels
      let output: DynamicGraph.Tensor<Float>
      if inFloat32 {
        output = model(inputs: pixels)[0].as(of: Float.self)
      } else {
        output = DynamicGraph.Tensor<Float>(
          from: model(inputs: DynamicGraph.Tensor<FloatType>(from: pixels))[0].as(of: FloatType.self))
      }
      return output[0..<1, 0..<latent, 0..<latent, 0..<channels].copied()
    }
  }

  final class Decoding {
    let model: Model
    let inFloat32: Bool

    fileprivate init(model: Model, inFloat32: Bool) {
      self.model = model
      self.inFloat32 = inFloat32
    }

    /// A tile's pixels from its latent: `latent` `[1, 128, 128, 16]` (the DiT's x0) divided by
    /// 0.3611 through the decoder, `[1, 1024, 1024, 3]` float32, roughly −1…1 and not yet clamped
    /// (pipeline.py `_decode` before its clamp).
    func decode(_ latent: DynamicGraph.Tensor<Float>) -> DynamicGraph.Tensor<Float> {
      let scaled = (1 / KandinskyImageSRConfig.vaeScale) * latent
      if inFloat32 {
        return model(inputs: scaled)[0].as(of: Float.self)
      }
      return DynamicGraph.Tensor<Float>(
        from: model(inputs: DynamicGraph.Tensor<FloatType>(from: scaled))[0].as(of: FloatType.self))
    }
  }
}
