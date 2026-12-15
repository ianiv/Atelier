import Foundation
import Synchronization

/// What unfinished writes leave at the top of a models folder: merges (`ModelMerge.partialPath`),
/// 8-bit copies (`MOSSImporter.partialPath`) and the engine's resumable downloads (`.partial` and
/// its `.partial.map`, `SegmentedResumableDownloaderBackend`). Copies and downloads resume from
/// theirs, so those are kept for days; a merge never resumes, so its files go once nothing can
/// still be writing them.
nonisolated enum StalePartials {
  struct Rule: Sendable {
    /// What follows the output's file name.
    let marker: String
    /// The extensions of the outputs it's for (lowercase), so another app's partial files in a
    /// shared folder are left alone.
    let outputExtensions: Set<String>
    /// What may follow `marker`: the file itself and its sidecars.
    let suffixes: Set<String>
    /// Left alone while any file of the group changed more recently than this. A merge is
    /// short, but another copy of the app may be merging into the same folder.
    let minimumAge: TimeInterval
  }

  /// s4nnc's SQLite files and the engine's external tensor data (`TensorData.externalStore`).
  private static let storeSidecars = ["-journal", "-wal", "-shm", "-tensordata"]

  static let merges = Rule(
    marker: ".merging", outputExtensions: ["ckpt"], suffixes: Set([""] + storeSidecars), minimumAge: 600)
  /// The engine downloads `.ckpt` files and its preview decoders' `.zip`; Atelier's own downloads
  /// (`ModelDefaults.downloadSources`) add `.bin`, and imports bring the other checkpoint kinds.
  static let copiesAndDownloads = Rule(
    marker: ".partial", outputExtensions: ["ckpt", "safetensors", "gguf", "bin", "pt", "pth", "zip"],
    suffixes: Set(["", ".map"] + storeSidecars), minimumAge: 3 * 24 * 60 * 60)

  /// Removes the groups of files `rules` match in `folders` (not their subfolders) whose newest
  /// file is at least the rule's `minimumAge` old, except those of an output named in `inUse` or
  /// being written (`beginWriting`). A group (an output's file and its sidecars, or a download and
  /// its map) goes whole or not at all, so a copy or download is never left half there to resume
  /// from. Returns the names removed.
  @discardableResult
  static func remove(in folders: [URL], rules: [Rule], inUse: Set<String> = [], now: Date = Date()) -> [String] {
    let fileManager = FileManager.default
    var removed = [String]()
    for folder in folders {
      let names = (try? fileManager.contentsOfDirectory(atPath: folder.path)) ?? []
      var groups = [String: (rule: Rule, names: [String])]()
      for name in names {
        guard let (rule, output) = match(name, rules: rules), !inUse.contains(output) else { continue }
        groups[output + rule.marker, default: (rule, [])].names.append(name)
      }
      for (rule, members) in groups.values {
        let paths = members.map { folder.appendingPathComponent($0) }
        let values = paths.map { try? $0.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey]) }
        guard values.allSatisfy({ $0?.isRegularFile == true }) else { continue }
        let newest = values.compactMap { $0?.contentModificationDate }.max() ?? .distantPast
        guard now.timeIntervalSince(newest) >= rule.minimumAge else { continue }
        // Under the lock, so a writer starting on this output meanwhile waits for it.
        writing.withLock { writers in
          guard let first = members.first, let (_, output) = match(first, rules: [rule]), writers[output] == nil else { return }
          for (name, path) in zip(members, paths) where (try? fileManager.removeItem(at: path)) != nil {
            removed.append(name)
          }
        }
      }
    }
    return removed
  }

  /// The outputs this app is writing now (8-bit copies, merges, its own downloads), by file name,
  /// with how many writers each has.
  private static let writing = Mutex<[String: Int]>([:])

  static var writingNow: Set<String> {
    writing.withLock { Set($0.keys) }
  }

  /// Marks the file at `path` as being written until a matching `endWriting`.
  static func beginWriting(_ path: String) {
    let name = (path as NSString).lastPathComponent
    writing.withLock { $0[name, default: 0] += 1 }
  }

  static func endWriting(_ path: String) {
    let name = (path as NSString).lastPathComponent
    writing.withLock { writers in
      let count = (writers[name] ?? 1) - 1
      writers[name] = count > 0 ? count : nil
    }
  }

  /// The rule `name` falls under and the output it was being written as.
  static func match(_ name: String, rules: [Rule]) -> (Rule, String)? {
    for rule in rules {
      guard let range = name.range(of: rule.marker, options: .backwards),
            rule.suffixes.contains(String(name[range.upperBound...]))
      else { continue }
      let output = String(name[..<range.lowerBound])
      guard rule.outputExtensions.contains((output as NSString).pathExtension.lowercased()) else { continue }
      return (rule, output)
    }
    return nil
  }
}

extension ModelLibrary {
  /// Removes what `rules` match in the models folders, except the files of anything this app is
  /// writing now. A scripted run sweeps only folders in a temporary directory (`ScratchFolders`),
  /// never the person's own.
  func removeStalePartials(_ rules: [StalePartials.Rule]) async {
    let folders = directories.filter { !Automation.isRequested || ScratchFolders.isTemporary($0.path) }
    guard !folders.isEmpty else { return }
    var inUse = Set(quantizing.keys).union(downloads.keys).union(downloads.values.map(\.file))
    if let merging { inUse.insert(merging.output) }
    let removed = await Task.detached { [inUse] in StalePartials.remove(in: folders, rules: rules, inUse: inUse) }.value
    if !removed.isEmpty { Log.library.info("Removed unfinished files: \(removed.joined(separator: ", "), privacy: .public)") }
  }
}
