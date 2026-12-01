import Foundation
import Synchronization

/// Temporary folders, the only places a scripted run (and a unit test, which runs in one) may
/// create, change or delete files of its own choosing: model folders, Add To, layouts, presets.
/// A scripted check that changes files makes its folders here, or refuses folders given on the
/// command line that aren't here (`Automation.requireScratch`); nothing it changes is ever chosen
/// from the saved settings. (2026-12-01: `--model-folders-check` run without folder flags took
/// the person's second models folder as a scratch folder and deleted it.)
nonisolated enum ScratchFolders {
  /// The user's temporary directory as the system defines it (`/var/folders/…/T/`), not
  /// `NSTemporaryDirectory()`, which follows `TMPDIR`: a `TMPDIR` of the home folder would make
  /// every folder in it "temporary".
  static let temporaryDirectory: URL = {
    var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
    let length = confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count)
    guard length > 0, length <= buffer.count else { return URL(fileURLWithPath: "/private/tmp", isDirectory: true) }
    return URL(fileURLWithPath: String(cString: buffer), isDirectory: true)
  }()

  /// The temporary directories, with symlinks resolved and a trailing slash: `temporaryDirectory`
  /// and `/private/tmp/`.
  static let roots: [String] = Array(Set([temporaryDirectory.path, "/private/tmp"].map { resolved($0) + "/" }))

  /// `path` made absolute, with `..` and symlinks resolved, including in the part of it that
  /// doesn't exist yet: the deepest existing folder is resolved and the rest appended.
  /// A link that points nowhere resolves to "", which is in no temporary directory: whatever made
  /// through it would land where it points.
  static func resolved(_ path: String) -> String {
    let fileManager = FileManager.default
    var existing = URL(fileURLWithPath: path).standardizedFileURL
    var rest: [String] = []
    // Without following links, so a dangling one counts as there.
    while (try? fileManager.attributesOfItem(atPath: existing.path)) == nil, existing.pathComponents.count > 1 {
      rest.insert(existing.lastPathComponent, at: 0)
      existing.deleteLastPathComponent()
    }
    if !fileManager.fileExists(atPath: existing.path) { return "" }
    var url = existing.resolvingSymlinksInPath()
    for component in rest { url.appendPathComponent(component) }
    let result = url.standardizedFileURL.path
    return result.count > 1 && result.hasSuffix("/") ? String(result.dropLast()) : result
  }

  /// Whether `path` is inside a temporary directory (not the directory itself).
  static func isTemporary(_ path: String) -> Bool {
    let resolvedPath = resolved(path)
    return roots.contains { root in resolvedPath.hasPrefix(root) && resolvedPath.count > root.count }
  }

  /// A new, empty folder for `name` inside the temporary directory.
  static func make(_ name: String) throws -> URL {
    let folder = temporaryDirectory
      .appendingPathComponent("Atelier scripted \(name) \(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
  }

  /// For a scripted run, a temporary copy of the app's `folder` (presets, layouts) to read from and
  /// write to, so the run sees the person's files but never changes them; made once per name.
  static func copy(of folder: URL, named name: String) -> URL {
    copies.withLock { copies in
      if let copy = copies[name] { return copy }
      let copy = temporaryDirectory
        .appendingPathComponent("Atelier scripted \(name) \(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
      try? FileManager.default.removeItem(at: copy)
      if (try? FileManager.default.copyItem(at: folder, to: copy)) == nil {
        try? FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
      }
      copies[name] = copy
      return copy
    }
  }

  private static let copies = Mutex<[String: URL]>([:])
}

/// Where the app keeps a setting it changes as it's used (the canvas mode, brush sizes, the Add
/// To folder): the saved settings, or for a scripted run the launch arguments' domain, which is
/// read ahead of the saved values and never saved, so a check that changes them leaves the
/// person's settings as they were however it ends, a crash included.
nonisolated enum RunDefaults {
  static func set(_ value: Any?, forKey key: String) {
    let defaults = UserDefaults.standard
    guard Automation.isRequested else {
      defaults.set(value, forKey: key)
      return
    }
    var values = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
    values[key] = value
    defaults.setVolatileDomain(values, forName: UserDefaults.argumentDomain)
  }
}
