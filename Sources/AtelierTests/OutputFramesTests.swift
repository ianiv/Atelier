@testable import Atelier
@preconcurrency import Diffusion
import Foundation
@preconcurrency import NNC
import Synchronization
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
    let needed = FrameFile.neededBytes(frames: 100, source: (1920, 1080), result: (3840, 2160))
    #expect(needed.temporary == 6_220_800_000 && needed.project == 3_483_648_000)
    func check(_ temporary: (String?, Int64?), _ project: (String?, Int64?)) throws {
      try FrameFile.checkSpace(
        needed, temporary: FrameFile.Disk(id: temporary.0, available: temporary.1),
        project: FrameFile.Disk(id: project.0, name: "Work", available: project.1))
    }
    // On one disk they add up; each of two needs only its own.
    try check(("a", 10_000_000_000), ("a", 10_000_000_000))
    #expect(throws: FrameFile.Failure.self) { try check(("a", 9_000_000_000), ("a", 9_000_000_000)) }
    try check(("a", 7_000_000_000), ("b", 4_000_000_000))
    #expect(throws: FrameFile.Failure.self) { try check(("a", 6_000_000_000), ("b", 90_000_000_000)) }
    let short = #expect(throws: FrameFile.Failure.self) { try check(("a", 90_000_000_000), ("b", 3_000_000_000)) }
    #expect(short?.localizedDescription.contains("“Work”") == true)
    // What can't be told doesn't stop anything.
    try check((nil, nil), (nil, nil))
    #expect(FrameFile.Disk(holding: FileManager.default.temporaryDirectory).available ?? 0 > 0)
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

  /// A clip of more frames than a batch of thumbnails has each frame's own.
  @Test func savesEveryThumbnail() async throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let tensors = (0..<35).map { Self.tensor($0) }
    let file = try FrameFile(width: 24, height: 16)
    for tensor in tensors { try file.append(tensor) }
    var thumbnails: [[Data?]] = []
    for (name, frames) in [("memory", OutputFrames(tensors)), ("file", OutputFrames(file))] {
      let project = Project(url: folder.appending(path: "\(name).sqlite3"))
      let clip = try #require(try await Self.save(frames, in: project).clip)
      thumbnails.append(await project.read { project in
        clip.frames.flatMap { id in [true, false].map { project.thumbnailData(previewId: id &+ clip.previewOffset, half: $0) } }
      })
      await project.close()
    }
    #expect(thumbnails[0].count == 70 && !thumbnails[0].contains(nil) && thumbnails[0] == thumbnails[1])
    #expect(Set(thumbnails[1]).count > 1)
  }

  /// A frame that can't be read when its thumbnail is made, after a batch of them is written.
  @Test func aFailedThumbnailLeavesNothing() async throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let project = Project(url: folder.appending(path: "Project.sqlite3"))
    _ = try await Self.save(OutputFrames([Self.tensor(0), Self.tensor(1)]), in: project)
    let before = await project.read { $0.contents() }
    let file = try FrameFile(width: 24, height: 16)
    for index in 0..<35 { try file.append(Self.tensor(index)) }
    await Project.$interruption.withValue({ _ in file.truncateForTests(frames: 20) }) {
      await #expect(throws: (any Error).self) { try await Self.save(OutputFrames(file), in: project) }
    }
    let after = await project.read { $0.contents() }
    #expect(after == before)
    await project.close()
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

  /// A save offered ids the project already uses takes others, and the pictures, sounds and
  /// thumbnails under them stay as they are, whether it goes through or fails.
  @Test(arguments: [true, false]) func leavesWhatHasTheSameIdAlone(goesThrough: Bool) async throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let project = Project(url: folder.appending(path: "Project.sqlite3"))
    func save(_ frames: OutputFrames, level: Float) async throws {
      var sound = Tensor<Float>(.CPU, .NC(1, 16))
      for index in 0..<16 { sound[0, index] = level }
      _ = try await project.appendClip(
        frames: frames, clip: Project.ClipContent(framesPerSecond: 24, audio: sound, audioInput: sound), model: "v", prompt: "clip",
        negativePrompt: "", seed: 1, settings: [:], createdAt: Date(), duration: 0,
        moodboard: [Project.MoodboardTensor(tensor: Self.tensor(Int(level * 100)), weight: 0)])
    }
    try await save(OutputFrames([Self.tensor(0), Self.tensor(1)]), level: 0.25)
    let before = await project.read { $0.contents() }
    let taken = before.tensorNames.compactMap { $0.split(separator: "_").last.flatMap { Int64($0) } }
    #expect(taken.count == 5)
    func kept() async -> [Data?] {
      await project.read { project in
        before.tensorNames.map { name in
          let id = Int64(name.split(separator: "_").last!)!
          return name.hasPrefix("audio_") ? project.audio(id: id).map { $0.withUnsafeBytes { Data($0) } }
            : project.tensor(named: name).map { $0.withUnsafeBytes { Data($0) } }
        } + before.thumbnails.map { project.thumbnailData(previewId: $0, half: false) }
      }
    }
    let data = await kept()
    #expect(data.count == 7 && !data.contains(nil))

    let file = try FrameFile(width: 24, height: 16)
    for index in 5..<9 { try file.append(Self.tensor(index)) }
    if !goesThrough { file.truncateForTests(frames: 2) }
    let offered = Mutex(taken)
    await Project.$randomId.withValue({ range in
      offered.withLock { ids in ids.firstIndex(where: range.contains).map { ids.remove(at: $0) } } ?? Int64.random(in: range)
    }) {
      if goesThrough {
        await #expect(throws: Never.self) { try await save(OutputFrames(file), level: 0.5) }
      } else {
        await #expect(throws: (any Error).self) { try await save(OutputFrames(file), level: 0.5) }
      }
    }
    let left = offered.withLock { $0 }
    #expect(left.isEmpty)
    #expect(await kept() == data)
    let after = await project.read { $0.contents() }
    #expect(goesThrough ? after.tensorNames.count == before.tensorNames.count + 7 && after.thumbnails.count == 6 : after == before)
    await project.close()
  }
}
