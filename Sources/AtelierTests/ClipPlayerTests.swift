@testable import Atelier
import CoreGraphics
import Foundation
import Testing

/// Which frames a clip's playback decodes around its playhead (`ClipPrefetch`).
@Suite(.tags(.smoke))
struct ClipPlayerTests {
  @Test func leadIsOneReadOfFramesWhilePlaying() {
    #expect(ClipPrefetch.lead(averageDecode: 0.145, framesPerSecond: 24, playing: true, lookahead: 24, count: 294) == 4)
    #expect(ClipPrefetch.lead(averageDecode: 0.145, framesPerSecond: 24, playing: false, lookahead: 24, count: 294) == 0)
    #expect(ClipPrefetch.lead(averageDecode: nil, framesPerSecond: 24, playing: true, lookahead: 24, count: 294) == 0)
    #expect(ClipPrefetch.lead(averageDecode: .nan, framesPerSecond: 24, playing: true, lookahead: 24, count: 294) == 0)
    #expect(ClipPrefetch.lead(averageDecode: 5, framesPerSecond: 24, playing: true, lookahead: 24, count: 294) == 24)
    #expect(ClipPrefetch.lead(averageDecode: 5, framesPerSecond: 24, playing: true, lookahead: 24, count: 10) == 9)
    #expect(ClipPrefetch.lead(averageDecode: 5, framesPerSecond: 24, playing: true, lookahead: 24, count: 1) == 0)
  }

  @Test func windowStartsAtTheLeadAndKeepsWhatsDue() {
    let paused = ClipPrefetch.window(playhead: 10, lead: 0, lookahead: 4, late: 0, count: 100)
    #expect(paused.wanted == [10, 11, 12, 13])
    #expect(paused.keep == [10, 11, 12, 13])

    let playing = ClipPrefetch.window(playhead: 10, lead: 3, lookahead: 4, late: 2, count: 100)
    #expect(playing.wanted == [13, 14, 15, 16])
    #expect(playing.keep == Set(8...16))
  }

  @Test func windowWrapsRoundTheLoop() {
    let window = ClipPrefetch.window(playhead: 1, lead: 2, lookahead: 4, late: 3, count: 6)
    #expect(window.wanted == [3, 4, 5, 0])
    #expect(window.keep == Set(0..<6))
    let end = ClipPrefetch.window(playhead: 98, lead: 3, lookahead: 3, late: 0, count: 100)
    #expect(end.wanted == [1, 2, 3])
    #expect(end.keep == [98, 99, 0, 1, 2, 3])
  }

  @Test func lateFrameIsNewestBehindAndNeverOlderThanShown() {
    let decoded: Set = [6, 8]
    // Nothing up yet: the newest decoded frame within reach.
    #expect(ClipPrefetch.lateFrame(playhead: 10, shown: nil, late: 3, count: 100, isDecoded: decoded.contains) == 8)
    // An older frame up: the newer late one replaces it.
    #expect(ClipPrefetch.lateFrame(playhead: 10, shown: 5, late: 6, count: 100, isDecoded: decoded.contains) == 8)
    // A newer frame up: no late frame replaces it.
    #expect(ClipPrefetch.lateFrame(playhead: 10, shown: 9, late: 6, count: 100, isDecoded: decoded.contains) == nil)
    #expect(ClipPrefetch.lateFrame(playhead: 10, shown: 8, late: 6, count: 100, isDecoded: decoded.contains) == nil)
    #expect(ClipPrefetch.lateFrame(playhead: 10, shown: 10, late: 6, count: 100, isDecoded: decoded.contains) == nil)
    // Too far behind to be worth showing.
    #expect(ClipPrefetch.lateFrame(playhead: 10, shown: nil, late: 1, count: 100, isDecoded: decoded.contains) == nil)
    // Across the loop: the clip's last frames are just behind its first.
    #expect(ClipPrefetch.lateFrame(playhead: 1, shown: 97, late: 3, count: 100, isDecoded: { $0 == 99 }) == 99)
    #expect(ClipPrefetch.lateFrame(playhead: 1, shown: 0, late: 3, count: 100, isDecoded: { $0 == 99 }) == nil)
  }
}

/// A clip's cached video: which file is the clip's own (`HistoryStore.cachedVideoFile`, renames)
/// and reading its frames back (`ClipVideo.Reader`).
struct ClipVideoFileTests {
  func folder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appending(path: "ClipVideoFileTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
  }

  func name(_ project: String, clip: Int64, tensor: Int64) -> String {
    "\(project)-\(clip)-\(tensor)-\(VideoCodec.current.rawValue).mp4"
  }

  @Test func aCachedVideoIsTheProjectFilesOwn() throws {
    let folder = try folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let project = folder.appending(path: "Hobbit.sqlite3")
    try Data([1]).write(to: project)
    let clip = ClipInfo(clipId: 3, frames: [11, 12], framesPerSecond: 24)
    #expect(HistoryStore.cachedVideoFile(of: clip, tensorId: 11, project: project, in: folder) == nil)
    let video = folder.appending(path: name("Hobbit", clip: 3, tensor: 11))
    try Data([2]).write(to: video)
    #expect(HistoryStore.cachedVideoFile(of: clip, tensorId: 11, project: project, in: folder) == video)
    #expect(HistoryStore.cachedVideoFile(of: clip, tensorId: 12, project: project, in: folder) == nil)
    // Written before the project file was made: another file's of the same name.
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -86400)], ofItemAtPath: video.path)
    #expect(HistoryStore.cachedVideoFile(of: clip, tensorId: 11, project: project, in: folder) == nil)
  }

  @Test func renamingMovesOnlyThatProjectsVideos() throws {
    let folder = try folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    for file in [name("A", clip: 1, tensor: 2), name("A-B", clip: 1, tensor: 2), name("AB", clip: 1, tensor: 2), "A-1-2-h264.partial.mp4"] {
      try Data([1]).write(to: folder.appending(path: file))
    }
    HistoryStore.renameClipFiles(in: folder, from: "A", to: "C")
    let files = Set(try FileManager.default.contentsOfDirectory(atPath: folder.path))
    #expect(files == [name("C", clip: 1, tensor: 2), name("A-B", clip: 1, tensor: 2), name("AB", clip: 1, tensor: 2), "A-1-2-h264.partial.mp4"])
  }

  /// Frames of one grey each, so a frame read back tells its index.
  func greyFrame(_ index: Int) -> CGImage? {
    let context = CGContext(
      data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 256,
      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    let level = CGFloat(index * 30 + 10) / 255
    context?.setFillColor(CGColor(srgbRed: level, green: level, blue: level, alpha: 1))
    context?.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
    return context?.makeImage()
  }

  func grey(of image: CGImage) -> Int {
    var pixel = [UInt8](repeating: 0, count: 4)
    let context = CGContext(
      data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    context?.draw(image, in: CGRect(x: -32, y: -32, width: 64, height: 64))
    return Int(pixel[1])
  }

  @Test func theReaderGivesEachFrameItsIndexFromAnyFrameOn() async throws {
    let folder = try folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(path: "clip.mp4")
    let frames = (0..<8).compactMap(greyFrame)
    try #require(frames.count == 8)
    try await ClipVideo.write(
      to: url, count: 8, frame: { frames[$0] }, framesPerSecond: 24, audio: nil, audioSampleRate: 0, codec: .h264,
      metadata: nil)
    let picture = await ClipVideo.picture(of: url, framesPerSecond: 24)
    #expect(picture?.width == 64 && picture?.height == 64 && picture?.frames == 8)

    let reader = try #require(await ClipVideo.Reader.open(url, from: 3, count: 8, framesPerSecond: 24))
    var indices: [Int] = []
    readLoop: while true {
      switch reader.next() {
      case .frame(let index, let image):
        indices.append(index)
        #expect(abs(grey(of: image) - (index * 30 + 10)) <= 12, "frame \(index) is its own picture")
      case .end: break readLoop
      case .failed, .mismatch:
        Issue.record("the read failed")
        break readLoop
      }
    }
    #expect(indices == [3, 4, 5, 6, 7])

    // A video longer than the clip isn't the clip's.
    let short = try #require(await ClipVideo.Reader.open(url, from: 4, count: 5, framesPerSecond: 24))
    if case .frame(let index, _) = short.next() { #expect(index == 4) } else { Issue.record("no frame 4") }
    if case .mismatch = short.next() {} else { Issue.record("frame 5 of a 5-frame clip wasn't refused") }
  }
}

/// What Load Settings from Video takes from the clip on the canvas (`HistoryItem.carriesSettings`,
/// `ImageMetadata.settings(from:)`).
@Suite(.tags(.smoke))
@MainActor
struct LoadSettingsTests {
  private let dump: [String: JSONValue] = ["steps": .number(8), "numFrames": .number(56)]

  private func clip(media: Media.Record? = nil) -> HistoryItem {
    var item = makeItem(11, clip: ClipInfo(clipId: 3, frames: [11, 12], framesPerSecond: 24, media: media))
    item.sidecar.configuration = dump
    return item
  }

  @Test func onlyRunsWithRecordedSettingsCarryThem() {
    #expect(clip().carriesSettings)
    var image = makeItem(20)
    #expect(!image.carriesSettings, "no settings recorded")
    image.sidecar.configuration = dump
    #expect(image.carriesSettings)
  }

  @Test func importedVideosAndEntriesCarryNone() {
    let record = Media.Record(
      file: "a.mp4", bytes: 10, name: "v", width: 64, height: 64, framesPerSecond: 24, frameCount: 48, duration: 2, hasAudio: false)
    #expect(!clip(media: record).carriesSettings)
    for reason in HistoryItem.EntryReason.allCases {
      var entry = makeItem(30)
      entry.sidecar.configuration = dump
      entry.entryReason = reason
      #expect(!entry.carriesSettings, "\(reason)")
    }
  }

  @Test func aClipsSettingsNameItsModelAndSeed() {
    var item = clip()
    item.sidecar.prompt = "a boat"
    item.sidecar.negativePrompt = "fog"
    item.sidecar.model = "video.ckpt"
    item.sidecar.seed = 77
    let loaded = ImageMetadata.settings(from: item.sidecar)
    #expect(loaded.prompt == "a boat")
    #expect(loaded.negativePrompt == "fog")
    #expect(loaded.pasted.model == "video.ckpt")
    #expect(loaded.pasted.seed == 77)
    #expect(loaded.pasted.dump == dump)
  }
}
