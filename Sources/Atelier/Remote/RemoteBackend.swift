@preconcurrency import _MediaGenerationKit
import CoreGraphics
@preconcurrency import Diffusion
import Foundation
@preconcurrency import LocalImageGenerator
@preconcurrency import ModelZoo
import Network
@preconcurrency import NNC
import Observation

/// A paired server as a `GenerationBackend`: sends a job, streams its progress into the same
/// callbacks a local run uses, and brings the result back. If the connection drops the job carries
/// on at the server, and this reconnects and picks up where it was.
nonisolated struct RemoteBackend: GenerationBackend {
  /// Nil for a server that isn't paired anymore: every call says so.
  let client: RemoteClient?

  /// How long to keep trying to reach a server whose job is under way.
  private static let reconnectWindow: TimeInterval = 30 * 60

  private func paired() throws -> RemoteClient {
    guard let client else { throw RemoteError.unknownServer }
    return client
  }

  /// Runs `body`, again after a dropped connection, with backoff, until `reconnectWindow` is up.
  /// Anything else that goes wrong (the server said no, the key's refused) ends it.
  private static func retrying<T>(_ body: () async throws -> T) async throws -> T {
    let deadline = Date().addingTimeInterval(reconnectWindow)
    var delay = 0.5
    while true {
      do {
        return try await body()
      } catch let error as RemoteError where error == .connectionLost || isUnreachable(error) {
        guard Date() < deadline else { throw error }
        try await Task.sleep(for: .seconds(delay))
        delay = min(delay * 2, 15)
      }
    }
  }

  private static func isUnreachable(_ error: RemoteError) -> Bool {
    if case .unreachable = error { return true }
    return false
  }

  // MARK: - GenerationBackend

  func generate(
    _ request: GenerationEngine.Request, progress: @escaping @Sendable (GenerationEngine.Progress) -> Void
  ) async throws -> GenerationEngine.Output {
    try await generate(request, job: UUID(), acknowledges: true, progress: progress)
  }

  /// Runs `request` as `job`. With `acknowledges` false the server keeps its copy of the result
  /// until `acknowledge`, for a caller that first has to save it somewhere safe.
  func generate(
    _ request: GenerationEngine.Request, job: UUID, acknowledges: Bool,
    progress: @escaping @Sendable (GenerationEngine.Progress) -> Void
  ) async throws -> GenerationEngine.Output {
    let client = try paired()
    let updates = await client.startUpdates(job: job)
    defer { Task { await client.endUpdates(job: job) } }
    return try await withTaskCancellationHandler {
      try await submit(request, job: job, progress: progress)
      let ready = try await waitForResult(job: job, updates: updates, progress: progress)
      let output = try await collect(job: job, ready: ready, acknowledges: acknowledges, progress: progress)
      return await keepingUnchangedPixels(output, of: request)
    } onCancel: {
      // Goes out on its own: this task is what's being cancelled.
      Task { try? await client.request(.cancel(jobID: job)) }
    }
  }

  /// Picks up a job submitted before this launch: follows it if it's still running, and collects
  /// its result. A job the server no longer has fails, saying so.
  func resume(
    job: UUID, request: GenerationEngine.Request, progress: @escaping @Sendable (GenerationEngine.Progress) -> Void
  ) async throws -> GenerationEngine.Output {
    let client = try paired()
    let updates = await client.startUpdates(job: job)
    defer { Task { await client.endUpdates(job: job) } }
    return try await withTaskCancellationHandler {
      var ready: RemoteJobEvent
      do {
        ready = try await Self.retrying { try await client.latest(job: job) }
      } catch RemoteError.server {
        throw RemoteError.server("The server no longer has this job.")
      }
      switch ready.state {
      case .ready: break
      case .failed: throw RemoteError.server(ready.message ?? "The job failed on the server.")
      case .cancelled: throw CancellationError()
      default: ready = try await waitForResult(job: job, updates: updates, progress: progress)
      }
      let output = try await collect(job: job, ready: ready, acknowledges: false, progress: progress)
      return await keepingUnchangedPixels(output, of: request)
    } onCancel: {
      Task { try? await client.request(.cancel(jobID: job)) }
    }
  }

  /// Tells the server it can delete a result, and drops the downloaded copy.
  func acknowledge(job: UUID) async {
    guard let client else { return }
    _ = try? await client.request(.ackResult(jobID: job))
    await client.removeDownload(job: job)
  }

  func upscale(
    _ request: GenerationEngine.Request, frames: [CGImage],
    progress: @escaping @Sendable (GenerationEngine.Progress) -> Void
  ) async throws -> GenerationEngine.Output {
    try await upscale(request, frames: frames, sourceClip: nil, job: UUID(), progress: progress)
  }

  /// Upscales `frames`, or `sourceClip`, a clip the server made and still has (`hasClip`).
  func upscale(
    _ request: GenerationEngine.Request, frames: [CGImage], sourceClip: UUID?, job: UUID,
    progress: @escaping @Sendable (GenerationEngine.Progress) -> Void
  ) async throws -> GenerationEngine.Output {
    let client = try paired()
    let updates = await client.startUpdates(job: job)
    defer { Task { await client.endUpdates(job: job) } }
    return try await withTaskCancellationHandler {
      var hashes: [String] = []
      for (index, frame) in frames.enumerated() {
        try Task.checkCancellation()
        let blob = try await Self.frameBlob(frame)
        try await uploadFrame(blob)
        hashes.append(blob.hash)
        progress(.state(.uploading(bytesSent: index + 1, totalBytes: frames.count)))
      }
      var settings = request.configuration
      settings.seed = request.seed
      var remote = RemoteJobRequest(
        model: request.model, prompt: request.prompt, negativePrompt: request.negativePrompt, seed: request.seed,
        settings: JSONValue.fields(of: settings))
      remote.upscale = request.upscale
      remote.frames = hashes
      remote.sourceClip = sourceClip
      _ = try await Self.retrying { try await client.request(.submitJob(jobID: job, request: remote)) }
      let ready = try await waitForResult(job: job, updates: updates, progress: progress)
      return try await collect(job: job, ready: ready, progress: progress)
    } onCancel: {
      Task { try? await client.request(.cancel(jobID: job)) }
    }
  }

  @concurrent private static func frameBlob(_ frame: CGImage) async throws -> RemoteBlob {
    guard let png = ImageTensor.png(frame) else { throw ProjectError.badImage }
    return RemoteBlob(png)
  }

  /// Sends one frame of an upscale, if the server doesn't have it.
  func uploadFrame(_ blob: RemoteBlob) async throws {
    let client = try paired()
    try await Self.retrying { try await client.upload(blob) { _ in } }
  }

  /// Whether the server still has a clip it made for this device.
  func hasClip(_ job: UUID) async -> Bool {
    guard let client, case .clipStatus(let has) = try? await client.request(.clipCheck(jobID: job)) else { return false }
    return has
  }

  func writeUpscaledVideo(
    of composition: TimelineComposition, to url: URL, codec: VideoCodec, upscale: TimelineUpscale,
    progress: @escaping @Sendable (Double) -> Void
  ) async throws {
    try await composition.writeUpscaledRemotely(to: url, codec: codec, upscale: upscale, on: self, progress: progress)
  }

  /// Upscales uploaded frames and downloads the result, for a caller that reads it frame by frame
  /// and then acknowledges it. `progress` runs from 0 to 1, as far as the server's steps say.
  func upscaledResult(
    frames: [String], upscale: TimelineUpscale, width: Int, height: Int, job: UUID,
    progress: @escaping @Sendable (Double) -> Void
  ) async throws -> URL {
    let client = try paired()
    let updates = await client.startUpdates(job: job)
    defer { Task { await client.endUpdates(job: job) } }
    return try await withTaskCancellationHandler {
      var remote = RemoteJobRequest(
        model: "", prompt: "", negativePrompt: "", seed: 0,
        settings: ["width": .number(Double(width)), "height": .number(Double(height))])
      remote.upscale = ClipUpscale(
        method: upscale.method, scale: upscale.scale, sourceTensorId: 0,
        variant: upscale.method == .flashVSR ? upscale.variant : nil,
        weights: upscale.method == .recaVSR || upscale.method == .kandinskyVSR ? upscale.weights : nil,
        fractionalScale: upscale.fractionalScale,
        seedVR2Model: upscale.method == .seedVR2 ? upscale.seedVR2Model : nil)
      remote.frames = frames
      _ = try await Self.retrying { try await client.request(.submitJob(jobID: job, request: remote)) }
      let ready = try await waitForResult(job: job, updates: updates) { update in
        if case .state(.generating(let step, let total)) = update, total > 0 { progress(Double(step) / Double(total)) }
      }
      guard let size = ready.resultSize, let hash = ready.resultHash, let url = try await Self.retrying({ try await client.download(job: job, size: size, hash: hash) { _ in } }) else {
        throw RemoteError.corruptResult
      }
      return url
    } onCancel: {
      Task { try? await client.request(.cancel(jobID: job)) }
    }
  }

  /// The model's defaults at the server, on a blank configuration from `blankConfiguration`.
  /// Keep Unchanged Pixels starts as it does here (`ModelDefaults.keepsUnchangedPixels`): an older
  /// server has it on for every model.
  func loadPipeline(for model: String) async throws -> PipelineConfiguration {
    guard case .modelDefaults(let settings) = try await Self.retrying({ try await paired().request(.modelDefaultsRequest(model: model)) })
    else { throw RemoteError.connectionLost }
    var configuration = await Self.applied(settings, to: try await Self.blankConfiguration(for: model))
    configuration.keepUnchangedPixels = ModelDefaults.keepsUnchangedPixels(model)
    return configuration
  }

  /// Whether a server with `features` puts back a job's unchanged pixels itself: one with
  /// `RemoteProtocol.keepUnchangedPixelsFeature` for any model, an older one for Ideogram 4.6 dev.
  static func keepsUnchangedPixels(features: Set<String>, model: String) -> Bool {
    features.contains(RemoteProtocol.keepUnchangedPixelsFeature) || Ideogram46.isIdeogram46(model)
  }

  /// `output` as the server made it, or with its unchanged pixels put back here
  /// (`Snapback.keepingUnchangedPixels`) when the job asks for it and the server doesn't do it. A
  /// server that can't be asked counts as an older one: the result is already here, and putting
  /// back pixels a second time changes little.
  private func keepingUnchangedPixels(
    _ output: GenerationEngine.Output, of request: GenerationEngine.Request
  ) async -> GenerationEngine.Output {
    guard Snapback.applies(request), !output.isVideo, let frame = output.frames.first else { return output }
    let features = (try? await catalog().features) ?? []
    guard !Self.keepsUnchangedPixels(features: features, model: request.model), let kept = await Self.keptUnchangedPixels(ImageTensor.rgb(frame), of: request) else { return output }
    var output = output
    output.frames[0] = kept
    return output
  }

  @concurrent private static func keptUnchangedPixels(
    _ frame: Tensor<FloatType>, of request: GenerationEngine.Request
  ) async -> Tensor<FloatType>? {
    Snapback.keepingUnchangedPixels(frame, of: request)
  }

  @MainActor private static func applied(
    _ settings: [String: JSONValue], to configuration: PipelineConfiguration
  ) -> PipelineConfiguration {
    var configuration = configuration
    SettingsRegistry.apply(dump: settings, to: &configuration)
    return configuration
  }

  /// A configuration to put a server's values on. MGK's `Configuration` has no public initializer
  /// and comes only from a pipeline, and a pipeline for MGK's remote backend connects as it's made.
  /// A local one needs no files, only a model it can name, so for a model only the server knows
  /// this uses the first in the built-in list. Its `model` field then names that one, which nothing
  /// reads: a job's model is `Request.model`.
  static func blankConfiguration(for model: String) async throws -> PipelineConfiguration {
    if let pipeline = try? await MediaGenerationPipeline.fromPretrained(model, backend: .local) {
      return PipelineConfiguration(pipeline.configuration)
    }
    guard let known = ModelZoo.availableSpecifications.first?.file else { throw RemoteError.unknownServer }
    return PipelineConfiguration(try await MediaGenerationPipeline.fromPretrained(known, backend: .local).configuration)
  }

  func downloadedModels() async -> [MediaGenerationResolvedModel] {
    guard let catalog = try? await catalog() else { return [] }
    return catalog.models.map {
      MediaGenerationResolvedModel(file: $0.file, name: $0.name, description: "", version: $0.version, isDownloaded: true)
    }
  }

  func styles() async throws -> [RemoteStyle] {
    guard case .styles(let list) = try await paired().request(.stylesRequest) else { throw RemoteError.connectionLost }
    return list
  }

  func styleThumbnail(_ id: UUID) async throws -> Data? {
    guard case .styleThumbnail(let data) = try await paired().request(.styleThumbnailRequest(styleID: id)) else {
      throw RemoteError.connectionLost
    }
    return data
  }

  /// How a style's thumbnail was made, and its full-size image.
  func styleSource(_ id: UUID) async throws -> (source: ThumbnailSource, image: CGImage)? {
    guard case .styleSource(let source, let data) = try await paired().request(.styleSourceRequest(styleID: id)) else {
      throw RemoteError.connectionLost
    }
    guard let source, let data, let image = ImageLoader.image(from: data) else { return nil }
    return (source, image)
  }

  func catalog() async throws -> (
    models: [RemoteModelInfo], loras: [RemoteLoRAInfo], files: [String], upscalers: RemoteUpscalers, features: Set<String>,
    vaes: [RemoteVAEOffer]?
  ) {
    guard case .catalog(let models, let loras, let files, let upscalers, let features, let vaes) = try await paired().request(.catalogRequest)
    else {
      throw RemoteError.connectionLost
    }
    // What the rest of the app asks of a model by file name has to know these.
    RemoteModelTraits.remember(
      models: models.reduce(into: [:]) { $0[$1.file] = $1.traits },
      loras: Dictionary(loras.map { ($0.file, $0.modifier) }) { first, _ in first })
    return (models, loras, files, upscalers, Set(features ?? []), vaes)
  }

  // MARK: - A job's steps

  private struct Prepared: Sendable {
    var request: RemoteJobRequest
    var blobs: [RemoteBlob]
  }

  /// The request as it travels. Encoding images takes a while, so off the main actor.
  @concurrent private static func prepare(_ request: GenerationEngine.Request) async throws -> Prepared {
    var settings = request.configuration
    settings.seed = request.seed
    var remote = RemoteJobRequest(
      model: request.model, prompt: request.prompt, negativePrompt: request.negativePrompt, seed: request.seed,
      settings: JSONValue.fields(of: settings))
    remote.keepsUnchangedPixels = settings.keepUnchangedPixels
    var blobs: [RemoteBlob] = []
    if let canvas = request.canvas {
      guard let png = ImageTensor.png(canvas) else { throw ProjectError.badImage }
      let blob = RemoteBlob(png)
      blobs.append(blob)
      remote.canvas = blob.hash
      remote.canvasIsImported = request.canvasIsImported
      if let mask = request.mask {
        let maskBlob = RemoteBlob(mask)
        blobs.append(maskBlob)
        remote.mask = maskBlob.hash
      }
    }
    for reference in request.moodboard {
      guard let png = ImageTensor.png(reference.image) else { throw ProjectError.badImage }
      let blob = RemoteBlob(png)
      blobs.append(blob)
      remote.moodboard.append(RemoteJobRequest.Reference(hash: blob.hash, weight: reference.weight))
    }
    var uploaded: Set<String> = []
    func add(_ blob: RemoteBlob) {
      if uploaded.insert(blob.hash).inserted { blobs.append(blob) }
    }
    func audioFile(_ audio: URL) throws -> RemoteJobRequest.Audio {
      let access = audio.startAccessingSecurityScopedResource()
      defer { if access { audio.stopAccessingSecurityScopedResource() } }
      let blob = RemoteBlob(try Data(contentsOf: audio, options: .mappedIfSafe))
      add(blob)
      return RemoteJobRequest.Audio(hash: blob.hash, fileExtension: audio.pathExtension)
    }
    // A held frame is the same image each time (`CreateModel.referenceFrames`): encoded and
    // uploaded once.
    var hashes: [ObjectIdentifier: String] = [:]
    func frames(_ reference: ReferenceVideo) throws -> [String] {
      try reference.frames.map { frame in
        if let hash = hashes[ObjectIdentifier(frame)] { return hash }
        guard let png = ImageTensor.png(frame) else { throw ProjectError.badImage }
        let blob = RemoteBlob(png)
        add(blob)
        hashes[ObjectIdentifier(frame)] = blob.hash
        return blob.hash
      }
    }
    // A clip's sound, at the model's rate (read so when the job started, `CreateModel.run`).
    let sampleRate = request.configuration.videoModel?.audioSampleRate ?? 0
    func sound(_ soundtrack: Tensor<Float>) throws -> RemoteJobRequest.Sound {
      guard let encoded = RemoteSound.encode(soundtrack) else { throw ReferenceVideo.Failure.soundUnreadable }
      let blob = RemoteBlob(encoded.data)
      add(blob)
      return RemoteJobRequest.Sound(hash: blob.hash, channels: encoded.channels, samples: encoded.samples, sampleRate: sampleRate)
    }
    if let audio = request.audio { remote.audio = try audioFile(audio) }
    if let reference = request.referenceVideo {
      remote.referenceVideo = try frames(reference)
      if let soundtrack = reference.soundtrack { remote.referenceSoundtrack = try sound(soundtrack) }
    }
    if !request.references.isEmpty {
      var references: [RemoteJobRequest.BoardReference] = []
      for entry in request.references {
        switch entry {
        case .picture:
          references.append(RemoteJobRequest.BoardReference(kind: "picture"))
        case .clip(let clip):
          var reference = RemoteJobRequest.BoardReference(kind: "clip", frames: try frames(clip))
          if let soundtrack = clip.soundtrack { reference.sound = try sound(soundtrack) }
          references.append(reference)
        case .audio(let url, _):
          references.append(RemoteJobRequest.BoardReference(kind: "audio", audio: try audioFile(url)))
        }
      }
      remote.references = references
    }
    return Prepared(request: remote, blobs: blobs)
  }

  /// Whether a job's Self-Refine would refine anything, so an older server would make another
  /// image: on with a range that starts within the steps, on a model and sampler the engine runs it
  /// for. The rule is the inspector's (`ModelTraits.selfRefineIgnored`, for the job's model as
  /// `RemoteModelTraits` knows it), so a setting the inspector hides or disables, and the user may
  /// not be able to clear, never refuses a job.
  static func refines(
    _ selfRefine: SelfRefine.Configuration?, steps: Int, sampler: SamplerType, version: ModelVersion, teaCache: Bool
  ) -> Bool {
    guard let selfRefine, selfRefine.start < steps else { return false }
    let traits = ModelTraits(
      version: ModelZoo.humanReadableNameForVersion(version), sampler: sampler, teaCache: teaCache)
    return traits.takesSelfRefine
  }

  /// Whether a job runs Empty Picture, so an older server would make another image: on, for
  /// MiniMax H3 Image text to image (`ProjectMapping.takesEmptyPicture`, the engine's own rule).
  static func takesEmptyPicture(_ request: GenerationEngine.Request) -> Bool {
    request.configuration.emptyPictureSteps > 0
      && ProjectMapping.takesEmptyPicture(
        model: request.model, hasInput: request.canvas != nil, moodboardCount: request.moodboard.count)
  }

  /// Whether a job carries what only a server with `RemoteProtocol.ref2vaReferencesFeature` takes:
  /// a reference clip's soundtrack (read when the job starts, `CreateModel.run`), or the
  /// moodboard's clips and audio files (`GenerationEngine.Request.references`).
  static func sendsRef2VAReferences(_ request: GenerationEngine.Request) -> Bool {
    Ref2VAReferences.needsOrder(canvasHasSound: request.referenceVideo?.soundtrack != nil, board: request.references)
  }

  /// Whether a job runs Sol attention on MiniMax H3 Image, which an older server would ignore.
  static func takesImageSolAttention(_ request: GenerationEngine.Request) -> Bool {
    request.configuration.usesSolAttention
      && RemoteModelTraits.version(of: request.model) == .minimaxH3Image
  }

  /// Uploads a job's inputs and submits it under the id `job`. Safe to repeat after a drop: the
  /// server keeps what it has, and takes a job once.
  func submit(
    _ request: GenerationEngine.Request, job: UUID,
    progress: @escaping @Sendable (GenerationEngine.Progress) -> Void
  ) async throws {
    let client = try paired()
    // A server that predates masks would ignore one and regenerate the whole frame.
    if request.mask != nil, try await !catalog().features.contains(RemoteProtocol.maskFeature) {
      throw RemoteError.server(
        "This server's Atelier is too old to inpaint with a mask. Update Atelier there, clear the mask, or run on this device.")
    }
    // One that predates schedulers would run the sampler's own schedule instead.
    if request.configuration.scheduler != .samplerDefault,
       try await !catalog().features.contains(RemoteProtocol.schedulerFeature)
    {
      throw RemoteError.server(
        "This server's Atelier is too old to use a Scheduler. Update Atelier there, set Scheduler to Sampler's Own, or run on this device.")
    }
    // And one that predates the ComfyUI samplers would run DPM++ 2M Karras in their place.
    if request.configuration.sampler.comfySampler != nil,
       try await !catalog().features.contains(RemoteProtocol.comfySamplersFeature)
    {
      // SamplerType describes itself by its title (DataModels Defaults.swift).
      let title = String(describing: request.configuration.sampler)
      throw RemoteError.server(
        "This server's Atelier is too old to use \(title). Update Atelier there, pick another sampler, or run on this device.")
    }
    // And one that predates Self-Refine would run without refining.
    if Self.refines(
         request.configuration.selfRefineConfiguration, steps: Int(request.configuration.steps),
         sampler: request.configuration.sampler, version: RemoteModelTraits.version(of: request.model),
         teaCache: request.configuration.teaCache && request.configuration.teaCacheThreshold > 0),
      try await !catalog().features.contains(RemoteProtocol.selfRefineFeature)
    {
      throw RemoteError.server(
        "This server's Atelier is too old to use Self-Refine. Update Atelier there, turn Self-Refine off, or run on this device.")
    }
    // And one that predates Empty Picture would make H3 Image's text to image without it.
    if Self.takesEmptyPicture(request),
       try await !catalog().features.contains(RemoteProtocol.emptyPictureFeature)
    {
      throw RemoteError.server(
        "This server's Atelier is too old to use Empty Picture. Update Atelier there, set Empty Picture Steps to 0, or run on this device.")
    }
    if Self.takesImageSolAttention(request),
       try await !catalog().features.contains(RemoteProtocol.imageSolAttentionFeature)
    {
      throw RemoteError.server(
        "This server's Atelier is too old to use Sol Attention with MiniMax H3 Image. Update Atelier there, turn Sol Attention off, or run on this device.")
    }
    // And one that predates reference videos would make a video without the clip.
    if request.referenceVideo != nil,
       try await !catalog().features.contains(RemoteProtocol.referenceVideoFeature)
    {
      throw RemoteError.server(
        "This server's Atelier is too old to take a reference video. Update Atelier there, or run on this device.")
    }
    // And one that predates audio beside a reference video would refuse the pair.
    if request.referenceVideo != nil, request.audio != nil,
       try await !catalog().features.contains(RemoteProtocol.referenceVideoAudioFeature)
    {
      throw RemoteError.server(
        "This server's Atelier is too old to take an audio file with a reference video. Update Atelier there, remove the audio, or run on this device.")
    }
    // And one that can't take H3 Ref2VA's references in request order would leave out a clip's
    // sound, and the moodboard's clips and audio files.
    if Self.sendsRef2VAReferences(request),
       try await !catalog().features.contains(RemoteProtocol.ref2vaReferencesFeature)
    {
      throw RemoteError.server(
        "This server's Atelier is too old to take a reference clip's sound, or clips and audio files on the moodboard. Update Atelier there, turn off Use Clip's Sound and remove them, or run on this device.")
    }
    // And one that predates other VAEs would decode with the model's own; one without the file
    // would refuse the job once it's uploaded.
    if let file = request.configuration.autoencoder {
      let catalog = try await catalog()
      if !catalog.features.contains(RemoteProtocol.vaeFeature) {
        throw RemoteError.server(
          "This server's Atelier is too old to use another VAE. Update Atelier there, set VAE to Model Default, or run on this device.")
      }
      let own = catalog.vaes?.first { $0.models.contains(request.model) }?.modelDefault
      if file != own, !catalog.files.contains(file) {
        throw RemoteError.server(
          "The VAE \(VAEChoices.name(of: file)) isn't on this server. Pick another VAE, Model Default, or run on this device.")
      }
    }
    let prepared = try await Self.prepare(request)
    let total = prepared.blobs.reduce(0) { $0 + $1.data.count }
    var done = 0
    for blob in prepared.blobs {
      let before = done
      try await Self.retrying {
        try await client.upload(blob) { sent in
          progress(.state(.uploading(bytesSent: before + sent, totalBytes: total)))
        }
      }
      done += blob.data.count
    }
    _ = try await Self.retrying { try await client.request(.submitJob(jobID: job, request: prepared.request)) }
  }

  /// Follows the job to its end. Returns its `ready` event; failed and cancelled jobs throw.
  func waitForResult(
    job: UUID, updates: AsyncStream<RemoteClient.Update>,
    progress: @escaping @Sendable (GenerationEngine.Progress) -> Void
  ) async throws -> RemoteJobEvent {
    let client = try paired()
    for await update in updates {
      let event: RemoteJobEvent
      switch update {
      case .event(let received): event = received
      case .lost: event = try await Self.retrying { try await client.latest(job: job) }
      }
      Self.report(event, to: progress)
      switch event.state {
      case .ready: return event
      case .failed: throw RemoteError.server(event.message ?? "The job failed on the server.")
      case .cancelled: throw CancellationError()
      default: break
      }
    }
    // The stream ends early only when this task is cancelled.
    try Task.checkCancellation()
    throw RemoteError.connectionLost
  }

  /// Downloads a finished job's result and tells the server to delete its copy.
  func collect(
    job: UUID, ready: RemoteJobEvent, acknowledges: Bool = true,
    progress: @escaping @Sendable (GenerationEngine.Progress) -> Void
  ) async throws -> GenerationEngine.Output {
    let client = try paired()
    guard let size = ready.resultSize, let hash = ready.resultHash else { throw RemoteError.corruptResult }
    let received: @Sendable (Int) -> Void = { progress(.state(.downloading(bytesReceived: $0, totalBytes: size))) }
    let downloaded = try await Self.retrying {
      try await client.download(job: job, size: size, hash: hash, received: received)
    }
    guard let downloaded else { throw RemoteError.corruptResult }
    let output = try await RemoteResultFile.read(downloaded)
    if acknowledges { await acknowledge(job: job) }
    return output
  }

  private static func report(_ event: RemoteJobEvent, to progress: (GenerationEngine.Progress) -> Void) {
    switch event.state {
    case .queued, .preparing: progress(.state(.preparing))
    case .encodingText: progress(.state(.encodingText))
    case .encodingInputs: progress(.state(.encodingInputs))
    case .generating:
      let step = event.step ?? 0
      let total = event.totalSteps ?? 0
      let images = (event.previews ?? []).compactMap { ImageLoader.image(from: $0) }
      if images.count > 1 {
        progress(.previewFrames(images, step: step, totalSteps: total))
      } else if let image = images.first {
        progress(.preview(image, step: step, totalSteps: total))
      } else {
        progress(.state(.generating(step: step, totalSteps: total)))
      }
    case .decoding, .packing: progress(.state(.decoding))
    case .postprocessing: progress(.state(.postprocessing))
    case .cancelling: progress(.state(.cancelling))
    case .ready, .failed, .cancelled: break
    }
  }
}

/// A server advertising itself on the local network.
nonisolated struct RemoteNearby: Hashable, Identifiable, Sendable {
  static let idKey = "id"
  static let hostKey = "host"
  static let portKey = "port"

  var id: UUID
  var name: String
  var address: RemoteAddress
}

/// The servers this device is paired with. The Keychain isn't touched until they're asked for,
/// since it may have to ask you.
@MainActor
@Observable
final class RemoteServerList {
  enum Status: Equatable {
    case unknown, online, offline
  }

  private(set) var servers: [RemoteServerRecord] = []
  private(set) var statuses: [UUID: Status] = [:]
  /// A link opened from outside (a scanned QR code), waiting for you to confirm pairing with it.
  var openedLink: RemotePairingLink?
  /// Servers Bonjour finds on the local network, paired or not.
  private(set) var nearby: [RemoteNearby] = []
  private var browser: NWBrowser?
  /// Told when a server is taken off the list.
  @ObservationIgnored var onServerRemoved: ((UUID) -> Void)?
  /// Routes through Atelier's own tailnet node.
  @ObservationIgnored var router: RemoteRouter?
  /// Told when a server is seen to come online.
  @ObservationIgnored var onServerOnline: ((UUID) -> Void)?

  private let store: any RemoteSecretStore
  private let downloads: URL
  private let fixedIdentity: RemoteDeviceIdentity?
  private var isLoaded = false
  private var clients: [UUID: RemoteClient] = [:]

  init(
    store: any RemoteSecretStore = RemotePaths.defaultStore,
    downloads: URL = RemotePaths.root.appending(path: "Downloads", directoryHint: .isDirectory),
    identity: RemoteDeviceIdentity? = nil
  ) {
    self.store = store
    self.downloads = downloads
    fixedIdentity = identity
  }

  private var identity: RemoteDeviceIdentity { fixedIdentity ?? .current }

  func loadIfNeeded() {
    guard !isLoaded else { return }
    isLoaded = true
    servers = store.loadList(RemoteAccounts.servers)
  }

  func name(of id: UUID) -> String? {
    loadIfNeeded()
    return servers.first { $0.id == id }?.name
  }

  func status(of id: UUID) -> Status { statuses[id] ?? .unknown }

  /// Those found nearby that this device isn't paired with.
  var unpairedNearby: [RemoteNearby] {
    nearby.filter { server in !servers.contains { $0.id == server.id } }
  }

  /// Starts looking for servers on the local network. On iPad this is what asks for Local Network
  /// access, so it waits until there's a reason: a paired server, or Add Server… being open.
  func startBrowsing() {
    guard browser == nil else { return }
    let browser = NWBrowser(for: .bonjourWithTXTRecord(type: RemoteProtocol.serviceType, domain: nil), using: .tcp)
    browser.browseResultsChangedHandler = { [weak self] results, _ in
      let found = results.compactMap(Self.nearby)
      Task { @MainActor in self?.update(nearby: found) }
    }
    browser.start(queue: .global())
    self.browser = browser
  }

  func stopBrowsing() {
    browser?.cancel()
    browser = nil
    update(nearby: [])
  }

  private nonisolated static func nearby(from result: NWBrowser.Result) -> RemoteNearby? {
    guard case .service(let name, _, _, _) = result.endpoint, case .bonjour(let record) = result.metadata,
          let id = record[RemoteNearby.idKey].flatMap(UUID.init(uuidString:)), let host = record[RemoteNearby.hostKey],
          let port = record[RemoteNearby.portKey].flatMap(UInt16.init), port != 0
    else { return nil }
    return RemoteNearby(id: id, name: name, address: RemoteAddress(host: host, port: port))
  }

  /// A paired server found nearby is online, and reached over the local network from now on. If
  /// its network filter turns that route away, the next status check says so.
  private func update(nearby found: [RemoteNearby]) {
    nearby = found
    loadIfNeeded()
    for server in servers {
      let here = found.first { $0.id == server.id }
      let client = backend(for: server.id).client
      Task { await client?.setNearby(here?.address) }
      if here != nil, statuses[server.id] != .online {
        statuses[server.id] = .online
        onServerOnline?(server.id)
      }
    }
  }

  /// Asks every server whether it's there.
  func checkStatus() async {
    loadIfNeeded()
    for server in servers {
      let reachable = await backend(for: server.id).client?.isReachable() ?? false
      guard servers.contains(where: { $0.id == server.id }) else { continue }
      let wasOnline = statuses[server.id] == .online
      statuses[server.id] = reachable ? .online : .offline
      if reachable, !wasOnline { onServerOnline?(server.id) }
    }
  }

  /// The backend for a paired server; for one that isn't, one whose calls say so.
  func backend(for id: UUID) -> RemoteBackend {
    loadIfNeeded()
    if let client = clients[id] { return RemoteBackend(client: client) }
    guard let server = servers.first(where: { $0.id == id }) else { return RemoteBackend(client: nil) }
    let client = RemoteClient(server: server, device: identity, downloads: downloads, router: router)
    if let here = nearby.first(where: { $0.id == id }) { Task { await client.setNearby(here.address) } }
    clients[id] = client
    return RemoteBackend(client: client)
  }

  func pair(link: RemotePairingLink) async throws {
    try await add(RemoteClient.pair(
      addresses: link.addresses, code: link.secret, expectedServerID: link.serverID, device: identity, router: router))
  }

  /// `Add Server…` without a link: a host and the code the server shows.
  func pair(host: String, code: String) async throws {
    guard let address = RemoteAddress(host), let code = RemotePairing.normalizedCode(code) else {
      throw RemoteError.invalidPairingLink
    }
    try await add(RemoteClient.pair(addresses: [address], code: code, expectedServerID: nil, device: identity, router: router))
  }

  private func add(_ server: RemoteServerRecord) {
    loadIfNeeded()
    servers.removeAll { $0.id == server.id }
    servers.append(server)
    store.saveList(servers, account: RemoteAccounts.servers)
    forgetClient(server.id)
    statuses[server.id] = .online
    onServerOnline?(server.id)
  }

  /// A server on the list without pairing, for the screenshots and checks of scripted runs.
  func addForCheck(_ server: RemoteServerRecord) { add(server) }

  /// Forgets a server here. Its list of devices is its own: Remove there revokes this one.
  func remove(_ id: UUID) {
    servers.removeAll { $0.id == id }
    store.saveList(servers, account: RemoteAccounts.servers)
    statuses[id] = nil
    forgetClient(id)
    onServerRemoved?(id)
  }

  private func forgetClient(_ id: UUID) {
    if let client = clients.removeValue(forKey: id) { Task { await client.disconnect() } }
  }
}
