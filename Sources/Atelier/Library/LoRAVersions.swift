@preconcurrency import Diffusion
import Foundation
@preconcurrency import ModelZoo

/// LoRAs listed for more than one model family. A LoRA's entry gives it one `version`, and
/// the engine applies a LoRA only to a model or refiner of that version (`LocalImageGenerator`
/// filters with `LoRAZoo.versionForModel(file) == modelVersion`). MiniMax H3 Image and H3 video
/// LoRAs have the same weight names and shapes, and the engine's `LoRAImporter` converts them the
/// same way except that the H3 Image import drops the AdaLN audio rows (ModelOp's
/// `MiniMaxH3LoRATests`), which H3 Image loads and then drops anyway (`MiniMaxH3`'s audio
/// modulations); its `LoRALoader` reads the weights by the model's parameter names. So one
/// converted as H3 video works with both.
///
/// Such a LoRA is listed once, as H3 video, with Atelier's own `atelier_also_versions` key naming
/// the other version, in Atelier's file (`ModelRegistry`), which keeps it. The key also counts on
/// an entry in a Draw Things list, but Draw Things drops it whenever it writes that list itself
/// (`LoRAZoo.appendCustomSpecification` encodes only its own fields). Before each run, `prepare`
/// points the engine's entry for the LoRA (`LoRAZoo.overrideMapping`, looked up before the
/// lists') at the version of the run's model, so the engine's filter keeps it.
nonisolated enum LoRAVersions {
  /// The entry's key, a list of `ModelVersion` raw values.
  static let key = "atelier_also_versions"

  /// The only versions one LoRA may be listed for together. The key comes from a file anyone can
  /// edit, so any other value is ignored: only these families take each other's LoRAs as they are.
  static let allowedSets: [Set<String>] = [
    [ModelVersion.minimaxH3.rawValue, ModelVersion.minimaxH3Image.rawValue],
    [ModelVersion.ideogram4.rawValue, ModelVersion.ideogram4_6.rawValue],
  ]

  /// "Both" for MiniMax H3: converted as H3 video, also listed for H3 Image.
  static let h3Both = (primary: ModelVersion.minimaxH3.rawValue, also: [ModelVersion.minimaxH3Image.rawValue])

  /// The tag of "Both" in the pickers that otherwise offer `ModelLibrary.families` raw values (the
  /// LoRA import sheet's Model family, Draw Things import's Model Family). Not a `ModelVersion`.
  static let bothChoice = "atelier_minimax_h3_image_and_video"

  /// A LoRA entry as Atelier reads it: the engine's fields, the other versions it's listed for and
  /// the Ideogram 4 version it was trained for, already checked (`alsoVersions(primary:raw:)`,
  /// `trainedFor(primary:raw:)`).
  struct Entry {
    var specification: LoRAZoo.Specification
    var also: [String] = []
    var trainedFor: String?
  }

  /// The other versions a LoRA of `primary` is listed for, from its entry's `key` (`raw`, as
  /// decoded): only when they and `primary` are all in one of `allowedSets`, else none. Sorted
  /// and without `primary` or repeats.
  static func alsoVersions(primary: String, raw: Any?) -> [String] {
    guard let raw = raw as? [String] else { return [] }
    let others = Set(raw).subtracting([primary])
    guard !others.isEmpty,
          allowedSets.contains(where: { $0.contains(primary) && $0.isSuperset(of: others) })
    else { return [] }
    return others.sorted()
  }

  /// The version the engine should take a LoRA of `primary` (also listed for `also`) as, for a
  /// run of a `model` version with a `refiner` version: the model's when it fits, else the
  /// refiner's, else its own. The engine then applies it to that stage.
  static func engineVersion(primary: String, also: [String], model: String, refiner: String?) -> String {
    guard !also.isEmpty else { return primary }
    let versions = [primary] + also
    if versions.contains(model) { return model }
    if let refiner, versions.contains(refiner) { return refiner }
    return primary
  }

  /// The family name shown for a LoRA listed for `primary` and `also`, trained for `trainedFor`.
  static func familyName(primary: String, also: [String], trainedFor: String? = nil) -> String {
    if let trainedFor = self.trainedFor(primary: primary, raw: trainedFor) {
      return familyName(trainedFor: trainedFor)
    }
    if !also.isEmpty, Set([primary] + also) == Set([h3Both.primary] + h3Both.also) {
      return "MiniMax H3 Image and Video"
    }
    if !also.isEmpty, Set([primary] + also) == Set(ideogramVersions) { return ideogramBothName }
    return ([primary] + also).map(ModelLibrary.familyName).joined(separator: " and ")
  }

  // MARK: - Ideogram 4.0 and 4.6 dev

  /// Ideogram 4.0 and Ideogram 4.6 dev are two `ModelVersion`s to the engine (`.ideogram4`,
  /// `.ideogram4_6`) whose LoRA importer converts LoRAs for both the same way; its
  /// `LocalImageGenerator` filter applies a LoRA only to a model of its own version. A LoRA trained
  /// on one changes the other's pictures in ways nobody trained for, so Atelier's own key on its
  /// entry names the version it was trained for, and Atelier offers it only for that one and leaves
  /// it out of runs of the other (`skipped`). A LoRA without the key fits both: listed as
  /// `.ideogram4` and also for `.ideogram4_6` (`migrated`).
  static let trainedForKey = "atelier_trained_for"
  static let ideogram40 = "ideogram_4.0"
  static let ideogram46 = "ideogram_4.6"
  /// The values `trainedForKey` may hold, which are also the import pickers' tags for them: not
  /// `ModelVersion` raw values, like `bothChoice`.
  static let trainedForValues = [ideogram40, ideogram46]
  /// The engine's two Ideogram 4 versions, as raw values.
  static let ideogramVersions = [ModelVersion.ideogram4.rawValue, ModelVersion.ideogram4_6.rawValue]

  /// The Ideogram 4 version a LoRA of `primary` was trained for, from its entry's `trainedForKey`
  /// (`raw`, as decoded): one of `trainedForValues`, and only for an Ideogram 4 LoRA, else none.
  /// The key comes from a file anyone can edit.
  static func trainedFor(primary: String, raw: Any?) -> String? {
    guard ideogramVersions.contains(primary), let raw = raw as? String, trainedForValues.contains(raw) else { return nil }
    return raw
  }

  /// `entry` as this engine takes it. Entries written before the engine had `.ideogram4_6` list
  /// every Ideogram 4 LoRA as `.ideogram4`: one trained for 4.6 is `.ideogram4_6`, and one trained
  /// for neither is also listed for `.ideogram4_6`. Only the entry in memory changes; the list
  /// keeps what it says, which older copies of Atelier still read.
  static func migrated(_ entry: Entry) -> Entry {
    let (version, also) = migrated(version: entry.specification.version.rawValue, also: entry.also, trainedFor: entry.trainedFor)
    guard let modelVersion = ModelVersion(rawValue: version) else { return entry }
    var entry = entry
    entry.specification.version = modelVersion
    entry.also = also
    return entry
  }

  /// `migrated` for a LoRA known by its version raw value, other versions and the version it was
  /// trained for, already checked: a server's (`RemoteLoRAInfo`), which an older server lists as
  /// the entries it read.
  static func migrated(version: String, also: [String], trainedFor: String?) -> (version: String, also: [String]) {
    guard version == ModelVersion.ideogram4.rawValue else { return (version, also) }
    switch trainedFor {
    case ideogram46?:
      let version = ModelVersion.ideogram4_6.rawValue
      return (version, alsoVersions(primary: version, raw: also))
    case nil: return (version, alsoVersions(primary: version, raw: also + [ModelVersion.ideogram4_6.rawValue]))
    default: return (version, also)
    }
  }

  /// The family name of a `trainedForValues` value; what a model of that version offers its LoRAs
  /// under too (`ModelLibrary.loraFamilies`).
  static func familyName(trainedFor: String) -> String {
    trainedFor == ideogram46 ? "Ideogram 4.6 dev" : "Ideogram 4.0"
  }

  /// The name of an untagged Ideogram 4 LoRA's family in the import pickers: it fits both.
  static let ideogramBothName = "Ideogram 4.0 and 4.6 dev"

  /// What a LoRA import picker's choice (`ModelLibrary.loraFamilyChoices`) imports a LoRA as: a
  /// family's `ModelVersion` raw value as that family, `bothChoice` as MiniMax H3 video also listed
  /// for H3 Image, one of `trainedForValues` as that Ideogram 4 version, trained for it.
  static func importChoice(_ choice: String) -> (version: ModelVersion, also: [String], trainedFor: String?)? {
    if choice == bothChoice { return ModelVersion(rawValue: h3Both.primary).map { ($0, h3Both.also, nil) } }
    if trainedForValues.contains(choice) { return (choice == ideogram46 ? .ideogram4_6 : .ideogram4, [], choice) }
    return ModelVersion(rawValue: choice).map { ($0, [], nil) }
  }

  /// What one file of a LoRA import is converted and listed as: with a picker `choice`
  /// (`importChoice`), exactly that, whatever the file's header said; else what the header or the
  /// MiniMax H3 question gave (`version`, `isBothH3`, `trainedFor`), the engine detecting the family
  /// when `version` is nil.
  static func importPlan(
    choice: (version: ModelVersion, also: [String], trainedFor: String?)?, version: ModelVersion?, isBothH3: Bool,
    trainedFor: String?
  ) -> (version: ModelVersion?, isBothH3: Bool, trainedFor: String?) {
    guard let choice else { return (version, isBothH3, trainedFor) }
    return (choice.version, !choice.also.isEmpty, choice.trainedFor)
  }

  /// Which of `trainedForValues` the model `file` is, on this device or a server
  /// (`RemoteModelTraits`); nil for a model that isn't Ideogram 4.
  static func ideogramVersion(ofModel file: String) -> String? {
    guard ideogramVersions.contains(RemoteModelTraits.version(of: file).rawValue) else { return nil }
    return Ideogram46.isIdeogram46(file) ? ideogram46 : ideogram40
  }

  /// The LoRAs of `loras` (files) a run leaves out: those trained for an Ideogram 4 version
  /// (`trainedFor`) when the run's model or refiner is Ideogram 4 (`model`, `refiner`:
  /// `ideogramVersion(ofModel:)`) and neither is that version. With no Ideogram 4 model in the run
  /// the engine's own filter already skips them. In `loras`' order, without repeats.
  static func skipped(loras: [String], trainedFor: (String) -> String?, model: String?, refiner: String?) -> [String] {
    guard model != nil || refiner != nil else { return [] }
    var seen = Set<String>()
    return loras.filter { file in
      guard seen.insert(file).inserted, let version = trainedFor(file) else { return false }
      return version != model && version != refiner
    }
  }

  /// `skipped` for a run of `model` with `refiner`, from this device's lists as last loaded
  /// (`load`), so a server goes by its own.
  @MainActor static func skipped(model: String, refiner: String?, loras: [String]) -> [String] {
    guard !trained.isEmpty else { return [] }
    return skipped(
      loras: loras, trainedFor: { trained[$0] }, model: ideogramVersion(ofModel: model),
      refiner: refiner.flatMap(ideogramVersion(ofModel:)))
  }

  // MARK: - The engine's entries

  /// Each listed LoRA with other versions, by file, as `ModelLibrary.applyRegistries` last set
  /// them.
  @MainActor private static var listed: [String: Entry] = [:]
  /// The version `prepare` set in `LoRAZoo.overrideMapping` for each file it set.
  @MainActor private static var overridden: [String: String] = [:]
  /// The Ideogram 4 version each listed LoRA trained for one was trained for, by file.
  @MainActor private static var trained: [String: String] = [:]

  /// Takes the LoRAs `ModelLibrary.applyRegistries` listed. Only the table changes: that can happen
  /// during a run (an import, a rename, Refresh), while the engine reads `LoRAZoo.overrideMapping`,
  /// so the engine's entries are brought up to date by the next `prepare`, between runs.
  @MainActor static func load(_ entries: [Entry]) {
    listed = Dictionary(entries.filter { !$0.also.isEmpty }.map { ($0.specification.file, $0) }) { first, _ in first }
    trained = Dictionary(entries.compactMap { entry in entry.trainedFor.map { (entry.specification.file, $0) } }) { first, _ in first }
  }

  /// Before a run of `model` with `refiner` and `loras` (files): points the engine's entry for
  /// each of those LoRAs listed for more than one version at the one this run needs
  /// (`engineVersion`), with its details as last read (a rename, new trigger words). An entry set
  /// for a LoRA no longer listed for that version goes. `LoRAZoo.overrideMapping` is a plain global
  /// the engine reads while it runs, so only this writes it: on the main actor, in the engine's
  /// turn before the run, and only when a value changes.
  @MainActor static func prepare(model: String, refiner: String?, loras: [String]) {
    for (file, version) in overridden where listed[file]?.also.contains(version) != true {
      setOverride(file, version: nil, of: nil)
    }
    guard !listed.isEmpty else { return }
    let modelVersion = ModelZoo.versionForModel(model).rawValue
    let refinerVersion = refiner.map { ModelZoo.versionForModel($0).rawValue }
    for file in Set(loras) {
      guard let entry = listed[file] else { continue }
      let primary = entry.specification.version.rawValue
      let version = engineVersion(primary: primary, also: entry.also, model: modelVersion, refiner: refinerVersion)
      setOverride(file, version: version == primary ? nil : version, of: entry)
    }
  }

  /// Sets (or with `version` nil removes) `file`'s override: `entry`'s specification with `version`.
  @MainActor private static func setOverride(_ file: String, version: String?, of entry: Entry?) {
    guard let version, let entry, let modelVersion = ModelVersion(rawValue: version) else {
      guard overridden.removeValue(forKey: file) != nil else { return }
      LoRAZoo.overrideMapping[file] = nil
      return
    }
    var specification = entry.specification
    specification.version = modelVersion
    let current = LoRAZoo.overrideMapping[file]
    if overridden[file] == version, let current, encoded(current) == encoded(specification) { return }
    overridden[file] = version
    LoRAZoo.overrideMapping[file] = specification
  }

  /// `Specification` isn't Equatable; its encoding stands in for comparing two.
  private static func encoded(_ specification: LoRAZoo.Specification) -> Data? {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    return try? encoder.encode(specification)
  }
}
