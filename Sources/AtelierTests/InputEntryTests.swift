@testable import Atelier
@preconcurrency import Diffusion
import Foundation
@preconcurrency import NNC
import ProjectFormat
import Testing

/// Input entries (`Project.appendEntry`): how `ProjectTree` lists and keys them beside the steps
/// whose images they share, when one repeats another (`HistoryStore.isDuplicate`), and that
/// deleting keeps a shared tensor until nothing uses it.
@Suite(.tags(.smoke))
struct InputEntryTests {
  private static func tensor(_ seed: Int = 0) throws -> Tensor<FloatType> {
    try #require(ImageTensor.tensor(from: CanvasRefineTests.pattern(width: 8 + seed, height: 8)))
  }

  private static func project() throws -> Project {
    let folder = FileManager.default.temporaryDirectory.appending(path: "InputEntryTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return Project(url: folder.appending(path: "Entries.sqlite3"))
  }

  private static func entry(
    _ project: Project, _ reason: HistoryItem.EntryReason, canvas: Project.EntryCanvas, mask: CanvasMask? = nil,
    moodboard: [Project.EntryMood] = [], after parent: Int64?, sketch: Bool = false
  ) async throws -> Project.AppendedEntry {
    try await project.appendEntry(
      reason: reason.reason, keyed: reason != .imported, canvas: canvas, mask: mask, moodboard: moodboard,
      thumbnail: CanvasRefineTests.pattern(width: 8, height: 8), model: "m", prompt: "", negativePrompt: "", seed: 0,
      settings: [:], createdAt: Date(), after: parent, sketch: sketch)
  }

  private static func generated(_ project: Project, after parent: Int64?) async throws -> HistoryItem {
    try await project.append(
      tensor: tensor(), model: "m", prompt: "run", negativePrompt: "", seed: 1, settings: [:], createdAt: Date(),
      duration: 1, after: parent)
  }

  /// A run, an image brought in, a moodboard change showing that image and a run after it: the
  /// entries are listed, the Imported one by its image and the Moodboard one by its own key, and a
  /// lookup by the image finds its own step, never the entry sharing it.
  @Test func listsAndKeysEntries() async throws {
    let project = try Self.project()
    let first = try await Self.generated(project, after: nil)
    let imported = try await Self.entry(project, .imported, canvas: .image(Self.tensor(1)), after: first.tensorId)
    let image = try #require(imported.imageTensorId)
    #expect(imported.key == image)
    let mask = CanvasMask(strokes: [.rect(CGRect(x: 0, y: 0, width: 4, height: 4))])
    let moods = try [
      Project.EntryMood(shuffleId: nil, tensor: Self.tensor(2), weight: 1),
      Project.EntryMood(shuffleId: nil, tensor: Self.tensor(3), weight: 0),
    ]
    let moodboard = try await Self.entry(
      project, .moodboard, canvas: .step(tensorId: image), mask: mask, moodboard: moods, after: imported.key)
    #expect(ProjectMapping.Profile.entryKeys.contains(moodboard.key))
    #expect(moodboard.imageTensorId == image)
    let run = try await Self.generated(project, after: moodboard.key)

    let tree = await project.read { $0.tree() }
    let items = tree.itemsNewestFirst
    #expect(items.map(\.tensorId) == [run.tensorId, moodboard.key, image, first.tensorId])
    let listedImport = try #require(items.first { $0.tensorId == image })
    #expect(listedImport.entryReason == .imported && listedImport.canvasTensorId == image)
    let listedMoodboard = try #require(items.first { $0.tensorId == moodboard.key })
    #expect(listedMoodboard.entryReason == .moodboard && listedMoodboard.canvasTensorId == image)
    #expect(listedMoodboard.entryMask == mask)
    #expect(listedMoodboard.entryMoodboard.map(\.weight) == [1, 0])
    #expect(listedMoodboard.entryMoodboard.map(\.shuffleId) == moodboard.shuffleIds)
    #expect(listedMoodboard.imageTensorId == image && listedMoodboard.hasImage)
    // By image, the image's own step; by key, the entry.
    #expect(tree.step(tensorId: image) == imported.id)
    #expect(tree.step(tensorId: moodboard.key) == moodboard.id)
    #expect(tree.steps(tensorId: image) == [imported.id])
    // The run follows the entry, recorded by its key.
    #expect(tree.steps[run.id]?.parent == moodboard.id)
    #expect(tree.steps[moodboard.id]?.parent == imported.id)
    #expect(tree.steps[run.id]?.recordedParent == moodboard.key)
    // The entry's image is the canvas's, composited from the shared layer.
    let entryImage = await project.read { $0.image(at: moodboard.id) }
    let ownImage = await project.read { $0.image(tensorId: image) }
    #expect(entryImage != nil && entryImage?.width == ownImage?.width)

    // A Clear entry has no image and is keyed too; a run after it follows it.
    let cleared = try await Self.entry(project, .cleared, canvas: .empty, after: run.tensorId)
    let next = try await Self.generated(project, after: cleared.key)
    let after = await project.read { $0.tree() }
    let listedClear = try #require(after.items[cleared.id])
    #expect(listedClear.entryReason == .cleared && !listedClear.hasImage && listedClear.tensorId == cleared.key)
    #expect(after.steps[next.id]?.parent == cleared.id)

    // Deleting by the image deletes the image's own step, not the entry showing it.
    try await project.delete(tensorId: image)
    let deleted = await project.read { $0.tree() }
    #expect(deleted.items.values.contains { $0.tensorId == moodboard.key })
    #expect(!deleted.items.values.contains { $0.tensorId == image })
    // With its own step gone, a lookup by the image finds the entry still showing it.
    #expect(deleted.step(tensorId: image).flatMap { deleted.steps[$0]?.entryKey } == moodboard.key)
  }

  /// Steps that stay hidden: Atelier's frame-render inputs (Other) and Draw Things' own Moodboard
  /// steps, which have no key.
  @Test func hidesOtherInputs() async throws {
    let project = try Self.project()
    let first = try await Self.generated(project, after: nil)
    let other = try await project.append(
      tensor: Self.tensor(1), model: "m", prompt: "", negativePrompt: "", seed: 0, settings: [:], createdAt: Date(),
      duration: 0, reason: .other, generated: false, after: first.tensorId)
    let moodboard = try await project.append(
      tensor: Self.tensor(2), model: "m", prompt: "", negativePrompt: "", seed: 0, settings: [:], createdAt: Date(),
      duration: 0, reason: .moodboard, generated: false, after: other.tensorId)
    let tree = await project.read { $0.tree() }
    #expect(tree.itemsNewestFirst.map(\.tensorId) == [first.tensorId])
    #expect(tree.step(tensorId: moodboard.tensorId) != nil)
  }

  /// An entry repeats another when its canvas, mask and moodboard (weights included) are the same;
  /// a mask that paints nothing is none; there's nothing to repeat without an entry.
  @Test func dedupe() {
    let mask = CanvasMask(strokes: [.rect(CGRect(x: 0, y: 0, width: 4, height: 4))])
    var entry = HistoryItem(
      id: StepID(lineage: 0, logicalTime: 1), tensorId: 2_500_000_000, previewId: 0,
      sidecar: HistoryStore.Sidecar(
        createdAt: Date(), durationSeconds: 0, prompt: "", negativePrompt: "", model: "", seed: 0, width: 8, height: 8,
        steps: 1, guidanceScale: 1, shift: 1, sampler: "", resolutionDependentShift: false, hiresFix: false,
        configuration: [:]))
    entry.entryReason = .moodboard
    entry.canvasTensorId = 123
    entry.entryMask = mask
    entry.entryMoodboard = [.init(shuffleId: 1, weight: 1), .init(shuffleId: 2, weight: 0)]
    let same = HistoryStore.EntrySignature(canvasTensorId: 123, mask: mask, moodboard: entry.entryMoodboard)
    #expect(HistoryStore.isDuplicate(same, of: entry))
    var weight = same
    weight.moodboard[1].weight = 0.5
    #expect(!HistoryStore.isDuplicate(weight, of: entry))
    #expect(!HistoryStore.isDuplicate(
      HistoryStore.EntrySignature(canvasTensorId: 124, mask: mask, moodboard: entry.entryMoodboard), of: entry))
    #expect(!HistoryStore.isDuplicate(
      HistoryStore.EntrySignature(canvasTensorId: 123, mask: nil, moodboard: entry.entryMoodboard), of: entry))
    #expect(!HistoryStore.isDuplicate(same, of: nil))
    #expect(!HistoryStore.isDuplicate(nil, of: entry))
    // No mask and one that paints nothing are the same.
    entry.entryMask = nil
    #expect(HistoryStore.isDuplicate(
      HistoryStore.EntrySignature(canvasTensorId: 123, mask: CanvasMask(), moodboard: entry.entryMoodboard), of: entry))
    // A run isn't an entry to repeat.
    entry.entryReason = nil
    #expect(!HistoryStore.isDuplicate(
      HistoryStore.EntrySignature(canvasTensorId: 123, mask: nil, moodboard: entry.entryMoodboard), of: entry))
  }

  /// Entries share the canvas's tensor and their moodboard's: deleting one keeps every tensor
  /// another step still uses, and the last one to go takes it.
  @Test func sharedTensorDelete() async throws {
    let project = try Self.project()
    let run = try await Self.generated(project, after: nil)
    let moods = try [Project.EntryMood(shuffleId: nil, tensor: Self.tensor(2), weight: 1)]
    let a = try await Self.entry(project, .moodboard, canvas: .step(tensorId: run.tensorId), moodboard: moods, after: run.tensorId)
    // The second shares the first's moodboard tensor.
    let shared = [Project.EntryMood(shuffleId: a.shuffleIds[0], tensor: moods[0].tensor, weight: 0.5)]
    let b = try await Self.entry(project, .moodboard, canvas: .step(tensorId: run.tensorId), moodboard: shared, after: a.key)
    #expect(b.shuffleIds == a.shuffleIds)
    let image = "tensor_history_\(run.tensorId)", shuffle = "shuffle_\(a.shuffleIds[0])"
    var names = await project.read { $0.contents().tensorNames }
    #expect(names.filter { $0.hasPrefix("shuffle_") } == [shuffle])

    // The run goes: the entries still show its image.
    try await project.delete(tensorId: run.tensorId)
    names = await project.read { $0.contents().tensorNames }
    #expect(names.contains(image) && names.contains(shuffle))
    let shown = await project.read { project -> Bool in
      let tree = project.tree()
      return tree.items.values.filter(\.isEntry).allSatisfy { project.image(for: $0) != nil }
    }
    #expect(shown)
    #expect(await project.read { $0.moodboardImages(at: $0.tree(items: false).step(tensorId: b.key)!).count } == 1)

    // One entry goes: the other keeps both tensors.
    try await project.delete(tensorId: a.key)
    names = await project.read { $0.contents().tensorNames }
    #expect(names.contains(image) && names.contains(shuffle))

    // The last one takes them, and its thumbnails.
    try await project.delete(tensorId: b.key)
    let contents = await project.read { $0.contents() }
    #expect(!contents.tensorNames.contains(image) && !contents.tensorNames.contains(shuffle))
    #expect(contents.nodes.isEmpty && contents.layers.isEmpty && contents.moods.isEmpty && contents.thumbnails.isEmpty)
  }

  /// A step's board is read by its key wherever a fork has moved it since (`Project.moodboard`),
  /// whether its old place holds another step or none, and there's none, rather than an empty one,
  /// once it's gone.
  @Test func boardIsFoundAfterRenumbering() async throws {
    let project = try Self.project()
    let run = try await Self.generated(project, after: nil)
    let moods = try [
      Project.EntryMood(shuffleId: nil, tensor: Self.tensor(1), weight: 1), Project.EntryMood(shuffleId: nil, tensor: Self.tensor(2), weight: 0),
    ]
    let entry = try await Self.entry(project, .moodboard, canvas: .step(tensorId: run.tensorId), moodboard: moods, after: run.tensorId)
    // Branches from both steps, which renumber the line the entry is on.
    _ = try await Self.generated(project, after: run.tensorId)
    _ = try await Self.generated(project, after: entry.key)
    _ = try await Self.generated(project, after: run.tensorId)
    for id in [entry.id, run.id, StepID(lineage: 99, logicalTime: 99)] {
      let board = await project.read { $0.moodboard(at: id, key: entry.key) }
      #expect(board?.images.map(\.weight) == [1, 0] && board?.images.map(\.shuffleId) == entry.shuffleIds)
      #expect(board?.media.isEmpty == true)
    }
    let empty = await project.read { $0.moodboard(at: run.id, key: run.tensorId) }
    #expect(empty?.images.isEmpty == true)
    try await project.delete(tensorId: entry.key)
    #expect(await project.read { $0.moodboard(at: entry.id, key: entry.key) == nil })
  }

  /// Imported steps written before entries (Atelier's hidden inputs, Draw Things' own) aren't
  /// entries: not listed, and no run takes one, or anything past a Draw Things Moodboard step, as
  /// its input entry.
  @Test func unmarkedInputsAreNoEntries() async throws {
    let project = try Self.project()
    let old = try await project.append(
      tensor: Self.tensor(1), model: "m", prompt: "", negativePrompt: "", seed: 0, settings: [:], createdAt: Date(),
      duration: 0, reason: .imported, generated: false)
    let run = try await project.append(
      tensor: Self.tensor(), model: "m", prompt: "run", negativePrompt: "", seed: 1, settings: [:], createdAt: Date(),
      duration: 1, inputTensorId: old.tensorId, after: old.tensorId)
    var tree = await project.read { $0.tree() }
    #expect(tree.itemsNewestFirst.map(\.tensorId) == [run.tensorId])
    let listedRun = try #require(tree.items[run.id])
    #expect(HistoryStore.inputEntry(of: listedRun, in: tree) == nil)

    // A marked entry, then a Draw Things Moodboard step, then a run: the run has no input entry.
    let entry = try await Self.entry(project, .moodboard, canvas: .step(tensorId: run.tensorId), after: run.tensorId)
    let dt = try await project.append(
      tensor: Self.tensor(2), model: "m", prompt: "", negativePrompt: "", seed: 0, settings: [:], createdAt: Date(),
      duration: 0, reason: .moodboard, generated: false, after: entry.key)
    let after = try await Self.generated(project, after: dt.tensorId)
    // A run straight after the entry, past only a frame step (Other), has it.
    let frame = try await project.append(
      tensor: Self.tensor(3), model: "m", prompt: "", negativePrompt: "", seed: 0, settings: [:], createdAt: Date(),
      duration: 0, reason: .other, generated: false, after: entry.key)
    let framed = try await Self.generated(project, after: frame.tensorId)
    tree = await project.read { $0.tree() }
    #expect(HistoryStore.inputEntry(of: try #require(tree.items[after.id]), in: tree) == nil)
    #expect(HistoryStore.inputEntry(of: try #require(tree.items[framed.id]), in: tree)?.tensorId == entry.key)
  }

  /// A project opens on the step it recorded by what finds it: an entry by its key, not by the
  /// image it shows (which finds the image's own step).
  @Test func opensOnTheEntry() async throws {
    let project = try Self.project()
    let run = try await Self.generated(project, after: nil)
    let entry = try await Self.entry(project, .moodboard, canvas: .step(tensorId: run.tensorId), after: run.tensorId)
    let tree = await project.read { $0.tree(items: false) }
    #expect(HistoryStore.openingCurrent(in: tree, stored: nil) == entry.key)
    #expect(HistoryStore.openingCurrent(in: tree, stored: tree.step(tensorId: run.tensorId)) == run.tensorId)
  }

  /// Deleting the entry a run was made from records what's left of its input: the step before
  /// when it shows the same image, else the image.
  @Test func deletingAnEntryKeepsItsRunsInput() async throws {
    let project = try Self.project()
    let imported = try await Self.entry(project, .imported, canvas: .image(Self.tensor(1)), after: nil)
    let image = try #require(imported.imageTensorId)
    let moodboard = try await Self.entry(project, .moodboard, canvas: .step(tensorId: image), after: imported.key)
    let run = try await project.append(
      tensor: Self.tensor(), model: "m", prompt: "run", negativePrompt: "", seed: 1, settings: [:], createdAt: Date(),
      duration: 1, inputTensorId: moodboard.key, after: moodboard.key)
    try await project.delete(tensorId: moodboard.key)
    var tree = await project.read { $0.tree() }
    let moved = try #require(tree.itemsNewestFirst.first { $0.tensorId == run.tensorId })
    #expect(moved.inputTensorId == image)
    #expect(await project.read { $0.input(of: moved.id, tensorId: image) }?.imageTensorId == image)

    // A Mask entry on the run, after which the next run; the step before it (the run) shows
    // another image, so the next run keeps the entry's image as its input.
    let mask = try await Self.entry(project, .mask, canvas: .step(tensorId: run.tensorId), after: run.tensorId)
    let next = try await project.append(
      tensor: Self.tensor(), model: "m", prompt: "next", negativePrompt: "", seed: 2, settings: [:], createdAt: Date(),
      duration: 1, inputTensorId: mask.key, after: mask.key)
    try await project.delete(tensorId: mask.key)
    tree = await project.read { $0.tree() }
    #expect(tree.itemsNewestFirst.first { $0.tensorId == next.tensorId }?.inputTensorId == run.tensorId)
  }

  /// A moodboard tensor no row uses any more isn't shared: it's written again.
  @Test func aLostMoodboardTensorIsWrittenAgain() async throws {
    let project = try Self.project()
    let run = try await Self.generated(project, after: nil)
    let moods = try [Project.EntryMood(shuffleId: 1_700_000_001, tensor: Self.tensor(2), weight: 1)]
    let entry = try await Self.entry(project, .moodboard, canvas: .step(tensorId: run.tensorId), moodboard: moods, after: run.tensorId)
    #expect(entry.shuffleIds != [1_700_000_001])
    let names = await project.read { $0.contents().tensorNames }
    #expect(names.contains("shuffle_\(entry.shuffleIds[0])"))
  }

  /// New Sketch's entry is marked a sketch in its profile (`sketch`), read back as `isSketch`:
  /// badged Sketch and listed with Show Inputs off. A plain Imported entry isn't, and a profile
  /// without the key, or with one that doesn't read, is no sketch.
  @Test func sketchMarkRoundTrips() async throws {
    let project = try Self.project()
    let plain = try await Self.entry(project, .imported, canvas: .image(Self.tensor(1)), after: nil)
    let sketch = try await Self.entry(project, .imported, canvas: .image(Self.tensor(2)), after: plain.key, sketch: true)
    let items = await project.read { $0.tree().itemsNewestFirst }
    let listedSketch = try #require(items.first { $0.tensorId == sketch.key })
    let listedPlain = try #require(items.first { $0.tensorId == plain.key })
    #expect(listedSketch.isSketch && listedSketch.entryReason == .imported && listedSketch.entryTitle == "Sketch")
    #expect(!listedPlain.isSketch && listedPlain.entryTitle == "Imported")
    #expect(EntryBadge.isListed(listedSketch, showsEntries: false) && !EntryBadge.isListed(listedPlain, showsEntries: false))
    let marks = await project.read { [$0.isSketch(imageTensorId: sketch.key), $0.isSketch(imageTensorId: plain.key)] }
    #expect(marks == [true, false])
    // The flag in profile_data, decoded leniently.
    var profile = ProjectMapping.Profile(duration: 0, inputTensorId: nil, parentTensorId: nil, inputEntry: true, sketch: true)
    #expect(ProjectMapping.Profile(profile.bytes)?.sketch == true)
    profile.sketch = nil
    #expect(ProjectMapping.Profile(profile.bytes)?.sketch == nil)
    let odd = Array(#"{"duration":0,"input_entry":true,"sketch":"yes"}"#.utf8)
    #expect(ProjectMapping.Profile(odd)?.sketch == nil && ProjectMapping.Profile(odd)?.inputEntry == true)
  }

  /// Drawing on a sketch keeps its paint layer and redraws only its tile (`HistoryStore.writeSketch`):
  /// no new step, the same ids and preview, the image tensor still the blank base, and its image as
  /// History reads it has the strokes baked in. A plain Imported entry, or a closed project, takes
  /// nothing.
  @Test func sketchPaintRedrawsItsTile() async throws {
    let project = try Self.project()
    let base = try #require(CreateModel.blankImage(width: 32, height: 32))
    let baseTensor = try #require(ImageTensor.tensor(from: base))
    let sketch = try await Self.entry(project, .imported, canvas: .image(baseTensor), after: nil, sketch: true)
    let plain = try await Self.entry(project, .imported, canvas: .image(Self.tensor(1)), after: sketch.key)
    let before = await project.read { $0.tree() }
    let item = try #require(before.itemsNewestFirst.first { $0.tensorId == sketch.key })
    let red = CanvasPaint.Color(red: 1, green: 0, blue: 0)
    let paint = CanvasPaint(strokes: [.rect(CGRect(x: 0, y: 0, width: 16, height: 32), color: red)])

    let previewId = await HistoryStore.writeSketch(paint, base: base, forImage: sketch.key, in: project)
    #expect(previewId == item.previewId)
    let after = await project.read { $0.tree() }
    #expect(after.itemsNewestFirst.map(\.id) == before.itemsNewestFirst.map(\.id))
    #expect(after.itemsNewestFirst.map(\.previewId) == before.itemsNewestFirst.map(\.previewId))
    #expect(await project.read { $0.storedPaint(forImage: sketch.key) } == paint.compacted(for: CGSize(width: 32, height: 32)))
    let tile = try #require(await project.read { $0.thumbnail(previewId: item.previewId, half: false) })
    let tileBytes = CanvasRefineTests.rgba(tile)
    let left = tileBytes[(16 * tile.width + 2) * 4..<(16 * tile.width + 2) * 4 + 3]
    let right = tileBytes[(16 * tile.width + tile.width - 3) * 4..<(16 * tile.width + tile.width - 3) * 4 + 3]
    #expect(try #require(left.first) > 200 && left.dropFirst().allSatisfy { $0 < 60 })
    #expect(right.allSatisfy { $0 > 200 })
    // History's image has the strokes; the tensor stays the white base.
    let shown = try #require(await project.read { $0.image(for: item) })
    #expect(Array(CanvasRefineTests.rgba(shown)[0..<3]) == [255, 0, 0])
    let own = try #require(await project.read { $0.image(tensorId: sketch.key) })
    #expect(Array(CanvasRefineTests.rgba(own)[0..<3]) == [255, 255, 255])

    // Clearing the paint gives the blank tile back and removes the layer.
    #expect(await HistoryStore.writeSketch(nil, base: base, forImage: sketch.key, in: project) == item.previewId)
    #expect(await project.read { $0.storedPaint(forImage: sketch.key) } == nil)

    #expect(await HistoryStore.writeSketch(paint, base: base, forImage: plain.key, in: project) == nil)
    #expect(await project.read { $0.storedPaint(forImage: plain.key) } == nil)
    // Deleted with a save on its way: nothing is written for it.
    _ = try await project.delete(tensorId: sketch.key)
    #expect(await HistoryStore.writeSketch(paint, base: base, forImage: sketch.key, in: project) == nil)
    #expect(await project.read { $0.storedPaint(forImage: sketch.key) } == nil)
    await project.close()
    #expect(await HistoryStore.writeSketch(paint, base: base, forImage: plain.key, in: project) == nil)
  }

  /// A sketch's image bakes in only a stored layer that holds up for its size (`validated`):
  /// one with a point far off is left out, and the blank base is what's read.
  @Test func badStoredPaintIsNotBaked() async throws {
    let project = try Self.project()
    let base = try #require(CreateModel.blankImage(width: 16, height: 16))
    let sketch = try await Self.entry(project, .imported, canvas: .image(#require(ImageTensor.tensor(from: base))), after: nil, sketch: true)
    let red = CanvasPaint.Color(red: 1, green: 0, blue: 0)
    let bad = CanvasPaint(strokes: [.rect(CGRect(x: 0, y: 0, width: 16, height: 16), color: red), .rect(CGRect(x: 0, y: 0, width: 1e12, height: 1), color: red)])
    await project.read { $0.setStoredPaint(bad, forImage: sketch.key) }
    let item = try #require(await project.read { $0.tree().itemsNewestFirst.first })
    let shown = try #require(await project.read { $0.image(for: item) })
    #expect(Array(CanvasRefineTests.rgba(shown)[0..<3]) == [255, 255, 255])
  }

  /// A Moodboard entry's clips and audio files (`moodboard_media`, H3 Ref2VA's): an audio file is
  /// one `audio_<id>` tensor however many entries hold the same sound, gone with the last entry
  /// naming it; different sound is a tensor of its own; a clip is only a link.
  @Test func moodboardAudioIsSharedAndCounted() async throws {
    let project = try Self.project()
    let run = try await Self.generated(project, after: nil)
    func sound(_ value: Float) -> Tensor<Float> {
      var samples = Tensor<Float>(.CPU, .WC(2, 400))
      for channel in 0..<2 { for index in 0..<400 { samples[channel, index] = value * Float(index % 7) } }
      return samples
    }
    func entry(_ media: [Project.EntryMedia], after parent: Int64) async throws -> Project.AppendedEntry {
      try await project.appendEntry(
        reason: .moodboard, keyed: true, canvas: .step(tensorId: run.tensorId), mask: nil, moodboard: [], media: media,
        thumbnail: CanvasRefineTests.pattern(width: 8, height: 8), model: "m", prompt: "", negativePrompt: "", seed: 0,
        settings: [:], createdAt: Date(), after: parent)
    }
    let a = try await entry(
      [.clip(tensorId: run.tensorId, index: 0), .audio(sound(1), sampleRate: 16_000, name: "voice.wav", index: 1)], after: run.tensorId)
    let b = try await entry([.audio(sound(1), sampleRate: 16_000, name: "again.wav", index: 0)], after: a.key)
    let c = try await entry(
      [.audio(sound(2), sampleRate: 16_000, name: "other.wav", index: 0), .leftOut(name: "long.wav", index: 1)], after: b.key)
    // One it couldn't keep is recorded by its place alone, and read back without sound.
    #expect(c.media.last == .leftOut(name: "long.wav", index: 1))
    let lost = await project.read { $0.moodboardMedia(at: $0.tree(items: false).step(tensorId: c.key)!) }
    #expect(lost.map(\.record.kind) == ["audio", "left_out"] && lost.last?.audio == nil)
    let shared = try #require(a.media.last?.audioTensorName)
    let other = try #require(c.media.first?.audioTensorName)
    #expect(a.media.first == .clip(tensorId: run.tensorId, index: 0))
    #expect(b.media.first?.audioTensorName == shared, "the same sound is shared")
    #expect(other != shared, "other sound is a tensor of its own")
    #expect(ProjectMapping.MoodboardMediaRecord.audioIds.contains(try #require(a.media.last?.audioId)))
    var names = await project.read { $0.storedTensorNames() }
    #expect(names.filter { $0.hasPrefix("audio_") }.sorted() == [shared, other].sorted())

    // Listed with the entry, and read back as written.
    let listed = await project.read { $0.tree().items.values.first { $0.tensorId == a.key }?.entryMedia }
    #expect(listed?.map(\.kind) == ["clip", "audio"] && listed?.last?.name == "voice.wav")
    let read = await project.read { $0.moodboardMedia(at: $0.tree(items: false).step(tensorId: a.key)!) }
    #expect(read.count == 2 && read[0].audio == nil && read[1].audio?.shape == [2, 400])
    #expect(read[1].audio.map { $0[1, 6] } == 6)

    // One of the two entries holding it goes: the other keeps it. The last one takes it.
    try await project.delete(tensorId: a.key)
    names = await project.read { $0.storedTensorNames() }
    #expect(names.contains(shared) && names.contains(other))
    try await project.delete(tensorId: b.key)
    names = await project.read { $0.storedTensorNames() }
    #expect(!names.contains(shared) && names.contains(other))
    try await project.delete(tensorId: c.key)
    names = await project.read { $0.storedTensorNames() }
    #expect(!names.contains(other))
  }

  /// An entry whose board holds another clip or audio file isn't the one before it.
  @Test func mediaCountsInTheSignature() {
    let mood = HistoryItem.EntryMood(shuffleId: 5, weight: 1)
    let audio = ProjectMapping.MoodboardMediaRecord.audio(id: 4_000_000_001, sampleRate: 16_000, name: "a", index: 1)
    var entry = makeItem(2_300_000_000)
    entry.entryReason = .moodboard
    entry.entryMoodboard = [mood]
    entry.entryMedia = [audio]
    let same = HistoryStore.EntrySignature(canvasTensorId: nil, mask: nil, moodboard: [mood], media: [audio])
    #expect(HistoryStore.isDuplicate(same, of: entry))
    let renamed = ProjectMapping.MoodboardMediaRecord.audio(id: 4_000_000_001, sampleRate: 44_100, name: "b", index: 1)
    #expect(HistoryStore.isDuplicate(HistoryStore.EntrySignature(canvasTensorId: nil, mask: nil, moodboard: [mood], media: [renamed]), of: entry))
    let unwritten = ProjectMapping.MoodboardMediaRecord(kind: "audio", index: 1, audioId: -1)
    #expect(!HistoryStore.isDuplicate(HistoryStore.EntrySignature(canvasTensorId: nil, mask: nil, moodboard: [mood], media: [unwritten]), of: entry))
    #expect(!HistoryStore.isDuplicate(HistoryStore.EntrySignature(canvasTensorId: nil, mask: nil, moodboard: [mood]), of: entry))
  }

  /// A Ref2VA run's step records its references (`ref2va_references`): its moodboard audio is the
  /// same `audio_<id>` tensor an entry holding that sound has, kept while either names it, and its
  /// board comes back from it (`Project.moodboardMedia`).
  @Test func runReferencesShareAudioWithEntries() async throws {
    let project = try Self.project()
    let first = try await Self.generated(project, after: nil)
    var samples = Tensor<Float>(.CPU, .WC(1, 300))
    for index in 0..<300 { samples[0, index] = Float(index % 11) }
    let entry = try await project.appendEntry(
      reason: .moodboard, keyed: true, canvas: .step(tensorId: first.tensorId), mask: nil, moodboard: [],
      media: [.audio(samples, sampleRate: 16_000, name: "voice.wav", index: 0)],
      thumbnail: CanvasRefineTests.pattern(width: 8, height: 8), model: "m", prompt: "", negativePrompt: "", seed: 0,
      settings: [:], createdAt: Date(), after: first.tensorId)
    let shared = try #require(entry.media.first?.audioTensorName)
    let run = try await project.appendClip(
      frames: [Self.tensor(), Self.tensor()], clip: Project.ClipContent(framesPerSecond: 24), model: "m", prompt: "run",
      negativePrompt: "", seed: 1, settings: [:], createdAt: Date(), duration: 1,
      moodboard: [Project.MoodboardTensor(tensor: Self.tensor(4), weight: 1)], after: entry.key,
      references: [
        .record(.canvasClip(tensorId: first.tensorId, sound: true)), .record(.picture(0)),
        .audio(samples, sampleRate: 16_000, name: "voice.wav"), .record(.audioBox),
      ])
    let records = await project.read { $0.profile(at: run.id)?.ref2vaReferences }
    #expect(records?.map(\.kind) == ["canvas_clip", "picture", "audio", "audio_box"])
    #expect(records?[2].audioTensorName == shared, "the run shares the entry's sound")
    #expect(records?.first?.sound == true)
    let board = await project.read { $0.moodboardMedia(at: run.id) }
    #expect(board.map(\.record.index) == [1] && board.first?.audio?.shape == [1, 300])

    // The entry goes: the run keeps the sound. The run goes: so does the sound.
    try await project.delete(tensorId: entry.key)
    #expect(await project.read { $0.storedTensorNames() }.contains(shared))
    _ = try await project.deleteClip(frames: try #require(run.clip?.frames))
    #expect(!(await project.read { $0.storedTensorNames() }.contains(shared)))
  }

  /// A delete removing tensors after its transaction keeps a moodboard sound a step committed
  /// since names (`Project.removable`); anything else goes as asked.
  @Test func aSoundNamedSinceIsKept() {
    let shared = "audio_4100000000", other = "audio_4100000001", soundtrack = "audio_1900000000"
    let names = [shared, other, soundtrack, "tensor_history_5", "shuffle_1600000001"]
    #expect(Project.removable(names, named: [shared, soundtrack]) == [other, soundtrack, "tensor_history_5", "shuffle_1600000001"])
    #expect(Project.isBoardAudioName(shared) && !Project.isBoardAudioName(soundtrack) && !Project.isBoardAudioName("audio_x"))
  }
}
