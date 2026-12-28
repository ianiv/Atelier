@testable import Atelier
import CoreGraphics
@preconcurrency import Diffusion
import Foundation
@preconcurrency import LocalImageGenerator
@preconcurrency import ModelZoo
@preconcurrency import NNC
import Synchronization
import Testing

/// Upscaling with MiniMax H3: its files, sizes, models and shots.
@Suite(.tags(.smoke))
struct H3UpscaleTests {
  private static func folder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appending(path: "H3UpscaleTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
  }

  // MARK: - Sizes

  private typealias C = ClipUpscale

  @Test func wholeScalesAreExact() {
    #expect(C.outputSize(width: 1280, height: 720, scale: 2, method: .h3) == (2560, 1440))
    #expect(C.outputSize(width: 853, height: 479, scale: 4, method: .h3) == (3412, 1916))
  }

  @Test func maxKeepsTheShape() {
    let max = C.maxFactor
    #expect(C.outputSize(width: 1280, height: 720, scale: max, method: .h3) == (3840, 2160))
    #expect(C.outputSize(width: 720, height: 1280, scale: max, method: .h3) == (2160, 3840))
    #expect(C.outputSize(width: 960, height: 544, scale: max, method: .h3) == (3840, 2176))
    #expect(C.outputSize(width: 1920, height: 1080, scale: max, method: .h3) == (3840, 2160))
    // 4× is the most, and a video too large already stays as it is.
    #expect(C.outputSize(width: 320, height: 240, scale: max, method: .h3) == (1280, 960))
    #expect(C.outputSize(width: 3840, height: 2160, scale: max, method: .h3) == (3840, 2160))
    for (width, height) in [(1277, 719), (1000, 1000), (1664, 960), (3001, 1201), (64, 1900), (1023, 767)] {
      let size = C.outputSize(width: width, height: height, scale: max, method: .h3)
      #expect(H3VideoUpscaler.fits(size) && size.width % 2 == 0 && size.height % 2 == 0, "\(size)")
      let scales = (Double(size.width) / Double(width), Double(size.height) / Double(height))
      // The shorter side, rounded to even pixels, is within one of the longer side's scale.
      let (long, short) = width >= height ? (scales.0, (height, size.height)) : (scales.1, (width, size.width))
      #expect(abs(long * Double(short.0) - Double(short.1)) <= 1, "\(size) keeps \(width)×\(height)'s shape")
      #expect(scales.0 >= 1.25 && scales.0 <= 4.01)
    }
  }

  @Test func scalesOffered() {
    #expect(C.offeredScales(width: 1280, height: 720, method: .h3) == [2, C.maxFactor])
    // 4× is 3840×2176 already, and 1080p's Max is its 2×.
    #expect(C.offeredScales(width: 960, height: 544, method: .h3) == [2, 4])
    #expect(C.offeredScales(width: 1920, height: 1080, method: .h3) == [2])
    #expect(C.offeredScales(width: 2560, height: 1440, method: .h3) == [C.maxFactor])
    #expect(C.offeredScales(width: 3840, height: 2160, method: .h3).isEmpty)
    #expect(C.offeredScales(width: 60, height: 400, method: .h3).isEmpty)
    // Within the pixel limit, but wider than 4K.
    #expect(!C.offeredScales(width: 2000, height: 400, method: .h3).contains(2))
  }

  @Test func problems() {
    func problem(_ width: Int, _ height: Int, _ scale: Double, _ missing: H3UpscalerFiles.Failure? = nil) -> String? {
      C.problem(width: width, height: height, scale: scale, method: .h3, frames: 100_000, h3Missing: { missing })
    }
    #expect(problem(1280, 720, 2) == nil)
    #expect(problem(1280, 720, C.maxFactor) == nil)
    #expect(problem(1280, 720, 4)?.contains("pick a smaller scale") == true)
    #expect(problem(3840, 2160, 2)?.contains("too large") == true)
    #expect(problem(1280, 720, C.twoAndAQuarter) != nil)
    #expect(problem(60, 400, 2)?.contains("at least 64") == true)
    #expect(problem(1280, 720, 2, .missing) == "Download the H3 upscaler to use it.")
    #expect(problem(1280, 720, 2, .missingVAE)?.contains("VAE") == true)
  }

  @Test func serversDontRunIt() {
    let server = RemoteUpscalers(flashVSR: [], superResolution: true)
    let problem = C.problem(
      width: 1280, height: 720, scale: 2, method: .h3, variant: .turbo, weights: .full, seedVR2Model: "", modelFiles: [],
      frames: nil, server: ("Studio", server), kandinskyMissing: { _ in nil }, h3Missing: { nil })
    #expect(problem?.contains("Studio") == true)
  }

  @Test func imagesArentOffered() {
    #expect(ImageUpscale(upscaler: .video(.h3, nil), scale: 2).problem(width: 512, height: 512) == "H3 upscales videos, not images.")
  }

  // MARK: - Models

  private static let models = [
    H3UpscaleModel(file: "a_fl2va.ckpt", name: "FL2VA", bytes: 20, isHyperFlow: false),
    H3UpscaleModel(file: "b_ref2va.ckpt", name: "Ref2VA", bytes: 10, isHyperFlow: false),
    H3UpscaleModel(file: "c_hyperflow.ckpt", name: "HyperFlow", bytes: 40, isHyperFlow: true),
    H3UpscaleModel(file: "d_hyperflow_i8x.ckpt", name: "HyperFlow 8-bit", bytes: 15, isHyperFlow: true),
  ]

  @Test func modelChoice() {
    #expect(H3UpscaleModel.resolved("", in: Self.models) == "d_hyperflow_i8x.ckpt")
    #expect(H3UpscaleModel.resolved("a_fl2va.ckpt", in: Self.models) == "a_fl2va.ckpt")
    #expect(H3UpscaleModel.resolved("gone.ckpt", in: Array(Self.models.prefix(2))) == "b_ref2va.ckpt")
    #expect(H3UpscaleModel.resolved("gone.ckpt", in: []) == "")
  }

  @MainActor @Test func withoutAModelThereIsNoSecondPass() {
    let none = UpscaleControls.h3(secondPass: .subtle, model: "gone.ckpt", models: [])
    #expect(none.secondPass == .off && none.secondPassModel == nil)
    #expect(UpscaleControls.h3Note(models: [], isLoaded: true).contains("Off works without one"))
    #expect(UpscaleControls.h3Note(models: Self.models, isLoaded: true).contains("LoRAs"))
    let some = UpscaleControls.h3(secondPass: .subtle, model: "", models: Self.models)
    #expect(some.secondPassModel == "d_hyperflow_i8x.ckpt")
    // Off keeps the model chosen, for when Subtle is back.
    let off = UpscaleControls.h3(secondPass: .off, model: "a_fl2va.ckpt", models: Self.models)
    #expect(off.model == "a_fl2va.ckpt" && off.secondPassModel == nil)
  }

  @Test func onlyH3VideoModels() {
    let listed: [(file: String, name: String, version: ModelVersion)] = [
      ("h3upscaletests_imported_f16.ckpt", "Imported", .minimaxH3),
      ("h3upscaletests_merged_f16.ckpt", "FL2VA + LoRA", .minimaxH3),
      ("h3upscaletests_merged_i8x.ckpt", "FL2VA + LoRA (8-bit S)", .minimaxH3),
      ("h3upscaletests_image_i8x.ckpt", "H3 Image", .minimaxH3Image),
      ("h3upscaletests_flux.ckpt", "FLUX", .flux1),
    ]
    for model in listed {
      ModelZoo.overrideMapping[model.file] = ModelZoo.Specification(name: model.name, file: model.file, prefix: "", version: model.version)
    }
    defer { for model in listed { ModelZoo.overrideMapping[model.file] = nil } }
    let files = listed.map(\.file) + ["h3upscaletests_not_listed.ckpt"]
    #expect(H3UpscaleModel.files(in: files) == Array(files.prefix(3)))
  }

  @MainActor @Test func choicesWaitForTheModels() {
    let saved = UpscaleControls.h3(secondPass: .subtle, model: "a_fl2va.ckpt", models: nil)
    #expect(saved == H3UpscaleSettings(secondPass: .subtle, model: "a_fl2va.ckpt"))
    #expect(UpscaleControls.h3Problem(saved, models: nil)?.contains("Looking") == true)
    #expect(UpscaleControls.h3Problem(saved, models: Self.models) == nil)
  }

  /// Models looked for among other files say nothing about these.
  @MainActor @Test func theListIsOfTheFilesItWasMadeFrom() async {
    let list = H3UpscaleModelList()
    #expect(list.models(in: []) == nil)
    await list.refresh([])
    #expect(list.models(in: []) == [])
    #expect(list.models(in: ["h3upscaletests_new.ckpt"]) == nil)
    await list.refresh(["h3upscaletests_new.ckpt"])
    #expect(list.models(in: ["h3upscaletests_new.ckpt"]) == [] && list.models(in: []) == nil)
  }

  @MainActor @Test func modelsMissingFilesSaySo() {
    var models = Self.models
    models[0].missing = ["te.ckpt"]
    let settings = H3UpscaleSettings(secondPass: .subtle, model: "a_fl2va.ckpt")
    let problem = UpscaleControls.h3Problem(settings, models: models)
    #expect(problem?.contains("FL2VA needs te.ckpt, which isn't") == true)
    models[0].missing.append("vae.ckpt")
    #expect(UpscaleControls.h3Problem(settings, models: models)?.contains("te.ckpt and vae.ckpt, which aren't") == true)
    #expect(UpscaleControls.h3Problem(H3UpscaleSettings(secondPass: .off, model: "a_fl2va.ckpt"), models: models) == nil)
    #expect(UpscaleControls.h3Problem(H3UpscaleSettings(secondPass: .subtle, model: "b_ref2va.ckpt"), models: models) == nil)
  }

  @Test func theEngineGetsWhatWasChosen() {
    let subtle = H3VideoUpscaler(
      width: 1280, height: 720, size: (3840, 2160), settings: H3UpscaleSettings(secondPass: .subtle, model: "m.ckpt"), seed: 7).job
    #expect(subtle.secondPass == .subtle(model: "m.ckpt") && subtle.autoencoder == nil && subtle.seed == 7)
    #expect(subtle.outputWidth == 3840 && subtle.outputHeight == 2160)
    let off = H3VideoUpscaler(
      width: 1280, height: 720, size: (2560, 1440), settings: H3UpscaleSettings(secondPass: .off, model: "m.ckpt"), seed: 7).job
    #expect(off.secondPass == .off && off.autoencoder == H3UpscalerFiles.vaeName)
  }

  @Test func estimatesGrowWithTheWork() {
    func seconds(_ frames: Int, _ scale: Int, _ secondPass: H3SecondPass) -> Double {
      TimelineUpscale(
        method: .h3, scale: scale, variant: .turbo, h3: H3UpscaleSettings(secondPass: secondPass, model: "m.ckpt"),
        h3ModelBytes: 15_000_000_000
      ).estimatedSeconds(frames: frames, width: 960, height: 544)
    }
    #expect(seconds(124, 2, .subtle) > 0)
    #expect(seconds(1240, 2, .subtle) > seconds(124, 2, .subtle))
    #expect(seconds(124, 4, .subtle) > seconds(124, 2, .subtle))
    #expect(seconds(124, 2, .subtle) > seconds(124, 2, .off))
    #expect(seconds(0, 2, .subtle) == 0)
  }

  @Test func showsOnlyProgressThatChanges() {
    var steps = H3VideoUpscaler.ProgressSteps()
    var shown = 0
    for tile in 0...100_000 where steps.isNew(.init(phase: .decoding, fraction: Double(tile) / 100_000)) { shown += 1 }
    #expect(shown == 1001)
    let changed = steps.isNew(.init(phase: .encoding, fraction: 1)), again = steps.isNew(.init(phase: .encoding, fraction: 1))
    #expect(changed && !again)
  }

  @Test func timeLeftStaysSensible() {
    func left(_ fraction: Double, _ elapsed: Double, _ since: Double) -> Double {
      H3VideoUpscaler.remaining(expected: 1000, fraction: fraction, elapsed: elapsed, sinceProgress: since)
    }
    #expect(left(0, 0, 0) == 1000)
    #expect(left(0, 0, 60) == 940)
    // Twice as slow as expected: the pace counts more the further it is.
    #expect(abs(left(0.5, 1000, 0) - 750) < 1)
    #expect(left(0.9, 1800, 0) > 180 && left(0.9, 1800, 0) < 200)
    // A step that takes longer than all that was left never brings it to zero, and it never grows meanwhile.
    #expect(left(0.5, 500, 5000) == 100)
    #expect(left(1, 1000, 0) == 0)
  }

  // MARK: - Saved queues and older peers

  @Test func savedJobsDecode() throws {
    let old = try JSONDecoder().decode(
      ClipUpscale.self, from: Data(#"{"method":"seedVR2","scale":2,"sourceTensorId":7,"seedVR2Model":"seedvr2_7b_i8x.ckpt"}"#.utf8))
    #expect(old.h3 == nil)
    let new = ClipUpscale(
      method: .h3, scale: 0, sourceTensorId: 1, h3: H3UpscaleSettings(secondPass: .subtle, model: "m.ckpt"))
    let data = try JSONEncoder().encode(new)
    #expect(try JSONDecoder().decode(ClipUpscale.self, from: data) == new)
    #expect(String(decoding: data, as: UTF8.self).contains(#""secondPass":"subtle""#))
  }

  // MARK: - Shots

  private static func noise(_ seed: UInt64, level: Float = 0.5) -> [Float] {
    var state = seed &* 0x9E37_79B9_7F4A_7C15 | 1
    return (0..<(ShotCuts.width * ShotCuts.height)).map { _ in
      state ^= state << 13
      state ^= state >> 7
      state ^= state << 17
      return level * Float(state % 1000) / 1000 + 0.25
    }
  }

  private static func cuts(_ frames: [[Float]]) -> [Int] {
    var cuts = ShotCuts()
    frames.forEach { cuts.add($0) }
    return cuts.cuts
  }

  @Test func findsHardCuts() {
    let a = Self.noise(1), b = Self.noise(2)
    func drift(_ frame: [Float], _ index: Int) -> [Float] { frame.map { $0 + Float(index) * 0.002 } }
    #expect(Self.cuts((0..<10).map { drift(a, $0) } + (0..<10).map { drift(b, $0) }) == [10])
    // A cut right after the first frame, and right before the last.
    #expect(Self.cuts([a] + (0..<8).map { drift(b, $0) } + [a]) == [1, 9])
  }

  @Test func leavesFadesFlashesAndMotionAlone() {
    let a = Self.noise(1), b = Self.noise(2)
    for length in [1, 2, 3, 8, 24] {
      let fade = (0...length + 1).map { step in
        let mix = Float(step) / Float(length + 1)
        return zip(a, b).map { $0 * (1 - mix) + $1 * mix }
      }
      #expect(Self.cuts(Array(repeating: a, count: 6) + fade + Array(repeating: b, count: 6)).isEmpty, "\(length)-frame fade")
    }
    let flash = a.map { $0 + 0.5 }
    #expect(Self.cuts(Array(repeating: a, count: 5) + [flash] + Array(repeating: a, count: 5)).isEmpty)
    // Everything changes on every frame.
    #expect(Self.cuts((1...12).map { Self.noise(UInt64($0)) }).isEmpty)
    #expect(Self.cuts([a]).isEmpty)
    #expect(Self.cuts([]).isEmpty)
  }

  @Test func shotsCoverTheVideo() {
    #expect(ShotCuts.shots([0..<50], cuts: []) == [0..<50])
    #expect(ShotCuts.shots([0..<50, 50..<51, 51..<90], cuts: [50, 70]) == [0..<50, 50..<51, 51..<70, 70..<90])
    #expect(ShotCuts.shots([0..<10], cuts: [0, 10, 12]) == [0..<10])
    #expect(ShotCuts.shots([], cuts: [3]).isEmpty)
  }

  @Test func thumbnailsMeasureGray() {
    var white = Tensor<FloatType>(.CPU, .NHWC(1, 65, 97, 3))
    white.withUnsafeMutableBytes { $0.bindMemory(to: FloatType.self).update(repeating: 1) }
    let thumbnail = ShotCuts.thumbnail(of: white)
    #expect(thumbnail.count == ShotCuts.width * ShotCuts.height)
    #expect(thumbnail.allSatisfy { abs($0 - 1) < 0.001 })
  }

  // MARK: - A clip's frames

  private static func image(_ level: Int) -> CGImage? {
    var tensor = Tensor<FloatType>(.CPU, .NHWC(1, 64, 96, 3))
    tensor.withUnsafeMutableBytes { $0.bindMemory(to: FloatType.self).update(repeating: FloatType(Float(level) / 127.5 - 1)) }
    return ImageTensor.cgImage(from: tensor)
  }

  private static func clipFrames(_ count: Int) throws -> H3ClipFrames {
    try H3ClipFrames(
      count: count, source: (96, 64), size: (192, 128), project: FileManager.default.temporaryDirectory.appending(path: "P.sqlite3"))
  }

  /// Every frame is read once, before the engine asks for any.
  @Test func keepsTheClipsFrames() async throws {
    let reads = Counter()
    let frames = try Self.clipFrames(5)
    let shots = try await frames.read(count: 5) { index in
      reads.add()
      return Self.image(index * 20)
    }
    #expect(shots == [0..<5] && reads.count == 5)
    for index in 0..<5 {
      for tensor in try [frames.frame(index), frames.sourceFrame(index)] {
        #expect(abs(Float(tensor[0, 0, 0, 0]) - (Float(index * 20) / 127.5 - 1)) < 0.01)
      }
    }
    #expect(reads.count == 5)
  }

  /// A stop while a frame is being read is a stop, though the frame didn't come.
  @Test func aStopWhileReadingIsAStop() async throws {
    let frames = try Self.clipFrames(5)
    let task = Task {
      try await frames.read(count: 5) { index in
        if index == 2 {
          withUnsafeCurrentTask { $0?.cancel() }
          throw CreateModel.UpscaleError.sourceMissing
        }
        return Self.image(0)
      }
    }
    await #expect(throws: CancellationError.self) { try await task.value }
    await #expect(throws: ProjectError.self) { try await Self.clipFrames(2).read(count: 2) { _ in nil } }
  }

  // MARK: - The download

  private final nonisolated class Counter: Sendable {
    private let value = Mutex(0)
    var count: Int { value.withLock { $0 } }
    func add() { value.withLock { $0 += 1 } }
  }

  /// "abc" stands for the published file.
  private static let published = Data("abc".utf8)
  private static let expected = (bytes: Int64(3), sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")

  private static func install(
    in folder: URL, serving data: Data?, converts: Bool = true, fetched: Counter
  ) async throws {
    try await H3UpscalerFiles.install(
      in: folder,
      fetch: { url, destination in
        #expect(url.absoluteString.contains(H3UpscalerFiles.revision))
        fetched.add()
        guard let data else { throw URLError(.networkConnectionLost) }
        try data.write(to: destination)
      },
      convert: { source, destination in
        guard converts else { throw CocoaError(.fileWriteOutOfSpace) }
        #expect(!FileManager.default.fileExists(atPath: destination))
        try FileManager.default.copyItem(atPath: source, toPath: destination)
      },
      expected: expected, isInstalled: { H3UpscalerFiles.size(of: $0.appending(path: H3UpscalerFiles.convertedName)) == 3 })
  }

  private static func contents(_ folder: URL) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
  }

  @Test func downloadsConvertsAndTidiesUp() async throws {
    let folder = try Self.folder().appending(path: "New")
    defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
    let fetched = Counter()
    try await Self.install(in: folder, serving: Self.published, fetched: fetched)
    #expect(Self.contents(folder) == [H3UpscalerFiles.convertedName])
    // Already there: nothing is fetched.
    try await Self.install(in: folder, serving: nil, fetched: fetched)
    #expect(fetched.count == 1)
  }

  @Test func refusesAnotherFile() async throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let fetched = Counter()
    for wrong in ["abd", "ab", "abcd"] {
      await #expect(throws: H3UpscalerFiles.Failure.wrongFile) {
        try await Self.install(in: folder, serving: Data(wrong.utf8), fetched: fetched)
      }
      #expect(Self.contents(folder).isEmpty)
    }
    try await Self.install(in: folder, serving: Self.published, fetched: fetched)
    #expect(Self.contents(folder) == [H3UpscalerFiles.convertedName])
  }

  @Test func picksUpWhereItStopped() async throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let fetched = Counter()
    await #expect(throws: URLError.self) { try await Self.install(in: folder, serving: nil, fetched: fetched) }
    // Downloaded, but not converted: the next try converts it without downloading again, over a
    // converted file that isn't whole.
    await #expect(throws: CocoaError.self) {
      try await Self.install(in: folder, serving: Self.published, converts: false, fetched: fetched)
    }
    #expect(Self.contents(folder) == [H3UpscalerFiles.sourceName])
    try Data("x".utf8).write(to: folder.appending(path: H3UpscalerFiles.convertedName))
    try await Self.install(in: folder, serving: nil, fetched: fetched)
    #expect(fetched.count == 2)
    #expect(Self.contents(folder) == [H3UpscalerFiles.convertedName])
  }

  @Test func saysWhatIsMissing() throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    #expect(H3UpscalerFiles.missing(in: folder, hasVAE: { true }) == .missing)
    #expect(H3UpscalerFiles.remainingBytes(in: folder, hasVAE: true) == H3UpscalerFiles.sourceBytes)
    #expect(H3UpscalerFiles.remainingBytes(in: folder, hasVAE: false) == H3UpscalerFiles.sourceBytes + H3UpscalerFiles.vaeBytes)
    let converted = folder.appending(path: H3UpscalerFiles.convertedName)
    try Data().write(to: converted)
    #expect(H3UpscalerFiles.missing(in: folder, hasVAE: { true }) == .missing)
    let handle = try FileHandle(forWritingTo: converted)
    try handle.truncate(atOffset: UInt64(H3UpscalerFiles.convertedBytes))
    try handle.close()
    #expect(H3UpscalerFiles.missing(in: folder, hasVAE: { false }) == .missingVAE)
    #expect(H3UpscalerFiles.missing(in: folder, hasVAE: { true }) == nil)
    #expect(H3UpscalerFiles.remainingBytes(in: folder, hasVAE: true) == 0)
  }

  @Test func failuresAreWorded() {
    #expect(H3VideoUpscaler.worded(MiniMaxH3VideoUpscale.Failure.cancelled) is CancellationError)
    #expect(H3VideoUpscaler.message(.modelMissing(H3UpscalerFiles.vaeName)).contains("VAE"))
    #expect(H3VideoUpscaler.message(.modelMissing("gone.ckpt")).contains("gone.ckpt"))
    #expect(H3VideoUpscaler.message(.autoencoderUnusable(H3UpscalerFiles.vaeName)).contains("downloads it again"))
    let imported = H3VideoUpscaler.message(.autoencoderUnusable("mine.ckpt"))
    #expect(imported.contains("mine.ckpt") && !imported.contains("ownload"))
    #expect(H3VideoUpscaler.worded(URLError(.badURL)) is URLError)
  }
}
