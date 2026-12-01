@testable import Atelier
import Foundation
import Testing

/// The model file check results kept across launches (`ModelFileChecks`): a file is read again
/// only when it (or its -tensordata) changes or the repair's rules do, and only results worth
/// keeping are kept.
@Suite(.tags(.smoke)) struct ModelFileChecksTests {
  private static func folder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ModelFileChecksTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
  }

  private static func touch(_ path: String, _ date: Date) throws {
    try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: path)
  }

  @Test func keepsSoundAndDamagedResultsAcrossLaunches() throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let saved = folder.appendingPathComponent("checks.json")
    let sound = folder.appendingPathComponent("a_f16.ckpt").path
    let damaged = folder.appendingPathComponent("b_i8xh.ckpt").path
    try Data("a".utf8).write(to: URL(fileURLWithPath: sound))
    try Data("b".utf8).write(to: URL(fileURLWithPath: damaged))
    let checks = ModelFileChecks(file: saved)
    #expect(checks.unchecked([sound, damaged]) == [sound, damaged])
    #expect(checks.record(.clean, for: sound))
    #expect(checks.record(.unrepairable("lost"), for: damaged))
    checks.save()

    let relaunched = ModelFileChecks(file: saved)
    #expect(relaunched.known(sound) == .sound)
    #expect(relaunched.known(damaged) == .damaged("lost"))
    #expect(relaunched.unchecked([sound, damaged]).isEmpty)
  }

  @Test func readsAChangedFileAgain() throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let path = folder.appendingPathComponent("m_i8xh.ckpt").path
    try Data("model".utf8).write(to: URL(fileURLWithPath: path))
    try Self.touch(path, Date(timeIntervalSinceReferenceDate: 1000))
    let checks = ModelFileChecks(file: nil)
    checks.record(.repaired(3), for: path)
    #expect(checks.known(path) == .sound)
    // Its date changes (another app rewrote it).
    try Self.touch(path, Date(timeIntervalSinceReferenceDate: 2000))
    #expect(checks.known(path) == nil)
    checks.record(.clean, for: path)
    // Its size changes at the same date.
    try Data("model, longer".utf8).write(to: URL(fileURLWithPath: path))
    try Self.touch(path, Date(timeIntervalSinceReferenceDate: 2000))
    #expect(checks.known(path) == nil)
    checks.record(.clean, for: path)
    #expect(checks.known(path) == .sound)
    // A -tensordata appears (the engine moved its weights out).
    try Data("weights".utf8).write(to: URL(fileURLWithPath: path + "-tensordata"))
    #expect(checks.known(path) == nil)
    // Gone.
    checks.record(.clean, for: path)
    try FileManager.default.removeItem(atPath: path)
    #expect(checks.known(path) == nil)
    #expect(checks.unchecked([path]).isEmpty)
  }

  @Test func readsEverythingAgainUnderNewRules() throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let saved = folder.appendingPathComponent("checks.json")
    let path = folder.appendingPathComponent("m_f16.ckpt").path
    try Data("model".utf8).write(to: URL(fileURLWithPath: path))
    let old = ModelFileChecks(file: saved, rulesVersion: 1)
    old.record(.clean, for: path)
    old.save()
    #expect(ModelFileChecks(file: saved, rulesVersion: 1).known(path) == .sound)
    #expect(ModelFileChecks(file: saved, rulesVersion: 2).known(path) == nil)
  }

  /// A file that couldn't be opened (an unmounted drive) or read, was held by another app or can't
  /// be written is tried again next time.
  @Test func keepsOnlyResultsWorthKeeping() throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let path = folder.appendingPathComponent("m_i8xh.ckpt").path
    try Data("model".utf8).write(to: URL(fileURLWithPath: path))
    let checks = ModelFileChecks(file: nil)
    for outcome: EightBitSHRepair.Outcome in [.unavailable, .busy, .readOnly, .needsRepair(1), .failed("disk I/O error")] {
      #expect(!checks.record(outcome, for: path))
      #expect(checks.known(path) == nil)
    }
    #expect(checks.record(.notApplicable, for: path))
    #expect(checks.known(path) == .sound)
    // Nothing to keep for a file that isn't there.
    #expect(!checks.record(.clean, for: folder.appendingPathComponent("missing.ckpt").path))
  }

  @Test func scansStoresNotTheirCompanions() throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    for name in ["a_f16.ckpt", "a_f16.ckpt-tensordata", "b_i8xh.ckpt.partial", ".hidden.ckpt", "c.safetensors", "custom.json", "d_lora_f16.ckpt"] {
      try Data().write(to: folder.appendingPathComponent(name))
    }
    let files = ModelFileChecks.modelFiles(in: [folder.path, folder.path]).map { ($0 as NSString).lastPathComponent }
    #expect(files == ["a_f16.ckpt", "d_lora_f16.ckpt"])
  }

  /// What a generation checks before it loads: the models' and LoRAs' files.
  @Test func generationChecksTheFilesItLoads() {
    let files = GenerationEngine.files(models: ["not_in_any_catalog_f16.ckpt"], loras: ["some_lora_f16.ckpt"])
      .map { ($0 as NSString).lastPathComponent }
    #expect(Set(files) == ["not_in_any_catalog_f16.ckpt", "some_lora_f16.ckpt"])
  }
}
