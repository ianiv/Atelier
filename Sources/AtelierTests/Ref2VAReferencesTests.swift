@testable import Atelier
import Foundation
import Testing

/// The order MiniMax H3 Ref2VA sees its references in and the limits on them
/// (`Ref2VAReferences`); the labels are the engine's, pinned here so a change there shows.
@Suite(.tags(.smoke))
struct Ref2VAReferencesTests {
  typealias Source = Ref2VAReferences.Source

  func clip(_ seconds: Double, sound: Bool = false, width: Int = 832, height: Int = 512) -> Source {
    .clip(frames: Int(seconds * 24), width: width, height: height, hasSound: sound)
  }

  func order(
    canvas: Source? = nil, _ moodboard: [Source] = [], audioBox: Source? = nil, sound: Bool = true,
    numFrames: Int = 96
  ) -> Ref2VAReferences.Order {
    Ref2VAReferences.order(canvas: canvas, moodboard: moodboard, audioBox: audioBox, useClipSound: sound, numFrames: numFrames)
  }

  func problem(_ order: Ref2VAReferences.Order, numFrames: Int = 96, strength: Float = 1) -> String? {
    Ref2VAReferences.problem(order: order, numFrames: numFrames, strength: strength)
  }

  func labels(_ order: Ref2VAReferences.Order) -> [[String]] { order.entries.map(\.labels) }

  let image = "<|vision_start|><|image_pad|><|vision_end|>"

  @Test func requestOrderIsCanvasMoodboardThenAudioBox() {
    let result = order(canvas: clip(3), [.picture, .audio(seconds: 3)], audioBox: .audio(seconds: 4), sound: false)
    #expect(labels(result) == [["Video 1"], ["Picture 1"], ["Audio 1"], ["Audio 2"]])
  }

  @Test func aClipWithSoundTakesAnAudioLabelFirst() {
    let result = order(canvas: clip(3, sound: true))
    #expect(labels(result) == [["Audio 1", "Video 1"]])
    #expect(result.entries[0].soundInUse)
    #expect(result.promptLabels.hasPrefix("<Audio 1>: <Video 1>: <"))
  }

  @Test func theToggleOffOrNoTrackLeavesTheAudioLabelOut() {
    let off = order(canvas: clip(3, sound: true), sound: false)
    #expect(labels(off) == [["Video 1"]])
    #expect(!off.entries[0].soundInUse)
    #expect(!off.promptLabels.contains("<Audio"))
    let silent = order(canvas: clip(3, sound: false))
    #expect(labels(silent) == [["Video 1"]])
  }

  @Test func theAudioBoxNumberFloatsPastSoundtracks() {
    let result = order(canvas: clip(3, sound: true), [clip(3, sound: true), .audio(seconds: 3)], audioBox: .audio(seconds: 3))
    #expect(labels(result) == [["Audio 1", "Video 1"], ["Audio 2", "Video 2"], ["Audio 3"], ["Audio 4"]])
  }

  // The engine's own test (d): [clip with sound, audio, clip without sound, picture].
  @Test func theEngineLabelsForAMixedRun() {
    // 96 frames: a 17 n + 5 reference of 90, seen as (90 − 1) / 12 + 1 = 8 frames, four pairs.
    let result = order(canvas: clip(4, sound: true), [.audio(seconds: 3), clip(4), .picture])
    func video(_ samples: Int) -> String {
      stride(from: 0, to: samples, by: 2).map {
        String(format: "<%.1f seconds>", Double($0) / 2 + ($0 + 1 < samples ? 0.25 : 0)) + image
      }.joined()
    }
    let expected =
      "<Audio 1>: <Video 1>: " + video(8) + "<Audio 2>: " + "<Video 2>: " + video(8) + "<Picture 1>: " + image
    #expect(result.promptLabels == expected)
    // Frames are shown two at a time, each pair under the time it is from (the pair's midpoint).
    #expect(result.promptLabels.contains(String(format: "<%.1f seconds>", 0.25)))
  }

  @Test func aClipShorterThanTheRunIsAShorterReference() {
    // 2 s = 48 frames, a 39-frame reference: (39 − 1) / 12 + 1 = 4 samples.
    let result = order(canvas: clip(2), numFrames: 96)
    #expect(result.promptLabels.components(separatedBy: "<|image_pad|>").count - 1 == 2)
  }

  @Test func theEmptyListIsFine() {
    #expect(problem(order()) == nil)
    #expect(order().promptLabels.isEmpty)
  }

  @Test func theLimitsPassAtTheirEdges() {
    let full = order(canvas: clip(5), [clip(5), clip(5)] + Array(repeating: .picture, count: 6) + [.audio(seconds: 5), .audio(seconds: 5)], audioBox: .audio(seconds: 5))
    // 3 clips, 3 audio, 6 pictures: 12 files, 15 s each type.
    #expect(problem(full) == nil)
    #expect(problem(order([.picture, .picture, .picture, .picture, .picture, .picture, .picture, .picture, .picture])) == nil)
  }

  @Test func atMostThreeClips() {
    #expect(problem(order(canvas: clip(3), [clip(3), clip(3), clip(3)]))?.contains("at most 3 reference videos") == true)
  }

  @Test func atMostThreeAudioFilesAndSoundtracksDontCount() {
    let four = order([.audio(seconds: 3), .audio(seconds: 3), .audio(seconds: 3)], audioBox: .audio(seconds: 3))
    #expect(problem(four)?.contains("at most 3 audio files") == true)
    // Three clips with sound and three audio files is allowed.
    let withSound = order(canvas: clip(3, sound: true), [clip(3, sound: true), clip(3, sound: true), .audio(seconds: 3), .audio(seconds: 3)], audioBox: .audio(seconds: 3))
    #expect(problem(withSound) == nil)
  }

  @Test func atMostNinePicturesAndTwelveFiles() {
    #expect(problem(order(Array(repeating: .picture, count: 10)))?.contains("at most 9 pictures") == true)
    let files = order(canvas: clip(3), [clip(3), clip(3)] + Array(repeating: .picture, count: 7) + [.audio(seconds: 3), .audio(seconds: 3)], audioBox: .audio(seconds: 3))
    #expect(problem(files)?.contains("at most 12 reference files") == true)
  }

  @Test func eachSourceIsTwoToFifteenSeconds() {
    #expect(problem(order(canvas: clip(1.5)))?.contains("2 to 15 s") == true)
    #expect(problem(order(canvas: clip(15.5)))?.contains("2 to 15 s") == true)
    #expect(problem(order(canvas: clip(15)))  == nil)
    #expect(problem(order(canvas: clip(2))) == nil)
    #expect(problem(order(audioBox: .audio(seconds: 1.9)))?.contains("Audio file 1") == true)
    #expect(problem(order(audioBox: .audio(seconds: 15.1)))?.contains("Audio file 1") == true)
    #expect(problem(order(audioBox: .audio(seconds: .nan))) != nil)
  }

  @Test func eachTypeAddsUpToFifteenSeconds() {
    let clips = problem(order(canvas: clip(10), [clip(8.2)]))
    #expect(clips == "MiniMax H3 Ref2VA takes at most 15 s of reference video; these add up to 18.2 s. Remove a clip.")
    #expect(problem(order([.audio(seconds: 10), .audio(seconds: 6)]))?.contains("of reference audio") == true)
    // A clip and an audio file are separate types.
    #expect(problem(order(canvas: clip(15), audioBox: .audio(seconds: 15))) == nil)
  }

  @Test func eachClipIsOneToFourAspect() {
    #expect(problem(order(canvas: clip(3, width: 1000, height: 200)))?.contains("1:4 to 4:1") == true)
    #expect(problem(order(canvas: clip(3, width: 800, height: 200))) == nil)
    #expect(problem(order(canvas: clip(3, width: 200, height: 801)))?.contains("1:4 to 4:1") == true)
  }

  /// Ordered references go to the engine only for what its own order can't take: a clip's sound,
  /// moodboard clips and audio files. A canvas picture (below Strength 100% too), pictures and the
  /// Audio box keep the path they always took.
  @Test func onlySoundAndBoardMediaNeedTheOrderedLayout() {
    #expect(!Ref2VAReferences.needsOrder(canvasHasSound: false, board: []))
    #expect(!Ref2VAReferences.needsOrder(canvasHasSound: false, board: [.picture, .picture]))
    #expect(Ref2VAReferences.needsOrder(canvasHasSound: true, board: []))
    #expect(Ref2VAReferences.needsOrder(canvasHasSound: false, board: [.picture, .audio(URL(fileURLWithPath: "/tmp/a.wav"), name: "a.wav")]))
    #expect(Ref2VAReferences.needsOrder(canvasHasSound: false, board: [.clip(ReferenceVideo(sourceTensorId: 1, project: "P"))]))
  }

  @Test func strengthAndLengthComeFromTheRun() {
    let result = order(canvas: clip(3))
    #expect(problem(result, strength: 0.5)?.contains("Strength 100%") == true)
    #expect(problem(result, strength: .nan)?.contains("Strength 100%") == true)
    #expect(problem(result, numFrames: 21)?.contains("Length of at least 22") == true)
    #expect(problem(result, numFrames: 22) == nil)
    // Nothing to refuse without references, whatever the run.
    #expect(problem(order(), numFrames: 5, strength: 0.3) == nil)
    // Without a clip, audio and pictures start from noise anyway: neither rule applies, the
    // audio's own length rule still does.
    let audio = order([.picture], audioBox: .audio(seconds: 3))
    #expect(problem(audio, numFrames: 5, strength: 0.3) == nil)
    #expect(problem(order(audioBox: .audio(seconds: 1)), strength: 0.3)?.contains("2 to 15 s") == true)
    #expect(problem(order(canvas: clip(3), audioBox: .audio(seconds: 3)), strength: 0.5)?.contains("Strength 100%") == true)
  }

  /// What the screen shows for each reference (`Ref2VAReferences.roles`): numbers in request order,
  /// one counter for soundtracks and audio files, the Audio box last; an entry left out (another
  /// project's clip, a weight-0 picture) shows its note, or nothing, and doesn't count.
  @Test func rolesNumberTheScreen() {
    let roles = Ref2VAReferences.roles(
      canvas: clip(3, sound: true),
      board: [.sent(.picture), .unused(Ref2VAReferences.BoardSlot.otherProject), .unused(nil), .sent(clip(3, sound: true)), .sent(.audio(seconds: 3))],
      audioBox: .audio(seconds: 4), useClipSound: true, numFrames: 96)
    #expect(roles.canvas == "Audio 1 · Video 1")
    #expect(roles.board == ["Picture 1", "Other project", nil, "Audio 2 · Video 2", "Audio 3"])
    #expect(roles.audioBox == "Audio 4")
    #expect(roles.order.entries.count == 5)
    #expect(roles.summary == "Audio 1 · Video 1 (canvas), Picture 1, Audio 2 · Video 2, Audio 3, Audio 4 (Audio box)")
    // Use Clip's Sound off: the clips take no Audio labels, and the audio files move up.
    let off = Ref2VAReferences.roles(
      canvas: clip(3, sound: true), board: [.sent(clip(3, sound: true)), .sent(.audio(seconds: 3))],
      audioBox: .audio(seconds: 4), useClipSound: false, numFrames: 96)
    #expect([off.canvas] + off.board + [off.audioBox] == ["Video 1", "Video 2", "Audio 1", "Audio 2"])
  }

  /// A clip's sound is labelled only when its record says it has some: an imported video without
  /// an audio track, or a generated clip without a soundtrack, takes no Audio label.
  @Test func aClipWithoutATrackTakesNoAudioLabel() {
    func media(sound: Bool) -> Media.Record {
      Media.Record(
        file: "\(UUID().uuidString).mov", bytes: 10, name: "v", width: 832, height: 512, framesPerSecond: 24, frameCount: 72,
        duration: 3, hasAudio: sound)
    }
    let silent = makeItem(11, clip: .media(media(sound: false), tensorId: 11, previewOffset: 0))
    let voiced = makeItem(12, clip: .media(media(sound: true), tensorId: 12, previewOffset: 0))
    let generated = makeItem(13, clip: ClipInfo(clipId: 1, frames: Array(1...72), framesPerSecond: 24), width: 832, height: 512)
    var withSoundtrack = generated
    withSoundtrack.clip?.audioId = 1_900_000_000
    let sources = [silent, voiced, generated, withSoundtrack].map { CreateModel.ref2vaClipSource($0, rate: 24) }
    #expect(sources == [clip(3), clip(3, sound: true), clip(3), clip(3, sound: true)])
    let roles = Ref2VAReferences.roles(
      canvas: sources[0], board: sources.dropFirst().compactMap { $0.map(Ref2VAReferences.BoardSlot.sent) }, audioBox: nil,
      useClipSound: true, numFrames: 72)
    #expect([roles.canvas] + roles.board == ["Video 1", "Audio 1 · Video 2", "Video 3", "Audio 2 · Video 4"])
  }
}
