@testable import Atelier
import Foundation
import Synchronization
import Testing

/// The files compiled Metal pipelines are kept in (`PipelineArchiveFolder`): what they're keyed by,
/// how many are kept, and that a damaged one never reaches Metal; and when `CompiledPipelines` saves,
/// with a stand-in for ccv, which needs a GPU to read and write pipelines.
@Suite(.tags(.smoke)) struct CompiledPipelinesTests {
  private let folder: PipelineArchiveFolder

  init() {
    folder = PipelineArchiveFolder(
      root: FileManager.default.temporaryDirectory.appending(path: "CompiledPipelinesTests-\(UUID().uuidString)", directoryHint: .isDirectory),
      key: PipelineArchiveFolder.key(system: "26C62", gpu: "applegpu_g17s"))
  }

  private func remove() { try? FileManager.default.removeItem(at: folder.root) }

  /// Commits an archive holding `text`, dated `age` seconds ago.
  @discardableResult private func add(_ text: String, age: TimeInterval = 0) throws -> URL {
    #expect(folder.makeWritable())
    let part = folder.newPart()
    try Data(text.utf8).write(to: part)
    let file = try #require(folder.commit(part))
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -age)], ofItemAtPath: file.path)
    return file
  }

  private func names(_ files: [URL]) -> [String] { files.map(\.lastPathComponent) }

  @Test func keyNamesTheSystemTheGPUAndTheVersion() {
    let key = PipelineArchiveFolder.key(system: "26C62", gpu: "applegpu_g17s", version: 1)
    #expect(key == "26C62-applegpu_g17s-v1")
    #expect(key != PipelineArchiveFolder.key(system: "26D10", gpu: "applegpu_g17s", version: 1))
    #expect(key != PipelineArchiveFolder.key(system: "26C62", gpu: "applegpu_g16s", version: 1))
    #expect(key != PipelineArchiveFolder.key(system: "26C62", gpu: "applegpu_g17s", version: 2))
    // Always one folder name.
    #expect(PipelineArchiveFolder.key(system: "a/../b", gpu: "x-y z", version: 1) == "a_.._b-x_y_z-v1")
  }

  @Test func committedArchivesComeNewestFirst() throws {
    defer { remove() }
    #expect(folder.archives().isEmpty)
    let old = try add("old", age: 20)
    let new = try add("new", age: 10)
    #expect(names(folder.archives()) == names([new, old]))
    // Nothing is left of the parts they were written to.
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.folder.path).count == 2)
  }

  @Test func sameContentIsKeptOnce() throws {
    defer { remove() }
    try add("same")
    try add("same")
    #expect(folder.archives().count == 1)
  }

  @Test func damagedArchivesAreDeletedNotUsed() throws {
    defer { remove() }
    let good = try add("a good archive", age: 40)
    let truncated = try add("an archive cut short", age: 30)
    try Data("an archive".utf8).write(to: truncated)
    let emptied = try add("an archive with nothing left", age: 20)
    try Data().write(to: emptied)
    let garbage = folder.folder.appending(path: "garbage").appendingPathExtension(PipelineArchiveFolder.fileExtension)
    try Data((0..<4096).map { _ in UInt8.random(in: 0...255) }).write(to: garbage)
    #expect(names(folder.archives()) == names([good]))
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.folder.path) == names([good]))
  }

  @Test func aPartThatWasNeverWrittenCommitsNothing() {
    defer { remove() }
    #expect(folder.makeWritable())
    let part = folder.newPart()
    #expect(folder.commit(part) == nil)
    #expect(folder.archives().isEmpty)
  }

  @Test func theOldestGoOverTheLimitButNeverTheNewest() throws {
    defer { remove() }
    var folder = folder
    folder.byteLimit = 10
    try add("1234", age: 30)
    let second = try add("5678", age: 20)
    let third = try add("90ab", age: 10)
    folder.prune()
    #expect(names(folder.archives()) == names([third, second]))
    folder.byteLimit = 1
    folder.prune()
    #expect(names(folder.archives()) == names([third]))
  }

  @Test func otherSystemsArchivesGoAndNothingElseDoes() throws {
    defer { remove() }
    let kept = try add("kept")
    let manager = FileManager.default
    let outdated = folder.root.appending(path: "25A1-applegpu_g17s-v1", directoryHint: .isDirectory)
    try manager.createDirectory(at: outdated, withIntermediateDirectories: true)
    try Data("old".utf8).write(to: outdated.appending(path: "a.\(PipelineArchiveFolder.fileExtension)"))
    let mixed = folder.root.appending(path: "25A2-applegpu_g17s-v1", directoryHint: .isDirectory)
    try manager.createDirectory(at: mixed, withIntermediateDirectories: true)
    let someoneElses = mixed.appending(path: "notes.txt")
    try Data("mine".utf8).write(to: someoneElses)
    let other = folder.root.appending(path: "Clips", directoryHint: .isDirectory)
    try manager.createDirectory(at: other, withIntermediateDirectories: true)
    let clip = other.appending(path: "a.\(PipelineArchiveFolder.fileExtension)")
    try Data("clip".utf8).write(to: clip)

    folder.removeOutdated()
    #expect(names(folder.archives()) == names([kept]))
    #expect(!manager.fileExists(atPath: outdated.path))
    #expect(manager.fileExists(atPath: someoneElses.path))
    #expect(manager.fileExists(atPath: clip.path))
  }

  @Test func partsAreSweptOnceNobodyIsWritingThem() throws {
    defer { remove() }
    #expect(folder.makeWritable())
    let part = folder.newPart()
    try Data("being written by another copy".utf8).write(to: part)
    folder.removeOutdated()
    #expect(FileManager.default.fileExists(atPath: part.path))
    folder.removeOutdated(now: Date(timeIntervalSinceNow: PipelineArchiveFolder.partLifetime + 60))
    #expect(!FileManager.default.fileExists(atPath: part.path))
  }

  // MARK: When they're saved

  /// Stands in for ccv: "compiles" pipelines, and writes a file holding how many it collected.
  private final class FakeArchiver: Sendable {
    struct State {
      var compiled = 0
      var unsaved = 0
      var part: URL?
      var opened: [URL] = []
      var writes = 0
    }

    let state = Mutex(State())

    func compile(_ count: Int) {
      state.withLock {
        $0.compiled += count
        $0.unsaved += count
      }
    }

    var writes: Int { state.withLock { $0.writes } }
    var opened: [URL] { state.withLock { $0.opened } }

    var archiver: CompiledPipelines.Archiver {
      .init(
        use: { archives, part in
          self.state.withLock {
            $0.opened = archives
            $0.part = part
          }
        },
        counts: { self.state.withLock { (read: 0, compiled: $0.compiled) } },
        write: {
          self.state.withLock { state in
            state.writes += 1
            guard let part = state.part, (try? Data("\(state.unsaved) of \(state.compiled)".utf8).write(to: part)) != nil else { return nil }
            defer { state.unsaved = 0 }
            return state.unsaved
          }
        })
    }
  }

  private func texts() throws -> [String] {
    try folder.archives().map { try String(contentsOf: $0, encoding: .utf8) }
  }

  @Test func savesOnlyWhenThereAreEnoughNewPipelines() async throws {
    defer { remove() }
    let ccv = FakeArchiver()
    let pipelines = CompiledPipelines(folder: folder, archiver: ccv.archiver)
    await pipelines.open()
    ccv.compile(CompiledPipelines.minimumToSave - 1)
    pipelines.saveBeforeQuitting()
    #expect(ccv.writes == 0)
    #expect(folder.archives().isEmpty)
    // They count towards the next save.
    ccv.compile(1)
    pipelines.saveBeforeQuitting()
    #expect(try texts() == ["16 of 16"])
    #expect(ccv.opened == folder.archives(verified: false))
    // Counted from the last save, not from launch.
    ccv.compile(CompiledPipelines.minimumToSave - 1)
    pipelines.saveBeforeQuitting()
    #expect(ccv.writes == 1)
  }

  @Test func savesAgainAfterTheFolderIsDeleted() async throws {
    defer { remove() }
    let ccv = FakeArchiver()
    let pipelines = CompiledPipelines(folder: folder, archiver: ccv.archiver)
    await pipelines.open()
    ccv.compile(20)
    pipelines.saveBeforeQuitting()
    #expect(try texts() == ["20 of 20"])
    try FileManager.default.removeItem(at: folder.root)
    ccv.compile(20)
    pipelines.saveBeforeQuitting()
    #expect(try texts() == ["20 of 40"])
  }

  @Test func whatCouldNotBeSavedIsSavedNextTime() async throws {
    let manager = FileManager.default
    defer {
      try? manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.folder.path)
      remove()
    }
    let ccv = FakeArchiver()
    let pipelines = CompiledPipelines(folder: folder, archiver: ccv.archiver)
    await pipelines.open()
    #expect(folder.makeWritable())
    try manager.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.folder.path)
    ccv.compile(20)
    pipelines.saveBeforeQuitting()
    #expect(folder.archives().isEmpty)
    try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.folder.path)
    // Nothing new has to be compiled for it.
    pipelines.saveBeforeQuitting()
    #expect(try texts() == ["20 of 20"])
  }

  @Test func aRunsOwnFolderGoesAtQuitEvenIfNothingRan() {
    defer { remove() }
    var folder = folder
    folder.isDiscardedAtQuit = true
    #expect(folder.makeWritable())
    CompiledPipelines(folder: folder, archiver: FakeArchiver().archiver).saveBeforeQuitting()
    #expect(!FileManager.default.fileExists(atPath: folder.root.path))
  }

  // MARK: A scripted run's folder

  @Test func pipelineCacheTakesATemporaryFolderOrOff() throws {
    typealias Argument = CompiledPipelines.FolderArgument
    #expect(Argument(["Atelier", "--generate"]) == .absent)
    #expect(Argument(["Atelier", "--pipeline-cache", "off", "--quit"]) == .off)
    #expect(Argument(["Atelier", "--pipeline-cache", "/tmp/a", "--quit"]) == .folder("/tmp/a"))
    #expect(Argument(["Atelier", "--pipeline-cache"]) == .missingValue)
    #expect(Argument(["Atelier", "--pipeline-cache", "--quit"]) == .missingValue)

    let key = folder.key
    #expect(CompiledPipelines.scriptedFolder(.folder(folder.root.path), key: key)?.root.path == folder.root.path)
    #expect(CompiledPipelines.scriptedFolder(.folder("/Applications/Pipelines"), key: key) == nil)
    #expect(CompiledPipelines.scriptedFolder(.off, key: key) == nil)
    #expect(CompiledPipelines.scriptedFolder(.missingValue, key: key) == nil)
    let own = try #require(CompiledPipelines.scriptedFolder(.absent, key: key))
    defer { try? FileManager.default.removeItem(at: own.root) }
    #expect(own.isDiscardedAtQuit)
    #expect(ScratchFolders.isTemporary(own.root.path))
  }
}
