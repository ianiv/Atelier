@testable import Atelier
@preconcurrency import Diffusion
import Foundation
@preconcurrency import NNC
import Testing

/// A run's frames kept in a file (`FrameFile`) and saved into a project one at a time.
@Suite(.tags(.smoke))
struct OutputFramesTests {
  private static func tensor(_ index: Int, width: Int = 24, height: Int = 16) -> Tensor<FloatType> {
    var tensor = Tensor<FloatType>(.CPU, .NHWC(1, height, width, 3))
    tensor.withUnsafeMutableBytes { raw in
      let values = raw.bindMemory(to: FloatType.self)
      for i in values.indices { values[i] = FloatType(Float((i * 7 + index * 31) % 255) / 127.5 - 1) }
    }
    return tensor
  }

  private static func values(_ tensor: Tensor<FloatType>) -> [FloatType] {
    tensor.withUnsafeBytes { Array($0.bindMemory(to: FloatType.self)) }
  }

  private static func folder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appending(path: "OutputFramesTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
  }

  @Test func keepsFramesExactly() throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = try FrameFile(width: 24, height: 16, folder: folder)
    for index in 0..<5 { try file.append(Self.tensor(index)) }
    let frames = OutputFrames(file)
    #expect(frames.count == 5 && !frames.isEmpty)
    for index in [4, 0, 2, 2] { #expect(try Self.values(frames.frame(index)) == Self.values(Self.tensor(index))) }
    #expect(frames.first.map(Self.values) == Self.values(Self.tensor(0)))
    #expect(throws: FrameFile.Failure.self) { try file.append(Self.tensor(0, width: 16)) }
    #expect(file.count == 5)
    // Nothing to sweep, whatever happens to the app.
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
  }

  @Test func refusesWithoutSpace() throws {
    #expect(throws: FrameFile.Failure.self) { try FrameFile.checkSpace(frames: 1000, width: 3840, height: 2160, available: 40_000_000_000) }
    try FrameFile.checkSpace(frames: 100, width: 3840, height: 2160, available: 40_000_000_000)
  }

  private static func save(_ frames: OutputFrames, in project: Project) async throws -> HistoryItem {
    try await project.appendClip(
      frames: frames, clip: Project.ClipContent(framesPerSecond: 24), model: "v", prompt: "clip", negativePrompt: "",
      seed: 1, settings: [:], createdAt: Date(), duration: 0)
  }

  /// A clip saved from a file is the clip saved from memory.
  @Test func savesAsFromMemory() async throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let tensors = (0..<6).map { Self.tensor($0) }
    let file = try FrameFile(width: 24, height: 16)
    for tensor in tensors { try file.append(tensor) }
    var saved: [[[FloatType]]] = []
    for (name, frames) in [("memory", OutputFrames(tensors)), ("file", OutputFrames(file))] {
      let project = Project(url: folder.appending(path: "\(name).sqlite3"))
      let item = try await Self.save(frames, in: project)
      let ids = await project.read { $0.items() }.first { $0.tensorId == item.tensorId }?.clip?.frames ?? []
      #expect(ids.count == 6)
      saved.append(await project.read { project in ids.compactMap { project.tensor(id: $0).map(Self.values) } })
      await project.close()
    }
    #expect(saved[0].count == 6 && saved[0] == saved[1])
  }

  /// A frame that can't be read when it's stored leaves nothing of the clip behind.
  @Test func aFailedSaveLeavesNothing() async throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let project = Project(url: folder.appending(path: "Project.sqlite3"))
    let kept = try await Self.save(OutputFrames([Self.tensor(0), Self.tensor(1)]), in: project)
    let file = try FrameFile(width: 24, height: 16)
    for index in 0..<4 { try file.append(Self.tensor(index)) }
    file.truncateForTests(frames: 2)
    await #expect(throws: (any Error).self) { try await Self.save(OutputFrames(file), in: project) }
    let items = await project.read { $0.items() }
    #expect(items.map(\.tensorId) == [kept.tensorId])
    let last = try #require(items.first?.clip?.frames.max())
    let left = await project.read { project in (last + 1...last + 8).filter { project.tensor(id: $0) != nil } }
    #expect(left.isEmpty)
    // And the next clip saves.
    let next = try await Self.save(OutputFrames([Self.tensor(3)]), in: project)
    #expect(await project.read { $0.items() }.contains { $0.tensorId == next.tensorId })
    await project.close()
  }
}
