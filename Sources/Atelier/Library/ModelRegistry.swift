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

/// One models folder's `atelier-models.json`: Atelier's own list of the models and LoRAs whose
/// files are in that folder. Entries keep exactly the encoding of Draw Things' custom.json and
/// custom_lora.json (the engine's `Specification`s, snake case), so an entry can be copied into
/// either by hand and migration is a raw copy.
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
  /// By list name: "custom.json", "custom_lora.json".
  var migrated: [String: MigrationStamp] = [:]
  /// Top-level keys this version doesn't know, written back as they were.
  var other: [String: JSONValue] = [:]

  func entries(_ kind: ModelRegistry.Kind) -> [JSONValue] {
    kind == .model ? models : loras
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
  /// empty list removes it), and `origin`, when given, sets `ModelRegistry.originKey`.
  mutating func upsert(_ entry: JSONValue, _ kind: ModelRegistry.Kind, alsoVersions: [String]? = nil, origin: String? = nil) {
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
    if kind == .model { models = list } else { loras = list }
  }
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

  enum Kind: Sendable { case model, lora }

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
  }

  static func url(in folder: URL) -> URL {
    folder.appendingPathComponent(fileName)
  }

  // MARK: - The file

  /// Reads a file's contents. Unreadable: not a JSON object, or `models` or `loras` that aren't
  /// arrays, or a `format` that isn't a number. Elements that aren't objects are kept as they are.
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
    for kind in [Kind.model, .lora] {
      switch fields.removeValue(forKey: kind == .model ? "models" : "loras") {
      case nil: break
      case .array(let entries)?: if kind == .model { file.models = entries } else { file.loras = entries }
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
    if !file.migrated.isEmpty {
      fields["migrated"] = try .object(file.migrated.mapValues { try JSONValue.encoding($0) })
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(JSONValue.object(fields))
  }

  /// `folder`'s file, or nil when it has none. Throws `unreadable` for one that can't be read or
  /// parsed; a newer format is returned (read best-effort) for the caller to judge.
  static func read(folder: URL) throws -> RegistryFile? {
    let url = url(in: folder)
    guard FileManager.default.fileExists(atPath: url.path) else { return nil }
    do {
      return try parse(Data(contentsOf: url))
    } catch {
      throw RegistryError.unreadable(url.path)
    }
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
  @discardableResult
  static func moveEntry(file: String, _ kind: Kind, from source: URL, to destination: URL) throws -> Bool {
    guard let read = try read(folder: source) else { return false }
    guard read.format <= RegistryFile.currentFormat else { throw RegistryError.newerFormat(url(in: source).path) }
    guard let entry = read.entry(for: file, kind) else { return false }
    try edit(folder: destination) { $0.upsert(entry, kind) }
    try edit(folder: source) { $0.remove(files: [file], kind) }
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
  /// version, say), in the same order.
  static func decodeModels(_ entries: [JSONValue]) -> [ModelZoo.Specification?] {
    decode(ModelZoo.Specification.self, entries)
  }

  /// Each entry as a LoRA with the other versions it's listed for (`LoRAVersions.key`, checked
  /// against the allowed sets), nil for one the engine can't decode, in the same order.
  static func decodeLoRAs(_ entries: [JSONValue]) -> [LoRAVersions.Entry?] {
    zip(entries, decode(LoRAZoo.Specification.self, entries)).map { raw, specification in
      guard let specification else { return nil }
      let also: [String]? =
        if case .array(let values)? = raw[LoRAVersions.key] {
          values.allSatisfy { $0.string != nil } ? values.compactMap(\.string) : nil
        } else { nil }
      return LoRAVersions.Entry(
        specification: specification, also: LoRAVersions.alsoVersions(primary: specification.version.rawValue, raw: also))
    }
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
    /// Entries this engine can't decode, kept in their files but not listed.
    var undecodable = 0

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
    for (folder, file) in atelier {
      for (raw, specification) in zip(file.models, decodeModels(file.models)) {
        guard let specification else {
          if raw.object != nil { merged.undecodable += 1 }
          continue
        }
        guard seenModels.insert(specification.file).inserted else { continue }
        merged.models.append(Merged.Model(specification: specification, raw: raw, source: .atelier(folder)))
      }
      for (raw, entry) in zip(file.loras, decodeLoRAs(file.loras)) {
        guard let entry else {
          if raw.object != nil { merged.undecodable += 1 }
          continue
        }
        guard seenLoRAs.insert(entry.specification.file).inserted else { continue }
        merged.loras.append(
          Merged.LoRA(entry: entry, raw: raw, source: .atelier(folder), isPresent: isPresent(entry.specification.file)))
      }
    }
    for list in drawThingsModels {
      for (raw, specification) in zip(list.entries, decodeModels(list.entries)) {
        guard let specification else {
          if raw.object != nil { merged.undecodable += 1 }
          continue
        }
        guard isPresent(specification.file), seenModels.insert(specification.file).inserted else { continue }
        merged.models.append(Merged.Model(specification: specification, raw: raw, source: .drawThings(list.url)))
      }
    }
    for list in drawThingsLoRAs {
      for (raw, entry) in zip(list.entries, decodeLoRAs(list.entries)) {
        guard let entry else {
          if raw.object != nil { merged.undecodable += 1 }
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
