@testable import Atelier
import CoreGraphics
@preconcurrency import DataModels
@preconcurrency import Diffusion
import Foundation
@preconcurrency import ModelZoo
@preconcurrency import NNC
import ProjectFormat
@preconcurrency import ScriptDataModels
import Testing

/// Ideogram 4.6 dev's rules from Ideogram's reference pipeline (github.com/ideogram-oss/ideogram4.6):
/// its schedule, reference sizes and size limits, and how Atelier tells it from 4.0. The expected
/// values were worked out from the reference's formulas in plain Python (`statistics.NormalDist`
/// for `ndtri`, checked against bisection on `math.erfc`), not with its torch code, and the
/// schedule is the engine's (`Denoiser.LogitNormalDiscretization`), which the app runs and counts.
@Suite(.tags(.smoke))
struct Ideogram46Tests {
  /// `V4_6_TURBO_12` at 12 steps: 1 - `LogitNormalSchedule(mean: 1.25 + 0.25 ln(area / 512²),
  /// std: 2.25)` over u from 1 to 0, clamped to logSNR -15...18 at both ends. At Shift 1 the
  /// discretization Strength counts on (`Ideogram46.discretization`) steps on exactly these.
  @Test func scheduleMatchesTheReference() {
    let expected: [(Int, [Double])] = [
      (1024, [
        0.9998766054240138, 0.9910606280515915, 0.9775393161091999, 0.9574736993067373, 0.9286218638162703,
        0.887956690102817, 0.8315389521699809, 0.7545650787735155, 0.6519081206873921, 0.5197326588872615,
        0.3589038469869118, 0.18017486799591287, 0.000552778636923601,
      ]),
      (2048, [
        0.9998766054240138, 0.9936623156344854, 0.984012724507922, 0.9695500905264623, 0.9484503295969579,
        0.9180852416303681, 0.8746974870756378, 0.8130092434318651, 0.7259182045411803, 0.6048094133159817,
        0.4418761275071257, 0.2371100143331013, 0.000552778636923601,
      ]),
    ]
    for (side, sigmas) in expected {
      let computed = Denoiser.LogitNormalDiscretization.sigmas(
        steps: 12, mean: Denoiser.LogitNormalDiscretization.ideogram4_6Mean(pixels: side * side),
        std: Denoiser.LogitNormalDiscretization.ideogram4_6Std)
      #expect(computed.count == 13)
      for (index, (value, reference)) in zip(computed, sigmas).enumerated() {
        #expect(abs(value - reference) <= 1e-6, "\(side)² step \(index): \(value) vs \(reference)")
      }
      let alphas = Ideogram46.discretization(.rf(.init()), objective: .u(conditionScale: 1000), width: side, height: side)
        .alphasCumprod(steps: 12, shift: 1)
      #expect(alphas.count == 13)
      for (index, (alpha, reference)) in zip(alphas, sigmas).enumerated() {
        #expect(abs(1 - alpha - reference) <= 1e-6, "\(side)² step \(index)")
      }
    }
  }

  /// As `LocalImageGenerator.usesIdeogram4_6Schedule`: DDIM Trailing with the sampler's own
  /// scheduler only.
  @Test func ownScheduleNeedsDDIMTrailingAndTheSamplersScheduler() {
    #expect(Ideogram46.usesOwnSchedule(sampler: .dDIMTrailing, scheduler: .samplerDefault))
    #expect(!Ideogram46.usesOwnSchedule(sampler: .eulerATrailing, scheduler: .samplerDefault))
    #expect(!Ideogram46.usesOwnSchedule(sampler: .dDIMTrailing, scheduler: .karras))
    #expect(!Ideogram46.usesOwnSchedule(sampler: nil, scheduler: .samplerDefault))
  }

  /// Strength's hint counts 4.6's DDIM Trailing steps on its own schedule: Strength 0.5 at 1024²
  /// falls between sigma 0.5197 (step 9) and 0.3589 (step 10).
  @Test func strengthCountsOnTheLogitNormalSchedule() throws {
    let size = (width: 1024, height: 1024)
    let start = try #require(StrengthSteps.start(
      parameterization: .rf(.init()), objective: .u(conditionScale: 1000), version: .ideogram4, sampler: .dDIMTrailing,
      sampling: Sampling(steps: 12, shift: 1), strength: 0.5, ideogram46Size: size))
    #expect(start.startStep > 9 && start.startStep < 10, "\(start.startStep)")
    #expect(abs(start.startStep - Float(9 + (0.5 - 0.5197326588872615) / (0.3589038469869118 - 0.5197326588872615))) < 0.01)
    // Other samplers aren't on it.
    let euler = try #require(StrengthSteps.start(
      parameterization: .rf(.init()), objective: .u(conditionScale: 1000), version: .ideogram4, sampler: .eulerATrailing,
      sampling: Sampling(steps: 12, shift: 1), strength: 0.5, ideogram46Size: size))
    #expect(abs(euler.startStep - 6) < 0.01)
    let karras = try #require(StrengthSteps.start(
      parameterization: .rf(.init()), objective: .u(conditionScale: 1000), version: .ideogram4, sampler: .dDIMTrailing,
      sampling: Sampling(steps: 12, shift: 1), strength: 0.5, ideogram46Size: size, scheduler: .karras))
    // Karras from 1 to 0.001 (rho 7, then 0): 0.5 falls between 0.6630 (step 1) and 0.4284 (step 2).
    #expect(abs(karras.startStep - 1.6949) < 0.01, "\(karras.startStep)")
  }

  /// `_snap_reference_size`: down to 4,096² pixels when larger, sides floored to 32, at least 32.
  @Test func referencesSnapToTheTokenGrid() {
    let cases: [((Int, Int), (Int, Int), Int)] = [
      ((1000, 750), (992, 736), 713),
      ((1024, 1024), (1024, 1024), 1024),
      ((5000, 5000), (4096, 4096), 16384),
      ((8000, 3000), (6688, 2496), 16302),
      ((20, 20), (32, 32), 1),
      ((4097, 4096), (4096, 4064), 16256),
      ((300, 7000), (288, 6976), 1962),
    ]
    for (size, snapped, tokens) in cases {
      let result = Ideogram46.snappedReferenceSize(width: size.0, height: size.1)
      #expect(result.width == snapped.0 && result.height == snapped.1, "\(size)")
      #expect(Ideogram46.referenceTokens(width: result.width, height: result.height) == tokens, "\(size)")
    }
  }

  @Test func referencesTakeAtMost20480Tokens() throws {
    // 16,384 + 4,096 is exactly the limit.
    let snapped = try Ideogram46.checkSizes(width: 1024, height: 1024, references: [(5000, 5000), (2048, 2048)])
    #expect(snapped.map(\.width) == [4096, 2048])
    #expect(throws: Ideogram46.SizeProblem.tooManyReferenceTokens(tokens: 20544, images: 3)) {
      try Ideogram46.checkSizes(width: 1024, height: 1024, references: [(5000, 5000), (2048, 2048), (256, 256)])
    }
    let message = Ideogram46.SizeProblem.tooManyReferenceTokens(tokens: 20544, images: 3).localizedDescription
    #expect(message == "The 3 reference images need 20,544 tokens, more than the 20,480 Ideogram 4.6 dev takes. Use fewer or smaller reference images.")
    let canvasMessage = Ideogram46.SizeProblem.tooManyReferenceTokens(tokens: 20544, images: 3, canvas: true).localizedDescription
    #expect(canvasMessage.hasSuffix("Use fewer or smaller reference images, or a smaller image size: the canvas counts at the output size."))
  }

  /// `check_sizes`: output sides multiples of 16; every image 256...8,192 a side, at most 4,096²
  /// pixels and 6:1; references checked at their snapped size.
  @Test func sizeLimits() throws {
    for (width, height) in [(1024, 1024), (256, 1536), (4096, 4096), (8192, 2048), (2048, 8192)] {
      #expect(throws: Never.self, "\(width)×\(height)") { try Ideogram46.checkSizes(width: width, height: height, references: []) }
    }
    #expect(throws: Ideogram46.SizeProblem.outputNotMultiple(width: 1000, height: 1000)) {
      try Ideogram46.checkSizes(width: 1000, height: 1000, references: [])
    }
    for (width, height) in [(240, 1024), (8208, 1024), (4096, 4112), (256, 1552)] {
      #expect(throws: Ideogram46.SizeProblem.outputSize(width: width, height: height)) {
        try Ideogram46.checkSizes(width: width, height: height, references: [])
      }
    }
    #expect(throws: Ideogram46.SizeProblem.referenceSize(index: 2, width: 20, height: 20, snapped: .init(width: 32, height: 32))) {
      try Ideogram46.checkSizes(width: 1024, height: 1024, references: [(1024, 1024), (20, 20)])
    }
    #expect(throws: Ideogram46.SizeProblem.referenceSize(index: 1, width: 300, height: 7000, snapped: .init(width: 288, height: 6976))) {
      try Ideogram46.checkSizes(width: 1024, height: 1024, references: [(300, 7000)])
    }
    #expect(try Ideogram46.checkSizes(width: 1024, height: 1024, references: [(8000, 3000)]).map(\.width) == [6688])
    let message = Ideogram46.SizeProblem.outputSize(width: 240, height: 1024).localizedDescription
    #expect(message.hasPrefix("Ideogram 4.6 dev can't make a 240 × 1024 image: it takes each side from 256 to 8,192 pixels"))
  }

  /// 4.6 is `.ideogram4_6`, or `.ideogram4` with `.kontext` in lists written before the engine
  /// had it; 4.0 files have no modifier.
  @Test func ideogram46IsItsOwnVersionOrIdeogram4WithKontext() {
    #expect(Ideogram46.isIdeogram46(version: .ideogram4_6, modifier: .none))
    #expect(Ideogram46.isIdeogram46(version: .ideogram4_6, modifier: .kontext))
    #expect(Ideogram46.isIdeogram46(version: .ideogram4, modifier: .kontext))
    #expect(!Ideogram46.isIdeogram46(version: .ideogram4, modifier: .none))
    #expect(!Ideogram46.isIdeogram46(version: .minimaxH3Image, modifier: .kontext))
  }

  /// The defaults go to 4.6 alone; 4.0 keeps MGK's catalog values, and families matched by
  /// version alone still match whatever their modifier.
  @Test func fallbackMatchesOnlyIdeogram46() throws {
    let fallback = try #require(ModelDefaults.fallback(file: "ideogram_4.6_dev_i8x.ckpt", version: .ideogram4_6, modifier: nil))
    #expect(fallback.steps == 12 && fallback.guidanceScale == 1 && fallback.shift == 1)
    #expect(!fallback.resolutionDependentShift && fallback.sampler == .dDIMTrailing && fallback.replacesCatalog)
    #expect(fallback.size?.width == 1024 && fallback.size?.height == 1024)
    #expect(ModelDefaults.fallback(file: "ideogram_4.6_dev_f16.ckpt", version: .ideogram4, modifier: .kontext)?.steps == 12)
    #expect(ModelDefaults.fallback(file: "ideogram_4_f16.ckpt", version: .ideogram4, modifier: SamplerModifier.none) == nil)
    #expect(ModelDefaults.fallback(file: "ideogram_4_f16.ckpt", version: .ideogram4, modifier: nil) == nil)
    #expect(ModelDefaults.fallback(file: "h3.ckpt", version: .minimaxH3Image, modifier: .kontext)?.steps == 6)
    #expect(ModelDefaults.fallback(file: "fibo.ckpt", version: .fibo2, modifier: SamplerModifier.none)?.steps == 4)
    #expect(ModelDefaults.fallback(file: "moss_image_x.ckpt", version: .mossImage, modifier: nil)?.steps == 50)
  }

  /// Ideogram 4 gets 8-bit, 8-bit S, 6-bit SH and 8-bit SH copies; what stays FP16 follows
  /// the engine's tensor names (`Ideogram4.swift`).
  @Test func eightBitCopies() {
    for version in [ModelVersion.ideogram4, .ideogram4_6] {
      #expect(ModelLibrary.offeredEightBitFormats(version, merged: false) == [.palettized, .rowwise, .rowwise6BitHadamard, .rowwise8BitHadamard])
      #expect(!ModelLibrary.quantizes(version, to: .rowwise4Bit))
    }
    func codec(_ name: String, _ shape: [Int], _ format: MOSSImporter.EightBit = .rowwise8BitHadamard) -> DynamicGraph.Store.Codec {
      MOSSImporter.ideogram4Codec(key: "__dit__[t-\(name)]", shape: TensorShape(shape), format: format)
    }
    for (name, shape) in [
      ("input_proj-0-0", [4608, 128]), ("ref_latent_proj-0-0", [4608, 512]), ("ref_latent_proj-0-1", [4608]),
      ("final_linear-0-0", [128, 4608]), ("indicator_embedding-0-0", [2, 4608]),
      ("reference_indicator_embedding-0-0", [2, 4608]), ("t_embedding_mlp_in-0-0", [4608, 256]),
      ("llm_cond_norm-0-0", [53248]),
    ] {
      #expect(codec(name, shape) == [], "\(name)")
    }
    #expect(codec("q-3-0", [4608, 4608]) == MOSSImporter.EightBit.rowwise8BitHadamard.matrixCodec)
    #expect(codec("w2-3-0", [4608, 12288], .rowwise6BitHadamard) == MOSSImporter.EightBit.rowwise6BitHadamard.matrixCodec)
    #expect(codec("llm_cond_proj-0-0", [4608, 53248], .rowwise) == MOSSImporter.EightBit.rowwise.matrixCodec)
    #expect(codec("ada_ln_2-5-0", [4608, 512]) == [.q8p, .ezm7])
    #expect(codec("final_ada_ln-0-0", [4608, 512]) == [.q8p, .ezm7])
    #expect(codec("attention_norm1-0-0", [4608]) == .ezm7)
  }

  /// A model file this device doesn't have, made an Ideogram 4.6 dev one (`.ideogram4` with
  /// `.kontext`) for `RemoteModelTraits`, as a server's would be.
  static func ideogram46File() -> String {
    let file = "check_only_ideogram46_\(UUID().uuidString).ckpt"
    RemoteModelTraits.remember(
      models: [
        file: RemoteModelTraits(
          version: ModelVersion.ideogram4.rawValue, modifier: SamplerModifier.kontext.rawValue, framesPerSecond: 0,
          audioSampleRate: 0)
      ],
      loras: [:])
    return file
  }

  static func image(width: Int, height: Int, alpha: UInt8 = 255) -> CGImage {
    let pixels = [UInt8]((0..<width * height).flatMap { [UInt8($0 % 251), UInt8($0 / 7 % 253), 90, alpha] })
    let provider = CGDataProvider(data: Data(pixels) as CFData)!
    return CGImage(
      width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
      space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGBitmapInfo(rawValue: (alpha == 255 ? CGImageAlphaInfo.noneSkipLast : .last).rawValue),
      provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
  }

  /// A run's references are the canvas, at the output size, then the moodboard images; a job is
  /// refused before it's queued when they or the output break the model's limits. Other models,
  /// and jobs that don't run the model, are never refused for it.
  @Test func runsAreCheckedBeforeTheyQueue() async throws {
    let file = Self.ideogram46File()
    var configuration = try await RemoteBackend.blankConfiguration(for: file)
    configuration.width = 4096
    configuration.height = 4096
    var request = GenerationEngine.Request(model: file, prompt: "p", negativePrompt: "", seed: 1, configuration: configuration)
    #expect(Ideogram46.problem(request) == nil)
    request.canvas = Self.image(width: 64, height: 64)
    request.moodboard = [.init(image: Self.image(width: 1536, height: 1536), weight: 1)]
    // 16,384 for the canvas and 2,304 for the board image.
    #expect(Ideogram46.problem(request) == nil)
    request.moodboard.append(.init(image: Self.image(width: 1536, height: 1024), weight: 1))
    // 20,224 with a 1,536 for it, still in.
    #expect(Ideogram46.problem(request) == nil)
    request.moodboard.append(.init(image: Self.image(width: 1024, height: 512), weight: 1))
    #expect(Ideogram46.problem(request) == .tooManyReferenceTokens(tokens: 20736, images: 4, canvas: true))
    request.configuration.width = 128
    #expect(Ideogram46.problem(request) == .outputSize(width: 128, height: 4096))
    request.upscale = ClipUpscale(method: .system, scale: 2, sourceTensorId: 1)
    #expect(Ideogram46.problem(request) == nil)
    var other = GenerationEngine.Request(model: "flux_2_klein_4b_q8p.ckpt", prompt: "p", negativePrompt: "", seed: 1, configuration: configuration)
    other.configuration.width = 128
    #expect(Ideogram46.problem(other) == nil)
  }

  /// Moodboard images go to the engine already on the reference grid, resized as Pillow's bicubic.
  @Test func moodboardImagesArePreSnapped() throws {
    let snapped = Ideogram46.snappedReference(Self.image(width: 1000, height: 750))
    #expect(snapped.width == 992 && snapped.height == 736)
    let source = Self.image(width: 1024, height: 768)
    #expect(Ideogram46.snappedReference(source) === source)
    let pixels = try #require(Snapback.rgb8(Self.image(width: 100, height: 70)))
    let resized = try #require(Snapback.rgb8(Ideogram46.snappedReference(Self.image(width: 100, height: 70))))
    #expect(resized.rgb == Resample.resizeRGB8(pixels.rgb, width: 100, height: 70, toWidth: 96, height: 64))
  }

  /// The engine's own snapback never runs, on MGK runs or direct engine runs, whatever the
  /// settings or the model's template say: Keep Unchanged Pixels is Atelier's (`Snapback`). Nor
  /// does it reach a step's settings.
  @MainActor @Test func engineSnapbackIsAlwaysOff() async throws {
    var configuration = try await RemoteBackend.blankConfiguration(for: Self.ideogram46File())
    configuration.base.snapback = true
    configuration.base.expandPromptToJson = true
    let run = GenerationEngine.engineRunConfiguration(configuration.base)
    #expect(!run.snapback && !run.expandPromptToJson)
    let template = JSGenerationConfiguration(configuration: .default)
    template.snapback = true
    #expect(!configuration.engineConfiguration(template: template.createGenerationConfiguration()).snapback)
    let fields = JSONValue.fields(of: configuration)
    for key in ["snapback", "snapbackPixelDifference", "snapbackBlur", "snapbackFeather", "snapbackShadeMatch"] {
      #expect(fields[key] == nil, "\(key)")
    }
    #expect(fields["keepUnchangedPixels"] != nil)
  }

  /// There's no Expand Prompt to JSON (the engine links no expander): settings dumps and steps
  /// that name it still load, and it's never written into a step or read back from one.
  @MainActor @Test func expandPromptToJsonIsIgnored() async throws {
    let file = Self.ideogram46File()
    var configuration = try await RemoteBackend.blankConfiguration(for: file)
    configuration.keepUnchangedPixels = true
    SettingsRegistry.apply(dump: ["expandPromptToJson": .bool(true), "keepUnchangedPixels": .bool(false)], to: &configuration)
    #expect(!configuration.keepUnchangedPixels)
    #expect(JSONValue.fields(of: configuration)["expandPromptToJson"] == nil)
    let step = ProjectMapping.Step(
      lineage: 2, logicalTime: 3, model: file, prompt: "p", negativePrompt: "n", seed: 7, tensorId: 100, previewId: 200,
      wallClock: 300, generationTime: 1.5, reason: .generate)
    let node = ProjectMapping.node(for: step, settings: ["expandPromptToJson": .bool(true)])
    #expect(!node.expandPromptToJson)
    #expect(ProjectMapping.dump(of: node)["expandPromptToJson"] == nil)
  }
}
