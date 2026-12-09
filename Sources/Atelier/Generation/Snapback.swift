import Accelerate
import Foundation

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

  /// `output` with its unchanged pixels taken from `reference`; both interleaved 8-bit RGB,
  /// `width` × `height`, the same size (the script resizes the reference first; Atelier only
  /// calls it when the sizes match).
  static func apply(
    output: [UInt8], reference: [UInt8], width: Int, height: Int, changeThreshold: Float = changeThreshold,
    blur: Double = blur, feather: Double = feather, shadeMatch: Bool = true
  ) -> [UInt8] {
    let count = width * height
    guard width > 0, height > 0, output.count == count * 3, reference.count == count * 3 else { return output }
    var difference = [Float](repeating: 0, count: count)
    for i in 0..<count {
      let r = abs(Float(output[i * 3]) - Float(reference[i * 3]))
      let g = abs(Float(output[i * 3 + 1]) - Float(reference[i * 3 + 1]))
      let b = abs(Float(output[i * 3 + 2]) - Float(reference[i * 3 + 2]))
      difference[i] = (r + g + b) / 3
    }
    if blur > 0 { difference = gaussianBlur(difference, width: width, height: height, sigma: blur) }
    let core = difference.map { $0 >= changeThreshold }

    var alpha: [Float]
    if feather > 0 {
      let distance = distanceToCore(core, width: width, height: height)
      let feather = Float(feather)
      alpha = distance.map { d in
        let a = min(max(1 - d / feather, 0), 1)
        return a * a * (3 - 2 * a)
      }
    } else {
      alpha = core.map { $0 ? 1 : 0 }
    }

    // Shade matching moves the output in Lab by the difference of the mean colours over the ring.
    var shift: SIMD3<Float>?
    if shadeMatch, core.contains(true) {
      let radius = max(Int(feather.rounded(.toNearestOrEven)), 1)
      let ring = self.ring(around: core, width: width, height: height, radius: radius)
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
    return result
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
