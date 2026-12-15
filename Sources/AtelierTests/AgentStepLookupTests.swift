@testable import Atelier
@preconcurrency import Diffusion
import Foundation
@preconcurrency import NNC
import Testing

/// How agents name History steps (`AgentStepName`, `AgentStepLookup`): a number names a step only
/// while no other step has it, a step_id (the step's tensor) names one step through forks and
/// deletes, and a number naming several steps is refused with each one's step_id; a step_id
/// several steps share is refused with each one's number.
struct AgentStepLookupTests {
  private static func folder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appending(path: "AgentStepLookupTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
  }

  private static func run(_ project: Project, seed: Int, after parent: Int64?, prompt: String = "run") async throws -> HistoryItem {
    let tensor = try #require(ImageTensor.tensor(from: CanvasRefineTests.pattern(width: 8 + seed, height: 8)))
    return try await project.append(
      tensor: tensor, model: "m", prompt: prompt, negativePrompt: "", seed: UInt32(seed), settings: [:],
      createdAt: Date(), duration: 1, reason: .generate, generated: true, after: parent, agentJobID: nil)
  }

  /// The message a call throws, nil when it doesn't.
  private static func message(_ body: () throws -> Any) -> String? {
    do {
      _ = try body()
      return nil
    } catch {
      return error.localizedDescription
    }
  }

  /// Two runs from one step are siblings with one number: the number is refused, listing both
  /// with their step_ids and which is on the canvas and the current line; each step_id finds its
  /// own step, and a number only one step has still works.
  @Test func siblingsAreRefusedByNumberAndFoundById() async throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let project = Project(url: folder.appending(path: "Siblings.sqlite3"))
    let root = try await Self.run(project, seed: 0, after: nil)
    let a = try await Self.run(project, seed: 1, after: root.tensorId, prompt: "a red door")
    let b = try await Self.run(project, seed: 2, after: root.tensorId, prompt: "a blue door")
    let items = await project.read { $0.items() }
    let stepA = try #require(items.first { $0.tensorId == a.tensorId })
    let stepB = try #require(items.first { $0.tensorId == b.tensorId })
    let rootStep = try #require(items.first { $0.tensorId == root.tensorId })
    #expect(stepA.id.logicalTime == stepB.id.logicalTime)

    let lookup = AgentStepLookup(
      items: items, projectName: "Siblings", onCanvas: [a.tensorId], currentLine: [b.tensorId, root.tensorId])
    let number = Int(stepA.id.logicalTime)
    let refusal = try #require(Self.message { try lookup.resolve(.number(number)) })
    #expect(refusal.contains("History step \(number) in “Siblings” is 2 steps"))
    #expect(refusal.contains("`history_step_id`"))
    #expect(refusal.contains("step_id \(a.tensorId): image, “a red door” (on the canvas)"))
    #expect(refusal.contains("step_id \(b.tensorId): image, “a blue door” (on the current line)"))
    // Newest first, as list_history lists them.
    let order = try #require(refusal.range(of: "\(b.tensorId)")).lowerBound < (try #require(refusal.range(of: "\(a.tensorId)"))).lowerBound
    #expect(order)
    #expect(Self.message { try lookup.resolve(.number(number), label: "original_history_step") }?.contains("`original_history_step_id`") == true)

    #expect(try lookup.resolve(.id(a.tensorId)).tensorId == a.tensorId)
    #expect(try lookup.resolve(.id(b.tensorId)).tensorId == b.tensorId)
    #expect(try lookup.resolve(.number(Int(rootStep.id.logicalTime))).tensorId == root.tensorId)
  }

  /// A delete renumbers the steps after it: the old number then names another step or none, and
  /// the step_id still names the step.
  @Test func stepIdsSurviveADelete() async throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let project = Project(url: folder.appending(path: "Delete.sqlite3"))
    let root = try await Self.run(project, seed: 0, after: nil)
    let middle = try await Self.run(project, seed: 1, after: root.tensorId)
    let last = try await Self.run(project, seed: 2, after: middle.tensorId)
    let before = try #require(await project.read { $0.items() }.first { $0.tensorId == last.tensorId })
    try await project.delete(tensorId: middle.tensorId)
    let items = await project.read { $0.items() }
    let after = try #require(items.first { $0.tensorId == last.tensorId })
    #expect(after.id.logicalTime == before.id.logicalTime - 1, "the delete renumbered the step after it")

    let lookup = AgentStepLookup(items: items, projectName: "Delete")
    #expect(try lookup.resolve(.id(last.tensorId)).tensorId == last.tensorId)
    #expect(Self.message { try lookup.resolve(.number(Int(before.id.logicalTime))) }?.contains("No history step") == true)
    #expect(try lookup.resolve(.number(Int(after.id.logicalTime))).tensorId == last.tensorId)
    let gone = try #require(Self.message { try lookup.resolve(.id(middle.tensorId)) })
    #expect(gone.contains("No step with step_id \(middle.tensorId) in “Delete”"))
  }

  /// Two steps with one tensor (a Draw Things project can have them): the step_id is refused,
  /// listing both by number, and each number still names its own.
  @Test func aSharedTensorIsRefused() async throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let project = Project(url: folder.appending(path: "Twice.sqlite3"))
    let root = try await Self.run(project, seed: 0, after: nil)
    let next = try await Self.run(project, seed: 1, after: root.tensorId)
    let items = await project.read { $0.items() }
    #expect(items.first?.tensorId == next.tensorId)
    var copy = try #require(items.last)
    copy.tensorId = next.tensorId
    let lookup = AgentStepLookup(items: [items[0], copy], projectName: "Twice")
    let refusal = try #require(Self.message { try lookup.resolve(.id(next.tensorId)) })
    #expect(refusal.contains("step_id \(next.tensorId) in “Twice” is 2 steps"))
    #expect(refusal.contains("- history_step \(items[0].id.logicalTime): image"))
    #expect(refusal.contains("- history_step \(copy.id.logicalTime): image"))
    #expect(try lookup.resolve(.number(Int(copy.id.logicalTime))).id == copy.id)
  }

  @Test func unknownStepsAreRefused() {
    let lookup = AgentStepLookup(items: [], projectName: "Empty")
    #expect(Self.message { try lookup.resolve(.number(3)) } == "No history step 3 in “Empty”. See list_history.")
    #expect(Self.message { try lookup.resolve(.id(123_456_789)) }?.hasPrefix("No step with step_id 123456789 in “Empty”") == true)
  }

  /// A number or a step_id, never both; JSON null is no argument; a step_id is a whole positive
  /// number, or one in a string.
  @Test func parsing() throws {
    #expect(try AgentStepName.parse(["history_step": 4], "history_step") == .number(4))
    #expect(try AgentStepName.parse(["history_step_id": 123_456_789], "history_step") == .id(123_456_789))
    #expect(try AgentStepName.parse(["history_step_id": "123456789"], "history_step") == .id(123_456_789))
    #expect(try AgentStepName.parse(["history_step": NSNull()], "history_step") == nil)
    #expect(try AgentStepName.parse([:], "history_step") == nil)
    #expect(try AgentStepName.parse(nil, "history_step") == nil)
    #expect(try AgentStepName.parse(["after_step_id": 7], "after_step") == .id(7))
    #expect(
      Self.message { try AgentStepName.parse(["history_step": 4, "history_step_id": 5], "history_step") as Any }
        == "Pass `history_step` or `history_step_id`, not both.")
    #expect(
      Self.message { try AgentStepName.parse(["history_step_id": 1.5], "history_step", label: "reference_video.history_step") as Any }
        == "`reference_video.history_step_id` is a step's step_id (see list_history).")
    for bad: Any in [true, 0, -3, "x"] {
      #expect(Self.message { try AgentStepName.parse(["history_step_id": bad], "history_step") as Any } != nil)
    }
    #expect(Self.message { try AgentStepName.parse(["history_step": true], "history_step") as Any } != nil)
    #expect(Self.message { try AgentStepName.parse(["history_step": "four"], "history_step") as Any } != nil)
  }
}
