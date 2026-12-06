@testable import Atelier
import Diffusion
import Foundation
import NNC
import Testing

/// SeedVR2's video upscaler without its model: how it splits a clip into encoder chunks, DiT
/// windows and decoder chunks, the sizes it makes, and the LAB color fix.
struct SeedVR2VideoUpscalerTests {
  /// Every latent is encoded by one chunk, chunks sharing only their ends.
  @Test(arguments: [2, 3, 7, 25, 61])
  func encodeChunksCoverEveryLatent(latents: Int) {
    for groups in [1, 2, 5] {
      let chunks = SeedVR2VideoUpscaler.chunks(latents: latents, groups: groups)
      #expect(chunks.first?.0 == 0)
      #expect(chunks.last?.1 == latents - 1)
      for (previous, next) in zip(chunks, chunks.dropFirst()) { #expect(previous.1 == next.0) }
      #expect(chunks.allSatisfy { $0.1 - $0.0 <= groups && $0.1 > $0.0 })
    }
  }

  /// Windows overlap and end at the clip's end; each latent's blend weights add up to more than 0.
  @Test(arguments: [2, 5, 12, 13, 40])
  func windowsCoverEveryLatent(latents: Int) {
    let length = min(latents, 12)
    let overlap = length >= 4 ? 2 : 1
    let starts = SeedVR2VideoUpscaler.windowStarts(count: latents, length: length, overlap: overlap)
    #expect(starts.first == 0)
    #expect(starts.last == latents - length)
    var weights = [Float](repeating: 0, count: latents)
    for (index, start) in starts.enumerated() {
      let ramp = SeedVR2VideoUpscaler.ramp(
        length: length, overlap: overlap, isFirst: index == 0, isLast: index == starts.count - 1)
      for (offset, weight) in ramp.enumerated() { weights[start + offset] += weight }
    }
    #expect(weights.allSatisfy { $0 > 0 })
  }

  /// Decoder chunks make frames for every latent once, in order, each after reading up to two
  /// before it.
  @Test(arguments: [2, 3, 9, 26])
  func decodeChunksCoverEveryLatentOnce(latents: Int) {
    let chunks = SeedVR2VideoUpscaler.decodeChunks(
      latents: latents, length: SeedVR2VideoUpscaler.decodeLength, context: SeedVR2VideoUpscaler.decodeContext)
    #expect(chunks.map(\.start) == chunks.indices.map { $0 * SeedVR2VideoUpscaler.decodeLength })
    #expect(chunks.last?.end == latents - 1)
    for chunk in chunks {
      #expect(chunk.context == max(0, chunk.start - SeedVR2VideoUpscaler.decodeContext))
      #expect(chunk.end >= chunk.start)
    }
  }

  @Test func outputSizesAndLimit() {
    #expect(SeedVR2VideoUpscaler.outputSize(width: 832, height: 480, scale: 2) == (1664, 960))
    #expect(SeedVR2VideoUpscaler.outputSize(width: 425, height: 239, scale: 2) == (848, 464))
    // 960×544 by 2 is 1920×1088, the limit; by 4 it's past it.
    #expect(ClipUpscale.offeredScales(width: 960, height: 544, method: .seedVR2) == [2])
    #expect(ClipUpscale.offeredScales(width: 480, height: 272, method: .seedVR2) == [2, 4])
    #expect(ClipUpscale.problem(width: 480, height: 272, scale: 4, method: .seedVR2, seedVR2Model: "seedvr2_7b_i8x.ckpt") == nil)
    #expect(ClipUpscale.problem(width: 960, height: 544, scale: 4, method: .seedVR2, seedVR2Model: "seedvr2_7b_i8x.ckpt") != nil)
    #expect(ClipUpscale.problem(width: 480, height: 272, scale: 2, method: .seedVR2) != nil)
    #expect(ClipUpscale.problem(width: 480, height: 272, scale: 2, method: .seedVR2, seedVR2Model: "flux_1_dev_q8p.ckpt") != nil)
  }

  /// Max fills the limit in the clip's shape, and is offered only when it's larger than the clip
  /// each way and than the whole scales; Kandinsky VSR and Fast have none.
  @Test func maxFillsTheLimit() {
    let model = "seedvr2_7b_i8x.ckpt"
    #expect(ClipUpscale.outputSize(width: 1280, height: 720, scale: ClipUpscale.maxFactor, method: .seedVR2) == (1920, 1088))
    // FlashVSR+'s 128-pixel grid: 1920×1024 would stretch it 5%.
    #expect(ClipUpscale.outputSize(width: 1280, height: 720, scale: ClipUpscale.maxFactor, method: .flashVSR) == (1792, 1024))
    #expect(ClipUpscale.offeredScales(width: 1280, height: 720, method: .flashVSR) == [ClipUpscale.maxFactor])
    #expect(ClipUpscale.offeredScales(width: 1280, height: 720, method: .recaVSR) == [ClipUpscale.maxFactor])
    #expect(ClipUpscale.offeredScales(width: 1280, height: 720, method: .seedVR2) == [ClipUpscale.maxFactor])
    #expect(ClipUpscale.problem(width: 1280, height: 720, scale: ClipUpscale.maxFactor, method: .seedVR2, seedVR2Model: model) == nil)
    #expect(ClipUpscale.offeredScales(width: 640, height: 360, method: .seedVR2) == [2, ClipUpscale.maxFactor])
    // Max would make 960×544's 2× again, and nothing larger than 1920×1080.
    #expect(ClipUpscale.problem(width: 960, height: 544, scale: ClipUpscale.maxFactor, method: .seedVR2, seedVR2Model: model) != nil)
    #expect(ClipUpscale.offeredScales(width: 1920, height: 1080, method: .seedVR2).isEmpty)
    #expect(ClipUpscale.problem(width: 1920, height: 1080, scale: ClipUpscale.maxFactor, method: .seedVR2, seedVR2Model: model) != nil)
    for method in [ClipUpscale.Method.kandinskyVSR, .system] {
      #expect(!ClipUpscale.offeredScales(width: 640, height: 360, method: method).contains(ClipUpscale.maxFactor))
      #expect(ClipUpscale.problem(width: 640, height: 360, scale: ClipUpscale.maxFactor, method: method) != nil)
    }
    #expect(UpscaleControls.segments(offered: [ClipUpscale.maxFactor]) == [2, ClipUpscale.twoAndAQuarter, 4, ClipUpscale.maxFactor])
    #expect(ClipUpscale.split(ClipUpscale.maxFactor) == (0, nil))
    #expect(ClipUpscale.label(ClipUpscale.maxFactor) == "Max")
  }

  /// The wavelet split adds back up to the image (`ccv_wavelet_decompose`'s levels telescope).
  @Test func waveletSplitAddsUp() {
    let width = 37, height = 23
    let image = (0..<(width * height * 3)).map { Float(sin(Double($0) * 0.37)) }
    let (high, low) = SeedVR2ColorFix.decomposed(image, width: width, height: height)
    for i in image.indices { #expect(abs(high[i] + low[i] - image[i]) < 1e-5) }
  }

  /// A frame matched to itself barely changes; a tinted one is pulled back to the reference.
  @Test func colorFixPullsTowardReference() {
    let width = 64, height = 48
    func frame(_ tint: (Float, Float, Float)) -> Tensor<FloatType> {
      var tensor = Tensor<FloatType>(.CPU, .NHWC(1, height, width, 3))
      for y in 0..<height {
        for x in 0..<width {
          let base = Float(x) / Float(width) - 0.5 + 0.3 * Float(sin(Double(y) * 0.5))
          tensor[0, y, x, 0] = FloatType(max(-1, min(1, base + tint.0)))
          tensor[0, y, x, 1] = FloatType(max(-1, min(1, base * 0.5 + tint.1)))
          tensor[0, y, x, 2] = FloatType(max(-1, min(1, -base + tint.2)))
        }
      }
      return tensor
    }
    func mean(_ tensor: Tensor<FloatType>, _ channel: Int) -> Float {
      var sum: Float = 0
      for y in 0..<height {
        for x in 0..<width { sum += Float(tensor[0, y, x, channel]) }
      }
      return sum / Float(width * height)
    }
    let reference = frame((0, 0, 0))
    let same = SeedVR2ColorFix.calibrated(reference, reference: reference)
    for channel in 0..<3 { #expect(abs(mean(same, channel) - mean(reference, channel)) < 0.01) }
    let tinted = frame((0.2, -0.1, 0.15))
    let fixed = SeedVR2ColorFix.calibrated(tinted, reference: reference)
    for channel in 0..<3 {
      let before = abs(mean(tinted, channel) - mean(reference, channel))
      let after = abs(mean(fixed, channel) - mean(reference, channel))
      #expect(after < before / 3)
    }
  }
}
