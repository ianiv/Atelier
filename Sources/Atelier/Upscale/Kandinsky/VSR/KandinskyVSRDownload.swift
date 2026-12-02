import Foundation
import Observation

/// Downloads Kandinsky VSR 2.0's published files from Hugging Face, at the pinned commit
/// (`KandinskyVSRFiles.revision`), into the models folder's "Kandinsky-VSR-2.0", one at a time,
/// skipping ones already there at full size. One download at a time for the app. Uses FlashVSR+'s
/// downloader (`FlashVSRDownload.download`), as `ReCaVSRDownload` and `KandinskyImageSRDownload` do.
@MainActor
@Observable
final class KandinskyVSRDownload {
  static let shared = KandinskyVSRDownload()

  private(set) var downloading = false
  /// Whether every published file is there, and whether the 8-bit copy is (with or without the
  /// published networks), as last looked (`refresh`).
  private(set) var isDownloaded = KandinskyVSRFiles.downloaded
  private(set) var hasEightBitCopy = KandinskyVSRFiles.hasEightBitCopy(in: KandinskyVSRFiles.folder)
  private(set) var fraction: Double = 0
  /// Why the last download didn't finish, until another starts.
  private(set) var failure: String?
  private var task: Task<Void, Never>?

  /// Looks at the models folder again (it may have changed, or files been placed by hand).
  func refresh() {
    isDownloaded = KandinskyVSRFiles.downloaded
    hasEightBitCopy = KandinskyVSRFiles.hasEightBitCopy(in: KandinskyVSRFiles.folder)
  }

  /// Bytes left to download for `weights` (`KandinskyVSRFiles.downloads`).
  static func remainingBytes(for weights: UpscaleWeights = .full) -> Int64 {
    let root = KandinskyVSRFiles.folder
    return KandinskyVSRFiles.downloads(for: weights, in: root).reduce(0) { sum, file in
      sum + (KandinskyVSRFiles.present(file, in: root) ? 0 : file.bytes)
    }
  }

  /// Downloads what `weights` needs: only the configs when it's 8-bit and the 8-bit copy is
  /// already there, else every published file, the configs first.
  func start(for weights: UpscaleWeights = .full) {
    guard task == nil, KandinskyVSRFiles.runsHere else { return }
    downloading = true
    fraction = 0
    failure = nil
    let root = KandinskyVSRFiles.folder
    let files = KandinskyVSRFiles.downloads(for: weights, in: root)
    task = Task {
      do {
        try await Self.download(files, into: root) { self.fraction = $0 }
      } catch {
        if !(error is CancellationError), (error as? URLError)?.code != .cancelled {
          failure = "Couldn't download Kandinsky VSR: \(error.localizedDescription)"
        }
      }
      downloading = false
      task = nil
      refresh()
    }
  }

  func cancel() {
    task?.cancel()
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
