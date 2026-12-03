import AVFoundation
import CoreGraphics
@preconcurrency import Diffusion
import Foundation
@preconcurrency import NNC

/// A clip from History that MiniMax H3 Ref2VA takes as its reference video, `<Video 1>` in the
/// prompt, with the moodboard images as Picture 1, 2, … The engine reads a canvas tensor of 22 or
/// more frames as the clip (`LocalImageGenerator`'s `referenceClipSamples`): its autoencoder takes
/// 17 n + 5 of them, and its text encoder sees two frames a second. The frames are taken as
/// MiniMax's own reference pipeline takes them (diffusers `minimax_h3` before_encoder.py
/// `_normalize_video` and encoders.py): resampled onto the model's 24 fps, cut to the length of the
/// video being made, and snapped down to 17 n + 5, never padded, so a clip shorter than the new
/// video is a shorter reference. The clip keeps its own aspect ratio: each frame is resized onto
/// the canvas MiniMax's pipeline gives it (`canvasSize`, diffusers' `resolve_canvas_size`: 768 on
/// the short edge), the size the engine puts a reference clip at too (`LocalImageGenerator`'s
/// `minimaxH3CanvasSize`), so it takes the frames as they are.
///
/// A queued job keeps only which clip (`sourceTensorId` in `project`); its frames are read and
/// prepared when it starts (`CreateModel.run`), so a long queue doesn't hold every clip in memory.
nonisolated struct ReferenceVideo: Sendable {
  /// The clip's History item (its first frame's image tensor). Nil when the frames came with the
  /// job instead, as a paired device's do.
  var sourceTensorId: Int64?
  /// The project `sourceTensorId` belongs to.
  var project: String?
  /// One per reference frame at the clip's canvas size (`canvasSize`), in order; empty until the
  /// job starts, and again once they're in `tensor`.
  var frames: [CGImage] = []
  /// The frames as the engine takes them (`ImageTensor.tensor(frames:width:height:)`), made in
  /// their place for a run on this device so the images and the tensor aren't both kept through
  /// it (`withTensor`).
  var tensor: Tensor<FloatType>?
  /// The clip's own soundtrack when its sound goes in with it (Use Clip's Sound on, and the clip
  /// has one), as MiniMax's server takes a reference video's original soundtrack: [channels,
  /// samples] PCM at the run's model's sample rate, from the clip's start. Read with the frames
  /// when the job starts (`CreateModel.run`); the engine cuts it to the run's length.
  var soundtrack: Tensor<Float>?
  /// Whether its soundtrack went in with it (read when the job started): what its labels counted,
  /// kept once the sound itself is let go (`released`), for the step's record
  /// (`ProjectMapping.Ref2VAReferenceRecord.sound`).
  var tookSound = false

  /// `samples` ([channels, samples] PCM at `sampleRate`) cut to their first `seconds`; as they are
  /// when they're no longer, or the rate or length isn't a positive number.
  static func trimmed(_ samples: Tensor<Float>, seconds: Double, sampleRate: Int) -> Tensor<Float> {
    guard samples.shape.count == 2, sampleRate > 0, seconds.isFinite, seconds > 0 else { return samples }
    let channels = samples.shape[0], count = samples.shape[1]
    let keep = Int((seconds * Double(sampleRate)).rounded(.up))
    guard keep < count, keep > 0 else { return samples }
    var trimmed = Tensor<Float>(.CPU, .WC(channels, keep))
    for channel in 0..<channels {
      for index in 0..<keep { trimmed[channel, index] = samples[channel, index] }
    }
    return trimmed
  }

  /// The shortest clip the engine takes as a reference rather than a first frame (17 + 5).
  static let minimumFrames = 22
  /// The most frames a paired device may send: 17 × 60 + 5, about 43 s at H3's 24 fps, far past
  /// the clips it makes. Bounds what an untrusted request can make this device decode.
  static let maximumFrames = 17 * 60 + 5

  /// This reference with `frames` turned into `tensor` at their size, the images let go. Nil when
  /// there are none, they aren't all one size, or they won't draw.
  func withTensor() -> ReferenceVideo? {
    guard let first = frames.first, frames.allSatisfy({ $0.width == first.width && $0.height == first.height }),
          let tensor = ImageTensor.tensor(frames: frames, width: first.width, height: first.height)
    else { return nil }
    var made = self
    made.frames = []
    made.tensor = tensor
    return made
  }

  /// This reference as a job keeps it once it has run: which clip, its frames and sound let go.
  var released: ReferenceVideo {
    var released = self
    released.frames = []
    released.tensor = nil
    released.soundtrack = nil
    return released
  }

  /// How many frames it holds, in either form.
  var frameCount: Int { tensor?.shape.first ?? frames.count }

  /// The clip's frames at `rate`, as source frame indexes, at most `limit` of them: MiniMax's
  /// resampling (`_normalize_video`), which holds source frame i over the slots from
  /// floor(i · rate / sourceRate + 0.5) to the next frame's, the last up to the slot the clip's end
  /// rounds to. A rate that isn't a positive finite number (from a damaged project) counts as
  /// `rate`.
  static func resampled(sourceCount: Int, sourceRate: Double, rate: Double, limit: Int) -> [Int] {
    guard sourceCount > 0, limit > 0 else { return [] }
    let rate = rate.isFinite && rate > 0 ? rate : 24
    let sourceRate = sourceRate.isFinite && sourceRate > 0 ? sourceRate : rate
    let scale = rate / sourceRate
    func slot(_ index: Int) -> Double { (Double(index) * scale + 0.5).rounded(.down) }
    var indices: [Int] = []
    for index in 0..<sourceCount {
      let start = slot(index), end = slot(index + 1)
      guard end > start else { continue }
      let count = min(end - start, Double(limit - indices.count))
      indices += repeatElement(index, count: Int(count))
      if indices.count >= limit { break }
    }
    return indices
  }

  /// How many frames `resampled` gives without a limit: the slot the clip's end rounds to, as
  /// the slots it covers add up to. Arithmetic, so the Create screen can ask for a long clip's
  /// length as often as it redraws.
  static func resampledCount(sourceCount: Int, sourceRate: Double, rate: Double) -> Int {
    guard sourceCount > 0 else { return 0 }
    let rate = rate.isFinite && rate > 0 ? rate : 24
    let sourceRate = sourceRate.isFinite && sourceRate > 0 ? sourceRate : rate
    let end = (Double(sourceCount) * (rate / sourceRate) + 0.5).rounded(.down)
    return end >= Double(Int.max / 2) ? Int.max / 2 : max(Int(end), 0)
  }

  /// How many frames the reference is for a run of `numFrames` when the clip has `available` at
  /// 24 fps: as many as both have, snapped down to 17 n + 5 (encoders.py); 0 when that's under
  /// `minimumFrames`, a clip too short to be one.
  static func length(available: Int, numFrames: Int) -> Int {
    let frames = min(available, numFrames)
    return frames >= minimumFrames ? (frames - 5) / 17 * 17 + 5 : 0
  }

  /// Whether `count` frames are a whole reference: 17 n + 5, at least `minimumFrames`.
  static func isLength(_ count: Int) -> Bool { count >= minimumFrames && (count - 5) % 17 == 0 }

  /// The source frame of each reference frame for a run of `numFrames` at `rate`, for a clip of
  /// `sourceCount` frames at `sourceRate` (`resampled`, then `length`); none for a clip too short.
  static func sourceIndices(numFrames: Int, rate: Double, sourceCount: Int, sourceRate: Double) -> [Int] {
    let resampled = resampled(sourceCount: sourceCount, sourceRate: sourceRate, rate: rate, limit: max(numFrames, 0))
    return Array(resampled.prefix(length(available: resampled.count, numFrames: numFrames)))
  }

  /// MiniMax H3's canvas for a clip of `width`×`height`, as diffusers' `resolve_canvas_size`
  /// makes it with the released checkpoint's settings (and the engine's `minimaxH3CanvasSize`):
  /// the short edge at 768, the area capped at 768 × 1344, each side rounded to the nearest
  /// multiple of 32 (half to even, as Python rounds), at least 32; the ratio held to 1:4–4:1
  /// (a clip outside that is refused first, `problem`). A size already on such a canvas
  /// (`isCanvasSize`) stays as it is, as the engine leaves it: rounding can put a canvas past the
  /// cap, and putting it on a canvas again would shrink it.
  static func canvasSize(width: Int, height: Int) -> (width: Int, height: Int) {
    if isCanvasSize(width: width, height: height) { return (width, height) }
    let shortEdge = 768.0, maxPixels = 768.0 * 1344, multiple = 32.0
    let ratio = min(max(Double(max(width, 1)) / Double(max(height, 1)), 1.0 / 4), 4)
    var canvas = ratio >= 1 ? (width: shortEdge * ratio, height: shortEdge) : (width: shortEdge, height: shortEdge / ratio)
    let area = canvas.width * canvas.height
    if area > maxPixels {
      let scale = (maxPixels / area).squareRoot()
      canvas = (canvas.width * scale, canvas.height * scale)
    }
    func rounded(_ value: Double) -> Int { max(Int(multiple), Int((value / multiple).rounded(.toNearestOrEven) * multiple)) }
    return (rounded(canvas.width), rounded(canvas.height))
  }

  /// Whether `width`×`height` is one of `canvasSize`'s canvases, as the engine's
  /// `isMiniMaxH3CanvasSize` decides: sides multiples of 32, the ratio within 1:4–4:1, and either
  /// the short edge at 768 with the area at most the cap, or the area at the cap, within what
  /// rounding each side to 32 can add or take. Also what a paired device's frames must be.
  static func isCanvasSize(width: Int, height: Int) -> Bool {
    guard width > 0, height > 0, width % 32 == 0, height % 32 == 0, width * 4 >= height, height * 4 >= width
    else { return false }
    let maxPixels = 768 * 1344
    let area = width * height
    let slack = 16 * (width + height) + 256
    return (min(width, height) == 768 && area <= maxPixels + slack) || abs(area - maxPixels) <= slack
  }

  /// Whether a clip of `width`×`height` is a shape MiniMax H3 takes: 1:4 to 4:1, as diffusers'
  /// `resolve_canvas_size` requires (it refuses others rather than squash them).
  static func isTakenShape(width: Int, height: Int) -> Bool {
    width > 0 && height > 0 && width * 4 >= height && height * 4 >= width
  }

  /// `image` resized onto its clip's canvas (`canvasSize`), opaque, with high-quality
  /// interpolation, as MiniMax's pipeline resizes each frame (no crop).
  static func frame(_ image: CGImage) -> CGImage? {
    let size = canvasSize(width: image.width, height: image.height)
    guard let context = CGContext(
      data: nil, width: size.width, height: size.height, bitsPerComponent: 8, bytesPerRow: size.width * 4,
      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { return nil }
    context.interpolationQuality = .high
    context.draw(image, in: CGRect(x: 0, y: 0, width: size.width, height: size.height))
    return context.makeImage()
  }

  /// An imported video's frames (`Media`) for a run of `numFrames` at `rate`: its `sourceCount`
  /// frames at `sourceRate` resampled and cut as `sourceIndices` does, each read from the file in
  /// the middle of its time with zero tolerance, upright and in SDR (`Media.generator`), and
  /// prepared as `frame(_:)` does; a frame shown more than once is the same image.
  /// The file may hold fewer frames than its record says: the reference ends at the last that
  /// reads, snapped down again, and one too short for that is refused.
  @concurrent static func fileFrames(
    url: URL, sourceCount: Int, sourceRate: Double, numFrames: Int, rate: Double
  ) async throws -> [CGImage] {
    let indices = sourceIndices(numFrames: numFrames, rate: rate, sourceCount: sourceCount, sourceRate: sourceRate)
    guard !indices.isEmpty else { throw Failure.tooShort }
    let generator = Media.generator(for: url)
    let sourceRate = sourceRate.isFinite && sourceRate > 0 ? sourceRate : rate
    // The file's own length, not the record's: past it the generator gives the last frame again.
    let duration = (try? await AVURLAsset(url: url).load(.duration).seconds) ?? .infinity
    var frames: [CGImage] = []
    frames.reserveCapacity(indices.count)
    var last: (index: Int, frame: CGImage)?
    var lastTime: CMTime?
    for index in indices {
      try Task.checkCancellation()
      if let last, last.index == index {
        frames.append(last.frame)
        continue
      }
      let seconds = (Double(index) + 0.5) / sourceRate
      if seconds >= duration, !frames.isEmpty { break }
      guard let image = try? await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600_000)) else {
        if frames.isEmpty { throw Media.Failure.invalidVideo }
        break
      }
      // A variable frame rate can put two slots on one frame of the file: the same image again.
      if let lastTime, let previous = last?.frame, image.actualTime == lastTime {
        last = (index, previous)
        frames.append(previous)
        continue
      }
      lastTime = image.actualTime
      guard let frame = frame(image.image) else { throw Failure.unreadable }
      last = (index, frame)
      frames.append(frame)
    }
    let kept = length(available: frames.count, numFrames: numFrames)
    guard kept > 0 else { throw Failure.tooShort }
    return Array(frames.prefix(kept))
  }

  /// Why a run can't take a reference video, or nil when it can. `numFrames` is the length the
  /// run makes (snapped to the model's counts); `clipFrames`, when known, how many frames the clip
  /// has at 24 fps. The CLI refuses the same strengths below 1 and runs under 22 frames: the clip
  /// is a reference for a video made from noise, and the engine reads a shorter one as a first
  /// frame. `takesReferences` is the model's `VideoModel.takesReferences`.
  ///
  /// An audio file may go with the clip, though the CLI refuses `--video` with `--audio`: MiniMax's
  /// Ref2VA takes video and audio references together, and the engine takes them all, the clip's
  /// own soundtrack too, in request order (`MiniMaxH3References`, `GenerationEngine.generateVideo`).
  /// The Create screen checks the references together (`Ref2VAReferences.problem`).
  static func problem(
    takesReferences: Bool, strength: Float, numFrames: Int, clipFrames: Int? = nil,
    clipSize: (width: Int, height: Int)? = nil
  ) -> String? {
    guard takesReferences else {
      return "Only MiniMax H3 Ref2VA takes a video as a reference."
    }
    if !(strength >= 1) {
      return "A reference video needs Strength 100%: the new video is made from noise, with the clip as its reference."
    }
    if numFrames < minimumFrames {
      return "A reference video needs a Length of at least \(minimumFrames) frames."
    }
    if let clipSize, !isTakenShape(width: clipSize.width, height: clipSize.height) {
      return Failure.badShape.errorDescription
    }
    if let clipFrames, clipFrames < minimumFrames {
      return "The clip is too short to be a reference video: it needs \(minimumFrames) frames at 24 fps, about a second."
    }
    return nil
  }

  enum Failure: LocalizedError {
    /// The clip is gone from the project (deleted while the job waited, or another project).
    case sourceMissing
    /// The clip is there, but some of its frames didn't read or decode.
    case unreadable
    /// The clip has fewer than `minimumFrames` frames at 24 fps.
    case tooShort
    /// The clip is wider than 4:1 or taller than 1:4.
    case badShape
    /// The clip has a soundtrack, but it didn't read.
    case soundUnreadable
    /// The clip's record says it has sound (what the screen labelled it by, "Audio k · Video k"),
    /// but its file has none to send: running without it would give the prompt other labels.
    case noSound

    var errorDescription: String? {
      switch self {
      case .sourceMissing: "The reference video is no longer in this project."
      case .unreadable: "The reference video's frames couldn't be read."
      case .tooShort: "The reference video is too short: it needs 22 frames at 24 fps, about a second."
      case .badShape: "The clip's shape is outside the 1:4 to 4:1 MiniMax H3 takes, so it can't be a reference video."
      case .soundUnreadable: "The reference video's sound couldn't be read. Turn off Use Clip's Sound to use the clip without it."
      case .noSound:
        "A reference video's file has no sound, though it was listed with some, so its labels would change. Turn off Use Clip's Sound to use it without."
      }
    }
  }
}
