import Accelerate
import CoreGraphics
@preconcurrency import DataModels
@preconcurrency import Diffusion
import Foundation
@preconcurrency import ModelZoo
@preconcurrency import NNC

/// Ideogram 4.6's snapback (github.com/ideogram-oss/ideogram4.6, `src/ideogram4/snapback.py`,
/// `diff_snapback`): after an edit, the pixels the model left alone are put back from the image it
/// edited, so they don't come back slightly changed by the VAE and the sampler. Where the output
/// differs from the reference by `changeThreshold` or more on average over RGB (after a Gaussian
/// blur of `blur` pixels), it's kept as made; from there the reference fades in over `feather`
/// pixels (a smoothstep of the distance). With `shadeMatch`, the kept part is first moved in Lab
/// to match the reference's mean colour in a ring around it, so it doesn't sit lighter or darker
/// than what's put back around it.
///
/// The OpenCV calls are followed as the script makes them: `GaussianBlur` with ksize (0, 0) on a
/// float image (a kernel of `round(blur × 8 + 1) | 1` taps, reflect-101 edges),
/// `distanceTransform(DIST_L2, 5)` (the 5 × 5 chamfer with weights 1, 1.4 and 2.1969, in 16.16
/// fixed point), `dilate` with `MORPH_ELLIPSE`, and `cvtColor` between float sRGB and Lab (D65).
nonisolated enum Snapback {
  static let changeThreshold: Float = 15
  static let blur = 8.0
  static let feather = 60.0

  /// What a run of snapback did, for logs: the share of pixels put back exactly from the
  /// reference, the share that changed by the threshold or more (kept as made), and the Lab shift
  /// shade matching moved the kept part by (nil when it didn't).
  struct Outcome: Sendable {
    var pixels: [UInt8]
    var restored: Double
    var changed: Double
    var shift: SIMD3<Float>?
    /// How much of the output each pixel took, 0 where the reference was put back exactly; only
    /// when asked for (`keepsAlpha`), for a picture of what changed.
    var alpha: [Float]?
  }

  /// `output` with its unchanged pixels taken from `reference`; both interleaved 8-bit RGB,
  /// `width` × `height`, the same size (the script resizes the reference first; Atelier only
  /// calls it when the sizes match).
  static func apply(
    output: [UInt8], reference: [UInt8], width: Int, height: Int, changeThreshold: Float = changeThreshold,
    blur: Double = blur, feather: Double = feather, shadeMatch: Bool = true
  ) -> [UInt8] {
    run(
      output: output, reference: reference, width: width, height: height, changeThreshold: changeThreshold,
      blur: blur, feather: feather, shadeMatch: shadeMatch
    ).pixels
  }

  /// `apply`, with what it did.
  static func run(
    output: [UInt8], reference: [UInt8], width: Int, height: Int, changeThreshold: Float = changeThreshold,
    blur: Double = blur, feather: Double = feather, shadeMatch: Bool = true
  ) -> Outcome {
    run(
      output: output, reference: reference, width: width, height: height, changeThreshold: changeThreshold, blur: blur,
      feather: feather, shadeMatch: shadeMatch, keepsAlpha: false
    ) { _ in }
  }

  /// `run`, telling `phase` how far it is (0 to 1) between its stages, each of which takes a while
  /// on a large image; `phase` can throw to stop it there. With `keepsAlpha` the outcome has the
  /// blend's weights.
  ///
  /// Two things the script doesn't have, for Keep Unchanged Pixels…: `erased` (a byte per pixel,
  /// 0 outside; nil for none) marks pixels that count as unchanged whatever their difference, so
  /// the reference comes back there exactly, with what's kept next to them fading out over
  /// `erasedFade` pixels; and `fixedShift` is a shade shift measured elsewhere, used in place of
  /// this image's own (a part of a larger image, shaded as the whole is).
  static func run(
    output: [UInt8], reference: [UInt8], width: Int, height: Int, changeThreshold: Float, blur: Double, feather: Double,
    shadeMatch: Bool, erased: [UInt8]? = nil, erasedFade: Double = 0, fixedShift: SIMD3<Float>? = nil, keepsAlpha: Bool,
    phase: (Double) throws -> Void
  ) rethrows -> Outcome {
    let count = width * height
    guard width > 0, height > 0, output.count == count * 3, reference.count == count * 3 else {
      return Outcome(pixels: output, restored: 0, changed: 1, shift: nil)
    }
    // In a scope of its own, so the difference planes are gone before the distances are made.
    var core: [Bool]
    do {
      var difference = [Float](repeating: 0, count: count)
      for i in 0..<count {
        let r = abs(Float(output[i * 3]) - Float(reference[i * 3]))
        let g = abs(Float(output[i * 3 + 1]) - Float(reference[i * 3 + 1]))
        let b = abs(Float(output[i * 3 + 2]) - Float(reference[i * 3 + 2]))
        difference[i] = (r + g + b) / 3
      }
      try phase(0.1)
      if blur > 0 { difference = gaussianBlur(difference, width: width, height: height, sigma: blur) }
      core = difference.map { $0 >= changeThreshold }
    }
    let erased = erased.flatMap { $0.count == count && $0.contains { $0 != 0 } ? $0 : nil }
    // Before the distances, so the blend around an erased change goes with it.
    if let erased {
      for i in 0..<count where erased[i] != 0 { core[i] = false }
    }
    try phase(0.3)

    var alpha: [Float]
    if feather > 0 {
      let distance = distanceToCore(core, width: width, height: height)
      try phase(0.5)
      let feather = Float(feather)
      alpha = distance.map { d in
        let a = min(max(1 - d / feather, 0), 1)
        return a * a * (3 - 2 * a)
      }
    } else {
      alpha = core.map { $0 ? 1 : 0 }
    }
    if let erased { fadeOut(erased, from: &alpha, width: width, height: height, over: erasedFade) }
    try phase(0.6)

    // Shade matching moves the output in Lab by the difference of the mean colours over the ring.
    var shift = fixedShift
    if shift == nil, shadeMatch, core.contains(true) {
      let radius = max(Int(feather.rounded(.toNearestOrEven)), 1)
      var ring = self.ring(around: core, width: width, height: height, radius: radius)
      // An erased change isn't what's around the others: its colors would pull them off.
      if let erased {
        for i in 0..<count where erased[i] != 0 { ring[i] = false }
      }
      if ring.reduce(0, { $0 + ($1 ? 1 : 0) }) > 50 {
        var outputSum = SIMD3<Double>(), referenceSum = SIMD3<Double>()
        var n = 0.0
        for i in 0..<count where ring[i] {
          let o = lab(output[i * 3], output[i * 3 + 1], output[i * 3 + 2])
          let r = lab(reference[i * 3], reference[i * 3 + 1], reference[i * 3 + 2])
          outputSum += SIMD3(Double(o.x), Double(o.y), Double(o.z))
          referenceSum += SIMD3(Double(r.x), Double(r.y), Double(r.z))
          n += 1
        }
        let difference = referenceSum / n - outputSum / n
        shift = SIMD3(Float(difference.x), Float(difference.y), Float(difference.z))
      }
    }
    try phase(0.75)

    var result = [UInt8](repeating: 0, count: count * 3)
    for i in 0..<count {
      let a = alpha[i]
      // Where alpha is 0 the blend is the reference exactly, whatever the output.
      guard a > 0 else {
        for c in 0..<3 { result[i * 3 + c] = reference[i * 3 + c] }
        continue
      }
      var kept = SIMD3(Float(output[i * 3]), Float(output[i * 3 + 1]), Float(output[i * 3 + 2]))
      if let shift {
        let shifted = rgb(fromLab: lab(output[i * 3], output[i * 3 + 1], output[i * 3 + 2]) + shift)
        kept = SIMD3(Float(shifted.0), Float(shifted.1), Float(shifted.2))
      }
      for c in 0..<3 {
        let value = Float(reference[i * 3 + c]) * (1 - a) + kept[c] * a
        // numpy's clip, then astype(uint8), which truncates.
        result[i * 3 + c] = UInt8(min(max(value, 0), 255))
      }
    }
    let restored = alpha.reduce(0) { $0 + ($1 > 0 ? 0 : 1) }
    let changed = core.reduce(0) { $0 + ($1 ? 1 : 0) }
    try phase(1)
    return Outcome(
      pixels: result, restored: Double(restored) / Double(count), changed: Double(changed) / Double(count), shift: shift,
      alpha: keepsAlpha ? alpha : nil)
  }

  /// Takes the `erased` pixels out of `alpha` altogether, and fades what's kept next to them
  /// (a smoothstep of the distance, as the feather is) over `fade` pixels. Only the erased part's
  /// own rectangle is gone through, not the whole image.
  static func fadeOut(_ erased: [UInt8], from alpha: inout [Float], width: Int, height: Int, over fade: Double) {
    var left = width, right = -1, top = height, bottom = -1
    for y in 0..<height {
      for x in 0..<width where erased[y * width + x] != 0 {
        left = min(left, x)
        right = max(right, x)
        top = min(top, y)
        bottom = y
      }
    }
    guard right >= left else { return }
    let reach = max(Int(fade.rounded(.up)), 0)
    left = max(left - reach, 0)
    right = min(right + reach, width - 1)
    top = max(top - reach, 0)
    bottom = min(bottom + reach, height - 1)
    let boxWidth = right - left + 1, boxHeight = bottom - top + 1
    var inside = [Bool](repeating: false, count: boxWidth * boxHeight)
    for y in 0..<boxHeight {
      for x in 0..<boxWidth { inside[y * boxWidth + x] = erased[(top + y) * width + left + x] != 0 }
    }
    guard fade > 0 else {
      for y in 0..<boxHeight {
        for x in 0..<boxWidth where inside[y * boxWidth + x] { alpha[(top + y) * width + left + x] = 0 }
      }
      return
    }
    let distance = distanceToCore(inside, width: boxWidth, height: boxHeight)
    for y in 0..<boxHeight {
      for x in 0..<boxWidth {
        let a = min(distance[y * boxWidth + x] / Float(fade), 1)
        alpha[(top + y) * width + left + x] *= a * a * (3 - 2 * a)
      }
    }
  }

  // MARK: Gaussian blur

  /// `cv2.getGaussianKernel(size, sigma)` for the size `GaussianBlur` picks for a float image.
  static func gaussianKernel(sigma: Double) -> [Float] {
    let size = Int((sigma * 4 * 2 + 1).rounded()) | 1
    let scale = -0.5 / (sigma * sigma)
    let weights = (0..<size).map { i -> Double in
      let x = Double(i) - Double(size - 1) * 0.5
      return exp(scale * x * x)
    }
    let total = weights.reduce(0, +)
    return weights.map { Float($0 / total) }
  }

  /// OpenCV's `BORDER_REFLECT_101` (`gfedcb|abcdefgh|gfedcba`) for any distance outside.
  static func reflect101(_ index: Int, _ count: Int) -> Int {
    guard count > 1 else { return 0 }
    let period = 2 * (count - 1)
    var i = index % period
    if i < 0 { i += period }
    return i < count ? i : period - i
  }

  /// A separable blur, rows then columns, as `cv2.GaussianBlur(src, (0, 0), sigma)`.
  static func gaussianBlur(_ plane: [Float], width: Int, height: Int, sigma: Double) -> [Float] {
    let kernel = gaussianKernel(sigma: sigma)
    let half = kernel.count / 2
    func pass(_ input: [Float], lines: Int, length: Int, stride: Int, step: Int) -> [Float] {
      var output = [Float](repeating: 0, count: input.count)
      input.withUnsafeBufferPointer { input in
        output.withUnsafeMutableBufferPointer { output in
          let input = input, output = output
          DispatchQueue.concurrentPerform(iterations: lines) { line in
            var padded = [Float](repeating: 0, count: length + 2 * half)
            for i in 0..<padded.count {
              padded[i] = input[line * stride + reflect101(i - half, length) * step]
            }
            var row = [Float](repeating: 0, count: length)
            vDSP_conv(padded, 1, kernel, 1, &row, 1, vDSP_Length(length), vDSP_Length(kernel.count))
            for i in 0..<length { output[line * stride + i * step] = row[i] }
          }
        }
      }
      return output
    }
    let rows = pass(plane, lines: height, length: width, stride: width, step: 1)
    return pass(rows, lines: width, length: height, stride: 1, step: width)
  }

  // MARK: Distance and ring

  /// `cv2.distanceTransform(1 - core, cv2.DIST_L2, 5)`: each pixel's distance to the nearest core
  /// pixel on OpenCV's 5 × 5 chamfer (`distanceTransform_5x5`), 0 on the core. Distances are
  /// capped at OpenCV's `DIST_MAX` (`INT_MAX >> 2` in 16.16 fixed point, 8192), which is where
  /// every pixel is with no core.
  static func distanceToCore(_ core: [Bool], width: Int, height: Int) -> [Float] {
    let shift = 16
    func fixed(_ value: Float) -> UInt32 { UInt32((Double(value) * Double(1 << shift)).rounded()) }
    let straight = fixed(1), diagonal = fixed(1.4), long = fixed(2.1969)
    let border = 2
    let rowLength = width + 2 * border
    let far = UInt32(Int32.max)
    let distanceMax = UInt32(Int32.max >> 2)
    var temp = [UInt32](repeating: far, count: rowLength * (height + 2 * border))
    func at(_ y: Int, _ x: Int) -> Int { (y + border) * rowLength + x + border }
    for y in 0..<height {
      for x in 0..<width {
        if core[y * width + x] {
          temp[at(y, x)] = 0
          continue
        }
        var t = temp[at(y - 2, x - 1)] &+ long
        t = min(t, temp[at(y - 2, x + 1)] &+ long)
        t = min(t, temp[at(y - 1, x - 2)] &+ long)
        t = min(t, temp[at(y - 1, x - 1)] &+ diagonal)
        t = min(t, temp[at(y - 1, x)] &+ straight)
        t = min(t, temp[at(y - 1, x + 1)] &+ diagonal)
        t = min(t, temp[at(y - 1, x + 2)] &+ long)
        t = min(t, temp[at(y, x - 1)] &+ straight)
        temp[at(y, x)] = t
      }
    }
    var distance = [Float](repeating: 0, count: width * height)
    let scale = 1 / Float(1 << shift)
    for y in stride(from: height - 1, through: 0, by: -1) {
      for x in stride(from: width - 1, through: 0, by: -1) {
        var t = temp[at(y, x)]
        if t > straight {
          t = min(t, temp[at(y + 2, x + 1)] &+ long)
          t = min(t, temp[at(y + 2, x - 1)] &+ long)
          t = min(t, temp[at(y + 1, x + 2)] &+ long)
          t = min(t, temp[at(y + 1, x + 1)] &+ diagonal)
          t = min(t, temp[at(y + 1, x)] &+ straight)
          t = min(t, temp[at(y + 1, x - 1)] &+ diagonal)
          t = min(t, temp[at(y + 1, x - 2)] &+ long)
          t = min(t, temp[at(y, x + 1)] &+ straight)
          temp[at(y, x)] = t
        }
        distance[y * width + x] = Float(min(t, distanceMax)) * scale
      }
    }
    return distance
  }

  /// `cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (size, size))` for `size = 2 × radius + 1`:
  /// each row's half width, from the top row.
  static func ellipseHalfWidths(radius: Int) -> [Int] {
    let inverse = radius > 0 ? 1 / Double(radius * radius) : 0
    return (0...(2 * radius)).map { i in
      let dy = i - radius
      return Int((Double(radius) * (Double(radius * radius - dy * dy) * inverse).squareRoot()).rounded())
    }
  }

  /// The pixels `cv2.dilate(core, ellipse)` reaches that aren't core themselves.
  static func ring(around core: [Bool], width: Int, height: Int, radius: Int) -> [Bool] {
    // Per row, how many core pixels lie left of each column, so a span is one subtraction.
    var before = [Int32](repeating: 0, count: (width + 1) * height)
    for y in 0..<height {
      for x in 0..<width {
        before[y * (width + 1) + x + 1] = before[y * (width + 1) + x] + (core[y * width + x] ? 1 : 0)
      }
    }
    let halfWidths = ellipseHalfWidths(radius: radius)
    var ring = [Bool](repeating: false, count: width * height)
    before.withUnsafeBufferPointer { before in
      ring.withUnsafeMutableBufferPointer { ring in
        let before = before, ring = ring
        DispatchQueue.concurrentPerform(iterations: height) { y in
          for x in 0..<width where !core[y * width + x] {
            for (row, half) in halfWidths.enumerated() {
              let source = y + row - radius
              guard source >= 0, source < height else { continue }
              let low = max(x - half, 0), high = min(x + half + 1, width)
              guard low < high else { continue }
              if before[source * (width + 1) + high] > before[source * (width + 1) + low] {
                ring[y * width + x] = true
                break
              }
            }
          }
        }
      }
    }
    return ring
  }

  // MARK: Lab

  /// `cv2.cvtColor(rgb / 255, cv2.COLOR_RGB2LAB)` on float pixels: sRGB to D65 Lab, L 0–100.
  static func lab(_ rgb: [UInt8]) -> [Float] {
    var lab = [Float](repeating: 0, count: rgb.count)
    for i in stride(from: 0, to: rgb.count, by: 3) {
      let pixel = self.lab(rgb[i], rgb[i + 1], rgb[i + 2])
      lab[i] = pixel.x
      lab[i + 1] = pixel.y
      lab[i + 2] = pixel.z
    }
    return lab
  }

  /// One pixel of `lab(_:)`.
  static func lab(_ red: UInt8, _ green: UInt8, _ blue: UInt8) -> SIMD3<Float> {
    func linear(_ v: Float) -> Float { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
    func f(_ t: Float) -> Float { t > 0.008856 ? cbrt(t) : 7.787 * t + 16 / 116 }
    let r = linear(Float(red) / 255), g = linear(Float(green) / 255), b = linear(Float(blue) / 255)
    let x = (0.412453 * r + 0.357580 * g + 0.180423 * b) / 0.950456
    let y = 0.212671 * r + 0.715160 * g + 0.072169 * b
    let z = (0.019334 * r + 0.119193 * g + 0.950227 * b) / 1.088754
    let fx = f(x), fy = f(y), fz = f(z)
    return SIMD3(y > 0.008856 ? 116 * fy - 16 : 903.3 * y, 500 * (fx - fy), 200 * (fy - fz))
  }

  /// `cv2.cvtColor(lab, cv2.COLOR_LAB2RGB)` clipped to 0–1, times 255, rounded half to even
  /// (snapback.py's `_from_lab`).
  static func rgb(fromLab lab: [Float]) -> [UInt8] {
    var rgb = [UInt8](repeating: 0, count: lab.count)
    for i in stride(from: 0, to: lab.count, by: 3) {
      let pixel = self.rgb(fromLab: SIMD3(lab[i], lab[i + 1], lab[i + 2]))
      rgb[i] = pixel.0
      rgb[i + 1] = pixel.1
      rgb[i + 2] = pixel.2
    }
    return rgb
  }

  /// One pixel of `rgb(fromLab:)`.
  static func rgb(fromLab lab: SIMD3<Float>) -> (UInt8, UInt8, UInt8) {
    func gamma(_ v: Float) -> Float { v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - 0.055 }
    let lThreshold: Float = 0.008856 * 903.3
    let fThreshold: Float = 7.787 * 0.008856 + 16 / 116
    let l = lab.x, a = lab.y, b = lab.z
    let y: Float, fy: Float
    if l <= lThreshold {
      y = l / 903.3
      fy = 7.787 * y + 16 / 116
    } else {
      fy = (l + 16) / 116
      y = fy * fy * fy
    }
    func inverse(_ t: Float) -> Float { t <= fThreshold ? (t - 16 / 116) / 7.787 : t * t * t }
    let x = inverse(a / 500 + fy) * 0.950456
    let z = inverse(fy - b / 200) * 1.088754
    func byte(_ linear: Float) -> UInt8 {
      let v = min(max(gamma(min(max(linear, 0), 1)), 0), 1)
      return UInt8((v * 255).rounded(.toNearestOrEven))
    }
    return (
      byte(3.240479 * x - 1.53715 * y - 0.498535 * z),
      byte(-0.969256 * x + 1.875991 * y + 0.041556 * z),
      byte(0.055648 * x - 0.204043 * y + 1.057311 * z)
    )
  }
}

// MARK: - Keep Unchanged Pixels

/// Snapback on a run's result, Atelier's Keep Unchanged Pixels: after an edit of the canvas image,
/// as Ideogram's pipeline runs it when its output is the size of its first reference. The canvas
/// goes to the engine at the output size, so the two line up pixel for pixel.
nonisolated extension Snapback {
  /// Why a run's result is left as the model made it, though the setting is on.
  enum Skip: Equatable, Sendable {
    /// The run doesn't edit an image on the canvas: Generate, an empty canvas, a video model, or
    /// a model that neither reads the canvas as a reference nor starts from it (Strength 1).
    case notEditing
    /// The canvas has a mask or transparent areas, which decide what changes themselves (the
    /// engine inpaints there, and Preserve Original After Inpaint puts the rest back).
    case masked
    /// The upscaler makes the result larger than the canvas.
    case upscaled
  }

  /// What the Keep Unchanged Pixels row's help says for each reason it doesn't run (`rowNote`).
  static func note(_ skip: Skip) -> String {
    switch skip {
    case .masked: "Not used when the canvas has a mask or transparent areas: they decide what changes."
    case .upscaled: "Not used with an upscaler, which makes the result larger than the canvas."
    case .notEditing: "Takes effect only when a run edits the canvas image: Edit mode, with an edit model or Strength below 100%."
    }
  }

  /// The inspector row's note for `skip`. A run that doesn't edit the canvas leaves the row
  /// enabled, so it can be turned on before switching to Edit; a mask or an upscaler disables it.
  @MainActor static func rowNote(_ skip: Skip) -> SettingDescriptor.ScreenNote {
    SettingDescriptor.ScreenNote(text: note(skip), disables: skip != .notEditing)
  }

  /// Settings records written since Keep Unchanged Pixels runs for every model carry this key, or
  /// a field of this name. Ones without it were written while it ran for Ideogram 4.6 dev only
  /// but was on for every model (`legacySettings`).
  static let anyModelKey = "keepUnchangedPixelsForAnyModel"

  /// `settings` from a record without `anyModelKey`: on is dropped unless `model` is Ideogram 4.6
  /// dev, leaving the model's default. Off, and anything else, stays.
  static func legacySettings(_ settings: [String: JSONValue], model: String?) -> [String: JSONValue] {
    guard settings["keepUnchangedPixels"] == .bool(true), !(model.map(Ideogram46.isIdeogram46) ?? false) else { return settings }
    var settings = settings
    settings["keepUnchangedPixels"] = nil
    return settings
  }

  /// Set by scripted runs to print what each run did.
  nonisolated(unsafe) static var logger: ((String) -> Void)?

  /// Whether `model` with `loras` changes an image on the canvas rather than drawing anew: an image
  /// model (not video, nor SeedVR2, which only upscales) that reads the canvas as a reference
  /// (edit models, the FLUX.2 family, Qwen Image 2.1: `CreateModel.usesReferences`) or starts from
  /// it at Strength below 1. Asks `RemoteModelTraits`, which knows a server's models too.
  static func editsCanvas(model: String, loras: [String], strength: Float) -> Bool {
    guard VideoModel(model: model, loras: loras) == nil else { return false }
    let version = RemoteModelTraits.version(of: model)
    guard version != .seedvr2_3b, version != .seedvr2_7b else { return false }
    return strength < 1 || readsReferences(model: model, loras: loras)
  }

  /// Whether `model` with `loras` is an image model that takes reference images (edit models, the
  /// FLUX.2 family, Qwen Image 2.1): with nothing on the canvas, what it makes is an edit of its
  /// moodboard picture.
  static func readsReferences(model: String, loras: [String]) -> Bool {
    guard VideoModel(model: model, loras: loras) == nil else { return false }
    let version = RemoteModelTraits.version(of: model)
    guard version != .seedvr2_3b, version != .seedvr2_7b else { return false }
    if version == .qwenImage2_1 { return true }
    let modifiers = [RemoteModelTraits.modifier(of: model)] + loras.map(RemoteModelTraits.modifier(ofLoRA:))
    return modifiers.contains {
      switch $0 {
      case .kontext, .kontextKv, .qwenimageEditPlus, .qwenimageEdit2511: true
      default: false
      }
    }
  }

  /// The full-size copy of `request`'s moodboard picture at `index`, when the step it makes keeps
  /// it: only the picture Keep Unchanged Pixels compares the step with (`unavailable`,
  /// `Project.firstReference`), since each is as large as the step itself.
  static func fullPicture(of request: GenerationEngine.Request, at index: Int) -> FullPicture? {
    guard let full = request.moodboard[index].full, index == request.moodboard.firstIndex(where: { $0.weight > 0 }) else { return nil }
    let isEdit = request.canvas == nil
      && readsReferences(model: request.model, loras: request.configuration.loras.compactMap(\.file))
    return isEdit || request.snapback != nil || request.colorMatch != nil ? full : nil
  }

  /// Why Keep Unchanged Pixels wouldn't run on a run of `model` that `sendsCanvas` (an image on the
  /// canvas, in Edit mode), with a mask or transparent areas (`masksCanvas`) and `upscaler`; nil
  /// when it would. The inspector disables its row for the same reasons. `masksCanvas` is asked
  /// only for runs that edit the canvas, since the inspector's answer reads the canvas.
  static func skip(
    model: String, loras: [String], strength: Float, upscaler: String?, sendsCanvas: Bool,
    masksCanvas: @autoclosure () -> Bool
  ) -> Skip? {
    guard sendsCanvas, editsCanvas(model: model, loras: loras, strength: strength) else { return .notEditing }
    if masksCanvas() { return .masked }
    if upscaler != nil { return .upscaled }
    return nil
  }

  /// Why Keep Unchanged Pixels doesn't run on `request`'s result, on or off (`skip`).
  static func skip(_ request: GenerationEngine.Request) -> Skip? {
    let configuration = request.configuration
    return skip(
      model: request.model, loras: configuration.loras.compactMap(\.file), strength: configuration.strength,
      upscaler: configuration.upscaler, sendsCanvas: request.canvas != nil, masksCanvas: request.mask != nil)
  }

  /// Whether Keep Unchanged Pixels runs on `request`'s result: on, and nothing `skip` names. The
  /// canvas's own transparency is checked once its pixels are read (`keepingUnchangedPixels`).
  static func applies(_ request: GenerationEngine.Request) -> Bool {
    request.configuration.keepUnchangedPixels && skip(request) == nil
  }

  /// `output` (a decoded image, [1, height, width, 3] in -1...1) with the pixels the edit didn't
  /// change put back from `request`'s canvas. Nil when it doesn't apply (`applies`), or the canvas
  /// has transparent pixels or isn't the output's size.
  static func keepingUnchangedPixels(_ output: Tensor<FloatType>, of request: GenerationEngine.Request) -> Tensor<FloatType>? {
    guard request.configuration.keepUnchangedPixels else { return nil }
    if let skip = skip(request) {
      if skip != .notEditing { logger?("keep unchanged pixels: skipped, \(skip == .masked ? "the canvas has a mask" : "the upscaler resizes the result")") }
      return nil
    }
    guard let canvas = request.canvas else { return nil }
    let shape = output.shape
    let width = shape.count == 4 ? shape[2] : 0, height = shape.count == 4 ? shape[1] : 0
    guard shape.count == 4, shape[0] == 1, shape[3] == 3, canvas.width == width, canvas.height == height else {
      logger?("keep unchanged pixels: skipped, the result (\(width)x\(height)) isn't the canvas's size (\(canvas.width)x\(canvas.height))")
      return nil
    }
    guard let reference = rgb8(canvas), reference.isOpaque else {
      logger?("keep unchanged pixels: skipped, the canvas has transparent areas")
      return nil
    }
    let started = Date()
    var made = [UInt8](repeating: 0, count: width * height * 3)
    output.withUnsafeBytes { raw in
      let values = raw.bindMemory(to: FloatType.self)
      // As `ImageTensor.cgImage` saves it, and as the pipeline's `_decode` makes its 8-bit image.
      for i in 0..<made.count { made[i] = UInt8(clamping: Int(((Float(values[i]) + 1) * 127.5).rounded())) }
    }
    let outcome = run(output: made, reference: reference.rgb, width: width, height: height)
    var tensor = Tensor<FloatType>(.CPU, .NHWC(1, height, width, 3))
    tensor.withUnsafeMutableBytes { raw in
      let values = raw.bindMemory(to: FloatType.self)
      for i in 0..<outcome.pixels.count { values[i] = FloatType(Float(outcome.pixels[i]) / 127.5 - 1) }
    }
    if let logger {
      let shift = outcome.shift.map { String(format: "L %+.2f a %+.2f b %+.2f", $0.x, $0.y, $0.z) } ?? "none"
      logger(
        String(
          format: "keep unchanged pixels: %.1f%% put back exactly, %.1f%% changed, shade shift %@, %.0f ms (%dx%d)",
          outcome.restored * 100, outcome.changed * 100, shift, Date().timeIntervalSince(started) * 1000, width, height))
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
}
