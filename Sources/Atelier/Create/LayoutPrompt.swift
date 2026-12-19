import CoreGraphics
import Foundation

/// A layout prompt: a caption plus boxes, each with what goes in it. The models that read one take
/// it as prompt text, each in its own format, so the prompt itself is where a layout is kept:
/// `prompt(_:width:height:)` writes it and `init?(prompt:format:width:height:)` reads it back.
nonisolated struct LayoutPrompt: Equatable {
  /// The models that read layouts, and how each writes one.
  enum Format: Equatable {
    /// A caption citing `<id>` tags, a space, then `[{"id", "bbox", "desc"}, …]`. Boxes are
    /// `[top, left, bottom, right]` on a 0 to 1000 grid.
    case flux3
    /// Ideogram's JSON prompt (what Draw Things' Magic Prompt writes), with `obj` and `text`
    /// elements boxed `[y1, x1, y2, x2]` on a 0 to 1000 grid.
    case ideogram4
    /// Ideogram 4.6 dev's caption: Ideogram 4's boxes, written as Ideogram's caption format has
    /// them (`caption_verifier.py`): no `aspect_ratio`, keys in its order, and the fields the
    /// editor doesn't edit (`style_description`, palettes, any other key) kept as they were read.
    case ideogram46
    /// MOSS Image's layout JSON: boxes in pixels from the image's center, `[y1, x1, y2, x2]`.
    case moss

    /// From MGK's version name.
    init?(version: String?) {
      switch version {
      case "FLUX.3 5B": self = .flux3
      case "Ideogram 4": self = .ideogram4
      case "Ideogram 4.6": self = .ideogram46
      case "MOSS Image": self = .moss
      default: return nil
      }
    }

    /// For `model` (a file name), whose MGK version name is `version`: 4.6's format for Ideogram
    /// 4.6 dev, also when a server's list names it "Ideogram 4" (`Ideogram46.isIdeogram46`).
    init?(model: String?, version: String?) {
      if let model, Ideogram46.isIdeogram46(model) {
        self = .ideogram46
      } else {
        self.init(version: version)
      }
    }

    var kinds: [Item.Kind] { self == .moss ? [.object, .character, .text] : [.object, .text] }
    /// Ideogram describes the background on its own.
    var hasBackground: Bool { self == .ideogram4 || self == .ideogram46 }
    /// FLUX 3's caption cites boxes by id.
    var citesIDs: Bool { self == .flux3 }
  }

  struct Item: Identifiable, Equatable {
    enum Kind: String, CaseIterable {
      case object, character, text

      var title: String { rawValue.capitalized }
    }

    var id = UUID()
    /// The id FLUX 3's caption cites, such as `dog_1`.
    var name: String
    var kind: Kind
    /// In the unit square, from the top left.
    var rect: CGRect
    var description = ""
    /// For text boxes, the exact words to show.
    var text = ""
    /// MOSS fields Atelier doesn't edit, kept as their JSON so they survive a round trip.
    var extras: [String: String] = [:]
    /// The Ideogram 4.6 element it was read from, whose other fields are written back as they were.
    var ideogramElement: OrderedJSON?
  }

  var caption = ""
  var background = ""
  var items: [Item] = []
  /// MOSS summary fields Atelier doesn't edit (`meta`, `canvas`, `palette`), as JSON.
  var summaryExtras: [String: String] = [:]
  /// The Ideogram 4.6 caption it was read from, whose other keys are written back as they were.
  var ideogramCaption: OrderedJSON?

  init(caption: String = "") {
    self.caption = caption
  }

  /// An unused id for a new box of `kind`: `object_1`, `object_2`…
  func newName(for kind: Item.Kind) -> String {
    let names = Set(items.map(\.name))
    var index = 1
    while names.contains("\(kind.rawValue)_\(index)") { index += 1 }
    return "\(kind.rawValue)_\(index)"
  }

  // MARK: Writing

  /// The prompt text for `format` at `width` × `height` pixels.
  func prompt(_ format: Format, width: Int, height: Int) -> String {
    switch format {
    case .flux3: fluxPrompt
    case .ideogram4: ideogramPrompt(width: width, height: height)
    case .ideogram46: ideogram46Prompt
    case .moss: mossPrompt(width: width, height: height)
    }
  }

  private var fluxPrompt: String {
    let rows = items.map { item in
      var description = item.description
      if item.kind == .text {
        // FLUX 3 puts the words in quotes at the start of the description.
        description = "\"\(item.text)\"" + (description.isEmpty ? "" : " \(description)")
      }
      return "{\"id\": \(Self.encode(item.name)), \"bbox\": \(Self.grid(item.rect, separator: ", ")), "
        + "\"desc\": \(Self.encode(description))}"
    }
    let caption = caption.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !rows.isEmpty else { return caption }
    let list = "[\(rows.joined(separator: ", "))]"
    return caption.isEmpty ? list : "\(caption) \(list)"
  }

  private func ideogramPrompt(width: Int, height: Int) -> String {
    let elements = items.map { item in
      var fields = [
        "\"type\":\(Self.encode(item.kind == .text ? "text" : "obj"))",
        "\"bbox\":\(Self.grid(item.rect, separator: ","))",
      ]
      if item.kind == .text { fields.append("\"text\":\(Self.encode(item.text))") }
      fields.append("\"desc\":\(Self.encode(item.description))")
      return "{\(fields.joined(separator: ","))}"
    }
    return "{\"aspect_ratio\":\(Self.encode(Self.aspectRatio(width: width, height: height))),"
      + "\"high_level_description\":\(Self.encode(caption)),"
      + "\"compositional_deconstruction\":{"
      + "\"background\":\(Self.encode(background)),"
      + "\"elements\":[\(elements.joined(separator: ","))]}}"
  }

  /// The 4.6 caption: the one read, with the caption, background and boxes the editor holds put in
  /// their places, keys in Ideogram's order (`caption_verifier.py`'s `TOP_LEVEL_KEYS`, `COMP_KEYS`
  /// and element order), anything else after them as it was. A box the editor didn't move keeps
  /// the numbers it was read with, and an element read without a box stays without one while it
  /// covers the whole frame.
  private var ideogram46Prompt: String {
    let frame = CGRect(x: 0, y: 0, width: 1, height: 1)
    let elements = items.map { item -> OrderedJSON in
      let source = item.ideogramElement
      var fields = source?.members ?? []
      fields = OrderedJSON.setting(fields, "type", .string(item.kind == .text ? "text" : "obj"))
      let readRect = Self.rect(source?["bbox"])
      if let source, source["bbox"] == nil, item.rect == frame {
        // Unboxed, as read.
      } else if readRect != item.rect.standardized {
        let rect = item.rect.standardized
        fields = OrderedJSON.setting(
          fields, "bbox",
          .array([rect.minY, rect.minX, rect.maxY, rect.maxX].map { .number(String(Int(($0 * 1000).rounded()).clamped(to: 0...1000))) }))
      }
      if item.kind == .text {
        fields = OrderedJSON.setting(fields, "text", .string(item.text))
      } else {
        fields.removeAll { $0.key == "text" }
      }
      if source == nil || source?["desc"] != nil || !item.description.isEmpty {
        fields = OrderedJSON.setting(fields, "desc", .string(item.description))
      }
      return .object(OrderedJSON.ordered(fields, ["type", "bbox", "text", "desc", "color_palette"]))
    }
    var composition = ideogramCaption?["compositional_deconstruction"]?.members ?? []
    composition = OrderedJSON.setting(composition, "background", .string(background))
    composition = OrderedJSON.setting(composition, "elements", .array(elements))
    var top = (ideogramCaption?.members ?? []).filter { $0.key != "aspect_ratio" }
    top = OrderedJSON.setting(top, "high_level_description", .string(caption))
    top = OrderedJSON.setting(top, "compositional_deconstruction", .object(OrderedJSON.ordered(composition, ["background", "elements"])))
    return OrderedJSON.object(OrderedJSON.ordered(top, ["high_level_description", "style_description", "compositional_deconstruction"])).text
  }

  private func mossPrompt(width: Int, height: Int) -> String {
    var summary = summaryExtras.filter { $0.key != "palette" }.sorted { $0.key < $1.key }
      .map { "\(Self.encode($0.key)):\($0.value)" }
    summary.append("\"caption\":\(Self.encode(caption))")
    if let palette = summaryExtras["palette"] { summary.append("\"palette\":\(palette)") }
    let rows = items.map { item in
      var fields = [
        "\"label\":\(Self.encode(item.kind.rawValue))",
        "\"caption\":\(Self.encode(item.description))",
      ]
      if item.kind == .text { fields.append("\"text\":\(Self.encode(item.text))") }
      fields += item.extras.sorted { $0.key < $1.key }.map { "\(Self.encode($0.key)):\($0.value)" }
      fields.append("\"bbox\":\(Self.centered(item.rect, width: width, height: height))")
      return "{\(fields.joined(separator: ","))}"
    }
    return "{\"summary\":{\(summary.joined(separator: ","))},\"items\":[\(rows.joined(separator: ","))],"
      + "\"bbox_coord_space\":\"abs_centralized\",\"bbox_format\":\"yxyx\"}"
  }

  /// `[top, left, bottom, right]` on the 0 to 1000 grid.
  private static func grid(_ rect: CGRect, separator: String) -> String {
    let rect = rect.standardized
    return "[" + [rect.minY, rect.minX, rect.maxY, rect.maxX]
      .map { String(Int(($0 * 1000).rounded()).clamped(to: 0...1000)) }
      .joined(separator: separator) + "]"
  }

  /// `[top, left, bottom, right]` in pixels from the center, the edges taken outward to whole
  /// pixels first, as MOSS' own prompt compiler does.
  private static func centered(_ rect: CGRect, width: Int, height: Int) -> String {
    let rect = rect.standardized
    // Rounded to a millionth of a pixel first, so a box read back from whole pixels stays put.
    func pixels(_ value: Double, _ size: Int) -> Double { (value * Double(size) * 1e6).rounded() / 1e6 }
    let top = Int(pixels(rect.minY, height).rounded(.down)) - height / 2
    let left = Int(pixels(rect.minX, width).rounded(.down)) - width / 2
    let bottom = max(Int(pixels(rect.maxY, height).rounded(.up)) - height / 2, top + 1)
    let right = max(Int(pixels(rect.maxX, width).rounded(.up)) - width / 2, left + 1)
    return "[\(top),\(left),\(bottom),\(right)]"
  }

  static func aspectRatio(width: Int, height: Int) -> String {
    guard width > 0, height > 0 else { return "1:1" }
    var (lhs, rhs) = (width, height)
    while rhs != 0 { (lhs, rhs) = (rhs, lhs % rhs) }
    return "\(width / lhs):\(height / lhs)"
  }

  private static func encode(_ value: Any) -> String {
    guard
      let data = try? JSONSerialization.data(
        withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes])
    else { return "\"\"" }
    return String(decoding: data, as: UTF8.self)
  }

  // MARK: Reading

  /// Reads a prompt written in `format`; nil when it isn't a layout.
  init?(prompt: String, format: Format, width: Int, height: Int) {
    switch format {
    case .flux3: self.init(fluxPrompt: prompt)
    case .ideogram4: self.init(ideogramPrompt: prompt)
    case .ideogram46: self.init(ideogram46Prompt: prompt)
    case .moss: self.init(mossPrompt: prompt, width: width, height: height)
    }
  }

  /// What the open Layout editor does with a prompt typed, pasted or brought back while it's open.
  enum PromptChange: Equatable {
    /// The prompt is a layout: these are its boxes, keeping `layout`'s box identities by position,
    /// so typing in the prompt keeps the selection.
    case boxes(LayoutPrompt)
    /// The prompt isn't a layout and mustn't be written over: an edit's instruction caption, or
    /// text that replaced the layout the prompt held.
    case notLayout
    /// Other text, while the editor is still on the caption it was opened with: the next box edit
    /// writes the layout over it.
    case ignored
  }

  /// `PromptChange` for `prompt` in `format`, with the editor showing `layout`. `promptHeldLayout`:
  /// the prompt held the layout when the editor last read or wrote it.
  static func change(
    to prompt: String, format: Format, width: Int, height: Int, from layout: LayoutPrompt, promptHeldLayout: Bool
  ) -> PromptChange {
    guard var read = LayoutPrompt(prompt: prompt, format: format, width: width, height: height) else {
      return promptHeldLayout || isInstructionCaption(prompt) ? .notLayout : .ignored
    }
    for (index, item) in layout.items.enumerated() where index < read.items.count {
      read.items[index].id = item.id
    }
    return .boxes(read)
  }

  /// Whether `prompt` is an Ideogram 4.6 edit's instruction caption
  /// (`{"instruction_caption": {…}}`), which is never a layout.
  static func isInstructionCaption(_ prompt: String) -> Bool {
    let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
    guard text.first == "{", text.contains("instruction_caption") else { return false }
    return (parse(text) as? [String: Any])?["instruction_caption"] != nil
  }

  private init?(fluxPrompt prompt: String) {
    // The list is the last thing in the prompt: try each `[{` from the first until the rest parses.
    var searchStart = prompt.startIndex
    while let start = prompt.range(of: "[{", range: searchStart..<prompt.endIndex)?.lowerBound {
      searchStart = prompt.index(after: start)
      guard let rows = Self.parse(String(prompt[start...])) as? [[String: Any]] else { continue }
      var items: [Item] = []
      for row in rows {
        guard let rect = Self.rect(row["bbox"], scale: 1000), let description = row["desc"] as? String
        else { break }
        var item = Item(
          name: row["id"] as? String ?? "", kind: .object, rect: rect, description: description)
        // A description that opens with quoted words is a text box.
        if description.hasPrefix("\""),
           let close = description.dropFirst().firstIndex(of: "\"")
        {
          item.kind = .text
          item.text = String(description[description.index(after: description.startIndex)..<close])
          item.description = description[description.index(after: close)...]
            .trimmingCharacters(in: .whitespaces)
        }
        items.append(item)
      }
      guard items.count == rows.count, !items.isEmpty else { continue }
      self.caption = prompt[..<start].trimmingCharacters(in: .whitespacesAndNewlines)
      self.items = items
      for index in self.items.indices where self.items[index].name.isEmpty {
        self.items[index].name = newName(for: self.items[index].kind)
      }
      return
    }
    return nil
  }

  private init?(ideogramPrompt prompt: String) {
    guard let object = Self.parse(prompt) as? [String: Any],
          let composition = object["compositional_deconstruction"] as? [String: Any],
          let elements = composition["elements"] as? [[String: Any]]
    else { return nil }
    caption = object["high_level_description"] as? String ?? ""
    background = composition["background"] as? String ?? ""
    for element in elements {
      let kind: Item.Kind = element["type"] as? String == "text" ? .text : .object
      // Elements without a box (crowds, starry skies) get the whole frame.
      let rect = Self.rect(element["bbox"], scale: 1000) ?? CGRect(x: 0, y: 0, width: 1, height: 1)
      items.append(
        Item(
          name: newName(for: kind), kind: kind, rect: rect,
          description: element["desc"] as? String ?? "", text: element["text"] as? String ?? ""))
    }
  }

  private init?(ideogram46Prompt prompt: String) {
    let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
    // Strict JSON keeps its key order; what only JSON5 reads comes with its keys sorted.
    guard let caption = OrderedJSON(parsing: text) ?? Self.parse(text).flatMap(OrderedJSON.init(foundation:)),
          caption["instruction_caption"] == nil,
          case .array(let elements)? = caption["compositional_deconstruction"]?["elements"],
          elements.allSatisfy({ $0.members != nil })
    else { return nil }
    ideogramCaption = caption
    self.caption = caption["high_level_description"]?.string ?? ""
    background = caption["compositional_deconstruction"]?["background"]?.string ?? ""
    for element in elements {
      let kind: Item.Kind = element["type"]?.string == "text" ? .text : .object
      // Elements without a box (crowds, starry skies) get the whole frame.
      var item = Item(
        name: newName(for: kind), kind: kind, rect: Self.rect(element["bbox"]) ?? CGRect(x: 0, y: 0, width: 1, height: 1),
        description: element["desc"]?.string ?? "", text: element["text"]?.string ?? "")
      item.ideogramElement = element
      items.append(item)
    }
  }

  private init?(mossPrompt prompt: String, width: Int, height: Int) {
    guard width > 0, height > 0, let object = Self.parse(prompt) as? [String: Any],
          let summary = object["summary"] as? [String: Any],
          let rows = object["items"] as? [[String: Any]]
    else { return nil }
    caption = summary["caption"] as? String ?? ""
    for (key, value) in summary where key != "caption" { summaryExtras[key] = Self.encode(value) }
    let centered = object["bbox_coord_space"] as? String != "abs"
    let yxyx = object["bbox_format"] as? String != "xyxy"
    for row in rows {
      guard let box = row["bbox"] as? [NSNumber], box.count == 4 else { return nil }
      var values = box.map(\.doubleValue)
      if !yxyx { values = [values[1], values[0], values[3], values[2]] }
      if centered {
        values = [
          values[0] + Double(height / 2), values[1] + Double(width / 2),
          values[2] + Double(height / 2), values[3] + Double(width / 2),
        ]
      }
      let rect = CGRect(
        x: values[1] / Double(width), y: values[0] / Double(height),
        width: (values[3] - values[1]) / Double(width), height: (values[2] - values[0]) / Double(height))
      let kind = Item.Kind(rawValue: row["label"] as? String ?? "") ?? .object
      var item = Item(
        name: newName(for: kind), kind: kind, rect: rect, description: row["caption"] as? String ?? "",
        text: row["text"] as? String ?? "")
      for (key, value) in row where !["label", "caption", "text", "bbox"].contains(key) {
        item.extras[key] = Self.encode(value)
      }
      items.append(item)
    }
  }

  private static func parse(_ text: String) -> Any? {
    try? JSONSerialization.jsonObject(
      with: Data(text.trimmingCharacters(in: .whitespacesAndNewlines).utf8), options: [.json5Allowed])
  }

  /// A 4.6 element's `[top, left, bottom, right]` box on the 0 to 1000 grid, in the unit square.
  private static func rect(_ value: OrderedJSON?) -> CGRect? {
    guard case .array(let box)? = value, box.count == 4 else { return nil }
    var numbers: [Double] = []
    for entry in box {
      guard case .number(let text) = entry, let number = Double(text) else { return nil }
      numbers.append(number / 1000)
    }
    return CGRect(x: numbers[1], y: numbers[0], width: numbers[3] - numbers[1], height: numbers[2] - numbers[0]).standardized
  }

  /// A `[top, left, bottom, right]` box on a `scale` grid, in the unit square.
  private static func rect(_ value: Any?, scale: Double) -> CGRect? {
    guard let box = value as? [NSNumber], box.count == 4 else { return nil }
    let v = box.map { $0.doubleValue / scale }
    return CGRect(x: v[1], y: v[0], width: v[3] - v[1], height: v[2] - v[0]).standardized
  }
}

/// JSON that keeps its keys in the order they were written, for Ideogram 4.6 captions, whose
/// format fixes the order of their keys (`caption_verifier.py`) and which carry fields the Layout
/// editor doesn't edit. Written minified as Python's `json.dumps(…, separators=(",", ":"),
/// ensure_ascii=False)` writes it; numbers keep the text they were read from.
indirect nonisolated enum OrderedJSON: Equatable {
  struct Member: Equatable {
    var key: String
    var value: OrderedJSON
  }

  case object([Member])
  case array([OrderedJSON])
  case string(String)
  case number(String)
  case bool(Bool)
  case null

  var members: [Member]? {
    if case .object(let members) = self { members } else { nil }
  }

  subscript(key: String) -> OrderedJSON? {
    members?.first { $0.key == key }?.value
  }

  var string: String? {
    if case .string(let value) = self { value } else { nil }
  }

  /// `members` with `key` set to `value`: in its place when it's there, else at the end.
  static func setting(_ members: [Member], _ key: String, _ value: OrderedJSON) -> [Member] {
    var members = members
    if let index = members.firstIndex(where: { $0.key == key }) {
      members[index].value = value
    } else {
      members.append(Member(key: key, value: value))
    }
    return members
  }

  /// `members` with the keys of `order` first, in that order, then the rest as they were.
  static func ordered(_ members: [Member], _ order: [String]) -> [Member] {
    order.compactMap { key in members.first { $0.key == key } } + members.filter { !order.contains($0.key) }
  }

  var text: String {
    switch self {
    case .object(let members):
      "{" + members.map { Self.quoted($0.key) + ":" + $0.value.text }.joined(separator: ",") + "}"
    case .array(let values): "[" + values.map(\.text).joined(separator: ",") + "]"
    case .string(let value): Self.quoted(value)
    case .number(let value): value
    case .bool(let value): value ? "true" : "false"
    case .null: "null"
    }
  }

  /// A JSON string as Python's `json.dumps` writes it with `ensure_ascii=False`.
  static func quoted(_ value: String) -> String {
    var out = "\""
    for scalar in value.unicodeScalars {
      switch scalar {
      case "\"": out += "\\\""
      case "\\": out += "\\\\"
      case "\n": out += "\\n"
      case "\r": out += "\\r"
      case "\t": out += "\\t"
      case "\u{08}": out += "\\b"
      case "\u{0C}": out += "\\f"
      default:
        if scalar.value < 0x20 {
          out += String(format: "\\u%04x", scalar.value)
        } else {
          out.unicodeScalars.append(scalar)
        }
      }
    }
    return out + "\""
  }

  /// Strict JSON (RFC 8259), the whole text; nil when it isn't.
  init?(parsing text: String) {
    var parser = Parser(bytes: Array(text.utf8))
    guard let value = parser.value() else { return nil }
    parser.skipSpace()
    guard parser.index == parser.bytes.count else { return nil }
    self = value
  }

  /// From `JSONSerialization`'s objects, for text only it reads (JSON5): keys sorted, as their
  /// order is lost.
  init?(foundation value: Any) {
    switch value {
    case let dictionary as [String: Any]:
      var members: [Member] = []
      for key in dictionary.keys.sorted() {
        guard let value = dictionary[key].flatMap(OrderedJSON.init(foundation:)) else { return nil }
        members.append(Member(key: key, value: value))
      }
      self = .object(members)
    case let array as [Any]:
      var values: [OrderedJSON] = []
      for element in array {
        guard let value = OrderedJSON(foundation: element) else { return nil }
        values.append(value)
      }
      self = .array(values)
    case let string as String: self = .string(string)
    case let number as NSNumber:
      if CFGetTypeID(number) == CFBooleanGetTypeID() {
        self = .bool(number.boolValue)
      } else {
        self = .number(number.stringValue)
      }
    case is NSNull: self = .null
    default: return nil
    }
  }

  private struct Parser {
    let bytes: [UInt8]
    var index = 0

    mutating func skipSpace() {
      while index < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[index]) { index += 1 }
    }

    mutating func value() -> OrderedJSON? {
      skipSpace()
      guard index < bytes.count else { return nil }
      switch bytes[index] {
      case UInt8(ascii: "{"): return object()
      case UInt8(ascii: "["): return array()
      case UInt8(ascii: "\""): return string().map(OrderedJSON.string)
      case UInt8(ascii: "t"): return literal("true", .bool(true))
      case UInt8(ascii: "f"): return literal("false", .bool(false))
      case UInt8(ascii: "n"): return literal("null", .null)
      default: return number()
      }
    }

    mutating func literal(_ word: String, _ value: OrderedJSON) -> OrderedJSON? {
      let utf8 = Array(word.utf8)
      guard index + utf8.count <= bytes.count, Array(bytes[index..<index + utf8.count]) == utf8 else { return nil }
      index += utf8.count
      return value
    }

    mutating func object() -> OrderedJSON? {
      index += 1
      var members: [Member] = []
      skipSpace()
      if index < bytes.count, bytes[index] == UInt8(ascii: "}") {
        index += 1
        return .object(members)
      }
      while true {
        skipSpace()
        guard index < bytes.count, bytes[index] == UInt8(ascii: "\""), let key = string() else { return nil }
        skipSpace()
        guard index < bytes.count, bytes[index] == UInt8(ascii: ":") else { return nil }
        index += 1
        guard let value = value() else { return nil }
        members.append(Member(key: key, value: value))
        skipSpace()
        guard index < bytes.count else { return nil }
        if bytes[index] == UInt8(ascii: ",") {
          index += 1
        } else if bytes[index] == UInt8(ascii: "}") {
          index += 1
          return .object(members)
        } else {
          return nil
        }
      }
    }

    mutating func array() -> OrderedJSON? {
      index += 1
      var values: [OrderedJSON] = []
      skipSpace()
      if index < bytes.count, bytes[index] == UInt8(ascii: "]") {
        index += 1
        return .array(values)
      }
      while true {
        guard let value = value() else { return nil }
        values.append(value)
        skipSpace()
        guard index < bytes.count else { return nil }
        if bytes[index] == UInt8(ascii: ",") {
          index += 1
        } else if bytes[index] == UInt8(ascii: "]") {
          index += 1
          return .array(values)
        } else {
          return nil
        }
      }
    }

    mutating func string() -> String? {
      index += 1
      var scalars = String.UnicodeScalarView()
      var run: [UInt8] = []
      func flush() {
        scalars.append(contentsOf: String(decoding: run, as: UTF8.self).unicodeScalars)
        run.removeAll()
      }
      while index < bytes.count {
        let byte = bytes[index]
        index += 1
        switch byte {
        case UInt8(ascii: "\""):
          flush()
          return String(scalars)
        case UInt8(ascii: "\\"):
          flush()
          guard index < bytes.count else { return nil }
          let escape = bytes[index]
          index += 1
          switch escape {
          case UInt8(ascii: "\""): scalars.append("\"")
          case UInt8(ascii: "\\"): scalars.append("\\")
          case UInt8(ascii: "/"): scalars.append("/")
          case UInt8(ascii: "b"): scalars.append("\u{08}")
          case UInt8(ascii: "f"): scalars.append("\u{0C}")
          case UInt8(ascii: "n"): scalars.append("\n")
          case UInt8(ascii: "r"): scalars.append("\r")
          case UInt8(ascii: "t"): scalars.append("\t")
          case UInt8(ascii: "u"):
            guard var code = hex4() else { return nil }
            if (0xD800..<0xDC00).contains(code), index + 1 < bytes.count, bytes[index] == UInt8(ascii: "\\"),
               bytes[index + 1] == UInt8(ascii: "u")
            {
              index += 2
              guard let low = hex4(), (0xDC00..<0xE000).contains(low) else { return nil }
              code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00)
            }
            guard let scalar = Unicode.Scalar(code) else { return nil }
            scalars.append(scalar)
          default: return nil
          }
        default:
          guard byte >= 0x20 else { return nil }
          run.append(byte)
        }
      }
      return nil
    }

    mutating func hex4() -> UInt32? {
      guard index + 4 <= bytes.count, let code = UInt32(String(decoding: bytes[index..<index + 4], as: UTF8.self), radix: 16)
      else { return nil }
      index += 4
      return code
    }

    mutating func number() -> OrderedJSON? {
      let start = index
      while index < bytes.count, "+-0123456789.eE".utf8.contains(bytes[index]) { index += 1 }
      guard index > start else { return nil }
      let text = String(decoding: bytes[start..<index], as: UTF8.self)
      guard Double(text) != nil else { return nil }
      return .number(text)
    }
  }
}

private nonisolated extension Comparable {
  func clamped(to range: ClosedRange<Self>) -> Self {
    min(max(self, range.lowerBound), range.upperBound)
  }
}
