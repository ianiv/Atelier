import Foundation

/// How Kandinsky VSR cuts a clip into windows and tiles and puts the results back together,
/// following the reference pipeline (kandinsky-video-sr `sr_pipeline.py` `_tile_geometry`,
/// `source_padding.py`, `tile_grid.py` `axis_positions_even`, `tiling_utils.py`
/// `stitch_tiles_hanning`, `upscale_utils.py` `pre_upscale_video`), except where Atelier keeps every
/// frame:
///
/// - **×2.25** enlarges the source bilinearly (on bytes, rounded back to bytes) to sides
///   `round(side·1.125/16)·16`, then runs ×2, so the result is twice that, not exactly 2.25×.
/// - **Base:** the trained size (512², 512×768, 768×512) closest in aspect to the padded source;
///   a source tile is the base divided by the scale.
/// - **Padding:** bottom and right, to a multiple of 16 and at least one source tile per side,
///   re-evaluated on the padded size until stable; reflected, or repeated when the strip isn't
///   shorter than the source. Cropped off after stitching.
/// - **Tiles:** the fewest per side whose even spacing keeps neighbours overlapping by at least
///   20 %, on 16-pixel steps; stitched with `hann(n+2)[1:-1]` weights (not boundary-aware), so the
///   image's corners darken slightly, as the reference's do.
/// - **Frames:** the reference floors a clip to `1+8k` frames and stops at 361; Atelier keeps every
///   frame. A clip of up to 121 frames is one window, padded to `1+4k` frames (the KVAE's need) by
///   repeating its last frame; a longer one runs in the fewest 121-frame windows (the trained length)
///   that, evenly spaced from its first frame to its last, share at least 25 frames with their
///   neighbours, and overlapping frames are crossfaded linearly.
nonisolated enum KandinskyVSRSchedule {
  /// What a job asks for: the result's size over the source's.
  enum Scale: String, CaseIterable, Codable, Sendable {
    case two, four, twoAndAQuarter

    /// The factor the latent upscaler and tiles use: ×2.25 is ×2 after the pre-upscale.
    var tiling: Int {
      switch self {
      case .two, .twoAndAQuarter: 2
      case .four: 4
      }
    }

    /// The nominal factor, for labels.
    var factor: Double {
      switch self {
      case .two: 2
      case .four: 4
      case .twoAndAQuarter: 2.25
      }
    }
  }

  struct Size: Equatable, Sendable {
    var width: Int
    var height: Int
  }

  /// How the padding strip is filled (`_pad_bottom_right`): mirrored without repeating the edge
  /// (`F.pad` "reflect"), or the edge repeated.
  enum PadMode: Equatable, Sendable { case reflect, replicate }

  /// Everything about a job's frame size: the same for every window.
  struct Geometry: Equatable, Sendable {
    var scale: Scale
    /// The clip's frame size.
    var source: Size
    /// After the ×2.25 pre-upscale; the source otherwise.
    var enlarged: Size
    /// After padding; nil `padMode` when nothing is padded.
    var padded: Size
    var padMode: PadMode?
    /// The trained base the DiT sees, and a source tile (the base over `scale.tiling`).
    var base: Size
    var tile: Size
    /// The source tiles' starts in the padded source, row by row (tile index = row·lefts + column).
    var tops: [Int]
    var lefts: [Int]
    /// The result's size (`enlarged` times `scale.tiling`).
    var output: Size

    var tileCount: Int { tops.count * lefts.count }
    /// A tile's latent: rows and columns, and the source's latent.
    var latentTile: Size { Size(width: tile.width / KandinskyVSRConfig.spatialFactor, height: tile.height / KandinskyVSRConfig.spatialFactor) }
    /// The DiT's latent per tile (the base over 16).
    var latentBase: Size { Size(width: base.width / KandinskyVSRConfig.spatialFactor, height: base.height / KandinskyVSRConfig.spatialFactor) }
  }

  // MARK: - Size

  /// The size the ×2.25 pre-upscale makes: each side `max(16, round(side·1.125/16)·16)`, Python's
  /// `round` (half to even) on the float.
  static func enlargedSize(width: Int, height: Int) -> Size {
    func side(_ value: Int) -> Int {
      let factor = KandinskyVSRConfig.spatialFactor
      let units = (Double(value) * KandinskyVSRConfig.preUpscale / Double(factor)).rounded(.toNearestOrEven)
      return max(factor, Int(units) * factor)
    }
    return Size(width: side(width), height: side(height))
  }

  /// The trained base closest in aspect to `width` × `height` (`_closest_base_resolution`: the
  /// smallest `|base_w/base_h − w/h|`, the first on ties).
  static func base(width: Int, height: Int) -> Size {
    let ratio = height > 0 ? Double(width) / Double(height) : 1
    var best = KandinskyVSRConfig.bases[0]
    var bestDistance = Double.infinity
    for candidate in KandinskyVSRConfig.bases {
      let distance = abs(Double(candidate.width) / Double(candidate.height) - ratio)
      if distance < bestDistance {
        best = candidate
        bestDistance = distance
      }
    }
    return Size(width: best.width, height: best.height)
  }

  /// A source tile for a source of this size at tiling factor `scale`.
  static func tile(width: Int, height: Int, scale: Int) -> Size {
    let base = base(width: width, height: height)
    return Size(width: base.width / scale, height: base.height / scale)
  }

  static func ceil16(_ value: Int) -> Int {
    let factor = KandinskyVSRConfig.spatialFactor
    return (value + factor - 1) / factor * factor
  }

  /// The padded source size (`padded_source_hw`): a multiple of 16 and at least one tile per
  /// side, re-evaluated up to three times because the tile depends on the aspect.
  static func paddedSize(width: Int, height: Int, scale: Int) -> Size {
    var target = Size(width: ceil16(width), height: ceil16(height))
    for _ in 0..<3 {
      let tile = tile(width: target.width, height: target.height, scale: scale)
      let candidate = Size(width: max(target.width, ceil16(tile.width)), height: max(target.height, ceil16(tile.height)))
      if candidate == target { break }
      target = candidate
    }
    return target
  }

  /// Tile starts along a side `length` long (`axis_positions_even`): the fewest tiles whose even
  /// spacing keeps the overlap at least `minimumOverlap` of a tile, on `snap`-pixel steps when
  /// both the side and the tile are multiples of it (one pixel otherwise).
  static func positions(
    length: Int, tile: Int, minimumOverlap: Double = KandinskyVSRConfig.minimumOverlap,
    snap: Int = KandinskyVSRConfig.spatialFactor
  ) -> [Int] {
    guard tile > 0, tile < length else { return [0] }
    let unit = length % snap == 0 && tile % snap == 0 ? snap : 1
    let span = (length - tile) / unit
    let maxStride = max(1, Int((Double(tile) * (1 - minimumOverlap) / Double(unit)).rounded(.down)))
    let count = (span + maxStride - 1) / maxStride + 1
    return (0..<count).map { i in
      Int((Double(i * span) / Double(count - 1)).rounded(.toNearestOrEven)) * unit
    }
  }

  /// The whole frame-size plan for a `width` × `height` clip at `scale`.
  static func geometry(width: Int, height: Int, scale: Scale) -> Geometry {
    let source = Size(width: width, height: height)
    let enlarged = scale == .twoAndAQuarter ? enlargedSize(width: width, height: height) : source
    let padded = paddedSize(width: enlarged.width, height: enlarged.height, scale: scale.tiling)
    let bottom = padded.height - enlarged.height
    let right = padded.width - enlarged.width
    let padMode: PadMode? =
      bottom == 0 && right == 0 ? nil : bottom < enlarged.height && right < enlarged.width ? .reflect : .replicate
    let base = base(width: padded.width, height: padded.height)
    let tile = Size(width: base.width / scale.tiling, height: base.height / scale.tiling)
    return Geometry(
      scale: scale, source: source, enlarged: enlarged, padded: padded, padMode: padMode, base: base, tile: tile,
      tops: positions(length: padded.height, tile: tile.height), lefts: positions(length: padded.width, tile: tile.width),
      output: Size(width: enlarged.width * scale.tiling, height: enlarged.height * scale.tiling))
  }

  /// The result's frame size for a `width` × `height` clip at `scale`.
  static func outputSize(width: Int, height: Int, scale: Scale) -> Size {
    let enlarged = scale == .twoAndAQuarter ? enlargedSize(width: width, height: height) : Size(width: width, height: height)
    return Size(width: enlarged.width * scale.tiling, height: enlarged.height * scale.tiling)
  }

  /// Which source pixel padded pixel `index` (along a side `length` long) repeats: itself inside,
  /// mirrored without repeating the edge (`reflect`), or the edge (`replicate`).
  static func sourceIndex(_ index: Int, length: Int, mode: PadMode) -> Int {
    guard index >= length else { return index }
    switch mode {
    case .reflect: return max(0, 2 * (length - 1) - index)
    case .replicate: return length - 1
    }
  }

  // MARK: - ×2.25 pre-upscale

  /// PyTorch's bilinear resize (`F.interpolate(mode="bilinear", align_corners=False)`, no
  /// antialias) of RGB bytes `width` × `height` to `outputWidth` × `outputHeight`, rounded half to
  /// even and clamped back to bytes (`pre_upscale_video`). Float arithmetic as PyTorch's CPU kernel
  /// does it on arm64 (`upsample_bilinear2d` → `Interpolate<2>`, clang contracting `a·b + c` into
  /// fused multiply-adds): source index `fma(in/out, i + 0.5, −0.5)` clamped at 0, the next pixel
  /// clamped at the edge, rows over columns, each `fma(t0, w0, t1·w1)`. Without the fused
  /// multiply-adds 25 of the harness's 8.6 million bytes came out 1 off; with them, none.
  static func bilinear(
    _ pixels: [UInt8], width: Int, height: Int, outputWidth: Int, outputHeight: Int, channels: Int = 3
  ) -> [UInt8] {
    precondition(pixels.count == width * height * channels)
    func taps(_ input: Int, _ output: Int) -> [(Int, Int, Float, Float)] {
      let scale = Float(input) / Float(output)
      return (0..<output).map { i in
        let real = max(Float(-0.5).addingProduct(scale, Float(i) + 0.5), 0)
        let i0 = min(Int(real), input - 1)
        let i1 = i0 + (i0 < input - 1 ? 1 : 0)
        let l1 = min(max(real - Float(i0), 0), 1)
        return (i0, i1, 1 - l1, l1)
      }
    }
    let rows = taps(height, outputHeight)
    let columns = taps(width, outputWidth)
    var out = [UInt8](repeating: 0, count: outputWidth * outputHeight * channels)
    for (y, (y0, y1, h0, h1)) in rows.enumerated() {
      for (x, (x0, x1, w0, w1)) in columns.enumerated() {
        for c in 0..<channels {
          func at(_ yy: Int, _ xx: Int) -> Float { Float(pixels[(yy * width + xx) * channels + c]) }
          func mix(_ t0: Float, _ w0: Float, _ t1: Float, _ w1: Float) -> Float { (t1 * w1).addingProduct(t0, w0) }
          let value = mix(mix(at(y0, x0), w0, at(y0, x1), w1), h0, mix(at(y1, x0), w0, at(y1, x1), w1), h1)
          out[(y * outputWidth + x) * channels + c] = UInt8(min(max(value.rounded(.toNearestOrEven), 0), 255))
        }
      }
    }
    return out
  }

  // MARK: - Stitching

  /// One side of a tile's stitching weight: `torch.hann_window(n + 2)[1:-1]` (periodic), so
  /// `0.5 − 0.5·cos(2π(i+1)/(n+2))`, never zero.
  static func hann(_ count: Int) -> [Float] {
    let n = Float(count + 2)
    return (0..<count).map { i in 0.5 - 0.5 * Foundation.cos(2 * Float.pi * Float(i + 1) / n) }
  }

  // MARK: - Frames and windows

  /// The frame count a window is padded to: the next `1 + 4k` (the KVAE's temporal stride).
  static func paddedFrameCount(_ frames: Int) -> Int {
    frames <= 1 ? 1 : 1 + (frames - 1 + KandinskyVSRConfig.temporalFactor - 1) / KandinskyVSRConfig.temporalFactor * KandinskyVSRConfig.temporalFactor
  }

  /// Latent frames for `frames` (a `1 + 4k` count): `1 + (frames − 1)/4`.
  static func latentFrames(_ frames: Int) -> Int {
    1 + (frames - 1) / KandinskyVSRConfig.temporalFactor
  }

  /// One window of a clip's frames.
  struct Window: Equatable, Sendable {
    /// The clip's first frame in it, and how many it covers.
    var start: Int
    var count: Int
    var end: Int { start + count }
    /// What it runs as: `count` padded to `1 + 4k` by repeating its last frame.
    var paddedCount: Int { KandinskyVSRSchedule.paddedFrameCount(count) }
    var latentFrames: Int { KandinskyVSRSchedule.latentFrames(paddedCount) }

    /// The clip frame that padded window frame `index` reads.
    func frame(_ index: Int) -> Int { start + min(index, count - 1) }
  }

  /// A clip's windows: one when it's at most `length` frames, else the fewest `length`-frame
  /// windows whose even spacing keeps neighbours sharing at least `overlap` frames, from the first
  /// frame to the last (`axis_positions_even`'s rule, at one-frame precision). Even spacing, unlike
  /// `tile_positions`' fixed stride with the last one moved back, never puts two windows a frame
  /// apart (218 frames: 0, 48, 97, not 0, 96, 97).
  static func windows(
    frames: Int, length: Int = KandinskyVSRConfig.windowFrames, overlap: Int = KandinskyVSRConfig.windowOverlap
  ) -> [Window] {
    guard frames > 0 else { return [] }
    guard frames > length else { return [Window(start: 0, count: frames)] }
    let span = frames - length
    let stride = length - overlap
    let count = (span + stride - 1) / stride + 1
    return (0..<count).map { i in
      Window(start: Int((Double(i * span) / Double(count - 1)).rounded(.toNearestOrEven)), count: length)
    }
  }

  /// Window `index`'s weight at clip frame `frame` before normalizing: 1, falling linearly across
  /// the frames it shares with the window before (rising) and the one after (falling), so where two
  /// windows meet their weights sum to 1. 0 outside it.
  static func rawWeight(frame: Int, window index: Int, of windows: [Window]) -> Float {
    let window = windows[index]
    guard frame >= window.start, frame < window.end else { return 0 }
    var weight: Float = 1
    if index > 0 {
      let previousEnd = windows[index - 1].end
      if frame < previousEnd {
        weight = min(weight, Float(frame - window.start + 1) / Float(previousEnd - window.start + 1))
      }
    }
    if index + 1 < windows.count {
      let nextStart = windows[index + 1].start
      if frame >= nextStart {
        weight = min(weight, Float(window.end - frame) / Float(window.end - nextStart + 1))
      }
    }
    return weight
  }

  /// The windows clip frame `frame` comes from and their weights, summing to 1. Normalized: where
  /// windows are closer than half a window apart (218–241 frames: three windows 48–60 frames
  /// apart), a frame can lie in three of them, so whatever accumulates the windows must keep every
  /// earlier window's frames that a later one still covers, not just the previous window's.
  static func blend(frame: Int, windows: [Window]) -> [(window: Int, weight: Float)] {
    let parts = windows.indices.compactMap { i -> (window: Int, weight: Float)? in
      let weight = rawWeight(frame: frame, window: i, of: windows)
      return weight > 0 ? (i, weight) : nil
    }
    let total = parts.reduce(0) { $0 + $1.weight }
    return parts.map { ($0.window, $0.weight / total) }
  }

  /// The clip frames that are finished once windows `0...index` have run, in order: up to the
  /// next window's start (later windows start no earlier), or the clip's end after the last.
  static func finished(after index: Int, windows: [Window], frames: Int) -> Range<Int> {
    let lower = index == 0 ? 0 : windows[index].start
    let upper = index + 1 < windows.count ? windows[index + 1].start : frames
    return lower..<upper
  }
}
