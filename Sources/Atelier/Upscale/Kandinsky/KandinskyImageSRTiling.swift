import Foundation

/// How Kandinsky ImageSR cuts an image into tiles and puts the results back together, following
/// the reference pipeline (pipeline.py `__call__`, tiling.py):
///
/// - The source is replicate-padded at the bottom and right up to one source tile (1024 pixels
///   divided by the scale) where it's smaller (`pad_to_min_tile`); a larger side isn't padded.
/// - Source tiles start every three quarters of a tile, the last one moved back to the edge
///   (`tile_positions`).
/// - Each source tile is enlarged to 1024 × 1024 with PyTorch's bicubic (`F.interpolate`, A = −0.75,
///   `align_corners=False`, edge pixels repeated) and clamped to 0…1; at 1× it isn't resized.
/// - Each result tile is weighted by a Hann window whose halves at the image's edges are flat
///   (`boundary_aware_window`); the sums are divided by the summed weights (at least 1e-6) and
///   cropped to the source's size times the scale.
nonisolated enum KandinskyImageSRTiling {
  /// One tile: its place in the grid, where it starts in the padded source, and which of its sides
  /// lie on the image's edges (those halves of its window are flat).
  struct Tile: Equatable {
    var row: Int
    var column: Int
    var top: Int
    var left: Int
    var isTop: Bool
    var isBottom: Bool
    var isLeft: Bool
    var isRight: Bool
  }

  /// A source tile's side at `scale`: 1024, 512 or 256 pixels.
  static func sourceTile(scale: Int) -> Int { KandinskyImageSRConfig.tileSize / max(scale, 1) }

  /// The distance between source tiles' starts: 768, 384 or 192 pixels
  /// (`max(1, int(lq_tile * (1 - overlap)))`).
  static func stride(scale: Int) -> Int {
    max(1, Int(Double(sourceTile(scale: scale)) * (1 - KandinskyImageSRConfig.overlap)))
  }

  /// The tiles' starts along a side `length` long: every `stride`, then one ending at the edge if
  /// the last doesn't reach it; just 0 when one tile covers it (tiling.py `tile_positions`).
  static func positions(length: Int, tile: Int, stride: Int) -> [Int] {
    guard length > tile, stride > 0 else { return [0] }
    var positions = Array(Swift.stride(from: 0, to: length - tile, by: stride))
    if let last = positions.last, last + tile < length { positions.append(length - tile) }
    return positions
  }

  /// The source's size after padding: each side at least one source tile (`pad_to_min_tile`).
  static func paddedSize(width: Int, height: Int, scale: Int) -> (width: Int, height: Int) {
    let tile = sourceTile(scale: scale)
    return (max(width, tile), max(height, tile))
  }

  /// The result's size: exactly the source's times the scale, 1× included.
  static func outputSize(width: Int, height: Int, scale: Int) -> (width: Int, height: Int) {
    (width * scale, height * scale)
  }

  /// Every tile of a `width` × `height` source at `scale`, row by row, as the reference visits them.
  static func tiles(width: Int, height: Int, scale: Int) -> [Tile] {
    let padded = paddedSize(width: width, height: height, scale: scale)
    let tile = sourceTile(scale: scale)
    let step = stride(scale: scale)
    let tops = positions(length: padded.height, tile: tile, stride: step)
    let lefts = positions(length: padded.width, tile: tile, stride: step)
    var tiles: [Tile] = []
    tiles.reserveCapacity(tops.count * lefts.count)
    for (row, top) in tops.enumerated() {
      for (column, left) in lefts.enumerated() {
        tiles.append(Tile(
          row: row, column: column, top: top, left: left, isTop: row == 0, isBottom: row == tops.count - 1,
          isLeft: column == 0, isRight: column == lefts.count - 1))
      }
    }
    return tiles
  }

  /// A side of the blending window, `size` long: the periodic Hann window `0.5 − 0.5·cos(2πi/size)`,
  /// with its first half 1 when `leading` lies on the image's edge and its second half (from
  /// `size / 2` on) 1 when `trailing` does. Float arithmetic, as the reference's float32 tensors.
  static func window(size: Int, leading: Bool, trailing: Bool) -> [Float] {
    let twoPi = Float(2 * Double.pi)
    return (0..<size).map { i in
      if leading, i < size / 2 { return 1 }
      if trailing, i >= size / 2 { return 1 }
      return 0.5 - 0.5 * cos(twoPi * Float(i) / Float(size))
    }
  }

  /// The blending window for `tile`, `size` × `size`, row-major: the outer product of its sides'
  /// windows (tiling.py `boundary_aware_window`).
  static func window(size: Int, for tile: Tile) -> [Float] {
    let rows = window(size: size, leading: tile.isTop, trailing: tile.isBottom)
    let columns = window(size: size, leading: tile.isLeft, trailing: tile.isRight)
    var result = [Float](repeating: 0, count: size * size)
    for y in 0..<size {
      for x in 0..<size { result[y * size + x] = rows[y] * columns[x] }
    }
    return result
  }

  // MARK: - PyTorch's bicubic

  /// The four input pixels and weights one output pixel reads along a side, as PyTorch's
  /// `upsample_bicubic2d` (`align_corners=False`) computes them: the source position
  /// `(input / output)·(i + 0.5) − 0.5`, unclamped; its floor (at most `input − 1`) and the
  /// fraction (clamped to 0…1); taps from floor − 1 to floor + 2, each clamped into the side
  /// (aten/src/ATen/native/UpSample.h `area_pixel_compute_source_index`, `guard_index_and_lambda`,
  /// `get_cubic_upsample_coefficients`).
  struct Taps: Equatable {
    var indices: SIMD4<Int32>
    var weights: SIMD4<Float>
  }

  /// PyTorch's cubic convolution constant.
  static let cubicA: Float = -0.75

  static func taps(input: Int, output: Int) -> [Taps] {
    let scale = Float(input) / Float(output)
    let a = cubicA
    // UpSample.h `cubic_convolution1` (|x| ≤ 1) and `cubic_convolution2` (1 < |x| < 2).
    func near(_ x: Float) -> Float { ((a + 2) * x - (a + 3)) * x * x + 1 }
    func far(_ x: Float) -> Float { ((a * x - 5 * a) * x + 8 * a) * x - 4 * a }
    return (0..<output).map { i in
      let real = scale * (Float(i) + 0.5) - 0.5
      let floor = min(Int(real.rounded(.down)), input - 1)
      let t = min(max(real - Float(floor), 0), 1)
      // Spelled as UpSample.h's, so the floats round the same: x1 = t, x2 = 1 − t.
      let x2 = 1 - t
      let weights = SIMD4<Float>(far(t + 1), near(t), near(x2), far(x2 + 1))
      var indices = SIMD4<Int32>()
      for j in 0..<4 { indices[j] = Int32(min(max(floor - 1 + j, 0), input - 1)) }
      return Taps(indices: indices, weights: weights)
    }
  }

  /// `pixels` (planar: `channels` planes of `height` rows of `width`) resized to `outputWidth` ×
  /// `outputHeight` as `F.interpolate(mode="bicubic", align_corners=False)` does, in the same
  /// order: along each row first, then down the columns, each sum taken tap by tap. Not clamped;
  /// the pipeline clamps the tile to 0…1 after.
  static func bicubicTorch(
    _ pixels: [Float], channels: Int, width: Int, height: Int, outputWidth: Int, outputHeight: Int
  ) -> [Float] {
    precondition(pixels.count == channels * width * height, "bicubicTorch: pixels don't match the size")
    let columns = taps(input: width, output: outputWidth)
    let rows = taps(input: height, output: outputHeight)
    // Along the rows: height × outputWidth per channel.
    var across = [Float](repeating: 0, count: channels * height * outputWidth)
    var result = [Float](repeating: 0, count: channels * outputHeight * outputWidth)
    pixels.withUnsafeBufferPointer { source in
      across.withUnsafeMutableBufferPointer { across in
        for c in 0..<channels {
          for y in 0..<height {
            let row = c * width * height + y * width
            let out = (c * height + y) * outputWidth
            for x in 0..<outputWidth {
              let tap = columns[x]
              var sum = source[row + Int(tap.indices[0])] * tap.weights[0]
              sum += source[row + Int(tap.indices[1])] * tap.weights[1]
              sum += source[row + Int(tap.indices[2])] * tap.weights[2]
              sum += source[row + Int(tap.indices[3])] * tap.weights[3]
              across[out + x] = sum
            }
          }
        }
      }
    }
    across.withUnsafeBufferPointer { across in
      result.withUnsafeMutableBufferPointer { result in
        for c in 0..<channels {
          let plane = c * height * outputWidth
          for y in 0..<outputHeight {
            let tap = rows[y]
            let r0 = plane + Int(tap.indices[0]) * outputWidth
            let r1 = plane + Int(tap.indices[1]) * outputWidth
            let r2 = plane + Int(tap.indices[2]) * outputWidth
            let r3 = plane + Int(tap.indices[3]) * outputWidth
            let out = (c * outputHeight + y) * outputWidth
            for x in 0..<outputWidth {
              var sum = across[r0 + x] * tap.weights[0]
              sum += across[r1 + x] * tap.weights[1]
              sum += across[r2 + x] * tap.weights[2]
              sum += across[r3 + x] * tap.weights[3]
              result[out + x] = sum
            }
          }
        }
      }
    }
    return result
  }
}
