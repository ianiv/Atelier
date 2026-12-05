@testable import Atelier
@preconcurrency import Diffusion
import Foundation
@preconcurrency import ModelZoo
import Testing

/// `LoRAVersions`: a MiniMax H3 LoRA listed for both H3 Image and H3 video. The key is read from a
/// file anyone can edit, so only the allowed set counts; the engine is told the run's version; the
/// key survives every rewrite of custom_lora.json; and older servers' catalogs still decode.
@Suite(.tags(.smoke))
@MainActor
struct LoRAVersionsTests {
  private let h3 = ModelVersion.minimaxH3.rawValue
  private let h3Image = ModelVersion.minimaxH3Image.rawValue

  // MARK: - The key

  @Test func onlyTheAllowedSetIsRead() {
    #expect(LoRAVersions.alsoVersions(primary: h3, raw: [h3Image]) == [h3Image])
    #expect(LoRAVersions.alsoVersions(primary: h3Image, raw: [h3]) == [h3])
    // Its own version and repeats are dropped.
    #expect(LoRAVersions.alsoVersions(primary: h3, raw: [h3, h3Image, h3Image]) == [h3Image])
    #expect(LoRAVersions.alsoVersions(primary: h3, raw: [h3]).isEmpty)
    // Families that can't share a LoRA, or a set reaching outside the allowed one, count as none.
    #expect(LoRAVersions.alsoVersions(primary: ModelVersion.flux1.rawValue, raw: [h3Image]).isEmpty)
    #expect(LoRAVersions.alsoVersions(primary: h3, raw: [h3Image, ModelVersion.flux1.rawValue]).isEmpty)
    #expect(LoRAVersions.alsoVersions(primary: h3, raw: ["not_a_version"]).isEmpty)
    // Anything but a list of strings.
    #expect(LoRAVersions.alsoVersions(primary: h3, raw: nil).isEmpty)
    #expect(LoRAVersions.alsoVersions(primary: h3, raw: h3Image).isEmpty)
    #expect(LoRAVersions.alsoVersions(primary: h3, raw: [h3Image, 3] as [Any]).isEmpty)
  }

  @Test func entriesAreReadLeniently() {
    let json = """
    [
      {"name": "Both", "file": "both_lora_f16.ckpt", "prefix": "", "version": "minimax_h3", "atelier_also_versions": ["minimax_h3_image"]},
      {"name": "Broken", "file": "broken_lora_f16.ckpt", "prefix": "", "version": "minimax_h3", "atelier_also_versions": "minimax_h3_image"},
      {"name": "Flux", "file": "flux_lora_f16.ckpt", "prefix": "", "version": "flux1", "atelier_also_versions": ["minimax_h3_image"]},
      {"not": "an entry"},
      {"name": "Video", "file": "video_lora_f16.ckpt", "prefix": "", "version": "minimax_h3", "is_lo_ha": false}
    ]
    """
    let entries = ModelLibrary.loraEntries(from: Data(json.utf8))
    #expect(entries.map(\.specification.file) == ["both_lora_f16.ckpt", "broken_lora_f16.ckpt", "flux_lora_f16.ckpt", "video_lora_f16.ckpt"])
    #expect(entries.map(\.also) == [[h3Image], [], [], []])
  }

  // MARK: - The run's version

  @Test func engineVersionFollowsTheRun() {
    let both = (primary: h3, also: [h3Image])
    #expect(LoRAVersions.engineVersion(primary: both.primary, also: both.also, model: h3Image, refiner: nil) == h3Image)
    #expect(LoRAVersions.engineVersion(primary: both.primary, also: both.also, model: h3, refiner: nil) == h3)
    // The model first, then the refiner, else its own.
    #expect(LoRAVersions.engineVersion(primary: both.primary, also: both.also, model: ModelVersion.flux1.rawValue, refiner: h3Image) == h3Image)
    #expect(LoRAVersions.engineVersion(primary: both.primary, also: both.also, model: h3, refiner: h3Image) == h3)
    #expect(LoRAVersions.engineVersion(primary: both.primary, also: both.also, model: ModelVersion.flux1.rawValue, refiner: nil) == h3)
    // A LoRA for one family is left alone.
    #expect(LoRAVersions.engineVersion(primary: h3, also: [], model: h3Image, refiner: nil) == h3)
  }

  @Test func prepareSetsAndClearsTheEngineEntry() {
    let file = "lora_versions_test_\(UUID().uuidString)_lora_f16.ckpt"
    let model = "lora_versions_test_\(UUID().uuidString)_f16.ckpt"
    let other = "lora_versions_test_\(UUID().uuidString)_f16.ckpt"
    ModelZoo.overrideMapping[model] = ModelZoo.Specification(name: "LoRA Versions Test", file: model, prefix: "", version: .minimaxH3Image)
    ModelZoo.overrideMapping[other] = ModelZoo.Specification(name: "LoRA Versions Other", file: other, prefix: "", version: .flux1)
    defer {
      ModelZoo.overrideMapping[model] = nil
      ModelZoo.overrideMapping[other] = nil
      LoRAVersions.load([])
      LoRAVersions.prepare(model: other, refiner: nil, loras: [])
    }
    let specification = LoRAZoo.Specification(name: "Both", file: file, prefix: "word", version: .minimaxH3)
    LoRAVersions.load([LoRAVersions.Entry(specification: specification, also: [h3Image])])
    #expect(LoRAZoo.overrideMapping[file] == nil)

    LoRAVersions.prepare(model: model, refiner: nil, loras: [file])
    #expect(LoRAZoo.overrideMapping[file]?.version == .minimaxH3Image)
    #expect(LoRAZoo.overrideMapping[file]?.prefix == "word")

    // A rename while set: the engine's entry is left alone until the next run, which takes the
    // new details with the run's version.
    var renamed = specification
    renamed.name = "Renamed"
    LoRAVersions.load([LoRAVersions.Entry(specification: renamed, also: [h3Image])])
    #expect(LoRAZoo.overrideMapping[file]?.name == "Both")
    LoRAVersions.prepare(model: model, refiner: nil, loras: [file])
    #expect(LoRAZoo.overrideMapping[file]?.name == "Renamed")
    #expect(LoRAZoo.overrideMapping[file]?.version == .minimaxH3Image)

    // An H3 video run needs no entry of its own.
    ModelZoo.overrideMapping[model]?.version = .minimaxH3
    LoRAVersions.prepare(model: model, refiner: nil, loras: [file])
    #expect(LoRAZoo.overrideMapping[file] == nil)

    // A model it doesn't fit with an H3 Image refiner: the refiner's version.
    ModelZoo.overrideMapping[model]?.version = .minimaxH3Image
    LoRAVersions.prepare(model: other, refiner: model, loras: [file])
    #expect(LoRAZoo.overrideMapping[file]?.version == .minimaxH3Image)
    // Neither fits: its own version, so no entry.
    LoRAVersions.prepare(model: other, refiner: nil, loras: [file])
    #expect(LoRAZoo.overrideMapping[file] == nil)

    // Unlisted for H3 Image: the entry set before stays through the reread (a run may be reading
    // it) and goes at the next run's prepare, even one without the LoRA.
    LoRAVersions.prepare(model: model, refiner: nil, loras: [file])
    #expect(LoRAZoo.overrideMapping[file] != nil)
    LoRAVersions.load([LoRAVersions.Entry(specification: specification)])
    #expect(LoRAZoo.overrideMapping[file] != nil)
    LoRAVersions.prepare(model: other, refiner: nil, loras: [])
    #expect(LoRAZoo.overrideMapping[file] == nil)
  }

  // MARK: - Pickers and filters

  @Test func bothFitsEitherModel() {
    let both = lora(version: h3, also: [h3Image])
    let video = lora(version: h3)
    let imageFamilies = ModelLibrary.loraFamilies(forModel: ModelLibrary.familyName(h3Image))
    let videoFamilies = ModelLibrary.loraFamilies(forModel: ModelLibrary.familyName(h3))
    #expect(both.fits(imageFamilies) && both.fits(videoFamilies))
    #expect(!video.fits(imageFamilies) && video.fits(videoFamilies))
    #expect(!both.fits(ModelLibrary.loraFamilies(forModel: ModelLibrary.familyName(ModelVersion.flux1.rawValue))))
    #expect(both.family == "MiniMax H3 Image and Video")
    #expect(video.family == ModelLibrary.familyName(h3))
    // The LoRAs screen's Family filter matches any of its versions.
    #expect(both.versions.contains(h3Image) && both.versions.contains(h3))
    #expect(!video.versions.contains(h3Image))
  }

  @Test func bothIsOfferedAsAFamily() {
    let choice = ModelLibrary.loraFamilyChoices.first { $0.version == LoRAVersions.bothChoice }
    #expect(choice?.name == "MiniMax H3 Image and Video")
    #expect(ModelLibrary.loraFamilyChoices.count == ModelLibrary.families.count + 1)
    #expect(ModelVersion(rawValue: LoRAVersions.bothChoice) == nil)
  }

  // MARK: - Writing custom_lora.json

  @Test func rewritingKeepsTheKey() throws {
    let existing: [[String: Any]] = [
      ["name": "Both", "file": "both.ckpt", "prefix": "", "version": h3, LoRAVersions.key: [h3Image], "atelier_other": 1, "unknown": true],
      ["name": "Video", "file": "video.ckpt", "prefix": "", "version": h3],
    ]
    let both = LoRAZoo.Specification(name: "Both", file: "both.ckpt", prefix: "", version: .minimaxH3)
    let video = LoRAZoo.Specification(name: "Video", file: "video.ckpt", prefix: "", version: .minimaxH3)
    let added = LoRAZoo.Specification(name: "Added", file: "added.ckpt", prefix: "", version: .flux1)

    // Another entry added: both keep theirs; only Atelier's keys carry over.
    let afterAdd = try LoRAVersions.entries([added, both, video], existing: existing)
    #expect(afterAdd[1][LoRAVersions.key] as? [String] == [h3Image])
    #expect(afterAdd[1]["atelier_other"] as? Int == 1)
    #expect(afterAdd[1]["unknown"] == nil)
    #expect(afterAdd[0][LoRAVersions.key] == nil && afterAdd[2][LoRAVersions.key] == nil)

    // A rename (no `setting`) keeps it too.
    var renamed = both
    renamed.name = "Renamed"
    renamed.prefix = "word"
    let afterRename = try LoRAVersions.entries([renamed, video], existing: existing)
    #expect(afterRename[0]["name"] as? String == "Renamed")
    #expect(afterRename[0]["prefix"] as? String == "word")
    #expect(afterRename[0][LoRAVersions.key] as? [String] == [h3Image])

    // Setting it adds or removes it for that file only.
    let set = try LoRAVersions.entries([both, video], existing: existing, setting: ("video.ckpt", [h3Image]))
    #expect(set[1][LoRAVersions.key] as? [String] == [h3Image])
    #expect(set[0][LoRAVersions.key] as? [String] == [h3Image])
    let cleared = try LoRAVersions.entries([both, video], existing: existing, setting: ("both.ckpt", []))
    #expect(cleared[0][LoRAVersions.key] == nil)

    // Read back as written.
    let data = try JSONSerialization.data(withJSONObject: afterRename)
    #expect(ModelLibrary.loraEntries(from: data).map(\.also) == [[h3Image], []])
  }

  @Test func registeringInAFolderKeepsOtherEntriesKeys() throws {
    try withTestFolder { folder in
      let url = folder.appendingPathComponent("custom_lora.json")
      let json = """
      [
        {"name": "Both", "file": "both.ckpt", "prefix": "", "version": "minimax_h3", "atelier_also_versions": ["minimax_h3_image"], "atelier_note": "kept"},
        "not an entry",
        {"name": "Video", "file": "video.ckpt", "prefix": "", "version": "minimax_h3"}
      ]
      """
      try Data(json.utf8).write(to: url)

      // A new LoRA listed: the others keep their Atelier keys, the stray element goes.
      try ModelLibrary.writeLoRAEntry(
        LoRAZoo.Specification(name: "Added", file: "added.ckpt", prefix: "", version: .minimaxH3), alsoVersions: [h3Image], in: folder)
      var entries = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
      #expect(entries.map { $0["file"] as? String } == ["added.ckpt", "both.ckpt", "video.ckpt"])
      #expect(entries[0][LoRAVersions.key] as? [String] == [h3Image])
      #expect(entries[1][LoRAVersions.key] as? [String] == [h3Image])
      #expect(entries[1]["atelier_note"] as? String == "kept")
      #expect(entries[2][LoRAVersions.key] == nil)

      // A rename (no versions given) keeps its own key.
      try ModelLibrary.writeLoRAEntry(
        LoRAZoo.Specification(name: "Zed", file: "both.ckpt", prefix: "word", version: .minimaxH3), in: folder)
      entries = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
      #expect(entries.map { $0["file"] as? String } == ["added.ckpt", "video.ckpt", "both.ckpt"])
      #expect(entries[2][LoRAVersions.key] as? [String] == [h3Image])
      #expect(entries[2]["atelier_note"] as? String == "kept")
      #expect(ModelLibrary.readLoRAEntries(in: folder).map(\.also) == [[h3Image], [], [h3Image]])
    }
  }

  @Test func aStrayElementCostsOnlyItself() {
    let json = """
    [
      {"name": "Both", "file": "both.ckpt", "prefix": "", "version": "minimax_h3", "atelier_also_versions": ["minimax_h3_image"]},
      42,
      ["also", "not"],
      {"name": "Image", "file": "image.ckpt", "prefix": "", "version": "minimax_h3_image", "atelier_also_versions": ["minimax_h3"]}
    ]
    """
    let entries = ModelLibrary.loraEntries(from: Data(json.utf8))
    #expect(entries.map(\.specification.file) == ["both.ckpt", "image.ckpt"])
    #expect(entries.map(\.also) == [[h3Image], [h3]])
  }

  // MARK: - Remote

  @Test func olderServersCatalogsDecode() throws {
    let old = #"{"file": "a_lora_f16.ckpt", "name": "A", "version": "minimax_h3", "prefix": "", "modifier": "none"}"#
    let info = try JSONDecoder().decode(RemoteLoRAInfo.self, from: Data(old.utf8))
    #expect(info.alsoVersions == nil)
    let new = #"{"file": "a_lora_f16.ckpt", "name": "A", "version": "minimax_h3", "prefix": "", "modifier": "none", "alsoVersions": ["minimax_h3_image"]}"#
    let both = try JSONDecoder().decode(RemoteLoRAInfo.self, from: Data(new.utf8))
    #expect(both.alsoVersions == [h3Image])
    #expect(LoRAVersions.alsoVersions(primary: both.version, raw: both.alsoVersions) == [h3Image])
  }

  private func lora(version: String, also: [String] = []) -> ModelLibrary.LoRA {
    ModelLibrary.LoRA(name: "L", file: "l.ckpt", prefix: "", version: version, size: 1, source: .atelier(URL(fileURLWithPath: "/")), alsoVersions: also)
  }
}
