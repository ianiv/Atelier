@testable import Atelier
import CoreGraphics
@preconcurrency import Diffusion
import Foundation
@preconcurrency import NNC
import Testing

/// `ImageTensor.cgImage(from:)` gives the same bytes as the scalar conversion it is a faster form
/// of, which gallery originals, Share with Metadata and Export depend on: every Float16 value in
/// every color channel, both tensor layouts, and shapes that end partway through a chunk.
struct ImageTensorTests {
  /// The scalar conversion: `(v + 1) · 127.5` rounded half away from zero, then clamped. `Int(_:)`
  /// traps on a non-finite value, so it answers nil for those.
  static func reference(_ half: Float16) -> UInt8? {
    let v = (Float(half) + 1) * 127.5
    guard v.isFinite else { return nil }
    return UInt8(clamping: Int(v.rounded()))
  }

  /// What the conversion gives the values `reference` can't take.
  static func nonFinite(_ half: Float16) -> UInt8 {
    half == .infinity ? 255 : 0
  }

  static func expected(_ half: Float16) -> UInt8 {
    reference(half) ?? nonFinite(half)
  }

  /// A `[1, height, width, channels]` tensor whose pixel `p`, channel `c` holds `value(p, c)`.
  static func tensor(width: Int, height: Int, channels: Int, value: (Int, Int) -> Float16) -> Tensor<FloatType> {
    var tensor = Tensor<FloatType>(.CPU, .NHWC(1, height, width, channels))
    tensor.withUnsafeMutableBytes { raw in
      let values = raw.bindMemory(to: FloatType.self)
      for pixel in 0..<(width * height) {
        for c in 0..<channels { values[pixel * channels + c] = value(pixel, c) }
      }
    }
    return tensor
  }

  static func bytes(_ image: CGImage) -> [UInt8] {
    guard let data = image.dataProvider?.data else { return [] }
    return [UInt8](data as Data)
  }

  /// Checks the image of `tensor` against `expected` for each pixel's color (the color channels
  /// start after the alpha in a 4-channel tensor) and an opaque alpha.
  static func check(_ tensor: Tensor<FloatType>, value: (Int, Int) -> Float16) {
    let shape = tensor.shape
    let (height, width, channels) = (shape[1], shape[2], shape[3])
    let first = channels == 4 ? 1 : 0
    guard let image = ImageTensor.cgImage(from: tensor) else {
      Issue.record("no image for \(width)×\(height)×\(channels)")
      return
    }
    #expect(image.width == width)
    #expect(image.height == height)
    #expect(image.bytesPerRow == width * 4)
    let rgba = bytes(image)
    #expect(rgba.count == width * height * 4)
    guard rgba.count == width * height * 4 else { return }
    var mismatches = 0
    for pixel in 0..<(width * height) {
      for c in 0..<3 {
        let half = value(pixel, first + c)
        let got = rgba[pixel * 4 + c]
        if got != expected(half) {
          mismatches += 1
          if mismatches <= 5 {
            Issue.record("\(width)×\(height)×\(channels) pixel \(pixel) channel \(c): \(half) (0x\(String(half.bitPattern, radix: 16))) gave \(got), expected \(expected(half))")
          }
        }
      }
      if rgba[pixel * 4 + 3] != 255 {
        mismatches += 1
        if mismatches <= 5 { Issue.record("\(width)×\(height)×\(channels) pixel \(pixel) alpha \(rgba[pixel * 4 + 3])") }
      }
    }
    #expect(mismatches == 0)
  }

  /// Every bit pattern in every color channel: pixel `p` holds `p`, `p` with its sign flipped, and
  /// `65535 − p`.
  static func everyHalf(_ pixel: Int, _ channel: Int) -> Float16 {
    let pattern = UInt16(pixel)
    switch channel {
    case 0: return Float16(bitPattern: pattern)
    case 1: return Float16(bitPattern: pattern ^ 0x8000)
    default: return Float16(bitPattern: ~pattern)
    }
  }

  @Test func everyFloat16InRGB() {
    Self.check(Self.tensor(width: 256, height: 256, channels: 3, value: Self.everyHalf), value: Self.everyHalf)
  }

  /// ARGB: the alpha (a pattern of its own, NaNs included) is skipped and the color comes after it.
  @Test func everyFloat16InARGB() {
    let value: (Int, Int) -> Float16 = { pixel, channel in
      channel == 0 ? Float16(bitPattern: UInt16(truncatingIfNeeded: pixel &* 40503 &+ 7)) : Self.everyHalf(pixel, channel - 1)
    }
    Self.check(Self.tensor(width: 256, height: 256, channels: 4, value: value), value: value)
  }

  @Test func nonFiniteValues() {
    #expect(Self.nonFinite(.infinity) == 255)
    #expect(Self.nonFinite(-.infinity) == 0)
    #expect(Self.nonFinite(.nan) == 0)
    #expect(Self.reference(.infinity) == nil)
    #expect(Self.reference(.nan) == nil)
    #expect(Self.reference(-1) == 0)
    #expect(Self.reference(1) == 255)
  }

  /// Odd sizes, ones smaller than a chunk and ones ending just before or after a chunk's end, with
  /// values from a fixed sequence spread over and past [-1, 1].
  @Test(arguments: [(1, 1), (3, 7), (7, 3), (127, 129), (128, 128), (129, 127), (181, 181), (1, 16385), (16385, 1)])
  func oddShapes(width: Int, height: Int) {
    var state = UInt64(width * 131 + height)
    var values: [Float16] = []
    for _ in 0..<(width * height * 4) {
      state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      values.append(Float16(Float(Int64(state >> 40) % 3000) / 1000 - 1.5))
    }
    for channels in [3, 4] {
      let value: (Int, Int) -> Float16 = { pixel, channel in values[pixel * channels + channel] }
      Self.check(Self.tensor(width: width, height: height, channels: channels, value: value), value: value)
    }
  }

  @Test func refusesOtherShapes() {
    #expect(ImageTensor.cgImage(from: Tensor<FloatType>(.CPU, .NHWC(1, 4, 4, 2))) == nil)
  }
}
