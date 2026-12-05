@preconcurrency import Diffusion
import Foundation
@preconcurrency import NNC

/// SeedVR2's LAB color fix for one frame, as the engine's `ColorCalibrator` runs it for
/// `colorCalibration: .lab` without a mask: the result's fine detail on the reference's low
/// frequencies (`ccv_wavelet_decompose`, five levels of a dilated 3×3 blur), then each LAB channel
/// histogram-matched to the reference's (lightness only a fifth of the way). One step of SeedVR2
/// drifts the colors; this pulls them back to the input's. The engine's type is internal to
/// LocalImageGenerator, which the video upscaler doesn't go through, so it's mirrored here.
nonisolated enum SeedVR2ColorFix {
  private static let histogramBinCount = 4096

  /// `image` with its colors matched to `reference`, both `[1, height, width, 3]` in [-1, 1] at
  /// the same size; `image` unchanged when they differ.
  static func calibrated(_ image: Tensor<FloatType>, reference: Tensor<FloatType>) -> Tensor<FloatType> {
    let shape = image.shape
    guard shape.count == 4, shape[0] == 1, shape[3] == 3, reference.shape == shape else { return image }
    let height = shape[1], width = shape[2]
    let count = width * height * 3
    let content = floats(image, count: count)
    let style = floats(reference, count: count)
    let contentHigh = decomposed(content, width: width, height: height).high
    let styleLow = decomposed(style, width: width, height: height).low
    var reconstructed = [Float](repeating: 0, count: count)
    for i in 0..<count { reconstructed[i] = clamp(contentHigh[i] + styleLow[i], -1, 1) }
    let contentLab = lab(reconstructed, pixels: width * height)
    let styleLab = lab(style, pixels: width * height)
    let pixelCount = width * height
    let l = transfer(contentLab, styleLab, channel: 0, pixels: pixelCount, lower: 0, upper: 100)
    let a = transfer(contentLab, styleLab, channel: 1, pixels: pixelCount, lower: -128, upper: 127)
    let b = transfer(contentLab, styleLab, channel: 2, pixels: pixelCount, lower: -128, upper: 127)
    var output = Tensor<FloatType>(.CPU, .NHWC(1, height, width, 3))
    output.withUnsafeMutableBytes { raw in
      nonisolated(unsafe) let values = raw.bindMemory(to: FloatType.self)
      DispatchQueue.concurrentPerform(iterations: height) { y in
        for x in 0..<width {
          let offset = (y * width + x) * 3
          let l0 = contentLab[offset]
          let lightness = 0.8 * l0 + 0.2 * l[bin(l0, 0, 100)]
          let (r, g, blue) = rgb(
            l: lightness, a: a[bin(contentLab[offset + 1], -128, 127)], b: b[bin(contentLab[offset + 2], -128, 127)])
          values[offset] = FloatType(r)
          values[offset + 1] = FloatType(g)
          values[offset + 2] = FloatType(blue)
        }
      }
    }
    return output
  }

  private static func floats(_ tensor: Tensor<FloatType>, count: Int) -> [Float] {
    var values = [Float](repeating: 0, count: count)
    tensor.withUnsafeBytes { raw in
      let source = raw.bindMemory(to: FloatType.self)
      for i in 0..<count { values[i] = Float(source[i]) }
    }
    return values
  }

  /// `ccv_wavelet_decompose`: five blurs at radii 1, 2, 4, 8 and 16 (at most an eighth of the
  /// shorter side), each level's detail added to `high` and the last blur left as `low`.
  static func decomposed(_ image: [Float], width: Int, height: Int) -> (high: [Float], low: [Float]) {
    var high = [Float](repeating: 0, count: image.count)
    var low = image
    var blurred = [Float](repeating: 0, count: image.count)
    let maxRadius = max(1, min(width, height) / 8)
    for requested in [1, 2, 4, 8, 16] {
      let radius = min(requested, maxRadius)
      blur(low, into: &blurred, width: width, height: height, radius: radius)
      for i in 0..<image.count {
        high[i] += low[i] - blurred[i]
        low[i] = blurred[i]
      }
    }
    return (high, low)
  }

  /// `_ccv_wavelet_blur_32f`: a 3×3 binomial kernel with taps `radius` apart, edges repeated.
  private static func blur(_ source: [Float], into output: inout [Float], width: Int, height: Int, radius: Int) {
    source.withUnsafeBufferPointer { a in
      output.withUnsafeMutableBufferPointer { b in
        nonisolated(unsafe) let a = a
        nonisolated(unsafe) let b = b
        DispatchQueue.concurrentPerform(iterations: height) { y in
          let up = max(y - radius, 0) * width * 3
          let middle = y * width * 3
          let down = min(y + radius, height - 1) * width * 3
          for x in 0..<width {
            let left = max(x - radius, 0) * 3
            let center = x * 3
            let right = min(x + radius, width - 1) * 3
            for c in 0..<3 {
              let top = 0.0625 * a[up + left + c] + 0.125 * a[up + center + c] + 0.0625 * a[up + right + c]
              let row = 0.125 * a[middle + left + c] + 0.25 * a[middle + center + c] + 0.125 * a[middle + right + c]
              let bottom = 0.0625 * a[down + left + c] + 0.125 * a[down + center + c] + 0.0625 * a[down + right + c]
              b[middle + center + c] = top + row + bottom
            }
          }
        }
      }
    }
  }

  private static func lab(_ rgb: [Float], pixels: Int) -> [Float] {
    var lab = [Float](repeating: 0, count: rgb.count)
    rgb.withUnsafeBufferPointer { source in
      lab.withUnsafeMutableBufferPointer { target in
        nonisolated(unsafe) let source = source
        nonisolated(unsafe) let target = target
        let rows = max(1, pixels / 4096)
        DispatchQueue.concurrentPerform(iterations: rows) { row in
          let start = row * pixels / rows, end = (row + 1) * pixels / rows
          for i in start..<end {
            let offset = i * 3
            let r = linear(clamp((source[offset] + 1) * 0.5, 0, 1))
            let g = linear(clamp((source[offset + 1] + 1) * 0.5, 0, 1))
            let blue = linear(clamp((source[offset + 2] + 1) * 0.5, 0, 1))
            let fx = labF((0.4124564 * r + 0.3575761 * g + 0.1804375 * blue) / 0.95047)
            let fy = labF(0.2126729 * r + 0.7151522 * g + 0.0721750 * blue)
            let fz = labF((0.0193339 * r + 0.1191920 * g + 0.9503041 * blue) / 1.08883)
            target[offset] = 116 * fy - 16
            target[offset + 1] = 500 * (fx - fy)
            target[offset + 2] = 200 * (fy - fz)
          }
        }
      }
    }
    return lab
  }

  /// `histogramMatchBinned`: for each of the content's bins, the reference's value at the same
  /// rank.
  private static func transfer(
    _ content: [Float], _ style: [Float], channel: Int, pixels: Int, lower: Float, upper: Float
  ) -> [Float] {
    var contentHistogram = [Int](repeating: 0, count: histogramBinCount)
    var styleHistogram = [Int](repeating: 0, count: histogramBinCount)
    for i in 0..<pixels {
      contentHistogram[bin(content[i * 3 + channel], lower, upper)] += 1
      styleHistogram[bin(style[i * 3 + channel], lower, upper)] += 1
    }
    var table = [Float](repeating: 0, count: histogramBinCount)
    var contentPrefix = 0
    var stylePrefix = styleHistogram[0]
    var styleBin = 0
    for contentBin in 0..<histogramBinCount {
      contentPrefix += contentHistogram[contentBin]
      if contentPrefix == 0 {
        table[contentBin] = value(contentBin, lower, upper)
        continue
      }
      // The engine compares the prefixes scaled by the other's count; both count every pixel here.
      while styleBin < histogramBinCount - 1, stylePrefix < contentPrefix {
        styleBin += 1
        stylePrefix += styleHistogram[styleBin]
      }
      table[contentBin] = value(styleBin, lower, upper)
    }
    return table
  }

  private static func rgb(l: Float, a: Float, b: Float) -> (Float, Float, Float) {
    let fy = (l + 16) / 116
    let fx = fy + a / 500
    let fz = fy - b / 200
    let x = 0.95047 * labFInverse(fx)
    let y = labFInverse(fy)
    let z = 1.08883 * labFInverse(fz)
    let r = gamma(3.2404542 * x - 1.5371385 * y - 0.4985314 * z) * 2 - 1
    let g = gamma(-0.9692660 * x + 1.8760108 * y + 0.0415560 * z) * 2 - 1
    let blue = gamma(0.0556434 * x - 0.2040259 * y + 1.0572252 * z) * 2 - 1
    return (clamp(r, -1, 1), clamp(g, -1, 1), clamp(blue, -1, 1))
  }

  private static func linear(_ value: Float) -> Float {
    value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
  }

  private static func gamma(_ value: Float) -> Float {
    let value = clamp(value, 0, 1)
    return value <= 0.0031308 ? 12.92 * value : 1.055 * pow(value, 1.0 / 2.4) - 0.055
  }

  private static func labF(_ value: Float) -> Float {
    value > 216.0 / 24_389.0 ? pow(value, 1.0 / 3.0) : (24_389.0 / 27.0 * value + 16) / 116
  }

  private static func labFInverse(_ value: Float) -> Float {
    let cubed = value * value * value
    return cubed > 216.0 / 24_389.0 ? cubed : (116 * value - 16) / (24_389.0 / 27.0)
  }

  private static func bin(_ value: Float, _ lower: Float, _ upper: Float) -> Int {
    let scale = Float(histogramBinCount - 1) / (upper - lower)
    return min(max(Int((clamp(value, lower, upper) - lower) * scale), 0), histogramBinCount - 1)
  }

  private static func value(_ bin: Int, _ lower: Float, _ upper: Float) -> Float {
    lower + Float(bin) * (upper - lower) / Float(histogramBinCount - 1)
  }

  private static func clamp(_ value: Float, _ lower: Float, _ upper: Float) -> Float {
    min(max(value, lower), upper)
  }
}
