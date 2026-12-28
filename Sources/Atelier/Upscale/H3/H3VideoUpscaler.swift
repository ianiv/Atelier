import CoreGraphics
@preconcurrency import Diffusion
import Foundation
@preconcurrency import LocalImageGenerator
@preconcurrency import ModelZoo
@preconcurrency import NNC
import Synchronization

/// MiniMax H3 making a video larger: the engine encodes it with H3's VAE, enlarges the latents with
/// the community upscaler, runs a light second pass with an H3 video model, and decodes
/// (`LocalImageGenerator.upscaleVideo`).
nonisolated struct H3VideoUpscaler: Sendable {
  /// The largest result, either way round: 4K, with room for 16:9's H3 grid size.
  static let longestSide = 3840
  static let pixelLimit = 3840 * 2176
  static let limitDescription = "H3 makes videos up to 4K (3840×2176)"

  let job: MiniMaxH3VideoUpscale

  /// `width`×`height` made `size`, with the files in the models folders.
  init(width: Int, height: Int, size: (width: Int, height: Int), settings: H3UpscaleSettings, seed: UInt32) {
    job = MiniMaxH3VideoUpscale(
      width: width, height: height, outputWidth: size.width, outputHeight: size.height,
      secondPass: settings.secondPassModel.map { .subtle(model: $0) } ?? .off,
      upscalerPath: H3UpscalerFiles.upscaler.path,
      // Without a second pass there's no model to name its VAE.
      autoencoder: settings.secondPassModel == nil ? H3UpscalerFiles.vaeName : nil,
      seed: seed)
  }

  static func fits(_ size: (width: Int, height: Int)) -> Bool {
    max(size.width, size.height) <= longestSide && size.width * size.height <= pixelLimit
  }

  /// The largest result of the video's own shape, with even sides, which video files need; its own
  /// size when that isn't at least the engine's smallest scale.
  static func largestSize(width: Int, height: Int) -> (width: Int, height: Int) {
    guard width > 0, height > 0 else { return (width, height) }
    let long = max(width, height), short = min(width, height)
    let scale = min(
      MiniMaxH3VideoUpscale.scales.upperBound, Double(longestSide) / Double(long),
      (Double(pixelLimit) / Double(width * height)).squareRoot())
    guard scale >= MiniMaxH3VideoUpscale.scales.lowerBound else { return (width, height) }
    func even(_ value: Double) -> Int { Int((value / 2).rounded()) * 2 }
    var longSide = Int(Double(long) * scale / 2 + 1e-6) * 2
    var shortSide = even(Double(short) * Double(longSide) / Double(long))
    while longSide * shortSide > pixelLimit {
      longSide -= 2
      shortSide = even(Double(short) * Double(longSide) / Double(long))
    }
    return width >= height ? (longSide, shortSide) : (shortSide, longSide)
  }

  /// Why a video this size can't be made `scale` times larger; nil when it can.
  static func sizeProblem(width: Int, height: Int, scale: Double) -> String? {
    let least = MiniMaxH3VideoUpscale.minimumSourceSide
    guard min(width, height) >= least else { return "H3 takes videos at least \(least) pixels each way." }
    if fits(ClipUpscale.outputSize(width: width, height: height, scale: scale, method: .h3)) { return nil }
    return ClipUpscale.offeredScales(width: width, height: height, method: .h3).isEmpty
      ? "\(limitDescription), so this one is too large to upscale." : "\(limitDescription); pick a smaller scale."
  }

  /// A rough time in seconds on an M5 Max, for the sheets and the Queue.
  static func estimatedSeconds(
    width: Int, height: Int, size: (width: Int, height: Int), frames: Int, settings: H3UpscaleSettings, modelBytes: Int64
  ) -> Double {
    guard frames > 0 else { return 0 }
    return H3VideoUpscaler(width: width, height: height, size: size, settings: settings, seed: 0).job
      .estimatedSeconds(shots: [0..<frames], modelBytes: settings.secondPassModel == nil ? 0 : modelBytes)
  }

  static func title(_ phase: MiniMaxH3VideoUpscale.Phase) -> String {
    switch phase {
    case .preparing: "Preparing…"
    case .encoding: "Encoding the video…"
    case .secondPass: "Second pass…"
    case .decoding: "Decoding the larger video…"
    }
  }

  /// Tells the reports worth showing from the many that change nothing on screen.
  struct ProgressSteps {
    private var last: (phase: MiniMaxH3VideoUpscale.Phase, step: Int)?

    mutating func isNew(_ update: MiniMaxH3VideoUpscale.Progress) -> Bool {
      let step = Int(update.fraction * 1000)
      if let last, last == (update.phase, step) { return false }
      last = (update.phase, step)
      return true
    }
  }

  /// About how long is left, `sinceProgress` seconds after a job reported `fraction` of its work
  /// done at `elapsed` seconds. The engine can take minutes between reports, so the pace so far
  /// counts for as much as is done and the estimate (`expected`) for the rest, and a report that's
  /// late leaves the time where it is instead of counting down to nothing.
  static func remaining(expected: Double, fraction: Double, elapsed: Double, sinceProgress: Double) -> Double {
    let done = min(max(fraction, 0), 1)
    let pace = done > 0 ? elapsed / done : expected
    let left = (1 - done) * ((1 - done) * expected + done * pace)
    return max(left - max(sinceProgress, 0), left * 0.2)
  }

  /// The engine's failures in words; other errors as they are.
  static func worded(_ error: Error) -> Error {
    guard let failure = error as? MiniMaxH3VideoUpscale.Failure else { return error }
    if case .cancelled = failure { return CancellationError() }
    return Failure(errorDescription: message(failure))
  }

  struct Failure: LocalizedError, Equatable {
    var errorDescription: String?
  }

  static func message(_ failure: MiniMaxH3VideoUpscale.Failure) -> String {
    switch failure {
    case .upscalerMissing: H3UpscalerFiles.Failure.missing.localizedDescription
    case .upscalerUnusable:
      "The H3 upscaler in \(H3UpscalerFiles.folderName) is damaged. Delete that folder from the models folder and download it again."
    case .modelMissing(let file) where file == H3UpscalerFiles.vaeName: H3UpscalerFiles.Failure.missingVAE.localizedDescription
    case .modelMissing(let file):
      "\(ModelZoo.specificationForModel(file)?.name ?? file) isn't in the models folder. Download it in Models, or choose another H3 Model or Second Pass Off."
    case .notAnH3VideoModel(let file):
      "\(ModelZoo.specificationForModel(file)?.name ?? file) isn't a MiniMax H3 video model. Choose another H3 Model."
    case .autoencoderUnusable(let file) where file == H3UpscalerFiles.vaeName:
      "MiniMax H3's VAE (\(file)) is damaged. Delete it from the models folder, then click Download H3 Upscaler, which downloads it again."
    // One that came with an imported model.
    case .autoencoderUnusable(let file):
      "\(file), the VAE this H3 Model uses, can't be read or has no encoder, which upscaling needs. Choose another H3 Model or Second Pass Off."
    case .autoencoderNeeded: H3UpscalerFiles.Failure.missingVAE.localizedDescription
    case .unsupportedSize: "H3 can't make this video that size. Pick another scale."
    case .invalidShots, .wrongFrame: "The video's frames couldn't be read."
    case .generationFailed: "H3 stopped without a result. Try again; if it happens again, choose another H3 Model."
    case .cancelled: "Stopped."
    }
  }
}

/// What `GenerationEngine.upscaleWithH3` reads frames from and hands the result to, on the engine's
/// queue. `frame` and `sourceFrame` each go through the video once, in order, and `frame` runs up to
/// a batch, a little over 600 frames, ahead, so the two never share a reader.
nonisolated protocol H3FrameStream: Sendable {
  func frame(_ index: Int) throws -> Tensor<FloatType>
  func sourceFrame(_ index: Int) throws -> Tensor<FloatType>
  func write(_ index: Int, _ frame: Tensor<FloatType>) throws
}

/// A History clip's frames and its result, each in a file. All of the clip is read before the engine
/// starts (`read`), so what happens to its project meanwhile, a rename or the clip's delete, doesn't
/// reach a run that can take hours.
final nonisolated class H3ClipFrames: H3FrameStream {
  /// Gives a frame of the clip; throws, or gives nil, when it isn't there.
  typealias Read = @Sendable (_ index: Int) async throws -> CGImage?

  private let source: FrameFile
  let output: FrameFile

  /// `project` is the file the result is to be saved in.
  init(count: Int, source: (width: Int, height: Int), size: (width: Int, height: Int), project: URL) throws {
    try FrameFile.checkSpace(
      FrameFile.neededBytes(frames: count, source: source, result: size),
      temporary: FrameFile.Disk(holding: FileManager.default.temporaryDirectory),
      project: FrameFile.Disk(holding: project.deletingLastPathComponent()))
    self.source = try FrameFile(width: source.width, height: source.height)
    output = try FrameFile(width: size.width, height: size.height)
  }

  /// Reads the clip's `count` frames, and gives its shots.
  @concurrent func read(count: Int, _ read: Read) async throws -> [Range<Int>] {
    var cuts = ShotCuts()
    for index in 0..<count {
      try Task.checkCancellation()
      let image: CGImage?
      do {
        image = try await read(index)
      } catch {
        // A stop can be why there's no frame.
        try Task.checkCancellation()
        throw error
      }
      try Task.checkCancellation()
      try autoreleasepool {
        guard let tensor = image.flatMap(ImageTensor.tensor(from:)) else { throw ProjectError.badImage }
        try source.append(tensor)
        cuts.add(ShotCuts.thumbnail(of: tensor))
      }
    }
    return ShotCuts.shots([0..<count], cuts: cuts.cuts)
  }

  func frame(_ index: Int) throws -> Tensor<FloatType> { try source.frame(index) }
  func sourceFrame(_ index: Int) throws -> Tensor<FloatType> { try source.frame(index) }

  func write(_ index: Int, _ frame: Tensor<FloatType>) throws {
    guard index == output.count else { throw ProjectError.badImage }
    try output.append(frame)
  }
}

/// Waits for async work from code that's synchronous on the engine's queue. That queue is the
/// engine's alone, so blocking it holds up no other work. Never call this from async code: there it
/// would block one of the threads Swift tasks share.
nonisolated enum EngineQueueWait {
  static func value<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) throws -> T {
    let done = DispatchSemaphore(value: 0)
    let result = Mutex<Result<T, Error>?>(nil)
    Task(priority: .userInitiated) {
      let outcome: Result<T, Error>
      do { outcome = try .success(await work()) } catch { outcome = .failure(error) }
      result.withLock { $0 = outcome }
      done.signal()
    }
    done.wait()
    guard let outcome = result.withLock({ $0 }) else { throw ClipVideoError.cantWrite }
    return try outcome.get()
  }
}
