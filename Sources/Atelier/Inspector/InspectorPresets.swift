@preconcurrency import _MediaGenerationKit
@preconcurrency import Diffusion
import ImageIO
import SwiftUI

struct PresetMenu: View {
  @Environment(CreateModel.self) private var model
  @Environment(PresetStore.self) private var presets
  @Environment(ModelLibrary.self) private var library
  @Environment(\.undoManager) private var undoManager
  @Environment(FileDialogs.self) private var fileDialogs
  @State private var saving = false
  @State private var offeredDownload: ModelLibrary.PresetDownload?
  /// A preset whose model isn't here, to apply to the selected model instead.
  @State private var offeredMissing: Preset?
  @State private var pasteFailed = false
  @State private var importing: PendingPresetImport?

  var body: some View {
    let modelName = model.selectedModelInfo?.name ?? "This Model"
    let (own, shared) = presets.presets(for: model.selectedModel)
    let others = presets.presets.filter { $0.model != nil && $0.model != model.selectedModel }
    let current = model.selectedModel.flatMap(presets.defaultPreset(for:))
    Menu {
      if presets.presets.isEmpty {
        Text("No presets yet")
      }
      if !own.isEmpty {
        Section(modelName) { presetButtons(own, default: current) }
      }
      if !shared.isEmpty {
        Section("All Models") { presetButtons(shared, default: current) }
      }
      if !others.isEmpty {
        Menu("Other Models") {
          ForEach(others) { preset in
            otherModelButton(preset)
          }
        }
      }
      Divider()
      Menu("Default for \(modelName)") {
        Button {
          model.setDefaultPreset(nil)
        } label: {
          if current == nil { Label("Model Defaults Only", systemImage: "checkmark") } else {
            Text("Model Defaults Only")
          }
        }
        if !(own + shared).isEmpty { Divider() }
        ForEach(own + shared) { preset in
          Button {
            model.setDefaultPreset(preset)
          } label: {
            if current?.name == preset.name {
              Label(preset.name, systemImage: "checkmark")
            } else {
              Text(preset.name)
            }
          }
        }
      }
      .disabled(model.selectedModel == nil)
      Button("Save Current Settings as Preset…") { saving = true }
        .disabled(model.settings == nil)
      Button("Copy Settings as JSON") {
        if let json = model.settingsJSON() { Clipboard.copy(String(decoding: json, as: UTF8.self)) }
      }
      .disabled(model.settings == nil)
      .help("Copies every setting, the model and the seed in Draw Things' configuration format.")
      Button("Paste Settings") {
        guard let text = Clipboard.string,
              let pasted = DrawThingsJSON.decode(Data(text.utf8), readingOlderCopies: true)
        else {
          pasteFailed = true
          return
        }
        model.paste(pasted, undoManager: undoManager)
      }
      .disabled(model.settings == nil)
      .help("Applies settings copied from Draw Things or Atelier. Only the settings the copy names change.")
      Divider()
      Button("Import Preset…") {
        fileDialogs.open = FileDialogs.Open(types: [.json]) { urls in
          guard let url = urls.first else { return }
          let access = url.startAccessingSecurityScopedResource()
          defer { if access { url.stopAccessingSecurityScopedResource() } }
          let failure = Log.attempt(Log.inspector, "Importing presets") {
            let plan = try presets.importPlan(from: url)
            if plan.conflicts.isEmpty {
              try presets.apply(plan, resolutions: [:])
            } else {
              importing = PendingPresetImport(plan: plan) { resolutions in
                let failure = Log.attempt(Log.inspector, "Importing presets") { try presets.apply(plan, resolutions: resolutions) }
                if let failure { model.errorMessage = "Couldn't import the preset: \(failure.localizedDescription)" }
              }
            }
          }
          if let failure { model.errorMessage = "Couldn't import the preset: \(failure.localizedDescription)" }
        }
      }
      if !presets.presets.isEmpty {
        Menu("Export") {
          ForEach(presets.presets) { preset in
            Button(preset.name) {
              fileDialogs.save = FileDialogs.Save(
                file: ExportedFile(type: .json) { try presets.exportData(preset) },
                name: LayoutStore.fileName(preset.name) + ".json")
            }
          }
        }
        Menu("Delete") {
          ForEach(presets.presets) { preset in
            Button(preset.name) { presets.delete(preset) }
          }
        }
      }
      Button("Show Presets Folder") {
        try? FileManager.default.createDirectory(
          at: presets.directory, withIntermediateDirectories: true)
        Finder.reveal([presets.directory])
      }
    } label: {
      Label("Presets", systemImage: "square.stack.3d.up")
    }
    .help("Presets: saved setting values applied on top of the model's defaults")
    // The catalog is only read for the Models screen, so fetch it when a preset needs it.
    .task(id: others.contains(where: isMissing)) {
      if others.contains(where: isMissing), model.runTarget == .local, library.catalog.isEmpty {
        await library.refresh()
      }
    }
    .alert(
      "Download \(offeredDownload?.model.name ?? "this model")?",
      isPresented: Binding(get: { offeredDownload != nil }, set: { if !$0 { offeredDownload = nil } }),
      presenting: offeredDownload
    ) { download in
      Button("Download") { library.download(download) }
      Button("Use with \(modelName)") { model.apply(download.preset, keepingModel: true, undoManager: undoManager) }
      Button("Cancel", role: .cancel) {}
    } message: { download in
      Text("“\(download.preset.name)” is for this model, which isn't downloaded. Atelier switches to it and applies the preset when the download finishes. Or apply its settings to \(modelName) now; they stay when you switch to another model.")
    }
    .alert(
      "Use “\(offeredMissing?.name ?? "this preset")” with \(modelName)?",
      isPresented: Binding(get: { offeredMissing != nil }, set: { if !$0 { offeredMissing = nil } }),
      presenting: offeredMissing
    ) { preset in
      Button("Use with \(modelName)") { model.apply(preset, keepingModel: true, undoManager: undoManager) }
      Button("Cancel", role: .cancel) {}
    } message: { preset in
      Text("It's for \(name(of: preset.model)), which \(missingReason(preset)). Its settings apply to \(modelName) and stay when you switch to another model.")
    }
    .sheet(isPresented: $saving) { SavePresetSheet() }
    .debugPresents("savePreset", $saving)
    .presetImportConflicts($importing)
    .alert("The clipboard has no settings", isPresented: $pasteFailed) {
      Button("OK") {}
    } message: {
      Text("Copy a configuration in Draw Things, or settings in Atelier, then paste again. For a file with several configurations, use Import Preset.")
    }
  }

  private func isMissing(_ preset: Preset) -> Bool {
    !model.availableModels.contains { $0.file == preset.model }
  }

  /// A preset's model may not be here. If this device can download it, offer that; either way it
  /// can apply to the selected model instead, as Draw Things allows.
  @ViewBuilder private func otherModelButton(_ preset: Preset) -> some View {
    let title = "\(preset.name) (\(name(of: preset.model))"
    if !isMissing(preset) {
      Button(title + ")") { model.apply(preset, undoManager: undoManager) }
    } else if model.runTarget == .local, library.downloads[preset.model ?? ""] == nil,
              let download = library.presetDownload(for: preset)
    {
      Button(title + ", not downloaded)…") { offeredDownload = download }
    } else {
      Button(title + ", \(missingLabel(preset)))…") { offeredMissing = preset }
    }
  }

  private func missingLabel(_ preset: Preset) -> String {
    if model.runTarget != .local { return "not on \(model.runTargetServerName ?? "the server")" }
    return library.downloads[preset.model ?? ""] != nil ? "downloading" : "not downloaded"
  }

  private func missingReason(_ preset: Preset) -> String {
    if model.runTarget != .local { return "isn't on \(model.runTargetServerName ?? "the server")" }
    return library.downloads[preset.model ?? ""] != nil ? "is still downloading" : "isn't downloaded"
  }

  private func presetButtons(_ list: [Preset], default current: Preset?) -> some View {
    ForEach(list) { preset in
      Button(current?.name == preset.name ? "\(preset.name) (Default)" : preset.name) {
        model.apply(preset, undoManager: undoManager)
      }
      .help(preset.values.keys.sorted().joined(separator: ", "))
    }
  }

  private func name(of file: String?) -> String {
    model.availableModels.first { $0.file == file }?.name ?? model.models.first { $0.file == file }?.name ?? file ?? ""
  }
}

struct SavePresetSheet: View {
  @Environment(CreateModel.self) private var model
  @Environment(PresetStore.self) private var presets
  @Environment(\.dismiss) private var dismiss
  @State private var name = ""
  @State private var included: Set<String> = []
  @State private var forThisModel = true
  @State private var makeDefault = false
  @State private var allSettings = true
  @State private var error: String?

  /// Every setting the current model uses (like Draw Things' saved configurations), or only the
  /// ones changed from its defaults.
  private var candidates: [SettingDescriptor] {
    allSettings
      ? SettingsRegistry.all.filter { $0.applies(model.traits) || model.isChanged($0) }
      : model.changedSettings
  }

  var body: some View {
    let candidates = candidates
    VStack(alignment: .leading, spacing: 12) {
      Text("Save Preset").font(.headline)
      TextField("Name", text: $name).sheetFieldStyle()
      Toggle("Only for \(model.selectedModelInfo?.name ?? "this model")", isOn: $forThisModel)
      Toggle("Use as this model's defaults", isOn: $makeDefault)
        .help("Applied whenever you switch to this model, and used by Reset.")
      if presets.presets.contains(where: { $0.name == name }) {
        Text("Replaces the existing preset “\(name)”.").font(.caption).foregroundStyle(.secondary)
      }
      Picker("Save", selection: $allSettings) {
        Text("All Current Settings").tag(true)
        Text("Changed Settings Only").tag(false)
      }
      .pickerStyle(.segmented)
      .help("Changed Only keeps the preset small, so the model's own defaults fill in the rest.")
      if candidates.isEmpty {
        Text("Nothing differs from the model defaults.").foregroundStyle(.secondary)
      }
      List(candidates) { descriptor in
        Toggle(isOn: Binding(
          get: { included.contains(descriptor.id) },
          set: { if $0 { included.insert(descriptor.id) } else { included.remove(descriptor.id) } })
        ) {
          HStack {
            Text(descriptor.title)
            Spacer()
            Text(SettingFormat.display(model.value(descriptor), for: descriptor))
              .foregroundStyle(.secondary).lineLimit(1)
          }
        }
      }
      .frame(minHeight: 160)
      if let error { Text(error).foregroundStyle(.red) }
      HStack {
        Spacer()
        Button("Cancel", role: .cancel) { dismiss() }
          .keyboardShortcut(.cancelAction)
        Button("Save") {
          do {
            let preset = Preset(
              name: name.trimmingCharacters(in: .whitespaces),
              values: model.values(for: Array(included)),
              model: forThisModel ? model.selectedModel : nil)
            try presets.save(preset)
            if makeDefault { model.setDefaultPreset(preset) }
            dismiss()
          } catch {
            self.error = error.localizedDescription
          }
        }
        .keyboardShortcut(.defaultAction)
        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || included.isEmpty)
      }
    }
    .sheetPadding()
    .sheetFrame(width: 420, height: 500)
    .onAppear {
      included = Set(candidates.map(\.id))
    }
    .onChange(of: allSettings) { included = Set(candidates.map(\.id)) }
  }
}

// MARK: - Import conflicts

/// An import waiting on the user to settle its conflicts, then finished by `finish`.
struct PendingPresetImport: Identifiable {
  let id = UUID()
  var plan: PresetImportPlan
  var finish: @MainActor ([String: PresetConflictResolution]) -> Void
}

extension View {
  /// Asks about each conflict in `pending`'s plan, then calls its `finish`. Import Preset… and
  /// Import from Draw Things both go through this, so they ask the same way.
  func presetImportConflicts(_ pending: Binding<PendingPresetImport?>) -> some View {
    sheet(item: pending) { pending in
      PresetConflictSheet(plan: pending.plan, finish: pending.finish)
    }
  }
}

/// One conflict at a time: an imported preset whose name is taken by one with other settings.
/// Draw Things would replace it (`ConfigurationZoo.appendCustomSpecification`), but a preset here
/// may have been edited since, so the user chooses.
struct PresetConflictSheet: View {
  @Environment(CreateModel.self) private var create
  @Environment(\.dismiss) private var dismiss
  let plan: PresetImportPlan
  let finish: @MainActor ([String: PresetConflictResolution]) -> Void
  @State private var index = 0
  @State private var resolutions: [String: PresetConflictResolution] = [:]
  @State private var forAll = false

  var body: some View {
    let conflicts = plan.conflicts
    let conflict = conflicts[min(index, conflicts.count - 1)]
    VStack(alignment: .leading, spacing: 12) {
      Text(conflicts.count > 1 ? "Preset Already Exists (\(index + 1) of \(conflicts.count))" : "Preset Already Exists")
        .font(.headline)
      Text("A preset named “\(conflict.incoming.name)” is already here with different settings.")
      LabeledContent("Model", value: modelName(conflict.incoming.model))
      Text(differences(conflict)).foregroundStyle(.secondary)
      if conflicts.count > 1 {
        Toggle("Do this for all remaining conflicts", isOn: $forAll)
          .disabled(index >= conflicts.count - 1)
      }
      HStack {
        Spacer()
        Button("Skip", role: .cancel) { choose(.skip) }
          .keyboardShortcut(.cancelAction)
        Button("Keep Both") { choose(.keepBoth) }
          .help("Saves the imported one as “\(conflict.incoming.name) 2” or the next free number.")
        Button("Replace") { choose(.replace) }
          .keyboardShortcut(.defaultAction)
          .help("Overwrites the preset here. A model that uses it as its defaults keeps using it, unless the imported one is for another model.")
      }
    }
    .sheetPadding()
    .sheetFrame(width: 420)
    .interactiveDismissDisabled()
  }

  private func choose(_ resolution: PresetConflictResolution) {
    index = plan.resolve(at: index, as: resolution, forRemaining: forAll, in: &resolutions)
    guard index >= plan.conflicts.count else { return }
    finish(resolutions)
    dismiss()
  }

  private func modelName(_ file: String?) -> String {
    guard let file else { return "All models" }
    return create.availableModels.first { $0.file == file }?.name ?? file
  }

  private func differences(_ conflict: PresetImportPlan.Conflict) -> String {
    var parts: [String] = []
    if conflict.modelDiffers {
      parts.append("The model differs (here: \(modelName(conflict.existing.model))).")
    }
    let titles = conflict.differingSettings.map { SettingsRegistry.byID[$0]?.title ?? $0 }
    switch titles.count {
    case 0: break
    case 1: parts.append("\(titles[0]) differs.")
    case 2...3: parts.append("\(titles.dropLast().joined(separator: ", ")) and \(titles.last!) differ.")
    default: parts.append("\(titles.count) settings differ.")
    }
    return parts.joined(separator: " ")
  }
}

// MARK: - Search field

/// A search field: a magnifying glass, the text and a clear button. Not `.searchable`, which puts
/// the field in the toolbar, and crashes alongside the customizable toolbar there.
struct SearchField: View {
  @Binding var text: String
  var prompt: String

  var body: some View {
    HStack(spacing: 4) {
      Image(systemName: "magnifyingglass")
        .foregroundStyle(.secondary)
        .accessibilityHidden(true)
      TextField(prompt, text: $text)
        .textFieldStyle(.plain)
      // Hidden rather than removed while empty, so the text doesn't shift.
      Button {
        text = ""
      } label: {
        Image(systemName: "xmark.circle.fill")
      }
      .buttonStyle(.plain)
      .foregroundStyle(.secondary)
      .opacity(text.isEmpty ? 0 : 1)
      .disabled(text.isEmpty)
      .accessibilityLabel("Clear")
    }
    .padding(.horizontal, 7)
    .frame(minHeight: 24)
    .background(.fill.quinary, in: .capsule)
    .overlay(Capsule().strokeBorder(.separator))
    .onKeyPress(.escape) {
      guard !text.isEmpty else { return .ignored }
      text = ""
      return .handled
    }
  }
}

// MARK: - Draw Things JSON

/// Settings as the flat JSON Draw Things copies and pastes (its `JSGenerationConfiguration`): the
/// same property names Atelier uses, but sampler and seed mode as their Int8 raw values and
/// lowercase names for the post-processing enums.
@MainActor
enum DrawThingsJSON {
  /// Registry values (keyed by setting id, as in presets) as Draw Things JSON. `marked` adds
  /// `Snapback.anyModelKey`, for copies that `decode(_:readingOlderCopies:)` reads back: the
  /// clipboard's and an image's metadata.
  static func encode(_ values: [String: JSONValue], model: String?, seed: UInt32?, marked: Bool = false) -> Data? {
    var json: [String: JSONValue] = [:]
    for (id, value) in values {
      switch (id, value) {
      case ("size", .object(let size)):
        json["width"] = size["width"]
        json["height"] = size["height"]
      case ("sampler", .string(let name)):
        json[id] = rawValue(of: SamplerType.self, named: name).map(JSONValue.number) ?? value
      case ("seedMode", .string(let name)):
        json[id] = rawValue(of: SeedMode.self, named: name).map(JSONValue.number) ?? value
      case ("colorCalibration", .string(let name)):
        json[id] = .string(name == "disabled" ? "none" : name.lowercased())
      case ("compressionArtifacts", .string(let name)):
        json[id] = .string(name.lowercased())
      default:
        json[id] = value
      }
    }
    if let model { json["model"] = .string(model) }
    if let seed { json["seed"] = .number(Double(seed)) }
    if marked, values["keepUnchangedPixels"] != nil { json[Snapback.anyModelKey] = .bool(true) }
    return try? LayoutStore.encoder.encode(json)
  }

  /// Settings read from pasted JSON: Draw Things' flat configuration, one of its custom_configs.json
  /// entries (`{name, configuration}`), or an Atelier preset file.
  struct Pasted {
    /// Keyed by property name with Atelier's enum names, like a history sidecar's dump.
    var dump: [String: JSONValue]
    var model: String?
    /// Nil when absent or negative (Draw Things' "random").
    var seed: UInt32?
  }

  /// `readingOlderCopies`, for what Atelier copies (Copy Settings as JSON, an image's metadata):
  /// a full copy without `Snapback.anyModelKey` (`isAtelierCopy`) is read as
  /// `Snapback.legacySettings` says. Anything else, such as an agent's or hand-written settings,
  /// is taken as given.
  static func decode(_ data: Data, readingOlderCopies: Bool = false) -> Pasted? {
    if let preset = try? JSONDecoder().decode(Preset.self, from: data) {
      var pasted = Pasted(preset)
      pasted.dump = withoutLoneDimension(pasted.dump)
      return pasted
    }
    var decoded = try? JSONDecoder().decode(JSONValue.self, from: data)
    // A custom_configs.json with one entry is still that entry. With several there's no telling
    // which was meant: `presets(fromFile:named:)` brings in all of them.
    if case .array(let entries)? = decoded, entries.count == 1 { decoded = entries[0] }
    guard case .object(var json)? = decoded else { return nil }
    if case .object(let configuration)? = json["configuration"] { json = configuration }
    var dump: [String: JSONValue] = [:]
    for (key, value) in json {
      switch (key, value) {
      case ("sampler", .number(let raw)):
        dump[key] = name(of: SamplerType.self, raw: raw).map(JSONValue.string)
      case ("seedMode", .number(let raw)):
        dump[key] = name(of: SeedMode.self, raw: raw).map(JSONValue.string)
      case ("scheduler", .string(let name)):
        // Atelier's case names, ComfyUI's names (the raw values) or the inspector's titles.
        dump[key] = Denoiser.Scheduler.allCases.first {
          String(describing: $0) == name || $0.rawValue == name.lowercased()
            || SettingsRegistry.schedulerTitles[$0]?.caseInsensitiveCompare(name) == .orderedSame
        }.map { .string(String(describing: $0)) }
      case ("colorCalibration", .string(let name)):
        dump[key] = caseName(of: ColorCalibration.self, matching: name == "none" ? "disabled" : name)
      case ("compressionArtifacts", .string(let name)):
        dump[key] = caseName(of: CompressionMethod.self, matching: name)
      default:
        dump[key] = value
      }
    }
    // Only settings Atelier knows, so a stray object with a "name" doesn't count as settings.
    let known = withoutLoneDimension(dump.filter {
      SettingsRegistry.byID[$0.key] != nil || $0.key == "width" || $0.key == "height"
    })
    guard !known.isEmpty else { return nil }
    var seed: UInt32?
    if let value = json["seed"]?.doubleValue, value >= 0, value <= Double(UInt32.max) {
      seed = UInt32(value)
    }
    var model: String?
    if case .string(let file)? = json["model"], !file.isEmpty { model = file }
    let older = readingOlderCopies && json[Snapback.anyModelKey] == nil && isAtelierCopy(json)
    return Pasted(dump: older ? Snapback.legacySettings(known, model: model) : known, model: model, seed: seed)
  }

  /// `dump` without a width or height that comes alone: a size changes only with both, so a lone
  /// dimension mustn't apply, nor pair with the other one waiting in settings it's merged into.
  static func withoutLoneDimension(_ dump: [String: JSONValue]) -> [String: JSONValue] {
    guard (dump["width"] == nil) != (dump["height"] == nil) else { return dump }
    var dump = dump
    dump["width"] = nil
    dump["height"] = nil
    return dump
  }

  /// Whether `json` has the shape of Atelier's own copy (`encode` of every setting): a model, and
  /// settings only Atelier has, which every copy since Keep Unchanged Pixels carries.
  static func isAtelierCopy(_ json: [String: JSONValue]) -> Bool {
    json["model"] != nil
      && ["keepUnchangedPixels", "emptyPictureSteps", "usesSolAttention", "selfRefine"].allSatisfy { json[$0] != nil }
  }

  /// Presets from a file: an Atelier preset, or what Draw Things exports and keeps in
  /// custom_configs.json, an array of `{name, configuration}` (`ConfigurationZoo.availableSpecifications`).
  /// A lone configuration has no name of its own, so it takes `fallbackName`. Entries with no
  /// setting Atelier knows are left out.
  static func presets(fromFile data: Data, named fallbackName: String) -> [Preset] {
    if let preset = try? JSONDecoder().decode(Preset.self, from: data) { return [preset] }
    guard let json = try? JSONDecoder().decode(JSONValue.self, from: data) else { return [] }
    let entries: [JSONValue]
    if case .array(let list) = json { entries = list } else { entries = [json] }
    return entries.compactMap { entry in
      guard let entryData = try? JSONEncoder().encode(entry),
            let pasted = decode(entryData)
      else { return nil }
      var values: [String: JSONValue] = [:]
      for descriptor in SettingsRegistry.all {
        if let value = descriptor.read(pasted.dump) { values[descriptor.id] = value }
      }
      guard !values.isEmpty else { return nil }
      var name = fallbackName
      if case .object(let fields) = entry, case .string(let given)? = fields["name"], !given.isEmpty {
        name = given
      }
      return Preset(name: name, values: values, model: pasted.model)
    }
  }

  private static func rawValue<E: CaseIterable & RawRepresentable>(of _: E.Type, named name: String)
    -> Double? where E.RawValue == Int8
  {
    E.allCases.first { String(describing: $0) == name }.map { Double($0.rawValue) }
  }

  private static func name<E: CaseIterable & RawRepresentable>(of _: E.Type, raw: Double) -> String?
    where E.RawValue == Int8
  {
    E.allCases.first { Double($0.rawValue) == raw }.map { String(describing: $0) }
  }

  private static func caseName<E: CaseIterable>(of _: E.Type, matching name: String) -> JSONValue? {
    E.allCases.first { String(describing: $0).caseInsensitiveCompare(name) == .orderedSame }
      .map { .string(String(describing: $0)) }
  }
}

extension DrawThingsJSON.Pasted {
  /// A preset's values as a dump (its size split into width and height), with its model.
  init(_ preset: Preset) {
    var dump: [String: JSONValue] = [:]
    for (id, value) in preset.values {
      if id == "size", case .object(let size) = value {
        dump["width"] = size["width"]
        dump["height"] = size["height"]
      } else {
        dump[id] = value
      }
    }
    self.init(dump: dump, model: preset.model, seed: nil)
  }
}

// MARK: - Settings in image files

/// Generation settings carried in an image file. Draw Things writes a JSON object to the EXIF
/// UserComment (ImageIO also writes it to PNGs as XMP `exif:UserComment`): the prompt (`c`), the
/// negative prompt (`uc`), a few summary fields and the whole configuration (`v2`, the flat JSON
/// of Copy Settings), with a readable summary as the image description. Older builds put the same
/// JSON in the PNG Comment. Atelier's exports carry the same plus their sidecar in an `Atelier`
/// iTXt chunk.
nonisolated enum ImageMetadata {
  /// What an image file embeds, read off the main actor; `settings(from:)` interprets it.
  struct Embedded: Sendable {
    /// EXIF UserComment and PNG Comment, in that order.
    var comments: [String]
    /// The `Atelier` iTXt chunk: a history sidecar.
    var atelier: String?
  }

  struct Settings {
    var prompt: String
    var negativePrompt: String
    var pasted: DrawThingsJSON.Pasted
  }

  static func embedded(at url: URL) -> Embedded? {
    (try? Data(contentsOf: url, options: .mappedIfSafe)).flatMap(embedded(in:))
  }

  static func embedded(in data: Data) -> Embedded? {
    var comments: [String] = []
    if let source = CGImageSourceCreateWithData(data as CFData, nil),
       let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    {
      let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
      let png = properties[kCGImagePropertyPNGDictionary] as? [CFString: Any]
      comments = [exif?[kCGImagePropertyExifUserComment], png?[kCGImagePropertyPNGComment]]
        .compactMap { $0 as? String }
    }
    let atelier = PNGText.text(keyword: "Atelier", in: data)
    guard !comments.isEmpty || atelier != nil else { return nil }
    return Embedded(comments: comments, atelier: atelier)
  }

  /// The prompts, model, seed and settings an image carries: Atelier's sidecar when there is one
  /// (exact), else Draw Things' JSON.
  @MainActor static func settings(from embedded: Embedded) -> Settings? {
    if let atelier = embedded.atelier,
       let sidecar = try? sidecarDecoder.decode(HistoryStore.Sidecar.self, from: Data(atelier.utf8))
    {
      return settings(from: sidecar)
    }
    for comment in embedded.comments {
      if let settings = drawThings(comment) { return settings }
    }
    return nil
  }

  /// The prompts, model, seed and settings an Atelier history sidecar records, exactly.
  @MainActor static func settings(from sidecar: HistoryStore.Sidecar) -> Settings {
    Settings(
      prompt: sidecar.prompt, negativePrompt: sidecar.negativePrompt,
      pasted: DrawThingsJSON.Pasted(
        dump: sidecar.configuration, model: sidecar.model, seed: sidecar.seed))
  }

  @MainActor private static func drawThings(_ comment: String) -> Settings? {
    guard case .object(let json)? = try? JSONDecoder().decode(JSONValue.self, from: Data(comment.utf8))
    else { return nil }
    var flat = legacy(json)
    if case .object(let v2)? = json["v2"] { flat = v2 }
    guard let data = try? JSONEncoder().encode(JSONValue.object(flat)),
          let pasted = DrawThingsJSON.decode(data, readingOlderCopies: true)
    else { return nil }
    func text(_ key: String) -> String {
      if case .string(let value)? = json[key] { return value }
      return ""
    }
    return Settings(prompt: text("c"), negativePrompt: text("uc"), pasted: pasted)
  }

  /// The summary fields of an image without `v2`, under its configuration's names.
  @MainActor private static func legacy(_ json: [String: JSONValue]) -> [String: JSONValue] {
    var flat: [String: JSONValue] = [:]
    for (key, name) in [
      ("steps", "steps"), ("scale", "guidanceScale"), ("seed", "seed"), ("model", "model"),
      ("strength", "strength"), ("shift", "shift"),
    ] {
      flat[name] = json[key]
    }
    if case .string(let size)? = json["size"] {
      let sides = size.split(separator: "x").compactMap { Double($0) }
      if sides.count == 2 {
        flat["width"] = .number(sides[0])
        flat["height"] = .number(sides[1])
      }
    }
    if case .string(let title)? = json["sampler"],
       let sampler = SettingsRegistry.samplerTitles.first(where: { $0.value == title })?.key
    {
      flat["sampler"] = .number(Double(sampler.rawValue))
    }
    if case .string(let title)? = json["scheduler"],
       let scheduler = SettingsRegistry.schedulerTitles.first(where: { $0.value == title })?.key
    {
      flat["scheduler"] = .string(String(describing: scheduler))
    }
    if case .string(let title)? = json["seed_mode"],
       let mode = seedModeTitles.first(where: { $0.value == title })?.key
    {
      flat["seedMode"] = .number(Double(mode.rawValue))
    }
    return flat
  }

  /// ImageIO properties that embed a history item's settings as Draw Things does.
  @MainActor static func properties(for sidecar: HistoryStore.Sidecar) -> [CFString: Any] {
    let dump = sidecar.configuration
    var values: [String: JSONValue] = [:]
    for descriptor in SettingsRegistry.all {
      if let value = descriptor.read(dump) { values[descriptor.id] = value }
    }
    let prompt = sidecar.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
    let negativePrompt = sidecar.negativePrompt.trimmingCharacters(in: .whitespacesAndNewlines)
    let sampler =
      SamplerType.allCases.first { String(describing: $0) == sidecar.sampler }
        .flatMap { SettingsRegistry.samplerTitles[$0] } ?? sidecar.sampler
    var seedMode = ""
    if case .string(let name)? = dump["seedMode"],
       let mode = SeedMode.allCases.first(where: { String(describing: $0) == name })
    {
      seedMode = seedModeTitles[mode] ?? name
    }
    let strength = dump["strength"]?.doubleValue ?? 1
    let size = "\(sidecar.width)x\(sidecar.height)"

    var json: [String: Any] = [
      "c": prompt, "uc": negativePrompt, "steps": sidecar.steps, "sampler": sampler,
      "scale": Double(sidecar.guidanceScale), "seed": sidecar.seed, "size": size,
      "model": sidecar.model, "strength": strength, "seed_mode": seedMode,
    ]
    var description = prompt + "\n"
    if !negativePrompt.isEmpty { description += "-\(negativePrompt)\n" }
    description +=
      "Steps: \(sidecar.steps), Sampler: \(sampler), Guidance Scale: \(sidecar.guidanceScale), Seed: \(sidecar.seed), Size: \(size), Model: \(sidecar.model), Strength: \(strength), Seed Mode: \(seedMode)"
    if sidecar.shift != 1 {
      json["shift"] = Double(sidecar.shift)
      description += ", Shift: \(sidecar.shift)"
    }
    // Draw Things has no scheduler; say so only when it isn't the sampler's own.
    if case .string(let name)? = dump["scheduler"],
       let scheduler = Denoiser.Scheduler.allCases.first(where: { String(describing: $0) == name }),
       scheduler != .samplerDefault
    {
      let title = SettingsRegistry.schedulerTitles[scheduler] ?? name
      json["scheduler"] = title
      description += ", Scheduler: \(title)"
    }
    // Nor Self-Refine: only when it was on, as the project keeps it (`Profile.selfRefine`).
    if let refine = selfRefine(in: dump) {
      json["self_refine"] = [
        "start": refine.start, "end": refine.end, "substeps": refine.substeps,
        "threshold": refine.threshold, "perturb": refine.perturb,
      ]
      description += ", " + refine.text
    }
    // Nor Empty Picture: a step's dump names it only where it runs (`ProjectMapping.dump(of:)`).
    if let steps = dump["emptyPictureSteps"]?.doubleValue, steps.isFinite, steps >= 1, steps < 1e6 {
      json["empty_picture_steps"] = Int(steps)
      description += ", Empty Picture: \(Int(steps)) step\(Int(steps) == 1 ? "" : "s")"
    }
    // Nor a VAE of another file than the model's own; `v2` carries the file for Load Settings.
    if case .string(let file)? = dump["autoencoder"], let file = VAEChoices.validFile(file) {
      json["vae"] = file
      description += ", VAE: \(VAEChoices.name(of: file))"
    }
    if let data = DrawThingsJSON.encode(values, model: sidecar.model, seed: sidecar.seed, marked: true),
       let v2 = try? JSONSerialization.jsonObject(with: data)
    {
      json["v2"] = v2
    }
    var properties: [CFString: Any] = [
      kCGImagePropertyTIFFDictionary: [
        kCGImagePropertyTIFFImageDescription: description, kCGImagePropertyTIFFSoftware: "Atelier",
      ]
    ]
    if let data = try? JSONSerialization.data(withJSONObject: json, options: .sortedKeys) {
      properties[kCGImagePropertyExifDictionary] = [
        kCGImagePropertyExifUserComment: String(decoding: data, as: UTF8.self)
      ]
    }
    return properties
  }

  /// A dump's Self-Refine settings when it's on, with the line an image's description gives them.
  static func selfRefine(in dump: [String: JSONValue])
    -> (start: Int, end: Int, substeps: Int, threshold: Double, perturb: Double, text: String)?
  {
    guard dump["selfRefine"] == .bool(true),
          let start = dump["selfRefineStart"]?.doubleValue, let end = dump["selfRefineEnd"]?.doubleValue,
          let substeps = dump["selfRefineSubsteps"]?.doubleValue,
          let threshold = dump["selfRefineThreshold"]?.doubleValue,
          let perturb = dump["selfRefinePerturb"]?.doubleValue,
          [start, end, substeps, threshold, perturb].allSatisfy({ $0.isFinite && abs($0) < 1e6 })
    else { return nil }
    let (first, last, count) = (Int(start), Int(end), Int(substeps))
    let steps = first == last ? "step \(first)" : "steps \(first)–\(last)"
    let text =
      "Self-Refine: \(steps), \(count) sub-step\(count == 1 ? "" : "s"), threshold \(String(format: "%g", threshold)), perturb \(String(format: "%g", perturb))"
    return (first, last, count, threshold, perturb, text)
  }

  /// Draw Things' names for the seed modes, as in its image descriptions.
  private static let seedModeTitles: [SeedMode: String] = [
    .legacy: "Legacy", .torchCpuCompatible: "Torch CPU Compatible", .scaleAlike: "Scale Alike",
    .nvidiaGpuCompatible: "NVIDIA GPU Compatible",
  ]

  private static let sidecarDecoder: JSONDecoder = {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return decoder
  }()
}
