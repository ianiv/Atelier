@preconcurrency import DataModels
@preconcurrency import Diffusion
import Foundation
@preconcurrency import ModelZoo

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

  /// The sigmas of the `V4_6_TURBO_12` preset (`sampler_configs.py`: mu 1.25, std 2.25,
  /// alpha 0.25) for `steps` steps at an output of `width` × `height` pixels, from 1 down: a
  /// logit-normal schedule whose mean moves with the image's area (`get_schedule_for_resolution`,
  /// against 512 × 512), clamped as `LogitNormalSchedule.__call__` clamps it (logSNR -15 to 18), so
  /// it neither starts at pure noise nor ends at 0. `steps + 1` values. The reference works in its
  /// time t = 1 - sigma over `make_step_intervals`' linear u from 0 to 1, with
  /// t = 1 - expit(mean + std · ndtri(u)).
  static func sigmas(steps: Int, width: Int, height: Int) -> [Double] {
    guard steps > 0, width > 0, height > 0 else { return [] }
    let mean = 1.25 + 0.25 * log(Double(width) * Double(height) / (512 * 512))
    let std = 2.25
    let tMin = 1 / (1 + exp(0.5 * 18.0))
    let tMax = 1 / (1 + exp(0.5 * -15.0))
    return (0...steps).map { index in
      let u = Double(steps - index) / Double(steps)
      let expit: Double =
        if u >= 1 { 1 } else if u <= 0 { 0 } else { 1 / (1 + exp(-(mean + std * normalQuantile(u)))) }
      return 1 - min(max(1 - expit, tMin), tMax)
    }
  }

  /// The standard normal distribution's quantile (`torch.special.ndtri`), by Wichura's AS241
  /// (PPND16), accurate to about 1e-16, as Python's `statistics.NormalDist.inv_cdf` computes it.
  static func normalQuantile(_ p: Double) -> Double {
    if p <= 0 { return -.infinity }
    if p >= 1 { return .infinity }
    let q = p - 0.5
    if abs(q) <= 0.425 {
      let r = 0.180625 - q * q
      var num = 2.5090809287301226727e+3 * r + 3.3430575583588128105e+4
      num = num * r + 6.7265770927008700853e+4
      num = num * r + 4.5921953931549871457e+4
      num = num * r + 1.3731693765509461125e+4
      num = num * r + 1.9715909503065514427e+3
      num = num * r + 1.3314166789178437745e+2
      num = num * r + 3.3871328727963666080e+0
      var den = 5.2264952788528545610e+3 * r + 2.8729085735721942674e+4
      den = den * r + 3.9307895800092710610e+4
      den = den * r + 2.1213794301586595867e+4
      den = den * r + 5.3941960214247511077e+3
      den = den * r + 6.8718700749205790830e+2
      den = den * r + 4.2313330701600911252e+1
      den = den * r + 1.0
      return q * num / den
    }
    var r = sqrt(-log(q <= 0 ? p : 1 - p))
    var num: Double
    var den: Double
    if r <= 5 {
      r -= 1.6
      num = 7.74545014278341407640e-4 * r + 2.27238449892691845833e-2
      num = num * r + 2.41780725177450611770e-1
      num = num * r + 1.27045825245236838258e+0
      num = num * r + 3.64784832476320460504e+0
      num = num * r + 5.76949722146069140550e+0
      num = num * r + 4.63033784615654529590e+0
      num = num * r + 1.42343711074968357734e+0
      den = 1.05075007164441684324e-9 * r + 5.47593808499534494600e-4
      den = den * r + 1.51986665636164571966e-2
      den = den * r + 1.48103976427480074590e-1
      den = den * r + 6.89767334985100004550e-1
      den = den * r + 1.67638483018380384940e+0
      den = den * r + 2.05319162663775882187e+0
      den = den * r + 1.0
    } else {
      r -= 5
      num = 2.01033439929228813265e-7 * r + 2.71155556874348757815e-5
      num = num * r + 1.24266094738807843860e-3
      num = num * r + 2.65321895265761230930e-2
      num = num * r + 2.96560571828504891230e-1
      num = num * r + 1.78482653991729133580e+0
      num = num * r + 5.46378491116411436990e+0
      num = num * r + 6.65790464350110377720e+0
      den = 2.04426310338993978564e-15 * r + 1.42151175831644588870e-7
      den = den * r + 1.84631831751005468180e-5
      den = den * r + 7.86869131145613259100e-4
      den = den * r + 1.48753612908506148525e-2
      den = den * r + 1.36929880922735805310e-1
      den = den * r + 5.99832206555887937690e-1
      den = den * r + 1.0
    }
    let x = num / den
    return q < 0 ? -x : x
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
    case tooManyReferenceTokens(tokens: Int, images: Int)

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
      case .tooManyReferenceTokens(let tokens, let images):
        "The \(images == 1 ? "reference image needs" : "\(images) reference images need") \(tokens.formatted()) "
          + "tokens, more than the \(maxReferenceTokens.formatted()) Ideogram 4.6 dev takes. Use fewer or "
          + "smaller reference images."
      }
    }
  }

  /// Checks a run's output size and its reference images' sizes, in order, as `check_sizes` does
  /// before loading the model; returns the references' snapped sizes.
  static func checkSizes(
    width: Int, height: Int, references: [(width: Int, height: Int)]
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
    guard tokens <= maxReferenceTokens else { throw .tooManyReferenceTokens(tokens: tokens, images: references.count) }
    return snapped
  }
}
