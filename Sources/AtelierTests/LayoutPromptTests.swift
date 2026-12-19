@testable import Atelier
import CoreGraphics
import Testing

/// Layout prompts read and written in each model's format. Ideogram 4.6 dev's caption keeps what
/// the editor doesn't edit (style_description, palettes, unknown keys) in Ideogram's key order and
/// minified as Ideogram writes it; 4.0's is written as it always was.
@Suite(.tags(.smoke))
struct LayoutPromptTests {
  /// A 4.6 caption that passes Ideogram's CaptionVerifier (the ideogram-4-6-prompt skill's
  /// validate_caption.py): a style with a palette, a text element and an object, each with its own
  /// palette, non-ASCII text and a slash.
  static let caption = #"""
  {"high_level_description":"A flat graphic poster for a summer fair at the Café Nazaré, with a bold headline above a red bicycle.","style_description":{"aesthetics":"bold, flat, minimal, poster design","lighting":"even, shadowless","medium":"graphic_design","art_style":"flat vector poster, screen-print texture","color_palette":["#1F3A5F","#E8E3D8","#B5452B"]},"compositional_deconstruction":{"background":"A flat cream backdrop with a thin navy border, 50/50 split by a pale horizon line.","elements":[{"type":"text","bbox":[80,100,220,900],"text":"SUMMER FAIR","desc":"Bold condensed sans-serif headline in navy, centered.","color_palette":["#1F3A5F"]},{"type":"obj","bbox":[300,250,900,750],"desc":"A red city bicycle seen from the side, with a wicker basket.","color_palette":["#B5452B","#2B2B2B"]}]}}
  """#

  /// A 4.6 edit's instruction caption that passes validate_caption.py.
  static let instructionCaption = ##"{"instruction_caption":{"high_level_instruction":"Make the fox's fur snow white.","content_change_instructions":[{"type":"object_reference:object_modify","desc":"The fox from image 1, its fur turned snow white."}],"content_that_stay_the_same":[{"type":"background_reference","desc":"The snowy forest of image 1."}],"style_change_instructions":[],"style_that_stay_the_same":[{"type":"style_reference","desc":"The photographic look of image 1."}]}}"##

  @Test func ideogram46CaptionRoundTrips() throws {
    let layout = try #require(LayoutPrompt(prompt: Self.caption, format: .ideogram46, width: 1024, height: 1536))
    #expect(layout.caption.hasPrefix("A flat graphic poster"))
    #expect(layout.background.hasPrefix("A flat cream backdrop"))
    #expect(layout.items.map(\.kind) == [.text, .object])
    #expect(layout.items[0].text == "SUMMER FAIR")
    // Unchanged, it writes back the very text it read.
    #expect(layout.prompt(.ideogram46, width: 1024, height: 1536) == Self.caption)
    // Moving one box changes only that box.
    var moved = layout
    moved.items[1].rect = CGRect(x: 0.2, y: 0.35, width: 0.6, height: 0.5)
    let written = moved.prompt(.ideogram46, width: 1024, height: 1536)
    #expect(written == Self.caption.replacingOccurrences(of: "[300,250,900,750]", with: "[350,200,850,800]"))
    // A size change doesn't change a 4.6 caption: it names no aspect ratio.
    #expect(moved.prompt(.ideogram46, width: 2048, height: 1024) == written)
    #expect(!written.contains("aspect_ratio"))
  }

  /// Edits through the editor's fields keep the element's other fields and its key order; an
  /// element turned from text to an object loses its words, and new boxes get Ideogram's keys.
  @Test func ideogram46EditsKeepTheRest() throws {
    var layout = try #require(LayoutPrompt(prompt: Self.caption, format: .ideogram46, width: 1024, height: 1024))
    layout.caption = "A poster."
    layout.items[0].kind = .object
    layout.items[1].description = "A blue bicycle."
    layout.items.append(LayoutPrompt.Item(name: "text_2", kind: .text, rect: CGRect(x: 0.1, y: 0.9, width: 0.8, height: 0.05), description: "Small print.", text: "July 4"))
    let written = layout.prompt(.ideogram46, width: 1024, height: 1024)
    #expect(written.hasPrefix(##"{"high_level_description":"A poster.","style_description":{"aesthetics":"bold, flat, minimal, poster design","##))
    #expect(written.contains(##"{"type":"obj","bbox":[80,100,220,900],"desc":"Bold condensed sans-serif headline in navy, centered.","color_palette":["#1F3A5F"]}"##))
    #expect(written.contains(##"{"type":"obj","bbox":[300,250,900,750],"desc":"A blue bicycle.","color_palette":["#B5452B","#2B2B2B"]}"##))
    #expect(written.hasSuffix(##"{"type":"text","bbox":[900,100,950,900],"text":"July 4","desc":"Small print."}]}}"##))
  }

  /// Keys out of Ideogram's order are put back in it; a 4.0 caption read as 4.6 loses its
  /// aspect_ratio; a new 4.6 layout is written in Ideogram's order.
  @Test func ideogram46WritesIdeogramsOrder() throws {
    let shuffled = ##"{"aspect_ratio":"1:1","compositional_deconstruction":{"elements":[{"desc":"A cat.","bbox":[0,0,500,500],"type":"obj"}],"background":"Grass."},"high_level_description":"A cat on grass."}"##
    let layout = try #require(LayoutPrompt(prompt: shuffled, format: .ideogram46, width: 1024, height: 1024))
    #expect(
      layout.prompt(.ideogram46, width: 1024, height: 1024)
        == ##"{"high_level_description":"A cat on grass.","compositional_deconstruction":{"background":"Grass.","elements":[{"type":"obj","bbox":[0,0,500,500],"desc":"A cat."}]}}"##)
    var fresh = LayoutPrompt(caption: "A dog.")
    fresh.background = "Sand."
    fresh.items = [LayoutPrompt.Item(name: "object_1", kind: .object, rect: CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5), description: "A dog.")]
    #expect(
      fresh.prompt(.ideogram46, width: 1024, height: 1024)
        == ##"{"high_level_description":"A dog.","compositional_deconstruction":{"background":"Sand.","elements":[{"type":"obj","bbox":[250,250,750,750],"desc":"A dog."}]}}"##)
  }

  /// Ideogram 4.0's layout is written as before: aspect ratio first, no style, no palettes.
  @Test func ideogram40IsUnchanged() throws {
    var fresh = LayoutPrompt(caption: "A dog.")
    fresh.background = "Sand."
    fresh.items = [
      LayoutPrompt.Item(name: "object_1", kind: .object, rect: CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5), description: "A dog."),
      LayoutPrompt.Item(name: "text_1", kind: .text, rect: CGRect(x: 0, y: 0, width: 1, height: 0.1), description: "Red.", text: "HI"),
    ]
    #expect(
      fresh.prompt(.ideogram4, width: 1536, height: 1024)
        == ##"{"aspect_ratio":"3:2","high_level_description":"A dog.","compositional_deconstruction":{"background":"Sand.","elements":[{"type":"obj","bbox":[250,250,750,750],"desc":"A dog."},{"type":"text","bbox":[0,0,100,1000],"text":"HI","desc":"Red."}]}}"##)
    let read = try #require(LayoutPrompt(prompt: Self.caption, format: .ideogram4, width: 1024, height: 1024))
    let written = read.prompt(.ideogram4, width: 1024, height: 1024)
    #expect(written.hasPrefix(##"{"aspect_ratio":"1:1","high_level_description":"##))
    #expect(!written.contains("style_description") && !written.contains("color_palette"))
  }

  /// MGK's version names pick the format; a file that is Ideogram 4.6 dev writes 4.6's whatever
  /// its version is named.
  @Test func formatFollowsTheVersion() {
    #expect(LayoutPrompt.Format(version: "Ideogram 4.6") == .ideogram46)
    #expect(LayoutPrompt.Format(version: "Ideogram 4") == .ideogram4)
    #expect(LayoutPrompt.Format(model: nil, version: "Ideogram 4.6") == .ideogram46)
    #expect(LayoutPrompt.Format(version: "Qwen Image") == nil)
  }

  /// An edit's instruction caption is never a layout, in either Ideogram format.
  @Test func instructionCaptionsAreNotLayouts() {
    let instruction = Self.instructionCaption
    #expect(LayoutPrompt.isInstructionCaption(instruction))
    #expect(LayoutPrompt.isInstructionCaption("  \n" + instruction))
    #expect(!LayoutPrompt.isInstructionCaption(Self.caption))
    #expect(!LayoutPrompt.isInstructionCaption("make the instruction_caption bigger"))
    for format in [LayoutPrompt.Format.ideogram46, .ideogram4] {
      #expect(LayoutPrompt(prompt: instruction, format: format, width: 1024, height: 1024) == nil)
    }
  }

  /// With the Layout editor open, a layout prompt becomes its boxes (keeping theirs by position);
  /// an instruction caption, or text replacing the layout the prompt held, stops box edits; other
  /// text over the caption a new layout started from waits for the next box edit.
  @Test func promptChangesWhileTheEditorIsOpen() throws {
    let open = try #require(LayoutPrompt(prompt: Self.caption, format: .ideogram46, width: 1024, height: 1536))
    func change(_ prompt: String, held: Bool) -> LayoutPrompt.PromptChange {
      LayoutPrompt.change(to: prompt, format: .ideogram46, width: 1024, height: 1536, from: open, promptHeldLayout: held)
    }
    guard case .boxes(let read) = change(Self.caption, held: false) else {
      Issue.record("A layout prompt should become boxes")
      return
    }
    #expect(read.items.map(\.id) == open.items.map(\.id))
    #expect(read.items.map(\.rect) == open.items.map(\.rect))
    #expect(change(Self.instructionCaption, held: true) == .notLayout)
    #expect(change(Self.instructionCaption, held: false) == .notLayout)
    #expect(change("a fox in the snow", held: true) == .notLayout)
    #expect(change(String(Self.caption.dropLast()), held: true) == .notLayout)
    #expect(change("a fox in the snow", held: false) == .ignored)
  }

  @Test func orderedJSONReadsAndWritesAsPython() throws {
    let text = ##"{"b":[1,2.50,-3e2,true,false,null],"a":{"z":"é \"q\" \\ \/ \n\t\u0001"}}"##
    let json = try #require(OrderedJSON(parsing: text))
    #expect(json.members?.map(\.key) == ["b", "a"])
    #expect(json["a"]?["z"]?.string == "é \"q\" \\ / \n\t\u{01}")
    #expect(json.text == ##"{"b":[1,2.50,-3e2,true,false,null],"a":{"z":"é \"q\" \\ / \n\t\u0001"}}"##)
    #expect(OrderedJSON(parsing: ##"{"a":1,}"##) == nil)
    #expect(OrderedJSON(parsing: ##"{"a":"\ud83d\ude00"}"##)?["a"]?.string == "\u{1F600}")
  }
}
