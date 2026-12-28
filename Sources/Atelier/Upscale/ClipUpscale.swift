import AVFoundation
import CoreGraphics
import Foundation
@preconcurrency import LocalImageGenerator
@preconcurrency import ModelZoo
@preconcurrency import NNC

/// A queued job that upscales an image instead of generating: the request's canvas is the image,
/// and its size the result's. It always runs on this device, whose models these are.
nonisolated struct ImageUpscale: Codable, Sendable, Hashable {
  enum Upscaler: Codable, Sendable, Hashable {
    /// One of the engine's ESRGAN models, by file.
    case model(String)
    /// A video upscaler, with the image as a clip of one frame.
    case video(ClipUpscale.Method, FlashVSRFiles.Variant?)
    /// A SeedVR2 model, by file: a one-step run of the engine on the image stretched to size.
    case seedVR2(String)
    /// Kandinsky ImageSR 2.0 with its full or 8-bit DiT (`KandinskyImageSRUpscaler`), tile by tile.
    case kandinsky(UpscaleWeights)
  }

  var upscaler: Upscaler
  /// 2 or 4, or `maxScale`; 1 too for Kandinsky ImageSR, which enhances at the image's size. A
  /// model scales its result to fit, whatever its own scale is (`RealESRGANer`'s forced scale
  /// factor).
  var scale: Int
  /// Kandinsky ImageSR's creativity, 0…8 (`KandinskyImageSRConfig.creativityTimesteps`); nil for
  /// its default, 4, and for the other upscalers. Optional, so saved queues from before it decode.
  var creativity: Int? = nil

  /// Whether this is Kandinsky ImageSR, whose scales are fixed (1, 2, 4) and which has no Max.
  var isKandinsky: Bool {
    if case .kandinsky = upscaler { return true }
    return false
  }

  /// Kandinsky ImageSR's timestep for this scale and creativity; nil for the other upscalers and
  /// for a scale or level it doesn't have.
  var timestep: Double? {
    isKandinsky ? KandinskyImageSRConfig.timestep(scale: scale, creativity: creativity) : nil
  }

  /// The scales the Upscale Image sheet shows (Max after them when it's offered); 1 only while
  /// Kandinsky ImageSR is chosen.
  static let pickerScales = KandinskyImageSRConfig.scales

  /// The largest size the upscaler allows at the image's shape, for those with a limit.
  static let maxScale = 0

  /// The result's size for a `width`×`height` image.
  func outputSize(width: Int, height: Int) -> (width: Int, height: Int) {
    if scale == Self.maxScale, let limit = sizeLimit {
      return Self.fitted(width: width, height: height, pixels: limit.pixels, grid: limit.grid)
    }
    switch upscaler {
    case .model, .kandinsky: return (width * scale, height * scale)
    case .video(let method, _):
      return ClipUpscale.outputSize(width: width, height: height, scale: Double(scale), method: method)
    case .seedVR2:
      // The engine generates in multiples of 64.
      func snapped(_ side: Int) -> Int { max(Int((Double(side * scale) / 64).rounded()), 1) * 64 }
      return (snapped(width), snapped(height))
    }
  }

  /// Replaces the limits below for `--upscale-check --limit-pixels`, which measures them.
  nonisolated(unsafe) static var pixelLimitForChecks: Int?

  /// SeedVR2's largest result, in pixels, measured on a 48 GB M5 Max: 4096×4096 peaks about 14 GB,
  /// and 5888×5888 passes 44 GB within two minutes and kept going to 76 GB.
  static let seedVR2PixelLimit = 4096 * 4096

  /// FlashVSR+'s largest image, in pixels, measured the same way: 1920×1920 peaks about 34 GB and
  /// 2048×2048 passes 37 GB. Larger than its video limit, which is about time per frame.
  static let flashVSRPixelLimit = 1920 * 1920

  /// Kandinsky ImageSR's largest result, in pixels, counted on the padded source (a side shorter
  /// than a source tile is padded up to one), which is what sets the work: 8192 × 8192 on a Mac,
  /// 4096 × 4096 on iPad. It runs a 1024-pixel tile at a time in three passes, each network
  /// loaded for its own (`KandinskyImageSRUpscaler`), so the GPU's memory doesn't grow with the
  /// size; the CPU's does, by about 22 bytes a result pixel (the float32 accumulator and weights,
  /// then the half-precision result): about 1.5 GB at 8192², 0.4 GB at 4096². Time grows with the
  /// tiles: 121 at 8192², whatever the scale. Measured on a 48 GB M5 Max (2026-12-01,
  /// `--kandinsky-image-check --input`, Release, 1024² at 4×, 25 tiles): peak memory 9.4 GB at
  /// full precision (7.9 GB of it the DiT's weights; 16.2 GB before the passes were split) and
  /// 5.6 GB with the 8-bit copy, where the VAE's passes (about 5 GB each) are the peak; about 2 s
  /// a tile in all (0.35 s encoding, 1.15 s the DiT, 0.35 s decoding), so about 50 seconds for
  /// 1024² at 4× and about 4 minutes for 8192². iPads are expected to be several times slower a
  /// tile, and to need the 8-bit copy: 5.6 GB fits the larger iPads' memory limit, 9.4 GB doesn't.
  static let kandinskyImagePixelLimit: Int = {
    #if os(macOS)
      8192 * 8192
    #else
      4096 * 4096
    #endif
  }()

  /// The upscaler's limit on its result and the grid its sizes keep to; nil when it has no limit
  /// or, for Apple's, only takes fixed scales.
  var sizeLimit: (pixels: Int, grid: Int, description: String)? {
    switch upscaler {
    case .seedVR2: (Self.pixelLimitForChecks ?? Self.seedVR2PixelLimit, 64, "SeedVR2 goes up to 4096 × 4096")
    case .video(.flashVSR, _): (Self.pixelLimitForChecks ?? Self.flashVSRPixelLimit, 128, "FlashVSR+ goes up to 1920 × 1920")
    case .kandinsky:
      (
        Self.pixelLimitForChecks ?? Self.kandinskyImagePixelLimit, 1,
        "Kandinsky ImageSR makes images up to \(Self.side(Self.pixelLimitForChecks ?? Self.kandinskyImagePixelLimit))"
      )
    // ReCaVSR, Kandinsky VSR, H3 and SeedVR2 as a video upscaler aren't offered for images (a still
    // would pay for ReCaVSR's 21-frame first block; Kandinsky ImageSR is the image model, and
    // `seedVR2` runs SeedVR2 on one).
    case .model, .video(.system, _), .video(.recaVSR, _), .video(.kandinskyVSR, _), .video(.seedVR2, _), .video(.h3, _): nil
    }
  }

  /// Whether Max would make something 2× and 4× don't for a `width`×`height` image: larger than
  /// the image, and a different size from both.
  func offersMax(width: Int, height: Int) -> Bool {
    guard sizeLimit != nil, !isKandinsky else { return false }
    let largest = ImageUpscale(upscaler: upscaler, scale: Self.maxScale).outputSize(width: width, height: height)
    guard largest.width * largest.height > width * height else { return false }
    return Self.scales.allSatisfy { scale in
      let size = ImageUpscale(upscaler: upscaler, scale: scale).outputSize(width: width, height: height)
      return size != largest
    }
  }

  /// The scales to offer for a `width`×`height` image, Max last.
  func scales(width: Int, height: Int) -> [Int] {
    if case .video(.system, _) = upscaler {
      return SystemSuperResolution.scaleFactors(width: width, height: height, input: .image)
    }
    if isKandinsky { return KandinskyImageSRConfig.scales }
    return Self.scales + (offersMax(width: width, height: height) ? [Self.maxScale] : [])
  }

  /// The Upscale Image sheet's Scale segments for a `width`×`height` image with this upscaler:
  /// `pickerScales`, 1× only for Kandinsky ImageSR, then Max when it makes a size of its own.
  func segments(width: Int, height: Int) -> [Int] {
    Self.pickerScales.filter { $0 != 1 || isKandinsky } + (offersMax(width: width, height: height) ? [Self.maxScale] : [])
  }

  /// This with a remembered Max settled when Max isn't offered for this image: the largest scale
  /// that works, or the largest if none does.
  func resolved(width: Int, height: Int) -> ImageUpscale {
    guard scale == Self.maxScale, !offersMax(width: width, height: height) else { return self }
    let scales = scales(width: width, height: height).sorted(by: >)
    let works = scales.first { ImageUpscale(upscaler: upscaler, scale: $0).problem(width: width, height: height) == nil }
    return ImageUpscale(upscaler: upscaler, scale: works ?? scales.first ?? Self.scales.max() ?? 4, creativity: creativity)
  }

  /// The largest size of `width`×`height`'s shape within `pixels`, in multiples of `grid`.
  static func fitted(width: Int, height: Int, pixels: Int, grid: Int) -> (width: Int, height: Int) {
    let fit = (Double(pixels) / Double(max(width * height, 1))).squareRoot()
    func side(_ value: Int) -> Int { max(Int(Double(value) * fit / Double(grid)), 1) * grid }
    return (side(width), side(height))
  }

  /// "8192 × 8192" for a square limit of `pixels`.
  private static func side(_ pixels: Int) -> String {
    let side = Int(Double(pixels).squareRoot())
    return "\(side) × \(side)"
  }

  /// Why this can't upscale a `width`×`height` image; nil when it can.
  func problem(width: Int, height: Int) -> String? {
    problem(width: width, height: height) { KandinskyImageSRFiles.missing($0, in: KandinskyImageSRFiles.folder) }
  }

  /// `problem(width:height:)` with what Kandinsky ImageSR's files still need for each weights
  /// given, so a view can pass what it last looked at instead of reading the disk.
  func problem(
    width: Int, height: Int, kandinskyMissing: (UpscaleWeights) -> KandinskyImageSRFiles.Failure?
  ) -> String? {
    if case .kandinsky(let weights) = upscaler {
      if let missing = kandinskyMissing(weights) {
        return missing.localizedDescription
      }
      guard KandinskyImageSRConfig.scales.contains(scale) else { return "Kandinsky ImageSR scales by 1×, 2× or 4×." }
      guard timestep != nil else { return "Kandinsky ImageSR's creativity goes from 0 to 8." }
      let padded = KandinskyImageSRTiling.paddedSize(width: width, height: height, scale: scale)
      let limit = Self.pixelLimitForChecks ?? Self.kandinskyImagePixelLimit
      return padded.width * scale * padded.height * scale > limit
        ? "Kandinsky ImageSR makes images up to \(Self.side(limit)); pick a smaller scale." : nil
    }
    if scale == 1 { return "Only Kandinsky ImageSR enhances at 1×; choose 2× or 4×." }
    if case .video(let method, let variant) = upscaler {
      if method == .flashVSR, FlashVSRFiles.installed(variant ?? .turbo) == nil {
        return "FlashVSR+ \((variant ?? .turbo).title) isn't downloaded yet."
      }
      if method == .recaVSR { return "ReCaVSR upscales videos, not images." }
      if method == .kandinskyVSR { return "Kandinsky VSR upscales videos; for images choose Kandinsky ImageSR." }
      if method == .h3 { return "H3 upscales videos, not images." }
      if method == .seedVR2 { return "Choose a SeedVR2 model to upscale an image with it." }
      if method == .system {
        guard SystemSuperResolution.isSupported else { return "This device doesn't support Apple Super Resolution." }
        guard SystemSuperResolution.fits(width: width, height: height, input: .image) else {
          let limit = SystemSuperResolution.maximumInput(.image)
          return "Apple Super Resolution takes images up to \(limit.width) × \(limit.height)."
        }
        return SystemSuperResolution.scaleFactors(width: width, height: height, input: .image).contains(scale)
          ? nil : "Apple Super Resolution can't scale by \(scale)×."
      }
    }
    guard let limit = sizeLimit else { return nil }
    let size = outputSize(width: width, height: height)
    if scale == Self.maxScale {
      return size.width * size.height > width * height ? nil : "This image is already at \(limit.description)'s limit."
    }
    return size.width * size.height > limit.pixels ? "\(limit.description). Choose Max for the largest it can make." : nil
  }

  /// How SeedVR2 runs an upscale to `size`, following the engine's command line tool
  /// (`DrawThingsCLI`, 652e3a70): one step, strength 1, no guidance, DDIM Trailing, and LAB color
  /// calibration, which pulls the result's colors back to the input's (one step drifts them).
  /// Here rather than in `ModelDefaults`, whose fallbacks would carry the color fix into ordinary
  /// generations. `base` is the model's recommended configuration.
  static func seedVR2Configuration(
    base: PipelineConfiguration, size: (width: Int, height: Int)
  ) -> PipelineConfiguration {
    var configuration = base
    configuration.width = size.width
    configuration.height = size.height
    configuration.steps = 1
    configuration.strength = 1
    configuration.guidanceScale = 1
    configuration.sampler = .dDIMTrailing
    configuration.colorCalibration = .lab
    // Whole, past about 2896×2896 the decoder's attention is too large to reshape, and the engine
    // asserts building it (`SeedVR2AttentionBlock2D`, until flash attention takes over at
    // `FirstStage.decode`'s 256×176 latents). Tiles stay well under that.
    if max(size.width, size.height) > 2048 {
      configuration.tiledDecoding = true
      configuration.decodingTileWidth = 1024
      configuration.decodingTileHeight = 1024
      configuration.decodingTileOverlap = 128
    }
    return configuration
  }

  /// `image` stretched to exactly `width`×`height`: SeedVR2 restores what it's given at its size.
  static func stretched(_ image: CGImage, width: Int, height: Int) -> CGImage? {
    guard let context = CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    context.interpolationQuality = .high
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    return context.makeImage()
  }

  /// The SeedVR2 models among `files`, which are the model folder's.
  static func seedVR2Models(in files: [String]) -> [(file: String, name: String)] {
    files.filter { $0.hasPrefix("seedvr2_") && !$0.contains("_vae") }.sorted()
      .map { ($0, ModelZoo.humanReadableNameForModel($0)) }
  }

  static let scales = [2, 4]

  /// The upscaler models in the models folder. Not the settings' file-name match: that also finds
  /// LTX's spatial upscalers, which aren't for images.
  static var installed: [(file: String, name: String)] {
    UpscalerZoo.availableSpecifications
      .filter { UpscalerZoo.isModelDownloaded($0.file) }
      .map { ($0.file, $0.name) }
  }
}

/// Which copy of an upscaler's network a job reads: ReCaVSR's DiT (`ReCaVSRFiles.Weights`),
/// Kandinsky ImageSR's (`KandinskyImageSRFiles`) or Kandinsky VSR's (`KandinskyVSRFiles`). The raw values are what AppStorage, saved
/// queues and remote jobs hold, so they never change.
nonisolated enum UpscaleWeights: String, CaseIterable, Codable, Sendable {
  /// The published BF16 weights, run in half precision.
  case full
  /// The local 8-bit copy: about half the memory.
  case eightBit

  var title: String {
    switch self {
    case .full: "Full"
    case .eightBit: "8-bit"
    }
  }
}

/// A queued job that upscales a clip instead of generating: the request's size and seed are
/// the result's (its model stays the source's), and the frames come from the source clip when
/// the job runs.
nonisolated struct ClipUpscale: Codable, Sendable, Hashable {
  enum Method: String, Codable, Sendable, CaseIterable {
    /// FlashVSR+, restoring the clip as one stream (`FlashVSRUpscaler`).
    case flashVSR
    /// Apple's video super resolution (`SystemSuperResolution`).
    case system
    /// ReCaVSR, one step of a Wan2.2 DiT a few frames at a time (`ReCaVSRUpscaler`).
    case recaVSR
    /// Kandinsky 6.0 VSR 2.0, two π-Flow steps of a video DiT tile by tile, 121-frame windows at a
    /// time (`KandinskyVSRUpscaler`). Macs only (`KandinskyVSRFiles.runsHere`).
    case kandinskyVSR
    /// A SeedVR2 model from the models folder (`seedVR2Model`), one step over many frames at once
    /// (`SeedVR2VideoUpscaler`).
    case seedVR2
    /// MiniMax H3: its latents enlarged, then a light second pass with an H3 video model
    /// (`H3VideoUpscaler`). Macs only (`H3UpscalerFiles.runsHere`).
    case h3
  }

  var method: Method
  var scale: Int
  /// The source clip (its first frame's image tensor).
  var sourceTensorId: Int64
  /// Only the source's first frames, for scripted checks; nil for the whole clip.
  var frameLimit: Int?
  /// FlashVSR+'s variant; nil for Turbo.
  var variant: FlashVSRFiles.Variant?
  /// A still image as one frame, which Apple Super Resolution takes at larger sizes than video.
  var isImage: Bool?
  /// ReCaVSR's or Kandinsky VSR's weights; nil for full. Optional, so older peers and saved queues
  /// still decode.
  var weights: ReCaVSRFiles.Weights?
  /// Kandinsky VSR's ×2.25 (`twoAndAQuarter`), with `scale` 2; nil for a whole scale. Optional, so
  /// saved queues and peers from before it decode; an older peer never gets one, as it never
  /// gets Kandinsky VSR (a server only gets it when its catalog lists it).
  var fractionalScale: Double?
  /// SeedVR2's model file, for `seedVR2`. Optional, so saved queues and peers from before it decode.
  var seedVR2Model: String?
  /// H3's second pass and model, for `h3`. Optional, so saved queues and peers from before it decode.
  var h3: H3UpscaleSettings?

  /// What the job scales by: `fractionalScale`, else `scale`.
  var factor: Double { fractionalScale ?? Double(scale) }

  static let scales = [2, 4]

  /// Kandinsky VSR's ×2.25, its 480p → 1080p route: a 1.125× pre-upscale, then ×2.
  static let twoAndAQuarter = 2.25

  /// Max, as a factor and as `scale` 0: the largest size of the clip's shape within the method's
  /// limit (`largestSize`, H3's `H3VideoUpscaler.largestSize`). FlashVSR+, ReCaVSR and SeedVR2 restore the source stretched to the
  /// output size, so any size on their grid is one they can make; Kandinsky VSR's and Apple's
  /// models scale by set factors.
  static let maxFactor = 0.0

  /// The methods that offer Max.
  static let maxMethods: Set<Method> = [.flashVSR, .recaVSR, .seedVR2, .h3]

  /// The factors the video Scale pickers show: the whole scales and ×2.25, which only Kandinsky
  /// VSR takes (the others keep their own scales).
  static let pickerFactors: [Double] = [2, twoAndAQuarter, 4]

  /// `factor` as `ClipUpscale`'s `scale` and `fractionalScale` hold it: ×2.25 is 2 and 2.25, Max 0.
  static func split(_ factor: Double) -> (scale: Int, fractionalScale: Double?) {
    factor == twoAndAQuarter ? (2, twoAndAQuarter) : (Int(factor), nil)
  }

  /// "2×", "2.25×", "Max".
  static func label(_ factor: Double) -> String {
    factor == maxFactor ? "Max" : "\(factor.formatted(.number.precision(.fractionLength(0...2))))×"
  }

  /// `factor` in a file name: "2x", "2.25x", "Max".
  static func fileLabel(_ factor: Double) -> String {
    factor == maxFactor ? "Max" : "\(factor.formatted(.number.precision(.fractionLength(0...2))))x"
  }

  /// Kandinsky VSR's scale for `factor`; nil for one it doesn't take.
  static func kandinskyScale(_ factor: Double) -> KandinskyVSRSchedule.Scale? {
    KandinskyVSRSchedule.Scale.allCases.first { $0.factor == factor }
  }

  /// Kandinsky VSR's largest output, in pixels per frame, on this Mac: what fits its memory budget
  /// for full 121-frame windows (`KandinskyVSRUpscaler.outputPixelLimit`). Unlimited where it
  /// doesn't run (an iPad): the paired Mac checks against its own when the job gets there.
  static let kandinskyVSRPixelLimit: Int =
    KandinskyVSRFiles.runsHere ? KandinskyVSRUpscaler.outputPixelLimit() : .max

  /// The memory Kandinsky VSR may use on this Mac (`KandinskyVSRUpscaler.memoryBudget`), looked up
  /// once; unlimited where it doesn't run.
  static let kandinskyVSRMemoryBudget: Double =
    KandinskyVSRFiles.runsHere ? KandinskyVSRUpscaler.memoryBudget : .infinity
  /// FlashVSR+'s largest output, in pixels per frame: 1920×1152. Its wide layers' attention grows
  /// with the square of the size, so past this it takes minutes a frame.
  static let flashVSRPixelLimit = 1920 * 1152

  /// ReCaVSR's largest output, in pixels per frame: 1920×1088 (about 1.3 s a frame and a 33 GB
  /// peak at full precision, 30 GB 8-bit, on an M5 Max). It runs on Macs only
  /// (`ReCaVSRFiles.runsHere`); an iPad sends it to a paired Mac, whose limit this is.
  static let recaVSRPixelLimit = 1920 * 1088

  /// The result's size for a `width`×`height` clip by `scale` (a factor: ×2.25 only for Kandinsky
  /// VSR). FlashVSR+ works on a 128-pixel grid; ReCaVSR makes the exact multiple (padding inside);
  /// Kandinsky VSR the exact multiple too, but its ×2.25 rounds each side to 16 first
  /// (`KandinskyVSRSchedule.outputSize`); SeedVR2 rounds the multiple down to 16. Max fills the
  /// limit (`largestSize`).
  static func outputSize(width: Int, height: Int, scale: Double, method: Method) -> (width: Int, height: Int) {
    let whole = Int(scale)
    if scale == maxFactor {
      switch method {
      case .flashVSR: return largestSize(width: width, height: height, pixels: flashVSRPixelLimit, grid: 128)
      case .recaVSR: return largestSize(width: width, height: height, pixels: recaVSRPixelLimit, grid: 16)
      case .seedVR2: return largestSize(width: width, height: height, pixels: SeedVR2VideoUpscaler.pixelLimit, grid: 16)
      case .h3: return H3VideoUpscaler.largestSize(width: width, height: height)
      case .system, .kandinskyVSR: return (width, height)
      }
    }
    switch method {
    case .system, .h3: return (width * whole, height * whole)
    case .flashVSR: return FlashVSRUpscaler.outputSize(width: width, height: height, scale: whole)
    case .recaVSR: return ReCaVSRUpscaler.outputSize(width: width, height: height, scale: whole)
    case .seedVR2: return SeedVR2VideoUpscaler.outputSize(width: width, height: height, scale: whole)
    case .kandinskyVSR:
      guard let kandinsky = kandinskyScale(scale) else { return (width * whole, height * whole) }
      let size = KandinskyVSRSchedule.outputSize(width: width, height: height, scale: kandinsky)
      return (size.width, size.height)
    }
  }

  /// The largest size within `pixels`, both sides multiples of `grid`, whose shape stays within 2%
  /// of `width`×`height`'s (the source is stretched to it, and FlashVSR+'s 128-pixel grid has few
  /// sizes close to most shapes); the closest shape when none is that close. Each side either way
  /// is the other's nearest on the grid.
  static func largestSize(width: Int, height: Int, pixels: Int, grid: Int) -> (width: Int, height: Int) {
    let aspect = Double(width) / Double(max(height, 1))
    func nearest(_ value: Double) -> Int { max(Int((value / Double(grid)).rounded()), 1) * grid }
    var sizes: [(width: Int, height: Int)] = []
    for side in stride(from: grid, through: pixels / grid, by: grid) {
      sizes.append((nearest(Double(side) * aspect), side))
      sizes.append((side, nearest(Double(side) / aspect)))
    }
    let fitting = sizes.filter { $0.width * $0.height <= pixels }
    func error(_ size: (width: Int, height: Int)) -> Double {
      abs(Double(size.width) / Double(size.height) / aspect - 1)
    }
    let close = fitting.filter { error($0) <= 0.02 }
    if let largest = close.max(by: { $0.width * $0.height < $1.width * $1.height }) { return largest }
    return fitting.min { error($0) < error($1) } ?? (grid, grid)
  }

  /// The scales `method` can upscale a `width`×`height` clip by: what Apple's model supports on
  /// this device, or those of FlashVSR+, ReCaVSR, SeedVR2 and Kandinsky VSR (with its ×2.25) that
  /// fit their output limit, then Max (`maxMethods`) when it's larger than the clip each way and than those. `kandinskyLimit` is the Mac's that runs it: this one's, or a server's
  /// (`RemoteUpscalers.kandinskyVSRPixelLimit`).
  static func offeredScales(
    width: Int, height: Int, method: Method, kandinskyLimit: Int = kandinskyVSRPixelLimit
  ) -> [Double] {
    let candidates: [Double]
    let limit: Int
    switch method {
    case .system:
      return SystemSuperResolution.scaleFactors(width: width, height: height).map(Double.init)
    case .flashVSR:
      (candidates, limit) = (scales.map(Double.init), flashVSRPixelLimit)
    case .recaVSR:
      (candidates, limit) = (scales.map(Double.init), recaVSRPixelLimit)
    case .seedVR2:
      (candidates, limit) = (scales.map(Double.init), SeedVR2VideoUpscaler.pixelLimit)
    case .kandinskyVSR:
      (candidates, limit) = (pickerFactors, kandinskyLimit)
    case .h3:
      guard min(width, height) >= MiniMaxH3VideoUpscale.minimumSourceSide else { return [] }
      (candidates, limit) = (scales.map(Double.init), H3VideoUpscaler.pixelLimit)
    }
    let fitting = candidates.filter { scale in
      let size = outputSize(width: width, height: height, scale: scale, method: method)
      return size.width * size.height <= limit && (method != .h3 || H3VideoUpscaler.fits(size))
    }
    guard maxMethods.contains(method) else { return fitting }
    let pixels = { (size: (width: Int, height: Int)) in size.width * size.height }
    let largest = fitting.last.map { pixels(outputSize(width: width, height: height, scale: $0, method: method)) }
    let max = outputSize(width: width, height: height, scale: maxFactor, method: method)
    let larger = max.width > width && max.height > height && pixels(max) > largest ?? 0
    return fitting + (larger ? [maxFactor] : [])
  }

  /// Why `method` can't upscale a `width`×`height` clip by `scale` on this device; nil when it can.
  /// `kandinskyMissing` says what Kandinsky VSR's files still need for each weights, so a view
  /// can pass what its downloader last looked at instead of reading the disk; `h3Missing` says the
  /// same for H3. `frames`, for a clip
  /// upscale into History (which holds the whole clip), checks Kandinsky VSR's memory for its
  /// length too; an export streams, and passes nil.
  static func problem(
    width: Int, height: Int, scale: Double, method: Method, variant: FlashVSRFiles.Variant = .turbo,
    weights: ReCaVSRFiles.Weights = .full, seedVR2Model: String = "", frames: Int? = nil,
    kandinskyMissing: (UpscaleWeights) -> KandinskyVSRFiles.Failure? = {
      KandinskyVSRFiles.runsHere ? KandinskyVSRFiles.missing($0, in: KandinskyVSRFiles.folder) : .notOnThisDevice
    },
    h3Missing: () -> H3UpscalerFiles.Failure? = { H3UpscalerFiles.missing() }
  ) -> String? {
    if method != .kandinskyVSR, scale == twoAndAQuarter {
      return "Only Kandinsky VSR scales by 2.25×; choose 2× or 4×."
    }
    if scale == maxFactor {
      guard maxMethods.contains(method) else { return "Kandinsky VSR and Fast have no Max; choose a scale." }
      let offered = offeredScales(width: width, height: height, method: method)
      if !offered.contains(maxFactor) {
        return offered.last.map { "Max is no larger than \(label($0)) here; choose that." }
          ?? "This video is already as large as this upscaler makes them."
      }
    }
    switch method {
    case .system:
      guard SystemSuperResolution.isSupported else { return "This device doesn't support Apple Super Resolution." }
      guard SystemSuperResolution.fits(width: width, height: height) else {
        let limit = SystemSuperResolution.maximumInput()
        return "Apple Super Resolution takes clips up to \(limit.width)×\(limit.height)."
      }
      guard SystemSuperResolution.scaleFactors(width: width, height: height).contains(Int(scale)) else {
        return "Apple Super Resolution can't scale by \(label(scale))."
      }
    case .flashVSR:
      guard FlashVSRFiles.installed(variant) != nil else {
        return "Download FlashVSR+ \(variant.title) to use Quality."
      }
      let size = outputSize(width: width, height: height, scale: scale, method: method)
      guard size.width * size.height <= flashVSRPixelLimit else {
        return offeredScales(width: width, height: height, method: method).isEmpty
          ? "FlashVSR+ makes videos up to 1920×1152, so this one is too large to upscale."
          : "FlashVSR+ makes videos up to 1920×1152; pick a smaller scale."
      }
    case .recaVSR:
      guard ReCaVSRFiles.runsHere else { return "ReCaVSR runs on a paired Mac: choose one that has it in Run on." }
      switch ReCaVSRFiles.missing(weights, in: ReCaVSRFiles.folder) {
      case .missing: return "Download ReCaVSR to use it."
      case .missingEightBit: return "Make or import ReCaVSR's 8-bit copy to use 8-bit."
      case .missingCompanions:
        let size = ByteCountFormatter.string(fromByteCount: ReCaVSRFiles.companionBytes, countStyle: .file)
        return "8-bit needs ReCaVSR's two small files (\(size)). Click Download ReCaVSR: they download first, and you can cancel the rest."
      case .notOnThisDevice, nil: break
      }
      let size = outputSize(width: width, height: height, scale: scale, method: method)
      guard size.width * size.height <= recaVSRPixelLimit else {
        return offeredScales(width: width, height: height, method: method).isEmpty
          ? "ReCaVSR makes videos up to 1920×1088, so this one is too large to upscale."
          : "ReCaVSR makes videos up to 1920×1088; pick a smaller scale."
      }
    case .seedVR2:
      guard !seedVR2Model.isEmpty else { return "Add a SeedVR2 model to the models folder to use SeedVR2." }
      let version = ModelZoo.versionForModel(seedVR2Model)
      guard version == .seedvr2_3b || version == .seedvr2_7b else { return "That model isn't SeedVR2." }
      let size = outputSize(width: width, height: height, scale: scale, method: method)
      guard size.width * size.height <= SeedVR2VideoUpscaler.pixelLimit else {
        return offeredScales(width: width, height: height, method: method).isEmpty
          ? "SeedVR2 makes videos up to 1920×1088, so this one is too large to upscale."
          : "SeedVR2 makes videos up to 1920×1088; pick a smaller scale."
      }
    case .h3:
      if let missing = h3Missing() { return missing.localizedDescription }
      return H3VideoUpscaler.sizeProblem(width: width, height: height, scale: scale)
    case .kandinskyVSR:
      if let missing = kandinskyMissing(weights) { return missing.localizedDescription }
      guard kandinskyScale(scale) != nil else { return "Kandinsky VSR scales by 2×, 2.25× or 4×." }
      let size = outputSize(width: width, height: height, scale: scale, method: method)
      guard size.width * size.height <= kandinskyVSRPixelLimit else {
        let megapixels = (Double(kandinskyVSRPixelLimit) / 1_000_000).formatted(.number.precision(.fractionLength(1)))
        let most = "On this Mac, Kandinsky VSR makes videos up to about \(megapixels) megapixels a frame"
        return offeredScales(width: width, height: height, method: method).isEmpty
          ? "\(most), so this one is too large to upscale." : "\(most); pick a smaller scale."
      }
      if let frames, let kandinsky = kandinskyScale(scale),
         !KandinskyVSRUpscaler.fits(
           width: width, height: height, scale: kandinsky, frames: frames, holdsClip: true, budget: kandinskyVSRMemoryBudget)
      {
        let most = KandinskyVSRUpscaler.clipFrameLimit(
          width: width, height: height, scale: kandinsky, budget: kandinskyVSRMemoryBudget)
        return "Upscale… holds the whole clip in memory, and on this Mac Kandinsky VSR fits about \(most) frames at this size. Export Video… upscales it to a file without that limit."
      }
    }
    return nil
  }

  /// The scales `method` offers for a `width`×`height` clip where it runs: on this device
  /// (`offeredScales`), or on `server`. What Apple's model offers depends on the device and the
  /// size: a server's isn't asked, this device's is the best guess, and a server that differs
  /// fails the job saying so. Kandinsky VSR's limit is the memory of the Mac that runs it: a
  /// server's own, or none when it doesn't say (it checks when the job arrives).
  static func offeredScales(width: Int, height: Int, method: Method, server: RemoteUpscalers?) -> [Double] {
    if server != nil, method == .system {
      let here = offeredScales(width: width, height: height, method: .system)
      return here.isEmpty ? scales.map(Double.init) : here
    }
    if let server, method == .kandinskyVSR {
      return offeredScales(width: width, height: height, method: .kandinskyVSR, kandinskyLimit: server.kandinskyVSRPixelLimit ?? .max)
    }
    return offeredScales(width: width, height: height, method: method)
  }

  /// The SeedVR2 models where it runs: `modelFiles`' (this device's models folders), or the
  /// server's.
  static func seedVR2Models(modelFiles: [String], server: RemoteUpscalers?) -> [(file: String, name: String)] {
    ImageUpscale.seedVR2Models(in: server.map { $0.seedVR2 ?? [] } ?? modelFiles)
  }

  /// Why the Upscale Video and Export Video controls (`UpscaleControls`) can't upscale with these
  /// choices where they'd run: on `server` (Run on), by what it has, or on this device
  /// (`problem(width:height:scale:method:…)`). nil when it can.
  static func problem(
    width: Int, height: Int, scale: Double, method: Method, variant: FlashVSRFiles.Variant, weights: ReCaVSRFiles.Weights,
    seedVR2Model: String, modelFiles: [String], frames: Int?, server: (name: String, upscalers: RemoteUpscalers)?,
    kandinskyMissing: (UpscaleWeights) -> KandinskyVSRFiles.Failure?,
    h3Missing: () -> H3UpscalerFiles.Failure? = { H3UpscalerFiles.missing() }
  ) -> String? {
    let offered = offeredScales(width: width, height: height, method: method, server: server?.upscalers)
    if let server {
      if method != .kandinskyVSR, scale == twoAndAQuarter {
        return "Only Kandinsky VSR scales by 2.25×; choose 2× or 4×."
      }
      if !maxMethods.contains(method), scale == maxFactor {
        return "Kandinsky VSR and Fast have no Max; choose a scale."
      }
      switch method {
      case .flashVSR:
        guard server.upscalers.flashVSR.contains(variant) else {
          return "\(server.name) doesn't have FlashVSR+ \(variant.title). Download it there."
        }
        return offered.contains(scale) ? nil : "That's too large for FlashVSR+."
      case .system:
        return server.upscalers.superResolution ? nil : "\(server.name) doesn't support Apple Super Resolution."
      case .recaVSR:
        guard (server.upscalers.recaVSR ?? []).contains(weights) else {
          return "\(server.name) doesn't have ReCaVSR \(weights.title). Set it up there."
        }
        return offered.contains(scale) ? nil : "That's too large for ReCaVSR."
      case .kandinskyVSR:
        guard (server.upscalers.kandinskyVSR ?? []).contains(weights) else {
          return "\(server.name) doesn't have Kandinsky VSR \(weights.title). Set it up there."
        }
        return offered.contains(scale) ? nil : "That's too large for Kandinsky VSR on \(server.name)."
      case .seedVR2:
        guard (server.upscalers.seedVR2 ?? []).contains(seedVR2Model) else {
          return "\(server.name) doesn't have a SeedVR2 model. Add one to its models folder."
        }
        return offered.contains(scale) ? nil : "That's too large for SeedVR2."
      case .h3:
        return "H3 upscaling runs on this device, not on \(server.name). Choose this device in Run on."
      }
    }
    let models = seedVR2Models(modelFiles: modelFiles, server: nil)
    return problem(
      width: width, height: height, scale: scale, method: method, variant: variant, weights: weights,
      seedVR2Model: models.contains { $0.file == seedVR2Model } ? seedVR2Model : "", frames: frames,
      kandinskyMissing: kandinskyMissing, h3Missing: h3Missing)
  }

  /// `samples` ([channels, samples] PCM) at `target` Hz instead of `source`; as they are when
  /// they can't be converted (`resampled` says when).
  static func resample(_ samples: Tensor<Float>, from source: Int, to target: Int) -> Tensor<Float> {
    resampled(samples, from: source, to: target) ?? samples
  }

  /// `samples` ([channels, samples] PCM) at `target` Hz instead of `source`, or nil when they
  /// can't be converted: for what must not go on at the wrong rate, as a reference clip's sound
  /// into the engine, which reads it as the model's rate.
  static func resampled(_ samples: Tensor<Float>, from source: Int, to target: Int) -> Tensor<Float>? {
    if source == target { return samples }
    let channels = samples.shape[0]
    let count = samples.shape[1]
    guard source > 0, target > 0, channels > 0, count > 0,
          let inputFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: Double(source),
            channels: AVAudioChannelCount(channels), interleaved: false),
          let outputFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: Double(target),
            channels: AVAudioChannelCount(channels), interleaved: false),
          let converter = AVAudioConverter(from: inputFormat, to: outputFormat),
          let input = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(count)),
          let output = AVAudioPCMBuffer(
            pcmFormat: outputFormat,
            frameCapacity: AVAudioFrameCount(count * target / source + 1024)),
          let inputData = input.floatChannelData
    else { return nil }
    input.frameLength = AVAudioFrameCount(count)
    for channel in 0..<channels {
      for i in 0..<count { inputData[channel][i] = samples[channel, i] }
    }
    nonisolated(unsafe) var fed = false
    nonisolated(unsafe) let source = input
    var error: NSError?
    converter.convert(to: output, error: &error) { _, status in
      if fed {
        status.pointee = .endOfStream
        return nil
      }
      fed = true
      status.pointee = .haveData
      return source
    }
    guard error == nil, let outputData = output.floatChannelData, output.frameLength > 0 else { return nil }
    let length = Int(output.frameLength)
    var result = Tensor<Float>(.CPU, .WC(channels, length))
    for channel in 0..<channels {
      for i in 0..<length { result[channel, i] = outputData[channel][i] }
    }
    return result
  }
}
