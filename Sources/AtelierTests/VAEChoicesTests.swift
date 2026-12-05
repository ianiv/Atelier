@testable import Atelier
@preconcurrency import Diffusion
import Foundation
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
