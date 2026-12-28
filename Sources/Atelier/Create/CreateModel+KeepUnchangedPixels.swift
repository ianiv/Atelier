import CoreGraphics
@preconcurrency import Diffusion
import Foundation
@preconcurrency import NNC

extension CreateModel {
  /// What Keep Unchanged Pixels on `item`, a step of the open project, compares
  /// (`Snapback.pair`): the step whose image it takes and the original's image tensor, nil when
  /// the original is that step's moodboard picture. Nil altogether when it can't run on it, or
  /// either is no longer there.
  func keepUnchangedTarget(for item: HistoryItem) -> (source: HistoryItem, originalTensorId: Int64?)? {
    guard let pair = Snapback.pair(Snapback.facts(of: item)), var source = history.item(tensorId: pair.source) else { return nil }
    // An input entry showing the edit stands for its canvas's own step.
    if source.isEntry {
      guard let image = source.canvasTensorId, let step = history.item(tensorId: image), !step.isEntry else { return nil }
      source = step
    }
    guard !source.isVideo, source.hasImage else { return nil }
    guard let original = pair.original else { return source.weightedMoodboardCount > 0 ? (source, nil) : nil }
    guard pair.originalIsKey else { return (source, original) }
    // The input's image: an entry's key names its canvas's; a step's key is its image.
    if let input = history.item(tensorId: original) {
      return input.imageTensorId.map { (source, $0) }
    }
    return ProjectMapping.Profile.entryKeys.contains(original) ? nil : (source, original)
  }

  /// The job Keep Unchanged Pixels on `item` with `options` queues; nil when it can't run on it.
  /// `original` names another image tensor to compare with (agents may).
  func keepUnchangedJob(for item: HistoryItem, options: Snapback.Options = Snapback.Options(), original: Int64? = nil) -> Snapback.Job? {
    guard let target = keepUnchangedTarget(for: item) else { return nil }
    return Snapback.Job(
      project: history.project.name, sourceTensorId: target.source.tensorId, originalTensorId: original ?? target.originalTensorId,
      options: options.snapped)
  }

  /// Why Keep Unchanged Pixels on `item` with `options` can't be queued now, as far as it can be
  /// told without reading the images; nil when it can.
  func keepUnchangedProblem(for item: HistoryItem, options: Snapback.Options, original: Int64? = nil) -> Snapback.Failure? {
    let facts = Snapback.facts(of: item)
    if let failure = Snapback.unavailable(facts) { return failure }
    guard let job = keepUnchangedJob(for: item, options: options, original: original) else { return .noOriginal }
    if Snapback.repeats(facts, options: options, original: job.originalTensorId) { return .sameSettings }
    return nil
  }

  /// Whether Keep Unchanged Pixels… can open for the canvas: it shows a finished image of the
  /// project that the command can run on (`Snapback.unavailable`). A job already waiting doesn't
  /// keep it shut, since the sheet can queue one with other settings.
  var canOpenKeepUnchanged: Bool {
    guard canvasShowsImage, let item = imageItem else { return false }
    return keepUnchangedJob(for: item) != nil
  }

  /// Whether the one-click Keep Unchanged Pixels can take the canvas: as `canOpenKeepUnchanged`,
  /// with the default settings not already this image's own, nor waiting or running for it.
  var canKeepCanvasUnchanged: Bool {
    guard canvasShowsImage, let item = imageItem, keepUnchangedProblem(for: item, options: Snapback.Options()) == nil,
          let job = keepUnchangedJob(for: item)
    else { return false }
    return queue.pendingSnapback(job) == nil
  }

  /// Opens Keep Unchanged Pixels… for the canvas image.
  func openKeepUnchanged() {
    guard canOpenKeepUnchanged else { return }
    keepUnchangedSheetItem = imageItem
  }

  /// Keep Unchanged Pixels on the canvas image with the default settings: never the sheet's
  /// remembered ones. An image that may not line up with its moodboard picture
  /// (`Snapback.mayDrift`) is left to the sheet, which shows the result first.
  func keepCanvasUnchanged() {
    guard canKeepCanvasUnchanged, let item = imageItem, let target = keepUnchangedTarget(for: item) else { return }
    guard target.originalTensorId == nil else {
      keepUnchanged(item, options: Snapback.Options())
      return
    }
    let project = history.project
    Task {
      let mayDrift = await keepUnchangedMayDrift(item)
      // Another project opened meanwhile: the image isn't the canvas's any more.
      guard history.project === project else { return }
      if mayDrift {
        errorMessage = Snapback.Failure.mayDrift.localizedDescription
      } else {
        keepUnchanged(item, options: Snapback.Options())
      }
    }
  }

  /// Whether what's compared for `item`, a step of the open project, may not line up with its
  /// moodboard picture (`Snapback.mayDrift`), from the two sizes alone; false when the original
  /// isn't one.
  func keepUnchangedMayDrift(_ item: HistoryItem) async -> Bool {
    guard let target = keepUnchangedTarget(for: item), target.originalTensorId == nil, let image = target.source.imageTensorId else { return false }
    let id = target.source.id, key = target.source.tensorId
    guard let sizes = await history.project.read({ $0.referenceSizes(at: id, key: key, image: image) }) else { return false }
    return Snapback.mayDrift(given: sizes.given, image: sizes.image)
  }

  /// Keep Unchanged Pixels… on `item` with the sheet's settings; false when it couldn't be queued,
  /// which `errorMessage` then says.
  @discardableResult
  func keepUnchanged(_ item: HistoryItem, options: Snapback.Options) -> Bool {
    do {
      try queueKeepUnchanged(item, options: options)
      return true
    } catch {
      errorMessage = error.localizedDescription
      return false
    }
  }

  /// The result as the project stores it, made away from the main actor: at 48 MP it takes long
  /// enough to stall the screen.
  @concurrent private static func imageTensor(from image: CGImage) async -> Tensor<FloatType>? {
    ImageTensor.tensor(from: image)
  }

  /// The waiting or running Keep Unchanged Pixels job for `item` with `options`, if any.
  func pendingKeepUnchanged(for item: HistoryItem, options: Snapback.Options, original: Int64? = nil) -> JobQueue.Job? {
    keepUnchangedJob(for: item, options: options, original: original).flatMap(queue.pendingSnapback)
  }

  /// What the sheet previews `item` with: the edit it compares and its original, read and fit as
  /// `Snapback.Preview` does, or why they don't line up.
  func keepUnchangedPreview(for item: HistoryItem) async -> Result<Snapback.Preview, Snapback.Failure> {
    guard let target = keepUnchangedTarget(for: item), let source = target.source.imageTensorId else { return .failure(.noOriginal) }
    let project = history.project
    guard let edited = await project.read({ $0.image(tensorId: source) }) else { return .failure(.unreadable) }
    do throws(Snapback.Failure) {
      let original = try await Self.keepUnchangedOriginal(target.originalTensorId, of: target.source, edited: edited, in: project)
      var preview = try await Snapback.Preview.make(edited: edited, original: original.image)
      if let given = original.moodboard?.image {
        preview.mayDrift = Snapback.mayDrift(given: (given.width, given.height), image: (edited.width, edited.height))
      }
      return .success(preview)
    } catch {
      return .failure(error)
    }
  }

  /// The original `edited`, the image of `step` in `project`, is compared with: the image
  /// `tensorId`, or with none the first moodboard picture with weight `step` was made from, at
  /// `edited`'s size (`Snapback.reference`), and that picture as the result carries it.
  private static func keepUnchangedOriginal(
    _ tensorId: Int64?, of step: HistoryItem, edited: CGImage, in project: Project
  ) async throws(Snapback.Failure) -> (image: CGImage, moodboard: GenerationEngine.Reference?) {
    if let tensorId {
      guard let image = await project.read({ $0.image(tensorId: tensorId) }) else { throw .unreadable }
      return (image, nil)
    }
    let id = step.id, key = step.tensorId
    guard let picture = await project.read({ $0.firstReference(at: id, key: key) }) else { throw .unreadable }
    let image = try await Snapback.reference(picture.image, full: picture.full, width: edited.width, height: edited.height)
    return (image, GenerationEngine.Reference(image: picture.image, weight: picture.weight, full: picture.full.map { FullPicture($0) }))
  }

  /// Queues Keep Unchanged Pixels on `item`, a step of the current project, with `options`
  /// against its original (`keepUnchangedTarget`), or `original` when named. It runs on this
  /// device whatever Run on says (the steps are only in this device's project), in turn with the
  /// other jobs, and saves into that project even if another is open by then. Returns the job's
  /// id: the one already waiting or running for the same step, original and settings when there
  /// is one, since a second would make the same image. Throws when it can't run on `item`, or the
  /// settings are the ones `item` was made with (`Snapback.repeats`).
  @discardableResult
  func queueKeepUnchanged(
    _ item: HistoryItem, options: Snapback.Options = Snapback.Options(), original: Int64? = nil, fromAgent: Bool = false
  ) throws -> UUID {
    if let problem = keepUnchangedProblem(for: item, options: options, original: original) { throw problem }
    guard let target = keepUnchangedTarget(for: item), let job = keepUnchangedJob(for: item, options: options, original: original)
    else { throw Snapback.Failure.noOriginal }
    if let pending = queue.pendingSnapback(job) { return pending.id }
    guard var configuration = settings else { throw Snapback.Failure.noSettings }
    // The compared step's settings, as Match Colors carries them; the size is its own.
    let source = target.source
    SettingsRegistry.apply(dump: source.sidecar.configuration, to: &configuration)
    // Not a generation: the VAE picked for Create doesn't go with it (nor does the step's).
    configuration.autoencoder = nil
    // A step made from its moodboard says nothing about the setting, and what Create has now isn't
    // how it was made.
    if source.sidecar.configuration["keepUnchangedPixels"] == nil {
      configuration.keepUnchangedPixels = ModelDefaults.keepsUnchangedPixels(source.sidecar.model)
    }
    var request = GenerationEngine.Request(
      model: source.sidecar.model, prompt: source.sidecar.prompt, negativePrompt: source.sidecar.negativePrompt,
      seed: source.sidecar.seed, configuration: configuration)
    request.parentTensorId = HistoryStore.tip(of: source)
    request.snapback = job
    statusNote = nil
    guard let id = queue.append(
      [request], currentTensorId: history.currentTensorId, target: .local, fromAgent: fromAgent, project: job.project).first
    else { throw JobProjectError.beingDeleted(job.project) }
    runNext()
    return id
  }

  /// Queues Keep Unchanged Pixels for an agent (`keep_unchanged_pixels`), or joins the job already
  /// waiting or running for the step with the same settings, and returns the step it saved, as
  /// `matchColors(forAgent:)` does. Cancelling the caller cancels the job, unless it joined one
  /// someone else queued.
  func keepUnchanged(
    forAgent item: HistoryItem, options: Snapback.Options, original: Int64? = nil, progress: @escaping (Int, String) -> Void
  ) async throws -> (item: HistoryItem, project: String) {
    let pending = pendingKeepUnchanged(for: item, options: options, original: original)?.id
    let id = try queueKeepUnchanged(item, options: options, original: original, fromAgent: true)
    let joined = id == pending
    let project = history.project.name
    return try await withTaskCancellationHandler {
      try await keepUnchangedResult(of: id, project: project, progress: progress)
    } onCancel: {
      if !joined { Task { @MainActor in self.cancel(id) } }
    }
  }

  /// Waits for Keep Unchanged Pixels job `id` to end, and returns the step it saved, read from its
  /// project, with that project's name now.
  private func keepUnchangedResult(
    of id: UUID, project name: String, progress: (Int, String) -> Void
  ) async throws -> (item: HistoryItem, project: String) {
    var reported: (Int, String)?
    while true {
      if let job = queue.recent.first(where: { $0.id == id }) {
        switch job.status {
        case .finished(let tensorId):
          let name = job.project ?? name
          guard let project = history.project(named: name) else { throw Snapback.Failure.projectMissing(name) }
          guard let item = await history.item(tensorId: tensorId, in: project) else { throw Snapback.Failure.stepMissing(name) }
          return (item, name)
        case .failed(let message): throw Snapback.Failure.failed(message)
        default: throw CancellationError()
        }
      }
      if let job = queue.running, job.id == id, let run = runProgress(of: job) {
        let message = if case .running(let message) = phase { message } else { "Keeping unchanged pixels" }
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

  /// Runs a Keep Unchanged Pixels job on this device: reads the step and its original from the
  /// job's own project, compares them off the main actor with progress (of 1,000), and saves the
  /// result as a new step after the step with it as its input and `Snapback.Record` in its
  /// profile, as `run(_:request:job:)` does for Match Colors to Original. In a task, so finishing
  /// never runs the next job from inside `runNext`; tracked, so Stop and Delete Project reach it.
  func runKeepUnchanged(_ snapback: Snapback.Job, request queued: GenerationEngine.Request, job: JobQueue.Job) {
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
        if project === history.project, let listed = history.item(tensorId: snapback.sourceTensorId) {
          item = listed
        } else {
          let tree = await project.read { $0.tree() }
          guard let found = tree.step(tensorId: snapback.sourceTensorId).flatMap({ tree.items[$0] }) else {
            throw Snapback.Failure.stepMissing(project.name)
          }
          item = found
        }
        guard !item.isVideo else { throw Snapback.Failure.video }
        guard let imageTensorId = item.imageTensorId else { throw Snapback.Failure.noImage }
        guard let edited = await project.read({ $0.image(tensorId: imageTensorId) }) else { throw Snapback.Failure.unreadable }
        let original = try await Self.keepUnchangedOriginal(snapback.originalTensorId, of: item, edited: edited, in: project)
        try Task.checkCancellation()
        setRunMessage("Comparing with the original…", job)
        let report: @Sendable (Double) -> Void = { fraction in
          Task { @MainActor in self.setRunStep(Int(fraction * 950), job) }
        }
        let (kept, outcome) = try await Snapback.keepingUnchanged(edited, original: original.image, options: snapback.options, progress: report)
        guard let tensor = await Self.imageTensor(from: kept) else { throw Snapback.Failure.unreadable }
        try Task.checkCancellation()
        setRunMessage("Saving…", job)
        setRunStep(950, job)
        var request = queued
        SettingsRegistry.apply(dump: item.sidecar.configuration, to: &request.configuration)
        request.configuration.width = kept.width
        request.configuration.height = kept.height
        // The compared step is the result's input and parent, so running it again goes back to it.
        request.canvas = edited
        request.canvasTensorId = item.tensorId
        request.canvasIsImported = false
        request.parentTensorId = HistoryStore.tip(of: item)
        // A moodboard original goes along, so running it or Match Colors on the result finds it there.
        request.moodboard = original.moodboard.map { [$0] } ?? []
        let record = Snapback.Record(
          options: snapback.options, originalTensorId: snapback.originalTensorId, restored: outcome.restored,
          changed: outcome.changed, shift: outcome.shift)
        request.snapback?.record = record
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
        queue.setSnapbackRecord(record, id: job.id)
        setRunStep(1_000, job)
        if into === history.project {
          landSavedImage(kept, tensorId: saved.tensorId, onCanvas: followsRun())
          statusNote = record.summary
        }
        if let failure = await history.writeToOutputFolder(saved, image: kept, in: into) { errorMessage = failure }
        saveSession()
        FinishedNotice.post(prompt: record.summary, seconds: Date().timeIntervalSince(startedAt), title: "Unchanged pixels kept")
        Snapback.logger?(
          String(
            format: "keep unchanged pixels after: %.1f%% put back exactly, %.1f%% changed, %.0f ms (%dx%d)", outcome.restored * 100,
            outcome.changed * 100, Date().timeIntervalSince(startedAt) * 1000, kept.width, kept.height))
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
}
