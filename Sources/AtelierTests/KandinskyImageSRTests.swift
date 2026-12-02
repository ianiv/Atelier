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
