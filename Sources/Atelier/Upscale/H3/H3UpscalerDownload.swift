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
    case downloading, converting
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
  private var task: Task<Void, Never>?

  init() {
    refresh()
  }

  func refresh() {
    let folder = H3UpscalerFiles.folder
    let hasVAE = ModelZoo.isModelDownloaded(H3UpscalerFiles.vaeName)
    missing = H3UpscalerFiles.missing(in: folder, hasVAE: { hasVAE })
    remaining = H3UpscalerFiles.remainingBytes(in: folder, hasVAE: hasVAE)
  }

  /// The VAE goes into the models folder itself, where the engine looks for it. A scripted run only
  /// writes to a folder of its own, and never downloads the VAE.
  func start() {
    guard task == nil, H3UpscalerFiles.runsHere,
          !Automation.isRequested || H3UpscalerFiles.folderForChecks != nil
    else { return }
    phase = .downloading
    fraction = 0
    failure = nil
    let folder = H3UpscalerFiles.folder
    let needsVAE = !ModelZoo.isModelDownloaded(H3UpscalerFiles.vaeName) && !Automation.isRequested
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
        if needsVAE {
          phase = .downloading
          let name = H3UpscalerFiles.vaeName
          let models = URL(fileURLWithPath: AppSettings.modelsDirectory)
          try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
          try await ModelLibrary.fetch(
            url: URL(string: "https://static.libnnc.org/\(name)")!, to: models.appending(path: name),
            sha256: ModelZoo.fileSHA256ForModelDownloaded(name),
            progress: { written, _ in note(upscalerBytes + Double(written)) })
        }
      } catch {
        if !(error is CancellationError), (error as? URLError)?.code != .cancelled {
          failure = "Couldn't download the H3 upscaler: \(error.localizedDescription)"
        }
      }
      phase = nil
      task = nil
      refresh()
    }
  }

  func cancel() {
    task?.cancel()
  }
}
