@preconcurrency import _MediaGenerationKit
@preconcurrency import Downloader
import Foundation
@preconcurrency import ModelZoo
import SwiftUI
import Synchronization

/// Which models folder new files go to: downloads, model and LoRA imports, and 8-bit copies. With
/// more than one folder a person picks it (`AddFolderPicker`, on the Models screen and in the
/// import sheets), so a model can land on the internal drive without a move afterwards.
///
/// The engine writes a file no folder has yet to the first folder
/// (`ModelZoo.filePathForModelDownloaded`), and reordering its folders would shift them under a
/// running generation, so each writer is pointed at the folder instead:
/// - A download to another folder fetches the files itself, as MGK's `ensureModelReady` does
///   (same file list, URL, resumable downloader and checksum), straight into that folder.
/// - Model and LoRA imports pass it to the importers as `outputDirectory`, which the fork adds to
///   `ModelImporter` and `LoRAImporter.import`.
/// - An 8-bit copy is written by `MOSSImporter`, which takes a path.
/// Downloads to the first folder still go through MGK, unchanged, unless a file comes from
/// somewhere MGK doesn't fetch from (`needsOwnDownloader`).
extension ModelLibrary {
  nonisolated static let addFolderKey = "addModelsFolder"

  /// Where new files go: the chosen folder while it can be reached, else the first folder.
  var addFolder: URL { Self.addFolder(chosen: addFolderPath, among: directories) ?? directory }

  private static func addFolder(chosen: String?, among directories: [URL]) -> URL? {
    let chosen = chosen.map { URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL }
    return directories.first { $0.standardizedFileURL == chosen }
  }

  /// `addFolder`, for code without the library.
  static var folderForNewFiles: URL {
    let directories = MediaGenerationEnvironment.default.externalUrls
    return addFolder(chosen: UserDefaults.standard.string(forKey: addFolderKey), among: directories) ?? directories.first
      ?? URL(fileURLWithPath: AppSettings.modelsDirectory, isDirectory: true)
  }

  /// Says so when the chosen folder is still a models folder but can't be reached (a drive
  /// unplugged), so new files go to `addFolder` instead: "X isn't connected; adding to Y".
  var addFolderNotice: String? {
    guard let path = addFolderPath else { return nil }
    let chosen = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
    let configured = ([create.modelsDirectory] + create.additionalModelsDirectories).map { URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL }
    guard configured.contains(chosen), !directories.contains(where: { $0.standardizedFileURL == chosen }) else { return nil }
    return "\(chosen.lastPathComponent) isn't connected; adding to \(folderName(addFolder))"
  }

  func setAddFolder(_ folder: URL) {
    addFolderPath = folder.path
    RunDefaults.set(folder.path, forKey: Self.addFolderKey)
    Task { await refresh() }
  }

  /// Whether `folder` is the one the engine writes new files to itself.
  func isEngineFolder(_ folder: URL) -> Bool {
    folder.standardizedFileURL == directory.standardizedFileURL
  }

  // MARK: - Downloads

  /// Downloads `file` and what it needs (`ModelZoo.filesToDownload`) that no models folder has yet
  /// into `folder`, following MGK's `ensureModelReady` and `downloadFile`.
  nonisolated static func downloadModel(
    _ file: String, into folder: URL,
    progress: @escaping @Sendable (_ file: String, _ index: Int, _ total: Int, _ written: Int64, _ expected: Int64) -> Void,
    finishing: @escaping @Sendable (_ file: String, _ cancelPending: Bool) -> Void = { _, _ in }
  ) async throws {
    // Resolving puts a community model's specification where ModelZoo looks (MGK's
    // `ModelResolver.primeOverrideMapping`), so its text encoders and VAE are listed too.
    _ = await MediaGenerationEnvironment.default.resolveModel(file, offline: false)
    let files = ModelZoo.specificationForModel(file).map { ModelZoo.filesToDownload($0).map(\.file) } ?? [file]
    // The MiniMax H3 Image VAE isn't on the server; the app converts it (`H3ImageVAEImporter`).
    let missing = files.filter { $0 != H3ImageVAEImporter.file && !ModelZoo.isModelDownloaded($0) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    for (index, name) in missing.enumerated() {
      try Task.checkCancellation()
      try await downloadFile(
        name, to: folder.appendingPathComponent(name),
        progress: { written, expected in progress(name, index + 1, missing.count, written, expected) },
        finishing: { finishing(name, $0) })
    }
  }

  /// Whether `file` or anything it needs downloads from somewhere other than static.libnnc.org
  /// (`ModelDefaults.downloadSources`), which MGK's `ensure` can't fetch, so `download(_:)` goes
  /// through `downloadModel(_:into:)` even for the first folder.
  nonisolated static func needsOwnDownloader(_ file: String) -> Bool {
    let files = ModelZoo.specificationForModel(file).map { ModelZoo.filesToDownload($0).map(\.file) } ?? [file]
    return files.contains { ModelDefaults.downloadSources[$0] != nil }
  }

  /// One file, resumable, checked against the catalog's SHA-256 when it has one.
  private nonisolated static func downloadFile(
    _ name: String, to destination: URL,
    progress: @escaping @Sendable (_ written: Int64, _ expected: Int64) -> Void,
    finishing: @escaping @Sendable (_ cancelPending: Bool) -> Void = { _ in }
  ) async throws {
    let source = ModelDefaults.downloadSources[name]
    guard let url = source?.url ?? URL(string: "https://static.libnnc.org/\(name)") else { return }
    try await fetch(
      url: url, to: destination, sha256: source?.sha256 ?? ModelZoo.fileSHA256ForModelDownloaded(name),
      progress: progress, finishing: finishing)
  }

  /// Downloads `url` to `destination` with the engine's resumable downloader (segmented when the
  /// server takes ranges; `.partial` and `.partial.map` beside the file let a later call resume),
  /// checked against `sha256` when given. `headers` go with every request, and the fork's
  /// downloader drops `Authorization` on a redirect to another host. Cancelling the task cancels
  /// the download and keeps what it has. `finishing` is called when every byte is in and the file
  /// is being checked and moved, and again with `true` when a cancel then waits for that to end.
  nonisolated static func fetch(
    url: URL, to destination: URL, sha256: String?, headers: [String: String] = [:],
    progress: @escaping @Sendable (_ written: Int64, _ expected: Int64) -> Void,
    finishing: @escaping @Sendable (_ cancelPending: Bool) -> Void = { _ in }
  ) async throws {
    StalePartials.beginWriting(destination.path)
    defer { StalePartials.endWriting(destination.path) }
    let downloader = ResumableDownloader(
      remoteUrl: url, localUrl: destination, sha256: sha256, headers: headers)
    // A cancel waits while the downloader finalizes: once every byte is in, the backends hash the
    // file (minutes for a large one) and move it into place, and a cancelled downloader still does
    // that, unseen. A Resume meanwhile would start a second downloader on the same `.partial` and
    // fail when the first moves it. So a cancel then lets it finish (`finishing` reports it, with
    // the cancel pending), and the call ends when it does; the file is complete and the next call
    // finds it. A resume whose segment map has every block finalizes without reporting progress
    // first, so it counts as finalizing from the start.
    let control = FetchControl(
      downloader: downloader, finalizing: Self.segmentMapIsComplete(destination.path + ".partial.map"), finishing: finishing)
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
        control.pending.withLock { $0 = continuation }
        if Task.isCancelled {
          control.finish(CancellationError())
          return
        }
        if control.state.withLock({ $0.finalizing }) { finishing(false) }
        downloader.resume { [control] written, expected, isComplete, error in
          if let error {
            control.finish(error)
            return
          }
          if isComplete {
            progress(written, expected)
            control.finish(nil)
            return
          }
          let (cancelsNow, startsFinalizing, reports) = control.state.withLock { state in
            let finalizing = expected > 0 && written >= expected
            defer { state.finalizing = finalizing }
            let startsFinalizing = finalizing && !state.finalizing
            return (
              state.takeDeferredCancel(finalizing: finalizing), startsFinalizing,
              state.takeProgressReport(now: ContinuousClock.now, force: startsFinalizing))
          }
          if reports { progress(written, expected) }
          if startsFinalizing { finishing(false) }
          if cancelsNow { control.cancelNow() }
        }
      }
    } onCancel: {
      let cancelsNow = control.state.withLock { state in
        state.cancelRequested = true
        return state.takeDeferredCancel(finalizing: state.finalizing)
      }
      if cancelsNow {
        control.cancelNow()
      } else {
        control.finishing(true)
        // Give finalizing a generous while, then cancel anyway rather than wait forever. Held
        // weakly, so a download that ends first releases everything at once.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .seconds(30 * 60)) { [weak control] in
          guard let control, control.state.withLock({ state in defer { state.cancelIssued = true }; return !state.cancelIssued })
          else { return }
          control.cancelNow()
        }
      }
    }
    try Task.checkCancellation()
  }

  /// Whether a segmented download's map (`.partial.map`, the engine's `SegmentedDownloadManifest`
  /// as a property list) has every block, so resuming it goes straight to finalizing.
  nonisolated static func segmentMapIsComplete(_ path: String) -> Bool {
    guard let data = FileManager.default.contents(atPath: path),
          let map = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
          let blocks = map["completedBlocks"] as? [Bool]
    else { return false }
    return !blocks.isEmpty && blocks.allSatisfy(\.self)
  }

  /// One `fetch` call's waiting continuation and its cancel, held back while the downloader
  /// finalizes.
  private final nonisolated class FetchControl: @unchecked Sendable {
    struct State {
      var finalizing: Bool
      var cancelRequested = false
      var cancelIssued = false
      var lastProgressReport: ContinuousClock.Instant?

      /// Whether to pass this progress callback on. The segmented backend calls back for every
      /// network chunk, thousands a second at 100 MB/s, and each report becomes a main-actor
      /// task in the callers, so they're coalesced to about 10 a second (the last one, when every
      /// byte is in, always goes through).
      mutating func takeProgressReport(now: ContinuousClock.Instant, force: Bool) -> Bool {
        if !force, let lastProgressReport, now - lastProgressReport < .milliseconds(100) { return false }
        lastProgressReport = now
        return true
      }

      /// Whether to cancel the downloader now: asked for, not yet done, and not finalizing.
      mutating func takeDeferredCancel(finalizing: Bool) -> Bool {
        guard cancelRequested, !cancelIssued, !finalizing else { return false }
        cancelIssued = true
        return true
      }
    }

    let downloader: ResumableDownloader
    let state: Mutex<State>
    let pending = Mutex<CheckedContinuation<Void, Error>?>(nil)
    let finishing: @Sendable (Bool) -> Void

    init(downloader: ResumableDownloader, finalizing: Bool, finishing: @escaping @Sendable (Bool) -> Void) {
      self.downloader = downloader
      state = Mutex(State(finalizing: finalizing))
      self.finishing = finishing
    }

    /// Ends the wait. The handler can be called again after it's done (MGK's bridge guards the
    /// same way), so only the first call counts.
    func finish(_ error: Error?) {
      guard let continuation = pending.withLock({ waiting in defer { waiting = nil }; return waiting }) else { return }
      if let error { continuation.resume(throwing: error) } else { continuation.resume() }
    }

    /// Cancels the downloader, which then stops calling back, and ends the wait a little later: a
    /// block write already under way, and the download-task backend's resume data (`.part`), land
    /// moments after `cancel()` returns.
    func cancelNow() {
      DispatchQueue.global(qos: .userInitiated).async { [self] in
        downloader.cancel()
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(500)) { [self] in
          finish(CancellationError())
        }
      }
    }
  }

  // MARK: - Imports

  /// Lists an imported model in `folder`'s Atelier file (`ModelRegistry`), beside its files, and
  /// with the running engine.
  func registerImported(_ specification: ModelZoo.Specification, in folder: URL) throws {
    let entry = try ModelRegistry.entry(specification)
    try Self.editRegistry(in: folder) { $0.upsert(entry, .model, origin: "imported") }
  }
}

/// "Add To": the models folder new downloads, imports and 8-bit copies go to. Always shown, and
/// disabled with only one folder, so it's clear where they go.
struct AddFolderPicker: View {
  @Environment(ModelLibrary.self) private var library
  var title = "Add To"

  var body: some View {
    HStack {
      Picker(
        title,
        selection: Binding(get: { library.addFolder }, set: { library.setAddFolder($0) })
      ) {
        ForEach(library.directories, id: \.self) { folder in
          Text(library.folderName(folder)).tag(folder)
        }
      }
      .pickerStyle(.menu)
      .fixedSize()
      .disabled(!library.hasOtherFolders)
      .help(
        library.hasOtherFolders
          ? "The models folder new downloads, imports and 8-bit copies go to"
          : "Add another models folder in Settings to choose where new models go")
      if let notice = library.addFolderNotice {
        Label(notice, systemImage: "exclamationmark.triangle")
          .font(.caption)
          .foregroundStyle(.secondary)
          .fixedSize()
          .help("Reconnect the drive, or choose another folder in \(title)")
      }
    }
  }
}
