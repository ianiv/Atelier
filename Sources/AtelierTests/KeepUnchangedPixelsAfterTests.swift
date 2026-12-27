@testable import Atelier
import CoreGraphics
import Foundation
import Testing

/// Keep Unchanged Pixels after a generation (`Snapback.Options`, `Record`, `Job`, `StepFacts`):
/// which steps it runs on, what it compares, what a step it made keeps in its profile and how
/// that reads back from an untrusted file, its queued job, and its refusals. The job itself and
/// the canvas are `--keep-unchanged-check`'s.
@Suite(.tags(.smoke))
struct KeepUnchangedPixelsAfterTests {
  /// An edit with an input at Strength below 100%, which any image model makes from the canvas.
  func edit(_ tensorId: Int64 = 20, input: Int64? = 10) -> Snapback.StepFacts {
    var facts = Snapback.StepFacts(tensorId: tensorId)
    facts.inputTensorId = input
    facts.model = "model.ckpt"
    facts.strength = 0.7
    return facts
  }

  @Test func whichStepsItRunsOn() {
    #expect(Snapback.unavailable(edit()) == nil)
    var video = edit()
    video.isVideo = true
    #expect(Snapback.unavailable(video) == .video)
    for change in [\Snapback.StepFacts.isEntry, \.isDepthMap, \.isEditScreen] {
      var step = edit()
      step[keyPath: change] = true
      #expect(Snapback.unavailable(step) == .notAnEdit)
    }
    #expect(Snapback.unavailable(edit(input: nil)) == .notAnEdit, "a step from no canvas")
    var drawnAnew = edit()
    drawnAnew.strength = 1
    #expect(Snapback.unavailable(drawnAnew) == .notAnEdit, "Strength 100% on a model that doesn't read the canvas")
    var upscaled = edit()
    upscaled.upscaler = "4x_ultrasharp_f16.ckpt"
    #expect(Snapback.unavailable(upscaled) == .upscaled)

    // A Match Colors result runs with an original in the project, or a moodboard picture.
    var match = edit(30, input: 20)
    match.strength = 1
    match.colorMatch = ColorMatch.Record(options: .init(), originalTensorId: 10)
    #expect(Snapback.unavailable(match) == nil)
    match.colorMatch = ColorMatch.Record(options: .init(), originalTensorId: nil)
    #expect(Snapback.unavailable(match) == .noOriginal)
    match.weightedMoodboardCount = 1
    #expect(Snapback.unavailable(match) == nil)

    var own = edit(40, input: 20)
    own.strength = 1
    own.snapback = Snapback.Record(options: .init(), originalTensorId: 10)
    #expect(Snapback.unavailable(own) == nil)
    own.inputTensorId = nil
    #expect(Snapback.unavailable(own) == .noOriginal)
  }

  /// An edit compares itself with its input; a Match Colors result keeps the match and compares
  /// it with the match's original; a step this made goes back to the step it was made from and
  /// its own original.
  @Test func whatItCompares() throws {
    let plain = try #require(Snapback.pair(edit()))
    #expect(plain.source == 20 && plain.original == 10 && plain.originalIsKey)

    var match = edit(30, input: 20)
    match.colorMatch = ColorMatch.Record(options: .init(), originalTensorId: 10)
    let matched = try #require(Snapback.pair(match))
    #expect(matched.source == 30 && matched.original == 10 && !matched.originalIsKey)

    var own = edit(40, input: 20)
    own.snapback = Snapback.Record(options: .init(changeThreshold: 30, blur: 2, feather: 10, shadeMatch: false), originalTensorId: 10)
    let again = try #require(Snapback.pair(own))
    #expect(again.source == 20 && again.original == 10 && !again.originalIsKey)

    #expect(Snapback.pair(edit(input: nil)) == nil)
  }

  /// The same settings and original as a step this made would make that step again; other settings
  /// or another original don't.
  @Test func repeatsOnlyItsOwnSettings() {
    var own = edit(40, input: 20)
    let options = Snapback.Options(changeThreshold: 30, blur: 2, feather: 10, shadeMatch: false)
    own.snapback = Snapback.Record(options: options, originalTensorId: 10)
    #expect(Snapback.repeats(own, options: options, original: 10))
    #expect(!Snapback.repeats(own, options: Snapback.Options(), original: 10))
    #expect(!Snapback.repeats(own, options: options, original: 11))
    #expect(!Snapback.repeats(edit(), options: Snapback.Options(), original: 10), "a plain edit has no settings of its own")
  }

  /// Only an edit made with the setting on says so; a Match Colors or Keep Unchanged Pixels result
  /// was made from one that may have.
  @Test func madeWithTheSettingOn() {
    var step = edit()
    #expect(!Snapback.ranDuringGeneration(step))
    step.keepUnchangedPixels = true
    #expect(Snapback.ranDuringGeneration(step))
    step.colorMatch = ColorMatch.Record(options: .init(), originalTensorId: 10)
    #expect(!Snapback.ranDuringGeneration(step))
  }

  /// A step's settings dump says what its facts are, as `ProjectMapping` writes it.
  @Test func factsFromAStep() {
    var item = makeItem(20)
    item.inputTensorId = 10
    item.sidecar.configuration = [
      "strength": .number(0.6), "upscaler": .string(""), "keepUnchangedPixels": .bool(true),
      "loras": .array([.object(["file": .string("edit_lora.ckpt"), "weight": .number(1)]), .object(["file": .null])]),
    ]
    let facts = Snapback.facts(of: item)
    #expect(facts.strength == 0.6 && facts.upscaler == nil && facts.keepUnchangedPixels && facts.loras == ["edit_lora.ckpt"])
    #expect(facts.inputTensorId == 10 && facts.model == "model.ckpt")
    item.sidecar.configuration["upscaler"] = .string("4x.ckpt")
    item.sidecar.configuration["strength"] = .number(7)
    let upscaled = Snapback.facts(of: item)
    #expect(upscaled.upscaler == "4x.ckpt" && upscaled.strength == 1)
  }

  /// Whole numbers in range, whatever was asked for; a number that isn't finite is none.
  @Test func optionsAreSnapped() {
    let wild = Snapback.Options(changeThreshold: 900, blur: -3, feather: 5_000, shadeMatch: false).snapped
    #expect(wild == Snapback.Options(changeThreshold: 255, blur: 0, feather: 512, shadeMatch: false))
    #expect(Snapback.Options() == Snapback.Options(changeThreshold: 15, blur: 8, feather: 60, shadeMatch: true))
    #expect(Snapback.Options.whole(14.6, in: 1...255) == 15)
    #expect(Snapback.Options.whole(.nan, in: 1...255) == nil)
    #expect(Snapback.Options.whole(.infinity, in: 0...64) == nil)
    #expect(Snapback.Options.whole(-1e300, in: 0...64) == 0)
    #expect(Snapback.Options.whole(nil, in: 0...64) == nil)
  }

  /// The record goes into the step's profile beside the rest, and comes back the same.
  @Test func recordRoundTripsThroughTheProfile() throws {
    let record = Snapback.Record(
      options: .init(changeThreshold: 20, blur: 4, feather: 30, shadeMatch: false), originalTensorId: 77, restored: 0.8,
      changed: 0.1, shift: SIMD3(1, -2, 0.5))
    let profile = ProjectMapping.Profile(duration: 1, inputTensorId: 12, parentTensorId: 12, snapback: record)
    let text = String(decoding: profile.bytes, as: UTF8.self)
    #expect(text.contains("\"snapback\"") && text.contains("change_threshold") && text.contains("original_tensor_id"))
    let read = try #require(ProjectMapping.Profile(profile.bytes))
    #expect(read.snapback == record)
    #expect(read.inputTensorId == 12)
  }

  /// A record from a file is untrusted: numbers out of range are kept to it, ones of the wrong
  /// type are the defaults, shares and shifts that make no sense are left out, and a record
  /// without its original is none, while the rest of the profile still reads.
  @Test func recordsFromAFileAreChecked() throws {
    func profile(_ snapback: String) -> ProjectMapping.Profile? {
      ProjectMapping.Profile(Array(#"{"duration":1,"input_tensor_id":12,"snapback":\#(snapback)}"#.utf8))
    }
    let wild = try #require(
      profile(#"{"change_threshold":1000,"blur":"x","feather":-5,"shade_match":7,"original_tensor_id":5,"restored":2,"changed":0.5,"shift":[1,2]}"#)?
        .snapback)
    #expect(wild.options == Snapback.Options(changeThreshold: 255, blur: 8, feather: 0, shadeMatch: true))
    #expect(wild.originalTensorId == 5 && wild.restored == nil && wild.changed == 0.5 && wild.shift == nil)
    let fractional = try #require(profile(#"{"change_threshold":20.4,"original_tensor_id":5,"shift":[1e9,0,0]}"#)?.snapback)
    #expect(fractional.options.changeThreshold == 20 && fractional.shift == nil)
    for missing in [#"{"change_threshold":20}"#, #"{"original_tensor_id":0}"#, #"{"original_tensor_id":"5"}"#, "3"] {
      let read = try #require(profile(missing))
      #expect(read.snapback == nil && read.inputTensorId == 12, "\(missing)")
    }
  }

  /// A queued job survives a quit as it was; two with the same step, original and settings are
  /// the same job, however their numbers were asked for.
  @Test func jobsRoundTripAndCompare() throws {
    let job = Snapback.Job(
      project: "P", sourceTensorId: 20, originalTensorId: 10, options: .init(changeThreshold: 30, blur: 2, feather: 10, shadeMatch: false))
    let read = try JSONDecoder().decode(Snapback.Job.self, from: JSONEncoder().encode(job))
    #expect(read == job)
    var other = job
    other.options = Snapback.Options(changeThreshold: 300, blur: 2, feather: 10, shadeMatch: false)
    var same = job
    same.options.changeThreshold = 255
    #expect(other.isSameJob(as: same))
    #expect(!job.isSameJob(as: other))
    let changes: [(inout Snapback.Job) -> Void] = [
      { $0.project = "Q" }, { $0.sourceTensorId = 21 }, { $0.originalTensorId = 11 }, { $0.options.shadeMatch = true },
    ]
    for change in changes {
      var changed = job
      change(&changed)
      #expect(!job.isSameJob(as: changed))
    }
  }

  /// Erased changes go into the profile and come back the same. Settings without any are written
  /// with no key for them, and settings with no key are read as having none.
  @Test func erasedChangesRoundTrip() throws {
    let stroke = CanvasMask.Stroke(kind: .brush, points: [CGPoint(x: 10.5, y: 20), CGPoint(x: 40.2, y: 22.1)], radius: 12.5)
    let options = Snapback.Options(changeThreshold: 20, blur: 4, feather: 30, shadeMatch: false, erased: CanvasMask(strokes: [stroke]))
    let record = Snapback.Record(options: options, originalTensorId: 77, restored: 0.9)
    let profile = ProjectMapping.Profile(duration: 1, inputTensorId: 12, parentTensorId: 12, snapback: record)
    #expect(try #require(ProjectMapping.Profile(profile.bytes)).snapback == record)
    #expect(options.snapped == options, "cleaning strokes already clean changes nothing")

    let plain = try #require(String(data: JSONEncoder().encode(Snapback.Options()), encoding: .utf8))
    #expect(!plain.contains("erased"))
    let old = #"{"changeThreshold":20,"blur":4,"feather":30,"shadeMatch":false}"#
    #expect(try JSONDecoder().decode(Snapback.Options.self, from: Data(old.utf8)).erased.strokes.isEmpty)
  }

  /// Strokes from a file are untrusted: only a brush's that paint, with sensible numbers, are kept;
  /// one that can't be read costs only itself, and strokes of the wrong shape cost no settings.
  @Test func erasedChangesFromAFileAreChecked() throws {
    func options(_ erased: String) throws -> Snapback.Options {
      try JSONDecoder().decode(Snapback.Options.self, from: Data(#"{"changeThreshold":20,"erased":\#(erased)}"#.utf8))
    }
    let read = try options(
      #"""
      {"strokes":[
        {"kind":"brush","points":[[1.04,2.26],[1e9,5]],"radius":3.21,"erases":false},
        {"kind":"brush","points":[[1,2]],"radius":3,"erases":true},
        {"kind":"rect","points":[[1,2],[30,40]],"radius":0,"erases":false},
        {"kind":"invert","points":[],"radius":0,"erases":false},
        {"kind":"brush","points":[[1,2]],"radius":0,"erases":false},
        {"kind":"brush","points":[],"radius":4,"erases":false},
        {"kind":"brush","points":"x","radius":4,"erases":false},
        {"kind":"spray"}, 7,
        {"kind":"brush","points":[[5,6]],"radius":1e12,"erases":false}
      ]}
      """#)
    #expect(read.changeThreshold == 20)
    #expect(read.erased.strokes == [
      .init(kind: .brush, points: [CGPoint(x: 1, y: 2.3), CGPoint(x: 65_536, y: 5)], radius: 3.2),
      .init(kind: .brush, points: [CGPoint(x: 5, y: 6)], radius: 16_384),
    ])
    for bad in ["3", #"{"strokes":3}"#, "[]", "null"] {
      let read = try options(bad)
      #expect(read.changeThreshold == 20 && read.erased.strokes.isEmpty, "\(bad)")
    }
    let wild = CanvasMask.Stroke(kind: .brush, points: [CGPoint(x: CGFloat.nan, y: 1), CGPoint(x: 4, y: CGFloat.infinity)], radius: 4)
    #expect(Snapback.Options.cleaned(CanvasMask(strokes: [wild, .init(kind: .brush, points: [.zero], radius: .nan)])).strokes.isEmpty)
  }

  /// Points closer than an eighth of the brush go, but never the last; and there's a limit to them
  /// all, reached by whole strokes.
  @Test func erasedStrokesAreThinnedAndCapped() {
    let points = (0...100).map { CGPoint(x: Double($0), y: 0) }
    let thinned = Snapback.Options.thinned(points, spacing: 8)
    #expect(thinned.map(\.x) == [0, 8, 16, 24, 32, 40, 48, 56, 64, 72, 80, 88, 96, 100])
    #expect(Snapback.Options.thinned(thinned, spacing: 8) == thinned)
    #expect(Snapback.Options.thinned([], spacing: 8).isEmpty)
    let long = CanvasMask.Stroke(kind: .brush, points: (0..<9_000).map { CGPoint(x: Double($0), y: 0) }, radius: 4)
    let capped = Snapback.Options.cleaned(CanvasMask(strokes: [long, long, long]))
    #expect(capped.strokes.count == 2 && Snapback.Options.cleaned(capped) == capped)
    let dot = CanvasMask.Stroke(kind: .brush, points: [.zero], radius: 4)
    #expect(Snapback.Options.cleaned(CanvasMask(strokes: Array(repeating: dot, count: 1_500))).strokes.count == Snapback.Options.maxStrokes)
  }

  /// Other strokes make another job and another image; the same ones are refused again.
  @Test func erasedChangesAreSettingsOfTheirOwn() {
    let stroke = CanvasMask.Stroke(kind: .brush, points: [CGPoint(x: 10, y: 20)], radius: 12)
    var erased = Snapback.Options()
    erased.erased = CanvasMask(strokes: [stroke])
    #expect(erased.snapped.erased == erased.erased)
    let job = Snapback.Job(project: "P", sourceTensorId: 20, originalTensorId: 10, options: erased)
    var plain = job
    plain.options = Snapback.Options()
    #expect(job.isSameJob(as: job) && !job.isSameJob(as: plain))
    var own = edit(40, input: 20)
    own.snapback = Snapback.Record(options: erased, originalTensorId: 10)
    #expect(Snapback.repeats(own, options: erased, original: 10))
    #expect(!Snapback.repeats(own, options: Snapback.Options(), original: 10))
  }

  /// Images that don't line up are refused with the sizes named; an original with transparent
  /// areas has nothing to put back there.
  @Test func imagesThatDontLineUp() {
    let big = image(width: 8, height: 6)
    let small = image(width: 4, height: 3)
    #expect(throws: Snapback.Failure.sizeMismatch(original: (4, 3), image: (8, 6))) { try Snapback.pixels(edited: big, original: small) }
    #expect(
      Snapback.Failure.sizeMismatch(original: (1024, 1024), image: (2048, 2048)).errorDescription
        == "The original is 1024×1024 and this image 2048×2048, so they don't line up.")
    #expect(throws: Snapback.Failure.transparentOriginal) { try Snapback.pixels(edited: big, original: image(width: 8, height: 6, alpha: 0.5)) }
    #expect((try? Snapback.pixels(edited: big, original: image(width: 8, height: 6)))?.edited.count == 8 * 6 * 3)
  }

  /// A plain image, filled with one color.
  func image(width: Int, height: Int, alpha: CGFloat = 1) -> CGImage {
    let context = CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(CGColor(srgbRed: 0.2, green: 0.4, blue: 0.6, alpha: alpha))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return context.makeImage()!
  }

  /// A gradient original, and an edit of it nudged by less than the threshold with a block
  /// repainted: the job puts back everything outside the block's feather exactly and keeps the
  /// block.
  @Test func theJobKeepsTheEditAndPutsBackTheRest() async throws {
    let width = 96, height = 64
    var original = [UInt8](), edited = [UInt8]()
    for y in 0..<height {
      for x in 0..<width {
        for c in 0..<3 {
          let value = UInt8((x * 2 + y * 3 + c * 60) % 230 + 10)
          original.append(value)
          edited.append((40..<56).contains(x) && (24..<40).contains(y) ? [250, 20, 20][c] : value &+ 3)
        }
      }
    }
    let originalImage = try #require(Snapback.cgImage(rgb: original, width: width, height: height))
    let editedImage = try #require(Snapback.cgImage(rgb: edited, width: width, height: height))
    let options = Snapback.Options(changeThreshold: 15, blur: 1, feather: 4, shadeMatch: false)
    let (kept, outcome) = try await Snapback.keepingUnchanged(editedImage, original: originalImage, options: options)
    let pixels = try #require(Snapback.rgb8(kept)).rgb
    #expect(pixels[0..<3] == original[0..<3] && pixels[pixels.count - 3..<pixels.count] == original[original.count - 3..<original.count])
    let center = ((32 * width) + 48) * 3
    #expect(pixels[center..<center + 3] == [250, 20, 20])
    #expect(outcome.restored > 0.8 && outcome.changed > 0.03 && outcome.shift == nil)

    // The preview at the full size (it fits) makes the same picture.
    let preview = try await Snapback.Preview.make(edited: editedImage, original: originalImage)
    let rendered = try #require(preview.render(options) {})
    #expect(try #require(Snapback.rgb8(rendered.image)).rgb == pixels)
    #expect(abs(rendered.restored - outcome.restored) < 1e-9)
  }
}
