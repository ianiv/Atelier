@testable import Atelier
@preconcurrency import Diffusion
import Foundation
import Testing

/// Converting MiniMax H3's video and audio VAEs: the video decoder's rotary rows and diffusers'
/// feed-forward order, the audio decoder's names and snake parameters, and the variants the engine
/// can't run refused from their headers.
@Suite(.tags(.smoke))
struct H3VideoVAEImporterTests {
  private typealias Info = H3VideoVAEImporter.TensorInfo

  @Test func theVideoDecoderInterleaves48RowsOfEachHead() {
    // Two 64-row heads of one column, each row holding its own number.
    let rows = (0..<128).map(Float.init)
    let video = H3ImageVAEImporter.interleave(rows, rows: 128, rotaryRows: 48)
    for head in 0..<2 {
      let base = head * 64
      for i in 0..<24 {
        #expect(video[base + 2 * i] == Float(base + i))
        #expect(video[base + 2 * i + 1] == Float(base + i + 24))
      }
      for i in 48..<64 {
        #expect(video[base + i] == Float(base + i))
      }
    }
    // H3 Image turns 32 rows of each head.
    let image = H3ImageVAEImporter.interleave(rows, rows: 128, rotaryRows: 32)
    #expect(image[1] == 16 && image[31] == 31 && image[32] == 32 && image[65] == 80)
    // A matrix moves whole rows.
    let matrix = (0..<(64 * 2)).map(Float.init)
    let moved = H3ImageVAEImporter.interleave(matrix, rows: 64, rotaryRows: 48)
    #expect(Array(moved[2...3]) == [48, 49])
    #expect(Array(moved[0...1]) == [0, 1])
    #expect(H3ImageVAEImporter.Network.video == .init(hiddenSize: 2_048, layers: 36, rotaryRows: 48))
  }

  @Test func theDiffusersVideoDecoderReadsAsComfyUIs() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("H3VideoVAEImporterTests-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let q = (0..<2_048).map(Float.init)
    let up = (0..<8_192).map(Float.init)
    let gate = up.map { -$0 - 1 }
    let url = folder.appendingPathComponent("decoder.safetensors")
    try Self.write([
      ("decoder.transformer_blocks.0.attn.to_q.bias", [2_048], q),
      ("decoder.transformer_blocks.0.attn.to_k.bias", [2_048], q.map { $0 + 10_000 }),
      ("decoder.transformer_blocks.0.attn.to_v.bias", [2_048], q.map { $0 + 20_000 }),
      ("decoder.transformer_blocks.0.ff.net.0.proj.bias", [16_384], up + gate),
    ], to: url)
    let archive = try #require(SafeTensors(url: url))
    let source = H3ImageVAEImporter.Source(archive, layout: .diffusers, network: .video)
    let qkv = try source.read("decoder.transformer_blocks.0.attn.to_qkv.bias")
    #expect(qkv.shape == [6_144])
    // 32 heads, each one's 64 query, key and value rows in turn.
    #expect(qkv.values[0] == 0 && qkv.values[64] == 10_000 && qkv.values[128] == 20_000 && qkv.values[192] == 64)
    #expect(qkv.values[6_143] == 22_047)
    // ComfyUI's feed-forward input is [gate; up], diffusers' [up; gate].
    let w1 = try source.read("decoder.transformer_blocks.0.ff.w1.bias")
    #expect(w1.values[0] == -1 && w1.values[8_191] == -8_192 && w1.values[8_192] == 0)
  }

  @Test func snakeParametersAreStoredAsTheEngineMultipliesThem() {
    #expect(H3VideoVAEImporter.AudioTransform.copy.apply(-3) == -3)
    #expect(abs(H3VideoVAEImporter.AudioTransform.snakeAlpha.apply(0) - 1) < 1e-6)
    #expect(abs(H3VideoVAEImporter.AudioTransform.snakeAlpha.apply(log(2)) - 2) < 1e-6)
    #expect(abs(H3VideoVAEImporter.AudioTransform.snakeBeta.apply(0) - 1) < 1e-6)
    #expect(abs(H3VideoVAEImporter.AudioTransform.snakeBeta.apply(log(4)) - 0.25) < 1e-6)
    let table = H3VideoVAEImporter.audioDecoder
    #expect(table.first { $0.source == "decoder.resblocks.4.activations.3.act.alpha" }?.engine == "__audio_decoder__[t-audio_amp_4_a1_1_snake_alpha-0-0]")
    #expect(table.first { $0.source == "decoder.resblocks.4.activations.3.act.beta" }?.transform == .snakeBeta)
    #expect(table.first { $0.source == "decoder.resblocks.20.convs2.2.weight" }?.engine == "__audio_decoder__[t-audio_amp_20_c2_1-0-0]")
    #expect(table.first { $0.source == "decoder.conv_post.weight" }?.transform == .copy)
  }

  /// Every tensor of the engine's audio decoder, by name and shape, as `minimax_h3_vae_f16.ckpt`
  /// has them.
  @Test func theAudioDecoderHasTheEnginesNames() {
    let expected = Self.engineAudioDecoder.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    #expect(expected.count == 779)
    let table = H3VideoVAEImporter.audioDecoder.map { "\($0.engine) \($0.shape.map(String.init).joined(separator: "x"))" }
    #expect(table.count == 779)
    #expect(Set(table).count == 779)
    #expect(Set(table) == Set(expected))
    #expect(Set(H3VideoVAEImporter.audioDecoder.map(\.source)).count == 779)
  }

  // MARK: - Headers

  private static func video(_ layout: H3ImageVAEImporter.Layout = .comfyUI, dtype: String = "F16", encoder: Bool = true) -> [String: Info] {
    var tensors = H3VideoVAEImporter.expectedDecoder(layout).mapValues { Info(dtype: dtype, shape: $0) }
    tensors["decoder.mask_token"] = Info(dtype: dtype, shape: [1, 1, 2_048])
    tensors["latents_mean"] = Info(dtype: dtype, shape: [24])
    tensors["latents_std"] = Info(dtype: dtype, shape: [24])
    if encoder {
      tensors.merge(H3VideoVAEImporter.expectedEncoder(layout).mapValues { Info(dtype: dtype, shape: $0) }) { $1 }
    }
    return tensors
  }

  private static func audio() -> [String: Info] {
    var tensors = Dictionary(uniqueKeysWithValues: H3VideoVAEImporter.audioDecoder.map {
      ($0.source, Info(dtype: "F32", shape: $0.shape.count == 4 && $0.shape[2] == 1 && $0.shape[0] > 1 ? [$0.shape[0], $0.shape[1], $0.shape[3]] : $0.shape.filter { $0 != 1 }))
    })
    tensors["encoder.block.0.weight"] = Info(dtype: "F32", shape: [64, 1, 7])
    tensors["pre_block.attn.qkv.weight"] = Info(dtype: "F32", shape: [6_144, 2_048])
    tensors["mean_proj.weight"] = Info(dtype: "F32", shape: [32, 2_048])
    tensors["latents_mean"] = Info(dtype: "F32", shape: [32])
    return tensors
  }

  private static func problem(_ tensors: [String: Info], metadata: [String: String] = [:]) -> String? {
    if case .problem(let problem)? = H3VideoVAEImporter.inspect(tensors, metadata: metadata) { return problem }
    return nil
  }

  @Test func videoAndAudioVAEsFit() {
    #expect(H3VideoVAEImporter.inspect(Self.video()) == .fits(.video(.comfyUI, hasEncoder: true)))
    #expect(H3VideoVAEImporter.inspect(Self.video(dtype: "BF16", encoder: false)) == .fits(.video(.comfyUI, hasEncoder: false)))
    // FastVideo's quality-36L decoder: diffusers' names, with activation ranges beside the weights.
    var fastVideo = Self.video(.diffusers, dtype: "BF16", encoder: false)
    fastVideo["decoder.transformer_blocks.0.attn.to_q.input_amax"] = Info(dtype: "F32", shape: [])
    #expect(H3VideoVAEImporter.inspect(fastVideo) == .fits(.video(.diffusers, hasEncoder: false)))
    // A diffusers video VAE with its encoder, in down_blocks names.
    let diffusers = Self.video(.diffusers)
    #expect(diffusers["encoder.down_blocks.1.resnets.0.conv_shortcut.weight"]?.shape == [256, 128, 1, 1, 1])
    #expect(diffusers["encoder.down_blocks.3.downsamplers.0.conv.weight"] != nil)
    #expect(H3VideoVAEImporter.inspect(diffusers) == .fits(.video(.diffusers, hasEncoder: true)))
    // The stock encoder: 118 tensors, H3 Image's.
    #expect(H3VideoVAEImporter.comfyUIEncoder().count == 118)
    #expect(H3VideoVAEImporter.comfyUIEncoder()["encoder.down.5.block.0.nin_shortcut.weight"] == [1_024, 512, 1, 1, 1])
    #expect(H3VideoVAEImporter.inspect(Self.audio()) == .fits(.audio))
  }

  @Test func otherFilesAreNotH3VideoVAEs() {
    // H3 Image's decoder is 1,024 wide.
    #expect(H3VideoVAEImporter.inspect(["decoder.register_tokens": Info(dtype: "F16", shape: [1, 4, 1_024])]) == nil)
    #expect(H3VideoVAEImporter.inspect(["decoder.up_blocks.0.resnets.0.conv1.weight": Info(dtype: "F16", shape: [1])]) == nil)
  }

  @Test func variantsTheEngineCantRunAreRefusedWithTheReason() {
    // X2-Detail: a decoder twice the size out, with a detail side channel.
    var x2 = Self.video()
    x2["decoder.proj_out.weight"] = Info(dtype: "F16", shape: [12_288, 2_048])
    x2["decoder.proj_out.bias"] = Info(dtype: "F16", shape: [12_288])
    x2["detail_b32.inp.weight"] = Info(dtype: "F32", shape: [64, 32, 3, 3])
    x2["detail_b32.meta.width"] = Info(dtype: "I32", shape: [1])
    #expect(Self.problem(x2)?.contains("decoder.proj_out") == true)
    var detail = Self.video()
    detail["detail_b32.inp.weight"] = Info(dtype: "F32", shape: [64, 32, 3, 3])
    #expect(Self.problem(detail)?.contains("detail_b32.inp.weight") == true)

    // Sol: 24 blocks named blocks.N.
    var sol: [String: Info] = ["register_tokens": Info(dtype: "F32", shape: [1, 4, 2_048])]
    for layer in 0..<24 {
      sol["blocks.\(layer).attn.to_qkv.weight"] = Info(dtype: "F32", shape: [6_144, 2_048])
    }
    #expect(Self.problem(sol)?.contains("24 layers") == true)

    // FastVideo's fast-8L decoder.
    var fast8: [String: Info] = ["decoder.register_tokens": Info(dtype: "F32", shape: [1, 4, 2_048])]
    for layer in 0..<8 {
      fast8["decoder.transformer_blocks.\(layer).attn.to_q.weight"] = Info(dtype: "BF16", shape: [2_048, 2_048])
    }
    #expect(Self.problem(fast8)?.contains("8 layers") == true)

    // int8 ConvRot and NVFP4 copies.
    var int8 = Self.video()
    int8["decoder.transformer_blocks.3.attn.to_qkv.weight"] = Info(dtype: "I8", shape: [6_144, 2_048])
    #expect(Self.problem(int8)?.contains("quantized") == true)
    // A transformer block numbered beyond any real decoder's.
    var farBlock = Self.video()
    farBlock["decoder.transformer_blocks.9223372036854775807.norm1.weight"] = Info(dtype: "F16", shape: [2_048])
    #expect(Self.problem(farBlock)?.contains("doesn't") == true)

    // An encoder that isn't H3's, or only part of it.
    var wideEncoder = Self.video()
    wideEncoder["encoder.conv_in.weight"] = Info(dtype: "F16", shape: [256, 3, 3, 3, 3])
    #expect(Self.problem(wideEncoder)?.contains("encoder.conv_in.weight is 256") == true)
    var partialEncoder = Self.video()
    partialEncoder["quant_conv.weight"] = nil
    #expect(Self.problem(partialEncoder)?.contains("missing the encoder tensor quant_conv.weight") == true)
    var encoderExtra = Self.video()
    encoderExtra["encoder.mid.attn_1.q.weight"] = Info(dtype: "F16", shape: [1_024, 1_024, 1, 1, 1])
    #expect(Self.problem(encoderExtra)?.contains("encoder.mid.attn_1.q.weight") == true)

    var nvfp4 = Self.video(encoder: false)
    nvfp4["decoder.transformer_blocks.0.ff.w1.weight"] = Info(dtype: "U8", shape: [16_384, 1_024])
    #expect(Self.problem(nvfp4)?.contains("quantized (U8") == true)

    // Diffusers' audio VAE, with weight normalization's halves.
    var weightNorm = Self.audio()
    weightNorm["decoder.conv_pre.weight_v"] = Info(dtype: "F32", shape: [1_024, 2_048, 7])
    #expect(Self.problem(weightNorm)?.contains("minimax_h3_audio_vae_fp32") == true)
    var wideAudio = Self.audio()
    wideAudio["decoder.conv_pre.weight"] = Info(dtype: "F32", shape: [1_536, 2_048, 7])
    #expect(Self.problem(wideAudio)?.contains("decoder.conv_pre.weight") == true)
  }

  /// dully's, iamkaikai's and alisson's single-frame decoders have the stock shapes; only their
  /// metadata says what they were trained on.
  @Test func singleFrameDecodersAreRefused() {
    let dully = ["h3_t1_output_slice": "3", "h3_t1_direct": "true", "h3_decoder_finetune": "{}"]
    let kaikai = ["source_run_name": "minimax_h3_t1_hardwarm_scale500k_curriculum256_384_512_768_1024_20260818_v2", "source_step": "62500"]
    let alisson = ["format": "pt", "converted_from": "iamkaikai/MiniMax-H3-Single-Frame-VAE-500K"]
    for metadata in [dully, kaikai, alisson, ["h3_t1_direct": "true"]] {
      #expect(H3VideoVAEImporter.decodesSingleFrames(metadata))
      #expect(Self.problem(Self.video(), metadata: metadata)?.contains("single frames only") == true)
    }
    for metadata in [[:], ["format": "pt"], ["source_run_name": "minimax_h3_mt_finetune"], ["converted_from": "lovartai/H3-VAE-MT"]] {
      #expect(!H3VideoVAEImporter.decodesSingleFrames(metadata))
      #expect(H3VideoVAEImporter.inspect(Self.video(), metadata: metadata) == .fits(.video(.comfyUI, hasEncoder: true)))
    }
    // An audio VAE's metadata isn't read for it.
    #expect(H3VideoVAEImporter.inspect(Self.audio(), metadata: dully) == .fits(.audio))
  }

  @Test func latentStatisticsMustBeMiniMaxH3s() {
    let mean: [Float] = [0.858, -0.961]
    let std: [Float] = [1.222, 1.277]
    #expect(H3VideoVAEImporter.latentProblem(mean: mean, std: std, expectedMean: mean, expectedStd: std, part: "videos") == nil)
    // FP16 rounding is within 1% of a channel's deviation.
    #expect(H3VideoVAEImporter.latentProblem(mean: [0.8584, -0.9604], std: [1.2227, 1.2773], expectedMean: mean, expectedStd: std, part: "videos") == nil)
    #expect(H3VideoVAEImporter.latentProblem(mean: [0.9, -0.961], std: std, expectedMean: mean, expectedStd: std, part: "videos") != nil)
    #expect(H3VideoVAEImporter.latentProblem(mean: mean, std: [1.222], expectedMean: mean, expectedStd: std, part: "sound")?.contains("sound") == true)
  }

  /// A safetensors file of these FP32 tensors.
  private static func write(_ tensors: [(String, [Int], [Float])], to url: URL) throws {
    var header = [String: Any]()
    var data = Data()
    for (name, shape, values) in tensors {
      let start = data.count
      values.withUnsafeBytes { data.append(contentsOf: $0) }
      header[name] = ["dtype": "F32", "shape": shape, "data_offsets": [start, data.count]]
    }
    var json = try JSONSerialization.data(withJSONObject: header, options: [.sortedKeys])
    json.append(contentsOf: [UInt8](repeating: 0x20, count: (8 - json.count % 8) % 8))
    var file = Data()
    withUnsafeBytes(of: UInt64(json.count).littleEndian) { file.append(contentsOf: $0) }
    file.append(json)
    file.append(data)
    try file.write(to: url)
  }

  /// `minimax_h3_vae_f16.ckpt`'s audio decoder tensors and shapes.
  private static let engineAudioDecoder = """
  __audio_decoder__[t-audio_amp_0_a0_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_0_a0_0_snake_alpha-0-0] 1x512x1x1
  __audio_decoder__[t-audio_amp_0_a0_0_snake_beta-0-0] 1x512x1x1
  __audio_decoder__[t-audio_amp_0_a0_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_0_a0_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_0_a0_1_snake_alpha-0-0] 1x512x1x1
  __audio_decoder__[t-audio_amp_0_a0_1_snake_beta-0-0] 1x512x1x1
  __audio_decoder__[t-audio_amp_0_a0_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_0_a1_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_0_a1_0_snake_alpha-0-0] 1x512x1x1
  __audio_decoder__[t-audio_amp_0_a1_0_snake_beta-0-0] 1x512x1x1
  __audio_decoder__[t-audio_amp_0_a1_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_0_a1_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_0_a1_1_snake_alpha-0-0] 1x512x1x1
  __audio_decoder__[t-audio_amp_0_a1_1_snake_beta-0-0] 1x512x1x1
  __audio_decoder__[t-audio_amp_0_a1_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_0_a2_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_0_a2_0_snake_alpha-0-0] 1x512x1x1
  __audio_decoder__[t-audio_amp_0_a2_0_snake_beta-0-0] 1x512x1x1
  __audio_decoder__[t-audio_amp_0_a2_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_0_a2_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_0_a2_1_snake_alpha-0-0] 1x512x1x1
  __audio_decoder__[t-audio_amp_0_a2_1_snake_beta-0-0] 1x512x1x1
  __audio_decoder__[t-audio_amp_0_a2_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_0_c0_0-0-0] 512x512x1x3
  __audio_decoder__[t-audio_amp_0_c0_0-0-1] 512
  __audio_decoder__[t-audio_amp_0_c0_1-0-0] 512x512x1x3
  __audio_decoder__[t-audio_amp_0_c0_1-0-1] 512
  __audio_decoder__[t-audio_amp_0_c1_0-0-0] 512x512x1x3
  __audio_decoder__[t-audio_amp_0_c1_0-0-1] 512
  __audio_decoder__[t-audio_amp_0_c1_1-0-0] 512x512x1x3
  __audio_decoder__[t-audio_amp_0_c1_1-0-1] 512
  __audio_decoder__[t-audio_amp_0_c2_0-0-0] 512x512x1x3
  __audio_decoder__[t-audio_amp_0_c2_0-0-1] 512
  __audio_decoder__[t-audio_amp_0_c2_1-0-0] 512x512x1x3
  __audio_decoder__[t-audio_amp_0_c2_1-0-1] 512
  __audio_decoder__[t-audio_amp_10_a0_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_10_a0_0_snake_alpha-0-0] 1x64x1x1
  __audio_decoder__[t-audio_amp_10_a0_0_snake_beta-0-0] 1x64x1x1
  __audio_decoder__[t-audio_amp_10_a0_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_10_a0_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_10_a0_1_snake_alpha-0-0] 1x64x1x1
  __audio_decoder__[t-audio_amp_10_a0_1_snake_beta-0-0] 1x64x1x1
  __audio_decoder__[t-audio_amp_10_a0_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_10_a1_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_10_a1_0_snake_alpha-0-0] 1x64x1x1
  __audio_decoder__[t-audio_amp_10_a1_0_snake_beta-0-0] 1x64x1x1
  __audio_decoder__[t-audio_amp_10_a1_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_10_a1_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_10_a1_1_snake_alpha-0-0] 1x64x1x1
  __audio_decoder__[t-audio_amp_10_a1_1_snake_beta-0-0] 1x64x1x1
  __audio_decoder__[t-audio_amp_10_a1_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_10_a2_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_10_a2_0_snake_alpha-0-0] 1x64x1x1
  __audio_decoder__[t-audio_amp_10_a2_0_snake_beta-0-0] 1x64x1x1
  __audio_decoder__[t-audio_amp_10_a2_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_10_a2_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_10_a2_1_snake_alpha-0-0] 1x64x1x1
  __audio_decoder__[t-audio_amp_10_a2_1_snake_beta-0-0] 1x64x1x1
  __audio_decoder__[t-audio_amp_10_a2_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_10_c0_0-0-0] 64x64x1x7
  __audio_decoder__[t-audio_amp_10_c0_0-0-1] 64
  __audio_decoder__[t-audio_amp_10_c0_1-0-0] 64x64x1x7
  __audio_decoder__[t-audio_amp_10_c0_1-0-1] 64
  __audio_decoder__[t-audio_amp_10_c1_0-0-0] 64x64x1x7
  __audio_decoder__[t-audio_amp_10_c1_0-0-1] 64
  __audio_decoder__[t-audio_amp_10_c1_1-0-0] 64x64x1x7
  __audio_decoder__[t-audio_amp_10_c1_1-0-1] 64
  __audio_decoder__[t-audio_amp_10_c2_0-0-0] 64x64x1x7
  __audio_decoder__[t-audio_amp_10_c2_0-0-1] 64
  __audio_decoder__[t-audio_amp_10_c2_1-0-0] 64x64x1x7
  __audio_decoder__[t-audio_amp_10_c2_1-0-1] 64
  __audio_decoder__[t-audio_amp_11_a0_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_11_a0_0_snake_alpha-0-0] 1x64x1x1
  __audio_decoder__[t-audio_amp_11_a0_0_snake_beta-0-0] 1x64x1x1
  __audio_decoder__[t-audio_amp_11_a0_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_11_a0_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_11_a0_1_snake_alpha-0-0] 1x64x1x1
  __audio_decoder__[t-audio_amp_11_a0_1_snake_beta-0-0] 1x64x1x1
  __audio_decoder__[t-audio_amp_11_a0_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_11_a1_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_11_a1_0_snake_alpha-0-0] 1x64x1x1
  __audio_decoder__[t-audio_amp_11_a1_0_snake_beta-0-0] 1x64x1x1
  __audio_decoder__[t-audio_amp_11_a1_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_11_a1_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_11_a1_1_snake_alpha-0-0] 1x64x1x1
  __audio_decoder__[t-audio_amp_11_a1_1_snake_beta-0-0] 1x64x1x1
  __audio_decoder__[t-audio_amp_11_a1_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_11_a2_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_11_a2_0_snake_alpha-0-0] 1x64x1x1
  __audio_decoder__[t-audio_amp_11_a2_0_snake_beta-0-0] 1x64x1x1
  __audio_decoder__[t-audio_amp_11_a2_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_11_a2_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_11_a2_1_snake_alpha-0-0] 1x64x1x1
  __audio_decoder__[t-audio_amp_11_a2_1_snake_beta-0-0] 1x64x1x1
  __audio_decoder__[t-audio_amp_11_a2_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_11_c0_0-0-0] 64x64x1x11
  __audio_decoder__[t-audio_amp_11_c0_0-0-1] 64
  __audio_decoder__[t-audio_amp_11_c0_1-0-0] 64x64x1x11
  __audio_decoder__[t-audio_amp_11_c0_1-0-1] 64
  __audio_decoder__[t-audio_amp_11_c1_0-0-0] 64x64x1x11
  __audio_decoder__[t-audio_amp_11_c1_0-0-1] 64
  __audio_decoder__[t-audio_amp_11_c1_1-0-0] 64x64x1x11
  __audio_decoder__[t-audio_amp_11_c1_1-0-1] 64
  __audio_decoder__[t-audio_amp_11_c2_0-0-0] 64x64x1x11
  __audio_decoder__[t-audio_amp_11_c2_0-0-1] 64
  __audio_decoder__[t-audio_amp_11_c2_1-0-0] 64x64x1x11
  __audio_decoder__[t-audio_amp_11_c2_1-0-1] 64
  __audio_decoder__[t-audio_amp_12_a0_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_12_a0_0_snake_alpha-0-0] 1x32x1x1
  __audio_decoder__[t-audio_amp_12_a0_0_snake_beta-0-0] 1x32x1x1
  __audio_decoder__[t-audio_amp_12_a0_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_12_a0_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_12_a0_1_snake_alpha-0-0] 1x32x1x1
  __audio_decoder__[t-audio_amp_12_a0_1_snake_beta-0-0] 1x32x1x1
  __audio_decoder__[t-audio_amp_12_a0_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_12_a1_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_12_a1_0_snake_alpha-0-0] 1x32x1x1
  __audio_decoder__[t-audio_amp_12_a1_0_snake_beta-0-0] 1x32x1x1
  __audio_decoder__[t-audio_amp_12_a1_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_12_a1_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_12_a1_1_snake_alpha-0-0] 1x32x1x1
  __audio_decoder__[t-audio_amp_12_a1_1_snake_beta-0-0] 1x32x1x1
  __audio_decoder__[t-audio_amp_12_a1_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_12_a2_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_12_a2_0_snake_alpha-0-0] 1x32x1x1
  __audio_decoder__[t-audio_amp_12_a2_0_snake_beta-0-0] 1x32x1x1
  __audio_decoder__[t-audio_amp_12_a2_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_12_a2_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_12_a2_1_snake_alpha-0-0] 1x32x1x1
  __audio_decoder__[t-audio_amp_12_a2_1_snake_beta-0-0] 1x32x1x1
  __audio_decoder__[t-audio_amp_12_a2_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_12_c0_0-0-0] 32x32x1x3
  __audio_decoder__[t-audio_amp_12_c0_0-0-1] 32
  __audio_decoder__[t-audio_amp_12_c0_1-0-0] 32x32x1x3
  __audio_decoder__[t-audio_amp_12_c0_1-0-1] 32
  __audio_decoder__[t-audio_amp_12_c1_0-0-0] 32x32x1x3
  __audio_decoder__[t-audio_amp_12_c1_0-0-1] 32
  __audio_decoder__[t-audio_amp_12_c1_1-0-0] 32x32x1x3
  __audio_decoder__[t-audio_amp_12_c1_1-0-1] 32
  __audio_decoder__[t-audio_amp_12_c2_0-0-0] 32x32x1x3
  __audio_decoder__[t-audio_amp_12_c2_0-0-1] 32
  __audio_decoder__[t-audio_amp_12_c2_1-0-0] 32x32x1x3
  __audio_decoder__[t-audio_amp_12_c2_1-0-1] 32
  __audio_decoder__[t-audio_amp_13_a0_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_13_a0_0_snake_alpha-0-0] 1x32x1x1
  __audio_decoder__[t-audio_amp_13_a0_0_snake_beta-0-0] 1x32x1x1
  __audio_decoder__[t-audio_amp_13_a0_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_13_a0_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_13_a0_1_snake_alpha-0-0] 1x32x1x1
  __audio_decoder__[t-audio_amp_13_a0_1_snake_beta-0-0] 1x32x1x1
  __audio_decoder__[t-audio_amp_13_a0_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_13_a1_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_13_a1_0_snake_alpha-0-0] 1x32x1x1
  __audio_decoder__[t-audio_amp_13_a1_0_snake_beta-0-0] 1x32x1x1
  __audio_decoder__[t-audio_amp_13_a1_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_13_a1_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_13_a1_1_snake_alpha-0-0] 1x32x1x1
  __audio_decoder__[t-audio_amp_13_a1_1_snake_beta-0-0] 1x32x1x1
  __audio_decoder__[t-audio_amp_13_a1_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_13_a2_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_13_a2_0_snake_alpha-0-0] 1x32x1x1
  __audio_decoder__[t-audio_amp_13_a2_0_snake_beta-0-0] 1x32x1x1
  __audio_decoder__[t-audio_amp_13_a2_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_13_a2_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_13_a2_1_snake_alpha-0-0] 1x32x1x1
  __audio_decoder__[t-audio_amp_13_a2_1_snake_beta-0-0] 1x32x1x1
  __audio_decoder__[t-audio_amp_13_a2_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_13_c0_0-0-0] 32x32x1x7
  __audio_decoder__[t-audio_amp_13_c0_0-0-1] 32
  __audio_decoder__[t-audio_amp_13_c0_1-0-0] 32x32x1x7
  __audio_decoder__[t-audio_amp_13_c0_1-0-1] 32
  __audio_decoder__[t-audio_amp_13_c1_0-0-0] 32x32x1x7
  __audio_decoder__[t-audio_amp_13_c1_0-0-1] 32
  __audio_decoder__[t-audio_amp_13_c1_1-0-0] 32x32x1x7
  __audio_decoder__[t-audio_amp_13_c1_1-0-1] 32
  __audio_decoder__[t-audio_amp_13_c2_0-0-0] 32x32x1x7
  __audio_decoder__[t-audio_amp_13_c2_0-0-1] 32
  __audio_decoder__[t-audio_amp_13_c2_1-0-0] 32x32x1x7
  __audio_decoder__[t-audio_amp_13_c2_1-0-1] 32
  __audio_decoder__[t-audio_amp_14_a0_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_14_a0_0_snake_alpha-0-0] 1x32x1x1
  __audio_decoder__[t-audio_amp_14_a0_0_snake_beta-0-0] 1x32x1x1
  __audio_decoder__[t-audio_amp_14_a0_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_14_a0_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_14_a0_1_snake_alpha-0-0] 1x32x1x1
  __audio_decoder__[t-audio_amp_14_a0_1_snake_beta-0-0] 1x32x1x1
  __audio_decoder__[t-audio_amp_14_a0_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_14_a1_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_14_a1_0_snake_alpha-0-0] 1x32x1x1
  __audio_decoder__[t-audio_amp_14_a1_0_snake_beta-0-0] 1x32x1x1
  __audio_decoder__[t-audio_amp_14_a1_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_14_a1_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_14_a1_1_snake_alpha-0-0] 1x32x1x1
  __audio_decoder__[t-audio_amp_14_a1_1_snake_beta-0-0] 1x32x1x1
  __audio_decoder__[t-audio_amp_14_a1_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_14_a2_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_14_a2_0_snake_alpha-0-0] 1x32x1x1
  __audio_decoder__[t-audio_amp_14_a2_0_snake_beta-0-0] 1x32x1x1
  __audio_decoder__[t-audio_amp_14_a2_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_14_a2_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_14_a2_1_snake_alpha-0-0] 1x32x1x1
  __audio_decoder__[t-audio_amp_14_a2_1_snake_beta-0-0] 1x32x1x1
  __audio_decoder__[t-audio_amp_14_a2_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_14_c0_0-0-0] 32x32x1x11
  __audio_decoder__[t-audio_amp_14_c0_0-0-1] 32
  __audio_decoder__[t-audio_amp_14_c0_1-0-0] 32x32x1x11
  __audio_decoder__[t-audio_amp_14_c0_1-0-1] 32
  __audio_decoder__[t-audio_amp_14_c1_0-0-0] 32x32x1x11
  __audio_decoder__[t-audio_amp_14_c1_0-0-1] 32
  __audio_decoder__[t-audio_amp_14_c1_1-0-0] 32x32x1x11
  __audio_decoder__[t-audio_amp_14_c1_1-0-1] 32
  __audio_decoder__[t-audio_amp_14_c2_0-0-0] 32x32x1x11
  __audio_decoder__[t-audio_amp_14_c2_0-0-1] 32
  __audio_decoder__[t-audio_amp_14_c2_1-0-0] 32x32x1x11
  __audio_decoder__[t-audio_amp_14_c2_1-0-1] 32
  __audio_decoder__[t-audio_amp_15_a0_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_15_a0_0_snake_alpha-0-0] 1x16x1x1
  __audio_decoder__[t-audio_amp_15_a0_0_snake_beta-0-0] 1x16x1x1
  __audio_decoder__[t-audio_amp_15_a0_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_15_a0_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_15_a0_1_snake_alpha-0-0] 1x16x1x1
  __audio_decoder__[t-audio_amp_15_a0_1_snake_beta-0-0] 1x16x1x1
  __audio_decoder__[t-audio_amp_15_a0_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_15_a1_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_15_a1_0_snake_alpha-0-0] 1x16x1x1
  __audio_decoder__[t-audio_amp_15_a1_0_snake_beta-0-0] 1x16x1x1
  __audio_decoder__[t-audio_amp_15_a1_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_15_a1_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_15_a1_1_snake_alpha-0-0] 1x16x1x1
  __audio_decoder__[t-audio_amp_15_a1_1_snake_beta-0-0] 1x16x1x1
  __audio_decoder__[t-audio_amp_15_a1_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_15_a2_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_15_a2_0_snake_alpha-0-0] 1x16x1x1
  __audio_decoder__[t-audio_amp_15_a2_0_snake_beta-0-0] 1x16x1x1
  __audio_decoder__[t-audio_amp_15_a2_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_15_a2_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_15_a2_1_snake_alpha-0-0] 1x16x1x1
  __audio_decoder__[t-audio_amp_15_a2_1_snake_beta-0-0] 1x16x1x1
  __audio_decoder__[t-audio_amp_15_a2_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_15_c0_0-0-0] 16x16x1x3
  __audio_decoder__[t-audio_amp_15_c0_0-0-1] 16
  __audio_decoder__[t-audio_amp_15_c0_1-0-0] 16x16x1x3
  __audio_decoder__[t-audio_amp_15_c0_1-0-1] 16
  __audio_decoder__[t-audio_amp_15_c1_0-0-0] 16x16x1x3
  __audio_decoder__[t-audio_amp_15_c1_0-0-1] 16
  __audio_decoder__[t-audio_amp_15_c1_1-0-0] 16x16x1x3
  __audio_decoder__[t-audio_amp_15_c1_1-0-1] 16
  __audio_decoder__[t-audio_amp_15_c2_0-0-0] 16x16x1x3
  __audio_decoder__[t-audio_amp_15_c2_0-0-1] 16
  __audio_decoder__[t-audio_amp_15_c2_1-0-0] 16x16x1x3
  __audio_decoder__[t-audio_amp_15_c2_1-0-1] 16
  __audio_decoder__[t-audio_amp_16_a0_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_16_a0_0_snake_alpha-0-0] 1x16x1x1
  __audio_decoder__[t-audio_amp_16_a0_0_snake_beta-0-0] 1x16x1x1
  __audio_decoder__[t-audio_amp_16_a0_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_16_a0_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_16_a0_1_snake_alpha-0-0] 1x16x1x1
  __audio_decoder__[t-audio_amp_16_a0_1_snake_beta-0-0] 1x16x1x1
  __audio_decoder__[t-audio_amp_16_a0_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_16_a1_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_16_a1_0_snake_alpha-0-0] 1x16x1x1
  __audio_decoder__[t-audio_amp_16_a1_0_snake_beta-0-0] 1x16x1x1
  __audio_decoder__[t-audio_amp_16_a1_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_16_a1_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_16_a1_1_snake_alpha-0-0] 1x16x1x1
  __audio_decoder__[t-audio_amp_16_a1_1_snake_beta-0-0] 1x16x1x1
  __audio_decoder__[t-audio_amp_16_a1_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_16_a2_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_16_a2_0_snake_alpha-0-0] 1x16x1x1
  __audio_decoder__[t-audio_amp_16_a2_0_snake_beta-0-0] 1x16x1x1
  __audio_decoder__[t-audio_amp_16_a2_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_16_a2_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_16_a2_1_snake_alpha-0-0] 1x16x1x1
  __audio_decoder__[t-audio_amp_16_a2_1_snake_beta-0-0] 1x16x1x1
  __audio_decoder__[t-audio_amp_16_a2_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_16_c0_0-0-0] 16x16x1x7
  __audio_decoder__[t-audio_amp_16_c0_0-0-1] 16
  __audio_decoder__[t-audio_amp_16_c0_1-0-0] 16x16x1x7
  __audio_decoder__[t-audio_amp_16_c0_1-0-1] 16
  __audio_decoder__[t-audio_amp_16_c1_0-0-0] 16x16x1x7
  __audio_decoder__[t-audio_amp_16_c1_0-0-1] 16
  __audio_decoder__[t-audio_amp_16_c1_1-0-0] 16x16x1x7
  __audio_decoder__[t-audio_amp_16_c1_1-0-1] 16
  __audio_decoder__[t-audio_amp_16_c2_0-0-0] 16x16x1x7
  __audio_decoder__[t-audio_amp_16_c2_0-0-1] 16
  __audio_decoder__[t-audio_amp_16_c2_1-0-0] 16x16x1x7
  __audio_decoder__[t-audio_amp_16_c2_1-0-1] 16
  __audio_decoder__[t-audio_amp_17_a0_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_17_a0_0_snake_alpha-0-0] 1x16x1x1
  __audio_decoder__[t-audio_amp_17_a0_0_snake_beta-0-0] 1x16x1x1
  __audio_decoder__[t-audio_amp_17_a0_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_17_a0_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_17_a0_1_snake_alpha-0-0] 1x16x1x1
  __audio_decoder__[t-audio_amp_17_a0_1_snake_beta-0-0] 1x16x1x1
  __audio_decoder__[t-audio_amp_17_a0_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_17_a1_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_17_a1_0_snake_alpha-0-0] 1x16x1x1
  __audio_decoder__[t-audio_amp_17_a1_0_snake_beta-0-0] 1x16x1x1
  __audio_decoder__[t-audio_amp_17_a1_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_17_a1_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_17_a1_1_snake_alpha-0-0] 1x16x1x1
  __audio_decoder__[t-audio_amp_17_a1_1_snake_beta-0-0] 1x16x1x1
  __audio_decoder__[t-audio_amp_17_a1_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_17_a2_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_17_a2_0_snake_alpha-0-0] 1x16x1x1
  __audio_decoder__[t-audio_amp_17_a2_0_snake_beta-0-0] 1x16x1x1
  __audio_decoder__[t-audio_amp_17_a2_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_17_a2_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_17_a2_1_snake_alpha-0-0] 1x16x1x1
  __audio_decoder__[t-audio_amp_17_a2_1_snake_beta-0-0] 1x16x1x1
  __audio_decoder__[t-audio_amp_17_a2_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_17_c0_0-0-0] 16x16x1x11
  __audio_decoder__[t-audio_amp_17_c0_0-0-1] 16
  __audio_decoder__[t-audio_amp_17_c0_1-0-0] 16x16x1x11
  __audio_decoder__[t-audio_amp_17_c0_1-0-1] 16
  __audio_decoder__[t-audio_amp_17_c1_0-0-0] 16x16x1x11
  __audio_decoder__[t-audio_amp_17_c1_0-0-1] 16
  __audio_decoder__[t-audio_amp_17_c1_1-0-0] 16x16x1x11
  __audio_decoder__[t-audio_amp_17_c1_1-0-1] 16
  __audio_decoder__[t-audio_amp_17_c2_0-0-0] 16x16x1x11
  __audio_decoder__[t-audio_amp_17_c2_0-0-1] 16
  __audio_decoder__[t-audio_amp_17_c2_1-0-0] 16x16x1x11
  __audio_decoder__[t-audio_amp_17_c2_1-0-1] 16
  __audio_decoder__[t-audio_amp_18_a0_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_18_a0_0_snake_alpha-0-0] 1x8x1x1
  __audio_decoder__[t-audio_amp_18_a0_0_snake_beta-0-0] 1x8x1x1
  __audio_decoder__[t-audio_amp_18_a0_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_18_a0_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_18_a0_1_snake_alpha-0-0] 1x8x1x1
  __audio_decoder__[t-audio_amp_18_a0_1_snake_beta-0-0] 1x8x1x1
  __audio_decoder__[t-audio_amp_18_a0_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_18_a1_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_18_a1_0_snake_alpha-0-0] 1x8x1x1
  __audio_decoder__[t-audio_amp_18_a1_0_snake_beta-0-0] 1x8x1x1
  __audio_decoder__[t-audio_amp_18_a1_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_18_a1_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_18_a1_1_snake_alpha-0-0] 1x8x1x1
  __audio_decoder__[t-audio_amp_18_a1_1_snake_beta-0-0] 1x8x1x1
  __audio_decoder__[t-audio_amp_18_a1_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_18_a2_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_18_a2_0_snake_alpha-0-0] 1x8x1x1
  __audio_decoder__[t-audio_amp_18_a2_0_snake_beta-0-0] 1x8x1x1
  __audio_decoder__[t-audio_amp_18_a2_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_18_a2_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_18_a2_1_snake_alpha-0-0] 1x8x1x1
  __audio_decoder__[t-audio_amp_18_a2_1_snake_beta-0-0] 1x8x1x1
  __audio_decoder__[t-audio_amp_18_a2_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_18_c0_0-0-0] 8x8x1x3
  __audio_decoder__[t-audio_amp_18_c0_0-0-1] 8
  __audio_decoder__[t-audio_amp_18_c0_1-0-0] 8x8x1x3
  __audio_decoder__[t-audio_amp_18_c0_1-0-1] 8
  __audio_decoder__[t-audio_amp_18_c1_0-0-0] 8x8x1x3
  __audio_decoder__[t-audio_amp_18_c1_0-0-1] 8
  __audio_decoder__[t-audio_amp_18_c1_1-0-0] 8x8x1x3
  __audio_decoder__[t-audio_amp_18_c1_1-0-1] 8
  __audio_decoder__[t-audio_amp_18_c2_0-0-0] 8x8x1x3
  __audio_decoder__[t-audio_amp_18_c2_0-0-1] 8
  __audio_decoder__[t-audio_amp_18_c2_1-0-0] 8x8x1x3
  __audio_decoder__[t-audio_amp_18_c2_1-0-1] 8
  __audio_decoder__[t-audio_amp_19_a0_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_19_a0_0_snake_alpha-0-0] 1x8x1x1
  __audio_decoder__[t-audio_amp_19_a0_0_snake_beta-0-0] 1x8x1x1
  __audio_decoder__[t-audio_amp_19_a0_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_19_a0_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_19_a0_1_snake_alpha-0-0] 1x8x1x1
  __audio_decoder__[t-audio_amp_19_a0_1_snake_beta-0-0] 1x8x1x1
  __audio_decoder__[t-audio_amp_19_a0_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_19_a1_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_19_a1_0_snake_alpha-0-0] 1x8x1x1
  __audio_decoder__[t-audio_amp_19_a1_0_snake_beta-0-0] 1x8x1x1
  __audio_decoder__[t-audio_amp_19_a1_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_19_a1_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_19_a1_1_snake_alpha-0-0] 1x8x1x1
  __audio_decoder__[t-audio_amp_19_a1_1_snake_beta-0-0] 1x8x1x1
  __audio_decoder__[t-audio_amp_19_a1_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_19_a2_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_19_a2_0_snake_alpha-0-0] 1x8x1x1
  __audio_decoder__[t-audio_amp_19_a2_0_snake_beta-0-0] 1x8x1x1
  __audio_decoder__[t-audio_amp_19_a2_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_19_a2_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_19_a2_1_snake_alpha-0-0] 1x8x1x1
  __audio_decoder__[t-audio_amp_19_a2_1_snake_beta-0-0] 1x8x1x1
  __audio_decoder__[t-audio_amp_19_a2_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_19_c0_0-0-0] 8x8x1x7
  __audio_decoder__[t-audio_amp_19_c0_0-0-1] 8
  __audio_decoder__[t-audio_amp_19_c0_1-0-0] 8x8x1x7
  __audio_decoder__[t-audio_amp_19_c0_1-0-1] 8
  __audio_decoder__[t-audio_amp_19_c1_0-0-0] 8x8x1x7
  __audio_decoder__[t-audio_amp_19_c1_0-0-1] 8
  __audio_decoder__[t-audio_amp_19_c1_1-0-0] 8x8x1x7
  __audio_decoder__[t-audio_amp_19_c1_1-0-1] 8
  __audio_decoder__[t-audio_amp_19_c2_0-0-0] 8x8x1x7
  __audio_decoder__[t-audio_amp_19_c2_0-0-1] 8
  __audio_decoder__[t-audio_amp_19_c2_1-0-0] 8x8x1x7
  __audio_decoder__[t-audio_amp_19_c2_1-0-1] 8
  __audio_decoder__[t-audio_amp_1_a0_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_1_a0_0_snake_alpha-0-0] 1x512x1x1
  __audio_decoder__[t-audio_amp_1_a0_0_snake_beta-0-0] 1x512x1x1
  __audio_decoder__[t-audio_amp_1_a0_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_1_a0_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_1_a0_1_snake_alpha-0-0] 1x512x1x1
  __audio_decoder__[t-audio_amp_1_a0_1_snake_beta-0-0] 1x512x1x1
  __audio_decoder__[t-audio_amp_1_a0_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_1_a1_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_1_a1_0_snake_alpha-0-0] 1x512x1x1
  __audio_decoder__[t-audio_amp_1_a1_0_snake_beta-0-0] 1x512x1x1
  __audio_decoder__[t-audio_amp_1_a1_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_1_a1_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_1_a1_1_snake_alpha-0-0] 1x512x1x1
  __audio_decoder__[t-audio_amp_1_a1_1_snake_beta-0-0] 1x512x1x1
  __audio_decoder__[t-audio_amp_1_a1_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_1_a2_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_1_a2_0_snake_alpha-0-0] 1x512x1x1
  __audio_decoder__[t-audio_amp_1_a2_0_snake_beta-0-0] 1x512x1x1
  __audio_decoder__[t-audio_amp_1_a2_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_1_a2_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_1_a2_1_snake_alpha-0-0] 1x512x1x1
  __audio_decoder__[t-audio_amp_1_a2_1_snake_beta-0-0] 1x512x1x1
  __audio_decoder__[t-audio_amp_1_a2_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_1_c0_0-0-0] 512x512x1x7
  __audio_decoder__[t-audio_amp_1_c0_0-0-1] 512
  __audio_decoder__[t-audio_amp_1_c0_1-0-0] 512x512x1x7
  __audio_decoder__[t-audio_amp_1_c0_1-0-1] 512
  __audio_decoder__[t-audio_amp_1_c1_0-0-0] 512x512x1x7
  __audio_decoder__[t-audio_amp_1_c1_0-0-1] 512
  __audio_decoder__[t-audio_amp_1_c1_1-0-0] 512x512x1x7
  __audio_decoder__[t-audio_amp_1_c1_1-0-1] 512
  __audio_decoder__[t-audio_amp_1_c2_0-0-0] 512x512x1x7
  __audio_decoder__[t-audio_amp_1_c2_0-0-1] 512
  __audio_decoder__[t-audio_amp_1_c2_1-0-0] 512x512x1x7
  __audio_decoder__[t-audio_amp_1_c2_1-0-1] 512
  __audio_decoder__[t-audio_amp_20_a0_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_20_a0_0_snake_alpha-0-0] 1x8x1x1
  __audio_decoder__[t-audio_amp_20_a0_0_snake_beta-0-0] 1x8x1x1
  __audio_decoder__[t-audio_amp_20_a0_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_20_a0_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_20_a0_1_snake_alpha-0-0] 1x8x1x1
  __audio_decoder__[t-audio_amp_20_a0_1_snake_beta-0-0] 1x8x1x1
  __audio_decoder__[t-audio_amp_20_a0_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_20_a1_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_20_a1_0_snake_alpha-0-0] 1x8x1x1
  __audio_decoder__[t-audio_amp_20_a1_0_snake_beta-0-0] 1x8x1x1
  __audio_decoder__[t-audio_amp_20_a1_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_20_a1_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_20_a1_1_snake_alpha-0-0] 1x8x1x1
  __audio_decoder__[t-audio_amp_20_a1_1_snake_beta-0-0] 1x8x1x1
  __audio_decoder__[t-audio_amp_20_a1_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_20_a2_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_20_a2_0_snake_alpha-0-0] 1x8x1x1
  __audio_decoder__[t-audio_amp_20_a2_0_snake_beta-0-0] 1x8x1x1
  __audio_decoder__[t-audio_amp_20_a2_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_20_a2_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_20_a2_1_snake_alpha-0-0] 1x8x1x1
  __audio_decoder__[t-audio_amp_20_a2_1_snake_beta-0-0] 1x8x1x1
  __audio_decoder__[t-audio_amp_20_a2_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_20_c0_0-0-0] 8x8x1x11
  __audio_decoder__[t-audio_amp_20_c0_0-0-1] 8
  __audio_decoder__[t-audio_amp_20_c0_1-0-0] 8x8x1x11
  __audio_decoder__[t-audio_amp_20_c0_1-0-1] 8
  __audio_decoder__[t-audio_amp_20_c1_0-0-0] 8x8x1x11
  __audio_decoder__[t-audio_amp_20_c1_0-0-1] 8
  __audio_decoder__[t-audio_amp_20_c1_1-0-0] 8x8x1x11
  __audio_decoder__[t-audio_amp_20_c1_1-0-1] 8
  __audio_decoder__[t-audio_amp_20_c2_0-0-0] 8x8x1x11
  __audio_decoder__[t-audio_amp_20_c2_0-0-1] 8
  __audio_decoder__[t-audio_amp_20_c2_1-0-0] 8x8x1x11
  __audio_decoder__[t-audio_amp_20_c2_1-0-1] 8
  __audio_decoder__[t-audio_amp_2_a0_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_2_a0_0_snake_alpha-0-0] 1x512x1x1
  __audio_decoder__[t-audio_amp_2_a0_0_snake_beta-0-0] 1x512x1x1
  __audio_decoder__[t-audio_amp_2_a0_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_2_a0_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_2_a0_1_snake_alpha-0-0] 1x512x1x1
  __audio_decoder__[t-audio_amp_2_a0_1_snake_beta-0-0] 1x512x1x1
  __audio_decoder__[t-audio_amp_2_a0_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_2_a1_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_2_a1_0_snake_alpha-0-0] 1x512x1x1
  __audio_decoder__[t-audio_amp_2_a1_0_snake_beta-0-0] 1x512x1x1
  __audio_decoder__[t-audio_amp_2_a1_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_2_a1_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_2_a1_1_snake_alpha-0-0] 1x512x1x1
  __audio_decoder__[t-audio_amp_2_a1_1_snake_beta-0-0] 1x512x1x1
  __audio_decoder__[t-audio_amp_2_a1_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_2_a2_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_2_a2_0_snake_alpha-0-0] 1x512x1x1
  __audio_decoder__[t-audio_amp_2_a2_0_snake_beta-0-0] 1x512x1x1
  __audio_decoder__[t-audio_amp_2_a2_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_2_a2_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_2_a2_1_snake_alpha-0-0] 1x512x1x1
  __audio_decoder__[t-audio_amp_2_a2_1_snake_beta-0-0] 1x512x1x1
  __audio_decoder__[t-audio_amp_2_a2_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_2_c0_0-0-0] 512x512x1x11
  __audio_decoder__[t-audio_amp_2_c0_0-0-1] 512
  __audio_decoder__[t-audio_amp_2_c0_1-0-0] 512x512x1x11
  __audio_decoder__[t-audio_amp_2_c0_1-0-1] 512
  __audio_decoder__[t-audio_amp_2_c1_0-0-0] 512x512x1x11
  __audio_decoder__[t-audio_amp_2_c1_0-0-1] 512
  __audio_decoder__[t-audio_amp_2_c1_1-0-0] 512x512x1x11
  __audio_decoder__[t-audio_amp_2_c1_1-0-1] 512
  __audio_decoder__[t-audio_amp_2_c2_0-0-0] 512x512x1x11
  __audio_decoder__[t-audio_amp_2_c2_0-0-1] 512
  __audio_decoder__[t-audio_amp_2_c2_1-0-0] 512x512x1x11
  __audio_decoder__[t-audio_amp_2_c2_1-0-1] 512
  __audio_decoder__[t-audio_amp_3_a0_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_3_a0_0_snake_alpha-0-0] 1x256x1x1
  __audio_decoder__[t-audio_amp_3_a0_0_snake_beta-0-0] 1x256x1x1
  __audio_decoder__[t-audio_amp_3_a0_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_3_a0_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_3_a0_1_snake_alpha-0-0] 1x256x1x1
  __audio_decoder__[t-audio_amp_3_a0_1_snake_beta-0-0] 1x256x1x1
  __audio_decoder__[t-audio_amp_3_a0_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_3_a1_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_3_a1_0_snake_alpha-0-0] 1x256x1x1
  __audio_decoder__[t-audio_amp_3_a1_0_snake_beta-0-0] 1x256x1x1
  __audio_decoder__[t-audio_amp_3_a1_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_3_a1_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_3_a1_1_snake_alpha-0-0] 1x256x1x1
  __audio_decoder__[t-audio_amp_3_a1_1_snake_beta-0-0] 1x256x1x1
  __audio_decoder__[t-audio_amp_3_a1_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_3_a2_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_3_a2_0_snake_alpha-0-0] 1x256x1x1
  __audio_decoder__[t-audio_amp_3_a2_0_snake_beta-0-0] 1x256x1x1
  __audio_decoder__[t-audio_amp_3_a2_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_3_a2_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_3_a2_1_snake_alpha-0-0] 1x256x1x1
  __audio_decoder__[t-audio_amp_3_a2_1_snake_beta-0-0] 1x256x1x1
  __audio_decoder__[t-audio_amp_3_a2_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_3_c0_0-0-0] 256x256x1x3
  __audio_decoder__[t-audio_amp_3_c0_0-0-1] 256
  __audio_decoder__[t-audio_amp_3_c0_1-0-0] 256x256x1x3
  __audio_decoder__[t-audio_amp_3_c0_1-0-1] 256
  __audio_decoder__[t-audio_amp_3_c1_0-0-0] 256x256x1x3
  __audio_decoder__[t-audio_amp_3_c1_0-0-1] 256
  __audio_decoder__[t-audio_amp_3_c1_1-0-0] 256x256x1x3
  __audio_decoder__[t-audio_amp_3_c1_1-0-1] 256
  __audio_decoder__[t-audio_amp_3_c2_0-0-0] 256x256x1x3
  __audio_decoder__[t-audio_amp_3_c2_0-0-1] 256
  __audio_decoder__[t-audio_amp_3_c2_1-0-0] 256x256x1x3
  __audio_decoder__[t-audio_amp_3_c2_1-0-1] 256
  __audio_decoder__[t-audio_amp_4_a0_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_4_a0_0_snake_alpha-0-0] 1x256x1x1
  __audio_decoder__[t-audio_amp_4_a0_0_snake_beta-0-0] 1x256x1x1
  __audio_decoder__[t-audio_amp_4_a0_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_4_a0_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_4_a0_1_snake_alpha-0-0] 1x256x1x1
  __audio_decoder__[t-audio_amp_4_a0_1_snake_beta-0-0] 1x256x1x1
  __audio_decoder__[t-audio_amp_4_a0_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_4_a1_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_4_a1_0_snake_alpha-0-0] 1x256x1x1
  __audio_decoder__[t-audio_amp_4_a1_0_snake_beta-0-0] 1x256x1x1
  __audio_decoder__[t-audio_amp_4_a1_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_4_a1_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_4_a1_1_snake_alpha-0-0] 1x256x1x1
  __audio_decoder__[t-audio_amp_4_a1_1_snake_beta-0-0] 1x256x1x1
  __audio_decoder__[t-audio_amp_4_a1_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_4_a2_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_4_a2_0_snake_alpha-0-0] 1x256x1x1
  __audio_decoder__[t-audio_amp_4_a2_0_snake_beta-0-0] 1x256x1x1
  __audio_decoder__[t-audio_amp_4_a2_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_4_a2_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_4_a2_1_snake_alpha-0-0] 1x256x1x1
  __audio_decoder__[t-audio_amp_4_a2_1_snake_beta-0-0] 1x256x1x1
  __audio_decoder__[t-audio_amp_4_a2_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_4_c0_0-0-0] 256x256x1x7
  __audio_decoder__[t-audio_amp_4_c0_0-0-1] 256
  __audio_decoder__[t-audio_amp_4_c0_1-0-0] 256x256x1x7
  __audio_decoder__[t-audio_amp_4_c0_1-0-1] 256
  __audio_decoder__[t-audio_amp_4_c1_0-0-0] 256x256x1x7
  __audio_decoder__[t-audio_amp_4_c1_0-0-1] 256
  __audio_decoder__[t-audio_amp_4_c1_1-0-0] 256x256x1x7
  __audio_decoder__[t-audio_amp_4_c1_1-0-1] 256
  __audio_decoder__[t-audio_amp_4_c2_0-0-0] 256x256x1x7
  __audio_decoder__[t-audio_amp_4_c2_0-0-1] 256
  __audio_decoder__[t-audio_amp_4_c2_1-0-0] 256x256x1x7
  __audio_decoder__[t-audio_amp_4_c2_1-0-1] 256
  __audio_decoder__[t-audio_amp_5_a0_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_5_a0_0_snake_alpha-0-0] 1x256x1x1
  __audio_decoder__[t-audio_amp_5_a0_0_snake_beta-0-0] 1x256x1x1
  __audio_decoder__[t-audio_amp_5_a0_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_5_a0_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_5_a0_1_snake_alpha-0-0] 1x256x1x1
  __audio_decoder__[t-audio_amp_5_a0_1_snake_beta-0-0] 1x256x1x1
  __audio_decoder__[t-audio_amp_5_a0_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_5_a1_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_5_a1_0_snake_alpha-0-0] 1x256x1x1
  __audio_decoder__[t-audio_amp_5_a1_0_snake_beta-0-0] 1x256x1x1
  __audio_decoder__[t-audio_amp_5_a1_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_5_a1_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_5_a1_1_snake_alpha-0-0] 1x256x1x1
  __audio_decoder__[t-audio_amp_5_a1_1_snake_beta-0-0] 1x256x1x1
  __audio_decoder__[t-audio_amp_5_a1_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_5_a2_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_5_a2_0_snake_alpha-0-0] 1x256x1x1
  __audio_decoder__[t-audio_amp_5_a2_0_snake_beta-0-0] 1x256x1x1
  __audio_decoder__[t-audio_amp_5_a2_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_5_a2_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_5_a2_1_snake_alpha-0-0] 1x256x1x1
  __audio_decoder__[t-audio_amp_5_a2_1_snake_beta-0-0] 1x256x1x1
  __audio_decoder__[t-audio_amp_5_a2_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_5_c0_0-0-0] 256x256x1x11
  __audio_decoder__[t-audio_amp_5_c0_0-0-1] 256
  __audio_decoder__[t-audio_amp_5_c0_1-0-0] 256x256x1x11
  __audio_decoder__[t-audio_amp_5_c0_1-0-1] 256
  __audio_decoder__[t-audio_amp_5_c1_0-0-0] 256x256x1x11
  __audio_decoder__[t-audio_amp_5_c1_0-0-1] 256
  __audio_decoder__[t-audio_amp_5_c1_1-0-0] 256x256x1x11
  __audio_decoder__[t-audio_amp_5_c1_1-0-1] 256
  __audio_decoder__[t-audio_amp_5_c2_0-0-0] 256x256x1x11
  __audio_decoder__[t-audio_amp_5_c2_0-0-1] 256
  __audio_decoder__[t-audio_amp_5_c2_1-0-0] 256x256x1x11
  __audio_decoder__[t-audio_amp_5_c2_1-0-1] 256
  __audio_decoder__[t-audio_amp_6_a0_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_6_a0_0_snake_alpha-0-0] 1x128x1x1
  __audio_decoder__[t-audio_amp_6_a0_0_snake_beta-0-0] 1x128x1x1
  __audio_decoder__[t-audio_amp_6_a0_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_6_a0_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_6_a0_1_snake_alpha-0-0] 1x128x1x1
  __audio_decoder__[t-audio_amp_6_a0_1_snake_beta-0-0] 1x128x1x1
  __audio_decoder__[t-audio_amp_6_a0_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_6_a1_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_6_a1_0_snake_alpha-0-0] 1x128x1x1
  __audio_decoder__[t-audio_amp_6_a1_0_snake_beta-0-0] 1x128x1x1
  __audio_decoder__[t-audio_amp_6_a1_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_6_a1_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_6_a1_1_snake_alpha-0-0] 1x128x1x1
  __audio_decoder__[t-audio_amp_6_a1_1_snake_beta-0-0] 1x128x1x1
  __audio_decoder__[t-audio_amp_6_a1_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_6_a2_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_6_a2_0_snake_alpha-0-0] 1x128x1x1
  __audio_decoder__[t-audio_amp_6_a2_0_snake_beta-0-0] 1x128x1x1
  __audio_decoder__[t-audio_amp_6_a2_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_6_a2_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_6_a2_1_snake_alpha-0-0] 1x128x1x1
  __audio_decoder__[t-audio_amp_6_a2_1_snake_beta-0-0] 1x128x1x1
  __audio_decoder__[t-audio_amp_6_a2_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_6_c0_0-0-0] 128x128x1x3
  __audio_decoder__[t-audio_amp_6_c0_0-0-1] 128
  __audio_decoder__[t-audio_amp_6_c0_1-0-0] 128x128x1x3
  __audio_decoder__[t-audio_amp_6_c0_1-0-1] 128
  __audio_decoder__[t-audio_amp_6_c1_0-0-0] 128x128x1x3
  __audio_decoder__[t-audio_amp_6_c1_0-0-1] 128
  __audio_decoder__[t-audio_amp_6_c1_1-0-0] 128x128x1x3
  __audio_decoder__[t-audio_amp_6_c1_1-0-1] 128
  __audio_decoder__[t-audio_amp_6_c2_0-0-0] 128x128x1x3
  __audio_decoder__[t-audio_amp_6_c2_0-0-1] 128
  __audio_decoder__[t-audio_amp_6_c2_1-0-0] 128x128x1x3
  __audio_decoder__[t-audio_amp_6_c2_1-0-1] 128
  __audio_decoder__[t-audio_amp_7_a0_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_7_a0_0_snake_alpha-0-0] 1x128x1x1
  __audio_decoder__[t-audio_amp_7_a0_0_snake_beta-0-0] 1x128x1x1
  __audio_decoder__[t-audio_amp_7_a0_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_7_a0_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_7_a0_1_snake_alpha-0-0] 1x128x1x1
  __audio_decoder__[t-audio_amp_7_a0_1_snake_beta-0-0] 1x128x1x1
  __audio_decoder__[t-audio_amp_7_a0_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_7_a1_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_7_a1_0_snake_alpha-0-0] 1x128x1x1
  __audio_decoder__[t-audio_amp_7_a1_0_snake_beta-0-0] 1x128x1x1
  __audio_decoder__[t-audio_amp_7_a1_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_7_a1_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_7_a1_1_snake_alpha-0-0] 1x128x1x1
  __audio_decoder__[t-audio_amp_7_a1_1_snake_beta-0-0] 1x128x1x1
  __audio_decoder__[t-audio_amp_7_a1_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_7_a2_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_7_a2_0_snake_alpha-0-0] 1x128x1x1
  __audio_decoder__[t-audio_amp_7_a2_0_snake_beta-0-0] 1x128x1x1
  __audio_decoder__[t-audio_amp_7_a2_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_7_a2_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_7_a2_1_snake_alpha-0-0] 1x128x1x1
  __audio_decoder__[t-audio_amp_7_a2_1_snake_beta-0-0] 1x128x1x1
  __audio_decoder__[t-audio_amp_7_a2_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_7_c0_0-0-0] 128x128x1x7
  __audio_decoder__[t-audio_amp_7_c0_0-0-1] 128
  __audio_decoder__[t-audio_amp_7_c0_1-0-0] 128x128x1x7
  __audio_decoder__[t-audio_amp_7_c0_1-0-1] 128
  __audio_decoder__[t-audio_amp_7_c1_0-0-0] 128x128x1x7
  __audio_decoder__[t-audio_amp_7_c1_0-0-1] 128
  __audio_decoder__[t-audio_amp_7_c1_1-0-0] 128x128x1x7
  __audio_decoder__[t-audio_amp_7_c1_1-0-1] 128
  __audio_decoder__[t-audio_amp_7_c2_0-0-0] 128x128x1x7
  __audio_decoder__[t-audio_amp_7_c2_0-0-1] 128
  __audio_decoder__[t-audio_amp_7_c2_1-0-0] 128x128x1x7
  __audio_decoder__[t-audio_amp_7_c2_1-0-1] 128
  __audio_decoder__[t-audio_amp_8_a0_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_8_a0_0_snake_alpha-0-0] 1x128x1x1
  __audio_decoder__[t-audio_amp_8_a0_0_snake_beta-0-0] 1x128x1x1
  __audio_decoder__[t-audio_amp_8_a0_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_8_a0_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_8_a0_1_snake_alpha-0-0] 1x128x1x1
  __audio_decoder__[t-audio_amp_8_a0_1_snake_beta-0-0] 1x128x1x1
  __audio_decoder__[t-audio_amp_8_a0_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_8_a1_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_8_a1_0_snake_alpha-0-0] 1x128x1x1
  __audio_decoder__[t-audio_amp_8_a1_0_snake_beta-0-0] 1x128x1x1
  __audio_decoder__[t-audio_amp_8_a1_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_8_a1_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_8_a1_1_snake_alpha-0-0] 1x128x1x1
  __audio_decoder__[t-audio_amp_8_a1_1_snake_beta-0-0] 1x128x1x1
  __audio_decoder__[t-audio_amp_8_a1_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_8_a2_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_8_a2_0_snake_alpha-0-0] 1x128x1x1
  __audio_decoder__[t-audio_amp_8_a2_0_snake_beta-0-0] 1x128x1x1
  __audio_decoder__[t-audio_amp_8_a2_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_8_a2_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_8_a2_1_snake_alpha-0-0] 1x128x1x1
  __audio_decoder__[t-audio_amp_8_a2_1_snake_beta-0-0] 1x128x1x1
  __audio_decoder__[t-audio_amp_8_a2_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_8_c0_0-0-0] 128x128x1x11
  __audio_decoder__[t-audio_amp_8_c0_0-0-1] 128
  __audio_decoder__[t-audio_amp_8_c0_1-0-0] 128x128x1x11
  __audio_decoder__[t-audio_amp_8_c0_1-0-1] 128
  __audio_decoder__[t-audio_amp_8_c1_0-0-0] 128x128x1x11
  __audio_decoder__[t-audio_amp_8_c1_0-0-1] 128
  __audio_decoder__[t-audio_amp_8_c1_1-0-0] 128x128x1x11
  __audio_decoder__[t-audio_amp_8_c1_1-0-1] 128
  __audio_decoder__[t-audio_amp_8_c2_0-0-0] 128x128x1x11
  __audio_decoder__[t-audio_amp_8_c2_0-0-1] 128
  __audio_decoder__[t-audio_amp_8_c2_1-0-0] 128x128x1x11
  __audio_decoder__[t-audio_amp_8_c2_1-0-1] 128
  __audio_decoder__[t-audio_amp_9_a0_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_9_a0_0_snake_alpha-0-0] 1x64x1x1
  __audio_decoder__[t-audio_amp_9_a0_0_snake_beta-0-0] 1x64x1x1
  __audio_decoder__[t-audio_amp_9_a0_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_9_a0_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_9_a0_1_snake_alpha-0-0] 1x64x1x1
  __audio_decoder__[t-audio_amp_9_a0_1_snake_beta-0-0] 1x64x1x1
  __audio_decoder__[t-audio_amp_9_a0_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_9_a1_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_9_a1_0_snake_alpha-0-0] 1x64x1x1
  __audio_decoder__[t-audio_amp_9_a1_0_snake_beta-0-0] 1x64x1x1
  __audio_decoder__[t-audio_amp_9_a1_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_9_a1_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_9_a1_1_snake_alpha-0-0] 1x64x1x1
  __audio_decoder__[t-audio_amp_9_a1_1_snake_beta-0-0] 1x64x1x1
  __audio_decoder__[t-audio_amp_9_a1_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_9_a2_0_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_9_a2_0_snake_alpha-0-0] 1x64x1x1
  __audio_decoder__[t-audio_amp_9_a2_0_snake_beta-0-0] 1x64x1x1
  __audio_decoder__[t-audio_amp_9_a2_0_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_9_a2_1_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_9_a2_1_snake_alpha-0-0] 1x64x1x1
  __audio_decoder__[t-audio_amp_9_a2_1_snake_beta-0-0] 1x64x1x1
  __audio_decoder__[t-audio_amp_9_a2_1_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_amp_9_c0_0-0-0] 64x64x1x3
  __audio_decoder__[t-audio_amp_9_c0_0-0-1] 64
  __audio_decoder__[t-audio_amp_9_c0_1-0-0] 64x64x1x3
  __audio_decoder__[t-audio_amp_9_c0_1-0-1] 64
  __audio_decoder__[t-audio_amp_9_c1_0-0-0] 64x64x1x3
  __audio_decoder__[t-audio_amp_9_c1_0-0-1] 64
  __audio_decoder__[t-audio_amp_9_c1_1-0-0] 64x64x1x3
  __audio_decoder__[t-audio_amp_9_c1_1-0-1] 64
  __audio_decoder__[t-audio_amp_9_c2_0-0-0] 64x64x1x3
  __audio_decoder__[t-audio_amp_9_c2_0-0-1] 64
  __audio_decoder__[t-audio_amp_9_c2_1-0-0] 64x64x1x3
  __audio_decoder__[t-audio_amp_9_c2_1-0-1] 64
  __audio_decoder__[t-audio_conv_post-0-0] 1x8x1x7
  __audio_decoder__[t-audio_conv_pre-0-0] 1024x2048x1x7
  __audio_decoder__[t-audio_conv_pre-0-1] 1024
  __audio_decoder__[t-audio_post_downsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_post_snake_alpha-0-0] 1x8x1x1
  __audio_decoder__[t-audio_post_snake_beta-0-0] 1x8x1x1
  __audio_decoder__[t-audio_post_upsample-0-0] 1x1x1x12
  __audio_decoder__[t-audio_up_0-0-0] 1024x512x1x9
  __audio_decoder__[t-audio_up_0-0-1] 512
  __audio_decoder__[t-audio_up_1-0-0] 512x256x1x9
  __audio_decoder__[t-audio_up_1-0-1] 256
  __audio_decoder__[t-audio_up_2-0-0] 256x128x1x4
  __audio_decoder__[t-audio_up_2-0-1] 128
  __audio_decoder__[t-audio_up_3-0-0] 128x64x1x4
  __audio_decoder__[t-audio_up_3-0-1] 64
  __audio_decoder__[t-audio_up_4-0-0] 64x32x1x4
  __audio_decoder__[t-audio_up_4-0-1] 32
  __audio_decoder__[t-audio_up_5-0-0] 32x16x1x4
  __audio_decoder__[t-audio_up_5-0-1] 16
  __audio_decoder__[t-audio_up_6-0-0] 16x8x1x4
  __audio_decoder__[t-audio_up_6-0-1] 8
  __audio_decoder__[t-dec_in_proj-0-0] 2048x32x1x1
  __audio_decoder__[t-dec_in_proj-0-1] 2048
  """
}
