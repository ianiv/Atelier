@testable import Atelier
import Foundation
@preconcurrency import NNC
import Testing

/// Kandinsky VSR 2.0's geometry, windows and π-Flow against the reference
/// (github.com/kandinskylab/kandinsky-video-sr @ 6544fab5: `sr_pipeline._tile_geometry`,
/// `source_padding.padded_source_hw`, `tile_grid.axis_positions_even`, `upscale_utils.pre_upscale_video`,
/// `piflow_sampler`, `piflow_math`). The geometry fixtures were printed by those functions (PyTorch
/// 2.15); cases E–H are the reference harness's (`dumps/*/manifest.json`).
struct KandinskyVSRTests {
  typealias Schedule = KandinskyVSRSchedule
  typealias Size = KandinskyVSRSchedule.Size

  // MARK: - Files

  @Test func filesArePinnedWithTheirSizes() {
    #expect(KandinskyVSRFiles.revision == "02a370a0c968e56dfb5522c6fc9a13c5edc8059f")
    #expect(KandinskyVSRFiles.totalBytes == 17_451_308_451)
    #expect(KandinskyVSRFiles.companionBytes == 4631)
    #expect(KandinskyVSRFiles.companions.count == 5)
    #expect(
      KandinskyVSRFiles.source("vae/config.json").absoluteString
        == "https://huggingface.co/kandinskylab/Kandinsky-6.0-VSR-2.0-distilled2steps-Diffusers/resolve/02a370a0c968e56dfb5522c6fc9a13c5edc8059f/vae/config.json")
    // The configs first, then the networks smallest first.
    let order = KandinskyVSRFiles.downloadOrder.map(\.path)
    #expect(Array(order.suffix(3)) == [KandinskyVSRFiles.transformerName, KandinskyVSRFiles.vaeName, KandinskyVSRFiles.latentUpscalerName])
  }

  @Test func missingFilesPerWeights() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "kvsr-tests-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    #expect(KandinskyVSRFiles.missing(.full, in: root) == .missing)
    #expect(KandinskyVSRFiles.missing(.eightBit, in: root) == .missingEightBit)
    #expect(KandinskyVSRFiles.downloads(for: .eightBit, in: root).count == 8)
    FileManager.default.createFile(atPath: root.appending(path: KandinskyVSRFiles.eightBitName).path, contents: Data())
    #expect(KandinskyVSRFiles.missing(.eightBit, in: root) == .missingCompanions)
    #expect(KandinskyVSRFiles.downloads(for: .eightBit, in: root).map(\.path) == KandinskyVSRFiles.companions.map(\.path))
    for file in KandinskyVSRFiles.companions {
      let url = root.appending(path: file.path)
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      FileManager.default.createFile(atPath: url.path, contents: Data(count: Int(file.bytes)))
    }
    #expect(KandinskyVSRFiles.missing(.eightBit, in: root) == nil)
    #expect(KandinskyVSRFiles.missing(.full, in: root) == .missing)
  }

  @Test func runsOnMacsOnly() {
    #if os(macOS)
      #expect(KandinskyVSRFiles.runsHere)
    #else
      #expect(!KandinskyVSRFiles.runsHere)
    #endif
  }

  // MARK: - Geometry

  /// The harness's cases E–H, field by field.
  @Test func referenceCases() {
    let e = Schedule.geometry(width: 256, height: 256, scale: .two)
    #expect(e.padded == Size(width: 256, height: 256) && e.padMode == nil)
    #expect(e.base == Size(width: 512, height: 512) && e.tile == Size(width: 256, height: 256))
    #expect(e.tops == [0] && e.lefts == [0] && e.output == Size(width: 512, height: 512))

    let f = Schedule.geometry(width: 312, height: 250, scale: .two)
    #expect(f.padded == Size(width: 320, height: 256) && f.padMode == .reflect)
    #expect(f.base == Size(width: 512, height: 512))
    #expect(f.tops == [0] && f.lefts == [0, 64] && f.output == Size(width: 624, height: 500))

    let g = Schedule.geometry(width: 128, height: 128, scale: .four)
    #expect(g.padded == Size(width: 128, height: 128) && g.tile == Size(width: 128, height: 128))
    #expect(g.tops == [0] && g.lefts == [0] && g.output == Size(width: 512, height: 512))

    let h = Schedule.geometry(width: 400, height: 228, scale: .twoAndAQuarter)
    #expect(h.enlarged == Size(width: 448, height: 256))
    #expect(h.padded == Size(width: 448, height: 256) && h.padMode == nil)
    #expect(h.base == Size(width: 768, height: 512) && h.tile == Size(width: 384, height: 256))
    #expect(h.tops == [0] && h.lefts == [0, 64] && h.output == Size(width: 896, height: 512))
    #expect(h.latentTile == Size(width: 24, height: 16) && h.latentBase == Size(width: 48, height: 32))
  }

  /// More sizes, printed by the reference's `_tile_geometry` and `padded_source_hw`.
  @Test(
    arguments: [
      (768, 512, Schedule.Scale.two, Size(width: 768, height: 512), Size(width: 384, height: 256), [0, 128, 256], [0, 192, 384], Size(width: 1536, height: 1024)),
      (1280, 720, .two, Size(width: 1280, height: 720), Size(width: 384, height: 256), [0, 160, 304, 464], [0, 304, 592, 896], Size(width: 2560, height: 1440)),
      (426, 240, .two, Size(width: 432, height: 256), Size(width: 384, height: 256), [0], [0, 48], Size(width: 852, height: 480)),
      (568, 320, .two, Size(width: 576, height: 320), Size(width: 384, height: 256), [0, 64], [0, 192], Size(width: 1136, height: 640)),
      (1920, 1080, .two, Size(width: 1920, height: 1088), Size(width: 384, height: 256), [0, 160, 336, 496, 672, 832], [0, 256, 512, 768, 1024, 1280, 1536], Size(width: 3840, height: 2160)),
      (854, 480, .twoAndAQuarter, Size(width: 960, height: 544), Size(width: 384, height: 256), [0, 144, 288], [0, 288, 576], Size(width: 1920, height: 1088)),
      (640, 360, .four, Size(width: 640, height: 368), Size(width: 192, height: 128), [0, 80, 160, 240], [0, 112, 224, 336, 448], Size(width: 2560, height: 1440)),
      (60, 100, .two, Size(width: 256, height: 384), Size(width: 256, height: 384), [0], [0], Size(width: 120, height: 200)),
      (512, 512, .four, Size(width: 512, height: 512), Size(width: 128, height: 128), [0, 96, 192, 288, 384], [0, 96, 192, 288, 384], Size(width: 2048, height: 2048)),
      (1920, 1080, .twoAndAQuarter, Size(width: 2160, height: 1216), Size(width: 384, height: 256), [0, 192, 384, 576, 768, 960], [0, 288, 592, 896, 1184, 1472, 1776], Size(width: 4320, height: 2432)),
    ])
  func geometry(
    width: Int, height: Int, scale: Schedule.Scale, padded: Size, tile: Size, tops: [Int], lefts: [Int], output: Size
  ) {
    let geometry = Schedule.geometry(width: width, height: height, scale: scale)
    #expect(geometry.padded == padded)
    #expect(geometry.tile == tile)
    #expect(geometry.tops == tops)
    #expect(geometry.lefts == lefts)
    #expect(geometry.output == output)
    #expect(Schedule.outputSize(width: width, height: height, scale: scale) == output)
  }

  @Test func padModes() {
    // A strip shorter than the source on both sides is mirrored; otherwise the edge repeats.
    #expect(Schedule.geometry(width: 312, height: 250, scale: .two).padMode == .reflect)
    #expect(Schedule.geometry(width: 60, height: 100, scale: .two).padMode == .replicate)
    #expect(Schedule.sourceIndex(5, length: 10, mode: .reflect) == 5)
    #expect(Schedule.sourceIndex(10, length: 10, mode: .reflect) == 8)
    #expect(Schedule.sourceIndex(13, length: 10, mode: .reflect) == 5)
    #expect(Schedule.sourceIndex(13, length: 10, mode: .replicate) == 9)
  }

  @Test func basesPreferTheFirstOnTies() {
    // 5:4 is as far from 1:1 as from 3:2; the reference's `min` keeps the first, 512².
    #expect(Schedule.base(width: 320, height: 256) == Size(width: 512, height: 512))
    #expect(Schedule.base(width: 1920, height: 1080) == Size(width: 768, height: 512))
    #expect(Schedule.base(width: 1080, height: 1920) == Size(width: 512, height: 768))
  }

  @Test func evenPositions() {
    // tile_grid.py's own example: 976 with a 384 tile.
    #expect(Schedule.positions(length: 976, tile: 384) == [0, 288, 592])
    // Not on 16-pixel steps: one-pixel precision.
    #expect(Schedule.positions(length: 100, tile: 40) == [0, 30, 60])
    #expect(Schedule.positions(length: 250, tile: 128) == [0, 61, 122])
    #expect(Schedule.positions(length: 256, tile: 256) == [0])
    #expect(Schedule.positions(length: 200, tile: 256) == [0])
  }

  @Test func enlargedSizes() {
    #expect(Schedule.enlargedSize(width: 400, height: 228) == Size(width: 448, height: 256))
    // 512×768 ×1.125 lands on 16 exactly (upscale_utils.py's comment): 576×864.
    #expect(Schedule.enlargedSize(width: 768, height: 512) == Size(width: 864, height: 576))
    #expect(Schedule.enlargedSize(width: 8, height: 8) == Size(width: 16, height: 16))
  }

  /// PyTorch's `F.interpolate(mode="bilinear", align_corners=False)` on bytes, rounded and clamped.
  @Test func bilinearMatchesTorch() {
    let a = Schedule.bilinear([0, 17, 255, 128, 3, 200], width: 3, height: 2, outputWidth: 5, outputHeight: 3, channels: 1)
    #expect(a == [0, 7, 17, 160, 255, 64, 42, 10, 141, 228, 128, 78, 3, 121, 200])
    let source: [UInt8] = [10, 20, 30, 40, 50, 60, 70, 80, 90, 100, 110, 120, 130, 140, 150, 161]
    let b = Schedule.bilinear(source, width: 4, height: 4, outputWidth: 5, outputHeight: 5, channels: 1)
    #expect(b == [10, 17, 25, 33, 40, 38, 45, 53, 61, 68, 70, 77, 85, 93, 100, 102, 109, 117, 125, 132, 130, 137, 145, 153, 161])
    let c = Schedule.bilinear(source, width: 4, height: 4, outputWidth: 7, outputHeight: 9, channels: 1)
    #expect(
      c == [
        10, 14, 19, 25, 31, 36, 40, 17, 20, 26, 32, 37, 43, 47, 34, 38, 44, 49, 55, 61, 64, 52, 56, 62, 67, 73, 79, 82, 70,
        74, 79, 85, 91, 96, 100, 88, 91, 97, 103, 108, 114, 118, 106, 109, 115, 121, 126, 132, 136, 123, 127, 133, 138, 144,
        150, 154, 130, 134, 139, 145, 151, 157, 161,
      ])
    // Channels interleaved stay apart.
    let rgb = Schedule.bilinear([0, 100, 200, 255, 155, 55], width: 2, height: 1, outputWidth: 2, outputHeight: 1)
    #expect(rgb == [0, 100, 200, 255, 155, 55])
  }

  @Test func hannWindow() {
    // torch.hann_window(7)[1:-1].
    let expected: [Float] = [0.1882551, 0.61126047, 0.95048445, 0.9504844, 0.61126053]
    let window = Schedule.hann(5)
    #expect(window.count == 5)
    for (a, b) in zip(window, expected) { #expect(abs(a - b) < 1e-6) }
    #expect(Schedule.hann(512).allSatisfy { $0 > 0 && $0 <= 1 })
  }

  // MARK: - Frames and windows

  @Test func framePadding() {
    #expect(Schedule.paddedFrameCount(1) == 1)
    #expect(Schedule.paddedFrameCount(2) == 5)
    #expect(Schedule.paddedFrameCount(5) == 5)
    #expect(Schedule.paddedFrameCount(17) == 17)
    #expect(Schedule.paddedFrameCount(18) == 21)
    #expect(Schedule.paddedFrameCount(121) == 121)
    #expect(Schedule.latentFrames(121) == 31)
    #expect(Schedule.latentFrames(17) == 5)
    let window = Schedule.Window(start: 10, count: 18)
    #expect(window.paddedCount == 21 && window.latentFrames == 6)
    // Padding repeats the window's last frame; nothing reads past it.
    #expect(window.frame(0) == 10 && window.frame(17) == 27 && window.frame(20) == 27)
  }

  @Test func shortClipsAreOneWindow() {
    #expect(Schedule.windows(frames: 0).isEmpty)
    #expect(Schedule.windows(frames: 33) == [Schedule.Window(start: 0, count: 33)])
    #expect(Schedule.windows(frames: 121) == [Schedule.Window(start: 0, count: 121)])
  }

  @Test func longClipsWindows() {
    // The fewest 121-frame windows sharing at least 25 frames, evenly spaced, the last ending at the
    // clip's end.
    #expect(Schedule.windows(frames: 145).map(\.start) == [0, 24])
    #expect(Schedule.windows(frames: 217).map(\.start) == [0, 96])
    #expect(Schedule.windows(frames: 218).map(\.start) == [0, 48, 97])
    #expect(Schedule.windows(frames: 300).map(\.start) == [0, 90, 179])
    let long = Schedule.windows(frames: 1000)
    #expect(long.allSatisfy { $0.count == 121 } && long.last?.end == 1000)
    for (a, b) in zip(long, long.dropFirst()) { #expect(a.end - b.start >= 25) }
  }

  /// 218 frames: some frames lie in all three windows, and their weights still sum to 1.
  @Test func threeWindowFrames() {
    let windows = Schedule.windows(frames: 218)
    let shared = (0..<218).filter { Schedule.blend(frame: $0, windows: windows).count == 3 }
    #expect(shared == Array(97..<121))
  }

  /// Every frame's weights sum to 1, each crossfade is linear, and every frame comes out once, in
  /// order, as soon as the windows that cover it have run.
  @Test(arguments: [1, 60, 121, 122, 145, 200, 217, 218, 241, 242, 300, 313, 1000])
  func blendingAndEmission(frames: Int) {
    let windows = Schedule.windows(frames: frames)
    for frame in 0..<frames {
      let parts = Schedule.blend(frame: frame, windows: windows)
      #expect(!parts.isEmpty)
      #expect(abs(parts.reduce(0) { $0 + $1.weight } - 1) < 1e-5)
      for part in parts { #expect(frame >= windows[part.window].start && frame < windows[part.window].end) }
    }
    var emitted: [Int] = []
    for index in windows.indices {
      let range = Schedule.finished(after: index, windows: windows, frames: frames)
      // Nothing it emits is covered by a window that hasn't run.
      for frame in range {
        #expect(windows[(index + 1)...].allSatisfy { frame < $0.start })
      }
      emitted += Array(range)
    }
    #expect(emitted == Array(0..<frames))
  }

  @Test func crossfadeIsLinear() {
    let windows = Schedule.windows(frames: 217)  // [0, 121) and [96, 217): 25 shared frames
    let ramp = (96..<121).map { Schedule.blend(frame: $0, windows: windows).first { $0.window == 1 }!.weight }
    for (i, weight) in ramp.enumerated() { #expect(abs(weight - Float(i + 1) / 26) < 1e-6) }
    #expect(Schedule.blend(frame: 95, windows: windows).map(\.window) == [0])
    #expect(Schedule.blend(frame: 121, windows: windows).map(\.window) == [1])
  }

  // MARK: - π-Flow

  @Test func schedule() {
    let calls = KandinskyPiFlow.calls
    #expect(calls.count == 2)
    #expect(calls[0].rawSource == 1 && abs(calls[0].rawDestination - 1.0 / 3) < 1e-12)
    #expect(calls[0].sigma == 1 && calls[0].timestep == 1000 && calls[0].substeps == 85)
    #expect(abs(calls[1].rawSource - 1.0 / 3) < 1e-12 && calls[1].rawDestination == 0)
    #expect(calls[1].sigma == 0.714285671710968)
    #expect(calls[1].timestep == 714.28564453125)
    #expect(calls[1].substeps == 43)
  }

  /// The closed form's coefficients, against the harness's (vsr-spec.md §8.3, float64 from the
  /// float32 schedule).
  @Test func closedFormCoefficients() {
    let expected: [(x: Double, v: [Double])] = [
      (
        0.9999999998408629,
        [
          -0.037498749185391034, -0.06596010222441771, -0.04704463110189742, -0.03505630954534177,
          -0.027230195335409005, -0.02173734070646713, -0.01773628525747136, -0.014797171480117666,
          -0.012461833703125145, -0.0061916499856118565,
        ]
      ),
      (1.0000000298023224, [-0.5647862472406118, -0.1494994457577281, 0, 0, 0, 0, 0, 0, 0, 0]),
    ]
    for (call, expected) in zip(KandinskyPiFlow.calls, expected) {
      let c = KandinskyPiFlow.coefficients(call)
      #expect(abs(c.x - expected.x) < 1e-7)
      for (a, b) in zip(c.v, expected.v) { #expect(abs(a - b) < 1e-7) }
    }
    // The velocity coefficients sum to σ_dst − σ_src: −2/7, then −5/7.
    #expect(abs(KandinskyPiFlow.coefficients(KandinskyPiFlow.calls[0]).v.reduce(0, +) + 2.0 / 7) < 1e-6)
    #expect(abs(KandinskyPiFlow.coefficients(KandinskyPiFlow.calls[1]).v.reduce(0, +) + 5.0 / 7) < 1e-6)
  }

  /// The 128-substep loop on toy data equals the closed form.
  @Test func rolloutEqualsClosedForm() {
    var generator = SystemRandomNumberGenerator()
    let count = 257
    let x = (0..<count).map { _ in Float.random(in: -2...2, using: &generator) }
    let v = (0..<KandinskyVSRConfig.grids).map { _ in (0..<count).map { _ in Float.random(in: -2...2, using: &generator) } }
    for call in KandinskyPiFlow.calls {
      let looped = KandinskyPiFlow.rollout(x: x, v: v, call: call)
      let c = KandinskyPiFlow.coefficients(call)
      var diff = 0.0, norm = 0.0
      for i in 0..<count {
        var closed = c.x * Double(x[i])
        for k in 0..<KandinskyVSRConfig.grids { closed += c.v[k] * Double(v[k][i]) }
        diff += (closed - Double(looped[i])) * (closed - Double(looped[i]))
        norm += closed * closed
      }
      #expect((diff / norm).squareRoot() < 1e-6)
    }
  }

  @Test func degrade() {
    #expect(abs(KandinskyVSRConfig.signalScale - 0.714142842854285) < 1e-7)
    #expect(abs(KandinskyPiFlow.degrade(1, noise: 0) - 0.714142842854285) < 1e-7)
    #expect(abs(KandinskyPiFlow.degrade(0, noise: 1) - 0.7) < 1e-7)
  }

  // MARK: - Upscaler helpers

  @Test func encoderSegments() {
    typealias U = KandinskyVSRUpscaler
    // A one-frame window has no later segments; the length stays 4.
    #expect(U.encoderSegment(frames: 1, limit: 4) == 4)
    // A limit under 4 still gives 4 (the KVAE's temporal stride).
    #expect(U.encoderSegment(frames: 33, limit: 3) == 4)
    #expect(U.encoderSegment(frames: 33, limit: 4) == 4)
    // The longest multiple of 4 up to the limit that divides frames − 1.
    #expect(U.encoderSegment(frames: 33, limit: 24) == 16)
    #expect(U.encoderSegment(frames: 121, limit: 24) == 24)
    #expect(U.encoderSegment(frames: 121, limit: 32) == 24)
    #expect(U.encoderSegment(frames: 25, limit: 20) == 12)
    #expect(U.encoderSegment(frames: 5, limit: 120) == 4)
    for (frames, limit) in [(121, 24), (33, 24), (25, 20), (9, 40)] {
      let segment = U.encoderSegment(frames: frames, limit: limit)
      #expect((frames - 1) % segment == 0 && segment % 4 == 0)
    }
  }

  @Test func noiseIsDeterministicPerWindowAndTile() {
    typealias U = KandinskyVSRUpscaler
    let a = U.noise(count: 1001, seed: 7, window: 0, tile: 0)
    #expect(a == U.noise(count: 1001, seed: 7, window: 0, tile: 0))
    #expect(a != U.noise(count: 1001, seed: 7, window: 1, tile: 0))
    #expect(a != U.noise(count: 1001, seed: 7, window: 0, tile: 1))
    #expect(a != U.noise(count: 1001, seed: 8, window: 0, tile: 0))
    #expect(a.count == 1001 && a.allSatisfy(\.isFinite))
    // Standard normal: mean about 0, variance about 1.
    let many = U.noise(count: 200_000, seed: 1, window: 2, tile: 3)
    let mean = many.reduce(0, +) / Float(many.count)
    let variance = many.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Float(many.count)
    #expect(abs(mean) < 0.01 && abs(variance - 1) < 0.02)
  }

  @Test func padding() {
    // 3×2 RGB, padded to 5×3: reflect mirrors without repeating the edge, replicate repeats it.
    let pixels: [UInt8] = (0..<18).map(UInt8.init)
    let size = Schedule.Size(width: 5, height: 3)
    let reflect = KandinskyVSRUpscaler.pad(pixels, width: 3, height: 2, to: size, mode: .reflect)
    let replicate = KandinskyVSRUpscaler.pad(pixels, width: 3, height: 2, to: size, mode: .replicate)
    func pixel(_ out: [UInt8], _ x: Int, _ y: Int) -> [UInt8] { Array(out[((y * 5 + x) * 3)..<((y * 5 + x) * 3 + 3)]) }
    func source(_ x: Int, _ y: Int) -> [UInt8] { Array(pixels[((y * 3 + x) * 3)..<((y * 3 + x) * 3 + 3)]) }
    #expect(pixel(reflect, 0, 0) == source(0, 0) && pixel(reflect, 2, 1) == source(2, 1))
    #expect(pixel(reflect, 3, 0) == source(1, 0) && pixel(reflect, 4, 0) == source(0, 0))
    #expect(pixel(reflect, 0, 2) == source(0, 0))
    #expect(pixel(replicate, 4, 2) == source(2, 1) && pixel(replicate, 3, 0) == source(2, 0))
    // Nothing to pad: the same bytes back.
    #expect(KandinskyVSRUpscaler.pad(pixels, width: 3, height: 2, to: Schedule.Size(width: 3, height: 2), mode: nil) == pixels)
  }

  /// The memory model against what was measured (M5 Max, 2026-12-02).
  @Test func memoryEstimates() {
    typealias U = KandinskyVSRUpscaler
    let gb = 1e9
    // Measured peaks (768×512 ×2): 19.3 GB at 33 frames, 22.3 GB at 121 (one full window); the
    // estimates are at least that and within the safety margin and a little.
    let short = U.estimatedMemory(width: 768, height: 512, scale: .two, frames: 33)
    #expect(short.peak >= 19.3 * gb && short.peak < 20.3 * gb)
    #expect(abs(short.ditPass - 6.6 * gb) < 0.5 * gb)
    let window = U.estimatedMemory(width: 768, height: 512, scale: .two, frames: 121)
    #expect(window.peak >= 22.3 * gb && window.peak < 23.3 * gb)
    // The float32 decoder's fallback: measured 30.6 GB at 9 frames.
    let fallback = U.estimatedMemory(width: 768, height: 512, scale: .two, frames: 9, decoderInFloat32: true)
    #expect(fallback.peak >= 30.6 * gb && fallback.peak < 31.6 * gb)
    #expect(fallback.peak > U.estimatedMemory(width: 768, height: 512, scale: .two, frames: 9).peak + 10 * gb)
    // 145 frames (2 windows sharing 97 frames): the decode pass with a 121-frame accumulator and
    // the overlap (measured 26.9 GB before the decoder was split three ways).
    let clip = U.estimatedMemory(width: 768, height: 512, scale: .two, frames: 145)
    #expect(clip.peak > window.peak && clip.peak < 24 * gb)
    #expect(abs(clip.ditPass - 12.9 * gb) < 0.5 * gb)
    // 1280×720 ×2: the same tiles, a larger accumulator.
    let hd = U.estimatedMemory(width: 1280, height: 720, scale: .two, frames: 121)
    #expect(hd.peak > 25 * gb && hd.peak < 28 * gb)
    // A 48 GB Mac's budget fits 1280×720 ×2; a 24 GB budget doesn't, but 768×512 ×2 fits it.
    #expect(U.fits(width: 1280, height: 720, scale: .two, frames: 300, budget: 36 * gb))
    #expect(!U.fits(width: 1280, height: 720, scale: .two, frames: 300, budget: 24 * gb))
    #expect(U.fits(width: 768, height: 512, scale: .two, frames: 145, budget: 24 * gb))
    // The pixel limit: 1536×1024 within 24 GB, not 2560×1440.
    #expect(U.outputPixelLimit(budget: 24 * gb) >= 1536 * 1024)
    #expect(U.outputPixelLimit(budget: 24 * gb) < 2560 * 1440)
  }

  @Test func timeEstimates() {
    typealias U = KandinskyVSRUpscaler
    // One 121-frame window of 9 tiles at 768×512 ×2: measured about 700–720 s.
    let window = U.estimatedSeconds(width: 768, height: 512, scale: .two, frames: 120)
    #expect(window > 600 && window < 850)
    // Two windows take about twice as long; a short clip much less.
    #expect(U.estimatedSeconds(width: 768, height: 512, scale: .two, frames: 145) > 1.8 * window)
    #expect(U.estimatedSeconds(width: 768, height: 512, scale: .two, frames: 33) < window / 3)
  }

  @Test func progressCountsEveryPass() {
    // 2 windows of 9 tiles: an encode each, then the DiT and the decoder for every tile.
    let units = KandinskyVSRUpscaler.work(frames: 145, width: 768, height: 512, scale: .two)
    #expect(units == 2 * (1 + 9 * (KandinskyVSRUpscaler.ditUnits + KandinskyVSRUpscaler.decodeUnits)))
  }
}

// MARK: - 8-bit copy

extension KandinskyVSRTests {
  @Test func theCopyQuantizesOnlyTheDiTBlockMatrices() {
    typealias Q = KandinskyVSRQuantizer
    let block = "visual_transformer_blocks.3."
    for matrix in Q.matrices {
      #expect(Q.isEightBit(block + matrix + ".weight"))
      #expect(!Q.isFloat32(block + matrix + ".weight"))
      #expect(!Q.isEightBit(block + matrix + ".bias"))
    }
    #expect(Q.matrices.count == 6)
    // What the DiT runs in float32 stays float32; the KVAE's and the upscaler's go to half precision.
    for name in [
      "time_embeddings.in_layer.weight", "pooled_bias", block + "visual_modulation.out_layer.weight",
      block + "self_attention.query_norm.weight", "visual_embeddings.in_layer.weight", "out_layer.out_layer.weight",
    ] {
      #expect(Q.isFloat32(name))
      #expect(!Q.isEightBit(name))
    }
    #expect(!Q.isFloat32("_models.1.mid_input_proj.weight"))
    #expect(!Q.isEightBit("_models.1.mid_input_proj.weight"))
    // The upscaler: ×2's own layers and ×4's trunk, without `_models.0`'s copy of it or the heads.
    for name in ["_models.0.mid_input_proj.weight", "_models.0.x2_branch.0.weight", "_models.1.mid_input_proj.weight",
                 "_models.1.blocks.4.conv1.weight"]
    {
      #expect(Q.isUsedUpscalerTensor(name))
    }
    for name in ["_models.0.blocks.4.conv1.weight", "_models.0.mid_output_head.weight", "_models.1.mid_output_head.weight"] {
      #expect(!Q.isUsedUpscalerTensor(name))
    }
  }

  /// A safetensors file of `tensors` (name, dtype, shape, raw bytes).
  private static func safetensors(_ tensors: [(String, String, [Int], Data)]) -> Data {
    var header: [String: Any] = [:]
    var body = Data()
    for (name, dtype, shape, bytes) in tensors {
      header[name] = ["dtype": dtype, "shape": shape, "data_offsets": [body.count, body.count + bytes.count]]
      body.append(bytes)
    }
    var json = try! JSONSerialization.data(withJSONObject: header, options: [.sortedKeys])
    while json.count % 8 != 0 { json.append(0x20) }
    var length = UInt64(json.count).littleEndian
    return Data(bytes: &length, count: 8) + json + body
  }

  /// Small published networks in `root`: a DiT block matrix, its bias and a float32 table; the
  /// upscaler's used and unused tensors; a KVAE convolution in F32.
  private static func writeNetworks(in root: URL) throws -> (matrix: String, values: [Float]) {
    var state: UInt64 = 5
    func values(_ count: Int) -> [Float] {
      (0..<count).map { _ in
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Float(Int(state >> 40) % 2001 - 1000) * 1e-4
      }
    }
    func bf16(_ values: [Float]) -> Data { values.map { UInt16($0.bitPattern >> 16) }.withUnsafeBytes { Data($0) } }
    let matrix = "visual_transformer_blocks.0.self_attention.to_query.weight"
    let weights = values(8 * 512).map { Float(bitPattern: $0.bitPattern & 0xFFFF_0000) }
    let files = KandinskyVSRFiles(root: root, weights: .full)
    let networks: [(URL, [(String, String, [Int], Data)])] = [
      (files.transformer, [
        (matrix, "BF16", [8, 512], bf16(weights)),
        ("visual_transformer_blocks.0.self_attention.to_query.bias", "BF16", [8], bf16(values(8))),
        ("time_embeddings.in_layer.weight", "F32", [4, 4], values(16).withUnsafeBytes { Data($0) }),
      ]),
      (files.latentUpscaler, [
        ("_models.0.mid_input_proj.weight", "BF16", [4, 4], bf16(values(16))),
        ("_models.0.blocks.0.conv1.weight", "BF16", [4, 4], bf16(values(16))),
        ("_models.1.blocks.0.conv1.weight", "BF16", [4, 4], bf16(values(16))),
        ("_models.1.mid_output_head.weight", "BF16", [4, 4], bf16(values(16))),
      ]),
      (files.vae, [("encoder.conv_in.weight", "F32", [4, 2, 3, 3, 3], values(216).withUnsafeBytes { Data($0) })]),
    ]
    for (url, tensors) in networks {
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try safetensors(tensors).write(to: url)
    }
    return (matrix, weights)
  }

  /// The copy holds what the networks run, each as it's stored; a stopped copy resumes, and a
  /// .part from other weights or another format starts over.
  @Test func theCopyResumesAndRestarts() throws {
    typealias Q = KandinskyVSRQuantizer
    try withTestFolder { root in
      let (matrix, weights) = try Self.writeNetworks(in: root)
      let destination = root.appending(path: KandinskyVSRFiles.eightBitName)
      let part = destination.path + ".part"
      let expected = [
        matrix, "visual_transformer_blocks.0.self_attention.to_query.bias", "time_embeddings.in_layer.weight",
        "_models.0.mid_input_proj.weight", "_models.1.blocks.0.conv1.weight", "encoder.conv_in.weight",
      ]
      #expect(Set(try Q.open(root).map(\.name)) == Set(expected))
      // Stopped after two tensors: the .part keeps them, nothing is in place.
      var asked = 0
      #expect(try !Q.quantize(from: root, into: destination, progress: { _ in }, shouldContinue: { asked += 1; return asked <= 2 }))
      #expect(!FileManager.default.fileExists(atPath: destination.path))
      #expect(try Q.firstMissing(Array(expected.prefix(2)), in: part) == nil)
      #expect(try Q.firstMissing(expected, in: part) != nil)
      // Resumed: the rest is written and the .part renamed into place.
      var written: [Double] = []
      #expect(try Q.quantize(from: root, into: destination, progress: { written.append($0) }, shouldContinue: { true }))
      #expect(written.last == 1)
      #expect(!FileManager.default.fileExists(atPath: part))
      #expect(try Q.firstMissing(expected, in: destination.path) == nil)
      let graph = DynamicGraph()
      graph.openStore(destination.path, flags: .readOnly) { store in
        #expect(Set(store.keys) == Set(expected + [Q.sourceKey]))
        #expect(KandinskyImageSRQuantizer.storedInt8(matrix, in: store)?.rotated == true)
        #expect(store.read("time_embeddings.in_layer.weight", kind: .CPU)?.dataType == .Float32)
        #expect(store.read("encoder.conv_in.weight", kind: .CPU)?.dataType == .Float16)
        // 8-bit SH reads back close to the weights.
        if let read = store.read(matrix, kind: .CPU, codec: [.ezm7, .i8x]) {
          let back = Tensor<Float>(from: read)
          var worst: Float = 0
          for i in 0..<8 { for j in 0..<512 { worst = max(worst, abs(back[i, j] - weights[i * 512 + j])) } }
          #expect(worst < 2e-3)
        } else {
          Issue.record("no \(matrix)")
        }
      }
      // A .part from other weights or from an older format starts over: its stray entry goes.
      let bytes = Q.sourceBytes(root)
      for marker in [
        Q.marker(sourceBytes: bytes + 1), Tensor<Int32>([Int32(bytes >> 31), Int32(bytes & 0x7fff_ffff), 0], .CPU, .C(3)),
      ] {
        try FileManager.default.removeItem(at: destination)
        try graph.openStore(part) { store in
          try store.write(Q.sourceKey, tensor: marker, strict: true)
          try store.write("stray", tensor: Tensor<Float>([1], .CPU, .C(1)), strict: true)
        }.get()
        #expect(try Q.quantize(from: root, into: destination, progress: { _ in }, shouldContinue: { true }))
        graph.openStore(destination.path, flags: .readOnly) { #expect(!$0.keys.contains("stray")) }
      }
      // One with this format's marker resumes, keeping what it holds.
      try FileManager.default.removeItem(at: destination)
      try graph.openStore(part) { store in
        try store.write(Q.sourceKey, tensor: Q.marker(sourceBytes: bytes), strict: true)
        try store.write("stray", tensor: Tensor<Float>([1], .CPU, .C(1)), strict: true)
      }.get()
      #expect(try Q.quantize(from: root, into: destination, progress: { _ in }, shouldContinue: { true }))
      graph.openStore(destination.path, flags: .readOnly) { #expect($0.keys.contains("stray")) }
    }
  }
}

// MARK: - Product wiring

extension KandinskyVSRTests {
  @Test func clipUpscaleSizes() {
    typealias C = ClipUpscale
    #expect(C.outputSize(width: 768, height: 512, scale: 2, method: .kandinskyVSR) == (1536, 1024))
    #expect(C.outputSize(width: 320, height: 240, scale: 4, method: .kandinskyVSR) == (1280, 960))
    // ×2.25 rounds each side to 16 after 1.125× (case H: 400×228 → 448×256 → 896×512).
    #expect(C.outputSize(width: 400, height: 228, scale: 2.25, method: .kandinskyVSR) == (896, 512))
    #expect(C.outputSize(width: 854, height: 480, scale: 2.25, method: .kandinskyVSR) == (1920, 1088))
    // The whole scales keep their meaning for the others.
    #expect(C.outputSize(width: 640, height: 360, scale: 2, method: .system) == (1280, 720))
  }

  @Test func twoAndAQuarterTravelsAsAFraction() throws {
    #expect(ClipUpscale.split(2.25) == (2, 2.25))
    #expect(ClipUpscale.split(4) == (4, nil))
    #expect(ClipUpscale.label(2.25) == "2.25×")
    #expect(ClipUpscale.label(2) == "2×")
    #expect(ClipUpscale.kandinskyScale(2.25) == .twoAndAQuarter)
    #expect(ClipUpscale.kandinskyScale(3) == nil)
    let upscale = ClipUpscale(
      method: .kandinskyVSR, scale: 2, sourceTensorId: 5, weights: .eightBit, fractionalScale: 2.25)
    let decoded = try JSONDecoder().decode(ClipUpscale.self, from: JSONEncoder().encode(upscale))
    #expect(decoded == upscale && decoded.factor == 2.25)
    // A job saved by a build before it: a whole scale.
    let old = try JSONDecoder().decode(
      ClipUpscale.self, from: Data(#"{"method":"recaVSR","scale":4,"sourceTensorId":5}"#.utf8))
    #expect(old.fractionalScale == nil && old.factor == 4)
    // A server from before it sends no Kandinsky VSR.
    let upscalers = try JSONDecoder().decode(
      RemoteUpscalers.self, from: Data(#"{"flashVSR":["turbo"],"superResolution":true}"#.utf8))
    #expect(upscalers.kandinskyVSR == nil && upscalers.kandinskyVSRPixelLimit == nil)
    // A scale saved as a whole number by an earlier build reads back as the same factor.
    let defaults = try #require(UserDefaults(suiteName: "atelier-tests-\(UUID().uuidString)"))
    defaults.set(4, forKey: "upscaleScale")
    #expect(defaults.object(forKey: "upscaleScale") as? Double == 4)
  }

  @Test func clipUpscaleProblems() {
    typealias C = ClipUpscale
    // ×2.25 is Kandinsky VSR's alone.
    #expect(C.problem(width: 640, height: 360, scale: 2.25, method: .flashVSR) == "Only Kandinsky VSR scales by 2.25×; choose 2× or 4×.")
    // What its files still need comes first, as the downloader last saw it.
    #expect(
      C.problem(width: 768, height: 512, scale: 2, method: .kandinskyVSR, weights: .eightBit, kandinskyMissing: { _ in .missingEightBit })
        == KandinskyVSRFiles.Failure.missingEightBit.localizedDescription)
    #expect(C.problem(width: 768, height: 512, scale: 2, method: .kandinskyVSR, kandinskyMissing: { _ in nil }) == nil)
    #expect(C.problem(width: 768, height: 512, scale: 3, method: .kandinskyVSR, kandinskyMissing: { _ in nil }) != nil)
    // On an iPad it never runs here (the limit is the paired Mac's).
    #expect(
      C.problem(width: 768, height: 512, scale: 2, method: .kandinskyVSR, kandinskyMissing: { _ in .notOnThisDevice })
        == KandinskyVSRFiles.Failure.notOnThisDevice.localizedDescription)
    // This Mac's limit: a 4K output is past any Mac's budget at ×4; 768×512 ×2 fits a 24 GB one.
    #expect(C.kandinskyVSRPixelLimit == KandinskyVSRUpscaler.outputPixelLimit())
    let huge = C.problem(width: 1920, height: 1080, scale: 4, method: .kandinskyVSR, kandinskyMissing: { _ in nil })
    #expect(huge?.contains("Kandinsky VSR makes videos up to about") == true)
    #expect(!C.offeredScales(width: 1920, height: 1080, method: .kandinskyVSR).contains(4))
    #expect(C.offeredScales(width: 320, height: 240, method: .kandinskyVSR) == [2, 2.25, 4])
  }

  @MainActor @Test func scaleSegmentsAlwaysShowTwoAndAQuarterAndMax() {
    let max = ClipUpscale.maxFactor
    #expect(UpscaleControls.segments(offered: [2, 4]) == [2, 2.25, 4, max])
    #expect(UpscaleControls.segments(offered: [2]) == [2, 2.25, max])
    #expect(UpscaleControls.segments(offered: []) == [2, 2.25, 4, max])
    #expect(UpscaleControls.segments(offered: [2, 2.25, 4]) == [2, 2.25, 4, max])
  }

  @Test func exportEstimateIsTheUpscalers() {
    let split = ClipUpscale.split(2.25)
    let upscale = TimelineUpscale(
      method: .kandinskyVSR, scale: split.scale, variant: .turbo, weights: .full, fractionalScale: split.fractionalScale)
    #expect(upscale.outputSize(width: 400, height: 228) == (896, 512))
    #expect(
      upscale.estimatedSeconds(frames: 145, width: 400, height: 228)
        == KandinskyVSRUpscaler.estimatedSeconds(width: 400, height: 228, scale: .twoAndAQuarter, frames: 145))
  }
}

// MARK: - Review fixes

extension KandinskyVSRTests {
  /// A server's own limit decides, not this Mac's: a small Mac can send a large job to a large
  /// server, and a server that doesn't say sets none (it checks when the job arrives).
  @MainActor @Test func aServersLimitIsItsOwn() {
    func problem(limit: Int?, scale: Double = 4) -> String? {
      UpscaleControls(
        width: 1920, height: 1080, method: .constant(.kandinskyVSR), scale: .constant(scale), variant: .constant(.turbo),
        weights: .constant(.full),
        server: ("Big Mac", RemoteUpscalers(kandinskyVSR: [.full], kandinskyVSRPixelLimit: limit))
      ).problem
    }
    #expect(problem(limit: nil) == nil)
    #expect(problem(limit: 40_000_000) == nil)
    #expect(problem(limit: 1_000_000) == "That's too large for Kandinsky VSR on Big Mac.")
    // Offered as the server's limit allows, whatever this Mac's is.
    #expect(ClipUpscale.offeredScales(width: 1920, height: 1080, method: .kandinskyVSR, kandinskyLimit: .max) == [2, 2.25, 4])
    #expect(ClipUpscale.offeredScales(width: 1920, height: 1080, method: .kandinskyVSR, kandinskyLimit: 9_000_000) == [2])
  }

  /// An upscale into History holds the whole clip: a long one is refused by its length, with the
  /// way out; an export (no frames given) isn't.
  @Test func aLongClipIsRefusedByLength() {
    typealias U = KandinskyVSRUpscaler
    let short = U.estimatedMemory(width: 768, height: 512, scale: .two, frames: 121)
    let held = U.estimatedMemory(width: 768, height: 512, scale: .two, frames: 121, holdsClip: true)
    #expect(abs(held.peak - short.peak - 121 * (768 * 512 * 4 + 1536 * 1024 * 6)) < 1)
    let budget = 36e9
    let most = U.clipFrameLimit(width: 768, height: 512, scale: .two, budget: budget)
    #expect(most > 300 && most < 2000)
    #expect(U.fits(width: 768, height: 512, scale: .two, frames: most, holdsClip: true, budget: budget))
    #expect(!U.fits(width: 768, height: 512, scale: .two, frames: most + 1, holdsClip: true, budget: budget))
    let long = ClipUpscale.problem(
      width: 768, height: 512, scale: 2, method: .kandinskyVSR, frames: 100_000, kandinskyMissing: { _ in nil })
    #expect(long?.contains("Export Video…") == true)
    #expect(ClipUpscale.problem(width: 768, height: 512, scale: 2, method: .kandinskyVSR, kandinskyMissing: { _ in nil }) == nil)
  }

  /// Two networks sharing a tensor name stop the copy instead of one silently standing for both.
  @Test func theCopyRefusesASharedName() throws {
    try withTestFolder { root in
      let (matrix, _) = try Self.writeNetworks(in: root)
      let vae = KandinskyVSRFiles(root: root, weights: .full).vae
      let bf16 = [Float](repeating: 0.5, count: 8 * 512).map { UInt16($0.bitPattern >> 16) }.withUnsafeBytes { Data($0) }
      try Self.safetensors([(matrix, "BF16", [8, 512], bf16)]).write(to: vae)
      do {
        _ = try KandinskyVSRQuantizer.open(root)
        Issue.record("a shared name was taken")
      } catch {
        #expect(error.localizedDescription.contains(matrix))
      }
    }
  }
}
