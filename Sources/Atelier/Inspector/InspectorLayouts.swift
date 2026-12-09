import Observation
import UniformTypeIdentifiers

/// Which settings the inspector shows, in what order, and which sections start expanded.
/// Settings not in `shown` are tucked under their section's "More" disclosure.
struct InspectorLayout: Codable, Hashable, Identifiable {
  var name: String
  /// Shown setting ids, in display order (each stays in its registry section).
  var shown: [String]
  /// Section ids that start expanded.
  var expanded: [String]
  /// Section ids in display order; nil (older layout files) means the registry order.
  var sectionOrder: [String]? = nil

  var id: String { name }

  /// Every section in display order; sections missing from `sectionOrder` keep registry order at
  /// the end, except a section added since layouts could be saved (`SettingSection.addedLater`),
  /// which goes right after the section it follows in the registry (Self-Refine after Essentials,
  /// so above Sampling), so a saved order listing every older section doesn't leave it at the
  /// bottom. Every section is in the list by then, so that one is always found.
  var sections: [SettingSection] {
    let ordered = (sectionOrder ?? []).compactMap(SettingSection.init(rawValue:))
    var sections = ordered + SettingSection.allCases.filter { !ordered.contains($0) }
    for added in SettingSection.addedLater where !ordered.contains(added) {
      guard let registry = SettingSection.allCases.firstIndex(of: added), registry > 0 else { continue }
      sections.removeAll { $0 == added }
      let previous = SettingSection.allCases[registry - 1]
      sections.insert(added, at: sections.firstIndex(of: previous).map { $0 + 1 } ?? sections.count)
    }
    return sections
  }

  func isShown(_ id: String) -> Bool { shown.contains(id) }

  /// Section's settings in display order: shown ones in layout order, then tucked in registry order.
  func ordered(_ section: SettingSection) -> (shown: [SettingDescriptor], tucked: [SettingDescriptor]) {
    let all = SettingsRegistry.descriptors(in: section)
    let shownList = shown.compactMap { id in all.first { $0.id == id } }
    let tucked = all.filter { !shown.contains($0.id) }
    return (shownList, tucked)
  }

  static let simple = InspectorLayout(
    name: "Simple", shown: ["size", "steps", "guidanceScale", "sampler"],
    expanded: [SettingSection.essentials.id])

  static let standard = InspectorLayout(
    name: "Standard",
    shown: [
      "size", "steps", "guidanceScale", "sampler", "scheduler", "autoencoder", "loras", "shift",
      "resolutionDependentShift",
      "emptyPictureSteps",
      "seedMode", "speedUpWithGuidanceEmbed", "guidanceEmbed", "hiresFix", "hiresFixWidth",
      "hiresFixHeight", "hiresFixStrength", "refinerModel", "refinerStart", "upscaler",
      "numFrames", "fps", "useClipSound", "strength", "keepUnchangedPixels", "teaCache", "teaCacheThreshold", "usesSolAttention",
      "cfgZeroStar",
      "cfgZeroInitSteps", "selfRefine", "selfRefineStart", "selfRefineEnd", "selfRefineSubsteps",
    ],
    expanded: [SettingSection.essentials.id, SettingSection.loras.id, SettingSection.sampling.id,
               SettingSection.video.id])

  /// For video models: length first, then what changes a video most (LTX's two-stage hires fix,
  /// Wan 2.2's low-noise expert as the refiner, Stable Video Diffusion's motion), what speeds it
  /// up (TeaCache, and Sol Attention for MiniMax H3) and what keeps long, large videos in memory (tiled decoding). Settings a model
  /// doesn't use hide themselves, so one layout serves every family.
  static let video = InspectorLayout(
    name: "Video",
    shown: [
      "size", "steps", "guidanceScale", "sampler", "scheduler", "autoencoder", "numFrames", "fps", "useClipSound",
      "motionScale",
      "loras",
      "shift", "seedMode", "hiresFix", "hiresFixWidth", "hiresFixHeight", "hiresFixStrength",
      "stage2Steps", "refinerModel", "refinerStart", "strength", "teaCache", "teaCacheThreshold",
      "usesSolAttention", "tiledDecoding",
    ],
    expanded: [SettingSection.essentials.id, SettingSection.video.id, SettingSection.loras.id],
    sectionOrder: [
      SettingSection.essentials.id, SettingSection.video.id, SettingSection.loras.id,
      SettingSection.sampling.id, SettingSection.hiresFix.id, SettingSection.refiner.id,
      SettingSection.imageToImage.id, SettingSection.teaCache.id, SettingSection.solAttention.id,
      SettingSection.tiledDecoding.id,
    ])

  static let everything = InspectorLayout(
    name: "Everything", shown: SettingsRegistry.all.map(\.id),
    expanded: SettingSection.allCases.map(\.id))

  static let builtIns = [simple, standard, video, everything]
}

/// Built-in and custom inspector layouts; custom ones are JSON files in Application Support.
@MainActor
@Observable
final class LayoutStore {
  private(set) var custom: [InspectorLayout] = []
  private(set) var current: InspectorLayout
  /// Sections expanded right now; starts from the layout's and persists across launches.
  private(set) var expandedSections: Set<String>

  // Inspector view state shared with the menu bar and Automation.
  var searchText = ""
  var showAll = false
  var customizing = false

  /// Application Support/Atelier/Layouts; for a scripted run (and the unit tests) a temporary
  /// copy of it, so checks that save and delete layouts never change the person's
  /// (`ScratchFolders.copy`). The selection and expanded sections are read but not saved then.
  static var directory: URL {
    let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("Atelier/Layouts", isDirectory: true)
    return Automation.isRequested ? ScratchFolders.copy(of: folder, named: "Layouts") : folder
  }

  /// Whether the selection and expanded sections are saved: not in scripted runs.
  private static var savesSettings: Bool { !Automation.isRequested }

  private static let currentKey = "inspectorLayout"
  private static let expandedKey = "inspectorExpandedSections"

  init() {
    let custom: [InspectorLayout] = Self.loadAll(from: Self.directory)
    self.custom = custom
    let name = UserDefaults.standard.string(forKey: Self.currentKey) ?? InspectorLayout.standard.name
    let layout =
      (InspectorLayout.builtIns + custom).first { $0.name == name } ?? InspectorLayout.standard
    current = layout
    if let saved = UserDefaults.standard.stringArray(forKey: Self.expandedKey) {
      expandedSections = Set(saved)
    } else {
      expandedSections = Set(layout.expanded)
    }
  }

  var all: [InspectorLayout] { InspectorLayout.builtIns + custom }

  func isBuiltIn(_ layout: InspectorLayout) -> Bool {
    InspectorLayout.builtIns.contains { $0.name == layout.name }
  }

  func select(_ layout: InspectorLayout) {
    current = layout
    if Self.savesSettings { UserDefaults.standard.set(layout.name, forKey: Self.currentKey) }
    setExpanded(Set(layout.expanded))
  }

  func isExpanded(_ section: SettingSection) -> Bool { expandedSections.contains(section.id) }

  func setExpanded(_ section: SettingSection, _ expanded: Bool) {
    var sections = expandedSections
    if expanded { sections.insert(section.id) } else { sections.remove(section.id) }
    setExpanded(sections)
  }

  private func setExpanded(_ sections: Set<String>) {
    expandedSections = sections
    if Self.savesSettings { UserDefaults.standard.set(Array(sections).sorted(), forKey: Self.expandedKey) }
  }

  /// Shows or hides one setting. Editing a built-in layout first copies it to a custom one.
  func setShown(_ id: String, _ shown: Bool) {
    var layout = current
    layout.shown.removeAll { $0 == id }
    if shown {
      // Append after the last shown setting of the same section, keeping sections together.
      let section = SettingsRegistry.byID[id]?.section
      let index = layout.shown.lastIndex { SettingsRegistry.byID[$0]?.section == section }
      layout.shown.insert(id, at: index.map { $0 + 1 } ?? layout.shown.count)
    }
    update(layout)
  }

  /// Saves `layout` as the current one, copying built-ins under a new name.
  func update(_ layout: InspectorLayout) {
    var layout = layout
    if isBuiltIn(layout) {
      layout.name = uniqueName("\(layout.name) Custom")
    }
    save(layout)
    current = layout
    if Self.savesSettings { UserDefaults.standard.set(layout.name, forKey: Self.currentKey) }
  }

  /// Moves a section up (-1) or down (+1) among the sections.
  func moveSection(_ section: SettingSection, by offset: Int) {
    var order = current.sections
    guard let index = order.firstIndex(of: section),
          order.indices.contains(index + offset)
    else { return }
    order.swapAt(index, index + offset)
    var layout = current
    layout.sectionOrder = order.map(\.id)
    update(layout)
  }

  func delete(_ layout: InspectorLayout) {
    guard !isBuiltIn(layout) else { return }
    Log.attempt(Log.inspector, "Deleting a layout's file") {
      // A scripted run's copy is deleted outright: its files would fill the person's Trash.
      if Self.savesSettings {
        try FileManager.default.trashItem(at: Self.url(for: layout.name), resultingItemURL: nil)
      } else {
        try FileManager.default.removeItem(at: Self.url(for: layout.name))
      }
    }
    custom.removeAll { $0.name == layout.name }
    if current.name == layout.name { select(.standard) }
  }

  func export(_ layout: InspectorLayout, to url: URL) throws {
    try exportData(layout).write(to: url)
  }

  func exportData(_ layout: InspectorLayout) throws -> Data {
    try Self.encoder.encode(layout)
  }

  /// Imports a layout file, renaming it if the name is taken, and selects it.
  @discardableResult
  func importLayout(from url: URL) throws -> InspectorLayout {
    var layout = try JSONDecoder().decode(InspectorLayout.self, from: Data(contentsOf: url))
    layout.shown = layout.shown.filter { SettingsRegistry.byID[$0] != nil }
    if all.contains(where: { $0.name == layout.name }) { layout.name = uniqueName(layout.name) }
    save(layout)
    select(layout)
    return layout
  }

  func uniqueName(_ base: String) -> String {
    var name = base
    var n = 2
    while all.contains(where: { $0.name == name }) {
      name = "\(base) \(n)"
      n += 1
    }
    return name
  }

  private func save(_ layout: InspectorLayout) {
    do {
      try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
      try Self.encoder.encode(layout).write(to: Self.url(for: layout.name))
    } catch {
      Log.inspector.error("Couldn't save layout \(layout.name, privacy: .public): \(error.localizedDescription, privacy: .public)")
    }
    if let index = custom.firstIndex(where: { $0.name == layout.name }) {
      custom[index] = layout
    } else {
      custom.append(layout)
      custom.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
  }

  static func url(for name: String) -> URL {
    directory.appendingPathComponent(fileName(name)).appendingPathExtension("json")
  }

  static func fileName(_ name: String) -> String {
    String(name.map { "/:\\".contains($0) ? "-" : $0 })
  }

  static func loadAll<T: Decodable & Identifiable>(from directory: URL) -> [T] {
    let files = (try? FileManager.default.contentsOfDirectory(
      at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
    return files.filter { $0.pathExtension == "json" }
      .sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }
      .compactMap { try? JSONDecoder().decode(T.self, from: Data(contentsOf: $0)) }
  }

  static let encoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    return encoder
  }()
}

/// Saved setting values, applied on top of the selected model's defaults.
nonisolated struct Preset: Codable, Hashable, Identifiable {
  var name: String
  /// Registry id → value, in the same encoding as history sidecars.
  var values: [String: JSONValue]
  /// The model file this preset belongs to; nil for presets offered with every model.
  var model: String? = nil

  var id: String { name }
}

nonisolated enum PresetImportError: LocalizedError {
  case noSettings

  var errorDescription: String? {
    "The file has no settings Atelier can read."
  }
}

/// What importing a file of presets would do, worked out before anything is written so the
/// conflicts can be put to the user first. The name is a preset's identity, as it is for Draw Things'
/// saved configurations (`ConfigurationZoo.appendCustomSpecification` replaces the one with the same
/// name), so importing the same file again adds nothing.
struct PresetImportPlan {
  /// An incoming preset whose name is taken by one with other values or another model.
  struct Conflict: Identifiable {
    var incoming: Preset
    var existing: Preset
    /// Ids of the settings set differently, or set in only one of the two.
    var differingSettings: [String]
    var modelDiffers: Bool { incoming.model != existing.model }
    var id: String { incoming.name }
  }

  /// Names nothing here has.
  var added: [Preset] = []
  /// Already here with the same values and model, so they're skipped without asking.
  var unchanged: [Preset] = []
  var conflicts: [Conflict] = []

  /// Settings Atelier doesn't know are dropped first, as they'd be on save, so a file with extra
  /// keys still matches what an earlier import saved. A name listed twice keeps its last entry,
  /// the one Draw Things would end up with after appending them in order.
  init(existing: [Preset], incoming: [Preset]) {
    var collapsed: [Preset] = []
    var index: [String: Int] = [:]
    for var preset in incoming {
      preset.values = preset.values.filter { SettingsRegistry.byID[$0.key] != nil }
      if let at = index[preset.name] {
        collapsed[at] = preset
      } else {
        index[preset.name] = collapsed.count
        collapsed.append(preset)
      }
    }
    for preset in collapsed {
      guard let current = existing.first(where: { $0.name == preset.name }) else {
        added.append(preset)
        continue
      }
      if current == preset {
        unchanged.append(preset)
      } else {
        let keys = Set(current.values.keys).union(preset.values.keys)
        let differing = keys.filter { current.values[$0] != preset.values[$0] }.sorted()
        conflicts.append(Conflict(incoming: preset, existing: current, differingSettings: differing))
      }
    }
  }

  /// Records the user's choice for the conflict at `index`, or for it and every one after it when
  /// `forRemaining` ("Do this for all remaining conflicts"). Returns the next conflict to ask about.
  func resolve(at index: Int, as resolution: PresetConflictResolution, forRemaining: Bool, in resolutions: inout [String: PresetConflictResolution]) -> Int {
    let chosen = forRemaining ? conflicts[index...] : conflicts[index...index]
    for conflict in chosen {
      resolutions[conflict.id] = resolution
    }
    return index + chosen.count
  }
}

/// What to do with an imported preset whose name is already taken.
nonisolated enum PresetConflictResolution: Hashable {
  /// Overwrite it in place. Model defaults refer to presets by name, so they still point at it,
  /// except for models the replacement no longer belongs to.
  case replace
  /// Save the imported one under the next free numbered name, "Name 2" and so on.
  case keepBoth
  case skip
}

/// What an import did, for the callers that report it.
nonisolated struct PresetImportResult: Equatable {
  var added: [String] = []
  var replaced: [String] = []
  /// The numbered names the imported copies were saved under.
  var keptBoth: [String] = []
  /// Conflicts the user chose to skip.
  var skipped: [String] = []
  /// Already here unchanged.
  var unchanged: [String] = []

  /// One line, or nil when nothing changed.
  var summary: String? {
    var parts: [String] = []
    if !added.isEmpty { parts.append("added \(added.count) preset\(added.count == 1 ? "" : "s")") }
    if !replaced.isEmpty { parts.append("replaced \(replaced.count)") }
    if !keptBoth.isEmpty { parts.append("kept both copies of \(keptBoth.count)") }
    if !skipped.isEmpty { parts.append("skipped \(skipped.count)") }
    guard let first = parts.first else { return nil }
    let rest = parts.dropFirst()
    var line = first.prefix(1).uppercased() + first.dropFirst()
    if !rest.isEmpty { line += ", " + rest.joined(separator: ", ") }
    return line + "."
  }
}

/// Presets stored as JSON next to the layouts.
@MainActor
@Observable
final class PresetStore {
  private(set) var presets: [Preset] = []
  /// Model file → name of the preset applied as that model's defaults.
  private(set) var defaults: [String: String] = [:]
  private static let defaultsKey = "defaultPresets"
  /// Where the preset files are.
  let directory: URL
  /// Whether this is the user's own store, the only one that reads and writes the defaults in
  /// UserDefaults; a test's store in a temporary folder leaves them alone.
  private let isUserData: Bool

  static var defaultDirectory: URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("Atelier/Presets", isDirectory: true)
  }

  /// `directory` is for tests; the default is Application Support (like `StyleStore(root:)`). A
  /// scripted run gets a temporary copy of it (`ScratchFolders.copy`) and the saved defaults to
  /// read, so checks that save, delete and set default presets never change the person's.
  init(directory: URL? = nil) {
    let scripted = directory == nil && Automation.isRequested
    self.directory = directory ?? (scripted ? ScratchFolders.copy(of: Self.defaultDirectory, named: "Presets") : Self.defaultDirectory)
    isUserData = directory == nil && !scripted
    presets = LayoutStore.loadAll(from: self.directory)
    if directory == nil {
      defaults = UserDefaults.standard.dictionary(forKey: Self.defaultsKey) as? [String: String] ?? [:]
    }
  }

  /// Presets that can be used with `model`: its own, then the ones for every model.
  func presets(for model: String?) -> (own: [Preset], shared: [Preset]) {
    (presets.filter { $0.model != nil && $0.model == model }, presets.filter { $0.model == nil })
  }

  func defaultPreset(for model: String) -> Preset? {
    defaults[model].flatMap { name in presets.first { $0.name == name } }
  }

  func setDefault(_ preset: Preset?, for model: String) {
    defaults[model] = preset?.name
    if isUserData { UserDefaults.standard.set(defaults, forKey: Self.defaultsKey) }
  }

  func save(_ preset: Preset) throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try LayoutStore.encoder.encode(preset).write(to: url(for: preset.name))
    presets.removeAll { $0.name == preset.name }
    presets.append(preset)
    presets.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
  }

  func delete(_ preset: Preset) {
    Log.attempt(Log.inspector, "Deleting a preset's file") {
      // A test's or scripted run's store is deleted outright: its files would fill the person's Trash.
      if isUserData {
        try FileManager.default.trashItem(at: url(for: preset.name), resultingItemURL: nil)
      } else {
        try FileManager.default.removeItem(at: url(for: preset.name))
      }
    }
    presets.removeAll { $0.name == preset.name }
    for (model, name) in defaults where name == preset.name { setDefault(nil, for: model) }
  }

  func exportData(_ preset: Preset) throws -> Data {
    try LayoutStore.encoder.encode(preset)
  }

  /// The plan for importing every preset in a file: an Atelier preset, or Draw Things'
  /// custom_configs.json.
  func importPlan(from url: URL) throws -> PresetImportPlan {
    let name = url.deletingPathExtension().lastPathComponent
    return try importPlan(DrawThingsJSON.presets(fromFile: Data(contentsOf: url), named: name))
  }

  /// Throws if there was nothing to read; a plan with nothing added means everything was here.
  func importPlan(_ imported: [Preset]) throws -> PresetImportPlan {
    guard !imported.isEmpty else { throw PresetImportError.noSettings }
    return PresetImportPlan(existing: presets, incoming: imported)
  }

  /// Saves what `plan` adds, and each conflict as `resolutions` says; a conflict with no
  /// resolution is skipped. Copies an earlier import numbered ("Name 2") are left alone.
  @discardableResult
  func apply(_ plan: PresetImportPlan, resolutions: [String: PresetConflictResolution]) throws -> PresetImportResult {
    var result = PresetImportResult(unchanged: plan.unchanged.map(\.name))
    for preset in plan.added {
      try save(preset)
      result.added.append(preset.name)
    }
    for conflict in plan.conflicts {
      var preset = conflict.incoming
      switch resolutions[conflict.id] ?? .skip {
      case .replace:
        try save(preset)
        // `defaultPreset(for:)` goes by name alone, so a model whose default now belongs to another
        // model would get that model's values on Reset. One for every model still suits them all.
        if let model = preset.model {
          for (other, name) in defaults where name == preset.name && other != model {
            setDefault(nil, for: other)
          }
        }
        result.replaced.append(preset.name)
      case .keepBoth:
        var name = preset.name
        var n = 2
        while presets.contains(where: { $0.name == name }) {
          name = "\(preset.name) \(n)"
          n += 1
        }
        preset.name = name
        try save(preset)
        result.keptBoth.append(name)
      case .skip:
        result.skipped.append(preset.name)
      }
    }
    return result
  }

  func url(for name: String) -> URL {
    directory.appendingPathComponent(LayoutStore.fileName(name)).appendingPathExtension("json")
  }
}
