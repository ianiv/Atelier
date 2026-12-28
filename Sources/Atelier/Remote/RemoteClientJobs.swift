import CoreGraphics
import Foundation

/// A job this device sent to a server, kept on disk from before it's submitted until its result is
/// saved in the project, so a quit or crash in between doesn't lose it: the job carries on at the
/// server, and the next launch collects it. Everything a local run needs to save its result is
/// here, in one JSON file per job, with its canvas and moodboard beside it as PNGs.
nonisolated struct RemoteClientJob: Codable, Hashable, Sendable {
  var jobID: UUID
  var serverID: UUID
  /// The project the step ids below belong to.
  var project: String
  var model: String
  var prompt: String
  var negativePrompt: String
  var seed: UInt32
  /// Every setting, in the history sidecar's dump format.
  var settings: [String: JSONValue]
  var parentTensorId: Int64?
  var hasCanvas = false
  var canvasTensorId: Int64?
  var canvasIsImported = false
  var moodboardWeights: [Float] = []
  /// The full-size copy of its first moodboard picture with weight (`Snapback.fullPicture`), beside
  /// it as `-moodboard-full.png`: the step keeps it, and the server never gets it.
  var fullPicture: FullPicture.Record? = nil
  /// Where a run from a timeline frame goes.
  var placement: TimelinePlacement?
  /// The canvas mask's codes, beside it as `-mask.png`.
  var hasMask: Bool? = nil
  /// How the result merges into its source image, beside it as `-source.png`.
  var merge: RefineMerge.Record? = nil
  /// The mask the canvas image remembers (`Request.canvasSourceMask`).
  var canvasSourceMask: CanvasSourceMask? = nil
  /// The clip sent as H3 Ref2VA's reference video (`Request.referenceVideo`); its frames went to
  /// the server, so only which clip is kept.
  var referenceTensorId: Int64? = nil
  /// `Snapback.anyModelKey`: nil in records whose `settings` have Keep Unchanged Pixels on for
  /// every model.
  var keepUnchangedPixelsForAnyModel: Bool? = true

  /// `settings` as they read now (`Snapback.legacySettings`).
  var currentSettings: [String: JSONValue] {
    keepUnchangedPixelsForAnyModel == nil ? Snapback.legacySettings(settings, model: model) : settings
  }
}

nonisolated struct RemoteClientJobs: Sendable {
  let folder: URL

  init(folder: URL = RemotePaths.root.appending(path: "ClientJobs", directoryHint: .isDirectory)) {
    self.folder = folder
  }

  private func url(_ job: UUID, _ suffix: String) -> URL { folder.appending(path: "\(job.uuidString)\(suffix)") }

  /// Saves what it takes to collect `request`'s result later. It's written before the job is
  /// submitted: the worst case is a record the server answers for by not knowing the job.
  @concurrent func add(_ request: GenerationEngine.Request, job: UUID, server: UUID, project: String) async {
    var settings = request.configuration
    settings.seed = request.seed
    var fullPicture: FullPicture.Stored?
    for index in request.moodboard.indices {
      if let full = await Snapback.fullPicture(of: request, at: index)?.stored() { fullPicture = full }
    }
    let record = RemoteClientJob(
      jobID: job, serverID: server, project: project, model: request.model, prompt: request.prompt,
      negativePrompt: request.negativePrompt, seed: request.seed, settings: JSONValue.fields(of: settings),
      parentTensorId: request.parentTensorId, hasCanvas: request.canvas != nil, canvasTensorId: request.canvasTensorId,
      canvasIsImported: request.canvasIsImported, moodboardWeights: request.moodboard.map(\.weight),
      fullPicture: fullPicture?.record,
      placement: request.placement, hasMask: request.mask != nil, merge: request.merge?.record,
      canvasSourceMask: request.canvasSourceMask, referenceTensorId: request.referenceVideo?.sourceTensorId)
    Log.attempt(Log.remote, "Keeping a remote job") {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      if let canvas = request.canvas { try ImageTensor.png(canvas)?.write(to: url(job, "-canvas.png")) }
      if let mask = request.mask { try mask.write(to: url(job, "-mask.png")) }
      if let source = request.merge?.source { try ImageTensor.png(source)?.write(to: url(job, "-source.png")) }
      for (index, reference) in request.moodboard.enumerated() {
        try ImageTensor.png(reference.image)?.write(to: url(job, "-moodboard-\(index).png"))
      }
      if let fullPicture {
        // The job is worth keeping without it.
        Log.attempt(Log.remote, "Keeping a remote job's full-size picture") { try fullPicture.png.write(to: url(job, "-moodboard-full.png")) }
      }
      // Last, so a record on disk always has its images.
      try JSONEncoder().encode(record).write(to: url(job, ".json"), options: .atomic)
    }
  }

  func all() -> [RemoteClientJob] {
    let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
    return files.filter { $0.pathExtension == "json" }.compactMap {
      (try? Data(contentsOf: $0)).flatMap { try? JSONDecoder().decode(RemoteClientJob.self, from: $0) }
    }
  }

  func canvas(of job: RemoteClientJob) -> CGImage? {
    job.hasCanvas ? ImageLoader.image(at: url(job.jobID, "-canvas.png")) : nil
  }

  func mask(of job: RemoteClientJob) -> Data? {
    job.hasMask == true ? try? Data(contentsOf: url(job.jobID, "-mask.png")) : nil
  }

  func mergeSource(of job: RemoteClientJob) -> CGImage? {
    job.merge != nil ? ImageLoader.image(at: url(job.jobID, "-source.png")) : nil
  }

  func moodboard(of job: RemoteClientJob) -> [GenerationEngine.Reference] {
    let full = job.fullPicture.flatMap { FullPicture($0, file: url(job.jobID, "-moodboard-full.png")) }
    let first = job.moodboardWeights.firstIndex { $0 > 0 }
    return job.moodboardWeights.enumerated().compactMap { index, weight in
      ImageLoader.image(at: url(job.jobID, "-moodboard-\(index).png"))
        .map { GenerationEngine.Reference(image: $0, weight: weight, full: index == first ? full : nil) }
    }
  }

  // Which server made which clip here, so upscaling it there can skip sending its frames.

  private struct ClipRecord: Codable, Hashable {
    var tensorId: Int64
    var project: String
    var server: UUID
    var job: UUID
    var savedAt: Date
  }

  private var clipIndex: URL { folder.deletingLastPathComponent().appending(path: "ClipIndex.json") }

  private func clipRecords() -> [ClipRecord] {
    (try? Data(contentsOf: clipIndex)).flatMap { try? JSONDecoder().decode([ClipRecord].self, from: $0) } ?? []
  }

  func rememberClip(tensorId: Int64, project: String, server: UUID, job: UUID) {
    // Past its retention the server won't have it either.
    let cutoff = Date().addingTimeInterval(-RemoteProtocol.retention)
    var records = clipRecords().filter { $0.savedAt > cutoff }
    records.append(ClipRecord(tensorId: tensorId, project: project, server: server, job: job, savedAt: Date()))
    Log.attempt(Log.remote, "Remembering a clip's server") {
      try FileManager.default.createDirectory(at: clipIndex.deletingLastPathComponent(), withIntermediateDirectories: true)
      try JSONEncoder().encode(records).write(to: clipIndex, options: .atomic)
    }
  }

  /// The job that made this clip on `server`, if it did.
  func clip(tensorId: Int64, project: String, server: UUID) -> UUID? {
    clipRecords().last { $0.tensorId == tensorId && $0.project == project && $0.server == server }?.job
  }

  /// The project renamed from `old` is `name` now: its jobs' records and clips follow it, so a
  /// result collected later saves into it (`CreateModel.recoverRemoteJobs`).
  func renameProject(from old: String, to name: String) {
    let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
    for file in files where file.pathExtension == "json" {
      guard var record = (try? Data(contentsOf: file)).flatMap({ try? JSONDecoder().decode(RemoteClientJob.self, from: $0) }),
            record.project == old
      else { continue }
      record.project = name
      Log.attempt(Log.remote, "Relabelling a remote job's project") {
        try JSONEncoder().encode(record).write(to: file, options: .atomic)
      }
    }
    let records = clipRecords()
    guard records.contains(where: { $0.project == old }) else { return }
    writeClipRecords(records.map { record in
      var record = record
      if record.project == old { record.project = name }
      return record
    })
  }

  /// Forgets the jobs and clips of the project called `name`, which is being deleted: a result
  /// collected later would have nowhere to go.
  func remove(project name: String) {
    for record in all() where record.project == name { remove(record.jobID) }
    let records = clipRecords()
    guard records.contains(where: { $0.project == name }) else { return }
    writeClipRecords(records.filter { $0.project != name })
  }

  private func writeClipRecords(_ records: [ClipRecord]) {
    Log.attempt(Log.remote, "Remembering a clip's server") {
      try FileManager.default.createDirectory(at: clipIndex.deletingLastPathComponent(), withIntermediateDirectories: true)
      try JSONEncoder().encode(records).write(to: clipIndex, options: .atomic)
    }
  }

  func remove(_ job: UUID) {
    let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
    for file in files where file.lastPathComponent.hasPrefix(job.uuidString) {
      try? FileManager.default.removeItem(at: file)
    }
  }
}
