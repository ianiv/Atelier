@testable import Atelier
import CoreGraphics
@preconcurrency import Diffusion
import Foundation
@preconcurrency import NNC
import Testing

/// The full-size copies kept of moodboard pictures (`FullPicture`): which pictures get one, that
/// it's the picture's own pixels, how one is checked when it's read back from the board's folder, a
/// queue or a project, and that a project keeps each once, for as long as a step names it.
@Suite(.tags(.smoke))
struct FullPictureTests {
  private static let large = (width: 1800, height: 1200)

  private static func picture(_ seed: Int = 0) throws -> CGImage {
    try CanvasRefineTests.pattern(width: large.width + seed, height: large.height)
  }

  private static func transparent(width: Int, height: Int) throws -> CGImage {
    let context = try #require(
      CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
    return try #require(context.makeImage())
  }

  @Test func onlyPicturesTheBoardLosesSomethingOfGetOne() async throws {
    let image = try Self.picture()
    let full = try #require(FullPicture(image))
    let stored = try #require(await full.stored())
    #expect(full.isDone && full.record == stored.record && full.ready?.record == stored.record)
    #expect(stored.record.width == 1800 && stored.record.height == 1200)
    let decoded = try #require(FullPicture.image(stored))
    #expect(try #require(Snapback.rgb8(decoded)).rgb == #require(Snapback.rgb8(image)).rgb, "the picture's own pixels")

    #expect(try await FullPicture(CanvasRefineTests.pattern(width: 64, height: 64))?.stored() == nil, "small and opaque")
    let clear = try #require(await FullPicture(Self.transparent(width: 64, height: 64))?.stored())
    let copy = try #require(FullPicture.image(clear))
    #expect(try #require(Snapback.rgb8(copy)).isOpaque == false)

    // From the file it came in, the same picture.
    let png = try #require(ImageTensor.png(image))
    #expect(await FullPicture(source: png)?.stored()?.record == stored.record)
    #expect(await FullPicture(image, source: png)?.stored()?.record == stored.record)
    #expect(try FullPicture(source: #require(ImageTensor.png(smallOpaque()))) == nil)
    #expect(FullPicture(source: Data("not an image".utf8)) == nil)
  }

  private func smallOpaque() throws -> CGImage {
    try #require(Snapback.cgImage(rgb: [UInt8](repeating: 9, count: 32 * 32 * 3), width: 32, height: 32))
  }

  @Test func whatsReadBackIsChecked() async throws {
    let stored = try #require(await FullPicture(Self.picture())?.stored())
    let record = stored.record
    #expect(FullPicture.validated(stored.png, record) != nil)
    var other = record
    other.width = 1700
    #expect(FullPicture.validated(stored.png, other) == nil, "another size")
    other = record
    other.digest = String(repeating: "0", count: 64)
    #expect(FullPicture.validated(stored.png, other) == nil, "another picture")
    #expect(FullPicture.validated(Data("x".utf8), record) == nil)

    let decoder = JSONDecoder()
    #expect(try decoder.decode(FullPicture.Record.self, from: JSONEncoder().encode(record)) == record)
    for bad in ["{}", "7", #"{"digest":7,"width":10,"height":10}"#, #"{"digest":"../../x","width":10,"height":10}"#] {
      #expect(try decoder.decode(FullPicture.Record.self, from: Data(bad.utf8)).validated == nil, "\(bad)")
    }
    for size in [(0, 10), (10, FullPicture.maxSide + 1), (-4, 4)] {
      #expect(FullPicture.Record(digest: record.digest, width: size.0, height: size.1).validated == nil)
    }
  }

  @Test func pastedPicturesKeepTheirFullSize() async throws {
    let item = try ClipboardItem(types: [.png], data: #require(ImageTensor.png(Self.picture())))
    let batch = await PastedMedia.load([item], takesAudio: false)
    guard case .image(let pasted)? = batch.media.first else {
      Issue.record("the picture should paste")
      return
    }
    #expect(pasted.width == 1536 && pasted.height == 1024)
    let stored = try #require(await pasted.full?.stored())
    #expect(stored.record.width == 1800 && stored.record.height == 1200)
  }

  /// The board's folder: the index names a full-size copy once it's written, the item comes back
  /// with it, and it goes at a launch only when no entry names it.
  @Test func theBoardKeepsThem() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "FullPictureTests-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    let item = try Moodboard.item(Self.picture())
    #expect(item.image.width == 1536)
    let stored = try #require(await item.full?.stored())
    let writer = MoodboardWriter(folder: folder)
    func index() throws -> [MoodboardIndexEntry] {
      try JSONDecoder().decode([MoodboardIndexEntry].self, from: Data(contentsOf: folder.appending(path: "index.json")))
    }
    writer.save([item])
    #expect(writer.flush(timeout: 10))
    let entry = try #require(try index().first)
    let file = folder.appending(path: stored.record.fileName)
    #expect(entry.full == stored.record && FileManager.default.fileExists(atPath: file.path))

    let back = try #require(Moodboard.item(for: entry, in: folder))
    #expect(back.full?.record == stored.record, "known before it's read")
    #expect(await back.full?.stored()?.png == stored.png)

    // Off the board, it stays for undo; at the next launch nothing names it.
    writer.save([])
    #expect(writer.flush(timeout: 10))
    #expect(FileManager.default.fileExists(atPath: file.path))
    try Data().write(to: folder.appending(path: "full-notes.png"))
    await Moodboard.removeOrphans(in: folder, keeping: [], full: [stored.record.digest])
    #expect(FileManager.default.fileExists(atPath: file.path))
    await Moodboard.removeOrphans(in: folder, keeping: [])
    #expect(!FileManager.default.fileExists(atPath: file.path))
    #expect(FileManager.default.fileExists(atPath: folder.appending(path: "full-notes.png").path), "not one of its own")

    // Its file gone or its record damaged, the entry is still a picture.
    #expect(Moodboard.item(for: entry, in: folder) == nil, "its own picture went with the board")
    try #require(ImageTensor.png(item.image)).write(to: folder.appending(path: "\(entry.id).png"))
    let bare = try #require(Moodboard.item(for: entry, in: folder))
    #expect(bare.full == nil && bare.image.width == 1536)
    let damaged = try JSONDecoder().decode(
      [MoodboardIndexEntry].self, from: Data(#"[{"id":"\#(entry.id)","weight":1,"full":{"digest":4}}]"#.utf8))
    #expect(try Moodboard.item(for: #require(damaged.first), in: folder)?.full == nil)
  }

  /// One a write finds still being made is left for the next save, which names it.
  @Test func anUnfinishedCopyWaitsForTheNextSave() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "FullPictureTests-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    let stored = try #require(await FullPicture(Self.picture())?.stored())
    let (gate, open) = AsyncStream.makeStream(of: Void.self)
    let making = FullPicture(nil) {
      for await _ in gate {}
      return stored
    }
    let item = MoodboardItem(image: smallImage(), full: making)
    let writer = MoodboardWriter(folder: folder)
    func index() throws -> MoodboardIndexEntry? {
      try JSONDecoder().decode([MoodboardIndexEntry].self, from: Data(contentsOf: folder.appending(path: "index.json"))).first
    }
    writer.save([item])
    #expect(writer.flush(timeout: 10))
    #expect(try index()?.id == item.id && index()?.full == nil)
    open.finish()
    _ = await making.stored()
    writer.save([item])
    #expect(writer.flush(timeout: 10))
    #expect(try index()?.full == stored.record)
  }

  private static func request(_ model: String) async throws -> GenerationEngine.Request {
    let configuration = try await RemoteBackend.blankConfiguration(for: model)
    return GenerationEngine.Request(model: model, prompt: "p", negativePrompt: "", seed: 1, configuration: configuration)
  }

  /// A step keeps only the copy of the picture it's compared with, and only when it is.
  @Test func whichCopyAStepKeeps() async throws {
    let full = try #require(await FullPicture(Self.picture())?.stored())
    var request = try await Self.request(KeepUnchangedPixelsTests.model(.flux2_4b, .kontext))
    request.moodboard = [0, 0.5, 1].map { GenerationEngine.Reference(image: smallImage(), weight: $0, full: FullPicture(full)) }
    func kept(_ request: GenerationEngine.Request) -> [Int] {
      request.moodboard.indices.filter { Snapback.fullPicture(of: request, at: $0) != nil }
    }
    #expect(kept(request) == [1])
    var edit = request
    edit.canvas = smallImage()
    #expect(kept(edit) == [], "compared with its canvas")
    edit.snapback = Snapback.Job(project: "P", sourceTensorId: 1, originalTensorId: nil, options: .init())
    #expect(kept(edit) == [1], "a result carries its original")
    var other = request
    other.model = KeepUnchangedPixelsTests.model(.sdxlBase)
    #expect(kept(other) == [])
  }

  @Test func queuedJobsKeepThem() async throws {
    let full = try #require(await FullPicture(Self.picture())?.stored())
    var request = try await Self.request(KeepUnchangedPixelsTests.model(.flux2_4b, .kontext))
    request.moodboard = [0, 1].map { GenerationEngine.Reference(image: smallImage(), weight: $0, full: FullPicture(full)) }
    let folder = FileManager.default.temporaryDirectory.appending(path: "FullPictureTests-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }

    let queue = await JobQueue()
    await queue.append([request, request], currentTensorId: nil, project: "A")
    await SavedQueue.save(queue.waiting, in: folder)
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix("full-") } == [full.record.fileName])
    let saved = SavedQueue.load(from: folder, projectExists: { _ in true })
    #expect(saved.count == 2 && !FileManager.default.fileExists(atPath: folder.path))
    for job in saved {
      let restored = job.request(configuration: request.configuration)
      #expect(restored.moodboard.map(\.weight) == [0, 1] && restored.moodboard[0].full == nil)
      #expect(await restored.moodboard[1].full?.stored()?.png == full.png, "read after its folder went")
    }

    // A job at a server.
    let jobs = RemoteClientJobs(folder: folder)
    let id = UUID()
    await jobs.add(request, job: id, server: UUID(), project: "A")
    let record = try #require(jobs.all().first)
    #expect(record.fullPicture == full.record)
    let moodboard = jobs.moodboard(of: record)
    #expect(moodboard.count == 2 && moodboard[0].full == nil)
    #expect(await moodboard[1].full?.stored()?.png == full.png)
    jobs.remove(id)
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
  }

  // MARK: - Projects

  private static func withProject(_ body: (Project) async throws -> Void) async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "FullPictureTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try await body(Project(url: folder.appending(path: "Full.sqlite3")))
  }

  private static func tensor(_ side: Int = 8) throws -> Tensor<FloatType> {
    try #require(ImageTensor.tensor(from: CanvasRefineTests.pattern(width: side, height: 8)))
  }

  private static func run(_ project: Project, _ pictures: [(weight: Float, full: FullPicture.Stored?)], after parent: Int64?) async throws -> HistoryItem {
    try await project.append(
      tensor: tensor(), model: "m", prompt: "", negativePrompt: "", seed: 1, settings: [:], createdAt: Date(), duration: 1,
      moodboard: pictures.map { try Project.MoodboardTensor(tensor: tensor(12), weight: $0.weight, full: $0.full) }, after: parent)
  }

  private static func entry(_ project: Project, _ full: FullPicture.Stored?, after parent: Int64?) async throws -> Project.AppendedEntry {
    try await project.appendEntry(
      reason: HistoryItem.EntryReason.moodboard.reason, keyed: true, canvas: .empty, mask: nil,
      moodboard: [
        Project.EntryMood(shuffleId: nil, tensor: tensor(9), weight: 0), Project.EntryMood(shuffleId: nil, tensor: tensor(10), weight: 1, full: full),
      ],
      thumbnail: nil, model: "m", prompt: "", negativePrompt: "", seed: 0, settings: [:], createdAt: Date(), after: parent)
  }

  private static func kept(_ project: Project) async -> [String] {
    await project.read { $0.storedTensorNames() }.filter { $0.hasPrefix("moodboard_full_") }
  }

  /// Steps and entries with the same picture share one tensor, which goes with the last of them; a
  /// step finds its own wherever a fork has moved it.
  @Test func aProjectKeepsEachOnce() async throws {
    let a = try #require(await FullPicture(Self.picture())?.stored()), b = try #require(await FullPicture(Self.picture(8))?.stored())
    let nameA = ProjectMapping.FullPictureRecord.tensorName(a.record), nameB = ProjectMapping.FullPictureRecord.tensorName(b.record)
    try await Self.withProject { project in
      let entry = try await Self.entry(project, a, after: nil)
      var runs: [HistoryItem] = []
      for _ in 0..<5 { runs.append(try await Self.run(project, [(0, nil), (1, a)], after: entry.key)) }
      let other = try await Self.run(project, [(1, b)], after: entry.key)
      let plain = try await Self.run(project, [(1, nil)], after: entry.key)
      #expect(await Self.kept(project) == [nameA, nameB].sorted())

      let board = try #require(await project.read { $0.moodboard(at: entry.id, key: entry.key) })
      #expect(board.fullPictures == [entry.shuffleIds[1]: a.record])
      for run in runs {
        let found = await project.read { $0.firstReference(at: StepID(lineage: 99, logicalTime: 99), key: run.tensorId) }
        #expect(found?.full?.png == a.png && found?.image.width == 12)
        let sizes = await project.read { $0.referenceSizes(at: StepID(lineage: 99, logicalTime: 99), key: run.tensorId, image: run.tensorId) }
        #expect(sizes.map { [$0.given.width, $0.given.height, $0.image.width, $0.image.height] } == [12, 8, 8, 8], "as the model got it")
      }
      #expect(await project.read { $0.firstReference(at: other.id, key: other.tensorId) }?.full?.png == b.png)
      let bare = await project.read { $0.firstReference(at: plain.id, key: plain.tensorId) }
      #expect(bare != nil && bare?.full == nil)

      try await project.delete(tensorId: entry.key)
      for run in runs.dropLast() {
        try await project.delete(tensorId: run.tensorId)
        #expect(await Self.kept(project).contains(nameA))
      }
      let last = try #require(runs.last)
      #expect(await project.read { $0.firstReference(at: last.id, key: last.tensorId) }?.full?.png == a.png)
      try await project.delete(tensorId: last.tensorId)
      #expect(await Self.kept(project) == [nameB])
      try await project.delete(tensorId: other.tensorId)
      #expect(await Self.kept(project).isEmpty)
    }
  }

  /// The last step naming a picture going while another with it is being saved leaves the saved one
  /// its copy, and nothing behind once that goes too.
  @Test func aDeleteDuringASaveKeepsIt() async throws {
    let full = try #require(await FullPicture(Self.picture())?.stored())
    try await Self.withProject { project in
      let base = try await Self.run(project, [], after: nil)
      var step = try await Self.run(project, [(1, full)], after: base.tensorId)
      for round in 0..<12 {
        let going = step.tensorId
        async let deleted = project.delete(tensorId: going)
        if round.isMultiple(of: 3) {
          async let entry = Self.entry(project, full, after: base.tensorId)
          let key = try await entry.key
          _ = try await deleted
          #expect(await project.read { $0.fullPicture(full.record) } != nil, "round \(round)")
          step = try await Self.run(project, [(1, full)], after: base.tensorId)
          try await project.delete(tensorId: key)
        } else {
          async let saved = Self.run(project, [(1, full)], after: base.tensorId)
          step = try await saved
          _ = try await deleted
        }
        let id = step.id, key = step.tensorId
        #expect(await project.read { $0.firstReference(at: id, key: key) }?.full != nil, "round \(round)")
      }
      try await project.delete(tensorId: step.tensorId)
      #expect(await Self.kept(project).isEmpty)
    }
  }

  /// What a step's profile keeps, and what one from a damaged file does.
  @Test func recordsAreChecked() {
    let digest = String(repeating: "ab", count: 32)
    let record = ProjectMapping.FullPictureRecord(index: 1, picture: .init(digest: digest, width: 6000, height: 4000))
    let profile = ProjectMapping.Profile(duration: 1, inputTensorId: nil, parentTensorId: nil, moodboardFull: [record])
    #expect(ProjectMapping.Profile(profile.bytes)?.moodboardFull == [record])
    func read(_ list: String) -> ProjectMapping.Profile? {
      ProjectMapping.Profile([UInt8](#"{"duration":2,"parent_tensor_id":5,"moodboard_full":\#(list)}"#.utf8))
    }
    let good = #"{"index":0,"digest":"\#(digest)","width":10,"height":20}"#
    for bad in [
      "7", "[7]", #"[{"index":0}]"#, #"[{"index":-1,"digest":"\#(digest)","width":10,"height":20}]"#,
      #"[{"index":0,"digest":"x","width":10,"height":20}]"#, #"[{"index":0,"digest":"\#(digest)","width":10,"height":2000000}]"#,
    ] {
      let profile = read(bad)
      #expect(profile?.parentTensorId == 5 && profile?.moodboardFull == nil, "\(bad)")
    }
    let most = ProjectMapping.FullPictureRecord.maximumCount
    #expect(read(#"[{"index":\#(most),"digest":"\#(digest)","width":10,"height":20}]"#)?.moodboardFull == nil)
    #expect(read("[7,\(good),\(good)]")?.moodboardFull?.count == 1)
  }

  @Test func namedOnesAreNotRemoved() {
    let digest = String(repeating: "0f", count: 32)
    let name = "moodboard_full_\(digest)"
    #expect(Project.isSharedBoardName(name) && Project.isSharedBoardName("audio_4100000000"))
    #expect(!Project.isSharedBoardName("moodboard_full_x") && !Project.isSharedBoardName("shuffle_1600000001"))
    #expect(Project.removable([name, "shuffle_1600000001"], named: [name]) == ["shuffle_1600000001"])
    #expect(Project.removable([name], named: []) == [name])
  }

  // MARK: - Comparing with it

  /// The full-size copy is what an image is compared with, however small the board's own is.
  @Test func theFullSizeCopyIsCompared() async throws {
    let picture = try Self.picture()
    let small = ImageLoader.fitted(picture, maxSide: Moodboard.maxSide)
    let full = try #require(await FullPicture(picture)?.stored())
    let same = try await Snapback.reference(small, full: full, width: 1800, height: 1200)
    #expect(try #require(Snapback.rgb8(same)).rgb == #require(Snapback.rgb8(picture)).rgb)

    let hint = "If your picture is larger, add it to the moodboard again, which keeps it at full size, and generate again."
    await #expect {
      try await Snapback.reference(small, full: nil, width: 1800, height: 1200)
    } throws: {
      $0.localizedDescription == "The moodboard picture is 1536×1024, smaller than this image (1800×1200). \(hint)"
    }
    await #expect {
      try await Snapback.reference(small, full: full, width: 3600, height: 2400)
    } throws: {
      $0.localizedDescription == "The moodboard picture is 1800×1200, smaller than this image (3600×2400)."
    }
    let clear = try Self.transparent(width: 64, height: 64)
    let clearFull = try #require(await FullPicture(clear)?.stored())
    await #expect(throws: Snapback.Failure.transparentReference) {
      try await Snapback.reference(smallImage(), full: clearFull, width: 64, height: 64)
    }
  }
}
