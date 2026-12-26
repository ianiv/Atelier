@testable import Atelier
import CoreGraphics
import Foundation
@preconcurrency import NNC
import Testing

/// Changing the moodboard as a whole (`Moodboard.move`, `Moodboard.set`): the order is the order
/// the images are sent in, and each change made on the board is reported once so History can
/// record it. Tests keep no session, so nothing is written to the user's board.
@MainActor
@Suite(.tags(.smoke))
struct MoodboardTests {
  private static func board(_ count: Int) throws -> (board: Moodboard, ids: [UUID]) {
    let board = Moodboard()
    for _ in 0..<count { board.add(try CanvasRefineTests.pattern(width: 32, height: 32)) }
    return (board, board.items.map(\.id))
  }

  @Test func moveReordersWhatIsSent() throws {
    let (board, ids) = try Self.board(3)
    var changes = 0
    board.onChange = { changes += 1 }
    board.move(ids[0], to: 2)
    #expect(board.items.map(\.id) == [ids[1], ids[2], ids[0]])
    board.move(ids[0], to: 0)
    #expect(board.items.map(\.id) == ids)
    // Past the end is the end; where it already is, and an image not on the board, change nothing.
    board.move(ids[1], to: 99)
    #expect(board.items.map(\.id) == [ids[0], ids[2], ids[1]])
    #expect(changes == 3)
    board.move(ids[1], to: 2)
    board.move(UUID(), to: 0)
    #expect(changes == 3)
  }

  @Test func setKeepsTheItemsItIsGiven() throws {
    let (board, ids) = try Self.board(2)
    var changes = 0
    board.onChange = { changes += 1 }
    var items = Array(board.items.reversed())
    items[0].weight = 4
    #expect(board.set(items))
    #expect(board.items.map(\.id) == [ids[1], ids[0]])
    // A weight is held to 0–1, as `setWeight` holds it.
    #expect(board.items.map(\.weight) == [1, 1])
    #expect(changes == 1)
    // The same board again isn't a change, and says so (no undo step is made for it).
    #expect(!board.set(board.items))
    #expect(changes == 1)
    items[1].weight = 0
    board.set(items)
    #expect(board.references.count == 1)
    board.set([])
    #expect(board.items.isEmpty && changes == 3)
  }

  /// A renamed project's clips on the board follow it, so they're still its own (and sent); other
  /// projects' clips and the images stay as they are; it isn't a change made on the board.
  @Test func clipsFollowARename() throws {
    let board = Moodboard()
    board.add(try CanvasRefineTests.pattern(width: 32, height: 32))
    let thumbnail = try CanvasRefineTests.pattern(width: 16, height: 16)
    board.addClip(project: "A", tensorId: 5, thumbnail: thumbnail)
    board.addClip(project: "B", tensorId: 6, thumbnail: thumbnail)
    // A clip goes where it's put: a drop's place.
    board.addClip(project: "A", tensorId: 7, thumbnail: thumbnail, at: 0)
    var changes = 0
    board.onChange = { changes += 1 }
    #expect(board.renameProject(from: "A", to: "A2"))
    #expect(board.items.map(\.kind) == [.clip(project: "A2", tensorId: 7), .image, .clip(project: "A2", tensorId: 5), .clip(project: "B", tensorId: 6)])
    #expect(!board.renameProject(from: "A", to: "A2") && changes == 0)
  }

  /// A board kept from before renames (an undo step's) follows them in order, and a name follows
  /// a chain of renames; another project's clips stay.
  @Test func snapshotsFollowRenames() throws {
    let thumbnail = try CanvasRefineTests.pattern(width: 16, height: 16)
    let items = [
      MoodboardItem(image: thumbnail, kind: .clip(project: "A", tensorId: 1)), MoodboardItem(image: thumbnail),
      MoodboardItem(image: thumbnail, kind: .clip(project: "B", tensorId: 2)),
    ]
    let renames = [(old: "A", new: "A2"), (old: "C", new: "D"), (old: "A2", new: "A3")]
    #expect(Moodboard.relabeled(items, renames: renames).map(\.kind) == [.clip(project: "A3", tensorId: 1), .image, .clip(project: "B", tensorId: 2)])
    #expect(Moodboard.relabeled(items, renames: renames.dropFirst()).map(\.kind) == items.map(\.kind), "renames before it don't apply")
    #expect(CreateModel.following("A", renames: renames) == "A3" && CreateModel.following("B", renames: renames) == "B")
  }

  /// A drop's videos go after whatever came before them in the drop, however their imports went:
  /// a video that wasn't added hands its place to the next, and an item gone since puts it at the end.
  @Test func dropAnchorsKeepTheDropsOrder() {
    let (x, image, audio) = (UUID(), UUID(), UUID())
    let v0 = UUID(), v2 = UUID()
    // Board before the drop: [x]. Dropped: video 0, image, video 1 (failed), video 2, audio.
    let anchors: [Moodboard.Anchor] = [.after(x), .after(image), .afterVideo(1)]
    func index(_ video: Int, board: [UUID], added: [UUID?]) -> Int {
      Moodboard.insertionIndex(for: anchors[video], board: board, videos: added, anchors: anchors)
    }
    #expect(index(0, board: [x, image, audio], added: []) == 1)
    #expect(index(1, board: [x, v0, image, audio], added: [v0]) == 3)
    // Video 1 wasn't added: video 2 goes where it would have.
    #expect(index(2, board: [x, v0, image, audio], added: [v0, nil]) == 3)
    // The image was removed meanwhile: the end.
    #expect(index(1, board: [x, v0, audio], added: [v0]) == 3)
    // An empty board: the front.
    #expect(Moodboard.insertionIndex(for: .after(nil), board: [image], videos: [], anchors: []) == 0)
    _ = v2
  }

  /// An audio entry's sound is the whole file, to its last frame, through History and back: a
  /// Float32 WAV, which one read stops short of, as much as any other.
  @Test func entryAudioReadsTheWholeFile() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "MoodboardTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    for (channels, count, rate) in [(1, 48_000, 16_000), (2, 96_001, 32_000)] {
      let values = (0..<(channels * count)).map { Float($0 % 997) / 997 - 0.5 }
      let source = folder.appending(path: "source-\(channels).wav")
      try AudioClip.writeWAV(Tensor<Float>(values, .CPU, .WC(channels, count)), sampleRate: rate, to: source)
      let read = try #require(EntryAudio.samples(of: source))
      #expect(read.sampleRate == rate)
      #expect(Array(read.samples.shape) == [channels, count])
      #expect(read.samples.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) } == values)
      // As opening the entry brings it back onto the board.
      let restored = folder.appending(path: "restored-\(channels).wav")
      try EntryAudio.write(read.samples, sampleRate: read.sampleRate, to: restored)
      let item = try #require(Moodboard.audioItem(file: restored, name: "voice.wav"))
      guard case .audio(let audio) = item.kind else {
        Issue.record("not an audio entry")
        continue
      }
      #expect(audio.duration == Double(count) / Double(rate))
      #expect(EntryAudio.samples(of: restored).map { Array($0.samples.shape) } == [channels, count])
    }
  }
}

/// Create's side panels in an iPad window (`CreatePanels`), and the prompt box's height limits.
@Suite(.tags(.smoke))
struct CreatePanelsTests {
  @Test func commandOpensAMoodboardThatStartedClosed() {
    var panels = CreatePanels(moodboardStartsClosed: true)
    var saved = true
    #expect(!panels.showsMoodboard(saved: saved))
    panels.showMoodboard(true, saved: &saved)
    #expect(panels.showsMoodboard(saved: saved))
    panels.showMoodboard(false, saved: &saved)
    #expect(!panels.showsMoodboard(saved: saved))
    #expect(saved)
  }

  @Test func moodboardOverAWideCanvasSavesTheChoice() {
    var panels = CreatePanels()
    var saved = true
    #expect(panels.showsMoodboard(saved: saved))
    panels.showMoodboard(false, saved: &saved)
    #expect(!saved)
    #expect(!panels.showsMoodboard(saved: saved))
  }

  @Test func moodboardChoiceHoldsAsTheWindowChanges() {
    var panels = CreatePanels(moodboardStartsClosed: true)
    var saved = false
    panels.showMoodboard(true, saved: &saved)
    panels.moodboardStartsClosed = false
    #expect(panels.showsMoodboard(saved: saved))
  }

  @Test(arguments: [(360, true), (684, true), (744, false), (834, true), (1032, true), (1210, true), (1249, true), (1250, false), (1376, false)])
  func moodboardStartsClosedByWindow(width: Int, closed: Bool) {
    #expect(CreatePanels.moodboardStartsClosed(windowWidth: CGFloat(width), inspectorMinimumWidth: 800) == closed)
  }

  @Test func inspectorOpenedOverTheCanvasLeavesTheSavedChoice() {
    for place in [CreatePanels.InspectorPlace.overCanvas, .overLayout] {
      for choice in [true, false] {
        var panels = CreatePanels()
        var saved = choice
        #expect(!panels.showsInspector(place, saved: saved))
        panels.showInspector(true, place, saved: &saved)
        #expect(panels.showsInspector(place, saved: saved))
        #expect(saved == choice)
        #expect(panels.showsInspector(.beside, saved: saved) == choice)
      }
    }
  }

  @Test func inspectorBesideTheCanvasIsTheSavedChoice() {
    var panels = CreatePanels()
    var saved = true
    panels.showInspector(false, .beside, saved: &saved)
    #expect(!saved)
    #expect(!panels.showsInspector(.beside, saved: saved))
  }

  @Test func inspectorHeldBesideTheCanvasLeavesTheSavedChoice() {
    var panels = CreatePanels()
    var saved = false
    panels.moveOpenInspector(to: .beside)
    #expect(panels.showsInspector(.beside, saved: saved))
    #expect(!saved)
    panels.showInspector(false, .beside, saved: &saved)
    #expect(!panels.showsInspector(.beside, saved: saved))
  }

  @Test func inspectorMovesWithTheSidebarButNotOverTheLayoutEditor() {
    for openedOverLayout in [false, true] {
      var panels = CreatePanels()
      var saved = true
      if openedOverLayout { panels.showInspector(true, .overLayout, saved: &saved) }
      panels.moveOpenInspector(to: .overLayout)
      #expect(panels.showsInspector(.overLayout, saved: saved) == openedOverLayout)
      panels.moveOpenInspector(to: .overCanvas)
      #expect(panels.showsInspector(.overCanvas, saved: saved))
      #expect(saved)
    }
  }

  @Test(arguments: [(450, PanelRoom.under), (549, .under), (639, .under), (640, .narrow), (799, .narrow), (800, .wide)])
  func panelRoomByScreenWidth(width: Int, room: PanelRoom) {
    #expect(PanelRoom(screenWidth: CGFloat(width)) == room)
  }

  @Test func sidebarMovesAnOpenPanelAndAResizeStartsOver() {
    #expect(PanelRoom.staysOpen(from: .wide, to: .under, windowResized: false))
    #expect(PanelRoom.staysOpen(from: .under, to: .wide, windowResized: false))
    #expect(!PanelRoom.staysOpen(from: .wide, to: .narrow, windowResized: true))
    #expect(!PanelRoom.staysOpen(from: .under, to: .wide, windowResized: true))
    #expect(PanelRoom.staysOpen(from: .narrow, to: .under, windowResized: true))
    #expect(!PanelRoom.staysOpen(from: nil, to: .narrow, windowResized: true))
  }

  @Test func promptHeightStaysWithinItsLimits() {
    #expect(PromptSplitter.clamped(10, to: 4...6) == 6)
    #expect(PromptSplitter.clamped(3, to: 4...6) == 4)
    #expect(PromptSplitter.clamped(5, to: 4...6) == 5)
  }
}
