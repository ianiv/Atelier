@testable import Atelier
import Foundation
@preconcurrency import NNC
import Testing

/// Kandinsky ImageSR 2.0's tables, tiling and resize against the reference
/// (github.com/kandinskylab/kandinsky-image-sr: pipeline.py, tiling.py; the bundle's configs at
/// the pinned commit). The fixtures were printed by PyTorch 2.15 running the reference's own
/// functions (`tile_positions`, `boundary_aware_window`, `F.interpolate(mode="bicubic",
/// align_corners=False)`).
struct KandinskyImageSRTests {
  // MARK: - Timesteps and creativity

  @Test func bakedTimesteps() {
    let t = KandinskyImageSRConfig.timesteps
    #expect(t.count == 26)
    #expect(t == t.sorted())
    #expect(Set(t).count == 26)
    #expect(t.first == 0.005 && t.last == 0.38)
  }

  @Test func creativityDefaults() {
    #expect(KandinskyImageSRConfig.timestep(scale: 1) == 0.05)
    #expect(KandinskyImageSRConfig.timestep(scale: 2) == 0.15)
    #expect(KandinskyImageSRConfig.timestep(scale: 4) == 0.244)
    #expect(KandinskyImageSRConfig.timestep(scale: 2, creativity: 4) == 0.15)
    #expect(KandinskyImageSRConfig.timestep(scale: 1, creativity: 0) == 0.005)
    #expect(KandinskyImageSRConfig.timestep(scale: 4, creativity: 8) == 0.38)
    // The recalibrated 1× row, not SOURCE.json's legacy one (whose level 8 is 0.10).
    #expect(KandinskyImageSRConfig.timestep(scale: 1, creativity: 8) == 0.118)
  }

  @Test func creativityRejectsWhatItDoesntHave() {
    #expect(KandinskyImageSRConfig.timestep(scale: 3) == nil)
    #expect(KandinskyImageSRConfig.timestep(scale: 0) == nil)
    #expect(KandinskyImageSRConfig.timestep(scale: 2, creativity: -1) == nil)
    #expect(KandinskyImageSRConfig.timestep(scale: 2, creativity: 9) == nil)
  }

  @Test func everyCreativityLevelIsBaked() {
    #expect(KandinskyImageSRConfig.scales == [1, 2, 4])
    for scale in KandinskyImageSRConfig.scales {
      let row = KandinskyImageSRConfig.creativityTimesteps[scale] ?? []
      #expect(row.count == 9)
      #expect(row == row.sorted())
      for level in KandinskyImageSRConfig.creativityLevels {
        let timestep = KandinskyImageSRConfig.timestep(scale: scale, creativity: level)
        #expect(timestep.flatMap(KandinskyImageSRConfig.timestepIndex) != nil, "×\(scale) level \(level)")
      }
    }
  }

  @Test func timestepIndex() {
    #expect(KandinskyImageSRConfig.timestepIndex(0.005) == 0)
    #expect(KandinskyImageSRConfig.timestepIndex(0.15) == 12)
    #expect(KandinskyImageSRConfig.timestepIndex(0.244) == 19)
    #expect(KandinskyImageSRConfig.timestepIndex(0.38) == 25)
    // Within 1e-6, as the reference's lookup; anything else isn't baked.
    #expect(KandinskyImageSRConfig.timestepIndex(0.15 + 5e-7) == 12)
    #expect(KandinskyImageSRConfig.timestepIndex(0.151) == nil)
    #expect(KandinskyImageSRConfig.timestepIndex(0) == nil)
    #expect(KandinskyImageSRConfig.timestepIndex(.nan) == nil)
  }

  @Test func networkShape() {
    #expect(KandinskyImageSRConfig.ropeAxes.reduce(0, +) == KandinskyImageSRConfig.headDimension)
    #expect(KandinskyImageSRConfig.heads * KandinskyImageSRConfig.headDimension == KandinskyImageSRConfig.hidden)
    #expect(KandinskyImageSRConfig.tokens == 4096)
    #expect(KandinskyImageSRConfig.latentSize * 8 == KandinskyImageSRConfig.tileSize)
    #expect(KandinskyImageSRConfig.rmsNormEpsilon == 1.1920929e-7)
  }

  /// RoPE against the harness's table (dumps/common.safetensors, `Kandinsky5RoPE3D` on the
  /// 64 × 64 grid): token 327 is row 5, column 7; pairs 0–15 are time, 16–39 rows, 40–63 columns,
  /// each axis's frequencies over its own half-width.
  @Test func ropeTable() {
    let table = KandinskyDiT.ropeTable(axes: [32, 48, 48], positions: [(0, 5, 7), (0, 63, 63)])
    #expect(Array(table.shape) == [1, 2, 1, 128])
    let fixtures: [(token: Int, pair: Int, cos: Float, sin: Float)] = [
      (0, 0, 1, 0), (0, 15, 1, 0),
      (0, 16, 0.28366219997406006, -0.9589243531227112), (0, 17, -0.965127170085907, -0.2617815136909485),
      (0, 39, 0.9999997019767761, 0.0007338995346799493), (0, 40, 0.7539022564888, 0.6569865942001343),
      (0, 41, 0.056625109165906906, -0.9983955025672913), (0, 63, 0.999999463558197, 0.001027459162287414),
      (1, 16, 0.985896646976471, 0.1673557013273239), (1, 17, 0.48808765411376953, -0.8727946281433105),
      (1, 39, 0.999957263469696, 0.009247003123164177), (1, 63, 0.999957263469696, 0.009247003123164177),
    ]
    for fixture in fixtures {
      let cos = table[0, fixture.token, 0, fixture.pair * 2]
      let sin = table[0, fixture.token, 0, fixture.pair * 2 + 1]
      #expect(abs(cos - fixture.cos) < 1e-5 && abs(sin - fixture.sin) < 1e-5, "token \(fixture.token) pair \(fixture.pair)")
    }
    // `scale_factor` divides the angles (VSR halves rows and columns).
    let halved = KandinskyDiT.ropeTable(axes: [32, 48, 48], positions: [(0, 10, 14)], scale: [1, 2, 2])
    for pair in 16..<64 {
      #expect(abs(halved[0, 0, 0, pair * 2] - table[0, 0, 0, pair * 2]) < 1e-5)
    }
  }

  // MARK: - Tiling

  @Test func sourceTileAndStride() {
    #expect([1, 2, 4].map(KandinskyImageSRTiling.sourceTile) == [1024, 512, 256])
    #expect([1, 2, 4].map(KandinskyImageSRTiling.stride) == [768, 384, 192])
  }

  @Test func positions() {
    let p = KandinskyImageSRTiling.positions
    #expect(p(100, 32, 24) == [0, 24, 48, 68])
    #expect(p(1024, 1024, 768) == [0])
    #expect(p(1000, 1024, 768) == [0])
    #expect(p(1500, 1024, 768) == [0, 476])
    #expect(p(1792, 1024, 768) == [0, 768])
    #expect(p(2048, 512, 384) == [0, 384, 768, 1152, 1536])
    #expect(p(600, 256, 192) == [0, 192, 344])
    #expect(p(1000, 256, 192) == [0, 192, 384, 576, 744])
  }

  @Test func paddedAndOutputSizes() {
    #expect(KandinskyImageSRTiling.paddedSize(width: 300, height: 2000, scale: 1) == (1024, 2000))
    #expect(KandinskyImageSRTiling.paddedSize(width: 300, height: 200, scale: 4) == (300, 256))
    #expect(KandinskyImageSRTiling.paddedSize(width: 640, height: 480, scale: 2) == (640, 512))
    #expect(KandinskyImageSRTiling.outputSize(width: 300, height: 200, scale: 4) == (1200, 800))
    #expect(KandinskyImageSRTiling.outputSize(width: 333, height: 217, scale: 1) == (333, 217))
  }

  @Test func tiles() {
    // 640 × 480 at 2×: padded to 640 × 512; columns at 0 and 128, one row.
    let tiles = KandinskyImageSRTiling.tiles(width: 640, height: 480, scale: 2)
    #expect(tiles.map(\.left) == [0, 128])
    #expect(tiles.map(\.top) == [0, 0])
    #expect(tiles[0].isLeft && !tiles[0].isRight && tiles[0].isTop && tiles[0].isBottom)
    #expect(!tiles[1].isLeft && tiles[1].isRight)
    // Row by row.
    let grid = KandinskyImageSRTiling.tiles(width: 1500, height: 1792, scale: 1)
    #expect(grid.map { [$0.row, $0.column, $0.top, $0.left] } == [[0, 0, 0, 0], [0, 1, 0, 476], [1, 0, 768, 0], [1, 1, 768, 476]])
  }

  @Test func window() {
    let tile = KandinskyImageSRTiling.Tile(
      row: 0, column: 0, top: 0, left: 0, isTop: true, isBottom: false, isLeft: false, isRight: true)
    let window = KandinskyImageSRTiling.window(size: 8, for: tile)
    let expected: [Float] = [
      0.0, 0.1464466154575348, 0.5, 0.8535534143447876, 1.0, 1.0, 1.0, 1.0, 0.0, 0.1464466154575348, 0.5,
      0.8535534143447876, 1.0, 1.0, 1.0, 1.0, 0.0, 0.1464466154575348, 0.5, 0.8535534143447876, 1.0, 1.0,
      1.0, 1.0, 0.0, 0.1464466154575348, 0.5, 0.8535534143447876, 1.0, 1.0, 1.0, 1.0, 0.0,
      0.1464466154575348, 0.5, 0.8535534143447876, 1.0, 1.0, 1.0, 1.0, 0.0, 0.1249999925494194,
      0.426776647567749, 0.7285533547401428, 0.853553295135498, 0.853553295135498, 0.853553295135498,
      0.853553295135498, 0.0, 0.0732233077287674, 0.25, 0.4267767071723938, 0.5, 0.5, 0.5, 0.5, 0.0,
      0.021446593105793, 0.07322324812412262, 0.12499991059303284, 0.14644649624824524, 0.14644649624824524,
      0.14644649624824524, 0.14644649624824524,
    ]
    #expect(window.count == 64)
    for (a, b) in zip(window, expected) { #expect(abs(a - b) <= 1e-6) }
    let free = KandinskyImageSRTiling.window(size: 1024, leading: false, trailing: false)
    #expect(free[0] == 0 && free[512] == 1 && abs(free[256] - 0.5) <= 1e-6)
    #expect(abs(free[1] - 9.417533874511719e-06) <= 1e-7 && abs(free[1023] - free[1]) <= 1e-7)
    let edges = KandinskyImageSRTiling.window(size: 1024, leading: true, trailing: true)
    #expect(edges.allSatisfy { $0 == 1 })
  }

  // MARK: - PyTorch's bicubic

  private static let square: [Float] = [
    0.0, 0.25, 0.9, 1.0, 0.5, 0.1, 0.7, 0.3, 1.0, 0.0, 0.6, 0.8, 0.2, 0.4, 0.05, 0.95,
  ]

  private func expectClose(_ result: [Float], _ expected: [Float], tolerance: Float = 2e-6) {
    #expect(result.count == expected.count)
    let worst = zip(result, expected).map { abs($0 - $1) }.max() ?? .infinity
    #expect(worst <= tolerance, "worst difference \(worst)")
  }

  @Test func bicubicTaps() {
    // ×2: source positions i/2 − 0.25, so fractions alternate 0.75 and 0.25; the first output
    // reads pixel −1 (clamped to 0).
    let taps = KandinskyImageSRTiling.taps(input: 4, output: 8)
    #expect(taps[0].indices == SIMD4(0, 0, 0, 1))
    #expect(taps[1].indices == SIMD4(0, 0, 1, 2))
    #expect(taps[7].indices == SIMD4(2, 3, 3, 3))
    for tap in taps { #expect(abs(tap.weights.sum() - 1) <= 1e-6) }
    // A fraction of 0.25, exact in binary.
    #expect(taps[1].weights == SIMD4(-0.10546875, 0.87890625, 0.26171875, -0.03515625))
    // Same size: the identity.
    for (i, tap) in KandinskyImageSRTiling.taps(input: 5, output: 5).enumerated() {
      #expect(tap.weights == SIMD4(0, 1, 0, 0))
      #expect(tap.indices[1] == Int32(i))
    }
  }

  @Test func bicubicTwice() {
    let result = KandinskyImageSRTiling.bicubicTorch(
      Self.square, channels: 1, width: 4, height: 4, outputWidth: 8, outputHeight: 8)
    expectClose(result, Self.bicubic8)
  }

  @Test func bicubicFourTimes() {
    let result = KandinskyImageSRTiling.bicubicTorch(
      Self.square, channels: 1, width: 4, height: 4, outputWidth: 16, outputHeight: 16)
    expectClose(result, Self.bicubic16)
  }

  @Test func bicubicUnevenScalesAndChannels() {
    let ramp = (0..<15).map { Float($0) / 14 }
    let expected: [Float] = Self.bicubic3x5
    // Two planes: the second is the first plus one, which bicubic's weights (summing to 1) keep.
    let result = KandinskyImageSRTiling.bicubicTorch(
      ramp + ramp.map { $0 + 1 }, channels: 2, width: 5, height: 3, outputWidth: 11, outputHeight: 7)
    expectClose(Array(result[0..<77]), expected)
    expectClose(Array(result[77...]), expected.map { $0 + 1 }, tolerance: 4e-6)
  }

  // MARK: - Files

  private typealias Files = KandinskyImageSRFiles

  private func write(_ url: URL, bytes: Int64) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    FileManager.default.createFile(atPath: url.path, contents: nil)
    let handle = try FileHandle(forWritingTo: url)
    try handle.truncate(atOffset: UInt64(bytes))
    try handle.close()
  }

  @Test func pinnedSources() {
    #expect(KandinskyImageSRFiles.source(KandinskyImageSRFiles.vaeName).absoluteString
      == "https://huggingface.co/kandinskylab/Kandinsky-ImageSR-2.0/resolve/2b5a3acd2f42c87d9a5125c51cc15a47e21bffe2/vae/diffusion_pytorch_model.safetensors")
    #expect(KandinskyImageSRFiles.required.reduce(0) { $0 + $1.bytes } == 8_097_600_763)
    #expect(KandinskyImageSRFiles.downloadOrder.last?.path == KandinskyImageSRFiles.transformerName)
    #expect(KandinskyImageSRFiles.companions.count == 5)
  }

  @Test func whatEachWeightsNeeds() throws {
    try withTestFolder { root in
      #expect(Files.missing(.full, in: root) == .missing)
      #expect(Files.missing(.eightBit, in: root) == .missingEightBit)
      #expect(Files.downloads(for: .eightBit, in: root).count == Files.required.count)
      try write(root.appending(path: Files.eightBitName), bytes: 1)
      #expect(Files.missing(.eightBit, in: root) == .missingCompanions)
      // With the copy there, 8-bit's Download fetches only the companions.
      #expect(Files.downloads(for: .eightBit, in: root).map(\.path) == Files.companions.map(\.path))
      #expect(Files.downloads(for: .full, in: root).count == Files.required.count)
      for file in Files.companions { try write(root.appending(path: file.path), bytes: file.bytes) }
      #expect(Files.missing(.eightBit, in: root) == nil)
      #expect(Files.installed(.eightBit, in: root)?.weights == .eightBit)
      #expect(Files.missing(.full, in: root) == .missing)
      // A short file isn't there.
      try write(root.appending(path: Files.transformerName), bytes: 10)
      #expect(Files.missing(.full, in: root) == .missing)
      try write(root.appending(path: Files.transformerName), bytes: 7_929_931_224)
      #expect(Files.missing(.full, in: root) == nil)
      #expect(Files.installed(.full, in: root)?.transformer.path.hasSuffix("transformer/diffusion_pytorch_model.safetensors") == true)
    }
  }

  // MARK: - Configs

  private func writeConfigs(_ root: URL, oneTimestep: Double = 0.05) throws {
    let timesteps = KandinskyImageSRConfig.timesteps.map { "\($0)" }.joined(separator: ", ")
    let files = [
      "transformer/config.json": """
      {"axes_dims": [32, 48, 48], "baked_latent_size": 128, "baked_timesteps": [\(timesteps)], "ff_dim": 10240,
       "in_visual_dim": 16, "model_dim": 2560, "num_visual_blocks": 50, "out_visual_dim": 16, "patch_size": [1, 2, 2],
       "time_dim": 512, "visual_cond": false, "baked_visual_modulation": true}
      """,
      "model_index.json": """
      {"upscale_factors": [1, 2, 4], "one_step_t_by_factor": {"2": 0.15, "4": 0.244, "1": \(oneTimestep)},
       "tile_size": 1024, "overlap": 0.25}
      """,
      "SOURCE.json": """
      {"baked_timesteps": [\(timesteps)], "x1_creativity_timesteps": [0.005, 0.01, 0.015, 0.02, 0.025, 0.035, 0.05, 0.07, 0.1]}
      """,
      "vae/config.json": """
      {"latent_channels": 16, "scaling_factor": 0.3611, "shift_factor": 0.1159}
      """,
    ]
    for (path, text) in files {
      let url = root.appending(path: path)
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data(text.utf8).write(to: url)
    }
  }

  @Test func verifiesTheBundle() throws {
    try withTestFolder { root in
      #expect(throws: KandinskyImageSRConfig.Mismatch.self) { try KandinskyImageSRConfig.verify(in: root) }
      try writeConfigs(root)
      try KandinskyImageSRConfig.verify(in: root)
    }
  }

  @Test func refusesTheLegacyBundle() throws {
    // A bundle whose 1× default is the legacy 0.025 would use the legacy creativity row.
    try withTestFolder { root in
      try writeConfigs(root, oneTimestep: 0.025)
      #expect(throws: KandinskyImageSRConfig.Mismatch.self) { try KandinskyImageSRConfig.verify(in: root) }
    }
  }

  @Test func weightsRawValuesAreStable() throws {
    #expect(UpscaleWeights.full.rawValue == "full")
    #expect(UpscaleWeights.eightBit.rawValue == "eightBit")
    #expect(ReCaVSRFiles.Weights.eightBit == UpscaleWeights.eightBit)
    let data = try JSONEncoder().encode([UpscaleWeights.eightBit])
    #expect(String(decoding: data, as: UTF8.self) == "[\"eightBit\"]")
  }

  // MARK: - The Upscale Image job

  @Test func kandinskyKeepsItsScalesAndHasNoMax() {
    let upscale = ImageUpscale(upscaler: .kandinsky(.full), scale: 1)
    let size = upscale.outputSize(width: 1100, height: 700)
    #expect(size.width == 1100 && size.height == 700)
    let four = ImageUpscale(upscaler: .kandinsky(.full), scale: 4).outputSize(width: 300, height: 200)
    #expect(four.width == 1200 && four.height == 800)
    #expect(upscale.scales(width: 512, height: 512) == [1, 2, 4])
    #expect(!upscale.offersMax(width: 512, height: 512))
    #expect(ImageUpscale.pickerScales == [1, 2, 4])
    #expect(ImageUpscale.scales == [2, 4])
    // A remembered Max settles on a scale it has, keeping the creativity.
    let resolved = ImageUpscale(upscaler: .kandinsky(.full), scale: ImageUpscale.maxScale, creativity: 7)
      .resolved(width: 512, height: 512)
    #expect(resolved.scale != ImageUpscale.maxScale)
    #expect(resolved.creativity == 7)
  }

  @Test func onlyKandinskyEnhancesAtOneX() {
    #expect(
      ImageUpscale(upscaler: .model("4x_ultrasharp_f16.ckpt"), scale: 1).problem(width: 512, height: 512)
        == "Only Kandinsky ImageSR enhances at 1×; choose 2× or 4×.")
    #expect(ImageUpscale(upscaler: .video(.system, nil), scale: 1).problem(width: 512, height: 512) != nil)
  }

  @Test func creativityPicksTheTimestep() {
    #expect(ImageUpscale(upscaler: .kandinsky(.full), scale: 4).timestep == 0.244)
    #expect(ImageUpscale(upscaler: .kandinsky(.eightBit), scale: 2, creativity: 8).timestep == 0.30)
    #expect(ImageUpscale(upscaler: .kandinsky(.full), scale: 1, creativity: 0).timestep == 0.005)
    #expect(ImageUpscale(upscaler: .kandinsky(.full), scale: 4, creativity: 9).timestep == nil)
    #expect(ImageUpscale(upscaler: .model("4x_ultrasharp_f16.ckpt"), scale: 4, creativity: 2).timestep == nil)
  }

  @Test func theJobRoundTripsAndOldJobsDecode() throws {
    let upscale = ImageUpscale(upscaler: .kandinsky(.eightBit), scale: 2, creativity: 6)
    #expect(try JSONDecoder().decode(ImageUpscale.self, from: JSONEncoder().encode(upscale)) == upscale)
    let old = try JSONDecoder().decode(ImageUpscale.self, from: Data(#"{"upscaler":{"model":{"_0":"x.ckpt"}},"scale":4}"#.utf8))
    #expect(old == ImageUpscale(upscaler: .model("x.ckpt"), scale: 4))
    #expect(old.creativity == nil)
  }

  /// Missing files first, then the limit, counted on the padded source.
  @Test func problemsNameTheFilesThenTheLimit() throws {
    try withTestFolder { folder in
      defer { KandinskyImageSRFiles.folderForChecks = nil }
      KandinskyImageSRFiles.folderForChecks = folder
      let eightBit = ImageUpscale(upscaler: .kandinsky(.eightBit), scale: 4)
      #expect(eightBit.problem(width: 512, height: 512) == KandinskyImageSRFiles.Failure.missingEightBit.localizedDescription)
      // The configs and the VAE at their sizes (sparse), and an 8-bit copy.
      for file in KandinskyImageSRFiles.companions {
        let url = folder.appending(path: file.path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(file.bytes))
        try handle.close()
      }
      FileManager.default.createFile(atPath: folder.appending(path: KandinskyImageSRFiles.eightBitName).path, contents: Data([0]))
      #expect(eightBit.problem(width: 512, height: 512) == nil)
      let limit = ImageUpscale.kandinskyImagePixelLimit
      let side = Int(Double(limit).squareRoot())
      #expect(eightBit.problem(width: side / 4, height: side / 4) == nil)
      #expect(eightBit.problem(width: side / 4 + 1, height: side / 4) != nil)
      // A strip one pixel high still pays for a whole tile's height.
      let strip = limit / (4 * KandinskyImageSRConfig.tileSize)
      #expect(eightBit.problem(width: strip, height: 1) == nil)
      #expect(eightBit.problem(width: strip + 1, height: 1) != nil)
      #expect(ImageUpscale(upscaler: .kandinsky(.full), scale: 4).problem(width: 512, height: 512) == KandinskyImageSRFiles.Failure.missing.localizedDescription)
    }
  }

  // MARK: - 8-bit copy and the attention fallback

  @Test func theCopyQuantizesOnlyTheBlockMatrices() {
    let block = "visual_transformer_blocks.7."
    for matrix in ["self_attention.to_query", "self_attention.to_key", "self_attention.to_value", "self_attention.out_layer",
                   "feed_forward.in_layer", "feed_forward.out_layer"]
    {
      #expect(KandinskyImageSRQuantizer.isEightBit(block + matrix + ".weight"))
      #expect(!KandinskyImageSRQuantizer.isFloat32(block + matrix + ".weight"))
    }
    for name in [
      block + "self_attention.to_query.bias", block + "self_attention.query_norm.weight",
      block + "visual_modulation_table", "visual_embeddings.in_layer.weight", "out_layer.out_layer.weight",
    ] {
      #expect(!KandinskyImageSRQuantizer.isEightBit(name))
    }
    // What the DiT runs in float32 stays float32; the matrices' biases go to half precision.
    for name in [
      block + "visual_modulation_table", block + "xattn_bias_table", block + "self_attention.key_norm.weight",
      "time_embed_table", "out_layer.modulation.out_layer.weight", "visual_embeddings.in_layer.bias",
      "out_layer.out_layer.weight",
    ] {
      #expect(KandinskyImageSRQuantizer.isFloat32(name))
    }
    #expect(!KandinskyImageSRQuantizer.isFloat32(block + "self_attention.to_query.bias"))
  }

  @Test func aBrokenVelocityIsCaught() {
    func tensor(_ values: [Float]) -> Tensor<Float> { Tensor<Float>(values, .CPU, .C(values.count)) }
    let fine = (0..<1000).map { Float($0 % 7) - 3.5 }
    #expect(!KandinskyImageSRUpscaler.isBroken(velocity: tensor(fine)))
    var withNaN = fine
    withNaN[500] = .nan
    #expect(KandinskyImageSRUpscaler.isBroken(velocity: tensor(withNaN)))
    var withInfinity = fine
    withInfinity[3] = .infinity
    #expect(KandinskyImageSRUpscaler.isBroken(velocity: tensor(withInfinity)))
    // A few exact zeros happen; many are MFA's Neural Accelerator symptom.
    var someZeros = fine
    for i in 0..<10 { someZeros[i * 50] = 0 }
    #expect(!KandinskyImageSRUpscaler.isBroken(velocity: tensor(someZeros)))
    #expect(KandinskyImageSRUpscaler.isBroken(velocity: tensor([Float](repeating: 0, count: 1000))))
    #expect(!KandinskyImageSRUpscaler.isFinite(tensor(withNaN)))
    #expect(KandinskyImageSRUpscaler.isFinite(tensor(fine)))
  }
}

// MARK: - The INT8 ConvRot source and 8-bit SH copies

extension KandinskyImageSRTests {
  /// A safetensors file of `tensors` (name, dtype, shape, raw bytes) with `metadata`.
  private static func safetensors(_ tensors: [(String, String, [Int], Data)], metadata: [String: String]?) -> Data {
    var header: [String: Any] = [:]
    var body = Data()
    for (name, dtype, shape, bytes) in tensors {
      header[name] = ["dtype": dtype, "shape": shape, "data_offsets": [body.count, body.count + bytes.count]]
      body.append(bytes)
    }
    if let metadata { header["__metadata__"] = metadata }
    var json = try! JSONSerialization.data(withJSONObject: header, options: [.sortedKeys])
    while json.count % 8 != 0 { json.append(0x20) }
    var length = UInt64(json.count).littleEndian
    return Data(bytes: &length, count: 8) + json + body
  }

  private static func bytes<T>(_ values: [T]) -> Data { values.withUnsafeBytes { Data($0) } }

  /// An [8, 512] matrix as ConvRot stores it: int8 with ±127 in every row, an F32 scale per row.
  private static func convRotMatrix() -> (q: [Int8], scales: [Float]) {
    var state: UInt64 = 7
    func next() -> Int {
      state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      return Int(state >> 33)
    }
    var q = (0..<(8 * 512)).map { _ in Int8(next() % 255 - 127) }
    for row in 0..<8 { q[row * 512 + next() % 512] = row % 2 == 0 ? 127 : -127 }
    let scales = (0..<8).map { Float(0.0005 + 0.0003 * Double($0)) }
    return (q, scales)
  }

  private static let convRotFormat = Data(#"{"format":"int8_tensorwise","convrot":true,"convrot_groupsize":256}"#.utf8)

  /// The conversion is lossless: the ConvRot matrix, dequantized and un-rotated, written as 8-bit
  /// SH, holds the file's int8 values exactly (only the scales round to half precision).
  @Test func aConvRotMatrixKeepsItsInt8Values() throws {
    let (q, scales) = Self.convRotMatrix()
    let name = "visual_transformer_blocks.0.self_attention.to_query.weight"
    let module = String(name.dropLast(".weight".count))
    try withTestFolder { folder in
      let file = folder.appending(path: "convrot.safetensors")
      try Self.safetensors(
        [(name, "I8", [8, 512], Self.bytes(q)), (module + ".weight_scale", "F32", [8, 1], Self.bytes(scales)),
         (module + ".comfy_quant", "U8", [Self.convRotFormat.count], Self.convRotFormat)], metadata: nil
      ).write(to: file)
      let weight = try SafeTensorsReader(url: file).weight(name)
      let path = folder.appending(path: "copy.ckpt").path
      let graph = DynamicGraph()
      try graph.openStore(path) { try KandinskyImageSRQuantizer.write(name, tensor: weight, into: $0) }.get()
      var stored: (values: [Int8], rotated: Bool)?
      graph.openStore(path, flags: .readOnly) { stored = KandinskyImageSRQuantizer.storedInt8(name, in: $0) }
      #expect(stored?.rotated == true)
      #expect(stored?.values == q)
      // And it reads back as the dequantized weight, within the half-precision scales.
      var decoded: Tensor<Float>?
      graph.openStore(path, flags: .readOnly) { decoded = try? KandinskyImageSRQuantizedSource(store: $0).tensor(name) }
      let reference = weight.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
      let ours = decoded.map { $0.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) } } ?? []
      #expect(ours.count == reference.count)
      let error = zip(ours, reference).map { ($0 - $1) * ($0 - $1) }.reduce(0, +)
      let power = reference.map { $0 * $0 }.reduce(0, +)
      #expect((error / power).squareRoot() < 2e-3)
    }
  }

  /// Anything but the release Atelier knows is refused before a byte is written.
  @Test func onlyTheKandinskyConvRotFileIsTaken() throws {
    let (q, scales) = Self.convRotMatrix()
    let name = "visual_transformer_blocks.0.self_attention.to_query.weight"
    let module = String(name.dropLast(".weight".count))
    let tensors = [
      (name, "I8", [8, 512], Self.bytes(q)), (module + ".weight_scale", "F32", [8, 1], Self.bytes(scales)),
      (module + ".comfy_quant", "U8", [Self.convRotFormat.count], Self.convRotFormat),
    ]
    let timesteps = KandinskyImageSRConfig.timesteps.map { "\($0)" }.joined(separator: ", ")
    let config = """
    {"attention_type": "regular", "axes_dims": [32, 48, 48], "baked_latent_size": 128, "baked_timesteps": [\(timesteps)],
     "baked_visual_modulation": true, "ff_dim": 10240, "in_visual_dim": 16, "model_dim": 2560, "num_visual_blocks": 50,
     "out_visual_dim": 16, "patch_size": [1, 2, 2], "time_dim": 512, "visual_cond": false}
    """
    try withTestFolder { folder in
      func refusal(_ tensors: [(String, String, [Int], Data)], _ metadata: [String: String]?) throws -> String? {
        let file = folder.appending(path: "\(UUID().uuidString).safetensors")
        try Self.safetensors(tensors, metadata: metadata).write(to: file)
        do {
          _ = try KandinskyImageSRConvRotSource(file)
          return nil
        } catch let failure as KandinskyImageSRConvRotSource.Failure {
          return failure.localizedDescription
        }
      }
      let refused0 = try refusal(tensors, nil)
      #expect(refused0?.contains("no transformer config") == true)
      let other = config.replacingOccurrences(of: "\"num_visual_blocks\": 50", with: "\"num_visual_blocks\": 32")
      let refused1 = try refusal(tensors, [KandinskyImageSRConvRotSource.configKey: other])
      #expect(refused1?.contains("num_visual_blocks") == true)
      // The right config, but one matrix of 300 (and not at its shape).
      let refused2 = try refusal(tensors, [KandinskyImageSRConvRotSource.configKey: config])
      #expect(refused2?.contains("300 block matrices") == true)
      #expect(throws: KandinskyImageSRConvRotSource.Failure.self) {
        try KandinskyImageSRConvRotSource(folder.appending(path: "missing.safetensors"))
      }
      // 300 matrices of the right names, too small: refused on shape, not after writing.
      var all: [(String, String, [Int], Data)] = []
      for (matrix, _) in KandinskyImageSRConvRotSource.matrices {
        let module = String(matrix.dropLast(".weight".count))
        all += [
          (matrix, "I8", [8, 512], Self.bytes(q)), (module + ".weight_scale", "F32", [8, 1], Self.bytes(scales)),
          (module + ".comfy_quant", "U8", [Self.convRotFormat.count], Self.convRotFormat),
        ]
      }
      let refused3 = try refusal(all, [KandinskyImageSRConvRotSource.configKey: config])
      #expect(refused3?.contains("wrong shape") == true)
    }
    #expect(KandinskyImageSRConvRotSource.matrices.count == 300)
    #expect(KandinskyImageSRConvRotSource.matrices["visual_transformer_blocks.49.feed_forward.out_layer.weight"] == [2560, 10240])
  }

  @Test func theConvRotFileIsPinnedToo() {
    #expect(KandinskyImageSRFiles.source(KandinskyImageSRFiles.convRotName).absoluteString
      == "https://huggingface.co/kandinskylab/Kandinsky-ImageSR-2.0-INT8-ConvRot/resolve/3d159c9842944eb509e954cc718c5ec83f88df15/Kandinsky-ImageSR-2.0-INT8-ConvRot.safetensors")
    #expect(KandinskyImageSRFiles.convRotFile.bytes == 4_002_479_920)
  }

  /// 8-bit's Download fetches the ConvRot file only when there's no copy and nothing to make it
  /// from; the copy is made from the ConvRot file first, else the published transformer.
  @Test func theCopyComesFromTheConvRotFileFirst() throws {
    typealias Files = KandinskyImageSRFiles
    func sparse(_ url: URL, _ bytes: Int64) throws {
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      FileManager.default.createFile(atPath: url.path, contents: nil)
      let handle = try FileHandle(forWritingTo: url)
      try handle.truncate(atOffset: UInt64(bytes))
      try handle.close()
    }
    try withTestFolder { root in
      #expect(Files.copySource(in: root) == nil)
      #expect(Files.downloads(for: .eightBit, in: root).map(\.path) == Files.companions.map(\.path) + [Files.convRotName])
      #expect(Files.downloads(for: .full, in: root).map(\.path) == Files.downloadOrder.map(\.path))
      // A partial ConvRot file isn't a source; Download fetches it again.
      try sparse(root.appending(path: Files.convRotName), 1000)
      #expect(Files.copySource(in: root) == nil)
      try sparse(root.appending(path: Files.convRotName), Files.convRotFile.bytes)
      #expect(Files.copySource(in: root) == .convRot(root.appending(path: Files.convRotName)))
      #expect(Files.downloads(for: .eightBit, in: root).map(\.path) == Files.companions.map(\.path))
      #expect(Files.missing(.eightBit, in: root) == .missingEightBit)
      // With the published transformer as well, the ConvRot file still comes first.
      try sparse(root.appending(path: Files.transformerName), 7_929_931_224)
      #expect(Files.copySource(in: root)?.url.lastPathComponent == Files.convRotName)
      try FileManager.default.removeItem(at: root.appending(path: Files.convRotName))
      #expect(Files.copySource(in: root) == .published(root.appending(path: Files.transformerName)))
      #expect(Files.downloads(for: .eightBit, in: root).map(\.path) == Files.companions.map(\.path))
      // The copy there: only the companions, whatever else is.
      try FileManager.default.removeItem(at: root.appending(path: Files.transformerName))
      try sparse(root.appending(path: Files.eightBitName), 1)
      #expect(Files.downloads(for: .eightBit, in: root).map(\.path) == Files.companions.map(\.path))
    }
  }

  private static func sparse(_ url: URL, _ bytes: Int64) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    FileManager.default.createFile(atPath: url.path, contents: nil)
    let handle = try FileHandle(forWritingTo: url)
    try handle.truncate(atOffset: UInt64(bytes))
    try handle.close()
  }

  /// A ConvRot file left beside a finished copy is found, and deleted only in Kandinsky's own
  /// folder and only once the copy is there; a broken one (not the release) goes too.
  @Test func aLeftoverConvRotFileIsDeleted() async throws {
    typealias Files = KandinskyImageSRFiles
    let root = FileManager.default.temporaryDirectory.appending(path: "atelier-tests-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let convRot = root.appending(path: Files.convRotName)
    let copy = root.appending(path: Files.eightBitName)
    try Self.sparse(convRot, Files.convRotFile.bytes)
    #expect(Files.leftoverConvRot(in: root) == nil)
    // Without the copy it stays (it's the copy's source), and removing it is refused.
    await #expect(throws: (any Error).self) { try await KandinskyImageSRDownload.removeConvRot(convRot, after: copy, in: root) }
    #expect(FileManager.default.fileExists(atPath: convRot.path))
    try Self.sparse(copy, 1)
    #expect(Files.leftoverConvRot(in: root) == convRot)
    // A file of that name anywhere else is never touched.
    let elsewhere = root.appending(path: "other").appending(path: Files.convRotName)
    try Self.sparse(elsewhere, Files.convRotFile.bytes)
    try await KandinskyImageSRDownload.removeConvRot(elsewhere, after: copy, in: root)
    #expect(FileManager.default.fileExists(atPath: elsewhere.path))
    try await KandinskyImageSRDownload.removeConvRot(convRot, after: copy, in: root)
    #expect(!FileManager.default.fileExists(atPath: convRot.path))
    #expect(Files.leftoverConvRot(in: root) == nil)
  }

  /// A damaged ConvRot file of the right size gives way to the published transformer; without
  /// that, it's deleted so Download fetches it again, and the error says so.
  @Test func aDamagedConvRotFileGivesWay() async throws {
    typealias Files = KandinskyImageSRFiles
    let root = FileManager.default.temporaryDirectory.appending(path: "atelier-tests-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let convRot = root.appending(path: Files.convRotName)
    try Self.sparse(convRot, Files.convRotFile.bytes)
    try Self.sparse(root.appending(path: Files.transformerName), 7_929_931_224)
    let source = try #require(Files.copySource(in: root))
    #expect(source == .convRot(convRot))
    #expect(try await KandinskyImageSRDownload.resolve(source, in: root) == .published(root.appending(path: Files.transformerName)))
    #expect(FileManager.default.fileExists(atPath: convRot.path))
    try FileManager.default.removeItem(at: root.appending(path: Files.transformerName))
    do {
      _ = try await KandinskyImageSRDownload.resolve(source, in: root)
      Issue.record("a damaged ConvRot file was taken")
    } catch {
      #expect(error.localizedDescription.contains("Click Download"))
    }
    #expect(!FileManager.default.fileExists(atPath: convRot.path))
    #expect(Files.downloads(for: .eightBit, in: root).map(\.path).contains(Files.convRotName))
  }

  /// A .part an older build started (8-bit S, its marker the source's size alone) starts over;
  /// one with this format's marker resumes.
  @Test func anOldPartStartsOver() throws {
    let name = "visual_transformer_blocks.0.self_attention.to_query.weight"
    var state: UInt64 = 11
    let values: [Float] = (0..<(8 * 512)).map { _ in
      state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      return Float(Int(state >> 40) % 2001 - 1000) * 1e-5
    }
    let bf16 = values.map { UInt16($0.bitPattern >> 16) }
    try withTestFolder { folder in
      let source = folder.appending(path: "transformer.safetensors")
      try Self.safetensors([(name, "BF16", [8, 512], Self.bytes(bf16))], metadata: nil).write(to: source)
      let bytes = Int64(try Data(contentsOf: source).count)
      let destination = folder.appending(path: "copy.ckpt")
      let graph = DynamicGraph()
      func rotated(after marker: Tensor<Int32>) throws -> Bool? {
        try? FileManager.default.removeItem(at: destination)
        try graph.openStore(destination.path + ".part") { store in
          try store.write(KandinskyImageSRQuantizer.sourceKey, tensor: marker, strict: true)
          try store.write(name, tensor: Tensor<Float16>(values.map(Float16.init), .CPU, .NC(8, 512)), strict: true, codec: [.i8x, .ezm7])
        }.get()
        let done = try KandinskyImageSRQuantizer.quantize(
          from: .published(source), into: destination, progress: { _ in }, shouldContinue: { true })
        #expect(done)
        var result: Bool?
        graph.openStore(destination.path, flags: .readOnly) { result = KandinskyImageSRQuantizer.storedInt8(name, in: $0)?.rotated }
        return result
      }
      let old = Tensor<Int32>([Int32(bytes >> 31), Int32(bytes & 0x7fff_ffff)], .CPU, .C(2))
      #expect(try rotated(after: old) == true)
      #expect(try rotated(after: KandinskyImageSRQuantizer.marker(sourceBytes: bytes)) == false)
    }
  }

  /// Copies of both kinds load: 8-bit S (plain row-wise int8, what copies made before 8-bit SH
  /// were) and 8-bit SH, through the DiT's own reader, multiplied 8-bit on the GPU.
  @Test func oldAndNewCopiesBothLoad() throws {
    let n = 256, k = 1024, m = 16
    var state: UInt64 = 3
    func normal() -> Float {
      state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      let u1 = max(Double(state >> 11) / Double(1 << 53), 1e-12)
      state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      let u2 = Double(state >> 11) / Double(1 << 53)
      return Float((-2 * log(u1)).squareRoot() * cos(2 * .pi * u2))
    }
    let w = (0..<(n * k)).map { _ in 0.02 * normal() }
    let x = (0..<(m * k)).map { _ in normal() }
    var reference = [Float](repeating: 0, count: m * n)
    for i in 0..<m {
      for j in 0..<n {
        var sum: Float = 0
        for l in 0..<k { sum += x[i * k + l] * w[j * k + l] }
        reference[i * n + j] = sum
      }
    }
    let name = "visual_transformer_blocks.3.feed_forward.in_layer.weight"
    try withTestFolder { folder in
      for (label, codec) in [("8-bit S", [.i8x, .ezm7] as DynamicGraph.Store.Codec), ("8-bit SH", KandinskyImageSRQuantizer.eightBitCodec)] {
        let path = folder.appending(path: "\(label).ckpt").path
        let graph = DynamicGraph()
        graph.openStore(path) { $0.write(name, tensor: Tensor<Float16>(w.map(Float16.init), .CPU, .NC(n, k)), codec: codec) }
        let input = graph.variable(Tensor<Float16>(x.map(Float16.init), .CPU, .NC(m, k)).toGPU(0))
        let dense = Dense(count: n, noBias: true)
        dense.compile(inputs: input)
        try graph.openStore(path, flags: .readOnly) { store in
          try KandinskyImageSRQuantizedSource(store: store).load(dense, slots: [(dense.weight, name, false)])
        }.get()
        let y = dense(inputs: input)[0].as(of: Float16.self).toCPU()
        var error: Float = 0, power: Float = 0
        for i in 0..<(m * n) {
          let d = Float(y[i / n, i % n]) - reference[i]
          error += d * d
          power += reference[i] * reference[i]
        }
        #expect((error / power).squareRoot() < 0.03, "\(label): \((error / power).squareRoot())")
      }
    }
  }
}

extension KandinskyImageSRTests {
  /// `square` (4 × 4) at 8 × 8 and 16 × 16, and the 3 × 5 ramp at 7 × 11.
  static let bicubic8: [Float] = [
    -0.0863319412, -0.00359877991, 0.124536902, 0.442508668, 0.767723858, 1.02480853, 1.06226122, 1.08993685,
    0.0826431289, 0.101304628, 0.12411651, 0.378498822, 0.721482813, 0.917774975, 0.854069531, 0.820202649,
    0.353965759, 0.269569397, 0.122978203, 0.275358558, 0.647608876, 0.741038561, 0.506648242, 0.36894533,
    0.762345135, 0.525544703, 0.127726734, 0.13356857, 0.546549201, 0.664483666, 0.433612049, 0.298172027,
    1.09556198, 0.73450166, 0.131147757, 0.0275062621, 0.482646972, 0.741101086, 0.67703855, 0.643405199,
    0.954953015, 0.678654492, 0.218800351, 0.068951413, 0.305352807, 0.601005614, 0.804664612, 0.931213439,
    0.408633441, 0.382502764, 0.341136158, 0.238714591, 0.117938243, 0.3296341, 0.756102026, 1.01401365,
    0.0811828747, 0.205439016, 0.415682226, 0.340396076, 0.00276183779, 0.165143579, 0.729360223, 1.06852877,
  ]

  static let bicubic16: [Float] = [
    -0.0902429223, -0.078001678, -0.0280680526, 0.0176805854, 0.0786438584, 0.185844988, 0.35645479,
    0.527785957, 0.689930141, 0.845653832, 0.985211253, 1.04981709, 1.06428313, 1.06743646, 1.08802485,
    1.0939256, -0.0684801936, -0.0571818016, -0.01159235, 0.0279282685, 0.0820609927, 0.182855576,
    0.348961264, 0.519922376, 0.683459461, 0.839348614, 0.975467563, 1.03512859, 1.04435968, 1.04274678,
    1.05999792, 1.06517327, 0.0264393091, 0.0336083211, 0.0601764917, 0.0724467039, 0.0966845751, 0.16940248,
    0.315809786, 0.485634923, 0.655618548, 0.811697006, 0.930754244, 0.965955257, 0.949239612, 0.923992932,
    0.924714565, 0.926298976, 0.141138911, 0.143245921, 0.146517247, 0.125493258, 0.113171935, 0.151396304,
    0.273774832, 0.444244921, 0.62358588, 0.777645171, 0.86737299, 0.860809505, 0.799597561, 0.733785689,
    0.706201255, 0.701641381, 0.275862813, 0.272059828, 0.24812156, 0.188171744, 0.133123994, 0.131113321,
    0.225379825, 0.395607948, 0.585163474, 0.737964511, 0.797558427, 0.747986436, 0.641020536, 0.533509374,
    0.476804614, 0.465921879, 0.443617225, 0.432609916, 0.375459641, 0.267823517, 0.160506129, 0.109609827,
    0.169355616, 0.334955275, 0.533868134, 0.689923465, 0.730679929, 0.653735459, 0.517983735, 0.384299457,
    0.309203833, 0.294319093, 0.653648674, 0.633780956, 0.535613596, 0.368402243, 0.196068019, 0.0856835172,
    0.104478069, 0.260873079, 0.469809324, 0.639449775, 0.684597135, 0.610361576, 0.477487504, 0.346425116,
    0.273161858, 0.258675069, 0.872076571, 0.842875242, 0.700987041, 0.468235135, 0.225213885, 0.0540678278,
    0.0376705863, 0.192458436, 0.422204763, 0.622167051, 0.695648074, 0.647790492, 0.539351344, 0.42988795,
    0.372937053, 0.362087786, 1.04597473, 1.00947034, 0.8333323, 0.549073637, 0.250566602, 0.0320337005,
    -0.0120448628, 0.137845054, 0.381313592, 0.60924083, 0.720423877, 0.714867651, 0.648846567, 0.577564716,
    0.548152864, 0.543351233, 1.12347317, 1.08424079, 0.89581877, 0.59509182, 0.278046191, 0.0399138667,
    -0.0248110611, 0.102226868, 0.330374241, 0.561665535, 0.704361439, 0.750753939, 0.744296551, 0.728094459,
    0.735690534, 0.738811076, 1.05311382, 1.01816332, 0.851270497, 0.588601768, 0.310292929, 0.0945678502,
    0.0178310424, 0.093396008, 0.259680569, 0.45092243, 0.604334414, 0.704310834, 0.770622671, 0.823655427,
    0.874259233, 0.886302531, 0.836248338, 0.812121034, 0.697812915, 0.521384239, 0.333127588, 0.18085511,
    0.109294504, 0.122250378, 0.199284017, 0.320208013, 0.463459015, 0.605849564, 0.739247978, 0.857482314,
    0.946176767, 0.965911627, 0.551120043, 0.540761709, 0.492899835, 0.423739791, 0.348115563, 0.278236866,
    0.221897513, 0.171319589, 0.150926605, 0.190280944, 0.31286931, 0.488430679, 0.680729628, 0.857009649,
    0.978239059, 1.00441587, 0.281199783, 0.283807039, 0.298444927, 0.329917073, 0.360055417, 0.368021429,
    0.327350229, 0.21943666, 0.109792717, 0.0735557601, 0.175491214, 0.379074663, 0.622749686, 0.84983927,
    0.999244153, 1.03097022, 0.111142643, 0.122040279, 0.176764846, 0.273252666, 0.37154609, 0.428828776,
    0.395807654, 0.246813416, 0.0756816939, -0.0110521307, 0.0797990859, 0.307000846, 0.59077847,
    0.857185364, 1.02897251, 1.06516361, 0.075652793, 0.0882910788, 0.151442721, 0.261638135, 0.374286324,
    0.441884547, 0.410268396, 0.252273381, 0.0678562224, -0.0296636596, 0.0590405837, 0.291685581,
    0.584499359, 0.859741449, 1.03659904, 1.07380545,
  ]

  static let bicubic3x5: [Float] = [
    -0.0467739478, -0.0291985143, -0.000353426876, 0.0412908345, 0.0705385357, 0.103811033, 0.137083501,
    0.166331142, 0.207975507, 0.236820579, 0.254395962, 0.0307981055, 0.0483735353, 0.0772186369, 0.11886289,
    0.148110613, 0.181383133, 0.214655608, 0.243903279, 0.285547644, 0.314392716, 0.331968129, 0.161993191,
    0.179568589, 0.20841372, 0.250057906, 0.279305607, 0.312578142, 0.345850587, 0.375098258, 0.416742623,
    0.445587635, 0.463162988, 0.349415064, 0.366990447, 0.395835578, 0.437479734, 0.466727495, 0.5,
    0.533272445, 0.562520146, 0.604164481, 0.633009493, 0.650584817, 0.536836922, 0.554412305, 0.583257377,
    0.624901474, 0.654149294, 0.687421799, 0.720694244, 0.749942005, 0.79158622, 0.820431292, 0.838006556,
    0.668032169, 0.685607493, 0.714452624, 0.756096721, 0.785344601, 0.818617105, 0.851889491, 0.881137252,
    0.922781467, 0.951626658, 0.969201863, 0.745604455, 0.763179839, 0.792024851, 0.833668947, 0.862916827,
    0.896189332, 0.929461777, 0.958709598, 1.00035369, 1.02919888, 1.04677415,
  ]
}
