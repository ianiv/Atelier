@testable import Atelier
import Foundation
import Testing

@Suite(.tags(.smoke))
struct ModelMoveTests {
  private func write(_ text: String, _ url: URL) {
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? Data(text.utf8).write(to: url)
  }

  private func read(_ url: URL) -> String? {
    (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) }
  }

  private func move(
    _ file: String, moved: [String], copied: [String] = [], movesEntry: Bool = false, kind: ModelLibrary.Move.Kind = .model,
    from source: URL, to destination: URL,
    sameVolume: Bool
  ) -> ModelLibrary.Move {
    ModelLibrary.Move(
      kind: kind, name: file, file: file, source: source, destination: destination, moved: moved, copied: copied,
      movesEntry: movesEntry, movedBytes: 0, copiedBytes: 0, sameVolume: sameVolume)
  }

  @Test func sharedFilesAreCopiedAndTheRestMoves() {
    withTestFolder { root in
      let source = root.appending(path: "A"), destination = root.appending(path: "B")
      for file in ["m_f16.ckpt", "m_f16.ckpt-tensordata", "own_vae.ckpt", "shared_te.ckpt", "there.ckpt"] {
        touch(source.appending(path: file))
      }
      touch(destination.appending(path: "there.ckpt"))
      let (moved, copied) = ModelLibrary.sortFiles(
        own: ["m_f16.ckpt"], needs: ["m_f16.ckpt", "own_vae.ckpt", "shared_te.ckpt", "there.ckpt", "missing.ckpt"],
        neededElsewhere: ["shared_te.ckpt", "there.ckpt"], from: source, to: destination)
      #expect(moved == ["m_f16.ckpt", "m_f16.ckpt-tensordata", "own_vae.ckpt"])
      #expect(copied == ["shared_te.ckpt"])
    }
  }

  @Test func aBatchCopiesASharedFileOnceAndDeletesItAfterAll() {
    withTestFolder { root in
      let source = root.appending(path: "A"), destination = root.appending(path: "B")
      for file in ["one_f16.ckpt", "two_f16.ckpt", "own_vae.ckpt", "shared_vae.ckpt", "te.ckpt", "there.ckpt"] {
        touch(source.appending(path: file))
      }
      touch(destination.appending(path: "there.ckpt"))
      let items: [(own: [String], needs: Set<String>, source: URL)] = [
        (["one_f16.ckpt", "own_vae.ckpt", "shared_vae.ckpt"], ["one_f16.ckpt", "own_vae.ckpt", "shared_vae.ckpt", "te.ckpt", "there.ckpt"], source),
        // Owns the same companion (a duplicate claim) and needs the first model's file.
        (["two_f16.ckpt", "shared_vae.ckpt"], ["two_f16.ckpt", "one_f16.ckpt", "shared_vae.ckpt", "te.ckpt", "there.ckpt"], source),
      ]
      // Nothing outside the batch needs them: the first item copies each shared file, and they
      // go from A only after both moved.
      let alone = ModelLibrary.sortBatchFiles(items: items, neededElsewhere: [], to: destination)
      #expect(alone.items[0].moved == ["one_f16.ckpt", "own_vae.ckpt"])
      #expect(alone.items[0].copied == ["shared_vae.ckpt", "te.ckpt"])
      #expect(alone.items[1].moved == ["two_f16.ckpt"] && alone.items[1].copied.isEmpty)
      #expect(alone.shared.map(\.file) == ["shared_vae.ckpt", "te.ckpt"] && alone.shared.allSatisfy { $0.items == [0, 1] })
      // A model outside the batch needs the encoder: copied, and never deleted after.
      let outside = ModelLibrary.sortBatchFiles(items: items, neededElsewhere: ["te.ckpt"], to: destination)
      #expect(outside.items[0].copied == ["shared_vae.ckpt", "te.ckpt"])
      #expect(outside.shared.map(\.file) == ["shared_vae.ckpt"])
      // One item alone moves its companions as before.
      let single = ModelLibrary.sortBatchFiles(items: [items[0]], neededElsewhere: [], to: destination)
      #expect(single.items[0].moved == ["one_f16.ckpt", "own_vae.ckpt", "shared_vae.ckpt", "te.ckpt"] && single.shared.isEmpty)
    }
  }

  @Test func aMoveAcrossDrivesCopiesChecksAndDeletes() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "ModelMoveTests-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appending(path: "A"), destination = root.appending(path: "B")
    write("weights", source.appending(path: "m.ckpt"))
    write("data", source.appending(path: "m.ckpt-tensordata"))
    write("encoder", source.appending(path: "te.ckpt"))
    write(#"{"models": [{"file":"m.ckpt","name":"M","extra":1},{"file":"other.ckpt","name":"O"}]}"#, ModelRegistry.url(in: source))
    let drawThings = #"[{"file":"m.ckpt","name":"Draw Things'"}]"#
    write(drawThings, source.appending(path: "custom.json"))
    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
    let plan = move(
      "m.ckpt", moved: ["m.ckpt", "m.ckpt-tensordata"], copied: ["te.ckpt"], movesEntry: true, from: source,
      to: destination, sameVolume: false)
    try await ModelLibrary.transfer(plan) { _ in }
    #expect(read(destination.appending(path: "m.ckpt")) == "weights")
    #expect(read(destination.appending(path: "m.ckpt-tensordata")) == "data")
    #expect(read(destination.appending(path: "te.ckpt")) == "encoder")
    #expect(read(source.appending(path: "te.ckpt")) == "encoder")
    #expect(!FileManager.default.fileExists(atPath: source.appending(path: "m.ckpt").path))
    #expect(!FileManager.default.fileExists(atPath: source.appending(path: "m.ckpt-tensordata").path))
    let moved = try ModelRegistry.read(folder: destination)?.models
    #expect(moved?.map(\.file) == ["m.ckpt"])
    #expect(moved?.first?["extra"] == .number(1))
    #expect(try ModelRegistry.read(folder: source)?.models.map(\.file) == ["other.ckpt"])
    // Draw Things' list stays as it was, and nothing of its goes to the destination.
    #expect(read(source.appending(path: "custom.json")) == drawThings)
    #expect(!FileManager.default.fileExists(atPath: destination.appending(path: "custom.json").path))
    let leftovers = try FileManager.default.contentsOfDirectory(atPath: destination.path).filter { $0.hasSuffix(".part") }
    #expect(leftovers.isEmpty)
  }

  @Test func aMoveOnOneDriveRenames() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "ModelMoveTests-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appending(path: "A"), destination = root.appending(path: "B")
    write("lora", source.appending(path: "l.ckpt"))
    write(#"{"loras": [{"file":"z.ckpt","name":"Zed"}]}"#, ModelRegistry.url(in: destination))
    write(#"{"loras": [{"file":"l.ckpt","name":"Alpha"}]}"#, ModelRegistry.url(in: source))
    let plan = move("l.ckpt", moved: ["l.ckpt"], movesEntry: true, kind: .lora, from: source, to: destination, sameVolume: true)
    try await ModelLibrary.transfer(plan) { _ in }
    #expect(read(destination.appending(path: "l.ckpt")) == "lora")
    #expect(!FileManager.default.fileExists(atPath: source.appending(path: "l.ckpt").path))
    #expect(try ModelRegistry.read(folder: destination)?.loras.map { $0["name"]?.string } == ["Zed", "Alpha"])
    #expect(try ModelRegistry.read(folder: source)?.loras.isEmpty == true)
  }

  @Test func anUnreadableRegistryStopsTheMoveBeforeAnythingIsDeleted() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "ModelMoveTests-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appending(path: "A"), destination = root.appending(path: "B")
    write("weights", source.appending(path: "m.ckpt"))
    write(#"{"models": [{"file":"m.ckpt"}]}"#, ModelRegistry.url(in: source))
    write("not json", ModelRegistry.url(in: destination))
    let plan = move("m.ckpt", moved: ["m.ckpt"], movesEntry: true, from: source, to: destination, sameVolume: false)
    await #expect(throws: ModelLibrary.MoveFailure.self) { try await ModelLibrary.transfer(plan) { _ in } }
    #expect(read(source.appending(path: "m.ckpt")) == "weights")
    #expect(read(ModelRegistry.url(in: destination)) == "not json")
    #expect(try ModelRegistry.read(folder: source)?.models.map(\.file) == ["m.ckpt"])
  }

  @Test func aCancelledMoveLeavesTheSourceAndNoPartFiles() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "ModelMoveTests-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appending(path: "A"), destination = root.appending(path: "B")
    write("weights", source.appending(path: "m.ckpt"))
    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
    let plan = move("m.ckpt", moved: ["m.ckpt"], from: source, to: destination, sameVolume: false)
    let task = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      try await ModelLibrary.transfer(plan) { _ in }
    }
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(read(source.appending(path: "m.ckpt")) == "weights")
    #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
  }
}
