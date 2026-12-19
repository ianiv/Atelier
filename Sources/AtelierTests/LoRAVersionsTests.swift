@testable import Atelier
@preconcurrency import Diffusion
import Foundation
@preconcurrency import ModelZoo
import Testing

/// `LoRAVersions`: a MiniMax H3 LoRA listed for both H3 Image and H3 video. The key is read from a
/// file anyone can edit, so only the allowed set counts; the engine is told the run's version; the
/// key survives every rewrite of custom_lora.json; and older servers' catalogs still decode. Also
/// an Ideogram 4 LoRA trained for 4.0 or 4.6 dev: offered and run only with that version.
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

  @Test func entriesAreReadLeniently() throws {
    let json = """
    [
      {"name": "Both", "file": "both_lora_f16.ckpt", "prefix": "", "version": "minimax_h3", "atelier_also_versions": ["minimax_h3_image"]},
      {"name": "Broken", "file": "broken_lora_f16.ckpt", "prefix": "", "version": "minimax_h3", "atelier_also_versions": "minimax_h3_image"},
      {"name": "Flux", "file": "flux_lora_f16.ckpt", "prefix": "", "version": "flux1", "atelier_also_versions": ["minimax_h3_image"]},
      {"not": "an entry"},
      {"name": "Video", "file": "video_lora_f16.ckpt", "prefix": "", "version": "minimax_h3", "is_lo_ha": false}
    ]
    """
    let entries = try #require(ModelRegistry.parseDrawThingsList(Data(json.utf8)))
    let decoded = ModelRegistry.decodeLoRAs(entries).compactMap(\.self)
    #expect(decoded.map(\.specification.file) == ["both_lora_f16.ckpt", "broken_lora_f16.ckpt", "flux_lora_f16.ckpt", "video_lora_f16.ckpt"])
    #expect(decoded.map(\.also) == [[h3Image], [], [], []])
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
    let imageFamilies = ModelLibrary.loraFamilies(forModel: ModelLibrary.familyName(h3Image), file: nil)
    let videoFamilies = ModelLibrary.loraFamilies(forModel: ModelLibrary.familyName(h3), file: nil)
    #expect(both.fits(imageFamilies) && both.fits(videoFamilies))
    #expect(!video.fits(imageFamilies) && video.fits(videoFamilies))
    #expect(!both.fits(ModelLibrary.loraFamilies(forModel: ModelLibrary.familyName(ModelVersion.flux1.rawValue), file: nil)))
    #expect(both.family == "MiniMax H3 Image and Video")
    #expect(video.family == ModelLibrary.familyName(h3))
    // The LoRAs screen's Family filter matches any of its versions.
    #expect(both.versions.contains(h3Image) && both.versions.contains(h3))
    #expect(!video.versions.contains(h3Image))
  }

  @Test func bothIsOfferedAsAFamily() {
    let choice = ModelLibrary.loraFamilyChoices.first { $0.version == LoRAVersions.bothChoice }
    #expect(choice?.name == "MiniMax H3 Image and Video")
    // Both, and Ideogram 4.0 and 4.6 dev each, whose 4.6 dev tag is Ideogram 4.6's own version.
    #expect(ModelLibrary.loraFamilyChoices.count == ModelLibrary.families.count + 2)
    #expect(ModelVersion(rawValue: LoRAVersions.bothChoice) == nil)
  }

  // MARK: - Writing Atelier's file

  @Test func registeringInAFolderKeepsOtherEntriesKeys() throws {
    try withTestFolder { folder in
      let json = """
      {"loras": [
        {"name": "Both", "file": "both.ckpt", "prefix": "", "version": "minimax_h3", "atelier_also_versions": ["minimax_h3_image"], "atelier_note": "kept", "unknown": true},
        "not an entry",
        {"name": "Video", "file": "video.ckpt", "prefix": "", "version": "minimax_h3"}
      ]}
      """
      try Data(json.utf8).write(to: ModelRegistry.url(in: folder))
      let added = try ModelRegistry.entry(LoRAZoo.Specification(name: "Added", file: "added.ckpt", prefix: "", version: .minimaxH3))
      // A new LoRA listed: the others are kept as written, the stray element too.
      try ModelRegistry.edit(folder: folder) { $0.upsert(added, .lora, alsoVersions: [h3Image]) }
      var file = try #require(try ModelRegistry.read(folder: folder))
      #expect(file.loras.map(\.file) == ["both.ckpt", nil, "video.ckpt", "added.ckpt"])
      #expect(file.loras[1] == .string("not an entry"))
      #expect(file.loras[0]["unknown"] == .bool(true))
      #expect(ModelRegistry.decodeLoRAs(file.loras).map { $0?.also } == [[h3Image], nil, [], [h3Image]])

      // A rename (no versions given) keeps its own key and the rest of the entry.
      let renamed = try ModelRegistry.entry(LoRAZoo.Specification(name: "Zed", file: "both.ckpt", prefix: "word", version: .minimaxH3))
      try ModelRegistry.edit(folder: folder) { $0.upsert(renamed, .lora) }
      file = try #require(try ModelRegistry.read(folder: folder))
      #expect(file.loras[0]["name"] == .string("Zed"))
      #expect(file.loras[0][LoRAVersions.key] == .array([.string(h3Image)]))
      #expect(file.loras[0]["atelier_note"] == .string("kept"))
      // Setting none removes it for that file only.
      try ModelRegistry.edit(folder: folder) { $0.upsert(renamed, .lora, alsoVersions: []) }
      file = try #require(try ModelRegistry.read(folder: folder))
      #expect(ModelRegistry.decodeLoRAs(file.loras).map { $0?.also } == [[], nil, [], [h3Image]])
    }
  }

  @Test func aStrayElementCostsOnlyItself() throws {
    let json = """
    [
      {"name": "Both", "file": "both.ckpt", "prefix": "", "version": "minimax_h3", "atelier_also_versions": ["minimax_h3_image"]},
      42,
      ["also", "not"],
      {"name": "Image", "file": "image.ckpt", "prefix": "", "version": "minimax_h3_image", "atelier_also_versions": ["minimax_h3"]}
    ]
    """
    let entries = try #require(ModelRegistry.parseDrawThingsList(Data(json.utf8)))
    let decoded = ModelRegistry.decodeLoRAs(entries).compactMap(\.self)
    #expect(decoded.map(\.specification.file) == ["both.ckpt", "image.ckpt"])
    #expect(decoded.map(\.also) == [[h3Image], [h3]])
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

  // MARK: - Ideogram 4.0 and 4.6 dev

  private let ideogram = ModelVersion.ideogram4.rawValue
  private let ideogram46 = ModelVersion.ideogram4_6.rawValue
  private let tag40 = LoRAVersions.ideogram40
  private let tag46 = LoRAVersions.ideogram46

  @Test func onlyAnIdeogramVersionIsReadAsTrainedFor() throws {
    #expect(LoRAVersions.trainedFor(primary: ideogram, raw: tag46) == tag46)
    #expect(LoRAVersions.trainedFor(primary: ideogram, raw: tag40) == tag40)
    #expect(LoRAVersions.trainedFor(primary: ideogram46, raw: tag46) == tag46)
    // Another family's LoRA, or a value that isn't one of the two, counts as none.
    #expect(LoRAVersions.trainedFor(primary: ModelVersion.zImage.rawValue, raw: tag46) == nil)
    #expect(LoRAVersions.trainedFor(primary: ideogram, raw: "ideogram_4") == nil)
    #expect(LoRAVersions.trainedFor(primary: ideogram, raw: "ideogram4.6") == nil)
    #expect(LoRAVersions.trainedFor(primary: ideogram, raw: [tag46]) == nil)
    #expect(LoRAVersions.trainedFor(primary: ideogram, raw: nil) == nil)
    #expect(LoRAVersions.trainedFor(primary: ideogram, raw: 4.6) == nil)

    let json = """
    [
      {"name": "New", "file": "new.ckpt", "prefix": "", "version": "ideogram_4", "atelier_trained_for": "ideogram_4.6"},
      {"name": "Old", "file": "old.ckpt", "prefix": "", "version": "ideogram_4", "atelier_trained_for": "ideogram_4.0"},
      {"name": "Plain", "file": "plain.ckpt", "prefix": "", "version": "ideogram_4"},
      {"name": "Odd", "file": "odd.ckpt", "prefix": "", "version": "ideogram_4", "atelier_trained_for": ["ideogram_4.6"]},
      {"name": "Z", "file": "z.ckpt", "prefix": "", "version": "z_image", "atelier_trained_for": "ideogram_4.6"}
    ]
    """
    let entries = try #require(ModelRegistry.parseDrawThingsList(Data(json.utf8)))
    let decoded = ModelRegistry.decodeLoRAs(entries).compactMap(\.self)
    #expect(decoded.map(\.specification.file) == ["new.ckpt", "old.ckpt", "plain.ckpt", "odd.ckpt", "z.ckpt"])
    #expect(decoded.map(\.trainedFor) == [tag46, tag40, nil, nil, nil])
    // Entries from before the engine had Ideogram 4.6 read as it takes them: one trained for 4.6
    // is 4.6's, one trained for neither is listed for both.
    #expect(decoded.map(\.specification.version.rawValue) == [ideogram46, ideogram, ideogram, ideogram, "z_image"])
    #expect(decoded.map(\.also) == [[], [], [ideogram46], [ideogram46], []])
  }

  /// The migration changes only the entry in memory: the list keeps what it says.
  @Test func oldIdeogramEntriesAreLeftAsWritten() throws {
    try withTestFolder { folder in
      let text = #"{"format": 1, "loras": [{"name": "P", "file": "p.ckpt", "prefix": "", "version": "ideogram_4"}, {"name": "N", "file": "n.ckpt", "prefix": "", "version": "ideogram_4", "atelier_trained_for": "ideogram_4.6"}]}"#
      try Data(text.utf8).write(to: ModelRegistry.url(in: folder))
      let file = try #require(try ModelRegistry.read(folder: folder))
      let decoded = ModelRegistry.decodeLoRAs(file.loras).compactMap(\.self)
      #expect(decoded.map(\.specification.version) == [.ideogram4, .ideogram4_6])
      #expect(decoded.map(\.also) == [[ideogram46], []])
      #expect(String(decoding: try Data(contentsOf: ModelRegistry.url(in: folder)), as: UTF8.self) == text)
      // An entry the new engine wrote is taken as it is.
      let written = ModelRegistry.decodeLoRAs([.object(["name": .string("W"), "file": .string("w.ckpt"), "prefix": .string(""), "version": .string(ideogram46)])])
      #expect(written.first??.specification.version == .ideogram4_6 && written.first??.also == [])
      #expect(LoRAVersions.alsoVersions(primary: ideogram, raw: [ideogram46]) == [ideogram46])
      #expect(LoRAVersions.alsoVersions(primary: ideogram46, raw: [ideogram]) == [ideogram])
      #expect(LoRAVersions.alsoVersions(primary: ideogram, raw: [h3Image]) == [])
    }
  }

  /// A server's LoRAs, which an older server lists as the entries it read, migrate as an entry does.
  @Test func serverLoRAsMigrateAsEntriesDo() {
    func migrated(_ version: String, _ also: [String], _ trainedFor: String?) -> [String] {
      let migrated = LoRAVersions.migrated(version: version, also: also, trainedFor: trainedFor)
      return [migrated.version] + migrated.also
    }
    #expect(migrated(ideogram, [], nil) == [ideogram, ideogram46])
    #expect(migrated(ideogram, [], tag40) == [ideogram])
    #expect(migrated(ideogram, [], tag46) == [ideogram46])
    #expect(migrated(ideogram, [ideogram46], nil) == [ideogram, ideogram46])
    #expect(migrated(ideogram46, [], tag46) == [ideogram46])
    #expect(migrated(h3Image, [], nil) == [h3Image])
    for trainedFor in [nil, tag40, tag46] {
      let specification = LoRAZoo.Specification(name: "L", file: "l.ckpt", prefix: "", version: .ideogram4)
      let entry = LoRAVersions.migrated(LoRAVersions.Entry(specification: specification, trainedFor: trainedFor))
      #expect([entry.specification.version.rawValue] + entry.also == migrated(ideogram, [], trainedFor))
    }
  }

  /// LoRAs as their entries decode (`LoRAVersions.migrated`): untagged ones listed for both
  /// versions, ones trained for 4.6 as 4.6's.
  @Test func familiesFollowTheVersions() {
    let untagged = lora(version: ideogram, also: [ideogram46])
    let old = lora(version: ideogram, trainedFor: tag40)
    let new = lora(version: ideogram46, trainedFor: tag46)
    #expect(untagged.family == "Ideogram 4.0 and 4.6 dev" && untagged.families == ["Ideogram 4", "Ideogram 4.6"])
    #expect(old.family == "Ideogram 4.0" && old.families == ["Ideogram 4"])
    #expect(new.family == "Ideogram 4.6 dev" && new.families == ["Ideogram 4.6"])
    #expect(LoRAVersions.familyName(primary: ideogram, also: [], trainedFor: tag46) == "Ideogram 4.6 dev")
    #expect(LoRAVersions.familyName(primary: ideogram, also: []) == "Ideogram 4")
    #expect(LoRAVersions.familyName(primary: ideogram, also: [ideogram46]) == "Ideogram 4.0 and 4.6 dev")
  }

  /// A 4.0 and a 4.6 dev model, and a 4.6 dev model a server lists as Ideogram 4 with `.kontext`,
  /// each with an untagged, a 4.0 and a 4.6 LoRA, alone and with a refiner.
  @Test func eachVersionTakesItsOwnAndUntaggedLoRAs() {
    let model40 = "lora_versions_test_\(UUID().uuidString)_ideogram40_f16.ckpt"
    let model46 = "lora_versions_test_\(UUID().uuidString)_ideogram46_f16.ckpt"
    let legacy46 = "lora_versions_test_\(UUID().uuidString)_ideogram46_legacy_f16.ckpt"
    let flux = "lora_versions_test_\(UUID().uuidString)_flux_f16.ckpt"
    ModelZoo.overrideMapping[model40] = ModelZoo.Specification(name: "Ideogram 4.0 Test", file: model40, prefix: "", version: .ideogram4)
    ModelZoo.overrideMapping[model46] = ModelZoo.Specification(name: "Ideogram 4.6 Test", file: model46, prefix: "", version: .ideogram4_6)
    ModelZoo.overrideMapping[legacy46] = ModelZoo.Specification(
      name: "Ideogram 4.6 Legacy Test", file: legacy46, prefix: "", version: .ideogram4, modifier: .kontext)
    ModelZoo.overrideMapping[flux] = ModelZoo.Specification(name: "Flux Test", file: flux, prefix: "", version: .flux1)
    defer { for file in [model40, model46, legacy46, flux] { ModelZoo.overrideMapping[file] = nil } }
    let name40 = ModelZoo.humanReadableNameForVersion(.ideogram4)
    let name46 = ModelZoo.humanReadableNameForVersion(.ideogram4_6)
    let fluxName = ModelZoo.humanReadableNameForVersion(.flux1)
    let untagged = lora(version: ideogram, also: [ideogram46])
    let old = lora(version: ideogram, trainedFor: tag40)
    let new = lora(version: ideogram46, trainedFor: tag46)

    let for40 = ModelLibrary.loraFamilies(forModel: name40, file: model40)
    let for46 = ModelLibrary.loraFamilies(forModel: name46, file: model46)
    #expect(untagged.fits(for40) && old.fits(for40) && !new.fits(for40))
    #expect(untagged.fits(for46) && !old.fits(for46) && new.fits(for46))
    let forLegacy46 = ModelLibrary.loraFamilies(forModel: name40, file: legacy46)
    #expect(forLegacy46 == for46)
    #expect(untagged.fits(forLegacy46) && !old.fits(forLegacy46) && new.fits(forLegacy46))
    // A refiner's version counts too.
    let fluxWith46 = ModelLibrary.loraFamilies(forModel: fluxName, file: flux, refiner: name46, refinerFile: model46)
    #expect(untagged.fits(fluxWith46) && !old.fits(fluxWith46) && new.fits(fluxWith46))
    let both = ModelLibrary.loraFamilies(forModel: name40, file: model40, refiner: name46, refinerFile: model46)
    #expect(untagged.fits(both) && old.fits(both) && new.fits(both))
    #expect(!new.fits(ModelLibrary.loraFamilies(forModel: fluxName, file: flux)))

    #expect(LoRAVersions.ideogramVersion(ofModel: model40) == tag40)
    #expect(LoRAVersions.ideogramVersion(ofModel: model46) == tag46)
    #expect(LoRAVersions.ideogramVersion(ofModel: legacy46) == tag46)
    #expect(LoRAVersions.ideogramVersion(ofModel: flux) == nil)
  }

  @Test func aRunLeavesOutLoRAsForTheOtherVersion() {
    let tags = ["new.ckpt": tag46, "old.ckpt": tag40]
    let trainedFor = { (file: String) in tags[file] }
    let loras = ["new.ckpt", "old.ckpt", "plain.ckpt", "new.ckpt"]
    #expect(LoRAVersions.skipped(loras: loras, trainedFor: trainedFor, model: tag40, refiner: nil) == ["new.ckpt"])
    #expect(LoRAVersions.skipped(loras: loras, trainedFor: trainedFor, model: tag46, refiner: nil) == ["old.ckpt"])
    // The refiner's version keeps its LoRAs; either keeps them with both.
    #expect(LoRAVersions.skipped(loras: loras, trainedFor: trainedFor, model: nil, refiner: tag46) == ["old.ckpt"])
    #expect(LoRAVersions.skipped(loras: loras, trainedFor: trainedFor, model: tag40, refiner: tag46).isEmpty)
    // No Ideogram 4 model in the run: the engine's own filter skips them, not this.
    #expect(LoRAVersions.skipped(loras: loras, trainedFor: trainedFor, model: nil, refiner: nil).isEmpty)
  }

  @Test func aRunGoesByTheLoadedLists() {
    let model40 = "lora_versions_test_\(UUID().uuidString)_ideogram40_f16.ckpt"
    let model46 = "lora_versions_test_\(UUID().uuidString)_ideogram46_f16.ckpt"
    let new = "lora_versions_test_\(UUID().uuidString)_lora_f16.ckpt"
    let plain = "lora_versions_test_\(UUID().uuidString)_lora_f16.ckpt"
    ModelZoo.overrideMapping[model40] = ModelZoo.Specification(name: "Ideogram 4.0 Test", file: model40, prefix: "", version: .ideogram4)
    ModelZoo.overrideMapping[model46] = ModelZoo.Specification(name: "Ideogram 4.6 Test", file: model46, prefix: "", version: .ideogram4_6)
    defer {
      ModelZoo.overrideMapping[model40] = nil
      ModelZoo.overrideMapping[model46] = nil
      LoRAVersions.load([])
    }
    LoRAVersions.load([
      LoRAVersions.Entry(specification: LoRAZoo.Specification(name: "New", file: new, prefix: "", version: .ideogram4), trainedFor: tag46),
      LoRAVersions.Entry(specification: LoRAZoo.Specification(name: "Plain", file: plain, prefix: "", version: .ideogram4)),
    ])
    #expect(LoRAVersions.skipped(model: model40, refiner: nil, loras: [new, plain]) == [new])
    #expect(LoRAVersions.skipped(model: model46, refiner: nil, loras: [new, plain]).isEmpty)
    #expect(LoRAVersions.skipped(model: model40, refiner: model46, loras: [new, plain]).isEmpty)
  }

  @Test func importChoicesNameAndTagTheVersion() {
    let names = Dictionary(ModelLibrary.loraFamilyChoices.map { ($0.version, $0.name) }) { first, _ in first }
    #expect(names[ideogram] == "Ideogram 4.0 and 4.6 dev")
    #expect(names[tag40] == "Ideogram 4.0")
    #expect(names[tag46] == "Ideogram 4.6 dev")
    // The 4.6 dev tag is the engine's own version name for it; 4.0's isn't one.
    #expect(ModelVersion(rawValue: tag40) == nil && ModelVersion(rawValue: tag46) == .ideogram4_6)
    // Models' menu is the plain families, Ideogram 4.6 among them under its own name.
    #expect(!ModelLibrary.families.contains { $0.version == tag40 })
    #expect(ModelLibrary.families.first { $0.version == ideogram46 }?.name == "Ideogram 4.6")
    #expect(ModelLibrary.loraFamilyChoices.filter { $0.version == ideogram46 }.count == 1)

    let new = LoRAVersions.importChoice(tag46)
    #expect(new?.version == .ideogram4_6 && new?.trainedFor == tag46 && new?.also == [])
    #expect(LoRAVersions.importChoice(tag40)?.trainedFor == tag40)
    let plain = LoRAVersions.importChoice(ideogram)
    #expect(plain?.version == .ideogram4 && plain?.trainedFor == nil)
    let both = LoRAVersions.importChoice(LoRAVersions.bothChoice)
    #expect(both?.version == .minimaxH3 && both?.also == [h3Image] && both?.trainedFor == nil)
    #expect(LoRAVersions.importChoice("not_a_family") == nil)
  }

  @Test func theTrainedVersionChangesOnlyByImport() throws {
    try withTestFolder { folder in
      let entry = try ModelRegistry.entry(LoRAZoo.Specification(name: "New", file: "new.ckpt", prefix: "", version: .ideogram4))
      try ModelRegistry.edit(folder: folder) { $0.upsert(entry, .lora, alsoVersions: [], trainedFor: tag46) }
      var file = try #require(try ModelRegistry.read(folder: folder))
      #expect(file.loras[0][LoRAVersions.trainedForKey] == .string(tag46))
      #expect(ModelRegistry.decodeLoRAs(file.loras).map { $0?.trainedFor } == [tag46])

      // A rename or new trigger words (no versions given) keep it.
      let renamed = try ModelRegistry.entry(LoRAZoo.Specification(name: "Renamed", file: "new.ckpt", prefix: "word", version: .ideogram4))
      try ModelRegistry.edit(folder: folder) { $0.upsert(renamed, .lora) }
      file = try #require(try ModelRegistry.read(folder: folder))
      #expect(file.loras[0]["name"] == .string("Renamed"))
      #expect(file.loras[0][LoRAVersions.trainedForKey] == .string(tag46))
      try ModelRegistry.edit(folder: folder) { file in
        _ = file.update("new.ckpt", .lora) { $0["prefix"] = .string("other") }
      }
      file = try #require(try ModelRegistry.read(folder: folder))
      #expect(file.loras[0][LoRAVersions.trainedForKey] == .string(tag46))

      // An import that gives the versions sets it, or removes it when there's none.
      try ModelRegistry.edit(folder: folder) { $0.upsert(renamed, .lora, alsoVersions: [], trainedFor: tag40) }
      file = try #require(try ModelRegistry.read(folder: folder))
      #expect(ModelRegistry.decodeLoRAs(file.loras).map { $0?.trainedFor } == [tag40])
      // Other versions given without it leave it alone; `.some(nil)` removes it.
      try ModelRegistry.edit(folder: folder) { $0.upsert(renamed, .lora, alsoVersions: []) }
      file = try #require(try ModelRegistry.read(folder: folder))
      #expect(file.loras[0][LoRAVersions.trainedForKey] == .string(tag40))
      try ModelRegistry.edit(folder: folder) { $0.upsert(renamed, .lora, trainedFor: .some(nil)) }
      file = try #require(try ModelRegistry.read(folder: folder))
      #expect(file.loras[0][LoRAVersions.trainedForKey] == nil)
    }
  }

  /// Draw Things import's listing of a converted LoRA (`ModelLibrary.listConverted`, which
  /// `registerConverted(loRA:)` writes), from its Model Family choices.
  @Test func listingAConvertedLoRASetsAndClearsTheTrainedVersion() throws {
    try withTestFolder { folder in
      func list(_ choice: String) throws -> RegistryFile {
        let picked = try #require(LoRAVersions.importChoice(choice))
        try ModelRegistry.edit(folder: folder) {
          try ModelLibrary.listConverted(
            loRA: "weird_lora_f16.ckpt", version: picked.version, alsoVersions: picked.also, trainedFor: picked.trainedFor,
            origin: "listed", in: &$0)
        }
        return try #require(try ModelRegistry.read(folder: folder))
      }
      var file = try list(tag46)
      #expect(file.loras.count == 1)
      #expect(file.loras[0]["version"] == .string(ideogram46))
      #expect(file.loras[0][LoRAVersions.trainedForKey] == .string(tag46))
      #expect(ModelRegistry.decodeLoRAs(file.loras).map { $0?.trainedFor } == [tag46])
      // Listed again as Ideogram 4.0 and 4.6 dev: the same entry, untagged.
      file = try list(ideogram)
      #expect(file.loras.count == 1)
      #expect(file.loras[0][LoRAVersions.trainedForKey] == nil)
      #expect(ModelRegistry.decodeLoRAs(file.loras).map { $0?.trainedFor } == [nil])
      // A tag for another family is never written.
      file = try list(tag40)
      #expect(file.loras[0][LoRAVersions.trainedForKey] == .string(tag40))
      file = try list(ModelVersion.zImage.rawValue)
      #expect(file.loras[0][LoRAVersions.trainedForKey] == nil)
    }
  }

  /// `runImports`' plan for each file: a picked family wins over what the header said.
  @Test func aPickedFamilyOverridesTheHeadersTag() {
    let plain = LoRAVersions.importChoice(ideogram)
    let forced = LoRAVersions.importPlan(choice: plain, version: nil, isBothH3: false, trainedFor: tag46)
    #expect(forced.version == .ideogram4 && forced.trainedFor == nil && !forced.isBothH3)
    let new = LoRAVersions.importPlan(choice: LoRAVersions.importChoice(tag46), version: nil, isBothH3: false, trainedFor: tag40)
    #expect(new.version == .ideogram4_6 && new.trainedFor == tag46)
    let both = LoRAVersions.importPlan(choice: LoRAVersions.importChoice(LoRAVersions.bothChoice), version: .minimaxH3Image, isBothH3: false, trainedFor: nil)
    #expect(both.version == .minimaxH3 && both.isBothH3)
    // Detect automatically: the header's tag, the family left to the engine.
    let detected = LoRAVersions.importPlan(choice: nil, version: nil, isBothH3: false, trainedFor: tag46)
    #expect(detected.version == nil && detected.trainedFor == tag46)
  }

  @Test func olderServersLoRAsFitBothVersions() throws {
    let old = #"{"file": "a_lora_f16.ckpt", "name": "A", "version": "ideogram_4", "prefix": "", "modifier": "none"}"#
    let info = try JSONDecoder().decode(RemoteLoRAInfo.self, from: Data(old.utf8))
    #expect(info.trainedFor == nil)
    let new = #"{"file": "a_lora_f16.ckpt", "name": "A", "version": "ideogram_4", "prefix": "", "modifier": "none", "trainedFor": "ideogram_4.6"}"#
    let tagged = try JSONDecoder().decode(RemoteLoRAInfo.self, from: Data(new.utf8))
    #expect(tagged.trainedFor == tag46)
    #expect(LoRAVersions.trainedFor(primary: tagged.version, raw: tagged.trainedFor) == tag46)
    let encoded = try JSONEncoder().encode(tagged)
    #expect(try JSONDecoder().decode(RemoteLoRAInfo.self, from: encoded) == tagged)
  }

  @Test func agentsAreToldWhichLoRAsARunLeftOut() {
    let model40 = "lora_versions_test_\(UUID().uuidString)_ideogram40_f16.ckpt"
    ModelZoo.overrideMapping[model40] = ModelZoo.Specification(name: "Ideogram 4.0 Test", file: model40, prefix: "", version: .ideogram4)
    defer { ModelZoo.overrideMapping[model40] = nil }
    var new = lora(version: ideogram46, trainedFor: tag46)
    new.file = "weird_people_lora_f16.ckpt"
    new.name = "Weird people"
    let plain = lora(version: ideogram)
    let note = AgentTools.skippedLoRANote(
      loras: [new.file, plain.file], model: model40, refiner: nil, catalog: [new, plain], ran: true)
    #expect(note?.contains("“Weird people” (weird_people_lora_f16.ckpt, trained for Ideogram 4.6 dev)") == true)
    #expect(note?.contains("(Ideogram 4.0)") == true)
    #expect(AgentTools.skippedLoRANote(loras: [plain.file], model: model40, refiner: nil, catalog: [new, plain], ran: true) == nil)
  }

  private func lora(version: String, also: [String] = [], trainedFor: String? = nil) -> ModelLibrary.LoRA {
    ModelLibrary.LoRA(
      name: "L", file: "l.ckpt", prefix: "", version: version, size: 1, source: .atelier(URL(fileURLWithPath: "/")), alsoVersions: also,
      trainedFor: trainedFor)
  }
}
