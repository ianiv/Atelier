import Foundation
import Observation
import Synchronization

/// Downloads Kandinsky VSR 2.0's published files from Hugging Face, at the pinned commit
/// (`KandinskyVSRFiles.revision`), into the models folder's "Kandinsky-VSR-2.0", one at a time,
/// skipping ones already there at full size, and makes its 8-bit copy (`KandinskyVSRQuantizer`)
/// from them. One download at a time for the app. Uses FlashVSR+'s downloader
/// (`FlashVSRDownload.download`), as `ReCaVSRDownload` and `KandinskyImageSRDownload` do.
@MainActor
@Observable
final class KandinskyVSRDownload {
  static let shared = KandinskyVSRDownload()

  private(set) var downloading = false
  /// Whether every published file is there, and whether the 8-bit copy is (with or without the
  /// published networks), as last looked (`refresh`).
  private(set) var isDownloaded = KandinskyVSRFiles.downloaded
  private(set) var hasEightBitCopy = KandinskyVSRFiles.hasEightBitCopy(in: KandinskyVSRFiles.folder)
  /// Whether the published files the 8-bit copy is made from are all there, the copy isn't, so
  /// making it is what 8-bit still needs.
  private(set) var canMakeCopy = false
  private(set) var fraction: Double = 0
  /// Why the last download or 8-bit copy didn't finish, until another starts.
  private(set) var failure: String?
  private var task: Task<Void, Never>?

  /// What each weights still needs, the bytes Download would fetch for it, and what a stopped 8-bit
  /// copy has written, as last looked (`refresh`): the upscale sheets read these instead of the
  /// disk on every redraw (the models folder may be on a slow external drive), as the Upscale
  /// Image sheet does Kandinsky ImageSR's (`KandinskyImageSRDownload`).
  private(set) var missing: [UpscaleWeights: KandinskyVSRFiles.Failure] = [:]
  private(set) var remaining: [UpscaleWeights: Int64] = [:]
  private(set) var partialCopy: Int64?

  init() {
    refresh()
  }

  /// Looks at the models folder again (it may have changed, or files been placed by hand): when
  /// a sheet appears, and when a download or a copy finishes, fails or is stopped.
  func refresh() {
    let root = KandinskyVSRFiles.folder
    isDownloaded = KandinskyVSRFiles.downloaded
    hasEightBitCopy = KandinskyVSRFiles.hasEightBitCopy(in: root)
    canMakeCopy = !hasEightBitCopy && isDownloaded
    var missing: [UpscaleWeights: KandinskyVSRFiles.Failure] = [:]
    var remaining: [UpscaleWeights: Int64] = [:]
    for weights in UpscaleWeights.allCases {
      missing[weights] = KandinskyVSRFiles.runsHere ? KandinskyVSRFiles.missing(weights, in: root) : .notOnThisDevice
      remaining[weights] = Self.remainingBytes(for: weights)
    }
    self.missing = missing
    self.remaining = remaining
    partialCopy = Self.partialCopyBytes
  }

  /// Bytes left to download for `weights` (`KandinskyVSRFiles.downloads`).
  static func remainingBytes(for weights: UpscaleWeights = .full) -> Int64 {
    let root = KandinskyVSRFiles.folder
    return KandinskyVSRFiles.downloads(for: weights, in: root).reduce(0) { sum, file in
      sum + (KandinskyVSRFiles.present(file, in: root) ? 0 : file.bytes)
    }
  }

  /// Downloads what `weights` needs: only the configs when it's 8-bit and the 8-bit copy is
  /// already there, else every published file, the configs first; for 8-bit, then makes the copy.
  func start(for weights: UpscaleWeights = .full) {
    // The copy reads the networks a download may be replacing.
    guard task == nil, copying == nil, KandinskyVSRFiles.runsHere else { return }
    downloading = true
    fraction = 0
    failure = nil
    let root = KandinskyVSRFiles.folder
    let files = KandinskyVSRFiles.downloads(for: weights, in: root)
    task = Task {
      var finished = false
      do {
        try await Self.download(files, into: root) { self.fraction = $0 }
        finished = true
      } catch {
        if !(error is CancellationError), (error as? URLError)?.code != .cancelled {
          failure = "Couldn't download Kandinsky VSR: \(error.localizedDescription)"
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
  static let eightBitBytes = KandinskyVSRQuantizer.expectedBytes

  /// How much a stopped copy has written (its `.part` and journal); nil when there's none.
  static var partialCopyBytes: Int64? {
    let part = KandinskyVSRFiles.folder.appending(path: KandinskyVSRFiles.eightBitName).path + ".part"
    guard FileManager.default.fileExists(atPath: part) else { return nil }
    return ["", "-wal"].reduce(Int64(0)) { sum, suffix in
      sum + (((try? FileManager.default.attributesOfItem(atPath: part + suffix)[.size] as? Int64) ?? nil) ?? 0)
    }
  }

  /// Writes the 8-bit copy of the published networks beside them (`KandinskyVSRQuantizer`),
  /// resuming one that was stopped. Not while files are downloading, which may be the ones it reads.
  func makeEightBitCopy() {
    let root = KandinskyVSRFiles.folder
    guard copying == nil, task == nil, KandinskyVSRFiles.runsHere, KandinskyVSRFiles.networksDownloaded(in: root) else {
      return
    }
    let destination = root.appending(path: KandinskyVSRFiles.eightBitName)
    copying = 0
    failure = nil
    stopCopy.value.withLock { $0 = false }
    let progress: @Sendable (Double) -> Void = { value in
      Task { @MainActor in
        guard KandinskyVSRDownload.shared.copying != nil else { return }
        KandinskyVSRDownload.shared.copying = value
      }
    }
    Task {
      do {
        _ = try await Self.quantize(from: root, into: destination, progress: progress) { [stopCopy] in
          !stopCopy.value.withLock { $0 }
        }
      } catch {
        failure = "Couldn't make Kandinsky VSR's 8-bit copy: \(error.localizedDescription)"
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
    from root: URL, into destination: URL, progress: @escaping @Sendable (Double) -> Void,
    shouldContinue: @escaping @Sendable () -> Bool
  ) async throws -> Bool {
    try KandinskyVSRQuantizer.quantize(from: root, into: destination, progress: progress, shouldContinue: shouldContinue)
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
  /// commit is pinned, so another size means a broken download, which is deleted to be fetched
  /// again. `start` uses it, and the scripted check (into a temporary folder).
  static func download(
    _ files: [(path: String, bytes: Int64)], into root: URL, progress: @escaping @MainActor (Double) -> Void
  ) async throws {
    let total = Double(max(files.reduce(0) { $0 + $1.bytes }, 1))
    var done: Int64 = 0
    for file in files {
      try Task.checkCancellation()
      if !KandinskyVSRFiles.present(file, in: root) {
        let destination = root.appending(path: file.path)
        let before = done
        try await FlashVSRDownload.download(KandinskyVSRFiles.source(file.path), to: destination) { written in
          progress(Double(before + written) / total)
        }
        guard KandinskyVSRFiles.present(file, in: root) else {
          let size = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? Int64) ?? nil
          // Not left behind: a truncated 7 GB network would only take up the models folder.
          try? FileManager.default.removeItem(at: destination)
          throw Failure.wrongSize(file.path, size, file.bytes)
        }
      }
      done += file.bytes
      progress(Double(done) / total)
    }
  }
}
