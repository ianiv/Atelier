@testable import Atelier
@preconcurrency import Diffusion
import Foundation
@preconcurrency import NNC
import Testing

/// The VAE setting's rules that need no model files: which files are candidates for an
/// architecture, what a model switch keeps, and which values name a file at all.
@MainActor @Suite(.tags(.smoke)) struct VAEChoicesTests {
  private static let families = VAEFamilies(models: [
    .init(file: "sdxl.ckpt", version: .sdxlBase, modifier: .none, autoencoder: "sdxl_vae_f16.ckpt"),
    .init(file: "sd.ckpt", version: .v1, modifier: .none, autoencoder: "vae_ft_mse_840000_f16.ckpt"),
    .init(file: "krea.ckpt", version: .krea2, modifier: .none, autoencoder: "qwen_image_vae_f16.ckpt"),
    .init(file: "wan.ckpt", version: .wan21_14b, modifier: .none, autoencoder: "wan_v2.1_video_vae_f16.ckpt"),
    .init(file: "h3.ckpt", version: .minimaxH3Image, modifier: .none, autoencoder: "minimax_h3_image_vae_f16.ckpt"),
  ])

  @Test func candidatesFollowTheirSpecificationOrAnUnambiguousName() throws {
    let wan = try #require(Self.families.architecture(of: .krea2))
    let sdxl = try #require(Self.families.architecture(of: .sdxlBase))
    let h3 = try #require(Self.families.architecture(of: .minimaxH3Image))
    #expect(VAEChoices.isCandidate("wan_v2.1_video_vae_f16.ckpt", of: wan, families: Self.families))
    #expect(VAEChoices.isCandidate("texture_fix_vae_f16.ckpt", of: wan, families: Self.families))
    #expect(VAEChoices.isCandidate("ostris_h3_image_vae_f16.ckpt", of: h3, families: Self.families))
    // Named by another kind of model.
    #expect(!VAEChoices.isCandidate("minimax_h3_image_vae_f16.ckpt", of: wan, families: Self.families))
    // Not a VAE by its name, or not in the engine's format.
    #expect(!VAEChoices.isCandidate("krea_2_q8p.ckpt", of: wan, families: Self.families))
    #expect(!VAEChoices.isCandidate("texture_fix_vae.safetensors", of: wan, families: Self.families))
    // SD 1 and SDXL build one network: an unnamed file could be either's.
    #expect(!VAEChoices.isCandidate("sdxl_vae_fp16_fix_f16.ckpt", of: sdxl, families: Self.families))
    #expect(VAEChoices.isCandidate("sdxl_vae_f16.ckpt", of: sdxl, families: Self.families))
  }

  @Test func aModelSwitchKeepsTheVAEWithinOneArchitecture() {
    let wan = Self.families.architecture(of: .krea2)
    let h3 = Self.families.architecture(of: .minimaxH3Image)
    func after(_ file: String?, from: VAEArchitecture?, to: VAEArchitecture?, toDefault: String?, recommended: String? = nil) -> String? {
      VAEChoices.afterModelSwitch(file, from: from, to: to, toDefault: toDefault, recommended: recommended)
    }
    #expect(after("texture_fix_vae_f16.ckpt", from: wan, to: wan, toDefault: "qwen_image_vae_f16.ckpt") == "texture_fix_vae_f16.ckpt")
    #expect(after("texture_fix_vae_f16.ckpt", from: wan, to: wan, toDefault: "qwen_image_vae_f16.ckpt", recommended: "other_vae_f16.ckpt") == "texture_fix_vae_f16.ckpt")
    #expect(after("texture_fix_vae_f16.ckpt", from: wan, to: h3, toDefault: "minimax_h3_image_vae_f16.ckpt") == nil)
    // The new model's own file is its Model Default.
    #expect(after("wan_v2.1_video_vae_f16.ckpt", from: wan, to: wan, toDefault: "wan_v2.1_video_vae_f16.ckpt") == nil)
    #expect(after(nil, from: wan, to: wan, toDefault: nil) == nil)
    #expect(after("x_vae_f16.ckpt", from: nil, to: nil, toDefault: nil) == nil)
    // Whatever isn't kept becomes the new model's recommended VAE (its Default preset's).
    #expect(after(nil, from: wan, to: wan, toDefault: "qwen_image_vae_f16.ckpt", recommended: "preset_vae_f16.ckpt") == "preset_vae_f16.ckpt")
    #expect(after("texture_fix_vae_f16.ckpt", from: wan, to: h3, toDefault: nil, recommended: "preset_vae_f16.ckpt") == "preset_vae_f16.ckpt")
    #expect(after("wan_v2.1_video_vae_f16.ckpt", from: wan, to: wan, toDefault: "wan_v2.1_video_vae_f16.ckpt", recommended: "preset_vae_f16.ckpt") == "preset_vae_f16.ckpt")
  }

  /// A run's check (`VAEChoices.override`) against stand-in VAE stores, in the order a run meets
  /// its refusals: no VAE, a file in no models folder, a LayerDiffuse LoRA, a file that doesn't fit.
  @Test func aRunRefusesAVAEItCantUseInOrder() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("VAEChoicesTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let decoder: [String: [Int]] = ["__decoder__[t-conv_in-0-0]": [384, 16, 3, 3], "__decoder__[t-conv_out-9-0]": [3, 96, 3, 3]]
    let encoder: [String: [Int]] = ["__encoder__[t-conv_in-0-0]": [96, 3, 3, 3]]
    var wider = decoder
    wider["__decoder__[t-conv_in-0-0]"] = [384, 32, 3, 3]
    let files: [String: [String: [Int]]] = [
      "qwen_image_vae_f16.ckpt": decoder.merging(encoder) { a, _ in a },
      "texture_fix_vae_f16.ckpt": decoder.merging(encoder) { a, _ in a },
      "texture_dec_vae_f16.ckpt": decoder,
      "wide_vae_f16.ckpt": wider,
      "minimax_h3_image_vae_f16.ckpt": decoder.merging(encoder) { a, _ in a },
    ]
    for (file, tensors) in files {
      DynamicGraph().openStore(folder.appendingPathComponent(file).path) { store in
        for (name, shape) in tensors { store.write(name, tensor: Tensor<Float16>(.CPU, format: .NCHW, shape: TensorShape(shape))) }
      }
    }
    let path = { (file: String) in files[file] != nil ? folder.appendingPathComponent(file).path : nil }
    let wan = Self.families.architecture(of: .krea2)
    func check(
      _ file: String, _ architecture: VAEArchitecture?, lora: String? = nil, ownMissing: Bool = false
    ) -> Result<VAEChoices.Override, VAEChoices.Refusal> {
      Result { () throws(VAEChoices.Refusal) in
        try VAEChoices.override(
          file: file, modelName: "Krea 2", architecture: architecture, own: "qwen_image_vae_f16.ckpt", decoderLoRA: lora,
          families: Self.families, path: { ownMissing && $0 == "qwen_image_vae_f16.ckpt" ? nil : path($0) })
      }
    }
    func refusal(_ result: Result<VAEChoices.Override, VAEChoices.Refusal>) -> String? {
      if case .failure(let refusal) = result { refusal.message } else { nil }
    }
    #expect(refusal(check("gone_vae_f16.ckpt", nil, lora: "Layer")) == "Krea 2 has no VAE, so it can't use gone_vae_f16. Set VAE to Model Default.")
    #expect(refusal(check("gone_vae_f16.ckpt", wan, lora: "Layer"))?.hasPrefix("The VAE gone_vae_f16 isn't in any models folder.") == true)
    #expect(refusal(check("wide_vae_f16.ckpt", wan, lora: "Layer"))?.hasPrefix("Layer brings its own decoder") == true)
    #expect(refusal(check("wide_vae_f16.ckpt", wan, ownMissing: true)) == "Krea 2's own VAE, qwen_image_vae_f16, isn't in any models folder, so it can't run, with that VAE or another.")
    #expect(refusal(check("texture_fix_vae_f16.ckpt", wan, ownMissing: true))?.hasPrefix("Krea 2's own VAE") == true)
    #expect(refusal(check("wide_vae_f16.ckpt", wan))?.hasPrefix("The VAE wide_vae_f16 doesn't fit Krea 2.") == true)
    // Named by another kind of model: it doesn't fit, whatever its tensors.
    #expect(refusal(check("minimax_h3_image_vae_f16.ckpt", wan))?.hasPrefix("The VAE minimax_h3_image_vae_f16 doesn't fit") == true)
    #expect(try check("texture_fix_vae_f16.ckpt", wan).get() == .init(decoding: "texture_fix_vae_f16.ckpt", encoding: "texture_fix_vae_f16.ckpt"))
    #expect(try check("texture_dec_vae_f16.ckpt", wan).get() == .init(decoding: "texture_dec_vae_f16.ckpt", encoding: nil))
    #expect(try check("qwen_image_vae_f16.ckpt", wan).get() == .none)
    // Stable Cascade encodes with its stage C model, so a file only decodes there.
    let cascade = try #require(VAEArchitecture.of(.wurstchenStageC))
    #expect(try check("texture_fix_vae_f16.ckpt", cascade).get() == .init(decoding: "texture_fix_vae_f16.ckpt", encoding: nil))
  }

  /// A model's own VAE is the file its specification names, present or not: never the engine's
  /// Stable Diffusion fallback for a model of another kind (Krea 2 names Qwen Image's).
  @Test func aModelsOwnVAEIsTheOneItsSpecificationNames() throws {
    #expect(VAEChoices.modelDefault(named: "qwen_image_vae_f16.ckpt") == "qwen_image_vae_f16.ckpt")
    #expect(VAEChoices.modelDefault(named: nil) == "vae_ft_mse_840000_f16.ckpt")
    let wan = try #require(Self.families.architecture(of: .krea2))
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("VAEChoicesTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let decoder: [String: [Int]] = ["__decoder__[t-conv_in-0-0]": [384, 16, 3, 3]]
    for file in ["qwen_image_vae_f16.ckpt", "texture_fix_vae_f16.ckpt"] {
      DynamicGraph().openStore(folder.appendingPathComponent(file).path) { store in
        for (name, shape) in decoder { store.write(name, tensor: Tensor<Float16>(.CPU, format: .NCHW, shape: TensorShape(shape))) }
      }
    }
    let files: Set = ["qwen_image_vae_f16.ckpt", "texture_fix_vae_f16.ckpt"]
    func offer(present: Set<String>) -> VAEChoices.Offer {
      VAEChoices.offer(
        modelName: "Krea 2", architecture: wan, own: "qwen_image_vae_f16.ckpt", files: files, families: Self.families,
        path: { present.contains($0) ? folder.appendingPathComponent($0).path : nil })
    }
    let complete = offer(present: files)
    // A run needs the model's own file, whether its specification names it or not.
    let present = { (file: String) in files.contains(file) ? folder.appendingPathComponent(file).path : nil }
    #expect(VAEChoices.ownVAEMissing(modelName: "Krea 2", own: "qwen_image_vae_f16.ckpt", path: present) == nil)
    #expect(VAEChoices.ownVAEMissing(modelName: "Krea 2", own: "qwen_image_vae_f16.ckpt", path: { _ in nil }) == "Krea 2's own VAE, qwen_image_vae_f16, isn't in any models folder, so it can't run, with that VAE or another.")
    #expect(VAEChoices.ownVAEMissing(modelName: "SD 1.5", own: VAEChoices.modelDefault(named: nil), path: present) == "SD 1.5's own VAE, vae_ft_mse_840000_f16, isn't in any models folder, so it can't run, with that VAE or another.")
    #expect(complete.modelDefault == "qwen_image_vae_f16.ckpt")
    #expect(complete.options.map(\.file) == ["texture_fix_vae_f16.ckpt"])
    #expect(complete.unavailableReason == nil)
    // Without its own VAE nothing is offered, and the row says why.
    let missing = offer(present: ["texture_fix_vae_f16.ckpt"])
    #expect(missing.modelDefault == "qwen_image_vae_f16.ckpt")
    #expect(missing.options.isEmpty)
    #expect(missing.unavailableReason == "Krea 2's own VAE, qwen_image_vae_f16, isn't in any models folder, so it can't run, with that VAE or another.")
    let descriptor = try #require(SettingsRegistry.byID["autoencoder"])
    #expect(descriptor.unavailable?(SettingContext(models: [], files: [], modelName: "Krea 2", vae: missing)) == missing.unavailableReason)
  }

  @Test func onlyPlainFileNamesNameAFile() {
    #expect(VAEChoices.validFile("ostris_h3_image_vae_f16.ckpt") == "ostris_h3_image_vae_f16.ckpt")
    for bad in [nil, "", "..", "a/b.ckpt", "/Volumes/x/vae.ckpt", "..\\vae.ckpt", String(repeating: "v", count: 300)] {
      #expect(VAEChoices.validFile(bad) == nil)
    }
  }

  @Test func theSettingReadsAndWritesItsFile() throws {
    let descriptor = try #require(SettingsRegistry.byID["autoencoder"])
    #expect(descriptor.section == .essentials)
    #expect(descriptor.applies(ModelTraits(version: "HiDream O1")))
    #expect(descriptor.read(["autoencoder": .string("x_vae_f16.ckpt")]) == .string("x_vae_f16.ckpt"))
    let context = SettingContext(
      models: [], files: ["texture_fix_vae_f16.ckpt"], modelName: "Krea 2",
      vae: VAEChoices.Offer(modelDefault: "qwen_image_vae_f16.ckpt", options: []))
    #expect(descriptor.noneTitle?(context) == "Model Default (qwen_image_vae_f16)")
    #expect(descriptor.unavailable?(context) == "No other VAEs fit Krea 2.")
    #expect(descriptor.unlistedTitle?(context, "gone_vae_f16.ckpt") == "gone_vae_f16 (missing)")
    #expect(descriptor.unlistedTitle?(context, "texture_fix_vae_f16.ckpt") == "texture_fix_vae_f16 (doesn't fit)")
    let none = SettingContext(models: [], files: [], vae: VAEChoices.Offer.none)
    #expect(descriptor.unavailable?(none) == "This model has no VAE.")
  }
}
