@preconcurrency import _MediaGenerationKit
import AVFoundation
import CoreGraphics
@preconcurrency import Diffusion
import Foundation
@preconcurrency import ModelZoo
@preconcurrency import NNC
import Observation
import Synchronization
import UserNotifications

/// State behind the Create screen: the selected model, the inspector values, and the running job.
@MainActor
@Observable
final class CreateModel {
  /// The running job's progress.
  nonisolated enum Phase: Equatable {
    case idle
    case running(String)
    case cancelling
  }

  /// Generate starts from the prompt alone; Edit also sends the canvas to the model.
  nonisolated enum CanvasMode: String {
    case generate, edit
  }

  let engine = GenerationEngine()
  /// The servers this device can run jobs on.
  let remoteServers = RemoteServerList()
  /// What the paired servers' styles were when last seen.
  let remoteStyles = RemoteStyleLibrary()
  /// Atelier's own place on your tailnet.
  let tailnet = RemoteTailnet()
  /// The ports this device's servers (MCP, Compute) hold, so neither takes the other's.
  let ports = PortRegistry()
  /// What runs jobs for `target`.
  func backend(for target: JobTarget) -> any GenerationBackend {
    switch target {
    case .local: engine
    case .remote(let serverID): remoteServers.backend(for: serverID)
    }
  }

  /// A server's models, LoRAs and model folder listing, as the pickers want them.
  struct ServerCatalog {
    var models: [MediaGenerationResolvedModel]
    var loras: [ModelLibrary.LoRA]
    var files: [String]
    var upscalers: RemoteUpscalers
    /// `RemoteProtocol.features` the server lists.
    var features: Set<String> = []
    /// What its models can use for VAE; nil from a server too old to use another.
    var vaes: [RemoteVAEOffer]?
  }

  /// Where new jobs run (Run on). A job keeps the target it was queued with.
  var runTarget = JobTarget.local {
    didSet {
      guard runTarget != oldValue else { return }
      serverCatalog = nil
      saveSession()
      Task { await loadRunTargetCatalog() }
    }
  }

  /// What the selected server has; nil on this device, or until it answers.
  private(set) var serverCatalog: ServerCatalog?
  /// The models the pickers offer: `models`, which are always this device's, or the server's.
  var availableModels: [MediaGenerationResolvedModel] {
    runTarget == .local ? models : serverCatalog?.models ?? []
  }

  /// `availableModels` without the files that are only another model's refiner
  /// (`ModelDefaults.hiddenFromModelPicker`): what the model picker lists. The Refiner setting
  /// still offers them from `availableModels`.
  var pickableModels: [MediaGenerationResolvedModel] {
    availableModels.filter { !ModelDefaults.hiddenFromModelPicker.contains($0.file) }
  }

  /// The file names the settings offer refiners and upscalers from.
  private var availableFiles: [String] {
    runTarget == .local ? modelFiles : serverCatalog?.files ?? []
  }

  /// The LoRAs the pickers offer: `library`'s, or the selected server's.
  func availableLoRAs(in library: ModelLibrary) -> [ModelLibrary.LoRA] {
    runTarget == .local ? library.loras : serverCatalog?.loras ?? []
  }

  /// This device's LoRA library (set by it), where trigger words come from on this device. Weak:
  /// the library holds this model too.
  @ObservationIgnored weak var library: ModelLibrary?

  /// The trigger words turned on, lowercased, for each LoRA file whose words have been set (by the
  /// user, an agent or restoring a step). A LoRA not here has just its first word on
  /// (`TriggerWords.enabled`). Kept in `SessionState`, not in presets: they're about the prompt.
  var triggerWordChoices: [String: Set<String>] = [:]

  /// Each of `loras`' trigger words (`TriggerWords`), with whether the engine applies the LoRA
  /// with `model` and `refiner` (files), as the LoRA editor's warning tells it
  /// (`ModelLibrary.loraFamilies`). A LoRA nothing here lists has none.
  func triggerWordSources(loras: [String], model: String?, refiner: String?) -> [TriggerWords.Source] {
    let catalog = library.map(availableLoRAs(in:)) ?? []
    let version = { (file: String?) in file.flatMap { file in self.availableModels.first { $0.file == file }?.version } }
    let compatible = ModelLibrary.loraFamilies(forModel: version(model), file: model, refiner: version(refiner), refinerFile: refiner)
    var seen = Set<String>()
    return loras.compactMap { file in
      guard seen.insert(file).inserted, let lora = catalog.first(where: { $0.file == file }) else { return nil }
      let words = TriggerWords.words(fromPrefix: lora.prefix)
      return words.isEmpty ? nil : TriggerWords.Source(file: file, words: words, applies: lora.fits(compatible))
    }
  }

  /// The selected LoRAs' trigger words, as the Create screen's settings use them.
  var screenTriggerWordSources: [TriggerWords.Source] {
    triggerWordSources(
      loras: (settings?.loras ?? []).compactMap(\.file), model: selectedModel, refiner: settings?.refinerModel)
  }

  /// Turns one trigger word on or off, as one undo step.
  func setTriggerWord(_ word: String, of source: TriggerWords.Source, on: Bool, undoManager: UndoManager?) {
    setTriggerWords([(source, word, on)], undoManager: undoManager, actionName: on ? "Turn On Trigger Word" : "Turn Off Trigger Word")
  }

  /// Turns trigger words on or off together, as one undo step (an agent's set_create_screen).
  func setTriggerWords(_ changes: [(source: TriggerWords.Source, word: String, on: Bool)], undoManager: UndoManager?, actionName: String) {
    let before = triggerWordChoices
    for change in changes {
      // The first change to a LoRA starts from its default, which becomes explicit.
      var words = TriggerWords.enabled(change.source, choices: triggerWordChoices)
      if change.on { words.insert(change.word.lowercased()) } else { words.remove(change.word.lowercased()) }
      triggerWordChoices[change.source.file] = words
    }
    guard triggerWordChoices != before else { return }
    registerTriggerWordsUndo(restoring: before, undoManager, actionName: actionName)
  }

  /// Whether a trigger word of `source` is on.
  func isTriggerWordOn(_ word: String, of source: TriggerWords.Source) -> Bool {
    TriggerWords.isOn(word, of: source, choices: triggerWordChoices)
  }

  /// Undo puts `snapshot` back, and registers the redo the same way.
  private func registerTriggerWordsUndo(restoring snapshot: [String: Set<String>], _ undoManager: UndoManager?, actionName: String) {
    guard let undoManager else { return }
    undoManager.registerUndo(withTarget: self) { target in
      MainActor.assumeIsolated {
        target.registerTriggerWordsUndo(restoring: target.triggerWordChoices, undoManager, actionName: actionName)
        target.triggerWordChoices = snapshot
      }
    }
    undoManager.setActionName(actionName)
  }

  /// The name of the selected server; nil on this device.
  var runTargetServerName: String? {
    guard case .remote(let id) = runTarget else { return nil }
    return remoteServers.name(of: id) ?? "The server"
  }

  /// The selected server and what it can upscale with; nil on this device.
  var runTargetUpscalers: (name: String, upscalers: RemoteUpscalers)? {
    guard let name = runTargetServerName else { return nil }
    return (name, serverCatalog?.upscalers ?? RemoteUpscalers())
  }

  /// Why Generate can't go to the selected server right now.
  var runTargetProblem: String? {
    guard case .remote(let id) = runTarget, let name = runTargetServerName else { return nil }
    if remoteServers.status(of: id) == .offline { return "\(name) is offline." }
    if serverCatalog == nil { return "Connecting to \(name)…" }
    if let selectedModel, !availableModels.contains(where: { $0.file == selectedModel }) {
      return "\(name) doesn't have this model."
    }
    return runTargetMaskProblem ?? runTargetReferenceVideoProblem
  }

  /// Generate would send a mask to a server too old to use one (`runTargetTakesMasks`).
  var runTargetMaskProblem: String? {
    guard !runTargetTakesMasks, let name = runTargetServerName, screenFrameHasPaint else { return nil }
    return "\(name) can't take masks: its Atelier is older. Clear the mask or run on this device."
  }

  /// Generate would send a reference video to a server too old to take one
  /// (`RemoteProtocol.referenceVideoFeature`), which would make the video without it, or with an
  /// audio file to one too old to take the pair (`RemoteProtocol.referenceVideoAudioFeature`),
  /// which would refuse it; or H3 Ref2VA references a server can't take yet
  /// (`RemoteProtocol.ref2vaReferencesFeature`: a clip's sound, the moodboard's clips and audio
  /// files), which it would leave out.
  var runTargetReferenceVideoProblem: String? {
    guard let name = runTargetServerName else { return nil }
    let features = serverCatalog?.features ?? []
    if referenceClip != nil {
      if !features.contains(RemoteProtocol.referenceVideoFeature) {
        return "\(name) can't take a reference video: its Atelier is older. Put an image on the canvas or run on this device."
      }
      if audio.url != nil, videoModel?.takesAudio == true, !features.contains(RemoteProtocol.referenceVideoAudioFeature) {
        return "\(name) can't take an audio file with a reference video: its Atelier is older. Remove the audio or run on this device."
      }
    }
    if !features.contains(RemoteProtocol.ref2vaReferencesFeature), let order = ref2vaOrder {
      if order.entries.contains(where: \.soundInUse) {
        return "\(name) can't take a reference clip's sound: its Atelier is older. Turn off Use Clip's Sound, or run on this device."
      }
      if ref2vaBoardSources.contains(where: { $0 != .picture }) {
        return "\(name) can't take clips or audio files on the moodboard: its Atelier is older. Remove them, or run on this device."
      }
    }
    return nil
  }

  /// This device, as Run on and the Queue call it.
  static var thisDeviceName: String {
    #if os(macOS)
      "This Mac"
    #else
      "This iPad"
    #endif
  }

  /// Where a job runs, for the Queue: its server's name, or this device once there's a choice.
  func runLocationName(of job: JobQueue.Job) -> String? {
    switch job.target {
    case .remote(let id): remoteServers.name(of: id) ?? "Removed server"
    case .local: remoteServers.servers.isEmpty ? nil : Self.thisDeviceName
    }
  }

  /// Rereads the selected server's catalog and puts the pickers on it, keeping the selected model
  /// and its settings if the server has it. Back on this device, the same with local models.
  func loadRunTargetCatalog() async {
    let target = runTarget
    guard case .remote(let id) = target else {
      serverCatalog = nil
      reconcileModel()
      return
    }
    serverCatalog = nil
    guard let catalog = try? await remoteServers.backend(for: id).catalog(), target == runTarget else { return }
    serverCatalog = ServerCatalog(
      models: catalog.models.map {
        MediaGenerationResolvedModel(file: $0.file, name: $0.name, description: "", version: $0.version, isDownloaded: true)
      },
      loras: catalog.loras.map {
        // Only its name, families and weight are read here: it lives on the server. The other
        // versions it's for and the version it was trained for come from the server, so they're
        // checked as a file's would be, and read as this engine takes them (`LoRAVersions.migrated`).
        let trainedFor = LoRAVersions.trainedFor(primary: $0.version, raw: $0.trainedFor)
        let (version, also) = LoRAVersions.migrated(
          version: $0.version, also: LoRAVersions.alsoVersions(primary: $0.version, raw: $0.alsoVersions), trainedFor: trainedFor)
        return ModelLibrary.LoRA(
          name: $0.name, file: $0.file, prefix: $0.prefix, version: version, size: 1, source: .atelier(URL(filePath: "/")), weight: $0.weight,
          alsoVersions: also, trainedFor: trainedFor)
      },
      files: catalog.files, upscalers: catalog.upscalers, features: catalog.features, vaes: catalog.vaes)
    refreshVAEOffer()
    reconcileModel()
  }

  /// After Run on changes: the model the last session had on that server if it's there, the
  /// selected one if it's still offered (its defaults now come from where it'll run), else the first.
  private func reconcileModel() {
    let available = availableModels
    if let restoring = restoringRemoteSession, available.contains(where: { $0.file == restoring.model }) {
      restoringRemoteSession = nil
      pendingSettings = restoring.settings
      if selectedModel == restoring.model, let model = restoring.model {
        loadDefaults(for: model)
      } else {
        selectedModel = restoring.model
      }
    } else if let selectedModel, available.contains(where: { $0.file == selectedModel }) {
      loadDefaults(for: selectedModel)
    } else {
      selectedModel = available.first?.file
    }
  }

  /// A session that ended on a server, until that server has answered.
  @ObservationIgnored private var restoringRemoteSession: SessionState?

  /// Back on the server the last session ended on.
  private func restoreRunTarget(from session: SessionState) {
    guard let target = session.runTarget, case .remote(let id) = target, remoteServers.name(of: id) != nil else { return }
    restoringRemoteSession = session
    runTarget = target
  }

  /// Watches paired servers: whether each is there (Run on disables one that isn't), and when one
  /// comes back, what's waiting for it. Only asks once there are servers on the list.
  private func watchServers() {
    remoteServers.router = { [tailnet] in tailnet.bridge(to: $0) }
    remoteServers.onServerRemoved = { [weak self] id in self?.remoteStyles.remove(server: id) }
    remoteServers.onServerOnline = { [weak self] id in
      guard let self else { return }
      Task { await self.recoverRemoteJobs() }
      Task { await self.refreshRemoteStyles(server: id) }
      if runTarget == .remote(serverID: id), serverCatalog == nil {
        Task { await self.loadRunTargetCatalog() }
      }
    }
    remoteServers.loadIfNeeded()
    if !remoteServers.servers.isEmpty { remoteServers.startBrowsing() }
    Task { [weak self] in
      await self?.remoteServers.checkStatus()
      if let self {
        await waitUntil { [history] in history.isLoaded }
        await recoverRemoteJobs()
      }
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(20))
        guard let self else { return }
        await remoteServers.checkStatus()
      }
    }
  }

  /// Puts jobs sent before this launch back in the queue to be collected: those whose server
  /// answers now, and those whose server isn't paired anymore, which then fail saying so. One
  /// that's merely offline waits for it to come back rather than holding the queue.
  func recoverRemoteJobs() async {
    remoteServers.loadIfNeeded()
    for record in clientJobs.all() {
      let isPaired = remoteServers.name(of: record.serverID) != nil
      guard !isPaired || remoteServers.status(of: record.serverID) == .online, let blank = try? await RemoteBackend.blankConfiguration(for: record.model) else { continue }
      var configuration = ModelDefaults.recommended(for: record.model, configuration: blank)
      SettingsRegistry.apply(dump: record.currentSettings, to: &configuration)
      // Its ids are its own project's, which it saves into whichever is open; gone since, the job
      // fails saying so (`project(for:)`) rather than saving into another.
      var request = GenerationEngine.Request(
        model: record.model, prompt: record.prompt, negativePrompt: record.negativePrompt, seed: record.seed,
        configuration: configuration)
      request.parentTensorId = record.parentTensorId
      request.canvas = clientJobs.canvas(of: record)
      if request.canvas != nil {
        request.canvasTensorId = record.canvasTensorId
        request.canvasIsImported = record.canvasIsImported
        request.mask = clientJobs.mask(of: record)
        if let merge = record.merge, let source = clientJobs.mergeSource(of: record) {
          request.merge = RefineMerge(record: merge, source: source, sameProject: true)
        }
        request.canvasSourceMask = record.canvasSourceMask
      }
      request.moodboard = clientJobs.moodboard(of: record)
      request.placement = record.placement
      // Its frames are at the server already: this only says the job had one.
      request.referenceVideo = record.referenceTensorId.map { ReferenceVideo(sourceTensorId: $0, project: record.project) }
      queue.appendResumed(request, id: record.jobID, server: record.serverID, project: record.project)
    }
    runNext()
  }

  /// Jobs sent to servers and not yet saved here.
  @ObservationIgnored var clientJobs = RemoteClientJobs()

  let history: HistoryStore
  /// Generate adds to it; jobs run one at a time, in order.
  let queue = JobQueue()
  /// The project's timelines; runs started from a timeline frame land back on them.
  let timelines: TimelineStore
  /// Set by Continue from Here and Bridge: the next Generate from that frame takes it.
  private var pendingPlacement: TimelinePlacement?
  /// How many images each Generate makes (the ×N beside Generate).
  var count = 1

  var models: [MediaGenerationResolvedModel] = []
  var selectedModel: String? {
    didSet {
      // A refiner-only file (`ModelDefaults.hiddenFromModelPicker`) isn't in the model picker, which
      // would go blank on it; an agent, a preset or a restored session can still name it. Its
      // model is selected instead. (Assigning here doesn't run the observers again.)
      if let selected = selectedModel, let parent = ModelDefaults.hiddenModelParents[selected] {
        selectedModel = parent
      }
      if selectedModel != oldValue, let selectedModel {
        loadDefaults(for: selectedModel)
        // Before the inspector asks, so Strength's hint rarely waits on it.
        startFixedGridCheck(selectedModel)
      }
      // The open layout follows to the new model's format, or closes for one without layouts.
      if selectedModel != oldValue, layout != nil {
        if layoutFormat == nil { closeLayout() } else { writeLayout() }
      }
    }
  }
  /// Where downloads and imports go, and the first of the person's folders.
  var modelsDirectory = AppSettings.modelsDirectory
  /// More folders models and LoRAs are read from, in the person's order after `modelsDirectory`.
  var additionalModelsDirectories = AppSettings.additionalModelsDirectories
  /// The models folders the engine reads now: the ones above that can be reached, in the person's
  /// order (the engine looks on internal drives first, `GenerationEngine.lookupOrder`). A folder
  /// on a disconnected drive is left out until it's back.
  private(set) var availableModelsDirectories: [String] = []
  /// Called after the models folders are reread (ModelLibrary rereads its LoRAs).
  @ObservationIgnored var onModelsReloaded: (() async -> Void)?
  #if os(iOS)
    /// The queue was paused for going to the background, not by the user.
    @ObservationIgnored private var pausedForBackground = false
    @ObservationIgnored private var savedForBackground = false
    @ObservationIgnored private let backgroundTask = BackgroundQueueTask()
    /// The job the background task last reported on, and how many it has finished.
    @ObservationIgnored private var backgroundJob: UUID?
    @ObservationIgnored private var backgroundJobsDone = 0
    /// What the engine was last told about a run being under way (`setEngineGenerating`).
    @ObservationIgnored private var engineIsGenerating = false
  #endif

  var prompt = "" {
    didSet { if prompt != oldValue, !writingLayout { readLayout() } }
  }
  /// The layout being drawn on the canvas, while the Layout editor is open. Every change is
  /// written into the prompt, and a layout prompt typed or pasted there comes back as boxes.
  var layout: LayoutPrompt? {
    didSet {
      guard layout != oldValue, !writingLayout else { return }
      // While the prompt isn't a layout the boxes stay as they were (`layoutPromptIsNotLayout`).
      if layoutPromptIsNotLayout, layout != nil, oldValue != nil {
        writingLayout = true
        layout = oldValue
        writingLayout = false
        return
      }
      writeLayout()
    }
  }
  /// The box picked on the canvas or in the layout list.
  var selectedLayoutItem: UUID?
  @ObservationIgnored private var writingLayout = false
  /// Whether the open Layout editor's prompt has stopped being a layout
  /// (`LayoutPrompt.PromptChange.notLayout`): the boxes stay as they were and can't be changed,
  /// and nothing is written into the prompt until it reads as a layout again.
  private(set) var layoutPromptIsNotLayout = false
  /// Whether the prompt held the open layout when the editor last read or wrote it.
  @ObservationIgnored private var promptHeldLayout = false
  var negativePrompt = ""
  /// The user's styles (set by the app).
  var styles: StyleStore? {
    didSet { styles?.reportFailure = { [weak self] in self?.errorMessage = $0 } }
  }
  /// The style Generate writes the prompt into; nil for the prompt as typed. Remembered across
  /// launches. Scripted runs neither read nor write it, so a check's prompt is exactly what it sets,
  /// and a check that needs a style picks one itself.
  var styleID: UUID? =
    Automation.isRequested ? nil : UserDefaults.standard.string(forKey: "style").flatMap(UUID.init(uuidString:))
  {
    didSet {
      if !Automation.isRequested { UserDefaults.standard.set(styleID?.uuidString, forKey: "style") }
    }
  }
  /// What the style's tags other than `SUBJECT` (which is `prompt`) take, by tag. Kept across
  /// style changes, so a tag two styles share keeps its text. Like `styleID`, scripted runs start
  /// with none and don't keep theirs.
  var styleValues: [String: String] =
    Automation.isRequested ? [:] : UserDefaults.standard.dictionary(forKey: "styleValues") as? [String: String] ?? [:]
  {
    didSet {
      if !Automation.isRequested { UserDefaults.standard.set(styleValues, forKey: "styleValues") }
    }
  }
  var seed = UInt32.random(in: 0...UInt32.max)
  /// Off means "always random": every Generate rolls a new seed. Only the Random checkbox changes
  /// it; reusing an image, presets and pasted settings bring back a seed but leave this alone.
  /// Remembered across launches, except for what scripted runs set.
  var seedLocked = UserDefaults.standard.bool(forKey: "seedLocked") {
    didSet {
      if !Automation.isRequested { UserDefaults.standard.set(seedLocked, forKey: "seedLocked") }
    }
  }
  /// The inspector's values: every setting the next run uses (the seed lives in `seed`).
  var settings: PipelineConfiguration? {
    didSet {
      // MOSS boxes are in pixels and Ideogram 4.0 names the aspect ratio: a new size rewrites them.
      // Ideogram 4.6's caption names no size, so it's left as written.
      if layout != nil, layoutFormat != .ideogram46,
         settings?.width != oldValue?.width || settings?.height != oldValue?.height
      {
        writeLayout()
      }
    }
  }
  /// The selected model's defaults, the baseline for changed markers, reset and presets.
  private(set) var recommended: PipelineConfiguration?
  /// MGK's template plus the app's fallbacks, before the model's default preset.
  private var modelDefaults: PipelineConfiguration?
  /// Source of each model's default preset (set by the app).
  var presets: PresetStore?
  /// The canvas's zoom and position.
  let canvas = CanvasState()
  /// The clip the canvas plays, here so the canvas menu reaches the frame on screen wherever it opens.
  let canvasPlayback = ClipPlayback()
  /// Reference images, sent in both modes to models that take them.
  let moodboard = Moodboard()
  /// The audio file for video models that take one.
  let audio = AudioClip()
  var canvasMode: CanvasMode = CreateModel.storedCanvasMode {
    didSet { RunDefaults.set(canvasMode.rawValue, forKey: "canvasMode") }
  }
  private static var storedCanvasMode: CanvasMode {
    UserDefaults.standard.string(forKey: "canvasMode").flatMap(CanvasMode.init(rawValue:)) ?? .generate
  }
  /// The inpainting mask painted on the canvas image (`CanvasTools.swift` changes it). Each image
  /// remembers the last one it had (`persistCanvasMask`, `restoreCanvasMask`).
  var canvasMask: CanvasMask?
  /// Show/Hide Mask and Paint: the mask and the paint are kept but not drawn, and runs go as if
  /// there were neither (`activeMask`, `activePaint`). Each image remembers it with its mask.
  var layersHidden = false
  /// The mask runs take: none while it's hidden.
  var activeMask: CanvasMask? { layersHidden ? nil : canvasMask }
  /// The paint runs take: none while it's hidden.
  var activePaint: CanvasPaint? { layersHidden ? nil : canvasPaint }
  /// Whether the canvas image's hidden state has been written as it arrived (`persistLayersHidden`).
  @ObservationIgnored private var landedLayersHidden: (tensorId: Int64, hidden: Bool)?
  /// The mask Copy Mask took, with the size of the image it was on, for Paste Mask. Kept in the
  /// app: a mask means nothing to other apps.
  var copiedMask: CopiedMask?
  /// The canvas image whose remembered mask hasn't been brought back yet (it's loading, or its
  /// image is): leaving it with no mask then says nothing about its mask, so it isn't cleared.
  @ObservationIgnored private var maskPendingTensorId: Int64?
  /// The mask the canvas image arrived with (brought back, a result's, or none), so leaving it
  /// unchanged writes nothing.
  @ObservationIgnored private var landedMask: (tensorId: Int64, mask: CanvasMask?)?
  /// The undo targets of the canvas images with mask or Select steps (`registerCanvasUndo`).
  @ObservationIgnored var canvasUndoTargets: [CanvasUndoTarget] = []
  /// Whether the mask paints inside the frame, for the mask and placement it was worked out for
  /// (`screenFrameHasPaint`).
  @ObservationIgnored var frameMaskCache: (key: String, hasPaint: Bool)?
  /// What a drag on the canvas does (on iPad the Pencil always paints and fingers move it).
  var canvasTool = CanvasTool.move
  /// The Select tool's clicks, box and preview (`AutoMaskSession`).
  let autoMask = AutoMaskSession()
  /// The brush's width in frame pixels.
  var brushSize = UserDefaults.standard.object(forKey: "brushSize") as? Double ?? 64 {
    didSet { RunDefaults.set(brushSize, forKey: "brushSize") }
  }
  /// The colours painted on the canvas image (`CanvasPaint`; `CanvasTools.swift` changes them):
  /// a layer of their own, apart from the mask. Each image remembers the last layer it had
  /// (`persistCanvasPaint`, `restoreCanvasPaint`), as it does its mask.
  var canvasPaint: CanvasPaint?
  /// The canvas image whose remembered paint hasn't been brought back yet (`maskPendingTensorId`'s
  /// counterpart).
  @ObservationIgnored var paintPendingTensorId: Int64?
  /// The paint the canvas image arrived with, so leaving it unchanged writes nothing.
  @ObservationIgnored var landedPaint: (tensorId: Int64, paint: CanvasPaint?)?
  /// The canvas image with its paint baked in (`CanvasPaint.baked`), for the paint and image it was
  /// made from: the same image object each time, so a Draw entry and the jobs from it share it.
  @ObservationIgnored var bakedCanvasCache: (image: CGImage, paint: CanvasPaint, fade: CanvasPaint.Fade?, baked: CGImage)?
  /// The Draw entry last written before a run (`drawEntryInput`): the canvas image, paint and mask
  /// it held, and its key once written, so the next run from the same canvas doesn't write another.
  @ObservationIgnored var drawnEntry: (image: CGImage, paint: CanvasPaint, mask: CanvasMask?, fade: CanvasPaint.Fade?, key: Int64?)?
  /// The brush width for colours (Brush and Eraser on the Color layer) in frame pixels, apart from
  /// the mask brush's.
  var paintBrushSize = UserDefaults.standard.object(forKey: "paintBrushSize") as? Double ?? 32 {
    didSet { RunDefaults.set(paintBrushSize, forKey: "paintBrushSize") }
  }
  /// The colour Brush on the Color layer and the fills paint with.
  var paintColor = (UserDefaults.standard.string(forKey: "paintColor")).flatMap(CanvasPaint.Color.init(hex:)) ?? .black {
    didSet { RunDefaults.set(paintColor.hex, forKey: "paintColor") }
  }
  /// The colours painted with last, newest first (`PaintBar`'s swatches), each once.
  var recentPaintColors = CreateModel.storedRecentPaintColors {
    didSet { RunDefaults.set(recentPaintColors.map(\.hex), forKey: "recentPaintColors") }
  }
  /// The recent colours as stored, each once (`CanvasPaint.Color.matches`).
  private static var storedRecentPaintColors: [CanvasPaint.Color] {
    var kept: [CanvasPaint.Color] = []
    for color in (UserDefaults.standard.stringArray(forKey: "recentPaintColors") ?? []).compactMap(CanvasPaint.Color.init(hex:))
      where !kept.contains(where: { $0.matches(color) })
    {
      kept.append(color)
    }
    return kept
  }
  /// What Brush and Eraser draw on (the Mask | Color switch), remembered.
  var canvasLayer = UserDefaults.standard.string(forKey: "canvasLayer").flatMap(CanvasLayer.init(rawValue:)) ?? .mask {
    didSet { RunDefaults.set(canvasLayer.rawValue, forKey: "canvasLayer") }
  }
  /// How strongly the mask's red shows over the image (Mask Opacity), for every image. Only what
  /// the canvas shows: the mask a run takes is the same at any opacity.
  var maskOpacity = UserDefaults.standard.object(forKey: "maskOpacity") as? Double ?? 0.5 {
    didSet { RunDefaults.set(maskOpacity, forKey: "maskOpacity") }
  }
  /// Merge into Image: an Edit run on part of the image, past its edges or with a mask merges
  /// its result back into the whole image (`RefineMerge`) instead of saving the frame alone.
  var mergeIntoImage = UserDefaults.standard.object(forKey: "mergeIntoImage") as? Bool ?? true {
    didSet { RunDefaults.set(mergeIntoImage, forKey: "mergeIntoImage") }
  }
  /// The canvas image came from outside the project (drop, paste, Open), not yet saved as a step.
  private var canvasIsImported = false
  /// The generation settings an imported canvas image carries, with that image.
  private var importedSettings: (image: CGImage, settings: ImageMetadata.Settings)?
  /// Where images picked in the Open panel go; set to show the panel.
  var imageImport: ImageImportTarget?
  /// Where images picked from the photo library go; set to show the picker.
  var photosImport: ImageImportTarget?

  enum ImageImportTarget {
    case canvas, moodboard
  }

  /// Set to show the Open panel for a video (Open Video…).
  var videoOpen = false
  /// Set to show the photo picker for a video (Open Video from Photos…).
  var videoPhotosOpen = false
  /// The video being copied into the project (`importVideo`), if any.
  @ObservationIgnored private var videoImport: (id: UUID, task: Task<Void, Never>)?
  static let importingVideoNote = "Copying video…"
  /// Bumped to ask the prompt composer to take focus (⌘L).
  var focusPromptRequest = 0
  /// Set to ask before forgetting the recent prompts (Image ▸ Clear Prompt History…).
  var confirmClearRecentPrompts = false
  /// Set to show Compact Project… (`CompactProjectSheet`), from the project menu or the offer
  /// along the bottom of the window.
  var showsCompactProject = false

  private(set) var phase: Phase = .idle
  /// The selected model's defaults are loading (a job may be running meanwhile).
  private(set) var isLoadingModel = false
  private(set) var step = 0
  private(set) var totalSteps = 0
  private(set) var image: CGImage? {
    didSet {
      awaitsStepImage = false
      canvasPlaceholder = nil
      // The detail belongs to the image it was loaded with.
      if image !== canvasDetailImage, !canvasDetail.isEmpty {
        canvasDetail = []
        canvasDetailImage = nil
      }
    }
  }
  /// The canvas image's layers finer than its pixels (a zoomed refine's frame, a Draw Things
  /// upscale; `Project.detailLayers`), in its pixels: the canvas draws them over it where it's
  /// zoomed in, and the next Edit run's frame takes them (`setRefineInputs`). Only with the
  /// image they were loaded for (`loadCanvasDetail`); any other image clears them.
  private(set) var canvasDetail: [Project.DetailLayer] = []
  /// Bumped when an H3 file's schedule has been read (`StrengthSteps.checkFixedGrid`), so
  /// Strength's hint shows; the files being read meanwhile.
  var fixedGridChecks = 0
  @ObservationIgnored var fixedGridsChecking: Set<String> = []
  @ObservationIgnored private var canvasDetailImage: CGImage?
  /// The detail to draw over what the canvas shows: none over a placeholder or preview.
  var canvasDisplayDetail: [Project.DetailLayer] {
    canvasDisplayImage === image && !imageIsPreview ? canvasDetail : []
  }

  /// Loads the detail layers of the step whose image is on the canvas now, `image` loaded from
  /// it, unless another image has taken its place meanwhile. Most steps have none.
  private func loadCanvasDetail(tensorId: Int64, project: String) async {
    guard let shown = image else { return }
    let detail = await history.detailLayers(tensorId: tensorId, in: project)
    guard image === shown else { return }
    setCanvasDetail(detail)
  }

  /// The canvas image's own detail layers, none for most.
  private func setCanvasDetail(_ detail: [Project.DetailLayer]) {
    guard !detail.isEmpty else { return }
    canvasDetailImage = image
    canvasDetail = detail
  }
  /// The step's stored full-size JPEG, shown in place of `image` while its exact pixels decode
  /// (`showStoredJPEG`). Only for display: everything that uses the canvas image waits for
  /// `image`.
  private(set) var canvasPlaceholder: CGImage?
  /// What the canvas draws: the placeholder while the step's image loads, else `image`.
  var canvasDisplayImage: CGImage? {
    if let canvasPlaceholder, !imageIsPreview { return canvasPlaceholder }
    return image
  }
  /// The running `show` load, cancelled when another image takes its place, so a decode that
  /// hasn't started is skipped (`Project.isCanvasRead`).
  @ObservationIgnored private var showTask: Task<Void, Never>?
  /// `imageStep` changed and its image hasn't landed yet: the canvas still shows the one before,
  /// which is no longer the step's, so nothing is painted or selected on it meanwhile.
  private var awaitsStepImage = false
  /// Set while `projectRenamed` relabels `imageStep`.
  @ObservationIgnored private var relabelsImageStep = false
  /// Set while `adoptImport` gives the imported canvas image its step: the same image, so its
  /// Select session and mask/paint undo steps stay (the entry can land seconds after the drop).
  @ObservationIgnored private var adoptsImport = false
  /// The canvas image is open full size (`ImageViewer`).
  var viewingCanvasImage = false
  /// The image of the step the last run saved.
  private var lastSavedTensorId: Int64?
  /// The step the last run saved (its number may change when a fork or delete renumbers steps).
  var lastSavedStep: StepID? {
    lastSavedTensorId.flatMap { history.item(tensorId: $0)?.id }
  }
  /// When the running generation started.
  private(set) var runStartedAt: Date?
  /// The first sampling step seen and when, and when the latest one arrived, for the estimate.
  private var samplingStart: (date: Date, step: Int)?
  /// What an H3 upscale was estimated to take, for its time left (`H3VideoUpscaler.remaining`).
  private var expectedRun: (job: UUID, seconds: TimeInterval)?
  private var lastStepAt: Date?
  /// Each running local job's phase timings, as its progress arrives (see `GenerationTimings`).
  private var timingRecorders: [UUID: GenerationTimingRecorder] = [:]
  /// The project step behind `image` once it's a finished image (not a step preview), by its
  /// image tensor, which stays the same when steps are renumbered.
  private var imageStep: (project: String, tensorId: Int64)? {
    didSet {
      // A project rename only relabels it (`projectRenamed`).
      guard !relabelsImageStep else { return }
      // Before anything else changes: the size it's kept at comes from what the canvas shows.
      if let oldValue { persistCanvasMask(for: oldValue) }
      // The old image's mask, paint and Select steps leave the history with it, and its selection.
      if !adoptsImport {
        retireCanvasUndo()
        autoMask.follow(nil)
      }
      awaitsStepImage = imageStep != nil
      landedMask = nil
      maskPendingTensorId = imageStep?.tensorId
      landedPaint = nil
      paintPendingTensorId = imageStep?.tensorId
      imageIsPreview = false
      showsFrame = false
      canvasImageLoad = nil
      canvasPlaceholder = nil
      showTask?.cancel()
      // The mask belongs to the image it was painted on, which remembers it; the new image's own
      // comes back once it's there (`restoreCanvasMask`). A run whose result merges back puts the
      // source's back on the result, as Draw Things keeps it. Paint the same, but a result has
      // it baked in, so none goes back.
      canvasMask = nil
      layersHidden = false
      landedLayersHidden = nil
      canvasPaint = nil
    }
  }
  /// The load the canvas is waiting on. Decoding a large image (an upscale, say) can take seconds,
  /// with the old image still showing. A newer load, or anything else landing on the canvas,
  /// takes over, so a slow older load can't end the wait for the newer one.
  private var canvasImageLoad: UUID?
  /// The canvas shows a finished image of its own (not a step preview or a playing clip): the one
  /// a mask is painted on.
  var canvasShowsImage: Bool { image != nil && !imageIsPreview && canvasClip == nil }
  /// An image is on its way to the canvas and no preview has taken its place.
  var isLoadingCanvasImage: Bool { canvasImageLoad != nil && !imageIsPreview }
  /// The canvas shows one frame of a clip (`useFrame`), not the clip playing.
  private var showsFrame = false
  /// The canvas shows a step preview, not `imageStep`'s image.
  private var imageIsPreview = false
  var errorMessage: String?
  /// A short note for the status bar, until the next run or Use Settings.
  var statusNote: String?

  private var generationTask: Task<Void, Never>?
  /// An agent's progress and result callbacks, by its job. The result names the project it was
  /// saved into, which a rename while the job waited may have closed and reopened under a new name.
  private var agentCallbacks:
    [UUID: (progress: (GenerationEngine.Progress) -> Void, completion: (Result<(item: HistoryItem, project: Project), Error>) -> Void)] = [:]
  /// The frames a paired device sent to be upscaled, by job.
  private var deviceFrames: [UUID: [CGImage]] = [:]
  /// Paired devices' jobs (`RemoteServer`), which get the output itself instead of a saved step.
  private var deviceCallbacks:
    [UUID: (progress: (GenerationEngine.Progress) -> Void, completion: (Result<GenerationEngine.Output, Error>) -> Void)] = [:]
  /// Where each style thumbnail job's image goes, by its job.
  private var thumbnailCallbacks: [UUID: (Result<CGImage, Error>) -> Void] = [:]
  /// What the canvas held when the running job's first preview covered it, with its placement:
  /// Edit jobs queued meanwhile start from it, not from a preview.
  private var canvasBeforePreview: CanvasSnapshot?
  private var previewCoversCanvas = false
  /// Finished pictures still being saved, from `showUnsaved` to `endSave`.
  private var unsavedResults = UnsavedResults()
  /// What waits for a job's save to end (`inputSaved`), woken by `endSave`.
  @ObservationIgnored private var saveWaiters: [UUID: [CheckedContinuation<Void, Never>]] = [:]
  /// Where a scripted check can hold a run, to look at the moment (`stageHold`).
  enum RunStage {
    /// Generate is writing the entries the run follows (`waitsForEntries`).
    case recordingEntries
    /// The result is saved, and next goes to the output folder.
    case writingOutput
    /// The result is saved, and next its server is told.
    case acknowledging
  }

  /// Awaited at each `RunStage`, for scripted checks.
  @ObservationIgnored var stageHold: ((RunStage) async -> Void)?
  /// The canvas shows a finished picture whose step isn't in the project yet. It counts as a preview
  /// (`imageIsPreview`) until it is.
  var canvasShowsUnsavedResult: Bool { imageIsPreview && unsavedResults.result(showing: image) != nil }
  /// The canvas shows a run's result, whose rating shows beside the prompt: off until it has its step.
  var canvasShowsRating: Bool { imageItem != nil || canvasShowsUnsavedResult }
  /// The canvas shows the running job's previews and result. Looking at something else while it
  /// runs (a history image, an imported image, Clear Canvas) stops that until `followRun()` or the
  /// queue empties.
  private(set) var canvasFollowsRun = true
  /// The running job's latest step preview, whether or not the canvas shows it.
  private(set) var livePreview: CGImage?
  /// A video run's latest preview, one image per latent frame (`livePreview` is the first).
  private(set) var livePreviewFrames: [CGImage] = []
  /// The frames the canvas plays while it shows a video run's preview.
  /// None while another picture shows: another run's result being saved keeps these off
  /// (`coverCanvas`).
  var canvasPreviewFrames: [CGImage] {
    imageIsPreview && canvasFollowsRun && image === livePreviewFrames.first ? livePreviewFrames : []
  }
  private var loadTask: Task<Void, Never>?
  /// A history item's configuration dump to apply on top of the model's defaults once they
  /// finish loading. It and `pendingPaste` exclude each other: the last one set wins.
  private var pendingSettings: [String: JSONValue]? {
    didSet { if pendingSettings != nil { pendingPaste = nil } }
  }
  /// Pasted settings waiting for `model`'s load: they go on top of what an ordinary switch to it
  /// keeps, so the paste changes only the settings it names.
  @ObservationIgnored private var pendingPaste: (model: String, dump: [String: JSONValue])? {
    didSet { if pendingPaste != nil { pendingSettings = nil } }
  }
  /// The last launch's session, until the model list loads and its model and settings apply.
  private var restored: SessionState?
  /// While a slider drags, its changes share the undo step registered when the drag began.
  private var coalescingEdit = false
  private var generateWhenLoaded = false
  /// The last pick's image and moodboard restores (`use`), which a rerun waiting on its model's
  /// load waits for too, as one made with the model loaded does.
  @ObservationIgnored private var pendingRestore: Task<Void, Never>?
  /// Input entries being written, one after another (`recordEntry`), and how many.
  @ObservationIgnored private var entryChain: Task<Void, Never>?
  @ObservationIgnored private var entriesPending = 0
  /// A sketch's paint waiting to be kept, and the delay before it is (`sketchPaintDidChange`).
  @ObservationIgnored private var pendingSketchSave: SketchSave?
  @ObservationIgnored private var sketchSaveDelay: Task<Void, Never>?
  /// Sketch drawings added to History for agents' edits this session (`sketchDrawing`), by the
  /// sketch's image, with the strokes they had and the entry made.
  @ObservationIgnored var sketchDrawings: [Int64: (project: String, paint: CanvasPaint?, entry: Int64)] = [:]
  /// `sketchDrawing`s on their way, by the sketch's image, which calls at once share.
  @ObservationIgnored var sketchDrawingTasks: [Int64: Task<HistoryItem?, Error>] = [:]
  /// The moodboard changed and that isn't in History yet: it's recorded once it settles
  /// (`moodboardSettle`), or before anything that needs it there first (`recordMoodboardChange`).
  @ObservationIgnored private var moodboardChanged = false
  @ObservationIgnored private var moodboardSettling: Task<Void, Never>?
  /// The last image brought in, once its Imported entry is written: an entry recorded meanwhile
  /// shows that step rather than storing the image again.
  @ObservationIgnored private var adoptedImport: (image: CGImage, tensorId: Int64)?
  /// The entry `recordEntry` wrote last: one gathered before it follows it while it's current.
  @ObservationIgnored private var lastEntryKey: Int64?
  /// Counts restores (an entry, or a History image put back), so an entry gathered before one isn't
  /// made current over it (`recordEntry`).
  @ObservationIgnored private var restoreCount = 0
  /// Counts moodboards being put back (`restoreMoodboard`), and projects left, so a slow load can't
  /// replace a later pick's board or land in another project.
  @ObservationIgnored private var moodboardRestores = 0
  /// The latest of them while it's a clip's whose settings are already on the screen
  /// (`loadSettings(of:)`): a run waits for it. True when its moodboard and audio are back.
  @ObservationIgnored private(set) var inputsComing: (restores: Int, task: Task<Bool, Never>)?
  /// Entries gathered and not yet taken up by the chain (`recordEntry`), in order: what quitting
  /// writes itself (`recordEntriesBeforeQuit`). Whichever takes one first removes it, so none is
  /// written twice.
  @ObservationIgnored private var pendingEntries: [PendingEntry] = []

  /// The entry being written now, which quitting waits for (`recordEntriesBeforeQuit`).
  @ObservationIgnored private var entryInWrite: EntryInWrite?

  private struct EntryInWrite {
    var write: EntryWrite
    /// Whether it's still to be made current, so the next one follows it.
    var follows: () -> Bool
    /// An Imported entry's image, the canvas's step once written.
    var importedImage: CGImage?
  }

  private struct PendingEntry {
    var id = UUID()
    var input: HistoryStore.EntryInput
    /// The current step and the restore count when it was gathered.
    var before: Int64?
    var restores: Int
  }
  /// Generate is writing the entries a run follows (a moodboard change, a mask) before queueing
  /// it, after a clip's moodboard and audio on their way back (`loadSettings(of:)`): Generate is
  /// held meanwhile, as for a selection.
  private(set) var waitsForEntries = false
  /// How long the moodboard is left alone before a change is recorded: a burst of changes, or a
  /// weight slider being dragged, is one entry.
  static let moodboardSettle: Duration = .milliseconds(1500)

  /// The saved history item behind the canvas image, when it's a finished image in the current
  /// project (not a step preview).
  var imageItem: HistoryItem? {
    guard !imageIsPreview, let imageStep, imageStep.project == history.project.name else {
      return nil
    }
    // An Imported entry is listed by its image, but it's no run: it has no settings of its own.
    return history.item(tensorId: imageStep.tensorId).flatMap { $0.isEntry ? nil : $0 }
  }

  /// The step whose image the canvas shows, an Imported entry's too (`imageItem` leaves entries
  /// out: they have no settings of their own): what Extract Depth Map reads. Nil for a preview,
  /// a video or its frame, or an image not yet in the project.
  var canvasImageStep: HistoryItem? {
    guard canvasShowsImage, let imageStep, imageStep.project == history.project.name,
          let item = history.item(tensorId: imageStep.tensorId), !item.isVideo, item.hasImage
    else { return nil }
    return item
  }

  /// The video the canvas image is a frame of, when it shows one (`useFrame`): only its first
  /// frame is a History item of its own.
  private var canvasFrameClip: HistoryItem? {
    guard !imageIsPreview, let imageStep, imageStep.project == history.project.name else {
      return nil
    }
    return history.clipItem(frame: imageStep.tensorId)
  }

  /// The clip behind the canvas, when it shows a finished video: the canvas plays it.
  var canvasClip: HistoryItem? {
    showsFrame ? nil : imageItem.flatMap { $0.isVideo ? $0 : nil }
  }

  /// The clip on the canvas that H3 Ref2VA takes as its reference video (`<Video 1>`), in Edit
  /// mode: the clip playing there is the input, as an image would be.
  var referenceClip: HistoryItem? {
    guard videoModel?.takesReferences == true, effectiveCanvasMode == .edit else { return nil }
    return canvasClip
  }

  /// The references H3 Ref2VA would take from the screen now, in request order with the labels
  /// the prompt gives them (`Ref2VAReferences.order`): the canvas in Edit, the moodboard, the
  /// Audio box. Nil for other models.
  var ref2vaOrder: Ref2VAReferences.Order? { ref2vaRoles?.order }

  /// What each of H3 Ref2VA's references shows on the screen (`Ref2VAReferences.roles`): the
  /// canvas's badge, each moodboard entry's, the Audio box's. Nil for other models.
  var ref2vaRoles: Ref2VAReferences.Roles? {
    guard let video = videoModel, video.takesReferences, let settings else { return nil }
    return Ref2VAReferences.roles(
      canvas: ref2vaCanvasSource, board: ref2vaBoardSlots,
      audioBox: audio.url != nil ? .audio(seconds: audio.duration) : nil, useClipSound: settings.useClipSound,
      numFrames: video.snapped(settings.numFrames))
  }

  /// What the canvas is among H3 Ref2VA's references in Edit: the reference clip (its length at
  /// the model's rate, its size, whether it has sound), or the canvas image, Picture 1, as
  /// `screenRequest` sends it. Nil in Generate mode, with nothing on the canvas, or for other models.
  private var ref2vaCanvasSource: Ref2VAReferences.Source? {
    guard let video = videoModel, video.takesReferences, effectiveCanvasMode == .edit else { return nil }
    if let item = referenceClip { return Self.ref2vaClipSource(item, rate: video.framesPerSecond) }
    return canvasClip == nil && canvasSource != nil ? .picture : nil
  }

  /// A History clip as an H3 Ref2VA reference: its length at the model's `rate`, its size, and
  /// whether it has sound (`hasSound`, what its record says; a run that finds no sound in a clip
  /// whose record says it has some is refused rather than run with other labels,
  /// `referenceSoundtrack`). Nil for an item that isn't a clip.
  nonisolated static func ref2vaClipSource(_ item: HistoryItem, rate: Double) -> Ref2VAReferences.Source? {
    guard let clip = item.clip else { return nil }
    let size = clipSize(of: item)
    return .clip(
      frames: ReferenceVideo.resampledCount(sourceCount: clip.frameCount, sourceRate: clip.framesPerSecond, rate: rate),
      width: size.width, height: size.height, hasSound: hasSound(clip))
  }

  /// Each moodboard entry as H3 Ref2VA takes it, in board order (`Ref2VAReferences.BoardSlot`): an
  /// image with a weight is the next picture; a clip of this project is a reference video; an
  /// audio file is an audio reference. A clip from another project (the run reads frames from
  /// the project it's queued in) or no longer in this one is left out, and says so. Empty for
  /// other models: they take only the images (`Moodboard.references`).
  var ref2vaBoardSlots: [Ref2VAReferences.BoardSlot] {
    guard let video = videoModel, video.takesReferences, usesReferences else { return [] }
    return moodboard.items.map { item in
      switch item.kind {
      case .image:
        return item.weight > 0 ? .sent(.picture) : .unused(nil)
      case .clip(let project, let tensorId):
        guard project == history.project.name else { return .unused(Ref2VAReferences.BoardSlot.otherProject) }
        guard let clip = history.item(tensorId: tensorId), let source = Self.ref2vaClipSource(clip, rate: video.framesPerSecond)
        else { return .unused(Ref2VAReferences.BoardSlot.missing) }
        return .sent(source)
      case .audio(let audio):
        return .sent(.audio(seconds: audio.duration))
      }
    }
  }

  /// The moodboard's references H3 Ref2VA takes, in board order (`ref2vaBoardSlots`).
  private var ref2vaBoardSources: [Ref2VAReferences.Source] {
    ref2vaBoardSlots.compactMap { if case .sent(let source) = $0 { source } else { nil } }
  }

  /// The moodboard as an H3 Ref2VA run takes it (`GenerationEngine.Request.references`), when it
  /// holds clips or audio files: each sent entry in board order, a picture standing for the next
  /// of the request's `moodboard` images. Empty when it holds pictures only, which `moodboard`
  /// alone then sends, in order, as it always did.
  private var ref2vaBoardEntries: [Ref2VAReferences.BoardEntry] {
    var entries: [Ref2VAReferences.BoardEntry] = []
    for (item, slot) in zip(moodboard.items, ref2vaBoardSlots) {
      guard case .sent = slot else { continue }
      switch item.kind {
      case .image: entries.append(.picture)
      case .clip(let project, let tensorId): entries.append(.clip(ReferenceVideo(sourceTensorId: tensorId, project: project)))
      case .audio(let audio): entries.append(.audio(audio.file, name: audio.name))
      }
    }
    return entries.contains { if case .picture = $0 { false } else { true } } ? entries : []
  }

  /// Whether the selected model takes the moodboard's clips and audio files: MiniMax H3 Ref2VA.
  /// Other models leave them on the board, unused (`MoodboardColumn` says so).
  var takesBoardMedia: Bool { videoModel?.takesReferences == true && usesReferences }

  /// Whether a clip has a soundtrack: an imported video's file, or a generated clip's own.
  nonisolated static func hasSound(_ clip: ClipInfo) -> Bool {
    clip.media.map(\.hasAudio) ?? (clip.audioId != nil)
  }

  /// Why Generate can't take H3 Ref2VA's references as the screen and settings are now
  /// (`Ref2VAReferences.problem`), once they hold a clip or an audio file; nil otherwise. Pictures
  /// alone keep the rules they always had.
  var referenceVideoProblem: String? {
    guard let order = ref2vaOrder, let settings, let video = videoModel,
          order.entries.contains(where: { $0.source != .picture })
    else { return nil }
    return Ref2VAReferences.problem(order: order, numFrames: video.snapped(settings.numFrames), strength: settings.strength)
  }

  /// A clip's frame size: an imported video's own, a generated one's from its settings.
  nonisolated static func clipSize(of item: HistoryItem) -> (width: Int, height: Int) {
    item.clip?.media.map { ($0.width, $0.height) } ?? (item.sidecar.width, item.sidecar.height)
  }

  /// How many frames `clip` has at the model's `rate` (`ReferenceVideo.resampled`), up to the
  /// minimum a reference needs: whether it's long enough to be one.
  nonisolated static func referenceFrames(of clip: ClipInfo, rate: Double) -> Int {
    ReferenceVideo.resampled(
      sourceCount: clip.frameCount, sourceRate: clip.framesPerSecond, rate: rate, limit: ReferenceVideo.minimumFrames
    ).count
  }

  /// The selected model, when it makes video.
  var videoModel: VideoModel? {
    guard let selectedModel else { return nil }
    return VideoModel(model: selectedModel, loras: (settings?.loras ?? []).compactMap(\.file))
  }

  /// Puts one frame of a clip on the canvas as the input of the next run, in Edit mode: the
  /// frame is a step of its own, so the run follows it (from the last frame, it extends the
  /// clip; from any other, it branches there).
  func useFrame(_ index: Int, of item: HistoryItem) {
    // An imported video's frames are in its file: one comes onto the canvas as an image from
    // outside would, and the run saves it as its input.
    if let media = item.clip?.media {
      guard index >= 0, index < media.frameCount else { return }
      statusNote = nil
      pendingPlacement = nil
      Task {
        guard let frame = await whileLoadingCanvasImage({ await history.frame(index, of: item) }) else {
          return canvasImageDidNotLoad("The video's frame couldn't be read from its file.")
        }
        setCanvasImage(frame, filling: true)
        canvasMode = .edit
      }
      return
    }
    guard let frames = item.clip?.frames, frames.indices.contains(index) else { return }
    let tensorId = frames[index]
    let projectName = history.project.name
    statusNote = nil
    pendingPlacement = nil
    stopFollowingRun()
    history.setCurrent(tensorId: tensorId, exact: true)
    canvasIsImported = false
    Task {
      let frame = await whileLoadingCanvasImage { await history.image(tensorId: tensorId, in: projectName) }
      guard let frame else { return }
      imageStep = (projectName, tensorId)
      showsFrame = true
      lastSavedTensorId = nil
      image = frame
      zoomCanvasToFill(frame)
      canvasMode = .edit
      await restoreCanvasMask()
    }
  }

  /// Puts a timeline frame on the canvas as `useFrame` does; the next run from it goes on the
  /// timeline right after that frame. A bridge (MiniMax H3 FL2VA) also puts the next entry's
  /// first frame at the front of the moodboard, as the frame the run ends on, and the run goes
  /// between the two.
  func continueTimeline(
    _ timeline: Timeline, entry: Timeline.Entry, frame: Int, of item: HistoryItem,
    bridgingTo next: (entry: Timeline.Entry, item: HistoryItem)? = nil
  ) {
    guard let frames = item.clip?.frames, frames.indices.contains(frame) else { return }
    useFrame(frame, of: item)
    pendingPlacement = TimelinePlacement(
      project: history.project.name, timeline: timeline.id, entry: entry.id, frame: frame,
      frameTensorId: frames[frame], bridgesTo: next?.entry.id)
    if let next, let nextFrames = next.item.clip?.frames, nextFrames.indices.contains(next.entry.start) {
      let tensorId = nextFrames[next.entry.start]
      let projectName = history.project.name
      Task {
        if let image = await history.image(tensorId: tensorId, in: projectName) {
          moodboard.insert(image, at: 0)
        }
      }
      statusNote = "The next run goes on “\(timeline.name)” between the two clips."
    } else {
      statusNote = "The next run goes on “\(timeline.name)” after this frame."
    }
  }

  /// A job is running or the model's defaults are loading.
  var isBusy: Bool { isRunning || isLoadingModel || waitsForEntries || waitsForSave }

  var isRunning: Bool { phase != .idle }

  /// Whether any job is running, here or on a paired server. Not `isRunning` (the foreground run
  /// only) and not `queue.isEmpty` (which counts waiting jobs).
  var anyJobRunning: Bool { queue.running != nil || !queue.runningRemote.isEmpty }

  /// What quitting now would stop, for asking first; nil when nothing is under way. Jobs held in
  /// a paused queue don't count: they're kept for the next launch.
  var workUnderway: String? {
    var parts: [String] = []
    if let running = queue.running {
      parts.append(
        running.export != nil
          ? "an upscaled export is running"
          : running.request?.colorMatch != nil
          ? "colors are being matched" : running.request?.edit != nil ? "an edit is being saved"
          : running.request?.depthMap != nil ? "a depth map is being made"
          : running.request?.snapback != nil ? "unchanged pixels are being put back" : "a generation is running")
    }
    if !queue.isPaused, !queue.waiting.isEmpty {
      parts.append(queue.waiting.count == 1 ? "1 job is queued" : "\(queue.waiting.count) jobs are queued")
    }
    if timelines.isExporting { parts.append("a video is exporting") }
    guard !parts.isEmpty else { return nil }
    let list = parts.formatted(.list(type: .and))
    return list.prefix(1).uppercased() + list.dropFirst() + "."
  }

  /// Generate works while a job runs: it queues the next one. An empty prompt is fine: a model can
  /// run on no text at all, and an edit or a video may need none.
  var canGenerate: Bool {
    !isLoadingModel && selectedModel != nil && settings != nil && runTargetProblem == nil && referenceVideoProblem == nil
      && ideogram46Problem == nil
  }

  /// Why Generate can't run Ideogram 4.6 dev as the screen is now: the output size, or the
  /// references it would send (the canvas at the output size, then the moodboard images), outside
  /// what the model takes (`Ideogram46.checkSizes`). Nil for other models.
  var ideogram46Problem: String? {
    guard let file = selectedModel, let settings, Ideogram46.isIdeogram46(file) else { return nil }
    let canvas = sendsCanvas ? [(width: settings.width, height: settings.height)] : []
    let board = usesReferences ? moodboard.references.map { (width: $0.image.width, height: $0.image.height) } : []
    return Ideogram46.problem(
      width: settings.width, height: settings.height, references: canvas + board, canvas: !canvas.isEmpty)?
      .localizedDescription
  }

  var style: Style? { styles?.style(id: styleID) ?? remoteStyles.style(id: styleID) }

  /// Refreshes a server's styles, or every server's.
  func refreshRemoteStyles(server: UUID? = nil) async {
    remoteServers.loadIfNeeded()
    for id in server.map({ [$0] }) ?? remoteServers.servers.map(\.id) {
      await remoteStyles.refresh(server: id, backend: remoteServers.backend(for: id))
    }
  }

  /// Keeps a server's style as this device's own, with a new id so the two stay separate, and its
  /// thumbnail. Returns the copy.
  @discardableResult
  func copyRemoteStyle(_ remote: RemoteStyle, server: UUID) async -> Style? {
    guard let styles else { return nil }
    var copy = remote.style
    copy.id = UUID()
    styles.save(copy)
    let backend = remoteServers.backend(for: server)
    if let full = try? await backend.styleSource(remote.id) {
      styles.setThumbnail(full.image, for: copy.id, source: full.source)
    } else if let image = await remoteStyles.thumbnail(of: remote, server: server, backend: backend) {
      styles.setThumbnail(image, for: copy.id)
    }
    return copy
  }

  /// Why a server's style can't open its thumbnail in Create: its model isn't where jobs go now.
  /// The style itself works with any model, so this is all a missing one affects.
  func remoteStyleProblem(_ remote: RemoteStyle) -> String? {
    guard let model = remote.thumbnailModel, !availableModels.contains(where: { $0.file == model }) else { return nil }
    return "\(model) isn't on \(runTargetServerName ?? Self.thisDeviceName)."
  }

  /// The prompt and negative prompt a run sends: written into the selected style, if any.
  var styledPrompts: (prompt: String, negativePrompt: String) {
    guard let style else { return (prompt, negativePrompt) }
    var values = styleValues
    values[Style.subject] = prompt
    return style.apply(values, negativePrompt: negativePrompt)
  }

  /// What a run from the Create screen sends: `styledPrompts` with the selected LoRAs' trigger
  /// words turned on put in front (`TriggerWords.prompt`). History records this, the prompt
  /// actually used; restoring a step takes the words back off (`restorePrompts`).
  var generationPrompts: (prompt: String, negativePrompt: String) {
    generationPrompts(loras: (settings?.loras ?? []).compactMap(\.file), model: selectedModel, refiner: settings?.refinerModel)
  }

  /// `generationPrompts` for other LoRAs and model than the screen's: an agent's run from the
  /// screen with settings of its own.
  func generationPrompts(loras: [String], model: String?, refiner: String?) -> (prompt: String, negativePrompt: String) {
    let styled = styledPrompts
    let sources = triggerWordSources(loras: loras, model: model, refiner: refiner)
    let format = LayoutPrompt.Format(model: model, version: model.flatMap { file in availableModels.first { $0.file == file }?.version })
    return (
      TriggerWords.prompt(styled.prompt, sources: sources, choices: triggerWordChoices, format: format),
      styled.negativePrompt
    )
  }

  /// Writes the style's tag boxes out as the full prompt and negative prompt in the plain prompt
  /// box, and drops the style, so the whole prompt can be edited. One way: the style isn't put
  /// back, since the edited text no longer fits its template, but Undo right after brings it back.
  func expandStyle(undoManager: UndoManager?) {
    guard style != nil else { return }
    let styled = styledPrompts
    let before = (styleID, prompt, negativePrompt)
    undoManager?.registerUndo(withTarget: self) { model in
      model.styleID = before.0
      model.prompt = before.1
      model.negativePrompt = before.2
    }
    undoManager?.setActionName("Edit Full Prompt")
    styleID = nil
    prompt = styled.prompt
    negativePrompt = styled.negativePrompt
  }

  /// Puts a saved image's prompts on the Create screen. The trigger words a run put in front of
  /// the prompt come off first, back into their toggles (`TriggerWords.strip`, for the LoRAs in
  /// `settings`, the saved dump, and its `model`), so the next run doesn't add them twice. Then a
  /// prompt one of the styles wrote comes back as its subject with that style selected; any other
  /// clears the style, so the prompt isn't styled twice.
  func restorePrompts(_ savedPrompt: String, _ savedNegative: String, settings dump: [String: JSONValue], model: String?) {
    var loras: [String] = []
    if case .array(let entries)? = dump["loras"] {
      loras = entries.compactMap { entry in
        guard case .object(let fields) = entry, case .string(let file)? = fields["file"] else { return nil }
        return file
      }
    }
    var refiner: String?
    if case .string(let file)? = dump["refinerModel"] { refiner = file }
    let format = LayoutPrompt.Format(model: model, version: model.flatMap { file in availableModels.first { $0.file == file }?.version })
    let stripped = TriggerWords.strip(
      savedPrompt, sources: triggerWordSources(loras: loras, model: model, refiner: refiner), format: format)
    for (file, words) in stripped.choices { triggerWordChoices[file] = words }
    let savedPrompt = stripped.prompt
    for style in (styles?.allStyles ?? []) + remoteStyles.all.map(\.style) {
      if let matched = style.match(prompt: savedPrompt, negativePrompt: savedNegative) {
        prompt = matched.values[Style.subject] ?? ""
        negativePrompt = matched.negativePrompt
        styleID = style.id
        for (tag, value) in matched.values where tag != Style.subject { styleValues[tag] = value }
        return
      }
    }
    prompt = savedPrompt
    negativePrompt = savedNegative
    styleID = nil
  }

  var selectedModelInfo: MediaGenerationResolvedModel? {
    availableModels.first { $0.file == selectedModel }
  }

  /// The selected model's layout prompt format; nil when it doesn't read layouts.
  var layoutFormat: LayoutPrompt.Format? { LayoutPrompt.Format(model: selectedModel, version: selectedModelInfo?.version) }

  /// The size layouts are drawn for: the configured output size.
  var layoutSize: (width: Int, height: Int) {
    guard let settings, settings.width > 0, settings.height > 0 else { return (1024, 1024) }
    return (settings.width, settings.height)
  }

  /// Opens the Layout editor on the prompt's layout, or a new one captioned with the prompt.
  func openLayout() {
    guard let format = layoutFormat, !LayoutPrompt.isInstructionCaption(prompt) else { return }
    let size = layoutSize
    layoutPromptIsNotLayout = false
    if let read = LayoutPrompt(prompt: prompt, format: format, width: size.width, height: size.height) {
      // The prompt keeps its own formatting until a box changes.
      writingLayout = true
      layout = read
      writingLayout = false
      promptHeldLayout = true
    } else {
      promptHeldLayout = false
      layout = LayoutPrompt(caption: prompt)
    }
  }

  /// Why the open Layout editor's boxes can't change (`layoutPromptIsNotLayout`), for its panel.
  var layoutNote: String? {
    guard layout != nil, layoutPromptIsNotLayout else { return nil }
    return LayoutPrompt.isInstructionCaption(prompt)
      ? "The prompt is an edit's instruction caption, which isn't a layout. The boxes can't change until the prompt is a layout again."
      : "The prompt isn't a layout any more. The boxes can't change until it is one again."
  }

  /// Adds a box in the middle of the frame and picks it.
  func addLayoutItem() {
    guard let format = layoutFormat, var layout, !layoutPromptIsNotLayout else { return }
    let kind = format.kinds[0]
    let item = LayoutPrompt.Item(
      name: layout.newName(for: kind), kind: kind, rect: CGRect(x: 0.3, y: 0.3, width: 0.4, height: 0.4))
    layout.items.append(item)
    self.layout = layout
    selectedLayoutItem = item.id
  }

  /// Closes the Layout editor. The prompt keeps the layout it wrote.
  func closeLayout() {
    layout = nil
    selectedLayoutItem = nil
    layoutPromptIsNotLayout = false
    promptHeldLayout = false
  }

  private func writeLayout() {
    guard let layout, let format = layoutFormat, !layoutPromptIsNotLayout else { return }
    let size = layoutSize
    writingLayout = true
    prompt = layout.prompt(format, width: size.width, height: size.height)
    writingLayout = false
    promptHeldLayout = true
  }

  /// A prompt typed, pasted or brought back (Reuse, the recent prompts) while the editor is open
  /// (`LayoutPrompt.change`): a layout replaces the boxes; text that isn't one stops box edits
  /// until the prompt is a layout again, except the caption a new layout started from.
  private func readLayout() {
    guard let layout, let format = layoutFormat else { return }
    let size = layoutSize
    switch LayoutPrompt.change(
      to: prompt, format: format, width: size.width, height: size.height, from: layout, promptHeldLayout: promptHeldLayout)
    {
    case .boxes(let read):
      layoutPromptIsNotLayout = false
      promptHeldLayout = true
      writingLayout = true
      self.layout = read
      writingLayout = false
      if let selectedLayoutItem, !read.items.contains(where: { $0.id == selectedLayoutItem }) {
        self.selectedLayoutItem = nil
      }
    case .notLayout:
      layoutPromptIsNotLayout = true
    case .ignored:
      break
    }
  }

  var traits: ModelTraits {
    var traits = ModelTraits(
      selectedModelInfo, sampler: settings?.sampler,
      teaCache: settings.map { $0.teaCache && $0.teaCacheThreshold > 0 } ?? false)
    traits.isRef2VA = videoModel?.takesReferences == true
    if let file = selectedModel, Ideogram46.isIdeogram46(file) {
      traits.isListedIdeogram46 = true
      traits.scheduler = settings?.scheduler ?? .samplerDefault
    }
    return traits
  }

  /// Why Keep Unchanged Pixels wouldn't run on Generate (`Snapback.skip`), from the mode, the
  /// canvas and its mask as the run would send them; nil when it would. Only its inspector row
  /// reads it (`SettingDescriptor.screenNote`).
  var keepUnchangedPixelsSkip: Snapback.Skip? {
    guard let file = selectedModel, let settings else { return .notEditing }
    return Snapback.skip(
      model: file, loras: settings.loras.compactMap(\.file), strength: settings.strength, upscaler: settings.upscaler,
      sendsCanvas: sendsCanvas, masksCanvas: canvasMasksFrame)
  }

  /// Whether Generate would send the canvas: Edit, with an image (not a clip) on the canvas.
  var sendsCanvas: Bool { effectiveCanvasMode == .edit && canvasClip == nil && canvasSource != nil }

  /// Whether the canvas Generate would send has a mask (as `screenRequest` sends one) or
  /// transparent pixels in its frame: where the image doesn't reach (moved or zoomed out), or its
  /// own, where it lies in the frame. What the engine inpaints. Rasterizing the mask or the frame
  /// is left to `readFrame`, off the main actor once the canvas has stopped moving, with the last
  /// answer standing meanwhile; its mask answer is `screenFrameHasPaint`'s, which the run asks.
  private var canvasMasksFrame: Bool {
    guard let source = canvasSource, let settings else { return false }
    let frame = CGSize(width: settings.width, height: settings.height)
    let placement = CanvasPlacement(
      sourceSize: CGSize(width: source.image.width, height: source.image.height), frameSize: frame, scale: source.scale,
      offset: source.offset)
    if !placement.imageRect.contains(CGRect(origin: .zero, size: frame)) { return true }
    let paint = runTargetTakesMasks ? screenFramePaintInput : nil
    let paintKnown = paint.flatMap { paint in frameMaskCache.flatMap { $0.key == paint.key ? $0.hasPaint : nil } }
    if paintKnown == true { return true }
    let transparency = imageHasTransparency(source.image)
      ? FrameRead.Transparency(image: source.image, placement: placement, detail: source.detail) : nil
    if paint == nil || paintKnown == false, transparency == nil { return false }
    let key = "\(paint?.key ?? "") | \(transparency?.key ?? "")"
    if let known = frameRead, known.key == key { return known.masked }
    if frameReadWanted?.key != key, frameReading != key {
      frameReadWanted = FrameRead(key: key, paint: paintKnown == nil ? paint : nil, transparency: transparency)
      if frameReadTask == nil { frameReadTask = Task { await readFrame() } }
    }
    return frameRead?.masked ?? false
  }

  /// The frame `canvasMasksFrame` asks about: the mask to rasterize, when `screenFrameHasPaint`
  /// hasn't, and the frame to read for transparency, for an image that has some.
  private nonisolated struct FrameRead: @unchecked Sendable {
    var key: String
    var paint: FramePaintInput?
    var transparency: Transparency?

    nonisolated struct Transparency {
      var image: CGImage
      var placement: CanvasPlacement
      var detail: [Project.DetailLayer]
      var key: String {
        "\(ObjectIdentifier(image)) \(placement.imageRect) \(placement.frameSize) "
          + detail.map { "\(ObjectIdentifier($0.image)) \($0.rect)" }.joined(separator: " ")
      }
    }

    /// Whether the mask paints the frame, if asked, and whether the frame has transparent pixels.
    func read() -> (hasPaint: Bool?, masked: Bool) {
      let hasPaint = paint?.hasPaint()
      if hasPaint == true { return (true, true) }
      let transparent = transparency.map {
        CanvasState.render($0.image, placement: $0.placement, detail: $0.detail).flatMap(Snapback.rgb8).map { !$0.isOpaque } ?? false
      }
      return (hasPaint, transparent ?? false)
    }
  }

  /// `canvasMasksFrame`'s last answer, by its key.
  private var frameRead: (key: String, masked: Bool)?
  /// The latest frame asked about and the one being read. They hold the image only until it's read.
  @ObservationIgnored private var frameReadWanted: FrameRead?
  @ObservationIgnored private var frameReading: String?
  @ObservationIgnored private var frameReadTask: Task<Void, Never>?

  /// Reads the latest frame asked about once none newer has been for 150 ms, as a pan or a drag
  /// on the canvas asks for a frame at each step.
  private func readFrame() async {
    while let wanted = frameReadWanted {
      try? await Task.sleep(for: .milliseconds(150))
      guard frameReadWanted?.key == wanted.key else { continue }
      frameReadWanted = nil
      frameReading = wanted.key
      let answer = await Self.read(wanted)
      if let paint = wanted.paint, let hasPaint = answer.hasPaint { frameMaskCache = (paint.key, hasPaint) }
      frameRead = (wanted.key, answer.masked)
    }
    frameReading = nil
    frameReadTask = nil
  }

  @concurrent private nonisolated static func read(_ frame: FrameRead) async -> (hasPaint: Bool?, masked: Bool) {
    frame.read()
  }

  /// The last image read for it (`imageHasTransparency`) and whether it has transparent pixels,
  /// held so another image can't be taken for it; replaced by the next one asked about.
  private var imageTransparency: (image: CGImage, transparent: Bool)?
  @ObservationIgnored private var imageTransparencyReading: CGImage?

  /// Whether `image` has pixels that aren't opaque, as a run reads them (`Snapback.rgb8`). An image
  /// without alpha has none; one with alpha is read once, off the main actor, and counts as opaque
  /// until it has been.
  private func imageHasTransparency(_ image: CGImage) -> Bool {
    switch image.alphaInfo {
    case .none, .noneSkipFirst, .noneSkipLast: return false
    default: break
    }
    if let known = imageTransparency, known.image === image { return known.transparent }
    if imageTransparencyReading !== image {
      imageTransparencyReading = image
      Task {
        let transparent = await Self.isTransparent(image)
        if imageTransparencyReading === image {
          imageTransparency = (image, transparent)
          imageTransparencyReading = nil
        }
      }
    }
    return false
  }

  @concurrent private nonisolated static func isTransparent(_ image: CGImage) async -> Bool {
    Snapback.rgb8(image).map { !$0.isOpaque } ?? false
  }

  /// Whether the model (or one of its LoRAs) reads the canvas and moodboard as reference images:
  /// edit models, the FLUX.2 family and Qwen Image 2.1. ModelZoo knows a community model once its
  /// pipeline has loaded.
  var usesReferences: Bool {
    guard let file = selectedModel else { return false }
    if RemoteModelTraits.version(of: file) == .qwenImage2_1 { return true }
    let modifiers =
      [RemoteModelTraits.modifier(of: file)]
        + (settings?.loras ?? []).compactMap(\.file).map(RemoteModelTraits.modifier(ofLoRA:))
    return modifiers.contains {
      switch $0 {
      case .kontext, .kontextKv, .qwenimageEditPlus, .qwenimageEdit2511, .fl2va, .ref2va: true
      default: false
      }
    }
  }

  /// Whether Edit means anything: the model reads the canvas as a reference, Strength is below
  /// 100% so any model starts from it, or a mask is painted (inpainting regenerates it at any
  /// Strength, as in Draw Things).
  var canEdit: Bool {
    usesReferences || videoModel?.needsImage == true || (settings?.strength ?? 1) < 1
      || (videoModel == nil && activeMask?.mayHavePaint == true)
  }
  /// The mode runs use: Generate while Edit means nothing, keeping the chosen mode for when it does.
  /// A model that only animates an image (LongCat, Stable Video) has no Generate to fall back to.
  var effectiveCanvasMode: CanvasMode {
    if videoModel?.needsImage == true { return .edit }
    return canEdit ? canvasMode : .generate
  }

  /// Zooms the canvas so `image` covers the frame (`CanvasState.zoomToFill`). The canvas updates
  /// its fit and fill scales only once it lays out a new image, so they're worked out here the way
  /// it does, from the frame (the output size) and the image.
  func zoomCanvasToFill(_ image: CGImage) {
    let frame = settings.flatMap { $0.width > 0 && $0.height > 0 ? CGSize(width: $0.width, height: $0.height) : nil }
      ?? CGSize(width: image.width, height: image.height)
    let across = frame.width / Double(image.width), down = frame.height / Double(image.height)
    canvas.fitScale = min(across, down)
    canvas.fillScale = max(across, down)
    canvas.zoomToFill()
  }

  /// Puts an image from outside the project on the canvas, fitted to the frame (or covering it,
  /// `filling`), and switches to Edit so the next run starts from it. Settings it carries
  /// (`metadata`) can then be loaded.
  ///
  /// The image goes into History at once as an Imported entry, with the moodboard, and becomes the
  /// canvas's step once it's written (`adoptImport`): masks are kept with it, and a run from it
  /// follows it.
  ///
  /// `sketch` marks the entry as New Sketch's (`HistoryItem.isSketch`): what's drawn on it then
  /// keeps updating that entry (`sketchPaintDidChange`).
  func setCanvasImage(_ newImage: CGImage, metadata: ImageMetadata.Embedded? = nil, filling: Bool = false, sketch: Bool = false) {
    // A moodboard change made with the canvas before goes in first.
    recordMoodboardChange()
    stopFollowingRun()
    imageStep = nil
    lastSavedTensorId = nil
    image = newImage
    canvasIsImported = true
    importedSettings = metadata.flatMap(ImageMetadata.settings(from:)).map { (newImage, $0) }
    if importedSettings != nil {
      statusNote = "This image carries its generation settings: Load Settings from Image applies them."
    }
    if filling {
      zoomCanvasToFill(newImage)
    } else {
      canvas.zoomToFit()
    }
    canvasMode = .edit
    // A new step of its own, even for an image brought in before.
    adoptedImport = nil
    if var input = entryInput(.imported) {
      input.canvas = .image(newImage)
      input.canvasImage = newImage
      input.mask = nil
      input.sketch = sketch
      recordEntry(input) { [weak self] item in self?.adoptImport(newImage, item) }
    }
  }

  /// Empties the canvas (Generate mode then has nothing to show it with), recorded in History as a
  /// Cleared entry.
  func clearCanvas() {
    recordMoodboardChange()
    stopFollowingRun()
    imageStep = nil
    lastSavedTensorId = nil
    image = nil
    canvasIsImported = false
    canvas.zoomToFit()
    if let input = entryInput(.cleared) { recordEntry(input) }
  }

  /// History items Create's strip or canvas asked to delete, while History's confirmation is up
  /// (`HistoryDeleteConfirmation`).
  var pendingHistoryDelete: [HistoryItem]?

  /// Deletes History items: the steps (`HistoryStore.delete`, one transaction per clip), then their
  /// clips come off the timelines. History's Delete and Create's both come here. When the canvas
  /// showed one of them it moves to the step History then
  /// selects: the one now current (a deleted current step hands over to its parent), else the
  /// newest. The canvas's clip player is unloaded first when it holds a deleted clip, so none of its
  /// frames stays up or is read from a step that's gone.
  func deleteHistoryItems(_ items: [HistoryItem]) async throws {
    let deleted = Set(items.flatMap { [$0.tensorId] + ($0.clip?.frames ?? []) })
    let canvasShowedOne = !imageIsPreview && imageStep.map { $0.project == history.project.name && deleted.contains($0.tensorId) } == true
    if let loaded = canvasPlayback.loadedTensorId, deleted.contains(loaded) { canvasPlayback.reset() }
    defer { if canvasShowedOne { showAfterDelete() } }
    try await history.delete(items)
    timelines.removeClips(Set(items.filter(\.isVideo).map(\.tensorId)))
  }

  /// Puts the step History selects after a delete on the canvas (see `deleteHistoryItems`), or
  /// empties the canvas when the project has none left. Nothing is recorded: the step is already
  /// in the project, and an empty canvas here isn't a Clear the user made.
  private func showAfterDelete() {
    guard let next = history.currentItem ?? history.items.first else {
      stopFollowingRun()
      imageStep = nil
      lastSavedTensorId = nil
      image = nil
      canvasIsImported = false
      canvas.zoomToFit()
      return
    }
    if next.isEntry { restore(entry: next) } else { show(next) }
  }

  /// Sets the output size to the canvas image's, in whole 64-pixel units.
  func matchSizeToImage(undoManager: UndoManager?) {
    guard let image, let descriptor = SettingsRegistry.byID["size"] else { return }
    func units(_ value: Int) -> Int { max(Int((Double(value) / 64).rounded()), 1) * 64 }
    set(
      descriptor,
      to: .object(["width": .number(Double(units(image.width))), "height": .number(Double(units(image.height)))]),
      undoManager: undoManager)
    canvas.zoomToFit()
  }

  /// The canvas image goes on the moodboard as it looks with its paint: the colours baked in,
  /// unfaded, even while Hide Mask and Paint hides them (a sketch's strokes are the picture).
  /// A run's preview has no paint of its own.
  func addCanvasToMoodboard() {
    guard let image else { return }
    moodboard.add(Self.moodboardImage(image, paint: canvasShowsImage ? canvasPaint : nil))
  }

  /// The sketch on the canvas (New Sketch's entry, `HistoryItem.isSketch`), not under a preview.
  var canvasSketchItem: HistoryItem? {
    guard !imageIsPreview, let imageStep, imageStep.project == history.project.name else { return nil }
    return history.item(tensorId: imageStep.tensorId).flatMap { $0.isSketch ? $0 : nil }
  }

  /// Whether the canvas shows a sketch.
  var canvasIsSketch: Bool { canvasSketchItem != nil }

  /// The canvas image as it leaves the canvas (Copy Image, Save Image…, Save to Photos, Share,
  /// Open in Edit, Upscale…): a sketch with its strokes baked in, unfaded and hidden or not, as
  /// History shows it; any other image as it is, its paint being only a run's input.
  var canvasExportImage: CGImage? {
    guard let image else { return nil }
    guard canvasIsSketch, canvasShowsImage, let paint = canvasPaint, paint.mayHaveColor else { return image }
    return bakedCanvas(image, paint: paint) ?? image
  }

  /// Share's export of the canvas image `image`: a sketch's strokes are baked in only when it's
  /// shared (the menu that offers it is built again after every stroke), else as
  /// `HistoryStore.canvasShare` has it.
  func canvasShare(_ image: CGImage) -> PNGExport {
    guard canvasIsSketch, canvasShowsImage, let paint = canvasPaint, paint.mayHaveColor else {
      return history.canvasShare(image: image, item: imageItem)
    }
    return PNGExport(id: 0, name: history.project.name) {
      guard let png = ImageTensor.png(Self.moodboardImage(image, paint: paint)) else { throw ProjectError.badImage }
      return png
    }
  }

  /// `image` with `paint` baked in (`CanvasPaint.baked`, no fade), or `image` itself without paint.
  nonisolated static func moodboardImage(_ image: CGImage, paint: CanvasPaint?) -> CGImage {
    guard let paint, paint.mayHaveColor else { return image }
    return paint.baked(onto: image) ?? image
  }

  func pasteImage() {
    if let data = Clipboard.imageData, let image = ImageLoader.image(from: data) {
      setCanvasImage(image, metadata: ImageMetadata.embedded(in: data), filling: true)
    } else if let url = Clipboard.fileURL, let image = ImageLoader.image(at: url) {
      setCanvasImage(image, metadata: ImageMetadata.embedded(at: url), filling: true)
    }
  }

  /// How many audio files the moodboard's Paste takes (`PastedMedia.load`): one for the Audio box,
  /// or for H3 Ref2VA as many as it takes in all (`Ref2VAReferences.maximumAudioFiles`), the box's
  /// and moodboard entries.
  var pastedAudioLimit: Int { takesBoardMedia ? Ref2VAReferences.maximumAudioFiles : 1 }

  /// What the moodboard's Paste brought (`MoodboardPasteButton`): the images join the board in
  /// clipboard order, and the first audio replaces the Audio box's, when the model takes audio,
  /// as dropping a file there does. For H3 Ref2VA the first audio fills the Audio box only when
  /// it's empty, and the rest (all of them, with a file in the box) become moodboard audio entries,
  /// up to `pastedAudioLimit`. Like a drop it isn't undoable; the board's change is recorded in
  /// History as one Moodboard entry (`recordMoodboardChange`). The audio copies are removed.
  func pasteIntoMoodboard(_ batch: PastedMedia.Batch) async {
    defer { PastedMedia.removeCopies(batch.media) }
    var images = 0
    var audioFiles: [(url: URL, name: String)] = []
    for media in batch.media {
      switch media {
      case .image(let image):
        moodboard.add(image.image, full: image.full)
        images += 1
      case .audio(let url, let name):
        audioFiles.append((url, name))
      }
    }
    var notes: [String] = []
    var problems: [String] = []
    var audioLeftOut = batch.audioLeftOut
    var audioUsed = false
    if let first = audioFiles.first {
      // The model may have changed since the clipboard was read.
      if takesBoardMedia {
        // H3 Ref2VA takes `maximumAudioFiles` in all, the Audio box's and the board's: only as many
        // as are left are added.
        let onBoard = moodboard.items.filter { if case .audio = $0.kind { true } else { false } }.count
        var room = max(Ref2VAReferences.maximumAudioFiles - onBoard - (audio.url != nil ? 1 : 0), 0)
        var files = audioFiles
        if audio.url == nil, room > 0 {
          do {
            try audio.set(first.url, name: first.name)
            audioUsed = true
          } catch {
            problems.append("Couldn't use the audio: \(error.localizedDescription)")
          }
          files.removeFirst()
          room -= 1
        }
        let added = await addAudioToMoodboard(files.prefix(room).map { ($0.url, $0.name) })
        if added > 0 { audioUsed = true }
        let left = files.count - min(files.count, room) + batch.moreAudio
        if left > 0 {
          notes.append(
            "Left out \(left) audio file\(left == 1 ? "" : "s"): MiniMax H3 Ref2VA takes \(Ref2VAReferences.maximumAudioFiles) in all, the Audio box's and the moodboard's.")
        }
      } else if videoModel?.takesAudio == true {
        do {
          try audio.set(first.url, name: first.name)
          audioUsed = true
          let count = audioFiles.count + batch.moreAudio
          if count > 1 { notes.append("Used the first of \(count) audio files.") }
        } catch {
          problems.append("Couldn't use the audio: \(error.localizedDescription)")
        }
      } else {
        audioLeftOut += audioFiles.count + batch.moreAudio
      }
    }
    if batch.failed > 0 {
      problems.append(
        batch.failed == 1 ? "Couldn't add one item on the clipboard." : "Couldn't add \(batch.failed) items on the clipboard.")
    }
    if audioLeftOut > 0 { notes.append("Left out the audio: this model doesn't take any.") }
    if images == 0, !audioUsed {
      errorMessage =
        (problems + notes).first
          ?? "There are no images\(videoModel?.takesAudio == true ? " or audio" : "") on the clipboard to add to the moodboard."
      return
    }
    if !problems.isEmpty { errorMessage = problems.joined(separator: " ") }
    if !notes.isEmpty { statusNote = notes.joined(separator: " ") }
  }

  /// Why the moodboard won't take a clip or an audio file: only MiniMax H3 Ref2VA uses them.
  static let boardMediaNote = "Videos and audio files on the moodboard are references for MiniMax H3 Ref2VA. Choose it to add them."

  /// Adds the History clip `tensorId` of `project` to the moodboard as a link (a drag from History
  /// or the Recent strip): H3 Ref2VA's next reference video, read from the project when a run
  /// starts. Only a clip of the open project: a run reads its references from its own project.
  /// Returns the new entry's id.
  @discardableResult
  func addClipToMoodboard(project: String, tensorId: Int64) async -> MoodboardItem.ID? {
    guard takesBoardMedia else {
      statusNote = Self.boardMediaNote
      return nil
    }
    guard project == history.project.name, let item = history.item(tensorId: tensorId), item.isVideo else {
      errorMessage = "Only a video of this project can go on the moodboard."
      return nil
    }
    guard let thumbnail = await history.image(for: item), project == history.project.name else {
      errorMessage = "Couldn't read the video's first frame."
      return nil
    }
    return moodboard.addClip(project: project, tensorId: tensorId, thumbnail: thumbnail)
  }

  /// Audio files picked or dropped for the moodboard (H3 Ref2VA's audio references), each copied
  /// in as it's added, in order. One too long for the board is left out with a note
  /// (`Moodboard.AudioFailure`); one that won't read, with an error. Returns how many were added.
  @discardableResult
  func addAudioToMoodboard(_ files: [(url: URL, name: String?)]) async -> Int {
    guard takesBoardMedia else {
      statusNote = Self.boardMediaNote
      return 0
    }
    var added = 0
    var notes: [String] = []
    var problems: [String] = []
    for file in files {
      do {
        try await moodboard.addAudio(file.url, name: file.name)
        added += 1
      } catch let failure as Moodboard.AudioFailure {
        notes.append(failure.localizedDescription)
      } catch {
        problems.append("Couldn't add \(file.name ?? file.url.lastPathComponent): \(error.localizedDescription)")
      }
    }
    if !problems.isEmpty { errorMessage = problems.joined(separator: " ") }
    if !notes.isEmpty { statusNote = notes.joined(separator: " ") }
    return added
  }

  /// `addAudioToMoodboard` for files picked in an Open panel, under their own names.
  func addAudioToMoodboard(_ urls: [URL]) async {
    await addAudioToMoodboard(urls.map { ($0, nil) })
  }

  /// Videos for the moodboard (Add Videos…, a drop): each is brought into the project first, as a
  /// video dropped on the canvas is (`HistoryStore.importVideo`), and the moodboard links to it,
  /// a reference read from the project when a run starts. The canvas and the step the next run
  /// follows stay as they were. `moving` files are the app's own copies (a drop's), moved in.
  /// In the background with a note in the status bar; another import or project stops it, but a
  /// video already in the project still joins the board, and one stopped before is said. A rename
  /// meanwhile is followed (`projectRenames`).
  ///
  /// `anchor`, when given, is where each video goes among what came with it (a drop's images and
  /// audio, which go on at once, and its other videos: `Moodboard.Anchor`), so the board, and its
  /// labels, keep the drop's order; nil puts it at the end.
  func importVideosToMoodboard(_ files: [(url: URL, name: String, moving: Bool, anchor: Moodboard.Anchor?)]) {
    guard !files.isEmpty else { return }
    guard takesBoardMedia else {
      for file in files where file.moving { try? FileManager.default.removeItem(at: file.url) }
      statusNote = Self.boardMediaNote
      return
    }
    cancelVideoImport()
    statusNote = Self.importingVideoNote
    let history = history
    let projectName = history.project.name
    let renamesBefore = projectRenames.count
    let anchors = files.map { $0.anchor ?? .after(nil) }
    let id = UUID()
    let task = Task { [weak self] in
      defer { for file in files where file.moving { try? FileManager.default.removeItem(at: file.url) } }
      var failures: [String] = []
      var added: [MoodboardItem.ID?] = []
      var stopped = 0
      for (index, file) in files.enumerated() {
        guard !Task.isCancelled else {
          stopped = files.count - index
          break
        }
        let item: HistoryItem
        do {
          let current = history.currentTensorId
          item = try await history.importVideo(file.url, name: file.name, moving: file.moving, after: current)
          // A reference, not where the next run starts: the step it follows stays.
          if let current, history.currentTensorId == item.tensorId { history.setCurrent(tensorId: current, exact: true) }
        } catch {
          if Task.isCancelled {
            stopped = files.count - index
            break
          }
          failures.append("\(file.name): \(error.localizedDescription)")
          added.append(nil)
          continue
        }
        // In the project now: it joins the board even if the import was stopped meanwhile, under
        // the project's name now (a rename since is followed).
        guard let self else { return }
        let name = Self.following(projectName, renames: self.projectRenames.dropFirst(renamesBefore))
        // Another project is open now: the rest aren't brought in, and that's said.
        guard history.project.name == name else {
          stopped = files.count - index
          break
        }
        guard let thumbnail = await history.image(for: item) else {
          failures.append("\(file.name): its first frame didn't read")
          added.append(nil)
          continue
        }
        let at = file.anchor.map { _ in
          Moodboard.insertionIndex(for: anchors[index], board: self.moodboard.items.map(\.id), videos: added, anchors: anchors)
        }
        added.append(self.moodboard.addClip(project: name, tensorId: item.tensorId, thumbnail: thumbnail, at: at))
      }
      guard let self else { return }
      if self.videoImport?.id == id {
        self.videoImport = nil
        self.finishVideoImport()
      }
      if !failures.isEmpty { self.errorMessage = "Couldn't bring in \(failures.joined(separator: "; "))." }
      // Stopped by another project or import: the videos it didn't get to are said, not dropped unseen.
      if stopped > 0 {
        self.statusNote = stopped == 1
          ? "A video for the moodboard wasn't brought in: the import stopped. Add it again."
          : "\(stopped) videos for the moodboard weren't brought in: the import stopped. Add them again."
      }
    }
    videoImport = (id, task)
  }

  /// The renames made since a task began, in order (`projectRenamed`), so one that outlasts a
  /// rename (a video import, an undo step) names the project as it's called now.
  @ObservationIgnored private(set) var projectRenames: [(old: String, new: String)] = []

  /// `name` after `renames`, in order.
  nonisolated static func following(_ name: String, renames: some Sequence<(old: String, new: String)>) -> String {
    var name = name
    for rename in renames where rename.old == name { name = rename.new }
    return name
  }

  /// Images chosen in the Open panel: one for the canvas, any number for the moodboard.
  func importImages(_ urls: [URL], into target: ImageImportTarget) {
    for url in urls {
      let access = url.startAccessingSecurityScopedResource()
      defer { if access { url.stopAccessingSecurityScopedResource() } }
      if target == .moodboard {
        guard let data = try? Data(contentsOf: url), let image = ImageLoader.image(from: data) else { continue }
        moodboard.add(image, full: FullPicture(image, source: data))
      } else {
        guard let image = ImageLoader.image(at: url) else { continue }
        setCanvasImage(image, metadata: ImageMetadata.embedded(at: url), filling: true)
      }
    }
  }

  /// Brings a video into the project (`HistoryStore.importVideo`, which keeps it as a file beside
  /// the project), in the background with a note in the status bar. Once in, it's the current
  /// step and plays on the canvas; with H3 Ref2VA it's the reference video, in Edit. A newer
  /// import, or another project, stops one still copying. `moving` moves the app's own copy (a
  /// drop's, a photo's) in rather than copying it again.
  func importVideo(_ url: URL, name: String, moving: Bool = false) {
    cancelVideoImport()
    statusNote = Self.importingVideoNote
    let history = history
    let id = UUID()
    let task = Task { [weak self] in
      defer { if moving { try? FileManager.default.removeItem(at: url) } }
      do {
        let item = try await history.importVideo(url, name: name, moving: moving, after: history.currentTensorId)
        guard let self, !Task.isCancelled, self.videoImport?.id == id else { return }
        self.videoImport = nil
        self.finishVideoImport()
        self.show(item)
        if self.videoModel?.takesReferences == true { self.canvasMode = .edit }
      } catch {
        // Stopped by a newer import or another project: that one's note stays.
        guard let self, !Task.isCancelled, self.videoImport?.id == id else { return }
        self.videoImport = nil
        self.finishVideoImport()
        self.errorMessage = "Couldn't bring in the video: \(error.localizedDescription)"
      }
    }
    videoImport = (id, task)
  }

  /// Stops a video still being copied in; it leaves nothing in the project.
  func cancelVideoImport() {
    videoImport?.task.cancel()
    videoImport = nil
    finishVideoImport()
  }

  private func finishVideoImport() {
    if statusNote == Self.importingVideoNote { statusNote = nil }
  }

  /// Waits for the video being copied in, for scripted checks.
  func videoImportFinished() async {
    await videoImport?.task.value
  }

  /// A video picked in the Open panel.
  func importVideos(_ urls: [URL]) {
    guard let url = urls.first else { return }
    importVideo(url, name: url.deletingPathExtension().lastPathComponent)
  }

  /// Images picked from the photo library: one for the canvas, any number for the moodboard.
  func importPhotos(_ photos: [Data], failed: Int, into target: ImageImportTarget) {
    var failed = failed
    for data in photos {
      guard let image = ImageLoader.image(from: data) else {
        failed += 1
        continue
      }
      if target == .moodboard {
        moodboard.add(image, full: FullPicture(image, source: data))
      } else {
        setCanvasImage(image, metadata: ImageMetadata.embedded(in: data), filling: true)
      }
    }
    if failed > 0 { errorMessage = "Couldn't load \(failed == 1 ? "the photo" : "\(failed) photos")." }
  }

  /// The generation settings behind the canvas image: those an imported image carries, while it's
  /// the image they came with, else its History step's sidecar (an image made here), so Load
  /// Settings from Image can bring them back after the inspector changed. A video frame on the
  /// canvas (`useFrame`, any frame) has the video's settings, from the clip's item, which History
  /// lists by its first frame. Nil for a playing clip, whose settings `loadSettings(of:)` loads.
  var canvasImageSettings: ImageMetadata.Settings? {
    if let importedSettings, importedSettings.image === image { return importedSettings.settings }
    if canvasClip == nil, let sidecar = (imageItem ?? canvasFrameClip)?.sidecar, !sidecar.configuration.isEmpty {
      return ImageMetadata.settings(from: sidecar)
    }
    return nil
  }

  /// How the canvas image was made, when that's known: its History step, or the settings an
  /// imported image carries. Kept with a style thumbnail taken from the canvas.
  var canvasThumbnailSource: ThumbnailSource? {
    if let sidecar = imageItem?.sidecar {
      return ThumbnailSource(
        prompt: sidecar.prompt, negativePrompt: sidecar.negativePrompt, model: sidecar.model,
        seed: sidecar.seed, settings: sidecar.configuration)
    }
    return canvasImageSettings.map(ThumbnailSource.init)
  }

  /// Opens a style thumbnail: its image on the canvas, and its model, settings, seed and prompts
  /// (with its style and tag text, when one of the styles wrote the prompt). Generate or Edit
  /// stays as it was.
  func openThumbnail(_ image: CGImage, source: ThumbnailSource, undoManager: UndoManager?) {
    let mode = canvasMode
    setCanvasImage(image, filling: true)
    canvasMode = mode
    importedSettings = (image, source.metadata)
    loadCanvasImageSettings(undoManager: undoManager)
  }

  /// Loads the prompts, model, seed and settings the canvas image carries: every setting it
  /// carries on top of the model's defaults (and its default preset), after switching to its model
  /// when that's downloaded. The Random checkbox stays as it is.
  func loadCanvasImageSettings(undoManager: UndoManager?) {
    guard let loaded = canvasImageSettings else { return }
    load(loaded, actionName: "Load Settings from Image", undoManager: undoManager)
  }

  /// Whether Load Settings from Video can load the clip `item`'s settings: during a run too (jobs
  /// hold their own copy of what they take), and without its model. Not while a Generate press
  /// waits for its entries or a save: that run is still to take the screen.
  func canLoadSettings(of item: HistoryItem) -> Bool {
    item.carriesSettings && !waitsForEntries && !waitsForSave
  }

  /// Loads the clip `item`'s prompts, model, seed and settings as `loadCanvasImageSettings` does,
  /// and as Use Settings does its moodboard and audio, leaving the canvas and the run it follows
  /// as they are.
  ///
  /// Generate waits for the moodboard and audio (`queueGeneration`): reading them can take as long
  /// as a run's save, and the settings are there at once.
  func loadSettings(of item: HistoryItem, undoManager: UndoManager?) {
    guard canLoadSettings(of: item) else { return }
    // As it's placed now: a save since the menu was drawn may have renumbered it.
    let item = history.item(tensorId: item.tensorId) ?? item
    recordMoodboardChange()
    restoreCount += 1
    load(ImageMetadata.settings(from: item.sidecar), actionName: "Load Settings from Video", undoManager: undoManager)
    bringBackMoodboard(of: item, fromInputEntry: true, recording: true, awaited: true, note: statusNote)
  }

  /// Load Settings for what the canvas shows, the clip it plays or its image (⌥⌘L).
  var canLoadCanvasSettings: Bool {
    if let canvasClip { return canLoadSettings(of: canvasClip) }
    return canvasImageSettings != nil
  }

  func loadCanvasSettings(undoManager: UndoManager?) {
    if let canvasClip {
      loadSettings(of: canvasClip, undoManager: undoManager)
    } else {
      loadCanvasImageSettings(undoManager: undoManager)
    }
  }

  private func load(_ loaded: ImageMetadata.Settings, actionName: String, undoManager: UndoManager?) {
    restorePrompts(loaded.prompt, loaded.negativePrompt, settings: loaded.pasted.dump, model: loaded.pasted.model)
    errorMessage = nil
    statusNote = nil
    applyOnDefaults(loaded.pasted, actionName: actionName, undoManager: undoManager)
    if let file = loaded.pasted.model, !availableModels.contains(where: { $0.file == file }) {
      statusNote = "\(file) isn't downloaded, so its settings apply to the current model."
    }
  }

  private(set) var modelFiles: [String] = []
  /// Whether `modelFiles` has been read: at launch it's empty for a while.
  private(set) var hasModelFiles = false

  var settingContext: SettingContext {
    SettingContext(
      models: availableModels, files: availableFiles, modelName: selectedModelInfo?.name,
      vae: vaeOffer.flatMap { $0.model == selectedModel && $0.target == runTarget ? $0.offer : nil })
  }

  /// The VAE files the selected model can use where it runs (`VAEChoices.offer`).
  struct VAEOffer {
    var model: String
    var target: JobTarget
    var offer: VAEChoices.Offer
  }

  /// The selected model's VAE choices, once looked for: reading the files' tensor tables may take
  /// a moment on an external drive, so it's done off the main actor.
  private(set) var vaeOffer: VAEOffer?
  @ObservationIgnored private var vaeOfferTask: Task<Void, Never>?

  /// Looks again for the VAE files the selected model can use, after the model, Run on or the
  /// models folders' files change.
  func refreshVAEOffer() {
    vaeOfferTask?.cancel()
    guard let model = selectedModel else {
      vaeOffer = nil
      return
    }
    let target = runTarget
    guard target == .local else {
      vaeOffer = serverCatalog.map {
        VAEOffer(
          model: model, target: target,
          offer: VAEChoices.offer(for: model, serverOffers: $0.vaes, serverName: runTargetServerName ?? "This server"))
      }
      return
    }
    let files = modelFiles
    let families = VAEFamilies.current()
    vaeOfferTask = Task {
      let offer = await Self.vaeOffer(for: model, files: files, families: families)
      guard !Task.isCancelled, selectedModel == model, runTarget == target else { return }
      vaeOffer = VAEOffer(model: model, target: target, offer: offer)
    }
  }

  @concurrent private nonisolated static func vaeOffer(
    for model: String, files: [String], families: VAEFamilies
  ) async -> VAEChoices.Offer {
    VAEChoices.offer(for: model, folderFiles: files, families: families)
  }

  /// What the VAE setting becomes when the settings of `previous` carry over to `model`: kept
  /// within one VAE architecture (`VAEChoices.afterModelSwitch`), otherwise `recommended`'s (Model
  /// Default, unless the model's Default preset picks one). On a server the models' kinds come
  /// from its catalog (`RemoteModelTraits`), and their own VAE files from its `vaes`.
  private func vaeAfterModelSwitch(_ current: String?, from previous: String?, to model: String, recommended: String?) -> String? {
    guard previous != model else { return current }
    guard let previous else { return recommended }
    let families = VAEFamilies.current()
    let architecture = { (file: String) in
      families.architecture(of: RemoteModelTraits.version(of: file), modifier: RemoteModelTraits.modifier(of: file))
    }
    let toDefault = runTarget == .local
      ? VAEChoices.modelDefault(of: model) : serverCatalog?.vaes?.first { $0.models.contains(model) }?.modelDefault
    return VAEChoices.afterModelSwitch(
      current, from: architecture(previous), to: architecture(model), toDefault: toDefault, recommended: recommended)
  }

  /// The file a refiner/upscaler checkbox turns on: the one last picked if still offered, else the
  /// first offered.
  func enableFile(for descriptor: SettingDescriptor) -> String? {
    guard case .file(let source) = descriptor.control else { return nil }
    let files = source(settingContext).compactMap { option -> String? in
      if case .string(let file) = option.value { return file }
      return nil
    }
    let last = RunDefaults.store.string(forKey: "lastFile." + descriptor.id)
    return files.first { $0 == last } ?? files.first
  }

  init(history: HistoryStore) {
    self.history = history
    timelines = TimelineStore(history: history)
    defer {
      moodboard.reportFailure = { [weak self] in self?.errorMessage = $0 }
      moodboard.onChange = { [weak self] in self?.moodboardDidChange() }
      history.willSwitchProject = { [weak self] in
        // A video still being copied in belongs to the project it was brought into.
        self?.cancelVideoImport()
        // A run's preview is the project going's: the canvas shows what was beneath it again.
        // It's still followed, so its previews come back if that project opens again.
        self?.uncoverCanvas()
        await self?.flushEntries()
      }
      history.didLeaveProject = { [weak self] in _ = self?.beginMoodboardRestore() }
      history.isIdle = { [weak self] in self?.queue.isEmpty ?? true }
      history.whileNotSaving = { [weak self] work in
        guard let self else { return try await work() }
        try await oneSaveAtATime(work)
      }
      history.didRenameProject = { [weak self] old, name in self?.projectRenamed(from: old, to: name) }
      queue.acceptsProject = { [weak self] name in
        guard let self else { return true }
        return !history.isBeingDeleted(name) && !deletingProjects.contains(name)
      }
    }
    if let session = SessionState.load() {
      restored = session
      prompt = session.prompt
      negativePrompt = session.negativePrompt
      triggerWordChoices = session.triggerWordChoices?.mapValues(Set.init) ?? [:]
      if let seed = session.seed { self.seed = seed }
      if let project = session.imageProject,
         session.imageTensorId != nil || session.imageStep != nil
      {
        Task {
          let loaded: (tensorId: Int64, image: CGImage)? = await whileLoadingCanvasImage {
            var tensorId = session.imageTensorId
            if tensorId == nil, let step = session.imageStep {
              tensorId = await history.tensorId(at: step, in: project)
            }
            guard let tensorId, let image = await history.image(tensorId: tensorId, in: project) else { return nil }
            return (tensorId, image)
          }
          guard let (tensorId, restoredImage) = loaded, image == nil else { return }
          await restoreSessionImage(restoredImage, tensorId: tensorId, project: project)
        }
      }
    }
    AppLifecycle.onWillTerminate { [weak self] in self?.recordEntriesBeforeQuit() }
    AppLifecycle.onWillTerminate { [weak self] in self?.saveSession() }
    AppLifecycle.onResignActive { [weak self] in self?.saveSession() }
    AppLifecycle.onWillTerminate { [weak self] in self?.saveQueue() }
    #if os(iOS)
      backgroundTask.onStart = { [weak self] in self?.backgroundTaskStarted() }
      backgroundTask.onExpire = { [weak self] in self?.backgroundTaskExpired() }
      // The request has to come from the foreground, and the system's display shows from then on, so
      // it's made at the last moment and the task ends on return. Control Center and the like come
      // through here too: the display just shows until the app is active again.
      AppLifecycle.onResignActive { [weak self] in
        guard let self, let job = queue.running else { return }
        let text = backgroundTaskText(for: job)
        backgroundTask.begin(title: text.title, subtitle: text.subtitle)
      }
      AppLifecycle.onBecomeActive { [weak self] in self?.backgroundTask.end() }
      // iPadOS stops GPU work in the background, unless a background task is running: hold the
      // queue there and pick it up on return (or when the task starts, if that's later).
      AppLifecycle.onEnterBackground { [weak self] in
        guard let self else { return }
        // iPadOS can end the app from here on, without warning.
        saveQueue()
        savedForBackground = true
        guard !queue.isPaused, !backgroundTask.isRunning else { return }
        pausedForBackground = true
        setQueuePaused(true)
      }
      AppLifecycle.onEnterForeground { [weak self] in
        guard let self else { return }
        // Still running: what was saved would come back at the next launch as well. Not at launch,
        // which also comes through here, when what was saved is yet to be restored.
        if savedForBackground, SessionState.isEnabled { SavedQueue.save([]) }
        savedForBackground = false
        guard pausedForBackground else { return }
        pausedForBackground = false
        setQueuePaused(false)
      }
    #endif
    Task {
      await reloadModels()
      await restoreQueue()
    }
    AppLifecycle.onBecomeActive { [weak self] in
      Task { await self?.checkModelsDirectories(includingFolders: true) }
    }
    if SessionState.isEnabled {
      let session = restored
      watchServers()
      if let session { restoreRunTarget(from: session) }
    }
    // Notices a drive with a models folder being connected or disconnected.
    Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(5))
        guard let self else { return }
        await checkModelsDirectories()
      }
    }
  }

  /// Keeps the running and waiting jobs for the next launch (not for scripted runs).
  private func saveQueue() {
    guard SessionState.isEnabled else { return }
    SavedQueue.save(queue.unfinished, lineTip: queue.lineTip(of:))
    // Finished jobs' copies only served Run Again, which doesn't outlast the app.
    AudioClip.removeSnapshots(keeping: queue.unfinished.flatMap { $0.request?.audioCopies ?? [] })
  }

  /// Brings back the jobs kept at the last quit, paused, each into its own project. Jobs for
  /// models no longer downloaded are dropped.
  private func restoreQueue() async {
    guard SessionState.isEnabled else { return }
    await waitUntil { [history] in history.isLoaded }
    var saved = SavedQueue.load()
    // A job whose moodboard clips or audio files can't all come back (an audio file's copy gone)
    // would run under other labels than it was queued with: left out, and said so.
    let problems = saved.compactMap(\.boardReferenceProblem)
    saved.removeAll(where: \.leavesOutBoardReferences)
    if let first = problems.first {
      // Each job's own reason, when they share one.
      let reason = problems.allSatisfy { $0 == first } ? first : "their moodboard references couldn't all be read back"
      errorMessage = problems.count == 1
        ? "A queued video couldn't come back: \(reason). Queue it again."
        : "\(problems.count) queued videos couldn't come back: \(reason). Queue them again."
    }
    let requests = await savedRequests(saved)
    AudioClip.removeSnapshots(keeping: requests.flatMap(\.request.audioCopies))
    guard !requests.isEmpty else { return }
    queue.isPaused = true
    appendRestored(requests)
  }

  /// Queues saved jobs again, in order: each run of jobs of one project and line together, on a
  /// line after the step that line had reached (`SavedQueue.Job.line`). A queue saved before
  /// lines were kept has none: its jobs follow the open project's current step, as they did.
  func appendRestored(_ restored: [(request: GenerationEngine.Request, saved: SavedQueue.Job)]) {
    var index = 0
    while index < restored.count {
      let first = restored[index].saved
      var end = index + 1
      while end < restored.count, restored[end].saved.project == first.project,
            restored[end].saved.line?.id == first.line?.id
      {
        end += 1
      }
      let current = first.line.map(\.tip) ?? (first.project == history.project.name ? history.currentTensorId : nil)
      queue.append(restored[index..<end].map(\.request), currentTensorId: current, project: first.project)
      index = end
    }
  }

  /// Saved jobs' requests, their settings put back on their models' defaults. A step job (Match
  /// Colors to Original, Edit, Extract Depth Map, Keep Unchanged Pixels) never loads its model, so
  /// it stays when the model is gone, on the current settings instead.
  func savedRequests(_ saved: [SavedQueue.Job]) async -> [(request: GenerationEngine.Request, saved: SavedQueue.Job)] {
    var defaults: [String: PipelineConfiguration] = [:]
    var requests: [(request: GenerationEngine.Request, saved: SavedQueue.Job)] = []
    for job in saved {
      let downloaded = models.contains(where: { $0.file == job.model })
      let modelFree = job.colorMatch != nil || job.edit != nil || job.depthMap != nil || job.snapback != nil
      guard downloaded || modelFree else { continue }
      if downloaded, defaults[job.model] == nil, let configuration = try? await engine.loadPipeline(for: job.model) {
        defaults[job.model] = ModelDefaults.recommended(for: job.model, configuration: configuration)
      }
      guard var configuration = defaults[job.model] ?? (modelFree ? settings : nil) else { continue }
      SettingsRegistry.apply(dump: job.settings, to: &configuration)
      requests.append((job.request(configuration: configuration), job))
    }
    return requests
  }

  /// Remembers the model, prompts, seed, inspector values and canvas image for the next launch.
  func saveSession() {
    // The canvas image's mask, so it's there after a relaunch too.
    rememberCanvasMask()
    // Until the models load, the last session's model and settings are still waiting to apply.
    guard restored == nil else { return }
    SessionState(
      model: selectedModel, prompt: prompt, negativePrompt: negativePrompt, seed: seed,
      settings: settings.map(JSONValue.fields(of:)) ?? pendingSettings,
      imageProject: imageStep?.project,
      imageStep: imageStep.flatMap { history.tree.step(tensorId: $0.tensorId) },
      imageTensorId: imageStep?.tensorId,
      runTarget: runTarget,
      triggerWordChoices: triggerWordChoices.isEmpty ? nil : triggerWordChoices.mapValues { $0.sorted() }
    ).save()
  }

  /// Whether `item`'s model is downloaded, so its settings can be loaded here. An input entry has no
  /// settings to use: it's restored instead (`restore(entry:)`). A model still loading doesn't hold
  /// it up: the last pick wins, its settings waiting in `pendingSettings` for its model's load
  /// (`use`), so a second clip picked while the first one's model loads isn't dropped.
  func canUse(_ item: HistoryItem) -> Bool {
    // An imported video has no settings to use.
    !item.isEntry && !item.isImported && !isRunning && !waitsForEntries && !waitsForSave && !item.sidecar.configuration.isEmpty
      && availableModels.contains { $0.file == item.sidecar.model }
  }

  /// Loads a history item's prompt, model, seed and settings into Create, and with `loadImage` its
  /// image onto the canvas (an Edit step's input instead, with `restoreInput`). With `newSeed`,
  /// rolls a fresh seed and generates as soon as the model is ready.
  func use(
    _ item: HistoryItem, newSeed: Bool = false, loadImage: Bool = true, restoreInput: Bool = true,
    undoManager: UndoManager? = nil
  ) {
    if item.isEntry, loadImage, !newSeed { return restore(entry: item) }
    guard canUse(item) else { return }
    recordMoodboardChange()
    // Use Settings brings back a moodboard too: a change gathered before it isn't made current.
    restoreCount += 1
    if newSeed { rerunUndoManager = undoManager }
    let sidecar = item.sidecar
    restorePrompts(sidecar.prompt, sidecar.negativePrompt, settings: sidecar.configuration, model: sidecar.model)
    errorMessage = nil
    if newSeed {
      rollSeed()
    } else {
      seed = sidecar.seed
    }
    statusNote = nil
    let projectName = history.project.name
    if loadImage {
      stopFollowingRun()
      imageStep = (projectName, item.tensorId)
      history.setCurrent(tensorId: item.tensorId)
      canvasIsImported = false
      // A new image starts fitted to the frame (the model places every image it puts there).
      canvas.zoomToFit()
    }
    // An Edit step brings back its input, fitted, in Edit mode, so rerunning reproduces it.
    // Without its input (deleted since) it shows the result, as for a Generate step.
    let restoreImage = Task {
      guard loadImage else { return }
      if restoreInput, item.inputTensorId != nil {
        if let input = await whileLoadingCanvasImage({ await history.input(of: item, in: projectName) }),
           let inputTensorId = item.inputTensorId
        {
          guard imageStep?.tensorId == item.tensorId else { return }
          // The input becomes the current step, so a rerun branches beside this one. An input entry
          // is current by its key; the canvas shows its image, which masks are kept with.
          imageStep = (projectName, input.imageTensorId)
          history.setCurrent(tensorId: inputTensorId)
          image = input.image
          Task { await loadCanvasDetail(tensorId: input.imageTensorId, project: projectName) }
          let entry = history.item(tensorId: inputTensorId).flatMap { $0.isEntry ? $0 : nil }
          if let refine = item.sidecar.refine, refine.offset.count == 2 {
            // A refined region merged back: the frame on that region again, with its mask.
            let offset = CGSize(width: refine.offset[0], height: refine.offset[1])
            canvas.scale = refine.scale
            canvas.offset = offset
            // The run's own mask, to reproduce it, rather than what the input had last.
            canvasMask = refine.mask
            maskPendingTensorId = nil
            await restoreCanvasPaint()
          } else if let entry {
            // The mask the run went in with, not whatever the image had last.
            canvas.zoomToFit()
            putBackMask(entry.entryMask, on: input.imageTensorId)
          } else {
            canvas.zoomToFit()
            await restoreCanvasMask()
          }
          canvasMode = .edit
          return
        }
        guard imageStep?.tensorId == item.tensorId else { return }
        statusNote = "The image this was made from is no longer in the project."
      }
      let full = await whileLoadingCanvasImage { await history.image(at: item.id, in: projectName) }
      if let full, imageStep?.tensorId == item.tensorId {
        image = full
        await restoreCanvasMask()
        await loadCanvasDetail(tensorId: item.tensorId, project: projectName)
      } else if full == nil, imageStep?.tensorId == item.tensorId {
        canvasImageDidNotLoad("This image couldn't be read from the project.")
      }
    }
    let restoreMoodboard = bringBackMoodboard(of: item, fromInputEntry: restoreInput, recording: !loadImage)
    if selectedModel == sidecar.model, !isLoadingModel, var settings = recommended {
      SettingsRegistry.apply(dump: sidecar.configuration, to: &settings)
      self.settings = settings
      if newSeed {
        Task {
          _ = await restoreMoodboard.value
          await restoreImage.value
          generate(undoManager: rerunUndoManager)
        }
      }
    } else {
      pendingSettings = sidecar.configuration
      generateWhenLoaded = newSeed
      pendingRestore = Task {
        _ = await restoreMoodboard.value
        await restoreImage.value
      }
      if selectedModel == sidecar.model {
        // A load of this model already under way takes up the settings when it's done.
        if !isLoadingModel { loadDefaults(for: sidecar.model) }
      } else {
        selectedModel = sidecar.model
      }
    }
  }

  /// A moodboard's about to be put back: earlier ones no longer are. Gives its `moodboardRestores`.
  private func beginMoodboardRestore() -> Int {
    moodboardRestores += 1
    inputsComing = nil
    return moodboardRestores
  }

  /// Puts back the moodboard and audio file the run `item` went in with. With `fromInputEntry`,
  /// its input entry's whole moodboard (weight-0 images too) when it has one, else the images the
  /// run took. A run waits for one that's `awaited` (`inputsComing`). `note` stays in the status bar
  /// beside one about what couldn't come back. True once they're back, false when the board
  /// couldn't be read or another took its place.
  @discardableResult
  private func bringBackMoodboard(
    of item: HistoryItem, fromInputEntry: Bool, recording: Bool, awaited: Bool = false, note: String? = nil
  ) -> Task<Bool, Never> {
    let step = (fromInputEntry ? history.inputEntry(of: item) : nil) ?? item
    let restores = beginMoodboardRestore()
    let task: Task<Bool, Never> = Task {
      defer { if inputsComing?.restores == restores { inputsComing = nil } }
      // A later pick's board (and audio) wins over this one's.
      guard await restoreMoodboard(from: step, restores: restores, note: note) else { return false }
      // `recording`, for a board brought back without its run's image: it goes with whatever the
      // canvas shows, recorded as a Moodboard entry (none when it's what the current entry holds),
      // so a run from here follows it and Use on that run brings this board back.
      if recording, let input = entryInput(.moodboard) { recordEntry(input) }
      // A video run's audio file comes back too. The project keeps its samples but not their rate,
      // which is the model's: a model neither this device nor a server has described has none.
      if item.clip?.inputAudioId != nil {
        let samples = await history.audioInput(of: item)
        guard moodboardRestores == restores else { return false }
        if let samples, let rate = VideoModel(model: item.sidecar.model)?.audioSampleRate {
          let failure = Log.attempt(Log.create, "Bringing back a run's audio") {
            try audio.set(samples: samples, sampleRate: rate, name: "Audio from \(history.fileName(for: item)).wav")
          }
          if let failure { errorMessage = "Couldn't bring back the audio: \(failure.localizedDescription)" }
        } else {
          let lost = samples == nil
            ? "The video's audio file is no longer in the project, so it wasn't brought back."
            : "The video's audio file wasn't brought back: its model isn't known here, so neither is its sample rate."
          let kept = audio.url != nil && videoModel?.takesAudio == true
            ? "The file already in the Audio box still goes with the next run." : nil
          statusNote = [statusNote, lost, kept].compactMap(\.self).joined(separator: " ")
        }
      }
      return true
    }
    if awaited { inputsComing = (restores, task) }
    return task
  }

  /// Waits for what a clip's settings go with (`inputsComing`), the last one when another is loaded
  /// meanwhile. False when that didn't come back.
  func inputsBroughtBack() async -> Bool {
    var landed = true
    while let inputs = inputsComing { landed = await inputs.task.value }
    return landed
  }

  static let inputsLostNote =
    "The run didn't start: the video's moodboard and audio weren't brought back. Load its settings again, or generate with the moodboard as it is."

  #if os(iOS)
    /// Back to the models folder in the app's Documents, forgetting a picked one.
    func useDefaultModelsDirectory() {
      FolderBookmarks.forget(modelsDirectory)
      AppSettings.useDefaultModelsDirectory()
      modelsDirectory = AppSettings.modelsDirectory
      FolderBookmarks.keepOpen(allModelsDirectories)
      Task { await reloadModels() }
    }
  #endif

  func setModelsDirectory(_ directory: String) {
    AppSettings.modelsDirectory = directory
    modelsDirectory = directory
    FolderBookmarks.keepOpen(allModelsDirectories)
    Task { await reloadModels() }
  }

  func setAdditionalModelsDirectories(_ directories: [String]) {
    AppSettings.additionalModelsDirectories = directories
    additionalModelsDirectories = directories
    FolderBookmarks.keepOpen(allModelsDirectories)
    Task { await reloadModels() }
  }

  private var allModelsDirectories: [String] { [modelsDirectory] + additionalModelsDirectories }

  /// The models folders that can be reached now. Checked off the main thread: a folder on a
  /// drive that's going away can take a while to answer.
  private func reachableModelsDirectories() async -> [String] {
    let primary = modelsDirectory
    let additional = additionalModelsDirectories
    return await Self.availableModelsDirectories(primary: primary, additional: additional)
  }

  @concurrent private nonisolated static func availableModelsDirectories(
    primary: String, additional: [String]
  ) async -> [String] {
    AppSettings.availableModelsDirectories(primary: primary, additional: additional)
  }

  /// Rereads the models when a models folder has come or gone since the last read, and the model
  /// lists when one of them changed (Draw Things wrote its own, say), or with `includingFolders`
  /// when a file was added to or removed from a models folder, which decides whether a Draw
  /// Things entry is listed.
  private(set) var isReloadingModels = false
  private func checkModelsDirectories(includingFolders: Bool = false) async {
    guard !isReloadingModels else { return }
    let reachable = await reachableModelsDirectories()
    if reachable != availableModelsDirectories, !isReloadingModels {
      await reloadModels()
    } else if await ModelLibrary.registryChanged(includingFolders: includingFolders, includingContainer: includingFolders),
              !isReloadingModels
    {
      await reloadModelLists(mode: includingFolders ? .activation : .poll)
    }
  }

  /// Sync from Draw Things: reads every Draw Things list now, whatever its stamp, which may make
  /// macOS ask for access to Draw Things' folder.
  func syncFromDrawThings() async {
    DrawThingsSync.shared.isSyncing = true
    defer { DrawThingsSync.shared.isSyncing = false }
    await reloadModelLists(mode: .force)
  }

  /// Rereads the model lists without dropping the loaded model unless its own entry changed
  /// (`GenerationEngine.reloadCustomSpecifications`).
  private func reloadModelLists(mode: DrawThingsLists.Mode) async {
    isReloadingModels = true
    defer { isReloadingModels = false }
    await engine.reloadCustomSpecifications(mode: mode)
    await refreshModelList()
    await onModelsReloaded?()
  }

  func reloadModels() async {
    isReloadingModels = true
    defer { isReloadingModels = false }
    ModelLibrary.configuredDirectories = allModelsDirectories.map { URL(fileURLWithPath: $0, isDirectory: true) }
    await ModelLibrary.prepareDrawThingsSources(configured: allModelsDirectories)
    let directories = await reachableModelsDirectories()
    availableModelsDirectories = directories
    // SAM 2.1 may be in, or go to, another folder now.
    SAMDownload.shared.refresh()
    await engine.setModelsDirectories(directories)
    await loadModelList()
    await onModelsReloaded?()
    // The pickers are on a server's models: this device's changing doesn't touch them.
    guard runTarget == .local else { return }
    if let restored, let model = restored.model, models.contains(where: { $0.file == model }) {
      self.restored = nil
      pendingSettings = restored.settings
      selectedModel = model
      return
    }
    restored = nil
    // The model picked before its folder's drive went away comes back with the drive, unless
    // another model was picked meanwhile.
    if let lost = modelLostWithFolder, models.contains(where: { $0.file == lost.model }) {
      modelLostWithFolder = nil
      if selectedModel == lost.replacement {
        selectedModel = lost.model
        return
      }
    }
    if let selectedModel, models.contains(where: { $0.file == selectedModel }) {
      loadDefaults(for: selectedModel)
    } else {
      if let selectedModel { modelLostWithFolder = (selectedModel, models.first?.file) }
      selectedModel = models.first?.file
    }
  }

  /// The selected model when it went missing on a reload, and the one picked in its place.
  @ObservationIgnored private var modelLostWithFolder: (model: String, replacement: String?)?

  /// Rereads the downloaded models after a download or delete, keeping the current settings
  /// unless the selected model is gone.
  func refreshModelList() async {
    await loadModelList()
    guard runTarget == .local else { return }
    if selectedModel == nil || !models.contains(where: { $0.file == selectedModel }) {
      selectedModel = models.first?.file
    }
  }

  @concurrent private nonisolated static func fileNames(in directories: [String]) async -> [String] {
    Set(directories.flatMap { (try? FileManager.default.contentsOfDirectory(atPath: $0)) ?? [] })
      .sorted()
  }

  private func loadModelList() async {
    let models = await backend(for: .local).downloadedModels()
    let directories = availableModelsDirectories
    let modelFiles = await Self.fileNames(in: directories)
    // Assigned after the last await, so callers pick a selection before the model picker redraws.
    self.models = models
    self.modelFiles = modelFiles
    hasModelFiles = true
    refreshVAEOffer()
    // At launch, after a folder comes or goes and after an import or copy (`afterChange`): looks
    // for files an older engine's rewrite broke, reading only new or changed ones.
    engine.scheduleModelFileScan(directories)
  }

  // MARK: - Settings

  func value(_ descriptor: SettingDescriptor) -> JSONValue? {
    settings.map(descriptor.get)
  }

  func defaultValue(_ descriptor: SettingDescriptor) -> JSONValue? {
    recommended.map(descriptor.get)
  }

  func isChanged(_ descriptor: SettingDescriptor) -> Bool {
    guard let settings, let recommended else { return false }
    return descriptor.get(settings) != descriptor.get(recommended)
  }

  /// Settings that differ from the model's defaults, in registry order.
  var changedSettings: [SettingDescriptor] {
    SettingsRegistry.all.filter(isChanged)
  }

  func set(_ descriptor: SettingDescriptor, to value: JSONValue, undoManager: UndoManager?) {
    guard var settings else { return }
    let before = settings
    descriptor.set(&settings, value)
    guard descriptor.get(settings) != descriptor.get(before) else { return }
    if case .file = descriptor.control, case .string(let file) = value {
      RunDefaults.set(file, forKey: "lastFile." + descriptor.id)
    }
    // Text fields keep their own typing undo.
    if !coalescingEdit, !isText(descriptor) {
      registerUndo(restoring: before, undoManager, actionName: "Change \(descriptor.title)")
    }
    self.settings = settings
  }

  func reset(_ descriptor: SettingDescriptor, undoManager: UndoManager?) {
    guard let recommended else { return }
    set(descriptor, to: descriptor.get(recommended), undoManager: undoManager)
  }

  func resetToModelDefaults(undoManager: UndoManager?) {
    guard let recommended, let settings else { return }
    registerUndo(restoring: settings, undoManager, actionName: "Reset to Model Defaults")
    self.settings = recommended
  }

  /// The model's defaults with its default preset (if any) applied on top.
  private func withDefaultPreset(_ base: PipelineConfiguration, for model: String)
    -> PipelineConfiguration
  {
    var configuration = base
    for (id, value) in presets?.defaultPreset(for: model)?.values ?? [:] {
      SettingsRegistry.byID[id]?.set(&configuration, value)
    }
    return configuration
  }

  /// Makes `preset` (or none) the selected model's default preset. The baseline for changed
  /// markers and reset moves with it; the current values stay as they are.
  func setDefaultPreset(_ preset: Preset?) {
    guard let selectedModel, let presets else { return }
    presets.setDefault(preset, for: selectedModel)
    if let modelDefaults, modelDefaults.model == settings?.model {
      recommended = withDefaultPreset(modelDefaults, for: selectedModel)
    }
  }

  /// Applies a preset on top of the model's defaults; settings it doesn't name keep the defaults.
  /// A preset for another downloaded model switches to that model first, then applies on top of
  /// its defaults (and its default preset) once they load. One whose model isn't here changes
  /// nothing unless `keepingModel`: then its values go on the selected model, as Draw Things
  /// applies a configuration whose model is missing, and switching models afterwards keeps them.
  func apply(_ preset: Preset, keepingModel: Bool = false, undoManager: UndoManager?) {
    if !keepingModel, let model = preset.model, model != selectedModel {
      guard availableModels.contains(where: { $0.file == model }) else {
        errorMessage = "“\(preset.name)” is for \(model), which isn't available."
        return
      }
      pendingSettings = DrawThingsJSON.Pasted(preset).dump
      selectedModel = model
      return
    }
    guard var configuration = recommended, let settings else { return }
    for (id, value) in preset.values {
      SettingsRegistry.byID[id]?.set(&configuration, value)
    }
    registerUndo(restoring: settings, undoManager, actionName: "Apply Preset “\(preset.name)”")
    self.settings = configuration
  }

  /// Every setting as Draw Things configuration JSON, with the model and seed, for its Paste.
  func settingsJSON() -> Data? {
    guard settings != nil, let model = selectedModel else { return nil }
    return DrawThingsJSON.encode(
      values(for: SettingsRegistry.all.map(\.id)), model: model, seed: seed, marked: true)
  }

  /// Applies pasted settings as Draw Things does: only the settings the JSON names change, the
  /// rest stay as they are. A pasted model that's downloaded is switched to first, as an ordinary
  /// model switch, and the pasted settings go on top of what it keeps once it loads. A pasted
  /// seed is kept for the following generations.
  func paste(_ pasted: DrawThingsJSON.Pasted, undoManager: UndoManager?) {
    if let seed = pasted.seed { self.seed = seed }
    if let model = switchTarget(pasted.model) {
      queuePaste(pasted.dump, for: model)
      selectedModel = model
      return
    }
    if isLoadingModel, let selectedModel {
      // The load under way replaces the values with what it keeps; the paste goes on top of those.
      queuePaste(pasted.dump, for: selectedModel)
      return
    }
    guard let settings else { return }
    var configuration = settings
    SettingsRegistry.apply(dump: pasted.dump, to: &configuration)
    registerUndo(restoring: settings, undoManager, actionName: "Paste Settings")
    self.settings = configuration
  }

  /// Applies `pasted` on top of the model's defaults (and its default preset), like a preset: a
  /// pasted model that's downloaded is switched to first, and the settings go on top of its
  /// defaults once they load. A pasted seed is kept for the following generations.
  private func applyOnDefaults(_ pasted: DrawThingsJSON.Pasted, actionName: String, undoManager: UndoManager?) {
    if let seed = pasted.seed { self.seed = seed }
    // A rerun waiting on a model's load has its own settings, which these replace.
    generateWhenLoaded = false
    if let model = switchTarget(pasted.model) {
      pendingSettings = pasted.dump
      selectedModel = model
      return
    }
    if isLoadingModel {
      // The load under way replaces the values: these go on top of the defaults it brings.
      pendingSettings = pasted.dump
      return
    }
    guard var configuration = recommended, let settings else {
      // The selected model never loaded: another try, with these to go on top.
      guard let selectedModel else { return }
      pendingSettings = pasted.dump
      return loadDefaults(for: selectedModel)
    }
    SettingsRegistry.apply(dump: pasted.dump, to: &configuration)
    registerUndo(restoring: settings, undoManager, actionName: actionName)
    self.settings = configuration
  }

  /// The model pasted or loaded settings naming `file` switch to, if it's another available one. A
  /// refiner-only file stands for its model, which is what `selectedModel` takes.
  private func switchTarget(_ file: String?) -> String? {
    guard let file else { return nil }
    let model = ModelDefaults.hiddenModelParents[file] ?? file
    guard model != selectedModel, availableModels.contains(where: { $0.file == model }) else { return nil }
    return model
  }

  /// Leaves a paste for `model`'s load, under way or about to start, on top of what already waits
  /// for it, as Draw Things' pastes add up (a later paste's keys win). Settings waiting in
  /// `pendingSettings` for the load under way keep waiting, with the paste merged in, and so does
  /// a rerun that waits for them.
  private func queuePaste(_ dump: [String: JSONValue], for model: String) {
    let dump = DrawThingsJSON.withoutLoneDimension(dump)
    if isLoadingModel, model == selectedModel, var waiting = pendingSettings {
      waiting.merge(dump) { $1 }
      pendingSettings = waiting
    } else if var waiting = pendingPaste, waiting.model == model {
      waiting.dump.merge(dump) { $1 }
      pendingPaste = waiting
    } else {
      generateWhenLoaded = false
      pendingPaste = (model, dump)
    }
  }

  /// Replaces the inspector's values as one undo step, for an agent's edits. Undo goes back to
  /// `restoring` (by default the values now): an agent that applied a preset without undo first
  /// makes the preset and its edits one step.
  func replaceSettings(
    with configuration: PipelineConfiguration, restoring: PipelineConfiguration? = nil, actionName: String,
    undoManager: UndoManager?
  ) {
    guard let settings else { return }
    registerUndo(restoring: restoring ?? settings, undoManager, actionName: actionName)
    self.settings = configuration
  }

  /// The undo step's name for a moodboard change an agent made (`set_moodboard`).
  static let agentMoodboardActionName = "Agent Moodboard"

  /// Makes the moodboard `items` (`Moodboard.set`) as one undo step, for an agent's changes: the
  /// board's own controls aren't undoable, but an agent can change several images in a call, and
  /// ⌘Z is how the user takes that back. A call that leaves the board as it is makes no step.
  func setMoodboard(_ items: [MoodboardItem], actionName: String, undoManager: UndoManager?) {
    let previous = moodboard.items
    guard moodboard.set(items), let undoManager else { return }
    registerMoodboardUndo(restoring: previous, from: moodboard.items, undoManager, actionName: actionName)
  }

  /// Undo for a moodboard change: back to `snapshot`, while the board is still `made`, the one
  /// the change left (the same images in the same order at the same weights). The board's own
  /// controls aren't undoable, so after an image was added, removed or reweighted by hand the
  /// snapshot is stale: restoring it would silently take that back too. The step then does
  /// nothing, as a settings step from another model does (`registerUndo(restoring:)`).
  ///
  /// A project renamed since is followed: its clips in `snapshot` are relabelled (`projectRenames`).
  private func registerMoodboardUndo(
    restoring snapshot: [MoodboardItem], from made: [MoodboardItem], _ undoManager: UndoManager, actionName: String
  ) {
    let renames = projectRenames.count
    undoManager.registerUndo(withTarget: self) { target in
      MainActor.assumeIsolated {
        let current = target.moodboard.items
        let snapshot = Moodboard.relabeled(snapshot, renames: target.projectRenames.dropFirst(renames))
        guard current.count == made.count, zip(current, made).allSatisfy({ $0.id == $1.id && $0.weight == $1.weight }),
              target.moodboard.set(snapshot)
        else { return }
        // Redo, under the same condition.
        target.registerMoodboardUndo(restoring: made, from: target.moodboard.items, undoManager, actionName: actionName)
      }
    }
    undoManager.setActionName(actionName)
  }

  /// Returns once a model switch has loaded the new model's defaults into the inspector.
  func modelLoaded() async {
    await loadTask?.value
  }

  /// Current values of `ids`, for saving a preset.
  func values(for ids: [String]) -> [String: JSONValue] {
    guard let settings else { return [:] }
    var values: [String: JSONValue] = [:]
    for id in ids {
      if let descriptor = SettingsRegistry.byID[id] { values[id] = descriptor.get(settings) }
    }
    return values
  }

  /// Starts a slider drag: one undo step for the whole drag.
  func beginCoalescedEdit(_ descriptor: SettingDescriptor, undoManager: UndoManager?) {
    guard let settings, !coalescingEdit else { return }
    registerUndo(restoring: settings, undoManager, actionName: "Change \(descriptor.title)")
    coalescingEdit = true
  }

  func endCoalescedEdit() {
    coalescingEdit = false
  }

  private func isText(_ descriptor: SettingDescriptor) -> Bool {
    if case .text = descriptor.control { return true }
    return false
  }

  private func registerUndo(
    restoring snapshot: PipelineConfiguration, _ undoManager: UndoManager?, actionName: String
  ) {
    guard let undoManager else { return }
    undoManager.registerUndo(withTarget: self) { target in
      MainActor.assumeIsolated {
        // A snapshot from another model no longer applies.
        guard let current = target.settings, current.model == snapshot.model else { return }
        target.registerUndo(restoring: current, undoManager, actionName: actionName)
        target.settings = snapshot
      }
    }
    undoManager.setActionName(actionName)
  }

  func rollSeed() {
    seed = UInt32.random(in: 0...UInt32.max)
  }

  /// The request Generate would queue now, from the Create screen: the model, styled prompts,
  /// seed, settings, moodboard, and in Edit mode the canvas frame (with its mask, and how to merge
  /// the result back, see `setRefineInputs`). Agents start from it too. Nil without a model or
  /// settings. The seed is the screen's; Generate rolls or counts it per image.
  func screenRequest() -> GenerationEngine.Request? {
    guard let model = selectedModel, let settings else { return nil }
    // Each job snapshots the settings, canvas and moodboard, so edits made after queuing it apply
    // to the next one.
    let styled = generationPrompts
    var base = GenerationEngine.Request(
      model: model, prompt: styled.prompt, negativePrompt: styled.negativePrompt, seed: seed,
      configuration: settings)
    let references = usesReferences ? moodboard.references : []
    // A clip playing on the canvas isn't an input: Use Last Frame as Input picks a frame.
    if effectiveCanvasMode == .edit, canvasClip == nil, let source = canvasSource {
      let step = !source.isImported && !source.isPreview && source.step?.project == history.project.name
        ? source.step?.tensorId : nil
      // Video models take the frame as is: they refuse a mask, and a clip has nothing to merge into.
      let refines = videoModel == nil
      // The canvas as a value, which a run off the canvas builds from its own inputs (`CanvasEdit`).
      base.apply(
        CanvasEdit(
          source: source.image, sourceTensorId: step, isImported: source.isImported, scale: source.scale,
          offset: source.offset, mask: refines && runTargetTakesMasks ? activeMask : nil, paint: source.paint,
          detail: source.detail, merge: refines && mergeIntoImage, moodboard: references))
      // A painted merge's input is its Draw entry, when it was just written for this very canvas
      // (`recordEntriesBeforeRun`): the entry holds the image with the paint, which the run follows.
      if base.merge?.painted == true, let paint = source.paint, let drawn = drawnEntry, let key = drawn.key,
         drawn.image === source.image, drawn.paint == paint, drawn.mask == activeMask, drawn.fade == drawFade(for: source),
         history.currentTensorId == key
      {
        base.canvasTensorId = key
      }
      // The image remembers its mask even when this run can't take it (a video model, an older
      // server).
      base.canvasSourceMask = canvasMask.map {
        CanvasSourceMask(tensorId: step, width: Double(source.image.width), height: Double(source.image.height), mask: $0)
      }
      if let pending = pendingPlacement, source.step?.tensorId == pending.frameTensorId,
         source.step?.project == pending.project, !source.isPreview
      {
        base.placement = pending
        pendingPlacement = nil
      }
    } else {
      base.moodboard = references
      // H3 Ref2VA in Edit takes the clip on the canvas as its reference video, and the moodboard
      // as Picture 1 and on. The frames are read when the job starts.
      if let clip = referenceClip {
        base.referenceVideo = ReferenceVideo(sourceTensorId: clip.tensorId, project: history.project.name)
      }
    }
    // H3 FL2VA reads only one moodboard image, as the last frame after the canvas's first
    // (`LocalImageGenerator.generate`'s `prefix(1)`). With nothing on the canvas, the moodboard's
    // first image is the first frame and its second the last: the first goes in as the canvas
    // would, filling the frame (cropped about its center: fitted, a different shape would leave
    // bars in the video, where the engine stretches the last frame to fill), so the engine gets
    // the same pair. A lone image stays a reference, which the engine puts at the first frame
    // (`MiniMaxH3RotaryEmbedding` positions).
    if framesFromMoodboard, base.moodboard.count >= 2 {
      let first = base.moodboard.removeFirst()
      let fill = max(
        Double(base.configuration.width) / Double(first.image.width),
        Double(base.configuration.height) / Double(first.image.height))
      base.setRefineInputs(
        source: first.image, sourceTensorId: nil, isImported: true, scale: fill, offset: .zero, mask: nil,
        merge: false)
    }
    // H3 Ref2VA: the moodboard's clips and audio files go in board order among its pictures. An
    // audio entry is its file on the board here; a queued job takes its own copy
    // (`snapshotBoardAudio`).
    base.references = ref2vaBoardEntries
    return base
  }

  /// Gives `request`'s moodboard audio files (`Request.references`) copies of their own, as the
  /// Audio box's file is copied for each job, so removing an entry later doesn't change a queued
  /// job. False when one couldn't be copied: the copies made are removed, and the job shouldn't
  /// go, as without the file its labels wouldn't be the ones shown.
  func snapshotBoardAudio(_ request: inout GenerationEngine.Request) -> Bool {
    var copies: [URL] = []
    var references = request.references
    for (index, entry) in references.enumerated() {
      guard case .audio(let url, let name) = entry else { continue }
      guard let copy = Moodboard.snapshot(url) else {
        copies.forEach(AudioClip.removeSnapshot)
        return false
      }
      copies.append(copy)
      references[index] = .audio(copy, name: name)
    }
    request.references = references
    return true
  }

  /// H3 FL2VA with nothing on the canvas to start from: the moodboard gives the first frame and
  /// then the last (`screenRequest`).
  var framesFromMoodboard: Bool {
    videoModel?.takesLastFrame == true && !(effectiveCanvasMode == .edit && canvasClip == nil && canvasSource != nil)
  }

  /// Queues `count` images of the prompt; runs right away when nothing else is. A Select
  /// selection not yet put into the mask goes in first, as Add does (`addPendingSelection`):
  /// leaving it out would surprise. One still being worked out is waited for (`waitsForSelection`,
  /// which holds Generate meanwhile); the run then takes the prompt and settings as they are when
  /// the selection goes in. It's dropped, with a note, if the canvas image or Edit mode changes
  /// during the wait.
  func generate(undoManager: UndoManager? = nil) {
    guard canPressGenerate else { return }
    let undoManager = undoManager ?? rerunUndoManager ?? Self.windowUndoManager
    if inputIsUnsaved { return generateOnceSaved() }
    guard hasPendingSelection, autoMask.isBusy else {
      let note = addPendingSelection(undoManager: undoManager)
      queueGeneration()
      if let note { statusNote = note }
      return
    }
    let waitedImage = image, waitedMode = canvasMode
    waitsForSelection = true
    statusNote = "Adding the selection…"
    Task {
      let settled = await settlePendingSelection()
      waitsForSelection = false
      if statusNote == "Adding the selection…" { statusNote = nil }
      guard image === waitedImage, canvasMode == waitedMode else {
        statusNote = "The run was cancelled because the canvas changed while its selection was being worked out."
        return
      }
      guard canGenerate else {
        statusNote = "The run didn't start: \(runTargetProblem ?? "there's no model or settings to run with now")."
        return
      }
      let note = settled ? addPendingSelection(undoManager: undoManager) : Self.selectionTimedOutNote
      queueGeneration()
      if let note { statusNote = note }
    }
  }

  /// Edit would take what the canvas shows, and that's a result still being saved: it can be a run's
  /// input only once it has its step (`inputSaved`).
  var inputIsUnsaved: Bool { canvasShowsUnsavedResult && effectiveCanvasMode == .edit }

  /// Waits for the result the canvas shows to get its step (`inputIsUnsaved`). False when a run
  /// wouldn't take it now: it couldn't be saved, or the canvas or its mode changed meanwhile.
  /// Another run's preview may cover it by the time this returns; runs take the image beneath
  /// (`canvasSource`).
  func inputSaved() async -> Bool {
    let waitedImage = image, waitedMode = canvasMode
    if let job = unsavedResults.job(showing: waitedImage) {
      await withCheckedContinuation { saveWaiters[job, default: []].append($0) }
    }
    guard let source = canvasSource else { return false }
    return source.image === waitedImage && !source.isPreview && canvasMode == waitedMode
  }

  static let inputNotSavedNote = "The run was cancelled because the canvas changed while its image was being saved."

  /// Generate in Edit mode while the canvas shows a result still being saved: the picture there is
  /// the input the user sees, so the run is queued once it has its step. It then takes the prompt
  /// and settings as they are. There's no selection to add: none can be made on a preview.
  private func generateOnceSaved() {
    waitsForSave = true
    Task {
      let saved = await inputSaved()
      waitsForSave = false
      guard saved else {
        statusNote = Self.inputNotSavedNote
        return
      }
      guard canGenerate else {
        statusNote = "The run didn't start: \(runTargetProblem ?? "there's no model or settings to run with now")."
        return
      }
      queueGeneration()
    }
  }

  /// Generate is waiting for the canvas's picture to be saved (`generateOnceSaved`), and is
  /// disabled meanwhile.
  private(set) var waitsForSave = false
  /// Generate is waiting for a Select selection to be worked out, to add it first: Generate is
  /// disabled meanwhile, so a second press doesn't queue a second run.
  private(set) var waitsForSelection = false
  /// The undo manager of the view that asked for a rerun (Rerun with New Seed), for its
  /// selection's undo step once the model loads.
  @ObservationIgnored weak var rerunUndoManager: UndoManager?
  /// How long Generate waits for a selection before running without it.
  static let selectionWait: Duration = .seconds(30)
  static let selectionTimedOutNote = "The selection took too long to work out, so the run went without it."

  /// Generate can be pressed now (the button and ⌘↩).
  var canPressGenerate: Bool { canGenerate && !waitsForSelection && !waitsForEntries && !waitsForSave }

  /// The window's undo manager, for runs started without one at hand (Use Settings' rerun).
  static var windowUndoManager: UndoManager? {
    #if os(macOS)
      AgentTools.mainWindowUndoManager
    #else
      nil
    #endif
  }

  /// The Select tool has a selection (or one being worked out) that isn't in the mask, on the
  /// image an Edit run would take. In Edit as the user set it: at Strength 100% Edit only takes
  /// effect with a mask, which this is about to make.
  /// A selection that failed counts too (its points still there), so the run says it went without
  /// it.
  var hasPendingSelection: Bool {
    guard canvasMode == .edit, videoModel == nil, canvasClip == nil, let image else { return false }
    if let preview = autoMask.preview { return preview.image === image }
    return autoMask.image === image && (autoMask.isBusy || (autoMask.failure != nil && !autoMask.prompt.isEmpty))
  }

  /// Waits for a selection still being worked out (SAM's decoder, or the image's first encoding),
  /// at most `selectionWait`. False when it gave up: the wait was cancelled (an agent's call) or
  /// ran out of time.
  func settlePendingSelection() async -> Bool {
    let deadline = ContinuousClock.now + Self.selectionWait
    while autoMask.isBusy {
      guard !Task.isCancelled, ContinuousClock.now < deadline,
            (try? await Task.sleep(for: .milliseconds(20))) != nil
      else { return false }
    }
    return true
  }

  /// Puts a waiting Select selection into the mask, as Add does: one “Add Selection” undo step,
  /// the points cleared. Returns a status note when there was one to add and it couldn't be: it
  /// failed or selects nothing (the run goes without it). Where the mask can't be painted (an
  /// older server), it's left alone and Generate follows the usual rules for masks.
  @discardableResult
  func addPendingSelection(undoManager: UndoManager?) -> String? {
    guard hasPendingSelection, !autoMask.isBusy else { return nil }
    guard let preview = autoMask.preview, preview.stroke != nil else {
      let reason = autoMask.failure.map { $0.hasSuffix(".") ? String($0.dropLast()) : $0 } ?? "it selects nothing"
      return "The selection wasn't added to the mask: \(reason). The run went without it."
    }
    guard canPaintMask else { return nil }
    commitAutoMaskPreview(mode: .add, undoManager: undoManager)
    return nil
  }

  /// Queues the run from the screen as it is now. What History doesn't have yet goes in first, so
  /// the run follows it: a moodboard change still settling, entries on their way, and the mask
  /// when it isn't the one the current entry holds (a Mask entry, `maskEntryInput`). A clip's
  /// moodboard and audio on their way back (`loadSettings(of:)`) are waited for before that: the
  /// run doesn't go without them.
  private func queueGeneration() {
    guard canGenerate else { return }
    let inputs = inputsComing?.task
    guard inputs != nil || moodboardChanged || entriesPending > 0 || drawEntryInput() != nil || maskEntryInput() != nil else {
      return queueGenerationNow()
    }
    recordMoodboardChange()
    waitsForEntries = true
    let waitedImage = inputImage, waitedMode = canvasMode
    Task {
      await stageHold?(.recordingEntries)
      if let inputs, await !inputs.value {
        waitsForEntries = false
        statusNote = Self.inputsLostNote
        return
      }
      // What the load said (its model missing, a file that didn't come back) stays past queueing.
      let note = inputs == nil ? nil : statusNote
      await recordEntriesBeforeRun()
      waitsForEntries = false
      guard inputImage === waitedImage, canvasMode == waitedMode else {
        statusNote = "The run was cancelled because the canvas changed while it was being recorded."
        return
      }
      guard canGenerate else {
        statusNote = "The run didn't start: "
          + (runTargetProblem ?? referenceVideoProblem ?? ideogram46Problem ?? "there's no model or settings to run with now.")
        return
      }
      queueGenerationNow()
      if let note { statusNote = note }
    }
  }

  /// The canvas image a run would take now: the one beneath another run's preview, and none in
  /// Generate mode, where a run landing on the canvas changes nothing for the next.
  private var inputImage: CGImage? { effectiveCanvasMode == .edit ? canvasSource?.image : nil }

  private func queueGenerationNow() {
    guard canGenerate, let base = screenRequest() else { return }
    // The canvas image remembers the mask it's queued with now, not when the run is saved (the
    // mask may have changed, or been cleared, by then).
    rememberCanvasMask()
    statusNote = nil
    let takesAudio = videoModel?.takesAudio == true && audio.url != nil
    remember(prompt: prompt)
    // Always random rolls a seed per image; a set seed counts up from itself, as in Draw Things.
    let firstSeed = seed
    var requests: [GenerationEngine.Request] = []
    for index in 0..<max(count, 1) {
      if !seedLocked { rollSeed() }
      var request = base
      request.seed = seedLocked ? firstSeed &+ UInt32(index) : seed
      guard snapshotBoardAudio(&request) else {
        for made in requests { made.audioCopies.forEach(AudioClip.removeSnapshot) }
        errorMessage = "Couldn't copy an audio file on the moodboard for the job, so nothing was queued."
        return
      }
      if takesAudio { request.audio = audio.snapshot() }
      requests.append(request)
    }
    guard !queue.append(requests, currentTensorId: history.currentTensorId, target: runTarget, project: history.project.name).isEmpty
    else {
      errorMessage = JobProjectError.beingDeleted(history.project.name).localizedDescription
      return
    }
    runNext()
    // After `runNext`, which clears the message as a job starts.
    if takesAudio, requests.contains(where: { $0.audio == nil }) {
      errorMessage = "Couldn't copy the audio file, so a queued video runs without it."
    }
  }

  /// The canvas as a run would take it.
  private struct CanvasSnapshot {
    var image: CGImage
    /// `canvasDetail`, with the image it's for.
    var detail: [Project.DetailLayer]
    var step: (project: String, tensorId: Int64)?
    var isImported: Bool
    var isPreview: Bool
    var scale: Double?
    var offset: CGSize
    /// `canvasPaint`, which belongs to `image`.
    var paint: CanvasPaint?
  }

  /// The canvas Edit runs start from: while a preview covers it, what it held before.
  private var canvasSource: CanvasSnapshot? {
    if previewCoversCanvas { return canvasBeforePreview }
    return image.map {
      CanvasSnapshot(
        image: $0, detail: canvasDetail, step: imageStep, isImported: canvasIsImported, isPreview: imageIsPreview,
        scale: canvas.scale, offset: canvas.offset, paint: imageIsPreview ? nil : activePaint)
    }
  }

  /// Queues an agent's request (AgentTools) like Generate: progress, previews and the result show
  /// on the canvas and in the status bar, and Stop or the Queue cancel it. The prompt, inspector
  /// and moodboard are left alone. Cancelling the caller cancels the job. `target` defaults to
  /// this device for its own models; a request taken from the screen (`screenRequest`) passes
  /// Run on, so it runs where Generate would.
  ///
  /// `detached` runs it off the canvas (`JobQueue.Job.detached`): the result is saved to the
  /// project and returned, but no preview or result shows on the canvas and the current step
  /// stays where it is. Progress still shows in the status bar and the Queue. Such a request
  /// brings its own inputs (`CanvasEdit`) and names the step it follows (`parentTensorId`), so
  /// nothing of the screen is written to History for it first. That step is one of `project`'s
  /// (default: the open one). Detached or not, the result is saved into the project it was queued
  /// for (`JobQueue.Job.project`), whichever project is open by the time it ends. The item comes
  /// back with the project it was saved into, renamed or not:
  /// a rename while the job waits closes the `Project` it was queued with (`renameCurrent`), so a
  /// caller looking its project up again, by name or by the object it held, would miss the step.
  func generate(
    forAgent request: GenerationEngine.Request, target: JobTarget? = nil, detached: Bool = false, project: String? = nil,
    progress: @escaping (GenerationEngine.Progress) -> Void
  ) async throws -> (item: HistoryItem, project: Project) {
    if let problem = Ideogram46.problem(request) { throw problem }
    // It follows what History has, as Generate's runs do (`recordEntriesBeforeRun`, which an
    // agent's run from the screen has done before taking it).
    // The project and its step as the call found them: a switch while the entries are written
    // mustn't send the job into the project opened meanwhile.
    let name = project ?? history.project.name
    var current = history.currentTensorId
    if !detached {
      await flushEntries()
      // Written into the same project, the entries may have moved its current step on.
      if history.project.name == name { current = history.currentTensorId }
    }
    // A model only the selected server has runs there; any other runs on this device, as agents
    // choose among this device's models.
    let target = target ?? (models.contains(where: { $0.file == request.model }) ? JobTarget.local : runTarget)
    guard let id = queue.append(
      [request], currentTensorId: current, target: target, fromAgent: true, detached: detached,
      project: name).first
    else { throw JobProjectError.beingDeleted(name) }
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        agentCallbacks[id] = (progress, { continuation.resume(with: $0) })
        runNext()
      }
    } onCancel: {
      Task { @MainActor in self.cancel(id) }
    }
  }

  /// Queues a paired device's request (`RemoteServer`), labelled with its name. Progress shows in
  /// the status bar but never on the canvas, and the output goes to `completion` rather than into
  /// the project. Returns the job's id, for `cancel(_:)`.
  func runForDevice(
    _ request: GenerationEngine.Request, frames: [CGImage] = [], device: String,
    progress: @escaping (GenerationEngine.Progress) -> Void,
    completion: @escaping (Result<GenerationEngine.Output, Error>) -> Void
  ) -> UUID {
    let id = queue.append(request, remoteDevice: device)
    deviceCallbacks[id] = (progress, completion)
    deviceFrames[id] = frames
    runNext()
    return id
  }

  /// Queues `request` for `target`, for scripted checks that need inputs Generate takes from the
  /// screen.
  func queueForCheck(_ request: GenerationEngine.Request, target: JobTarget) async {
    // It follows what History has, as Generate's runs do.
    await flushEntries()
    queue.append([request], currentTensorId: history.currentTensorId, target: target, project: history.project.name)
    runNext()
  }

  /// Starts what can start: the next job for this device when none is running, and the next for
  /// each server not running one.
  func runNext() {
    #if os(iOS)
      // A job can end after the app went to the background: don't bring it back at the next launch.
      defer { if savedForBackground { saveQueue() } }
    #endif
    defer { syncBackgroundTask() }
    for job in queue.startRemote() { run(job) }
    if let job = queue.startNext() { run(job) }
  }

  /// Keeps the background task in step with the queue. Called as jobs start and end and as they
  /// make progress.
  private func syncBackgroundTask() {
    #if os(iOS)
      if (queue.running != nil) != engineIsGenerating, GenerationEngine.setEngineGenerating(!engineIsGenerating) {
        engineIsGenerating.toggle()
      }
      guard let job = queue.running else {
        backgroundTask.end()
        backgroundJob = nil
        backgroundJobsDone = 0
        return
      }
      if job.id != backgroundJob {
        if backgroundJob != nil { backgroundJobsDone += 1 }
        backgroundJob = job.id
      }
      let text = backgroundTaskText(for: job)
      let jobs = backgroundJobsDone + 1 + (queue.isPaused ? 0 : localJobsWaiting)
      let fraction = Double(step) / Double(max(totalSteps, 1))
      backgroundTask.update(
        completed: (Double(backgroundJobsDone) + min(fraction, 1)) / Double(jobs), title: text.title,
        subtitle: text.subtitle)
    #endif
  }

  #if os(iOS)
    /// The background task is about GPU work here; a job on a server needs none.
    private var localJobsWaiting: Int { queue.waiting.count { $0.target == .local } }

    /// What the system's display says about the queue.
    private func backgroundTaskText(for job: JobQueue.Job) -> (title: String, subtitle: String) {
      let title =
        if job.export != nil {
          "Exporting a video"
        } else if job.request?.colorMatch != nil {
          "Matching colors"
        } else if job.request?.edit != nil {
          "Saving an edit"
        } else if job.request?.depthMap != nil {
          "Making a depth map"
        } else if job.request?.snapback != nil {
          "Keeping unchanged pixels"
        } else if job.request?.configuration.videoModel != nil {
          "Generating a video"
        } else {
          "Generating images"
        }
      let jobs = backgroundJobsDone + 1 + (queue.isPaused ? 0 : localJobsWaiting)
      let subtitle =
        jobs > 1 ? "\(backgroundJobsDone + 1) of \(jobs)" : "Step \(step) of \(max(totalSteps, step))"
      return (title, subtitle)
    }

    /// The task can start after the app already went to the background and held the queue.
    private func backgroundTaskStarted() {
      syncBackgroundTask()
      guard pausedForBackground else { return }
      pausedForBackground = false
      setQueuePaused(false)
    }

    /// The system ended the background task: hold the queue as if the app had gone to the
    /// background without one, with the running generation back in front to run again. In the
    /// foreground the user may have stopped it from the system's display, so it stays paused
    /// until they resume it.
    private func backgroundTaskExpired() {
      if !AppLifecycle.isActive { pausedForBackground = true }
      queue.isPaused = true
      // A job on a server has nothing to stop here, and carries on there.
      guard queue.running != nil else { return }
      queue.returnRunningToFront()
      cancel()
    }
  #endif

  /// A running job's progress, for the Queue. The status bar and canvas show one run at a time, the
  /// foreground one (`foregroundJobID`), which is what the shared state below describes; jobs on
  /// servers also keep their own here, so one can take over when the foreground run ends.
  struct RunProgress {
    var message = "Preparing…"
    var step = 0
    var totalSteps = 0
    var preview: CGImage?
    var previewFrames: [CGImage] = []
    var transfer: (title: String, fraction: Double)?
    var startedAt = Date()
  }

  private(set) var remoteRuns: [UUID: RunProgress] = [:]
  /// The run the status bar, canvas and Stop are about: the one on this device, else a server's.
  private(set) var foregroundJobID: UUID?
  private var runTasks: [UUID: Task<Void, Never>] = [:]

  func runProgress(of job: JobQueue.Job) -> RunProgress? {
    if job.id == foregroundJobID {
      var progress = RunProgress(step: step, totalSteps: totalSteps, preview: livePreview, previewFrames: livePreviewFrames, transfer: transfer)
      if let runStartedAt { progress.startedAt = runStartedAt }
      return progress
    }
    return remoteRuns[job.id]
  }

  /// Sets up a run's progress, taking the foreground if it's this device's or nothing else has it.
  /// A detached job (`JobQueue.Job.detached`) has the foreground only while no other run wants
  /// it, for the status bar alone: the canvas never follows it. So it never takes the foreground
  /// from another run (a server's run there may have its preview on the canvas, which it must go
  /// on showing and then replace with its result), and it hands it to any other run that begins
  /// (a server's, started while an agent's edit runs here: its previews and result belong on the
  /// canvas, and Stop is about it). Either way the detached job keeps its progress under its own
  /// id, as a server's does, for the Queue and for taking the foreground back once that run ends
  /// (`adoptRemoteRun`).
  func beginRun(_ job: JobQueue.Job, message: String, totalSteps: Int, startedAt: Date = Date()) {
    let yields = job.detached && foregroundJobID != nil
    if job.target != .local || yields {
      remoteRuns[job.id] = RunProgress(message: message, totalSteps: totalSteps, startedAt: startedAt)
    }
    var takesOver = false
    if !job.detached, let detached = foregroundJob, detached.detached {
      takesOver = true
      var progress = RunProgress(step: step, totalSteps: self.totalSteps, preview: livePreview, previewFrames: livePreviewFrames, transfer: transfer)
      if case .running(let shown) = phase { progress.message = shown }
      if let runStartedAt { progress.startedAt = runStartedAt }
      remoteRuns[detached.id] = progress
      // The status bar's preview is the run's that has the foreground.
      livePreview = nil
      livePreviewFrames = []
    }
    guard (job.target == .local && !yields) || foregroundJobID == nil || takesOver else { return }
    foregroundJobID = job.id
    errorMessage = nil
    phase = .running(message)
    transfer = nil
    step = 0
    self.totalSteps = totalSteps
    runStartedAt = startedAt
    samplingStart = nil
    lastStepAt = nil
  }

  #if DEBUG
    /// Shows a run at `step`, for layout checks (`LayoutStage`).
    func stageStep(_ step: Int) { self.step = step }
  #endif

  func setRunMessage(_ message: String, _ job: JobQueue.Job) {
    // Only a run with progress of its own has an entry (`beginRun`).
    remoteRuns[job.id]?.message = message
    if job.id == foregroundJobID { phase = .running(message) }
  }

  /// A task for `job`, which `cancel` reaches. Assigned before the task's body can run: both are on
  /// the main actor.
  func track(_ task: Task<Void, Never>, for job: JobQueue.Job) {
    runTasks[job.id] = task
    if job.id == foregroundJobID { generationTask = task }
  }

  /// Records a run's progress under its own id, when it keeps its own (`beginRun`): a server's,
  /// or a detached job's that started behind another run.
  private func noteRemoteProgress(_ progress: GenerationEngine.Progress, _ job: JobQueue.Job) {
    guard var run = remoteRuns[job.id] else { return }
    switch progress {
    case .preview(let preview, let step, let total):
      run.preview = preview
      run.previewFrames = []
      run.step = step
      run.totalSteps = total
    case .previewFrames(let frames, let step, let total):
      run.preview = frames.first
      run.previewFrames = frames
      run.step = step
      run.totalSteps = total
    case .upscaling(let message, let step, let total):
      run.message = message
      run.step = step
      run.totalSteps = total
    case .state(let state):
      run.message = Self.describe(state)
      run.transfer = Self.transfer(in: state)
      if case .generating(let step, let total) = state {
        run.step = step
        run.totalSteps = total
      }
    }
    remoteRuns[job.id] = run
  }

  private static func transfer(in state: MediaGenerationPipeline.State) -> (title: String, fraction: Double)? {
    switch state {
    case .uploading(let sent, let total): (title: "Uploading", fraction: total > 0 ? Double(sent) / Double(total) : 0)
    case .downloading(let received, let total): (title: "Downloading", fraction: total > 0 ? Double(received) / Double(total) : 0)
    default: nil
    }
  }

  /// The running job the status bar and canvas are about (`foregroundJobID`).
  private var foregroundJob: JobQueue.Job? {
    guard let foregroundJobID else { return nil }
    return queue.running?.id == foregroundJobID ? queue.running : queue.runningRemote.first { $0.id == foregroundJobID }
  }

  /// Whether the status bar is about a job the canvas doesn't follow (`isOffCanvas`): a detached
  /// one, or one of a project that isn't open. There's no run to go back to on it, or to stop
  /// following.
  var foregroundRunIsOffCanvas: Bool { foregroundJob.map(isOffCanvas) == true }

  /// With nothing in the foreground, the status bar and canvas go to a job still on a server,
  /// else the status bar to a detached job on this device that started behind the run just ended.
  /// Not to one whose save has ended: it has nothing left to show or stop.
  private func adoptRemoteRun() {
    let waitingLocal = queue.running.flatMap { remoteRuns[$0.id] != nil ? $0 : nil }
    let others = queue.runningRemote + (waitingLocal.map { [$0] } ?? [])
    guard foregroundJobID == nil, let job = others.first(where: { !unsavedResults.hasEnded(job: $0.id) }),
          let run = remoteRuns[job.id]
    else { return }
    foregroundJobID = job.id
    generationTask = runTasks[job.id]
    phase = .running(run.message)
    transfer = run.transfer
    step = run.step
    totalSteps = run.totalSteps
    runStartedAt = run.startedAt
    samplingStart = nil
    lastStepAt = nil
    livePreview = run.preview
    livePreviewFrames = run.previewFrames
    if canvasFollowsRun, !isOffCanvas(job), let preview = run.preview { coverCanvas(with: preview) }
  }

  /// Saves one result at a time. Results from servers arrive whenever they're ready, alongside a
  /// local run's, and saving reads and writes the project's steps across several awaits.
  private var saving: Task<Void, Never>?

  func oneSaveAtATime<T: Sendable>(_ work: @escaping @MainActor () async throws -> T) async throws -> T {
    let previous = saving
    let task = Task { @MainActor in
      await previous?.value
      return try await work()
    }
    saving = Task { _ = try? await task.value }
    return try await task.value
  }

  private func run(_ job: JobQueue.Job) {
    if let export = job.export { return run(export, job: job) }
    guard let request = job.request else { return }
    if let match = request.colorMatch { return run(match, request: request, job: job) }
    if let edit = request.edit { return runEdit(edit, request: request, job: job) }
    if let depth = request.depthMap { return runDepthMap(depth, request: request, job: job) }
    if let snapback = request.snapback { return runKeepUnchanged(snapback, request: request, job: job) }
    let startedAt = Date()
    beginRun(job, message: "Preparing…", totalSteps: request.configuration.steps, startedAt: startedAt)
    let backend = self.backend(for: job.target)
    // Style thumbnails and agents answer callers a quit ends, so there's nothing to come back to.
    // An upscale's output still needs its soundtrack from the source clip here.
    let keepsRemoteJob = job.target != .local && job.styleThumbnail == nil && !job.fromAgent && request.upscale == nil
    let task = Task {
      // Gets its reference video's frames once it starts.
      var request = request
      var status = JobQueue.Job.Status.cancelled
      var inputTensorId: Int64?
      var tipTensorId: Int64?
      var inOpenProject = true
      do {
        // Every job reads from and saves into the project it was queued in (`JobQueue.Job.project`),
        // whichever is open: its step ids are that project's. A paired device's job and a style
        // thumbnail have none; they save nowhere.
        if job.project != nil { _ = try project(for: job) }
        timingRecorders[job.id] = GenerationTimingRecorder(startedAt: startedAt)
        let progress: @Sendable (GenerationEngine.Progress) -> Void = { progress in
          let arrived = Date()
          Task { @MainActor in
            if case .state(let state) = progress { self.timingRecorders[job.id]?.note(state, at: arrived) }
            guard !self.unsavedResults.isFinished(job: job.id) else { return }
            self.noteRemoteProgress(progress, job)
            if job.id == self.foregroundJobID {
              self.handle(progress, showsOnCanvas: job.remoteDevice == nil && !self.isOffCanvas(job))
            }
            self.agentCallbacks[job.id]?.progress(progress)
            self.deviceCallbacks[job.id]?.progress(progress)
          }
        }
        // Reference clips' frames and sound are read now, not when the job was queued. A paired
        // device's job brings them, and one resumed at its server has them there.
        if job.remoteDevice == nil, !job.resumesRemoteJob {
          let local = !(backend is RemoteBackend)
          if let reference = request.referenceVideo, reference.frameCount == 0 {
            request.referenceVideo = try await prepared(reference, configuration: request.configuration, job: job, local: local)
          }
          for (index, entry) in request.references.enumerated() {
            if case .clip(let clip) = entry, clip.frameCount == 0 {
              request.references[index] = .clip(try await prepared(clip, configuration: request.configuration, job: job, local: local))
            }
          }
        }
        var output: GenerationEngine.Output
        if let imageUpscale = request.imageUpscale, let image = request.canvas {
          setRunMessage("Upscaling…", job)
          output = try await upscaled(image: image, as: imageUpscale, request: request, progress: progress)
        } else if job.remoteDevice != nil, request.upscale != nil {
          // A device's frames came with its job; its source clip isn't in any project here.
          output = try await backend.upscale(request, frames: deviceFrames.removeValue(forKey: job.id) ?? [], progress: progress)
        } else if let upscale = request.upscale {
          output = try await upscaled(request, upscale, job: job, on: backend, progress: progress)
        } else if let remote = backend as? RemoteBackend, keepsRemoteJob, case .remote(let server) = job.target {
          // Kept until it's saved below, so a quit in between loses nothing.
          if job.resumesRemoteJob {
            output = try await remote.resume(job: job.id, request: request, progress: progress)
          } else {
            await clientJobs.add(request, job: job.id, server: server, project: try project(for: job).name)
            output = try await remote.generate(request, job: job.id, acknowledges: false, progress: progress)
          }
        } else {
          output = try await backend.generate(request, progress: progress)
        }
        // The frames aren't needed past the run, and a long clip's are hundreds of megabytes.
        request.referenceVideo = request.referenceVideo?.released
        request.references = request.references.map { entry in
          if case .clip(let clip) = entry { return .clip(clip.released) }
          return entry
        }
        // A paired device's job goes back to it, not into the project.
        if job.remoteDevice != nil {
          status = .ranForDevice
          deviceCallbacks.removeValue(forKey: job.id)?.completion(.success(output))
          finish(job, status: status)
          return
        }
        // A style thumbnail goes back to the Styles screen, not into the project.
        if job.styleThumbnail != nil {
          guard let made = output.frames.first.flatMap(ImageTensor.cgImage(from:)) else {
            throw CocoaError(.fileWriteUnknown)
          }
          status = .madeThumbnail
          thumbnailCallbacks.removeValue(forKey: job.id)?(.success(made))
          finish(job, status: status)
          return
        }
        // A refined region goes back into the image it came from, here, where its project is.
        var refined: RefinedStep?
        var mergedOrigin: CGPoint?
        if let merge = request.merge, !output.isVideo, let frame = output.frames.first {
          setRunMessage("Merging into the image…", job)
          // Paint is only the run's input: a zoomed refine blends over the frame without it. A job
          // restored from a saved queue doesn't have that frame: it's drawn again from the source
          // with its step's detail layers, as the job drew it (`RefineInputs.make`).
          var unpainted = merge.unpaintedInput
          if merge.painted, unpainted == nil {
            var detail: [Project.DetailLayer] = []
            if let id = merge.sourceTensorId { detail = await history.detailLayers(tensorId: id, in: try project(for: job)) }
            unpainted = CanvasState.render(merge.source, placement: merge.placement, detail: detail)
          }
          let merged = try await CanvasMerge.merged(
            frame, into: merge, input: merge.painted ? unpainted : request.canvas, maskBlur: Double(request.configuration.maskBlur),
            maskBlurOutset: request.configuration.maskBlurOutset)
          output.frames = OutputFrames([merged.tensor])
          refined = merged.step
          mergedOrigin = merged.sourceOrigin
        }
        let returnedAt = Date()
        // Runs on a server report the server's states, so their timings would mislead.
        var timings = job.target == .local ? timingRecorders[job.id]?.timings(returnedAt: returnedAt) : nil
        // A merged refine shows as its project shows it: its whole canvas, transparent where empty.
        let picture: CGImage? = if let composite = refined?.composite { composite } else { await Self.picture(of: output) }
        if output.isVideo {
          setRunMessage("Saving \(output.frames.count) frames…", job)
        } else if let picture {
          showUnsaved(
            UnsavedResults.Result(
              image: picture, refined: request.merge.flatMap { merge in mergedOrigin.map { (merge, $0) } }),
            of: job)
        }
        // A detached job's result is saved and returned, never shown or made current; nor is one
        // saved into a project that isn't open.
        let lands = { if case .land = self.ending(of: job, saved: true) { true } else { false } }
        let history = history
        // The mask painted on the source stays with the result, moved as the image grew.
        let keptMask = mergedOrigin.flatMap { origin in request.merge?.canvasMask?.translated(by: origin) }
        // A Stop once the output is here still saves it, as it always has; a delete's cancel doesn't
        // (`project(for:)` refuses the job inside the save).
        let (item, savedInto) = try await oneSaveAtATime {
          // Found again now: a rename since it started closed the project it would have saved into
          // (`renameCurrent`), and the job follows it to the new name.
          let into = try self.project(for: job)
          let item = try await history.save(
            output, request: request, startedAt: startedAt, finishedAt: Date(), timings: timings,
            refined: refined, resultMask: keptMask, into: into, makeCurrent: lands)
          return (item, into)
        }
        if timings != nil {
          timings?.save = Date().timeIntervalSince(returnedAt)
          timings?.total = Date().timeIntervalSince(startedAt)
          queue.setTimings(timings, id: job.id)
        }
        // Saved into a project that isn't open now, it's no step of this screen's.
        inOpenProject = savedInto === history.project
        if inOpenProject { lastSavedTensorId = item.tensorId }
        let finished = picture ?? runProgress(of: job)?.preview
        // Its own frame, or the detail carried from its source, whatever the zoom.
        let detail = refined?.layers != nil ? await history.detailLayers(tensorId: item.tensorId, in: savedInto) : []
        endSave(of: job, saved: true) { places in
          imageStep = (history.project.name, item.tensorId)
          // The result takes the preview's place: the image beneath it is the run's input, no
          // longer the canvas's (its mask and Select steps went with the step change above).
          canvasBeforePreview = nil
          previewCoversCanvas = false
          canvasIsImported = false
          if let finished { image = finished }
          if let merge = request.merge, let mergedOrigin, let finished {
            if places {
              keepRefinePlacement(
                merge: merge, sourceOrigin: mergedOrigin, resultSize: CGSize(width: finished.width, height: finished.height))
            }
            canvasMask = keptMask
            // The result starts with the mask it was made with hidden: it's there to use again,
            // but the next run doesn't take it unless it's shown.
            layersHidden = keptMask != nil
            // Saved with it just now (`HistoryStore.save`).
            landedLayersHidden = (item.tensorId, layersHidden)
          } else if places {
            canvas.zoomToFit()
          }
          if finished == nil { canvasImageDidNotLoad("The result couldn't be shown.") }
          // Saved with it just now (or none, for a result that isn't merged).
          landedMask = (item.tensorId, canvasMask)
          maskPendingTensorId = nil
          // Any paint went into the result.
          landedPaint = (item.tensorId, nil)
          paintPendingTensorId = nil
          setCanvasDetail(detail)
        }
        // Into its own project's timeline, open or not (named as it's called now).
        if var placement = request.placement, item.isVideo {
          placement.project = savedInto.name
          timelines.place(item, at: placement, in: savedInto)
        }
        await stageHold?(.writingOutput)
        if let failure = await history.writeToOutputFolder(item, image: finished, in: inOpenProject ? nil : savedInto) {
          errorMessage = failure
        }
        saveSession()
        FinishedNotice.post(
          prompt: request.prompt, seconds: item.sidecar.durationSeconds, isVideo: item.isVideo)
        status = .finished(tensorId: item.tensorId)
        // Reused by later jobs of the same project only (`JobQueue.savedInputs`).
        inputTensorId = item.inputTensorId
        tipTensorId = item.clip?.frames.last
        agentCallbacks.removeValue(forKey: job.id)?.completion(.success((item, savedInto)))
        if keepsRemoteJob, let remote = backend as? RemoteBackend {
          clientJobs.remove(job.id)
          // The server keeps a clip's frames a while, so upscaling it there needn't send them back.
          if output.isVideo, case .remote(let server) = job.target {
            clientJobs.rememberClip(tensorId: item.tensorId, project: savedInto.name, server: server, job: job.id)
          }
          await stageHold?(.acknowledging)
          await remote.acknowledge(job: job.id)
        }
      } catch is CancellationError {
        // Stopped; keep the last preview on the canvas (when it's showing the run).
        agentCallbacks.removeValue(forKey: job.id)?.completion(.failure(CancellationError()))
        thumbnailCallbacks.removeValue(forKey: job.id)?(.failure(CancellationError()))
        deviceCallbacks.removeValue(forKey: job.id)?.completion(.failure(CancellationError()))
        if keepsRemoteJob { clientJobs.remove(job.id) }
      } catch {
        // A paired device's failure is reported to it, not as an error on this screen.
        if job.remoteDevice == nil { errorMessage = error.localizedDescription }
        status = .failed(error.localizedDescription)
        if keepsRemoteJob { clientJobs.remove(job.id) }
        agentCallbacks.removeValue(forKey: job.id)?.completion(.failure(error))
        thumbnailCallbacks.removeValue(forKey: job.id)?(.failure(error))
        deviceCallbacks.removeValue(forKey: job.id)?.completion(.failure(error))
      }
      finish(job, status: status, inputTensorId: inputTensorId, tipTensorId: tipTensorId, inOpenProject: inOpenProject)
    }
    track(task, for: job)
  }

  /// The first frame of `output` as an image, made off the main actor.
  @concurrent private static func picture(of output: GenerationEngine.Output) async -> CGImage? {
    output.frames.first.flatMap(ImageTensor.cgImage(from:))
  }

  /// Shows `job`'s finished picture while it's saved, wherever its previews show: on the canvas when
  /// that follows the run, and in the status bar and Queue. `endSave` then lands it with its step, or
  /// takes it off again.
  private func showUnsaved(_ result: UnsavedResults.Result, of job: JobQueue.Job) {
    unsavedResults.add(result, job: job.id)
    remoteRuns[job.id]?.preview = result.image
    remoteRuns[job.id]?.message = "Saving…"
    guard job.id == foregroundJobID else { return }
    if phase != .cancelling { phase = .running("Saving…") }
    livePreview = result.image
    if canvasFollowsRun { coverCanvas(with: result.image) }
  }

  /// What the canvas does if `job`'s save ends now (`UnsavedResults.ending`).
  private func ending(of job: JobQueue.Job, saved: Bool) -> UnsavedResults.Ending {
    unsavedResults.ending(
      of: job.id, saved: saved, offCanvas: isOffCanvas(job), follows: canvasFollowsRun && job.id == foregroundJobID,
      preview: imageIsPreview ? image : nil)
  }

  /// The one place `job`'s result stops being unsaved (`showUnsaved`), in a single turn: `land` puts
  /// it on the canvas with its step (given whether to place it too), or its picture comes off, and
  /// what waited for it goes on. The run may go on for a while (the output folder, its server), with
  /// nothing more for the canvas. Does nothing the second time.
  private func endSave(of job: JobQueue.Job, saved: Bool, land: (_ places: Bool) -> Void = { _ in }) {
    guard !unsavedResults.hasEnded(job: job.id) else { return }
    switch ending(of: job, saved: saved) {
    case .land(let places): land(places)
    case .takeOff: takeOffUnsavedResult()
    case .leave: break
    }
    unsavedResults.end(job: job.id)
    for waiter in saveWaiters.removeValue(forKey: job.id) ?? [] { waiter.resume() }
  }

  /// Why a job couldn't read from or save into its project (`JobQueue.Job.project`).
  nonisolated enum JobProjectError: LocalizedError {
    case missing(String)
    case beingDeleted(String)

    var errorDescription: String? {
      switch self {
      case .missing(let name): "The project “\(name)” the job was queued in is no longer there (renamed outside Atelier, or deleted), so the result wasn't saved."
      case .beingDeleted(let name): "The project “\(name)” is being deleted, so nothing more can be queued for it."
      }
    }
  }

  /// The project `job` reads from and saves into (`JobQueue.Job.project`), under the name it has
  /// now: the queue's copy of the job follows a rename (`JobQueue.renameProject`), the run's own
  /// copy from when it started doesn't. Held (`pinnedProjects`) until the project's last job
  /// ends, so a run of jobs for a project that isn't open opens it once. Called when the job
  /// starts and again right before it saves, so a rename between the two is followed and a
  /// delete stops it.
  func project(for job: JobQueue.Job) throws -> Project {
    // Its project was deleted (`deleteProject`), which cancelled it: a run that gets as far as
    // reading or saving before it stops ends cancelled too, rather than writing into the file as
    // it goes, or into a later project of the same name. Asked before the name is looked up, which
    // after the delete may be a new project's.
    if cancelledForDelete.contains(job.id) || queue.isProjectDeleted(job.id) { throw CancellationError() }
    guard let name = queue.projectName(of: job.id) ?? job.project else { throw JobProjectError.missing("") }
    guard !history.isBeingDeleted(name), let project = history.project(named: name), project.isOpen else {
      throw JobProjectError.missing(name)
    }
    pinnedProjects[name] = project
    return project
  }

  /// Projects with a job running or waiting, by name, held open while they do (`project(for:)`):
  /// let go, each would shut down and checkpoint between one job and the next.
  @ObservationIgnored private var pinnedProjects: [String: Project] = [:]
  /// Running jobs `deleteProject` cancelled, until they end (`finish`): none may read or save any
  /// more, however long it takes them to stop (a video's decode, a server's transfer).
  @ObservationIgnored private var cancelledForDelete: Set<UUID> = []
  /// Projects `deleteProject` is deleting: nothing more may be queued for them (`acceptsProject`).
  @ObservationIgnored private var deletingProjects: Set<String> = []

  /// Lets go of the projects no job yet to end is for.
  private func releasePinnedProjects() {
    let used = Set(queue.unfinished.compactMap(\.project))
    pinnedProjects = pinnedProjects.filter { used.contains($0.key) }
  }

  /// Whether `job` is for the project that's open now (`JobQueue.Job.project`), by its current name.
  func jobProjectIsOpen(_ job: JobQueue.Job) -> Bool {
    (queue.projectName(of: job.id) ?? job.project) == history.project.name
  }

  /// Whether `job`'s previews and result stay off the canvas: a detached job's, and any of a
  /// project that isn't open (its result is a step of that project, not this screen's). A paired
  /// device's job and a style thumbnail, which have no project, are as before.
  func isOffCanvas(_ job: JobQueue.Job) -> Bool {
    job.detached || cancelledForDelete.contains(job.id) || (job.project != nil && !jobProjectIsOpen(job))
  }

  /// Ends the running job and starts the next.
  func finish(
    _ job: JobQueue.Job, status: JobQueue.Job.Status, inputTensorId: Int64? = nil, tipTensorId: Int64? = nil,
    inOpenProject: Bool = true
  ) {
    // A save that ended has said so already (`run`): this one failed, was stopped, or never was.
    endSave(of: job, saved: false)
    unsavedResults.forget(job: job.id)
    // Whether it showed on the canvas, asked before it leaves the running jobs.
    let offCanvas = isOffCanvas(job)
    queue.finishRunning(status, id: job.id, inputTensorId: inputTensorId, tipTensorId: tipTensorId, inOpenProject: inOpenProject)
    cancelledForDelete.remove(job.id)
    releasePinnedProjects()
    timingRecorders[job.id] = nil
    remoteRuns[job.id] = nil
    runTasks[job.id] = nil
    deviceFrames[job.id] = nil
    // Another run's ending doesn't touch what the status bar and canvas are showing.
    guard job.id == foregroundJobID else { return runNext() }
    foregroundJobID = nil
    phase = .idle
    transfer = nil
    generationTask = nil
    runStartedAt = nil
    // A detached job, or one of a project that isn't open, never covered the canvas
    // (`coverCanvas`), so whatever covers it isn't its to clear. Nor is another run's result still
    // being saved: what's beneath comes back if that fails.
    if !offCanvas, !canvasShowsUnsavedResult {
      canvasBeforePreview = nil
      previewCoversCanvas = false
    }
    livePreview = nil
    livePreviewFrames = []
    runNext()
    adoptRemoteRun()
    // Once the queue is empty, the next run shows on the canvas again. A detached job doesn't
    // count: the canvas follows none while only it runs, so your next Generate shows there. Any
    // non-detached job still waiting behind it (yours, an agent's generate, a paired device's)
    // keeps what you chose (you looked away during the run before), as it would with no detached
    // job between them.
    let ownRunLeft = queue.waiting.contains { !isOffCanvas($0) } || queue.runningRemote.contains { !isOffCanvas($0) }
    if generationTask == nil || (foregroundRunIsOffCanvas && !ownRunLeft) { canvasFollowsRun = true }
  }

  /// Queues a style thumbnail (StyleStore) like Generate, with progress and previews in the status
  /// bar, and returns its image. It isn't saved to the project. Cancelling the caller cancels
  /// the job.
  func generateStyleThumbnail(_ request: GenerationEngine.Request, style: String) async throws -> CGImage {
    // It saves into no project.
    let id = queue.append([request], currentTensorId: nil, target: runTarget, styleThumbnail: style, project: nil)[0]
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        thumbnailCallbacks[id] = { continuation.resume(with: $0) }
        runNext()
      }
    } onCancel: {
      Task { @MainActor in self.cancel(id) }
    }
  }

  /// Queues an upscaled timeline export of the current project's, after what's already queued.
  func queue(_ export: TimelineExportJob) {
    guard queue.append(export, target: runTarget, project: history.project.name) != nil else {
      errorMessage = JobProjectError.beingDeleted(history.project.name).localizedDescription
      return
    }
    runNext()
  }

  /// Runs an export job, its progress in the status bar like a generation's.
  private func run(_ export: TimelineExportJob, job: JobQueue.Job) {
    beginRun(job, message: "Exporting “\(export.title)” upscaled…", totalSteps: 1_000)
    if export.upscale.method == .h3 { expectedRun = (job.id, export.estimatedSeconds) }
    let backend = backend(for: job.target)
    let task = Task {
      var status = JobQueue.Job.Status.cancelled
      do {
        try await export.run(backend: backend) { fraction in
          Task { @MainActor in
            self.remoteRuns[job.id]?.step = Int(fraction * 1_000)
            guard job.id == self.foregroundJobID, self.phase != .cancelling else { return }
            if Int(fraction * 1_000) != self.step { self.lastStepAt = Date() }
            self.step = Int(fraction * 1_000)
            self.syncBackgroundTask()
          }
        }
        status = .exported(export.destination)
      } catch is CancellationError {
        export.discardPlaceholder()
      } catch {
        export.discardPlaceholder()
        if (error as? AVError)?.code != .operationCancelled {
          errorMessage = "Couldn't export: \(error.localizedDescription)"
          status = .failed(error.localizedDescription)
        }
      }
      finish(job, status: status)
    }
    track(task, for: job)
  }

  /// Queues upscaling `item`, a clip, `scale` times with `method` (FlashVSR+ as `variant`, ReCaVSR
  /// and Kandinsky VSR with `weights`, SeedVR2 with `seedVR2Model`, H3 with `h3`; ×2.25 only for
  /// Kandinsky VSR). The result is a new clip after it, with its model, prompt, seed and settings at the
  /// new size.
  func upscale(
    _ item: HistoryItem, method: ClipUpscale.Method, scale: Double,
    variant: FlashVSRFiles.Variant = .turbo, weights: ReCaVSRFiles.Weights = .full, seedVR2Model: String = "",
    h3: H3UpscaleSettings = H3UpscaleSettings(), frameLimit: Int? = nil
  ) async {
    let target = runTarget
    guard let request = await clipUpscaleRequest(
      item, method: method, scale: scale, variant: variant, weights: weights, seedVR2Model: seedVR2Model,
      h3: h3, frameLimit: frameLimit, target: target)
    else { return }
    statusNote = nil
    queue.append([request], currentTensorId: history.currentTensorId, target: target, project: history.project.name)
    runNext()
  }

  /// The request `upscale(_:method:scale:…)` queues for `item` to run on `target`, whose backend
  /// gives the model's configuration; nil when `item` isn't a clip or there's no configuration to
  /// start from.
  func clipUpscaleRequest(
    _ item: HistoryItem, method: ClipUpscale.Method, scale: Double, variant: FlashVSRFiles.Variant = .turbo,
    weights: ReCaVSRFiles.Weights = .full, seedVR2Model: String = "", h3: H3UpscaleSettings = H3UpscaleSettings(),
    frameLimit: Int? = nil, target: JobTarget
  ) async -> GenerationEngine.Request? {
    guard item.isVideo else { return nil }
    let sidecar = item.sidecar
    let model = sidecar.model
    var configuration: PipelineConfiguration
    if let loaded = try? await backend(for: target).loadPipeline(for: model) {
      configuration = ModelDefaults.recommended(for: model, configuration: loaded)
    } else if let settings {
      configuration = settings
    } else {
      return nil
    }
    SettingsRegistry.apply(dump: sidecar.configuration, to: &configuration)
    // Not a generation: the VAE picked for Create doesn't go with it (nor does the step's).
    configuration.autoencoder = nil
    let source = Self.clipSize(of: item)
    let size = ClipUpscale.outputSize(width: source.width, height: source.height, scale: scale, method: method)
    configuration.width = size.width
    configuration.height = size.height
    var request = GenerationEngine.Request(
      model: model, prompt: sidecar.prompt, negativePrompt: sidecar.negativePrompt,
      seed: sidecar.seed, configuration: configuration)
    request.parentTensorId = HistoryStore.tip(of: item)
    let split = ClipUpscale.split(scale)
    request.upscale = ClipUpscale(
      method: method, scale: split.scale, sourceTensorId: item.tensorId, frameLimit: frameLimit,
      variant: method == .flashVSR ? variant : nil,
      weights: method == .recaVSR || method == .kandinskyVSR ? weights : nil, fractionalScale: split.fractionalScale,
      seedVR2Model: method == .seedVR2 ? seedVR2Model : nil, h3: method == .h3 ? h3 : nil)
    return request
  }

  /// Upscale… on the canvas image is choosing how.
  var upscalingCanvasImage = false

  /// Upscale… on the video playing on the canvas is choosing how.
  var upscalingCanvasClip: HistoryItem?

  /// Whether the canvas holds an image Upscale… can take: a finished one, not a playing video.
  var canUpscaleCanvasImage: Bool { image != nil && !imageIsPreview && canvasClip == nil }

  /// Queues upscaling the canvas image. The result is a new History entry after it.
  func upscaleCanvasImage(_ upscale: ImageUpscale) {
    guard let source = canvasUpscaleSource else { return }
    self.upscale(image: source.image, item: source.item, as: upscale)
  }

  /// What Upscale… on the canvas image upscales: the image as it leaves the canvas, and its step
  /// when it's a saved image. A sketch comes with its strokes and no item: it's an entry, so the
  /// image goes in as one from outside. Nil when Upscale… is off (`canUpscaleCanvasImage`).
  var canvasUpscaleSource: (image: CGImage, item: HistoryItem?)? {
    guard canUpscaleCanvasImage, let image = canvasExportImage else { return nil }
    return (image, imageItem)
  }

  /// Queues upscaling `image`, which is `item` when it's a saved image; a frame of a video or an
  /// imported image has no settings of its own to carry, and goes after the current step.
  func upscale(image: CGImage, item: HistoryItem?, as upscale: ImageUpscale) {
    guard let request = imageUpscaleRequest(image: image, item: item, as: upscale) else { return }
    statusNote = nil
    queue.append([request], currentTensorId: history.currentTensorId, target: .local, project: history.project.name)
    runNext()
  }

  /// The request `upscale(image:item:as:)` queues, which always runs on this device; nil when
  /// there are no settings or model to start from.
  func imageUpscaleRequest(image: CGImage, item: HistoryItem?, as upscale: ImageUpscale) -> GenerationEngine.Request? {
    let source = item?.isVideo == true ? nil : item
    guard var configuration = settings, let model = source?.sidecar.model ?? selectedModel else { return nil }
    if let source { SettingsRegistry.apply(dump: source.sidecar.configuration, to: &configuration) }
    // Not a generation: the VAE picked for Create doesn't go with it (nor does the step's).
    configuration.autoencoder = nil
    let size = upscale.outputSize(width: image.width, height: image.height)
    configuration.width = size.width
    configuration.height = size.height
    var request = GenerationEngine.Request(
      model: model, prompt: source?.sidecar.prompt ?? "", negativePrompt: source?.sidecar.negativePrompt ?? "",
      seed: source?.sidecar.seed ?? seed, configuration: configuration)
    request.canvas = image
    request.canvasIsImported = source == nil
    request.canvasTensorId = source?.tensorId
    request.parentTensorId = source.map(HistoryStore.tip(of:))
    request.imageUpscale = upscale
    return request
  }

  // MARK: - Match Colors to Original

  /// Whether Match Colors to Original can take the canvas: a finished image saved in the project
  /// (not a video) that has an original to match, and that isn't waiting or being matched already
  /// (matching it twice would make the same image).
  var canMatchCanvasColors: Bool {
    guard canOpenMatchColors, let item = imageItem else { return false }
    return pendingColorMatch(for: item, mask: canvasColorMatchMask) == nil
  }

  /// The mask a Match Colors on the canvas image limits itself to: the one runs take
  /// (`activeMask`), when it paints anything. Only what it paints is changed, matched to the
  /// picture around it (`ColorMatch.Job.mask`), which brings an outpainted or inpainted part to
  /// what it was extended from.
  var canvasColorMatchMask: CanvasMask? {
    canvasShowsImage ? ColorMatch.masking(activeMask) : nil
  }

  /// The step the Match Colors… sheet (`ColorMatchSheet`) is open for. The sheet keeps it: the
  /// canvas can change while it's open.
  var colorMatchSheetItem: HistoryItem?
  /// The canvas mask when the sheet opened (`canvasColorMatchMask`), which its match keeps to.
  var colorMatchSheetMask: CanvasMask?

  /// Opens Match Colors… for the canvas image, with the mask on it now.
  func openMatchColors() {
    guard canOpenMatchColors else { return }
    colorMatchSheetMask = canvasColorMatchMask
    colorMatchSheetItem = imageItem
  }

  /// The step the Keep Unchanged Pixels… sheet (`KeepUnchangedSheet`) is open for, kept as the
  /// Match Colors… sheet keeps its own.
  var keepUnchangedSheetItem: HistoryItem?

  /// The step Extract Depth Map asks to download the depth model for (`DepthModelSheet`), which
  /// it queues once the model is in.
  var depthModelSheetItem: HistoryItem?

  /// Whether Match Colors… can open for the canvas: a finished image saved in the project (not a
  /// video) that has an original to match. A match already waiting or running doesn't keep it
  /// shut, since the sheet can queue one with other settings.
  var canOpenMatchColors: Bool {
    guard canvasShowsImage, let item = imageItem else { return false }
    return hasOriginal(item)
  }

  /// The waiting or running Match Colors to Original job for `item`, a step of the current
  /// project, with the same settings as `options` (by default the one-click item's).
  func pendingColorMatch(
    for item: HistoryItem, options: ColorMatch.Options = ColorMatch.Options(), original: Int64? = nil, mask: CanvasMask? = nil
  ) -> JobQueue.Job? {
    queue.pendingColorMatch(colorMatchJob(for: item, options: options, original: original, mask: mask))
  }

  /// Its settings in whole percents, so the same ones always make the same job (`isSameMatch`).
  /// With a mask the unchanged areas aren't what's measured (`ColorMatch.Measurements.masked`),
  /// so that setting is left off: either way would make the same image.
  private func colorMatchJob(
    for item: HistoryItem, options: ColorMatch.Options, original: Int64? = nil, mask: CanvasMask? = nil
  ) -> ColorMatch.Job {
    let mask = ColorMatch.masking(mask)
    var options = options.snapped
    if mask != nil { options.unchangedOnly = false } else { options.maskWhole = false }
    return ColorMatch.Job(
      project: history.project.name, sourceTensorId: item.tensorId, options: options, originalTensorId: original, mask: mask)
  }

  /// What the Match Colors… sheet previews `item` with: the step and its original, read and
  /// measured as the job does (`run(_:request:job:)`); nil when either can't be read. `read`
  /// hears the original as soon as it's read, before the measuring, which takes longer: the
  /// sheet shows it meanwhile.
  func colorMatchPreview(
    for item: HistoryItem, mask: CanvasMask? = nil, read: (CGImage) -> Void = { _ in }
  ) async -> ColorMatch.Preview? {
    let project = history.project
    guard let original = await originalImage(for: item, in: project) else { return nil }
    read(original.image)
    guard let edited = await project.read({ $0.image(tensorId: item.tensorId) }) else { return nil }
    return await ColorMatch.Preview.make(edited: edited, original: original.image, mask: mask)
  }

  /// Whether a step has an image its colors can be matched to (see `originalImage(for:)`). A
  /// moodboard counts only with an image of weight above 0, the one `originalImage` would take.
  func hasOriginal(_ item: HistoryItem) -> Bool {
    !item.isVideo && !item.isEntry && item.sidecar.depthMap == nil && (item.sidecar.colorMatch != nil || item.inputTensorId != nil || item.weightedMoodboardCount > 0)
  }

  /// The image an edit was made from: a Keep Unchanged Pixels or Match Colors result's own
  /// original, else the step's input (the canvas it was edited from), else its first moodboard
  /// image with weight. The parent isn't used: a step that took no canvas wasn't made from it. Also
  /// says which tensor it is (nil for a moodboard image), which the result records, and the
  /// moodboard image to carry along. Read from `project`, the step's own, which by default is the
  /// current one.
  func originalImage(for item: HistoryItem, in project: Project? = nil) async -> (
    image: CGImage, tensorId: Int64?, moodboard: GenerationEngine.Reference?
  )? {
    guard !item.isVideo else { return nil }
    let project = project ?? history.project
    func firstMoodboardImage() async -> (image: CGImage, tensorId: Int64?, moodboard: GenerationEngine.Reference?)? {
      guard item.weightedMoodboardCount > 0,
            let entry = await project.read({ $0.firstReference(at: item.id, key: item.tensorId) })
      else { return nil }
      return (entry.image, nil, GenerationEngine.Reference(image: entry.image, weight: entry.weight, full: entry.full.map { FullPicture($0) }))
    }
    // A Keep Unchanged Pixels result's input is the edit it was made from; its original is the
    // record's.
    if let record = item.sidecar.snapback {
      guard let tensorId = record.originalTensorId else { return await firstMoodboardImage() }
      return await project.read { $0.image(tensorId: tensorId) }.map { ($0, tensorId, nil) }
    }
    // Matching a match again goes back to its original, not to the image it was matched from.
    if let record = item.sidecar.colorMatch {
      if let tensorId = record.originalTensorId {
        return await project.read { $0.image(tensorId: tensorId) }.map { ($0, tensorId, nil) }
      }
      return await firstMoodboardImage()
    }
    if let tensorId = item.inputTensorId {
      // The input's image: an input entry's is its canvas's. Never a sketch's base for a run from
      // a sketch with strokes: the canvas records a Draw entry with them baked in first, and an
      // agent's edit_image saves its baked input as a step of its own.
      if let input = await project.read({ $0.input(of: item.id, tensorId: tensorId) }) { return (input.image, input.imageTensorId, nil) }
      // Else the image the recorded input names (an entry's key names its canvas's), if it's still
      // in the project.
      let found = await project.read { project -> (image: CGImage, tensorId: Int64)? in
        let tree = project.tree(items: false)
        let imageTensorId = tree.step(tensorId: tensorId).flatMap { tree.steps[$0]?.tensorId }
          ?? (ProjectMapping.Profile.entryKeys.contains(tensorId) ? nil : tensorId)
        return imageTensorId.flatMap { id in project.image(tensorId: id).map { ($0, id) } }
      }
      if let found { return (found.image, found.tensorId, nil) }
    }
    return await firstMoodboardImage()
  }

  /// Queues matching `item`'s colors to its original's (`ColorMatch`), a step of the current
  /// project. It runs on this device whatever Run on says (it needs no model or GPU), in turn with
  /// the other jobs, and saves into that project even if another is open by then
  /// (`run(_:request:job:)`). Returns the job's id: the one already waiting or running for the
  /// same step with the same settings when there is one, since a second would make the same
  /// image. Other settings make another image, so they queue beside it. `original` names the
  /// image to match to (its tensor in the same project) in place of the step's recorded input
  /// (`ColorMatch.Job.originalTensorId`). `mask`, in the step's image pixels, limits the match to
  /// what it paints (`ColorMatch.Job.mask`).
  @discardableResult
  func queueColorMatch(
    _ item: HistoryItem, options: ColorMatch.Options = ColorMatch.Options(), original: Int64? = nil, mask: CanvasMask? = nil,
    fromAgent: Bool = false
  ) throws -> UUID {
    guard !item.isVideo else { throw ColorMatchError.video }
    guard original != nil || hasOriginal(item) else { throw ColorMatchError.noOriginal }
    let match = colorMatchJob(for: item, options: options, original: original, mask: mask)
    if let pending = queue.pendingColorMatch(match) { return pending.id }
    guard var configuration = settings else { throw ColorMatchError.noSettings }
    // Its settings, as an upscale carries them; the size is the step's own.
    SettingsRegistry.apply(dump: item.sidecar.configuration, to: &configuration)
    // Not a generation: the VAE picked for Create doesn't go with it (nor does the step's).
    configuration.autoencoder = nil
    var request = GenerationEngine.Request(
      model: item.sidecar.model, prompt: item.sidecar.prompt, negativePrompt: item.sidecar.negativePrompt,
      seed: item.sidecar.seed, configuration: configuration)
    request.parentTensorId = HistoryStore.tip(of: item)
    request.colorMatch = match
    statusNote = nil
    guard let id = queue.append(
      [request], currentTensorId: history.currentTensorId, target: .local, fromAgent: fromAgent, project: match.project).first
    else { throw JobProjectError.beingDeleted(match.project) }
    runNext()
    return id
  }

  /// Match Colors to Original on the canvas image, with the default options, kept to the canvas
  /// mask when there is one (`canvasColorMatchMask`).
  func matchCanvasColors() {
    guard canMatchCanvasColors, let item = imageItem else { return }
    do {
      try queueColorMatch(item, mask: canvasColorMatchMask)
    } catch {
      errorMessage = error.localizedDescription
    }
  }

  /// Match Colors… on `item` with the sheet's settings, kept to `mask` (the one it opened with).
  func matchColors(_ item: HistoryItem, options: ColorMatch.Options, mask: CanvasMask? = nil) {
    do {
      try queueColorMatch(item, options: options, mask: mask)
    } catch {
      errorMessage = error.localizedDescription
    }
  }

  /// Queues a match for an agent (AgentTools), or joins the one already waiting or running for the
  /// step with the same settings, and returns the step it saved. `progress` hears the step (of 1,000) and what it's
  /// doing. Cancelling the caller cancels the job.
  func matchColors(
    forAgent item: HistoryItem, options: ColorMatch.Options, original: Int64? = nil, mask: CanvasMask? = nil,
    progress: @escaping (Int, String) -> Void
  ) async throws -> (item: HistoryItem, project: String) {
    let pending = pendingColorMatch(for: item, options: options, original: original, mask: mask)?.id
    let id = try queueColorMatch(item, options: options, original: original, mask: mask, fromAgent: true)
    // A match someone else queued (the canvas menu) is theirs: giving up on it only ends this wait.
    let joined = id == pending
    return try await withTaskCancellationHandler {
      try await colorMatchResult(of: id, progress: progress)
    } onCancel: {
      if !joined { Task { @MainActor in self.cancel(id) } }
    }
  }

  /// Waits for Match Colors job `id` to end, and returns the step it saved, read from its own
  /// project, with that project's name now.
  private func colorMatchResult(of id: UUID, progress: (Int, String) -> Void) async throws -> (item: HistoryItem, project: String) {
    var reported: (Int, String)?
    while true {
      if let job = queue.recent.first(where: { $0.id == id }) {
        switch job.status {
        case .finished(let tensorId):
          guard let name = job.project, let project = history.project(named: name),
                let item = await history.item(tensorId: tensorId, in: project)
          else {
            throw ColorMatchError.unreadable
          }
          return (item, name)
        case .failed(let message): throw ColorMatchError.failed(message)
        default: throw CancellationError()
        }
      }
      if let job = queue.running, job.id == id, let run = runProgress(of: job) {
        let message = if case .running(let message) = phase { message } else { "Matching colors" }
        if reported?.0 != run.step || reported?.1 != message {
          reported = (run.step, message)
          progress(run.step, message)
        }
      } else if !queue.waiting.contains(where: { $0.id == id }) {
        // Taken off the lists without ending here (Clear Finished, say).
        throw CancellationError()
      }
      try await Task.sleep(for: .milliseconds(100))
    }
  }

  /// Runs a Match Colors to Original job on this device: reads the step and its original from the
  /// job's own project, matches off the main actor with progress (step out of 1,000, as an export
  /// reports), and saves the result as a new step after it with its settings. Into the open
  /// project it saves as a generation does, showing on the canvas when that follows the queue;
  /// into another it saves through `HistoryStore.project(named:)` and leaves the screen alone, so
  /// the step is there when that project is opened.
  private func run(_ match: ColorMatch.Job, request queued: GenerationEngine.Request, job: JobQueue.Job) {
    let startedAt = Date()
    beginRun(job, message: "Reading images…", totalSteps: 1_000, startedAt: startedAt)
    let task = Task {
      var status = JobQueue.Job.Status.cancelled
      var inputTensorId: Int64?
      var inOpenProject = true
      do {
        // Its own project's (`JobQueue.Job.project`), whichever is open.
        let project = try self.project(for: job)
        let item: HistoryItem
        if project === history.project, let listed = history.item(tensorId: match.sourceTensorId) {
          item = listed
        } else {
          let tree = await project.read { $0.tree() }
          guard let found = tree.step(tensorId: match.sourceTensorId).flatMap({ tree.items[$0] }) else {
            throw ColorMatchError.stepMissing(project.name)
          }
          item = found
        }
        guard !item.isVideo else { throw ColorMatchError.video }
        // The image the caller named, else the one the step was made from.
        var original: (image: CGImage, tensorId: Int64?, moodboard: GenerationEngine.Reference?)?
        if let tensorId = match.originalTensorId {
          original = await project.read { $0.image(tensorId: tensorId) }.map { ($0, tensorId, nil) }
        } else {
          original = await originalImage(for: item, in: project)
        }
        guard let original else { throw ColorMatchError.noOriginal }
        guard let edited = await project.read({ $0.image(tensorId: item.tensorId) }) else { throw ColorMatchError.unreadable }
        try Task.checkCancellation()
        setRunMessage("Measuring colors…", job)
        let report: @Sendable (Double) -> Void = { fraction in
          Task { @MainActor in
            guard job.id == self.foregroundJobID, self.phase != .cancelling else { return }
            self.step = Int(fraction * 950)
            self.syncBackgroundTask()
          }
        }
        guard let result = try await ColorMatch.matching(
                edited, to: original.image, options: match.options, mask: match.mask, progress: report),
          let tensor = ImageTensor.tensor(from: result.image)
        else { throw ColorMatchError.unreadable }
        try Task.checkCancellation()
        setRunMessage("Saving…", job)
        if job.id == foregroundJobID { step = 950 }
        let matched = result.image
        let shift = result.shift
        var request = queued
        SettingsRegistry.apply(dump: item.sidecar.configuration, to: &request.configuration)
        request.configuration.width = matched.width
        request.configuration.height = matched.height
        request.canvas = edited
        request.canvasTensorId = item.tensorId
        request.canvasIsImported = false
        request.parentTensorId = HistoryStore.tip(of: item)
        // A moodboard original goes along, so matching the result again finds it there.
        request.moodboard = original.moodboard.map { [$0] } ?? []
        let record = ColorMatch.Record(
          options: match.options, counted: result.counted, originalTensorId: original.tensorId, shift: shift,
          masked: match.mask != nil)
        let summary = shift.summary(masked: record.masked, whole: match.options.maskWhole)
        request.colorMatch?.record = record
        let followsRun = { self.canvasFollowsRun && job.id == self.foregroundJobID && self.jobProjectIsOpen(job) }
        let history = history
        // Stopped (or its project deleted) by now: nothing is saved. The save itself runs as a task of
        // its own (`oneSaveAtATime`), which a cancel doesn't reach.
        try Task.checkCancellation()
        let (saved, into) = try await oneSaveAtATime {
          // Found again now: a rename since it started closed the project it read from
          // (`renameCurrent`), and the job follows it to the new name.
          let into = try self.project(for: job)
          let saved = try await history.save(
            GenerationEngine.Output(frames: [tensor]), request: request, startedAt: startedAt, finishedAt: Date(),
            into: into, makeCurrent: followsRun)
          return (saved, into)
        }
        queue.setColorMatchRecord(record, id: job.id)
        if job.id == foregroundJobID { step = 1_000 }
        if into === history.project {
          landSavedImage(matched, tensorId: saved.tensorId, onCanvas: followsRun())
          statusNote = summary
        }
        if let failure = await history.writeToOutputFolder(saved, image: matched, in: into) { errorMessage = failure }
        saveSession()
        FinishedNotice.post(prompt: summary, seconds: Date().timeIntervalSince(startedAt), title: "Colors matched")
        status = .finished(tensorId: saved.tensorId)
        inputTensorId = saved.inputTensorId
        inOpenProject = into === history.project
      } catch is CancellationError {
      } catch {
        errorMessage = error.localizedDescription
        status = .failed(error.localizedDescription)
      }
      finish(job, status: status, inputTensorId: inputTensorId, inOpenProject: inOpenProject)
    }
    track(task, for: job)
  }

  /// A job that made one image from another (Match Colors to Original, Edit) saved it into the
  /// open project as `tensorId`: it's the last saved step, and with `onCanvas` (the canvas
  /// follows the run) the canvas shows it, as a generation's result does.
  func landSavedImage(_ saved: CGImage, tensorId: Int64, onCanvas: Bool) {
    lastSavedTensorId = tensorId
    guard onCanvas else { return }
    imageStep = (history.project.name, tensorId)
    canvasBeforePreview = nil
    previewCoversCanvas = false
    canvasIsImported = false
    image = saved
    canvas.zoomToFit()
    // A new step, with no mask or paint of its own yet.
    landedMask = (tensorId, canvasMask)
    maskPendingTensorId = nil
    landedPaint = (tensorId, nil)
    paintPendingTensorId = nil
  }

  /// Sets the foreground run's step (of `totalSteps`), for a job run from another file.
  func setRunStep(_ value: Int, _ job: JobQueue.Job) {
    guard job.id == foregroundJobID, phase != .cancelling else { return }
    step = value
    syncBackgroundTask()
  }

  nonisolated enum ColorMatchError: LocalizedError {
    case video, noOriginal, unreadable, noSettings, projectMissing(String), stepMissing(String), failed(String)

    var errorDescription: String? {
      switch self {
      case .video: "Match Colors to Original works on images, not videos."
      case .noOriginal: "This image has no original to match: it wasn't made from the canvas or a moodboard image, or that image is no longer in the project."
      case .unreadable: "The image or its original couldn't be read."
      case .noSettings: "There are no settings to save the result with yet: wait for the model list to load."
      case .projectMissing(let name): "The project “\(name)” the image was in is no longer there."
      case .stepMissing(let name): "The image is no longer in the project “\(name)”."
      case .failed(let message): message
      }
    }
  }

  /// Runs an image upscale job on this device: with a model, or as a video upscaler's one-frame clip.
  private func upscaled(
    image: CGImage, as upscale: ImageUpscale, request: GenerationEngine.Request,
    progress: @escaping @Sendable (GenerationEngine.Progress) -> Void
  ) async throws -> GenerationEngine.Output {
    switch upscale.upscaler {
    case .model(let file):
      return try await engine.upscale(image: image, model: file, scale: upscale.scale, progress: progress)
    case .video(let method, let variant):
      var clip = request
      // The image comes as the frame; a clip's source isn't read here.
      clip.upscale = ClipUpscale(
        method: method, scale: upscale.scale, sourceTensorId: 0, variant: variant, isImage: true)
      let output = try await engine.upscale(clip, frames: [image], progress: progress)
      guard let frame = output.frames.first else { throw ProjectError.badImage }
      return GenerationEngine.Output(frames: [frame])
    case .seedVR2(let file):
      // The sheet already says so; a queued job may come from a saved queue or a script.
      if let problem = upscale.problem(width: image.width, height: image.height) {
        throw ImageUpscaleError(message: problem)
      }
      // The engine's command line tool enlarges the input with bicubic (SeedVR2 was trained on
      // that) before one step at the new size; CoreGraphics' stretch is the fallback for a
      // shrink, which bicubic enlargement doesn't do.
      let size = upscale.outputSize(width: image.width, height: image.height)
      guard
        let canvas = BicubicEnlarge.resize(image, width: size.width, height: size.height)
        ?? ImageUpscale.stretched(image, width: size.width, height: size.height)
      else { throw ProjectError.badImage }
      let base = ModelDefaults.recommended(
        for: file, configuration: try await engine.loadPipeline(for: file))
      let configuration = ImageUpscale.seedVR2Configuration(base: base, size: size)
      var run = GenerationEngine.Request(
        model: file, prompt: "", negativePrompt: "", seed: request.seed, configuration: configuration)
      run.canvas = canvas
      run.canvasIsImported = true
      let output = try await engine.generate(run, progress: progress)
      guard let frame = output.frames.first else { throw ProjectError.badImage }
      return GenerationEngine.Output(frames: [frame])
    case .kandinsky:
      // As for SeedVR2: a queued job may come from a saved queue or a script, and the files may
      // have gone since.
      if let problem = upscale.problem(width: image.width, height: image.height) {
        throw ImageUpscaleError(message: problem)
      }
      return try await engine.upscaleImageWithKandinsky(image, upscale: upscale, progress: progress)
    }
  }

  /// Runs an upscale job: the source clip's frames through the engine, with its soundtrack (at
  /// the result model's sample rate) and frame rate.
  private func upscaled(
    _ request: GenerationEngine.Request, _ upscale: ClipUpscale, job: JobQueue.Job, on backend: any GenerationBackend,
    progress: @escaping @Sendable (GenerationEngine.Progress) -> Void
  ) async throws -> GenerationEngine.Output {
    // The clip is a step of the job's own project, open or not.
    let project = try self.project(for: job)
    guard let source = await history.item(tensorId: upscale.sourceTensorId, in: project), let clip = source.clip else {
      throw UpscaleError.sourceMissing
    }
    // Its frames aren't project steps; Export Video… upscales it.
    if clip.media != nil { throw ImageUpscaleError(message: HistoryItem.notUpscaled) }
    // Read first: by the end of a long run the project may be renamed, or the clip deleted.
    let sound = try await readingClip(of: job) { [history] in await history.audio(of: source, in: $0) }
    var output: GenerationEngine.Output
    if upscale.method == .h3 {
      guard backend is GenerationEngine else {
        throw H3UpscalerFiles.Failure.notOnServers
      }
      let count = min(upscale.frameLimit ?? .max, clip.frames.count)
      let ids = clip.frames
      let size = Self.clipSize(of: source)
      let made = (width: Int(request.configuration.width), height: Int(request.configuration.height))
      let h3 = upscale.h3 ?? H3UpscaleSettings(secondPass: .off)
      expectedRun = await (
        job.id,
        H3VideoUpscaler.estimatedSeconds(
          width: size.width, height: size.height, size: made, frames: count, settings: h3,
          modelBytes: H3UpscaleModel.bytes(of: h3.secondPassModel)))
      output = try await engine.upscaleClipWithH3(
        request, count: count, width: size.width, height: size.height, project: project.url,
        read: { index in
          let id = ids[index]
          guard let frame = try await self.readingClip(of: job, { project in await project.read { $0.clipFrame(tensorId: id) } })
          else { throw UpscaleError.sourceMissing }
          return frame
        }, progress: progress)
    } else if let remote = backend as? RemoteBackend, case .remote(let server) = job.target,
              let clipJob = clientJobs.clip(tensorId: upscale.sourceTensorId, project: project.name, server: server),
              await remote.hasClip(clipJob)
    {
      // A clip made on this server that's still there, which saves sending its frames back.
      output = try await remote.upscale(request, frames: [], sourceClip: clipJob, job: job.id, progress: progress)
    } else {
      setRunMessage("Reading \(clip.frames.count) frames…", job)
      var frames = await history.frames(of: source, in: project)
      guard frames.count == clip.frames.count else { throw ProjectError.badImage }
      if let limit = upscale.frameLimit, limit < frames.count { frames = Array(frames.prefix(limit)) }
      output = try await backend.upscale(request, frames: frames, progress: progress)
    }
    let frameCount = output.frames.count
    output.framesPerSecond = clip.framesPerSecond
    if let audio = sound {
      let rate = RemoteModelTraits.audioSampleRate(of: request.model)
      var samples = ClipUpscale.resample(audio.samples, from: audio.sampleRate, to: rate)
      if frameCount < clip.frames.count {
        let length = min(
          samples.shape[1], Int(Double(frameCount) / clip.framesPerSecond * Double(rate)))
        samples = samples[0..<samples.shape[0], 0..<length].copied()
      }
      output.audio = samples
      output.audioSampleRate = rate
    }
    return output
  }

  /// `body`'s read of `job`'s project, made again under the new name when a rename closed the project
  /// meanwhile: what a closing project gives can be missing parts.
  private func readingClip<T>(of job: JobQueue.Job, _ body: (Project) async -> T?) async throws -> T? {
    for _ in 0..<2 {
      await history.renameFinished()
      let project = try self.project(for: job)
      let value = await body(project)
      if project.isOpen { return value }
    }
    throw JobProjectError.missing(queue.projectName(of: job.id) ?? "")
  }

  /// A reference clip ready for its run: its frames read (`referenceFrames`), its soundtrack when
  /// Use Clip's Sound is on and it has one (`referenceSoundtrack`), and on this device (`local`) the
  /// frames made into the engine's tensor, the images let go, so the two aren't both kept through
  /// the run. A server gets them as images.
  private func prepared(
    _ reference: ReferenceVideo, configuration: PipelineConfiguration, job: JobQueue.Job, local: Bool
  ) async throws -> ReferenceVideo {
    var reference = reference
    reference.frames = try await referenceFrames(reference, configuration: configuration, job: job)
    if configuration.useClipSound {
      reference.soundtrack = try await referenceSoundtrack(reference, configuration: configuration, job: job)
    }
    reference.tookSound = reference.soundtrack != nil
    guard local else { return reference }
    let read = reference
    guard let made = await Task.detached(operation: { read.withTensor() }).value else {
      throw ReferenceVideo.Failure.unreadable
    }
    return made
  }

  /// A reference clip's soundtrack at the run model's sample rate, as MiniMax's server takes a
  /// reference video's original soundtrack (sglang `task_profiles.py`); nil when the clip has none.
  /// A generated clip's comes from the project (`HistoryStore.audio(of:)`, at its own model's rate,
  /// resampled as an upscale's is), an imported one's from its file (`Media.soundtrack`), only as
  /// much as the run's length: the engine keeps no more (`encodeMiniMaxH3Audio`).
  private func referenceSoundtrack(
    _ reference: ReferenceVideo, configuration: PipelineConfiguration, job: JobQueue.Job
  ) async throws -> Tensor<Float>? {
    guard let video = configuration.videoModel else { return nil }
    let project = try self.project(for: job)
    guard reference.project == project.name, let id = reference.sourceTensorId,
          let source = await history.item(tensorId: id, in: project), let clip = source.clip
    else {
      throw ReferenceVideo.Failure.sourceMissing
    }
    guard Self.hasSound(clip) else { return nil }
    let rate = video.audioSampleRate
    // A second past the run's length, so resampling's edge stays outside what the engine keeps; no
    // more is read or sent (a server takes no more, `RemoteSound.maximumSeconds`).
    let seconds = Double(video.snapped(configuration.numFrames)) / video.framesPerSecond + 1
    if clip.media != nil {
      guard let url = history.mediaURL(of: source, in: project) else { throw Media.Failure.missing }
      setRunMessage("Reading the video's sound…", job)
      // A file with no sound after all (its record said it had, and the screen labelled the clip
      // "Audio k · Video k" by it) is refused: run without it, every later reference's label would
      // shift from what the screen showed. A stop stays a stop.
      do {
        guard let soundtrack = try await Media.soundtrack(url: url, sampleRate: rate, seconds: seconds) else {
          throw ReferenceVideo.Failure.noSound
        }
        return soundtrack
      } catch ReferenceVideo.Failure.noSound {
        throw ReferenceVideo.Failure.noSound
      } catch is CancellationError {
        throw CancellationError()
      } catch Media.Failure.missing {
        throw Media.Failure.missing
      } catch {
        throw ReferenceVideo.Failure.soundUnreadable
      }
    }
    guard let audio = await history.audio(of: source, in: project) else { throw ReferenceVideo.Failure.soundUnreadable }
    // As an imported clip's: only the run's length and a second.
    nonisolated(unsafe) let samples = ReferenceVideo.trimmed(audio.samples, seconds: seconds, sampleRate: audio.sampleRate)
    let from = audio.sampleRate
    // Sound at another rate would reach the model at the wrong speed and pitch: refused instead.
    nonisolated(unsafe) let resampled = await Task.detached { ClipUpscale.resampled(samples, from: from, to: rate) }.value
    guard let resampled else { throw ReferenceVideo.Failure.soundUnreadable }
    return resampled
  }

  /// A reference video's frames for a run of `configuration` (`ReferenceVideo`): one per output
  /// frame at the output size, taken from the clip at the model's frame rate. Each source frame is
  /// read and prepared once, however many output frames show it.
  private func referenceFrames(
    _ reference: ReferenceVideo, configuration: PipelineConfiguration, job: JobQueue.Job
  ) async throws -> [CGImage] {
    guard let video = configuration.videoModel else { return [] }
    // The clip is a step of the job's own project, open or not.
    let project = try self.project(for: job)
    guard reference.project == project.name, let id = reference.sourceTensorId,
          let source = await history.item(tensorId: id, in: project), let clip = source.clip, !clip.frames.isEmpty
    else {
      throw ReferenceVideo.Failure.sourceMissing
    }
    let size = Self.clipSize(of: source)
    guard ReferenceVideo.isTakenShape(width: size.width, height: size.height) else { throw ReferenceVideo.Failure.badShape }
    // An imported video's frames come from its file, which must be the one recorded.
    if let media = clip.media {
      guard let url = history.mediaURL(of: source, in: project), Self.fileSize(url) == media.bytes else { throw Media.Failure.missing }
      setRunMessage("Reading the video's frames…", job)
      let frames = try await ReferenceVideo.fileFrames(
        url: url, sourceCount: media.frameCount, sourceRate: media.framesPerSecond, numFrames: video.snapped(configuration.numFrames),
        rate: video.framesPerSecond)
      Self.logReference(frames)
      return frames
    }
    let indices = ReferenceVideo.sourceIndices(
      numFrames: video.snapped(configuration.numFrames), rate: video.framesPerSecond, sourceCount: clip.frames.count,
      sourceRate: clip.framesPerSecond)
    guard !indices.isEmpty else { throw ReferenceVideo.Failure.tooShort }
    let tensorIds = indices.map { clip.frames[$0] }
    setRunMessage("Reading \(Set(tensorIds).count) frames…", job)
    let frames = await project.read { project in
      var prepared: [Int64: CGImage] = [:]
      return tensorIds.map { id -> CGImage? in
        if let frame = prepared[id] { return frame }
        let frame = project.image(tensorId: id).flatMap(ReferenceVideo.frame)
        prepared[id] = frame
        return frame
      }
    }
    let read = frames.compactMap(\.self)
    // The clip is there (checked above), so a frame missing here didn't read or decode.
    guard read.count == tensorIds.count else { throw ReferenceVideo.Failure.unreadable }
    Self.logReference(read)
    return read
  }

  /// Says what a run's reference video is: its frame count and canvas size.
  private nonisolated static func logReference(_ frames: [CGImage]) {
    Log.engine.info(
      "Reference video: \(frames.count, privacy: .public) frames at \(frames.first?.width ?? 0, privacy: .public)×\(frames.first?.height ?? 0, privacy: .public)")
  }

  private nonisolated static func fileSize(_ url: URL) -> Int64? {
    (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
  }

  nonisolated struct ImageUpscaleError: LocalizedError {
    var message: String
    var errorDescription: String? { message }
  }

  nonisolated enum UpscaleError: LocalizedError {
    case sourceMissing

    var errorDescription: String? { "The clip to upscale is no longer in this project." }
  }

  /// Seconds left in sampling, from the pace of the steps so far; nil until two steps are in.
  func estimatedRemaining(at now: Date) -> TimeInterval? {
    if let expectedRun, expectedRun.job == foregroundJobID, let runStartedAt, totalSteps > 0 {
      let reported = lastStepAt ?? runStartedAt
      return H3VideoUpscaler.remaining(
        expected: expectedRun.seconds, fraction: Double(step) / Double(totalSteps), elapsed: reported.timeIntervalSince(runStartedAt),
        sinceProgress: now.timeIntervalSince(reported))
    }
    guard let samplingStart, let lastStepAt, step > samplingStart.step else { return nil }
    // A sampling step is reported as it starts (MGK's `.generating`, from the engine's
    // `feedback(.sampling(step))` at the top of each sampler iteration), so step n of n still has
    // itself to run; an upscale or other job reports what it has finished.
    let left = totalSteps - step + (stepsReportStarts ? 1 : 0)
    guard left > 0 else { return nil }
    let perStep = lastStepAt.timeIntervalSince(samplingStart.date) / Double(step - samplingStart.step)
    return max(0, perStep * Double(left) - now.timeIntervalSince(lastStepAt))
  }

  /// Whether the foreground run's steps are sampling steps, reported as each one starts.
  private var stepsReportStarts: Bool {
    guard let request = foregroundJob?.request else { return false }
    return request.upscale == nil && !request.isStepJob
  }

  // MARK: - Recent prompts

  /// Prompts generated with, newest first (⌘↑ and ⌘↓ step through them).
  private(set) var recentPrompts = RunDefaults.store.stringArray(forKey: "recentPrompts") ?? []
  /// Where ⌘↑/⌘↓ is in `recentPrompts`; nil while editing a prompt of your own.
  private var recentIndex: Int?
  /// The prompt being written before ⌘↑, restored by ⌘↓ past the newest.
  private var draftPrompt = ""

  private func remember(prompt: String) {
    let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    recentPrompts.removeAll { $0 == prompt }
    recentPrompts.insert(prompt, at: 0)
    recentPrompts = Array(recentPrompts.prefix(50))
    RunDefaults.set(recentPrompts, forKey: "recentPrompts")
    recentIndex = nil
  }

  /// ⌘↑: the next older prompt.
  func previousPrompt() {
    if let recentIndex, recentPrompts.indices.contains(recentIndex), prompt != recentPrompts[recentIndex] {
      self.recentIndex = nil  // Edited since recalling: start over from the newest.
    }
    let next = recentIndex.map { $0 + 1 } ?? (recentPrompts.first == prompt ? 1 : 0)
    guard recentPrompts.indices.contains(next) else { return }
    if recentIndex == nil { draftPrompt = prompt }
    recentIndex = next
    prompt = recentPrompts[next]
  }

  /// Forgets the recent prompts; the prompt being written stays.
  func clearRecentPrompts() {
    recentPrompts = []
    RunDefaults.store.removeObject(forKey: "recentPrompts")
    recentIndex = nil
  }

  /// ⌘↓: the next newer prompt, then back to the draft.
  func nextPrompt() {
    guard let recentIndex else { return }
    if recentIndex == 0 {
      self.recentIndex = nil
      prompt = draftPrompt
    } else {
      self.recentIndex = recentIndex - 1
      prompt = recentPrompts[recentIndex - 1]
    }
  }

  /// Shows a history image on the canvas and restores its prompt, negative prompt and size,
  /// leaving the model, seed and other settings alone.
  func showWithPrompt(_ item: HistoryItem, undoManager: UndoManager?) {
    let sidecar = item.sidecar
    restorePrompts(sidecar.prompt, sidecar.negativePrompt, settings: sidecar.configuration, model: sidecar.model)
    if let descriptor = SettingsRegistry.byID["size"] {
      set(
        descriptor,
        to: .object(["width": .number(Double(sidecar.width)), "height": .number(Double(sidecar.height))]),
        undoManager: undoManager)
    }
    show(item)
  }

  /// Shows a history image on the canvas without touching the prompt or settings, and makes it
  /// the current step.
  func show(_ item: HistoryItem) {
    if item.isEntry { return restore(entry: item) }
    recordMoodboardChange()
    restoreCount += 1
    statusNote = nil
    stopFollowingRun()
    let projectName = history.project.name
    imageStep = (projectName, item.tensorId)
    history.setCurrent(tensorId: item.tensorId)
    canvasIsImported = false
    canvas.zoomToFit()
    showStoredJPEG(of: item, in: projectName)
    showTask = Task {
      let full = await whileLoadingCanvasImage {
        await Project.$isCanvasRead.withValue(true) { await history.image(at: item.id, in: projectName) }
      }
      // Another image took its place: it's that one's turn now.
      guard !Task.isCancelled else { return }
      if let full, imageStep?.tensorId == item.tensorId, !imageIsPreview {
        image = full
        await restoreCanvasMask()
        await loadCanvasDetail(tensorId: item.tensorId, project: projectName)
      } else if full == nil, imageStep?.tensorId == item.tensorId {
        canvasImageDidNotLoad("This image couldn't be read from the project.")
      }
    }
  }

  /// Puts a History step's image on the canvas as the input of the next Edit run (it becomes the
  /// current step), for callers without the view, with the mask it last had unless `restoresMask`
  /// is false. Returns once it's there; false for a video or an image that can't be read.
  func placeOnCanvas(_ item: HistoryItem, restoresMask: Bool = true) async -> Bool {
    // An input entry's image is its canvas's (none for an empty one); a Draw entry's, the picture
    // it was painted on, when there's a record of it (`restore(entry:)`).
    var drawBase = history.drawBase(ofEntry: item)
    let projectName = history.project.name
    var base: CGImage?
    if let record = drawBase {
      base = await whileLoadingCanvasImage { await history.image(tensorId: record.baseTensorId, in: projectName) }
      // Another image given the base's tensor id since: the entry's own image instead.
      if base.map(record.fits) != true { drawBase = nil }
    }
    guard !item.isVideo, let tensorId = drawBase?.baseTensorId ?? item.imageTensorId, let full = drawBase != nil ? base : await whileLoadingCanvasImage({ await history.image(at: item.id, in: projectName) })
    else {
      return false
    }
    recordMoodboardChange()
    restoreCount += 1
    statusNote = nil
    stopFollowingRun()
    imageStep = (projectName, tensorId)
    history.setCurrent(tensorId: item.tensorId)
    canvasIsImported = false
    image = full
    canvas.zoomToFit()
    canvasMode = .edit
    await loadCanvasDetail(tensorId: tensorId, project: projectName)
    if let drawBase { putBackDrawing(drawBase, of: item, on: full, tensorId: tensorId) }
    if restoresMask, item.isEntry {
      putBackMask(item.entryMask, on: tensorId)
    } else if restoresMask {
      await restoreCanvasMask()
    } else {
      // Left without its mask on purpose: leaving it unchanged keeps the one it had.
      maskPendingTensorId = nil
      landedMask = (tensorId, nil)
      await restoreCanvasPaint()
    }
    return true
  }

  /// Runs a load of the canvas image, marking the canvas as waiting on it.
  private func whileLoadingCanvasImage<T>(_ load: () async -> T) async -> T {
    let id = UUID()
    canvasImageLoad = id
    let result = await load()
    if canvasImageLoad == id {
      canvasImageLoad = nil
      // Whatever the load brought (or didn't), the stand-in is done.
      canvasPlaceholder = nil
    }
    return result
  }

  /// Puts `item`'s stored full-size JPEG on the canvas while its exact pixels decode. The project
  /// keeps one beside every image (Draw Things' `ThumbnailHistoryNode`), and it decodes in tens of
  /// milliseconds where the image's tensor can take seconds (fpzip, for an upscale). Only when it's
  /// the image's own size, so the canvas's fit doesn't move when the exact pixels replace it.
  private func showStoredJPEG(of item: HistoryItem, in projectName: String) {
    guard !item.isVideo else { return }
    Task {
      guard let jpeg = await history.thumbnail(for: item, half: false),
            jpeg.width == item.sidecar.width, jpeg.height == item.sidecar.height,
            let decoded = await Self.decoded(jpeg),
            awaitsStepImage, isLoadingCanvasImage, !imageIsPreview,
            imageStep?.project == projectName, imageStep?.tensorId == item.tensorId
      else { return }
      canvasPlaceholder = decoded
    }
  }

  /// `image` with its pixels decoded now, off the main actor, so drawing it doesn't stall.
  @concurrent private static func decoded(_ image: CGImage) async -> CGImage? {
    guard let context = CGContext(
      data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { return nil }
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return context.makeImage()
  }

  /// The canvas is about to show something else: the running job's previews and result stop
  /// landing on it.
  private func stopFollowingRun() {
    // A result still being saved may be another run's than the foreground's: what's beneath it goes
    // with it.
    if canvasShowsUnsavedResult {
      canvasBeforePreview = nil
      previewCoversCanvas = false
    }
    // A detached job in the foreground isn't followed in the first place: looking at something
    // else while an agent's edit runs must not keep your own next run off the canvas. Nor is one
    // of another project, which shows here again once its project opens.
    guard isRunning, !foregroundRunIsOffCanvas else { return }
    canvasFollowsRun = false
    canvasBeforePreview = nil
    previewCoversCanvas = false
  }

  /// Takes the running job's preview off the canvas, putting back what it covered, without
  /// stopping following the run (`canvasFollowsRun`): another project is opening, and the run's
  /// previews show again if its own opens again.
  private func uncoverCanvas() {
    if canvasShowsUnsavedResult, canvasBeforePreview == nil { return takeOffUnsavedResult() }
    let before = canvasBeforePreview
    let covered = previewCoversCanvas && imageIsPreview
    // Whatever was kept beneath a preview is the project going's, shown or not.
    canvasBeforePreview = nil
    previewCoversCanvas = false
    guard covered, let before else { return }
    image = before.image
    imageIsPreview = before.isPreview
    canvasIsImported = before.isImported
    canvasDetail = before.detail
    canvasDetailImage = before.detail.isEmpty ? nil : before.image
    canvas.scale = before.scale
    canvas.offset = before.offset
  }

  /// Takes a finished picture that has no step off the canvas: what it covered comes back, or an
  /// empty canvas.
  private func takeOffUnsavedResult() {
    guard canvasBeforePreview == nil else { return uncoverCanvas() }
    previewCoversCanvas = false
    image = nil
    imageIsPreview = false
    canvas.zoomToFit()
  }

  /// Puts the running job back on the canvas (clicking the live thumbnail); its previews and
  /// result show there again.
  func followRun() {
    guard isRunning, !canvasFollowsRun, !foregroundRunIsOffCanvas else { return }
    canvasFollowsRun = true
    if let livePreview { coverCanvas(with: livePreview) }
  }

  private func coverCanvas(with preview: CGImage) {
    // A style thumbnail's previews show in the status bar only: the canvas keeps your image. So
    // do a detached job's, and one's of a project that isn't open, however this was reached (its
    // progress, a server's run taking the foreground, a click on the live thumbnail: `followRun`).
    guard queue.running?.styleThumbnail == nil, foregroundJob.map(isOffCanvas) != true else { return }
    // Nor does a run whose result is saved: a preview of it now would stay, with no step to come.
    if let foregroundJobID, unsavedResults.hasEnded(job: foregroundJobID) { return }
    // Another run's result still being saved stays until it has its step, which it then keeps, as
    // does a Generate waiting to take it; this run's next preview, or its result, covers it then.
    if canvasShowsUnsavedResult, unsavedResults.job(showing: image) != foregroundJobID { return }
    if !previewCoversCanvas {
      canvasBeforePreview = canvasSource
      previewCoversCanvas = true
      // Previews fill the frame; the input's placement no longer applies.
      if !imageIsPreview { canvas.zoomToFit() }
    }
    let shown = imageIsPreview && image === preview
    image = preview
    imageIsPreview = true
    // A zoom made since it was first shown stays.
    guard !shown, let result = unsavedResults.result(showing: preview) else { return }
    if let refined = result.refined {
      keepRefinePlacement(
        merge: refined.merge, sourceOrigin: refined.origin, resultSize: CGSize(width: preview.width, height: preview.height))
    } else {
      canvas.zoomToFit()
    }
  }

  /// Stops the running job; the queue goes on with the next.
  func cancel() {
    guard let generationTask else { return }
    phase = .cancelling
    generationTask.cancel()
  }

  /// Stops a job if it's running, or takes it out of the queue.
  func cancel(_ id: UUID) {
    if foregroundJobID == id {
      cancel()
    } else if let task = runTasks[id] {
      task.cancel()
    } else if queue.removeWaiting(id) != nil {
      agentCallbacks.removeValue(forKey: id)?.completion(.failure(CancellationError()))
      thumbnailCallbacks.removeValue(forKey: id)?(.failure(CancellationError()))
      deviceCallbacks.removeValue(forKey: id)?.completion(.failure(CancellationError()))
      releasePinnedProjects()
    }
  }

  /// Empties the queue and stops the running job.
  func cancelAll() {
    for id in queue.removeAllWaiting() {
      agentCallbacks.removeValue(forKey: id)?.completion(.failure(CancellationError()))
      thumbnailCallbacks.removeValue(forKey: id)?(.failure(CancellationError()))
      deviceCallbacks.removeValue(forKey: id)?.completion(.failure(CancellationError()))
    }
    for (id, task) in runTasks where id != foregroundJobID { task.cancel() }
    cancel()
  }

  /// Pausing holds the waiting jobs; the running one finishes.
  func setQueuePaused(_ paused: Bool) {
    queue.isPaused = paused
    runNext()
  }

  /// Queues a finished, failed or cancelled job again, same settings and seed.
  func retry(_ id: UUID) {
    if queue.recent.first(where: { $0.id == id })?.projectDeleted == true {
      statusNote = "Its project was deleted, so it wasn't queued again."
      return
    }
    // A match already waiting or running for the same step and settings would make the same image.
    if let match = queue.recent.first(where: { $0.id == id })?.request?.colorMatch, queue.pendingColorMatch(match) != nil {
      statusNote = "Colors are already being matched for that image with those settings, so it wasn't queued again."
      return
    }
    if let edit = queue.recent.first(where: { $0.id == id })?.request?.edit, queue.pendingEdit(edit) != nil {
      statusNote = "That edit of that image is already queued, so it wasn't queued again."
      return
    }
    if let depth = queue.recent.first(where: { $0.id == id })?.request?.depthMap, queue.pendingDepthMap(depth) != nil {
      statusNote = "A depth map of that image is already queued, so it wasn't queued again."
      return
    }
    if let snapback = queue.recent.first(where: { $0.id == id })?.request?.snapback, queue.pendingSnapback(snapback) != nil {
      statusNote = "Keep Unchanged Pixels with those settings is already queued for that image, so it wasn't queued again."
      return
    }
    queue.retry(id)
    runNext()
  }

  /// A running job's files moving to or from its server, while they are.
  private(set) var transfer: (title: String, fraction: Double)?

  private func handle(_ progress: GenerationEngine.Progress, showsOnCanvas: Bool = true) {
    guard phase != .idle, phase != .cancelling else { return }
    switch progress {
    case .preview(let preview, let step, let total):
      livePreview = preview
      if canvasFollowsRun, showsOnCanvas { coverCanvas(with: preview) }
      noteStep(step, of: total)
    case .previewFrames(let frames, let step, let total):
      guard let first = frames.first else { return }
      livePreview = first
      livePreviewFrames = frames
      if canvasFollowsRun, showsOnCanvas { coverCanvas(with: first) }
      noteStep(step, of: total)
    case .upscaling(let message, let step, let total):
      phase = .running(message)
      noteStep(step, of: total)
    case .state(let state):
      switch state {
      case .generating(let step, let total) where step == self.step && step == total && lastStepAt != nil:
        // The engine reports the last step again once sampling has ended (`GenerationTimings`).
        phase = .running(Self.describe(.decoding))
        samplingStart = nil  // Nothing left to estimate; a second pass starts its own.
      case .decoding:
        // The engine signals `.imageDecoded` once decoding is done; saving is what's left.
        phase = .running("Finishing…")
      default:
        phase = .running(Self.describe(state))
      }
      transfer = Self.transfer(in: state)
      if case .generating(let step, let total) = state {
        noteStep(step, of: total)
      }
    }
    syncBackgroundTask()
  }

  private func noteStep(_ step: Int, of total: Int) {
    if step != self.step || lastStepAt == nil {
      let now = Date()
      if samplingStart == nil { samplingStart = (now, step) }
      lastStepAt = now
    }
    self.step = step
    totalSteps = total
  }

  /// The model `settings` were last loaded for, which a model switch carries them over from.
  @ObservationIgnored private var settingsModel: String?

  private func loadDefaults(for model: String) {
    loadTask?.cancel()
    if pendingPaste?.model != model { pendingPaste = nil }
    isLoadingModel = true
    refreshVAEOffer()
    let backend = self.backend(for: runTarget)
    loadTask = Task {
      do {
        let configuration = try await backend.loadPipeline(for: model)
        guard !Task.isCancelled, selectedModel == model else { return }
        let modelDefaults = ModelDefaults.recommended(for: model, configuration: configuration)
        self.modelDefaults = modelDefaults
        let recommended = withDefaultPreset(modelDefaults, for: model)
        self.recommended = recommended
        var settings = recommended
        if let pendingSettings {
          SettingsRegistry.apply(dump: pendingSettings, to: &settings)
        } else if let current = self.settings {
          // Switching models keeps the current values; Reset brings back this model's defaults.
          for descriptor in SettingsRegistry.all { descriptor.set(&settings, descriptor.get(current)) }
          // Except a paired refiner (LongCat-Video Avatar 1.6's OPSD half), which goes with its model.
          let refiner = ModelDefaults.refinerAfterModelSwitch(
            current: (current.refinerModel, current.refinerStart),
            recommended: (recommended.refinerModel, recommended.refinerStart))
          settings.refinerModel = refiner.model
          settings.refinerStart = refiner.start
          settings = ModelDefaults.afterLoad(settings, recommended: recommended, modelChanged: settingsModel != model)
          // And the VAE, unless the next model decodes the same latents with the same network.
          settings.autoencoder = vaeAfterModelSwitch(
            current.autoencoder, from: settingsModel, to: model, recommended: recommended.autoencoder)
        }
        if let pendingPaste, pendingPaste.model == model {
          SettingsRegistry.apply(dump: pendingPaste.dump, to: &settings)
        }
        self.settings = settings
        settingsModel = model
      } catch {
        errorMessage = error.localizedDescription
      }
      guard selectedModel == model else { return }
      let shouldGenerate = generateWhenLoaded && pendingSettings != nil && errorMessage == nil
      pendingSettings = nil
      pendingPaste = nil
      generateWhenLoaded = false
      isLoadingModel = false
      let restore = pendingRestore
      pendingRestore = nil
      if shouldGenerate {
        if let restore {
          // Not when another pick came while its image and moodboard came back.
          let picks = moodboardRestores
          Task {
            await restore.value
            if moodboardRestores == picks { generate() }
          }
        } else {
          generate()
        }
      }
    }
  }

  private static func describe(_ state: MediaGenerationPipeline.State) -> String {
    switch state {
    case .resolvingBackend, .resolvingModel, .preparing, .ensuringResources: return "Preparing…"
    case .uploading(let sent, let total):
      return total > 0 ? "Uploading \(sent * 100 / total)%…" : "Uploading…"
    case .downloading(let received, let total):
      return total > 0 ? "Downloading \(received * 100 / total)%…" : "Downloading…"
    case .encodingText: return "Encoding prompt…"
    case .encodingInputs: return "Encoding inputs…"
    case .generating(let step, let total): return "Step \(step) of \(total)"
    case .decoding: return "Decoding…"
    case .postprocessing: return "Processing…"
    case .cancelling: return "Cancelling…"
    case .completed: return "Saving…"
    case .cancelled: return "Cancelled"
    }
  }
}

/// Tells you a generation finished while Atelier was in the background: a badge on the app icon
/// (cleared when you come back) and a notification, if allowed and turned on in Settings.
@MainActor
enum FinishedNotice {
  private static var unseen = 0
  private static var observing = false

  /// `title` replaces "Image ready" / "Video ready" for work that isn't a generation.
  static func post(prompt: String, seconds: Double, isVideo: Bool = false, title: String? = nil) {
    guard !AppLifecycle.isActive, AppSettings.notifies else { return }
    let center = UNUserNotificationCenter.current()
    unseen += 1
    let count = unseen
    if !observing {
      observing = true
      AppLifecycle.onBecomeActive {
        unseen = 0
        Task { try? await center.setBadgeCount(0) }
      }
    }
    let content = UNMutableNotificationContent()
    content.title = title ?? (isVideo ? "Video ready" : "Image ready")
    content.body = "\(prompt.prefix(120)) (\(GenerationTime.text(seconds)))"
    let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
    Task {
      // Asked the first time there's a badge to show; skipped if not allowed.
      if (try? await center.requestAuthorization(options: [.badge])) == true {
        try? await center.setBadgeCount(count)
      }
      guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
      try? await center.add(request)
    }
  }
}

// MARK: - Masks kept per image

/// A mask copied from the canvas (Copy Mask), with the size of the image it was on, so Paste Mask
/// can stretch it onto another.
struct CopiedMask {
  var mask: CanvasMask
  var size: CGSize
}

extension CreateModel {
  /// How a mask from elsewhere goes onto the canvas's.
  enum MaskApplication: String {
    case replace, add, subtract
  }

  /// The image the canvas is leaving remembers the mask it has now (`HistoryStore.setMask`):
  /// painted, Selected or brought back, used by a run or not; clearing it clears that. Images
  /// from outside the project (not yet a step) remember nothing. Nothing is written when the mask
  /// is the one it arrived with, or when its own hasn't come back yet.
  private func persistCanvasMask(for step: (project: String, tensorId: Int64)) {
    // A sketch's strokes still to be kept go in now, in turn with the entries.
    flushSketchSave()
    guard step.project == history.project.name else { return }
    // Its paint layer the same way.
    persistCanvasPaint(for: step)
    if canvasMask == nil, maskPendingTensorId == step.tensorId { return }
    persistLayersHidden(for: step)
    if let landedMask, landedMask.tensorId == step.tensorId, landedMask.mask == canvasMask { return }
    history.setMask(canvasMask, forImage: step.tensorId, size: canvasStepSize(for: step))
    landedMask = (step.tensorId, canvasMask)
  }

  /// The image remembers whether its mask is hidden (`HistoryStore.setLayersHidden`), unless that's
  /// as it arrived.
  private func persistLayersHidden(for step: (project: String, tensorId: Int64)) {
    let hidden = layersHidden && (canvasMask != nil || canvasPaint != nil)
    if let landedLayersHidden, landedLayersHidden.tensorId == step.tensorId, landedLayersHidden.hidden == hidden { return }
    history.setLayersHidden(hidden, forImage: step.tensorId)
    landedLayersHidden = (step.tensorId, hidden)
  }

  /// The size of `step`'s image, for compacting what it keeps: the image under a run's preview,
  /// else the one showing.
  private func canvasStepSize(for step: (project: String, tensorId: Int64)) -> CGSize? {
    if previewCoversCanvas, let before = canvasBeforePreview, before.step?.tensorId == step.tensorId {
      return CGSize(width: before.image.width, height: before.image.height)
    } else if !imageIsPreview, let image {
      return CGSize(width: image.width, height: image.height)
    }
    return nil
  }

  /// The image the canvas is leaving remembers its paint layer (`HistoryStore.setPaint`), as
  /// `persistCanvasMask` does its mask: nothing is written when it's the one it arrived with, or
  /// when its own hasn't come back yet.
  private func persistCanvasPaint(for step: (project: String, tensorId: Int64)) {
    guard step.project == history.project.name else { return }
    // A sketch keeps its own (`flushSketchSave`, just before this), off the main actor and
    // flattened when it's long (`CanvasPaint.compacted(for:flatteningLong:)`). As a backstop, when
    // none is on its way and what it last kept isn't this (its save didn't run, or was skipped),
    // the paint is kept here: at once when it's short, so even quitting keeps it; off the main
    // actor, after the entries, when it's long enough to need flattening.
    if history.item(tensorId: step.tensorId)?.isSketch == true {
      if pendingSketchSave?.tensorId == step.tensorId { return }
      if canvasPaint == nil, paintPendingTensorId == step.tensorId { return }
      if let landedPaint, landedPaint.tensorId == step.tensorId, landedPaint.paint == canvasPaint { return }
      let paint = canvasPaint, size = canvasStepSize(for: step)
      landedPaint = (step.tensorId, paint)
      if let paint, paint.strokes.count > CanvasPaint.maxStrokes / 2 || paint.strokes.contains(where: { $0.points.count > CanvasPaint.maxPoints / 2 }) {
        let project = history.project, previous = entryChain
        entryChain = Task {
          await previous?.value
          await HistoryStore.keepSketchPaint(paint, size: size, forImage: step.tensorId, in: project)
        }
      } else {
        history.setPaint(paint, forImage: step.tensorId, size: size)
      }
      return
    }
    if canvasPaint == nil, paintPendingTensorId == step.tensorId { return }
    if let landedPaint, landedPaint.tensorId == step.tensorId, landedPaint.paint == canvasPaint { return }
    history.setPaint(canvasPaint, forImage: step.tensorId, size: canvasStepSize(for: step))
    landedPaint = (step.tensorId, canvasPaint)
  }

  /// Brings back the paint layer the canvas image last had (`HistoryStore.storedPaint`), once,
  /// when the image is on the canvas, as `restoreCanvasMask` does its mask: no undo step, and not
  /// over paint added meanwhile.
  func restoreCanvasPaint() async {
    guard let step = imageStep, step.project == history.project.name, paintPendingTensorId == step.tensorId else { return }
    let paint = await history.storedPaint(tensorId: step.tensorId)
    guard let current = imageStep, current.project == step.project, current.tensorId == step.tensorId,
          paintPendingTensorId == step.tensorId
    else { return }
    paintPendingTensorId = nil
    guard canvasPaint == nil else { return }
    landedPaint = (step.tensorId, paint)
    canvasPaint = paint
  }

  /// The canvas image remembers its mask now (`persistCanvasMask`): before a job is queued from
  /// it, the project changes, or the app goes away.
  func rememberCanvasMask() {
    if let imageStep { persistCanvasMask(for: imageStep) } else { flushSketchSave() }
  }

  // MARK: Sketches

  /// A sketch's paint layer waiting to be kept (`sketchPaintDidChange`): the project it was drawn
  /// in, its image (the blank base, for the tile) and the paint. Whoever takes it first writes it:
  /// the entry chain, or quitting (`saveSketchBeforeQuit`).
  struct SketchSave {
    let id = UUID()
    var project: Project
    var tensorId: Int64
    var base: CGImage
    var paint: CanvasPaint?
  }

  /// The canvas's paint changed (`setPaint`: a stroke, a fill, Clear Paint, undo and redo): when
  /// the canvas image is a sketch (New Sketch's entry, `HistoryItem.isSketch`), its paint layer
  /// and tile are kept half a second after the last change, so History shows what's drawn. The
  /// same entry each time: no new step, and its image stays the blank base. Other images keep
  /// their paint only when the canvas leaves them, as before.
  func sketchPaintDidChange() {
    guard let step = imageStep, step.project == history.project.name,
          history.item(tensorId: step.tensorId)?.isSketch == true, let base = canvasUndoImage
    else { return }
    pendingSketchSave = SketchSave(project: history.project, tensorId: step.tensorId, base: base, paint: canvasPaint)
    sketchSaveDelay?.cancel()
    sketchSaveDelay = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(500))
      guard !Task.isCancelled else { return }
      self?.flushSketchSave()
    }
  }

  /// Puts the sketch save waiting (`sketchPaintDidChange`) in the entry chain now, after the
  /// entries on their way: before the canvas leaves the sketch, the project changes or the app
  /// quits. It's written into the project it was drawn in while that's open (`HistoryStore.saveSketch`).
  func flushSketchSave() {
    sketchSaveDelay?.cancel()
    sketchSaveDelay = nil
    guard let save = pendingSketchSave else { return }
    let previous = entryChain
    entryChain = Task { [weak self] in
      await previous?.value
      // A later change took its place, or quitting wrote it.
      guard let self, pendingSketchSave?.id == save.id else { return }
      pendingSketchSave = nil
      // Kept: leaving the sketch with this paint has nothing more to write (`persistCanvasPaint`).
      if await history.saveSketch(save.paint, base: save.base, forImage: save.tensorId, in: save.project),
         let imageStep, imageStep.tensorId == save.tensorId, save.project === history.project
      {
        landedPaint = (save.tensorId, save.paint)
      }
    }
  }

  /// Keeps a sketch save waiting now and waits for it (and the entries before it): before
  /// something reads the sketch's strokes from the project (opening it in Edit).
  func keepSketchNow() async {
    flushSketchSave()
    await entryChain?.value
  }

  /// At quit the chain may not get another turn: a sketch save not yet taken is written now, off
  /// the main actor while this waits, until `deadline` (`QuitDeadline`, shared with the other quit
  /// writes; a check passes its own, so as not to start that one).
  func saveSketchBeforeQuit(deadline: Date = QuitDeadline.date) {
    sketchSaveDelay?.cancel()
    guard let save = pendingSketchSave else { return }
    pendingSketchSave = nil
    let done = DispatchSemaphore(value: 0)
    let written = Mutex<Int64?>(nil)
    Task.detached {
      defer { done.signal() }
      let previewId = await HistoryStore.writeSketch(save.paint, base: save.base, forImage: save.tensorId, in: save.project)
      written.withLock { $0 = previewId }
    }
    _ = done.wait(timeout: .now() + max(deadline.timeIntervalSinceNow, 0))
    // Its tile shows the rewrite, should the app go on (a check calls this without quitting).
    if let previewId = written.withLock({ $0 }) { history.didRewriteThumbnail(previewId, in: save.project) }
  }

  /// The image mask and Select steps belong to: the canvas image, or while a run's preview covers
  /// it, the image beneath (whose mask the canvas still holds). Nil while the step's image is on
  /// its way, or with no image of its own.
  var canvasUndoImage: CGImage? {
    // Only while the preview is what shows: once the result lands, it's the canvas's image.
    if previewCoversCanvas, imageIsPreview { return canvasBeforePreview?.image }
    guard !awaitsStepImage, !isLoadingCanvasImage, canvasClip == nil, !imageIsPreview else { return nil }
    return image
  }

  /// The step's image didn't arrive: the canvas keeps showing the one before, so it says so, and
  /// why the mask tools are off.
  private func canvasImageDidNotLoad(_ note: String) {
    // The mask tools stay off: what shows is the image before, and anything painted or selected
    // on it would be kept as the new step's.
    statusNote = note + " Put another image on the canvas to paint a mask."
  }

  /// The step on the canvas is in the project now called `name`, renamed from `old`: it's the same
  /// image, so nothing about it changes.
  /// Whatever is queued for it follows: its jobs (`JobQueue.renameProject`), the jobs sent to
  /// servers for it and the clips they made (`RemoteClientJobs`). Called by `HistoryStore` as the
  /// files move (`didRenameProject`), before any job can look the project up again.
  func projectRenamed(from old: String, to name: String) {
    guard old != name else { return }
    queue.renameProject(from: old, to: name)
    // The project held for it was closed by the rename; the next lookup finds the renamed one.
    pinnedProjects[old] = nil
    clientJobs.renameProject(from: old, to: name)
    // The moodboard's clips link to the project by name: they follow it, or they'd read as
    // another project's and stop being sent. What was taken before (undo steps, imports under way)
    // follows it through `projectRenames`.
    moodboard.renameProject(from: old, to: name)
    projectRenames.append((old, name))
    canvasPlayback.projectRenamed(from: old, to: history.project)
    guard let step = imageStep, step.project == old else { return }
    relabelsImageStep = true
    imageStep = (name, step.tensorId)
    relabelsImageStep = false
  }

  /// The jobs yet to end (running here or on a server, or waiting) that read from and save into
  /// the project called `name`: every kind (`JobQueue.jobs(in:)`). Deleting it cancels them.
  func jobs(in name: String) -> [JobQueue.Job] {
    queue.jobs(in: name)
  }

  /// Whether Compact Project… can start: nothing running here or on a server, since every job
  /// saves into a project and `VACUUM` needs the file to itself.
  var canCompactProject: Bool { queue.running == nil && queue.runningRemote.isEmpty && history.isLoaded }

  /// Compact Project… (`HistoryStore.compactCurrent`), with waiting jobs held until it's done. The
  /// sheet it runs in keeps the window's edits away; pending canvas records go in first, as before
  /// a project switch.
  func compactProject() async throws -> ProjectCompaction.Outcome {
    guard canCompactProject else { throw CompactError.busy }
    queue.isHeld = true
    defer {
      queue.isHeld = false
      runNext()
    }
    rememberCanvasMask()
    await flushEntries()
    await history.fullPicturesLanded()
    // Compacting closes and reopens it: the next lookup finds the new one.
    pinnedProjects[history.project.name] = nil
    return try await history.compactCurrent()
  }

  enum CompactError: LocalizedError {
    case busy
    var errorDescription: String? {
      "A job is running. Compact the project once the queue has finished, or pause it and wait for the running job."
    }
  }

  /// Deletes the project called `name` (Delete Project…), switching to another first when it's
  /// current (`HistoryStore.delete`). Its jobs (`jobs(in:)`, every kind: each reads from and saves
  /// into its own project alone) are cancelled first, and the running ones waited for, so none is
  /// saving into the file as it goes; the jobs sent to servers for it are forgotten. Other
  /// projects' jobs carry on. The canvas keeps showing its
  /// image, no longer a step of any project, so a project made later under the same name doesn't
  /// take it for one of its own. A video still being copied into it stops too (an agent's
  /// `import_video`, which this can't cancel, stops when the project closes, `HistoryStore.importVideo`),
  /// so it doesn't bring back the media folder the delete trashed.
  /// Returns the trashed project file (`HistoryStore.delete`).
  @discardableResult
  func deleteProject(_ name: String) async throws -> URL? {
    deletingProjects.insert(name)
    defer { deletingProjects.remove(name) }
    let running = jobs(in: name).map(\.id).filter { runTasks[$0] != nil }
    cancelledForDelete.formUnion(running)
    for job in jobs(in: name) { cancel(job.id) }
    // A stopped run ends at its next await (`finish` lets go of its task); one that doesn't within
    // a few seconds finds the project closed (`Project.isOpen`) or gone (`project(for:)`) when it
    // comes to save.
    let deadline = ContinuousClock.now + .seconds(5)
    while running.contains(where: { runTasks[$0] != nil }), ContinuousClock.now < deadline {
      try? await Task.sleep(for: .milliseconds(50))
    }
    // Queued while it waited (the confirmation reads the queue live; this is the backstop), right
    // before the name is taken off the queue's list (`HistoryStore.delete`, `acceptsProject`).
    cancelledForDelete.formUnion(jobs(in: name).map(\.id).filter { runTasks[$0] != nil })
    for job in jobs(in: name) { cancel(job.id) }
    clientJobs.remove(project: name)
    releasePinnedProjects()
    if name == history.project.name { cancelVideoImport() }
    defer {
      if let step = imageStep, step.project == name, step.project != history.project.name { imageStep = nil }
    }
    let trashed = try await history.delete(name)
    // What's still listed of it (Recent, a run that hasn't stopped yet) names it no more.
    queue.forgetProject(name)
    return trashed
  }

  /// The canvas shows its step's own image, loaded: what mask tools may change
  /// (`canEditMask`).
  var canvasImageIsCurrent: Bool { !awaitsStepImage && !isLoadingCanvasImage }

  /// Brings back the mask the canvas image last had (`HistoryStore.storedMask`), once the image is
  /// on the canvas: it's the image's, so it registers no undo step. Not when another image took
  /// its place while it loaded, or something was painted meanwhile. Returns whether a mask came
  /// back.
  @discardableResult
  func restoreCanvasMask() async -> Bool {
    // Its paint layer comes back with it.
    await restoreCanvasPaint()
    guard let step = imageStep, step.project == history.project.name else { return false }
    let mask = await history.storedMask(tensorId: step.tensorId)
    // Whether its mask and paint were hidden, read with them.
    let hidden = await history.storedLayersHidden(tensorId: step.tensorId)
    guard let current = imageStep, current.project == step.project, current.tensorId == step.tensorId else { return false }
    if maskPendingTensorId == step.tensorId { maskPendingTensorId = nil }
    guard canvasMask == nil else { return false }
    landedMask = (step.tensorId, mask)
    if mask != nil || canvasPaint != nil, landedLayersHidden == nil {
      layersHidden = hidden
      landedLayersHidden = (step.tensorId, hidden)
    }
    guard let mask else { return false }
    canvasMask = mask
    return true
  }

  /// The last session's canvas image, back on the canvas after a relaunch with the mask it had.
  func restoreSessionImage(_ restoredImage: CGImage, tensorId: Int64, project: String) async {
    lastSavedTensorId = tensorId
    imageStep = (project, tensorId)
    image = restoredImage
    canvas.zoomToFit()
    await restoreCanvasMask()
    await loadCanvasDetail(tensorId: tensorId, project: project)
  }

  /// Whether `item` has a mask that can go on the canvas now (`applyMask(from:how:undoManager:)`).
  func canApplyMask(from item: HistoryItem) -> Bool {
    !item.isVideo && canPaintMask && hasMask(item)
  }

  /// Whether `item` has a mask: an input entry the one it holds, any other image the one it
  /// remembers (`HistoryStore.hasStoredMask`).
  func hasMask(_ item: HistoryItem) -> Bool {
    if item.isEntry { return item.entryMask?.mayHavePaint == true }
    return !item.isVideo && history.hasStoredMask(tensorId: item.tensorId)
  }

  /// `item`'s mask (`hasMask`), nil for none.
  func mask(of item: HistoryItem) async -> CanvasMask? {
    if item.isEntry { return item.entryMask?.mayHavePaint == true ? item.entryMask : nil }
    guard hasMask(item) else { return nil }
    return await history.storedMask(tensorId: item.tensorId)
  }

  /// `item`'s mask (`mask(of:)`) and the size of its image, which it's in the pixels of.
  func storedMask(of item: HistoryItem) async -> (mask: CanvasMask, size: CGSize)? {
    guard !item.isVideo, let tensorId = item.imageTensorId, let mask = await mask(of: item) else { return nil }
    let projectName = history.project.name
    if canvasShowsImage, imageStep?.tensorId == tensorId, imageStep?.project == projectName, let image {
      return (mask, CGSize(width: image.width, height: image.height))
    }
    guard let source = await history.image(tensorId: tensorId, in: projectName) else { return nil }
    return (mask, CGSize(width: source.width, height: source.height))
  }

  /// Puts `item`'s remembered mask on the canvas image, stretched to fill it, replacing the mask
  /// there or added to it: one undo step, “Use Mask”. False when it has none, or the canvas
  /// changed while it was read.
  @discardableResult
  func applyMask(from item: HistoryItem, how: MaskApplication, undoManager: UndoManager?) async -> Bool {
    guard canApplyMask(from: item), let target = image.map(ObjectIdentifier.init), let stored = await storedMask(of: item), image.map(ObjectIdentifier.init) == target else { return false }
    return applyMask(stored.mask, from: stored.size, how: how, undoManager: undoManager)
  }

  /// Puts a mask made on an image of `sourceSize` on the canvas image, stretched to fill it
  /// (`CanvasMask.scaled`): replacing the mask there, or adding or subtracting what it paints,
  /// then with `invert` flipped. One undo step named `actionName`. Subtracting needs a mask to
  /// take from; the others, a canvas that can be painted (`canPaintMask`).
  @discardableResult
  func applyMask(
    _ mask: CanvasMask, from sourceSize: CGSize, how: MaskApplication, invert: Bool = false,
    actionName: String = "Use Mask", undoManager: UndoManager?
  ) -> Bool {
    guard canvasShowsImage, let image, how == .subtract ? canEditMask && canvasMask != nil : canPaintMask else { return false }
    let strokes = Self.strokes(applying: mask, from: sourceSize, to: CGSize(width: image.width, height: image.height), how: how)
    var result = how == .replace ? CanvasMask() : canvasMask ?? CanvasMask()
    result.strokes += strokes
    if invert { result.strokes.append(.invert) }
    setMask(result.strokes.isEmpty ? nil : result, actionName: actionName, undoManager: undoManager)
    return true
  }

  /// The strokes that put `mask`, made on an image of `sourceSize`, on one of `size`, stretched to
  /// fill it: for replace, the mask's own; to add or subtract, only what it paints (its own erasing
  /// and inverting strokes would reach the mask there is, so a mask with any is flattened to one
  /// bitmap first), painting or erasing.
  nonisolated static func strokes(applying mask: CanvasMask, from sourceSize: CGSize, to size: CGSize, how: MaskApplication)
    -> [CanvasMask.Stroke]
  {
    let fitted = mask.scaled(from: sourceSize, to: size)
    guard how != .replace else { return fitted.strokes }
    let erases = how == .subtract
    if fitted.strokes.contains(where: { $0.erases || $0.kind == .invert }) {
      return fitted.flattenedStroke(width: Int(size.width), height: Int(size.height), erases: erases).map { [$0] } ?? []
    }
    return fitted.strokes.map { stroke in
      var stroke = stroke
      stroke.erases = erases
      return stroke
    }
  }

  /// Copy Mask: there's a mask on the canvas image.
  var canCopyMask: Bool {
    canvasShowsImage && canvasMask?.mayHavePaint == true
  }

  func copyMask() {
    guard canCopyMask, let canvasMask, let image else { return }
    copiedMask = CopiedMask(mask: canvasMask, size: CGSize(width: image.width, height: image.height))
  }

  /// Paste Mask: a copied mask and a canvas that can be painted.
  var canPasteMask: Bool {
    copiedMask != nil && canPaintMask
  }

  /// Replaces the canvas mask with the copied one, stretched to fill the image: one undo step.
  func pasteMask(undoManager: UndoManager?) {
    guard canPasteMask, let copiedMask else { return }
    applyMask(copiedMask.mask, from: copiedMask.size, how: .replace, actionName: "Paste Mask", undoManager: undoManager)
  }
}

// MARK: - Input entries

extension CreateModel {
  /// A moodboard change: recorded once the board has been left alone a moment.
  private func moodboardDidChange() {
    moodboardChanged = true
    moodboardSettling?.cancel()
    moodboardSettling = Task { [weak self] in
      guard (try? await Task.sleep(for: CreateModel.moodboardSettle)) != nil else { return }
      self?.recordMoodboardChange()
    }
  }

  /// Records a moodboard change still settling, as things are now: before the canvas changes, a
  /// run is queued, or something else is restored. The entry is written in turn (`flushEntries`
  /// waits for it).
  func recordMoodboardChange() {
    guard moodboardChanged else { return }
    moodboardChanged = false
    moodboardSettling?.cancel()
    moodboardSettling = nil
    if let input = entryInput(.moodboard) { recordEntry(input) }
  }

  /// Writes what History doesn't have yet: a moodboard change still settling, and the entries on
  /// their way. Before another project opens, and for checks.
  func flushEntries() async {
    recordMoodboardChange()
    flushSketchSave()
    await entryChain?.value
  }

  /// What a run from the screen follows, written first: `flushEntries`, then a Mask entry when the
  /// mask isn't the current entry's (`maskEntryInput`). Generate does it, and an agent's run from
  /// the screen before taking the screen's request.
  func recordEntriesBeforeRun() async {
    await flushEntries()
    if let input = drawEntryInput(), let source = canvasSource, let paint = source.paint {
      // Remembered, so the next run from the same canvas follows this one rather than another.
      let fade = drawFade(for: source)
      drawnEntry = (source.image, paint, activeMask, fade, nil)
      let image = source.image
      // The picture painted on, when it's a step: opening the entry brings it back with the paint
      // as a layer (`restore(entry:)`).
      let base: Int64? = if case .step(let tensorId) = entryCanvas().canvas { tensorId } else { nil }
      let size = CGSize(width: image.width, height: image.height)
      recordEntry(input) { [weak self] item in
        guard let self, let item else { return }
        if let base { history.setDrawBase(paint, baseTensorId: base, size: size, fade: fade, forEntry: item.tensorId) }
        guard let drawn = drawnEntry, drawn.image === image, drawn.paint == paint else { return }
        drawnEntry?.key = item.tensorId
      }
      await entryChain?.value
    } else if let input = maskEntryInput() {
      recordEntry(input)
      await entryChain?.value
    }
  }

  /// At quit there's no waiting for the chain's next turn (quit can come from inside one): the
  /// entries it hasn't taken up yet, and a moodboard change still settling, are written now, in
  /// order, off the main actor while this waits, within the deadline every quit handler shares (`QuitDeadline`). One the
  /// chain is already writing finishes on its own, or not at all; it's not written again.
  private func recordEntriesBeforeQuit() {
    saveSketchBeforeQuit()
    if moodboardChanged {
      moodboardChanged = false
      moodboardSettling?.cancel()
      if let input = entryInput(.moodboard) {
        pendingEntries.append(PendingEntry(input: input, before: history.currentTensorId, restores: restoreCount))
      }
    }
    let pending = pendingEntries
    pendingEntries = []
    let deadline = QuitDeadline.date
    var last: Int64?
    var adopted = adoptedImport
    // One being written: those after it follow it, and show its image when it was brought in.
    if let inWrite = entryInWrite, let appended = inWrite.write.wait(until: deadline) {
      if inWrite.follows() { last = appended.key }
      if let image = inWrite.importedImage, let tensorId = appended.imageTensorId { adopted = (image, tensorId) }
    }
    for entry in pending {
      var input = entry.input
      if input.reason != .imported, case .image(let image) = input.canvas, let adopted, adopted.image === image {
        input.canvas = .step(tensorId: adopted.tensorId)
      }
      // As the chain would: after the entry before it, unless something was restored since.
      let follows = entry.restores == restoreCount
      let parent = follows ? last ?? history.currentTensorId : input.parent
      input.parent = parent
      if let key = history.saveEntryBeforeQuit(input, after: parent, makeCurrent: follows, deadline: deadline), follows {
        last = key
      }
    }
  }

  /// What an entry made now would hold: the canvas (the image under a run's preview; none for a
  /// preview alone), its mask, and the whole moodboard. Nil until the project has loaded.
  func entryInput(_ reason: HistoryItem.EntryReason) -> HistoryStore.EntryInput? {
    guard history.isLoaded else { return nil }
    let canvas = entryCanvas()
    let styled = generationPrompts
    return HistoryStore.EntryInput(
      reason: reason, parent: history.currentTensorId, canvas: canvas.canvas, canvasImage: canvas.image,
      mask: canvas.image != nil ? activeMask : nil, moodboard: moodboard.items, model: selectedModel ?? "",
      prompt: styled.prompt, negativePrompt: styled.negativePrompt, seed: seed,
      settings: settings.map(JSONValue.fields(of:)) ?? [:])
  }

  /// The canvas as an entry holds it: the current project's step behind it, or the image itself
  /// when it isn't one yet.
  private func entryCanvas() -> (canvas: HistoryStore.EntryInput.Canvas, image: CGImage?) {
    guard let source = canvasSource, !source.isPreview else { return (.empty, nil) }
    if !source.isImported, let step = source.step, step.project == history.project.name,
       history.tree.step(tensorId: step.tensorId) != nil
    {
      return (.step(tensorId: step.tensorId), source.image)
    }
    if let adoptedImport, adoptedImport.image === source.image, history.tree.step(tensorId: adoptedImport.tensorId) != nil {
      return (.step(tensorId: adoptedImport.tensorId), source.image)
    }
    return (.image(source.image), source.image)
  }

  /// Writes an entry after those on their way. It follows the step that was current when it was
  /// gathered, or the entry written just before it when that's current now, and becomes current
  /// itself, unless another step was picked meanwhile. `landed` gets it (nil when none was written:
  /// it repeated the step before, or failed).
  private func recordEntry(_ input: HistoryStore.EntryInput, landed: ((HistoryItem?) -> Void)? = nil) {
    let previous = entryChain
    let project = history.project.name
    let pending = PendingEntry(input: input, before: history.currentTensorId, restores: restoreCount)
    let before = pending.before, restores = pending.restores
    pendingEntries.append(pending)
    entriesPending += 1
    entryChain = Task { [weak self] in
      await previous?.value
      guard let self else { return }
      defer { entriesPending -= 1 }
      // Still pending until it's written just below, unless quitting wrote it already; whatever
      // happens here, it's no longer quitting's to write once this is done.
      guard pendingEntries.contains(where: { $0.id == pending.id }) else {
        landed?(nil)
        return
      }
      defer { pendingEntries.removeAll { $0.id == pending.id } }
      guard history.project.name == project else {
        landed?(nil)
        return
      }
      var input = input
      // An image brought in just before is the canvas's step by now (an Imported entry always
      // stores its own: it's listed by it).
      if input.reason != .imported, case .image(let image) = input.canvas, let adoptedImport, adoptedImport.image === image,
         history.tree.step(tensorId: adoptedImport.tensorId) != nil
      {
        input.canvas = .step(tensorId: adoptedImport.tensorId)
      }
      // Still where the entries left it: the entry follows what's current.
      let current = history.currentTensorId
      // Not after a restore since it was gathered: it's written, but what was restored stays
      // current, as the screen shows it.
      let followsCurrent = restoreCount == restores
        && (current == input.parent || current == before || current == lastEntryKey)
      let parent = followsCurrent ? current : input.parent
      input.parent = parent
      // Nor when another step was picked or something restored while it was being written. A run's
      // result saved meanwhile doesn't count: a Generate waiting for the entry has to follow it.
      let picks = history.picks
      let becomesCurrent = { [weak self] () -> Bool in
        guard let self else { return false }
        return followsCurrent && restoreCount == restores && (history.currentTensorId == current || history.picks == picks)
      }
      // Taken from the pending ones just before it's written, once its tensors are made (off the
      // main actor, which quitting may hold meanwhile): from then on quitting waits for this write.
      let write = EntryWrite()
      let imported = input.reason == .imported ? input.canvasImage : nil
      let claim = { [weak self] () -> Bool in
        guard let self, pendingEntries.contains(where: { $0.id == pending.id }) else { return false }
        pendingEntries.removeAll { $0.id == pending.id }
        entryInWrite = EntryInWrite(write: write, follows: becomesCurrent, importedImage: imported)
        return true
      }
      defer { if entryInWrite?.write === write { entryInWrite = nil } }
      do {
        let item = try await history.saveEntry(
          input, after: parent, makeCurrent: becomesCurrent, write: write, claim: claim)
        if let item { lastEntryKey = item.tensorId }
        // An audio file History couldn't keep (too long, or it didn't read) is recorded as left
        // out: said once, as the entry is written, and again if it's opened (`restoreMoodboard`).
        let unkept = item?.entryMedia.count { $0.kind == "left_out" } ?? 0
        if unkept > 0 {
          statusNote = unkept == 1
            ? "An audio file on the moodboard is too long or unreadable to keep in History, so its Moodboard entry leaves it out."
            : "\(unkept) audio files on the moodboard are too long or unreadable to keep in History, so its Moodboard entry leaves them out."
        }
        landed?(item)
      } catch {
        errorMessage = "Couldn't record the change in History: \(error.localizedDescription)"
        landed?(nil)
      }
    }
  }

  /// The image just brought in is its Imported entry's step now: the canvas, still showing it,
  /// takes that step, so its mask is kept with it and a run from it follows it.
  private func adoptImport(_ newImage: CGImage, _ item: HistoryItem?) {
    guard let item, let tensorId = item.canvasTensorId else { return }
    adoptedImport = (newImage, tensorId)
    guard image === newImage, imageStep == nil, canvasIsImported else { return }
    let mask = canvasMask, hidden = layersHidden
    let paint = canvasPaint
    adoptsImport = true
    imageStep = (history.project.name, tensorId)
    adoptsImport = false
    canvasIsImported = false
    awaitsStepImage = false
    maskPendingTensorId = nil
    landedMask = (tensorId, nil)
    canvasMask = mask
    layersHidden = hidden
    paintPendingTensorId = nil
    landedPaint = (tensorId, nil)
    canvasPaint = paint
    // Drawn on before its entry landed: a sketch keeps it now.
    if paint != nil { sketchPaintDidChange() }
  }

  /// The Mask entry Generate writes first, in Generate or Edit mode, when the canvas has an image
  /// and its mask isn't the one the current entry holds (or, after a step that isn't an entry, when
  /// there's any): the run then follows it, and Use brings that mask back. Nil when there's none to
  /// write, or while a clip plays on the canvas.
  private func maskEntryInput() -> HistoryStore.EntryInput? {
    // With paint in Edit mode, the Draw entry holds the mask too (`drawEntryInput`).
    guard canvasClip == nil, history.isLoaded, !(effectiveCanvasMode == .edit && canvasSource?.paint?.mayHaveColor == true),
          let input = entryInput(.mask),
          case .step = input.canvas
    else { return nil }
    if let current = history.currentEntry {
      return HistoryStore.isDuplicate(history.signature(of: input), of: current) ? nil : input
    }
    return activeMask?.mayHavePaint == true ? input : nil
  }

  /// The Draw entry Generate writes first when the canvas image has paint (`CanvasPaint`): the
  /// image with the paint baked in, and the mask, as Draw Things records a canvas drawn on
  /// (`Reason.draw`). The run then follows it, and restoring it brings back the painted image.
  /// Nil when there's no paint, in Generate mode (the run doesn't take the canvas: a Mask entry is
  /// written as without paint), or when the Draw entry written last holds this very canvas, paint
  /// and mask and is still the current step.
  func drawEntryInput() -> HistoryStore.EntryInput? {
    guard canvasClip == nil, history.isLoaded, effectiveCanvasMode == .edit, let source = canvasSource, !source.isPreview,
          let paint = source.paint, paint.mayHaveColor
    else { return nil }
    // The same canvas, paint, mask and fade (Mask Blur, Outset and zoom), still current.
    if let drawn = drawnEntry, drawn.image === source.image, drawn.paint == paint, drawn.mask == activeMask,
       drawn.fade == drawFade(for: source), let key = drawn.key, history.currentTensorId == key
    {
      return nil
    }
    guard let baked = bakedCanvas(source.image, paint: paint, fade: drawFade(for: source)), var input = entryInput(.draw)
    else { return nil }
    input.canvas = .image(baked)
    input.canvasImage = baked
    input.mask = activeMask
    return input
  }

  /// `image` with `paint` baked in (`CanvasPaint.baked`, faded by `fade`), made once per image,
  /// paint and fade.
  func bakedCanvas(_ image: CGImage, paint: CanvasPaint, fade: CanvasPaint.Fade? = nil) -> CGImage? {
    if let cached = bakedCanvasCache, cached.image === image, cached.paint == paint, cached.fade == fade { return cached.baked }
    guard let baked = paint.baked(onto: image, fade: fade) else { return nil }
    bakedCanvasCache = (image, paint, fade, baked)
    return baked
  }

  /// How the next run from the screen fades the paint (`CanvasPaint.Fade`), in the canvas image's
  /// pixels, so its Draw entry holds the input the run takes: with a mask the run sends, the
  /// settings' Mask Blur and Outset (frame pixels) at the canvas zoom. Nil without one.
  private func drawFade(for source: CanvasSnapshot) -> CanvasPaint.Fade? {
    guard runTargetTakesMasks, screenFrameHasPaint, let mask = activeMask, let settings, let frameSize else { return nil }
    let placement = CanvasPlacement(
      sourceSize: CGSize(width: source.image.width, height: source.image.height), frameSize: frameSize, scale: source.scale,
      offset: source.offset)
    let zoom = max((placement.zoom.x + placement.zoom.y) / 2, 0.0001)
    return CanvasPaint.Fade(
      mask: mask, maskBlur: Double(settings.maskBlur) / zoom, maskBlurOutset: Int((Double(settings.maskBlurOutset) / zoom).rounded()))
  }

  /// Puts an input entry back: its canvas image (or an empty canvas), fitted, with its mask, and its
  /// whole moodboard, weights and all, without recording any of it again. It becomes the current
  /// step. The prompt, settings and seed stay as they are: an entry isn't a run.
  func restore(entry: HistoryItem) {
    guard entry.isEntry else { return }
    recordMoodboardChange()
    restoreCount += 1
    statusNote = nil
    stopFollowingRun()
    let projectName = history.project.name
    history.setCurrent(tensorId: entry.tensorId, exact: true)
    // A sketch is a picture, not a record of the inputs: opening it leaves the moodboard as it is.
    if !entry.isSketch {
      let restores = beginMoodboardRestore()
      Task { await restoreMoodboard(from: entry, restores: restores) }
    }
    lastSavedTensorId = nil
    canvasIsImported = false
    // A Draw entry opens on the picture it was painted on, with its paint as a layer that can
    // still be changed; without one, on its own image, the paint baked in.
    let drawBase = history.drawBase(ofEntry: entry)
    guard let tensorId = drawBase?.baseTensorId ?? entry.canvasTensorId else {
      imageStep = nil
      image = nil
      canvas.zoomToFit()
      return
    }
    imageStep = (projectName, tensorId)
    canvas.zoomToFit()
    showTask = Task {
      let first = tensorId
      var tensorId = tensorId, drawBase = drawBase
      var full = await whileLoadingCanvasImage {
        await Project.$isCanvasRead.withValue(true) { await history.image(tensorId: first, in: projectName) }
      }
      guard !Task.isCancelled, imageStep?.tensorId == tensorId, !imageIsPreview else { return }
      // Not the picture it was painted on after all (another image has its tensor id now): the
      // entry's own image, the paint baked in.
      if let record = drawBase, let loaded = full, !record.fits(loaded), let own = entry.canvasTensorId {
        drawBase = nil
        tensorId = own
        imageStep = (projectName, own)
        full = await whileLoadingCanvasImage {
          await Project.$isCanvasRead.withValue(true) { await history.image(tensorId: own, in: projectName) }
        }
        guard !Task.isCancelled, imageStep?.tensorId == own, !imageIsPreview else { return }
      }
      guard let full else { return canvasImageDidNotLoad("This image couldn't be read from the project.") }
      image = full
      if let drawBase { putBackDrawing(drawBase, of: entry, on: full, tensorId: tensorId) }
      putBackMask(entry.entryMask, on: tensorId)
      await loadCanvasDetail(tensorId: tensorId, project: projectName)
    }
  }

  /// Puts a Draw entry's paint back on the picture it was painted on (`image`, now on the canvas
  /// as `tensorId`), as that image's own (no undo step; kept as its paint), and notes the entry
  /// as the one this canvas already wrote, so the next run follows it rather than writing another.
  private func putBackDrawing(_ record: Project.DrawRecord, of entry: HistoryItem, on image: CGImage, tensorId: Int64) {
    guard imageStep?.tensorId == tensorId else { return }
    paintPendingTensorId = nil
    canvasPaint = record.paint
    landedPaint = nil
    drawnEntry = (image, record.paint, entry.entryMask, record.fade, entry.tensorId)
  }

  /// Puts a recorded moodboard back on the board (`replace`, which isn't recorded), remembering
  /// which of the project's tensors each image is, so the next entry shares them. Not when another
  /// board was put back after `restores` (`moodboardRestores` as this one began), or the project
  /// left, while the images loaded, and not when `step` can't be read, which it notes: returns
  /// whether it was.
  ///
  /// An entry's clips and audio files (`HistoryItem.entryMedia`, H3 Ref2VA's) go back among its
  /// images where they were: a clip as a link to the project's clip, an audio file as a new copy
  /// of the sound the project keeps. One no longer there (a clip deleted since) is left out, with a
  /// note, after `note` when there's one to keep.
  @discardableResult
  private func restoreMoodboard(from step: HistoryItem, restores: Int, note: String? = nil) async -> Bool {
    let projectName = history.project.name, renames = projectRenames.count
    // Taken before the step is read, which names a copy once it has landed.
    let landing = history.landingFullPictures
    guard let (images, media, fullPictures) = await history.moodboard(of: step) else {
      if moodboardRestores == restores {
        statusNote = [note, "The moodboard couldn't be read from the project, so it wasn't brought back."]
          .compactMap(\.self).joined(separator: " ")
      }
      return false
    }
    var placed: [(index: Int, item: MoodboardItem, audioId: Int64?)] = []
    var lost = 0
    let folder = Moodboard.mediaFolder
    for (record, samples) in media {
      if record.isClip, let tensorId = record.tensorId {
        guard moodboardRestores == restores, let clip = history.item(tensorId: tensorId), clip.isVideo,
              let thumbnail = await history.readThroughRename({ $0.image(for: clip) }).flatMap(\.self)
        else {
          lost += 1
          continue
        }
        let fitted = ImageLoader.fitted(thumbnail, maxSide: Moodboard.maxSide)
        placed.append((record.index, MoodboardItem(image: fitted, kind: .clip(project: projectName, tensorId: tensorId)), nil))
      } else if let samples, let rate = record.sampleRate, let audioId = record.audioId {
        nonisolated(unsafe) let sound = samples
        let name = record.name ?? "Audio"
        let item = await Task.detached { () -> MoodboardItem? in
          let id = UUID()
          let file = folder.appending(path: "\(id.uuidString).wav")
          try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
          guard (try? EntryAudio.write(sound, sampleRate: rate, to: file)) != nil else { return nil }
          guard let item = Moodboard.audioItem(id: id, file: file, name: name) else {
            try? FileManager.default.removeItem(at: file)
            return nil
          }
          return item
        }.value
        guard let item else {
          lost += 1
          continue
        }
        placed.append((record.index, item, audioId))
      } else {
        lost += 1
      }
    }
    guard moodboardRestores == restores else {
      for case .audio(let audio) in placed.map(\.item.kind) { try? FileManager.default.removeItem(at: audio.file) }
      return false
    }
    let imageItems = images.map {
      MoodboardItem(
        image: $0.image, weight: $0.weight, full: landing[$0.shuffleId] ?? fullPictures[$0.shuffleId].map(restoredFullPicture))
    }
    var items = imageItems
    for entry in placed.sorted(by: { $0.index < $1.index }) { items.insert(entry.item, at: min(entry.index, items.count)) }
    moodboard.replace(withItems: Moodboard.relabeled(items, renames: projectRenames.dropFirst(renames)))
    history.noteMoodboardShuffles(imageItems.map(\.id), images.map(\.shuffleId))
    let audio = placed.compactMap { entry in entry.audioId.map { (entry.item.id, $0) } }
    history.noteMoodboardAudio(audio.map(\.0), audio.map(\.1))
    if lost > 0 {
      let missing = lost == 1
        ? "A video or audio file on that moodboard is no longer in the project, so it wasn't brought back."
        : "\(lost) videos or audio files on that moodboard are no longer in the project, so they weren't brought back."
      statusNote = [note, missing].compactMap(\.self).joined(separator: " ")
    }
    return true
  }

  /// The full-size copy `record` names in the current project: the board's own when it has it.
  private func restoredFullPicture(_ record: FullPicture.Record) -> FullPicture {
    if let here = moodboard.items.lazy.compactMap(\.full).first(where: { $0.record == record }) { return here }
    let project = history.project, history = history
    return FullPicture(record) {
      // The project it's in stays readable after another opens; renamed, it's the current one's.
      if let stored = await project.read({ $0.fullPicture(record) }) { return stored }
      return await history.readThroughRename { $0.fullPicture(record) } ?? nil
    }
  }

  /// Puts `mask` (an entry's) on the canvas image `tensorId`, as its own: no undo step, and kept as
  /// the image's mask (`HistoryStore.setMask`), so the canvas shows it there from now on.
  private func putBackMask(_ mask: CanvasMask?, on tensorId: Int64) {
    guard imageStep?.tensorId == tensorId else { return }
    maskPendingTensorId = nil
    canvasMask = mask
    // As the run went in with it: shown.
    layersHidden = false
    landedLayersHidden = nil
    // Written whatever the image had, none included.
    landedMask = nil
    rememberCanvasMask()
    // The image's own paint layer: an entry holds none (a Draw entry's is baked into its image).
    Task { await restoreCanvasPaint() }
  }
}
