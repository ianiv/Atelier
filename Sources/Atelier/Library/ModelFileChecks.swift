import Foundation
import Synchronization

/// What `EightBitSHRepair` found in each model file, kept across launches so a file is read once:
/// the scan when the models folders load (at launch, after a folder is added, after an import)
/// reads only files it has no result for at their present size and date, and a generation only
/// checks a file the scan hasn't reached yet.
///
/// Results are keyed by path and stamped with the file's (and its `-tensordata`'s) size and
/// modification date and with `EightBitSHRepair.rulesVersion`, so a file that changes, or a
/// change to what the repair looks for, is read again. Kept: sound files (clean, mended, not a
/// tensor store) and damage the repair recognizes and can't mend, which a generation then reports
/// without reading the file again. Not kept: files that couldn't be opened or read, were held by
/// another app, or need write access the app doesn't have, so they're tried again.
final nonisolated class ModelFileChecks: Sendable {
  struct Stamp: Codable, Equatable {
    var size: Int64
    var modified: Double
    var externalSize: Int64?
    var externalModified: Double?
  }

  struct Entry: Codable, Equatable {
    var stamp: Stamp
    var rulesVersion: Int
    /// Why the file can't be mended; nil when it's sound.
    var damage: String?
  }

  /// What's known about a file now.
  enum Known: Equatable {
    case sound
    case damaged(String)
  }

  /// Where the results are saved; nil keeps them in memory (tests, scripted runs).
  let file: URL?
  let rulesVersion: Int
  private let entries: Mutex<[String: Entry]>

  /// Application Support/Atelier/Model File Checks.json, beside the presets.
  static var defaultFile: URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("Atelier/Model File Checks.json")
  }

  init(file: URL?, rulesVersion: Int = EightBitSHRepair.rulesVersion) {
    self.file = file
    self.rulesVersion = rulesVersion
    let saved = file.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) }
    entries = Mutex(saved ?? [:])
  }

  /// The size and date of `path` and its `-tensordata`; nil when `path` isn't there.
  static func stamp(_ path: String) -> Stamp? {
    let fileManager = FileManager.default
    guard let attributes = try? fileManager.attributesOfItem(atPath: path),
          let size = attributes[.size] as? Int64, let modified = attributes[.modificationDate] as? Date
    else { return nil }
    let external = try? fileManager.attributesOfItem(atPath: path + "-tensordata")
    return Stamp(
      size: size, modified: modified.timeIntervalSinceReferenceDate, externalSize: external?[.size] as? Int64,
      externalModified: (external?[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate)
  }

  /// The result for `path` as it is now, nil when it has none (never read, changed since, read by
  /// older rules, or gone).
  func known(_ path: String) -> Known? {
    guard let stamp = Self.stamp(path) else { return nil }
    return entries.withLock { entries in
      guard let entry = entries[path], entry.stamp == stamp, entry.rulesVersion == rulesVersion else { return nil }
      return entry.damage.map(Known.damaged) ?? .sound
    }
  }

  /// Of `paths`, the files there that have no result as they are now.
  func unchecked(_ paths: [String]) -> [String] {
    paths.filter { FileManager.default.fileExists(atPath: $0) && known($0) == nil }
  }

  /// Keeps `outcome` for `path` at its stamp now (after any repair), if it's one worth keeping.
  /// Returns whether it was kept.
  @discardableResult
  func record(_ outcome: EightBitSHRepair.Outcome, for path: String) -> Bool {
    let damage: String?
    switch outcome {
    case .clean, .repaired, .notApplicable: damage = nil
    case .unrepairable(let reason): damage = reason
    // Only what the file's shape says is kept: a read that failed (I/O, a write part way through)
    // says nothing about it.
    case .unavailable, .busy, .readOnly, .needsRepair, .failed: return false
    }
    guard let stamp = Self.stamp(path) else { return false }
    entries.withLock { $0[path] = Entry(stamp: stamp, rulesVersion: rulesVersion, damage: damage) }
    return true
  }

  /// Writes the results to `file`, dropping files that are gone.
  func save() {
    guard let file else { return }
    let snapshot = entries.withLock { entries in
      entries = entries.filter { FileManager.default.fileExists(atPath: $0.key) }
      return entries
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    guard let data = try? encoder.encode(snapshot) else { return }
    do {
      try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try data.write(to: file, options: .atomic)
    } catch {
      Log.library.error("Couldn't save model file checks: \(error.localizedDescription, privacy: .public)")
    }
  }

  /// The model files in `directories` the engine may load: s4nnc stores (`.ckpt`), not their
  /// `-tensordata` or unfinished `.partial` files, in the folders themselves (models, LoRAs,
  /// encoders and VAEs all live there).
  static func modelFiles(in directories: [String]) -> [String] {
    var seen = Set<String>()
    return directories.flatMap { directory in
      ((try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []).sorted()
        .filter { $0.hasSuffix(".ckpt") && !$0.hasPrefix(".") }
        .map { (directory as NSString).appendingPathComponent($0) }
    }.filter { seen.insert($0).inserted }
  }
}
