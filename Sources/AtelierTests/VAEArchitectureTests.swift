@testable import Atelier
@preconcurrency import Diffusion
import Foundation
@preconcurrency import NNC
import Testing

/// Which VAE files can stand in for a model's own: the architecture table (`VAEArchitecture`), its
/// joining by shared files and ambiguity (`VAEFamilies`), and the tensor signature a file must
/// match (`VAESignature`).
@Suite(.tags(.smoke)) struct VAEArchitectureTests {
  @Test func tableFollowsTheEnginesBuilders() throws {
    let krea = try #require(VAEArchitecture.of(.krea2))
    #expect(VAEArchitecture.of(.qwenImage) == krea)
    #expect(VAEArchitecture.of(.wan21_14b) == krea)
    #expect(VAEArchitecture.of(.longcatVideoAvatar1_5) == krea)
    #expect(VAEArchitecture.of(.wan22_5b) != krea)
    // Same latents, different networks.
    #expect(VAEArchitecture.of(.minimaxH3Image) != VAEArchitecture.of(.minimaxH3))
    // Same network, different latents.
    #expect(VAEArchitecture.of(.v1)?.builder == VAEArchitecture.of(.sdxlBase)?.builder)
    #expect(VAEArchitecture.of(.v1) != VAEArchitecture.of(.sdxlBase))
    #expect(VAEArchitecture.of(.sd3) != VAEArchitecture.of(.flux1))
    #expect(VAEArchitecture.of(.flux2_9b) == VAEArchitecture.of(.mossImage))
    #expect(VAEArchitecture.of(.hiDreamO1) == nil)
    #expect(VAEArchitecture.of(.wurstchenStageC)?.encodesWithModel == true)
    #expect(VAEArchitecture.of(.flux1)?.encodesWithModel == false)
  }

  @Test func transparentDecodersAreTheirOwn() {
    #expect(VAEArchitecture.of(.qwenImage, modifier: .qwenimageLayered)?.isTransparent == true)
    #expect(VAEArchitecture.of(.qwenImage, modifier: .qwenimageLayered) != VAEArchitecture.of(.qwenImage))
    #expect(VAEArchitecture.of(.qwenImage, modifier: .qwenimageEditPlus) == VAEArchitecture.of(.qwenImage))
    #expect(VAEArchitecture.of(.qwenImage2_1)?.isTransparent == true)
  }

  @Test func sharedFilesJoinLatentSpacesOfOneNetwork() throws {
    let families = VAEFamilies(models: [
      .init(file: "sd.ckpt", version: .v1, modifier: .none, autoencoder: "vae_ft_mse_f16.ckpt"),
      .init(file: "svd.ckpt", version: .svdI2v, modifier: .none, autoencoder: "vae_ft_mse_f16.ckpt"),
      .init(file: "sdxl.ckpt", version: .sdxlBase, modifier: .none, autoencoder: "sdxl_vae_f16.ckpt"),
      .init(file: "krea.ckpt", version: .krea2, modifier: .none, autoencoder: "qwen_image_vae_f16.ckpt"),
      .init(file: "wan.ckpt", version: .wan21_14b, modifier: .none, autoencoder: "wan_v2.1_video_vae_f16.ckpt"),
      // A file named by two networks never joins them.
      .init(file: "odd.ckpt", version: .hunyuanVideo, modifier: .none, autoencoder: "wan_v2.1_video_vae_f16.ckpt"),
    ])
    let sd = try #require(families.architecture(of: .v1))
    #expect(families.architecture(of: .svdI2v) == sd)
    #expect(families.architecture(of: .sdxlBase) != sd)
    #expect(families.architecture(of: .hunyuanVideo) != families.architecture(of: .krea2))
    let wan = try #require(families.architecture(of: .krea2))
    #expect(families.files(of: wan) == ["qwen_image_vae_f16.ckpt", "wan_v2.1_video_vae_f16.ckpt"])
    #expect(families.files(of: sd) == ["vae_ft_mse_f16.ckpt"])
  }

  @Test func filesWithoutASpecificationAreAmbiguousOnSharedNetworks() throws {
    let families = VAEFamilies(models: [
      .init(file: "sd.ckpt", version: .v1, modifier: .none, autoencoder: nil),
      .init(file: "sdxl.ckpt", version: .sdxlBase, modifier: .none, autoencoder: "sdxl_vae_f16.ckpt"),
      .init(file: "krea.ckpt", version: .krea2, modifier: .none, autoencoder: "qwen_image_vae_f16.ckpt"),
      .init(file: "h3.ckpt", version: .minimaxH3Image, modifier: .none, autoencoder: "minimax_h3_image_vae_f16.ckpt"),
      .init(file: "h3v.ckpt", version: .minimaxH3, modifier: .none, autoencoder: "minimax_h3_vae_f16.ckpt"),
    ])
    #expect(families.isAmbiguous(try #require(families.architecture(of: .sdxlBase))))
    #expect(families.isAmbiguous(try #require(families.architecture(of: .v1))))
    #expect(!families.isAmbiguous(try #require(families.architecture(of: .krea2))))
    #expect(!families.isAmbiguous(try #require(families.architecture(of: .minimaxH3Image))))
  }

  @Test func importedVAEsJoinTheirFamily() throws {
    let families = VAEFamilies(
      models: [
        .init(file: "sd.ckpt", version: .v1, modifier: .none, autoencoder: nil),
        .init(file: "sdxl.ckpt", version: .sdxlBase, modifier: .none, autoencoder: "sdxl_vae_f16.ckpt"),
      ],
      imported: [
        .init(file: "fixed_vae_f16.ckpt", name: "Fixed", version: .sdxlBase, modifier: .none),
        // A file a specification names stays that specification's.
        .init(file: "sdxl_vae_f16.ckpt", name: "Not this", version: .v1, modifier: .none),
      ])
    let sdxl = try #require(families.architecture(of: .sdxlBase))
    #expect(families.isAmbiguous(sdxl))
    #expect(families.listedArchitecture(of: "fixed_vae_f16.ckpt") == sdxl)
    #expect(families.listedArchitecture(of: "sdxl_vae_f16.ckpt") == sdxl)
    #expect(families.name(of: "fixed_vae_f16.ckpt") == "Fixed")
    #expect(families.name(of: "sdxl_vae_f16.ckpt") == "sdxl_vae_f16")
    // Offered on an ambiguous network once it's imported for that family, never for the other.
    #expect(VAEChoices.isCandidate("fixed_vae_f16.ckpt", of: sdxl, families: families))
    #expect(!VAEChoices.isCandidate("fixed_vae_f16.ckpt", of: try #require(families.architecture(of: .v1)), families: families))
    #expect(!VAEChoices.isCandidate("loose_vae_f16.ckpt", of: sdxl, families: families))
  }

  // MARK: - Signatures

  private static func folder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("VAEArchitectureTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
  }

  /// A stand-in VAE store with tensors of these names and shapes.
  private static func store(_ path: String, _ tensors: [String: [Int]]) {
    let graph = DynamicGraph()
    graph.openStore(path) { store in
      for (name, shape) in tensors {
        store.write(name, tensor: Tensor<Float16>(.CPU, format: .NCHW, shape: TensorShape(shape)))
      }
    }
  }

  private static let decoder: [String: [Int]] = [
    "__decoder__[t-conv_in-0-0]": [512, 16, 3, 3], "__decoder__[t-conv_in-0-1]": [512],
    "__decoder__[t-conv_out-9-0]": [3, 128, 3, 3],
  ]
  private static let encoder: [String: [Int]] = [
    "__encoder__[t-conv_in-0-0]": [128, 3, 3, 3], "__encoder__[t-conv_out-9-0]": [32, 512, 3, 3],
  ]

  @Test func signaturesSortTensorsIntoDecoderAndEncoder() throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let path = folder.appendingPathComponent("own_vae_f16.ckpt").path
    Self.store(path, Self.decoder.merging(Self.encoder) { a, _ in a }.merging(["__video_encoder__[t-x-0-0]": [4]]) { a, _ in a })
    let signature = try #require(VAESignature.read(path: path))
    #expect(signature.decoder == Self.decoder)
    #expect(signature.encoder.count == 3)
    #expect(signature.hasEncoder)
    #expect(VAESignature.read(path: folder.appendingPathComponent("missing.ckpt").path) == nil)
  }

  @Test func aFileFitsWithTheSameDecoder() throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    func signature(_ name: String, _ tensors: [String: [Int]]) throws -> VAESignature {
      let path = folder.appendingPathComponent(name).path
      Self.store(path, tensors)
      return try #require(VAESignature.cached(path: path))
    }
    let own = try signature("own.ckpt", Self.decoder.merging(Self.encoder) { a, _ in a })
    let full = try signature("full.ckpt", Self.decoder.merging(Self.encoder) { a, _ in a })
    let decoderOnly = try signature("dec.ckpt", Self.decoder)
    var widerDecoder = Self.decoder
    widerDecoder["__decoder__[t-conv_in-0-0]"] = [512, 32, 3, 3]
    let wider = try signature("wider.ckpt", widerDecoder)
    var otherEncoder = Self.encoder
    otherEncoder["__encoder__[t-conv_out-9-0]"] = [16, 512, 3, 3]
    let mismatchedEncoder = try signature("enc.ckpt", Self.decoder.merging(otherEncoder) { a, _ in a })
    var missing = Self.decoder
    missing.removeValue(forKey: "__decoder__[t-conv_out-9-0]")
    let partial = try signature("partial.ckpt", missing)
    let encoderOnly = try signature("encoder.ckpt", Self.encoder)

    #expect(full.fit(replacing: own) == .full)
    #expect(decoderOnly.fit(replacing: own) == .decoderOnly)
    #expect(wider.fit(replacing: own) == nil)
    #expect(mismatchedEncoder.fit(replacing: own) == nil)
    #expect(partial.fit(replacing: own) == nil)
    #expect(encoderOnly.fit(replacing: own) == nil)
  }
}
