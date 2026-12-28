import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import Synchronization

/// A moodboard picture at the size it came in, kept beside the `Moodboard.maxSide` copy the model
/// gets, for Keep Unchanged Pixels to put back from: an image larger than that copy has nothing
/// else as sharp to take its pixels from, and only this keeps the picture's transparency. It never
/// goes to the engine or a server.
///
/// It's a PNG in 8-bit sRGB, named by its digest wherever it's kept (the moodboard's folder, a
/// project, a queued job), so the same picture is kept once. Made or read in the background, one
/// at a time: a picture's pixels at full size are large.
final nonisolated class FullPicture: Sendable {
  /// The encoded picture.
  struct Stored: Sendable {
    var png: Data
    var record: Record
  }

  /// What a file keeps of one: what it's named by, and its size, checked before it's decoded.
  struct Record: Codable, Hashable, Sendable {
    /// The PNG's SHA-256, as lowercase hex.
    var digest: String
    var width: Int
    var height: Int

    init(digest: String, width: Int, height: Int) {
      self.digest = digest
      self.width = width
      self.height = height
    }

    private enum CodingKeys: String, CodingKey { case digest, width, height }

    /// Read from disk: one that can't be read is one that doesn't hold up (`validated`), so it
    /// never costs what it's written in.
    init(from decoder: Decoder) {
      let c = try? decoder.container(keyedBy: CodingKeys.self)
      digest = (try? c?.decode(String.self, forKey: .digest)) ?? ""
      width = (try? c?.decode(Int.self, forKey: .width)) ?? 0
      height = (try? c?.decode(Int.self, forKey: .height)) ?? 0
    }

    /// This record, when it names a digest and a size a picture can have.
    var validated: Record? {
      let sides = 1...FullPicture.maxSide
      guard FullPicture.isDigest(digest), sides.contains(width), sides.contains(height) else { return nil }
      return self
    }

    var fileName: String { "full-\(digest).png" }
  }

  /// The longest side kept, which is the longest an image can be made.
  static let maxSide = SizePreset.largeMaxSide
  /// The most bytes one is written or read with: a picture of `maxSide` a side, uncompressed.
  static let maximumBytes = 512 * 1024 * 1024

  /// The picture's record as far as it's known: before it's read, what the file naming it says;
  /// nil while it's being made, and once it couldn't be made or read.
  var record: Record? {
    outcome.withLock { state in
      switch state {
      case .pending: declared
      case .done(let stored): stored?.record
      }
    }
  }

  /// The picture, when it's already made or read.
  var ready: Stored? {
    outcome.withLock { if case .done(let stored) = $0 { stored } else { nil } }
  }

  /// Whether there's nothing left to wait for.
  var isDone: Bool {
    outcome.withLock { if case .done = $0 { true } else { false } }
  }

  /// The picture once it's made or read; nil when it couldn't be, or it turned out to hold nothing
  /// the smaller copy doesn't.
  func stored() async -> Stored? { await task.value }

  private enum State: Sendable {
    case pending
    case done(Stored?)
  }

  private final class Outcome: Sendable {
    let state = Mutex(State.pending)
    func withLock<T: Sendable>(_ body: (State) -> T) -> T { state.withLock { body($0) } }
  }

  private let declared: Record?
  private let outcome: Outcome
  private let task: Task<Stored?, Never>

  /// The picture `record` names, read by `loading`.
  init(_ record: Record?, loading: @escaping @Sendable () async -> Stored?) {
    let outcome = Outcome()
    declared = record
    self.outcome = outcome
    task = Task.detached(priority: .utility) {
      let stored = await loading()
      outcome.state.withLock { $0 = .done(stored) }
      return stored
    }
  }

  /// One already made.
  init(_ stored: Stored) {
    declared = stored.record
    outcome = Outcome()
    outcome.state.withLock { $0 = .done(stored) }
    task = Task { stored }
  }

  /// `image`'s full-size copy; nil when the moodboard's own copy is as good. `source`, the file's
  /// data it was read from, is read again when its turn comes, and nothing waiting for one may hold
  /// on to `image`: decoded, a large picture takes four bytes or more a pixel.
  convenience init?(_ image: CGImage, source: Data? = nil) {
    guard Self.isWorthKeeping(width: image.width, height: image.height, hasAlpha: Self.hasAlpha(image)) else { return nil }
    if let source {
      self.init(nil) { await Self.inTurn { ImageLoader.image(from: source).flatMap(Self.encoded) } }
    } else {
      self.init(nil) { await Self.inTurn { Self.encoded(image) } }
    }
  }

  /// The full-size copy of the image `source`, a file's data, holds; nil when the moodboard's own
  /// copy is as good.
  convenience init?(source: Data) {
    guard let file = CGImageSourceCreateWithData(source as CFData, nil),
          let properties = CGImageSourceCopyPropertiesAtIndex(file, 0, nil) as? [CFString: Any],
          let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
          Self.isWorthKeeping(width: width, height: height, hasAlpha: properties[kCGImagePropertyHasAlpha] as? Bool ?? false)
    else { return nil }
    self.init(nil) { await Self.inTurn { ImageLoader.image(from: source).flatMap(Self.encoded) } }
  }

  /// The picture `record` names in `folder`; nil when its file isn't there.
  convenience init?(_ record: Record, in folder: URL) {
    self.init(record, file: folder.appending(path: record.fileName))
  }

  /// The picture `record` names, in `file`; nil when the file isn't there.
  convenience init?(_ record: Record, file: URL) {
    guard let record = record.validated,
          let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= Self.maximumBytes,
          let png = try? Data(contentsOf: file, options: .alwaysMapped)
    else { return nil }
    self.init(record) { await Self.inTurn { Self.validated(png, record) } }
  }

  /// The picture's pixels, decoded.
  static func image(_ stored: Stored) -> CGImage? {
    guard let source = CGImageSourceCreateWithData(stored.png as CFData, nil), size(of: source) == (stored.record.width, stored.record.height)
    else { return nil }
    return CGImageSourceCreateImageAtIndex(source, 0, nil)
  }

  /// `png` as the picture `record` names, when its size and digest are the record's.
  static func validated(_ png: Data, _ record: Record) -> Stored? {
    guard let record = record.validated, png.count <= maximumBytes, let source = CGImageSourceCreateWithData(png as CFData, nil),
          size(of: source) == (record.width, record.height), digest(of: png) == record.digest
    else { return nil }
    return Stored(png: png, record: record)
  }

  /// `image` as it's kept; nil when it's no larger than the moodboard's copy and opaque, or can't
  /// be encoded.
  static func encoded(_ image: CGImage) -> Stored? {
    let image = ImageLoader.fitted(image, maxSide: maxSide)
    let width = image.width, height = image.height
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    guard let context = CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), let pixels = context.data
    else { return nil }
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    let bytes = pixels.assumingMemoryBound(to: UInt8.self)
    let isOpaque = !stride(from: 3, to: width * height * 4, by: 4).contains { bytes[$0] != 255 }
    guard isWorthKeeping(width: width, height: height, hasAlpha: !isOpaque), let drawn = context.makeImage() else { return nil }
    // Without its alpha channel, an opaque picture's file has none.
    let opaque = !isOpaque ? nil : drawn.dataProvider.flatMap {
      CGImage(
        width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: drawn.bytesPerRow, space: space,
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: $0, decode: nil,
        shouldInterpolate: true, intent: .defaultIntent)
    }
    guard let png = ImageTensor.png(opaque ?? drawn), png.count <= maximumBytes else { return nil }
    return Stored(png: mapped(png), record: Record(digest: digest(of: png), width: width, height: height))
  }

  /// `png` read back from a file already removed, so it takes memory only while it's used; `png`
  /// itself when it can't be written.
  static func mapped(_ png: Data) -> Data {
    let file = TemporaryFiles.newFile(in: .exports, extension: "png")
    defer { try? FileManager.default.removeItem(at: file) }
    guard (try? png.write(to: file)) != nil, let mapped = try? Data(contentsOf: file, options: .alwaysMapped), mapped.count == png.count
    else { return png }
    return mapped
  }

  static func isDigest(_ text: some StringProtocol) -> Bool {
    text.utf8.count == 64 && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }

  private static func digest(of png: Data) -> String {
    SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined()
  }

  private static func isWorthKeeping(width: Int, height: Int, hasAlpha: Bool) -> Bool {
    max(width, height) > Moodboard.maxSide || hasAlpha
  }

  private static func hasAlpha(_ image: CGImage) -> Bool {
    switch image.alphaInfo {
    case .none, .noneSkipFirst, .noneSkipLast: false
    default: true
    }
  }

  private static func size(of source: CGImageSource) -> (Int, Int) {
    let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    return (properties?[kCGImagePropertyPixelWidth] as? Int ?? 0, properties?[kCGImagePropertyPixelHeight] as? Int ?? 0)
  }

  private static let queue = DispatchQueue(label: "Atelier.FullPicture", qos: .userInitiated)

  /// `body` once the pictures before it are done.
  private static func inTurn(_ body: @escaping @Sendable () -> Stored?) async -> Stored? {
    await withCheckedContinuation { continuation in
      queue.async { continuation.resume(returning: autoreleasepool(invoking: body)) }
    }
  }
}
