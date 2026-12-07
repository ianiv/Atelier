@testable import Atelier
@preconcurrency import Diffusion
import Foundation
@preconcurrency import NNC
import Testing

/// Finding the step an agent's job saved by the job's id (`Project.item(agentJobID:)`, get_image's
/// `job_id`): exactly that step even where sibling branches share its step number, a clip by its
/// first frame, in a project opened afresh, and the order get_image searches projects in.
@Suite(.tags(.smoke))
struct AgentJobLookupTests {
  private static func tensor(_ seed: Int = 0) throws -> Tensor<FloatType> {
    try #require(ImageTensor.tensor(from: CanvasRefineTests.pattern(width: 8 + seed, height: 8)))
  }

  private static func folder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appending(path: "AgentJobLookupTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
  }

  private static func jobID() -> String { "job-" + UUID().uuidString.lowercased() }

  private static func run(
    _ project: Project, seed: Int = 0, after parent: Int64?, job: String? = nil, generated: Bool = true,
    createdAt: Date = Date()
  ) async throws -> HistoryItem {
    try await project.append(
      tensor: tensor(seed), model: "m", prompt: "run", negativePrompt: "", seed: UInt32(seed), settings: [:],
      createdAt: createdAt, duration: 1, reason: generated ? .generate : .imported, generated: generated, after: parent,
      agentJobID: job)
  }

  /// Two runs from the same step are siblings with one step number: the job id still tells them
  /// apart, where get_image's history_step can't.
  @Test func siblingStepsResolveByJob() async throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let project = Project(url: folder.appending(path: "Siblings.sqlite3"))
    let root = try await Self.run(project, after: nil)
    let (first, second) = (Self.jobID(), Self.jobID())
    let a = try await Self.run(project, seed: 1, after: root.tensorId, job: first)
    let b = try await Self.run(project, seed: 2, after: root.tensorId, job: second)
    let items = await project.read { $0.items() }
    let stepA = try #require(items.first { $0.tensorId == a.tensorId })
    let stepB = try #require(items.first { $0.tensorId == b.tensorId })
    #expect(stepA.id.logicalTime == stepB.id.logicalTime)
    #expect(stepA.id.lineage != stepB.id.lineage)

    let foundA = try #require(await project.read { $0.item(agentJobID: first) })
    let foundB = try #require(await project.read { $0.item(agentJobID: second) })
    #expect(foundA.tensorId == a.tensorId)
    #expect(foundB.tensorId == b.tensorId)
    #expect(foundA.sidecar.agentJobID == first)
    #expect(await project.read { $0.item(agentJobID: Self.jobID()) } == nil)
    #expect(await project.read { $0.item(agentJobID: root.sidecar.agentJobID ?? "") } == nil)
  }

  /// A fork rewrites older steps' profiles (recording their parents) and renumbers a branch that
  /// isn't the greatest at its step number: the ids stay, and still find their steps.
  @Test func idsSurviveForksAndRenumbering() async throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let project = Project(url: folder.appending(path: "Fork.sqlite3"))
    let (rootJob, aJob, bJob, cJob) = (Self.jobID(), Self.jobID(), Self.jobID(), Self.jobID())
    let root = try await Self.run(project, after: nil, job: rootJob)
    let a = try await Self.run(project, seed: 1, after: root.tensorId, job: aJob)
    _ = try await Self.run(project, seed: 2, after: root.tensorId, job: bJob)
    _ = try await Self.run(project, seed: 3, after: a.tensorId, job: cJob)
    let movedA = try #require(await project.read { $0.items() }.first { $0.tensorId == a.tensorId })
    #expect(movedA.id != a.id, "a's branch was renumbered")
    let found = try #require(await project.read { $0.item(agentJobID: aJob) })
    #expect(found.tensorId == a.tensorId && found.id == movedA.id)
    #expect(await project.read { $0.item(agentJobID: rootJob) }?.tensorId == root.tensorId)
    for job in [rootJob, aJob, bJob, cJob] {
      #expect(await project.read { $0.item(agentJobID: job) }?.sidecar.agentJobID == job)
    }
  }

  /// Two steps carrying one id (which only a copy of a step would make): the newer one is found.
  @Test func theNewestStepWins() async throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let project = Project(url: folder.appending(path: "Twice.sqlite3"))
    let job = Self.jobID()
    let now = Date()
    let older = try await Self.run(project, after: nil, job: job, createdAt: now.addingTimeInterval(-60))
    let newer = try await Self.run(project, seed: 1, after: nil, job: job, createdAt: now)
    #expect(older.tensorId != newer.tensorId)
    #expect(await project.read { $0.item(agentJobID: job) }?.tensorId == newer.tensorId)
  }

  /// A video job's id is on its first frame only, which stands for the clip.
  @Test func aClipIsStampedOnItsFirstFrame() async throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let project = Project(url: folder.appending(path: "Clip.sqlite3"))
    let job = Self.jobID()
    let frames = try (0..<3).map { try Self.tensor($0) }
    let clip = try await project.appendClip(
      frames: frames, clip: Project.ClipContent(framesPerSecond: 24), model: "v", prompt: "", negativePrompt: "",
      seed: 1, settings: [:], createdAt: Date(), duration: 1, agentJobID: job)
    let found = try #require(await project.read { $0.item(agentJobID: job) })
    #expect(found.tensorId == clip.tensorId)
    #expect(found.isVideo)
    let ids = (0..<Int64(3)).map { StepID(lineage: clip.id.lineage, logicalTime: clip.id.logicalTime + $0) }
    let stamped = await project.read { project in ids.map { project.profile(at: $0)?.agentJobId } }
    #expect(stamped == [job, nil, nil])
  }

  /// A run's input saved as a step of its own (the canvas, `HistoryStore.save`) carries no id: the
  /// job finds its result, not the image it started from.
  @Test func theInputStepHasNoJob() async throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let project = Project(url: folder.appending(path: "Input.sqlite3"))
    let job = Self.jobID()
    let input = try await Self.run(project, after: nil, generated: false)
    let result = try await Self.run(project, seed: 1, after: input.tensorId, job: job)
    #expect(await project.read { $0.profile(at: input.id)?.agentJobId } == nil)
    #expect(await project.read { $0.item(agentJobID: job) }?.tensorId == result.tensorId)
  }

  /// The id is in the project file, so the step is found after the project is closed and opened
  /// again, as after a restart or by get_image in a project that isn't the open one.
  @Test func foundInAProjectOpenedAfresh() async throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(path: "Closed.sqlite3")
    let job = Self.jobID()
    var saved: HistoryItem?
    do {
      let project = Project(url: url)
      _ = try await Self.run(project, after: nil)
      saved = try await Self.run(project, seed: 1, after: nil, job: job)
      await project.close()
    }
    let reopened = Project(url: url)
    let found = try #require(await reopened.read { $0.item(agentJobID: job) })
    #expect(found.tensorId == saved?.tensorId)
    #expect(await reopened.read { $0.image(for: found) } != nil)
  }

  /// get_image looks in the project the job's result named, then the caller's, then the open one,
  /// then every other project from the most recently written, each once.
  @Test func searchOrder() {
    let now = Date()
    let projects: [(name: String, lastWrite: Date)] = [
      ("Old", now.addingTimeInterval(-300)), ("Open", now), ("New", now.addingTimeInterval(-10)),
      ("Hint", now.addingTimeInterval(-100)), ("Middle", now.addingTimeInterval(-60)),
    ]
    #expect(
      AgentTools.jobSearchOrder(resultProject: "Result", hint: "Hint", open: "Open", projects: projects)
        == ["Result", "Hint", "Open", "New", "Middle", "Old"])
    #expect(
      AgentTools.jobSearchOrder(resultProject: nil, hint: nil, open: "Open", projects: projects)
        == ["Open", "New", "Middle", "Hint", "Old"])
    #expect(
      AgentTools.jobSearchOrder(resultProject: "Open", hint: "", open: "Open", projects: [])
        == ["Open"])
  }
}
