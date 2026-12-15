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
/// To folder, everything behind an `@AppStorage`): the saved settings, or for a scripted run the
/// launch arguments' domain, which is read ahead of the saved values and never saved, so a check
/// that changes them leaves the person's settings as they were however it ends, a crash included.
nonisolated enum RunDefaults {
  /// For `@AppStorage(key, store: RunDefaults.store)` and code that reads or writes such a
  /// setting. It reads what `UserDefaults.standard` does, but for a key it removed. (Unchecked:
  /// `UserDefaults` is thread-safe, though not marked `Sendable`.)
  nonisolated(unsafe) static let store: UserDefaults = Automation.isRequested ? ArgumentDomainDefaults.make() : .standard

  static func set(_ value: Any?, forKey key: String) {
    store.set(value, forKey: key)
  }
}

/// The standard settings, with every write going to the launch arguments' domain instead of the
/// saved values (`RunDefaults`). A removed key reads as unset (its registered default, if any)
/// rather than as the saved value under it.
///
/// Each write posts `didChangeNotification`, which is how an `@AppStorage` on it hears of the
/// change: `UserDefaults` itself posts it only for changes the preferences system sees, and a
/// change to the arguments' domain isn't one.
private final nonisolated class ArgumentDomainDefaults: UserDefaults, @unchecked Sendable {
  private struct State {
    /// The arguments' domain as the app was launched with it.
    let launch: [String: Any]
    var written: [String: Any] = [:]
    var removed = Set<String>()
    /// Counts writes, so a domain set after a newer one is set again.
    var version = 0

    var domain: [String: Any] {
      launch.filter { !removed.contains($0.key) }.merging(written) { $1 }
    }
  }

  private let lock = NSLock()
  private nonisolated(unsafe) var state = State(launch: UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain))

  // Every read and write below goes to `UserDefaults.standard`; nothing reaches the suite this is
  // made with.
  override init?(suiteName suitename: String?) {
    super.init(suiteName: suitename)
  }

  static func make() -> ArgumentDomainDefaults {
    guard let defaults = ArgumentDomainDefaults(suiteName: nil) else { preconditionFailure("UserDefaults(suiteName: nil) failed") }
    return defaults
  }

  override func object(forKey key: String) -> Any? {
    let (known, value) = lock.withLock { () -> (Bool, Any?) in
      if state.removed.contains(key) { return (true, nil) }
      return state.written[key].map { (true, $0) } ?? (false, nil)
    }
    guard known else { return UserDefaults.standard.object(forKey: key) }
    return value ?? UserDefaults.standard.volatileDomain(forName: UserDefaults.registrationDomain)[key]
  }

  override func set(_ value: Any?, forKey key: String) {
    var (domain, version) = lock.withLock { () -> ([String: Any], Int) in
      state.written[key] = value
      if value == nil { state.removed.insert(key) } else { state.removed.remove(key) }
      state.version += 1
      return (state.domain, state.version)
    }
    // Set outside the lock: setting the domain posts the standard settings' change notice
    // synchronously, to observers that may wait for the main thread, which may be reading or
    // writing here. A writer that set an older domain after a newer one sets the newest again.
    while true {
      UserDefaults.standard.setVolatileDomain(domain, forName: UserDefaults.argumentDomain)
      let newer = lock.withLock { state.version == version ? nil : (state.domain, state.version) }
      guard let newer else { break }
      (domain, version) = newer
    }
    NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: self)
  }

  override func removeObject(forKey key: String) { set(nil, forKey: key) }
  override func set(_ value: Bool, forKey key: String) { set(value as Any?, forKey: key) }
  override func set(_ value: Int, forKey key: String) { set(value as Any?, forKey: key) }
  override func set(_ value: Float, forKey key: String) { set(value as Any?, forKey: key) }
  override func set(_ value: Double, forKey key: String) { set(value as Any?, forKey: key) }
  override func set(_ url: URL?, forKey key: String) { set(url?.absoluteString as Any?, forKey: key) }

  /// A number as `UserDefaults` reads one: launch arguments arrive as strings ("12", "YES").
  private func number(forKey key: String) -> NSNumber? {
    switch object(forKey: key) {
    case let number as NSNumber: number
    case let string as String:
      switch string.lowercased() {
      case "yes", "true": NSNumber(value: true)
      case "no", "false": NSNumber(value: false)
      default: Double(string).map { NSNumber(value: $0) }
      }
    default: nil
    }
  }

  override func bool(forKey key: String) -> Bool { number(forKey: key)?.boolValue ?? false }
  override func integer(forKey key: String) -> Int { number(forKey: key)?.intValue ?? 0 }
  override func float(forKey key: String) -> Float { number(forKey: key)?.floatValue ?? 0 }
  override func double(forKey key: String) -> Double { number(forKey: key)?.doubleValue ?? 0 }
  override func array(forKey key: String) -> [Any]? { object(forKey: key) as? [Any] }
  override func dictionary(forKey key: String) -> [String: Any]? { object(forKey: key) as? [String: Any] }
  override func data(forKey key: String) -> Data? { object(forKey: key) as? Data }
  override func stringArray(forKey key: String) -> [String]? { object(forKey: key) as? [String] }

  override func string(forKey key: String) -> String? {
    switch object(forKey: key) {
    case let string as String: string
    case let number as NSNumber: number.stringValue
    default: nil
    }
  }

  override func url(forKey key: String) -> URL? {
    switch object(forKey: key) {
    case let url as URL: url
    case let string as String: string.contains("://") ? URL(string: string) : URL(fileURLWithPath: (string as NSString).expandingTildeInPath)
    case let data as Data: try? NSKeyedUnarchiver.unarchivedObject(ofClass: NSURL.self, from: data) as URL?
    default: nil
    }
  }
}
