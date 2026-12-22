@testable import Atelier
import AVFoundation
@preconcurrency import Diffusion
import Foundation
@preconcurrency import NNC
import Synchronization
import Testing

/// The gallery's videos (`GalleryAPI.Route.video`, `GalleryService.video`): the route and its
/// headers, the encode queue (`GalleryVideoEncodes`: one at a time, four waiting, shared by
/// pollers, a failure told once), then a real project's clip encoded to HEVC while the app polls.
struct GalleryVideoTests {
  // MARK: - Rules

  @Test func routes() {
    let pid = GalleryAPI.projectID(name: "My Project")
    let video = GalleryAPI.Route.video(project: pid, image: "42")
    #expect(GalleryAPI.route(path: "/gallery/v1/projects/\(pid)/images/42/video") == video)
    #expect(GalleryAPI.route(path: "/gallery/v1/projects/\(pid)/images/42/video/") == video)
    #expect(GalleryAPI.route(path: "/gallery/v1/projects/\(pid)/images/42/video/x") == nil)
    #expect(GalleryAPI.route(path: "/gallery/v1/projects/\(pid)/video") == nil)
    #expect(GalleryAPI.route(path: "/gallery/v1/projects/\(pid)/images/42/videos") == nil)
    #expect(GalleryAPI.methods(for: video) == ["GET", "HEAD"], "other methods are 405 with Allow: GET, HEAD")
    #expect(GalleryAPI.accepts(bodyOf: 0, for: video))
    #expect(!GalleryAPI.accepts(bodyOf: 1, for: video), "a body is 413, as on every route but a rating")
  }

  @Test func headers() throws {
    #expect(GalleryAPI.videoETag(image: "42", imported: false, embedsSettings: true) == "\"v1-42-hevc1\"")
    #expect(GalleryAPI.videoETag(image: "42", imported: false, embedsSettings: false) == "\"v1-42-hevc0\"")
    #expect(GalleryAPI.videoETag(image: "42", imported: true, embedsSettings: true) == "\"v1-42-src\"")
    #expect(GalleryAPI.videoETag(image: "42", imported: true, embedsSettings: false) == "\"v1-42-src\"", "an imported video is sent as stored")
    #expect(GalleryAPI.videoContentType(fileExtension: "mp4") == "video/mp4")
    #expect(GalleryAPI.videoContentType(fileExtension: "MOV") == "video/quicktime")
    #expect(GalleryAPI.Failure.notAVideo.status == 404 && GalleryAPI.Failure.notAVideo.code == "not_a_video")
    let busy = GalleryAPI.Failure.videosBusy
    #expect(busy.status == 503 && busy.code == "busy" && busy.headers["Retry-After"] != nil)
    let failed = GalleryAPI.Failure.videoFailed("The clip has no frames.")
    #expect(failed.status == 500 && failed.code == "internal" && failed.message.contains("The clip has no frames."))

    func json(_ progress: Double?) throws -> [String: Any] {
      try #require(try JSONSerialization.jsonObject(with: GalleryAPI.json(GalleryAPI.Preparing(progress: progress))) as? [String: Any])
    }
    #expect(try json(0.25)["status"] as? String == "preparing")
    #expect(try json(0.25)["progress"] as? Double == 0.25)
    #expect(try json(1.0 / 3)["progress"] as? Double == 0.333)
    let unknown = try json(nil)
    #expect(unknown.keys.contains("progress") && unknown["progress"] is NSNull, "an unknown progress is null, not left out")
  }

  // MARK: - The encode queue

  /// One encode runs, in the order asked; up to four wait; a fifth waiting is refused. Asking for
  /// one already going joins it. A failure is told once, then the next ask starts again.
  @MainActor @Test func encodesQueueShareAndReportFailuresOnce() async throws {
    let encodes = GalleryVideoEncodes(maxRunning: 1, maxWaiting: 4)
    let started = Mutex<[String]>([])
    let gates = Gates()
    func work(_ key: String, fails: Bool = false) -> @MainActor (GalleryVideoEncodes.Progress) async throws -> Void {
      { progress in
        started.withLock { $0.append(key) }
        progress.set(0.5)
        await gates.wait(key)
        if fails { throw ClipVideoError.cantWrite }
      }
    }
    let a = try #require(encodes.start("a", work("a", fails: true)))
    #expect(encodes.start("a", work("a")) === a, "asking again joins the encode going")
    for key in ["b", "c", "d", "e"] { #expect(encodes.start(key, work(key)) != nil) }
    #expect(encodes.count == 5)
    #expect(encodes.start("f", work("f")) == nil, "a sixth is refused")
    try await waitUntil { started.withLock { $0 } == ["a"] }
    #expect(a.value == 0.5)
    #expect(encodes.progress(of: "b")?.value == 0, "waiting its turn")

    await gates.open("a")
    try await waitUntil { encodes.progress(of: "a") == nil }
    try await waitUntil { started.withLock { $0 } == ["a", "b"] }
    #expect(encodes.takeFailure(of: "a") == ClipVideoError.cantWrite.localizedDescription)
    #expect(encodes.takeFailure(of: "a") == nil, "told once")
    #expect(encodes.start("f", work("f")) != nil, "room again")
    #expect(encodes.start("a", work("a")) == nil, "full again")

    await gates.open("b")
    try await waitUntil { encodes.progress(of: "b") == nil }
    let again = try #require(encodes.start("a", work("a")))
    #expect(again !== a)
    for key in ["c", "d", "e", "f", "a"] { await gates.open(key) }
    try await waitUntil { encodes.count == 0 }
    #expect(started.withLock { $0 } == ["a", "b", "c", "d", "e", "f", "a"], "one at a time, in the order asked")
    #expect(encodes.takeFailure(of: "a") == nil)
  }

  // MARK: - A real project

  /// A current project in a temporary folder with `clips` short generated clips and a still.
  @MainActor private struct Fixture {
    var folder: URL
    var project: Project
    var history: HistoryStore
    var clips: [HistoryItem]
    var still: HistoryItem
    var videos: URL { folder.appending(path: "Clips", directoryHint: .isDirectory) }
    var projectID: String { GalleryAPI.projectID(name: project.name) }

    init(clips count: Int = 1, frames: Int = 4) async throws {
      folder = FileManager.default.temporaryDirectory.appending(path: "GalleryVideoTests-\(UUID().uuidString)")
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      project = Project(url: folder.appending(path: "Videos.sqlite3"))
      var made: [HistoryItem] = []
      var parent: Int64?
      for index in 0..<count {
        let clip = try await project.appendClip(
          frames: try Self.frames(frames), clip: Project.ClipContent(framesPerSecond: 24), model: "m", prompt: "clip \(index)",
          negativePrompt: "", seed: UInt32(index + 1), settings: [:], createdAt: Date(), duration: 0, after: parent)
        made.append(clip)
        parent = clip.clip?.frames.last
      }
      still = try await project.append(
        tensor: try Self.frames(1)[0], model: "m", prompt: "still", negativePrompt: "", seed: 9, settings: [:], createdAt: Date(), duration: 0, after: parent)
      let history = HistoryStore(project: project)
      await history.reload()
      clips = try made.map { try #require(history.item(tensorId: $0.tensorId)) }
      self.history = history
    }

    nonisolated static func frames(_ count: Int) throws -> [Tensor<FloatType>] {
      let picture = try CanvasRefineTests.pattern(width: 256, height: 160)
      return try (0..<count).map { _ in try #require(ImageTensor.tensor(from: picture)) }
    }

    func close() async {
      await project.close()
      try? FileManager.default.removeItem(at: folder)
    }

    func video(_ service: GalleryService, _ item: HistoryItem, ifNoneMatch: String? = nil) async -> GalleryService.Response {
      await service.respond(to: .video(project: projectID, image: GalleryAPI.imageID(item.tensorId)), query: [:], ifNoneMatch: ifNoneMatch)
    }

    /// The encode `HistoryStore` makes for the gallery, as `GalleryService` does by default.
    func encode(_ item: HistoryItem, progress: @escaping @Sendable (Double?) -> Void) async throws {
      let (_, write) = try history.startVideoFile(for: item, in: project, codec: .hevc, folder: videos, frames: nil, progress: { progress($0) })
      _ = try await write?.value
    }
  }

  /// Polls until the answer isn't 202, checking each 202's headers and body on the way.
  @MainActor private static func poll(_ request: () async -> GalleryService.Response) async throws -> (GalleryService.Response, polls: Int) {
    let deadline = ContinuousClock.now + .seconds(60)
    var polls = 0
    while true {
      let response = await request()
      guard response.status == 202 else { return (response, polls) }
      polls += 1
      #expect(response.headers["Retry-After"] == "1" && response.headers["Cache-Control"] == "no-store")
      let body = try #require(try JSONSerialization.jsonObject(with: response.body) as? [String: Any])
      #expect(body["status"] as? String == "preparing")
      if let progress = body["progress"] as? Double { #expect((0...1).contains(progress)) }
      try #require(ContinuousClock.now < deadline, "the encode finishes")
      try await Task.sleep(for: .milliseconds(20))
    }
  }

  /// The first ask starts the encode (202); once it's done the clip is the whole HEVC file, with
  /// its caching and download headers, 304 for its ETag. A still is `not_a_video`.
  @MainActor @Test func aClipIsPreparedThenSentWhole() async throws {
    let fixture = try await Fixture()
    let service = GalleryService(history: fixture.history, videoFolder: fixture.videos)
    let clip = try #require(fixture.clips.first)

    let first = await fixture.video(service, clip)
    #expect(first.status == 202)
    let (done, _) = try await Self.poll { await fixture.video(service, clip) }
    #expect(done.status == 200 && done.contentType == "video/mp4")
    let etag = GalleryAPI.videoETag(image: GalleryAPI.imageID(clip.tensorId), imported: false, embedsSettings: AppSettings.embedsSettings)
    #expect(done.headers["ETag"] == etag && done.headers["Cache-Control"] == GalleryAPI.immutable)
    #expect(done.headers["Content-Disposition"]?.hasPrefix("attachment; filename=\"Videos \(clip.id.logicalTime)-1.mp4\"") == true)

    let info = try #require(clip.clip)
    let url = try #require(HistoryStore.cachedVideoFile(of: info, tensorId: clip.tensorId, project: fixture.project.url, codec: .hevc, in: fixture.videos))
    #expect(try Data(contentsOf: url) == done.body, "the cached file, whole")
    let asset = AVURLAsset(url: url)
    let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
    let format = try #require(try await track.load(.formatDescriptions).first)
    #expect(CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_HEVC)
    #expect(try await asset.load(.isPlayable))
    #expect((await ClipVideo.settings(at: url) != nil) == AppSettings.embedsSettings, "carries its settings as Settings ▸ Images says")

    let again = await fixture.video(service, clip)
    #expect(again.status == 200 && again.body == done.body, "served from the cache, not encoded again")
    let notModified = await fixture.video(service, clip, ifNoneMatch: etag)
    #expect(notModified.status == 304 && notModified.body.isEmpty && notModified.headers["ETag"] == etag)

    // A file written while Settings said otherwise about embedding settings is encoded again.
    let embeds = AppSettings.embedsSettings
    if case .ready = await GalleryService.cachedVideo(at: url, project: fixture.project.url, embedsSettings: embeds) {} else { Issue.record("ready") }
    if case .stale = await GalleryService.cachedVideo(at: url, project: fixture.project.url, embedsSettings: !embeds) {} else { Issue.record("stale") }

    let still = await fixture.video(service, fixture.still)
    #expect(still.status == 404 && Self.code(still) == "not_a_video")
    let unknown = await service.respond(to: .video(project: fixture.projectID, image: "999999999"), query: [:], ifNoneMatch: nil)
    #expect(unknown.status == 404 && Self.code(unknown) == "image_not_found")
    let noProject = await service.respond(to: .video(project: GalleryAPI.projectID(name: "No such project \(UUID())"), image: "1"), query: [:], ifNoneMatch: nil)
    #expect(noProject.status == 404 && Self.code(noProject) == "project_not_found")
    await fixture.close()
  }

  /// Requests made while a clip is being encoded join that encode rather than start their own.
  @MainActor @Test func pollersShareOneEncode() async throws {
    let fixture = try await Fixture()
    let encodes = Mutex(0)
    let service = GalleryService(history: fixture.history, videoFolder: fixture.videos) { item, _, progress in
      encodes.withLock { $0 += 1 }
      try await fixture.encode(item, progress: progress)
    }
    let clip = try #require(fixture.clips.first)
    async let a = fixture.video(service, clip)
    async let b = fixture.video(service, clip)
    async let c = fixture.video(service, clip)
    let answers = await [a, b, c]
    #expect(answers.map(\.status) == [202, 202, 202])
    let (done, _) = try await Self.poll { await fixture.video(service, clip) }
    #expect(done.status == 200)
    #expect(encodes.withLock { $0 } == 1)
    await fixture.close()
  }

  /// A failed encode answers 500 once, with why; the next request encodes again.
  @MainActor @Test func aFailedEncodeIsToldOnceThenTriedAgain() async throws {
    let fixture = try await Fixture()
    let attempts = Mutex(0)
    let service = GalleryService(history: fixture.history, videoFolder: fixture.videos) { item, _, progress in
      let attempt = attempts.withLock { $0 += 1; return $0 }
      if attempt == 1 { throw ClipVideoError.cantWrite }
      try await fixture.encode(item, progress: progress)
    }
    let clip = try #require(fixture.clips.first)
    #expect(await fixture.video(service, clip).status == 202)
    let (failed, _) = try await Self.poll { await fixture.video(service, clip) }
    #expect(failed.status == 500 && Self.code(failed) == "internal")
    #expect(Self.message(failed)?.contains(ClipVideoError.cantWrite.localizedDescription) == true)
    #expect(failed.headers["Cache-Control"] == "no-store")

    #expect(await fixture.video(service, clip).status == 202, "asking again starts another encode")
    let (done, _) = try await Self.poll { await fixture.video(service, clip) }
    #expect(done.status == 200 && !done.body.isEmpty)
    #expect(attempts.withLock { $0 } == 2)
    await fixture.close()
  }

  /// With one encode running and four waiting, a sixth clip is refused (503 busy) until there's
  /// room; the 202s keep coming meanwhile, without waiting on the encodes.
  @MainActor @Test func aFullQueueIsBusy() async throws {
    let fixture = try await Fixture(clips: 6, frames: 2)
    let gates = Gates()
    let service = GalleryService(history: fixture.history, videoFolder: fixture.videos) { item, _, progress in
      await gates.wait(String(item.tensorId))
      try await fixture.encode(item, progress: progress)
    }
    for clip in fixture.clips.prefix(5) { #expect(await fixture.video(service, clip).status == 202) }
    let refused = await fixture.video(service, fixture.clips[5])
    #expect(refused.status == 503 && Self.code(refused) == "busy" && refused.headers["Retry-After"] != nil)
    #expect(await fixture.video(service, fixture.clips[0]).status == 202, "a clip being encoded still answers 202")

    for clip in fixture.clips.prefix(5) { await gates.open(String(clip.tensorId)) }
    let (first, _) = try await Self.poll { await fixture.video(service, fixture.clips[0]) }
    #expect(first.status == 200)
    await gates.open(String(fixture.clips[5].tensorId))
    let (last, _) = try await Self.poll { await fixture.video(service, fixture.clips[5]) }
    #expect(last.status == 200)
    await fixture.close()
  }

  // MARK: - Helpers

  @MainActor private static func code(_ response: GalleryService.Response) -> String? {
    ((try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any]).flatMap { $0["error"] as? [String: Any] }?["code"] as? String
  }

  @MainActor private static func message(_ response: GalleryService.Response) -> String? {
    ((try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any]).flatMap { $0["error"] as? [String: Any] }?["message"] as? String
  }

  @MainActor private func waitUntil(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while !condition() {
      try #require(ContinuousClock.now < deadline)
      try await Task.sleep(for: .milliseconds(5))
    }
  }
}

/// Named gates an encode waits at until the test opens them.
private actor Gates {
  private var open: Set<String> = []
  private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]

  func wait(_ name: String) async {
    if open.contains(name) { return }
    await withCheckedContinuation { waiters[name, default: []].append($0) }
  }

  func open(_ name: String) {
    open.insert(name)
    waiters.removeValue(forKey: name)?.forEach { $0.resume() }
  }
}
