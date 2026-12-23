@testable import Atelier
import AVFoundation
@preconcurrency import Diffusion
import Foundation
@preconcurrency import NNC
import Synchronization
import Testing

/// The gallery's videos (`GalleryAPI.Route.video`, `GalleryService.video`): the route and its
/// headers, the encode queue (`GalleryVideoEncodes`: one at a time, four waiting, shared by
/// pollers, a failure told once), then a project's clips through the service. Most encodes are a
/// stand-in writing a few bytes (with settings embedding off, so a file without metadata is a
/// good one); two are real HEVC, one the Mac's write the gallery joins and one written again
/// over a stale file, and an imported video comes from a small H.264 one.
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
  /// one already going joins it. A failure is told once, then the next ask starts again; one that
  /// came while a caller looked elsewhere is told by its `start`. Joining a write already going
  /// doesn't wait its turn, even when the queue is full.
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
    func progress(_ start: GalleryVideoEncodes.Start) -> GalleryVideoEncodes.Progress? {
      if case .preparing(let progress) = start { return progress }
      return nil
    }
    func isBusy(_ start: GalleryVideoEncodes.Start) -> Bool {
      if case .busy = start { return true }
      return false
    }
    let a = try #require(progress(encodes.start("a", work("a", fails: true))))
    #expect(progress(encodes.start("a", work("a"))) === a, "asking again joins the encode going")
    for key in ["b", "c", "d", "e"] { #expect(progress(encodes.start(key, work(key))) != nil) }
    #expect(encodes.count == 5)
    #expect(isBusy(encodes.start("f", work("f"))), "a sixth is refused")
    let joined = try #require(progress(encodes.start("j", waitsItsTurn: false, work("j"))), "joining a write doesn't wait its turn")
    #expect(joined.value == nil, "nor has progress of its own to tell")
    try await waitUntil { started.withLock { Set($0) } == ["a", "j"] }
    #expect(a.value == 0.5 && joined.value == 0.5)
    #expect(encodes.progress(of: "b")?.value == 0, "waiting its turn")
    await gates.open("j")
    try await waitUntil { encodes.progress(of: "j") == nil }

    await gates.open("a")
    try await waitUntil { encodes.progress(of: "a") == nil }
    try await waitUntil { started.withLock { $0 }.contains("b") }
    if case .failed(let reason) = encodes.start("a", work("a")) {
      #expect(reason == ClipVideoError.cantWrite.localizedDescription, "a failure that came while the caller looked at the cache")
    } else {
      Issue.record("the failure is told by start")
    }
    #expect(encodes.failureCount == 0 && encodes.takeFailure(of: "a") == nil, "told once")
    #expect(progress(encodes.start("f", work("f"))) != nil, "room again")
    #expect(isBusy(encodes.start("a", work("a"))), "full again")

    await gates.open("b")
    try await waitUntil { encodes.progress(of: "b") == nil }
    let again = try #require(progress(encodes.start("a", work("a"))))
    #expect(again !== a)
    for key in ["c", "d", "e", "f", "a"] { await gates.open(key) }
    try await waitUntil { encodes.count == 0 }
    #expect(started.withLock { $0 }.filter { $0 != "j" } == ["a", "b", "c", "d", "e", "f", "a"], "one at a time, in the order asked")
    #expect(encodes.takeFailure(of: "a") == nil)
  }

  // MARK: - A project

  /// A current project in a temporary folder with `clips` short generated clips and a still.
  @MainActor private struct Fixture {
    var folder: URL
    var project: Project
    var history: HistoryStore
    var clips: [HistoryItem]
    var still: HistoryItem
    var videos: URL { folder.appending(path: "Clips", directoryHint: .isDirectory) }
    var projectID: String { GalleryAPI.projectID(name: project.name) }

    init(clips count: Int = 1, frames: Int = 2) async throws {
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

    func url(of item: HistoryItem) throws -> URL {
      HistoryStore.clipVideoURL(of: try #require(item.clip), tensorId: item.tensorId, project: project.name, codec: .hevc, in: videos)
    }

    func video(_ service: GalleryService, _ item: HistoryItem, ifNoneMatch: String? = nil) async -> GalleryService.Response {
      await service.respond(to: .video(project: projectID, image: GalleryAPI.imageID(item.tensorId)), query: [:], ifNoneMatch: ifNoneMatch)
    }

    /// A service with settings embedding as `embeds` says, encoding with `encode` (the real one
    /// when nil).
    func service(embeds: Bool = false, encode: GalleryService.VideoEncoder? = nil) -> GalleryService {
      GalleryService(history: history, videoFolder: videos, embedsSettings: { embeds }, encodeVideo: encode)
    }

    /// A stand-in for an encode: a few bytes where the video goes, which pass for one written
    /// without settings.
    func fakeEncode(_ item: HistoryItem) throws {
      try FileManager.default.createDirectory(at: videos, withIntermediateDirectories: true)
      try Data("video \(item.tensorId)".utf8).write(to: try url(of: item))
    }
  }

  /// Polls until the answer isn't 202, checking each 202's headers and body on the way.
  @MainActor private static func poll(_ request: () async -> GalleryService.Response) async throws -> GalleryService.Response {
    let deadline = ContinuousClock.now + .seconds(60)
    while true {
      let response = await request()
      guard response.status == 202 else { return response }
      #expect(response.headers["Retry-After"] == "1" && response.headers["Cache-Control"] == "no-store")
      let body = try #require(try JSONSerialization.jsonObject(with: response.body) as? [String: Any])
      #expect(body["status"] as? String == "preparing")
      if let progress = body["progress"] as? Double { #expect((0...1).contains(progress)) }
      try #require(ContinuousClock.now < deadline, "the encode finishes")
      try await Task.sleep(for: .milliseconds(20))
    }
  }

  /// The first ask starts the encode (202); once it's done the clip is the whole file, with its
  /// caching and download headers, served from the cache after that, 304 for its ETag. A still is
  /// `not_a_video`.
  @MainActor @Test func aClipIsPreparedThenSentWhole() async throws {
    let fixture = try await Fixture()
    let encodes = Mutex(0)
    let service = fixture.service { item, _, encode, _ in
      encodes.withLock { $0 += 1 }
      #expect(!encode.replacing && !encode.embedsSettings)
      try fixture.fakeEncode(item)
    }
    let clip = try #require(fixture.clips.first)

    let first = await fixture.video(service, clip)
    #expect(first.status == 202)
    let done = try await Self.poll { await fixture.video(service, clip) }
    #expect(done.status == 200 && done.contentType == "video/mp4")
    let etag = GalleryAPI.videoETag(image: GalleryAPI.imageID(clip.tensorId), imported: false, embedsSettings: false)
    #expect(done.headers["ETag"] == etag && done.headers["Cache-Control"] == GalleryAPI.immutable)
    #expect(done.headers["Content-Disposition"]?.hasPrefix("attachment; filename=\"Videos \(clip.id.logicalTime)-1.mp4\"") == true)
    #expect(done.body == (try Data(contentsOf: try fixture.url(of: clip))), "the cached file, whole")

    let again = await fixture.video(service, clip)
    #expect(again.status == 200 && again.body == done.body)
    #expect(encodes.withLock { $0 } == 1, "served from the cache, not encoded again")
    let notModified = await fixture.video(service, clip, ifNoneMatch: etag)
    #expect(notModified.status == 304 && notModified.body.isEmpty && notModified.headers["ETag"] == etag)

    let still = await fixture.video(service, fixture.still)
    #expect(still.status == 404 && Self.code(still) == "not_a_video")
    let unknown = await service.respond(to: .video(project: fixture.projectID, image: "999999999"), query: [:], ifNoneMatch: nil)
    #expect(unknown.status == 404 && Self.code(unknown) == "image_not_found")
    let noProject = await service.respond(to: .video(project: GalleryAPI.projectID(name: "No such project \(UUID())"), image: "1"), query: [:], ifNoneMatch: nil)
    #expect(noProject.status == 404 && Self.code(noProject) == "project_not_found")
    await fixture.close()
  }

  /// A clip the Mac is writing in HEVC is joined at once (progress unknown), even with the queue
  /// full, and isn't encoded again. Once Settings ▸ Images says otherwise about embedding, the
  /// file is written again over the old one, which stays there meanwhile. Both real HEVC.
  @MainActor @Test func theMacsWriteIsJoinedAndAStaleFileWrittenAgain() async throws {
    let fixture = try await Fixture(clips: 6)
    let clip = fixture.clips[0]
    let url = try fixture.url(of: clip)
    let gates = Gates()
    let encoded = Mutex<[Int64]>([])
    let busy = fixture.service(embeds: true) { item, _, _, _ in
      encoded.withLock { $0.append(item.tensorId) }
      await gates.wait("queue")
      throw ClipVideoError.cantWrite
    }
    for other in fixture.clips.dropFirst().prefix(5) { #expect(await fixture.video(busy, other).status == 202) }

    let hold = DispatchSemaphore(value: 0)
    defer { hold.signal() }
    nonisolated(unsafe) let picture = try CanvasRefineTests.pattern(width: 256, height: 160)
    let (_, macWrite) = try fixture.history.startVideoFile(
      for: clip, in: fixture.project, codec: .hevc, folder: fixture.videos, embedsSettings: true,
      frames: { index in
        if index == 0 { hold.wait() }
        return picture
      })
    #expect(macWrite != nil)
    let joined = await fixture.video(busy, clip)
    #expect(joined.status == 202)
    let body = try #require(try JSONSerialization.jsonObject(with: joined.body) as? [String: Any])
    #expect(body["progress"] is NSNull, "a write it joined can't be followed")
    hold.signal()
    let done = try await Self.poll { await fixture.video(busy, clip) }
    #expect(done.status == 200 && done.headers["ETag"] == GalleryAPI.videoETag(image: GalleryAPI.imageID(clip.tensorId), imported: false, embedsSettings: true))
    #expect(!encoded.withLock { $0 }.contains(clip.tensorId), "the Mac's write, not one of its own")
    #expect(await ClipVideo.settings(at: url) != nil)
    try await Self.expectHEVC(url)

    // Settings embedding off now: the file with settings in it is stale.
    let service = fixture.service(embeds: false)
    let old = try FileHandle(forReadingFrom: url)
    let stale = await fixture.video(service, clip)
    #expect(stale.status == 202)
    #expect(FileManager.default.fileExists(atPath: url.path), "the old file stays until the new one replaces it")
    let rewritten = try await Self.poll { await fixture.video(service, clip) }
    #expect(rewritten.status == 200 && rewritten.headers["ETag"] == GalleryAPI.videoETag(image: GalleryAPI.imageID(clip.tensorId), imported: false, embedsSettings: false))
    #expect(await ClipVideo.settings(at: url) == nil && rewritten.body != done.body)
    #expect(try old.readToEnd() == done.body, "a reader of the old file still reads it whole after the rename")
    try old.close()
    try await Self.expectHEVC(url)

    await gates.open("queue")
    for other in fixture.clips.dropFirst().prefix(5) {
      #expect(try await Self.poll { await fixture.video(busy, other) }.status == 500)
    }
    await fixture.close()
  }

  /// Requests made while a clip is being encoded join that encode rather than start their own.
  @MainActor @Test func pollersShareOneEncode() async throws {
    let fixture = try await Fixture()
    let encodes = Mutex(0)
    let service = fixture.service { item, _, _, _ in
      encodes.withLock { $0 += 1 }
      try await Task.sleep(for: .milliseconds(50))
      try fixture.fakeEncode(item)
    }
    let clip = try #require(fixture.clips.first)
    async let a = fixture.video(service, clip)
    async let b = fixture.video(service, clip)
    async let c = fixture.video(service, clip)
    let answers = await [a, b, c]
    #expect(answers.map(\.status) == [202, 202, 202])
    let done = try await Self.poll { await fixture.video(service, clip) }
    #expect(done.status == 200)
    #expect(encodes.withLock { $0 } == 1)
    await fixture.close()
  }

  /// A failed encode answers 500 once, with why; the next request encodes again.
  @MainActor @Test func aFailedEncodeIsToldOnceThenTriedAgain() async throws {
    let fixture = try await Fixture()
    let attempts = Mutex(0)
    let service = fixture.service { item, _, _, _ in
      let attempt = attempts.withLock { $0 += 1; return $0 }
      if attempt == 1 { throw ClipVideoError.cantWrite }
      try fixture.fakeEncode(item)
    }
    let clip = try #require(fixture.clips.first)
    #expect(await fixture.video(service, clip).status == 202)
    let failed = try await Self.poll { await fixture.video(service, clip) }
    #expect(failed.status == 500 && Self.code(failed) == "internal")
    #expect(Self.message(failed)?.contains(ClipVideoError.cantWrite.localizedDescription) == true)
    #expect(failed.headers["Cache-Control"] == "no-store")

    #expect(await fixture.video(service, clip).status == 202, "asking again starts another encode")
    let done = try await Self.poll { await fixture.video(service, clip) }
    #expect(done.status == 200 && !done.body.isEmpty)
    #expect(attempts.withLock { $0 } == 2)
    await fixture.close()
  }

  /// With one encode running and four waiting, a sixth clip is refused (503 busy) until there's
  /// room; the 202s keep coming meanwhile, without waiting on the encodes.
  @MainActor @Test func aFullQueueIsBusy() async throws {
    let fixture = try await Fixture(clips: 6)
    let gates = Gates()
    let service = fixture.service { item, _, _, _ in
      await gates.wait(String(item.tensorId))
      try fixture.fakeEncode(item)
    }
    for clip in fixture.clips.prefix(5) { #expect(await fixture.video(service, clip).status == 202) }
    let refused = await fixture.video(service, fixture.clips[5])
    #expect(refused.status == 503 && Self.code(refused) == "busy" && refused.headers["Retry-After"] != nil)
    #expect(await fixture.video(service, fixture.clips[0]).status == 202, "a clip being encoded still answers 202")

    for clip in fixture.clips.prefix(5) { await gates.open(String(clip.tensorId)) }
    #expect(try await Self.poll { await fixture.video(service, fixture.clips[0]) }.status == 200)
    await gates.open(String(fixture.clips[5].tensorId))
    #expect(try await Self.poll { await fixture.video(service, fixture.clips[5]) }.status == 200)
    await fixture.close()
  }

  /// An imported video is its own file, as stored: read as it's sent, typed by its extension,
  /// never encoded. Once its file is gone it's a 500.
  @MainActor @Test func importedVideosAreSentAsStored() async throws {
    let fixture = try await Fixture()
    let source = fixture.folder.appending(path: "Holiday.mov")
    let picture = try CanvasRefineTests.pattern(width: 64, height: 64)
    try await ClipVideo.write(
      to: fixture.folder.appending(path: "source.mp4"), count: 2, frame: { _ in picture }, framesPerSecond: 24, audio: nil, audioSampleRate: 0,
      codec: .h264, metadata: nil)
    try FileManager.default.moveItem(at: fixture.folder.appending(path: "source.mp4"), to: source)
    let imported = try await fixture.history.importVideo(source, name: "Holiday")
    let item = try #require(fixture.history.item(tensorId: imported.tensorId))
    let service = fixture.service(embeds: true) { _, _, _, _ in Issue.record("an imported video isn't encoded") }

    let sent = await fixture.video(service, item)
    #expect(sent.status == 200 && sent.contentType == "video/quicktime")
    #expect(sent.headers["ETag"] == GalleryAPI.videoETag(image: GalleryAPI.imageID(item.tensorId), imported: true, embedsSettings: true))
    #expect(sent.headers["Content-Disposition"]?.contains(".mov\"") == true)
    let file = try #require(sent.file)
    #expect(file.length == (try Data(contentsOf: source)).count)
    #expect(try file.handle.readToEnd() == (try Data(contentsOf: source)), "the file as stored")

    let media = try #require(fixture.history.mediaURL(of: item))
    try FileManager.default.removeItem(at: media)
    let missing = await fixture.video(service, item)
    #expect(missing.status == 500 && Self.code(missing) == "internal")
    await fixture.close()
  }

  // MARK: - Helpers

  private static func expectHEVC(_ url: URL) async throws {
    let asset = AVURLAsset(url: url)
    let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
    let format = try #require(try await track.load(.formatDescriptions).first)
    #expect(CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_HEVC)
    #expect(try await asset.load(.isPlayable))
  }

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
