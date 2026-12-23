#if os(macOS)
import Foundation
import Synchronization

/// Answers the gallery API's routes (`GalleryAPI`) from the projects on this Mac: reads, videos
/// (`video`), and star ratings, written through `HistoryStore.setRating(_:tensorId:in:)` like the
/// Mac's own.
///
/// Every project is opened through `HistoryStore.project(named:)`, never `Project(url:)`: that's the
/// instance a rename, a delete or Compact Project closes, so a project held here can't outlive its
/// file or write its -wal back after it's gone. Up to `heldLimit` are kept open between requests (a
/// phone scrolling one project asks for many thumbnails), each let go after `idleRelease`, since an
/// open project's -wal isn't checkpointed into its file.
///
/// Resolving runs here on the main actor, kept to lookups: the current project's list is remade
/// only when History's items change, and the project folder is listed at most once a second.
/// Reading steps, decoding and encoding images run in `Project.read`, and JSON pages are encoded,
/// off it.
@MainActor
final class GalleryService {
  private let history: HistoryStore
  private let renders = GalleryRenderLimiter(maxRunning: 2, maxWaiting: 8)
  private let videos = GalleryVideoEncodes(maxRunning: 1, maxWaiting: 4)
  /// Where generated clips' videos are cached: the Mac's own folder, so the player, exports and
  /// the gallery share one HEVC file.
  private let videoFolder: URL
  private let encodeVideo: VideoEncoder
  private let embedsSettings: () -> Bool

  /// What a gallery encode is asked for: a file there already is `replacing`'s to write over
  /// (it carries settings Settings no longer wants, or lacks them), and whether it carries the
  /// clip's settings.
  nonisolated struct VideoEncode: Sendable {
    var replacing: Bool
    var embedsSettings: Bool
  }

  /// Writes a generated clip's HEVC video into `videoFolder`, reporting the share done (nil: it
  /// can't tell).
  typealias VideoEncoder = @MainActor (
    _ item: HistoryItem, _ project: Project, _ encode: VideoEncode, _ progress: @escaping @Sendable (Double?) -> Void
  ) async throws -> Void

  static let heldLimit = 3
  static let idleRelease: Duration = .seconds(120)
  /// Image lists kept for projects that aren't current, each checked against its file's dates.
  static let indexLimit = 8

  private struct Held {
    var project: Project
    var lastUsed: ContinuousClock.Instant
  }

  private var held: [String: Held] = [:]
  private var releaseTask: Task<Void, Never>?
  private var indexes: [String: (stamp: Date, index: Index, lastUsed: ContinuousClock.Instant)] = [:]
  private var loading: [String: (stamp: Date, task: Task<Index, Never>)] = [:]
  /// The current project's list without its ratings, made from `HistoryStore.items` as of
  /// `HistoryStore.itemsRevision`.
  private var current: (revision: Int, project: ObjectIdentifier, index: Index)?
  /// The project folder's names, listed at most once in `namesLifetime`.
  private var scanned: (names: [String], at: ContinuousClock.Instant)?
  static let namesLifetime: Duration = .seconds(1)

  /// `videoFolder`, `encodeVideo` and `embedsSettings` are for the tests: by default the Mac's
  /// clip cache, `HistoryStore.startVideoFile` and Settings ▸ Images.
  init(
    history: HistoryStore, videoFolder: URL = HistoryStore.clipCache, embedsSettings: @escaping () -> Bool = { AppSettings.embedsSettings },
    encodeVideo: VideoEncoder? = nil
  ) {
    self.history = history
    self.videoFolder = videoFolder
    self.embedsSettings = embedsSettings
    self.encodeVideo = encodeVideo ?? { item, project, encode, progress in
      // One the Mac started while this waited its turn is joined, though it can't be followed.
      if let clip = item.clip,
         let pending = history.videoFileWrite(at: HistoryStore.clipVideoURL(of: clip, tensorId: item.tensorId, project: project.name, codec: .hevc, in: videoFolder))
      {
        progress(nil)
        _ = try await pending.value
        return
      }
      let (_, write) = try history.startVideoFile(
        for: item, in: project, codec: .hevc, folder: videoFolder, replacing: encode.replacing, embedsSettings: encode.embedsSettings, frames: nil,
        progress: { progress($0) })
      _ = try await write?.value
    }
  }

  isolated deinit {
    releaseTask?.cancel()
  }

  /// One project's listable images in listing order: every step but input entries (sketches,
  /// imported images, moodboard changes), so generated images, videos and imported videos.
  nonisolated struct Index: Sendable {
    var entries: [Entry]
    var byTensor: [Int64: Int]
    var ratings: [Int64: Int]
    /// The project's newest step when the list was read (`Project.newestStep`); nil for the
    /// current project's, which History keeps up to date.
    var newest: StepID?

    nonisolated struct Entry: Sendable {
      var key: GalleryAPI.Key
      var item: HistoryItem
    }

    init(items: [HistoryItem], ratings: [Int64: Int], newest: StepID? = nil) {
      entries = items.filter { !$0.isEntry }
        .map { Entry(key: GalleryAPI.Key(wallClock: GalleryAPI.wallClock($0.sidecar.createdAt), tensorId: $0.tensorId), item: $0) }
        .sorted { $0.key.precedes($1.key) }
      byTensor = Dictionary(entries.enumerated().map { ($1.item.tensorId, $0) }, uniquingKeysWith: { a, _ in a })
      self.ratings = ratings
      self.newest = newest
    }

    func item(tensorId: Int64) -> HistoryItem? {
      byTensor[tensorId].map { entries[$0].item }
    }
  }

  struct Response {
    var status = 200
    var contentType: String?
    var headers: [String: String] = [:]
    var body = Data()
    /// A body read from a file as it's sent, in place of `body`: an imported video, which may be
    /// on a volume that can't be memory-mapped. Its `length` bytes from where it stands.
    var file: (handle: FileHandle, length: Int)?

    static func json(_ value: some Encodable, status: Int = 200) -> Response {
      encoded(GalleryAPI.json(value), status: status)
    }

    static func encoded(_ body: Data, status: Int = 200) -> Response {
      Response(status: status, contentType: "application/json", headers: ["Cache-Control": "no-store"], body: body)
    }

    static func failure(_ failure: GalleryAPI.Failure) -> Response {
      Response(status: failure.status, contentType: "application/json", headers: failure.headers, body: failure.body)
    }
  }

  func respond(to route: GalleryAPI.Route, query: [String: String], ifNoneMatch: String?, body: Data = Data()) async -> Response {
    do {
      switch route {
      case .rating(let projectID, let imageID):
        return try await rate(projectID, imageID, stars: try GalleryAPI.rating(body: body))
      case .info:
        return .json(
          GalleryAPI.Info(
            serverName: RemoteNetworkInfo.deviceName,
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"))
      case .projects:
        return .encoded(await Self.json(await projects()))
      case .images(let projectID):
        let limit = try GalleryAPI.limit(query["limit"])
        let cursor = try query["cursor"].map { cursor throws(GalleryAPI.Failure) in try GalleryAPI.key(cursor: cursor) }
        let (_, index) = try await resolve(projectID)
        return .encoded(await Self.page(of: index, after: cursor, limit: limit))
      case .image(let projectID, let imageID):
        let (_, item, rating) = try await resolve(projectID, imageID)
        return .json(GalleryAPI.Image(item: item, rating: rating))
      case .thumbnail(let projectID, let imageID):
        let size = try GalleryAPI.thumbnailSize(query["size"])
        let (project, item, _) = try await resolve(projectID, imageID)
        let etag = GalleryAPI.thumbnailETag(project: projectID, image: imageID, size: size)
        let caching = ["ETag": etag, "Cache-Control": GalleryAPI.immutable]
        if GalleryAPI.matches(ifNoneMatch: ifNoneMatch, etag: etag) { return Response(status: 304, headers: caching) }
        let previewId = item.previewId
        // The small one is what grids show; a step without one (Draw Things can skip it) sends
        // the large.
        let data = await project.read { project in
          (size == .small ? project.thumbnailData(previewId: previewId, half: true) : nil)
            ?? project.thumbnailData(previewId: previewId, half: false)
        }
        guard let data else { throw GalleryAPI.Failure.imageNotFound }
        return Response(contentType: GalleryAPI.imageContentType(data), headers: caching, body: data)
      case .original(let projectID, let imageID):
        let (project, item, _) = try await resolve(projectID, imageID)
        let embeds = AppSettings.embedsSettings
        let fullDetail = AppSettings.exportsFullDetail
        let etag = GalleryAPI.originalETag(project: projectID, image: imageID, embedsSettings: embeds, fullDetail: fullDetail)
        var headers = ["ETag": etag, "Cache-Control": GalleryAPI.immutable]
        // A video's original is its first frame: the clip itself is too large to send whole.
        if item.isVideo { headers["X-Atelier-Poster"] = "1" }
        if GalleryAPI.matches(ifNoneMatch: ifNoneMatch, etag: etag) { return Response(status: 304, headers: headers) }
        let metadata = HistoryStore.pngMetadata(for: item.sidecar)
        let data = try await renders.render(key: "\(project.url.path)#\(item.tensorId)#\(embeds)\(fullDetail)") {
          await project.read { project in
            // Its own opening of the tensor store, so the app's reads don't queue behind a
            // large decode.
            Project.$isCanvasRead.withValue(true) {
              HistoryStore.exportImage(for: item, in: project, fullDetail: fullDetail).flatMap { try? HistoryStore.pngData($0, sidecar: item.sidecar, metadata: metadata) }
            }
          }
        }
        guard let data else { throw GalleryAPI.Failure.internalError }
        headers["Content-Disposition"] = GalleryAPI.contentDisposition(fileName: "\(project.name) \(item.id.logicalTime)-\(item.sidecar.seed).png")
        return Response(contentType: "image/png", headers: headers, body: data)
      case .video(let projectID, let imageID):
        return try await video(projectID, imageID, ifNoneMatch: ifNoneMatch)
      }
    } catch let failure as GalleryAPI.Failure {
      return .failure(failure)
    } catch is GalleryRenderLimiter.Busy {
      return .failure(.busy)
    } catch {
      return .failure(.internalError)
    }
  }

  // MARK: - Projects

  /// Every project, most recently written first. Counts and covers come from lists already made
  /// (the current project's, or one listed before and unchanged since), never by opening one.
  private func projects() async -> GalleryAPI.ProjectList {
    let writes = await AgentTools.projectWrites()
    let current = history.project.name
    let summaries = writes.sorted { $0.lastWrite != $1.lastWrite ? $0.lastWrite > $1.lastWrite : $0.name < $1.name }.map { name, lastWrite in
      var summary = GalleryAPI.ProjectSummary(
        id: GalleryAPI.projectID(name: name), name: name, lastModified: lastWrite, isCurrent: name == current)
      if let index = knownIndex(name, stamp: lastWrite) {
        summary.imageCount = index.entries.count
        summary.coverImageID = index.entries.first.map { GalleryAPI.imageID($0.item.tensorId) }
      }
      return summary
    }
    return GalleryAPI.ProjectList(projects: summaries)
  }

  private func knownIndex(_ name: String, stamp: Date) -> Index? {
    if name == history.project.name, let index = currentIndex() { return index }
    guard let cached = indexes[name], cached.stamp == stamp else { return nil }
    return cached.index
  }

  /// The project an id names, open.
  private func project(id projectID: String) async throws(GalleryAPI.Failure) -> Project {
    // Only exact names of projects there are, so an id can't reach outside the projects folder:
    // the open ones first, then the folder's.
    let open = [history.project.name] + held.filter(\.value.project.isOpen).keys
    var name = GalleryAPI.projectName(id: projectID, in: open)
    if name == nil { name = GalleryAPI.projectName(id: projectID, in: await projectNames()) }
    guard let name, let project = self.open(name) else { throw .projectNotFound }
    return project
  }

  /// The project an id names, open, and its images.
  private func resolve(_ projectID: String) async throws(GalleryAPI.Failure) -> (Project, Index) {
    let project = try await project(id: projectID)
    return (project, await index(of: project))
  }

  /// The project, one of its listed images and the image's rating.
  private func resolve(_ projectID: String, _ imageID: String) async throws(GalleryAPI.Failure) -> (Project, HistoryItem, Int) {
    let project = try await project(id: projectID)
    let (item, rating) = try await image(imageID, in: project)
    return (project, item, rating)
  }

  /// One of the project's listed images and its rating. The current project's image is History's
  /// own, not looked up in a list.
  private func image(_ imageID: String, in project: Project) async throws(GalleryAPI.Failure) -> (HistoryItem, Int) {
    guard let tensorId = GalleryAPI.tensorId(imageID: imageID) else { throw .imageNotFound }
    if project === history.project, history.isLoaded, let item = history.item(tensorId: tensorId), !item.isEntry {
      return (item, history.ratings[tensorId] ?? 0)
    }
    let index = await index(of: project)
    guard let item = index.item(tensorId: tensorId) else { throw .imageNotFound }
    return (item, index.ratings[tensorId] ?? 0)
  }

  // MARK: - Ratings

  /// Gives an image `stars` (0 clears it) and answers with the image, once the rating is in the
  /// file. The current project is refused while it loads, when History's ratings aren't read yet.
  /// Another project's list is changed in place rather than read again for its new -wal date
  /// (`stamp(afterRating:listed:written:newest:)`).
  private func rate(_ projectID: String, _ imageID: String, stars: Int) async throws(GalleryAPI.Failure) -> Response {
    let project = try await project(id: projectID)
    if project === history.project, !history.isLoaded { throw .loading }
    let (item, _) = try await image(imageID, in: project)
    // Read off the main actor, so the write below finds them cached rather than reading the file
    // on it. The checks after it come last: nothing may wait between them and the write.
    _ = await project.read { $0.ratings }
    guard project.isOpen else { throw .projectNotFound }
    if project === history.project, !history.isLoaded { throw .loading }
    let name = project.name
    let listed = HistoryStore.lastWrite(ofProjectAt: project.url)
    let ratings = history.setRating(stars, tensorId: item.tensorId, in: project)
    indexes[name]?.index.ratings = ratings
    let (written, newest) = await project.read { project in
      project.flushDictionary()
      // Dated before the steps are read, so a step saved in between is seen by one or the other.
      return (HistoryStore.lastWrite(ofProjectAt: project.url), project.newestStep())
    }
    // Renamed or deleted meanwhile: its id names nothing now.
    guard project.isOpen else { throw .projectNotFound }
    if let cached = indexes[name] {
      indexes[name]?.index.ratings = project.ratings
      if let stamp = Self.stamp(afterRating: (cached.stamp, cached.index.newest), listed: listed, written: written, newest: newest) {
        indexes[name]?.stamp = stamp
      }
    }
    return .json(GalleryAPI.Image(item: item, rating: stars))
  }

  /// The date a project's list may be kept under once the gallery's own rating is in the file
  /// (`written`, with `newest` read after it), so that write alone doesn't make it read again;
  /// nil leaves the list's date, to be read again. Only a list that was current just before the
  /// write (`listed`) and to which no step was added since: every new step becomes the newest.
  /// `newest` catches only new steps (a job finishing into the project), not other writes made
  /// meanwhile.
  nonisolated static func stamp(afterRating list: (stamp: Date, newest: StepID?), listed: Date, written: Date, newest: StepID?) -> Date? {
    list.stamp == listed && list.newest == newest ? written : nil
  }

  // MARK: - Videos

  /// A clip's video, whole: an imported video's own file, a generated clip's HEVC MP4 from the
  /// clip cache. One not there yet is encoded in the background (`videos`) while the app polls:
  /// each request answers at once, 202 with the encode's progress until the file is there, so
  /// nothing waits here and no request is held open for the length of an encode. One the Mac is
  /// writing already is joined at once, without waiting its turn. The first request after a
  /// failed encode hears of it (500); the next starts another.
  private func video(_ projectID: String, _ imageID: String, ifNoneMatch: String?) async throws(GalleryAPI.Failure) -> Response {
    let project = try await project(id: projectID)
    // The encode would read the project while it's still loading for History.
    if project === history.project, !history.isLoaded { throw .loading }
    let (item, _) = try await image(imageID, in: project)
    guard let clip = item.clip else { throw .notAVideo }
    let embeds = embedsSettings()
    let etag = GalleryAPI.videoETag(image: imageID, imported: clip.media != nil, embedsSettings: embeds)
    var headers = ["ETag": etag, "Cache-Control": GalleryAPI.immutable]
    if GalleryAPI.matches(ifNoneMatch: ifNoneMatch, etag: etag) { return Response(status: 304, headers: headers) }
    headers["Content-Disposition"] = GalleryAPI.contentDisposition(
      fileName: "\(project.name) \(item.id.logicalTime)-\(item.sidecar.seed).\(item.videoExtension)")
    let contentType = GalleryAPI.videoContentType(fileExtension: item.videoExtension)

    if let media = clip.media {
      guard let url = project.mediaURL(media), let file = await Self.open(url) else { throw .videoFailed("The imported file is missing.") }
      return Response(contentType: contentType, headers: headers, file: file)
    }
    let url = HistoryStore.clipVideoURL(of: clip, tensorId: item.tensorId, project: project.name, codec: .hevc, in: videoFolder)
    let key = url.path
    if let progress = videos.progress(of: key) { return Self.preparing(progress) }
    if let reason = videos.takeFailure(of: key) { throw .videoFailed(reason) }
    let started: GalleryVideoEncodes.Start
    if let pending = history.videoFileWrite(at: url) {
      started = videos.start(key, waitsItsTurn: false) { _ in _ = try await pending.value }
    } else {
      let cached = await Self.cachedVideo(at: url, project: project.url, embedsSettings: embeds)
      if case .ready(let data) = cached { return Response(contentType: contentType, headers: headers, body: data) }
      let encode = encodeVideo
      let options = VideoEncode(replacing: cached == .stale, embedsSettings: embeds)
      started = videos.start(key) { progress in
        try await encode(item, project, options) { progress.set($0) }
      }
    }
    switch started {
    case .preparing(let progress): return Self.preparing(progress)
    case .failed(let reason): throw .videoFailed(reason)
    case .busy: throw .videosBusy
    }
  }

  private static func preparing(_ progress: GalleryVideoEncodes.Progress) -> Response {
    var response = Response.json(GalleryAPI.Preparing(progress: progress.value), status: 202)
    response.headers["Retry-After"] = String(GalleryAPI.videoRetryAfter)
    return response
  }

  nonisolated enum CachedVideo: Sendable, Equatable {
    /// The file, memory-mapped: it's sent whole without being read into memory first.
    case ready(Data)
    /// There, but carrying settings when Settings ▸ Images now says not to, or the other way.
    case stale
    case missing
  }

  /// The clip's cached video, if it's there, newer than its project file (`HistoryStore.isCurrent`)
  /// and carries its settings as `embedsSettings` says; checked off the main actor.
  @concurrent nonisolated static func cachedVideo(at url: URL, project: URL, embedsSettings: Bool) async -> CachedVideo {
    guard HistoryStore.isCurrent(url, project: project) else { return .missing }
    guard (await ClipVideo.settings(at: url) != nil) == embedsSettings else { return .stale }
    return (try? Data(contentsOf: url, options: .mappedIfSafe)).map(CachedVideo.ready) ?? .missing
  }

  /// The file at `url`, open at its start, and its length.
  @concurrent private nonisolated static func open(_ url: URL) async -> (handle: FileHandle, length: Int)? {
    guard let handle = try? FileHandle(forReadingFrom: url), let end = try? handle.seekToEnd(), (try? handle.seek(toOffset: 0)) != nil else { return nil }
    return (handle, Int(end))
  }

  /// The project folder's names, listed again once they're `namesLifetime` old.
  private func projectNames() async -> [String] {
    let now = ContinuousClock.now
    if let scanned, now - scanned.at < Self.namesLifetime { return scanned.names }
    let names = await Self.scanProjectNames()
    scanned = (names, now)
    return names
  }

  @concurrent private nonisolated static func scanProjectNames() async -> [String] {
    HistoryStore.scanProjectNames()
  }

  /// The current project's list: remade only when History's items change, with History's ratings.
  private func currentIndex() -> Index? {
    guard history.isLoaded else { return nil }
    let revision = history.itemsRevision
    let project = ObjectIdentifier(history.project)
    var index: Index
    if let current, current.revision == revision, current.project == project {
      index = current.index
    } else {
      index = Index(items: history.items, ratings: [:])
      current = (revision, project, index)
    }
    index.ratings = history.ratings
    return index
  }

  /// The current project's from History, which keeps it up to date; another's read once and kept
  /// until its file or -wal is written.
  private func index(of project: Project) async -> Index {
    if project === history.project, let index = currentIndex() { return index }
    let name = project.name
    let stamp = HistoryStore.lastWrite(ofProjectAt: project.url)
    let now = ContinuousClock.now
    if let cached = indexes[name], cached.stamp == stamp {
      indexes[name]?.lastUsed = now
      return cached.index
    }
    if let pending = loading[name], pending.stamp == stamp { return await pending.task.value }
    let task = Task {
      await project.read { project in
        let tree = project.tree()
        return Index(items: tree.itemsNewestFirst, ratings: project.ratings, newest: tree.newest)
      }
    }
    loading[name] = (stamp, task)
    let index = await task.value
    if loading[name]?.task == task { loading[name] = nil }
    indexes[name] = (stamp, index, now)
    if indexes.count > Self.indexLimit, let oldest = indexes.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key {
      indexes[oldest] = nil
    }
    return index
  }

  /// A page of images as JSON, made off the main actor: a page may hold 500.
  @concurrent private nonisolated static func page(of index: Index, after cursor: GalleryAPI.Key?, limit: Int) async -> Data {
    let page = GalleryAPI.page(index.entries, key: \.key, after: cursor, limit: limit)
    return GalleryAPI.json(
      GalleryAPI.ImagePage(
        images: page.items.map { GalleryAPI.Image(item: $0.item, rating: index.ratings[$0.item.tensorId] ?? 0) },
        nextCursor: page.next.map(GalleryAPI.cursor), total: index.entries.count))
  }

  @concurrent private nonisolated static func json(_ value: some Encodable & Sendable) async -> Data {
    GalleryAPI.json(value)
  }

  // MARK: - Open projects

  /// The project, open: the current one, or one held here (the most recently used `heldLimit`).
  private func open(_ name: String) -> Project? {
    let now = ContinuousClock.now
    held = held.filter { $0.value.project.isOpen && now - $0.value.lastUsed < Self.idleRelease }
    if let kept = held[name] {
      held[name]?.lastUsed = now
      return kept.project
    }
    guard let project = history.project(named: name) else { return nil }
    if project !== history.project {
      held[name] = Held(project: project, lastUsed: now)
      if held.count > Self.heldLimit, let oldest = held.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key {
        held[oldest] = nil
      }
      scheduleRelease()
    }
    return project
  }

  private func scheduleRelease() {
    releaseTask?.cancel()
    releaseTask = Task { [weak self] in
      try? await Task.sleep(for: Self.idleRelease + .seconds(1))
      guard !Task.isCancelled, let self else { return }
      let now = ContinuousClock.now
      self.held = self.held.filter { $0.value.project.isOpen && now - $0.value.lastUsed < Self.idleRelease }
      if !self.held.isEmpty { self.scheduleRelease() }
    }
  }
}

/// The gallery's clip encodes, which run in the background while the app polls (`GalleryService.video`):
/// `maxRunning` at once, in the order asked, with `maxWaiting` more queued; past that a new one is
/// refused (503) rather than queued without end. Asking for a clip already being encoded joins
/// that encode. A failed encode is remembered until it's been reported once, or `failureLifetime`
/// has passed.
final class GalleryVideoEncodes {
  /// How far an encode is: 0 while it waits its turn, then the share of frames encoded; nil when
  /// it joined a write it can't follow.
  final nonisolated class Progress: Sendable {
    private let state: Mutex<Double?>
    init(_ value: Double?) { state = Mutex(value) }
    var value: Double? { state.withLock { $0 } }
    func set(_ value: Double?) { state.withLock { $0 = value } }
  }

  enum Start {
    case preparing(Progress)
    /// The last encode failed, and hadn't been reported yet: reported now, and forgotten.
    case failed(String)
    case busy
  }

  static let failureLifetime: Duration = .seconds(300)

  private let maxRunning: Int
  private let maxWaiting: Int
  private var encodes: [String: Progress] = [:]
  /// Encodes that take a turn (running or waiting), which `maxRunning + maxWaiting` limits.
  private var queued = 0
  private var failures: [String: (reason: String, at: ContinuousClock.Instant)] = [:]
  private var running = 0
  private var waiting: [CheckedContinuation<Void, Never>] = []

  init(maxRunning: Int, maxWaiting: Int) {
    self.maxRunning = maxRunning
    self.maxWaiting = maxWaiting
  }

  /// Encodes running or waiting.
  var count: Int { encodes.count }

  /// Failures not yet reported.
  var failureCount: Int { failures.count }

  /// The encode of `key` running or waiting, if there is one.
  func progress(of key: String) -> Progress? {
    encodes[key]
  }

  /// Why the last encode of `key` failed, once: asking again starts another.
  func takeFailure(of key: String) -> String? {
    forgetOldFailures()
    return failures.removeValue(forKey: key)?.reason
  }

  /// Starts encoding `key` with `work`, or joins the encode of it already going. A failure since
  /// the caller last asked (an encode that failed while it looked at the cache) is reported
  /// rather than started over. `waitsItsTurn` false runs it at once, outside the limits, with no
  /// progress to tell: for joining a write that's going already.
  func start(_ key: String, waitsItsTurn: Bool = true, _ work: @escaping @MainActor (Progress) async throws -> Void) -> Start {
    if let progress = encodes[key] { return .preparing(progress) }
    if let reason = takeFailure(of: key) { return .failed(reason) }
    if waitsItsTurn {
      guard queued < maxRunning + maxWaiting else { return .busy }
      queued += 1
    }
    let progress = Progress(waitsItsTurn ? 0 : nil)
    encodes[key] = progress
    Task {
      if waitsItsTurn { await acquire() }
      do {
        try await work(progress)
      } catch {
        failures[key] = (error.localizedDescription, ContinuousClock.now)
      }
      if waitsItsTurn {
        release()
        queued -= 1
      }
      encodes[key] = nil
    }
    return .preparing(progress)
  }

  private func forgetOldFailures() {
    let now = ContinuousClock.now
    failures = failures.filter { now - $0.value.at < Self.failureLifetime }
  }

  private func acquire() async {
    if running < maxRunning {
      running += 1
    } else {
      // The slot is handed over as one finishes, so `running` stays as it is.
      await withCheckedContinuation { waiting.append($0) }
    }
  }

  private func release() {
    if waiting.isEmpty { running -= 1 } else { waiting.removeFirst().resume() }
  }
}

/// Full-size PNGs take a decode and an encode each, so only `maxRunning` run at once and
/// `maxWaiting` more wait; past that a request is refused (`Busy`, 503) rather than piling up
/// memory. Asking for an image already being made waits for that one.
actor GalleryRenderLimiter {
  nonisolated struct Busy: Error {}

  private let maxRunning: Int
  private let maxWaiting: Int
  private var admitted = 0
  private var running = 0
  private var waiting: [CheckedContinuation<Void, Never>] = []
  private var inFlight: [String: Task<Data?, Never>] = [:]
  /// Requests waiting for another's render of the same image.
  private var sharing = 0

  init(maxRunning: Int, maxWaiting: Int) {
    self.maxRunning = maxRunning
    self.maxWaiting = maxWaiting
  }

  /// Renders admitted (running or waiting) and requests sharing one.
  var load: (admitted: Int, sharing: Int) { (admitted, sharing) }

  func render(key: String, _ work: @escaping @Sendable () async -> Data?) async throws -> Data? {
    if let task = inFlight[key] {
      sharing += 1
      defer { sharing -= 1 }
      return await task.value
    }
    guard admitted < maxRunning + maxWaiting else { throw Busy() }
    admitted += 1
    let task = Task { await self.run(work) }
    inFlight[key] = task
    let data = await task.value
    inFlight[key] = nil
    admitted -= 1
    return data
  }

  private func run(_ work: @Sendable () async -> Data?) async -> Data? {
    if running < maxRunning {
      running += 1
    } else {
      // The slot is handed over as one finishes, so `running` stays as it is.
      await withCheckedContinuation { waiting.append($0) }
    }
    let data = await work()
    if waiting.isEmpty { running -= 1 } else { waiting.removeFirst().resume() }
    return data
  }
}
#endif
