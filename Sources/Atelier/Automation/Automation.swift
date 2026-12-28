#if os(macOS)
@preconcurrency import _MediaGenerationKit
import AVFoundation
@preconcurrency import Diffusion
import ImageIO
@preconcurrency import LocalImageGenerator
@preconcurrency import ModelZoo
@preconcurrency import NNC
import SwiftUI

/// Launch-argument driver for scripted checks: fills the Create screen, presses Generate, logs
/// progress to stdout and snapshots the window. Does nothing unless `--generate` is passed.
///
///   Atelier --generate --model moss_image_sft_i8x.ckpt --prompt "…" --width 1152 --height 896
///           [--seed N] [--steps N] [--sampler NAME] [--scheduler NAME] [--shift X] [--num-frames N]
///           [--hires-fix true|false] [--audio FILE] [--refiner FILE|none] [--refiner-start X]
///           [--cancel-at-step N] [--download] [--lora FILE[@WEIGHT][,FILE…]]
///           [--self-refine START-END[:SUBSTEPS]|off] [--self-refine-threshold X]
///           [--self-refine-perturb P] [--empty-picture STEPS] [--sol-attention START:TAU|off]
///           [--keep-unchanged-pixels on|off] [--mask-rect X,Y,W,H] [--snapshot-dir DIR] [--quit]
///
/// `--keep-unchanged-pixels` turns Keep Unchanged Pixels on or off after the model's defaults; the
/// run logs what it put back (`Snapback.logger`), or why it skipped. `--mask-rect` paints a mask
/// rectangle on the `--input` image (its pixels, from the top left).
///
/// `--self-refine` takes KJNodes' plan syntax for one range, 0-based inclusive steps ("2-4:3"
/// refines steps 2, 3 and 4 with 3 sub-steps each), or `off`; the threshold and perturb flags set
/// the other two Self-Refine settings (unset, the model's defaults: threshold 0.15, perturb 1). The run logs the effective settings, one line per sub-step
/// from the engine (`SelfRefine.logger`), and the job's timings, one duration per step.
///
/// `--sampler` takes the engine's sampler name (`SamplerType` case, e.g. dDIMTrailing,
/// eulerATrailing, LCM, dPMPP2MKarras, uniPCTrailing), its inspector title, or for the ComfyUI samplers
/// ComfyUI's name (dpmpp_2m_sde, res_multistep, heun, er_sde), in any case; an unknown name fails the run
/// with the valid ones. `--scheduler` takes a `Denoiser.Scheduler` case name, ComfyUI name
/// (simple, sgm_uniform, normal, karras, exponential, linear_quadratic, beta, default) or
/// inspector title. `--shift` sets Shift as the inspector does. `--refiner` replaces the
/// model's refiner (`none` turns it off), to compare a run with and without it, and
/// `--refiner-start` sets Refiner Start; the log says at which step the refiner takes over.
/// `--lora` adds LoRAs from the models folder; whether they merge follows Settings ▸ Merge LoRA,
/// which a launch argument such as `-performance.merge_lora 0` overrides for one run.
///
/// `--pipeline-cache DIR` keeps the compiled Metal pipelines (`CompiledPipelines`) in that temporary
/// folder, to compare a first run with a later one, and `--pipeline-cache off` runs without them;
/// by default a scripted run starts with none and discards its own.
///
/// `--show history` opens that sidebar section at launch. `--project NAME` saves to (and reads
/// history from) that project instead of the user's current one.
///
/// `--reuse latest|STEP [--new-seed]` instead loads a history item (the newest, or a step number
/// in the current project) through "Use settings" (or "Rerun with new seed"), generates, and
/// compares the new image's pixels with the original.
///
/// `--styles-check` reads a style file (AutomationStyles.swift).
/// `--use-settings-style-check` checks that Use Settings on a styled step reruns it exactly (AutomationStyles.swift).
///
/// `--project-check` exercises the project format on a scratch project, `--edit-input-check`
/// Use Settings on Edit steps, and `--delete-project-check` Delete Project… on scratch projects
/// (AutomationProject.swift). `--refine-check` refines part of an image
/// and merges it back (AutomationRefine.swift); `--agent-canvas-check` does it through the agent
/// canvas tools (AutomationAgentCanvas.swift). `--automask-check` selects with Vision and SAM
/// into the canvas mask (AutomationAutoMask.swift). `--paint-check` paints colours on the canvas
/// and runs from them (AutomationPaint.swift). `--queue-check` runs the queue
/// (AutomationQueue.swift), and `--project-pin-check` runs jobs into their own project while
/// another is open, renamed or deleted (AutomationProjectPin.swift). `--show-first-check` looks at the
/// canvas while a finished picture is being saved (AutomationShowFirst.swift). `--color-match-check` matches an edit's colors to its original
/// (AutomationColorMatch.swift). `--keep-unchanged-check` puts back what an edit left alone, from
/// the canvas menu, the sheet and the agent tool (AutomationKeepUnchanged.swift). `--depth-check` extracts depth maps from the canvas menu and
/// the agent tool (AutomationDepth.swift). `--vae-check` runs models with other VAE files made in a
/// temporary models folder (AutomationVAE.swift). `--merge-lora-check` merges LoRAs into a model
/// in a temporary models folder and compares their images (AutomationModelMerge.swift). `--input-entries-check` records and restores input entries, and
/// `--entries-freeze-check` clicks through the strip after moodboard, Clear and Generate-mode runs
/// (AutomationInputEntries.swift). `--tab-switch-bench` times switching back to Create
/// (AutomationTabSwitch.swift). `--edit-render-bench` times the Edit screen's renders
/// (AutomationEdit.swift), and `--edit-ui-bench` its main thread while it's driven
/// (AutomationEditUI.swift). `--edit-tools-check` checks the Edit screen's tools, Crop and
/// `crop_image` (AutomationEditTools.swift). `--reference-video-check` runs H3 Ref2VA with a
/// clip as its reference video (AutomationReferenceVideo.swift), and with `--imported` a video
/// brought in from outside (AutomationMedia.swift).
@MainActor
enum Automation {
  /// `--sampler`'s names: `SamplerType`'s case names, spelled out because the type describes
  /// itself by display title. Covers the inspector's samplers (`SettingsRegistry.samplerTitles`).
  static let samplerCaseNames: [(String, SamplerType)] = [
    ("dPMPP2MKarras", .dPMPP2MKarras), ("eulerA", .eulerA), ("DDIM", .DDIM), ("PLMS", .PLMS),
    ("dPMPPSDEKarras", .dPMPPSDEKarras), ("uniPC", .uniPC), ("LCM", .LCM),
    ("eulerASubstep", .eulerASubstep), ("dPMPPSDESubstep", .dPMPPSDESubstep), ("TCD", .TCD),
    ("eulerATrailing", .eulerATrailing), ("dPMPPSDETrailing", .dPMPPSDETrailing),
    ("DPMPP2MAYS", .DPMPP2MAYS), ("eulerAAYS", .eulerAAYS), ("DPMPPSDEAYS", .DPMPPSDEAYS),
    ("dPMPP2MTrailing", .dPMPP2MTrailing), ("dDIMTrailing", .dDIMTrailing),
    ("uniPCTrailing", .uniPCTrailing), ("uniPCAYS", .uniPCAYS), ("tCDTrailing", .tCDTrailing),
    ("DPMPP2MSDE", .DPMPP2MSDE), ("resMultistep", .resMultistep), ("heun", .heun), ("ERSDE", .ERSDE),
  ]

  /// `--self-refine`'s value: KJNodes' plan syntax for one range, "START-END[:SUBSTEPS]" (0-based,
  /// inclusive), a single step "N[:SUBSTEPS]", or "off". Nil when malformed.
  nonisolated enum SelfRefineArgument: Equatable {
    case off
    case on(start: Int, end: Int, substeps: Int?)
  }

  nonisolated static func parseSelfRefine(_ text: String) -> SelfRefineArgument? {
    let text = text.trimmingCharacters(in: .whitespaces).lowercased()
    if text == "off" { return .off }
    let parts = text.split(separator: ":", omittingEmptySubsequences: false)
    guard parts.count <= 2 else { return nil }
    var substeps: Int?
    if parts.count == 2 {
      guard let value = Int(parts[1]), value >= 1 else { return nil }
      substeps = value
    }
    let range = parts[0].split(separator: "-", omittingEmptySubsequences: false)
    guard range.count <= 2, let start = Int(range[0]), start >= 0 else { return nil }
    let end = range.count == 2 ? Int(range[1]) : start
    guard let end, end >= start else { return nil }
    return .on(start: start, end: end, substeps: substeps)
  }

  /// The engine calls it from its own queue, so it is made outside the main actor.
  nonisolated static func selfRefineLogger(started: Date) -> (String) -> Void {
    { line in
      print(String(format: "[%7.2fs] ", Date().timeIntervalSince(started)) + line)
      fflush(stdout)
    }
  }

  /// Lowercased case names and inspector titles to samplers, for `--sampler`.
  static var samplerNames: [String: SamplerType] {
    var names = [String: SamplerType]()
    for (title, sampler) in SettingsRegistry.samplerTitles.map({ ($0.value, $0.key) }) + samplerCaseNames {
      names[title.lowercased()] = sampler
    }
    // The ComfyUI samplers by ComfyUI's names too (dpmpp_2m_sde, res_multistep, heun, er_sde).
    for sampler in SamplerType.allCases {
      if let comfy = sampler.comfySampler { names[comfy.rawValue] = sampler }
    }
    return names
  }

  /// The app's Compute server, for the checks that look at its Settings.
  static var remoteServer: RemoteServer?
  /// The app's Edit screen, for the window snapshots host and the Edit checks.
  static var editModel: EditModel?
  /// The app's skills, which the Skills screen shows, for `--agent-skills-check`.
  static var skills: SkillStore?
  /// Opens the Settings window, set once a window is up (`openSettings` comes from a view).
  static var openSettingsWindow: (() -> Void)?

  /// Whether this launch is a scripted run (any of the flags `runIfRequested` acts on), or the unit
  /// tests'.
  nonisolated static var isRequested: Bool {
    // The unit tests run inside the app. Like a scripted run, that leaves the user's data alone: no
    // cleanup at launch, no saving the session or queue.
    let environment = ProcessInfo.processInfo.environment
    if ["ATELIER_UNIT_TESTS", "XCTestConfigurationFilePath", "XCTestBundlePath"].contains(where: { environment[$0] != nil }) {
      return true
    }
    return hasScriptedRunFlag
  }

  /// Whether the command line asks for a scripted run.
  nonisolated static var hasScriptedRunFlag: Bool {
    let flags = [
      "--show", "--resize-bench", "--inspector-check", "--library-check", "--project-check",
      "--reuse", "--generate", "--ux-check", "--edit-input-check", "--refine-check", "--agent-canvas-check", "--agent-net-check", "--agent-skills-check",
      "--automask-check", "--queue-check", "--show-first-check",
      "--timeline-check", "--upscale-check", "--agent-upscale-check", "--timeline-export-check", "--flashvsr-check", "--recavsr-check", "--kandinsky-image-check", "--kandinsky-video-check",
      "--model-folders-check", "--styles-check", "--use-settings-style-check", "--cleanup-check", "--engine-check", "--playback-check",
      "--remote-check", "--remote-net-check", "--remote-shots", "--remote-url-check", "--remote-tailnet-check",
      "--catalog-retry-check", "--model-move-check", "--library-batch-check", "--add-folder-check", "--registry-check", "--hf-link-check", "--color-match-check", "--keep-unchanged-check", "--depth-check", "--vae-check", "--merge-lora-check", "--canvas-clip-check",
      "--create-delete-check", "--reference-video-check", "--reference-video-run",
      "--history-loras-check",
      "--input-entries-check", "--entries-freeze-check", "--tab-switch-bench", "--delete-project-check", "--compact-check", "--project-pin-check",
      "--paint-check", "--edit-screen-check", "--edit-tools-check", "--grain-reference", "--edit-render-bench", "--edit-ui-bench",
    ]
    return CommandLine.arguments.contains { flags.contains($0) }
  }

  static func runIfRequested(
    _ model: CreateModel, navigation: Navigation, layouts: LayoutStore, presets: PresetStore,
    library: ModelLibrary
  ) {
    self.library = library
    let args = CommandLine.arguments
    // Before anything can load a model: whatever changes a model file in the person's folders
    // from here on fails the run when it exits (`ModelRewriteGuard` refuses the loads it can see
    // coming).
    if hasScriptedRunFlag {
      ModelFileStamps.watch([model.modelsDirectory] + model.additionalModelsDirectories + [ModelFileStamps.documentsModels])
    }
    // Forcing JIT Weights Loading makes the engine rewrite model files in place: only in
    // temporary models folders (copies), never the person's.
    if isRequested, forcesModelRewrite {
      requireScratch([model.modelsDirectory] + model.additionalModelsDirectories, for: "-performance.external_store_v2")
    }
    // `--generate --download` adds files to the models folder: only to a temporary one.
    if isRequested, args.contains("--generate"), args.contains("--download") {
      requireScratch([model.modelsDirectory] + model.additionalModelsDirectories, for: "--generate --download")
    }
    // `CompiledPipelines` deletes old files in the folder it keeps.
    if isRequested {
      switch CompiledPipelines.FolderArgument(args) {
      case .folder(let folder): requireScratch([folder], for: "--pipeline-cache")
      case .missingValue:
        print("FAIL --pipeline-cache: pass a temporary folder, or off; nothing was changed")
        fflush(stdout)
        exit(2)
      case .absent, .off: break
      }
    }
    // Checks that delete History steps (their own) work in a project named on the command line,
    // never the person's current or default one.
    let deletesSteps = ["--generate", "--create-delete-check", "--input-entries-check", "--edit-tools-check", "--paint-check", "--timeline-check", "--reference-video-check"]
      .filter(args.contains)
    if !deletesSteps.isEmpty, !args.contains("--project") {
      print("FAIL \(deletesSteps.joined(separator: " ")): pass --project NAME (a scratch project); nothing was changed")
      fflush(stdout)
      exit(2)
    }
    if let index = args.firstIndex(of: "--show"), index + 1 < args.count,
      let section = ContentView.Section.allCases.first(where: {
        $0.rawValue.caseInsensitiveCompare(args[index + 1]) == .orderedSame
      })
    {
      navigation.section = section
    }
    if args.contains("--tab-switch-bench") {
      tabSwitchBench(model, navigation: navigation, library: library)
      return
    }
    if args.contains("--resize-bench") {
      resizeBench(model)
      return
    }
    if args.contains("--edit-render-bench") {
      editRenderBench()
      return
    }
    if args.contains("--edit-ui-bench") {
      editUIBench(navigation: navigation)
      return
    }
    if args.contains("--inspector-check") {
      inspectorCheck(model, navigation: navigation, layouts: layouts, presets: presets, library: library)
      return
    }
    if args.contains("--library-check") {
      libraryCheck(model, navigation: navigation, layouts: layouts, presets: presets, library: library)
      return
    }
    if args.contains("--ux-check") {
      uxCheck(model, navigation: navigation, layouts: layouts, presets: presets)
      return
    }
    if args.contains("--edit-input-check") {
      editInputCheck(model)
      return
    }
    if args.contains("--refine-check") {
      refineCheck(model)
      return
    }
    if args.contains("--agent-canvas-check") {
      agentCanvasCheck(model, presets: presets)
      return
    }
    if args.contains("--agent-net-check") {
      agentNetCheck(model, presets: presets)
      return
    }
    if args.contains("--agent-skills-check") {
      agentSkillsCheck(model, presets: presets, navigation: navigation)
      return
    }
    if args.contains("--automask-check") {
      autoMaskCheck(model, navigation: navigation, layouts: layouts, presets: presets)
      return
    }
    if args.contains("--paint-check") {
      paintCheck(model, presets: presets)
      return
    }
    if args.contains("--queue-check") {
      queueCheck(model)
      return
    }
    if args.contains("--show-first-check") {
      showFirstCheck(model, presets: presets)
      return
    }
    if args.contains("--timeline-check") {
      timelineCheck(model, navigation: navigation, layouts: layouts, presets: presets)
      return
    }
    if args.contains("--project-check") {
      projectCheck(model)
      return
    }
    if args.contains("--project-pin-check") {
      projectPinCheck(model)
      return
    }
    if args.contains("--delete-project-check") {
      deleteProjectCheck(model)
      return
    }
    if args.contains("--compact-check") {
      compactCheck(model)
      return
    }
    if args.contains("--flashvsr-check") {
      flashVSRCheck()
      return
    }
    if args.contains("--recavsr-check") {
      recaVSRCheck()
      return
    }
    if args.contains("--kandinsky-image-check") {
      kandinskyImageCheck()
      return
    }
    if args.contains("--kandinsky-video-check") {
      kandinskyVideoCheck()
      return
    }
    if args.contains("--create-delete-check") {
      createDeleteCheck(model, navigation: navigation, layouts: layouts, presets: presets)
      return
    }
    if args.contains("--history-loras-check") {
      historyLoRAsCheck(model, navigation: navigation, layouts: layouts, presets: presets, library: library)
      return
    }
    if args.contains("--reference-video-run") {
      referenceVideoRun(model, navigation: navigation, layouts: layouts, presets: presets)
      return
    }
    if args.contains("--reference-video-check") {
      if args.contains("--imported") {
        referenceVideoImportCheck(model, navigation: navigation, layouts: layouts, presets: presets)
      } else {
        referenceVideoCheck(model, presets: presets)
      }
      return
    }
    if args.contains("--canvas-clip-check") {
      canvasClipCheck(model, navigation: navigation, layouts: layouts, presets: presets)
      return
    }
    if args.contains("--playback-check") {
      playbackCheck(model, navigation: navigation, layouts: layouts, presets: presets)
      return
    }
    if args.contains("--engine-check") {
      engineCheck(model)
      return
    }
    if args.contains("--remote-check") {
      remoteCheck(model, library: library)
      return
    }
    if args.contains("--remote-net-check") {
      remoteNetCheck(model, library: library)
      return
    }
    if args.contains("--remote-tailnet-check") {
      remoteTailnetCheck(model, library: library)
      return
    }
    if args.contains("--remote-url-check") {
      remoteURLCheck(model)
      return
    }
    if args.contains("--remote-shots") {
      remoteShots(model, navigation: navigation, library: library)
      return
    }
    if args.contains("--cleanup-check") {
      cleanupCheck(model)
      return
    }
    if args.contains("--use-settings-style-check") {
      useSettingsStyleCheck(model)
      return
    }
    if args.contains("--styles-check") {
      stylesCheck(model, navigation: navigation, layouts: layouts, presets: presets)
      return
    }
    if args.contains("--catalog-retry-check") {
      catalogRetryCheck(model, library: library)
      return
    }
    if args.contains("--model-folders-check") {
      modelFoldersCheck(model, library: library)
      return
    }
    if args.contains("--add-folder-check") {
      addFolderCheck(model, library: library)
      return
    }
    if args.contains("--registry-check") {
      registryCheck(model, library: library)
      return
    }
    if args.contains("--hf-link-check") {
      huggingFaceLinkCheck(model, library: library)
      return
    }
    if args.contains("--model-move-check") {
      modelMoveCheck(model, library: library)
      return
    }
    if args.contains("--library-batch-check") {
      libraryBatchCheck(model, library: library)
      return
    }
    if args.contains("--timeline-export-check") {
      timelineExportCheck(model)
      return
    }
    if args.contains("--upscale-check") {
      upscaleCheck(model)
      return
    }
    if args.contains("--agent-upscale-check") {
      agentUpscaleCheck(model, presets: presets)
      return
    }
    if args.contains("--depth-check") {
      depthCheck(model, presets: presets)
      return
    }
    if args.contains("--vae-check") {
      vaeCheck(model)
      return
    }
    if args.contains("--merge-lora-check") {
      mergeLoRACheck(model)
      return
    }
    if args.contains("--color-match-check") {
      colorMatchCheck(model)
      return
    }
    if args.contains("--keep-unchanged-check") {
      keepUnchangedCheck(model, presets: presets)
      return
    }
    if args.contains("--edit-screen-check") {
      editScreenCheck(model, navigation: navigation, presets: presets)
      return
    }
    if args.contains("--edit-tools-check") {
      editToolsCheck(model, navigation: navigation, presets: presets)
      return
    }
    if let index = args.firstIndex(of: "--grain-reference") {
      grainReference(args.indices.contains(index + 1) && !args[index + 1].hasPrefix("--") ? args[index + 1] : nil)
      return
    }
    if args.contains("--entries-freeze-check") {
      entriesFreezeCheck(model)
      return
    }
    if args.contains("--input-entries-check") {
      inputEntriesCheck(model, presets: presets)
      return
    }
    if args.contains("--reuse") {
      reuse(model, navigation: navigation)
      return
    }
    guard args.contains("--generate") else { return }
    func value(_ name: String) -> String? {
      guard let index = args.firstIndex(of: name), index + 1 < args.count else { return nil }
      return args[index + 1]
    }
    Task { @MainActor in
      let started = Date()
      func log(_ message: String) {
        print(String(format: "[%7.2fs] ", Date().timeIntervalSince(started)) + message)
        fflush(stdout)
      }
      let snapshotDir = value("--snapshot-dir").map { URL(fileURLWithPath: $0) }

      // With --download the models folder may start empty: no model, so no settings, until the
      // download finishes and selects it.
      let downloads = args.contains("--download")
      while (!downloads && (model.models.isEmpty || model.settings == nil)) || model.isBusy {
        try? await Task.sleep(for: .milliseconds(100))
      }
      log("models: \(model.models.count) downloaded")
      if let file = value("--model") {
        // `--download`: fetch a model that's missing through the Models screen's own download.
        if args.contains("--download"), !model.models.contains(where: { $0.file == file }) {
          await library.refresh()
          guard let entry = library.catalog.first(where: { $0.file == file }) else {
            log("model \(file) not in the catalog")
            if args.contains("--quit") { AppLifecycle.quit() }
            return
          }
          log("downloading \(entry.name)")
          library.download(entry)
          var lastLog = Date.distantPast
          while let download = library.downloads[file] {
            if Date().timeIntervalSince(lastLog) > 60 {
              lastLog = Date()
              log("  \(download.file): \(download.bytesWritten / 1_000_000) of \(download.totalBytes / 1_000_000) MB")
            }
            try? await Task.sleep(for: .seconds(1))
          }
          if let error = library.errorMessage { log("download failed: \(error)") }
          await model.refreshModelList()
        }
        guard model.models.contains(where: { $0.file == file }) else {
          log("model \(file) not in downloaded list")
          if args.contains("--quit") { AppLifecycle.quit() }
          return
        }
        model.selectedModel = file
        try? await Task.sleep(for: .milliseconds(200))
        while model.isBusy { try? await Task.sleep(for: .milliseconds(100)) }
        model.resetToModelDefaults(undoManager: nil)
      }
      guard var settings = model.settings else { return }
      log(
        "defaults for \(model.selectedModel ?? "?"): steps \(settings.steps), guidance \(settings.guidanceScale), shift \(settings.shift), rds \(settings.resolutionDependentShift), sampler \(settings.sampler), scheduler \(settings.scheduler), hires \(settings.hiresFix), size \(settings.width)x\(settings.height)"
      )
      if let width = value("--width").flatMap(Int.init) { settings.width = width }
      let editDuringRun = args.contains("--edit-during-run")
      let guidanceAtStart = settings.guidanceScale
      if let height = value("--height").flatMap(Int.init) { settings.height = height }
      if let steps = value("--steps").flatMap(Int.init) { settings.steps = steps }
      if let name = value("--sampler") {
        guard let sampler = Self.samplerNames[name.lowercased()] else {
          log("FAIL: unknown sampler \(name); valid: \(Self.samplerCaseNames.map(\.0).joined(separator: ", "))")
          if args.contains("--quit") { AppLifecycle.quit() }
          return
        }
        settings.sampler = sampler
      }
      if let name = value("--scheduler") {
        guard let scheduler = Denoiser.Scheduler.allCases.first(where: {
          String(describing: $0).lowercased() == name.lowercased() || $0.rawValue == name.lowercased()
            || SettingsRegistry.schedulerTitles[$0]?.lowercased() == name.lowercased()
        }) else {
          log("FAIL: unknown scheduler \(name); valid: \(Denoiser.Scheduler.allCases.map(\.rawValue).joined(separator: ", "))")
          if args.contains("--quit") { AppLifecycle.quit() }
          return
        }
        settings.scheduler = scheduler
      }
      if let shift = value("--shift").flatMap(Float.init) { settings.shift = shift }
      if let refiner = value("--refiner") { settings.refinerModel = refiner == "none" ? nil : refiner }
      if let start = value("--refiner-start").flatMap(Float.init) { settings.refinerStart = start }
      if let frames = value("--num-frames").flatMap(Int.init) { settings.numFrames = frames }
      if let sol = value("--sol-attention") { settings.usesSolAttention = sol == "true" }
      if let teaCache = value("--tea-cache") { settings.teaCache = teaCache == "true" }
      if let hiresFix = value("--hires-fix") { settings.hiresFix = hiresFix == "true" }
      if let strength = value("--strength").flatMap(Float.init) { settings.strength = strength }
      if let blur = value("--mask-blur").flatMap(Float.init) { settings.maskBlur = blur }
      if let outset = value("--mask-blur-outset").flatMap(Int.init) { settings.maskBlurOutset = outset }
      if let preserve = value("--preserve-original") { settings.preserveOriginalAfterInpaint = preserve == "true" }
      if let keep = value("--keep-unchanged-pixels") {
        guard keep == "on" || keep == "off" else {
          log("FAIL: --keep-unchanged-pixels \(keep): expected on or off")
          if args.contains("--quit") { AppLifecycle.quit() }
          return
        }
        settings.keepUnchangedPixels = keep == "on"
      }
      if let text = value("--self-refine") {
        switch Self.parseSelfRefine(text) {
        case nil:
          log("FAIL: --self-refine \(text): expected START-END[:SUBSTEPS] or off")
          if args.contains("--quit") { AppLifecycle.quit() }
          return
        case .off:
          settings.selfRefine = false
        case .on(let start, let end, let substeps):
          settings.selfRefine = true
          settings.selfRefineStart = start
          settings.selfRefineEnd = end
          if let substeps { settings.selfRefineSubsteps = substeps }
        }
      }
      if let threshold = value("--self-refine-threshold").flatMap(Float.init) { settings.selfRefineThreshold = threshold }
      if let perturb = value("--self-refine-perturb").flatMap(Float.init) { settings.selfRefinePerturb = perturb }
      // MiniMax H3 Image text to image: the first N steps see the prompt after a black picture
      // (`LocalImageGenerator.emptyPictureSteps`, KJNodes' "text with empty image").
      if let steps = value("--empty-picture").flatMap(Int.init) {
        settings.emptyPictureSteps = max(steps, 0)
        log("empty picture for the first \(settings.emptyPictureSteps) steps")
      }
      // MiniMax H3 and H3 Image: Sol attention from step START with TAU, or off.
      if let text = value("--sol-attention") {
        let parts = text.split(separator: ":")
        if text == "off" {
          settings.usesSolAttention = false
        } else if parts.count == 2, let start = Int(parts[0]), let tau = Float(parts[1]) {
          settings.usesSolAttention = true
          settings.solAttentionStart = start
          settings.solAttentionTau = tau
        } else {
          log("FAIL --sol-attention takes START:TAU or off, not \(text)")
        }
        log("sol attention \(settings.usesSolAttention ? "from step \(settings.solAttentionStart), tau \(settings.solAttentionTau)" : "off")")
      }
      // The engine's own gate (`ModelTraits.selfRefineIgnored`): say when it will leave it off.
      let selfRefineIgnored = ModelTraits(
        model.selectedModelInfo, sampler: settings.sampler,
        teaCache: settings.teaCache && settings.teaCacheThreshold > 0
      ).selfRefineIgnored
      if let refine = settings.selfRefineConfiguration, let reason = selfRefineIgnored {
        log("self-refine ignored by the engine (\(reason)): steps \(refine.start)-\(refine.end) not refined")
      } else if let refine = settings.selfRefineConfiguration {
        log("self-refine steps \(refine.start)-\(refine.end), \(refine.substeps) sub-steps, threshold \(String(format: "%g", refine.threshold)), perturb \(String(format: "%g", refine.perturb))")
      } else {
        log(settings.selfRefine ? "self-refine off (refines nothing)" : "self-refine off")
      }
      SelfRefine.logger = Self.selfRefineLogger(started: started)
      defer { SelfRefine.logger = nil }
      Snapback.logger = Self.selfRefineLogger(started: started)
      defer { Snapback.logger = nil }
      // --lora FILE[@WEIGHT][,FILE…]: LoRAs from the models folder, weight 1 unless given.
      if let list = value("--lora") {
        settings.loras = list.split(separator: ",").map { entry in
          let parts = entry.split(separator: "@")
          return LoRA(file: String(parts[0]), weight: parts.count > 1 ? Float(parts[1]) ?? 1 : 1, mode: .all)
        }
        log("loras \(settings.loras.map { "\($0.file ?? "?")@\($0.weight)" }.joined(separator: ", "))")
      }
      model.settings = settings
      log("mask blur \(settings.maskBlur), outset \(settings.maskBlurOutset), preserve original \(settings.preserveOriginalAfterInpaint), keep unchanged pixels \(settings.keepUnchangedPixels ? "on" : "off")")
      if let refiner = settings.refinerModel {
        // The step the engine swaps to the refiner at, for DDIM Trailing (`ModelDefaults.refinerKickInStep`).
        let kickIn = ModelDefaults.refinerKickInStep(
          refinerStart: Double(settings.refinerStart), steps: settings.steps, shift: Double(settings.shift))
        log("refiner \(refiner) from \(settings.refinerStart): kick-in at step \(kickIn) of \(settings.steps) (DDIM Trailing schedule)")
      } else {
        log("refiner off")
      }
      // Image to image: --input FILE puts it on the canvas (Edit mode), --input-zoom and
      // --input-offset X,Y (frame pixels) place it, --moodboard FILE[,FILE…] adds references
      // (FILE@WEIGHT for a weight), --mode generate|edit overrides the mode.
      if let path = value("--input") {
        guard let image = ImageLoader.image(at: URL(fileURLWithPath: path)) else {
          log("can't read input \(path)")
          if args.contains("--quit") { AppLifecycle.quit() }
          return
        }
        model.setCanvasImage(image)
        if let zoom = value("--input-zoom").flatMap(Double.init) { model.canvas.zoom(to: zoom) }
        if let offset = value("--input-offset")?.split(separator: ",").compactMap({ Double($0) }),
          offset.count == 2
        {
          model.canvas.offset = CGSize(width: offset[0], height: offset[1])
        }
        if let rect = value("--mask-rect")?.split(separator: ",").compactMap({ Double($0) }), rect.count == 4 {
          model.canvasMask = CanvasMask(strokes: [.rect(CGRect(x: rect[0], y: rect[1], width: rect[2], height: rect[3]))])
          log("mask rectangle \(rect.map { String(format: "%g", $0) }.joined(separator: ","))")
        }
      }
      if let list = value("--moodboard") {
        for entry in list.split(separator: ",") {
          let parts = entry.split(separator: "@")
          guard let image = ImageLoader.image(at: URL(fileURLWithPath: String(parts[0]))) else {
            log("can't read moodboard image \(parts[0])")
            continue
          }
          model.moodboard.add(image)
          if parts.count > 1, let weight = Float(parts[1]), let id = model.moodboard.items.last?.id {
            model.moodboard.setWeight(weight, for: id)
          }
        }
      }
      if let path = value("--audio") {
        do {
          try model.audio.set(URL(fileURLWithPath: path))
          log("audio \(model.audio.name), \(model.audio.duration) s")
        } catch {
          log("can't read audio \(path): \(error.localizedDescription)")
        }
      }
      if let mode = value("--mode").flatMap(CreateModel.CanvasMode.init(rawValue:)) {
        model.canvasMode = mode
      }
      log(
        "mode \(model.canvasMode.rawValue)\(model.canEdit ? "" : " (runs as generate)"), canvas \(model.image.map { "\($0.width)x\($0.height)" } ?? "empty"), moodboard \(model.moodboard.items.count), references \(model.usesReferences ? "used" : "not used"), strength \(settings.strength)"
      )
      if let skip = model.keepUnchangedPixelsSkip {
        log("keep unchanged pixels row \(Snapback.rowNote(skip).disables ? "disabled" : "enabled, not applied"): \(skip)")
      } else {
        log("keep unchanged pixels row enabled")
      }
      if let snapshotDir, let image = model.image,
        let input = model.canvas.render(image, size: CGSize(width: settings.width, height: settings.height)),
        let png = ImageTensor.png(input)
      {
        try? png.write(to: snapshotDir.appendingPathComponent("input.png"))
      }
      if let seed = value("--seed").flatMap(UInt32.init) {
        model.seed = seed
        model.seedLocked = true
      }
      model.prompt = value("--prompt") ?? "a lighthouse on a cliff at dusk"
      let cancelAt = value("--cancel-at-step").flatMap(Int.init)

      log("generate \(settings.width)x\(settings.height) seed \(model.seed)")
      model.generate()
      var lastStatus = ""
      var cancelRequestedAt: Date?
      var snapshotted = false
      while model.isBusy {
        let status: String
        switch model.phase {
        case .running(let message): status = message
        case .cancelling: status = "Cancelling…"
        case .idle: status = model.isLoadingModel ? "Loading model…" : "Idle"
        }
        if status != lastStatus {
          log(status + (model.image != nil ? " (preview)" : ""))
          lastStatus = status
        }
        if !snapshotted, model.step >= max(model.totalSteps / 2, 1), model.image != nil,
          let snapshotDir
        {
          snapshot(to: snapshotDir.appendingPathComponent("midway.png"))
          snapshotted = true
        }
        if editDuringRun, model.step >= 1, model.settings?.guidanceScale == guidanceAtStart {
          model.settings?.guidanceScale = guidanceAtStart + 1
          log("changed guidance to \(guidanceAtStart + 1) mid-run")
        }
        if let cancelAt, cancelRequestedAt == nil, model.step >= cancelAt {
          log("cancel at step \(model.step)")
          cancelRequestedAt = Date()
          model.cancel()
        }
        try? await Task.sleep(for: .milliseconds(20))
      }
      if let cancelRequestedAt {
        log(String(format: "stopped %.2fs after cancel", Date().timeIntervalSince(cancelRequestedAt)))
      }
      if let timings = model.queue.recent.first?.timings {
        for line in timings.lines { log("timings: \(line)") }
      }
      if let error = model.errorMessage { log("error: \(error)") }
      if let step = model.lastSavedStep {
        log("saved step \(step.logicalTime) in \(model.history.project.url.path), input \(model.history.item(step)?.inputTensorId != nil ? "recorded" : "none")")
        let saved = await model.history.moodboard(at: step, in: model.history.project.name)
        log("moodboard saved with the step: \(saved.count) (weights \(saved.map(\.weight)))")
        if let item = model.history.item(step), let clip = item.clip {
          log("clip \(clip.clipId): \(clip.frames.count) frames at \(clip.framesPerSecond) fps, audio \(clip.audioId != nil ? "yes" : "no")")
          do {
            let url = try await model.history.videoFile(for: item)
            let settings = await ClipVideo.settings(at: url)
            log("video \(url.path), settings \(settings != nil ? "embedded" : "missing")")
            if args.contains("--check-video") { await checkVideo(item, file: url, model: model, log: log) }
            if let snapshotDir {
              try? FileManager.default.removeItem(at: snapshotDir.appendingPathComponent("result.mp4"))
              try? FileManager.default.copyItem(at: url, to: snapshotDir.appendingPathComponent("result.mp4"))
            }
          } catch {
            log("video: \(error.localizedDescription)")
          }
        }
        if editDuringRun, let item = model.history.item(step) {
          let saved = item.sidecar.guidanceScale
          log("\(saved == guidanceAtStart ? "PASS" : "FAIL") run used guidance \(saved) (start \(guidanceAtStart)); inspector now \(model.settings?.guidanceScale ?? -1)")
        }
      }
      if let snapshotDir {
        snapshot(to: snapshotDir.appendingPathComponent("final.png"))
        // The saved step's own pixels: at large sizes (16 MP) the canvas can still be showing the
        // previous image when the run ends.
        var result = model.image
        if let step = model.lastSavedStep, let item = model.history.item(step),
          let saved = await model.history.image(for: item)
        {
          result = saved
        }
        if let image = result, let png = ImageTensor.png(image) {
          try? png.write(to: snapshotDir.appendingPathComponent("result.png"))
        }
      }
      // --then PROMPT: a second run in the same launch, in Edit mode on the first result, with
      // --then-moodboard FILE[,FILE…] as its moodboard (iterating in place).
      if let then = value("--then") {
        model.prompt = then
        model.canvasMode = .edit
        if let list = value("--then-moodboard") {
          for path in list.split(separator: ",") {
            if let image = ImageLoader.image(at: URL(fileURLWithPath: String(path))) {
              model.moodboard.add(image)
            }
          }
        }
        if let seed = value("--then-seed").flatMap(UInt32.init) { model.seed = seed }
        if let snapshotDir, let image = model.image,
          let input = model.canvas.render(image, size: CGSize(width: settings.width, height: settings.height)),
          let png = ImageTensor.png(input)
        {
          try? png.write(to: snapshotDir.appendingPathComponent("then-input.png"))
        }
        log("then: edit with moodboard \(model.moodboard.items.count), seed \(model.seed)")
        let previous = model.lastSavedStep
        model.generate()
        try? await Task.sleep(for: .milliseconds(200))
        while model.isBusy { try? await Task.sleep(for: .milliseconds(100)) }
        if let error = model.errorMessage { log("error: \(error)") }
        if let step = model.lastSavedStep, step != previous {
          log("saved step \(step.logicalTime)")
        }
        if let snapshotDir, let image = model.image, let png = ImageTensor.png(image) {
          try? png.write(to: snapshotDir.appendingPathComponent("then-result.png"))
        }
      }
      if args.contains("--quit") { AppLifecycle.quit() }
    }
  }

  /// `--check-video`, after a video run: the MP4 has every frame and the soundtrack, Use Frame
  /// as Input makes that frame current, and deleting the clip removes its frames, clip row and
  /// sound.
  private static func checkVideo(
    _ item: HistoryItem, file: URL, model: CreateModel, log: (String) -> Void
  ) async {
    guard let clip = item.clip else { return }
    func check(_ ok: Bool, _ what: String) { log("\(ok ? "PASS" : "FAIL") \(what)") }
    let asset = AVURLAsset(url: file)
    let videoTracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
    let audioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
    let frames = (try? await videoTracks.first?.load(.timeRange))
      .map { Int(($0.duration.seconds * clip.framesPerSecond).rounded()) } ?? 0
    check(frames == clip.frames.count, "MP4 has \(frames) of \(clip.frames.count) frames")
    check(audioTracks.isEmpty == (clip.audioId == nil), "MP4 sound matches the clip (\(audioTracks.count) audio tracks)")
    model.useFrame(clip.frames.count - 1, of: item)
    try? await Task.sleep(for: .milliseconds(500))
    check(model.history.currentTensorId == clip.frames.last, "Use Last Frame makes the last frame current")
    check(model.canvasClip == nil && model.image != nil, "the canvas shows the frame, not the clip")
    let project = model.history.project
    do {
      try await model.history.delete([item])
      let tree = project.tree()
      check(!clip.frames.contains { tree.step(tensorId: $0) != nil }, "deleting removes every frame")
      check(clip.audioId.map { project.audio(id: $0) == nil } ?? true, "deleting removes the sound")
      check(model.history.item(tensorId: item.tensorId) == nil, "History no longer lists it")
    } catch {
      log("FAIL delete: \(error.localizedDescription)")
    }
  }

  private static func reuse(_ model: CreateModel, navigation: Navigation) {
    let args = CommandLine.arguments
    func value(_ name: String) -> String? {
      guard let index = args.firstIndex(of: name), index + 1 < args.count else { return nil }
      return args[index + 1]
    }
    let snapshotDir = value("--snapshot-dir").map { URL(fileURLWithPath: $0) }
    Task { @MainActor in
      let started = Date()
      func log(_ message: String) {
        print(String(format: "[%7.2fs] ", Date().timeIntervalSince(started)) + message)
        fflush(stdout)
      }
      @MainActor func finish() { if args.contains("--quit") { AppLifecycle.quit() } }
      while !model.history.isLoaded || model.models.isEmpty || model.isBusy {
        try? await Task.sleep(for: .milliseconds(100))
      }
      log("history: \(model.history.items.count) items")
      let target = value("--reuse") ?? "latest"
      guard
        let item = target == "latest"
          ? model.history.items.first
          : model.history.items.first(where: { target == "\($0.id.logicalTime)" })
      else {
        log("no history item \(target)")
        return finish()
      }
      navigation.section = .history
      try? await Task.sleep(for: .milliseconds(800))
      if let snapshotDir { snapshot(to: snapshotDir.appendingPathComponent("history.png")) }

      let newSeed = args.contains("--new-seed")
      log(
        "\(newSeed ? "rerun" : "use settings") step \(item.id.logicalTime): \(item.sidecar.model) seed \(item.sidecar.seed) steps \(item.sidecar.steps)"
      )
      guard model.canUse(item) else {
        log("item can't be used (model not downloaded?)")
        return finish()
      }
      let previous = model.lastSavedStep
      model.use(item, newSeed: newSeed)
      navigation.section = .create
      if !newSeed {
        // Reproducing the step needs its seed, whatever Random the user left on (a scripted
        // run doesn't save this).
        model.seedLocked = true
        while model.isBusy { try? await Task.sleep(for: .milliseconds(100)) }
        let mismatched = registryMismatches(model, dump: item.sidecar.configuration)
        log("loaded: model \(model.selectedModel ?? "?") seed \(model.seed) locked \(model.seedLocked) registry fields differing from sidecar: \(mismatched)")
        model.generate()
      }
      while !model.isBusy, model.lastSavedStep == previous, model.errorMessage == nil {
        try? await Task.sleep(for: .milliseconds(50))
      }
      while model.isBusy { try? await Task.sleep(for: .milliseconds(100)) }
      if let error = model.errorMessage { log("error: \(error)") }
      guard let step = model.lastSavedStep, step != previous, let saved = model.history.item(step)
      else {
        log("no new image")
        return finish()
      }
      log("saved step \(step.logicalTime) seed \(model.seed)")
      if let original = await model.history.image(for: item),
        let rerun = await model.history.image(for: saved),
        let difference = pixelDifference(original, rerun)
      {
        log("pixels differing from original: \(difference.count) of \(difference.total), max channel delta \(difference.maxDelta)")
      }
      if let snapshotDir { snapshot(to: snapshotDir.appendingPathComponent("create.png")) }
      finish()
    }
  }

  /// Resizes the main window back and forth and logs the average time per frame.
  ///
  ///   Atelier --resize-bench [--frames N] [--quit]
  private static func resizeBench(_ model: CreateModel) {
    let args = CommandLine.arguments
    let frames = args.firstIndex(of: "--frames").flatMap { Int(args[$0 + 1]) } ?? 120
    Task { @MainActor in
      while model.models.isEmpty || model.settings == nil || model.isBusy {
        try? await Task.sleep(for: .milliseconds(100))
      }
      try? await Task.sleep(for: .seconds(2))
      guard let (average, worst) = AutomationWindows.resizeBench(frames: frames) else {
        print("resize bench: no visible window (screen locked?)")
        if args.contains("--quit") { AppLifecycle.quit() }
        return
      }
      print(String(format: "resize bench: %d frames, %.1f ms average, %.1f ms worst", frames, average * 1000, worst * 1000))
      fflush(stdout)
      if args.contains("--quit") { AppLifecycle.quit() }
    }
  }

  /// Registry settings whose current value differs from a sidecar's configuration dump.
  private static func registryMismatches(_ model: CreateModel, dump: [String: JSONValue]) -> [String] {
    // A step made without Self-Refine keeps none of its numbers (`ProjectMapping.dump(of:)`).
    let unkept: Set<String> =
      dump["selfRefine"] == .bool(true)
        ? [] : ["selfRefineStart", "selfRefineEnd", "selfRefineSubsteps", "selfRefineThreshold", "selfRefinePerturb"]
    return SettingsRegistry.all.compactMap { descriptor in
      if unkept.contains(descriptor.id) { return nil }
      guard let expected = descriptor.read(dump), let actual = model.value(descriptor) else {
        return "\(descriptor.id) (missing)"
      }
      // Round-trip the dump value through a configuration so float encodings compare equal.
      guard var probe = model.settings else { return nil }
      descriptor.set(&probe, expected)
      return descriptor.get(probe) == actual ? nil : "\(descriptor.id): \(actual) ≠ \(expected)"
    }
  }

  /// Scripted checks of the Phase 4 library, logged as PASS/FAIL lines:
  ///
  ///   Atelier --library-check [--import-lora FILE [--lora-name NAME]]
  ///           [--generate-with-lora MODEL [--steps N] [--seed N] [--lora-weight W]
  ///            [--input FILE] [--guidance G]]
  ///           [--delete-lora FILE] [--download MODEL [--cancel-after-bytes N]]
  ///           [--import-model FILE [--model-name NAME]] [--generate-model [MODEL] [--steps N]]
  ///           [--install-h3-image MODEL.safetensors [--h3-image-vae VAE.safetensors] [--keep-full] [--8bit-s | --4bit-s | --6bit-sh]]
  ///           [--download-h3-image [--stop-download-after-bytes N] [--keep-full] [--8bit-s | --4bit-s | --6bit-sh]]
  ///           [--make-8bit MODEL [--8bit-s | --4bit-s | --6bit-sh | --8bit-sh]] [--compare-weights REFERENCE [--compare-model MODEL]]
  ///           [--delete-model MODEL]
  ///           [--snapshot-dir DIR] [--quit]
  ///
  /// The flags that change model files (--import-lora, --delete-lora, --download, --import-model,
  /// --install-h3-image, --download-h3-image, --make-8bit, --delete-model) need every models folder
  /// inside a temporary folder (copies), or the run is refused before anything changes.
  ///
  /// Loads the catalog, imports a LoRA and checks it's registered and offered only for models of
  /// its family, generates with it in the same session, deletes a LoRA, starts (and optionally
  /// cancels) a model download, and imports a model checkpoint and generates with it.
  /// --install-h3-image runs the guided MiniMax H3 Image install (`ModelLibrary.installH3Image`)
  /// on the model file, with the VAE given or found beside it: imports and registers the model,
  /// converts the VAE, makes the 8-bit SH copy (8-bit S with --8bit-s, 4-bit S with --4bit-s, 6-bit SH with --6bit-sh) and, unless --keep-full is given, trashes the
  /// full-precision copy (never the .safetensors). Needs about 90 GB free and takes many minutes;
  /// the text encoder downloads afterwards if it's missing, and the run waits for that.
  private static func libraryCheck(
    _ model: CreateModel, navigation: Navigation, layouts: LayoutStore, presets: PresetStore,
    library: ModelLibrary
  ) {
    let args = CommandLine.arguments
    func value(_ name: String) -> String? {
      guard let index = args.firstIndex(of: name), index + 1 < args.count else { return nil }
      return args[index + 1]
    }
    let snapshotDir = value("--snapshot-dir").map { URL(fileURLWithPath: $0) }
    // The flags that add, convert, download or delete model files only run in temporary models
    // folders (copies); listing the catalog and generating read the person's folders as they are.
    let mutating = ["--import-lora", "--delete-lora", "--download", "--import-model", "--install-h3-image", "--download-h3-image", "--make-8bit", "--delete-model"]
      .filter(args.contains)
    if !mutating.isEmpty {
      requireScratch([model.modelsDirectory] + model.additionalModelsDirectories, for: "--library-check " + mutating.joined(separator: " "))
    }
    Task { @MainActor in
      let started = Date()
      func log(_ message: String) {
        print(String(format: "[%7.2fs] ", Date().timeIntervalSince(started)) + message)
        fflush(stdout)
      }
      func check(_ ok: Bool, _ message: String) { log((ok ? "PASS " : "FAIL ") + message) }
      @MainActor func shot(_ name: String) async {
        try? await Task.sleep(for: .seconds(1))
        if let snapshotDir { snapshot(to: snapshotDir.appendingPathComponent(name)) }
      }
      @MainActor func finish() { if args.contains("--quit") { AppLifecycle.quit() } }
      // An empty models folder (the guided install starts from one) never gets a model or
      // settings, so give up waiting for them after a while.
      let waitStarted = Date()
      while model.models.isEmpty || model.settings == nil || model.isBusy {
        if model.models.isEmpty, !model.isBusy, Date().timeIntervalSince(waitStarted) > 15 { break }
        try? await Task.sleep(for: .milliseconds(100))
      }
      ensureWindow(model, navigation: navigation, layouts: layouts, presets: presets)

      await library.refresh()
      let downloaded = library.catalog.filter(\.isDownloaded)
      log("catalog: \(library.catalog.count) models, \(downloaded.count) downloaded (\(ModelsView.bytes(library.downloadedSize))), free \(library.freeSpace.map(ModelsView.bytes) ?? "?"), LoRAs \(library.loras.count)")
      check(library.catalog.count > downloaded.count, "catalog lists models that aren't downloaded")
      let pickerFiles = Set(model.models.map(\.file))
      let libraryFiles = Set(downloaded.map(\.file))
      check(
        pickerFiles == libraryFiles,
        "downloaded models match Create's model picker (only in library: \(libraryFiles.subtracting(pickerFiles).sorted()), only in picker: \(pickerFiles.subtracting(libraryFiles).sorted()))")
      navigation.section = .models
      await shot("models.png")

      var importedFile: String?
      if let path = value("--import-lora") {
        let source = URL(fileURLWithPath: path)
        let before = Set(library.loras.map(\.file))
        library.prepareImport([source])
        if let name = value("--lora-name"), let item = library.importing.first {
          library.updateImport(item.id, name: name)
        }
        navigation.section = .loras
        await shot("import-sheet.png")
        let importStart = Date()
        library.runImports(version: nil, asksH3: false)
        while library.isImporting { try? await Task.sleep(for: .milliseconds(100)) }
        if let error = library.errorMessage { log("error: \(error)") }
        let added = library.loras.filter { !before.contains($0.file) }
        importedFile = added.first?.file
        check(added.count == 1, String(format: "imported %@ in %.1fs: %@", source.lastPathComponent, Date().timeIntervalSince(importStart), added.map { "\($0.file) (\($0.name), \($0.family), \($0.size.map(ModelsView.bytes) ?? "missing"))" }.joined()))
        if let lora = added.first {
          check(lora.isDownloaded, "converted file is in the models folder")
          for candidate in model.models {
            let fits = lora.fits(ModelLibrary.loraFamilies(forModel: candidate.version, file: candidate.file))
            if fits || candidate.file.hasPrefix("moss") || candidate.file.hasPrefix("krea") {
              log("  offered for \(candidate.file) (\(candidate.version ?? "?")): \(fits)")
            }
          }
          let offered = model.models.filter {
            lora.fits(ModelLibrary.loraFamilies(forModel: $0.version, file: $0.file))
          }
          check(
            !offered.isEmpty && offered.allSatisfy { lora.versions.map(ModelLibrary.familyName).contains($0.version ?? "") },
            "offered for \(offered.count) \(lora.family) model(s) and no others")
        }
        await shot("loras.png")
      }

      if let target = value("--generate-with-lora") {
        let file = value("--lora-file") ?? importedFile
        let lora = library.loras.first { $0.file == file }
        guard let lora else {
          log("no LoRA to generate with")
          return finish()
        }
        model.selectedModel = target
        try? await Task.sleep(for: .milliseconds(300))
        while model.isBusy { try? await Task.sleep(for: .milliseconds(100)) }
        model.resetToModelDefaults(undoManager: nil)
        guard var settings = model.settings, model.selectedModel == target else {
          log("model \(target) didn't load")
          return finish()
        }
        let weight = value("--lora-weight").flatMap(Float.init) ?? 1
        settings.loras = [LoRA(file: lora.file, weight: weight, mode: .all)]
        if let steps = value("--steps").flatMap(Int.init) { settings.steps = steps }
        if let guidance = value("--guidance").flatMap(Float.init) { settings.guidanceScale = guidance }
        settings.width = 512
        settings.height = 512
        model.settings = settings
        model.seed = value("--seed").flatMap(UInt32.init) ?? 42
        model.seedLocked = true
        model.prompt = value("--prompt") ?? "portrait photo of a woman in a garden"
        // An edit LoRA reads the canvas as a reference image.
        if let path = value("--input"), let input = ImageLoader.image(at: URL(fileURLWithPath: path)) {
          model.setCanvasImage(input)
        }
        navigation.section = .create
        let previous = model.lastSavedStep
        log("generate with \(lora.file) weight \(weight) on \(target), \(settings.steps) steps, mode \(model.effectiveCanvasMode), references \(model.usesReferences)")
        model.generate()
        while model.isBusy { try? await Task.sleep(for: .milliseconds(100)) }
        if let error = model.errorMessage { log("error: \(error)") }
        if let step = model.lastSavedStep, step != previous {
          let saved = model.history.item(step)
          let savedLoRAs = saved?.sidecar.configuration["loras"].map { "\($0)" } ?? "none"
          check(true, "saved step \(step.logicalTime), project loras \(savedLoRAs)")
          if let snapshotDir, let saved, let image = await model.history.image(for: saved),
             let png = ImageTensor.png(image)
          {
            try? png.write(to: snapshotDir.appendingPathComponent("result-with-lora.png"))
          }
        } else {
          check(false, "no image saved")
        }
        await shot("create-with-lora.png")
      }

      if let file = value("--delete-lora"), let lora = library.loras.first(where: { $0.file == file }) {
        library.delete(lora)
        let registry = (try? String(contentsOfFile: ModelRegistry.url(in: URL(fileURLWithPath: model.modelsDirectory)).path, encoding: .utf8)) ?? ""
        check(!library.loras.contains { $0.file == file } && !registry.contains(file), "deleted \(file) and its entry in Atelier's list")
        check(!FileManager.default.fileExists(atPath: model.modelsDirectory + "/" + file), "file moved to the Trash")
      }

      if let file = value("--download"), let entry = library.catalog.first(where: { $0.file == file }) {
        let cancelAfter = value("--cancel-after-bytes").flatMap(Int64.init)
        library.download(entry)
        var last = ""
        var loggedTenth = -1
        while let progress = library.downloads[file] {
          let line = ModelStatus.describe(progress)
          last = line
          let tenth = Int((progress.fraction ?? 0) * 10)
          if tenth != loggedTenth {
            log("progress: \(line)")
            loggedTenth = tenth
          }
          if let cancelAfter, progress.bytesWritten >= cancelAfter {
            log("progress: \(line); cancelling")
            library.cancelDownload(file)
            break
          }
          try? await Task.sleep(for: .milliseconds(250))
        }
        while library.downloads[file] != nil { try? await Task.sleep(for: .milliseconds(100)) }
        if let error = library.errorMessage { log("error: \(error)") }
        let isDownloaded = library.catalog.first { $0.file == file }?.isDownloaded ?? false
        log("last progress: \(last); catalog now \(library.catalog.count) models, \(library.downloadedCount) downloaded")
        check(cancelAfter == nil ? isDownloaded : !isDownloaded, "download \(cancelAfter == nil ? "finished" : "cancelled"): downloaded \(isDownloaded), in Create's picker \(model.models.contains { $0.file == file })")
      }
      var importedModel: String?
      if let path = value("--import-model") {
        let source = URL(fileURLWithPath: path)
        let before = Set(library.catalog.map(\.file))
        library.prepareModelImport([source])
        while library.importingModels.contains(where: \.isInspecting) {
          try? await Task.sleep(for: .milliseconds(100))
        }
        if let item = library.importingModels.first {
          log("inspected \(source.lastPathComponent): \(item.family ?? "?") \(item.problem ?? "")")
          if let name = value("--model-name") { library.updateModelImport(item.id, name: name) }
        }
        navigation.section = .models
        await shot("model-import-sheet.png")
        let importStart = Date()
        let canImport = library.importingModels.contains(where: \.canImport)
        // A VAE adds no model. MiniMax H3 Image's goes into the folder imports go to as that model's
        // own VAE while no folder has one; with one there, a VAE is imported as another VAE, under a
        // name of its own and listed in that folder's Atelier file, and the installed one stays.
        let isVAE = library.importingModels.first.map { $0.isH3ImageVAE || $0.vae != nil } ?? false
        let vaeFile = library.addFolder.appendingPathComponent(H3ImageVAEImporter.file)
        let vaeBefore = (try? FileManager.default.attributesOfItem(atPath: vaeFile.path)[.modificationDate]) as? Date
        let vaeInstalled = ModelLibrary.folder(of: H3ImageVAEImporter.file, in: library.directories) != nil
        let importedVAEsBefore = Set(ModelLibrary.registry.merged.vaes.map(\.entry.file))
        let isAlternativeVAE = vaeInstalled || library.importingModels.first?.vae != nil
        library.runModelImports()
        if !canImport { library.cancelModelImports() }
        var loggedTenth = -1
        while library.isImportingModels {
          if let progress = library.importingModels.first?.progress, Int(progress * 10) != loggedTenth {
            loggedTenth = Int(progress * 10)
            log(String(format: "import progress: %.0f%%", progress * 100))
          }
          try? await Task.sleep(for: .milliseconds(250))
        }
        if let error = library.errorMessage { log("error: \(error)") }
        let added = library.catalog.filter { !before.contains($0.file) }
        if isVAE {
          let written = (try? FileManager.default.attributesOfItem(atPath: vaeFile.path)[.modificationDate]) as? Date
          if isAlternativeVAE {
            let new = ModelLibrary.registry.merged.vaes.filter { !importedVAEsBefore.contains($0.entry.file) }
            let landed = new.first.map { ModelLibrary.folder(of: $0.entry.file, in: library.directories) != nil } ?? false
            check(
              canImport && added.isEmpty && new.count == 1 && landed && written == vaeBefore,
              "VAE import of \(source.lastPathComponent) as another VAE: \(new.map { "\($0.entry.file) (\($0.entry.name), \($0.entry.version.rawValue))" }.joined()), \(H3ImageVAEImporter.file) \(written == vaeBefore ? "unchanged" : "changed")")
          } else {
            check(
              added.isEmpty && written != nil && written != vaeBefore,
              String(format: "VAE import of %@ in %.1fs: %@", source.lastPathComponent, Date().timeIntervalSince(importStart), vaeFile.path))
          }
        } else {
        check(
          canImport ? added.count == 1 : added.isEmpty,
          String(format: "import of %@ in %.1fs: %@", source.lastPathComponent, Date().timeIntervalSince(importStart), added.map { "\($0.file) (\($0.name), \($0.version ?? "?"))" }.joined()))
        if let entry = added.first {
          // Imports go to the add folder, which needn't be the main one: read the Atelier file of the
          // folder the file landed in, and on failure say which folders' lists have it.
          func registry(_ folder: URL) -> String {
            (try? String(contentsOf: ModelRegistry.url(in: folder), encoding: .utf8)) ?? ""
          }
          let landed = library.folders[entry.file] ?? library.addFolder
          let registered = library.isCustom(entry) && registry(landed).contains(entry.file)
          let listing = library.directories.filter { registry($0).contains(entry.file) }.map(\.path)
          check(
            registered,
            "registered in \(landed.path)/\(ModelRegistry.fileName) as Imported"
              + (registered ? "" : " (isCustom \(library.isCustom(entry)); listed in: \(listing.isEmpty ? "no folder's Atelier file" : listing.joined(separator: ", ")))"))
          while library.downloads[entry.file] != nil {
            if let progress = library.downloads[entry.file] { log("dependencies: \(ModelStatus.describe(progress))") }
            try? await Task.sleep(for: .seconds(2))
          }
          let ready = library.catalog.first { $0.file == entry.file }?.isDownloaded ?? false
          check(ready && model.models.contains { $0.file == entry.file }, "ready (dependencies present) and in Create's model picker")
          await shot("models-imported.png")
          importedModel = entry.file
        }
        }
      }

      let downloadsH3Image = args.contains("--download-h3-image")
      if downloadsH3Image || value("--install-h3-image") != nil {
        let started = Date()
        let keepFull = args.contains("--keep-full")
        var sources: [URL] = []
        if let path = value("--install-h3-image") { sources.append(URL(fileURLWithPath: path)) }
        if let vae = value("--h3-image-vae") { sources.append(URL(fileURLWithPath: vae)) }
        let format: MOSSImporter.EightBit = args.contains("--8bit-s") ? .rowwise : args.contains("--6bit-sh") ? .rowwise6BitHadamard : args.contains("--4bit-s") ? .rowwise4Bit : .rowwise8BitHadamard
        // --stop-download-after-bytes N: Cancel once N bytes are in, then run again, which resumes.
        var stopAfter = value("--stop-download-after-bytes").flatMap(Int64.init)
        var finished = false
        while true {
          library.resetH3ImageInstall()
          let install = Task {
            downloadsH3Image
              ? await library.downloadAndInstallH3Image(format: format, trashFullPrecision: !keepFull)
              : await library.installH3Image(files: sources, format: format, trashFullPrecision: !keepFull)
          }
          var lastLine = ""
          while library.h3ImageInstall.isRunning || library.h3ImageInstall == .init() {
            let state = library.h3ImageInstall
            let line = "install: \(state.stage?.title(state.format) ?? "starting") \(state.progress.map { String(format: "%.0f%%", $0 * 100) } ?? "")"
            if line != lastLine { log(line); lastLine = line }
            if let limit = stopAfter, let download = state.download, download.bytesWritten >= limit {
              log("stopping the download at \(ModelsView.bytes(download.bytesWritten)) of \(download.file)")
              library.cancelH3ImageDownload()
              stopAfter = nil
            }
            try? await Task.sleep(for: .milliseconds(500))
          }
          finished = await install.value
          if !finished, library.h3ImageInstall.error == ModelLibrary.H3ImageInstallError.downloadStopped.localizedDescription {
            let staging = library.addFolder.appendingPathComponent(ModelLibrary.stagingFolderName)
              .appendingPathComponent(ModelLibrary.h3ImageRepo.replacingOccurrences(of: "/", with: "__"))
            check(
              ModelLibrary.allocatedSize(of: staging) > 0,
              "stopped download kept \(ModelsView.bytes(ModelLibrary.allocatedSize(of: staging))) for next time")
            log("running again to resume")
            continue
          }
          break
        }
        let state = library.h3ImageInstall
        if let error = state.error { log("error: \(error)") }
        check(finished, String(format: "install finished in %.0fs", Date().timeIntervalSince(started)))
        let installed = library.catalog.filter {
          ModelZoo.specificationForModel($0.file)?.version == .minimaxH3Image && library.isCustom($0)
        }
        let full = installed.first { $0.file.hasSuffix("_f16.ckpt") }
        let small = installed.first { $0.file.hasSuffix("_" + format.fileSuffix) }
        check(
          !installed.isEmpty && installed.allSatisfy(\.isDownloaded),
          "model imported and registered: \(installed.map(\.file).joined(separator: ", "))")
        check(
          ModelLibrary.folder(of: H3ImageVAEImporter.file, in: library.directories) != nil,
          "VAE \(H3ImageVAEImporter.file) present")
        check(
          small?.isDownloaded == true && model.models.contains { $0.file == small?.file },
          "\(format.title) copy made and registered: \(small?.file ?? "missing") \(small.flatMap { library.sizes[$0.file] }.map(ModelsView.bytes) ?? "?")")
        check(
          keepFull ? full != nil : full == nil,
          keepFull ? "full-precision copy kept" : "full-precision copy trashed and unregistered")
        for source in sources {
          check(FileManager.default.fileExists(atPath: source.path), "\(source.lastPathComponent) left in place")
        }
        if downloadsH3Image {
          let staging = library.addFolder.appendingPathComponent(ModelLibrary.stagingFolderName)
            .appendingPathComponent(ModelLibrary.h3ImageRepo.replacingOccurrences(of: "/", with: "__"))
          check(!FileManager.default.fileExists(atPath: staging.path), "downloads deleted after the install")
        }
        if let file = small?.file ?? full?.file {
          while library.downloads[file] != nil {
            if let progress = library.downloads[file] { log("dependencies: \(ModelStatus.describe(progress))") }
            try? await Task.sleep(for: .seconds(2))
          }
        }
        navigation.section = .models
        await shot("models-h3-image.png")
      }

      if let file = value("--make-8bit"), let entry = library.catalog.first(where: { $0.file == file }) {
        let format: MOSSImporter.EightBit =
          args.contains("--8bit-sh") ? .rowwise8BitHadamard : args.contains("--6bit-sh") ? .rowwise6BitHadamard : args.contains("--4bit-s") ? .rowwise4Bit : args.contains("--8bit-s") ? .rowwise : .palettized
        let started = Date()
        let copy = ModelLibrary.eightBitFile(for: file, format)
        library.make8BitCopy(entry, format)
        while library.quantizing[copy] != nil { try? await Task.sleep(for: .milliseconds(250)) }
        if let error = library.errorMessage { log("error: \(error)") }
        let made = library.catalog.first { $0.file == copy }
        check(
          made?.isDownloaded == true && library.isCustom(made!) && model.models.contains { $0.file == copy },
          String(format: "%@ copy %@ (%@, %@) in %.0fs", format.title, copy, made?.name ?? "missing", library.sizes[copy].map(ModelsView.bytes) ?? "?", Date().timeIntervalSince(started)))
      }

      if let reference = value("--compare-weights"),
        let file = value("--compare-model") ?? importedModel
      {
        let directory = model.modelsDirectory
        let result = await Task.detached {
          compareWeights(directory + "/" + file, reference: directory + "/" + reference)
        }.value
        log("weights vs \(reference): \(result.summary)")
        check(result.ok, "\(file) has the reference's tensors with matching shapes and values")
      }

      if args.contains("--generate-model") {
        let named = value("--generate-model").flatMap { $0.hasPrefix("--") ? nil : $0 }
        if let file = named ?? importedModel {
          model.selectedModel = file
          try? await Task.sleep(for: .milliseconds(300))
          while model.isBusy { try? await Task.sleep(for: .milliseconds(100)) }
          model.resetToModelDefaults(undoManager: nil)
          if var settings = model.settings, model.selectedModel == file {
            if let steps = value("--steps").flatMap(Int.init) { settings.steps = steps }
            settings.width = 512
            settings.height = 512
            model.settings = settings
            model.seed = value("--seed").flatMap(UInt32.init) ?? 42
            model.seedLocked = true
            model.prompt = value("--prompt") ?? "a lighthouse on a cliff at sunset"
            navigation.section = .create
            let previous = model.lastSavedStep
            log("generate with \(file), \(settings.steps) steps")
            model.generate()
            while model.isBusy { try? await Task.sleep(for: .milliseconds(100)) }
            if let error = model.errorMessage { log("error: \(error)") }
            check(model.lastSavedStep != nil && model.lastSavedStep != previous, "generated with \(file)")
            if let snapshotDir, let image = model.image,
              let destination = CGImageDestinationCreateWithURL(
                snapshotDir.appendingPathComponent("generated.png") as CFURL, "public.png" as CFString,
                1, nil)
            {
              CGImageDestinationAddImage(destination, image, nil)
              CGImageDestinationFinalize(destination)
            }
            await shot("create-model.png")
          } else {
            check(false, "model \(file) didn't load")
          }
        } else {
          log("no model to generate with")
        }
      }

      if let file = value("--delete-model"),
        let entry = library.catalog.first(where: { $0.file == file })
      {
        await library.delete(entry)
        let isDownloaded = library.catalog.first { $0.file == file }?.isDownloaded ?? false
        check(
          !isDownloaded && !model.models.contains { $0.file == file }
            && !FileManager.default.fileExists(atPath: model.modelsDirectory + "/" + file),
          "deleted model \(file); Create now selects \(model.selectedModel ?? "nothing")")
      }
      finish()
    }
  }

  /// Compares two weight stores tensor by tensor: same keys, same shapes, and cosine similarity
  /// of the values (on a prefix of each tensor). A converted fine-tune should sit close to its
  /// base model everywhere; a wrong mapping or row order shows up as a low similarity.
  nonisolated static func compareWeights(_ path: String, reference: String) -> (
    ok: Bool, summary: String
  ) {
    let graph = DynamicGraph()
    let codec: DynamicGraph.Store.Codec = [.q8p, .q6p, .q4p, .i8x, .ezm7, .jit, .externalData]
    var keys = Set<String>()
    var referenceKeys = Set<String>()
    var mismatchedShapes = [String]()
    var similarities = [(String, Double)]()
    graph.openStore(path, flags: .readOnly) { store in
      graph.openStore(reference, flags: .readOnly) { referenceStore in
        keys = Set(store.keys)
        referenceKeys = Set(referenceStore.keys)
        for key in keys.intersection(referenceKeys).sorted() {
          guard let a = store.read(key, codec: codec), let b = referenceStore.read(key, codec: codec)
          else { continue }
          // Vectors may be stored as [n] or [1, n]; only the element count has to agree.
          guard a.shape.reduce(1, *) == b.shape.reduce(1, *) else {
            mismatchedShapes.append(key)
            continue
          }
          // Quantized tensors only decode into a graph variable (on the GPU).
          func decoded(_ store: DynamicGraph.Store, _ shape: TensorShape) -> Tensor<Float> {
            let variable = graph.variable(.GPU(0), format: .NCHW, shape: shape, of: Float.self)
            store.read(key, variable: variable, codec: codec)
            return variable.rawValue.toCPU()
          }
          let x = decoded(store, a.shape)
          let y = decoded(referenceStore, b.shape)
          let count = min(x.shape.reduce(1, *), 1 << 18)
          let similarity = x.withUnsafeBytes { xb in
            y.withUnsafeBytes { yb in
              let xp = xb.bindMemory(to: Float.self)
              let yp = yb.bindMemory(to: Float.self)
              var dot = 0.0
              var xx = 0.0
              var yy = 0.0
              for i in 0..<count {
                dot += Double(xp[i]) * Double(yp[i])
                xx += Double(xp[i]) * Double(xp[i])
                yy += Double(yp[i]) * Double(yp[i])
              }
              return xx > 0 && yy > 0 ? dot / (xx.squareRoot() * yy.squareRoot()) : 1
            }
          }
          similarities.append((key, similarity))
        }
      }
    }
    let worst = similarities.sorted { $0.1 < $1.1 }.prefix(5)
      .map { String(format: "%@ %.3f", $0.0, $0.1) }
    let onlyHere = keys.subtracting(referenceKeys).sorted()
    let onlyThere = referenceKeys.subtracting(keys).sorted()
    let summary =
      "\(keys.count) tensors vs \(referenceKeys.count); only here \(onlyHere.prefix(5)), only in reference \(onlyThere.prefix(5)), shape mismatches \(mismatchedShapes.prefix(5)); lowest similarity \(worst)"
    let ok =
      !keys.isEmpty && onlyHere.isEmpty && onlyThere.isEmpty && mismatchedShapes.isEmpty
      && similarities.allSatisfy { $0.1 > 0.5 }
    return (ok, summary)
  }

  /// Scripted checks of the Phase 3 inspector, logged as PASS/FAIL lines:
  ///
  ///   Atelier --inspector-check [--model A] [--model-b B] [--snapshot-dir DIR] [--quit]
  ///   Atelier --inspector-check --expect-layout NAME [--snapshot-dir DIR] [--quit]
  ///
  /// The first form hides Shift in a custom layout, changes it as search would, round-trips the
  /// layout through export/import, applies a preset across models, checks undo and "Use settings",
  /// reads Strength's hint (the steps a run at 0.5 goes through; all of them at 1), and swaps a
  /// LoRA entry for another as the LoRA row's picker does (order, mode, weight rule, one undo step
  /// named "Change LoRAs"; SKIP without two compatible downloaded LoRAs). It also checks trigger
  /// words with a LoRA listed for the run only (no file; SKIP when the model's family has no
  /// `ModelVersion`): only its prefix's first word starts on, in front of the generation prompt and
  /// `screenRequest`, turning the second on adds it (one undo step), a JSON prompt gets none, and restoring a saved
  /// prompt takes them back off into the toggles. Snapshots trigger-words.png and trigger-words-off.png show the chips.
  /// Self-Refine: shown and enabled with DDIM Trailing, disabled with UniPC Trailing, hidden for a
  /// video model, with Sub-steps' hint (snapshots self-refine.png and self-refine-disabled.png;
  /// these renders draw every checkbox blank, Random's and the section headers' included, so the
  /// check reads the toggle's value instead).
  /// The second form, run after a relaunch, checks the custom layout was restored.
  private static func inspectorCheck(
    _ model: CreateModel, navigation: Navigation, layouts: LayoutStore, presets: PresetStore,
    library: ModelLibrary
  ) {
    let args = CommandLine.arguments
    func value(_ name: String) -> String? {
      guard let index = args.firstIndex(of: name), index + 1 < args.count else { return nil }
      return args[index + 1]
    }
    let snapshotDir = value("--snapshot-dir").map { URL(fileURLWithPath: $0) }
    Task { @MainActor in
      let started = Date()
      func log(_ message: String) {
        print(String(format: "[%7.2fs] ", Date().timeIntervalSince(started)) + message)
        fflush(stdout)
      }
      func check(_ ok: Bool, _ message: String) { log((ok ? "PASS " : "FAIL ") + message) }
      @MainActor func settle() async {
        try? await Task.sleep(for: .milliseconds(300))
        while model.isBusy || model.settings == nil { try? await Task.sleep(for: .milliseconds(100)) }
        try? await Task.sleep(for: .milliseconds(300))
      }
      @MainActor func shot(_ name: String) async {
        try? await Task.sleep(for: .milliseconds(500))
        if let snapshotDir { snapshot(to: snapshotDir.appendingPathComponent(name)) }
      }
      @MainActor func finish() { if args.contains("--quit") { AppLifecycle.quit() } }
      var waited = 0
      while model.models.isEmpty || model.settings == nil || model.isBusy || !model.history.isLoaded {
        try? await Task.sleep(for: .milliseconds(100))
        waited += 1
        if waited % 50 == 0 {
          log("waiting: models \(model.models.count) settings \(model.settings != nil) phase \(model.phase) loading \(model.isLoadingModel) history \(model.history.isLoaded) error \(model.errorMessage ?? "-")")
        }
      }
      try? await Task.sleep(for: .seconds(2))
      ensureWindow(model, navigation: navigation, layouts: layouts, presets: presets)
      let shift = SettingsRegistry.byID["shift"]!
      let steps = SettingsRegistry.byID["steps"]!
      let guidance = SettingsRegistry.byID["guidanceScale"]!

      if args.contains("--show-customize") {
        layouts.customizing = true
        try? await Task.sleep(for: .seconds(2))
        if let snapshotDir,
          AutomationWindows.snapshotSheet(to: snapshotDir.appendingPathComponent("customize.png"))
        {
          log("customize sheet snapshotted")
        } else {
          log("no customize sheet window")
        }
        layouts.customizing = false
        try? await Task.sleep(for: .seconds(1))
        return finish()
      }
      if let expected = value("--expect-layout") {
        check(layouts.current.name == expected, "layout after relaunch is “\(layouts.current.name)” (expected “\(expected)”)")
        check(!layouts.current.isShown("shift"), "Shift is still hidden after relaunch")
        check(layouts.current.sections.first == .loras, "LoRAs section is still first after relaunch")
        await shot("relaunch.png")
        return finish()
      }

      let modelA = value("--model") ?? "moss_image_sft_i8x.ckpt"
      if model.selectedModel != modelA { model.selectedModel = modelA }
      await settle()
      model.prompt = "a lighthouse on a cliff at dusk"
      model.resetToModelDefaults(undoManager: nil)
      layouts.select(.standard)
      await shot("create.png")

      // Strength's hint: with an input image and Strength below 1, how many steps run; at 1, all.
      if let strength = SettingsRegistry.byID["strength"], let hint = strength.hint, let settings = model.settings {
        let steps = Int(settings.steps)
        let imageBefore = model.image, modeBefore = model.canvasMode
        var bytes = [UInt8](repeating: 128, count: 64 * 64 * 4)
        for index in stride(from: 3, to: bytes.count, by: 4) { bytes[index] = 255 }
        if imageBefore == nil, let provider = CGDataProvider(data: Data(bytes) as CFData),
           let input = CGImage(
             width: 64, height: 64, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 256,
             space: CGColorSpace(name: CGColorSpace.sRGB)!,
             bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider,
             decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        {
          model.setCanvasImage(input)
        }
        model.set(strength, to: .number(0.5), undoManager: nil)
        let half = hint(model)
        model.set(strength, to: .number(1), undoManager: nil)
        let whole = hint(model)
        if half == nil {
          check(whole == nil, "Strength shows no hint for \(modelA), whose steps it can't count")
        } else {
          check(
            half?.text.hasPrefix("≈") == true && half?.text.contains("of \(steps) steps") == true && half?.dimmed == false
              && half?.help.contains("model pass") == true,
            "Strength 0.5's hint counts the steps (“\(half?.text ?? "")”; \(half?.help ?? ""))")
          check(
            whole == SettingHint(text: "Runs all \(steps) steps", help: whole?.help ?? "", dimmed: true),
            "Strength 1's hint says all \(steps) steps run, dimmed (“\(whole?.text ?? "")”)")
        }
        if imageBefore == nil {
          model.clearCanvas()
          model.canvasMode = modeBefore
        }
        model.resetToModelDefaults(undoManager: nil)
      } else {
        check(false, "Strength has a hint")
      }

      // Self-Refine: a section for image models, its header and rows disabled under a sampler
      // without sub-steps, and Sub-steps' hint counting the passes.
      if let toggle = SettingsRegistry.byID["selfRefine"], let substeps = SettingsRegistry.byID["selfRefineSubsteps"],
         let sampler = SettingsRegistry.byID["sampler"]
      {
        let traits = model.traits
        if traits.isEngineVideo || traits.isSeedVR {
          check(!toggle.applies(traits), "Self-Refine is hidden for \(modelA), a video model")
        } else {
          let wasExpanded = layouts.isExpanded(.selfRefine)
          layouts.setExpanded(.selfRefine, true)
          model.set(toggle, to: .bool(true), undoManager: nil)
          model.set(sampler, to: .string(String(describing: SamplerType.dDIMTrailing)), undoManager: nil)
          let steps = model.settings?.steps ?? 0
          let hint = substeps.hint?(model)
          check(
            toggle.applies(model.traits) && !toggle.hasNoEffect(model.traits) && layouts.current.isShown("selfRefine")
              && model.value(toggle) == .bool(true),
            "Self-Refine is shown, enabled and on for \(modelA) with DDIM Trailing")
          check(
            hint?.text.contains("model passes") == true || hint?.text == "No step in range",
            "Sub-steps' hint at \(steps) steps: “\(hint?.text ?? "none")”")
          await shot("self-refine.png")
          model.set(sampler, to: .string(String(describing: SamplerType.uniPCTrailing)), undoManager: nil)
          check(
            toggle.hasNoEffect(model.traits) && substeps.hasNoEffect(model.traits)
              && toggle.noEffectNote(model.traits, modelName: nil) == "Not run with UniPC Trailing.",
            "Self-Refine is disabled with UniPC Trailing (“\(toggle.noEffectNote(model.traits, modelName: nil))”)")
          await shot("self-refine-disabled.png")
          layouts.setExpanded(.selfRefine, wasExpanded)
        }
        model.resetToModelDefaults(undoManager: nil)
        check(model.settings?.selfRefine == false, "Reset turns Self-Refine off")
      }

      // Hide Shift, then change it the way a search result row does.
      layouts.setShown("shift", false)
      let customName = layouts.current.name
      check(!layouts.isBuiltIn(layouts.current) && !layouts.current.isShown("shift"),
        "hiding Shift made custom layout “\(customName)” without it")
      check(FileManager.default.fileExists(atPath: LayoutStore.url(for: customName).path),
        "layout saved to \(LayoutStore.url(for: customName).path)")
      layouts.searchText = "shift"
      let shiftValue = (model.value(shift)?.doubleValue ?? 1) + 1.5
      model.set(shift, to: .number(shiftValue), undoManager: nil)
      await shot("search.png")
      layouts.searchText = ""
      check(model.changedSettings.contains { $0.id == "shift" }, "Shift (hidden) appears in the Changed group")
      await shot("changed.png")

      // Undo, with event grouping done by hand since no events run during the script.
      let undoManager = UndoManager()
      undoManager.groupsByEvent = false
      let stepsBefore = model.settings?.steps ?? 0
      undoManager.beginUndoGrouping()
      model.set(steps, to: .number(Double(stepsBefore + 7)), undoManager: undoManager)
      undoManager.endUndoGrouping()
      check(undoManager.undoActionName == "Change Steps", "undo action is named “\(undoManager.undoActionName)”")
      undoManager.undo()
      check(model.settings?.steps == stepsBefore, "undo restored Steps to \(stepsBefore)")
      undoManager.redo()
      check(model.settings?.steps == stepsBefore + 7, "redo set Steps to \(stepsBefore + 7)")

      // Section order: move LoRAs above Essentials.
      layouts.moveSection(.loras, by: -1)
      layouts.moveSection(.loras, by: -1)
      check(layouts.current.sections.first == .loras, "moved LoRAs to the top (order: \(layouts.current.sections.prefix(3).map(\.title)))")

      // Swap a LoRA entry for another, as the LoRA row's picker does.
      do {
        let lorasSetting = SettingsRegistry.byID["loras"]!
        let families = ModelLibrary.loraFamilies(forModel: model.selectedModelInfo?.version, file: model.selectedModel)
        let usable = library.loras.filter { $0.isDownloaded && $0.fits(families) }
        if usable.count < 2 {
          log("SKIP LoRA swap: needs two downloaded LoRAs made for \(modelA) (found \(usable.count))")
        } else {
          let (first, second) = (usable[0], usable[1])
          let customWeight = first.defaultWeight + 0.25
          @MainActor func entries() -> [LoRAEditor.Item] {
            guard case .array(let list)? = model.value(lorasSetting) else { return [] }
            return list.compactMap { entry in
              guard case .object(let fields) = entry, case .string(let file)? = fields["file"] else { return nil }
              return LoRAEditor.Item(
                file: file, weight: fields["weight"]?.doubleValue ?? 1, mode: fields["mode"] ?? .string("all"))
            }
          }
          @MainActor func put(_ items: [LoRAEditor.Item], _ manager: UndoManager?) {
            model.set(
              lorasSetting,
              to: .array(items.map { .object(["file": .string($0.file), "weight": .number($0.weight), "mode": $0.mode]) }),
              undoManager: manager)
          }
          let seed = [
            LoRAEditor.Item(file: first.file, weight: customWeight, mode: .string("base")),
            LoRAEditor.Item(file: "other.safetensors", weight: 0.5, mode: .string("all")),
          ]
          put(seed, nil)
          let swapUndo = UndoManager()
          swapUndo.groupsByEvent = false
          swapUndo.beginUndoGrouping()
          put(
            LoRAEditor.replacing(
              entries(), at: 0, with: second.file, newDefault: second.defaultWeight, oldDefault: first.defaultWeight),
            swapUndo)
          swapUndo.endUndoGrouping()
          let after = entries()
          check(after.map(\.file) == [second.file, "other.safetensors"], "swap replaced entry 0 in place (\(after.map(\.file)))")
          check(after.first?.mode == .string("base") && after.last == seed.last, "swap kept the mode and the other entry")
          check(after.first?.weight == customWeight, "a weight the user changed carried over (\(after.first?.weight ?? 0))")
          check(swapUndo.undoActionName == "Change LoRAs", "swap's undo action is named “\(swapUndo.undoActionName)”")
          swapUndo.undo()
          check(entries() == seed, "undo restored the original LoRAs in one step")
          swapUndo.redo()
          check(entries() == after, "redo re-applied the swap")
          model.resetToModelDefaults(undoManager: nil)
        }
      }

      // Trigger words, from a LoRA listed for this run only, made for the selected model's family.
      do {
        let lorasSetting = SettingsRegistry.byID["loras"]!
        let family = model.selectedModelInfo?.version
        if let version = ModelLibrary.families.first(where: { $0.name == family })?.version {
          let file = "atelier_trigger_check_lora_f16.ckpt"
          library.listForChecks(
            ModelLibrary.LoRA(
              name: "Trigger Check", file: file, prefix: "tcheckword, Second Word", version: version, size: 1,
              source: .atelier(URL(filePath: "/")), weight: nil))
          let styleBefore = model.styleID, promptBefore = model.prompt, choicesBefore = model.triggerWordChoices
          model.styleID = nil
          model.triggerWordChoices = [:]
          model.prompt = "a lighthouse"
          model.set(lorasSetting, to: .array([.object(["file": .string(file), "weight": .number(1), "mode": .string("all")])]), undoManager: nil)
          let sources = model.screenTriggerWordSources
          check(sources == [TriggerWords.Source(file: file, words: ["tcheckword", "Second Word"], applies: true)], "the LoRA's prefix gives its trigger words (\(sources))")
          guard let source = sources.first else { return finish() }
          check(model.generationPrompts.prompt == "tcheckword, a lighthouse", "only the first trigger word starts on, in front of the prompt (“\(model.generationPrompts.prompt)”)")
          check(model.screenRequest()?.prompt == model.generationPrompts.prompt, "Generate's request sends that prompt")
          check(model.prompt == "a lighthouse", "the prompt box stays as typed")
          await shot("trigger-words-off.png")
          let wordUndo = UndoManager()
          wordUndo.groupsByEvent = false
          wordUndo.beginUndoGrouping()
          model.setTriggerWord("Second Word", of: source, on: true, undoManager: wordUndo)
          wordUndo.endUndoGrouping()
          check(model.generationPrompts.prompt == "tcheckword, Second Word, a lighthouse", "a word turned on is added (“\(model.generationPrompts.prompt)”)")
          check(wordUndo.undoActionName == "Turn On Trigger Word", "its undo action is named “\(wordUndo.undoActionName)”")
          wordUndo.undo()
          check(!model.isTriggerWordOn("Second Word", of: source) && model.triggerWordChoices.isEmpty, "undo turned it back off, to the default")
          wordUndo.redo()
          check(model.isTriggerWordOn("Second Word", of: source), "redo turned it on again")
          await shot("trigger-words.png")
          model.prompt = "Tcheckword on a cliff"
          check(model.generationPrompts.prompt == "Second Word, Tcheckword on a cliff", "a word the prompt already has isn't added again (“\(model.generationPrompts.prompt)”)")
          model.prompt = "{\"caption\": \"a lighthouse\"}"
          check(model.generationPrompts.prompt == model.prompt, "a JSON prompt gets no trigger words")
          // Restoring a saved step: the words come back off, into the toggles, even against the default.
          model.triggerWordChoices = [:]
          let dump = JSONValue.fields(of: model.settings!)
          model.restorePrompts("Second Word, a harbor", "", settings: dump, model: model.selectedModel)
          check(model.prompt == "a harbor", "restoring takes the words off the prompt (“\(model.prompt)”)")
          check(!model.isTriggerWordOn("tcheckword", of: source) && model.isTriggerWordOn("Second Word", of: source), "and sets the toggles as the run had them")
          check(model.generationPrompts.prompt == "Second Word, a harbor", "so running it again sends the same prompt")
          library.unlistForChecks(file)
          check(model.screenTriggerWordSources.isEmpty, "a LoRA the library doesn't list has no trigger words")
          model.triggerWordChoices = choicesBefore
          model.prompt = promptBefore
          model.styleID = styleBefore
          model.resetToModelDefaults(undoManager: nil)
        } else {
          log("SKIP trigger words: no LoRA family for \(family ?? "the selected model")")
        }
      }

      // Export, delete, import.
      let original = layouts.current
      let exportURL = FileManager.default.temporaryDirectory.appendingPathComponent("atelier-layout-check.json")
      do {
        try layouts.export(original, to: exportURL)
        layouts.delete(original)
        check(!layouts.custom.contains { $0.name == original.name }, "deleted “\(original.name)”")
        let imported = try layouts.importLayout(from: exportURL)
        check(imported == original, "export/import round-trip kept name, shown order and expanded sections")
      } catch {
        check(false, "export/import: \(error)")
      }

      // Preset across models.
      model.resetToModelDefaults(undoManager: nil)
      model.set(steps, to: .number(12), undoManager: nil)
      model.set(guidance, to: .number(2.5), undoManager: nil)
      let preset = Preset(name: "Inspector Check", values: model.values(for: ["steps", "guidanceScale"]))
      do { try presets.save(preset) } catch { check(false, "save preset: \(error)") }
      check(FileManager.default.fileExists(atPath: presets.url(for: preset.name).path), "preset saved")
      let modelB = value("--model-b") ?? model.models.first { $0.file != modelA }?.file
      if let modelB {
        model.selectedModel = modelB
        await settle()
        model.apply(preset, undoManager: nil)
        check(model.settings?.steps == 12 && model.settings?.guidanceScale == 2.5,
          "preset on \(modelB) set Steps 12 and Guidance 2.5")
        let others = model.changedSettings.map(\.id).filter { $0 != "steps" && $0 != "guidanceScale" }
        check(others.isEmpty, "every other setting kept \(modelB)'s defaults (differing: \(others))")
        await shot("preset.png")
        model.selectedModel = modelA
        await settle()
      }
      presets.delete(preset)

      // Only the Random checkbox changes Random: presets leave it as it is.
      let randomPreset = Preset(name: "Inspector Check Random", values: [:])
      for random in [true, false] {
        model.seedLocked = !random
        model.apply(randomPreset, undoManager: nil)
        check(model.seedLocked == !random, "a preset left Random \(random ? "on" : "off")")
      }

      // A per-model default preset: that model's baseline for Reset and changed markers.
      model.selectedModel = modelA
      await settle()
      model.resetToModelDefaults(undoManager: nil)
      model.set(steps, to: .number(9), undoManager: nil)
      let own = Preset(name: "Inspector Check Default", values: model.values(for: ["steps"]), model: modelA)
      try? presets.save(own)
      model.setDefaultPreset(own)
      check(!model.changedSettings.contains { $0.id == "steps" }, "Steps 9 counts as unchanged once it's the default")
      // Switching models keeps the current settings.
      if let modelB {
        model.selectedModel = modelB
        await settle()
        check(model.settings?.steps == 9, "switching to \(modelB) kept Steps 9 (steps \(model.settings?.steps ?? -1))")
        check(model.defaultValue(steps)?.doubleValue != 9 && presets.presets(for: modelB).own.isEmpty,
          "\(modelB) doesn't get \(modelA)'s preset as its default")
        model.set(steps, to: .number(5), undoManager: nil)
        model.selectedModel = modelA
        await settle()
        check(model.settings?.steps == 5, "switching back to \(modelA) kept Steps 5 (steps \(model.settings?.steps ?? -1))")
      }
      model.resetToModelDefaults(undoManager: nil)
      check(model.settings?.steps == 9, "Reset on \(modelA) applied its default preset (steps \(model.settings?.steps ?? -1))")
      check(model.seedLocked, "applying \(modelA)'s default preset left Random off")
      model.seedLocked = false
      model.resetToModelDefaults(undoManager: nil)
      check(!model.seedLocked, "Reset with a default preset left Random on")
      // Picking another model's preset switches to that model; its default preset doesn't win.
      if let modelB {
        model.selectedModel = modelB
        await settle()
        let other = Preset(name: "Inspector Check Other Model", values: ["steps": .number(14)], model: modelA)
        model.apply(other, undoManager: nil)
        await settle()
        check(model.selectedModel == modelA && model.settings?.steps == 14,
          "\(modelA)'s preset picked on \(modelB) switched to \(modelA) with Steps 14 (steps \(model.settings?.steps ?? -1))")
        // One whose model isn't here changes nothing, rather than landing on the selected model.
        let absent = Preset(name: "Inspector Check Absent", values: ["steps": .number(15)], model: "not_downloaded.ckpt")
        model.apply(absent, undoManager: nil)
        check(model.selectedModel == modelA && model.settings?.steps == 14 && model.errorMessage != nil,
          "a preset for a model that isn't downloaded changed nothing and said so")
        model.errorMessage = nil
        // Use with the current model: its values go on the selected model and stay after a switch.
        model.apply(absent, keepingModel: true, undoManager: nil)
        check(model.selectedModel == modelA && model.settings?.steps == 15 && model.errorMessage == nil,
          "a preset for a missing model applied to \(modelA) when asked (steps \(model.settings?.steps ?? -1))")
        model.selectedModel = modelB
        await settle()
        check(model.settings?.steps == 15, "its settings stayed after switching to \(modelB) (steps \(model.settings?.steps ?? -1))")
      }
      presets.delete(own)
      check(presets.defaultPreset(for: modelA) == nil, "deleting the preset cleared the default")

      // Use settings restores every registry field.
      if let item = model.history.items.first(where: { model.canUse($0) }) {
        model.seedLocked = false
        model.use(item)
        await settle()
        check(!model.seedLocked && model.seed == item.sidecar.seed, "Use settings brought back the seed and left Random on")
        let mismatched = registryMismatches(model, dump: item.sidecar.configuration)
        check(mismatched.isEmpty,
          "Use settings on step \(item.id.logicalTime) restored all \(SettingsRegistry.all.count) registry fields \(mismatched)")
      } else {
        log("SKIP no usable history item for Use settings")
      }

      // Leave the hidden-Shift layout selected for the relaunch check.
      if let restored = layouts.all.first(where: { $0.name == original.name }) {
        layouts.select(restored)
      }
      model.resetToModelDefaults(undoManager: nil)
      log("layout for relaunch: \(layouts.current.name)")
      finish()
    }
  }

  /// `--ux-check`: canvas zoom snapshots and the Draw Things JSON round trip, on the newest image.
  private static func uxCheck(
    _ model: CreateModel, navigation: Navigation, layouts: LayoutStore, presets: PresetStore
  ) {
    let args = CommandLine.arguments
    let snapshotDir = args.firstIndex(of: "--snapshot-dir").flatMap {
      $0 + 1 < args.count ? URL(fileURLWithPath: args[$0 + 1]) : nil
    }
    Task { @MainActor in
      func log(_ message: String) { print(message); fflush(stdout) }
      func check(_ ok: Bool, _ message: String) { log((ok ? "PASS " : "FAIL ") + message) }
      @MainActor func shot(_ name: String) async {
        try? await Task.sleep(for: .milliseconds(600))
        if let snapshotDir { snapshot(to: snapshotDir.appendingPathComponent(name)) }
      }
      while model.models.isEmpty || model.settings == nil || model.isBusy || !model.history.isLoaded {
        try? await Task.sleep(for: .milliseconds(100))
      }
      // Put the user's prompt and settings back afterwards.
      let saved = (model.prompt, model.negativePrompt, model.seed, model.seedLocked, model.settings)
      navigation.section = .create
      ensureWindow(model, navigation: navigation, layouts: layouts, presets: presets)
      if let latest = model.history.items.first, model.canUse(latest) { model.use(latest) }
      while model.isBusy || model.image == nil { try? await Task.sleep(for: .milliseconds(100)) }
      await shot("ux-fit.png")
      // The canvas image full size, as Show Image Full Size opens it.
      if let snapshotDir {
        model.viewingCanvasImage = true
        try? await Task.sleep(for: .seconds(2))
        check(
          AutomationWindows.snapshotSheet(to: snapshotDir.appendingPathComponent("ux-full-size.png")),
          "the canvas image opens full size")
        model.viewingCanvasImage = false
        try? await Task.sleep(for: .seconds(1))
      }
      model.canvas.zoomIn()
      model.canvas.zoomIn()
      check(model.canvas.scale != nil, "zoom in leaves fit: \(model.canvas.effectiveScale)")
      await shot("ux-zoomed.png")
      model.canvas.zoom(to: 1)
      model.canvas.offset = CGSize(width: -200, height: 120)
      await shot("ux-actual-moved.png")
      model.canvas.zoomToFit()
      check(model.canvas.scale == nil && model.canvas.offset == .zero, "zoom to fit resets")

      // Settings JSON: Draw Things types out, the same settings back in.
      guard let data = model.settingsJSON(),
        case .object(let json)? = try? JSONDecoder().decode(JSONValue.self, from: data)
      else { return check(false, "settings JSON") }
      if case .number = json["sampler"] { check(true, "sampler is a number") } else {
        check(false, "sampler is \(String(describing: json["sampler"]))")
      }
      check(json["width"] != nil && json["size"] == nil, "width/height, not size")
      check(json["model"] == model.selectedModel.map(JSONValue.string), "model key")
      let before = model.values(for: SettingsRegistry.all.map(\.id))
      let steps = model.settings!.steps
      model.resetToModelDefaults(undoManager: nil)
      if var settings = model.settings {
        settings.steps = steps + 7
        model.settings = settings
      }
      guard let pasted = DrawThingsJSON.decode(data, readingOlderCopies: true) else { return check(false, "decode") }
      model.paste(pasted, undoManager: nil)
      let after = model.values(for: SettingsRegistry.all.map(\.id))
      let diff = before.keys.filter { before[$0] != after[$0] }.sorted()
      check(diff.isEmpty, "paste restores every setting (differs: \(diff))")
      let dtSample = #"{"sampler": 15, "seedMode": 2, "steps": 9, "width": 768, "height": 512, "seed": -1}"#
      if let dt = DrawThingsJSON.decode(Data(dtSample.utf8)) {
        model.paste(dt, undoManager: nil)
        let s = model.settings!
        check(
          s.steps == 9 && s.width == 768 && s.height == 512 && s.sampler == .dPMPP2MTrailing
            && s.seedMode == .scaleAlike,
          "Draw Things sample: steps \(s.steps) \(s.width)x\(s.height) \(s.sampler) \(s.seedMode)")
        await shot("ux-frame-768x512.png")
        // Zoom to Fill, in a frame of (usually) another shape than the image: the image covers
        // the frame, centered, where fitted it left bands.
        if let image = model.image {
          let canvas = model.canvas
          let fill = max(768 / Double(image.width), 512 / Double(image.height))
          canvas.offset = CGSize(width: -200, height: 120)
          canvas.zoomToFill()
          check(
            abs(canvas.effectiveScale - fill) < 1e-9 && canvas.offset == .zero && (canvas.scale == nil) == (canvas.fillScale == canvas.fitScale),
            "zoom to fill covers the frame, centered: \(canvas.effectiveScale) of \(fill), fit \(canvas.fitScale), image \(image.width)x\(image.height)")
          await shot("ux-fill.png")
          canvas.zoomToFit()
        }
      } else {
        check(false, "decode Draw Things sample")
      }
      // A partial paste changes only what it names, as Draw Things' Paste does.
      if var settings = model.settings {
        settings.steps += 3
        model.settings = settings
      }
      let partialSample = #"{"guidanceScale": 3.25, "shift": 2.5}"#
      if let partial = DrawThingsJSON.decode(Data(partialSample.utf8), readingOlderCopies: true) {
        let unpasted = model.values(for: SettingsRegistry.all.map(\.id))
        model.paste(partial, undoManager: nil)
        let pasted = model.values(for: SettingsRegistry.all.map(\.id))
        let changed = Set(unpasted.keys.filter { unpasted[$0] != pasted[$0] })
        let s = model.settings!
        check(
          changed.isSubset(of: ["guidanceScale", "shift"]) && abs(s.guidanceScale - 3.25) < 1e-4 && abs(s.shift - 2.5) < 1e-4,
          "partial paste changes only what it names (changed: \(changed.sorted()), guidance \(s.guidanceScale), shift \(s.shift))")
      } else {
        check(false, "decode partial sample")
      }
      (model.prompt, model.negativePrompt, model.seed, model.seedLocked, model.settings) = saved

      // ⌘↑/⌘↓ walk the recent prompts and come back to the draft.
      if model.recentPrompts.count >= 2 {
        model.prompt = "draft"
        model.previousPrompt()
        let first = model.prompt
        model.previousPrompt()
        let second = model.prompt
        model.nextPrompt()
        model.nextPrompt()
        check(
          first == model.recentPrompts[0] && second == model.recentPrompts[1] && model.prompt == "draft",
          "recent prompts: \(first.prefix(20)) / \(second.prefix(20)) / back to \(model.prompt)")
        model.prompt = saved.0
      } else {
        log("SKIP recent prompts: fewer than two")
      }
      if let item = model.history.items.dropFirst().first {
        model.show(item)
        try? await Task.sleep(for: .milliseconds(800))
        check(model.imageItem?.id == item.id && model.prompt == saved.0, "strip shows an image only")
        await shot("ux-strip.png")
        if let latest = model.history.items.first { model.show(latest) }
      }
      navigation.section = .history
      await shot("ux-history.png")
      navigation.section = .create
      if args.contains("--quit") { AppLifecycle.quit() }
    }
  }

  static func pixelDifference(_ a: CGImage, _ b: CGImage)
    -> (count: Int, total: Int, maxDelta: Int, meanDelta: Double)?
  {
    func rgba(_ image: CGImage) -> (Int, Int, [UInt8])? {
      let (width, height) = (image.width, image.height)
      var bytes = [UInt8](repeating: 0, count: width * height * 4)
      guard let context = CGContext(
        data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
      else { return nil }
      context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
      return (width, height, bytes)
    }
    guard let (w1, h1, p1) = rgba(a), let (w2, h2, p2) = rgba(b), w1 == w2, h1 == h2 else {
      return nil
    }
    var count = 0
    var maxDelta = 0
    var sum = 0
    for pixel in 0..<(w1 * h1) {
      var differs = false
      for channel in 0..<3 {
        let delta = abs(Int(p1[pixel * 4 + channel]) - Int(p2[pixel * 4 + channel]))
        if delta > 0 { differs = true }
        sum += delta
        maxDelta = max(maxDelta, delta)
      }
      if differs { count += 1 }
    }
    return (count, w1 * h1, maxDelta, Double(sum) / Double(w1 * h1 * 3))
  }

  private static var library: ModelLibrary?

  static func ensureWindow(
    _ model: CreateModel, navigation: Navigation, layouts: LayoutStore, presets: PresetStore
  ) {
    // A window hosting the app's content when SwiftUI hasn't put one up (the screen is locked),
    // so snapshots still show the UI.
    AutomationWindows.ensureWindow({
      ContentView()
        .environment(model)
        .environment(model.history)
        .environment(model.timelines)
        .environment(navigation)
        .environment(layouts)
        .environment(presets)
        .environment(model.styles ?? StyleStore(persists: false))
        .environment(library ?? ModelLibrary(create: model))
        .environment(FileDialogs())
        .environment(editModel ?? EditModel())
        .frame(width: 1280, height: 860)
    }, size: CGSize(width: 1280, height: 860))
  }

  /// Renders the main window into a PNG; needs no screen-recording permission.
  static func snapshot(to url: URL) {
    AutomationWindows.snapshot(to: url)
  }
}

extension Automation {
  /// `--model-folders-check`: several models folders. Launch with the folders as argument
  /// defaults, so the saved settings stay as they are:
  ///
  ///   Atelier --model-folders-check -modelsDirectory A \
  ///     -additionalModelsDirectories '(B, C)' [--quit]
  ///
  /// A and C are scratch folders inside a temporary folder (C must not exist yet); B is a real
  /// models folder, read only. Refuses, changing nothing, without those flags or when A or C isn't
  /// in a temporary folder (`Automation.requireScratch`).
  /// Writes LoRA entries into A and C, then checks that B's models can be picked, that LoRAs from
  /// every folder are offered with the first folder winning a duplicate, and that C is picked up
  /// once it appears and dropped once it goes away.
  static func modelFoldersCheck(_ model: CreateModel, library: ModelLibrary) {
    Task { @MainActor in
      func log(_ message: String) { print(message); fflush(stdout) }
      func check(_ ok: Bool, _ message: String) { log((ok ? "PASS " : "FAIL ") + message) }
      func waitFor(_ seconds: Double, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(200)) }
        return condition()
      }
      // A and C are written and C deleted, so they come only from the command line and must be
      // temporary; the saved folders are never used (2026-12-01 a run without flags deleted the
      // person's second folder).
      guard namesModelsFolders, model.additionalModelsDirectories.count == 2 else {
        log("FAIL --model-folders-check: pass -modelsDirectory A -additionalModelsDirectories '(B, C)' with A and C inside a temporary folder; nothing was changed")
        if CommandLine.arguments.contains("--quit") { exit(2) }
        return
      }
      let a = model.modelsDirectory
      let b = model.additionalModelsDirectories[0]
      let c = model.additionalModelsDirectories[1]
      requireScratch([a, c, c + "-staging"], for: "--model-folders-check")
      let fm = FileManager.default
      guard !fm.fileExists(atPath: c), !fm.fileExists(atPath: c + "-staging") else {
        log("FAIL --model-folders-check: C (\(c)) must not exist yet; nothing was changed")
        if CommandLine.arguments.contains("--quit") { exit(2) }
        return
      }
      func writeLoRAs(_ entries: [(name: String, file: String)], in folder: String) {
        try? fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let json = entries.map {
          #"{"name": "\#($0.name)", "file": "\#($0.file)", "prefix": "", "version": "flux1"}"#
        }
        try? ("[" + json.joined(separator: ",") + "]").write(
          toFile: folder + "/custom_lora.json", atomically: true, encoding: .utf8)
        for entry in entries {
          fm.createFile(atPath: folder + "/" + entry.file, contents: Data([0]))
        }
      }
      check(!fm.fileExists(atPath: c), "C doesn't exist yet")
      // Everything below writes only in A and in C, which this check makes and removes itself.
      writeLoRAs(
        [("Shared from A", "folders_shared_lora_f16.ckpt"), ("Only A", "folders_a_lora_f16.ckpt")],
        in: a)
      await model.reloadModels()

      check(model.availableModelsDirectories == [a, b], "folders in use: A, B (C missing)")
      check(
        !model.models.isEmpty,
        "models from B can be picked though A has none: \(model.models.count) models")
      let bFiles = (try? fm.contentsOfDirectory(atPath: b)) ?? []
      check(
        !bFiles.isEmpty && model.settingContext.files.contains(bFiles[0]),
        "B's files are offered (\(bFiles.first ?? "none"))")
      check(
        library.loras.contains { $0.file == "folders_a_lora_f16.ckpt" }, "A's LoRA is offered")
      let bLoRAs = library.loras.filter { $0.source.folder.path == b }.count
      check(bLoRAs > 0, "B's LoRAs are offered: \(bLoRAs)")
      check(
        ModelZoo.isModelDownloaded(model.models[0].file, memorizedBy: []),
        "the engine finds \(model.models[0].file) in B")
      struct Entry: Decodable { var file: String }
      if let data = fm.contents(atPath: b + "/custom.json"),
         let custom = try? JSONDecoder().decode([Entry].self, from: data).first
      {
        check(
          ModelZoo.specificationForModel(custom.file) != nil,
          "the engine knows B's imported model \(custom.file)")
      }

      // C appears, as when a drive is connected.
      let staging = c + "-staging"
      writeLoRAs(
        [("Shared from C", "folders_shared_lora_f16.ckpt"), ("Only C", "folders_c_lora_f16.ckpt")],
        in: staging)
      try? fm.moveItem(atPath: staging, toPath: c)
      let appeared = await waitFor(15) { model.availableModelsDirectories == [a, b, c] }
      check(appeared, "C is picked up once it appears")
      check(
        await waitFor(5) { library.loras.contains { $0.file == "folders_c_lora_f16.ckpt" } },
        "C's LoRA is offered")
      let shared = library.loras.filter { $0.file == "folders_shared_lora_f16.ckpt" }
      check(
        shared.count == 1 && shared.first?.name == "Shared from A",
        "a LoRA in A and C is listed once, from A: \(shared.map(\.name))")
      check(
        LoRAZoo.specificationForModel("folders_c_lora_f16.ckpt") != nil,
        "the engine knows C's LoRA")

      // C goes away, as when the drive is disconnected.
      try? fm.removeItem(atPath: c)
      check(
        await waitFor(15) { model.availableModelsDirectories == [a, b] },
        "C is dropped once it's gone")
      check(
        await waitFor(5) { !library.loras.contains { $0.file == "folders_c_lora_f16.ckpt" } },
        "C's LoRA is no longer offered")
      log("DONE model folders check")
      if CommandLine.arguments.contains("--quit") { exit(0) }
    }
  }
}
#else
/// Scripted runs are Mac only.
enum Automation {
  nonisolated static var isRequested: Bool { false }
}

#endif
