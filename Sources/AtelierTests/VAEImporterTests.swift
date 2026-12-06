@testable import Atelier
@preconcurrency import Diffusion
import Foundation
@preconcurrency import ModelOp
@preconcurrency import NNC
import Testing

/// `VAEImporter`: what a dropped file is as a VAE (against stand-in VAE stores, and stand-in
/// third-party files with only a header), the family each converter routes it to, the messages for
/// what can't be converted, the name it gets, and a copy that never replaces a file and is only
/// kept when it reads back whole.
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
        Issue.record("an SDXL VAE without a reference isn't refused")
        return
      }
      #expect(unsupported.contains("Stable Diffusion and SDXL") && unsupported.contains("own VAE is in a models folder"))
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
      try VAEImporter.write(source, format: .engine, candidate: Self.candidate(.v1, reference: reference), to: target) { _ in }
      #expect(VAESignature.read(path: target)?.decoder == Self.decoder)
      #expect(VAEImporter.readsWeights(target, signature: try #require(VAESignature.read(path: target))))
      #expect(!FileManager.default.fileExists(atPath: target + ".part"))

      // Never over a file that's there.
      let before = try Data(contentsOf: URL(fileURLWithPath: target))
      #expect(throws: VAEImporter.ImportError.self) {
        try VAEImporter.write(source, format: .engine, candidate: Self.candidate(.v1, reference: reference), to: target) { _ in }
      }
      #expect(try Data(contentsOf: URL(fileURLWithPath: target)) == before)

      // A file that doesn't fit the reference is removed again.
      let misfit = folder.appending(path: "misfit.ckpt")
      Self.store(misfit.path, ["__decoder__[t-conv_in-0-0]": [512, 16, 3, 3]])
      let misfitTarget = folder.appending(path: "misfit_vae_f16.ckpt").path
      #expect(throws: VAEImporter.ImportError.self) {
        try VAEImporter.write(misfit, format: .engine, candidate: Self.candidate(.v1, reference: reference), to: misfitTarget) { _ in }
      }
      #expect(!FileManager.default.fileExists(atPath: misfitTarget))
      #expect(!FileManager.default.fileExists(atPath: misfitTarget + ".part"))
    }
  }

  /// The headers of a VAE of each family the engine's converter reads, with only the tensors its
  /// detection looks at (`AutoencoderImporter.detect`).
  private static func klF8(_ channels: Int) -> [String: [Int]] {
    ["decoder.conv_in.weight": [512, channels, 3, 3], "encoder.conv_in.weight": [128, 3, 3, 3], "decoder.conv_out.weight": [3, 128, 3, 3]]
  }

  private static func wan(_ latent: Int, _ output: Int) -> [String: [Int]] {
    ["decoder.conv1.weight": [384, latent, 3, 3, 3], "decoder.head.2.weight": [output, 96, 3, 3, 3], "encoder.conv1.weight": [96, 3, 3, 3, 3], "conv2.weight": [16, 16, 1, 1, 1]]
  }

  @Test func theEngineConverterRoutesEveryFamilyToItsReferences() throws {
    try withTestFolder { folder in
      let families = VAEFamilies(models: [
        .init(file: "sd.ckpt", version: .v1, modifier: .none, autoencoder: nil),
        .init(file: "sdxl.ckpt", version: .sdxlBase, modifier: .none, autoencoder: "sdxl_vae_f16.ckpt"),
        .init(file: "flux1.ckpt", version: .flux1, modifier: .none, autoencoder: "flux_1_vae_f16.ckpt"),
        .init(file: "sd3.ckpt", version: .sd3, modifier: .none, autoencoder: "sd3_vae_f16.ckpt"),
        .init(file: "flux2.ckpt", version: .flux2_9b, modifier: .none, autoencoder: "flux_2_vae_f16.ckpt"),
        .init(file: "krea.ckpt", version: .krea2, modifier: .none, autoencoder: "qwen_image_vae_f16.ckpt"),
        .init(file: "layered.ckpt", version: .qwenImage, modifier: .qwenimageLayered, autoencoder: "qwen_image_layered_vae_f16.ckpt"),
        .init(file: "hunyuan.ckpt", version: .hunyuanVideo, modifier: .none, autoencoder: "hunyuan_video_vae_f16.ckpt"),
        .init(file: "cascade.ckpt", version: .wurstchenStageC, modifier: .none, autoencoder: "wurstchen_3.0_stage_a_hq_f16.ckpt"),
      ])
      let reference = folder.appending(path: "reference.ckpt").path
      Self.store(reference, Self.decoder)
      func candidate(_ version: ModelVersion, _ modifier: SamplerModifier = .none) throws -> VAEImporter.Candidate {
        VAEImporter.Candidate(
          architecture: try #require(families.architecture(of: version, modifier: modifier)), version: version, modifier: modifier,
          family: version.rawValue, reference: "\(version.rawValue).ckpt", referencePath: reference)
      }
      let references = try [
        candidate(.sdxlBase), candidate(.flux1), candidate(.flux2_9b), candidate(.krea2), candidate(.qwenImage, .qwenimageLayered),
        candidate(.hunyuanVideo), candidate(.wurstchenStageC),
      ]
      func inspect(_ name: String, _ tensors: [String: [Int]]) throws -> VAEImporter.Inspection {
        let url = folder.appending(path: name)
        try Self.safetensors(url, tensors)
        return VAEImporter.inspect(url, references: references, families: families)
      }
      func versions(_ inspection: VAEImporter.Inspection) -> [ModelVersion]? {
        guard case .vae(.converted(let index), let candidates) = inspection, VAEImporter.converters[index] is EngineVAEConverter
        else { return nil }
        return candidates.map(\.version)
      }
      // Shared networks list every family that decodes with them, against the one reference.
      #expect(versions(try inspect("sd.safetensors", Self.klF8(4))) == [.sdxlBase, .v1])
      #expect(versions(try inspect("flux1.safetensors", Self.klF8(16))) == [.flux1, .sd3])
      #expect(versions(try inspect("flux2.safetensors", Self.klF8(32))) == [.flux2_9b])
      #expect(versions(try inspect("wan.safetensors", Self.wan(16, 3))) == [.krea2])
      // Qwen Image Layered's decoder has an alpha channel: only its family, with its modifier.
      guard case .vae(_, let layered) = try inspect("layered.safetensors", Self.wan(16, 4)) else {
        Issue.record("a transparent Wan VAE isn't converted")
        return
      }
      #expect(layered.map(\.version) == [.qwenImage] && layered.first?.modifier == .qwenimageLayered)
      #expect(versions(try inspect("hunyuan.safetensors", ["decoder.conv_in.conv.weight": [512, 16, 3, 3, 3], "decoder.conv_out.conv.weight": [3, 128, 3, 3, 3]])) == [.hunyuanVideo])
      #expect(versions(try inspect("stage_a.safetensors", ["up_blocks.0.0.weight": [384, 4, 1, 1], "out_block.0.weight": [12, 384, 1, 1], "in_block.0.weight": [384, 12, 1, 1], "vquantizer.codebook.weight": [8192, 4]])) == [.wurstchenStageC])
      // Wan 2.2 has no model here: refused until one's own VAE is in a models folder.
      guard case .problem(let noReference) = try inspect("wan22.safetensors", Self.wan(48, 12)) else {
        Issue.record("a Wan 2.2 VAE without a reference isn't refused")
        return
      }
      #expect(noReference.contains("Wan 2.2"))
    }
  }

  /// Qwen Image 2.1's VAE has Wan's names (ComfyUI) or diffusers' with Wan's attention, like a
  /// Wan 2.1 VAE: only its 64 latent channels tell them apart.
  @Test func latentChannelsTellQwenImage2_1FromWan() throws {
    try withTestFolder { folder in
      func detect(_ name: String, _ tensors: [String: [Int]]) throws -> AutoencoderImporter.Detection? {
        let url = folder.appending(path: name)
        try Self.safetensors(url, tensors)
        return try AutoencoderImporter.detect(filePath: url.path)
      }
      let comfy = try #require(try detect("qwen21_comfy.safetensors", [
        "decoder.conv1.weight": [1_152, 64, 1, 3, 3], "decoder.head.2.weight": [4, 144, 1, 3, 3],
        "encoder.conv1.weight": [96, 4, 1, 3, 3], "conv1.weight": [128, 128, 1, 1, 1], "conv2.weight": [64, 64, 1, 1, 1],
      ]))
      #expect(comfy.architecture == .qwenImage2_1 && comfy.layout == .original)
      #expect(!comfy.isTransparent && comfy.isConvertible && comfy.hasEncoder)
      let diffusers = try #require(try detect("qwen21_diffusers.safetensors", [
        "decoder.conv_in.weight": [1_152, 64, 3, 3], "decoder.conv_out.weight": [4, 144, 3, 3],
        "decoder.mid_block.attentions.0.to_qkv.weight": [3_456, 1_152, 1, 1], "encoder.conv_in.weight": [96, 4, 3, 3],
        "quant_conv.weight": [128, 128, 1, 1], "post_quant_conv.weight": [64, 64, 1, 1],
      ]))
      #expect(diffusers.architecture == .qwenImage2_1 && diffusers.layout == .diffusers)
      #expect(!diffusers.isTransparent && diffusers.isConvertible && diffusers.hasEncoder)
      #expect(diffusers.versions == [.qwenImage2_1])

      let wan21 = try #require(try detect("wan21.safetensors", Self.wan(16, 3)))
      #expect(wan21.architecture == .wan2_1 && !wan21.isTransparent && wan21.isConvertible)
      let layered = try #require(try detect("layered.safetensors", Self.wan(16, 4)))
      #expect(layered.architecture == .wan2_1 && layered.isTransparent && layered.isConvertible)
      let wan22 = try #require(try detect("wan22.safetensors", Self.wan(48, 12)))
      #expect(wan22.architecture == .wan2_2 && !wan22.isTransparent && wan22.isConvertible)
      let wanDiffusers = try #require(try detect("wan_diffusers.safetensors", [
        "decoder.conv_in.weight": [384, 16, 3, 3, 3], "decoder.conv_out.weight": [4, 96, 3, 3, 3],
      ]))
      #expect(wanDiffusers.architecture == .wan2_1 && wanDiffusers.isTransparent && !wanDiffusers.isConvertible)

      let comfy2D = try #require(try detect("qwen21_comfy_2d.safetensors", [
        "decoder.conv1.weight": [1_152, 64, 3, 3], "decoder.head.2.weight": [4, 144, 3, 3], "conv2.weight": [64, 64, 1, 1],
      ]))
      #expect(comfy2D.architecture == .qwenImage2_1 && comfy2D.isConvertible && !comfy2D.isTransparent)

      // A malformed header is no VAE, not a crash.
      #expect(try detect("short_conv1.safetensors", ["decoder.conv1.weight": [1_152, 64, 3], "decoder.head.2.weight": [4, 144, 3, 3]]) == nil)
      // The engine's SafeTensors reads an empty shape as [1]: a one-channel head, so no alpha.
      #expect(try detect("empty_head.safetensors", ["decoder.conv1.weight": [384, 16, 3, 3, 3], "decoder.head.2.weight": []])?.isTransparent == false)
      #expect(try detect("short_conv_in.safetensors", [
        "decoder.conv_in.weight": [1_152, 64, 3], "decoder.mid_block.attentions.0.to_qkv.weight": [3_456, 1_152, 1, 1],
      ]) == nil)

      // Any other latent channel count is no VAE the engine builds.
      #expect(try detect("wan32.safetensors", Self.wan(32, 3)) == nil)
      #expect(try detect("diffusers32.safetensors", [
        "decoder.conv_in.weight": [512, 32, 3, 3], "decoder.mid_block.attentions.0.to_qkv.weight": [1_536, 512, 1, 1],
      ]) == nil)
    }
  }

  @Test func aQwenImage2_1VAEGoesOnlyToItsOwnFamily() throws {
    try withTestFolder { folder in
      let families = VAEFamilies(models: [
        .init(file: "krea.ckpt", version: .krea2, modifier: .none, autoencoder: "qwen_image_vae_f16.ckpt"),
        .init(file: "layered.ckpt", version: .qwenImage, modifier: .qwenimageLayered, autoencoder: "qwen_image_layered_vae_f16.ckpt"),
        .init(file: "qwen21.ckpt", version: .qwenImage2_1, modifier: .none, autoencoder: "qwen_image_2.1_vae_f16.ckpt"),
      ])
      let reference = folder.appending(path: "reference.ckpt").path
      Self.store(reference, Self.decoder)
      func candidate(_ version: ModelVersion, _ modifier: SamplerModifier = .none) throws -> VAEImporter.Candidate {
        VAEImporter.Candidate(
          architecture: try #require(families.architecture(of: version, modifier: modifier)), version: version, modifier: modifier,
          family: version.rawValue, reference: "\(version.rawValue).ckpt", referencePath: reference)
      }
      let qwen21 = folder.appending(path: "qwen_image_2.1_vae_bf16.safetensors")
      try Self.safetensors(qwen21, [
        "decoder.conv1.weight": [1_152, 64, 1, 3, 3], "decoder.head.2.weight": [4, 144, 1, 3, 3], "conv2.weight": [64, 64, 1, 1, 1],
      ])
      let others = try [candidate(.krea2), candidate(.qwenImage, .qwenimageLayered)]
      guard case .problem(let problem) = VAEImporter.inspect(qwen21, references: others, families: families) else {
        Issue.record("a Qwen Image 2.1 VAE was offered to Wan 2.1's families")
        return
      }
      #expect(problem.contains("Qwen Image 2.1"))
      guard case .vae(_, let candidates) = VAEImporter.inspect(qwen21, references: try others + [candidate(.qwenImage2_1)], families: families) else {
        Issue.record("a Qwen Image 2.1 VAE isn't converted")
        return
      }
      #expect(candidates.map(\.version) == [.qwenImage2_1] && candidates.first?.modifier == SamplerModifier.none)
      #expect(VAEImporter.familyName(of: .qwenImage2_1) == "Qwen Image 2.1")
    }
  }

  @Test func layoutsTheEngineCantConvertAreRefusedWithTheirReason() throws {
    try withTestFolder { folder in
      func problem(_ name: String, _ tensors: [String: [Int]]) throws -> String? {
        let url = folder.appending(path: name)
        try Self.safetensors(url, tensors)
        guard case .problem(let problem) = VAEImporter.inspect(url, references: [], families: VAEFamilies(models: [])) else { return nil }
        return problem
      }
      let diffusers = try problem("wan_diffusers.safetensors", [
        "decoder.conv_in.weight": [384, 16, 3, 3, 3], "decoder.conv_out.weight": [3, 96, 3, 3, 3], "quant_conv.weight": [32, 32, 1, 1, 1],
      ])
      #expect(diffusers?.contains("diffusers layout") == true && diffusers?.contains("original or ComfyUI") == true)
      let flat = try problem("wan_2d.safetensors", ["decoder.conv1.weight": [384, 16, 3, 3], "decoder.head.2.weight": [3, 96, 3, 3]])
      #expect(flat?.contains("2D") == true && flat?.contains("original or ComfyUI") == true)
      // A VAE alone in a family no converter reads.
      let unknown = try problem("other.safetensors", ["decoder.blocks.0.weight": [8, 8], "encoder.blocks.0.weight": [8, 8]])
      #expect(unknown?.contains("isn't one Atelier can convert") == true)
    }
  }

  @Test func onlyAVAEAloneGoesToTheConverter() {
    #expect(VAEImporter.holdsVAEAlone(["decoder.conv_in.weight", "encoder.conv_in.weight", "quant_conv.weight", "model_ema.decay"]))
    #expect(VAEImporter.holdsVAEAlone(["vae.decoder.conv1.weight", "vae.conv2.weight"]))
    #expect(VAEImporter.holdsVAEAlone(["model.decoder.conv_in.weight", "model.encoder.conv_in.weight"]))
    #expect(VAEImporter.holdsVAEAlone(["up_blocks.0.0.weight", "out_block.0.weight", "vquantizer.codebook.weight"]))
    #expect(!VAEImporter.holdsVAEAlone(["first_stage_model.decoder.conv_in.weight", "model.diffusion_model.out.0.weight"]))
    #expect(!VAEImporter.holdsVAEAlone(["encoder.conv_in.weight"]))
    #expect(!VAEImporter.holdsVAEAlone([]))
  }

  @Test func engineErrorsSayWhatIsWrongAndNameTheTensor() throws {
    let candidate = VAEImporter.Candidate(
      architecture: try #require(VAEArchitecture.of(.krea2)), version: .krea2, modifier: .none, family: "Wan 2.1, Qwen Image and Krea 2",
      reference: "qwen_image_vae_f16.ckpt", referencePath: "/x/qwen_image_vae_f16.ckpt")
    func message(_ error: AutoencoderImporter.Error) -> String { VAEImporter.message(for: error, candidate: candidate) }
    #expect(message(.layoutNotSupported(.diffusers)).contains("diffusers layout"))
    #expect(message(.layoutNotSupported(.twoDimensional)).contains("2D"))
    let shape = message(.shapeMismatch(name: "decoder.head.2.weight", expected: [3, 96, 3, 3, 3], actual: [4, 96, 3, 3, 3]))
    #expect(shape.contains("decoder.head.2.weight") && shape.contains("4×96×3×3×3") && shape.contains("qwen_image_vae_f16.ckpt"))
    #expect(message(.unmappedTensors(["decoder.extra.weight"])).contains("decoder.extra.weight"))
    let missing = message(.missingDecoderWeights(["a", "b", "c", "d", "e"]))
    #expect(missing.contains("a, b, c and 2 more"))
    #expect(message(.incompleteEncoder(["encoder.conv1.weight"])).contains("encoder.conv1.weight"))
    let unexpected = message(.unexpectedTensor("__decoder__[t-x]"))
    #expect(unexpected.contains("decoder") && !unexpected.contains("__decoder__"))
    #expect(message(.duplicateTensor("decoder.conv1.weight")).contains("decoder.conv1.weight"))
    #expect(message(.architectureMismatch(detected: .wan2_1)).contains("alpha channel"))
    #expect(message(.architectureMismatch(detected: .ltx2)).contains("LTX-2"))
    #expect(VAEImporter.message(for: CocoaError(.fileReadCorruptFile), candidate: nil).contains("couldn't be read"))
    #expect(VAEImporter.message(for: UnpickleError.dataNotFound, candidate: nil).contains("isn't a PyTorch file Atelier can read"))
    #expect(VAEImporter.message(for: AutoencoderImporter.Error.layoutNotSupported(.diffusers), candidate: nil).hasPrefix("This VAE uses"))
    // LTX-2's audio parts come from its own VAE: without one it's refused, saying so.
    #expect(VAEImporter.noReferenceProblem(family: "LTX-2", versions: [.ltx2]).contains("audio decoder and vocoder"))
    #expect(!VAEImporter.noReferenceProblem(family: "FLUX.2", versions: [.flux2]).contains("audio"))
  }

  @Test func aFLUX2VAEMustHaveTheFamilysLatentStatistics() {
    let expected = VAEImporter.LatentStatistics(mean: [-0.0676, 0.0222, 0.5], std: [1.8029, 1.7786, 0.4])
    let variance = expected.std.map { $0 * $0 - 1e-4 }
    #expect(VAEImporter.batchNormProblem(mean: expected.mean, variance: variance, expected: expected) == nil)
    // A BF16 copy rounds to about 0.4%.
    let rounded = expected.mean.map { $0 * 1.004 }
    #expect(VAEImporter.batchNormProblem(mean: rounded, variance: variance.map { $0 * 1.006 }, expected: expected) == nil)
    // Statistics of its own: refused.
    #expect(VAEImporter.batchNormProblem(mean: expected.mean.map { $0 + 0.1 }, variance: variance, expected: expected) != nil)
    #expect(VAEImporter.batchNormProblem(mean: expected.mean, variance: variance.map { $0 * 1.2 }, expected: expected) != nil)
    #expect(VAEImporter.batchNormProblem(mean: [0], variance: [1], expected: expected) != nil)
  }

  @Test func onlyOneImportWritesAFileAtATime() throws {
    try withTestFolder { folder in
      let reference = folder.appending(path: "own_vae_f16.ckpt").path
      Self.store(reference, Self.decoder)
      let source = folder.appending(path: "source.ckpt")
      Self.store(source.path, Self.decoder)
      let target = folder.appending(path: "busy-vae_f16.ckpt").path
      let candidate = try Self.candidate(.v1, reference: reference)
      // Started from inside another write's progress, which holds the name.
      var inner: Error?
      try VAEImporter.write(source, format: .engine, candidate: candidate, to: target) { value in
        guard value == 0, inner == nil else { return }
        do {
          try VAEImporter.write(source, format: .engine, candidate: candidate, to: target) { _ in }
        } catch {
          inner = error
        }
      }
      guard case .busy? = inner as? VAEImporter.ImportError else {
        Issue.record("a second write of the same file wasn't refused: \(inner.map { "\($0)" } ?? "no error")")
        return
      }
      #expect(FileManager.default.fileExists(atPath: target))
    }
  }

  @Test func looksLikeAVAEOnlyWithCoderParts() {
    #expect(VAEImporter.looksLikeVAE(VAESignature(tensors: [("__decoder__[t-a]", [1]), ("__video_encoder__[t-b]", [1])])))
    #expect(!VAEImporter.looksLikeVAE(VAESignature(tensors: [("__decoder__[t-a]", [1]), ("__dit__[t-b]", [1])])))
    #expect(!VAEImporter.looksLikeVAE(VAESignature(tensors: [("__encoder__[t-a]", [1])])))
  }
}
