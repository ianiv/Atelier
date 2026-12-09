import CoreGraphics
@preconcurrency import DataModels
@preconcurrency import Diffusion
import Foundation
@preconcurrency import ModelZoo
@preconcurrency import NNC

/// Ideogram 4.6 dev: the Ideogram 4 transformer with reference-image conditioning, distilled to
/// run 12 steps without classifier-free guidance. The engine runs it as `.ideogram4`; what tells it
/// apart from 4.0 is the `.kontext` modifier its import records (4.0 files have none). The rules
/// here follow Ideogram's reference pipeline (github.com/ideogram-oss/ideogram4.6,
/// `src/ideogram4/pipeline_ideogram4_6.py` and `scheduler.py`).
nonisolated enum Ideogram46 {
  /// The engine itself picks 4.6's graph and schedule by probing the file for `ref_latent_proj`
  /// (`Ideogram4HasReferenceConditioning`); the fork's importer writes that tensor and `.kontext`
  /// together, so the modifier says the same.
  static func isIdeogram46(version: ModelVersion, modifier: SamplerModifier) -> Bool {
    version == .ideogram4 && modifier == .kontext
  }

  /// For `file` on this device or a server (`RemoteModelTraits`).
  static func isIdeogram46(_ file: String) -> Bool {
    isIdeogram46(version: RemoteModelTraits.version(of: file), modifier: RemoteModelTraits.modifier(of: file))
  }

  // MARK: Schedule

  /// Whether a 4.6 run steps on its own schedule, `V4_6_TURBO_12` (`Denoiser.LogitNormalDiscretization`
  /// at the output's pixel count): with DDIM Trailing and the sampler's own scheduler, as
  /// `LocalImageGenerator.usesIdeogram4_6Schedule` decides. That predicate also probes the file,
  /// which the modifier (`isIdeogram46`) already answers without reading it on the main actor.
  /// Resolution-Dependent Shift is skipped exactly when this holds.
  static func usesOwnSchedule(sampler: SamplerType?, scheduler: Denoiser.Scheduler) -> Bool {
    sampler == .dDIMTrailing && scheduler == .samplerDefault
  }

  /// The discretization 4.6's own schedule runs on for an output of `width` × `height` pixels.
  static func discretization(
    _ parameterization: Denoiser.Parameterization, objective: Denoiser.Objective, width: Int, height: Int
  ) -> Denoiser.LogitNormalDiscretization {
    Denoiser.LogitNormalDiscretization(
      parameterization, objective: objective,
      mean: Denoiser.LogitNormalDiscretization.ideogram4_6Mean(pixels: width * height),
      std: Denoiser.LogitNormalDiscretization.ideogram4_6Std)
  }

  // MARK: Sizes

  /// `Ideogram4_6PipelineConfig`: output sides are multiples of `patch_size * ae_scale_factor`,
  /// a reference token covers `ae_scale_factor * reference_patch_size` pixels a side, and every
  /// image, output or reference, must fit `min_image_side`...`max_image_side`,
  /// `max_image_pixels` and `max_aspect_ratio`.
  static let outputMultiple = 16
  static let referenceTokenSide = 32
  static let maxReferenceTokens = 20_480
  static let maxReferencePixels = 4_096 * 4_096
  static let minSide = 256
  static let maxSide = 8_192
  static let maxPixels = 4_096 * 4_096
  static let maxAspectRatio = 6.0

  /// A reference image's size on the reference token grid (`_snap_reference_size`): scaled down
  /// to `maxReferencePixels` when larger, then each side floored to a multiple of 32, at least 32.
  /// The reference resizes to it with bicubic filtering.
  static func snappedReferenceSize(width: Int, height: Int) -> (width: Int, height: Int) {
    guard width > 0, height > 0 else { return (referenceTokenSide, referenceTokenSide) }
    // `** 0.5` in the reference, which is pow, not sqrt.
    let scale = min(1, pow(Double(maxReferencePixels) / (Double(width) * Double(height)), 0.5))
    func snap(_ side: Int) -> Int {
      max(referenceTokenSide, Int(Double(side) * scale) / referenceTokenSide * referenceTokenSide)
    }
    return (snap(width), snap(height))
  }

  /// The tokens a reference of a snapped size takes: one per 32 × 32 pixels.
  static func referenceTokens(width: Int, height: Int) -> Int {
    (width / referenceTokenSide) * (height / referenceTokenSide)
  }

  /// Whether the model takes an image of this size (`_check_image_size`).
  static func isSupported(width: Int, height: Int) -> Bool {
    let short = min(width, height)
    let long = max(width, height)
    return short >= minSide && long <= maxSide && width * height <= maxPixels
      && Double(long) <= maxAspectRatio * Double(short)
  }

  enum SizeProblem: LocalizedError, Equatable {
    case outputNotMultiple(width: Int, height: Int)
    case outputSize(width: Int, height: Int)
    /// `index` from 1, as the moodboard counts pictures; the size before and after snapping.
    case referenceSize(index: Int, width: Int, height: Int, snapped: Size)
    /// `canvas`: the first reference is the canvas, which goes in at the output size.
    case tooManyReferenceTokens(tokens: Int, images: Int, canvas: Bool = false)

    struct Size: Equatable {
      var width: Int
      var height: Int
    }

    private static var limits: String {
      "each side from \(minSide.formatted()) to \(maxSide.formatted()) pixels, at most "
        + "\(maxPixels.formatted()) pixels (4,096 × 4,096) and an aspect ratio of 6:1 at most"
    }

    var errorDescription: String? {
      switch self {
      case .outputNotMultiple(let width, let height):
        "Ideogram 4.6 dev makes images whose sides are multiples of \(outputMultiple); \(width) × \(height) isn't."
      case .outputSize(let width, let height):
        "Ideogram 4.6 dev can't make a \(width) × \(height) image: it takes \(Self.limits)."
      case .referenceSize(let index, let width, let height, let snapped):
        "Reference image \(index) is \(width) × \(height) (\(snapped.width) × \(snapped.height) once fitted to "
          + "the model's grid), outside the sizes Ideogram 4.6 dev takes: \(Self.limits)."
      case .tooManyReferenceTokens(let tokens, let images, let canvas):
        "The \(images == 1 ? "reference image needs" : "\(images) reference images need") \(tokens.formatted()) "
          + "tokens, more than the \(maxReferenceTokens.formatted()) Ideogram 4.6 dev takes. Use fewer or "
          + (canvas
            ? "smaller reference images, or a smaller image size: the canvas counts at the output size."
            : "smaller reference images.")
      }
    }
  }

  /// Checks a run's output size and its reference images' sizes, in order, as `check_sizes` does
  /// before loading the model; returns the references' snapped sizes. `canvas`: the first
  /// reference is the canvas, at the output size.
  static func checkSizes(
    width: Int, height: Int, references: [(width: Int, height: Int)], canvas: Bool = false
  ) throws(SizeProblem) -> [(width: Int, height: Int)] {
    guard width % outputMultiple == 0, height % outputMultiple == 0 else {
      throw .outputNotMultiple(width: width, height: height)
    }
    guard isSupported(width: width, height: height) else { throw .outputSize(width: width, height: height) }
    let snapped = references.map { snappedReferenceSize(width: $0.width, height: $0.height) }
    for (index, (reference, size)) in zip(references, snapped).enumerated()
      where !isSupported(width: size.width, height: size.height)
    {
      throw .referenceSize(
        index: index + 1, width: reference.width, height: reference.height,
        snapped: SizeProblem.Size(width: size.width, height: size.height))
    }
    let tokens = snapped.reduce(0) { $0 + referenceTokens(width: $1.width, height: $1.height) }
    guard tokens <= maxReferenceTokens else { throw .tooManyReferenceTokens(tokens: tokens, images: references.count, canvas: canvas) }
    return snapped
  }
}

// MARK: Runs

nonisolated extension Ideogram46 {
  /// Why `request` can't run, for an Ideogram 4.6 dev run: its output size, or its references
  /// (the canvas, which the engine takes at the output size, then each moodboard image), as
  /// `checkSizes` finds them. The engine checks none of this itself. Nil for other models, and for
  /// jobs that don't run the model (upscales, colour matches, Edit screen saves, depth maps).
  static func problem(_ request: GenerationEngine.Request) -> SizeProblem? {
    guard request.upscale == nil, request.imageUpscale == nil, request.colorMatch == nil, request.edit == nil,
          request.depthMap == nil, isIdeogram46(request.model)
    else { return nil }
    let width = request.configuration.width, height = request.configuration.height
    let canvas = request.canvas != nil ? [(width: width, height: height)] : []
    return problem(
      width: width, height: height, references: canvas + request.moodboard.map { ($0.image.width, $0.image.height) },
      canvas: !canvas.isEmpty)
  }

  /// `checkSizes`' problem, if any.
  static func problem(
    width: Int, height: Int, references: [(width: Int, height: Int)], canvas: Bool = false
  ) -> SizeProblem? {
    do {
      _ = try checkSizes(width: width, height: height, references: references, canvas: canvas)
      return nil
    } catch {
      return error
    }
  }

  /// A moodboard image resized to its place on the reference grid (`snappedReferenceSize`) with
  /// Pillow's bicubic filter, as `_encode_reference_image` resizes it, so the engine encodes it
  /// as it is rather than falling back to its own bilinear resize. `image` itself when it's
  /// already there.
  static func snappedReference(_ image: CGImage) -> CGImage {
    let size = snappedReferenceSize(width: image.width, height: image.height)
    guard size.width != image.width || size.height != image.height, let pixels = rgb8(image) else { return image }
    let resized = Resample.resizeRGB8(
      pixels.rgb, width: image.width, height: image.height, toWidth: size.width, height: size.height)
    return cgImage(rgb8: resized, width: size.width, height: size.height) ?? image
  }

  /// Snapback (`Snapback`) on a run's decoded image, as the reference pipeline does when its
  /// output is the size of its first reference: here, when the run edits the canvas, which goes
  /// in first at the output size. Not when the canvas has transparent pixels or the run has a
  /// mask: those mark what to fill in, which the mask and the merge already decide. Nil when it
  /// doesn't apply.
  static func keepingUnchangedPixels(_ output: Tensor<FloatType>, of request: GenerationEngine.Request) -> Tensor<FloatType>? {
    guard request.configuration.keepUnchangedPixels, isIdeogram46(request.model), request.mask == nil,
          let canvas = request.canvas
    else { return nil }
    let shape = output.shape
    guard shape.count == 4, shape[0] == 1, shape[3] == 3, canvas.width == shape[2], canvas.height == shape[1],
          let reference = rgb8(canvas), reference.isOpaque
    else { return nil }
    let width = shape[2], height = shape[1]
    var made = [UInt8](repeating: 0, count: width * height * 3)
    output.withUnsafeBytes { raw in
      let values = raw.bindMemory(to: FloatType.self)
      // As `ImageTensor.cgImage` saves it, and as the pipeline's `_decode` makes its 8-bit image.
      for i in 0..<made.count { made[i] = UInt8(clamping: Int(((Float(values[i]) + 1) * 127.5).rounded())) }
    }
    let kept = Snapback.apply(output: made, reference: reference.rgb, width: width, height: height)
    var tensor = Tensor<FloatType>(.CPU, .NHWC(1, height, width, 3))
    tensor.withUnsafeMutableBytes { raw in
      let values = raw.bindMemory(to: FloatType.self)
      for i in 0..<kept.count { values[i] = FloatType(Float(kept[i]) / 127.5 - 1) }
    }
    return tensor
  }

  /// `image`'s pixels as interleaved 8-bit RGB in sRGB, and whether every pixel is opaque.
  static func rgb8(_ image: CGImage) -> (rgb: [UInt8], isOpaque: Bool)? {
    let width = image.width, height = image.height
    var rgba = [UInt8](repeating: 0, count: width * height * 4)
    guard
      let context = CGContext(
        data: &rgba, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    var rgb = [UInt8](repeating: 0, count: width * height * 3)
    var isOpaque = true
    for pixel in 0..<(width * height) {
      rgb[pixel * 3] = rgba[pixel * 4]
      rgb[pixel * 3 + 1] = rgba[pixel * 4 + 1]
      rgb[pixel * 3 + 2] = rgba[pixel * 4 + 2]
      if rgba[pixel * 4 + 3] != 255 { isOpaque = false }
    }
    return (rgb, isOpaque)
  }

  static func cgImage(rgb8 pixels: [UInt8], width: Int, height: Int) -> CGImage? {
    guard pixels.count == width * height * 3 else { return nil }
    var rgba = [UInt8](repeating: 255, count: width * height * 4)
    for pixel in 0..<(width * height) {
      rgba[pixel * 4] = pixels[pixel * 3]
      rgba[pixel * 4 + 1] = pixels[pixel * 3 + 1]
      rgba[pixel * 4 + 2] = pixels[pixel * 3 + 2]
    }
    guard let provider = CGDataProvider(data: Data(rgba) as CFData) else { return nil }
    return CGImage(
      width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
      provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
  }
}
