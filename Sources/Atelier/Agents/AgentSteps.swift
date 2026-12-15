#if os(macOS)
import Foundation

/// A History step as an agent names it: by its number (`StepID.logicalTime`, the `history_step`
/// answers give) or by its `step_id`, the step's own tensor (`HistoryItem.tensorId`).
///
/// A number can name more than one step: a fork gives the new branch the numbers its siblings
/// already have (`Project.append`, after Draw Things' `pushHistory`), and a delete renumbers the
/// steps after it (`Project.delete`). A step_id names one step for as long as it's in the project.
nonisolated enum AgentStepName: Hashable, Sendable {
  case number(Int)
  case id(Int64)

  /// The argument naming a step by its step_id, beside the one naming it by number.
  static func idKey(_ key: String) -> String { key + "_id" }

  /// The schema of `key`'s step_id sibling.
  static func idSchema(_ key: String) -> [String: Any] {
    [
      "type": "integer",
      "description": "Instead of `\(key)`: the step's step_id, which every answer that names a step gives beside its number. It names one step for good, where a number can name several branches' steps.",
    ]
  }

  /// The step `object[key]` (a number) or `object[key_id]` (a step_id) names, nil when neither is
  /// given; `label` is what messages call the argument. A JSON null is no argument.
  static func parse(_ object: [String: Any]?, _ key: String, label: String? = nil) throws -> AgentStepName? {
    let label = label ?? key
    let idLabel = idKey(label)
    func given(_ value: Any?) -> Any? { value is NSNull ? nil : value }
    let number = given(object?[key])
    let id = given(object?[idKey(key)])
    if number != nil, id != nil { throw AgentTools.ToolError("Pass `\(label)` or `\(idLabel)`, not both.") }
    if let id {
      guard let value = stepID(id) else { throw AgentTools.ToolError("`\(idLabel)` is a step's step_id (see list_history).") }
      return .id(value)
    }
    if let number {
      guard !AgentTools.isBoolean(number), let value = AgentTools.int(number) else {
        throw AgentTools.ToolError("`\(label)` is a history step number (see list_history).")
      }
      return .number(value)
    }
    return nil
  }

  /// A step_id from JSON: a whole positive number, or the same as a string.
  private static func stepID(_ value: Any) -> Int64? {
    if AgentTools.isBoolean(value) { return nil }
    if let number = value as? NSNumber {
      let double = number.doubleValue
      guard double.isFinite, double == double.rounded(), double >= 1, double < 9.2e18 else { return nil }
      return number.int64Value
    }
    if let string = value as? String, let parsed = Int64(string.trimmingCharacters(in: .whitespaces)), parsed > 0 { return parsed }
    return nil
  }
}

/// Finds the step an agent names in the open project. A number naming more than one step is
/// refused with every candidate and its step_id, rather than one of them picked: the newest would
/// be a guess, and an edit saved after the wrong step is hard to notice.
nonisolated struct AgentStepLookup {
  /// The project's steps, newest first (`HistoryStore.items`).
  var items: [HistoryItem]
  var projectName: String
  /// The steps the canvas shows: its image, sketch or clip.
  var onCanvas: Set<Int64> = []
  /// The current step's line (`HistoryStore.currentLineage`).
  var currentLine: Set<Int64> = []

  /// The step `name` names; `label` is the number's argument, as messages call it.
  func resolve(_ name: AgentStepName, label: String = "history_step") throws -> HistoryItem {
    switch name {
    case .id(let id):
      let matches = items.filter { $0.tensorId == id }
      guard let found = matches.first else {
        throw AgentTools.ToolError(
          "No step with step_id \(id) in “\(projectName)”: it was deleted, or it's in another project. See list_history.")
      }
      // A Draw Things project can hold one image at several steps.
      guard matches.count == 1 else { throw AgentTools.ToolError(sharedID(id, matches, label: label)) }
      return found
    case .number(let number):
      let matches = items.filter { $0.id.logicalTime == number }
      guard let first = matches.first else {
        throw AgentTools.ToolError("No history step \(number) in “\(projectName)”. See list_history.")
      }
      guard matches.count == 1 else { throw AgentTools.ToolError(ambiguity(number, matches, label: label)) }
      return first
    }
  }

  /// Why a number that names several steps is refused, with each one's step_id.
  func ambiguity(_ number: Int, _ matches: [HistoryItem], label: String) -> String {
    let lines = matches.map { "- step_id \($0.tensorId): \(describe($0))" }
    return
      "History step \(number) in “\(projectName)” is \(matches.count) steps on different branches (a branch shares its siblings' step numbers). Pass `\(AgentStepName.idKey(label))` instead, with the step_id of the one you mean, newest first:\n"
      + lines.joined(separator: "\n")
  }

  /// Why a step_id that several steps share is refused, with each one's number.
  func sharedID(_ id: Int64, _ matches: [HistoryItem], label: String) -> String {
    let lines = matches.map { "- history_step \($0.id.logicalTime): \(describe($0))" }
    return
      "step_id \(id) in “\(projectName)” is \(matches.count) steps (the project holds one image at each). Pass `\(label)` instead, with the number of the one you mean, newest first:\n"
      + lines.joined(separator: "\n")
  }

  /// A step for a refusal: what it is, the start of its prompt, and where it is.
  private func describe(_ item: HistoryItem) -> String {
    var line = Self.kind(of: item)
    let prompt = Self.shortened(item.sidecar.prompt)
    if !item.isEntry, !prompt.isEmpty { line += ", “\(prompt)”" }
    let marks = [onCanvas.contains(item.tensorId) ? "on the canvas" : nil, currentLine.contains(item.tensorId) ? "on the current line" : nil]
      .compactMap(\.self)
    if !marks.isEmpty { line += " (\(marks.joined(separator: ", ")))" }
    return line
  }

  /// What list_history calls a step.
  static func kind(of item: HistoryItem) -> String {
    if item.isSketch { return "sketch" }
    if let reason = item.entryReason { return "input (\(reason.rawValue))" }
    if item.isVideo { return "video" }
    return item.sidecar.depthMap != nil ? "depth map" : "image"
  }

  private static func shortened(_ prompt: String) -> String {
    let line = prompt.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
    return line.count > 60 ? String(line.prefix(60)) + "…" : line
  }
}
#endif
