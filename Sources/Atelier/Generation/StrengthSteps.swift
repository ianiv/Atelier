@preconcurrency import DataModels
@preconcurrency import Diffusion
import Foundation
@preconcurrency import LocalImageGenerator
import ModelZoo
import Synchronization

/// Where an Edit run at Strength below 1 starts in its schedule, so the inspector can say how much
/// of it actually runs. Strength is a noise level, not a share of the steps: the sampler starts at
/// the first step whose timestep, on the *shifted* schedule, is at or below Strength × the
/// schedule's length (`DDIMSampler.timestep(for:sampling:)`). With a high Shift most steps sit at
/// high noise, so at Shift 5 with 8 steps, Strength 0.3 runs about one model pass.
nonisolated enum StrengthSteps {
  struct Start: Equatable {
    /// The step denoising starts at, fractional between two of the schedule's steps.
    var startStep: Float
    var steps: Int

    /// How much of the schedule runs: from `startStep` to the end.
    var remaining: Double { Double(steps) - Double(startStep) }
    /// How many times the model runs: the sampler goes from the step before a fractional start
    /// (`startStep.integral..<endStep.integral` in `DDIMSampler.sample`).
    var modelPasses: Int { steps - Int(startStep.rounded(.down)) }
  }

  /// The start for a run of `model` with these settings, as `LocalImageGenerator.generate` sets
  /// it up: the model's noise parameterization (`ModelZoo.noiseDiscretizationForModel`), the shift
  /// (`ModelZoo.shiftFor` at the run's size, tiled diffusion's tile when smaller, when
  /// Resolution-Dependent Shift is on and the model takes it; else the Shift setting), and the
  /// sampler's discretization (`LocalImageGenerator.sampler(from:)`). Nil where the steps run
  /// aren't the user's to count: a model `ModelZoo` doesn't know (a server's), the fixed sigma
  /// grids of HyperFlow H3 Flash, Würstchen, and samplers on manual timesteps or sigmas. MiniMax
  /// H3 Image's grids are counted (`FixedGrid.ddimTrailing`), shifted by Shift as the engine
  /// shifts them, and a `scheduler` other than the sampler's own counts on that schedule
  /// (`Denoiser.ScheduledDiscretization`). Ideogram 4.6 dev with DDIM Trailing and the sampler's
  /// own scheduler runs its logit-normal schedule at the run's size, shifted by Shift, without
  /// Resolution-Dependent Shift (`Ideogram46.usesOwnSchedule`); otherwise it's counted as Ideogram
  /// 4.0 is.
  static func start(
    model: String, sampler: DataModels.SamplerType, steps: Int, strength: Float, shift: Double,
    resolutionDependentShift: Bool, width: Int, height: Int, tile: (width: Int, height: Int)? = nil,
    scheduler: Denoiser.Scheduler = .samplerDefault
  ) -> Start? {
    guard steps > 0, ModelZoo.specificationForModel(model) != nil else { return nil }
    let version = ModelZoo.versionForModel(model)
    var h3ImageGrids: [Int: [Double]]?
    switch version {
    case .wurstchenStageB, .wurstchenStageC: return nil
    case .minimaxH3, .minimaxH3Image:
      // Only once `checkFixedGrid` has read the file: the inspector asks on the main actor.
      switch knownFixedGrid(model) {
      case nil, .always?: return nil
      case .never?: break
      case .ddimTrailing(let grids)?: h3ImageGrids = grids
      }
    default: break
    }
    let parameterization: Denoiser.Parameterization
    switch ModelZoo.noiseDiscretizationForModel(model) {
    case .edm(let edm): parameterization = .edm(edm)
    case .ddpm(let ddpm): parameterization = .ddpm(ddpm)
    case .rf(let rf): parameterization = .rf(rf)
    }
    let ownSchedule =
      Ideogram46.isIdeogram46(version: version, modifier: ModelZoo.modifierForModel(model))
        && Ideogram46.usesOwnSchedule(sampler: sampler, scheduler: scheduler)
    var runShift = shift
    if resolutionDependentShift, !ownSchedule,
       ModelZoo.isResolutionDependentShiftAvailable(version, isConsistencyModel: ModelZoo.isConsistencyModelForModel(model))
    {
      // In 64-pixel units, as `GenerationConfiguration.startWidth`.
      let units = (width: width / 64, height: height / 64)
      let tiled = tile.map { (width: min($0.width / 64, units.width), height: min($0.height / 64, units.height)) } ?? units
      runShift = ModelZoo.shiftFor((width: UInt16(clamping: tiled.width), height: UInt16(clamping: tiled.height)), version: version)
    }
    return start(
      parameterization: parameterization, objective: ModelZoo.objectiveForModel(model), version: version,
      sampler: sampler, sampling: Sampling(steps: steps, shift: runShift), strength: strength,
      h3ImageGrids: h3ImageGrids,
      ideogram46Size: ownSchedule ? (width, height) : nil,
      scheduler: scheduler)
  }

  /// When a MiniMax H3 file runs Euler on its own sigma grid, as `LocalImageGenerator.sampler(from:)`
  /// decides (`MiniMaxH3Layout.load`).
  enum FixedGrid: Equatable {
    /// The usual schedules: the file has no grid of its own.
    case never
    /// Whatever the sampler: HyperFlow's two-time checkpoints (and a file that isn't there, so
    /// there's nothing to count).
    case always
    /// MiniMax H3 Image's output-head grids (`MiniMaxH3Layout.sigmaGrids`), which DDIM Trailing
    /// samples (`RFSigmaGridDiscretization`) and which end its Karras schedules; its steps are
    /// counted on them.
    case ddimTrailing(grids: [Int: [Double]])
  }

  /// What `checkFixedGrid` found for each MiniMax H3 file checked so far.
  private static let fixedGrids = Mutex<[String: FixedGrid]>([:])

  /// What `checkFixedGrid` found for `model`; nil until it has run.
  static func knownFixedGrid(_ model: String) -> FixedGrid? {
    fixedGrids.withLock { $0[model] }
  }

  /// Which fixed grid a MiniMax H3 file runs (`FixedGrid`). Reads the file once, off the main
  /// actor, and remembers it.
  @concurrent @discardableResult static func checkFixedGrid(_ model: String) async -> FixedGrid {
    if let known = knownFixedGrid(model) { return known }
    let path = ModelZoo.filePathForModelDownloaded(model)
    var fixed = FixedGrid.always
    if FileManager.default.fileExists(atPath: path) {
      let layout = MiniMaxH3Layout.load(filePath: path)
      if ModelZoo.versionForModel(model) == .minimaxH3 {
        fixed = layout.isTwoTime ? .always : .never
      } else {
        let grids = layout.sigmaGrids
        fixed = grids.isEmpty ? .never : .ddimTrailing(grids: grids)
      }
    }
    remember(fixed, for: model)
    return fixed
  }

  /// Records what `checkFixedGrid` found for `model` (and lets tests stand in for a file).
  static func remember(_ fixed: FixedGrid, for model: String) {
    fixedGrids.withLock { $0[model] = fixed }
  }

  /// The start for a parameterization and sampler: the discretization each sampler type is built
  /// with (`LocalImageGenerator.sampler(from:)`), then its `timestep(for:sampling:)`. Every
  /// sampler but PLMS shares DDIM's; PLMS starts at a whole step (`PLMSSampler.timestep`).
  /// `h3ImageGrids` are a MiniMax H3 Image file's grids: DDIM Trailing samples them (trained, or
  /// the finest stretched) and Karras ends at their lowest nonzero sigma, as the engine does.
  /// `ideogram46Size` is an Ideogram 4.6 dev run's output size, for a run on its own schedule
  /// (`Ideogram46.usesOwnSchedule`), which Shift shifts as any flow schedule.
  static func start(
    parameterization: Denoiser.Parameterization, objective: Denoiser.Objective, version: ModelVersion,
    sampler: DataModels.SamplerType, sampling: Sampling, strength: Float, h3ImageGrids: [Int: [Double]]? = nil,
    ideogram46Size: (width: Int, height: Int)? = nil, scheduler: Denoiser.Scheduler = .samplerDefault
  ) -> Start? {
    let strength = min(max(strength, 0), 1)
    // The ComfyUI samplers run the nearest Draw Things one on models that can't take them
    // (`SamplerType.comfyFallback`), and otherwise always step on a scheduler's sigmas, their own
    // being Simple on flow models and Karras on the rest (`Scheduler.resolved(for:sampler:)`).
    if sampler.comfySampler != nil, !LocalImageGenerator.runsComfySamplers(version) {
      return start(
        parameterization: parameterization, objective: objective, version: version, sampler: sampler.comfyFallback,
        sampling: sampling, strength: strength, h3ImageGrids: h3ImageGrids, ideogram46Size: ideogram46Size,
        scheduler: scheduler)
    }
    let scheduler = scheduler.resolved(for: parameterization, sampler: sampler.comfySampler)
    func at(_ discretization: some Denoiser.Discretization) -> Start {
      Start(startStep: startStep(for: strength, sampling: sampling, discretization: discretization), steps: sampling.steps)
    }
    // A scheduler replaces the sampler's schedule wherever the engine lets it
    // (`LocalImageGenerator.sampler(from:)`); PLMS still starts at a whole step.
    let takesScheduler =
      scheduler != .samplerDefault && scheduler.isSupported(by: parameterization)
        && sampler != .eulerASubstep && sampler != .dPMPPSDESubstep && sampler != .PLMS
        && version != .wurstchenStageB && version != .wurstchenStageC
    if takesScheduler {
      return at(Denoiser.ScheduledDiscretization(
        parameterization, objective: objective, scheduler: scheduler,
        sigmaGrid: version == .minimaxH3Image ? (h3ImageGrids.flatMap { grids in grids.keys.max().flatMap { grids[$0] } } ?? []) : []))
    }
    if let size = ideogram46Size, Ideogram46.usesOwnSchedule(sampler: sampler, scheduler: scheduler) {
      return at(Ideogram46.discretization(parameterization, objective: objective, width: size.width, height: size.height))
    }
    if let grids = h3ImageGrids, !grids.isEmpty {
      // LCM steps on the grid too (it ghosted on its own table).
      if sampler == .dDIMTrailing || sampler == .LCM {
        return at(Denoiser.RFSigmaGridDiscretization(parameterization, objective: objective, grids: grids, stretchesFinestGrid: true))
      }
      if sampler == .dPMPP2MKarras || sampler == .dPMPPSDEKarras, case .rf(var rf) = parameterization,
         let floor = grids.keys.max().flatMap({ grids[$0]?.dropLast().last }), floor > rf.sigmaMin
      {
        rf.sigmaMin = floor
        return at(Denoiser.KarrasDiscretization(.rf(rf), objective: objective))
      }
    }
    switch sampler {
    case .dPMPP2MKarras, .dPMPPSDEKarras:
      return at(Denoiser.KarrasDiscretization(parameterization, objective: objective))
    case .DPMPP2MAYS, .eulerAAYS, .DPMPPSDEAYS, .uniPCAYS:
      // Align Your Steps has its own timesteps or sigmas for these models; otherwise it's trailing.
      guard !hasAlignYourStepsSchedule(version, parameterization: parameterization) else { return nil }
      return at(Denoiser.LinearDiscretization(parameterization, objective: objective, timestepSpacing: .trailing))
    case .dPMPP2MTrailing, .eulerATrailing, .dDIMTrailing, .dPMPPSDETrailing, .uniPCTrailing, .tCDTrailing:
      return at(Denoiser.LinearDiscretization(parameterization, objective: objective, timestepSpacing: .trailing))
    case .eulerA, .uniPC, .LCM, .TCD:
      return at(Denoiser.LinearDiscretization(parameterization, objective: objective))
    case .DDIM:
      return at(Denoiser.LinearDiscretization(parameterization, objective: objective, timestepSpacing: .leading))
    case .DPMPP2MSDE, .resMultistep, .heun, .ERSDE:
      // Always on a scheduler (above); never reached.
      return at(Denoiser.ScheduledDiscretization(parameterization, objective: objective, scheduler: .simple))
    case .PLMS:
      let encoded = Int(strength * Float(sampling.steps))
      return Start(startStep: Float(sampling.steps - encoded), steps: sampling.steps)
    case .eulerASubstep, .dPMPPSDESubstep:
      // Fixed manual timesteps (`LinearManualDiscretization`).
      return nil
    }
  }

  /// Whether `LocalImageGenerator.sampler(from:)` gives this model Align Your Steps' own timesteps
  /// (SD 1.x/2.x, SDXL on DDPM) or sigmas (Stable Video Diffusion).
  private static func hasAlignYourStepsSchedule(_ version: ModelVersion, parameterization: Denoiser.Parameterization) -> Bool {
    switch version {
    case .v1, .v2, .svdI2v: return true
    case .sdxlBase, .sdxlRefiner, .ssd1b:
      if case .ddpm = parameterization { return true }
      return false
    default: return false
    }
  }

  /// `DDIMSampler.timestep(for:sampling:)`'s start step: the schedule's first step whose timestep
  /// is at or below Strength × its length, interpolated between that step and the one before.
  static func startStep(
    for strength: Float, sampling: Sampling, discretization: some Denoiser.Discretization
  ) -> Float {
    let initTimestep = strength * discretization.timesteps
    let alphasCumprod = discretization.alphasCumprod(steps: sampling.steps, shift: sampling.shift)
    var previousTimestep = discretization.timesteps
    for (i, alphaCumprod) in alphasCumprod.enumerated() {
      let timestep = discretization.timestep(for: alphaCumprod)
      if initTimestep >= timestep {
        guard i > 0 else { return 0 }
        guard initTimestep > timestep + 1e-3 else { return Float(i) }
        return Float(i - 1) + Float(initTimestep - previousTimestep) / Float(timestep - previousTimestep)
      }
      previousTimestep = timestep
    }
    return Float(alphasCumprod.count - 1)
  }

  /// The inspector's line under Strength: "≈1.3 of 8 steps at Shift 5" (one decimal below 2,
  /// "at Shift" only for a model that takes it), and the longer explanation for its help.
  static func hint(_ start: Start, strength: Float, shift: Double?) -> (text: String, help: String) {
    let remaining = start.remaining
    let count = remaining < 2
      ? remaining.formatted(.number.precision(.fractionLength(0...1)))
      : Int(remaining.rounded()).formatted()
    let shiftText = shift.map { " at Shift \($0.formatted(.number.precision(.fractionLength(0...2))))" } ?? ""
    let passes = start.modelPasses
    var help = "Strength \(strength.formatted(.number.precision(.fractionLength(0...2)))) starts denoising at step "
      + "\(Double(start.startStep).formatted(.number.precision(.fractionLength(0...1)))) of \(start.steps), "
      + "so it runs \(passes) model \(passes == 1 ? "pass" : "passes")."
    if shift != nil { help += " With a high Shift, low Strength changes very little." }
    return ("≈\(count) of \(start.steps) steps\(shiftText)", help)
  }
}

/// A line under a setting's row in the inspector (`SettingDescriptor.hint`), with the longer
/// explanation for its help and VoiceOver; `dimmed` for one that only says nothing special applies.
struct SettingHint: Equatable {
  var text: String
  var help: String
  var dimmed = false
}

extension CreateModel {
  /// Strength's hint: with an input image on the canvas and Strength below 1, how many of the
  /// steps the run goes through (`StrengthSteps`); otherwise that it runs all of them. Nothing
  /// where the count can't be worked out.
  var strengthHint: SettingHint? {
    guard let settings, let file = selectedModel,
          let sampler = DataModels.SamplerType(rawValue: settings.sampler.rawValue)
    else { return nil }
    // An H3 file's schedule is read from it once, in the background (`startFixedGridCheck`, as
    // it's selected). The line stays put meanwhile, and for a fixed schedule says so.
    let steps = Int(settings.steps)
    if Self.mayRunFixedGrid(file) {
      _ = fixedGridChecks
      switch StrengthSteps.knownFixedGrid(file) {
      case nil:
        startFixedGridCheck(file)
        return SettingHint(text: "Counting steps…", help: "Reading the model's schedule.", dimmed: true)
      case .always?:
        return SettingHint(
          text: "Runs the model's fixed schedule",
          help: "This model runs its own fixed schedule of steps whatever the sampler, so they aren't counted here.",
          dimmed: true)
      case _?:
        break
      }
    }
    let tile = settings.tiledDiffusion ? (width: settings.diffusionTileWidth, height: settings.diffusionTileHeight) : nil
    guard let start = StrengthSteps.start(
      model: file, sampler: sampler, steps: steps, strength: settings.strength, shift: Double(settings.shift),
      resolutionDependentShift: settings.resolutionDependentShift, width: settings.width, height: settings.height,
      tile: tile, scheduler: settings.scheduler)
    else { return nil }
    let editsInput = settings.strength < 1 && effectiveCanvasMode == .edit && image != nil && canvasClip == nil
    guard editsInput else {
      return SettingHint(
        text: "Runs all \(steps) steps",
        help: "With an input image on the canvas, Strength below 1 starts partway into the steps.", dimmed: true)
    }
    let takesShift = SettingsRegistry.byID["shift"]?.applies(traits) == true
    let hint = StrengthSteps.hint(start, strength: settings.strength, shift: takesShift ? Double(settings.shift) : nil)
    return SettingHint(text: hint.text, help: hint.help)
  }

  /// A MiniMax H3 model `ModelZoo` knows, whose file may run its own sigma grid.
  static func mayRunFixedGrid(_ file: String) -> Bool {
    let version = ModelZoo.versionForModel(file)
    return (version == .minimaxH3 || version == .minimaxH3Image) && ModelZoo.specificationForModel(file) != nil
  }

  /// Reads whether an H3 file runs a fixed schedule (`StrengthSteps.checkFixedGrid`), off the main
  /// actor, once per file; Strength's hint redraws when it's in.
  func startFixedGridCheck(_ file: String) {
    guard Self.mayRunFixedGrid(file), StrengthSteps.knownFixedGrid(file) == nil, !fixedGridsChecking.contains(file)
    else { return }
    fixedGridsChecking.insert(file)
    Task {
      await StrengthSteps.checkFixedGrid(file)
      fixedGridChecks += 1
    }
  }
}
