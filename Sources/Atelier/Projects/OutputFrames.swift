import Darwin
@preconcurrency import Diffusion
import Foundation
@preconcurrency import NNC
import Synchronization

/// What a run made, frame by frame: tensors in memory, or in a file for a result too large to hold
/// (`FrameFile`), read one at a time.
nonisolated struct OutputFrames: Sendable {
  private enum Storage: Sendable {
    case memory([Tensor<FloatType>])
    case file(FrameFile)
  }

  private var storage: Storage

  init(_ frames: [Tensor<FloatType>] = []) {
    storage = .memory(frames)
  }

  init(_ file: FrameFile) {
    storage = .file(file)
  }

  var count: Int {
    switch storage {
    case .memory(let frames): frames.count
    case .file(let file): file.count
    }
  }

  var isEmpty: Bool { count == 0 }

  /// Whether they're in a file, because they're too large together to hold.
  var isInFile: Bool {
    if case .file = storage { true } else { false }
  }

  func frame(_ index: Int) throws -> Tensor<FloatType> {
    switch storage {
    case .memory(let frames): frames[index]
    case .file(let file): try file.frame(index)
    }
  }

  /// The first frame; nil when there's none or it doesn't read.
  var first: Tensor<FloatType>? { isEmpty ? nil : try? frame(0) }

  /// These frames with their RGB channels only (`ImageTensor.rgb`), which a file's have already.
  var rgb: OutputFrames {
    switch storage {
    case .memory(let frames): OutputFrames(frames.map(ImageTensor.rgb))
    case .file: self
    }
  }
}

/// Frames of one size as raw tensors in a temporary file, appended in order and read in any order,
/// from any thread. The file has no name from the moment it's open: the system frees it when the
/// last user lets go, or when the app quits or crashes.
final nonisolated class FrameFile: Sendable {
  enum Failure: LocalizedError {
    case wrongShape
    case noSpace(needed: Int64, disk: String?)
    case failed(Int32)

    var errorDescription: String? {
      switch self {
      case .wrongShape: "The upscaler made a frame of the wrong size."
      case .noSpace(let needed, let disk):
        "This needs about \(ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)) free\(disk.map { " on “\($0)”" } ?? " disk space") while it runs and saves. Free some, or use Export Video…, which needs much less."
      case .failed(let code): "The frames couldn't be kept on disk: \(String(cString: strerror(code)))."
      }
    }
  }

  let width: Int
  let height: Int
  private let descriptor: Int32
  private let written = Mutex(0)

  var count: Int { written.withLock { $0 } }

  private static func frameBytes(width: Int, height: Int) -> Int {
    width * height * 3 * MemoryLayout<FloatType>.size
  }

  private var frameBytes: Int { Self.frameBytes(width: width, height: height) }

  init(width: Int, height: Int, folder: URL = TemporaryFiles.folder(.exports)) throws {
    self.width = width
    self.height = height
    let path = folder.appending(path: UUID().uuidString).path
    descriptor = open(path, O_RDWR | O_CREAT | O_EXCL, 0o600)
    guard descriptor >= 0 else { throw Failure.failed(errno) }
    unlink(path)
  }

  deinit {
    if descriptor >= 0 { close(descriptor) }
  }

  /// The most a project's compressed copy of a frame takes of the frame's own bytes, for pictures
  /// of real scenes.
  static let projectShare = 0.7

  /// What upscaling `frames` frames takes: files of the source's and the result's in the temporary
  /// folder, and the project's copies of the result's, written while its file is still there.
  static func neededBytes(
    frames: Int, source: (width: Int, height: Int), result: (width: Int, height: Int)
  ) -> (temporary: Int64, project: Int64) {
    let made = frames * frameBytes(width: result.width, height: result.height)
    return (
      Int64(frames * frameBytes(width: source.width, height: source.height) + made), Int64(Double(made) * projectShare)
    )
  }

  /// A disk as the space check sees it; nil values for what the system can't tell.
  struct Disk {
    var id: String?
    var name: String?
    var available: Int64?

    init(id: String?, name: String? = nil, available: Int64?) {
      self.id = id
      self.name = name
      self.available = available
    }

    /// The one `url` is on.
    init(holding url: URL) {
      let values = try? url.resourceValues(
        forKeys: [.volumeUUIDStringKey, .volumeLocalizedNameKey, .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
      id = values?.volumeUUIDString
      name = values?.volumeLocalizedName
      // Disks other than the system's can report no room for important use.
      available = values?.volumeAvailableCapacityForImportantUsage.flatMap { $0 > 0 ? $0 : nil }
        ?? values?.volumeAvailableCapacity.map(Int64.init)
    }
  }

  /// Throws when a disk hasn't room for its part of `needed`, before hours of work that couldn't be
  /// saved.
  static func checkSpace(_ needed: (temporary: Int64, project: Int64), temporary: Disk, project: Disk) throws {
    func check(_ bytes: Int64, on disk: Disk) throws {
      if let available = disk.available, available < bytes { throw Failure.noSpace(needed: bytes, disk: disk.name) }
    }
    if temporary.id == project.id {
      try check(needed.temporary + needed.project, on: temporary)
    } else {
      try check(needed.temporary, on: temporary)
      try check(needed.project, on: project)
    }
  }

  /// Adds the next frame, `[1, height, width, 3]`.
  func append(_ tensor: Tensor<FloatType>) throws {
    let shape = tensor.shape
    guard shape.count == 4, shape[0] == 1, shape[1] == height, shape[2] == width, shape[3] == 3 else {
      throw Failure.wrongShape
    }
    try written.withLock { count in
      try tensor.withUnsafeBytes { bytes in
        guard bytes.count >= frameBytes else { throw Failure.wrongShape }
        var done = 0
        while done < frameBytes {
          let result = pwrite(descriptor, bytes.baseAddress! + done, frameBytes - done, off_t(count * frameBytes + done))
          if result < 0, errno == EINTR { continue }
          guard result > 0 else { throw Failure.failed(errno) }
          done += result
        }
      }
      count += 1
    }
  }

  /// Cuts the file short without counting it, as a disk that lost the rest would.
  func truncateForTests(frames: Int) {
    ftruncate(descriptor, off_t(frames * frameBytes))
  }

  func frame(_ index: Int) throws -> Tensor<FloatType> {
    precondition(index >= 0 && index < count)
    var tensor = Tensor<FloatType>(.CPU, .NHWC(1, height, width, 3))
    try tensor.withUnsafeMutableBytes { bytes in
      var done = 0
      while done < frameBytes {
        let result = pread(descriptor, bytes.baseAddress! + done, frameBytes - done, off_t(index * frameBytes + done))
        if result < 0, errno == EINTR { continue }
        guard result > 0 else { throw Failure.failed(result == 0 ? EIO : errno) }
        done += result
      }
    }
    return tensor
  }
}
