@testable import Atelier
import CoreGraphics
import Foundation
@preconcurrency import NNC
import Testing

/// Keep Unchanged Pixels on an image made from a moodboard picture with nothing on the canvas:
/// which steps have one to compare with, when the picture lines up with the image, that what's put
/// back is the picture's own pixels, and how the original is recorded.
@Suite(.tags(.smoke))
struct KeepUnchangedMoodboardTests {
  /// An image more than 8 pixels under what the model was given may have moved its details; what
  /// the model was given is at most 1536 pixels a side, however large the picture.
  @Test func smallerImagesMayDrift() throws {
    let given = (width: 1536, height: 1024)
    #expect(!Snapback.mayDrift(given: given, image: (1536, 1024)), "the same size")
    #expect(!Snapback.mayDrift(given: given, image: (1528, 1019)), "8 pixels under")
    #expect(Snapback.mayDrift(given: given, image: (1527, 1018)))
    #expect(Snapback.mayDrift(given: given, image: (1152, 768)))
    #expect(Snapback.mayDrift(given: (1024, 1536), image: (768, 1152)), "upright")
    #expect(!Snapback.mayDrift(given: given, image: (3072, 2048)), "larger")
    #expect(!Snapback.mayDrift(given: (1024, 1024), image: (1024, 1024)), "a picture smaller than the board's size")
    #expect(!Snapback.mayDrift(given: given, image: (1024, 1024)), "another shape, which is refused for that")
    let large = Moodboard.item(try CanvasRefineTests.pattern(width: 3000, height: 2000)).image
    #expect(!Snapback.mayDrift(given: (large.width, large.height), image: (1536, 1024)), "a large picture at the size the model got it")
    #expect(Snapback.mayDrift(given: (large.width, large.height), image: (1152, 768)))
  }

  /// A step a reference model made from its moodboard, with nothing on the canvas.
  static func fromMoodboard(_ tensorId: Int64 = 20, pictures: Int = 1) -> Snapback.StepFacts {
    var facts = Snapback.StepFacts(tensorId: tensorId)
    facts.weightedMoodboardCount = pictures
    facts.model = KeepUnchangedPixelsTests.model(.flux2_4b, .kontext)
    return facts
  }

  @Test func whichStepsHaveAMoodboardOriginal() throws {
    let step = Self.fromMoodboard()
    #expect(Snapback.unavailable(step) == nil)
    let pair = try #require(Snapback.pair(step))
    #expect(pair.source == 20 && pair.original == nil && !pair.originalIsKey)

    #expect(Snapback.unavailable(Self.fromMoodboard(pictures: 0)) == .notAnEdit, "no picture with weight")
    var other = step
    other.model = KeepUnchangedPixelsTests.model(.sdxlBase)
    other.strength = 0.6
    #expect(Snapback.unavailable(other) == .notAnEdit, "a model that reads no reference images")
    other.model = KeepUnchangedPixelsTests.model(.minimaxH3, .ref2va)
    #expect(Snapback.unavailable(other) == .notAnEdit, "a video model")
    var upscaled = step
    upscaled.upscaler = "4x.ckpt"
    #expect(Snapback.unavailable(upscaled) == .upscaled)

    // With a canvas it's compared with that, moodboard or not.
    var edit = step
    edit.inputTensorId = 10
    let edited = try #require(Snapback.pair(edit))
    #expect(edited.original == 10 && edited.originalIsKey)

    // It didn't run while the image was made, whatever the setting said.
    var on = step
    on.keepUnchangedPixels = true
    #expect(!Snapback.ranDuringGeneration(on))
  }

  /// A Match Colors result matched to a moodboard picture keeps the match and compares it with that
  /// picture; a step this made goes back to the step it was made from and its picture.
  @Test func resultsKeepTheMoodboardOriginal() throws {
    var match = Self.fromMoodboard(30)
    match.inputTensorId = 20
    match.colorMatch = ColorMatch.Record(options: .init(), originalTensorId: nil)
    let matched = try #require(Snapback.pair(match))
    #expect(matched.source == 30 && matched.original == nil)

    let options = Snapback.Options(changeThreshold: 30, blur: 2, feather: 10, shadeMatch: false)
    var own = Self.fromMoodboard(40)
    own.inputTensorId = 20
    own.snapback = Snapback.Record(options: options, originalTensorId: nil)
    let again = try #require(Snapback.pair(own))
    #expect(again.source == 20 && again.original == nil)
    #expect(Snapback.repeats(own, options: options, original: nil))
    #expect(!Snapback.repeats(own, options: options, original: 10))
    #expect(!Snapback.repeats(own, options: Snapback.Options(), original: nil))
  }

  /// The same size, a scaled copy within 8 pixels a side, and nothing that would be enlarged.
  @Test func whatLinesUp() {
    func failure(_ picture: (Int, Int), _ image: (Int, Int)) -> Snapback.Failure? {
      Snapback.lineUp(picture: picture, image: image)
    }
    #expect(failure((1536, 1024), (1536, 1024)) == nil)
    #expect(failure((3000, 2000), (1536, 1024)) == nil)
    #expect(failure((1000, 1000), (1008, 993)) == nil, "7.5 pixels off a side")
    #expect(failure((1000, 1000), (1009, 992)) != nil, "8.5 pixels off a side")
    #expect(failure((1536, 1024), (1540, 1028)) == nil, "within the slack")
    #expect(
      failure((1536, 1024), (1280, 832))?.localizedDescription
        == "The moodboard picture is 1536×1024 and this image 1280×832, so they don't line up. A size of 1536×1024 would.")
    #expect(
      failure((1536, 1024), (3072, 2048))?.localizedDescription
        == "The moodboard picture is 1536×1024, smaller than this image (3072×2048).")
    #expect(
      failure((90, 50), (128, 128))?.localizedDescription == "The moodboard picture is 90×50 and this image 128×128, so they don't line up.",
      "too small for any size on the grid")
    #expect(failure((0, 0), (128, 128)) != nil)
  }

  @Test func suggestedSizesLineUp() throws {
    let large = try #require(Snapback.suggestedSize(picture: (6000, 4000), near: (1280, 832), maxSide: 4096))
    #expect(large == (1536, 1024), "the nearest one the one-click takes")
    for (picture, near, expected) in [
      ((3000, 2000), (1280, 832), (1536, 1024)), ((6000, 4000), (2880, 1856), (2880, 1920)), ((4000, 3000), (1024, 1024), (1536, 1152)),
    ] {
      let size = try #require(Snapback.suggestedSize(picture: picture, near: near, maxSide: 4096))
      #expect(size == expected)
    }
    // Every size on the grid is smaller than this picture.
    let smaller = try #require(Snapback.suggestedSize(picture: (1000, 700), near: (1024, 768), maxSide: 4096))
    #expect(smaller == (832, 576))
    let limited = try #require(Snapback.suggestedSize(picture: (6000, 4000), near: (6016, 4096), maxSide: 2048))
    #expect(limited.width <= 2048 && limited.height <= 2048)
    for picture in [(1536, 864), (4000, 3000), (1100, 1536), (2048, 877)] {
      guard let size = Snapback.suggestedSize(picture: picture, near: (1024, 1024), maxSide: 4096) else { continue }
      #expect(size.width % 64 == 0 && size.height % 64 == 0 && Snapback.lineUp(picture: picture, image: size) == nil, "\(picture)")
    }
  }

  /// A picture at the image's size is compared as it is; a larger one is resized to it; one with
  /// transparent areas is refused.
  @Test func theOriginalIsThePicture() async throws {
    let picture = try CanvasRefineTests.pattern(width: 96, height: 64)
    let same = try await Snapback.reference(picture, width: 96, height: 64)
    #expect(try #require(Snapback.rgb8(same)).rgb == #require(Snapback.rgb8(picture)).rgb)

    let small = try await Snapback.reference(picture, width: 48, height: 32)
    let expected = try Resample.resizeRGB8(#require(Snapback.rgb8(picture)).rgb, width: 96, height: 64, toWidth: 48, height: 32)
    #expect(small.width == 48 && small.height == 32)
    #expect(try #require(Snapback.rgb8(small)).rgb == expected)

    let context = try #require(
      CGContext(
        data: nil, width: 96, height: 64, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 48, height: 64))
    let half = try #require(context.makeImage())
    await #expect(throws: Snapback.Failure.transparentReference) { try await Snapback.reference(half, width: 96, height: 64) }
  }

  /// Where the brush erases a change, the picture's own pixels come back exactly.
  @Test func erasedChangesBringBackThePicture() async throws {
    let picture = try CanvasRefineTests.pattern(width: 192, height: 128)
    let original = try await Snapback.reference(picture, width: 96, height: 64)
    let reference = try #require(Snapback.rgb8(original)).rgb
    var made = reference
    for y in 16..<48 {
      for x in 24..<72 {
        let i = (y * 96 + x) * 3
        made[i] = 255 - made[i]
        made[i + 1] = 200
        made[i + 2] = 10
      }
    }
    let edited = try #require(Snapback.cgImage(rgb: made, width: 96, height: 64))
    let stroke = CanvasMask.Stroke(kind: .brush, points: [CGPoint(x: 40, y: 32), CGPoint(x: 56, y: 32)], radius: 6)
    let options = Snapback.Options(changeThreshold: 15, blur: 2, feather: 8, shadeMatch: false, erased: CanvasMask(strokes: [stroke]))
    let (kept, _) = try await Snapback.keepingUnchanged(edited, original: original, options: options)
    let pixels = try #require(Snapback.rgb8(kept)).rgb
    let covered = CanvasMask(strokes: [stroke]).coverage(width: 96, height: 64)
    let under = covered.indices.filter { covered[$0] != 0 }
    #expect(!under.isEmpty && under.allSatisfy { pixels[$0 * 3..<$0 * 3 + 3] == reference[$0 * 3..<$0 * 3 + 3] })
  }

  /// A record says its original is a moodboard picture; one that names no original at all is
  /// damaged, and none.
  @Test func recordsAMoodboardOriginal() throws {
    let encoder = JSONEncoder(), decoder = JSONDecoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    let record = Snapback.Record(options: .init(), originalTensorId: nil, restored: 0.5)
    let data = try encoder.encode(record)
    #expect(String(decoding: data, as: UTF8.self).contains(#""original_is_moodboard":true"#))
    #expect(try decoder.decode(Snapback.Record.self, from: data) == record)
    for damaged in ["{}", #"{"original_is_moodboard":false}"#, #"{"original_tensor_id":0,"original_is_moodboard":true}"#, #"{"original_tensor_id":"x"}"#] {
      #expect(throws: (any Error).self, "\(damaged)") { try decoder.decode(Snapback.Record.self, from: Data(damaged.utf8)) }
    }
    let named = try encoder.encode(Snapback.Record(options: .init(), originalTensorId: 7))
    #expect(!String(decoding: named, as: UTF8.self).contains("moodboard"))
  }

  @Test func jobsKeepAMoodboardOriginal() throws {
    let job = Snapback.Job(project: "P", sourceTensorId: 20, originalTensorId: nil, options: .init())
    #expect(try JSONDecoder().decode(Snapback.Job.self, from: JSONEncoder().encode(job)) == job)
    var named = job
    named.originalTensorId = 10
    #expect(job.isSameJob(as: job) && !job.isSameJob(as: named))
  }

  /// The original is the first picture with weight, found by the step's key wherever a fork moved
  /// the step; when that picture can't be read there's none, not the next one.
  @Test func theFirstWeightedPictureIsRead() async throws {
    try await withProject { project in
      func board(_ sizes: [(Int, Float)]) throws -> [Project.MoodboardTensor] {
        try sizes.map { try Project.MoodboardTensor(tensor: #require(ImageTensor.tensor(from: CanvasRefineTests.pattern(width: $0.0, height: 8))), weight: $0.1) }
      }
      func run(_ moodboard: [Project.MoodboardTensor], after parent: Int64?) async throws -> HistoryItem {
        try await project.append(
          tensor: #require(ImageTensor.tensor(from: CanvasRefineTests.pattern(width: 8, height: 8))), model: "m", prompt: "", negativePrompt: "",
          seed: 1, settings: [:], createdAt: Date(), duration: 1, moodboard: moodboard, after: parent)
      }
      let first = try await run([], after: nil)
      let step = try await run(board([(10, 0), (12, 0.5), (14, 1)]), after: first.tensorId)
      for id in [step.id, StepID(lineage: 99, logicalTime: 99)] {
        let picture = await project.read { $0.firstReference(at: id, key: step.tensorId) }
        #expect(picture?.image.width == 12 && picture?.weight == 0.5)
      }
      #expect(await project.read { $0.firstReference(at: first.id, key: first.tensorId) == nil })
      let weightless = try await run(board([(10, 0)]), after: step.tensorId)
      #expect(await project.read { $0.firstReference(at: weightless.id, key: weightless.tensorId) == nil })
    }
  }

  private func withProject(_ body: (Project) async throws -> Void) async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "KeepUnchangedMoodboardTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try await body(Project(url: folder.appending(path: "Moodboard.sqlite3")))
  }
}
