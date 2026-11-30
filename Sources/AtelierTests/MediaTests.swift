@testable import Atelier
import AVFoundation
import CoreGraphics
import Foundation
@preconcurrency import NNC
import Testing

/// Writes a short H.264 movie whose frame `i` is a flat gray of level `level(i)`, so a decoded
/// frame says which one it is. `transform` turns it as a phone's video is turned.
func writeTestMovie(
  to url: URL, width: Int = 64, height: Int = 32, frames: Int, framesPerSecond: Int32,
  transform: CGAffineTransform = .identity, level: (Int) -> UInt8 = { UInt8(clamping: $0 * 8) }
) async throws {
  try? FileManager.default.removeItem(at: url)
  let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
  let input = AVAssetWriterInput(
    mediaType: .video,
    outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height])
  input.transform = transform
  let adaptor = AVAssetWriterInputPixelBufferAdaptor(
    assetWriterInput: input,
    sourcePixelBufferAttributes: [
      kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: width,
      kCVPixelBufferHeightKey as String: height,
    ])
  writer.add(input)
  #expect(writer.startWriting())
  writer.startSession(atSourceTime: .zero)
  for index in 0..<frames {
    while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
    var buffer: CVPixelBuffer?
    CVPixelBufferPoolCreatePixelBuffer(nil, try #require(adaptor.pixelBufferPool), &buffer)
    let pixels = try #require(buffer)
    CVPixelBufferLockBaseAddress(pixels, [])
    let base = try #require(CVPixelBufferGetBaseAddress(pixels)).assumingMemoryBound(to: UInt8.self)
    let row = CVPixelBufferGetBytesPerRow(pixels)
    let value = level(index)
    for y in 0..<height {
      for x in 0..<width {
        let pixel = base + y * row + x * 4
        pixel[0] = value
        pixel[1] = value
        pixel[2] = value
        pixel[3] = 255
      }
    }
    CVPixelBufferUnlockBaseAddress(pixels, [])
    #expect(adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: framesPerSecond)))
  }
  input.markAsFinished()
  await writer.finishWriting()
  #expect(writer.status == .completed)
}

/// A folder only this test uses, removed afterwards.
func withMediaFolder(_ body: (URL) async throws -> Void) async throws {
  let folder = FileManager.default.temporaryDirectory.appending(path: "atelier-media-\(UUID().uuidString)", directoryHint: .isDirectory)
  try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: folder) }
  try await body(folder)
}

/// The gray level at the center of `image`.
func centerLevel(_ image: CGImage) -> Int {
  var pixel = [UInt8](repeating: 0, count: 4)
  let context = CGContext(
    data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
  context.draw(image, in: CGRect(x: -image.width / 2, y: -image.height / 2, width: image.width, height: image.height))
  return Int(pixel[1])
}

@Suite(.tags(.smoke))
struct MediaTests {
  @Test func aProfileKeepsItsMediaRecord() {
    let record = Media.Record(
      file: "\(UUID().uuidString).mov", bytes: 1234, name: "Beach", width: 640, height: 360, framesPerSecond: 30, frameCount: 360,
      duration: 12, hasAudio: true)
    let profile = ProjectMapping.Profile(duration: 0, inputTensorId: nil, parentTensorId: 0, media: record)
    #expect(ProjectMapping.Profile(profile.bytes)?.media == record)
    // A profile written before media, or by Draw Things, has none.
    let older = ProjectMapping.Profile(duration: 0, inputTensorId: nil, parentTensorId: 0)
    #expect(ProjectMapping.Profile(older.bytes)?.media == nil)
  }

  @Test func onlyNamesThisAppWritesAreFiles() {
    #expect(Media.isSafeFileName("\(UUID().uuidString).mov"))
    #expect(Media.isSafeFileName("\(UUID().uuidString).mp4"))
    #expect(!Media.isSafeFileName("../\(UUID().uuidString).mov"))
    #expect(!Media.isSafeFileName("\(UUID().uuidString).mov/x"))
    #expect(!Media.isSafeFileName("clip.mov"))
    #expect(!Media.isSafeFileName("\(UUID().uuidString)"))
    #expect(!Media.isSafeFileName("\(UUID().uuidString)..mov"))
    let record = Media.Record(file: "../../etc/passwd", bytes: 0, name: "", width: 1, height: 1, framesPerSecond: 1, frameCount: 1, duration: 1, hasAudio: false)
    #expect(Media.url(of: record, inProject: URL(fileURLWithPath: "/tmp/P.sqlite3")) == nil)
  }

  @Test func theMediaFolderSitsBesideTheProject() {
    #expect(Media.folder(forProject: URL(fileURLWithPath: "/a/My Project.sqlite3")).path == "/a/My Project.sqlite3-media")
  }

  @Test func orphansAreWhatNoStepNamesAndHalfCopies() {
    let kept = "\(UUID().uuidString).mov", gone = "\(UUID().uuidString).mov", copying = "\(UUID().uuidString).mp4"
    let files = [kept, gone, copying + ".partial", gone + ".partial", ".DS_Store", copying]
    let orphans = Media.orphans(files: files, referenced: [kept], inFlight: [copying])
    #expect(Set(orphans) == [gone, gone + ".partial"])
  }

  @Test func aMovieIsInspectedUpright() async throws {
    try await withMediaFolder { folder in
      let url = folder.appending(path: "turned.mov")
      // Turned a quarter, as a phone held upright records.
      try await writeTestMovie(to: url, width: 64, height: 32, frames: 15, framesPerSecond: 30, transform: CGAffineTransform(rotationAngle: .pi / 2))
      let inspected = try await Media.inspect(url)
      #expect(inspected.width == 32 && inspected.height == 64)
      #expect(abs(inspected.framesPerSecond - 30) < 0.5)
      #expect(inspected.frameCount == 15)
      #expect(!inspected.hasAudio)
      let first = try await Media.frame(0, of: url, framesPerSecond: inspected.framesPerSecond)
      #expect(first.width == 32 && first.height == 64)
    }
  }

  /// A reference clip's soundtrack (`Media.soundtrack`): its channels (one or two) at the asked
  /// rate, as long as the file or `seconds`; none from a video without sound.
  @Test func aSoundtrackIsReadAtTheModelsRate() async throws {
    try await withMediaFolder { folder in
      func writeSound(_ name: String, channels: Int, rate: Double, seconds: Double) throws -> URL {
        let url = folder.appending(path: name)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: rate, channels: AVAudioChannelCount(channels)))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let frames = AVAudioFrameCount(rate * seconds)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        for channel in 0..<channels {
          for index in 0..<Int(frames) {
            buffer.floatChannelData![channel][index] = 0.5 * sin(Float(index) * 2 * .pi * 440 / Float(rate))
          }
        }
        try file.write(from: buffer)
        return url
      }
      let stereo = try writeSound("stereo.wav", channels: 2, rate: 48_000, seconds: 1)
      let read = try #require(try await Media.soundtrack(url: stereo, sampleRate: 32_000))
      #expect(read.shape[0] == 2)
      #expect(abs(read.shape[1] - 32_000) <= 64)
      // The tone survives: about 0.5 at its peaks.
      let peak = (0..<min(read.shape[1], 4_000)).map { abs(read[0, $0]) }.max() ?? 0
      #expect(peak > 0.4 && peak < 0.6)
      let mono = try writeSound("mono.wav", channels: 1, rate: 32_000, seconds: 2)
      let monoRead = try #require(try await Media.soundtrack(url: mono, sampleRate: 32_000, seconds: 0.5))
      #expect(monoRead.shape[0] == 1)
      #expect(abs(monoRead.shape[1] - 16_000) <= 64)
      let silent = folder.appending(path: "silent.mov")
      try await writeTestMovie(to: silent, frames: 5, framesPerSecond: 24)
      #expect(try await Media.soundtrack(url: silent, sampleRate: 32_000) == nil)
      let notMedia = folder.appending(path: "not.mov")
      try Data("not a movie".utf8).write(to: notMedia)
      await #expect(throws: (any Error).self) { try await Media.soundtrack(url: notMedia, sampleRate: 32_000) }
    }
  }

  @Test func whatIsntAVideoIsRefused() async throws {
    try await withMediaFolder { folder in
      let url = folder.appending(path: "not.mov")
      try Data("not a movie".utf8).write(to: url)
      await #expect(throws: Media.Failure.self) { try await Media.inspect(url) }
    }
  }
}

/// An imported video's frames as H3 Ref2VA takes them (`ReferenceVideo.fileFrames`), as MiniMax's
/// pipeline reads a reference video.
@Suite(.tags(.smoke))
struct MediaReferenceTests {
  @Test func framesAreResampledTo24FromA30FrameVideo() async throws {
    try await withMediaFolder { folder in
      let url = folder.appending(path: "thirty.mov")
      try await writeTestMovie(to: url, frames: 36, framesPerSecond: 30)
      let frames = try await ReferenceVideo.fileFrames(url: url, sourceCount: 36, sourceRate: 30, numFrames: 56, rate: 24)
      // 36 frames at 30 fps are 29 at 24: snapped down to 22, never padded to 56.
      #expect(frames.count == 22)
      // At its own shape: 64×32 on MiniMax's canvas.
      #expect(frames.allSatisfy { $0.width == 1440 && $0.height == 704 })
      // Each is the source frame `sourceIndices` names, the same gray as that frame on its own.
      let wanted = ReferenceVideo.sourceIndices(numFrames: 56, rate: 24, sourceCount: 36, sourceRate: 30)
      var expected: [Int] = []
      for index in wanted { expected.append(centerLevel(try await Media.frame(index, of: url, framesPerSecond: 30))) }
      let levels = frames.map(centerLevel)
      #expect(zip(levels, expected).allSatisfy { abs($0 - $1) <= 1 }, "levels \(levels), expected \(expected)")
      #expect(Set(levels).count >= 15)
    }
  }

  @Test func aVideoTooShortIsRefused() async throws {
    try await withMediaFolder { folder in
      let url = folder.appending(path: "short.mov")
      // Half a second at 24 fps: 12 frames, under a reference's 22.
      try await writeTestMovie(to: url, frames: 12, framesPerSecond: 24)
      await #expect(throws: ReferenceVideo.Failure.self) {
        try await ReferenceVideo.fileFrames(url: url, sourceCount: 12, sourceRate: 24, numFrames: 22, rate: 24)
      }
    }
  }

  @Test func aFileShorterThanItsRecordEndsTheReferenceEarlier() async throws {
    try await withMediaFolder { folder in
      let url = folder.appending(path: "fewer.mov")
      try await writeTestMovie(to: url, frames: 30, framesPerSecond: 24)
      // The record says 60; the file has 30, so the reference is 22, not 56 with held frames.
      let frames = try await ReferenceVideo.fileFrames(url: url, sourceCount: 60, sourceRate: 24, numFrames: 56, rate: 24)
      #expect(frames.count == 22)
    }
  }

  @Test func aFileThatIsntAVideoGivesNoFrames() async throws {
    try await withMediaFolder { folder in
      let url = folder.appending(path: "broken.mov")
      try Data("nope".utf8).write(to: url)
      await #expect(throws: (any Error).self) {
        try await ReferenceVideo.fileFrames(url: url, sourceCount: 30, sourceRate: 24, numFrames: 22, rate: 24)
      }
    }
  }
}

/// Media records read from a project file, and which files a delete removes.
@Suite(.tags(.smoke))
struct MediaRecordTests {
  func record(file: String = "\(UUID().uuidString).mov", width: Int = 640, height: Int = 360, rate: Double = 30, frames: Int = 360, duration: Double = 12) -> Media.Record {
    Media.Record(file: file, bytes: 10, name: "v", width: width, height: height, framesPerSecond: rate, frameCount: frames, duration: duration, hasAudio: false)
  }

  @Test func aRecordThatIsntAVideoIsNone() {
    #expect(record().isValid)
    let bad = [
      record(frames: 0), record(frames: -5), record(width: 0), record(height: -1), record(rate: 0), record(rate: -24),
      record(rate: .nan), record(rate: .infinity), record(duration: .nan), record(file: "../x.mov"),
    ]
    for record in bad {
      #expect(!record.isValid)
      let profile = ProjectMapping.Profile(duration: 0, inputTensorId: nil, parentTensorId: 0, media: record)
      #expect(ProjectMapping.Profile(profile.bytes)?.media == nil, "\(record) reads as no media")
    }
  }

  @Test func aDeleteRemovesOnlyFilesNoStepNames() {
    let kept = "\(UUID().uuidString).mov", gone = "\(UUID().uuidString).mp4"
    #expect(Media.unnamed(deleted: [kept, gone], named: [kept]) == [gone])
    #expect(Media.unnamed(deleted: [kept], named: [kept]).isEmpty)
    #expect(Media.unnamed(deleted: ["../../x.mov"], named: []).isEmpty)
  }
}
