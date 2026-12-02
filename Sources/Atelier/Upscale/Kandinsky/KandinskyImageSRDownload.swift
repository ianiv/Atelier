import Foundation
import Observation
import Synchronization

/// Downloads Kandinsky ImageSR 2.0's published files from Hugging Face, at the pinned commit
/// (`KandinskyImageSRFiles.revision`), into the models folder's "Kandinsky-ImageSR-2.0", one at a
/// time, skipping ones already there at full size. One download at a time for the app. Uses
/// FlashVSR+'s downloader (`FlashVSRDownload.download`), as `ReCaVSRDownload` does.
///
/// For 8-bit it fetches the companions and Kandinsky's 4.0 GB INT8 ConvRot file rather than the
/// 7.9 GB transformer, then makes the 8-bit copy from it and deletes it.
@MainActor
@Observable
final class KandinskyImageSRDownload {
  static let shared = KandinskyImageSRDownload()

  private(set) var downloading = false
  /// Whether every published file is there, and whether the 8-bit copy is (with or without the
  /// published transformer), as last looked (`refresh`).
  private(set) var isDownloaded = KandinskyImageSRFiles.downloaded
  private(set) var hasEightBitCopy = KandinskyImageSRFiles.hasEightBitCopy(in: KandinskyImageSRFiles.folder)
  /// Whether something to make the 8-bit copy from is there (`KandinskyImageSRFiles.copySource`),
  /// and whether, with the companions there too, making it is all 8-bit still needs.
  private(set) var hasCopySource = false
  private(set) var canMakeCopy = false
  private(set) var fraction: Double = 0
  /// Why the last download or 8-bit copy didn't finish, until another starts.
  private(set) var failure: String?
  private var task: Task<Void, Never>?

  /// What each weights still needs, the bytes Download would fetch for it, and what a stopped 8-bit
  /// copy has written, as last looked (`refresh`): the Upscale Image sheet reads these instead of
  /// the disk on every redraw (a slider drag redraws it many times, and the models folder may be
  /// on a slow external drive).
  private(set) var missing: [UpscaleWeights: KandinskyImageSRFiles.Failure] = [:]
  private(set) var remaining: [UpscaleWeights: Int64] = [:]
  private(set) var partialCopy: Int64?

  init() {
    refresh()
  }

  /// Looks at the models folder again (it may have changed, or files been placed by hand): when
  /// the sheet appears, and when a download or a copy finishes, fails or is stopped.
  func refresh() {
    let root = KandinskyImageSRFiles.folder
    isDownloaded = KandinskyImageSRFiles.downloaded
    hasEightBitCopy = KandinskyImageSRFiles.hasEightBitCopy(in: root)
    hasCopySource = KandinskyImageSRFiles.copySource(in: root) != nil
    canMakeCopy = !hasEightBitCopy && hasCopySource && KandinskyImageSRFiles.companionsDownloaded(in: root)
    var missing: [UpscaleWeights: KandinskyImageSRFiles.Failure] = [:]
    var remaining: [UpscaleWeights: Int64] = [:]
    for weights in UpscaleWeights.allCases {
      missing[weights] = KandinskyImageSRFiles.missing(weights, in: root)
      remaining[weights] = Self.remainingBytes(for: weights)
    }
    self.missing = missing
    self.remaining = remaining
    partialCopy = Self.partialCopyBytes
  }

  /// Bytes left to download for `weights` (`KandinskyImageSRFiles.downloads`).
  static func remainingBytes(for weights: UpscaleWeights = .full) -> Int64 {
    let root = KandinskyImageSRFiles.folder
    return KandinskyImageSRFiles.downloads(for: weights, in: root).reduce(0) { sum, file in
      sum + (KandinskyImageSRFiles.present(file, in: root) ? 0 : file.bytes)
    }
  }

  /// Downloads what `weights` needs (`KandinskyImageSRFiles.downloads`): for Full every published
  /// file, the companions first; for 8-bit the companions and, unless the copy or its source is
  /// there, the ConvRot file, then makes the 8-bit copy.
  func start(for weights: UpscaleWeights = .full) {
    // The copy reads the transformer a download may be replacing.
    guard task == nil, copying == nil else { return }
    downloading = true
    fraction = 0
    failure = nil
    let root = KandinskyImageSRFiles.folder
    let files = KandinskyImageSRFiles.downloads(for: weights, in: root)
    task = Task {
      var finished = false
      do {
        try await Self.download(files, into: root) { self.fraction = $0 }
        finished = true
      } catch {
        if !(error is CancellationError), (error as? URLError)?.code != .cancelled {
          failure = "Couldn't download Kandinsky ImageSR: \(error.localizedDescription)"
        }
      }
      downloading = false
      task = nil
      refresh()
      // 8-bit's download is for the copy: make it now.
      if finished, weights == .eightBit, canMakeCopy { makeEightBitCopy() }
    }
  }

  func cancel() {
    task?.cancel()
  }

  // MARK: - 8-bit copy

  /// The 8-bit copy's progress, 0…1; nil when it isn't being written.
  private(set) var copying: Double?
  private let stopCopy = StopFlag()

  private final nonisolated class StopFlag: Sendable {
    let value = Mutex(false)
  }

  /// The 8-bit copy's expected size, for the button.
  static let eightBitBytes = KandinskyImageSRQuantizer.expectedBytes

  /// How much a stopped copy has written (its `.part` and journal); nil when there's none.
  static var partialCopyBytes: Int64? {
    let part = KandinskyImageSRFiles.folder.appending(path: KandinskyImageSRFiles.eightBitName).path + ".part"
    guard FileManager.default.fileExists(atPath: part) else { return nil }
    return ["", "-wal"].reduce(Int64(0)) { sum, suffix in
      sum + (((try? FileManager.default.attributesOfItem(atPath: part + suffix)[.size] as? Int64) ?? nil) ?? 0)
    }
  }

  /// Writes the 8-bit copy of the DiT beside it (`KandinskyImageSRQuantizer`) from the ConvRot
  /// file or else the published transformer (`KandinskyImageSRFiles.copySource`), resuming one
  /// that was stopped, then deletes the ConvRot file, which is only there for this. Not while
  /// files are downloading, which may be the file it reads.
  func makeEightBitCopy() {
    let root = KandinskyImageSRFiles.folder
    guard copying == nil, task == nil, let source = KandinskyImageSRFiles.copySource(in: root) else { return }
    let destination = root.appending(path: KandinskyImageSRFiles.eightBitName)
    copying = 0
    failure = nil
    stopCopy.value.withLock { $0 = false }
    let progress: @Sendable (Double) -> Void = { value in
      Task { @MainActor in
        guard KandinskyImageSRDownload.shared.copying != nil else { return }
        KandinskyImageSRDownload.shared.copying = value
      }
    }
    Task {
      do {
        let done = try await Self.quantize(source, into: destination, progress: progress) { [stopCopy] in
          !stopCopy.value.withLock { $0 }
        }
        if done, case .convRot(let url) = source { try await Self.removeConvRot(url, after: destination, in: root) }
      } catch {
        failure = "Couldn't make Kandinsky ImageSR's 8-bit copy: \(error.localizedDescription)"
      }
      copying = nil
      // Finished, failed or stopped: the copy, or how much of it is written, changed.
      refresh()
    }
  }

  /// Stops the copy; what's written is kept, and the next copy resumes it.
  func cancelEightBitCopy() {
    stopCopy.value.withLock { $0 = true }
  }

  @concurrent private nonisolated static func quantize(
    _ source: KandinskyImageSRFiles.CopySource, into destination: URL, progress: @escaping @Sendable (Double) -> Void,
    shouldContinue: @escaping @Sendable () -> Bool
  ) async throws -> Bool {
    try KandinskyImageSRQuantizer.quantize(
      from: source, into: destination, progress: progress, shouldContinue: shouldContinue)
  }

  /// Deletes the ConvRot file at `url` once the copy at `copy` holds every tensor it has: only in
  /// `root`, the folder this downloads into (where only Download puts it), never a file elsewhere.
  @concurrent nonisolated static func removeConvRot(_ url: URL, after copy: URL, in root: URL) async throws {
    guard url.deletingLastPathComponent().standardizedFileURL == root.standardizedFileURL,
          url.lastPathComponent == KandinskyImageSRFiles.convRotName
    else { return }
    let names = try KandinskyImageSRConvRotSource(url).names
    guard FileManager.default.fileExists(atPath: copy.path) else { throw KandinskyImageSRQuantizer.Failure.incomplete("its file") }
    if let missing = try KandinskyImageSRQuantizer.firstMissing(names, in: copy.path) {
      throw KandinskyImageSRQuantizer.Failure.incomplete(missing)
    }
    try FileManager.default.removeItem(at: url)
  }

  enum Failure: LocalizedError {
    case wrongSize(String, Int64?, Int64)

    var errorDescription: String? {
      switch self {
      case .wrongSize(let path, let got, let expected):
        "\(path) arrived as \(got.map { "\($0)" } ?? "nothing"), not \(expected) bytes."
      }
    }
  }

  /// Downloads `files` from the pinned commit into `root`, skipping those already there at full
  /// size, reporting the fraction of their bytes done. Each must arrive at its listed size: the
  /// commit is pinned, so another size means a broken download, which is deleted to be fetched again.
  /// `start` uses it, and the scripted check (into a temporary folder).
  static func download(
    _ files: [(path: String, bytes: Int64)], into root: URL, progress: @escaping @MainActor (Double) -> Void
  ) async throws {
    let total = Double(max(files.reduce(0) { $0 + $1.bytes }, 1))
    var done: Int64 = 0
    for file in files {
      try Task.checkCancellation()
      if !KandinskyImageSRFiles.present(file, in: root) {
        let destination = root.appending(path: file.path)
        let before = done
        try await FlashVSRDownload.download(KandinskyImageSRFiles.source(file.path), to: destination) { written in
          progress(Double(before + written) / total)
        }
        guard KandinskyImageSRFiles.present(file, in: root) else {
          let size = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? Int64) ?? nil
          // Not left behind: a truncated 7.9 GB transformer would only take up the models folder.
          try? FileManager.default.removeItem(at: destination)
          throw Failure.wrongSize(file.path, size, file.bytes)
        }
      }
      done += file.bytes
      progress(Double(done) / total)
    }
  }
}
