@testable import Atelier
import Testing

/// Snapback (`Snapback`, Ideogram 4.6's snapback.py) against values worked out by hand in plain
/// Python, without numpy or OpenCV: the OpenCV steps written out as OpenCV documents and
/// implements them (`getGaussianKernel`, reflect-101 borders, `distanceTransform_5x5`'s 16.16
/// chamfer, the `MORPH_ELLIPSE` rows, `cvtColor`'s float sRGB/Lab formulas).
@Suite(.tags(.smoke))
struct SnapbackTests {
  /// `cv2.getGaussianKernel(9, 1)`, and `GaussianBlur((0, 0), 8)`'s 65-tap kernel on a float image.
  @Test func gaussianKernels() {
    let one = Snapback.gaussianKernel(sigma: 1)
    let expected: [Float] = [0.00013383, 0.00443186, 0.05399113, 0.24197145, 0.39894347, 0.24197145, 0.05399113, 0.00443186, 0.00013383]
    #expect(one.count == 9)
    for (value, reference) in zip(one, expected) { #expect(abs(value - reference) < 1e-7) }
    let eight = Snapback.gaussianKernel(sigma: 8)
    #expect(eight.count == 65)
    #expect(abs(eight[32] - 0.04987018) < 1e-7)
    #expect(abs(eight.reduce(0, +) - 1) < 1e-5)
  }

  @Test func reflect101Borders() {
    #expect((-3...8).map { Snapback.reflect101($0, 5) } == [3, 2, 1, 0, 1, 2, 3, 4, 3, 2, 1, 0])
    #expect(Snapback.reflect101(-4, 1) == 0)
  }

  /// One core pixel in the middle of 7 × 7: 1 straight, 1.4 diagonal, 2.1969 a knight's move, sums
  /// beyond, each rounded to 1/65,536 as OpenCV's fixed point does.
  @Test func chamferDistance() {
    var core = [Bool](repeating: false, count: 49)
    core[3 * 7 + 3] = true
    let distance = Snapback.distanceToCore(core, width: 7, height: 7)
    let rows: [(Int, [Float])] = [
      (0, [4.199982, 3.596893, 3.196899, 3.0, 3.196899, 3.596893, 4.199982]),
      (1, [3.596893, 2.799988, 2.196899, 2.0, 2.196899, 2.799988, 3.596893]),
      (3, [3, 2, 1, 0, 1, 2, 3]),
      (6, [4.199982, 3.596893, 3.196899, 3.0, 3.196899, 3.596893, 4.199982]),
    ]
    for (y, expected) in rows {
      for x in 0..<7 { #expect(abs(distance[y * 7 + x] - expected[x]) < 1e-5, "(\(x), \(y))") }
    }
    // No core: OpenCV's DIST_MAX, far beyond any feather.
    #expect(Snapback.distanceToCore([Bool](repeating: false, count: 4), width: 2, height: 2).allSatisfy { $0 == 8192 })
  }

  /// `getStructuringElement(MORPH_ELLIPSE, (7, 7))` and the first rows of the 121 × 121 one
  /// snapback dilates with.
  @Test func ellipseRows() {
    #expect(Snapback.ellipseHalfWidths(radius: 3) == [0, 2, 3, 3, 3, 2, 0])
    #expect(Array(Snapback.ellipseHalfWidths(radius: 60).prefix(6)) == [0, 11, 15, 19, 22, 24])
  }

  @Test func labConversions() {
    let lab = Snapback.lab([255, 0, 0, 255, 255, 255, 0, 0, 0, 10, 200, 90])
    let expected: [Float] = [53.2406, 80.0942, 67.2015, 100, 0, 0, 0, 0, 0, 70.9458, -64.8988, 43.0492]
    for (value, reference) in zip(lab, expected) { #expect(abs(value - reference) < 2e-3, "\(value) vs \(reference)") }
    #expect(Snapback.rgb(fromLab: lab) == [255, 0, 0, 255, 255, 255, 0, 0, 0, 10, 200, 90])
  }

  /// A 24 × 20 gradient whose "edit" repaints a 6 × 6 block and brightens the rest by about 4 with
  /// a little ripple, through snapback with a 1-pixel blur and a 4-pixel feather (the script's
  /// own 8 and 60 would cover the whole picture): row 9 crosses the block, column 11 runs down it.
  /// Within 1 of the Python figures, which work in doubles where this works in floats.
  @Test func smallEditMatchesTheScript() {
    let width = 24, height = 20
    var reference = [UInt8](), output = [UInt8]()
    for y in 0..<height {
      for x in 0..<width {
        for c in 0..<3 {
          let value = (x * 9 + y * 5 + c * 40) % 256
          reference.append(UInt8(value))
          if (8..<14).contains(x), (6..<12).contains(y) {
            output.append([200, 30, 90][c])
          } else {
            output.append(UInt8(min(max(value + 4 + (x * 7 + y * 3 + c) % 5 - 2, 0), 255)))
          }
        }
      }
    }
    func row(_ image: [UInt8], _ y: Int) -> [Int] { (0..<width * 3).map { Int(image[y * width * 3 + $0]) } }
    func column(_ image: [UInt8], _ x: Int) -> [Int] { (0..<height).flatMap { y in (0..<3).map { Int(image[(y * width + x) * 3 + $0]) } } }
    func close(_ a: [Int], _ b: [Int]) -> Bool { a.count == b.count && zip(a, b).allSatisfy { abs($0 - $1) <= 1 } }

    let shaded = Snapback.apply(output: output, reference: reference, width: width, height: height, blur: 1, feather: 4)
    let row9 = [
      45, 85, 125, 54, 94, 134, 63, 103, 143, 72, 112, 152, 80, 120, 161, 90, 130, 171, 100, 137, 178, 107, 148, 189,
      196, 23, 87, 196, 23, 87, 196, 23, 87, 196, 23, 87, 196, 23, 87, 196, 23, 87, 169, 210, 251, 180, 220, 0, 190,
      228, 9, 197, 238, 21, 207, 247, 31, 216, 0, 40, 225, 9, 49, 234, 18, 58, 243, 27, 67, 252, 36, 76,
    ]
    let column11 = [
      99, 139, 179, 104, 144, 184, 109, 149, 188, 113, 154, 194, 120, 157, 198, 124, 165, 206, 196, 23, 87, 196, 23,
      87, 196, 23, 87, 196, 23, 87, 196, 23, 87, 196, 23, 87, 160, 201, 237, 163, 204, 244, 170, 208, 248, 174, 214,
      253, 179, 219, 3, 184, 224, 8, 189, 229, 13, 194, 234, 18,
    ]
    #expect(close(row(shaded, 9), row9), "\(row(shaded, 9))")
    #expect(close(column(shaded, 11), column11), "\(column(shaded, 11))")

    let unshaded = Snapback.apply(
      output: output, reference: reference, width: width, height: height, blur: 1, feather: 4, shadeMatch: false)
    let row9Unshaded = [
      45, 85, 125, 54, 94, 134, 63, 103, 143, 72, 112, 152, 81, 121, 161, 92, 132, 173, 104, 140, 181, 111, 152, 193,
      200, 30, 90, 200, 30, 90, 200, 30, 90, 200, 30, 90, 200, 30, 90, 200, 30, 90, 173, 214, 255, 183, 224, 9, 192,
      230, 14, 198, 238, 22, 207, 247, 31, 216, 0, 40, 225, 9, 49, 234, 18, 58, 243, 27, 67, 252, 36, 76,
    ]
    #expect(close(row(unshaded, 9), row9Unshaded), "\(row(unshaded, 9))")
  }

  /// With the script's own settings: an output the same as its reference comes back unchanged, and
  /// so does one changed by less than the threshold everywhere (nothing counts as edited, so all
  /// of it is the reference's). A repainted square stays, shifted to the reference's shade, and
  /// pixels beyond the 60-pixel feather are the reference's exactly.
  /// Each setting does what the Keep Unchanged Pixels… sheet says: a higher threshold puts back
  /// more, no feather leaves a hard edge, shade matching off moves nothing, and the preview's
  /// scaled-down comparison puts back close to the share the full size does.
  @Test func settingsChangeTheOutcome() throws {
    let width = 128, height = 128
    var reference = [UInt8](), output = [UInt8]()
    for y in 0..<height {
      for x in 0..<width {
        for c in 0..<3 {
          let value = UInt8((x + y * 2 + c * 70) % 220 + 20)
          reference.append(value)
          // A block repainted, a band nudged by 10, and the rest by 2.
          let nudge: UInt8 = (0..<16).contains(y) ? 10 : 2
          output.append((48..<80).contains(x) && (48..<80).contains(y) ? [230, 30, 60][c] : value &+ nudge)
        }
      }
    }
    func outcome(threshold: Float = 15, blur: Double = 2, feather: Double = 12, shadeMatch: Bool = true) -> Snapback.Outcome {
      Snapback.run(
        output: output, reference: reference, width: width, height: height, changeThreshold: threshold, blur: blur, feather: feather,
        shadeMatch: shadeMatch)
    }
    let low = outcome(threshold: 6), high = outcome(threshold: 30)
    #expect(high.restored > low.restored && high.changed < low.changed, "the band counts as changed only under a low threshold")

    let hard = outcome(blur: 0, feather: 0, shadeMatch: false)
    let edge = (64 * width + 47) * 3, inside = (64 * width + 48) * 3
    #expect(Array(hard.pixels[edge..<edge + 3]) == Array(reference[edge..<edge + 3]), "next to the block, the original")
    #expect(Array(hard.pixels[inside..<inside + 3]) == [230, 30, 60], "in it, the edit")
    #expect(outcome(shadeMatch: false).shift == nil && outcome().shift != nil)

    // At half size, with the blur and feather halved, as the sheet previews it.
    func half(_ image: [UInt8]) -> [UInt8] {
      (0..<(height / 2)).flatMap { y in (0..<(width / 2)).flatMap { x in (0..<3).map { image[((y * 2) * width + x * 2) * 3 + $0] } } }
    }
    let full = outcome()
    let small = Snapback.run(
      output: half(output), reference: half(reference), width: width / 2, height: height / 2, changeThreshold: 15, blur: 1, feather: 6)
    #expect(abs(small.restored - full.restored) < 0.05 && abs(small.changed - full.changed) < 0.05, "\(small.restored) \(full.restored)")

    // Stopped between stages when asked.
    var stages: [Double] = []
    #expect(throws: CancellationError.self) {
      try Snapback.run(
        output: output, reference: reference, width: width, height: height, changeThreshold: 15, blur: 2, feather: 12,
        shadeMatch: true, keepsAlpha: true
      ) { fraction in
        stages.append(fraction)
        if fraction >= 0.5 { throw CancellationError() }
      }
    }
    #expect(stages == [0.1, 0.3, 0.5])
    let weighed = try Snapback.run(
      output: output, reference: reference, width: width, height: height, changeThreshold: 15, blur: 2, feather: 12,
      shadeMatch: true, keepsAlpha: true
    ) { _ in }
    #expect(weighed.alpha?.count == width * height && weighed.pixels == full.pixels)
  }

  @Test func scriptDefaults() {
    let width = 160, height = 160
    let reference = (0..<width * height * 3).map { UInt8(($0 / 3 % width + $0 / 3 / width + $0 % 3 * 50) % 200 + 20) }
    #expect(Snapback.apply(output: reference, reference: reference, width: width, height: height) == reference)
    let nudged = reference.map { $0 &+ 6 }
    #expect(Snapback.apply(output: nudged, reference: reference, width: width, height: height) == reference)
    var edited = nudged
    for y in 70..<90 {
      for x in 70..<90 {
        for c in 0..<3 { edited[(y * width + x) * 3 + c] = [240, 10, 10][c] }
      }
    }
    let result = Snapback.apply(output: edited, reference: reference, width: width, height: height)
    for index in [0, 159 * 3 + 1, 159 * width * 3 + 2] { #expect(result[index] == reference[index]) }
    let centre = (80 * width + 80) * 3
    #expect(result[centre] > 200 && result[centre + 1] < 40 && result[centre + 2] < 40)
  }
}
