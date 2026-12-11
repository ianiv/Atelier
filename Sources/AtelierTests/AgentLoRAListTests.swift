@testable import Atelier
@preconcurrency import Diffusion
import Foundation
@preconcurrency import ModelZoo
import Testing

/// list_loras' entries (`AgentTools.loraEntries`): family names in list_models' vocabulary, every
/// family a LoRA applies to, the model filter Create's picker uses, and no paths.
@Suite(.tags(.smoke))
@MainActor
struct AgentLoRAListTests {
  private let flux = ModelZoo.humanReadableNameForVersion(.flux1)
  private let sd1 = ModelZoo.humanReadableNameForVersion(.v1)
  private let h3 = ModelZoo.humanReadableNameForVersion(.minimaxH3)
  private let h3Image = ModelZoo.humanReadableNameForVersion(.minimaxH3Image)

  @Test func versionIsTheReadableFamily() throws {
    let entries = AgentTools.loraEntries([lora("a.ckpt", version: .flux1)], compatible: nil)
    let entry = try #require(entries.first)
    #expect(entry["version"] as? String == flux)
    #expect(entry["versions"] as? [String] == [flux])
    #expect(entry["file"] as? String == "a.ckpt")
    #expect(entry["name"] as? String == "a.ckpt name")
  }

  @Test func aBothH3LoRAListsBothFamilies() throws {
    let both = lora("h3.ckpt", version: .minimaxH3, also: [ModelVersion.minimaxH3Image.rawValue])
    let entry = try #require(AgentTools.loraEntries([both], compatible: nil).first)
    #expect(entry["version"] as? String == h3)
    #expect(entry["versions"] as? [String] == [h3, h3Image])
    #expect(AgentTools.loraEntries([both], compatible: ModelLibrary.loraFamilies(forModel: h3Image, file: nil)).count == 1)
    #expect(AgentTools.loraEntries([both], compatible: ModelLibrary.loraFamilies(forModel: h3, file: nil)).count == 1)
  }

  @Test func filtersToTheModelsFamilies() {
    let loras = [lora("flux.ckpt", version: .flux1), lora("sd.ckpt", version: .v1), lora("xl.ckpt", version: .sdxlBase)]
    let forFlux = AgentTools.loraEntries(loras, compatible: ModelLibrary.loraFamilies(forModel: flux, file: nil))
    #expect(forFlux.compactMap { $0["file"] as? String } == ["flux.ckpt"])
    #expect(AgentTools.loraEntries(loras, compatible: nil).count == 3)
    #expect(AgentTools.loraEntries(loras, compatible: []).isEmpty)
  }

  @Test func aKandinskyModelTakesSD1LoRAs() {
    let kandinsky = ModelZoo.humanReadableNameForVersion(.kandinsky21)
    let loras = [lora("flux.ckpt", version: .flux1), lora("sd.ckpt", version: .v1)]
    let entries = AgentTools.loraEntries(loras, compatible: ModelLibrary.loraFamilies(forModel: kandinsky, file: nil))
    #expect(entries.compactMap { $0["file"] as? String } == ["sd.ckpt"])
  }

  @Test func onlyDownloadedLoRAsAreListed() {
    var missing = lora("missing.ckpt", version: .flux1)
    missing.size = nil
    let entries = AgentTools.loraEntries([missing, lora("here.ckpt", version: .flux1)], compatible: nil)
    #expect(entries.compactMap { $0["file"] as? String } == ["here.ckpt"])
  }

  @Test func weightsFallBackToTheDefaults() throws {
    let entry = try #require(AgentTools.loraEntries([lora("a.ckpt", version: .flux1)], compatible: nil).first)
    #expect(entry["default_weight"] as? Double == 1)
    #expect(entry["weight_range"] as? [Double] == [ModelLibrary.Weight.defaultRange.lowerBound, ModelLibrary.Weight.defaultRange.upperBound])

    var weighted = lora("b.ckpt", version: .flux1)
    weighted.weight = ModelLibrary.Weight(LoRAZoo.Specification.WeightRange(value: 0.6, range: 0...1.25))
    let given = try #require(AgentTools.loraEntries([weighted], compatible: nil).first)
    #expect((given["default_weight"] as? Double).map { abs($0 - 0.6) < 0.0001 } == true)
    #expect(given["weight_range"] as? [Double] == [0, 1.25])
  }

  @Test func triggerWordsComeFromThePrefix() throws {
    var tagged = lora("a.ckpt", version: .flux1)
    tagged.prefix = "l1r4, woman, L1R4"
    let entry = try #require(AgentTools.loraEntries([tagged], compatible: nil).first)
    #expect(entry["prefix"] as? String == "l1r4, woman, L1R4")
    #expect(entry["trigger_words"] as? [String] == ["l1r4", "woman"])
  }

  @Test func noPathIsGiven() throws {
    let entry = try #require(AgentTools.loraEntries([lora("a.ckpt", version: .flux1)], compatible: nil).first)
    #expect(entry["folder"] == nil)
    #expect(Set(entry.keys) == ["file", "name", "version", "versions", "prefix", "trigger_words", "default_weight", "weight_range"])
  }

  private func lora(_ file: String, version: ModelVersion, also: [String] = []) -> ModelLibrary.LoRA {
    ModelLibrary.LoRA(
      name: "\(file) name", file: file, prefix: "", version: version.rawValue, size: 1,
      source: .atelier(URL(fileURLWithPath: "/")), folder: URL(fileURLWithPath: "/Models"), alsoVersions: also)
  }
}
