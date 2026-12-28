import Foundation
@preconcurrency import ModelZoo
import Observation

/// Downloads and converts the H3 upscaler (`H3UpscalerFiles.install`), and MiniMax H3's VAE when no
/// models folder has it. One download at a time for the app; a stopped one resumes.
@MainActor
@Observable
final class H3UpscalerDownload {
  static let shared = H3UpscalerDownload()

  enum Phase: Equatable {
    /// `waiting`: a model being downloaded brings the VAE too (`ModelLibrary.waitForH3VAE`).
    case downloading, converting, waiting
  }

  /// nil when idle.
  private(set) var phase: Phase?
  private(set) var fraction: Double = 0
  /// Why the last download didn't finish, until another starts.
  private(set) var failure: String?
  /// What's still needed and the bytes Download would fetch, as last looked (`refresh`), so the
  /// sheets don't read the disk on every redraw.
  private(set) var missing: H3UpscalerFiles.Failure?
  private(set) var remaining: Int64 = 0
  /// Whether the first look is done: until then nothing is known to be there or missing.
  private(set) var hasLooked = false
  /// Whether it's the VAE that's being downloaded, which models in the library bring too.
  private(set) var isDownloadingVAE = false
  private var task: Task<Void, Never>?
  @ObservationIgnored private var looks = 0

  func refresh() async {
    looks += 1
    let look = looks
    let found = await H3UpscalerFiles.look()
    // A later look knows better, whichever ends first.
    guard look == looks else { return }
    (missing, remaining) = found
    hasLooked = true
  }

  /// The VAE goes where the library puts new files. A scripted run only writes to a folder of its
  /// own, and never downloads the VAE.
  func start() {
    guard task == nil, H3UpscalerFiles.runsHere,
          !Automation.isRequested || H3UpscalerFiles.folderForChecks != nil
    else { return }
    phase = .downloading
    fraction = 0
    failure = nil
    let folder = H3UpscalerFiles.folder
    let total = Double(max(remaining, 1))
    let upscalerBytes = Double(H3UpscalerFiles.remainingBytes(in: folder, hasVAE: true))
    let note: @Sendable (Double) -> Void = { done in
      Task { @MainActor in self.fraction = min(done / total, 1) }
    }
    task = Task {
      do {
        try await H3UpscalerFiles.install(in: folder) { url, destination in
          try await ModelLibrary.fetch(
            url: url, to: destination, sha256: H3UpscalerFiles.sourceSHA256, progress: { written, _ in note(Double(written)) },
            finishing: { _ in Task { @MainActor in if self.phase != nil { self.phase = .converting } } })
        }
        if !Automation.isRequested { try await downloadVAE { note(upscalerBytes + $0) } }
      } catch {
        if !(error is CancellationError), (error as? URLError)?.code != .cancelled {
          failure = "Couldn't download the H3 upscaler: \(error.localizedDescription)"
        }
      }
      await refresh()
      await H3UpscaleModelList.shared.refresh()
      phase = nil
      task = nil
    }
  }

  private func downloadVAE(progress: @escaping @Sendable (Double) -> Void) async throws {
    if !ModelLibrary.downloadingH3VAE.isEmpty {
      phase = .waiting
      while !ModelLibrary.downloadingH3VAE.isEmpty { try await Task.sleep(for: .milliseconds(300)) }
    }
    let name = H3UpscalerFiles.vaeName
    guard !ModelZoo.isModelDownloaded(name) else { return }
    // With no wait since the look above, so no model's download starts in between.
    isDownloadingVAE = true
    defer { isDownloadingVAE = false }
    phase = .downloading
    let models = ModelLibrary.folderForNewFiles
    try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
    try await ModelLibrary.fetch(
      url: URL(string: "https://static.libnnc.org/\(name)")!, to: models.appending(path: name),
      sha256: H3UpscalerFiles.vaeSHA256, progress: { written, _ in progress(Double(written)) })
  }

  func cancel() {
    task?.cancel()
  }
}

extension ModelLibrary {
  /// The models being downloaded that may bring MiniMax H3's VAE. Two downloads of one file would
  /// write over each other, so the H3 upscaler's waits for these, and a new one of these for it
  /// (`waitForH3VAE`); whichever comes second then finds the VAE there.
  private(set) static var downloadingH3VAE: Set<String> = []

  /// Call before downloading `file`, and `endH3VAE` after.
  static func waitForH3VAE(_ file: String) async throws {
    guard !ModelZoo.isModelDownloaded(H3UpscalerFiles.vaeName),
          ModelZoo.specificationForModel(file).map({ ModelZoo.filesToDownload($0).contains { $0.file == H3UpscalerFiles.vaeName } }) ?? true
    else { return }
    while H3UpscalerDownload.shared.isDownloadingVAE { try await Task.sleep(for: .milliseconds(300)) }
    downloadingH3VAE.insert(file)
  }

  static func endH3VAE(_ file: String) {
    downloadingH3VAE.remove(file)
  }
}
