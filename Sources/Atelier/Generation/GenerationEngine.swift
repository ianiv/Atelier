@preconcurrency import _MediaGenerationKit
@preconcurrency import AudioConverter
import CoreGraphics
import CryptoKit
@preconcurrency import DataModels
@preconcurrency import Dflat
@preconcurrency import Diffusion
import Foundation
@preconcurrency import ImageGenerator
@preconcurrency import LocalImageGenerator
@preconcurrency import ModelZoo
@preconcurrency import NNC
import Synchronization
@preconcurrency import Upscaler
@preconcurrency import WeightsCache

/// Owns a cached pipeline for the current model and runs one generation at a time.
actor GenerationEngine {
  nonisolated struct Request: Sendable {
    /// The agent job that queued it (`ToolContext.jobID`), recorded in the step it saves. Never
    /// sent to a server: the step is saved on the device that queued the job.
    var agentJobID: String?
    var model: String
    var prompt: String
    var negativePrompt: String
    var seed: UInt32
    /// Every setting for this run, taken from the inspector when the job started.
    var configuration: PipelineConfiguration
    /// Edit mode: the canvas frame rendered at the output size, transparent where the image
    /// doesn't cover it (the engine turns those pixels into the inpaint mask).
    var canvas: CGImage?
    /// The image of the project step that `canvas` is exactly (fitted, same size), if any: the
    /// result follows that step. When not set, the canvas is saved as a step of its own first.
    var canvasTensorId: Int64?
    /// The image of the project step the result follows (the current step when the run
    /// started); nil follows the newest step.
    var parentTensorId: Int64?
    /// The canvas image came from outside the project (saved as an Imported step).
    var canvasIsImported = false
    /// Identifies the canvas `canvas` was rendered from (image, placement and size), so queued
    /// runs from the same canvas save it as a step only once.
    var canvasKey: String?
    /// Edit mode with a painted mask: the frame's mask codes as a PNG at the output size
    /// (`CanvasMask.frameMask`), sent as MGK's `.mask()` input. Set with `canvas`.
    var mask: Data?
    /// Merge the result back into the canvas image it was refined from (`CanvasMerge`), on the
    /// device whose project holds it. Set with `canvas` (`setRefineInputs`).
    var merge: RefineMerge?
    /// Edit mode: the mask on the canvas image when the job was queued, used or not, which that
    /// image remembers once the result is saved (`HistoryStore.save`). Set with `canvas`.
    var canvasSourceMask: CanvasSourceMask?
    /// Moodboard images sent as references (weight above zero only).
    var moodboard: [Reference] = []
    /// An audio file for video models that take one (`VideoModel.takesAudio`), kept by
    /// `AudioInputStore`.
    var audio: URL?
    /// H3 Ref2VA: a History clip the run takes as its reference video (`<Video 1>`) in place of a
    /// canvas image. Its frames are read when the job starts (`CreateModel.run`).
    var referenceVideo: ReferenceVideo?
    /// H3 Ref2VA: the moodboard's references in board order when it holds clips or audio files
    /// beside its pictures (`Ref2VAReferences.BoardEntry`), each `.picture` the next of
    /// `moodboard`. Empty when it holds pictures only: `moodboard` is then the board, in order.
    var references: [Ref2VAReferences.BoardEntry] = []
    /// The audio files the job reads: the Audio box's and the moodboard's, each a copy of its own
    /// (`AudioClip.snapshot`, `CreateModel.snapshotBoardAudio`), removed once no job uses it.
    var audioCopies: [URL] { (audio.map { [$0] } ?? []) + references.compactMap(\.audioURL) }
    /// Started from a timeline frame: where the result goes on the timeline.
    var placement: TimelinePlacement?
    /// Upscales a clip instead of generating (see `upscale(_:frames:progress:)`).
    var upscale: ClipUpscale?
    /// Upscales `canvas` instead of generating (`CreateModel`'s `upscaled(image:as:request:progress:)`).
    var imageUpscale: ImageUpscale?
    /// Matches a saved step's colors to its original instead of generating
    /// (`CreateModel.run(_:request:job:)`); its `record` is what the saved step keeps. Never sent to
    /// the engine or a server.
    var colorMatch: ColorMatch.Job?
    /// Saves an Edit screen look (grain and grading, `EditPipeline`) of a saved step as a new
    /// step after it instead of generating (`CreateModel.runEdit(_:request:job:)`), as
    /// `colorMatch` does; its `record` is what the saved step keeps. Never sent to the engine or
    /// a server.
    var edit: Edit.Job?
    /// Saves a saved step's depth map (`DepthMap`) as a new step after it instead of generating
    /// (`CreateModel.runDepthMap(_:request:job:)`), as `colorMatch` does. Always on this device;
    /// never sent to a server.
    var depthMap: DepthMap.Job?
    /// Saves a saved step with its unchanged pixels put back from its original (`Snapback.Job`)
    /// as a new step after it instead of generating (`CreateModel.runKeepUnchanged(_:request:job:)`),
    /// as `colorMatch` does. Always on this device; never sent to a server.
    var snapback: Snapback.Job?

    /// A job that makes a step from a saved one on this device rather than running the model:
    /// Match Colors to Original, an Edit screen save, Extract Depth Map or Keep Unchanged Pixels.
    /// It names the model its step was made with, but never loads it.
    var isStepJob: Bool { colorMatch != nil || edit != nil || depthMap != nil || snapback != nil }
  }

  /// What a run made: one frame for an image, every frame of a clip and its soundtrack for video.
  nonisolated struct Output: Sendable {
    var frames: OutputFrames
    /// PCM in [channels, samples] order at `audioSampleRate`.
    var audio: Tensor<Float>?
    var audioSampleRate: Int = 0
    /// Set for video; a clip plays at this rate.
    var framesPerSecond: Double?
    /// The audio file the run took (H3 Ref2VA, LongCat), resampled, kept with the clip.
    var audioInput: Tensor<Float>?

    var isVideo: Bool { framesPerSecond != nil }

    init(
      frames: OutputFrames, audio: Tensor<Float>? = nil, audioSampleRate: Int = 0, framesPerSecond: Double? = nil,
      audioInput: Tensor<Float>? = nil
    ) {
      self.frames = frames
      self.audio = audio
      self.audioSampleRate = audioSampleRate
      self.framesPerSecond = framesPerSecond
      self.audioInput = audioInput
    }

    init(
      frames: [Tensor<FloatType>], audio: Tensor<Float>? = nil, audioSampleRate: Int = 0, framesPerSecond: Double? = nil,
      audioInput: Tensor<Float>? = nil
    ) {
      self.init(
        frames: OutputFrames(frames), audio: audio, audioSampleRate: audioSampleRate, framesPerSecond: framesPerSecond,
        audioInput: audioInput)
    }
  }

  nonisolated struct Reference: Sendable {
    /// What the engine gets.
    var image: CGImage
    var weight: Float
    /// The picture as it came in, which the step keeps for Keep Unchanged Pixels
    /// (`Snapback.fullPicture`). The engine and servers never get it.
    var full: FullPicture?
  }

  nonisolated enum Progress: Sendable {
    case state(MediaGenerationPipeline.State)
    case preview(CGImage, step: Int, totalSteps: Int)
    /// A video run's preview: one image per latent frame, played as a flip-book.
    case previewFrames([CGImage], step: Int, totalSteps: Int)
    /// H3's upscale: what it's doing, and how far the whole job is.
    case upscaling(String, step: Int, totalSteps: Int)
  }

  private var pipeline: MediaGenerationPipeline?
  /// The shape of the image tensor the last video run gave the engine (its canvas, or a reference
  /// video's frames), for `--reference-video-check` to see what the engine got.
  private(set) var lastVideoImageShape: [Int]?
  /// The references the last video run gave the engine, in the order it got them (H3 Ref2VA's in
  /// request order, `MiniMaxH3References`; otherwise the canvas, the moodboard's `.shuffle` hints,
  /// the `.audio` hint), each with its tensor's shape (and in scripted runs a digest of its
  /// bytes), for `--reference-video-run` to log what the engine got.
  private(set) var lastVideoReferences: [String] = []
  /// The labels the last H3 Ref2VA run's references took in its prompt, in request order
  /// (`Ref2VAReferences.order`), e.g. "Audio 1 · Video 1, Picture 1", whether or not the run sent
  /// them as ordered references; nil for other models.
  private(set) var lastVideoLabels: String?
  /// The model and image inputs (canvas, then moodboard sizes) of the last run, see
  /// `dropCachedModelsIfInputsChanged`.
  private var lastImageInputs: (model: String, canvas: Bool, sizes: [[Int]])?
  /// Whether the weights cached for a model file (by its path) were built from a run with
  /// references, for the models in `versionsWithInputDependentWeights`; see
  /// `dropCachedModelsIfInputsChanged`. Missing means unknown.
  private var cachedWithReferences: [String: Bool] = [:]
  /// What `EightBitSHRepair` found in each model file, kept across launches (in memory only for
  /// scripted runs, which keep out of the user's settings).
  let fileChecks = ModelFileChecks(file: Automation.isRequested ? nil : ModelFileChecks.defaultFile)
  /// Whether `scanModelFiles` is running, and the folders to scan again once it's done.
  private var isScanningModelFiles = false
  private var pendingModelFileScan: [String]?
  /// Model files a run in this process found sound and loaded, by path, with the file's inode
  /// then. Neither the scan nor a later run reads them again while that file is there: the engine
  /// (its pipeline, the weights cache, JIT on-demand reads) may hold them open, and closing another
  /// SQLite connection to one would drop the locks the engine's own SQLite holds; a change to it
  /// since is the engine's own (fixed) rewrite, which keeps the inode. A file deleted and made
  /// again (a reinstall) has a new inode and is read again.
  private var loadedModelFiles: [String: UInt64] = [:]
  /// Whether the app is writing model files now (an import, a copy, a download, a move), set by
  /// the library. The scan asks before each file and leaves the rest for the next list refresh;
  /// its first look at a file is read-only either way, and a write's journal is never rolled back
  /// while this says the app is writing.
  nonisolated let writingModelFiles = Mutex<(@MainActor @Sendable () -> Bool)?>(nil)

  private var isRunning = false
  private var waiting: [CheckedContinuation<Void, Never>] = []

  private func waitForTurn() async {
    if isRunning {
      await withCheckedContinuation { waiting.append($0) }
    } else {
      isRunning = true
    }
    await CompiledPipelines.shared.open()
  }

  /// Hands the engine to the next waiting run, if any.
  private func endTurn() {
    CompiledPipelines.shared.saveNew()
    if waiting.isEmpty {
      isRunning = false
    } else {
      waiting.removeFirst().resume()
    }
  }

  /// Points MGK's default environment at the models folders (downloads go to the first; a file
  /// already there is looked up internal drives first, `lookupOrder`), loads their model lists
  /// (`ModelRegistry`), and drops any cached pipeline, along with the engine's kept prompt encoding
  /// (`WeightsCache.textEncoderOutput`, MiniMax H3), which names its text encoder by path.
  func setModelsDirectories(_ directories: [String]) async {
    let urls = directories.map { URL(fileURLWithPath: $0, isDirectory: true) }
    let order = Self.lookupOrder(urls, isInternal: Self.isOnInternalVolume)
    // Set before the folders: the engine ignores entries not in `externalUrls`, so neither order
    // of the two assignments can look in a folder that isn't in use.
    ModelZoo.lookupUrlsOrder = order
    MediaGenerationEnvironment.default.externalUrls = urls
    if order != loggedLookupOrder {
      loggedLookupOrder = order
      Log.engine.info("Models folder lookup order: \(order.map(\.path).joined(separator: ", "), privacy: .public)")
    }
    pipeline = nil
    await Self.withWeightsCache { $0.removeTextEncoderOutput() }
    await ModelLibrary.loadCustomSpecifications(in: urls, mode: .activation)
  }

  /// Rereads the models folders' model lists, for Refresh and when one changed outside the app.
  /// Unlike `setModelsDirectories(_:)`, the cached pipeline stays unless
  /// the loaded model's own entry changed, since it was built from that entry.
  /// `mode` says how hard Draw Things' lists are read (`DrawThingsLists.Mode`).
  func reloadCustomSpecifications(mode: DrawThingsLists.Mode) async {
    let urls = MediaGenerationEnvironment.default.externalUrls
    let model = pipeline?.model
    let before = model.flatMap { ModelZoo.specificationForModel($0) }.flatMap(Self.encoded)
    await ModelLibrary.loadCustomSpecifications(in: urls, mode: mode)
    if let model, before != ModelZoo.specificationForModel(model).flatMap(Self.encoded) {
      pipeline = nil
    }
  }

  /// `Specification` isn't Equatable; its encoding stands in for comparing two.
  private nonisolated static func encoded(_ specification: ModelZoo.Specification) -> Data? {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    return try? encoder.encode(specification)
  }

  /// The last lookup order logged, so it's logged once per change.
  private var loggedLookupOrder: [URL]?

  /// The order the engine looks for a file that's already in a models folder
  /// (`ModelZoo.lookupUrlsOrder`, read by `ModelZoo.filePathForModelDownloaded`): folders on an
  /// internal drive first, which load faster, each group kept in the person's order. Only the
  /// lookup moves: new downloads, imports and conversions still go to the first folder
  /// (`externalUrls.first`), and the model lists are still read in the person's order.
  nonisolated static func lookupOrder(_ folders: [URL], isInternal: (URL) -> Bool) -> [URL] {
    let onInternal = folders.filter(isInternal)
    return onInternal + folders.filter { !onInternal.contains($0) }
  }

  /// Whether `folder` is on an internal volume (`volumeIsInternal`) and holds real local files.
  /// Unknown counts as external, so a folder only moves ahead when the system says it's internal.
  /// iCloud Drive and other File Provider folders sit on the internal volume too, but a file there
  /// can be an evicted placeholder that still passes `fileExists`, so loading it would start a
  /// download of several GB: those count as external (`isUbiquitousItem`, `isCloudPath`).
  nonisolated static func isOnInternalVolume(_ folder: URL) -> Bool {
    guard let values = try? folder.resourceValues(forKeys: [.volumeIsInternalKey, .isUbiquitousItemKey]),
          values.volumeIsInternal == true, values.isUbiquitousItem != true
    else { return false }
    return !isCloudPath(folder.path)
  }

  /// Whether `path` may be a cloud folder. On a Mac that's under `~/Library/Mobile Documents`
  /// (iCloud Drive) or `~/Library/CloudStorage` (File Provider apps such as Dropbox). On iPad any
  /// folder outside the app's own container (`appHome`) is reached through a File Provider.
  nonisolated static func isCloudPath(_ path: String, onMac: Bool = isMac, appHome: String = NSHomeDirectory()) -> Bool {
    let folder = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path + "/"
    if onMac {
      return ["/Library/Mobile Documents/", "/Library/CloudStorage/"].contains { folder.contains($0) }
    }
    let home = URL(fileURLWithPath: appHome).resolvingSymlinksInPath().standardizedFileURL.path + "/"
    return !folder.hasPrefix(home)
  }

  #if os(macOS)
    nonisolated static let isMac = true
  #else
    nonisolated static let isMac = false
  #endif

  /// Points MGK at the models folders unless it already is, keeping the cached pipeline.
  func useModelsDirectories(_ directories: [String]) async {
    let urls = directories.map { URL(fileURLWithPath: $0, isDirectory: true) }
    if MediaGenerationEnvironment.default.externalUrls != urls {
      await setModelsDirectories(directories)
    }
  }

  /// Models from the catalog (built-in plus the model lists) whose files are in the models folders.
  /// Includes the community catalog (`CommunityCatalog`): MGK's offline list alone misses
  /// downloaded community models such as Krea 2 and Ideogram 4.
  func downloadedModels() async -> [MediaGenerationResolvedModel] {
    let models = await CommunityCatalog.models()
    return models.filter(\.isDownloaded).sorted {
      $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
    }
  }

  /// Loads (or reuses) the pipeline for `model` and returns its recommended configuration.
  func loadPipeline(for model: String) async throws -> PipelineConfiguration {
    try await PipelineConfiguration(pipeline(for: model).configuration)
  }

  func generate(
    _ request: Request,
    progress: @escaping @Sendable (Progress) -> Void
  ) async throws -> Output {
    // Create and agents (AgentServer) share this engine. The actor alone would interleave two
    // runs at their awaits, so each waits its turn.
    await waitForTurn()
    defer { endTurn() }
    try Task.checkCancellation()
    // An Ideogram 4 LoRA trained for the other version (4.0 or 4.6 dev) than the run's model and
    // refiner, which the engine would apply, is left out of this run only: the request the caller
    // saves keeps it. From this device's lists, so a server goes by its own.
    var request = request
    let (model, refiner, loras) = (request.model, request.configuration.refinerModel, request.configuration.loras.compactMap(\.file))
    let skipped = await MainActor.run { LoRAVersions.skipped(model: model, refiner: refiner, loras: loras) }
    if !skipped.isEmpty {
      Log.engine.info(
        "Skipping LoRAs trained for another Ideogram version than \(model, privacy: .public): \(skipped.joined(separator: ", "), privacy: .public)")
      request.configuration.loras.removeAll { $0.file.map(skipped.contains) ?? false }
    }
    // The engine drops a refiner it can't find (`LocalImageGenerator`'s `refinerModel.flatMap`
    // checks `isModelDownloaded`) and runs the whole schedule on the first model, which a model
    // distilled in two halves can't do well. Runs here on whichever device does the job, so a
    // server missing the file says so too.
    if let message = ModelDefaults.missingRefinerMessage(
      model: request.model, refiner: request.configuration.refinerModel,
      defaultRefiner: ModelZoo.defaultRefinerForModel(request.model),
      isDownloaded: { ModelZoo.isModelDownloaded($0) })
    {
      throw MediaGenerationKitError.generationFailed(message)
    }
    // A text encoder only an import makes (Fibo 2.0's, from before Atelier converted it) that no
    // folder has would crash the engine when it loads, so the run stops here instead.
    if let specification = ModelZoo.specificationForModel(request.model),
       case let missing = ModelLibrary.missingLocallyMadeFiles(of: specification), !missing.isEmpty
    {
      throw MediaGenerationKitError.generationFailed(ModelDefaults.missingFilesMessage(model: specification.name, files: missing))
    }
    // Without the model's own VAE file, the engine would decode with its default (Stable
    // Diffusion's) VAE whatever the model, and `checkModelFiles` passes over missing files.
    let families = await MainActor.run { VAEFamilies.current() }
    if let message = VAEChoices.ownVAEMissing(model: request.model, families: families) {
      throw MediaGenerationKitError.generationFailed(message)
    }
    // A VAE that can't be used stops the run here rather than running with the model's own: the
    // run asked for that VAE. Checked on whichever device does the job, from its own files, off
    // this actor (it reads the files' tensor tables).
    var vae = VAEChoices.Override.none
    if let file = request.configuration.autoencoder {
      do {
        vae = try await VAEChoices.checked(
          model: request.model, file: file, loras: request.configuration.loras.compactMap(\.file), families: families)
      } catch {
        throw MediaGenerationKitError.generationFailed(error.localizedDescription)
      }
    }
    ModelRewriteGuard.refuseRewritesInScriptedRun(ModelRewriteGuard.enginePaths(
      model: request.model, refiner: request.configuration.refinerModel,
      controls: request.configuration.controls.compactMap(\.file), vae: vae,
      width: Int(request.configuration.width), height: Int(request.configuration.height),
      hasLoRAs: !request.configuration.loras.isEmpty))
    try await checkModelFiles(Self.files(
      models: [request.model] + (request.configuration.refinerModel.map { [$0] } ?? []),
      loras: request.configuration.loras.compactMap(\.file), vaes: [vae.decoding, vae.encoding].compactMap(\.self)))
    let pipeline = try await pipeline(for: request.model)
    // A LoRA listed for both MiniMax H3 Image and H3 video has one version in the engine's table;
    // it's pointed at this run's model's before the engine filters LoRAs by version. Runs here on
    // whichever device does the job, from that device's model lists.
    let applied = request.configuration.loras.compactMap(\.file)
    await MainActor.run { LoRAVersions.prepare(model: model, refiner: refiner, loras: applied) }
    await applyPerformanceSettings(using: pipeline)
    await dropCachedModelsIfInputsChanged(request)
    await Self.logWeightsCache("before", request.model)
    do {
      let output = try await generateInTurn(request, vae: vae, pipeline: pipeline, progress: progress)
      rememberCachedWeights(of: request.model, withReferences: Self.sendsReferences(request))
      await Self.logWeightsCache("after", request.model)
      return output
    } catch {
      // The run may have stopped before or after its weights were cached.
      rememberCachedWeights(of: request.model, withReferences: nil)
      await Self.logWeightsCache("after", request.model)
      throw error
    }
  }

  /// `base` as the engine runs it. The engine links no prompt expander, so the prompt always goes
  /// in as written, whatever a preset, a project or an agent asks for; and Atelier keeps unchanged
  /// pixels itself after the decode (`Snapback`), mask-aware and on servers too, so the engine's
  /// own snapback never runs on top of it.
  nonisolated static func engineRunConfiguration(
    _ base: MediaGenerationPipeline.Configuration
  ) -> MediaGenerationPipeline.Configuration {
    var configuration = base
    configuration.expandPromptToJson = false
    configuration.snapback = false
    return configuration
  }

  /// `generate`'s run, in the engine's turn with the Performance settings applied.
  private func generateInTurn(
    _ request: Request, vae: VAEChoices.Override, pipeline: MediaGenerationPipeline,
    progress: @escaping @Sendable (Progress) -> Void
  ) async throws -> Output {
    var pipeline = pipeline
    if let video = request.configuration.videoModel,
       let output = try await generateVideo(request, video: video, vae: vae, pipeline: pipeline, progress: progress)
    {
      return output
    }
    // MGK takes no clip as an input: without the engine there's no reference video to send, and
    // running without it would make another video than the one asked for.
    if request.referenceVideo != nil || !request.references.isEmpty {
      throw MediaGenerationKitError.generationFailed("This model can't take a reference video here.")
    }
    // Ideogram 4.6 dev's limits, which the engine doesn't check: Generate, agents and servers
    // refuse such a job before it's queued, but a queued one can still reach here.
    if let problem = Ideogram46.problem(request) {
      throw MediaGenerationKitError.generationFailed(problem.localizedDescription)
    }
    let isIdeogram46 = Ideogram46.isIdeogram46(request.model)
    pipeline.configuration = Self.engineRunConfiguration(request.configuration.base)
    pipeline.configuration.seed = request.seed
    // Sol attention lives with the app's settings; MGK passes it on, and the engine uses it only
    // for MiniMax H3 Image here (`LocalImageGenerator.sampler`; H3 video runs `generateVideo`).
    pipeline.configuration.usesSolAttention = request.configuration.usesSolAttention
    pipeline.configuration.solAttentionStart = request.configuration.solAttentionStart
    pipeline.configuration.solAttentionTau = request.configuration.solAttentionTau
    pipeline.configuration.autoencoderForDecoding = vae.decoding
    pipeline.configuration.autoencoderForEncoding = vae.encoding
    pipeline.configuration.batchCount = 1
    pipeline.configuration.batchSize = 1
    // MGK takes encoded images; PNG keeps the canvas's transparency.
    var inputs: [MediaGenerationPipeline.Input] = []
    if let canvas = request.canvas {
      guard let png = ImageTensor.png(canvas) else { throw ProjectError.badImage }
      inputs.append(MediaGenerationPipeline.data(png))
      if let mask = request.mask { inputs.append(MediaGenerationPipeline.data(mask).mask()) }
    }
    for reference in request.moodboard {
      // MGK passes moodboard images on at their own size. The canvas is already on Ideogram 4.6's
      // grid: MGK draws it at the output size, a multiple of 64.
      let image = isIdeogram46 ? Ideogram46.snappedReference(reference.image) : reference.image
      guard let png = ImageTensor.png(image) else { throw ProjectError.badImage }
      inputs.append(MediaGenerationPipeline.data(png).moodboard())
    }
    let results = try await pipeline.generate(
      prompt: request.prompt,
      negativePrompt: request.negativePrompt,
      inputs: inputs,
      stateHandler: Self.stateHandler(
        forwardingTo: progress,
        size: CGSize(width: request.configuration.width, height: request.configuration.height))
    )
    guard !results.isEmpty else {
      throw MediaGenerationKitError.generationFailed("No image was returned")
    }
    // A video model reaches here only when the engine couldn't be called directly: its frames
    // come back without sound.
    if let video = request.configuration.videoModel {
      return Output(
        frames: results.flatMap { Self.frames(of: $0.tensor) },
        framesPerSecond: Self.framesPerSecond(video, request.configuration))
    }
    if let kept = Snapback.keepingUnchangedPixels(ImageTensor.rgb(results[0].tensor), of: request) {
      return Output(frames: [kept])
    }
    return Output(frames: [results[0].tensor])
  }

  // MARK: - Video

  /// Runs a video model on MGK's own engine instance, past MGK, which keeps only the frames:
  /// `LocalImageGenerator.generate` takes an audio file as an `.audio` hint and returns the
  /// soundtrack LTX and MiniMax H3 make. Moodboard images go in with their weights, which MGK
  /// fixes at 1. Returns nil when MGK's engine or the model's template can't be found (MGK changed
  /// its internals), so the run falls back to MGK, without sound.
  private func generateVideo(
    _ request: Request, video: VideoModel, vae: VAEChoices.Override, pipeline: MediaGenerationPipeline,
    progress: @escaping @Sendable (Progress) -> Void
  ) async throws -> Output? {
    guard let engine = Self.engineResources(),
          let template = Self.reflectedChild(pipeline, "storage").flatMap({
            Self.reflected($0, "recommendedTemplate", as: GenerationConfiguration.self)
          })
    else { return nil }
    let version = video.version
    var settings = request.configuration
    settings.seed = request.seed
    settings.batchCount = 1
    settings.batchSize = 1
    settings.numFrames = video.snapped(settings.numFrames)
    // The engine returns nothing, with no reason, when LongCat is missing any of these: only its
    // no-CFG path is wired (`isCfgEnabled`), and it needs an image and a voice to animate.
    if version == .longcatVideoAvatar1_5 {
      settings.guidanceScale = 1
      guard request.canvas != nil, request.audio != nil else {
        throw MediaGenerationKitError.generationFailed(
          "LongCat needs a portrait on the canvas and an audio file to lip-sync to.")
      }
    }
    let configuration = settings.engineConfiguration(template: template)

    // As MGK: the canvas is the image at the output size. Its transparency isn't a mask here:
    // the video models that take sound refuse a mask. A reference video takes the canvas's place:
    // the engine reads a canvas of 22 frames or more as one (`referenceClipSamples`).
    let image: Tensor<FloatType>?
    if let reference = request.referenceVideo {
      if let problem = ReferenceVideo.problem(
        takesReferences: video.takesReferences, strength: settings.strength, numFrames: settings.numFrames)
      {
        throw MediaGenerationKitError.generationFailed(problem)
      }
      // 17 n + 5 frames, no more than the run makes, at the clip's canvas size (`CreateModel.run`,
      // or a paired device's upload), usually made into the tensor already
      // (`ReferenceVideo.withTensor`). The engine sizes a clip itself (`minimaxH3CanvasSize`).
      let tensor = reference.tensor ?? reference.withTensor()?.tensor
      guard let tensor, tensor.shape.count == 4, tensor.shape[3] == 3, ReferenceVideo.isLength(tensor.shape[0]),
            tensor.shape[0] <= settings.numFrames
      else {
        throw MediaGenerationKitError.generationFailed(
          "The reference video has \(reference.frameCount) frames, which isn't a whole reference (17 n + 5, at least 22) for a \(settings.numFrames)-frame run.")
      }
      image = tensor
    } else {
      image = request.canvas.flatMap(ImageTensor.tensor(from:))
    }
    var hints: [(ControlHintType, [(AnyTensor, Float)])] = []
    let shuffles: [(AnyTensor, Float)] = request.moodboard.compactMap { reference in
      ImageTensor.tensor(from: reference.image).map { ($0 as AnyTensor, reference.weight) }
    }
    if !shuffles.isEmpty { hints.append((.shuffle, shuffles)) }
    var audioInput: Tensor<Float>?
    if let url = request.audio, video.takesAudio {
      audioInput = try Self.waveform(url, sampleRate: video.audioSampleRate)
    }
    // H3 Ref2VA's references in request order (`MiniMaxH3References`), for its labels; sent only
    // when they hold what the engine's own order can't (`Ref2VAReferences.needsOrder`: a clip's
    // soundtrack, the moodboard's clips and audio files), the Audio box's file then the last of them
    // rather than the `.audio` hint. Otherwise the run takes the path it always did: canvas,
    // `.shuffle` pictures, then the hint, which also runs a canvas picture below Strength 100%
    // (the engine lays out ordered references only from full noise). LongCat takes the hint.
    var references: MiniMaxH3References?
    if video.takesReferences {
      references = try Self.ref2vaReferences(
        request, hasCanvas: image != nil, pictureCount: shuffles.filter { $0.1 > 0 }.count, audioBox: audioInput,
        sampleRate: video.audioSampleRate, numFrames: settings.numFrames)
    }
    let sendsOrder =
      references != nil
        && Ref2VAReferences.needsOrder(canvasHasSound: request.referenceVideo?.soundtrack != nil, board: request.references)
    if !sendsOrder, let audioInput {
      hints.append((.audio, [(audioInput as AnyTensor, 1)]))
    }
    let hasSound = references?.items.contains {
      switch $0 {
      case .canvas(let soundtrack), .clip(_, let soundtrack): soundtrack != nil
      case .audio: true
      case .picture: false
      }
    } ?? (audioInput != nil)
    if hasSound {
      try await ModelLibrary.downloadAudioEncoder(for: request.model) { _, _, _ in }
    }

    let highResolution = Self.previewsAvailable && PerformanceSetting.highResolutionPreview
    let size = CGSize(width: settings.width, height: settings.height)
    let totalSteps = settings.steps
    let cancellation = EngineCancellation()
    let previews = PreviewDecoder()
    let prompt = request.prompt
    let negativePrompt = request.negativePrompt
    progress(.state(.preparing))
    let engineHints = hints
    lastVideoImageShape = image.map { Array($0.shape) }
    // In scripted runs, each with a digest of its bytes, so runs can tell whether the engine got
    // the same inputs.
    func digest<Element: TensorNumeric>(_ tensor: Tensor<Element>?) -> String {
      guard Automation.isRequested, let tensor else { return "" }
      let hash = tensor.withUnsafeBytes { SHA256.hash(data: $0) }
      return " sha256 " + hash.prefix(8).map { String(format: "%02x", $0) }.joined()
    }
    if sendsOrder, let references {
      // In request order, each picture the next `.shuffle` hint with a weight, as the engine takes them.
      var pictures = shuffles.filter { $0.1 > 0 }.makeIterator()
      let canvas = image.map { "\(Array($0.shape))\(digest($0))" } ?? "none"
      lastVideoReferences = references.items.map { item in
        switch item {
        case .canvas(let soundtrack):
          return "canvas \(canvas)"
            + (soundtrack.map { " soundtrack \(Array($0.shape))\(digest($0))" } ?? "")
        case .picture:
          let picture = pictures.next()
          return "picture \(picture.map { "\(Array($0.0.shape)) weight \($0.1)\(digest($0.0 as? Tensor<FloatType>))" } ?? "none")"
        case .clip(let clip, let soundtrack):
          return "clip \(Array(clip.shape))\(digest(clip))" + (soundtrack.map { " soundtrack \(Array($0.shape))\(digest($0))" } ?? "")
        case .audio(let waveform):
          return "audio \(Array(waveform.shape))\(digest(waveform))"
        }
      }
    } else {
      lastVideoReferences =
        (image.map { ["canvas \(Array($0.shape))\(digest($0))"] } ?? [])
          + shuffles.map { "picture \(Array($0.0.shape)) weight \($0.1)\(digest($0.0 as? Tensor<FloatType>))" }
          + (audioInput.map { ["audio \(Array($0.shape))\(digest($0))"] } ?? [])
    }
    lastVideoLabels = references.map { Self.labels(of: $0, canvasShape: lastVideoImageShape, numFrames: settings.numFrames) }
    let engineReferences = sendsOrder ? references : nil
    // The scheduler and VAE files aren't part of `GenerationConfiguration`; they ride on this
    // call's copy of the generator, as MGK's own local path does
    // (`MediaGenerationExecutionUtilities.generate`).
    let generator = {
      var generator = engine.generator
      generator.scheduler = settings.scheduler
      generator.autoencoderForDecoding = vae.decoding
      generator.autoencoderForEncoding = vae.encoding
      return generator
    }()
    let result: EngineResult = try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        engine.queue.async {
          let result = generator.generate(
            trace: ImageGeneratorTrace(fromBridge: true), image: image, scaleFactor: 1, mask: nil,
            hints: engineHints, text: prompt, negativeText: negativePrompt, configuration: configuration,
            fileMapping: [:], keywords: [], references: engineReferences,
            cancellation: { cancel in
              // Made to be called from another thread (MGK's bridge does), but not typed @Sendable.
              nonisolated(unsafe) let cancel = cancel
              cancellation.set { cancel() }
            },
            feedback: { signpost, _, latent in
              guard !cancellation.isCancelled else { return false }
              let state = Self.state(for: signpost, totalSteps: totalSteps)
              progress(.state(state))
              // Sampling is over (the engine reports one past the last step, then decodes): a
              // preview still waiting would only compete with decoding the video for the GPU and
              // Neural Engine, and the video replaces it moments later.
              switch signpost {
              case .sampling(let step) where step < totalSteps: break
              case .textEncoded, .imageEncoded, .controlsGenerated: break
              default: previews.close()
              }
              // The engine waits on this callback, and decoding a long video's preview takes
              // seconds (~4 s for 124 H3 frames with the tiny autoencoder), so it's decoded on
              // the preview queue instead. The latent is the engine's own CPU copy for this step
              // (`unet.decode(…).rawValue.toCPU()`), so it stays valid after the callback returns.
              if let latent, case .generating(let step, let total) = state {
                nonisolated(unsafe) let latent = latent
                previews.submit {
                  let frames = Self.previewFrames(
                    latent, version: version, highResolution: highResolution, size: size)
                  guard !frames.isEmpty else { return }
                  previews.deliver { progress(.previewFrames(frames, step: step, totalSteps: total)) }
                }
              }
              return !cancellation.isCancelled
            })
          previews.close()
          cancellation.finish()
          if cancellation.isCancelled {
            continuation.resume(throwing: CancellationError())
          } else {
            continuation.resume(returning: EngineResult(frames: result.0, audio: result.1))
          }
        }
      }
    } onCancel: {
      cancellation.cancel()
    }
    let frames = (result.frames ?? []).flatMap(Self.frames(of:))
    guard !frames.isEmpty else {
      throw MediaGenerationKitError.generationFailed("No video was returned")
    }
    var audio = result.audio?.first
    let framesPerSecond = Self.framesPerSecond(video, settings)
    // LongCat lip-syncs to the voice it's given and makes no sound: the clip keeps that voice.
    if audio == nil, version == .longcatVideoAvatar1_5, let audioInput {
      audio = AudioInput(waveform: audioInput, sampleRate: video.audioSampleRate).waveformTensor(
        videoFrames: frames.count, framesPerSecond: max(Int(framesPerSecond.rounded()), 1))
    }
    return Output(
      frames: frames, audio: audio, audioSampleRate: video.audioSampleRate,
      framesPerSecond: framesPerSecond, audioInput: audioInput)
  }

  /// An audio file as the engine takes it: [channels, samples] at `sampleRate`, read inside the
  /// file's security scope (a file picked on iPad).
  private static func waveform(_ url: URL, sampleRate: Int) throws -> Tensor<Float> {
    let access = url.startAccessingSecurityScopedResource()
    defer { if access { url.stopAccessingSecurityScopedResource() } }
    return try AudioInput(contentsOf: url.path, sampleRate: sampleRate).waveform
  }

  /// H3 Ref2VA's references for the engine in request order, as MiniMax's server lays them out
  /// (`Ref2VAReferences`): the canvas (the reference clip with its soundtrack when its sound goes
  /// in, or a picture), the moodboard's entries in board order (`request.references`, or its
  /// pictures), then the Audio box's file. The canvas and pictures stay where `generate` takes
  /// them (`image`, the `.shuffle` hint); the items say where each goes. Nil when there are none.
  private static func ref2vaReferences(
    _ request: Request, hasCanvas: Bool, pictureCount: Int, audioBox: Tensor<Float>?, sampleRate: Int,
    numFrames: Int
  ) throws -> MiniMaxH3References? {
    var items: [MiniMaxH3References.Item] = []
    if hasCanvas { items.append(.canvas(soundtrack: request.referenceVideo?.soundtrack)) }
    if request.references.isEmpty {
      items += Array(repeating: .picture, count: pictureCount)
    } else {
      var pictures = 0
      for entry in request.references {
        switch entry {
        case .picture:
          pictures += 1
          items.append(.picture)
        case .clip(let clip):
          // As the canvas's reference clip: read when the job started (`CreateModel.run`).
          let tensor = clip.tensor ?? clip.withTensor()?.tensor
          guard let tensor, tensor.shape.count == 4, tensor.shape[3] == 3, ReferenceVideo.isLength(tensor.shape[0]),
                tensor.shape[0] <= numFrames
          else {
            throw MediaGenerationKitError.generationFailed(
              "A moodboard clip has \(clip.frameCount) frames, which isn't a whole reference (17 n + 5, at least 22) for a \(numFrames)-frame run.")
          }
          items.append(.clip(tensor, soundtrack: clip.soundtrack))
        case .audio(let url, _):
          items.append(.audio(try waveform(url, sampleRate: sampleRate)))
        }
      }
      guard pictures == pictureCount else {
        throw MediaGenerationKitError.generationFailed("The moodboard's pictures don't match its references.")
      }
    }
    if let audioBox { items.append(.audio(audioBox)) }
    return items.isEmpty ? nil : MiniMaxH3References(items: items)
  }

  /// The labels `references` take in the prompt, by the one rule the Create screen shows them by
  /// (`Ref2VAReferences.order`), for logs.
  private static func labels(of references: MiniMaxH3References, canvasShape: [Int]?, numFrames: Int) -> String {
    var canvas: Ref2VAReferences.Source?
    var rest: [Ref2VAReferences.Source] = []
    func clip(_ tensor: Tensor<FloatType>, _ soundtrack: Tensor<Float>?) -> Ref2VAReferences.Source {
      .clip(frames: tensor.shape[0], width: tensor.shape[2], height: tensor.shape[1], hasSound: soundtrack != nil)
    }
    for item in references.items {
      switch item {
      case .canvas(let soundtrack):
        // The engine reads a canvas of 22 frames or more as a clip, else as a picture.
        if let shape = canvasShape, shape.count == 4, shape[0] >= ReferenceVideo.minimumFrames {
          canvas = .clip(frames: shape[0], width: shape[2], height: shape[1], hasSound: soundtrack != nil)
        } else {
          canvas = .picture
        }
      case .picture: rest.append(.picture)
      case .clip(let tensor, let soundtrack): rest.append(clip(tensor, soundtrack))
      // Lengths don't change labels.
      case .audio: rest.append(.audio(seconds: 0))
      }
    }
    let order = Ref2VAReferences.order(canvas: canvas, moodboard: rest, audioBox: nil, useClipSound: true, numFrames: numFrames)
    return order.entries.map { $0.labels.joined(separator: " · ") }.joined(separator: ", ")
  }

  // MARK: - Upscale

  /// Upscales an image with an ESRGAN model alone, as a strength 0 run does once it has loaded its
  /// model and encoded its prompt (`LocalImageGenerator.upscaleImageAndToCPU`), so it needs neither.
  func upscale(
    image: CGImage, model file: String, scale: Int, progress: @escaping @Sendable (Progress) -> Void
  ) async throws -> Output {
    await waitForTurn()
    defer { endTurn() }
    try Task.checkCancellation()
    progress(.state(.preparing))
    guard UpscalerZoo.isModelDownloaded(file), let tensor = ImageTensor.tensor(from: image) else {
      throw ProjectError.badImage
    }
    let upscaler = RealESRGANer<FloatType>(
      filePath: UpscalerZoo.filePathForModelDownloaded(file),
      nativeScaleFactor: UpscalerZoo.scaleFactorForModel(file),
      forcedScaleFactor: scale == 2 ? .x2 : .x4,
      numberOfBlocks: UpscalerZoo.numberOfBlocksForModel(file),
      isNHWCPreferred: DeviceCapability.isNHWCPreferred,
      tileSize: DeviceCapability.RealESRGANerTileSize)
    return try await onEngineQueue { _ in
      let graph = DynamicGraph()
      let result = graph.withNoGrad {
        upscaler.upscale(graph.variable(tensor.toGPU(0))).0.rawValue.toCPU()
      }
      return Output(frames: [result])
    }
  }

  /// Upscales (or at 1× enhances) `image` with Kandinsky ImageSR as `upscale` says, in turn with
  /// generations on the engine's queue after dropping the engine's cached models, as FlashVSR+
  /// does. Progress: preparing while loading, encoding the tiles, then a step a tile through the
  /// DiT, then decoding; Stop cancels between tiles.
  func upscaleImageWithKandinsky(
    _ image: CGImage, upscale: ImageUpscale, progress: @escaping @Sendable (Progress) -> Void
  ) async throws -> Output {
    guard case .kandinsky(let weights) = upscale.upscaler else { throw ProjectError.badImage }
    await waitForTurn()
    defer { endTurn() }
    try Task.checkCancellation()
    progress(.state(.preparing))
    let upscaler = KandinskyImageSRUpscaler(
      files: try KandinskyImageSRFiles.forJob(weights), scale: upscale.scale,
      creativity: upscale.creativity ?? KandinskyImageSRConfig.defaultCreativity)
    return try await onEngineQueue { shouldContinue in
      let result = try upscaler.run(
        image: image,
        progress: { phase, done, total in
          switch phase {
          case .loading: progress(.state(.preparing))
          case .encoding: progress(.state(.encodingInputs))
          case .upscaling: progress(.state(.generating(step: done, totalSteps: total)))
          case .decoding: progress(.state(.decoding))
          }
        },
        shouldContinue: shouldContinue)
      return Output(frames: [result])
    }
  }

  /// The depth map of `image` at its own size (`DepthMap.rgb`: grey, near white), with the
  /// engine's Depth Anything v2 as Draw Things runs it for a depth control
  /// (`ImageGeneratorUtils.extractDepthMap`, called from `LocalImageGenerator`'s `.depth` hint at
  /// the image's size). The estimator resizes to its own grid (518–1036 px on the short side) and
  /// the map is scaled back up. In turn with generations, on the engine's queue, as `upscale` is.
  func depthMap(image: CGImage) async throws -> Output {
    await waitForTurn()
    defer { endTurn() }
    try Task.checkCancellation()
    guard ImageGeneratorUtils.isDepthModelAvailable else { throw DepthMap.Failure.modelMissing }
    guard let tensor = ImageTensor.tensor(from: image) else { throw ProjectError.badImage }
    let width = image.width, height = image.height
    // As the generator decides it: the Metal Flash Attention setting, else the device's default
    // (`ModelPreloader.updateUseMFA`, which sets `DeviceCapability.isMFAEnabled` from the same).
    let mfa = PerformanceSetting.metalFlashAttention
    let usesFlashAttention = (mfa.value ?? mfa.automaticValue) > 0
    // Stop doesn't interrupt the estimate itself: `extractDepthMap` has no cancel hook (unlike the
    // samplers' `shouldContinue`), and it's one short forward pass of a ViT, a second or two; the
    // job checks for cancelling before and after it.
    return try await onEngineQueue { _ in
      let graph = DynamicGraph()
      let depth = graph.withNoGrad {
        ImageGeneratorUtils.extractDepthMap(
          graph.variable(tensor.toGPU(0)), imageWidth: width, imageHeight: height, usesFlashAttention: usesFlashAttention)
      }
      guard let rgb = DepthMap.rgb(depth: depth) else { throw ProjectError.badImage }
      return Output(frames: [rgb])
    }
  }

  /// Upscales a clip's `frames` as `request.upscale` says, to `request.configuration`'s size
  /// (FlashVSR+, ReCaVSR or SeedVR2, with the request's seed) or by its scale (Apple Super
  /// Resolution, Kandinsky VSR, which seeds each window's tiles from the request's seed).
  func upscale(
    _ request: Request, frames: [CGImage],
    progress: @escaping @Sendable (Progress) -> Void
  ) async throws -> Output {
    guard let upscale = request.upscale, let first = frames.first else { throw ProjectError.badImage }
    await waitForTurn()
    defer { endTurn() }
    try Task.checkCancellation()
    progress(.state(.preparing))
    switch upscale.method {
    case .system:
      let images = try await SystemSuperResolution.run(
        count: frames.count, width: first.width, height: first.height, scale: upscale.scale,
        input: upscale.isImage == true ? .image : .video,
        frame: { frames[$0] }
      ) { done, total, image in
        guard let image else { return progress(.state(.preparing)) }
        progress(.state(.generating(step: done, totalSteps: total)))
        progress(.preview(image, step: done, totalSteps: total))
      }
      let tensors = images.compactMap(ImageTensor.tensor(from:))
      guard tensors.count == frames.count else { throw ProjectError.badImage }
      return Output(frames: tensors)
    case .flashVSR:
      guard let files = FlashVSRFiles.installed(upscale.variant ?? .turbo) else {
        throw FlashVSRFiles.Failure.missing
      }
      let upscaler = FlashVSRUpscaler(
        files: files, width: request.configuration.width, height: request.configuration.height,
        seed: UInt64(request.seed))
      return try await onEngineQueue { shouldContinue in
        var tensors: [Tensor<FloatType>] = []
        try upscaler.run(
          count: frames.count, frame: { frames[$0] },
          progress: { phase, done, total in
            progress(.state(phase == .loading ? .preparing : .generating(step: done, totalSteps: total)))
          },
          shouldContinue: shouldContinue
        ) { tensors.append($0) }
        return Output(frames: tensors)
      }
    case .recaVSR:
      let files = try ReCaVSRFiles.forJob(upscale.weights ?? .full)
      let upscaler = ReCaVSRUpscaler(
        files: files, width: request.configuration.width, height: request.configuration.height,
        seed: UInt64(request.seed))
      return try await onEngineQueue { shouldContinue in
        var tensors: [Tensor<FloatType>] = []
        try upscaler.run(
          count: frames.count, frame: { frames[$0] },
          progress: { phase, done, total in
            progress(.state(phase == .loading ? .preparing : .generating(step: done, totalSteps: total)))
          },
          shouldContinue: shouldContinue
        ) { tensors.append($0) }
        return Output(frames: tensors)
      }
    case .seedVR2:
      let upscaler = SeedVR2VideoUpscaler(
        model: upscale.seedVR2Model ?? "", width: request.configuration.width,
        height: request.configuration.height, seed: request.seed)
      return try await onEngineQueue { shouldContinue in
        var tensors: [Tensor<FloatType>] = []
        try upscaler.run(
          count: frames.count, frame: { frames[$0] },
          progress: { _, done, total in progress(.state(.generating(step: done, totalSteps: total))) },
          shouldContinue: shouldContinue
        ) { tensors.append($0) }
        return Output(frames: tensors)
      }
    case .kandinskyVSR:
      // A queued job may come from a saved queue or another device: its files may have gone, and
      // its size is checked against this Mac's memory.
      if let problem = ClipUpscale.problem(
        width: first.width, height: first.height, scale: upscale.factor, method: .kandinskyVSR,
        weights: upscale.weights ?? .full)
      {
        throw KandinskyVSRUpscaler.Failure.cantRun(problem)
      }
      guard let scale = ClipUpscale.kandinskyScale(upscale.factor) else { throw ProjectError.badImage }
      // Every frame is here at once, as images, and every result until it's handed back: a clip
      // upscale, or another device's export sent here. Its length is checked too, worded for
      // either (the sheet already offered Export Video… for a clip too long here).
      let budget = ClipUpscale.kandinskyVSRMemoryBudget
      guard KandinskyVSRUpscaler.fits(
        width: first.width, height: first.height, scale: scale, frames: frames.count, holdsClip: true, budget: budget)
      else {
        let most = KandinskyVSRUpscaler.clipFrameLimit(width: first.width, height: first.height, scale: scale, budget: budget)
        throw KandinskyVSRUpscaler.Failure.cantRun(
          "This video is too long for Kandinsky VSR on this Mac, which holds all its frames at once: about \(most) frames of this size fit. Upscale a shorter part.")
      }
      var job = KandinskyVSRUpscaler(
        files: try KandinskyVSRFiles.forJob(upscale.weights ?? .full), width: first.width, height: first.height,
        scale: scale, seed: UInt64(request.seed))
      job.holdsClip = true
      let upscaler = job
      return try await onEngineQueue { shouldContinue in
        var tensors: [Tensor<FloatType>] = []
        // Once it's started, a network loading for the next pass doesn't send the Queue back to
        // Preparing: it stays upscaling at the units done.
        var started = false
        try upscaler.run(
          count: frames.count, frame: { FlashVSRImages.rgb(frames[$0]) },
          // Every unit of its work (each window's encode, each tile's DiT and decode), weighted by
          // time, so the Queue's time left follows it.
          progress: { phase, done, total in
            if phase == .upscaling { started = true }
            progress(.state(started ? .generating(step: done, totalSteps: total) : .preparing))
          },
          shouldContinue: shouldContinue
        ) { tensors.append($0) }
        return Output(frames: tensors)
      }
    case .h3:
      // Its frames are read one at a time, and never sent from another device (`upscaleClipWithH3`).
      throw MediaGenerationKitError.generationFailed("H3 upscaling runs on the device that has the video.")
    }
  }

  /// Upscales a clip with H3 as `request.upscale` says, from `width`×`height` to the
  /// `request.configuration`'s size, to be saved in `project`. `read` gives a frame of the clip;
  /// every frame is read before the work starts, and they and the frames made are in files, never
  /// held whole.
  func upscaleClipWithH3(
    _ request: Request, count: Int, width: Int, height: Int, project: URL, read: @escaping H3ClipFrames.Read,
    progress: @escaping @Sendable (Progress) -> Void
  ) async throws -> Output {
    await waitForTurn()
    defer { endTurn() }
    try Task.checkCancellation()
    progress(.state(.preparing))
    let size = (width: Int(request.configuration.width), height: Int(request.configuration.height))
    let upscaler = H3VideoUpscaler(
      width: width, height: height, size: size, settings: request.upscale?.h3 ?? H3UpscaleSettings(secondPass: .off),
      seed: request.seed)
    if let failure = upscaler.job.problem() { throw H3VideoUpscaler.worded(failure) }
    let frames = try H3ClipFrames(count: count, source: (width, height), size: size, project: project)
    let parts = 1000
    progress(.upscaling("Reading the video…", step: 0, totalSteps: parts))
    let shots = try await frames.read(count: count, read)
    try await upscaleWithH3(upscaler, shots: shots, frames: frames) { update in
      progress(.upscaling(H3VideoUpscaler.title(update.phase), step: Int(update.fraction * Double(parts)), totalSteps: parts))
    }
    return Output(frames: OutputFrames(frames.output))
  }

  /// Runs H3's upscaler in the engine's turn. MGK makes the engine from a model: the second pass's,
  /// or without one any installed model, of which nothing is loaded. `progress` hears only what
  /// changes on screen, since the engine reports every tile.
  private func upscaleWithH3(
    _ upscaler: H3VideoUpscaler, shots: [Range<Int>], frames: H3FrameStream,
    progress: @escaping @Sendable (MiniMaxH3VideoUpscale.Progress) -> Void
  ) async throws {
    let job = upscaler.job
    if let failure = job.problem() { throw H3VideoUpscaler.worded(failure) }
    var engineModel = pipeline?.model
    if case .subtle(let file) = job.secondPass { engineModel = file }
    if engineModel == nil { engineModel = await downloadedModels().first?.file }
    guard let engineModel else {
      throw MediaGenerationKitError.generationFailed("Add a model to the models folder first; H3 upscaling needs the engine it starts.")
    }
    await applyPerformanceSettings(using: try await pipeline(for: engineModel))
    guard let generator = Self.engineResources()?.generator else {
      throw H3VideoUpscaler.worded(MiniMaxH3VideoUpscale.Failure.generationFailed)
    }
    ModelRewriteGuard.refuseRewritesInScriptedRun(generator.filesRewritten(by: job))
    try await checkModelFiles(job.filesOpened())
    nonisolated(unsafe) let engine = generator
    try await onEngineQueueCancellable { cancellation in
      var steps = H3VideoUpscaler.ProgressSteps()
      do {
        try engine.upscaleVideo(
          job, shots: shots, frame: { index in try autoreleasepool { try frames.frame(index) } },
          sourceFrame: { index in try autoreleasepool { try frames.sourceFrame(index) } },
          cancellation: { stop in
            nonisolated(unsafe) let stop = stop
            cancellation.set { stop() }
          },
          progress: { update in
            if steps.isNew(update) { progress(update) }
            return !cancellation.isCancelled
          },
          output: { index, frame in try autoreleasepool { try frames.write(index, frame) } })
      } catch {
        throw H3VideoUpscaler.worded(error)
      }
    }
  }

  /// Upscales a timeline into a video file as `TimelineComposition.exportUpscaled` wants it, in the
  /// engine's turn, so never alongside a generation.
  func writeUpscaledVideo(
    of composition: TimelineComposition, to url: URL, codec: VideoCodec, upscale: TimelineUpscale,
    progress: @escaping @Sendable (Double) -> Void
  ) async throws {
    let frames = Double(max(composition.frameCount, 1))
    try await inTurn {
      switch upscale.method {
      case .system:
        try await composition.writeWithSystemSuperResolution(to: url, codec: codec, scale: upscale.scale) {
          progress(Double($0) / frames)
        }
      case .flashVSR, .recaVSR, .kandinskyVSR, .seedVR2:
        try await self.onEngineQueue { shouldContinue in
          try composition.writeStreamed(
            to: url, codec: codec, upscale: upscale, shouldContinue: shouldContinue, progress: progress)
        }
      case .h3:
        let size = upscale.outputSize(width: composition.width, height: composition.height)
        let upscaler = H3VideoUpscaler(
          width: composition.width, height: composition.height, size: size, settings: upscale.h3,
          // An export has no seed of its own: the same export makes the same frames.
          seed: 0)
        if let failure = upscaler.job.problem() { throw H3VideoUpscaler.worded(failure) }
        let shots = try await composition.shots()
        try await composition.writeWithH3(to: url, codec: codec, size: size) { frames in
          try await self.upscaleWithH3(upscaler, shots: shots, frames: frames) { progress($0.fraction) }
        }
      }
    }
  }

  /// Runs `work`, which writes a model with LoRAs merged into it (`ModelMerge.merge`), in turn with
  /// generations on the engine's queue after dropping the engine's cached models, as FlashVSR+
  /// does: it runs graphs of its own, and ccv's Metal kernel cache isn't safe to fill from two
  /// threads at once. `work` checks `shouldContinue`, which turns false when the task is cancelled.
  func mergingModel(_ work: @escaping @Sendable (_ shouldContinue: @escaping () -> Bool) throws -> Void) async throws {
    await waitForTurn()
    defer { endTurn() }
    try Task.checkCancellation()
    try await onEngineQueue(work)
  }

  /// Runs `work` in the engine's turn, so it never runs alongside a generation.
  private func inTurn<T: Sendable>(_ work: @concurrent @Sendable () async throws -> T) async throws -> T {
    await waitForTurn()
    defer { endTurn() }
    try Task.checkCancellation()
    return try await work()
  }

  /// Runs `work`, which moves model files between the models folders, in the engine's turn with
  /// nothing loaded from them: the cached pipeline and the weights the engine keeps in memory go
  /// first, and the run after waits. Then points MGK at `directories` again, rereading their
  /// model lists, which a move changes, before that run.
  func movingModelFiles<T: Sendable>(
    reloading directories: [String], _ work: @concurrent @Sendable () async throws -> T
  ) async throws -> T {
    await waitForTurn()
    defer { endTurn() }
    pipeline = nil
    // Applies the cache drop on the generation queue, where the preloader holds the weights.
    try await onEngineQueue { _ in }
    do {
      let result = try await work()
      await setModelsDirectories(directories)
      return result
    } catch {
      await setModelsDirectories(directories)
      throw error
    }
  }

  /// Runs `work` on the engine's queue after dropping the models the engine keeps loaded, which
  /// FlashVSR+ needs the memory of. Call it in the engine's turn. `work` checks `shouldContinue`,
  /// which turns false when the task is cancelled.
  private func onEngineQueue<T: Sendable>(
    _ work: @escaping @Sendable (_ shouldContinue: @escaping () -> Bool) throws -> T
  ) async throws -> T {
    try await onEngineQueueCancellable { cancellation in try work { !cancellation.isCancelled } }
  }

  /// `onEngineQueue` for work that hands the engine's own way to stop to `EngineCancellation.set`,
  /// so a step stops midway.
  private func onEngineQueueCancellable<T: Sendable>(
    _ work: @escaping @Sendable (_ cancellation: EngineCancellation) throws -> T
  ) async throws -> T {
    if var dictionary = Self.engineWorkspace()?.dictionary {
      for key in ["total_weights_cache", "keep_model_in_memory"] {
        let value = dictionary[key, Int.self]
        dictionary[key, Int.self] = 0
        dictionary[key, Int.self] = value
      }
    }
    lastImageInputs = nil
    cachedWithReferences = [:]
    // The engine's queue, so this never runs alongside another model.
    let queue = Self.engineResources()?.queue ?? DispatchQueue(label: "Atelier.upscale")
    let cancellation = EngineCancellation()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        queue.async {
          defer { cancellation.finish() }
          do {
            continuation.resume(returning: try work(cancellation))
          } catch {
            continuation.resume(throwing: error)
          }
        }
      }
    } onCancel: {
      cancellation.cancel()
    }
  }

  /// Stable Video Diffusion plays at its FPS setting; the others at the rate they were trained at.
  private static func framesPerSecond(_ video: VideoModel, _ settings: PipelineConfiguration) -> Double {
    video.version == .svdI2v ? Double(max(settings.fps, 1)) : video.framesPerSecond
  }

  /// A result tensor's frames: the engine returns one tensor per frame, or a batch of them.
  private static func frames(of tensor: Tensor<FloatType>) -> [Tensor<FloatType>] {
    let shape = tensor.shape
    guard shape.count == 4, shape[0] > 1 else { return [tensor] }
    return (0..<shape[0]).map { tensor[$0..<($0 + 1), 0..<shape[1], 0..<shape[2], 0..<shape[3]].copied() }
  }

  /// MGK's mapping of the engine's signposts (`MediaGenerationPipeline.State.init(signpost:)`).
  private nonisolated static func state(
    for signpost: ImageGeneratorSignpost, totalSteps: Int
  ) -> MediaGenerationPipeline.State {
    switch signpost {
    case .textEncoded: .encodingText
    case .imageEncoded, .controlsGenerated: .encodingInputs
    case .sampling(let step):
      .generating(step: min(max(step + 1, 1), max(totalSteps, 1)), totalSteps: totalSteps)
    case .imageDecoded: .decoding
    case .secondPassImageEncoded, .secondPassSampling, .secondPassImageDecoded, .faceRestored,
         .imageUpscaled:
      .postprocessing
    }
  }

  /// Every latent frame of a preview, decoded with the tiny autoencoder (High Resolution
  /// Preview) or straight from the latent and scaled to the output size.
  private nonisolated static func previewFrames(
    _ latent: Tensor<FloatType>, version: ModelVersion, highResolution: Bool, size: CGSize
  ) -> [CGImage] {
    let images = ImageConverter.cgImages(
      fromLatent: latent, canUseTAESD: highResolution, version: version
    ).0
    return highResolution ? images : images.map { scaled($0, to: size) ?? $0 }
  }

  /// The engine instance MGK built (`MediaGenerationEnvironment.Storage.cachedLocalResources`),
  /// with the queue it runs on; nil until the first run creates it.
  private static func engineResources() -> (generator: LocalImageGenerator, queue: DispatchQueue)? {
    let storage = reflectedChild(MediaGenerationEnvironment.default, "storage")
    let resources = storage.flatMap { reflectedChild($0, "cachedLocalResources") }
    guard let generator = resources.flatMap({ reflected($0, "generator", as: LocalImageGenerator.self) }),
          let queue = resources.flatMap({ reflected($0, "queue", as: DispatchQueue.self) })
    else { return nil }
    return (generator, queue)
  }

  /// The folder MGK made for this run's engine (`MediaGenerationLocalResources.tempDir`), once
  /// there is one.
  nonisolated static var temporaryDirectory: URL? {
    let storage = reflectedChild(MediaGenerationEnvironment.default, "storage")
    let resources = storage.flatMap { reflectedChild($0, "cachedLocalResources") }
    guard let path = resources.flatMap({ reflected($0, "tempDir", as: String.self) }) else { return nil }
    return URL(fileURLWithPath: path, isDirectory: true)
  }

  #if os(iOS)
    /// Tells the engine a run is under way. MGK doesn't, and without it `ModelPreloader` answers
    /// going to the background by starting a UIKit background task that waits for the generation
    /// queue: with a run on that queue the task can't end, so iPadOS ends the app about 30 seconds
    /// later. False until the engine exists (MGK creates it on the first run).
    @MainActor static func setEngineGenerating(_ isGenerating: Bool) -> Bool {
      guard let generator = engineResources()?.generator else { return false }
      if isGenerating { generator.startGenerating() } else { generator.stopGenerating() }
      return true
    }
  #endif

  /// Hands the Performance settings to the engine through the same workspace dictionary Draw
  /// Things writes them to. Its model preloader subscribes to those keys and applies a change
  /// (dropping cached weights when needed) on the generation queue, ahead of the next run.
  private func applyPerformanceSettings(using pipeline: MediaGenerationPipeline) async {
    if Self.engineWorkspace() == nil {
      // MGK creates the engine on the first generation. Make it now with a run that fails before
      // loading anything (a moodboard image that doesn't decode), so even the first real run gets
      // these settings: the preloader reads them when it subscribes, as the engine starts.
      var warmUp = pipeline
      warmUp.configuration.steps = 1
      _ = try? await warmUp.generate(
        prompt: "", negativePrompt: "",
        inputs: [MediaGenerationPipeline.data(Data([0])).moodboard()])
    }
    guard var dictionary = Self.engineWorkspace()?.dictionary else { return }
    // Setting an unchanged value is a no-op in Dflat, so this only acts on changes.
    for setting in PerformanceSetting.allCases {
      dictionary[setting.rawValue, Int.self] = setting.value
    }
  }

  /// Engine workaround: a model whose denoiser has a different parameter set depending on the
  /// images sent. Flux.3 builds its reference refiner blocks (`content_mode_blocks.image_cond`)
  /// only when a run has references (`Flux3` in Flux3.swift). With the kontext modifier the
  /// canvas is the first reference and the moodboard images follow (`LocalImageGenerator`'s
  /// reference encoding); without it there are none. The weights cache keeps the denoiser under
  /// the model file either way (`UNetProtocol`'s `weightsCacheKey`: file path plus the TeaCache
  /// suffix), so after a run without references a run with them finds the cache, skips reading
  /// the file and leaves those blocks unloaded: the canvas is ignored or the result is a patchwork
  /// of tiles. Other models running in between don't change that, so whether a model's cached
  /// weights had references is remembered per file (`cachedWithReferences`), and its entries
  /// (every key starting with its file path) are removed, on the generation queue before this run
  /// loads anything, whenever this run's differs or isn't known. Other models and the text
  /// encoders stay cached. Flux.1, Flux.2, Qwen Image, Fibo 2 and MOSS Image don't need this:
  /// their denoisers have the same parameters either way, and their fixed encoders, which differ,
  /// are cached under a separate `path:[fixed]:ref` key (`UNetFixedEncoder`).
  ///
  /// Separately, the model preloader reuses a model compiled for other inputs
  /// (`ModelPreloader.retrieveUNet` doesn't compare them), so for the models it holds
  /// (`ModelPreloader.isEnabled`) "keep model in memory" is set to 0 and back when the canvas
  /// presence or image sizes change between two runs of the same model. A reference video
  /// counts as a canvas whose size includes its frame count.
  ///
  /// H3 Ref2VA needs no weights drop for a reference video: its denoiser has the same parameters
  /// with or without one (the clip reaches it as encoded latents and text encoder images), so it
  /// isn't in `versionsWithInputDependentWeights`.
  private func dropCachedModelsIfInputsChanged(_ request: Request) async {
    let images = [request.canvas].compactMap(\.self) + request.moodboard.map(\.image)
    let reference = request.referenceVideo.map { video in
      video.tensor.map { [$0.shape[2], $0.shape[1], $0.shape[0]] }
        ?? [video.frames.first?.width ?? 0, video.frames.first?.height ?? 0, video.frames.count]
    }
    let inputs = (
      model: request.model, canvas: request.canvas != nil || reference != nil,
      sizes: (reference.map { [$0] } ?? []) + images.map { [$0.width, $0.height] }
    )
    defer { lastImageInputs = inputs }
    let model = request.model
    if let last = lastImageInputs, last.model == inputs.model,
       last.canvas != inputs.canvas || last.sizes != inputs.sizes,
       Self.isPreloaded(model), var dictionary = Self.engineWorkspace()?.dictionary
    {
      // The preloader applies each change in order on the generation queue, ahead of this run.
      let value = dictionary["keep_model_in_memory", Int.self]
      dictionary["keep_model_in_memory", Int.self] = 0
      dictionary["keep_model_in_memory", Int.self] = value
    }
    await dropCachedWeights(of: model, unlessBuiltWithReferences: Self.sendsReferences(request))
  }

  /// Removes `model`'s weights cache entries unless they're known to come from a run whose
  /// references match `references`, see `dropCachedModelsIfInputsChanged`.
  private func dropCachedWeights(of model: String, unlessBuiltWithReferences references: Bool) async {
    guard Self.versionsWithInputDependentWeights.contains(ModelZoo.versionForModel(model)) else { return }
    // The path the engine reads the model from (`LocalImageGenerator`'s sampler `filePath`).
    let path = ModelZoo.filePathForModelDownloaded(model)
    guard cachedWithReferences[path] != references else { return }
    await Self.withWeightsCache { cache in
      guard let keys = Self.weightsCacheKeys(cache) else { return }
      let removed = keys.filter { $0 == path || $0.hasPrefix(path + ":") }
      guard !removed.isEmpty else { return }
      for key in removed {
        _ = cache.remove(at: key)
      }
      Log.engine.info(
        "References switched \(references ? "on" : "off", privacy: .public): dropped \(removed.count, privacy: .public) cached weights of \(model, privacy: .public)")
    }
  }

  /// Records, after a run of `model`, whether the weights it left cached were built with
  /// references (nil when unknown), for the models `dropCachedModelsIfInputsChanged` checks.
  private func rememberCachedWeights(of model: String, withReferences references: Bool?) {
    guard Self.versionsWithInputDependentWeights.contains(ModelZoo.versionForModel(model)) else { return }
    cachedWithReferences[ModelZoo.filePathForModelDownloaded(model)] = references
  }

  /// Whether the engine sends `request`'s images to the model as references: only with the
  /// kontext modifier, from the model or a LoRA (`ImageGeneratorUtils.modifierForModel`), and
  /// then the canvas and every moodboard image, whose weights MGK fixes at 1
  /// (`LocalImageGenerator`'s reference encoding skips only weight 0).
  private nonisolated static func sendsReferences(_ request: Request) -> Bool {
    let modifier = ImageGeneratorUtils.modifierForModel(
      request.model, LoRAs: request.configuration.loras.compactMap(\.file))
    guard modifier == .kontext || modifier == .kontextKv else { return false }
    return request.canvas != nil || !request.moodboard.isEmpty
  }

  /// Model versions whose denoiser builds a different parameter set depending on whether a run
  /// has references, see `dropCachedModelsIfInputsChanged`.
  private nonisolated static let versionsWithInputDependentWeights: Set<ModelVersion> = [.flux3_5b]

  /// Whether the model preloader holds `model` (`ModelPreloader.isEnabled`): SD 1.x, SD 2, SDXL
  /// base or refiner and SSD-1B, without a separate text encoder.
  private nonisolated static func isPreloaded(_ model: String) -> Bool {
    let version = ModelZoo.versionForModel(model)
    guard [.v1, .v2, .sdxlBase, .sdxlRefiner, .ssd1b].contains(version) else { return false }
    return ModelZoo.textEncoderVersionForModel(model) == nil
  }

  /// The engine's weights cache (`ModelPreloader.weightsCache`, the instance `LocalImageGenerator`
  /// hands every model it loads). It isn't thread-safe and the engine uses it on its generation
  /// queue, so `body` runs there; nil until the engine exists.
  @discardableResult
  private nonisolated static func withWeightsCache<T: Sendable>(
    _ body: @escaping @Sendable (WeightsCache) -> T
  ) async -> T? {
    guard let queue = engineResources()?.queue else { return nil }
    return await withCheckedContinuation { continuation in
      queue.async {
        let cache = engineResources().flatMap {
          reflected($0.generator.modelPreloader, "weightsCache", as: WeightsCache.self)
        }
        continuation.resume(returning: cache.map(body))
      }
    }
  }

  /// The keys of the weights cache's entries (`WeightsCache.map`, private): a model's are its file
  /// path plus a suffix. Call on the generation queue.
  private nonisolated static func weightsCacheKeys(_ cache: WeightsCache) -> [String]? {
    guard let map = reflectedChild(cache, "map") else { return nil }
    guard let dictionary = map as? [String: Any] else {
      reportMissing("WeightsCache.map as [String: Item]")
      return nil
    }
    return Array(dictionary.keys)
  }

  /// Logs how much the weights cache holds, around each run. A count that grows means something
  /// was loaded and kept; an unchanged one doesn't prove a cache hit (a model bigger than the
  /// cache is never stored, and a run that merges LoRAs removes its model's entry). Also logs how
  /// many times the engine reused its kept prompt encoding (`WeightsCache.textEncoderOutputHits`,
  /// MiniMax H3 and H3 Image): a count that grows across a run means Qwen didn't run.
  private nonisolated static func logWeightsCache(_ moment: String, _ model: String) async {
    await withWeightsCache { cache in
      let gigabytes = Double(cache.totalSize) / 1_073_741_824
      Log.engine.info(
        "Weights cache \(moment, privacy: .public) \(model, privacy: .public): \(cache.count, privacy: .public) entries, \(gigabytes, format: .fixed(precision: 1), privacy: .public) GiB, \(cache.textEncoderOutputHits, privacy: .public) text encoder output hits")
    }
  }

  /// The workspace MGK's local engine was built with. MGK keeps it internal
  /// (`MediaGenerationEnvironment.Storage.cachedLocalResources.generator`), so it's read by
  /// reflection; nil until the engine exists.
  private static func engineWorkspace() -> Workspace? {
    engineResources().flatMap { reflected($0.generator.modelPreloader, "workspace", as: Workspace.self) }
  }

  /// Engine fields reported missing so far, so each is logged once.
  private nonisolated static let reportedFields = Mutex<Set<String>>([])

  /// Logs once that a field read by reflection isn't what the engine has any more: previews,
  /// sound or Performance settings stop working without an error, until the code here is updated.
  private nonisolated static func reportMissing(_ field: String) {
    guard reportedFields.withLock({ $0.insert(field).inserted }) else { return }
    Log.engine.fault("Engine field \(field, privacy: .public) is missing or changed type. Run --engine-check.")
  }

  /// `reflectedChild` as a `T`. A value of another type is reported as missing.
  private nonisolated static func reflected<T>(_ value: Any, _ label: String, as _: T.Type) -> T? {
    guard let child = reflectedChild(value, label) else { return nil }
    if let typed = child as? T { return typed }
    reportMissing("\(type(of: value)).\(label) as \(T.self)")
    return nil
  }

  /// One reflected field, for `--engine-check`.
  struct ReflectedField: Sendable {
    var name: String
    var found: Bool
  }

  /// Runs `steps` steps of `model` and tries every field read by reflection, for `--engine-check`.
  func checkReflectedFields(model: String, steps: Int) async throws -> [ReflectedField] {
    await waitForTurn()
    defer { endTurn() }
    ModelRewriteGuard.refuseRewritesInScriptedRun(ModelRewriteGuard.enginePaths(model: model, refiner: nil, width: 512, height: 512, hasLoRAs: false))
    try await checkModelFiles(Self.files(models: [model], loras: []))
    var pipeline = try await pipeline(for: model)
    await applyPerformanceSettings(using: pipeline)
    pipeline.configuration.steps = steps
    pipeline.configuration.seed = 1
    pipeline.configuration.batchCount = 1
    pipeline.configuration.batchSize = 1
    pipeline.configuration.width = 512
    pipeline.configuration.height = 512
    // A run without images, so without references.
    await dropCachedWeights(of: model, unlessBuiltWithReferences: false)
    rememberCachedWeights(of: model, withReferences: nil)
    let previewFields = Mutex<[ReflectedField]?>(nil)
    _ = try await pipeline.generate(
      prompt: "a dot", negativePrompt: "", inputs: [],
      stateHandler: { _, preview in
        guard let preview else { return }
        let fields = [
          ReflectedField(
            name: "Preview.tensor", found: Self.reflected(preview, "tensor", as: Tensor<FloatType>.self) != nil),
          ReflectedField(
            name: "Preview.version", found: Self.reflected(preview, "version", as: ModelVersion.self) != nil),
        ]
        previewFields.withLock { if $0 == nil { $0 = fields } }
      })
    rememberCachedWeights(of: model, withReferences: false)
    let storage = Self.reflectedChild(MediaGenerationEnvironment.default, "storage")
    let resources = storage.flatMap { Self.reflectedChild($0, "cachedLocalResources") }
    let generator = resources.flatMap { Self.reflected($0, "generator", as: LocalImageGenerator.self) }
    var fields = [
      ReflectedField(name: "MediaGenerationEnvironment.storage", found: storage != nil),
      ReflectedField(name: "storage.cachedLocalResources", found: resources != nil),
      ReflectedField(name: "resources.generator", found: generator != nil),
      ReflectedField(
        name: "resources.queue",
        found: resources.flatMap { Self.reflected($0, "queue", as: DispatchQueue.self) } != nil),
      ReflectedField(
        name: "resources.tempDir",
        found: resources.flatMap { Self.reflected($0, "tempDir", as: String.self) } != nil),
      ReflectedField(name: "modelPreloader.workspace", found: Self.engineWorkspace() != nil),
      ReflectedField(
        name: "modelPreloader.weightsCache.map",
        found: await Self.withWeightsCache { Self.weightsCacheKeys($0) != nil } ?? false),
      ReflectedField(
        name: "pipeline.storage.recommendedTemplate",
        found: Self.reflectedChild(pipeline, "storage").flatMap {
          Self.reflected($0, "recommendedTemplate", as: GenerationConfiguration.self)
        } != nil),
    ]
    fields += previewFields.withLock { $0 } ?? [ReflectedField(name: "a preview arrived", found: false)]
    return fields
  }

  /// The stored property `label` of `value`, with an Optional unwrapped (nil when it's .none).
  /// A label that isn't there is reported; an Optional that's nil isn't: the engine's resources
  /// are nil until the first run.
  private nonisolated static func reflectedChild(_ value: Any, _ label: String) -> Any? {
    var mirror: Mirror? = Mirror(reflecting: value)
    while let current = mirror {
      if let child = current.children.first(where: { $0.label == label }) {
        let wrapped = Mirror(reflecting: child.value)
        return wrapped.displayStyle == .optional ? wrapped.children.first?.value : child.value
      }
      mirror = current.superclassMirror
    }
    reportMissing("\(type(of: value)).\(label)")
    return nil
  }

  /// Tiny-autoencoder archives the engine force-loads from Bundle.main to decode previews
  /// (`ImageConverter+CoreML.swift`). Decoding a preview without them traps, so previews are
  /// only requested when every archive is bundled (a build phase copies them from Draw Things.app).
  private static let taeArchives = [
    "flux_1_tae", "flux_2_tae", "ltx_2.3_tae", "ltx_2_tae", "minimax_h3_tae",
    "qwen_image_2.1_tae", "qwenimage_tae", "sd3_tae", "sd_tae", "sdxl_tae", "wan_2.1_tae",
  ]

  nonisolated static let previewsAvailable = taeArchives.allSatisfy {
    Bundle.main.url(forResource: $0, withExtension: "zip") != nil
  }

  /// MGK calls the state handler on its own generation queue, so build it outside the actor.
  private nonisolated static func stateHandler(
    forwardingTo progress: @escaping @Sendable (Progress) -> Void,
    size: CGSize
  ) -> @Sendable (MediaGenerationPipeline.State, MediaGenerationPipeline.Preview?) -> Void {
    let highResolution = previewsAvailable && PerformanceSetting.highResolutionPreview
    return { state, preview in
      progress(.state(state))
      guard let preview, !preview.isEmpty, case .generating(let step, let total) = state else {
        return
      }
      if highResolution {
        progress(.preview(preview[0], step: step, totalSteps: total))
      } else if let image = lowResolutionPreview(preview, size: size) {
        progress(.preview(image, step: step, totalSteps: total))
      }
    }
  }

  /// The engine's quick preview straight from the latent (no autoencoder), scaled up to the
  /// output size so the canvas treats it like a full preview. MGK's `Preview` always decodes with
  /// TAESD, so its latent and model version are read by reflection.
  private nonisolated static func lowResolutionPreview(
    _ preview: MediaGenerationPipeline.Preview, size: CGSize
  ) -> CGImage? {
    guard let tensor = reflected(preview, "tensor", as: Tensor<FloatType>.self),
          let version = reflected(preview, "version", as: ModelVersion.self),
          let image = ImageConverter.cgImages(fromLatent: tensor, canUseTAESD: false, version: version)
            .0.first
    else { return nil }
    return scaled(image, to: size) ?? image
  }

  private nonisolated static func scaled(_ image: CGImage, to size: CGSize) -> CGImage? {
    let width = Int(size.width), height = Int(size.height)
    guard width > 0, height > 0,
          let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { return nil }
    context.interpolationQuality = .medium
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    return context.makeImage()
  }

  // MARK: - Model file checks

  /// Looks at the model files in `directories` the engine's external-store rewrite may have broken
  /// before the s4nnc fix (`EightBitSHRepair`), mending those it can, in the background: at launch
  /// and whenever the models folders or their files change (a folder added, an import, an 8-bit
  /// copy). Only files without a result at their present size and date are read
  /// (`ModelFileChecks`), so after the first launch of a version with new rules that's only new or
  /// changed files. Returns at once.
  /// Scripted runs (and the unit tests, which run in one) don't scan: the folders a run points at
  /// may be the person's own, and a run's files are still checked before they load.
  nonisolated func scheduleModelFileScan(_ directories: [String]) {
    guard !Automation.isRequested else { return }
    Task(priority: .background) { await self.scanModelFiles(directories) }
  }

  private func scanModelFiles(_ directories: [String]) async {
    guard !isScanningModelFiles else {
      pendingModelFileScan = directories
      return
    }
    isScanningModelFiles = true
    defer { isScanningModelFiles = false }
    var directories = directories
    while true {
      let files = await Self.uncheckedModelFiles(in: directories, fileChecks)
      var unsaved = 0
      for path in files where !isLoaded(path) {
        // The importer, copier or downloader that's writing will refresh the lists when it's done,
        // which schedules the scan again.
        if await isWritingModelFiles() {
          if unsaved > 0 { fileChecks.save() }
          pendingModelFileScan = nil
          return
        }
        // One file at a time, each in the engine's turn so it's never read beside a run that's
        // loading it (a generation waits at most for one file), with a pause between files so a
        // folder on a slow drive isn't read back to back with a run's loading.
        await waitForTurn()
        if fileChecks.known(path) == nil, !isLoaded(path) {
          // Not writing as of the check above, so a journal left there is a crash's.
          let outcome = await Self.repair(path, rollsBackHotJournal: true)
          if fileChecks.record(outcome, for: path) { unsaved += 1 }
          // Saved as it goes (a mended or damaged file at once), so a quit loses little.
          if unsaved >= 20 || outcome != .clean, unsaved > 0 {
            fileChecks.save()
            unsaved = 0
          }
          if case .unrepairable(let reason) = outcome {
            Log.library.error("Model file \(path, privacy: .public) is damaged: \(reason, privacy: .public)")
          }
        }
        endTurn()
        try? await Task.sleep(for: .milliseconds(50))
      }
      if unsaved > 0 { fileChecks.save() }
      guard let next = pendingModelFileScan else { break }
      pendingModelFileScan = nil
      directories = next
    }
  }

  @concurrent private nonisolated static func uncheckedModelFiles(in directories: [String], _ checks: ModelFileChecks) async -> [String] {
    checks.unchecked(ModelFileChecks.modelFiles(in: directories))
  }

  /// `EightBitSHRepair.repairIfNeeded` on a queue of its own, not the actor's thread.
  /// A scripted run only mends files inside a temporary folder (`ScratchFolders`); others it
  /// checks without writing.
  private nonisolated static func repair(_ path: String, rollsBackHotJournal: Bool) async -> EightBitSHRepair.Outcome {
    let allowsWrites = !Automation.isRequested || ScratchFolders.isTemporary(path)
    return await withCheckedContinuation { continuation in
      DispatchQueue.global(qos: .userInitiated).async {
        continuation.resume(returning: EightBitSHRepair.repairIfNeeded(
          at: path, allowsWrites: allowsWrites, rollsBackHotJournal: rollsBackHotJournal))
      }
    }
  }

  /// The file's inode, for `loadedModelFiles`.
  private nonisolated static func inode(_ path: String) -> UInt64? {
    ((try? FileManager.default.attributesOfItem(atPath: path))?[.systemFileNumber] as? NSNumber)?.uint64Value
  }

  /// Whether a run in this process loaded `path` as it is now (`loadedModelFiles`).
  private func isLoaded(_ path: String) -> Bool {
    guard let loaded = loadedModelFiles[path] else { return false }
    return Self.inode(path) == loaded
  }

  /// Whether the library is writing model files now (`writingModelFiles`).
  private func isWritingModelFiles() async -> Bool {
    guard let writing = writingModelFiles.withLock({ $0 }) else { return false }
    return await writing()
  }

  /// The paths of the files a run of `models` with `loras` loads: each model's own file and the
  /// files its specification names (text encoders, VAE, refiners' companions), the LoRAs', and
  /// the VAE files it uses in place of the model's own.
  nonisolated static func files(models: [String], loras: [String], vaes: [String] = []) -> [String] {
    var files = Set(loras).union(vaes)
    for model in models {
      files.insert(model)
      if let specification = ModelZoo.specificationForModel(model) { files.formUnion(ModelLibrary.files(of: specification)) }
    }
    return files.sorted().map { ModelZoo.filePathForModelDownloaded($0) }
  }

  /// Before a run loads `paths`, in its turn: reports a file already found damaged, and checks
  /// (and mends) any the background scan hasn't reached yet. Files with a result cost two stats.
  private func checkModelFiles(_ paths: [String]) async throws {
    var sound: [String] = []
    for path in paths where !isLoaded(path) {
      let name = (path as NSString).lastPathComponent
      switch fileChecks.known(path) {
      case .sound:
        sound.append(path)
        continue
      case .damaged:
        throw MediaGenerationKitError.generationFailed(Self.damagedMessage(name))
      case nil:
        guard FileManager.default.fileExists(atPath: path) else { continue }
      }
      // A journal from an unfinished write is rolled back only when the library isn't writing.
      let writing = await isWritingModelFiles()
      let outcome = await Self.repair(path, rollsBackHotJournal: !writing)
      if fileChecks.record(outcome, for: path) { fileChecks.save() }
      switch outcome {
      case .notApplicable, .clean, .repaired:
        sound.append(path)
      case .unavailable:
        break
      case .busy:
        throw MediaGenerationKitError.generationFailed(
          "\(name) is being changed by another app. Try again when it's done.")
      case .needsRepair:
        throw MediaGenerationKitError.generationFailed(
          "\(name) needs repairing, and a scripted run only changes model files inside a temporary folder. Run on a copy there.")
      case .readOnly:
        throw MediaGenerationKitError.generationFailed(
          "\(name) needs repairing after an older Atelier rewrote it, but Atelier can't write to it. Make its drive or file writable and try again.")
      case .unrepairable:
        throw MediaGenerationKitError.generationFailed(Self.damagedMessage(name))
      case .failed(let message):
        throw MediaGenerationKitError.generationFailed("\(name) couldn't be checked before loading (\(message)). Try again.")
      }
    }
    // Loaded from here on: not read again in this run while they stay the same files.
    for path in sound {
      if let inode = Self.inode(path) { loadedModelFiles[path] = inode }
    }
  }

  private nonisolated static func damagedMessage(_ name: String) -> String {
    "\(name) is damaged and can't be repaired. Delete it in Models and install or download it again."
  }

  private func pipeline(for model: String) async throws -> MediaGenerationPipeline {
    if let pipeline, pipeline.model == model {
      return pipeline
    }
    let loaded = try await MediaGenerationPipeline.fromPretrained(model, backend: .local)
    pipeline = loaded
    return loaded
  }
}

/// What a direct engine run returns, carried from the engine's queue back to the actor.
private nonisolated struct EngineResult: Sendable {
  var frames: [Tensor<FloatType>]?
  var audio: [Tensor<Float>]?
}

/// Decodes a direct run's step previews on a queue of their own, so the engine's step callback
/// returns at once. One decode runs at a time; a preview that arrives while one is decoding
/// replaces any still waiting, so a slow decode skips steps instead of queuing them up.
final nonisolated class PreviewDecoder: Sendable {
  private struct State {
    var waiting: (@Sendable () -> Void)?
    var decoding = false
    var closed = false
  }

  private let state = Mutex(State())
  private let queue = DispatchQueue(label: "Atelier.preview", qos: .userInitiated)

  func submit(_ work: @escaping @Sendable () -> Void) {
    let start = state.withLock {
      guard !$0.closed else { return false }
      $0.waiting = work
      guard !$0.decoding else { return false }
      $0.decoding = true
      return true
    }
    if start { queue.async { self.drain() } }
  }

  /// Runs `send` unless the run has ended, so no preview arrives after its result.
  /// (Sending under the lock keeps `close()` from slipping in between the check and the send.)
  func deliver(_ send: () -> Void) {
    state.withLock { if !$0.closed { send() } }
  }

  /// Drops any waiting preview and stops delivering; called when the run ends.
  func close() {
    state.withLock {
      $0.closed = true
      $0.waiting = nil
    }
  }

  private func drain() {
    while let work = state.withLock({ state -> (@Sendable () -> Void)? in
      let work = state.waiting
      state.waiting = nil
      if work == nil { state.decoding = false }
      return work
    }) {
      work()
    }
  }
}

/// Cancels a direct engine run (MGK's `MediaGenerationCancellationBridge`): the engine hands over
/// its cancel function once sampling starts, and the feedback callback stops it at the next step.
private final nonisolated class EngineCancellation: Sendable {
  private struct State {
    var cancelEngine: (@Sendable () -> Void)?
    var cancelled = false
    var finished = false
  }

  private let state = Mutex(State())

  var isCancelled: Bool { state.withLock { $0.cancelled } }

  func set(_ cancel: @escaping @Sendable () -> Void) {
    let cancelNow = state.withLock {
      $0.cancelEngine = cancel
      return $0.cancelled && !$0.finished
    }
    if cancelNow { cancel() }
  }

  func cancel() {
    let cancelEngine = state.withLock {
      $0.cancelled = true
      return $0.finished ? nil : $0.cancelEngine
    }
    cancelEngine?()
  }

  func finish() {
    state.withLock {
      $0.finished = true
      $0.cancelEngine = nil
    }
  }
}
