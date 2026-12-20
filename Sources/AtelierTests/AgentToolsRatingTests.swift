@testable import Atelier
import Foundation
import Testing

/// rate_image's arguments (`RateImageArguments`): the steps, one or a list, by number or step_id,
/// and a rating that is a whole number from 0 to 5 and nothing else, read as JSON brings them.
@Suite(.tags(.smoke))
struct AgentToolsRatingTests {
  /// The arguments of a JSON object, as a tools/call brings them.
  private static func arguments(_ json: String) throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
  }

  private static func parse(_ json: String) throws -> RateImageArguments {
    try RateImageArguments.parse(arguments(json))
  }

  /// The message parsing throws, nil when it doesn't.
  private static func refusal(_ json: String) throws -> String? {
    let arguments = try arguments(json)
    do {
      _ = try RateImageArguments.parse(arguments)
      return nil
    } catch {
      return error.localizedDescription
    }
  }

  @Test func oneStepByNumberOrID() throws {
    #expect(try Self.parse(#"{"history_step": 12, "rating": 4}"#) == RateImageArguments(steps: [.number(12)], rating: 4))
    #expect(try Self.parse(#"{"history_step_id": 9001, "rating": 0}"#) == RateImageArguments(steps: [.id(9001)], rating: 0))
    #expect(try Self.parse(#"{"history_step_id": "9001", "rating": 5}"#) == RateImageArguments(steps: [.id(9001)], rating: 5))
    #expect(try Self.parse(#"{"history_step": 3, "rating": 2.0}"#) == RateImageArguments(steps: [.number(3)], rating: 2))
  }

  @Test func severalSteps() throws {
    let parsed = try Self.parse(#"{"steps": [{"history_step": 1}, {"history_step_id": 77}, {"history_step": 1}], "rating": 3}"#)
    #expect(parsed == RateImageArguments(steps: [.number(1), .id(77), .number(1)], rating: 3))
  }

  @Test(arguments: [
    #"{"history_step": 1, "rating": true}"#, #"{"history_step": 1, "rating": false}"#, #"{"history_step": 1, "rating": 2.5}"#,
    #"{"history_step": 1, "rating": -1}"#, #"{"history_step": 1, "rating": 6}"#, #"{"history_step": 1, "rating": "3"}"#,
    #"{"history_step": 1, "rating": null}"#, #"{"history_step": 1}"#, #"{"history_step": 1, "rating": 1e300}"#,
    #"{"history_step": 1, "rating": [3]}"#,
  ])
  func refusesRatingsThatArentWholeStarsFromZeroToFive(json: String) throws {
    let message = try #require(try Self.refusal(json))
    #expect(message.contains("`rating`"))
  }

  @Test func refusesNonFiniteRatings() {
    for value in [Double.nan, .infinity, -.infinity] {
      #expect(throws: AgentTools.ToolError.self) { try RateImageArguments.parseRating(NSNumber(value: value)) }
    }
    #expect(throws: Never.self) { try RateImageArguments.parseRating(NSNumber(value: 5)) }
  }

  @Test func refusesMissingOrMixedSteps() throws {
    #expect(try Self.refusal(#"{"rating": 3}"#)?.contains("history_step") == true)
    #expect(try Self.refusal(#"{"history_step": 1, "steps": [{"history_step": 2}], "rating": 3}"#)?.contains("not both") == true)
    #expect(try Self.refusal(#"{"history_step": 1, "history_step_id": 5, "rating": 3}"#)?.contains("not both") == true)
    #expect(try Self.refusal(#"{"steps": [], "rating": 3}"#)?.contains("`steps`") == true)
    #expect(try Self.refusal(#"{"steps": 4, "rating": 3}"#)?.contains("`steps`") == true)
    #expect(try Self.refusal(#"{"steps": [{"history_step": 1}, 2], "rating": 3}"#)?.contains("Step 2") == true)
    #expect(try Self.refusal(#"{"steps": [{}], "rating": 3}"#)?.contains("Step 1") == true)
    #expect(try Self.refusal(#"{"steps": [{"history_step": true}], "rating": 3}"#) != nil)
    #expect(try Self.refusal(#"{"history_step_id": -4, "rating": 3}"#) != nil)
    #expect(try Self.refusal(#"{"history_step": "twelve", "rating": 3}"#) != nil)
  }

  @Test func capsTheListOfSteps() throws {
    let many = Array(repeating: ["history_step": 1], count: RateImageArguments.stepLimit + 1)
    #expect(throws: AgentTools.ToolError.self) { try RateImageArguments.parse(["steps": many, "rating": 1]) }
    let most = Array(repeating: ["history_step": 1], count: RateImageArguments.stepLimit)
    #expect(try RateImageArguments.parse(["steps": most, "rating": 1]).steps.count == RateImageArguments.stepLimit)
  }

  /// A null is no argument, as for every other tool.
  @Test func nullIsNoArgument() throws {
    #expect(try Self.parse(#"{"history_step": 2, "steps": null, "history_step_id": null, "rating": 1}"#) == RateImageArguments(steps: [.number(2)], rating: 1))
  }

  @MainActor @Test func isListed() {
    let names = AgentTools.definitions.compactMap { $0["name"] as? String }
    #expect(names.contains("rate_image"))
    #expect(Set(names).count == names.count)
  }
}
