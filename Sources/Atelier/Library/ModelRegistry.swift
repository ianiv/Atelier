@preconcurrency import Diffusion
import Foundation
@preconcurrency import ModelZoo

/// Entries pass through Atelier's model list as `JSONValue`s, unchanged: fields this engine
/// doesn't know, versions it can't decode and Atelier's own `atelier_` keys all survive every
/// edit, and equality is the value's, which makes diffing two lists by entry trivial.
nonisolated extension JSONValue {
  var object: [String: JSONValue]? {
    if case .object(let value) = self { return value }
    return nil
  }

  var string: String? {
    if case .string(let value) = self { return value }
    return nil
  }

  subscript(key: String) -> JSONValue? {
    object?[key]
  }

  /// The `file` an entry of a model list describes, the key every edit matches entries by.
  var file: String? { self["file"]?.string }

  /// `value` encoded as JSON and read back as a value.
  static func encoding(_ value: some Encodable, encoder: JSONEncoder = JSONEncoder()) throws -> JSONValue {
    try JSONDecoder().decode(JSONValue.self, from: encoder.encode(value))
  }
}

/// One models folder's `atelier-models.json`: Atelier's own list of the models, LoRAs and VAEs
/// whose files are in that folder. Model and LoRA entries keep exactly the encoding of Draw Things'
/// custom.json and custom_lora.json (the engine's `Specification`s, snake case), so an entry can be
/// copied into either by hand and migration is a raw copy. VAE entries (`RegistryVAE`) are
/// Atelier's own: Draw Things has no list of VAEs.
nonisolated struct RegistryFile: Hashable, Sendable {
  static let currentFormat = 1

  /// The size, date and SHA-256 of a Draw Things list when its entries were copied in
  /// (`ModelRegistryMigration`). A list with a stamp is never copied again.
  struct MigrationStamp: Codable, Hashable, Sendable {
    var size: Int64
    var modified: Double
    var sha256: String
  }

  var format = currentFormat
  var models: [JSONValue] = []
  var loras: [JSONValue] = []
  var vaes: [JSONValue] = []
  /// By list name: "custom.json", "custom_lora.json".
  var migrated: [String: MigrationStamp] = [:]
  /// Top-level keys this version doesn't know, written back as they were.
  var other: [String: JSONValue] = [:]

  func entries(_ kind: ModelRegistry.Kind) -> [JSONValue] {
    switch kind {
    case .model: models
    case .lora: loras
    case .vae: vaes
    }
  }

  /// The entry for `file`, if the list has one.
  func entry(for file: String, _ kind: ModelRegistry.Kind) -> JSONValue? {
    entries(kind).first { $0.file == file }
  }

  func lists(_ file: String, _ kind: ModelRegistry.Kind) -> Bool {
    entry(for: file, kind) != nil
  }

  /// Puts `entry` in place of the one for its file, or adds it. The old entry's `atelier_` keys
  /// stay unless `entry` sets them; `alsoVersions`, when given, replaces `LoRAVersions.key` (an
  /// empty list removes it), `trainedFor`, when given, replaces `LoRAVersions.trainedForKey`
  /// (`.some(nil)` removes it), and `origin`, when given, sets `ModelRegistry.originKey`.
  mutating func upsert(
    _ entry: JSONValue, _ kind: ModelRegistry.Kind, alsoVersions: [String]? = nil, trainedFor: String?? = nil,
    origin: String? = nil
  ) {
    guard var fields = entry.object, let file = entry.file else { return }
    var list = entries(kind)
    let index = list.firstIndex { $0.file == file }
    if let index, let old = list[index].object {
      for (key, value) in old where key.hasPrefix(ModelRegistry.atelierPrefix) && fields[key] == nil {
        fields[key] = value
      }
    }
    if let alsoVersions {
      fields[LoRAVersions.key] = alsoVersions.isEmpty ? nil : .array(alsoVersions.map(JSONValue.string))
    }
    if let trainedFor { fields[LoRAVersions.trainedForKey] = trainedFor.map(JSONValue.string) }
    if let origin { fields[ModelRegistry.originKey] = .string(origin) }
    if let index {
      list[index] = .object(fields)
      list = list.enumerated().filter { $0.offset == index || $0.element.file != file }.map(\.element)
    } else {
      list.append(.object(fields))
    }
    set(list, kind)
  }

  /// Changes the entry for `file` in place, keeping every other field. Returns whether it has one.
  @discardableResult
  mutating func update(_ file: String, _ kind: ModelRegistry.Kind, _ change: (inout [String: JSONValue]) -> Void) -> Bool {
    var list = entries(kind)
    guard let index = list.firstIndex(where: { $0.file == file }), var fields = list[index].object else { return false }
    change(&fields)
    list[index] = .object(fields)
    set(list, kind)
    return true
  }

  /// Removes the entries for `files`, keeping the rest as written and in their order. Returns
  /// whether any went.
  @discardableResult
  mutating func remove(files: Set<String>, _ kind: ModelRegistry.Kind) -> Bool {
    let list = entries(kind)
    let kept = list.filter { $0.file.map { !files.contains($0) } ?? true }
    guard kept.count != list.count else { return false }
    set(kept, kind)
    return true
  }

  private mutating func set(_ list: [JSONValue], _ kind: ModelRegistry.Kind) {
    switch kind {
    case .model: models = list
    case .lora: loras = list
    case .vae: vaes = list
    }
  }
}

/// A VAE Atelier imported (`VAEImporter`), as its entry in `RegistryFile.vaes`: the file, the name
/// it shows, and the model family whose VAE architecture it fits (`version`, with `modifier` for a
/// family whose modifier changes the decoder, Qwen Image Layered's). The family is recorded
/// because the file alone can't always say: SD 1 and SDXL, SD3 and FLUX.1 share a network.
nonisolated struct RegistryVAE: Codable, Hashable, Sendable {
  var file: String
  var name: String
  var version: ModelVersion
  var modifier: SamplerModifier?
}

/// Atelier's own model list, one `atelier-models.json` per models folder (`RegistryFile`), and how
/// it's merged with Draw Things' lists (custom.json and custom_lora.json, which Atelier only
/// reads) into what the engine's tables get. Atelier never writes Draw Things' lists: Draw Things
/// rewrites them through its own engine, dropping what it doesn't know, and a folder another app
/// owns can't always be read, so Atelier's entries live in a file only Atelier writes, beside the
/// files they describe.
///
/// Every writer edits from a fresh read (`edit(folder:_:)`), refuses a file that exists but can't
/// be read or parsed, or that a newer Atelier wrote, and writes atomically. Edits run under one
/// process-wide lock: moves write from off the main actor while imports and edits write on it.
nonisolated enum ModelRegistry {
  static let fileName = "atelier-models.json"
  /// The prefix of every key Atelier adds to an entry.
  static let atelierPrefix = "atelier_"
  /// Where an entry came from: `imported`, `listed` (a file listed under a family), `migrated`
  /// (copied from a Draw Things list) or `drawthings` (a Draw Things entry edited in Atelier).
  /// Informational only: nothing reads it.
  static let originKey = "atelier_origin"

  enum Kind: Sendable, CaseIterable {
    case model, lora, vae

    /// The file's key for the list of this kind.
    var key: String {
      switch self {
      case .model: "models"
      case .lora: "loras"
      case .vae: "vaes"
      }
    }
  }

  enum RegistryError: LocalizedError, Equatable {
    case unreadable(String)
    case newerFormat(String)

    var errorDescription: String? {
      switch self {
      case .unreadable(let path):
        "\(path) couldn't be read, so it was left as it is. Fix or remove it, then try again."
      case .newerFormat(let path):
        "\(path) was written by a newer version of Atelier, so this one leaves it as it is."
      }
    }
  }

  /// Where an entry the engine's tables got comes from.
  enum Source: Hashable, Sendable {
    /// A models folder's `atelier-models.json`.
    case atelier(URL)
    /// A Draw Things list file, read only.
    case drawThings(URL)

    var isAtelier: Bool {
      if case .atelier = self { return true }
      return false
    }

    /// The models folder whose Atelier file has the entry.
    var atelierFolder: URL? {
      if case .atelier(let folder) = self { return folder }
      return nil
    }

    /// The folder of the list that has the entry.
    var folder: URL {
      switch self {
      case .atelier(let folder): folder
      case .drawThings(let list): list.deletingLastPathComponent()
      }
    }
  }

  static func url(in folder: URL) -> URL {
    folder.appendingPathComponent(fileName)
  }

  // MARK: - The file

  /// Reads a file's contents. Unreadable: not a JSON object, or `models`, `loras` or `vaes` that
  /// aren't arrays, or a `format` that isn't a number. Elements that aren't objects are kept as they are.
  static func parse(_ data: Data) throws -> RegistryFile {
    guard case .object(var fields)? = try? JSONDecoder().decode(JSONValue.self, from: data) else {
      throw RegistryError.unreadable("")
    }
    var file = RegistryFile()
    switch fields.removeValue(forKey: "format") {
    case nil: break
    case .number(let format)? where format.rounded() == format && abs(format) < 1e9: file.format = Int(format)
    default: throw RegistryError.unreadable("")
    }
    for kind in Kind.allCases {
      switch fields.removeValue(forKey: kind.key) {
      case nil: break
      case .array(let entries)?:
        switch kind {
        case .model: file.models = entries
        case .lora: file.loras = entries
        case .vae: file.vaes = entries
        }
      default: throw RegistryError.unreadable("")
      }
    }
    if let migrated = fields.removeValue(forKey: "migrated") {
      for (name, value) in migrated.object ?? [:] {
        if let stamp = try? JSONDecoder().decode(RegistryFile.MigrationStamp.self, from: JSONEncoder().encode(value)) {
          file.migrated[name] = stamp
        }
      }
    }
    file.other = fields
    return file
  }

  static func encode(_ file: RegistryFile) throws -> Data {
    var fields = file.other
    fields["format"] = .number(Double(file.format))
    fields["models"] = .array(file.models)
    fields["loras"] = .array(file.loras)
    // Only once there's one, so a file without VAEs is written as an older Atelier wrote it.
    if !file.vaes.isEmpty { fields["vaes"] = .array(file.vaes) }
    if !file.migrated.isEmpty {
      fields["migrated"] = try .object(file.migrated.mapValues { try JSONValue.encoding($0) })
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(JSONValue.object(fields))
  }

  /// `folder`'s file, or nil when it has none. Throws `unreadable` for one that can't be read or
  /// parsed; a newer format is returned (read best-effort) for the caller to judge. Only a read
  /// that says the file doesn't exist counts as none: a folder that can't be searched, or a volume
  /// that doesn't answer, can't tell, and a write starting from nothing would replace the file.
  static func read(folder: URL) throws -> RegistryFile? {
    let url = url(in: folder)
    let data: Data
    do {
      data = try Data(contentsOf: url)
    } catch {
      if isNoSuchFile(error) { return nil }
      throw RegistryError.unreadable(url.path)
    }
    do {
      return try parse(data)
    } catch {
      throw RegistryError.unreadable(url.path)
    }
  }

  /// Whether a read failed because the file isn't there, and only that.
  static func isNoSuchFile(_ error: Error) -> Bool {
    let error = error as NSError
    if error.domain == NSCocoaErrorDomain, error.code == NSFileReadNoSuchFileError || error.code == NSFileNoSuchFileError {
      return true
    }
    if error.domain == NSPOSIXErrorDomain, error.code == Int(ENOENT) { return true }
    return (error.userInfo[NSUnderlyingErrorKey] as? NSError).map {
      $0.domain == NSPOSIXErrorDomain && $0.code == Int(ENOENT)
    } ?? false
  }

  private static let lock = NSLock()

  /// Changes `folder`'s file: reads it fresh, applies `change` and writes it atomically, all
  /// under the lock. A missing file starts empty and is made on the first change; nothing is
  /// written when `change` leaves the file as it was. Throws, changing nothing, when the file
  /// can't be read or parsed or was written by a newer Atelier, and when `change` throws.
  /// Returns the file as it now is.
  @discardableResult
  static func edit(folder: URL, _ change: (inout RegistryFile) throws -> Void) throws -> RegistryFile {
    lock.lock()
    defer { lock.unlock() }
    return try editHoldingLock(folder: folder, change)
  }

  /// `edit(folder:_:)`'s work, for a caller that holds the lock.
  private static func editHoldingLock(folder: URL, _ change: (inout RegistryFile) throws -> Void) throws -> RegistryFile {
    let url = url(in: folder)
    let original = try read(folder: folder) ?? RegistryFile()
    guard original.format <= RegistryFile.currentFormat else { throw RegistryError.newerFormat(url.path) }
    var file = original
    try change(&file)
    guard file != original else { return file }
    file.format = RegistryFile.currentFormat
    try encode(file).write(to: url, options: .atomic)
    return file
  }

  /// Moves the entry for `file` from `source`'s file to `destination`'s, as it is, replacing one
  /// the destination had. The destination is written first: a failure in between leaves the entry
  /// in both, which is read once (the first folder's wins). Returns whether the source had one.
  /// The lock is held throughout, so an edit of the entry meanwhile can't be lost.
  @discardableResult
  static func moveEntry(file: String, _ kind: Kind, from source: URL, to destination: URL) throws -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard let read = try read(folder: source) else { return false }
    guard read.format <= RegistryFile.currentFormat else { throw RegistryError.newerFormat(url(in: source).path) }
    guard let entry = read.entry(for: file, kind) else { return false }
    _ = try editHoldingLock(folder: destination) { $0.upsert(entry, kind) }
    _ = try editHoldingLock(folder: source) { $0.remove(files: [file], kind) }
    return true
  }

  // MARK: - Entries

  /// The encoding custom.json and custom_lora.json use, which entries here keep.
  static func entry(_ specification: some Encodable) throws -> JSONValue {
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    return try JSONValue.encoding(specification, encoder: encoder)
  }

  /// Each entry as the engine's model specification, nil for one it can't decode (an unknown
  /// version, say), in the same order (`migrated`). An entry naming any file that isn't a plain
  /// file name is nil too (`namesAPath`): a list is only data, and deletes and moves join its files
  /// to a models folder's path.
  static func decodeModels(_ entries: [JSONValue]) -> [ModelZoo.Specification?] {
    decode(ModelZoo.Specification.self, entries).map {
      $0.flatMap { files(of: $0).allSatisfy(isPlainFileName) ? migrated($0) : nil }
    }
  }

  /// `specification` as this engine takes it: entries written before the engine had
  /// `.ideogram4_6` list Ideogram 4.6 dev as `.ideogram4` with the `.kontext` modifier. Only the
  /// entry in memory changes; the list keeps what it says, which older copies of Atelier still read.
  static func migrated(_ specification: ModelZoo.Specification) -> ModelZoo.Specification {
    guard specification.version == .ideogram4, specification.modifier == .kontext else { return specification }
    var specification = specification
    specification.version = .ideogram4_6
    return specification
  }

  /// Every file a model specification names itself: the model and its encoders, VAE and stage
  /// models (`ModelLibrary.files(of:)` adds the engine's defaults for those it leaves out). An empty
  /// companion name names nothing: lists may write one for a companion a model doesn't use.
  static func files(of specification: ModelZoo.Specification) -> [String] {
    let companions =
      [specification.textEncoder, specification.autoencoder, specification.imageEncoder, specification.clipEncoder,
       specification.t5Encoder, specification.diffusionMapping].compactMap(\.self)
      + (specification.additionalClipEncoders ?? []) + (specification.stageModels ?? [])
      + (specification.latentsUpscalers ?? []).map(\.file)
    return [specification.file] + companions.filter { !$0.isEmpty }
  }

  /// Whether `raw`, a `kind` entry, decodes but names a file that isn't a plain file name, which
  /// is why the decode functions leave it out.
  static func namesAPath(_ raw: JSONValue, _ kind: Kind) -> Bool {
    let files: [String]? =
      switch kind {
      case .model: decode(ModelZoo.Specification.self, [raw]).first?.map(files(of:))
      case .lora: decode(LoRAZoo.Specification.self, [raw]).first?.map { [$0.file] }
      case .vae: decode(RegistryVAE.self, [raw]).first?.map { [$0.file] }
      }
    return files.map { !$0.allSatisfy(isPlainFileName) } ?? false
  }

  /// Whether `file` names a file inside a folder: no path, no `..`.
  static func isPlainFileName(_ file: String) -> Bool {
    VAEChoices.validFile(file) != nil
  }

  /// Each entry as a LoRA with the other versions it's listed for (`LoRAVersions.key`, checked
  /// against the allowed sets) and the Ideogram 4 version it was trained for
  /// (`LoRAVersions.trainedForKey`, checked the same way), nil for one the engine can't decode or
  /// whose `file` isn't a plain file name, in the same order.
  static func decodeLoRAs(_ entries: [JSONValue]) -> [LoRAVersions.Entry?] {
    zip(entries, decode(LoRAZoo.Specification.self, entries)).map { raw, specification in
      guard let specification, isPlainFileName(specification.file) else { return nil }
      let also: [String]? =
        if case .array(let values)? = raw[LoRAVersions.key] {
          values.allSatisfy { $0.string != nil } ? values.compactMap(\.string) : nil
        } else { nil }
      let primary = specification.version.rawValue
      return LoRAVersions.migrated(
        LoRAVersions.Entry(
          specification: specification, also: LoRAVersions.alsoVersions(primary: primary, raw: also),
          trainedFor: LoRAVersions.trainedFor(primary: primary, raw: raw[LoRAVersions.trainedForKey]?.string)))
    }
  }

  /// Each entry as an imported VAE, nil for one this engine can't decode (an unknown version,
  /// say) or whose `file` isn't a plain file name, in the same order.
  static func decodeVAEs(_ entries: [JSONValue]) -> [RegistryVAE?] {
    decode(RegistryVAE.self, entries).map { $0.flatMap { isPlainFileName($0.file) ? $0 : nil } }
  }

  /// The entry for an imported VAE.
  static func entry(vae: RegistryVAE) throws -> JSONValue {
    try entry(vae)
  }

  private static func decode<Value: Decodable>(_: Value.Type, _ entries: [JSONValue]) -> [Value?] {
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    guard let data = try? JSONEncoder().encode(entries),
          let values = try? decoder.decode([Lenient<Value>].self, from: data), values.count == entries.count
    else { return entries.map { _ in nil } }
    return values.map(\.value)
  }

  // MARK: - Merging

  /// One Draw Things list as last read: its file and its entries.
  struct DrawThingsList: Sendable {
    var url: URL
    var entries: [JSONValue]
  }

  /// What the engine's tables get from every list, first entry per file.
  struct Merged: @unchecked Sendable {
    struct Model {
      var specification: ModelZoo.Specification
      var raw: JSONValue
      var source: Source
    }

    struct VAE {
      var entry: RegistryVAE
      var raw: JSONValue
      var source: Source
    }

    struct LoRA {
      var entry: LoRAVersions.Entry
      var raw: JSONValue
      var source: Source
      /// Its file is in a models folder. A Draw Things LoRA without one is kept only to pass on
      /// its trigger words to a copy (`ModelLibrary.linkingLoRACopies`), then dropped.
      var isPresent: Bool

      /// Listed in the library and the engine's table.
      var isListed: Bool { isPresent || source.isAtelier }
    }

    var models: [Model] = []
    var loras: [LoRA] = []
    /// Imported VAEs, from Atelier's files only.
    var vaes: [VAE] = []
    /// Entries this engine can't decode, kept in their files but not listed.
    var undecodable = 0
    /// Entries naming a file with a path (`namesAPath`), kept in their files but not listed.
    var namingAPath = 0

    mutating func countUnlisted(_ raw: JSONValue, _ kind: Kind) {
      guard raw.object != nil else { return }
      if ModelRegistry.namesAPath(raw, kind) { namingAPath += 1 } else { undecodable += 1 }
    }

    /// Every listed model's file: models that came from a list, which can't be downloaded again.
    var customFiles: Set<String> { Set(models.map(\.specification.file)) }
    /// The models listed in Atelier's files.
    var atelierModelFiles: Set<String> { Set(models.filter(\.source.isAtelier).map(\.specification.file)) }
  }

  /// Atelier's files (in folder order) win over Draw Things' lists (models folders' own lists,
  /// then Draw Things sources, in the order given); within each the first entry for a file wins.
  /// A Draw Things model is listed only while `isPresent` says its file is in a models folder; a
  /// Draw Things LoRA without one comes back with `isPresent` false. Atelier's entries are always
  /// listed: one whose file is missing can still be removed from the library.
  static func merge(
    atelier: [(folder: URL, file: RegistryFile)], drawThingsModels: [DrawThingsList], drawThingsLoRAs: [DrawThingsList],
    isPresent: (String) -> Bool
  ) -> Merged {
    var merged = Merged()
    var seenModels = Set<String>()
    var seenLoRAs = Set<String>()
    var seenVAEs = Set<String>()
    for (folder, file) in atelier {
      for (raw, specification) in zip(file.models, decodeModels(file.models)) {
        guard let specification else {
          merged.countUnlisted(raw, .model)
          continue
        }
        guard seenModels.insert(specification.file).inserted else { continue }
        merged.models.append(Merged.Model(specification: specification, raw: raw, source: .atelier(folder)))
      }
      for (raw, entry) in zip(file.loras, decodeLoRAs(file.loras)) {
        guard let entry else {
          merged.countUnlisted(raw, .lora)
          continue
        }
        guard seenLoRAs.insert(entry.specification.file).inserted else { continue }
        merged.loras.append(
          Merged.LoRA(entry: entry, raw: raw, source: .atelier(folder), isPresent: isPresent(entry.specification.file)))
      }
      for (raw, entry) in zip(file.vaes, decodeVAEs(file.vaes)) {
        guard let entry else {
          merged.countUnlisted(raw, .vae)
          continue
        }
        guard seenVAEs.insert(entry.file).inserted else { continue }
        merged.vaes.append(Merged.VAE(entry: entry, raw: raw, source: .atelier(folder)))
      }
    }
    for list in drawThingsModels {
      for (raw, specification) in zip(list.entries, decodeModels(list.entries)) {
        guard let specification else {
          merged.countUnlisted(raw, .model)
          continue
        }
        guard isPresent(specification.file), seenModels.insert(specification.file).inserted else { continue }
        merged.models.append(Merged.Model(specification: specification, raw: raw, source: .drawThings(list.url)))
      }
    }
    for list in drawThingsLoRAs {
      for (raw, entry) in zip(list.entries, decodeLoRAs(list.entries)) {
        guard let entry else {
          merged.countUnlisted(raw, .lora)
          continue
        }
        guard seenLoRAs.insert(entry.specification.file).inserted else { continue }
        merged.loras.append(
          Merged.LoRA(entry: entry, raw: raw, source: .drawThings(list.url), isPresent: isPresent(entry.specification.file)))
      }
    }
    return merged
  }
}

// MARK: - Reading every list

nonisolated extension ModelRegistry {
  /// The size and date of a file or folder; both nil when it can't be seen.
  struct FileStamp: Equatable, Sendable {
    var path: String
    var modified: Date?
    var size: Int?

    init(_ url: URL) {
      path = url.path
      let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
      modified = attributes?[.modificationDate] as? Date
      size = (attributes?[.size] as? NSNumber)?.intValue
    }

    /// The stamp of a file in a folder that may be a picked one (iPad), read through the folder's
    /// bookmark (`FolderBookmarks.open`): a source isn't held open as the models folders are.
    init(scoped url: URL) {
      let access = FolderBookmarks.open(url.deletingLastPathComponent().path)
      defer { withExtendedLifetime(access) {} }
      self.init(access.url.appendingPathComponent(url.lastPathComponent))
      path = url.path
    }
  }

  /// What says the lists may have changed since they were read: each list file's size and date
  /// (`lists`), and each models folder's date (`folders`): a model or LoRA file added, removed or
  /// renamed in it, which decides whether a Draw Things entry is listed.
  struct Stamps: Equatable, Sendable {
    var lists: [FileStamp] = []
    var folders: [FileStamp] = []
  }

  /// The Draw Things lists a models folder holds itself, which Atelier only reads.
  static let drawThingsListNames = (models: "custom.json", loras: "custom_lora.json")

  /// One models folder's Atelier file as read.
  struct AtelierList: Sendable {
    var folder: URL
    var file: RegistryFile
  }

  /// Everything one read of the lists found, for `merge`.
  struct Inputs: Sendable {
    /// The models folders that could be reached, in the person's order.
    var directories: [URL] = []
    var atelier: [AtelierList] = []
    /// Atelier files that exist but couldn't be read or parsed: nothing is listed from them and
    /// nothing is written to them.
    var unreadable: [URL] = []
    var drawThingsModels: [DrawThingsList] = []
    var drawThingsLoRAs: [DrawThingsList] = []
    /// The names of the files in the models folders.
    var present: Set<String> = []
    var stamps = Stamps()
    /// The registered Draw Things sources read (`DrawThingsLists.sources`).
    var sources: [URL] = []
    var drawThingsStatus = DrawThingsLists.Status()

    func merged() -> Merged {
      ModelRegistry.merge(
        atelier: atelier.map { ($0.folder, $0.file) }, drawThingsModels: drawThingsModels, drawThingsLoRAs: drawThingsLoRAs,
        isPresent: present.contains)
    }

    /// The Atelier file of `folder` as last read or written.
    func atelierFile(_ folder: URL) -> RegistryFile? {
      atelier.first { $0.folder.standardizedFileURL == folder.standardizedFileURL }?.file
    }

    /// With `file` as `folder`'s Atelier file, as just written. The stamps of that file and its
    /// folder are taken again, so the write doesn't read as a change made outside the app.
    func replacing(_ folder: URL, with file: RegistryFile) -> Inputs {
      var inputs = self
      func same(_ stamp: FileStamp, _ url: URL) -> Bool {
        URL(fileURLWithPath: stamp.path).standardizedFileURL.path == url.standardizedFileURL.path
      }
      let written = ModelRegistry.url(in: folder)
      if let index = inputs.stamps.lists.firstIndex(where: { same($0, written) }) {
        inputs.stamps.lists[index] = FileStamp(URL(fileURLWithPath: inputs.stamps.lists[index].path))
      }
      if let index = inputs.stamps.folders.firstIndex(where: { same($0, folder) }) {
        inputs.stamps.folders[index] = FileStamp(URL(fileURLWithPath: inputs.stamps.folders[index].path))
      }
      inputs.unreadable.removeAll { $0.standardizedFileURL == folder.standardizedFileURL }
      if let index = inputs.atelier.firstIndex(where: { $0.folder.standardizedFileURL == folder.standardizedFileURL }) {
        inputs.atelier[index].file = file
      } else {
        let order = directories.map(\.standardizedFileURL)
        let rank = order.firstIndex(of: folder.standardizedFileURL) ?? order.count
        let index = inputs.atelier.firstIndex { (order.firstIndex(of: $0.folder.standardizedFileURL) ?? order.count) > rank }
        inputs.atelier.insert(AtelierList(folder: folder, file: file), at: index ?? inputs.atelier.count)
      }
      return inputs
    }
  }

  /// The list files whose stamps say whether to read again: each folder's Atelier file and its
  /// Draw Things lists, and the sources' lists. Lists in Draw Things' container are left out: the
  /// 5 s check never looks there (`DrawThingsLists.Store.differs` does, on activation).
  static func listFiles(in directories: [URL], sources: [URL] = []) -> [URL] {
    let own = directories.flatMap { folder in
      [fileName, drawThingsListNames.models, drawThingsListNames.loras].map { folder.appendingPathComponent($0) }
    }
    return unique(own + drawThingsListFiles(in: sources)).filter { !DrawThingsLists.isInContainer($0) }
  }

  /// Every Draw Things list read: the models folders' own, then the sources', each once.
  static func drawThingsListFiles(in folders: [URL]) -> [URL] {
    unique(folders.flatMap { [$0.appendingPathComponent(drawThingsListNames.models), $0.appendingPathComponent(drawThingsListNames.loras)] })
  }

  private static func unique(_ urls: [URL]) -> [URL] {
    var seen = Set<String>()
    return urls.filter { seen.insert($0.standardizedFileURL.path).inserted }
  }

  static func stamps(in directories: [URL], sources: [URL] = []) -> Stamps {
    let own = Set(listFiles(in: directories).map(\.standardizedFileURL.path))
    let lists = listFiles(in: directories, sources: sources).map { url in
      own.contains(url.standardizedFileURL.path) ? FileStamp(url) : FileStamp(scoped: url)
    }
    return Stamps(lists: lists, folders: directories.map { FileStamp($0) })
  }

  /// Reads every models folder's Atelier file, lists the files in each, and takes the Draw Things
  /// lists (the folders' own, then the sources') from `store`, which reads them as `mode` allows
  /// and falls back on their snapshots. Stamps are taken first, so a write during the read shows
  /// as a change.
  /// `configured` is every models folder set, reachable or not; nil counts them all reachable.
  static func read(
    directories: [URL], sources: [URL] = [], mode: DrawThingsLists.Mode = .force, store: DrawThingsLists.Store = DrawThingsLists.shared,
    configured: [URL]? = nil
  ) -> Inputs {
    var inputs = Inputs(directories: directories, stamps: stamps(in: directories, sources: sources), sources: sources)
    var listedEvery = true
    for folder in directories {
      do {
        if let file = try read(folder: folder) { inputs.atelier.append(AtelierList(folder: folder, file: file)) }
      } catch {
        inputs.unreadable.append(folder)
        Log.library.error("\(url(in: folder).path, privacy: .public) couldn't be read; nothing is listed from it")
      }
      if let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) {
        inputs.present.formUnion(names)
      } else {
        listedEvery = false
      }
    }
    // Only a read that saw every models folder knows a file is gone.
    let reachable = Set(directories.map(\.standardizedFileURL.path))
    let knowsAbsence = listedEvery && (configured ?? []).allSatisfy { reachable.contains($0.standardizedFileURL.path) }
    var diff = DrawThingsLists.Diff()
    let lists = drawThingsListFiles(in: directories + sources)
    let present = inputs.present
    for url in lists {
      let loaded = store.load(url, mode: mode, isPresent: present.contains, knowsAbsence: knowsAbsence)
      diff += loaded.diff
      guard let entries = loaded.entries else { continue }
      let list = DrawThingsList(url: url, entries: entries)
      if url.lastPathComponent == drawThingsListNames.models { inputs.drawThingsModels.append(list) } else { inputs.drawThingsLoRAs.append(list) }
    }
    store.finishPass(diff, mode: mode)
    inputs.drawThingsStatus = store.status(for: Set(lists.map(\.standardizedFileURL.path)))
    return inputs
  }

  /// A Draw Things list's entries, nil when it's missing or can't be read or isn't a JSON array.
  static func readDrawThingsList(_ url: URL) -> [JSONValue]? {
    guard let data = try? Data(contentsOf: url) else { return nil }
    return parseDrawThingsList(data)
  }

  static func parseDrawThingsList(_ data: Data) -> [JSONValue]? {
    guard case .array(let entries)? = try? JSONDecoder().decode(JSONValue.self, from: data) else { return nil }
    return entries
  }

  /// Every file `file`'s entries name: each model's own file and the files it needs, and each
  /// LoRA's and VAE's file.
  static func namedFiles(_ file: RegistryFile) -> Set<String> {
    var files = Set(decodeModels(file.models).compactMap(\.self).flatMap(ModelLibrary.files(of:)))
    files.formUnion(file.models.compactMap(\.file))
    files.formUnion(file.loras.compactMap(\.file))
    files.formUnion(file.vaes.compactMap(\.file))
    return files
  }
}
