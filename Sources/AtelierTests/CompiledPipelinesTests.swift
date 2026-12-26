@testable import Atelier
import Foundation
import Testing

/// The files compiled Metal pipelines are kept in (`PipelineArchiveFolder`): what they're keyed by,
/// how many are kept, and that a damaged one never reaches Metal. Reading and writing pipelines
/// needs a GPU and the engine.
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
    let part = try #require(folder.newPart())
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

  @Test func aPartThatWasNeverWrittenCommitsNothing() throws {
    defer { remove() }
    let part = try #require(folder.newPart())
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
    let part = try #require(folder.newPart())
    try Data("being written by another copy".utf8).write(to: part)
    folder.removeOutdated()
    #expect(FileManager.default.fileExists(atPath: part.path))
    folder.removeOutdated(now: Date(timeIntervalSinceNow: PipelineArchiveFolder.partLifetime + 60))
    #expect(!FileManager.default.fileExists(atPath: part.path))
  }
}
