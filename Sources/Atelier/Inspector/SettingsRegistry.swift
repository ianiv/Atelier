@preconcurrency import _MediaGenerationKit
@preconcurrency import Diffusion
import Foundation
@preconcurrency import LocalImageGenerator

/// MGK's configuration plus the engine settings MGK doesn't expose, which runs that call the
/// engine directly write over the template (`engineConfiguration(template:)`). MGK's fields read
/// and write through it as if it were MGK's own.
@dynamicMemberLookup
nonisolated struct PipelineConfiguration: Sendable {
  var base: MediaGenerationPipeline.Configuration
  /// MiniMax H3's shift for its audio latents.
  var shiftForAudio: Float = 3
  /// MiniMax H3's sparse (Sol) attention, from step `solAttentionStart` on, for H3 video and
  /// H3 Image. The engine ignores it for other models (`LocalImageGenerator.sampler`).
  var usesSolAttention = false
  var solAttentionStart = 2
  var solAttentionTau: Float = 0.5
  /// MiniMax H3 Ref2VA: a reference clip's own soundtrack goes in with it (`<Audio k>: <Video k>`),
  /// as MiniMax's server takes a reference video's original soundtrack (sglang `task_profiles.py`,
  /// the ref2va `video` rule's `audio_tokenizer_encode`). Off, a clip is pictures only, as before
  /// clips brought their sound. Not an engine setting: Atelier reads the soundtrack or leaves it
  /// out (`CreateModel.run`).
  var useClipSound = true
  /// An edit of the canvas image: put back the pixels the edit didn't change
  /// (`Snapback.keepingUnchangedPixels`, a port of Ideogram 4.6's snapback.py). On by default for
  /// Ideogram 4.6 dev only, whose pipeline runs it by default (`ModelDefaults.keepsUnchangedPixels`).
  /// Not an engine setting: Atelier applies it to the decoded image.
  var keepUnchangedPixels = false
  /// A VAE file to decode (and, when it has an encoder, encode) with in place of the model's own;
  /// nil is the model's. A run turns it into the engine's `autoencoderForDecoding` /
  /// `autoencoderForEncoding` after checking it fits (`VAEChoices.override`).
  var autoencoder: String?

  init(_ base: MediaGenerationPipeline.Configuration) { self.base = base }

  subscript<T>(dynamicMember keyPath: KeyPath<MediaGenerationPipeline.Configuration, T>) -> T {
    base[keyPath: keyPath]
  }

  subscript<T>(dynamicMember keyPath: WritableKeyPath<MediaGenerationPipeline.Configuration, T>) -> T {
    get { base[keyPath: keyPath] }
    set { base[keyPath: keyPath] = newValue }
  }
}

/// What the inspector knows about the selected model, for hiding settings it doesn't use.
nonisolated struct ModelTraits: Equatable {
  /// MGK's human-readable version name, e.g. "MOSS Image" or "Stable Diffusion XL Base".
  var version: String
  /// The selected sampler, for settings only some samplers read.
  var sampler: SamplerType?

  /// Whether TeaCache would skip steps (on, with a threshold above 0), for Self-Refine, which the
  /// engine leaves off then.
  var teaCache = false

  /// MiniMax H3 Ref2VA (the model's modifier or a LoRA's, `VideoModel.takesReferences`), which the
  /// version alone doesn't say: what takes reference clips and their sound.
  var isRef2VA = false

  /// A model a server's older list names "Ideogram 4" that the caller found to be Ideogram 4.6 dev
  /// (`Ideogram46.isIdeogram46`).
  var isListedIdeogram46 = false

  /// Ideogram 4.6 dev: MGK's "Ideogram 4.6", or `isListedIdeogram46`.
  var isIdeogram46: Bool { version == "Ideogram 4.6" || isListedIdeogram46 }

  /// The selected scheduler, for Ideogram 4.6 dev's own schedule (`runsIdeogram46Schedule`).
  var scheduler: Denoiser.Scheduler = .samplerDefault

  /// Ideogram 4.6 dev on its own schedule, which follows the image size itself, so the engine
  /// skips Resolution-Dependent Shift (`Ideogram46.usesOwnSchedule`).
  var runsIdeogram46Schedule: Bool { isIdeogram46 && Ideogram46.usesOwnSchedule(sampler: sampler, scheduler: scheduler) }

  init(_ model: MediaGenerationResolvedModel?, sampler: SamplerType? = nil, teaCache: Bool = false) {
    self.init(version: model?.version ?? "", sampler: sampler, teaCache: teaCache)
  }

  /// `version` is MGK's name for it, `ModelZoo.humanReadableNameForVersion`'s.
  init(version: String, sampler: SamplerType? = nil, teaCache: Bool = false) {
    self.version = version
    self.sampler = sampler
    self.teaCache = teaCache
  }

  private static let unet: Set<String> = [
    "Stable Diffusion v1", "Stable Diffusion v2", "Stable Diffusion XL Base",
    "Stable Diffusion XL Refiner", "Segmind Stable Diffusion XL 1B", "Kandinsky v2.1",
    "Stable Video Diffusion", "Stable Cascade (Würstchen v3.0)",
  ]
  private static let videoPrefixes = [
    "Stable Video", "Hunyuan Video", "Wan", "LTX", "Cosmos", "SeedVR", "MiniMax H3", "LongCat",
  ]

  var isUnknown: Bool { version.isEmpty }
  var isUNet: Bool { Self.unet.contains(version) }
  var isSDXL: Bool { version.contains("XL") }
  var isSD1or2: Bool { version == "Stable Diffusion v1" || version == "Stable Diffusion v2" }
  var isSD3: Bool { version.hasPrefix("Stable Diffusion 3") }
  var isFlux1: Bool { version == "FLUX.1" }
  var isVideo: Bool { Self.videoPrefixes.contains { version.hasPrefix($0) } && !isMiniMaxH3Image }
  var isSVD: Bool { version == "Stable Video Diffusion" }
  var isWan: Bool { version.hasPrefix("Wan") }
  /// MiniMax H3 and the files built on it (FastH3, HyperFlow H3), which the engine all runs as
  /// `.minimaxH3`, named "MiniMax H3" (`ModelZoo.humanReadableNameForVersion`).
  var isMiniMaxH3: Bool { version == "MiniMax H3" }
  /// MiniMax H3 Image (`.minimaxH3Image`): the H3 transformer without audio, making one image.
  var isMiniMaxH3Image: Bool { version == "MiniMax H3 Image" }
  /// Models the engine always runs without classifier-free guidance (`isCfgEnabled` returns false
  /// for them), so Guidance would do nothing.
  var isWithoutCFG: Bool { version == "Fibo 2.0" || isMiniMaxH3Image || isIdeogram46 }
  /// Mirrors `ModelZoo.teaCacheCoefficientsForModel`'s built-in table. A custom model's own
  /// coefficients (its specification's `teaCacheCoefficients`, which that function reads first) aren't
  /// seen here, so such a model shows no TeaCache and Self-Refine stays enabled with it on, though
  /// the engine would leave Self-Refine off.
  var hasTeaCache: Bool {
    ["FLUX.1", "Hunyuan Video", "HiDream I1", "MiniMax H3"].contains(version) || isWan
  }
  /// TCD and TCD Trailing are the only samplers that read Strategic Stochastic Sampling.
  var usesTCD: Bool { sampler == .TCD || sampler == .tCDTrailing }
  /// Whether the engine runs the ComfyUI samplers (DPM++ 2M SDE, Res Multistep, Heun, ER-SDE)
  /// for this model: not Stable Cascade's cosine schedule, nor MiniMax H3 video's joint video and
  /// audio latent, which run the nearest Draw Things sampler instead
  /// (`LocalImageGenerator.runsComfySamplers`). The inspector shows them disabled there.
  var runsComfySamplers: Bool { !version.hasPrefix("Stable Cascade") && !isMiniMaxH3 }
  /// Whether Scheduler changes anything (`LocalImageGenerator.sampler(from:)`): the substep
  /// samplers have fixed timesteps and Stable Cascade a cosine schedule of their own.
  var takesScheduler: Bool {
    !version.hasPrefix("Stable Cascade") && sampler != .eulerASubstep
      && sampler != .dPMPPSDESubstep
  }

  /// Whether the engine runs Self-Refine's sub-steps (`LocalImageGenerator.sampler(from:)`).
  var takesSelfRefine: Bool { selfRefineIgnored == nil }

  /// Whether the engine runs the model as video (`ImageGeneratorUtils.isVideoModel`): `isVideo`
  /// without Cosmos 2.5 (Anima and other image models on it) and SeedVR2, which it runs as image
  /// models.
  var isEngineVideo: Bool { isVideo && !version.hasPrefix("Cosmos") && !isSeedVR }
  /// SeedVR2, the upscaler: an image model to the engine, but Self-Refine skips it.
  var isSeedVR: Bool { version.hasPrefix("SeedVR") }

  /// Why the engine would leave Self-Refine off, mirroring `LocalImageGenerator.sampler(from:)`'s
  /// gate: video models (`isEngineVideo`) and SeedVR2, Stable Cascade's cosine schedule (no ComfyUI
  /// samplers), a sampler without `SamplerType.supportsSelfRefine`, and TeaCache, whose skip test
  /// would serve every sub-step at one sigma from its cache. Nil when it runs, otherwise what it
  /// isn't run with. The inspector hides it for video and SeedVR2 and disables it for the rest.
  var selfRefineIgnored: String? {
    if isEngineVideo { return "video models" }
    if isSeedVR { return "SeedVR2" }
    if version.hasPrefix("Stable Cascade") { return "Stable Cascade" }
    if let sampler, !sampler.supportsSelfRefine {
      return SettingsRegistry.samplerTitles[sampler] ?? String(describing: sampler)
    }
    if teaCache, hasTeaCache { return "TeaCache" }
    return nil
  }
}

nonisolated enum SettingSection: String, CaseIterable, Identifiable, Codable {
  case essentials, selfRefine, sampling, loras, hiresFix, refiner, upscaler, video, textEncoders, sdxl,
       imageToImage, tiledDecoding, tiledDiffusion, teaCache, solAttention, cfgZero, output, kandinsky

  var id: String { rawValue }

  var title: String {
    switch self {
    case .essentials: "Essentials"
    case .sampling: "Sampling"
    case .loras: "LoRAs"
    case .hiresFix: "Hires Fix"
    case .refiner: "Refiner"
    case .upscaler: "Upscaler"
    case .video: "Video"
    case .textEncoders: "Text Encoders"
    case .sdxl: "SDXL Conditioning"
    case .imageToImage: "Image to Image"
    case .tiledDecoding: "Tiled Decoding"
    case .tiledDiffusion: "Tiled Diffusion"
    case .teaCache: "TeaCache"
    case .solAttention: "Sol Attention"
    case .cfgZero: "CFG-Zero*"
    case .selfRefine: "Self-Refine"
    case .output: "Output"
    case .kandinsky: "Image Prior"
    }
  }

  /// Sections added after layouts could save a `sectionOrder`, placed after their registry
  /// predecessor when a saved order leaves them out (`InspectorLayout.sections`).
  static let addedLater: [SettingSection] = [.selfRefine]

  /// The Bool setting shown as the section header's enable checkbox, for feature sections.
  var featureToggle: String? {
    switch self {
    case .hiresFix: "hiresFix"
    case .tiledDecoding: "tiledDecoding"
    case .tiledDiffusion: "tiledDiffusion"
    case .teaCache: "teaCache"
    case .solAttention: "usesSolAttention"
    case .cfgZero: "cfgZeroStar"
    case .selfRefine: "selfRefine"
    default: nil
    }
  }

  /// The file setting whose None/picked state the header checkbox stands for (no Bool exists).
  var enableSetting: String? {
    switch self {
    case .refiner: "refinerModel"
    case .upscaler: "upscaler"
    default: nil
    }
  }
}

nonisolated struct SettingOption: Hashable {
  var value: JSONValue
  var title: String
}

/// What the inspector needs to build option lists that depend on the machine.
struct SettingContext {
  var models: [MediaGenerationResolvedModel]
  /// File names in the models directory, listed once per reload (it may be a slow external disk).
  var files: [String]
  /// The selected model's name, for help text.
  var modelName: String?
  /// The VAE files the selected model can use, nil until they've been looked for.
  var vae: VAEChoices.Offer?
}

enum SettingControl {
  case toggle
  case integer(ClosedRange<Int>, step: Int)
  case slider(ClosedRange<Double>, step: Double, digits: Int)
  case choice([SettingOption])
  /// A file picked from the models directory; `.null` means none.
  case file(@Sendable (SettingContext) -> [SettingOption])
  case text
  case size
  case loras
  /// A video's length: frame counts the model takes, shown with their duration.
  case frames
}

/// One inspector setting: how to show it and how to read and write it on a configuration.
/// Values travel as `JSONValue` so presets, history sidecars and changed-checks share one format.
struct SettingDescriptor: Identifiable {
  /// The `Configuration` property name (stable; used in layouts, presets and sidecars).
  let id: String
  let title: String
  let help: String
  let section: SettingSection
  var control: SettingControl
  var keywords: [String] = []
  let applies: (ModelTraits) -> Bool
  /// Shown, since the model family uses it, but disabled because this model ignores it
  /// (Resolution-Dependent Shift on MiniMax H3 Image, which `ModelZoo.isResolutionDependentShiftAvailable`
  /// doesn't list). Values still read and write as usual.
  var hasNoEffect: (ModelTraits) -> Bool = { _ in false }
  /// The same for one choice of a picker: shown, but disabled because this model can't run it
  /// (the ComfyUI samplers on Stable Cascade and MiniMax H3 video).
  var optionHasNoEffect: (ModelTraits, JSONValue) -> Bool = { _, _ in false }
  let get: (PipelineConfiguration) -> JSONValue
  var set: (inout PipelineConfiguration, JSONValue) -> Void
  /// Reads this setting from a sidecar's configuration dump (keyed by property name).
  var read: ([String: JSONValue]) -> JSONValue? = { _ in nil }
  /// A line the inspector shows under the row, worked out from the screen (Strength's steps).
  var hint: (@MainActor (CreateModel) -> SettingHint?)?
  /// What the row's help adds, worked out from the screen (the canvas, its mask, the mode), and
  /// whether it disables the row; nil when there's nothing to say. Only this row reads that
  /// state, so the rest of the inspector doesn't redraw as the canvas pans or a mask is painted.
  var screenNote: (@MainActor (CreateModel) -> ScreenNote?)?
  /// For a file setting: what its no-file choice reads (VAE's "Model Default (…)"); nil reads
  /// None.
  var noneTitle: ((SettingContext) -> String)?
  /// For a file setting: why there's nothing to pick, which disables the row while it's on its
  /// no-file choice; nil when there is.
  var unavailable: ((SettingContext) -> String?)?
  /// For a file setting: how a current value its options don't list reads (a missing file).
  var unlistedTitle: ((SettingContext, String) -> String)?

  var isFeatureToggle: Bool { section.featureToggle == id }

  func withoutEffect(when condition: @escaping (ModelTraits) -> Bool) -> SettingDescriptor {
    var descriptor = self
    descriptor.hasNoEffect = condition
    return descriptor
  }

  func withoutEffect(forOption condition: @escaping (ModelTraits, JSONValue) -> Bool) -> SettingDescriptor {
    var descriptor = self
    descriptor.optionHasNoEffect = condition
    return descriptor
  }

  /// What a disabled row or header (`hasNoEffect`) adds to its help: for Self-Refine, what it
  /// isn't run with (the sampler, TeaCache, Stable Cascade); otherwise the model it does nothing on.
  func noEffectNote(_ traits: ModelTraits, modelName: String?) -> String {
    if section == .selfRefine, let reason = traits.selfRefineIgnored { return "Not run with \(reason)." }
    if id == "resolutionDependentShift", traits.runsIdeogram46Schedule {
      return "Not used with DDIM Trailing and the sampler's own schedule, which already follows the image size on this model."
    }
    return "Has no effect on \(modelName ?? "this model")."
  }

  func hinted(_ hint: @escaping @MainActor (CreateModel) -> SettingHint?) -> SettingDescriptor {
    var descriptor = self
    descriptor.hint = hint
    return descriptor
  }

  /// A `screenNote`: its text, and whether the row is disabled for it or stays enabled, so it
  /// can be set ahead of when it takes effect.
  struct ScreenNote: Equatable {
    var text: String
    var disables: Bool
  }

  func noted(_ note: @escaping @MainActor (CreateModel) -> ScreenNote?) -> SettingDescriptor {
    var descriptor = self
    descriptor.screenNote = note
    return descriptor
  }

  func matches(_ query: String) -> Bool {
    ([title, id, help, section.title] + keywords).contains {
      $0.localizedCaseInsensitiveContains(query)
    }
  }
}

enum SettingsRegistry {
  static let all: [SettingDescriptor] = build()
  static let byID: [String: SettingDescriptor] = Dictionary(
    uniqueKeysWithValues: all.map { ($0.id, $0) })

  static func descriptors(in section: SettingSection) -> [SettingDescriptor] {
    all.filter { $0.section == section }
  }

  /// Writes every registry setting found in a sidecar's configuration dump onto `configuration`.
  static func apply(dump: [String: JSONValue], to configuration: inout PipelineConfiguration) {
    for descriptor in all {
      if let value = descriptor.read(dump) { descriptor.set(&configuration, value) }
    }
  }

  nonisolated static let samplerTitles: [SamplerType: String] = [
    .dPMPP2MKarras: "DPM++ 2M Karras", .eulerA: "Euler A", .DDIM: "DDIM", .PLMS: "PLMS",
    .dPMPPSDEKarras: "DPM++ SDE Karras", .uniPC: "UniPC", .LCM: "LCM",
    .eulerASubstep: "Euler A Substep", .dPMPPSDESubstep: "DPM++ SDE Substep", .TCD: "TCD",
    .eulerATrailing: "Euler A Trailing", .dPMPPSDETrailing: "DPM++ SDE Trailing",
    .DPMPP2MAYS: "DPM++ 2M AYS", .eulerAAYS: "Euler A AYS", .DPMPPSDEAYS: "DPM++ SDE AYS",
    .dPMPP2MTrailing: "DPM++ 2M Trailing", .dDIMTrailing: "DDIM Trailing",
    .uniPCTrailing: "UniPC Trailing", .uniPCAYS: "UniPC AYS", .tCDTrailing: "TCD Trailing",
    .DPMPP2MSDE: "DPM++ 2M SDE", .resMultistep: "Res Multistep", .heun: "Heun", .ERSDE: "ER-SDE",
  ]

  /// Scheduler titles, as ComfyUI's scheduler names read in its menus.
  static let schedulerTitles: [Denoiser.Scheduler: String] = [
    .samplerDefault: "Sampler's Own", .simple: "Simple", .sgmUniform: "SGM Uniform",
    .normal: "Normal", .karras: "Karras", .exponential: "Exponential",
    .linearQuadratic: "Linear Quadratic", .beta: "Beta",
  ]

  // MARK: - Building

  private typealias KP<T> = WritableKeyPath<PipelineConfiguration, T>
  private static let always: (ModelTraits) -> Bool = { _ in true }

  private static func toggle(
    _ id: String, _ kp: KP<Bool>, _ title: String, _ section: SettingSection, _ help: String,
    keywords: [String] = [], applies: @escaping (ModelTraits) -> Bool = always
  ) -> SettingDescriptor {
    SettingDescriptor(
      id: id, title: title, help: help, section: section, control: .toggle, keywords: keywords,
      applies: applies, get: { .bool($0[keyPath: kp]) },
      set: { if case .bool(let v) = $1 { $0[keyPath: kp] = v } },
      read: { $0[id] })
  }

  private static func integer(
    _ id: String, _ kp: KP<Int>, _ title: String, _ section: SettingSection, _ help: String,
    range: ClosedRange<Int>, step: Int = 1, keywords: [String] = [],
    applies: @escaping (ModelTraits) -> Bool = always
  ) -> SettingDescriptor {
    SettingDescriptor(
      id: id, title: title, help: help, section: section, control: .integer(range, step: step),
      keywords: keywords, applies: applies, get: { .number(Double($0[keyPath: kp])) },
      set: { if let v = $1.doubleValue { $0[keyPath: kp] = Int(v.rounded()) } },
      read: { $0[id] })
  }

  /// `minimum`, when given, is a floor every value is raised to however it arrives (typed, a
  /// preset, a saved step or image, an agent), not just the slider's.
  private static func float(
    _ id: String, _ kp: KP<Float>, _ title: String, _ section: SettingSection, _ help: String,
    range: ClosedRange<Double>, step: Double, digits: Int = 1, minimum: Double? = nil, keywords: [String] = [],
    applies: @escaping (ModelTraits) -> Bool = always
  ) -> SettingDescriptor {
    SettingDescriptor(
      id: id, title: title, help: help, section: section,
      control: .slider(range, step: step, digits: digits), keywords: keywords, applies: applies,
      get: { JSONValue($0[keyPath: kp]) },
      set: { if let v = $1.doubleValue { $0[keyPath: kp] = Float(raised(v, to: minimum)) } },
      read: { $0[id] })
  }

  /// `value`, or `minimum` when it's lower (or not a number).
  static func raised(_ value: Double, to minimum: Double?) -> Double {
    guard let minimum else { return value }
    return value >= minimum ? value : minimum
  }

  /// Self-Refine is an image feature: models the engine runs as video, and SeedVR2, don't show it.
  private static let selfRefineApplies: (ModelTraits) -> Bool = { !$0.isEngineVideo && !$0.isSeedVR }

  private static let selfRefineSupport =
    "Works with Euler A, DDIM and DPM++ 2M (with their Trailing and AYS forms), DPM++ 2M SDE, Res "
      + "Multistep, Heun and ER-SDE; not with Euler A Substep, LCM, TCD, UniPC, PLMS, the DPM++ SDE "
      + "samplers, Stable Cascade or TeaCache."

  /// The lowest Shift: at 0 every flow model's schedule collapses to sigma 0 and the run comes
  /// out as NaN (the shift's s·σ / (1 + (s − 1)·σ) is 0 for every σ below 1).
  static let minimumShift = 0.1

  private static func choice<E: CaseIterable & Hashable>(
    _ id: String, _ kp: KP<E>, _ title: String, _ section: SettingSection, _ help: String,
    titles: [E: String] = [:], keywords: [String] = [],
    applies: @escaping (ModelTraits) -> Bool = always
  ) -> SettingDescriptor {
    let options = E.allCases.map {
      SettingOption(value: .string(String(describing: $0)), title: titles[$0] ?? String(describing: $0))
    }
    return SettingDescriptor(
      id: id, title: title, help: help, section: section, control: .choice(options),
      keywords: keywords, applies: applies, get: { .string(String(describing: $0[keyPath: kp])) },
      set: { configuration, value in
        guard case .string(let name) = value,
              let match = E.allCases.first(where: { String(describing: $0) == name })
        else { return }
        configuration[keyPath: kp] = match
      },
      read: { $0[id] })
  }

  private static func text(
    _ id: String, _ kp: KP<String?>, _ title: String, _ section: SettingSection, _ help: String,
    keywords: [String] = [], applies: @escaping (ModelTraits) -> Bool = always
  ) -> SettingDescriptor {
    SettingDescriptor(
      id: id, title: title, help: help, section: section, control: .text, keywords: keywords,
      applies: applies, get: { $0[keyPath: kp].map(JSONValue.string) ?? .null },
      set: { configuration, value in
        if case .string(let text) = value, !text.isEmpty {
          configuration[keyPath: kp] = text
        } else {
          configuration[keyPath: kp] = nil
        }
      },
      read: { $0[id] })
  }

  private static func file(
    _ id: String, _ kp: KP<String?>, _ title: String, _ section: SettingSection, _ help: String,
    keywords: [String] = [], applies: @escaping (ModelTraits) -> Bool = always,
    options: @escaping @Sendable (SettingContext) -> [SettingOption]
  ) -> SettingDescriptor {
    var descriptor = text(id, kp, title, section, help, keywords: keywords, applies: applies)
    descriptor.control = .file(options)
    return descriptor
  }

  /// Model-directory files whose names contain any of `fragments`.
  private static func files(matching fragments: [String]) -> @Sendable (SettingContext) -> [SettingOption] {
    { context in
      context.files.filter { name in
        name.hasSuffix(".ckpt") && fragments.contains { name.localizedCaseInsensitiveContains($0) }
      }.sorted().map { SettingOption(value: .string($0), title: $0) }
    }
  }

  private static func build() -> [SettingDescriptor] {
    let flow: (ModelTraits) -> Bool = { $0.isUnknown || !$0.isUNet }
    let video: (ModelTraits) -> Bool = { $0.isUnknown || $0.isVideo }
    let svd: (ModelTraits) -> Bool = { $0.isSVD }
    let sdxl: (ModelTraits) -> Bool = { $0.isSDXL }
    let clipL: (ModelTraits) -> Bool = { $0.isSDXL || $0.isSD3 || $0.isFlux1 }
    let t5: (ModelTraits) -> Bool = { $0.isSD3 || $0.isFlux1 }
    let kandinsky: (ModelTraits) -> Bool = { $0.version == "Kandinsky v2.1" }

    let size = SettingDescriptor(
      id: "size", title: "Size", help: "Output width and height in pixels, in steps of 64.",
      section: .essentials, control: .size, keywords: ["width", "height", "aspect", "megapixels"],
      applies: always,
      get: { .object(["width": .number(Double($0.width)), "height": .number(Double($0.height))]) },
      set: { configuration, value in
        guard case .object(let size) = value,
              let width = size["width"]?.doubleValue, let height = size["height"]?.doubleValue
        else { return }
        configuration.width = Int(width)
        configuration.height = Int(height)
      },
      read: { dump in
        guard let width = dump["width"], let height = dump["height"] else { return nil }
        return .object(["width": width, "height": height])
      })

    let loras = SettingDescriptor(
      id: "loras", title: "LoRAs", help: "LoRA files applied on top of the model, with weights.",
      section: .loras, control: .loras, keywords: ["lora", "style"], applies: always,
      get: { configuration in
        .array(configuration.loras.map { lora in
          .object([
            "file": lora.file.map(JSONValue.string) ?? .null,
            "weight": JSONValue(lora.weight),
            "mode": .string(String(describing: lora.mode)),
          ])
        })
      },
      set: { configuration, value in
        guard case .array(let entries) = value else { return }
        configuration.loras = entries.compactMap { entry in
          guard case .object(let fields) = entry, case .string(let file)? = fields["file"]
          else { return nil }
          let weight = fields["weight"]?.doubleValue.map(Float.init) ?? 1
          var mode = LoRAMode.all
          if case .string(let name)? = fields["mode"],
             let match = LoRAMode.allCases.first(where: { String(describing: $0) == name })
          {
            mode = match
          }
          return LoRA(file: file, weight: weight, mode: mode)
        }
      },
      read: { $0["loras"] })

    var vae = file(
      "autoencoder", \.autoencoder, "VAE", .essentials,
      "Decodes the result with another VAE made for this kind of model, and encodes input images with it when it has an encoder. A decoder-only VAE keeps the model's own encoder.",
      keywords: ["vae", "decoder", "autoencoder"]
    ) { context in
      (context.vae?.options ?? []).map {
        SettingOption(value: .string($0.file), title: $0.decoderOnly ? "\($0.name) (decoder only)" : $0.name)
      }
    }
    vae.set = { configuration, value in
      if case .string(let file) = value { configuration.autoencoder = VAEChoices.validFile(file) } else { configuration.autoencoder = nil }
    }
    vae.noneTitle = { context in
      context.vae?.modelDefault.map { "Model Default (\(VAEChoices.name(of: $0)))" } ?? "Model Default"
    }
    vae.unavailable = { context in
      guard let offer = context.vae else { return "" }
      if let reason = offer.unavailableReason { return reason }
      if offer.modelDefault == nil { return "This model has no VAE." }
      return offer.options.isEmpty ? "No other VAEs fit \(context.modelName ?? "this model")." : nil
    }
    vae.unlistedTitle = { context, file in
      let name = context.vae?.names[file] ?? VAEChoices.name(of: file)
      if file == context.vae?.modelDefault { return name }
      return context.files.contains(file) ? "\(name) (doesn't fit)" : "\(name) (missing)"
    }

    return [
      // Essentials
      size,
      integer(
        "steps", \.steps, "Steps", .essentials,
        "Number of denoising steps. More is slower and usually finer.", range: 1...150),
      float(
        "guidanceScale", \.guidanceScale, "Guidance", .essentials,
        "How strongly the image follows the prompt (CFG scale).", range: 0...30, step: 0.5,
        keywords: ["cfg", "text guidance"], applies: { !$0.isWithoutCFG }),
      choice(
        "sampler", \.sampler, "Sampler", .essentials, "The sampling algorithm and its noise schedule.",
        titles: samplerTitles
      ).withoutEffect(forOption: { traits, value in
        guard !traits.runsComfySamplers, case .string(let name) = value else { return false }
        return SamplerType.allCases.first { String(describing: $0) == name }?.comfySampler != nil
      }),
      choice(
        "scheduler", \.scheduler, "Scheduler", .essentials,
        "How the sampler spaces its steps. Sampler's Own keeps the sampler's schedule (Karras, Trailing, …).",
        titles: schedulerTitles, keywords: ["schedule", "sigmas", "karras", "beta", "comfyui"],
        applies: { $0.takesScheduler }),
      vae,
      loras,

      // Sampling
      float(
        "shift", \.shift, "Shift", .sampling,
        "Shifts the noise schedule toward high noise; flow models like 3 to 6.", range: minimumShift...12,
        step: 0.1, minimum: minimumShift, applies: flow),
      toggle(
        "resolutionDependentShift", \.resolutionDependentShift, "Resolution-Dependent Shift",
        .sampling, "Scale the shift with image size. Off uses Shift as is.",
        applies: flow
      ).withoutEffect { $0.isMiniMaxH3Image || $0.runsIdeogram46Schedule },
      float(
        "shiftForAudio", \.shiftForAudio, "Audio Shift", .sampling,
        "Shifts the soundtrack's noise schedule, as Shift does the video's.", range: 0...12,
        step: 0.1, applies: { $0.isMiniMaxH3 }),
      // `LocalImageGenerator.emptyPictureSteps` (KJNodes' "text with empty image"); the engine reads
      // it only for text to image, with nothing on the canvas or moodboard.
      integer(
        "emptyPictureSteps", \.emptyPictureSteps, "Empty Picture Steps", .sampling,
        "For these first steps of text to image, the model also sees an empty picture, as when it "
          + "edits. Gives softer, more natural detail: fewer over-sharpened faces and textures. The "
          + "composition comes out differently. Not used with a canvas image or moodboard. 0 turns "
          + "it off.",
        range: 0...10, keywords: ["empty image", "soft", "sharp", "edit mode", "kjnodes"],
        applies: { $0.isMiniMaxH3Image }),
      choice(
        "seedMode", \.seedMode, "Seed Mode", .sampling,
        "How the seed turns into noise. Scale Alike keeps compositions similar across sizes.",
        titles: [
          .legacy: "Legacy", .torchCpuCompatible: "Torch CPU Compatible",
          .scaleAlike: "Scale Alike", .nvidiaGpuCompatible: "NVIDIA GPU Compatible",
        ]),
      integer(
        "clipSkip", \.clipSkip, "CLIP Skip", .sampling,
        "Skip the last CLIP layers when encoding the prompt. Some anime models want 2.",
        range: 1...23, applies: { $0.isSD1or2 || $0.isSDXL }),
      float(
        "sharpness", \.sharpness, "Sharpness", .sampling,
        "Adds detail during sampling. 0 is off.", range: 0...30, step: 0.1),
      float(
        "stochasticSamplingGamma", \.stochasticSamplingGamma, "Strategic Stochastic Sampling",
        .sampling, "Noise injected per step by the TCD samplers.", range: 0...1, step: 0.01,
        digits: 2, keywords: ["tcd", "gamma", "sss"], applies: { $0.usesTCD }),
      toggle(
        "speedUpWithGuidanceEmbed", \.speedUpWithGuidanceEmbed, "Speed Up With Guidance Embed",
        .sampling, "Use the distilled guidance embedding instead of a second CFG pass.",
        applies: { $0.isFlux1 || $0.version == "Hunyuan Video" }),
      float(
        "guidanceEmbed", \.guidanceEmbed, "Guidance Embed", .sampling,
        "Distilled guidance strength when Speed Up With Guidance Embed is on.", range: 0...30,
        step: 0.5, applies: { $0.isFlux1 || $0.version == "Hunyuan Video" }),
      toggle(
        "zeroNegativePrompt", \.zeroNegativePrompt, "Zero Negative Prompt", .sampling,
        "Use a zeroed embedding when the negative prompt is empty.", applies: sdxl),

      // Hires fix
      toggle(
        "hiresFix", \.hiresFix, "Hires Fix", .hiresFix,
        "Renders small, then upscales and runs a second sampling pass."),
      integer(
        "hiresFixWidth", \.hiresFixWidth, "First Pass Width", .hiresFix,
        "Width of the first, smaller pass.", range: 64...2048, step: 64),
      integer(
        "hiresFixHeight", \.hiresFixHeight, "First Pass Height", .hiresFix,
        "Height of the first, smaller pass.", range: 64...2048, step: 64),
      float(
        "hiresFixStrength", \.hiresFixStrength, "Second Pass Strength", .hiresFix,
        "How much the second pass may change the upscaled image.", range: 0...1, step: 0.01,
        digits: 2),

      // Refiner
      file(
        "refinerModel", \.refinerModel, "Refiner Model", .refiner,
        "A second model that finishes the last part of sampling.", keywords: ["refiner"]
      ) { context in
        context.models.map { SettingOption(value: .string($0.file), title: $0.name) }
      },
      float(
        "refinerStart", \.refinerStart, "Refiner Start", .refiner,
        "Fraction of the steps after which the refiner takes over.", range: 0...1, step: 0.01,
        digits: 2),

      // Upscaler
      file(
        "upscaler", \.upscaler, "Upscaler", .upscaler, "Upscale the result with an ESRGAN model.",
        options: files(matching: ["esrgan", "upscaler", "ultrasharp", "remacri", "4x_", "2x_"])),
      integer(
        "upscalerScaleFactor", \.upscalerScaleFactor, "Scale Factor", .upscaler,
        "Upscale factor; 0 uses the upscaler's native scale.", range: 0...4),
      file(
        "faceRestoration", \.faceRestoration, "Face Restoration", .output,
        "Restore faces with a GFPGAN or RestoreFormer model.",
        options: files(matching: ["restoreformer", "gfpgan"])),

      // Video
      {
        var length = integer(
          "numFrames", \.numFrames, "Length", .video,
          "How long the video is, in frames. Each model takes some frame counts only; the length snaps to them.",
          range: 1...1000, keywords: ["frames", "duration", "seconds"], applies: video)
        length.control = .frames
        return length
      }(),
      integer(
        "fps", \.fps, "FPS", .video,
        "Frames per second Stable Video Diffusion is told the video plays at; the clip plays at it too.",
        range: 1...60, applies: svd),
      toggle(
        "useClipSound", \.useClipSound, "Use Clip's Sound", .video,
        "A reference clip's own sound goes in with it, labelled Audio beside its Video, so the new "
          + "video can follow its voices and sounds. Off, the clip is pictures only. Clips without "
          + "sound aren't affected.",
        keywords: ["audio", "soundtrack", "reference video", "ref2va"], applies: { $0.isRef2VA }),
      integer(
        "motionScale", \.motionScale, "Motion Scale", .video, "Amount of motion (SVD motion bucket).",
        range: 0...255, applies: svd),
      float(
        "guidingFrameNoise", \.guidingFrameNoise, "Guiding Frame Noise", .video,
        "Noise added to the start frame (SVD conditioning augmentation).", range: 0...1,
        step: 0.01, digits: 2, applies: svd),
      float(
        "startFrameGuidance", \.startFrameGuidance, "Start Frame Guidance", .video,
        "Guidance at the first frame; ramps to Guidance at the last.", range: 0...30, step: 0.5,
        applies: svd),
      integer(
        "causalInference", \.causalInference, "Causal Inference", .video,
        "Generate in overlapping chunks of this many latent frames; 0 is off.", range: 0...129,
        applies: { $0.isWan }),
      integer(
        "causalInferencePad", \.causalInferencePad, "Causal Inference Pad", .video,
        "Extra latent frames of context per chunk.", range: 0...129, applies: { $0.isWan }),
      integer(
        "stage2Steps", \.stage2Steps, "Stage 2 Steps", .video, "Steps for the second stage.",
        range: 1...150, keywords: ["stage 2"],
        applies: { $0.version.hasPrefix("Stable Cascade") || $0.version.hasPrefix("LTX") }),
      float(
        "stage2Guidance", \.stage2Guidance, "Stage 2 Guidance", .video,
        "Guidance for the second stage.", range: 0...30, step: 0.5,
        applies: { $0.version.hasPrefix("Stable Cascade") || $0.version.hasPrefix("LTX") }),
      float(
        "stage2Shift", \.stage2Shift, "Stage 2 Shift", .video, "Shift for the second stage.",
        range: 0...12, step: 0.1,
        applies: { $0.version.hasPrefix("Stable Cascade") || $0.version.hasPrefix("LTX") }),

      // Text encoders
      toggle(
        "t5TextEncoder", \.t5TextEncoder, "T5 Text Encoder", .textEncoders,
        "Encode the prompt with T5 as well as CLIP.", applies: { $0.isSD3 }),
      toggle(
        "separateClipL", \.separateClipL, "Separate CLIP-L Prompt", .textEncoders,
        "Give CLIP-L its own prompt.", applies: clipL),
      text(
        "clipLText", \.clipLText, "CLIP-L Prompt", .textEncoders,
        "Prompt for CLIP-L when Separate CLIP-L Prompt is on.", applies: clipL),
      toggle(
        "separateOpenClipG", \.separateOpenClipG, "Separate OpenCLIP-G Prompt", .textEncoders,
        "Give OpenCLIP-G its own prompt.", applies: { $0.isSDXL || $0.isSD3 }),
      text(
        "openClipGText", \.openClipGText, "OpenCLIP-G Prompt", .textEncoders,
        "Prompt for OpenCLIP-G when Separate OpenCLIP-G Prompt is on.",
        applies: { $0.isSDXL || $0.isSD3 }),
      toggle(
        "separateT5", \.separateT5, "Separate T5 Prompt", .textEncoders,
        "Give T5 its own prompt.", applies: t5),
      text(
        "t5Text", \.t5Text, "T5 Prompt", .textEncoders,
        "Prompt for T5 when Separate T5 Prompt is on.", applies: t5),
      float(
        "clipWeight", \.clipWeight, "CLIP Weight", .kandinsky, "Weight of the CLIP image embedding.",
        range: 0...1, step: 0.01, digits: 2, applies: kandinsky),
      integer(
        "imagePriorSteps", \.imagePriorSteps, "Image Prior Steps", .kandinsky,
        "Steps for the image prior.", range: 1...150, applies: kandinsky),
      toggle(
        "negativePromptForImagePrior", \.negativePromptForImagePrior,
        "Negative Prompt for Image Prior", .kandinsky,
        "Use the negative prompt in the image prior too.", applies: kandinsky),

      // SDXL conditioning
      float(
        "aestheticScore", \.aestheticScore, "Aesthetic Score", .sdxl,
        "Refiner conditioning: target aesthetic score.", range: 0...10, step: 0.5, applies: sdxl),
      float(
        "negativeAestheticScore", \.negativeAestheticScore, "Negative Aesthetic Score", .sdxl,
        "Refiner conditioning for the negative prompt.", range: 0...10, step: 0.5, applies: sdxl),
      integer(
        "originalImageWidth", \.originalImageWidth, "Original Width", .sdxl,
        "Size conditioning; 0 uses the output width.", range: 0...4096, step: 64, applies: sdxl),
      integer(
        "originalImageHeight", \.originalImageHeight, "Original Height", .sdxl,
        "Size conditioning; 0 uses the output height.", range: 0...4096, step: 64, applies: sdxl),
      integer(
        "targetImageWidth", \.targetImageWidth, "Target Width", .sdxl,
        "Target size conditioning; 0 uses the output width.", range: 0...4096, step: 64,
        applies: sdxl),
      integer(
        "targetImageHeight", \.targetImageHeight, "Target Height", .sdxl,
        "Target size conditioning; 0 uses the output height.", range: 0...4096, step: 64,
        applies: sdxl),
      integer(
        "negativeOriginalImageWidth", \.negativeOriginalImageWidth, "Negative Original Width",
        .sdxl, "Size conditioning for the negative prompt; 0 uses the default.", range: 0...4096,
        step: 64, applies: sdxl),
      integer(
        "negativeOriginalImageHeight", \.negativeOriginalImageHeight, "Negative Original Height",
        .sdxl, "Size conditioning for the negative prompt; 0 uses the default.", range: 0...4096,
        step: 64, applies: sdxl),
      integer(
        "cropTop", \.cropTop, "Crop Top", .sdxl, "Crop conditioning, in pixels.", range: 0...4096,
        step: 64, applies: sdxl),
      integer(
        "cropLeft", \.cropLeft, "Crop Left", .sdxl, "Crop conditioning, in pixels.",
        range: 0...4096, step: 64, applies: sdxl),

      // Image to image
      float(
        "strength", \.strength, "Strength", .imageToImage,
        "How much an input image may change. 1 ignores it.", range: 0...1, step: 0.01, digits: 2,
        keywords: ["denoise", "img2img"]
      ).hinted { $0.strengthHint },
      float(
        "imageGuidanceScale", \.imageGuidanceScale, "Image Guidance", .imageToImage,
        "How closely edit models follow the input image.", range: 0...30, step: 0.1),
      float(
        "maskBlur", \.maskBlur, "Mask Blur", .imageToImage, "Feathering of the inpainting mask.",
        range: 0...50, step: 0.5, keywords: ["inpaint"]),
      integer(
        "maskBlurOutset", \.maskBlurOutset, "Mask Blur Outset", .imageToImage,
        "Grow (or shrink) the mask before blurring, in pixels.", range: -100...100,
        keywords: ["inpaint"]),
      toggle(
        "keepUnchangedPixels", \.keepUnchangedPixels, "Keep Unchanged Pixels", .imageToImage,
        "After an edit of the canvas, the pixels the edit didn't change are put back from the canvas "
          + "image, so they stay exactly as they were; changed areas blend into them over about 60 "
          + "pixels. Meant for local edits: it can partly undo a restyle or relight of the whole "
          + "picture. Off, the whole image is as the model made it.",
        keywords: ["snapback", "edit", "preserve", "restore"], applies: { !$0.isEngineVideo && !$0.isSeedVR }
      ).noted { model in model.keepUnchangedPixelsSkip.map(Snapback.rowNote) },
      toggle(
        "preserveOriginalAfterInpaint", \.preserveOriginalAfterInpaint,
        "Preserve Original After Inpaint", .imageToImage,
        "Paste the unmasked original back over the result.", keywords: ["inpaint"]),

      // Tiled decoding
      toggle(
        "tiledDecoding", \.tiledDecoding, "Tiled Decoding", .tiledDecoding,
        "Decode the image in tiles to save memory at large sizes.", keywords: ["vae", "memory"]),
      integer(
        "decodingTileWidth", \.decodingTileWidth, "Tile Width", .tiledDecoding,
        "Decoding tile width in pixels.", range: 128...2048, step: 64),
      integer(
        "decodingTileHeight", \.decodingTileHeight, "Tile Height", .tiledDecoding,
        "Decoding tile height in pixels.", range: 128...2048, step: 64),
      integer(
        "decodingTileOverlap", \.decodingTileOverlap, "Tile Overlap", .tiledDecoding,
        "Overlap between decoding tiles in pixels.", range: 64...1024, step: 64),

      // Tiled diffusion
      toggle(
        "tiledDiffusion", \.tiledDiffusion, "Tiled Diffusion", .tiledDiffusion,
        "Sample in tiles to make images larger than the model handles at once.",
        keywords: ["memory"]),
      integer(
        "diffusionTileWidth", \.diffusionTileWidth, "Tile Width", .tiledDiffusion,
        "Diffusion tile width in pixels.", range: 256...4096, step: 64),
      integer(
        "diffusionTileHeight", \.diffusionTileHeight, "Tile Height", .tiledDiffusion,
        "Diffusion tile height in pixels.", range: 256...4096, step: 64),
      integer(
        "diffusionTileOverlap", \.diffusionTileOverlap, "Tile Overlap", .tiledDiffusion,
        "Overlap between diffusion tiles in pixels.", range: 64...1024, step: 64),

      // TeaCache
      toggle(
        "teaCache", \.teaCache, "TeaCache", .teaCache,
        "Skip steps whose output barely changes. Faster, slightly less detail.",
        keywords: ["speed", "cache"], applies: { $0.hasTeaCache }),
      integer(
        "teaCacheStart", \.teaCacheStart, "Start Step", .teaCache,
        "First step where skipping is allowed.", range: 0...150, applies: { $0.hasTeaCache }),
      integer(
        "teaCacheEnd", \.teaCacheEnd, "End Step", .teaCache,
        "Last step where skipping is allowed; -1 means the end.", range: -1...150,
        applies: { $0.hasTeaCache }),
      float(
        "teaCacheThreshold", \.teaCacheThreshold, "Threshold", .teaCache,
        "Higher skips more steps.", range: 0...1, step: 0.01, digits: 2,
        applies: { $0.hasTeaCache }),
      integer(
        "teaCacheMaxSkipSteps", \.teaCacheMaxSkipSteps, "Max Skipped Steps", .teaCache,
        "Most consecutive steps that may be skipped.", range: 1...50,
        applies: { $0.hasTeaCache }),

      // Sol Attention
      toggle(
        "usesSolAttention", \.usesSolAttention, "Sol Attention", .solAttention,
        "Sparse attention for MiniMax H3 and H3 Image. Much faster on long or large videos and "
          + "large images, with a small quality cost; little gain below about 4 megapixels.",
        keywords: ["speed", "attention", "sparse"], applies: { $0.isMiniMaxH3 || $0.isMiniMaxH3Image }),
      integer(
        "solAttentionStart", \.solAttentionStart, "Start Step", .solAttention,
        "Steps before this one use full attention.", range: 0...1000,
        applies: { $0.isMiniMaxH3 || $0.isMiniMaxH3Image }),
      float(
        "solAttentionTau", \.solAttentionTau, "Tau", .solAttention,
        "How picky it is about what gets full attention. Higher is faster, with more quality "
          + "cost; lower is closer to full attention.",
        range: 0...4, step: 0.05, digits: 2, applies: { $0.isMiniMaxH3 || $0.isMiniMaxH3Image }),

      // CFG-Zero*
      toggle(
        "cfgZeroStar", \.cfgZeroStar, "CFG-Zero*", .cfgZero,
        "Rescale guidance and zero the first steps; helps flow models at high guidance.",
        keywords: ["cfg zero"], applies: flow),
      integer(
        "cfgZeroInitSteps", \.cfgZeroInitSteps, "Zero Init Steps", .cfgZero,
        "Number of initial steps whose output is zeroed.", range: 0...20, applies: flow),

      // Self-Refine (shown below Essentials; predict-and-perturb, "Self-Refining Video Sampling", arXiv 2601.18577):
      // hidden for video models, disabled where the engine leaves it off (`selfRefineIgnored`).
      toggle(
        "selfRefine", \.selfRefine, "Self-Refine", .selfRefine,
        "At the chosen steps, re-noise the prediction and run the model again a few times, keeping "
          + "what settles. Finer structure, at one more model pass (guidance included) per sub-step. "
          + selfRefineSupport,
        keywords: ["refine", "predict and perturb", "quality"], applies: selfRefineApplies
      ).withoutEffect { !$0.takesSelfRefine },
      integer(
        "selfRefineStart", \.selfRefineStart, "Start Step", .selfRefine,
        "First step to refine; 0 is the first step.", range: 0...150, applies: selfRefineApplies
      ).withoutEffect { !$0.takesSelfRefine },
      integer(
        "selfRefineEnd", \.selfRefineEnd, "End Step", .selfRefine,
        "Last step to refine (included); past the last step means the last step.", range: 0...150,
        applies: selfRefineApplies
      ).withoutEffect { !$0.takesSelfRefine },
      integer(
        "selfRefineSubsteps", \.selfRefineSubsteps, "Sub-steps", .selfRefine,
        "Model passes added at each refined step; fewer when every position settles early.",
        range: 1...10, applies: selfRefineApplies
      ).withoutEffect { !$0.takesSelfRefine }.hinted { $0.selfRefineHint },
      float(
        "selfRefineThreshold", \.selfRefineThreshold, "Uncertainty Threshold", .selfRefine,
        "Positions whose prediction changes less than this between sub-steps are kept as they "
          + "are. 0 refines everything at every sub-step.",
        range: 0...1, step: 0.01, digits: 2, minimum: 0, keywords: ["uncertainty"],
        applies: selfRefineApplies
      ).withoutEffect { !$0.takesSelfRefine },
      float(
        "selfRefinePerturb", \.selfRefinePerturb, "Perturb", .selfRefine,
        "How much fresh noise replaces the current noise at each sub-step: 1 replaces all of it, "
          + "lower keeps part of it. 0 refines nothing.",
        range: 0...1, step: 0.05, digits: 2, minimum: 0, applies: selfRefineApplies
      ).withoutEffect { !$0.takesSelfRefine },

      // Output
      choice(
        "colorCalibration", \.colorCalibration, "Color Calibration", .output,
        "Match the output's colors to the input image.",
        titles: [.disabled: "Off", .lab: "LAB"]),
      choice(
        "compressionArtifacts", \.compressionArtifacts, "Compression Artifacts", .output,
        "Simulate codec artifacts on the input.",
        titles: [.disabled: "Off", .H264: "H.264", .H265: "H.265", .jpeg: "JPEG"]),
      SettingDescriptor(
        id: "compressionArtifactsQuality", title: "Compression Quality",
        help: "Quality of the simulated compression.", section: .output,
        control: .slider(0...100, step: 1, digits: 0), applies: always,
        get: { $0.compressionArtifactsQuality.map(JSONValue.init) ?? .null },
        set: { configuration, value in
          configuration.compressionArtifactsQuality = value.doubleValue.map(Float.init)
        },
        read: { $0["compressionArtifactsQuality"] }),
    ]
  }
}

nonisolated extension JSONValue {
  var doubleValue: Double? {
    if case .number(let value) = self { return value }
    return nil
  }

  /// Floats go through their shortest decimal form so presets read 0.7, not 0.699999988.
  init(_ value: Float) {
    self = .number(Double(value.description) ?? Double(value))
  }
}

extension CreateModel {
  /// Sub-steps' hint: the steps Self-Refine refines and the model passes it adds at most, from
  /// Steps and the range as the engine reads them (0-based, End past the last step means the last).
  var selfRefineHint: SettingHint? {
    guard let settings else { return nil }
    return SettingsRegistry.selfRefineHint(
      steps: settings.steps, start: settings.selfRefineStart, end: settings.selfRefineEnd,
      substeps: settings.selfRefineSubsteps, perturb: Double(settings.selfRefinePerturb),
      isOn: settings.selfRefine)
  }
}

extension SettingsRegistry {
  /// The steps refined (`SelfRefine.Configuration.refines`, with End clamped to the last step) and
  /// the passes they add: "up to", since positions that settle stop early and an input image at
  /// Strength below 1 skips the steps before its start. Dimmed while Self-Refine is off.
  static func selfRefineHint(steps: Int, start: Int, end: Int, substeps: Int, perturb: Double, isOn: Bool)
    -> SettingHint
  {
    let last = min(end, steps - 1)
    guard start >= 0, start <= last, substeps > 0 else {
      return SettingHint(
        text: "No step in range",
        help: "Start Step is past End Step or the last step (\(max(steps - 1, 0))), so nothing is refined.",
        dimmed: true)
    }
    guard perturb > 0 else {
      return SettingHint(text: "Refines nothing", help: "Perturb 0 adds no noise, so nothing is refined.", dimmed: true)
    }
    let passes = (last - start + 1) * substeps
    let range = start == last ? "Step \(start)" : "Steps \(start)–\(last)"
    return SettingHint(
      text: "\(range): up to +\(passes) model passes",
      help: "Each sub-step runs the model once more at its step (0 is the first step)."
        + (isOn ? "" : " Self-Refine is off."),
      dimmed: !isOn)
  }
}
