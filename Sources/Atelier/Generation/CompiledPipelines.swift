import CryptoKit
import Foundation
import Metal
@preconcurrency import NNC
import Synchronization

/// Metal pipelines the engine compiled in earlier runs, kept on disk so a run at a size made
/// before starts without compiling them again. ccv compiles its matrix multiplications for the
/// exact shapes they run at, which for MiniMax H3 with HyperFlow's many layer shapes is about a
/// minute for each new video size, and macOS's own cache lets go of them within minutes of other
/// work.
///
/// The files are archives ccv reads pipelines from and writes new ones to
/// (`DynamicGraph.binaryArtifacts`), looked after by `PipelineArchiveFolder`. They only ever save
/// time: with none, or none that fits, the engine compiles as it would anyway.
final nonisolated class CompiledPipelines: Sendable {
  static let shared = CompiledPipelines(folder: launchFolder)

  /// Fewer new pipelines than this aren't worth a file of their own; they wait in memory for the
  /// next run's.
  static let minimumToSave = 16

  /// What ccv does with the archives, apart so tests can do without a GPU.
  struct Archiver: Sendable {
    /// Reads from these archives from now on, and collects what's compiled for `write` to save at
    /// the last path.
    var use: @Sendable (_ archives: [URL], _ part: URL) -> Void
    var counts: @Sendable () -> (read: Int, compiled: Int)
    /// How many pipelines were saved, or nil if they couldn't be: ccv then still has them.
    var write: @Sendable () -> Int?

    static let ccv = Archiver(
      use: { DynamicGraph.binaryArtifacts = .init(pathsToRead: $0.map(\.path), pathToWrite: $1.path) },
      counts: { DynamicGraph.binaryArtifactsCounts },
      write: { DynamicGraph.writeBinaryArtifacts() })
  }

  private let folder: PipelineArchiveFolder?
  private let archiver: Archiver
  /// Everything below runs here: `DynamicGraph.binaryArtifacts` isn't safe to set from two threads.
  private let queue: DispatchQueue
  private struct State {
    /// Where ccv writes next, named by `PipelineArchiveFolder.newPart`; nil until `open`.
    var part: URL?
    /// `Archiver.counts().compiled` as of the last save.
    var saved = 0
    /// The same as of the last save that failed.
    var failed: Int?
    var hasLoggedFailure = false
  }

  private let state = Mutex(State())

  init(
    folder: PipelineArchiveFolder?, archiver: Archiver = .ccv,
    queue: DispatchQueue = DispatchQueue(label: "Atelier.pipelines", qos: .utility)
  ) {
    self.folder = folder
    self.archiver = archiver
    self.queue = queue
  }

  /// Has the engine read the kept pipelines, and collect the ones it compiles. Call it before the
  /// engine's first run; later calls do nothing.
  func open() async {
    guard let folder, state.withLock({ $0.part }) == nil else { return }
    await withCheckedContinuation { continuation in
      queue.async {
        if self.state.withLock({ $0.part }) == nil {
          let start = Date()
          folder.removeOutdated()
          let archives = folder.archives()
          self.use(archives, in: folder)
          Self.log("opened \(archives.count) files, \(Self.megabytes(archives)), in \(Self.milliseconds(since: start))")
        }
        continuation.resume()
      }
    }
  }

  /// Saves what was compiled since the last save, if it's worth a file, without holding up the
  /// caller or the engine. Call it when a run ends and, on iPad, on going to the background: iPadOS
  /// suspends the app there and may end it without notice. It takes about a second and no GPU work.
  func saveNew() {
    guard folder != nil else { return }
    #if os(iOS)
      // Asks not to be suspended halfway. With no time left the pipelines wait for the next save.
      ProcessInfo.processInfo.performExpiringActivity(withReason: "Saving compiled pipelines") { isExpired in
        guard !isExpired else { return }
        self.queue.sync { self.save(isQuitting: false) }
      }
    #else
      queue.async { self.save(isQuitting: false) }
    #endif
  }

  /// Finishes a save under way before the app quits, and saves what was compiled since. A scripted
  /// run's own temporary folder goes instead.
  func saveBeforeQuitting() {
    guard let folder else { return }
    queue.sync {
      if folder.isDiscardedAtQuit {
        try? FileManager.default.removeItem(at: folder.root)
      } else {
        save(isQuitting: true)
      }
      guard state.withLock({ $0.part }) != nil else { return }
      let counts = archiver.counts()
      Self.log("\(counts.read) from the cache, \(counts.compiled) compiled since launch")
    }
  }

  private func save(isQuitting: Bool) {
    let (part, saved, failed) = state.withLock { ($0.part, $0.saved, $0.failed) }
    guard let folder, let part else { return }
    let compiled = archiver.counts().compiled
    guard compiled - saved >= Self.minimumToSave else { return }
    // On a full disk every attempt writes the whole archive for nothing, so runs that compile
    // nothing don't try again.
    guard isQuitting || compiled != failed else { return }
    let start = Date()
    guard folder.makeWritable(), let written = archiver.write() else {
      // Not counted as saved: ccv still has them, and a later save takes them along.
      state.withLock { $0.failed = compiled }
      try? FileManager.default.removeItem(at: part)
      logFailure(in: folder)
      return
    }
    state.withLock { $0.saved = compiled }
    guard written > 0 else { return }
    guard let archive = folder.commit(part) else {
      // ccv has let go of these, so they're lost, and compiled again in a later launch.
      try? FileManager.default.removeItem(at: part)
      logFailure(in: folder)
      return
    }
    folder.prune()
    use(folder.archives(verified: false), in: folder)
    Self.log("saved \(written) in \(Self.megabytes([archive])), in \(Self.milliseconds(since: start))")
  }

  private func use(_ archives: [URL], in folder: PipelineArchiveFolder) {
    let part = folder.newPart()
    state.withLock { $0.part = part }
    archiver.use(archives, part)
  }

  /// Once per launch: a folder that can't be written fails again after each run that compiles more.
  private func logFailure(in folder: PipelineArchiveFolder) {
    let isFirst = state.withLock { state in
      defer { state.hasLoggedFailure = true }
      return !state.hasLoggedFailure
    }
    guard isFirst else { return }
    Log.engine.error("Compiled pipelines: couldn't save in \(folder.folder.path, privacy: .public)")
    #if os(macOS)
      if Automation.hasScriptedRunFlag { print("pipelines: couldn't save in \(folder.folder.path)") }
    #endif
  }

  /// In the app's Caches folder, which iPadOS empties when it needs the room. A scripted run's is
  /// `scriptedFolder`.
  private static var launchFolder: PipelineArchiveFolder? {
    guard let gpu = MTLCreateSystemDefaultDevice()?.architecture.name else { return nil }
    let key = PipelineArchiveFolder.key(system: systemBuild, gpu: gpu)
    guard Automation.isRequested else {
      return PipelineArchiveFolder(root: URL.cachesDirectory.appending(path: "Atelier/Pipelines", directoryHint: .isDirectory), key: key)
    }
    return scriptedFolder(FolderArgument(CommandLine.arguments), key: key)
  }

  /// `--pipeline-cache`'s value.
  enum FolderArgument: Equatable {
    case absent, off, missingValue
    case folder(String)

    init(_ arguments: [String]) {
      guard let index = arguments.firstIndex(of: "--pipeline-cache") else {
        self = .absent
        return
      }
      let value = arguments.dropFirst(index + 1).first
      switch value {
      case nil: self = .missingValue
      case "off": self = .off
      case let value?: self = value.isEmpty || value.hasPrefix("-") ? .missingValue : .folder(value)
      }
    }
  }

  /// A temporary folder of the run's own, or the one named: it has to be temporary too, because
  /// files in it can be deleted (`prune`). `Automation.runIfRequested` refuses any other.
  static func scriptedFolder(_ argument: FolderArgument, key: String) -> PipelineArchiveFolder? {
    switch argument {
    case .absent:
      (try? ScratchFolders.make("pipelines")).map { PipelineArchiveFolder(root: $0, key: key, isDiscardedAtQuit: true) }
    case .folder(let path) where ScratchFolders.isTemporary(path):
      PipelineArchiveFolder(root: URL(fileURLWithPath: path, isDirectory: true), key: key)
    case .off, .missingValue, .folder:
      nil
    }
  }

  /// The system's build, e.g. "26C62": an update can bring another shader compiler.
  private static var systemBuild: String {
    var size = 0
    sysctlbyname("kern.osversion", nil, &size, nil, 0)
    var buffer = [UInt8](repeating: 0, count: size)
    sysctlbyname("kern.osversion", &buffer, &size, nil, 0)
    return String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
  }

  private static func log(_ message: String) {
    Log.engine.info("Compiled pipelines: \(message, privacy: .public)")
    #if os(macOS)
      if Automation.hasScriptedRunFlag { print("pipelines: \(message)") }
    #endif
  }

  private static func megabytes(_ files: [URL]) -> String {
    let bytes = files.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) }
    return String(format: "%.1f MB", Double(bytes) / 1_000_000)
  }

  private static func milliseconds(since start: Date) -> String {
    String(format: "%.0f ms", Date().timeIntervalSince(start) * 1000)
  }
}

/// The files `CompiledPipelines` keeps: each is one archive, named by the SHA-256 of its content,
/// in a folder named for what makes archives useless when it changes.
///
/// Several copies of the app can share the folder. A file appears whole, by a rename, and never
/// changes afterwards, so none can see another's half-written; one deleted while another copy has
/// it open stays readable there.
nonisolated struct PipelineArchiveFolder: Sendable {
  /// Counts up when archives from before must go though Metal could still read them. Changed kernel
  /// source needs no new version: Metal finds a pipeline by its compiled function.
  static let version = 1
  static let fileExtension = "pipelines"

  let root: URL
  let key: String
  /// The oldest files go once all of them are larger than this.
  var byteLimit = 256_000_000
  /// Whether `root` was made for this run only.
  var isDiscardedAtQuit = false
  /// How long another copy of the app may take to write a file before what it left is swept.
  static let partLifetime: TimeInterval = 60 * 60

  var folder: URL { root.appending(path: key, directoryHint: .isDirectory) }

  static func key(system: String, gpu: String, version: Int = version) -> String {
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._"))
    return [system, gpu, "v\(version)"]
      .map { $0.components(separatedBy: allowed.inverted).joined(separator: "_") }
      .joined(separator: "-")
  }

  /// The archives, newest first. One whose content isn't what its name says (truncated, or changed
  /// by a failing disk) is deleted, never handed to Metal. `verified: false` skips reading them.
  func archives(verified: Bool = true) -> [URL] {
    let files = contents(of: folder).filter { $0.pathExtension == Self.fileExtension }
      .map { (url: $0, date: Self.modified($0)) }
      .sorted { $0.date > $1.date }
      .map(\.url)
    guard verified else { return files }
    return files.filter { file in
      if Self.digest(of: file) == file.deletingPathExtension().lastPathComponent { return true }
      try? FileManager.default.removeItem(at: file)
      return false
    }
  }

  /// Makes the folder if it isn't there, or no longer is: Caches can be emptied at any time.
  /// Returns whether files can be written in it.
  func makeWritable() -> Bool {
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return FileManager.default.isWritableFile(atPath: folder.path)
  }

  /// A path for ccv to write an archive to, after `makeWritable` and before `commit`.
  func newPart() -> URL {
    folder.appending(path: UUID().uuidString).appendingPathExtension("part")
  }

  /// Makes the archive written at `part` one of `archives`, all at once. Returns where it is now,
  /// or nil if there is no such file.
  func commit(_ part: URL) -> URL? {
    guard let digest = Self.digest(of: part) else { return nil }
    let file = folder.appending(path: digest).appendingPathExtension(Self.fileExtension)
    return rename(part.path, file.path) == 0 ? file : nil
  }

  /// Deletes the oldest archives beyond `byteLimit`, but never the newest.
  func prune() {
    var total = 0
    for (index, file) in archives(verified: false).enumerated() {
      total += (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? 0
      if index > 0, total > byteLimit { try? FileManager.default.removeItem(at: file) }
    }
  }

  /// Deletes what other systems, GPUs and versions left, and parts nobody is writing anymore. Only
  /// files of this kind in folders named as `key` names them, whatever else `root` holds.
  func removeOutdated(now: Date = Date()) {
    for item in contents(of: root)
      where item.lastPathComponent != key && item.lastPathComponent.wholeMatch(of: /[^-]+-[^-]+-v\d+/) != nil
    {
      for file in contents(of: item) where [Self.fileExtension, "part"].contains(file.pathExtension) {
        try? FileManager.default.removeItem(at: file)
      }
      rmdir(item.path)
    }
    for item in contents(of: folder)
      where item.pathExtension == "part" && now.timeIntervalSince(Self.modified(item)) > Self.partLifetime
    {
      try? FileManager.default.removeItem(at: item)
    }
  }

  private func contents(of folder: URL) -> [URL] {
    (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
  }

  private static func modified(_ file: URL) -> Date {
    (try? FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date) ?? .distantPast
  }

  private static func digest(of file: URL) -> String? {
    guard let data = try? Data(contentsOf: file, options: .alwaysMapped), !data.isEmpty else { return nil }
    return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }
}
