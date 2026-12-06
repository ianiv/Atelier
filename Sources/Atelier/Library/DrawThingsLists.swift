import CryptoKit
import Foundation
import Observation
import Synchronization

/// Draw Things' model lists (custom.json, custom_lora.json), read only, one way: every models
/// folder's own and those in the folders registered as Draw Things sources (`sources`, set by
/// Import from Draw Things). Each list read is kept as a snapshot in Application Support, so a
/// list that can't be read now (macOS guarding Draw Things' container, a write half done) still
/// lists what it last did, and a rename comes over only after a good read. An entry Draw Things
/// removes stays, as last read, while its file is in a models folder (`Store.load`).
///
/// Reads happen off the main actor. A list is read again only when its size or date changed since
/// the snapshot, or when asked to (`Mode.force`); one that failed isn't read again by the 5 s check
/// until it changes, so a guarded folder doesn't prompt over and over. Lists in Draw Things'
/// container aren't even looked at by that check, only at launch, on activation and by the button.
nonisolated enum DrawThingsLists {
  /// How hard a read tries.
  enum Mode: Sendable {
    /// The 5 s check: lists whose stamp changed, never Draw Things' container, never a list that
    /// failed at the same stamp.
    case poll
    /// Launch and activation: also the container's lists, and failed lists again.
    case activation
    /// The Sync from Draw Things button and Refresh: every list read in full.
    case force
  }

  /// The registered sources' folder paths, in the order they were added.
  static let sourcesKey = "drawThingsSources"

  static var sources: [URL] {
    storedSources.map { URL(fileURLWithPath: $0, isDirectory: true) }
  }

  /// The saved paths, or in a scripted run only those the run set (`RunDefaults`): it starts with
  /// none, so it never reads the person's Draw Things folders.
  private static var storedSources: [String] {
    guard Automation.isRequested else { return (UserDefaults.standard.object(forKey: sourcesKey) as? [String]) ?? [] }
    return (UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)[sourcesKey] as? [String]) ?? []
  }

  /// Adds `folders` to the sources, each once, after those already there. Returns whether any was new.
  @discardableResult
  static func addSources(_ folders: [URL]) -> Bool {
    let current = storedSources
    var paths = current
    for folder in folders {
      let path = folder.standardizedFileURL.path
      if !paths.contains(where: { URL(fileURLWithPath: $0).standardizedFileURL.path == path }) { paths.append(path) }
    }
    guard paths != current else { return false }
    RunDefaults.set(paths, forKey: sourcesKey)
    return true
  }

  /// Whether `url` is in Draw Things' container, which macOS guards.
  static func isInContainer(_ url: URL) -> Bool {
    guard let documents = DrawThingsApp.documents else { return false }
    let container = documents.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL.path + "/"
    return url.standardizedFileURL.path.hasPrefix(container)
  }

  /// Whether macOS refuses Atelier access to Draw Things' container. It allows it once the person has
  /// chosen a folder there in an open panel; until then reading anything in it fails.
  static var isContainerBlocked: Bool {
    guard let documents = DrawThingsApp.documents else { return false }
    do {
      _ = try FileManager.default.contentsOfDirectory(atPath: documents.path)
      return false
    } catch {
      return !ModelRegistry.isNoSuchFile(error)
    }
  }

  /// Whether a source is in Draw Things' container and macOS doesn't let Atelier read it yet, so
  /// syncing needs the open panel first.
  static var needsContainerAccess: Bool {
    sources.contains(where: isInContainer) && isContainerBlocked
  }

  /// What a pass over the lists found changed, by entry file: new, different, gone.
  struct Diff: Equatable, Sendable {
    var added = 0
    var changed = 0
    var removed = 0

    var isEmpty: Bool { added == 0 && changed == 0 && removed == 0 }

    static func += (lhs: inout Diff, rhs: Diff) {
      lhs.added += rhs.added
      lhs.changed += rhs.changed
      lhs.removed += rhs.removed
    }

    /// The entries of `new` by file compared with those of `old`, the first per file counting.
    init(from old: [JSONValue], to new: [JSONValue]) {
      func byFile(_ entries: [JSONValue]) -> [String: JSONValue] {
        var result: [String: JSONValue] = [:]
        for entry in entries {
          if let file = entry.file, result[file] == nil { result[file] = entry }
        }
        return result
      }
      let before = byFile(old), after = byFile(new)
      added = after.keys.count { before[$0] == nil }
      removed = before.keys.count { after[$0] == nil }
      changed = after.count { file, entry in before[file].map { $0 != entry } ?? false }
    }

    init(added: Int = 0, changed: Int = 0, removed: Int = 0) {
      self.added = added
      self.changed = changed
      self.removed = removed
    }
  }

  /// A list that couldn't be read, and the copy shown meanwhile.
  struct Failure: Equatable, Sendable {
    var path: String
    var since: Date
    /// When the snapshot shown instead was read; nil when there's none.
    var copyRead: Date?
    /// The list is in Draw Things' container and macOS refused it (`isContainerBlocked`).
    var blocked = false
  }

  /// What the Settings line says: the last pass that found changes or was asked for, and the
  /// lists that can't be read.
  struct Status: Equatable, Sendable {
    var synced: Date?
    var diff = Diff()
    var failures: [Failure] = []

    var text: String? {
      if let failure = failures.first(where: \.blocked) {
        let copy = failure.copyRead.map { "it shows the copy of Draw Things' list from \($0.formatted(date: .abbreviated, time: .shortened))" } ?? "it can't show Draw Things' list yet"
        return "macOS hasn't allowed Atelier to read Draw Things' folder, so \(copy). Press Sync from Draw Things and choose Draw Things' Documents folder to allow it."
      }
      if let failure = failures.first {
        let since = failure.since.formatted(date: .abbreviated, time: .shortened)
        let copy = failure.copyRead.map { "showing the copy from \($0.formatted(date: .abbreviated, time: .shortened))" } ?? "it has no copy yet"
        let others = failures.count > 1 ? " (and \(failures.count - 1) more)" : ""
        return "Couldn't read \(failure.path) since \(since); \(copy)\(others)."
      }
      guard let synced else { return nil }
      let when = synced.formatted(date: .abbreviated, time: .shortened)
      if diff.isEmpty { return "Up to date, checked \(when)." }
      let parts = [(diff.added, "added"), (diff.changed, "changed"), (diff.removed, "removed")].filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }
      return "Synced \(when): \(parts.joined(separator: ", "))."
    }
  }

  /// One list as last read well.
  struct Snapshot: Codable, Equatable, Sendable {
    var path: String
    var read: Date
    var size: Int64
    var modified: Double
    var sha256: String
    var entries: [JSONValue]
    /// Entries Draw Things removed whose file is still in a models folder, as last read.
    var kept: [JSONValue]?

    /// The `size` of a snapshot whose list is gone, kept for its `kept` entries.
    static let noList: Int64 = -1

    var listed: [JSONValue] { entries + (kept ?? []) }
    var isEmpty: Bool { size == Self.noList && (kept ?? []).isEmpty }
  }

  static let shared = Store(folder: defaultFolder)

  /// Application Support/Atelier/Draw Things Lists, or a temporary folder in a scripted run.
  static var defaultFolder: URL {
    if Automation.isRequested {
      return ScratchFolders.temporaryDirectory
        .appendingPathComponent("Atelier scripted Draw Things Lists \(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
    }
    return URL.applicationSupportDirectory.appendingPathComponent("Atelier/Draw Things Lists", isDirectory: true)
  }

  /// The snapshots, the failed reads and the last status, kept in memory and in `folder`.
  final class Store: Sendable {
    let folder: URL

    private struct Failed {
      var stamp: ModelRegistry.FileStamp
      var since: Date
      var blocked: Bool
    }

    private struct State {
      var snapshots: [String: Snapshot] = [:]
      var loaded: Set<String> = []
      var failed: [String: Failed] = [:]
      var synced: Date?
      var diff = Diff()
    }

    private let state = Mutex(State())

    init(folder: URL) {
      self.folder = folder
    }

    var hasFailures: Bool { state.withLock { !$0.failed.isEmpty } }

    /// The current status, with `failed` limited to the lists in `paths`.
    func status(for paths: Set<String>) -> Status {
      state.withLock { state in
        let failures = state.failed.filter { paths.contains($0.key) }
          .map { Failure(path: $0.key, since: $0.value.since, copyRead: state.snapshots[$0.key]?.read, blocked: $0.value.blocked) }
          .sorted { $0.path < $1.path }
        return Status(synced: state.synced, diff: state.diff, failures: failures)
      }
    }

    /// Records a pass: one that found changes, or was asked for, becomes the last sync.
    func finishPass(_ diff: Diff, mode: Mode) {
      guard !diff.isEmpty || mode == .force else { return }
      state.withLock {
        $0.synced = Date()
        $0.diff = diff
      }
    }

    /// The entries of the list at `url`, read as `mode` allows, and what changed since its
    /// snapshot. Nil entries: no list there (or never read well). An entry Draw Things removed
    /// stays, as last read, while `isPresent` says its file is in a models folder, and goes for
    /// good once it isn't, but only when `knowsAbsence`: with a models folder unplugged or
    /// unlistable, a file not seen may still be there. A rename of the same file comes over.
    func load(
      _ url: URL, mode: Mode, isPresent: (String) -> Bool = { _ in true }, knowsAbsence: Bool = true
    ) -> (entries: [JSONValue]?, diff: Diff) {
      func seen(_ file: String) -> Bool { !knowsAbsence || isPresent(file) }
      let path = url.standardizedFileURL.path
      let snapshot = snapshot(for: path)
      if mode == .poll, DrawThingsLists.isInContainer(url) { return keeping(snapshot, isPresent: seen) }
      let access = FolderBookmarks.open(url.deletingLastPathComponent().path)
      defer { withExtendedLifetime(access) {} }
      let list = access.url.appendingPathComponent(url.lastPathComponent)
      let stamp = ModelRegistry.FileStamp(list)
      guard stamp.modified != nil else {
        // No list: a folder that lists fine without it has none, as if it were empty. One that
        // can't be listed can't tell, so the snapshot stays; a folder that's gone (a drive
        // unplugged) isn't a failure.
        do {
          let names = try FileManager.default.contentsOfDirectory(atPath: access.url.path)
          if names.contains(url.lastPathComponent) {
            fail(path, stamp: stamp)
            return keeping(snapshot, isPresent: seen)
          }
        } catch {
          if !ModelRegistry.isNoSuchFile(error) { fail(path, stamp: stamp) }
          return keeping(snapshot, isPresent: seen)
        }
        clearFailure(path)
        guard snapshot != nil else { return (nil, Diff()) }
        return replace(snapshot, path: path, read: nil, isPresent: seen)
      }
      if mode != .force, let snapshot, snapshot.size == Int64(stamp.size ?? -1), snapshot.modified == stamp.modified?.timeIntervalSince1970 {
        clearFailure(path)
        return keeping(snapshot, isPresent: seen)
      }
      if mode == .poll, state.withLock({ $0.failed[path]?.stamp == stamp }) { return keeping(snapshot, isPresent: seen) }
      guard let data = try? Data(contentsOf: list), let entries = ModelRegistry.parseDrawThingsList(data) else {
        fail(path, stamp: stamp)
        return keeping(snapshot, isPresent: seen)
      }
      clearFailure(path)
      return replace(snapshot, path: path, read: (data, entries, stamp), isPresent: seen)
    }

    /// The snapshot's entries without the kept ones whose file has gone, which are dropped from
    /// it for good.
    private func keeping(_ snapshot: Snapshot?, isPresent: (String) -> Bool) -> (entries: [JSONValue]?, diff: Diff) {
      guard var snapshot else { return (nil, Diff()) }
      let kept = snapshot.kept ?? []
      let still = kept.filter { $0.file.map(isPresent) ?? false }
      guard still.count != kept.count else { return (snapshot.listed, Diff()) }
      snapshot.kept = still
      keep(snapshot)
      return (snapshot.isEmpty ? nil : snapshot.listed, Diff(from: kept, to: still))
    }

    /// A good read (nil: the list is gone) in place of `old`, keeping the entries it no longer has
    /// whose file is present.
    private func replace(
      _ old: Snapshot?, path: String, read: (data: Data, entries: [JSONValue], stamp: ModelRegistry.FileStamp)?, isPresent: (String) -> Bool
    ) -> (entries: [JSONValue]?, diff: Diff) {
      let entries = read?.entries ?? []
      var seen = Set(entries.compactMap(\.file))
      let kept = (old?.listed ?? []).filter { entry in
        guard let file = entry.file, isPresent(file) else { return false }
        return seen.insert(file).inserted
      }
      let digest = read.map { SHA256.hash(data: $0.data).map { String(format: "%02x", $0) }.joined() } ?? ""
      let snapshot = Snapshot(
        path: path, read: Date(), size: read.map { Int64($0.data.count) } ?? Snapshot.noList,
        modified: read?.stamp.modified?.timeIntervalSince1970 ?? 0, sha256: digest, entries: entries, kept: kept)
      keep(snapshot)
      return (snapshot.isEmpty ? nil : snapshot.listed, Diff(from: old?.listed ?? [], to: snapshot.listed))
    }

    /// Whether the list at `url` looks different from its snapshot, by its stamp alone: there,
    /// changed or gone. One that has neither list nor snapshot hasn't changed.
    func differs(_ url: URL) -> Bool {
      let stamp = ModelRegistry.FileStamp(scoped: url)
      let snapshot = snapshot(for: url.standardizedFileURL.path)
      guard let modified = stamp.modified else { return snapshot.map { $0.size != Snapshot.noList } ?? false }
      guard let snapshot else { return true }
      return snapshot.size != Int64(stamp.size ?? -1) || snapshot.modified != modified.timeIntervalSince1970
    }

    /// Deletes the snapshots of lists no longer in `paths`.
    func prune(keeping paths: Set<String>) {
      guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return }
      let kept = Set(paths.map(Self.fileName))
      for name in names where name.hasSuffix(".json") && !kept.contains(name) {
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
      }
      state.withLock { state in
        state.snapshots = state.snapshots.filter { paths.contains($0.key) }
        state.failed = state.failed.filter { paths.contains($0.key) }
      }
    }

    static func fileName(_ path: String) -> String {
      SHA256.hash(data: Data(path.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined() + ".json"
    }

    func snapshot(for path: String) -> Snapshot? {
      if let snapshot = state.withLock({ $0.loaded.contains(path) ? $0.snapshots[path] : nil }) { return snapshot }
      if state.withLock({ $0.loaded.contains(path) }) { return nil }
      let url = folder.appendingPathComponent(Self.fileName(path))
      let snapshot = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(Snapshot.self, from: $0) }
      let valid = snapshot?.path == path ? snapshot : nil
      state.withLock { state in
        state.loaded.insert(path)
        if state.snapshots[path] == nil { state.snapshots[path] = valid }
      }
      return state.withLock { $0.snapshots[path] }
    }

    private func keep(_ snapshot: Snapshot) {
      if snapshot.isEmpty { remove(snapshot.path) } else { save(snapshot) }
    }

    private func save(_ snapshot: Snapshot) {
      state.withLock {
        $0.snapshots[snapshot.path] = snapshot
        $0.loaded.insert(snapshot.path)
      }
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys]
      guard let data = try? encoder.encode(snapshot) else { return }
      try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      try? data.write(to: folder.appendingPathComponent(Self.fileName(snapshot.path)), options: .atomic)
    }

    private func remove(_ path: String) {
      state.withLock {
        $0.snapshots[path] = nil
        $0.loaded.insert(path)
      }
      try? FileManager.default.removeItem(at: folder.appendingPathComponent(Self.fileName(path)))
    }

    private func fail(_ path: String, stamp: ModelRegistry.FileStamp) {
      let blocked = DrawThingsLists.isInContainer(URL(fileURLWithPath: path)) && DrawThingsLists.isContainerBlocked
      state.withLock { state in
        let since = state.failed[path]?.since ?? Date()
        state.failed[path] = Failed(stamp: stamp, since: since, blocked: blocked)
      }
      Log.library.error("Couldn't read \(path, privacy: .public); its last copy is used")
    }

    private func clearFailure(_ path: String) {
      state.withLock { _ = $0.failed.removeValue(forKey: path) }
    }
  }
}

/// What Settings shows about Draw Things' lists: the sources registered at the last read, and its
/// status, set each time the lists are applied (`ModelLibrary.applyRegistries`).
@MainActor
@Observable
final class DrawThingsSync {
  static let shared = DrawThingsSync()

  private(set) var sources: [URL] = []
  private(set) var status = DrawThingsLists.Status()
  var isSyncing = false

  func update(_ inputs: ModelRegistry.Inputs) {
    if sources != inputs.sources { sources = inputs.sources }
    if status != inputs.drawThingsStatus { status = inputs.drawThingsStatus }
  }
}
