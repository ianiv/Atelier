@preconcurrency import Diffusion
import Foundation
@preconcurrency import ModelZoo

/// LoRAs listed for more than one model family. custom_lora.json gives a LoRA one `version`, and
/// the engine applies a LoRA only to a model or refiner of that version (`LocalImageGenerator`
/// filters with `LoRAZoo.versionForModel(file) == modelVersion`). MiniMax H3 Image and H3 video
/// LoRAs have the same weight names and shapes, and the engine's `LoRAImporter` converts them the
/// same way except that the H3 Image import drops the AdaLN audio rows (ModelOp's
/// `MiniMaxH3LoRATests`), which H3 Image loads and then drops anyway (`MiniMaxH3`'s audio
/// modulations); its `LoRALoader` reads the weights by the model's parameter names. So one
/// converted as H3 video works with both.
///
/// Such a LoRA is listed once, as H3 video, with Atelier's own `atelier_also_versions` key naming
/// the other version. Draw Things reads it as an H3 video LoRA, and drops the key whenever it
/// writes the file itself (`LoRAZoo.appendCustomSpecification` encodes only its own fields), after
/// which the LoRA is listed for H3 video only until it's imported again here. Before each run,
/// `prepare` points the engine's entry for the LoRA (`LoRAZoo.overrideMapping`, looked up before
/// custom_lora.json's) at the version of the run's model, so the engine's filter keeps it.
nonisolated enum LoRAVersions {
  /// The custom_lora.json key, a list of `ModelVersion` raw values.
  static let key = "atelier_also_versions"

  /// The only versions one LoRA may be listed for together. The key comes from a file anyone can
  /// edit, so any other value is ignored: only these families take each other's LoRAs as they are.
  static let allowedSets: [Set<String>] = [[ModelVersion.minimaxH3.rawValue, ModelVersion.minimaxH3Image.rawValue]]

  /// "Both" for MiniMax H3: converted as H3 video, also listed for H3 Image.
  static let h3Both = (primary: ModelVersion.minimaxH3.rawValue, also: [ModelVersion.minimaxH3Image.rawValue])

  /// The tag of "Both" in the pickers that otherwise offer `ModelLibrary.families` raw values (the
  /// LoRA import sheet's Model family, Draw Things import's Model Family). Not a `ModelVersion`.
  static let bothChoice = "atelier_minimax_h3_image_and_video"

  /// A custom_lora.json entry as Atelier reads it: the engine's fields and the other versions it's
  /// listed for, already checked (`alsoVersions(primary:raw:)`).
  struct Entry {
    var specification: LoRAZoo.Specification
    var also: [String] = []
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

  /// The family name shown for a LoRA listed for `primary` and `also`.
  static func familyName(primary: String, also: [String]) -> String {
    if !also.isEmpty, Set([primary] + also) == Set([h3Both.primary] + h3Both.also) {
      return "MiniMax H3 Image and Video"
    }
    return ([primary] + also).map(ModelLibrary.familyName).joined(separator: " and ")
  }

  /// `specifications` as custom_lora.json entries, each keeping the `atelier_` keys of its file's
  /// entry in `existing` (the file as it was): LoRAZoo's encoding knows only the engine's fields.
  /// `setting` replaces one file's `key`, removing it when the list is empty.
  static func entries(
    _ specifications: [LoRAZoo.Specification], existing: [[String: Any]], setting: (file: String, also: [String])? = nil
  ) throws -> [[String: Any]] {
    var kept: [String: [String: Any]] = [:]
    for entry in existing {
      guard let file = entry["file"] as? String, kept[file] == nil else { continue }
      kept[file] = entry.filter { $0.key.hasPrefix("atelier_") }
    }
    // Same encoding LoRAZoo uses for custom_lora.json.
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    return try specifications.map { specification in
      guard var entry = try JSONSerialization.jsonObject(with: encoder.encode(specification)) as? [String: Any] else {
        throw CocoaError(.coderInvalidValue)
      }
      for (key, value) in kept[specification.file] ?? [:] where entry[key] == nil {
        entry[key] = value
      }
      if let setting, setting.file == specification.file {
        entry[Self.key] = setting.also.isEmpty ? nil : setting.also
      }
      return entry
    }
  }

  // MARK: - The engine's entries

  /// Each listed LoRA with other versions, by file, as `ModelLibrary.loadCustomLoRAs` last read
  /// custom_lora.json.
  @MainActor private static var listed: [String: Entry] = [:]
  /// The version `prepare` set in `LoRAZoo.overrideMapping` for each file it set.
  @MainActor private static var overridden: [String: String] = [:]

  /// Takes the LoRAs `ModelLibrary.loadCustomLoRAs` read. Only the table changes: that can happen
  /// during a run (an import, a rename, Refresh), while the engine reads `LoRAZoo.overrideMapping`,
  /// so the engine's entries are brought up to date by the next `prepare`, between runs.
  @MainActor static func load(_ entries: [Entry]) {
    listed = Dictionary(entries.filter { !$0.also.isEmpty }.map { ($0.specification.file, $0) }) { first, _ in first }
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
