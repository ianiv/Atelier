@testable import Atelier
@preconcurrency import Diffusion
import Foundation
@preconcurrency import NNC
import Testing

/// `VAEImporter`: what a dropped file is as a VAE (against stand-in VAE stores), the name it gets,
/// and a copy that never replaces a file and is only kept when it reads back whole.
@Suite(.tags(.smoke))
struct VAEImporterTests {
  private static let decoder: [String: [Int]] = [
    "__decoder__[t-conv_in-0-0]": [512, 16, 3, 3], "__decoder__[t-conv_in-0-1]": [512],
    "__decoder__[t-conv_out-9-0]": [3, 128, 3, 3],
  ]
  private static let encoder: [String: [Int]] = [
    "__encoder__[t-conv_in-0-0]": [128, 3, 3, 3], "__encoder__[t-conv_out-9-0]": [32, 512, 3, 3],
  ]

  private static func store(_ path: String, _ tensors: [String: [Int]]) {
    let graph = DynamicGraph()
    graph.openStore(path) { store in
      for (name, shape) in tensors {
        store.write(name, tensor: Tensor<Float16>(.CPU, format: .NCHW, shape: TensorShape(shape)))
      }
    }
  }

  private static func candidate(_ version: ModelVersion, reference path: String) throws -> VAEImporter.Candidate {
    let architecture = try #require(VAEArchitecture.of(version))
    return VAEImporter.Candidate(
      architecture: architecture, version: version, modifier: .none, family: version.rawValue,
      reference: (path as NSString).lastPathComponent, referencePath: path)
  }

  /// A safetensors file with only a header of these names and shapes.
  private static func safetensors(_ url: URL, _ tensors: [String: [Int]]) throws {
    var header = [String: Any]()
    var length = 0
    for (name, shape) in tensors {
      let bytes = shape.reduce(1, *) * 2
      header[name] = ["dtype": "F16", "shape": shape, "data_offsets": [length, length + bytes]]
      length += bytes
    }
    let json = try JSONSerialization.data(withJSONObject: header, options: [.sortedKeys])
    var file = Data()
    withUnsafeBytes(of: UInt64(json.count).littleEndian) { file.append(contentsOf: $0) }
    file.append(json)
    file.append(Data(count: length))
    try file.write(to: url)
  }

  @Test func fileNamesAreTheirOwnAndNumbered() {
    let source = URL(fileURLWithPath: "/x/ostris_h3_image_vae_fp16.safetensors")
    #expect(VAEImporter.fileName(for: source) { _ in false } == "ostris_h3_image-vae_f16.ckpt")
    let stock = URL(fileURLWithPath: "/x/minimax_h3_image_vae_fp16.safetensors")
    let taken: Set = ["minimax_h3_image-vae_f16.ckpt", "minimax_h3_image-2-vae_f16.ckpt"]
    #expect(VAEImporter.fileName(for: stock) { taken.contains($0) } == "minimax_h3_image-3-vae_f16.ckpt")
    #expect(VAEImporter.fileName(for: URL(fileURLWithPath: "/x/My VAE.ckpt")) { _ in false } == "my-vae_f16.ckpt")
    #expect(VAEImporter.fileName(for: URL(fileURLWithPath: "/x/vae.safetensors")) { _ in false } == "vae-vae_f16.ckpt")
    // ModelImporter's names have no hyphen, so a checkpoint's own `<name>_vae_f16.ckpt` is never one.
    #expect(!VAEImporter.fileName(for: source) { _ in false }.contains("_vae_f16"))
  }

  @Test func engineStoresAreMatchedAgainstEveryReference() throws {
    try withTestFolder { folder in
      let own = folder.appending(path: "own_vae_f16.ckpt").path
      let other = folder.appending(path: "other_vae_f16.ckpt").path
      Self.store(own, Self.decoder.merging(Self.encoder) { a, _ in a })
      Self.store(other, Self.decoder)
      let families = VAEFamilies(models: [])
      let sd = try Self.candidate(.v1, reference: own)
      let sdxl = try Self.candidate(.sdxlBase, reference: other)

      // A decoder-only file fits both: one network, two latent spaces, so the sheet asks.
      let dropped = folder.appending(path: "dropped.ckpt")
      Self.store(dropped.path, Self.decoder)
      guard case .vae(.engine, let candidates) = VAEImporter.inspect(dropped, references: [sd, sdxl], families: families) else {
        Issue.record("not inspected as an engine VAE")
        return
      }
      #expect(candidates.map(\.version) == [.v1, .sdxlBase])

      // The same tensors with a different shape fit nothing.
      let wrong = folder.appending(path: "wrong.ckpt")
      Self.store(wrong.path, Self.decoder.merging(["__decoder__[t-conv_in-0-1]": [256]]) { _, b in b })
      guard case .problem = VAEImporter.inspect(wrong, references: [sd], families: families) else {
        Issue.record("a VAE that fits nothing isn't refused")
        return
      }
      // A model's store isn't a VAE: it goes on to the model importer.
      let model = folder.appending(path: "model.ckpt")
      Self.store(model.path, ["__unet__[t-a-0-0]": [4]])
      guard case .notVAE = VAEImporter.inspect(model, references: [sd], families: families) else {
        Issue.record("a model store was taken for a VAE")
        return
      }
    }
  }

  @Test func aNetworkSharedByFamiliesAsksWhichEvenWithOneReference() throws {
    try withTestFolder { folder in
      let sdxlVAE = folder.appending(path: "sdxl_vae_f16.ckpt").path
      Self.store(sdxlVAE, Self.decoder)
      let families = VAEFamilies(models: [
        .init(file: "sd.ckpt", version: .v1, modifier: .none, autoencoder: nil),
        .init(file: "sdxl.ckpt", version: .sdxlBase, modifier: .none, autoencoder: "sdxl_vae_f16.ckpt"),
        .init(file: "krea.ckpt", version: .krea2, modifier: .none, autoencoder: "qwen_image_vae_f16.ckpt"),
      ])
      let sdxl = try #require(families.architecture(of: .sdxlBase))
      let reference = VAEImporter.Candidate(
        architecture: sdxl, version: .sdxlBase, modifier: .none, family: "SDXL", reference: "sdxl_vae_f16.ckpt", referencePath: sdxlVAE)
      let dropped = folder.appending(path: "sd15.ckpt")
      Self.store(dropped.path, Self.decoder)
      guard case .vae(.engine, let candidates) = VAEImporter.inspect(dropped, references: [reference], families: families) else {
        Issue.record("not inspected as an engine VAE")
        return
      }
      #expect(candidates.map(\.version) == [.sdxlBase, .v1])
      #expect(candidates.allSatisfy { $0.referencePath == sdxlVAE })
      // Krea 2's network decodes one latent space: no question.
      let krea = try #require(families.architecture(of: .krea2))
      #expect(VAEImporter.withSiblings([VAEImporter.Candidate(
        architecture: krea, version: .krea2, modifier: .none, family: "Krea 2", reference: "q", referencePath: "/q")], families: families).count == 1)
    }
  }

  @Test func safetensorsVAEsNeedAConverterAndAReference() throws {
    try withTestFolder { folder in
      let families = VAEFamilies(models: [])
      let h3 = folder.appending(path: "ostris_h3_image_vae_fp16.safetensors")
      try Self.safetensors(h3, [
        "decoder.transformer_blocks.0.attn.to_qkv.weight": [1], "decoder.transformer_blocks.23.attn.to_qkv.weight": [1],
        "decoder.x_embedder.weight": [1_024, 1], "encoder.conv_in.weight": [1], "post_quant_conv.weight": [1],
      ])
      // Without H3 Image's own VAE there's nothing to check the conversion against.
      guard case .problem(let problem) = VAEImporter.inspect(h3, references: [], families: families) else {
        Issue.record("an H3 Image VAE without a reference isn't refused")
        return
      }
      #expect(problem.contains("MiniMax H3 Image"))
      let reference = folder.appending(path: "minimax_h3_image_vae_f16.ckpt").path
      Self.store(reference, Self.decoder)
      let candidate = try Self.candidate(.minimaxH3Image, reference: reference)
      guard case .vae(.converted(0), let candidates) = VAEImporter.inspect(h3, references: [candidate], families: families) else {
        Issue.record("an H3 Image VAE isn't converted")
        return
      }
      #expect(candidates.map(\.version) == [.minimaxH3Image])

      let sdxl = folder.appending(path: "sdxl_vae.safetensors")
      try Self.safetensors(sdxl, ["decoder.conv_in.weight": [512, 4, 3, 3], "encoder.conv_in.weight": [128, 3, 3, 3], "quant_conv.weight": [8, 8, 1, 1]])
      guard case .problem(let unsupported) = VAEImporter.inspect(sdxl, references: [], families: families) else {
        Issue.record("an SDXL VAE isn't refused")
        return
      }
      #expect(unsupported.contains("Stable Diffusion and SDXL"))
      // A checkpoint with a VAE inside is a model.
      let checkpoint = folder.appending(path: "model.safetensors")
      try Self.safetensors(checkpoint, ["first_stage_model.decoder.conv_in.weight": [512, 4, 3, 3], "model.diffusion_model.out.0.weight": [4]])
      guard case .notVAE = VAEImporter.inspect(checkpoint, references: [], families: families) else {
        Issue.record("a checkpoint was taken for a VAE")
        return
      }
    }
  }

  @Test func copiesNeverReplaceAFileAndAreCheckedWhole() throws {
    try withTestFolder { folder in
      let reference = folder.appending(path: "own_vae_f16.ckpt").path
      Self.store(reference, Self.decoder.merging(Self.encoder) { a, _ in a })
      let source = folder.appending(path: "source.ckpt")
      Self.store(source.path, Self.decoder)
      let target = folder.appending(path: "source-vae_f16.ckpt").path
      try VAEImporter.write(source, format: .engine, referencePath: reference, to: target) { _ in }
      #expect(VAESignature.read(path: target)?.decoder == Self.decoder)
      #expect(VAEImporter.readsWeights(target, signature: try #require(VAESignature.read(path: target))))
      #expect(!FileManager.default.fileExists(atPath: target + ".part"))

      // Never over a file that's there.
      let before = try Data(contentsOf: URL(fileURLWithPath: target))
      #expect(throws: VAEImporter.ImportError.self) {
        try VAEImporter.write(source, format: .engine, referencePath: reference, to: target) { _ in }
      }
      #expect(try Data(contentsOf: URL(fileURLWithPath: target)) == before)

      // A file that doesn't fit the reference is removed again.
      let misfit = folder.appending(path: "misfit.ckpt")
      Self.store(misfit.path, ["__decoder__[t-conv_in-0-0]": [512, 16, 3, 3]])
      let misfitTarget = folder.appending(path: "misfit_vae_f16.ckpt").path
      #expect(throws: VAEImporter.ImportError.self) {
        try VAEImporter.write(misfit, format: .engine, referencePath: reference, to: misfitTarget) { _ in }
      }
      #expect(!FileManager.default.fileExists(atPath: misfitTarget))
      #expect(!FileManager.default.fileExists(atPath: misfitTarget + ".part"))
    }
  }

  @Test func looksLikeAVAEOnlyWithCoderParts() {
    #expect(VAEImporter.looksLikeVAE(VAESignature(tensors: [("__decoder__[t-a]", [1]), ("__video_encoder__[t-b]", [1])])))
    #expect(!VAEImporter.looksLikeVAE(VAESignature(tensors: [("__decoder__[t-a]", [1]), ("__dit__[t-b]", [1])])))
    #expect(!VAEImporter.looksLikeVAE(VAESignature(tensors: [("__encoder__[t-a]", [1])])))
  }
}
