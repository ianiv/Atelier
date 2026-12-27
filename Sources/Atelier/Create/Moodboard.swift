import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
@preconcurrency import NNC
import SwiftUI
import Synchronization
import UniformTypeIdentifiers

/// One entry on the moodboard: a reference image, or (for MiniMax H3 Ref2VA) a clip from History
/// or an audio file. Weight 0 keeps an image on the board but leaves it out of the next run, as
/// the engine does; clips and audio files have no weight.
nonisolated struct MoodboardItem: Identifiable {
  enum Kind: Equatable, Sendable {
    case image
    /// A link to a History clip, by the project and its first frame's image tensor (as History
    /// keys items), not a copy: the run reads its frames from the project when it starts, as it
    /// does the canvas's reference clip.
    case clip(project: String, tensorId: Int64)
    /// An audio file Atelier keeps a copy of in the moodboard's folder.
    case audio(MoodboardAudio)
  }

  var id = UUID()
  /// The picture; for a clip its first frame, for audio its waveform (what the board and an
  /// entry's History tile show).
  var image: CGImage
  var weight: Float = 1
  var kind: Kind = .image
  /// The picture at its full size, when that holds more than `image`.
  var full: FullPicture?

  var isImage: Bool { kind == .image }
  var isClip: Bool { if case .clip = kind { true } else { false } }
}

/// An audio entry's file: Atelier's copy in the moodboard's folder (`Moodboard.mediaFolder`),
/// named for the entry, the name it was added under and its length.
nonisolated struct MoodboardAudio: Equatable, Sendable {
  var file: URL
  var name: String
  var duration: Double
}

/// One entry of the moodboard's `index.json`. Index files written before clips and audio have no
/// `kind`: their entries are images. Read from disk, so `decoded` checks it before use.
nonisolated struct MoodboardIndexEntry: Codable, Equatable {
  var id: UUID
  var weight: Float
  /// "clip" or "audio"; nil (or "image") for an image.
  var kind: String?
  /// A clip's project and first frame's image tensor.
  var project: String?
  var tensorId: Int64?
  /// An audio entry's file name in the folder (`<id>.<extension>`) and the name it was added under.
  var file: String?
  var name: String?
  /// An image's full-size copy, in the folder (`FullPicture.Record.fileName`).
  var full: FullPicture.Record?

  init(_ item: MoodboardItem) {
    id = item.id
    weight = item.weight
    switch item.kind {
    case .image:
      break
    case .clip(let project, let tensorId):
      kind = "clip"
      self.project = project
      self.tensorId = tensorId
    case .audio(let audio):
      kind = "audio"
      file = audio.file.lastPathComponent
      name = audio.name
    }
  }

  enum Decoded: Equatable {
    case image
    case clip(project: String, tensorId: Int64)
    /// The file's name in the moodboard folder, and the name it was added under.
    case audio(file: String, name: String)
  }

  /// What the entry is, or nil when it doesn't hold up: an unknown kind, a project name that
  /// can't be one, an image id that isn't one, or an audio file named anything but this entry's
  /// own `<id>.<extension>` (so an index can't point outside the folder or at another entry's file).
  var decoded: Decoded? {
    guard weight.isFinite else { return nil }
    switch kind {
    case nil, "image":
      return .image
    case "clip":
      guard let project, HistoryStore.isValidName(project), project.count <= 255, let tensorId, tensorId > 0 else { return nil }
      return .clip(project: project, tensorId: tensorId)
    case "audio":
      guard let file, let dot = file.lastIndex(of: "."), file[..<dot] == id.uuidString,
            Moodboard.isAudioExtension(String(file[file.index(after: dot)...]))
      else { return nil }
      let name = String((name ?? "").prefix(255))
      return .audio(file: file, name: name.isEmpty ? "Audio" : name)
    default:
      return nil
    }
  }
}

/// The moodboard, kept across launches as PNGs plus an index in
/// ~/Library/Application Support/Atelier/Moodboard/, with audio entries' files and large pictures'
/// full-size copies (`FullPicture`) beside them.
@MainActor
@Observable
final class Moodboard {
  private(set) var items: [MoodboardItem] = []
  /// Tells the user a change wasn't saved. Set by `CreateModel`, whose status bar shows it.
  @ObservationIgnored var reportFailure: ((String) -> Void)?
  /// Told of each change made on the board (add, insert, remove, clear, weight), so `CreateModel`
  /// can record it in History as a Moodboard entry. Not for `replace`, which brings a recorded
  /// board back.
  @ObservationIgnored var onChange: (() -> Void)?

  /// Reference images are scaled down to this long side: the engine resizes references to about
  /// the output's pixel count anyway, and full-size photos would bloat project files.
  nonisolated static let maxSide = 1536

  private static var folder: URL {
    URL.applicationSupportDirectory.appending(path: "Atelier/Moodboard", directoryHint: .isDirectory)
  }

  /// Where audio entries' files are kept: the board's folder, or for scripted runs and tests
  /// (which keep no session) a temporary one, so they leave the user's board alone.
  static var mediaFolder: URL {
    SessionState.isEnabled
      ? folder : URL.temporaryDirectory.appending(path: "Atelier-Automation-Moodboard", directoryHint: .isDirectory)
  }

  /// Writes the board to disk off the main actor (nil when sessions aren't kept: scripted runs
  /// and tests leave the user's board alone).
  @ObservationIgnored private let writer: MoodboardWriter?
  /// Saves the board again once its full-size copies are made.
  @ObservationIgnored private var fullSave: Task<Void, Never>?

  init() {
    guard SessionState.isEnabled else {
      writer = nil
      return
    }
    var loaded: [MoodboardItem] = []
    if let data = try? Data(contentsOf: Self.folder.appending(path: "index.json")),
       let entries = try? JSONDecoder().decode([MoodboardIndexEntry].self, from: data)
    {
      loaded = entries.compactMap { Self.item(for: $0, in: Self.folder) }
      // Only after reading the index: without it there's no telling which files are in use.
      Self.removeOrphans(in: Self.folder, keeping: Set(entries.map(\.id)), full: Set(entries.compactMap { $0.full?.digest }))
    }
    // The writer is made before the board is, so it reaches the board through this.
    let relay = FailureRelay()
    writer = MoodboardWriter(folder: Self.folder, onDisk: loaded.map(\.id)) { message in
      Task { @MainActor in relay.board?.reportFailure?(message) }
    }
    items = loaded
    relay.board = self
    // Quitting doesn't wait for a task: the writes still queued finish first, within the deadline
    // the quit handlers share.
    AppLifecycle.onWillTerminate { [weak self] in
      self?.writer?.flush(timeout: max(QuitDeadline.date.timeIntervalSinceNow, 0))
    }
    #if os(iOS)
      // iPadOS may end a suspended app with no will-terminate: the last change goes to disk as the
      // app goes to the background, while it still runs.
      AppLifecycle.onEnterBackground { [weak self] in self?.writer?.flush(timeout: MoodboardWriter.backgroundTimeout) }
    #endif
  }

  /// The item an index entry describes, its picture from `<id>.png` beside it; nil when the entry
  /// doesn't hold up or its files are gone or unreadable.
  nonisolated static func item(for entry: MoodboardIndexEntry, in folder: URL) -> MoodboardItem? {
    guard let decoded = entry.decoded,
          let image = ImageLoader.image(at: folder.appending(path: "\(entry.id).png"), maxSide: maxSide)
    else { return nil }
    let weight = min(max(entry.weight, 0), 1)
    switch decoded {
    case .image:
      return MoodboardItem(id: entry.id, image: image, weight: weight, full: entry.full.flatMap { FullPicture($0, in: folder) })
    case .clip(let project, let tensorId):
      return MoodboardItem(id: entry.id, image: image, kind: .clip(project: project, tensorId: tensorId))
    case .audio(let file, let name):
      let url = folder.appending(path: file)
      guard let audio = try? AVAudioFile(forReading: url) else { return nil }
      let duration = Double(audio.length) / audio.processingFormat.sampleRate
      return MoodboardItem(
        id: entry.id, image: image, kind: .audio(MoodboardAudio(file: url, name: name, duration: duration)))
    }
  }

  /// The board a failed write is reported to.
  private final class FailureRelay {
    weak var board: Moodboard?
  }

  /// Removes the files in `folder` that are no entry's (named for an id `ids` doesn't hold), such
  /// as ones a crash left behind, and audio files of entries the board let go: those stay through
  /// the session, so undo and a board brought back can still find them. So do full-size copies,
  /// kept when an entry names one of `digests`.
  static func removeOrphans(in folder: URL, keeping ids: Set<UUID>, full digests: Set<String> = []) {
    let fileManager = FileManager.default
    for file in (try? fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
      let name = file.deletingPathExtension().lastPathComponent
      let isOrphan = if let id = UUID(uuidString: name) {
        !ids.contains(id)
      } else if name.hasPrefix("full-") {
        FullPicture.isDigest(name.dropFirst(5)) && !digests.contains(String(name.dropFirst(5)))
      } else {
        false
      }
      if isOrphan { try? fileManager.removeItem(at: file) }
    }
  }

  /// An audio file extension an entry's copy may have: 1 to 8 letters and digits.
  nonisolated static func isAudioExtension(_ name: String) -> Bool {
    (1...8).contains(name.count) && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
  }

  /// Adds `image`, keeping its full-size copy when that holds more than the board's own: `full`
  /// when the caller made it from the file `image` came from.
  func add(_ image: CGImage, full: FullPicture? = nil) {
    items.append(Self.item(image, full: full))
    save()
    onChange?()
  }

  /// A new item for `image`, scaled down to the board's size.
  nonisolated static func item(_ image: CGImage, weight: Float = 1, full: FullPicture? = nil) -> MoodboardItem {
    MoodboardItem(image: ImageLoader.fitted(image, maxSide: maxSide), weight: weight, full: full ?? FullPicture(image))
  }

  /// Adds a link to the History clip `tensorId` of `project`, shown by `thumbnail` (its first
  /// frame), at `index` (the end by default; a drop's place among what it brought). A clip already
  /// on the board isn't added again. Returns the new item's id.
  @discardableResult
  func addClip(project: String, tensorId: Int64, thumbnail: CGImage, at index: Int? = nil) -> MoodboardItem.ID? {
    guard !items.contains(where: { $0.kind == .clip(project: project, tensorId: tensorId) }) else { return nil }
    let item = MoodboardItem(
      image: ImageLoader.fitted(thumbnail, maxSide: Self.maxSide), kind: .clip(project: project, tensorId: tensorId))
    items.insert(item, at: min(max(index ?? items.count, 0), items.count))
    save()
    onChange?()
    return item.id
  }

  /// Why an audio file wasn't added.
  enum AudioFailure: LocalizedError {
    /// Longer than an entry keeps in History (`Project.maximumEntryAudioSeconds`), far past what H3
    /// Ref2VA takes (15 s).
    case tooLong(name: String, seconds: Double)

    var errorDescription: String? {
      switch self {
      case .tooLong(let name, let seconds):
        "\(name) is \(Int(seconds.rounded())) s long: the moodboard takes audio files of up to \(Int(Project.maximumEntryAudioSeconds)) s (MiniMax H3 Ref2VA uses 2 to 15 s)."
      }
    }
  }

  /// Copies the audio file at `source` onto the board as an entry, named `name` (the file's own
  /// name by default). Read inside its security scope, once, as it's added (a file picked on
  /// iPad): the entry uses its own copy from then on. Read, copied and measured off the main
  /// actor. A file AVFoundation can't read, or longer than an entry keeps (`AudioFailure`), throws.
  func addAudio(_ source: URL, name: String? = nil) async throws {
    let folder = Self.mediaFolder
    let name = name ?? source.lastPathComponent
    let item = try await Task.detached { try Self.audioItem(copying: source, name: name, into: folder) }.value
    items.append(item)
    save()
    onChange?()
  }

  /// A new audio entry for a copy of `source` in `folder`.
  nonisolated static func audioItem(copying source: URL, name: String, into folder: URL) throws -> MoodboardItem {
    let access = source.startAccessingSecurityScopedResource()
    defer { if access { source.stopAccessingSecurityScopedResource() } }
    let file = try AVAudioFile(forReading: source)
    let seconds = Double(file.length) / file.processingFormat.sampleRate
    guard seconds <= Project.maximumEntryAudioSeconds else { throw AudioFailure.tooLong(name: name, seconds: seconds) }
    let id = UUID()
    let fileExtension = isAudioExtension(source.pathExtension) ? source.pathExtension : "wav"
    let target = folder.appending(path: "\(id.uuidString).\(fileExtension)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: source, to: target)
    guard let item = audioItem(id: id, file: target, name: name) else {
      try? FileManager.default.removeItem(at: target)
      throw CocoaError(.fileReadCorruptFile)
    }
    return item
  }

  /// The audio entry `id` for its copy `file` (in `mediaFolder`): its length, and its waveform as
  /// its picture. Nil when the file won't read.
  nonisolated static func audioItem(id: UUID = UUID(), file: URL, name: String) -> MoodboardItem? {
    guard let audio = try? AVAudioFile(forReading: file) else { return nil }
    let duration = Double(audio.length) / audio.processingFormat.sampleRate
    let image = waveformImage(AudioClip.waveform(of: audio, bins: 32)) ?? EntryThumbnail.blank()
    guard let image else { return nil }
    return MoodboardItem(id: id, image: image, kind: .audio(MoodboardAudio(file: file, name: name, duration: duration)))
  }

  /// Loudness `levels` (0 to 1) as grey bars on a clear square, the picture an audio entry shows
  /// on the board and in its History entry's tile.
  nonisolated static func waveformImage(_ levels: [Float]) -> CGImage? {
    let side = 256
    guard let context = CGContext(
      data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    context.setFillColor(CGColor(gray: 0.5, alpha: 0.25))
    context.fill(CGRect(x: 0, y: 0, width: side, height: side))
    context.setFillColor(CGColor(gray: 0.5, alpha: 1))
    let bars = max(levels.count, 1)
    let slot = Double(side) / Double(bars)
    for (index, level) in levels.enumerated() {
      let height = max(4, Double(level.isFinite ? min(max(level, 0), 1) : 0) * Double(side) * 0.7)
      let rect = CGRect(x: Double(index) * slot + slot * 0.2, y: (Double(side) - height) / 2, width: slot * 0.6, height: height)
      context.addPath(CGPath(roundedRect: rect, cornerWidth: slot * 0.3, cornerHeight: min(slot * 0.3, height / 2), transform: nil))
    }
    context.fillPath()
    return context.makeImage()
  }

  /// A copy of an audio entry's file for a queued job (`AudioClip`'s job copies), so removing the
  /// entry later doesn't change the job. Nil when it couldn't be copied.
  static func snapshot(_ audio: URL) -> URL? {
    let copy = AudioClip.newSnapshotFile(extension: audio.pathExtension)
    let failure = Log.attempt(Log.queue, "Copying a moodboard audio file for a job") {
      try FileManager.default.copyItem(at: audio, to: copy)
    }
    return failure == nil ? copy : nil
  }

  /// Relabels the clips linking to the project renamed from `old` to `name`, and saves the board.
  /// Not a change made on the board: History's entries name clips by tensor alone, so nothing is
  /// recorded. Whether any was relabelled.
  @discardableResult
  func renameProject(from old: String, to name: String) -> Bool {
    guard old != name else { return false }
    let relabeled = Self.relabeled(items, renames: [(old, name)])
    guard relabeled.map(\.kind) != items.map(\.kind) else { return false }
    items = relabeled
    save()
    return true
  }

  /// `items` with their clips' project names following `renames`, in the order they were made
  /// (a board kept from before them, such as an undo step's).
  nonisolated static func relabeled(_ items: [MoodboardItem], renames: some Sequence<(old: String, new: String)>) -> [MoodboardItem] {
    items.map { item in
      guard case .clip(var project, let tensorId) = item.kind else { return item }
      for rename in renames where rename.old == project { project = rename.new }
      var item = item
      item.kind = .clip(project: project, tensorId: tensorId)
      return item
    }
  }

  /// Where an entry goes on the board relative to what was there or added before it (a drop's
  /// videos, which join after their import, `CreateModel.importVideosToMoodboard`).
  nonisolated enum Anchor: Equatable, Sendable {
    /// After the item `id`; the front for nil.
    case after(UUID?)
    /// After the `index`-th video of the same import, or where that one would have gone.
    case afterVideo(Int)
  }

  /// The board index `anchor` puts an entry at: after its item when that's still on the board
  /// (the end when it's gone), after a video of the same import that was added, else where that
  /// one was anchored. `videos` is the id each video of the import was added as (nil for one that
  /// wasn't: failed, or already on the board), `anchors` theirs.
  nonisolated static func insertionIndex(for anchor: Anchor, board: [UUID], videos: [UUID?], anchors: [Anchor]) -> Int {
    var anchor = anchor
    // Each video anchors to an earlier one, so this ends; the bound only guards a bad list.
    for _ in 0...anchors.count {
      switch anchor {
      case .after(nil):
        return 0
      case .after(let id?):
        return board.firstIndex(of: id).map { $0 + 1 } ?? board.count
      case .afterVideo(let index):
        guard videos.indices.contains(index), anchors.indices.contains(index) else { return board.count }
        if let id = videos[index], let found = board.firstIndex(of: id) { return found + 1 }
        anchor = anchors[index]
      }
    }
    return board.count
  }

  /// Puts an image at `index` (the front, for MiniMax H3 FL2VA's last frame).
  func insert(_ image: CGImage, at index: Int) {
    let item = Self.item(image)
    items.insert(item, at: min(max(index, 0), items.count))
    save()
    onChange?()
  }

  func remove(_ id: MoodboardItem.ID) {
    guard items.contains(where: { $0.id == id }) else { return }
    items.removeAll { $0.id == id }
    save()
    onChange?()
  }

  func removeAll() {
    guard !items.isEmpty else { return }
    clear()
    onChange?()
  }

  private func clear() {
    items = []
    save()
  }

  /// An image's weight; clips and audio files have none.
  func setWeight(_ weight: Float, for id: MoodboardItem.ID) {
    guard let index = items.firstIndex(where: { $0.id == id }), items[index].isImage else { return }
    let weight = min(max(weight, 0), 1)
    guard items[index].weight != weight else { return }
    items[index].weight = weight
    save()
    onChange?()
  }

  /// Moves an image to `index`, its place on the board afterwards. The order is the order the
  /// images are sent in, so it's what a prompt's Picture numbers count.
  func move(_ id: MoodboardItem.ID, to index: Int) {
    guard let from = items.firstIndex(where: { $0.id == id }) else { return }
    let to = min(max(index, 0), items.count - 1)
    guard to != from else { return }
    items.insert(items.remove(at: from), at: to)
    save()
    onChange?()
  }

  /// Makes the board these items, in this order, as one change made on it (recorded like any
  /// other, unlike `replace`). The items keep their ids, so an image that stays isn't written
  /// again and undoing brings back the very items there were. False when that's the board
  /// already, and nothing was changed or recorded.
  @discardableResult
  func set(_ items: [MoodboardItem]) -> Bool {
    let items = items.map { item in
      var item = item
      item.weight = item.isImage ? min(max(item.weight, 0), 1) : 1
      return item
    }
    let unchanged = items.count == self.items.count
      && zip(items, self.items).allSatisfy { $0.id == $1.id && $0.weight == $1.weight && $0.image === $1.image && $0.kind == $1.kind }
    guard !unchanged else { return false }
    self.items = items
    save()
    onChange?()
    return true
  }

  /// Replaces the board with a recorded one (a History step's or entry's), without recording it
  /// again. Returns the new items' ids, in order.
  @discardableResult
  func replace(with references: [(image: CGImage, weight: Float)]) -> [MoodboardItem.ID] {
    replace(withItems: references.map { MoodboardItem(image: $0.image, weight: $0.weight) })
  }

  /// `replace` with whole items: clips and audio files too.
  @discardableResult
  func replace(withItems items: [MoodboardItem]) -> [MoodboardItem.ID] {
    self.items = items
    save()
    return items.map(\.id)
  }

  /// The images the next run sends: weight above zero, in order.
  var references: [GenerationEngine.Reference] {
    items.filter { $0.isImage && $0.weight > 0 }.map { .init(image: $0.image, weight: $0.weight, full: $0.full) }
  }

  /// Saves the board as it is now: the files are written in turn off the main actor
  /// (`MoodboardWriter`), so a click that brings a board back doesn't wait on PNG encoding. Full-size
  /// copies still being made are saved once they are.
  private func save() {
    guard let writer else { return }
    writer.save(items)
    fullSave?.cancel()
    let making = items.compactMap(\.full).filter { !$0.isDone }
    guard !making.isEmpty else { return }
    fullSave = Task { [weak self] in
      for full in making { _ = await full.stored() }
      guard let self, !Task.isCancelled else { return }
      writer.save(items)
    }
  }
}

/// Reads images from files and pasteboard data, applying EXIF orientation.
nonisolated enum ImageLoader {
  static func image(at url: URL, maxSide: Int? = nil) -> CGImage? {
    CGImageSourceCreateWithURL(url as CFURL, nil).flatMap { image(from: $0, maxSide: maxSide) }
  }

  static func image(from data: Data, maxSide: Int? = nil) -> CGImage? {
    CGImageSourceCreateWithData(data as CFData, nil).flatMap { image(from: $0, maxSide: maxSide) }
  }

  private static func image(from source: CGImageSource, maxSide: Int?) -> CGImage? {
    guard CGImageSourceGetCount(source) > 0 else { return nil }
    let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    let width = properties?[kCGImagePropertyPixelWidth] as? Int ?? 0
    let height = properties?[kCGImagePropertyPixelHeight] as? Int ?? 0
    let side = max(width, height)
    // The thumbnail API is the one that applies the orientation; at full size it's lossless.
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: min(side > 0 ? side : 16384, maxSide ?? .max),
    ]
    return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
  }

  /// `image` scaled down so its long side is at most `maxSide`.
  static func fitted(_ image: CGImage, maxSide: Int) -> CGImage {
    let side = max(image.width, image.height)
    guard side > maxSide else { return image }
    let scale = Double(maxSide) / Double(side)
    let width = max(Int((Double(image.width) * scale).rounded()), 1)
    let height = max(Int((Double(image.height) * scale).rounded()), 1)
    guard
      let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return image }
    context.interpolationQuality = .high
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    return context.makeImage() ?? image
  }
}

/// An image dropped from Finder, another app, or Atelier's own thumbnails (which export PNG).
nonisolated struct DroppedImage: Transferable {
  var image: CGImage
  /// Generation settings the file carries.
  var metadata: ImageMetadata.Embedded?

  static var transferRepresentation: some TransferRepresentation {
    FileRepresentation(importedContentType: .image) { received in
      guard let image = ImageLoader.image(at: received.file) else { throw ProjectError.badImage }
      return DroppedImage(image: image, metadata: ImageMetadata.embedded(at: received.file))
    }
    DataRepresentation(importedContentType: .image) { data in
      guard let image = ImageLoader.image(from: data) else { throw ProjectError.badImage }
      return DroppedImage(image: image, metadata: ImageMetadata.embedded(in: data))
    }
  }
}

/// What the canvas takes: an image goes on it, a video joins the project (`Media`).
///
/// Read from the item provider because a Transferable alone gets a file named for its type
/// ("MPEG-4 movie.mp4"); only the provider knows the video's name.
nonisolated enum CanvasDrop {
  case image(DroppedImage)
  /// A copy of the file, under the temporary exports, so nothing depends on the original; it's
  /// moved into the project's media folder.
  case video(URL, name: String)

  static let types: [UTType] = [.image, .movie]

  /// A video's file, copied as it arrives (a drop, a photo picked).
  struct Movie: Transferable {
    var file: URL

    static var transferRepresentation: some TransferRepresentation {
      FileRepresentation(importedContentType: .movie) { received in
        let copy = TemporaryFiles.newFile(in: .exports, extension: received.file.pathExtension)
        try FileManager.default.copyItem(at: received.file, to: copy)
        return Movie(file: copy)
      }
    }
  }

  /// What `provider` holds; nil when it's neither. An image comes first, so what offers both (a
  /// Live Photo) still lands as a picture.
  static func load(_ provider: NSItemProvider) async throws -> CanvasDrop? {
    if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
      return .image(try await load(DroppedImage.self, from: provider))
    }
    guard provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier) else { return nil }
    let movie = try await load(Movie.self, from: provider)
    // A file's address names it best; other apps may only suggest a name, with its extension or not.
    let address = try? await load(URL.self, from: provider)
    let name = (address?.isFileURL == true ? address?.lastPathComponent : provider.suggestedName) ?? "Video"
    let hasExtension = UTType(filenameExtension: (name as NSString).pathExtension)?.conforms(to: .movie) == true
    return .video(movie.file, name: hasExtension ? (name as NSString).deletingPathExtension : name)
  }

  private static func load<T: Transferable>(_ type: T.Type, from provider: NSItemProvider) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
      _ = provider.loadTransferable(type: type) { continuation.resume(with: $0) }
    }
  }
}

extension CanvasState {
  /// The canvas frame as the next Edit run sees it: `size` pixels with `image` placed by the
  /// canvas zoom and offset, transparent where it doesn't reach (the engine inpaints there).
  func render(_ image: CGImage, size: CGSize) -> CGImage? {
    Self.render(
      image,
      placement: CanvasPlacement(
        sourceSize: CGSize(width: image.width, height: image.height), frameSize: size, scale: scale, offset: offset))
  }

  /// `image` drawn where `placement` puts it, in a frame of its size, with its `detail` layers
  /// (`Project.detailLayers`, in its pixels) drawn over it at their own resolution, so a zoomed
  /// frame takes the detail an earlier zoomed refine kept rather than the image's coarser pixels.
  /// `paint` (`CanvasPaint`, in the image's pixels) goes over all of them, at the frame's own
  /// pixels and only on the image, as the canvas shows it.
  nonisolated static func render(
    _ image: CGImage, placement: CanvasPlacement, detail: [Project.DetailLayer] = [], paint: CanvasPaint? = nil,
    paintFade: CanvasPaint.Fade? = nil
  ) -> CGImage? {
    let width = Int(placement.frameSize.width), height = Int(placement.frameSize.height)
    guard width > 0, height > 0,
          let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    context.interpolationQuality = .high
    context.draw(image, in: placement.imageRectYUp)
    let zoom = placement.zoom
    for layer in detail {
      let rect = CGRect(
        x: placement.imageRect.minX + layer.rect.minX * zoom.x, y: placement.imageRect.minY + layer.rect.minY * zoom.y,
        width: layer.rect.width * zoom.x, height: layer.rect.height * zoom.y)
      context.draw(layer.image, in: CGRect(x: rect.minX, y: Double(height) - rect.maxY, width: rect.width, height: rect.height))
    }
    if let paint { drawPaint(paint, in: context, placement: placement, fade: paintFade) }
    return context.makeImage()
  }

  /// `frame` (rendered for `placement`) with `paint` drawn over it, as `render` draws it.
  nonisolated static func painting(_ frame: CGImage, with paint: CanvasPaint, placement: CanvasPlacement, fade: CanvasPaint.Fade? = nil)
    -> CGImage?
  {
    let width = frame.width, height = frame.height
    guard let context = CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    context.draw(frame, in: CGRect(x: 0, y: 0, width: width, height: height))
    drawPaint(paint, in: context, placement: placement, fade: fade)
    return context.makeImage()
  }

  /// The paint at the frame's pixels, only on the image.
  private nonisolated static func drawPaint(_ paint: CanvasPaint, in context: CGContext, placement: CanvasPlacement, fade: CanvasPaint.Fade?) {
    let width = context.width, height = context.height
    guard let layer = paint.layer(width: width, height: height, scale: placement.zoom, origin: placement.imageRect.origin, fade: fade)
    else { return }
    context.saveGState()
    context.clip(to: placement.imageRectYUp)
    context.draw(layer, in: CGRect(x: 0, y: 0, width: width, height: height))
    context.restoreGState()
  }
}

/// What the moodboard column takes from a drop or a paste of files beyond images: H3 Ref2VA's
/// reference videos (a History clip by link, or a video file, brought into the project) and audio
/// files. An image comes first, so what offers both (a Live Photo) still lands as a picture.
nonisolated enum MoodboardDrop {
  case clip(HistoryClipLink)
  case image(DroppedImage)
  /// A copy of the video, under the temporary exports, moved into the project.
  case video(URL, name: String)
  /// A copy of the audio file, under the temporary exports, copied onto the board and removed.
  case audio(URL, name: String)

  static let types: [UTType] = [HistoryClipLink.type, .image, .movie, .audio]

  /// An audio file's copy, as it arrives.
  struct Audio: Transferable {
    var file: URL

    static var transferRepresentation: some TransferRepresentation {
      FileRepresentation(importedContentType: .audio) { received in
        let copy = TemporaryFiles.newFile(in: .exports, extension: received.file.pathExtension)
        try FileManager.default.copyItem(at: received.file, to: copy)
        return Audio(file: copy)
      }
    }
  }

  /// What `provider` holds; nil when it's none of these.
  static func load(_ provider: NSItemProvider) async throws -> MoodboardDrop? {
    if let link = await HistoryClipLink.load(from: provider) { return .clip(link) }
    switch try await CanvasDrop.load(provider) {
    case .image(let image): return .image(image)
    case .video(let url, let name): return .video(url, name: name)
    case nil: break
    }
    guard provider.hasItemConformingToTypeIdentifier(UTType.audio.identifier) else { return nil }
    let audio: Audio = try await withCheckedThrowingContinuation { continuation in
      _ = provider.loadTransferable(type: Audio.self) { continuation.resume(with: $0) }
    }
    return .audio(audio.file, name: provider.suggestedName ?? audio.file.lastPathComponent)
  }
}

/// The moodboard column along the canvas's right edge: reference images with their weights, and
/// for MiniMax H3 Ref2VA reference videos and audio files too, each badged with its label.
struct MoodboardColumn: View {
  @Environment(CreateModel.self) private var model
  @Environment(FileDialogs.self) private var fileDialogs
  @Binding var shown: Bool
  @State private var isTargeted = false

  private static let thumbnail: CGFloat = 72

  /// What the column holds for the selected model: H3 FL2VA takes the last frame from it (the
  /// first and last with an empty canvas), H3 Ref2VA numbered pictures.
  private var title: String {
    let video = model.videoModel
    if video?.takesLastFrame == true { return model.framesFromMoodboard ? "First & Last Frame" : "Last Frame" }
    if video?.takesReferences == true { return "References" }
    return "Moodboard"
  }

  /// The column's help: for H3 Ref2VA, the labels in the order the model sees them.
  private var titleHelp: String {
    guard let roles = model.ref2vaRoles else { return "Reference images for the next run" }
    let labels = roles.summary
    return "References in the order MiniMax H3 Ref2VA sees them, which is what the prompt's labels count: the canvas, the moodboard top to bottom, then the Audio box. A clip's sound counts as audio when Use Clip's Sound is on.\nLabels: \(labels.isEmpty ? "none yet" : labels)"
  }

  var body: some View {
    let moodboard = model.moodboard
    let video = model.videoModel
    let roles = model.ref2vaRoles
    let takesMedia = model.takesBoardMedia
    VStack(spacing: 8) {
      HStack(spacing: 4) {
        if shown {
          Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            .help(titleHelp)
          Spacer(minLength: 0)
          Menu("Add References", systemImage: "plus") {
            Button("Add Images…") { model.imageImport = .moodboard }
            Button("Add from Photos…") { model.photosImport = .moodboard }
            Divider()
            // MiniMax H3 Ref2VA's: kept in the menu for every model, off for the others.
            Button("Add Videos…") { chooseVideos() }
              .disabled(!takesMedia)
            Button("Add Audio…") { chooseAudio() }
              .disabled(!takesMedia)
          }
          .menuIndicator(.hidden)
          .fixedSize()
          .help(takesMedia ? "Add reference images, videos or audio files" : "Add reference images")
          MoodboardPasteButton()
        }
        Button(shown ? "Hide Moodboard" : "Show Moodboard", systemImage: "square.stack") {
          shown.toggle()
        }
        .help(shown ? "Hide the moodboard" : "Show the moodboard (\(moodboard.items.count))")
      }
      .labelStyle(.iconOnly)
      .buttonStyle(.borderless)
      if shown {
        if video?.takesAudio == true {
          AudioClipChip(width: Self.thumbnail)
          Divider()
        }
        if moodboard.items.isEmpty {
          Text(
            video?.takesLastFrame == true
              ? (model.framesFromMoodboard ? "Drop the first and last frames here" : "Drop the last frame here")
              : takesMedia ? "Drop images, videos or audio here" : "Drop reference images here")
            .font(.caption)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(width: Self.thumbnail, height: Self.thumbnail * 1.5)
            .overlay(
              RoundedRectangle(cornerRadius: 6)
                .strokeBorder(.tertiary, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
        } else {
          let items = VStack(spacing: 10) {
            ForEach(Array(moodboard.items.enumerated()), id: \.element.id) { index, item in
              MoodboardThumbnail(
                item: item, size: Self.thumbnail, role: role(of: item, at: index, roles: roles),
                isUsed: isUsed(item, at: index))
            }
          }
          let scrolling = ScrollView { items }.scrollIndicators(.never)
          Group {
            #if os(macOS)
              scrolling
            #else
              // As tall as its items; a ScrollView alone takes all the height there is.
              ViewThatFits(in: .vertical) {
                items
                scrolling
              }
            #endif
          }
          .frame(width: Self.thumbnail)
        }
        if !model.usesReferences {
          Text("Not used by this model")
            .font(.caption2)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(width: Self.thumbnail)
        } else if !takesMedia, moodboard.items.contains(where: { !$0.isImage }) {
          // Videos and audio stay on the board for when H3 Ref2VA is chosen again.
          Text("Videos and audio: Ref2VA only")
            .font(.caption2)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(width: Self.thumbnail)
        }
      }
    }
    .padding(8)
    .fixedSize(horizontal: true, vertical: false)
    .glassEffect(.regular, in: .rect(cornerRadius: 12))
    .overlay {
      if isTargeted {
        RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor, lineWidth: 2)
      }
    }
    .onDrop(of: MoodboardDrop.types, isTargeted: $isTargeted) { providers in
      drop(providers)
    }
  }

  /// Takes what's dropped, in order: images go on the board; for H3 Ref2VA a History clip goes on
  /// as a link, a video file is brought into the project first, and an audio file is copied in.
  /// Other models leave videos and audio out, with a note (`CreateModel.boardMediaNote`).
  private func drop(_ providers: [NSItemProvider]) -> Bool {
    guard !providers.isEmpty else { return false }
    shown = true
    Task {
      // Videos come in last (each is brought into the project first): each is anchored after
      // whatever came before it in the drop, so the board follows the drop's order however the
      // imports go.
      var videos: [(url: URL, name: String, moving: Bool, anchor: Moodboard.Anchor?)] = []
      var previous = Moodboard.Anchor.after(model.moodboard.items.last?.id)
      var failed = 0
      for provider in providers {
        switch try? await MoodboardDrop.load(provider) {
        case .clip(let link):
          if let id = await model.addClipToMoodboard(project: link.project, tensorId: link.tensorId) { previous = .after(id) }
        case .image(let image):
          model.moodboard.add(image.image)
          let added = model.moodboard.items.last
          previous = .after(added?.id)
          // One large picture at a time, however many are dropped.
          _ = await added?.full?.stored()
        case .video(let url, let name):
          videos.append((url, name, true, previous))
          previous = .afterVideo(videos.count - 1)
        case .audio(let url, let name):
          if await model.addAudioToMoodboard([(url, name)]) > 0 { previous = .after(model.moodboard.items.last?.id) }
          try? FileManager.default.removeItem(at: url)
        case nil:
          failed += 1
        }
      }
      model.importVideosToMoodboard(videos)
      if failed > 0 { model.errorMessage = failed == 1 ? "Couldn't add one dropped item." : "Couldn't add \(failed) dropped items." }
    }
    return true
  }

  private func chooseVideos() {
    fileDialogs.open = FileDialogs.Open(types: [.movie], multiple: true) { urls in
      model.importVideosToMoodboard(urls.map { ($0, $0.deletingPathExtension().lastPathComponent, false, nil) })
    }
  }

  private func chooseAudio() {
    fileDialogs.open = FileDialogs.Open(types: [.audio], multiple: true) { urls in Task { await model.addAudioToMoodboard(urls) } }
  }

  /// Whether the next run takes `item`: an image with a weight, for any model that takes
  /// references; a video or audio file only for H3 Ref2VA, and a video only from this project.
  private func isUsed(_ item: MoodboardItem, at index: Int) -> Bool {
    guard model.usesReferences else { return false }
    if item.isImage { return item.weight > 0 }
    let slots = model.ref2vaBoardSlots
    guard slots.indices.contains(index), case .sent = slots[index] else { return false }
    return true
  }

  /// How the selected video model reads an entry: H3 FL2VA's last frame is the first image it gets
  /// (with an empty canvas, the first two are the first and last frames); H3 Ref2VA numbers its
  /// references in request order (`Ref2VAReferences.roles`: "Picture 1", "Audio 2 · Video 2",
  /// "Audio 3", or why one is left out). Videos and audio files are only H3 Ref2VA's.
  private func role(of item: MoodboardItem, at index: Int, roles: Ref2VAReferences.Roles?) -> String? {
    if let roles { return roles.board.indices.contains(index) ? roles.board[index] : nil }
    guard item.isImage else { return "Not used" }
    guard let video = model.videoModel else { return nil }
    let sent = model.moodboard.items.filter { $0.isImage && $0.weight > 0 }
    guard let index = sent.firstIndex(where: { $0.id == item.id }) else { return nil }
    if video.takesLastFrame {
      let roles = model.framesFromMoodboard ? ["First frame", "Last frame"] : ["Last frame"]
      return roles.indices.contains(index) ? roles[index] : "Not used"
    }
    return nil
  }
}

private struct MoodboardThumbnail: View {
  @Environment(CreateModel.self) private var model
  let item: MoodboardItem
  let size: CGFloat
  /// What the selected video model makes of it, e.g. "Picture 2", "Audio 2 · Video 2".
  var role: String?
  /// Whether the next run takes it.
  var isUsed: Bool
  @State private var hovering = false
  @State private var editing = false

  /// Puts the weight popover over the canvas, away from the window's edge: the Mac names the side
  /// it opens on, iPad the side of the popover its arrow is on.
  #if os(macOS)
    private static let popoverEdge = Edge.leading
  #else
    private static let popoverEdge = Edge.trailing
  #endif

  private var kindLabel: String {
    switch item.kind {
    case .image: "Moodboard image"
    case .clip: "Moodboard video"
    case .audio(let audio): "Moodboard audio, \(audio.name)"
    }
  }

  private var help: String {
    switch item.kind {
    case .image:
      return "Click to set its weight. 0% leaves it out of the next image."
    case .clip:
      return "A video of this project, a reference video for MiniMax H3 Ref2VA, read from its start when the run starts. With Use Clip's Sound on, its sound is a reference too."
    case .audio(let audio):
      return "\(audio.name), \(Duration.seconds(audio.duration).formatted(.time(pattern: .minuteSecond))): an audio reference for MiniMax H3 Ref2VA."
    }
  }

  var body: some View {
    let moodboard = model.moodboard
    VStack(spacing: 2) {
      Image(decorative: item.image, scale: 1)
        .resizable()
        .scaledToFill()
        .frame(width: size, height: size)
        .clipShape(.rect(cornerRadius: 6))
        .opacity((item.isImage ? item.weight > 0 : isUsed) ? 1 : 0.35)
        .overlay(alignment: .bottomLeading) {
          if !item.isImage {
            Image(systemName: item.isClip ? "film" : "waveform")
              .font(.caption2.weight(.semibold))
              .padding(3)
              .background(.black.opacity(0.6), in: .rect(cornerRadius: 4))
              .foregroundStyle(.white)
              .padding(3)
              .accessibilityHidden(true)
          }
        }
        .overlay(alignment: .topTrailing) {
          if hovering {
            Button("Remove", systemImage: "xmark.circle.fill") { moodboard.remove(item.id) }
              .labelStyle(.iconOnly)
              .buttonStyle(.plain)
              .symbolRenderingMode(.palette)
              .foregroundStyle(.white, .black.opacity(0.6))
              .padding(3)
              .help("Remove from the moodboard")
          }
        }
        .contentShape(.rect)
        .onTapGesture { if item.isImage { editing = true } }
        .onHover { hovering = $0 }
        .accessibleButton(
          kindLabel,
          value: [role, item.isImage ? Double(item.weight).formatted(.percent.precision(.fractionLength(0))) : nil]
            .compactMap(\.self).joined(separator: ", ")
        ) {
          if item.isImage { editing = true }
        }
        // The Remove button above only appears on hover.
        .accessibilityActions {
          Button("Remove") { moodboard.remove(item.id) }
        }
      Text(caption)
        .font(.caption2)
        .monospacedDigit()
        .foregroundStyle(.secondary)
        .lineLimit(2)
        .multilineTextAlignment(.center)
        .frame(width: size)
    }
    .help(help)
    .popover(isPresented: $editing, arrowEdge: Self.popoverEdge) {
      MoodboardWeightEditor(item: item)
    }
    .debugPresents(item.id == moodboard.items.first?.id ? "moodboardWeight" : "", $editing)
    .contextMenu {
      switch item.kind {
      case .image:
        Button("Show on Canvas") { model.setCanvasImage(item.image, filling: true) }
      case .clip(let project, let tensorId):
        let clip = project == model.history.project.name ? model.history.item(tensorId: tensorId) : nil
        Button("Show on Canvas") { if let clip { model.show(clip) } }
          .disabled(clip == nil)
      case .audio:
        Button("Show on Canvas") {}
          .disabled(true)
      }
      Button("Remove") { moodboard.remove(item.id) }
      Divider()
      Button("Clear Moodboard") { moodboard.removeAll() }
    }
  }

  /// The label under it: its role and, for an image, its weight; an audio file's name.
  private var caption: String {
    switch item.kind {
    case .image:
      return [role, Double(item.weight).formatted(.percent.precision(.fractionLength(0)))].compactMap(\.self).joined(separator: " · ")
    case .clip:
      return role ?? "Video"
    case .audio(let audio):
      return [role ?? "Audio", audio.name].joined(separator: "\n")
    }
  }
}

private struct MoodboardWeightEditor: View {
  @Environment(CreateModel.self) private var model
  let item: MoodboardItem

  var body: some View {
    let moodboard = model.moodboard
    let weight = Binding(
      get: { Double(moodboard.items.first { $0.id == item.id }?.weight ?? item.weight) },
      set: { moodboard.setWeight(Float($0), for: item.id) })
    VStack(alignment: .leading, spacing: 10) {
      Image(decorative: item.image, scale: 1)
        .resizable()
        .scaledToFit()
        .frame(maxWidth: 260, maxHeight: 260)
        .clipShape(.rect(cornerRadius: 6))
      HStack {
        Text("Weight")
        Slider(value: weight, in: 0...1)
          .frame(width: 140)
        TextField("Weight", value: weight, format: .percent.precision(.fractionLength(0)))
          .labelsHidden()
          .multilineTextAlignment(.trailing)
          .frame(width: 52)
      }
      Text("0% leaves the image out. For edit models such as FLUX.2 and Kontext, any weight above 0% counts the same.")
        .font(.caption)
        .foregroundStyle(.secondary)
        .frame(width: 260, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }
    .padding()
  }
}

/// Writes the moodboard's files in order on a queue of its own: each entry's PNG once (an item's
/// image never changes, so one already on disk is kept; a clip's is its first frame, an audio
/// file's its waveform), and the full-size copies that are ready (`FullPicture`), then
/// `index.json`, then removes the PNGs the board no longer has, so the index only ever names
/// images that are there. A save made while a later one waits is skipped: the later one writes
/// the whole board.
final nonisolated class MoodboardWriter: @unchecked Sendable {
  /// How long going to the background waits for the writes still queued.
  static let backgroundTimeout: TimeInterval = 1

  private let folder: URL
  private let queue = DispatchQueue(label: "Atelier.MoodboardWriter", qos: .utility)
  private let pending = DispatchGroup()
  /// The newest save handed over; an older one still waiting is skipped.
  private let latest = Mutex(0)
  /// The PNGs on disk, by item: only touched on `queue`.
  private var onDisk: Set<UUID>
  /// Told of a write that failed, from `queue`.
  private let onFailure: (@Sendable (String) -> Void)?

  private struct Board: @unchecked Sendable {
    var items: [(entry: MoodboardIndexEntry, image: CGImage, full: FullPicture?)]
  }

  init(folder: URL, onDisk: [UUID] = [], onFailure: (@Sendable (String) -> Void)? = nil) {
    self.folder = folder
    self.onDisk = Set(onDisk)
    self.onFailure = onFailure
  }

  /// Queues writing `items` as the board.
  func save(_ items: [MoodboardItem]) {
    let board = Board(items: items.map { (MoodboardIndexEntry($0), $0.image, $0.full) })
    let generation = latest.withLock { value -> Int in
      value += 1
      return value
    }
    pending.enter()
    queue.async { [self] in
      defer { pending.leave() }
      guard latest.withLock({ $0 }) == generation else { return }
      write(board)
    }
  }

  /// Waits up to `timeout` for the saves queued so far; whether they all finished.
  @discardableResult
  func flush(timeout: TimeInterval) -> Bool {
    pending.wait(timeout: .now() + timeout) == .success
  }

  private func write(_ board: Board) {
    let fileManager = FileManager.default
    try? fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
    var failure: Error?
    for item in board.items where !onDisk.contains(item.entry.id) {
      let file = folder.appending(path: "\(item.entry.id).png")
      if fileManager.fileExists(atPath: file.path) {
        onDisk.insert(item.entry.id)
        continue
      }
      guard let png = ImageTensor.png(item.image) else { continue }
      if let error = Log.attempt(Log.create, "Saving a moodboard image", { try png.write(to: file, options: .atomic) }) {
        failure = error
      } else {
        onDisk.insert(item.entry.id)
      }
    }
    // The index names only images on disk, so it never points at a file that isn't there.
    let entries = board.items.filter { onDisk.contains($0.entry.id) }.map { item in
      var entry = item.entry
      if let full = item.full, let record = full.record {
        let file = folder.appending(path: record.fileName)
        if fileManager.fileExists(atPath: file.path) {
          entry.full = record
        } else if let stored = full.ready {
          let error = Log.attempt(Log.create, "Saving a moodboard image's full-size copy") { try stored.png.write(to: file, options: .atomic) }
          if let error { failure = error } else { entry.full = record }
        }
      }
      return entry
    }
    if let data = try? JSONEncoder().encode(entries) {
      failure = Log.attempt(Log.create, "Saving the moodboard") {
        try data.write(to: folder.appending(path: "index.json"), options: .atomic)
      } ?? failure
    }
    // Then the images the board let go, once the index no longer names them. An audio entry's
    // file and full-size copies stay until the next launch (`Moodboard.removeOrphans`), for undo.
    if failure == nil {
      let kept = Set(board.items.map(\.entry.id))
      for id in onDisk.subtracting(kept) {
        try? fileManager.removeItem(at: folder.appending(path: "\(id).png"))
        onDisk.remove(id)
      }
    }
    if let failure {
      onFailure?("Couldn't save the moodboard, so it may not be here next time: \(failure.localizedDescription)")
    }
  }
}

/// A moodboard audio file's sound as an input entry keeps it in its project
/// (`ProjectMapping.MoodboardMediaRecord`), and back.
nonisolated enum EntryAudio {
  /// PCM in [channels, samples] order at the file's own rate: one or two channels (a file with
  /// more keeps its first two, as a WAV of it would play them). Nil when it won't read, or is
  /// longer than an entry keeps (`Project.maximumEntryAudioSeconds`).
  static func samples(of url: URL) -> (samples: Tensor<Float>, sampleRate: Int)? {
    guard let file = try? AVAudioFile(forReading: url) else { return nil }
    let format = file.processingFormat
    let rate = format.sampleRate
    guard rate.isFinite, rate >= 1_000, rate <= 768_000, file.length > 0,
          Double(file.length) / rate <= Project.maximumEntryAudioSeconds,
          let buffer = AudioClip.readAll(file), let data = buffer.floatChannelData
    else { return nil }
    let channels = min(Int(format.channelCount), 2)
    let count = Int(buffer.frameLength)
    guard channels > 0 else { return nil }
    var samples = Tensor<Float>(.CPU, .WC(channels, count))
    samples.withUnsafeMutableBytes { raw in
      let floats = raw.bindMemory(to: Float.self)
      for channel in 0..<channels {
        floats.baseAddress!.advanced(by: channel * count).update(from: data[channel], count: count)
      }
    }
    return (samples, Int(rate.rounded()))
  }

  /// Writes an entry's sound as a WAV file the moodboard keeps as an audio entry's copy.
  static func write(_ samples: Tensor<Float>, sampleRate: Int, to url: URL) throws {
    try AudioClip.writeWAV(samples, sampleRate: sampleRate, to: url)
  }
}
