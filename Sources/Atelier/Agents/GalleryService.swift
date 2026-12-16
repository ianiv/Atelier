#if os(macOS)
import Foundation

/// Answers the gallery API's routes (`GalleryAPI`) from the projects on this Mac, read-only.
///
/// Every project is opened through `HistoryStore.project(named:)`, never `Project(url:)`: that's the
/// instance a rename, a delete or Compact Project closes, so a project held here can't outlive its
/// file or write its -wal back after it's gone. Up to `heldLimit` are kept open between requests (a
/// phone scrolling one project asks for many thumbnails), each let go after `idleRelease`, since an
/// open project's -wal isn't checkpointed into its file.
///
/// Resolving runs here on the main actor; reading steps, decoding and encoding run in
/// `Project.read`, off it.
@MainActor
final class GalleryService {
  private let history: HistoryStore
  private let renders = GalleryRenderLimiter(maxRunning: 2, maxWaiting: 8)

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

  init(history: HistoryStore) {
    self.history = history
  }

  isolated deinit {
    releaseTask?.cancel()
  }

  /// One project's listable images in listing order: generated steps and videos, never input
  /// entries (sketches, imports, moodboard changes).
  nonisolated struct Index: Sendable {
    var entries: [Entry]
    var byTensor: [Int64: Int]
    var ratings: [Int64: Int]

    nonisolated struct Entry: Sendable {
      var key: GalleryAPI.Key
      var item: HistoryItem
    }

    init(items: [HistoryItem], ratings: [Int64: Int]) {
      entries = items.filter { !$0.isEntry }
        .map { Entry(key: GalleryAPI.Key(wallClock: GalleryAPI.wallClock($0.sidecar.createdAt), tensorId: $0.tensorId), item: $0) }
        .sorted { $0.key.precedes($1.key) }
      byTensor = Dictionary(entries.enumerated().map { ($1.item.tensorId, $0) }, uniquingKeysWith: { a, _ in a })
      self.ratings = ratings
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

    static func json(_ value: some Encodable, status: Int = 200) -> Response {
      Response(status: status, contentType: "application/json", headers: ["Cache-Control": "no-store"], body: GalleryAPI.json(value))
    }

    static func failure(_ failure: GalleryAPI.Failure) -> Response {
      Response(status: failure.status, contentType: "application/json", headers: failure.headers, body: failure.body)
    }
  }

  func respond(to route: GalleryAPI.Route, query: [String: String], ifNoneMatch: String?) async -> Response {
    do {
      switch route {
      case .info:
        return .json(
          GalleryAPI.Info(
            serverName: RemoteNetworkInfo.deviceName,
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"))
      case .projects:
        return .json(await projects())
      case .images(let projectID):
        let limit = try GalleryAPI.limit(query["limit"])
        let cursor = try query["cursor"].map { cursor throws(GalleryAPI.Failure) in try GalleryAPI.key(cursor: cursor) }
        let (_, index) = try await resolve(projectID)
        let page = GalleryAPI.page(index.entries, key: \.key, after: cursor, limit: limit)
        return .json(
          GalleryAPI.ImagePage(
            images: page.items.map { GalleryAPI.Image(item: $0.item, rating: index.ratings[$0.item.tensorId] ?? 0) },
            nextCursor: page.next.map(GalleryAPI.cursor), total: index.entries.count))
      case .image(let projectID, let imageID):
        let (_, index, item) = try await resolve(projectID, imageID)
        return .json(GalleryAPI.Image(item: item, rating: index.ratings[item.tensorId] ?? 0))
      case .thumbnail(let projectID, let imageID):
        let size = try GalleryAPI.thumbnailSize(query["size"])
        let (project, _, item) = try await resolve(projectID, imageID)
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
        let (project, _, item) = try await resolve(projectID, imageID)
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
              HistoryStore.exportImage(for: item, in: project).flatMap { try? HistoryStore.pngData($0, sidecar: item.sidecar, metadata: metadata) }
            }
          }
        }
        guard let data else { throw GalleryAPI.Failure.internalError }
        headers["Content-Disposition"] = GalleryAPI.contentDisposition(fileName: "\(project.name) \(item.id.logicalTime)-\(item.sidecar.seed).png")
        return Response(contentType: "image/png", headers: headers, body: data)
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
    if name == history.project.name, history.isLoaded { return Index(items: history.items, ratings: history.ratings) }
    guard let cached = indexes[name], cached.stamp == stamp else { return nil }
    return cached.index
  }

  /// The project an id names, open, and its images.
  private func resolve(_ projectID: String) async throws(GalleryAPI.Failure) -> (Project, Index) {
    guard let name = GalleryAPI.projectName(id: projectID, in: HistoryStore.scanProjectNames()), let project = open(name) else {
      throw .projectNotFound
    }
    return (project, await index(of: project))
  }

  private func resolve(_ projectID: String, _ imageID: String) async throws(GalleryAPI.Failure) -> (Project, Index, HistoryItem) {
    let (project, index) = try await resolve(projectID)
    guard let tensorId = GalleryAPI.tensorId(imageID: imageID), let item = index.item(tensorId: tensorId) else { throw .imageNotFound }
    return (project, index, item)
  }

  /// The current project's from History, which keeps it up to date; another's read once and kept
  /// until its file or -wal is written.
  private func index(of project: Project) async -> Index {
    if project === history.project, history.isLoaded {
      return Index(items: history.items, ratings: history.ratings)
    }
    let name = project.name
    let stamp = Self.lastWrite(of: project.url)
    let now = ContinuousClock.now
    if let cached = indexes[name], cached.stamp == stamp {
      indexes[name]?.lastUsed = now
      return cached.index
    }
    if let pending = loading[name], pending.stamp == stamp { return await pending.task.value }
    let task = Task { await project.read { Index(items: $0.items(), ratings: $0.ratings) } }
    loading[name] = (stamp, task)
    let index = await task.value
    if loading[name]?.task == task { loading[name] = nil }
    indexes[name] = (stamp, index, now)
    if indexes.count > Self.indexLimit, let oldest = indexes.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key {
      indexes[oldest] = nil
    }
    return index
  }

  private nonisolated static func lastWrite(of url: URL) -> Date {
    func modified(_ url: URL) -> Date {
      (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }
    return max(modified(url), modified(URL(fileURLWithPath: url.path + "-wal")))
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
