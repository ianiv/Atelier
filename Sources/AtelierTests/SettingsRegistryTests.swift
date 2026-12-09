@testable import Atelier
@preconcurrency import DataModels
@preconcurrency import Diffusion
import Testing

/// What the registry does to values however they arrive (typed, presets, saved steps and images,
/// agents): they all go through a descriptor's `set`.
@MainActor @Suite(.tags(.smoke))
struct SettingsRegistryTests {
  /// Shift 0 makes every flow model's run NaN, so the slider starts above it and a 0 (or a
  /// negative, or not-a-number) from a saved step, preset or agent is raised to the minimum.
  @Test func shiftNeverGoesToZero() throws {
    let shift = try #require(SettingsRegistry.byID["shift"])
    guard case .slider(let range, _, _) = shift.control else {
      Issue.record("Shift isn't a slider")
      return
    }
    #expect(range.lowerBound == SettingsRegistry.minimumShift && SettingsRegistry.minimumShift > 0)
    #expect(SettingsRegistry.raised(0, to: SettingsRegistry.minimumShift) == SettingsRegistry.minimumShift)
    #expect(SettingsRegistry.raised(-2, to: SettingsRegistry.minimumShift) == SettingsRegistry.minimumShift)
    #expect(SettingsRegistry.raised(.nan, to: SettingsRegistry.minimumShift) == SettingsRegistry.minimumShift)
    #expect(SettingsRegistry.raised(3, to: SettingsRegistry.minimumShift) == 3)
    #expect(SettingsRegistry.raised(0, to: nil) == 0)
  }

  /// Self-Refine is a feature section (header checkbox) of six settings, below Essentials.
  @Test func selfRefineIsAFeatureSection() {
    #expect(SettingSection.selfRefine.featureToggle == "selfRefine")
    #expect(SettingSection.selfRefine.title == "Self-Refine")
    #expect(
      SettingsRegistry.descriptors(in: .selfRefine).map(\.id) == [
        "selfRefine", "selfRefineStart", "selfRefineEnd", "selfRefineSubsteps", "selfRefineThreshold",
        "selfRefinePerturb",
      ])
    // The threshold slider spans 0-1 in 0.01s: H3 Image's per-position uncertainty runs to about 1.3.
    if case .slider(let range, let step, _)? = SettingsRegistry.byID["selfRefineThreshold"]?.control {
      #expect(range == 0...1 && step == 0.01)
    } else {
      Issue.record("Uncertainty Threshold isn't a slider")
    }
    let all = SettingSection.allCases
    #expect(Array(all.prefix(3)) == [.essentials, .selfRefine, .sampling])
  }

  func traits(_ version: String, _ sampler: DataModels.SamplerType? = .dDIMTrailing, teaCache: Bool = false)
    -> ModelTraits
  {
    var traits = ModelTraits(nil, sampler: sampler, teaCache: teaCache)
    traits.version = version
    return traits
  }

  /// Empty Picture is MiniMax H3 Image's alone, a step count in Sampling that Standard shows (off
  /// unless set, MGK's default).
  @Test func emptyPictureStepsIsForH3ImageOnly() throws {
    let setting = try #require(SettingsRegistry.byID["emptyPictureSteps"])
    #expect(setting.section == .sampling)
    if case .integer(let range, _) = setting.control { #expect(range == 0...10) } else { Issue.record("not a step count") }
    #expect(setting.applies(traits("MiniMax H3 Image")))
    for other in ["MiniMax H3", "Z Image", "FLUX.1", "Qwen Image", ""] {
      #expect(!setting.applies(traits(other)), "\(other)")
    }
    #expect(InspectorLayout.standard.isShown("emptyPictureSteps"))
  }

  /// Ideogram 4.6 dev reads as "Ideogram 4" (a modifier, not a version: `isIdeogram46`): no
  /// Guidance (no CFG), Resolution-Dependent Shift disabled on its own schedule (DDIM Trailing with
  /// the sampler's own scheduler, which follows the size itself) and enabled on any other,
  /// and Expand Prompt to JSON stays for text to image but is disabled for a run with references,
  /// whose prompt has its own JSON form. Ideogram 4.0 keeps all three.
  @Test func ideogram46Settings() throws {
    let guidance = try #require(SettingsRegistry.byID["guidanceScale"])
    let resolutionShift = try #require(SettingsRegistry.byID["resolutionDependentShift"])
    let expand = try #require(SettingsRegistry.byID["expandPromptToJson"])
    let ideogram40 = traits("Ideogram 4")
    var ideogram46 = ideogram40
    ideogram46.isIdeogram46 = true
    #expect(ideogram46.isWithoutCFG && !ideogram40.isWithoutCFG)
    #expect(guidance.applies(ideogram40) && !guidance.applies(ideogram46))
    #expect(resolutionShift.applies(ideogram40) && resolutionShift.applies(ideogram46))
    #expect(!resolutionShift.hasNoEffect(ideogram40) && resolutionShift.hasNoEffect(ideogram46))
    #expect(resolutionShift.noEffectNote(ideogram46, modelName: "Ideogram 4.6 dev").hasPrefix("Not used with DDIM Trailing"))
    var otherSampler = ideogram46
    otherSampler.sampler = .eulerATrailing
    var otherScheduler = ideogram46
    otherScheduler.scheduler = .karras
    #expect(!resolutionShift.hasNoEffect(otherSampler) && !resolutionShift.hasNoEffect(otherScheduler))
    #expect(expand.applies(ideogram40) && expand.applies(ideogram46))
    #expect(!expand.hasNoEffect(ideogram46))
    var editing = ideogram46
    editing.sendsReferences = true
    #expect(expand.applies(editing) && expand.hasNoEffect(editing))
    #expect(expand.noEffectNote(editing, modelName: "Ideogram 4.6 dev").hasPrefix("Not used when editing"))
    var ideogram40WithReferences = ideogram40
    ideogram40WithReferences.sendsReferences = true
    #expect(!expand.hasNoEffect(ideogram40WithReferences))
  }

  /// Use Clip's Sound is MiniMax H3 Ref2VA's alone (a modifier, not a version: `isRef2VA`), a
  /// Video toggle on by default that Standard and Video show.
  @Test func useClipSoundIsForRef2VAOnly() async throws {
    let setting = try #require(SettingsRegistry.byID["useClipSound"])
    #expect(setting.section == .video)
    if case .toggle = setting.control {} else { Issue.record("not a toggle") }
    var ref2va = traits("MiniMax H3")
    ref2va.isRef2VA = true
    #expect(setting.applies(ref2va))
    for other in ["MiniMax H3", "MiniMax H3 Image", "LongCat-Video Avatar 1.5", "LTX-2.3", ""] {
      #expect(!setting.applies(traits(other)), "\(other)")
    }
    #expect(InspectorLayout.standard.isShown("useClipSound") && InspectorLayout.video.isShown("useClipSound"))
    // On by default; it goes into a settings dump (saved steps, presets, saved queues) and comes
    // back from one under its own name.
    var configuration = try await RemoteBackend.blankConfiguration(for: "settings-registry-tests.ckpt")
    #expect(setting.get(configuration) == .bool(true))
    setting.set(&configuration, .bool(false))
    #expect(!configuration.useClipSound)
    #expect(JSONValue.fields(of: configuration)["useClipSound"] == .bool(false))
    var restored = try await RemoteBackend.blankConfiguration(for: "settings-registry-tests.ckpt")
    SettingsRegistry.apply(dump: JSONValue.fields(of: configuration), to: &restored)
    #expect(!restored.useClipSound)
    #expect(setting.read([:]) == nil)
  }

  /// Hidden for video models (not built for them); shown but disabled where the engine leaves it
  /// off: samplers without sub-steps, Stable Cascade, TeaCache on a model that has it.
  @Test func selfRefineHidesForVideoAndDisablesWhereIgnored() throws {
    let section = SettingsRegistry.descriptors(in: .selfRefine)
    let toggle = try #require(SettingsRegistry.byID["selfRefine"])
    // MGK's version names (`ModelZoo.humanReadableNameForVersion`).
    for video in [
      "MiniMax H3", "Wan v2.x 14B", "Wan v2.1 1.3B", "Wan v2.2 5B", "LTX-2", "LTX-2.3", "LongCat-Video Avatar 1.5",
      "SeedVR2", "Stable Video Diffusion", "Hunyuan Video",
    ] {
      #expect(section.allSatisfy { !$0.applies(traits(video)) }, "\(video)")
    }
    // Cosmos 2.5 (Anima) reads as video to `isVideo`, but the engine runs it as an image model.
    for image in ["MiniMax H3 Image", "Z Image", "FLUX.1", "Stable Cascade (Würstchen v3.0)", "Cosmos 2.5 2B", "Cosmos 2.5 2.9B", ""] {
      #expect(section.allSatisfy { $0.applies(traits(image)) }, "\(image)")
    }
    #expect(!toggle.hasNoEffect(traits("Cosmos 2.5 2B")))
    #expect(traits("SeedVR2").selfRefineIgnored == "SeedVR2")
    for sampler in [DataModels.SamplerType.dDIMTrailing, .heun, .eulerATrailing, .dPMPP2MKarras, .resMultistep] {
      #expect(!toggle.hasNoEffect(traits("MiniMax H3 Image", sampler)), "\(sampler)")
    }
    for sampler in [DataModels.SamplerType.uniPC, .uniPCTrailing, .LCM, .TCD, .dPMPPSDEKarras, .eulerASubstep, .PLMS] {
      #expect(toggle.hasNoEffect(traits("MiniMax H3 Image", sampler)), "\(sampler)")
      #expect(section.allSatisfy { $0.hasNoEffect(traits("MiniMax H3 Image", sampler)) })
    }
    #expect(toggle.hasNoEffect(traits("Stable Cascade (Würstchen v3.0)")))
    #expect(toggle.hasNoEffect(traits("FLUX.1", teaCache: true)))
    #expect(!toggle.hasNoEffect(traits("FLUX.1")))
    // TeaCache does nothing on a model without its coefficients, so it doesn't turn Self-Refine off.
    #expect(!toggle.hasNoEffect(traits("MiniMax H3 Image", teaCache: true)))
    #expect(traits("MiniMax H3 Image", .uniPCTrailing).selfRefineIgnored == "UniPC Trailing")
    // A disabled row's help names the cause rather than the model.
    #expect(toggle.noEffectNote(traits("MiniMax H3 Image", .uniPCTrailing), modelName: "H3") == "Not run with UniPC Trailing.")
    #expect(toggle.noEffectNote(traits("FLUX.1", teaCache: true), modelName: "F") == "Not run with TeaCache.")
    let shiftToggle = try #require(SettingsRegistry.byID["resolutionDependentShift"])
    #expect(shiftToggle.noEffectNote(traits("MiniMax H3 Image"), modelName: "H3") == "Has no effect on H3.")
    #expect(traits("MiniMax H3").selfRefineIgnored == "video models")
  }

  /// Sub-steps' hint counts the refined steps (End past the last step clamps to it) and the passes.
  @Test func selfRefineHintCountsPasses() {
    let hint = SettingsRegistry.selfRefineHint
    #expect(hint(6, 2, 4, 3, 1, true).text == "Steps 2–4: up to +9 model passes")
    #expect(hint(6, 2, 40, 1, 1, true).text == "Steps 2–5: up to +4 model passes")
    #expect(hint(6, 3, 3, 2, 1, true).text == "Step 3: up to +2 model passes")
    #expect(!hint(6, 2, 4, 3, 1, true).dimmed && hint(6, 2, 4, 3, 1, false).dimmed)
    #expect(hint(6, 6, 8, 3, 1, true).text == "No step in range" && hint(6, 6, 8, 3, 1, true).dimmed)
    #expect(hint(6, 4, 2, 3, 1, true).text == "No step in range")
    #expect(hint(6, 2, 4, 3, 0, true).text == "Refines nothing")
  }

  /// Standard shows the section's main rows below Essentials; a saved section order from before
  /// Self-Refine puts it right after Essentials, wherever that is, and moves no other section.
  @Test func selfRefineLayouts() throws {
    #expect(["selfRefine", "selfRefineStart", "selfRefineEnd", "selfRefineSubsteps"].allSatisfy(InspectorLayout.standard.isShown))
    #expect(!InspectorLayout.standard.isShown("selfRefineThreshold"))
    #expect(!InspectorLayout.simple.isShown("selfRefine"))
    var saved = InspectorLayout.standard
    #expect(Array(InspectorLayout.standard.sections.prefix(3)) == [.essentials, .selfRefine, .sampling])
    let older = SettingSection.allCases.filter { $0 != .selfRefine }.reversed()
    saved.sectionOrder = older.map(\.id)
    let sections = saved.sections
    #expect(sections.count == SettingSection.allCases.count)
    #expect(sections.firstIndex(of: .selfRefine) == sections.firstIndex(of: .essentials).map { $0 + 1 })
    #expect(sections.filter { $0 != .selfRefine } == Array(older))
    // Your saved order: LoRAs first, then Essentials, Sampling, …
    saved.sectionOrder = ["loras", "essentials", "sampling", "hiresFix"]
    #expect(Array(saved.sections.prefix(4)) == [.loras, .essentials, .selfRefine, .sampling])
    let video = InspectorLayout.video.sections
    let videoOrder = try #require(InspectorLayout.video.sectionOrder)
    #expect(Array(video.filter { $0 != .selfRefine }.prefix(videoOrder.count)).map(\.id) == videoOrder)
    #expect(Array(video.prefix(3)) == [.essentials, .selfRefine, .video])
  }
}
