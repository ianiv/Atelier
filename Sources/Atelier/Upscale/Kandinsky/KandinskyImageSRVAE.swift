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
/// The weights are the published diffusers file, converted at load the way the engine imports a
/// diffusers VAE (ModelImporter.swift, `ModelImporter.import`'s autoencoder branch: each tensor
/// written as `__encoder__[name]` / `__decoder__[name]` under the builders' `ModelWeightMapper`
/// `.diffusers` names), into a temporary store that's read straight back and removed; nothing is
/// written beside the download.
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
  let encoder: Model
  let decoder: Model
  private let graph: DynamicGraph

  /// Builds the encoder and decoder for a 1024 × 1024 tile and reads `vae` (the published
  /// `vae/diffusion_pytorch_model.safetensors`) into them.
  init(
    graph: DynamicGraph, vae: URL, encoderInFloat32: Bool = defaultEncoderInFloat32,
    decoderInFloat32: Bool = defaultDecoderInFloat32
  ) throws {
    self.graph = graph
    self.encoderInFloat32 = encoderInFloat32
    self.decoderInFloat32 = decoderInFloat32
    let latent = KandinskyImageSRConfig.latentSize
    let channels = KandinskyImageSRConfig.latentChannels
    let (encoder, _, encoderMapper) = Encoder(
      channels: [128, 256, 512, 512], numRepeat: 2, batchSize: 1, startWidth: latent, startHeight: latent,
      usesFlashAttention: false, format: .NHWC, quantLayer: false, outputChannels: channels)
    let (decoder, _, decoderMapper) = Decoder(
      channels: [128, 256, 512, 512], numRepeat: 2, batchSize: 1, startWidth: latent, startHeight: latent,
      inputChannels: channels, highPrecisionKeysAndValues: true, usesFlashAttention: false,
      paddingFinalConvLayer: false, format: .NHWC, quantLayer: false)
    self.encoder = encoder
    self.decoder = decoder
    let tile = KandinskyImageSRConfig.tileSize
    // Compiled first: the mappers name parameters, which exist once the models are compiled.
    // A model's parameters take the precision of its input.
    if encoderInFloat32 {
      encoder.compile(inputs: graph.variable(.GPU(0), .NHWC(1, tile, tile, 3), of: Float.self))
    } else {
      encoder.compile(inputs: graph.variable(.GPU(0), .NHWC(1, tile, tile, 3), of: FloatType.self))
    }
    if decoderInFloat32 {
      decoder.compile(inputs: graph.variable(.GPU(0), .NHWC(1, latent, latent, channels), of: Float.self))
    } else {
      decoder.compile(inputs: graph.variable(.GPU(0), .NHWC(1, latent, latent, channels), of: FloatType.self))
    }

    let checkpoint = try ReCaVSRCheckpoint(vae, label: "Kandinsky ImageSR VAE")
    let halves: [(key: String, mapping: ModelWeightMapping, isFloat: Bool)] = [
      ("encoder", encoderMapper(.diffusers), encoderInFloat32),
      ("decoder", decoderMapper(.diffusers), decoderInFloat32),
    ]
    // Every tensor in the file must go somewhere, and every parameter must come from it.
    let mapped = Set(halves.flatMap(\.mapping.keys))
    let names = Set(checkpoint.names)
    guard mapped == names else {
      let extra = names.subtracting(mapped).sorted().prefix(3)
      let absent = mapped.subtracting(names).sorted().prefix(3)
      throw Failure.unexpected("unmapped \(extra.joined(separator: ", ")); missing \(absent.joined(separator: ", "))")
    }
    let file = TemporaryFiles.newFile(in: .weights, extension: "ckpt")
    defer {
      for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: file.path + suffix) }
    }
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
      try store.read("encoder", model: encoder, strict: true)
      try store.read("decoder", model: decoder, strict: true)
    }.get()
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
    if encoderInFloat32 {
      output = encoder(inputs: pixels)[0].as(of: Float.self)
    } else {
      output = DynamicGraph.Tensor<Float>(
        from: encoder(inputs: DynamicGraph.Tensor<FloatType>(from: pixels))[0].as(of: FloatType.self))
    }
    return output[0..<1, 0..<latent, 0..<latent, 0..<channels].copied()
  }

  /// A tile's pixels from its latent: `latent` `[1, 128, 128, 16]` (the DiT's x0) divided by 0.3611
  /// through the decoder, `[1, 1024, 1024, 3]` float32, roughly −1…1 and not yet clamped
  /// (pipeline.py `_decode` before its clamp).
  func decode(_ latent: DynamicGraph.Tensor<Float>) -> DynamicGraph.Tensor<Float> {
    let scaled = (1 / KandinskyImageSRConfig.vaeScale) * latent
    if decoderInFloat32 {
      return decoder(inputs: scaled)[0].as(of: Float.self)
    }
    return DynamicGraph.Tensor<Float>(
      from: decoder(inputs: DynamicGraph.Tensor<FloatType>(from: scaled))[0].as(of: FloatType.self))
  }
}
