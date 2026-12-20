#if os(macOS)
import Foundation

/// rate_image's arguments: the steps to rate and the stars, checked before any step is looked up.
nonisolated struct RateImageArguments: Equatable {
  var steps: [AgentStepName]
  var rating: Int

  /// The most steps one call rates.
  static let stepLimit = 1000

  static func parse(_ arguments: [String: Any]) throws -> RateImageArguments {
    let rating = try parseRating(arguments["rating"])
    let single = try AgentStepName.parse(arguments, "history_step")
    let list = arguments["steps"].flatMap { $0 is NSNull ? nil : $0 }
    if single != nil, list != nil { throw AgentTools.ToolError("Pass `history_step` (or `history_step_id`) or `steps`, not both.") }
    if let single { return RateImageArguments(steps: [single], rating: rating) }
    guard let list else { throw AgentTools.ToolError("Pass `history_step` or `history_step_id` (see list_history), or `steps`.") }
    guard let entries = list as? [Any], !entries.isEmpty else {
      throw AgentTools.ToolError("`steps` is a list of {\"history_step\": N} or {\"history_step_id\": ID}.")
    }
    guard entries.count <= stepLimit else { throw AgentTools.ToolError("`steps` takes at most \(stepLimit) steps a call.") }
    let steps = try entries.enumerated().map { index, entry in
      guard let object = entry as? [String: Any], let name = try AgentStepName.parse(object, "history_step") else {
        throw AgentTools.ToolError("Step \(index + 1) in `steps` is {\"history_step\": N} or {\"history_step_id\": ID}.")
      }
      return name
    }
    return RateImageArguments(steps: steps, rating: rating)
  }

  /// A whole number from 0 to 5, as JSON gives it: not a boolean, a string or a fraction.
  static func parseRating(_ value: Any?) throws -> Int {
    let message = "`rating` is a whole number of stars from 0 to 5 (0 clears the rating)."
    guard let value, !(value is NSNull), let number = value as? NSNumber, !AgentTools.isBoolean(number) else { throw AgentTools.ToolError(message) }
    let stars = number.doubleValue
    guard stars.isFinite, stars == stars.rounded(), (0...5).contains(stars) else { throw AgentTools.ToolError(message) }
    return Int(stars)
  }
}

extension AgentTools {
  static let rateImageDefinition: [String: Any] = [
    "name": "rate_image",
    "title": "Rate image",
    "description":
      "Gives images and videos of the open project a star rating, 0–5 (0 clears it), like Rating in History's menu: one step (history_step or history_step_id) or several (steps), all the same rating. The rating is saved in the project file and shows in History and the gallery app; list_history reports it. Input entries have no rating and are refused, as is a step number that names several steps (see list_history). Returns each step's history_step, step_id, rating and previous_rating.",
    "inputSchema": [
      "type": "object",
      "required": ["rating"],
      "properties": [
        "history_step": ["type": "integer", "description": "A history step from list_history or generate."],
        "history_step_id": AgentStepName.idSchema("history_step"),
        "steps": [
          "type": "array", "maxItems": RateImageArguments.stepLimit,
          "description": "Several steps to give the same rating, instead of history_step: each {\"history_step\": N} or {\"history_step_id\": ID}.",
          "items": [
            "type": "object",
            "properties": ["history_step": ["type": "integer"], "history_step_id": ["type": "integer"]],
          ],
        ],
        "rating": ["type": "integer", "minimum": 0, "maximum": 5, "description": "Stars, 0–5; 0 clears the rating."],
      ],
    ],
  ]

  /// rate_image: the named steps of the open project rated in one write, as History's Rating menu
  /// does (`HistoryStore.setRating(_:for:)`, which starts from the ratings stored in the file).
  func rateImage(_ arguments: [String: Any]) throws -> [String: Any] {
    let parsed = try RateImageArguments.parse(arguments)
    let history = create.history
    // Until then History's ratings and steps aren't the project's.
    guard history.isLoaded else { throw ToolError("“\(history.project.name)” is still opening. Try again in a moment.") }
    let lookup = stepLookup
    var items: [HistoryItem] = []
    var seen: Set<Int64> = []
    for name in parsed.steps {
      let item = try lookup.resolve(name)
      guard !item.isEntry else {
        throw ToolError("History step \(item.id.logicalTime) (step_id \(item.tensorId)) is an input entry, which has no rating.")
      }
      if seen.insert(item.tensorId).inserted { items.append(item) }
    }
    let previous = items.map(history.rating(of:))
    history.setRating(parsed.rating, for: items)
    let steps: [[String: Any]] = zip(items, previous).map { item, before in
      ["history_step": item.id.logicalTime, "step_id": item.tensorId, "rating": history.rating(of: item), "previous_rating": before]
    }
    let result: [String: Any] = ["project": history.project.name, "steps": steps]
    var answer = try Self.textResult(json: result)
    answer["structuredContent"] = result
    return answer
  }
}
#endif
