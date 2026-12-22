#if os(macOS)
import CoreGraphics
import Foundation

extension Automation {
  /// `edit_image_look` as an agent calls it, for the profile checks.
  private struct LookAgent {
    let model: CreateModel
    let tools: AgentTools

    init(_ model: CreateModel, edit: EditModel, presets: PresetStore) {
      self.model = model
      tools = AgentTools(create: model, presets: presets, grainProfiles: edit.profiles)
    }

    struct Answer {
      var item: HistoryItem?
      var result: [String: Any] = [:]
      var error: String?
      var record: Edit.Record? { item?.sidecar.edit }
      /// For a check's message: why the call failed.
      var problem: String { error.map { ": \($0)" } ?? "" }
    }

    func look(_ step: HistoryItem, _ arguments: [String: Any]) async -> Answer {
      do {
        let answer = try await tools.call("edit_image_look", arguments: arguments.merging(["history_step_id": step.tensorId]) { $1 }) { _ in }
        let result = answer["structuredContent"] as? [String: Any] ?? [:]
        return Answer(item: (result["step_id"] as? NSNumber).flatMap { model.history.item(tensorId: $0.int64Value) }, result: result)
      } catch {
        return Answer(error: error.localizedDescription)
      }
    }

    func pixels(_ item: HistoryItem?) async -> CGImage? {
      guard let item else { return nil }
      return await model.history.project.read { $0.image(tensorId: item.imageTensorId ?? item.tensorId) }
    }
  }

  /// The mean and largest difference of two images' colour bytes; nil when they can't be compared.
  private static func levels(_ a: CGImage?, _ b: CGImage?) -> (mean: Double, largest: Int)? {
    guard let a, let b, a.width == b.width, let a = ColorMatch.rgba(a), let b = ColorMatch.rgba(b), a.count == b.count, !a.isEmpty else { return nil }
    var total = 0, largest = 0
    for i in a.indices where i % 4 != 3 {
      let d = abs(Int(a[i]) - Int(b[i]))
      total += d
      largest = max(largest, d)
    }
    return (Double(total) / Double(a.count / 4 * 3), largest)
  }

  private static func said(_ levels: (mean: Double, largest: Int)?) -> String {
    levels.map { String(format: "%.3f levels on average, %d at most", $0.mean, $0.largest) } ?? "not comparable"
  }

  /// A saved step's pixels against a render: the project keeps an image as Float16, a level off at most here and there.
  private static func same(_ levels: (mean: Double, largest: Int)?) -> Bool {
    levels.map { $0.mean < 0.5 && $0.largest <= 2 } ?? false
  }

  /// Whole-look profiles between the Edit screen and `edit_image_look` (part of
  /// `--edit-screen-check`; the list is in `editScreenCheck`). `cube` is a LUT file; `look` goes
  /// back on the screen at the end.
  static func profileLookChecks(
    _ model: CreateModel, edit: EditModel, presets: PresetStore, look: EditOptions, image: CGImage, source: HistoryItem, cube: URL,
    scratch: URL, check: (Bool, String) -> Void
  ) async {
    let agent = LookAgent(model, edit: edit, presets: presets)
    let undoManager = UndoManager()
    undoManager.groupsByEvent = false
    func choose(_ profile: GrainProfile?) {
      undoManager.beginUndoGrouping()
      edit.applyProfile(profile, undoManager: undoManager)
      undoManager.endUndoGrouping()
    }
    /// The screen's look at full size, as Save to History and Export… render it.
    func render() async -> CGImage? {
      try? await EditRenderer().full(source: image, options: edit.options, context: edit.context)
    }
    defer {
      for profile in edit.profiles.profiles where profile.name.hasPrefix("Edit Check") { try? edit.profiles.delete(profile) }
      edit.reset()
      edit.options = look
    }

    // A reference unlike the picture: warmer and flatter.
    var warm = EditOptions.identity
    warm.grade.temperature = 60
    warm.grade.contrast = -0.4
    let referenceURL = scratch.appendingPathComponent("warm reference.png")
    guard let plain = testImage(width: 640, height: 512), let reference = try? await EditPipeline.render(source: plain, options: warm),
          let png = ImageTensor.png(reference), (try? png.write(to: referenceURL)) != nil
    else { return check(false, "the profile checks' reference couldn't be made") }

    // Saved by an agent, chosen on the screen.
    let agentName = "Edit Check Agent"
    let options: [String: Any] = [
      "match": ["tint": 0.6, "contrast": 0.3], "histogram": ["amount": 0.4], "grade": ["brightness": -0.2, "temperature": 6, "saturation": -0.08],
      "lut": ["strength": 0.35], "halation": ["amount": 0.3, "threshold": 0.75, "radius": 40, "warmth": 0.7],
      "vignette": ["amount": 0.14, "softness": 0.6], "lens": ["blur": 2],
      "grain": ["lum": 3.8, "chroma": 4, "size": 1.3, "csize": 1.5, "seed": 21], "off": ["halation"],
    ]
    let made = await agent.look(
      source, ["reference_path": referenceURL.path, "lut": "Cool Phone Night", "options": options, "save_profile": agentName])
    let madePixels = await agent.pixels(made.item)
    let listed = edit.profiles.profile(named: agentName)
    check(
      made.item != nil && made.result["saved_profile_name"] as? String == agentName && listed?.look?.lut?.name == "Cool Phone Night",
      "a look edit_image_look saves with save_profile is in the Edit screen's Profile menu at once, with its LUT\(made.problem)")
    guard let listed, let madeRecord = made.record else { return }

    edit.reset()
    await edit.open(source)
    var other = EditOptions.grainDefaults
    other.grade.contrast = 0.4
    other.vignette.amount = 0.8
    other.grain.seed = 21
    other.off = [.grain]
    edit.options = other
    edit.chooseBuiltInLUT("Golden Hour")
    let before = edit.options
    let beforePixels = await render()
    choose(listed)
    let chosenPixels = await render()
    let chosen = levels(chosenPixels, madePixels), moved = levels(beforePixels, madePixels)
    check(
      edit.options == madeRecord.options && edit.context.digests.lut == madeRecord.lut?.digest
        && edit.context.digests.referenceHistogram == madeRecord.referenceHistogram?.digest && edit.context.referenceLab == madeRecord.referenceLab,
      "choosing it on the Edit screen gives the agent's look: every setting, the LUT and the reference's measurements")
    check(
      same(chosen) && (moved?.mean ?? 0) > 2,
      "the screen renders the agent's pixels with it (\(said(chosen)); \(said(moved)) before it was chosen)")
    check(
      edit.options.off == [.halation] && edit.builtInLUTName == "Cool Phone Night",
      "the section checkboxes come back with it (off: \(edit.options.off.sorted().map(\.rawValue).joined(separator: ", "))) and the LUT menu shows Cool Phone Night")

    // Undo, one step, and Redo.
    let action = undoManager.undoActionName
    undoManager.undo()
    let undone = levels(await render(), beforePixels)
    check(
      action == "Choose Profile" && edit.options == before && edit.builtInLUTName == "Golden Hour" && edit.profile == nil && edit.reference == nil
        && !undoManager.canUndo && undone?.largest == 0,
      "Undo brings the last look back in one step, pixel for pixel (\(said(undone)))")
    undoManager.redo()
    let redone = levels(await render(), chosenPixels)
    check(edit.profile == listed && redone?.largest == 0, "Redo chooses the profile again (\(said(redone)))")

    // Changed on the screen, with a file's LUT, and added to the library: an agent puts it on an
    // edited step, whose own look must not show through.
    do {
      try edit.loadLUT(from: cube)
    } catch {
      return check(false, "the LUT file couldn't be loaded: \(error.localizedDescription)")
    }
    edit.options.lut.strength = 0.6
    edit.options.halation.amount = 0
    edit.options.grade = .init(exposure: 0.2, highlights: 0.1, shadows: -0.1, tint: 4)
    edit.setStage(.halation, on: true)
    edit.setStage(.vignette, on: false)
    let screenName = "Edit Check Screen"
    do {
      try edit.addProfileToLibrary(named: screenName)
    } catch {
      return check(false, "Add to Library… failed with a library profile loaded and changed: \(error.localizedDescription)")
    }
    let screenOptions = edit.options, screenContext = edit.context
    let screenPixels = await render()
    let applied = await agent.look(made.item ?? source, ["profile": screenName, "options": ["grain": ["seed": 21]]])
    let appliedPixels = levels(await agent.pixels(applied.item), screenPixels), apart = levels(screenPixels, madePixels)
    check(
      applied.record?.options == screenOptions && applied.record?.lut?.digest == screenContext.digests.lut
        && applied.record?.referenceLab == screenContext.referenceLab && applied.record?.sourceTensorId == source.tensorId
        && applied.result["reference"] as? String == "warm reference",
      "a look added to the library on the Edit screen replaces an edited step's look through edit_image_look, LUT and reference included\(applied.problem)")
    check(
      same(appliedPixels) && (apart?.mean ?? 0) > 1,
      "edit_image_look saves the screen's pixels with it (\(said(appliedPixels)); \(said(apart)) from the step's own look)")

    // Opened again, then a step with no look of its own: the look goes on whole, reference and all,
    // and is what the library is given.
    if let step = applied.item {
      await edit.open(step)
      let reopened = edit.options, context = edit.context
      await edit.open(source)
      let kept = try? edit.addProfileToLibrary(named: screenName)
      check(
        edit.options == reopened && edit.context == context && edit.reference?.name == "warm reference"
          && kept?.look?.options.match == screenOptions.match && kept?.look?.options.histogram == screenOptions.histogram
          && kept?.look?.reference?.lab == screenContext.referenceLab && kept?.look?.lut == screenContext.lut,
        "a plain step opened after an edited one keeps its look, reference included, and Add to Library… saves all of it")
      if let kept {
        edit.reset()
        edit.applyProfile(kept)
        await edit.open(source)
        check(
          edit.reference?.name == "warm reference" && edit.context.referenceLab == screenContext.referenceLab,
          "a profile's reference stays when another step opens")
      }
      // Picked by hand, it was for the last picture.
      for name in ["Picked photo", EditModel.Reference.stepsInput] {
        edit.reset()
        await edit.setReference(image: reference, name: name)
        let picked = edit.reference?.name
        await edit.open(source)
        check(picked == name && edit.reference == nil && edit.context.referenceLab == nil, "“\(name)” picked as the reference goes when another step opens")
      }
      // Step's Input picked as the reference, saved, and brought back with the edited step.
      let input = await agent.look(source, ["reference_path": referenceURL.path, "options": ["match": ["tint": 0.5]]])
      if let step = input.item {
        await edit.open(step)
        await edit.setReference(image: reference, name: EditModel.Reference.stepsInput)
        if let job = try? edit.save(), let saved = await finished(job, in: model) {
          await edit.open(saved)
          let restored = edit.reference?.name
          await edit.open(source)
          check(restored == EditModel.Reference.stepsInput && edit.reference == nil, "an edited step's Step's Input isn't matched to on another step")
        } else {
          check(false, "a look matched to Step's Input couldn't be saved")
        }
      } else {
        check(false, "a look matched to a reference couldn't be saved\(input.problem)")
      }
      await profileMatchChecks(model, edit: edit, photo: reference, source: source, check: check)
      // The screen's look again, for what follows.
      edit.reset()
      edit.applyProfile(kept)
      edit.options.grain.seed = 21
    }

    // Save Profile… and Open Profile….
    let file = scratch.appendingPathComponent("Edit Check whole look.grain.json")
    do {
      try edit.profileToSave.write(to: file)
      edit.reset()
      edit.options.grain.seed = 21
      try edit.openProfile(at: file)
      let opened = levels(await render(), screenPixels)
      check(
        edit.options == screenOptions && edit.context == screenContext && opened?.largest == 0,
        "Save Profile… and Open Profile… give the whole look back, pixel for pixel (\(said(opened)))")
    } catch {
      check(false, "the whole look's file failed: \(error.localizedDescription)")
    }

    // What a call passes wins, and only what it passes.
    let won = await agent.look(
      source, ["profile": agentName, "lut": "Golden Hour", "options": ["vignette": ["amount": 0.05], "lut": ["strength": 0.5], "off": [String]()]])
    var expected = madeRecord.options
    expected.vignette.amount = 0.05
    expected.lut = EditOptions.LUTRef(name: "Golden Hour", digest: BuiltInLUTs.table("Golden Hour")?.digest, strength: 0.5)
    expected.off = []
    expected.grain.seed = EditOptions.identity.grain.seed
    check(won.record?.options == expected, "a LUT and options passed with a profile win over it, and the rest stays the profile's\(won.problem)")

    // A taken name.
    let taken = await agent.look(source, ["options": ["grade": ["exposure": 0.1]], "save_profile": agentName])
    check(
      taken.error?.contains("replace_profile") == true && edit.profiles.profile(named: agentName) == listed,
      "save_profile refuses a name in the library and leaves its profile alone (\(taken.error ?? "no error"))")
    let replaced = await agent.look(source, ["options": ["grade": ["exposure": 0.1]], "save_profile": agentName, "replace_profile": true])
    check(
      replaced.item != nil && edit.profiles.profile(named: agentName)?.look?.options.grade.exposure == 0.1
        && edit.profiles.profiles.count { $0.name.hasPrefix(agentName) } == 1,
      "with replace_profile it replaces that profile\(replaced.problem)")

    // The look off, and a match to the step's input on a step that has none.
    let off = await agent.look(source, ["options": ["look_off": true]])
    if let step = off.item {
      let on = await agent.look(step, ["profile": screenName])
      check(on.record?.options.lookOff == false && on.record?.options.lut.strength == 0.6, "a whole look turns the look on over a step saved with it off\(on.problem)")
    } else {
      check(false, "a step with the look off couldn't be saved\(off.problem)")
    }
    var input = EditOptions.identity
    input.match = .init(target: .original, tint: 0.5)
    input.vignette.amount = 0.2
    let entries = model.history.items.filter { $0.isEntry && $0.hasImage }
    var bare: HistoryItem?
    for entry in entries where bare == nil {
      if await model.originalImage(for: entry, in: model.history.project) == nil { bare = entry }
    }
    if let bare, (try? edit.profiles.save(GrainProfile.saving(name: "Edit Check Input", options: input, context: .empty))) != nil {
      let without = await agent.look(bare, ["profile": "Edit Check Input"])
      check(
        without.record?.options.match.matchesLab == false && without.record?.options.vignette.amount == 0.2
          && (without.result["notes"] as? [String])?.contains { $0.contains("step's input") } == true,
        "a profile matching to the step's input leaves that match off, with a note, on a step made from no image\(without.problem)")
      let asked = await agent.look(bare, ["profile": "Edit Check Input", "options": ["match": ["tint": 0.4]]])
      let named = await agent.look(bare, ["profile": "Edit Check Input", "options": ["match": ["target": "original"], "histogram": ["amount": 0]]])
      check(named.item != nil && named.record?.options.match.matchesLab == false, "naming the target without an amount doesn't ask for the match\(named.problem)")
      check(asked.error?.contains("no input image") == true, "asked for in the call itself, it's refused (\(asked.error ?? "no error"))")
    } else {
      check(false, "there's no entry made from no image to check the step's input on")
    }
    profileTimings(check: check)
  }

  /// A profile's match through opening other steps and adding the look again under its name: the
  /// match saved is the one it had, on a step made from no image too.
  private static func profileMatchChecks(_ model: CreateModel, edit: EditModel, photo: CGImage, source: HistoryItem, check: (Bool, String) -> Void) async {
    var bare: HistoryItem?, made: HistoryItem?
    for item in model.history.items where item.hasImage && !item.isVideo && !item.isSketch && item.sidecar.edit == nil {
      if await model.originalImage(for: item, in: model.history.project) == nil { bare = bare ?? item } else { made = made ?? item }
    }
    guard let bare, let made else {
      return check(false, "the project needs a step made from an image and one made from none (\(made == nil ? "no first" : "no second"))")
    }
    let name = "Edit Check Match"
    func setAmounts() {
      edit.options.match.tint = 0.5
      edit.options.match.contrast = 0.2
      edit.options.histogram.amount = 0.3
    }
    /// The match in the library after adding the screen's look under the profile's name again.
    func addedAgain(after item: HistoryItem) async -> GrainProfile.Look? {
      await edit.open(item)
      return try? edit.addProfileToLibrary(named: name).look
    }
    func isSame(_ a: GrainProfile.Look?, _ b: GrainProfile.Look?) -> Bool {
      a != nil && a?.options.match == b?.options.match && a?.options.histogram == b?.options.histogram && a?.reference == b?.reference
    }

    await edit.open(made)
    edit.reset()
    await edit.setReference(image: photo, name: "Picked photo")
    setAmounts()
    let photoLook = try? edit.addProfileToLibrary(named: name).look
    let photoOnBare = await addedAgain(after: bare), photoOnMade = await addedAgain(after: made)
    check(
      photoLook?.reference?.name == "Picked photo" && photoLook?.options.match.tint == 0.5 && isSame(photoOnBare, photoLook) && isSame(photoOnMade, photoLook)
        && edit.context.referenceLab == photoLook?.reference?.lab,
      "a photo picked by hand and added to the library stays on other steps, and adding again saves the same match")

    // Another photo tried on this step only, never saved.
    await edit.setReference(image: made.tensorId == source.tensorId ? photo : edit.image ?? photo, name: "Another photo")
    let anotherOnBare = await addedAgain(after: bare)
    check(
      isSame(anotherOnBare, photoLook) && edit.reference?.name == "Picked photo",
      "a photo picked over the profile's goes when another step opens, and the profile's comes back")

    await edit.open(made)
    edit.reset()
    guard let input = edit.original, let image = input.image else { return check(false, "the step's input wasn't measured") }
    await edit.setReference(image: image, name: EditModel.Reference.stepsInput, tensorId: input.tensorId)
    setAmounts()
    let inputLook = try? edit.addProfileToLibrary(named: name).look
    let inputOnBare = await addedAgain(after: bare)
    let note = edit.note, bareLab = edit.context.referenceLab
    check(
      inputLook?.options.match.target == .original && inputLook?.options.match.tint == 0.5 && isSame(inputOnBare, inputLook)
        && bareLab == nil && note == GrainProfile.noInputNote("this image"),
      "a profile matched to Step's Input is off, with a note, on a step made from no image, and adding again there keeps its match (\(note ?? "no note"))")
    let inputOnMade = await addedAgain(after: made)
    check(
      isSame(inputOnMade, inputLook) && edit.context.referenceLab != nil && edit.context.referenceLab == edit.original?.lab && edit.note == nil,
      "on a step that has one, it's matched to that step's own")
  }

  /// How long the library keeps the main thread with the largest LUT a profile can hold, and with
  /// twenty of the usual size: each of reading the folder, saving and renaming stays within
  /// `limit`, past which the screen would be seen to stop.
  private static func profileTimings(check: (Bool, String) -> Void) {
    let limit = 100.0
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Atelier profile timings \(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    func milliseconds(_ body: () throws -> Void) rethrows -> Double {
      let start = ContinuousClock.now
      try body()
      return (ContinuousClock.now - start) / .milliseconds(1)
    }
    func profile(_ name: String, size: Int) -> GrainProfile {
      let table = CubeLUT.bake(size: size, name: name) { _ in }
      var options = EditOptions.identity
      options.lut = EditOptions.LUTRef(name: table.name, digest: table.digest, strength: 1)
      return GrainProfile.saving(name: name, options: options, context: EditPipeline.Context(lut: table))
    }
    for (count, size) in [(1, 129), (20, 33)] {
      let store = GrainProfileStore(directory: folder.appendingPathComponent("\(size)"))
      let profiles = (1...count).map { profile("Timing \($0)", size: size) }
      do {
        var save = 0.0
        for profile in profiles { save = max(save, try milliseconds { try store.save(profile) }) }
        let read = milliseconds { store.reload() }
        let rename = try milliseconds { try store.rename("Timing 1", to: "Timed") }
        check(
          store.profiles.count == count && max(save, read, rename) <= limit,
          String(format: "%d profile%@ with a %d³ LUT: read in %.0f ms, one saved in %.0f ms and renamed in %.0f ms (at most %.0f)", count, count == 1 ? "" : "s", size, read, save, rename, limit))
      } catch {
        check(false, "the timing profiles couldn't be saved: \(error.localizedDescription)")
      }
    }
  }

  /// A whole look on a step with a crop and strokes, by an agent and on the screen: the look
  /// changes, the crop and strokes stay (part of `--edit-tools-check`). Leaves `saved` open, reset.
  static func profileRetouchChecks(_ model: CreateModel, edit: EditModel, presets: PresetStore, saved: HistoryItem, check: (Bool, String) -> Void) async {
    let agent = LookAgent(model, edit: edit, presets: presets)
    let name = "Edit Tools Check Look"
    var options = EditOptions.identity
    options.vignette.amount = 0.5
    options.grade.temperature = 25
    let table = BuiltInLUTs.table("Cool Phone Night")
    options.lut = EditOptions.LUTRef(name: table?.name, digest: table?.digest, strength: 0.5)
    guard let profile = try? edit.profiles.add(GrainProfile.saving(name: name, options: options, context: EditPipeline.Context(lut: table))),
          let record = saved.sidecar.edit
    else { return check(false, "the whole-look profile couldn't be added to the library") }
    defer { try? edit.profiles.delete(profile) }

    let answer = await agent.look(saved, ["profile": profile.name])
    let pixels = await agent.pixels(answer.item)
    check(
      answer.record?.options.vignette.amount == 0.5 && answer.record?.lut?.digest == table?.digest && answer.record?.crop == record.crop
        && answer.record?.heal?.digest == record.heal?.digest && record.heal != nil,
      "a whole look through edit_image_look keeps the step's crop and Heal strokes\(answer.problem)")

    await edit.open(saved)
    await edit.settleHeal()
    edit.options.grain.seed = EditOptions.identity.grain.seed
    let retouch = edit.retouch
    edit.applyProfile(profile)
    let exported = (try? await edit.exportPNG()).flatMap { ImageLoader.image(from: $0) }
    let difference = levels(exported, pixels)
    check(
      edit.retouch == retouch && !retouch.heal.isEmpty && exported?.width == edit.outputSize?.width && same(difference),
      "choosing it on the Edit screen keeps the crop and Heal strokes, and exports the pixels the agent saved (\(said(difference)))")
    edit.reset()
  }
}
#endif
