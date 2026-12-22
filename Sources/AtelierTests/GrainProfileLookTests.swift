@testable import Atelier
import CoreGraphics
import Foundation
import Testing

/// Profiles that hold a whole look (`GrainProfile.Look`): their file, how they and older ones go on
/// a picture, and how the Edit screen and `edit_image_look` save and take them.
struct GrainProfileLookTests {
  /// A look with no setting at its default, matched to the step's input.
  private static let options = EditOptions(
    match: .init(target: .original, tint: 0.5, saturation: 0.25, brightness: 0.1, contrast: 0.2, colour: 0.6),
    histogram: .init(amount: 0.4, space: .rgb),
    grade: .init(exposure: 0.5, brightness: 0.2, highlights: -0.4, shadows: 0.3, temperature: -20, tint: 6, contrast: 0.1, saturation: -0.2, vibrance: 0.3),
    lut: .init(name: "Film", digest: "stale", strength: 0.7),
    halation: .init(amount: 0.3, threshold: 0.7, radius: 30, warmth: 0.9),
    lens: .init(motion: 18, angle: 10, blur: 2),
    vignette: .init(amount: 0.4, size: 0.6, softness: 0.3),
    grain: .init(lum: 11, size: 1.3, chroma: 3.5, csize: 2.4, real: 1.4, seed: 42),
    off: [.grain, .match], lookOff: true)

  private static let table = Edit.LUTTable(
    name: "Film", size: 3, values: (0..<81).map { Float($0) / 81 }, domainMin: [0, 0.1, 0], domainMax: [1, 1, 0.9])

  /// Everything a look renders with.
  private static func context(lut: Edit.LUTTable? = table) -> EditPipeline.Context {
    let ramp = (0..<HistogramMatch.levels).map { Double($0 + 1) / Double(HistogramMatch.levels) }
    return EditPipeline.Context(
      refWidth: 1080, curve: [0.8, 1, 0.9, 0.7], refStats: .init(m: [100, 90, 80], s: [40, 41, 42]),
      realNoise: .init(patch: 4, count: 2, curve: [2, 3, 3, 2], data: Data((0..<96).map { UInt8($0) })),
      referenceLab: .init(mean: [50.123456789, 1, -2], std: [20, 5, 6]),
      referenceHistogram: .init(luma: ramp, red: ramp.map { $0 * $0 }, green: ramp, blue: ramp), lut: lut)
  }

  /// `options` matched to a reference instead.
  private static var referenceOptions: EditOptions {
    var options = options
    options.match.target = .reference
    return options
  }

  private static func profile(_ options: EditOptions = options, context: EditPipeline.Context = context()) -> GrainProfile {
    GrainProfile.saving(
      name: "Night", source: "ref.jpg", created: "2026-12-22", options: options, context: context, referenceName: "ref.jpg")
  }

  /// What a user's profile from before whole looks holds, as its file has it.
  private static let oldFile = """
  {
   "type": "grain-profile",
   "version": 1,
   "name": "Old phone",
   "source": null,
   "created": "2026-11-26",
   "refWidth": 1440,
   "settings": {
    "blur": 2.0,
    "motion": 0.0,
    "angle": 0.0,
    "lum": 3.8,
    "chroma": 4.0,
    "size": 1.3,
    "csize": 1.5,
    "colour": 0.0,
    "tint": 0.0,
    "expo": 0.0,
    "real": 0.0
   },
   "curve": null,
   "refStats": null,
   "real": null
  }
  """

  /// Every number, name and flag in a JSON object, by its path.
  private static func leaves(_ value: Any, _ path: String = "") -> [String: String] {
    if let object = value as? [String: Any] {
      return object.reduce(into: [:]) { $0.merge(leaves($1.value, path.isEmpty ? $1.key : "\(path).\($1.key)")) { $1 } }
    }
    return [path: "\(value)"]
  }

  private static func leaves(of options: EditOptions) throws -> [String: String] {
    leaves(try JSONSerialization.jsonObject(with: JSONEncoder().encode(options)))
  }

  private static func file(_ profile: GrainProfile) throws -> [String: Any] {
    try #require(try JSONSerialization.jsonObject(with: profile.encoded()) as? [String: Any])
  }

  // MARK: File

  /// Every setting `EditOptions` encodes, found by walking its encoding so that one added later is
  /// covered: each is away from its default here, each but the seed and the Look checkbox is in
  /// the file, and each comes back on another picture.
  @Test func everySettingRoundTrips() throws {
    let set = try Self.leaves(of: Self.options)
    let defaults = try [EditOptions.identity, EditOptions.grainDefaults].map { try Self.leaves(of: $0) }
    for (path, value) in set {
      #expect(defaults.allSatisfy { $0[path] != value }, "\(path) is at a default, so the round trip wouldn't show it lost")
    }
    let profile = Self.profile()
    let data = try profile.encoded()
    let atelier = try #require(try Self.file(profile)["atelier"] as? [String: Any])
    let written = Self.leaves(try #require(atelier["look"]))
    let left: Set = ["grain.seed", "lookOff", "lut.name", "lut.digest"]
    #expect(Set(written.keys) == Set(set.keys).subtracting(left))
    for (path, value) in written { #expect(value == set[path], "\(path)") }

    let read = try GrainProfile.decoded(from: data)
    #expect(read == profile)
    #expect(try read.encoded() == data)
    var picture = EditOptions.grainDefaults
    picture.grain.seed = 99
    let applied = read.applied(to: picture, context: .empty)
    var expected = Self.options
    expected.grain.seed = 99
    expected.lookOff = false
    expected.lut.digest = Self.table.digest
    #expect(applied.options == expected)
    #expect(applied.context.lut == Self.table && applied.context.digests.lut == Self.table.digest)
    #expect(applied.context.realNoise == Self.context().realNoise && applied.context.refStats == Self.context().refStats)
    #expect(applied.context.curve == Self.context().curve && applied.context.refWidth == 1080)
  }

  /// A match to a reference brings its measurements, exactly, and its name; one to the step's input
  /// brings none, as each picture's own input is measured; and a reference nothing matches to
  /// isn't kept.
  @Test func referenceTravelsAsMeasurements() throws {
    let profile = try GrainProfile.decoded(from: Self.profile(Self.referenceOptions).encoded())
    #expect(profile.look?.reference?.name == "ref.jpg")
    let applied = profile.applied(to: .identity, context: .empty)
    #expect(applied.context.referenceLab == Self.context().referenceLab)
    #expect(applied.context.referenceHistogram == Self.context().referenceHistogram)
    #expect(applied.options.match == Self.referenceOptions.match)

    #expect(Self.profile().look?.reference == nil)
    var unmatched = Self.referenceOptions
    unmatched.match = .init(target: .reference, colour: 0.6)
    unmatched.histogram.amount = 0
    #expect(Self.profile(unmatched).look?.reference == nil)
    // Amounts with nothing measured render nothing, and would make edit_image_look ask for a reference.
    let lost = Self.profile(Self.referenceOptions, context: EditPipeline.Context(lut: Self.table))
    #expect(lost.look?.options.match.matchesLab == false && lost.look?.options.histogram.isIdentity == true)
    #expect(lost.look?.options.match.colour == 0.6)
  }

  /// grain.py's part of the file is what a profile without a look writes, byte for byte, with the
  /// look after it, so grain.py, Grain Studio and an earlier Atelier, which take the keys they know
  /// by name, read it as before.
  @Test func earlierReadersFindGrainPysKeysUnchanged() throws {
    let profile = Self.profile(Self.referenceOptions)
    var plain = profile
    plain.look = nil
    let text = String(decoding: try profile.encoded(), as: UTF8.self)
    let old = String(decoding: try plain.encoded(), as: UTF8.self)
    #expect(text.hasPrefix(String(old.dropLast(2)) + ",\n \"atelier\": {\n"))
    let object = try Self.file(profile)
    let keys: Set = ["type", "version", "name", "source", "created", "refWidth", "settings", "curve", "refStats", "real"]
    #expect(Set(object.keys) == keys.union(["atelier"]))
    #expect(object["version"] as? Int == 1)
    let settings: Set = ["blur", "motion", "angle", "lum", "chroma", "size", "csize", "colour", "tint", "expo", "real"]
    #expect(Set(try #require(object["settings"] as? [String: Any]).keys) == settings)
    #expect(profile.settings.lum == 11 && profile.settings.expo == 0.5 && profile.settings.tint == 6 && profile.settings.colour == 0.6)
    // Written through JSONEncoder, it's the same profile.
    #expect(try GrainProfile.decoded(from: JSONEncoder().encode(profile)) == profile)
  }

  /// A damaged or oversized LUT, or damaged measurements, refuse the profile and say what's wrong.
  @Test func damagedLooksAreRefused() throws {
    let whole = try Self.file(Self.profile(Self.referenceOptions))
    func refusal(_ part: String, _ change: (inout [String: Any]) -> Void) throws -> GrainProfile.LookError? {
      var object = whole
      var atelier = try #require(object["atelier"] as? [String: Any])
      var changed = try #require(atelier[part] as? [String: Any])
      change(&changed)
      atelier[part] = changed
      object["atelier"] = atelier
      let data = try JSONSerialization.data(withJSONObject: object)
      do {
        _ = try GrainProfile.decoded(from: data)
        return nil
      } catch {
        return error as? GrainProfile.LookError
      }
    }
    #expect(try refusal("lut") { _ in } == nil)
    let short = try refusal("lut") { $0["data"] = Self.table.data.dropLast(2).base64EncodedString() }
    #expect(short == .lutLength(name: "Film", size: 3, bytes: 160))
    #expect(short?.localizedDescription == "The profile's LUT “Film” is damaged: a 3³ table is 162 bytes, and it has 160.")
    #expect(try refusal("lut") { $0["data"] = (Self.table.data + Data(count: 1_000)).base64EncodedString() } == .lutLength(name: "Film", size: 3, bytes: 1_162))
    let oversized = try refusal("lut") { $0["size"] = 200 }
    #expect(oversized == .lutSize(200))
    #expect(oversized?.localizedDescription == "The profile's LUT can't be used: its size, 200, isn't one Atelier takes (2 to 129).")
    for size in [1, 0, -3, Int.max] { #expect(try refusal("lut") { $0["size"] = size } == .lutSize(size)) }
    #expect(try refusal("lut") { $0["data"] = "not base64!" } == .lut)
    #expect(try refusal("lut") { $0["data"] = nil } == .lut)
    #expect(try refusal("lut") { $0["domainMax"] = [1, 0.1, 1] } == .lutDomain("Film"))
    #expect(try refusal("lut") { $0["domainMin"] = [0, 0] } == .lutDomain("Film"))
    #expect(try refusal("reference") { $0["lab"] = ["mean": [1, 2], "std": [1, 2, 3]] } == .reference)
    #expect(try refusal("reference") { $0["histogram"] = ["luma": [0.5, 1], "red": [1], "green": [1], "blue": [1]] } == .reference)

    var noSettings = whole
    noSettings["atelier"] = ["version": 1]
    #expect(throws: GrainProfile.LookError.settings) { try GrainProfile.decoded(from: JSONSerialization.data(withJSONObject: noSettings)) }
    // A later version's unknown settings are skipped, and null is no whole look.
    var none = whole
    none["atelier"] = NSNull()
    #expect(try GrainProfile.decoded(from: JSONSerialization.data(withJSONObject: none)).look == nil)
    #expect(try refusal("look") { $0["bloom"] = ["amount": 1] } == nil)
  }

  // MARK: Applying

  /// An older profile over a graded look changes grain.py's settings and the grain data, nothing else.
  @Test func anOlderProfileChangesOnlyWhatItHolds() throws {
    let old = try GrainProfile.decoded(from: Data(Self.oldFile.utf8))
    #expect(old.look == nil)
    #expect(try String(decoding: old.encoded(), as: UTF8.self) == Self.oldFile)
    let applied = old.applied(to: Self.referenceOptions, context: Self.context())
    var expected = Self.referenceOptions
    expected.lens = .init(motion: 0, angle: 0, blur: 2)
    expected.grain = .init(lum: 3.8, size: 1.3, chroma: 4, csize: 1.5, real: 0, seed: 42)
    expected.match.colour = 0
    expected.grade.tint = 0
    expected.grade.exposure = 0
    #expect(applied.options == expected)
    var context = Self.context()
    context.refWidth = 1440
    context.curve = nil
    context.refStats = nil
    context.realNoise = nil
    #expect(applied.context == context)
  }

  /// A whole look with nothing set clears what was there, its LUT included; the seed stays.
  @Test func aNeutralLookClearsTheLastOne() throws {
    let neutral = try GrainProfile.decoded(from: Self.profile(.identity, context: .empty).encoded())
    let applied = neutral.applied(to: Self.referenceOptions, context: Self.context())
    var expected = EditOptions.identity
    expected.grain.seed = 42
    #expect(applied.options == expected && applied.options.isIdentity)
    #expect(applied.context == .empty)
  }

  /// A file changed in grain.py or Grain Studio, which write only `settings`, shows the change.
  @Test func grainPysSettingsWinOverTheLooks() throws {
    var profile = Self.profile()
    profile.settings.lum = 30
    profile.settings.expo = -1
    let applied = try GrainProfile.decoded(from: profile.encoded()).applied(to: .identity, context: .empty).options
    #expect(applied.grain.lum == 30 && applied.grade.exposure == -1 && applied.grade.temperature == -20 && applied.grain.size == 1.3)
  }

  /// The layers edit_image_look puts over the profile (`options`) win key by key, and what they
  /// leave out stays the profile's.
  @Test func passedValuesWinOverTheProfile() throws {
    let base = Self.profile(Self.referenceOptions).applied(to: .identity, context: .empty).options
    let passed = try AgentTools.lookOptions(
      ["grade": ["temperature": 40], "lut": ["strength": 0.2], "vignette": ["amount": 0], "grain": ["blur": 5], "off": [String](), "look_off": true],
      over: base)
    #expect(passed.grade.temperature == 40 && passed.lut.strength == 0.2 && passed.vignette.amount == 0 && passed.lens.blur == 5)
    #expect(passed.off.isEmpty && passed.lookOff)
    #expect(passed.lut.name == "Film" && passed.lut.digest == Self.table.digest)
    #expect(passed.grade.brightness == base.grade.brightness && passed.vignette.softness == base.vignette.softness)
    #expect(passed.halation == base.halation && passed.match == base.match && passed.lens.motion == base.lens.motion)
    #expect(try AgentTools.lookOptions(nil, over: base) == base)

    #expect(AgentTools.asksToMatch(["match": ["target": "original"]]) && AgentTools.asksToMatch(["histogram": ["amount": 1]]))
    #expect(!AgentTools.asksToMatch(["match": ["colour": 1], "grade": ["tint": 1]]) && !AgentTools.asksToMatch(nil))
  }

  // MARK: Library

  @MainActor
  private static func library(_ body: (GrainProfileStore) throws -> Void) throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "GrainProfileLookTests-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    try body(GrainProfileStore(directory: folder))
  }

  /// The library keeps the look through saving, renaming and reading again, and says which files
  /// it couldn't read.
  @MainActor @Test func theLibraryKeepsLooks() throws {
    try Self.library { store in
      try store.save(Self.profile())
      #expect(store.profile(named: "Night") == Self.profile())
      try store.rename("Night", to: "Dusk")
      store.reload()
      #expect(store.profile(named: "Dusk")?.look == Self.profile().look && store.unreadable.isEmpty)
      let damaged = String(decoding: try Self.profile().encoded(), as: UTF8.self).replacingOccurrences(of: "\"size\": 3,", with: "\"size\": 500,")
      try Data(damaged.utf8).write(to: store.directory.appending(path: "Bad.grain.json"))
      store.reload()
      #expect(store.profiles.map(\.name) == ["Dusk"])
      #expect(store.unreadable.map(\.file) == ["Bad.grain.json"] && store.unreadable[0].reason.contains("500"))
    }
  }

  /// An agent's `save_profile` replaces a profile only with `replace_profile`, as does
  /// `save_profile_to` in the library's folder, whose file is listed at once.
  @MainActor @Test func agentsReplaceAProfileOnlyWhenAskedTo() throws {
    try Self.library { store in
      @MainActor func save(_ arguments: [String: Any], _ options: EditOptions = Self.options) throws -> [String: Any] {
        guard let destination = try AgentTools.profileDestination(arguments, library: store) else { return [:] }
        return try AgentTools.saveProfile(to: destination, library: store, replaces: arguments["replace_profile"] as? Bool == true) { name in
          GrainProfile.saving(name: name ?? "Own", options: options, context: Self.context())
        }
      }
      #expect(try save([:]).isEmpty)
      #expect(try save(["save_profile": " Night "])["saved_profile_name"] as? String == "Night")
      let first = store.profile(named: "Night")
      #expect(first?.look?.lut == Self.table)
      do {
        _ = try save(["save_profile": "Night"], .identity)
        Issue.record("a taken name was replaced")
      } catch {
        #expect(error.localizedDescription.contains("“Night”") && error.localizedDescription.contains("replace_profile"))
      }
      #expect(store.profile(named: "Night") == first)
      _ = try save(["save_profile": "Night", "replace_profile": true], .identity)
      #expect(store.profiles.count == 1 && store.profile(named: "Night")?.look?.options.isIdentity == true)

      let path = store.directory.appending(path: "Dusk.grain.json").path
      let written = try save(["save_profile_to": path])
      #expect(written["saved_profile_name"] as? String == "Dusk" && store.profiles.map(\.name) == ["Dusk", "Night"])
      #expect(throws: AgentTools.ToolError.self) { try save(["save_profile_to": path]) }
      #expect(try save(["save_profile_to": store.directory.path])["saved_profile_name"] as? String == "Own")
      #expect(throws: AgentTools.ToolError.self) { try save(["save_profile_to": store.directory.path]) }
      #expect(store.profiles.map(\.name) == ["Dusk", "Night", "Own"])
      #expect(throws: AgentTools.ToolError.self) { try save(["save_profile": "A", "save_profile_to": path]) }
      for name in ["", "  ", ".hidden", "two\nlines", String(repeating: "x", count: 201)] {
        #expect(throws: AgentTools.ToolError.self) { try save(["save_profile": name]) }
      }
      #expect(throws: AgentTools.ToolError.self) { try save(["save_profile": "B", "replace_profile": "yes"]) }
    }
  }

  /// list_grain_profiles says what a whole look holds by name, never its data or a seed.
  @MainActor @Test func listingNamesTheLook() throws {
    let summary = AgentTools.profileSummary(Self.profile(Self.referenceOptions))
    #expect(summary["whole_look"] as? Bool == true && summary["reference"] as? String == "ref.jpg")
    let lut = try #require(summary["lut"] as? [String: Any])
    #expect(lut["name"] as? String == "Film" && lut["size"] as? Int == 3 && lut["strength"] as? Double == 0.7 && lut["built_in"] as? Bool == false)
    let look = try #require(summary["look"] as? [String: Any])
    #expect((look["grain"] as? [String: Any])?["seed"] == nil && (look["grain"] as? [String: Any])?["lum"] as? Double == 11)
    // It goes back in as `options`.
    #expect(try AgentTools.lookOptions(look, over: .identity).grade == Self.options.grade)
    let text = String(decoding: try JSONSerialization.data(withJSONObject: summary), as: UTF8.self)
    #expect(text.count < 3_000 && text.contains("off: match grain"))
    let old = AgentTools.profileSummary(GrainProfile(name: "Old"))
    #expect(old["whole_look"] as? Bool == false && old["look"] == nil && old["lut"] == nil)
  }

  // MARK: Edit screen

  private static func picture() throws -> CGImage {
    try CanvasRefineTests.pattern(width: 64, height: 48)
  }

  /// One undo step per event, as the window's undo manager has them.
  @MainActor private static func step(_ undoManager: UndoManager, _ change: () throws -> Void) rethrows {
    undoManager.beginUndoGrouping()
    defer { undoManager.endUndoGrouping() }
    try change()
  }

  /// Choosing a profile replaces the look, LUT, file LUT and checkboxes, turns the look on, and is
  /// one undo step that brings them all back; the crop and seed are the picture's.
  @MainActor @Test func choosingAProfileIsOneUndoStep() throws {
    let edit = EditModel()
    let undoManager = UndoManager()
    undoManager.groupsByEvent = false
    edit.open(image: try Self.picture(), name: "Test")
    edit.setCrop(Edit.Crop(x: 0, y: 0, width: 32, height: 24), undoManager: nil)
    var graded = EditOptions.grainDefaults
    graded.grade.contrast = 0.3
    graded.halation.amount = 0.8
    graded.grain.seed = 5
    graded.off = [.lens]
    graded.lookOff = true
    edit.options = graded
    #expect(edit.chooseBuiltInLUT("Golden Hour"))
    let before = edit.options, contextBefore = edit.context

    let night = Self.profile(Self.referenceOptions)
    Self.step(undoManager) { edit.applyProfile(night, undoManager: undoManager) }
    var expected = Self.referenceOptions
    expected.grain.seed = 5
    expected.lookOff = false
    expected.lut.digest = Self.table.digest
    #expect(edit.options == expected && edit.options.off == [.grain, .match])
    #expect(edit.context == Self.context() && edit.lut == Self.table && edit.fileLUT == Self.table)
    #expect(edit.reference?.name == "ref.jpg" && edit.reference?.isProfile == true && !edit.canMatchReference)
    #expect(edit.profile == night && edit.effectiveCrop?.width == 32)
    // Saved again as it is, it's the same profile.
    #expect(edit.profileToSave == night)

    edit.options.grade.contrast = -0.5
    #expect(undoManager.canUndo && undoManager.undoActionName == "Choose Profile")
    undoManager.undo()
    #expect(edit.options == before && edit.context == contextBefore && edit.profile == nil)
    #expect(edit.builtInLUTName == "Golden Hour" && edit.fileLUT == nil && edit.reference == nil)
    #expect(edit.effectiveCrop?.width == 32 && !undoManager.canUndo)
    undoManager.redo()
    #expect(edit.profile == night && edit.lut == Self.table && edit.options.grade.contrast == -0.5)

    // Another picture: the step would act on the last one's look.
    edit.open(image: try Self.picture(), name: "Other")
    #expect(!undoManager.canUndo && edit.reference?.isProfile == true)
  }

  /// An older profile on the screen leaves the grade, LUT and checkboxes alone; a whole look with
  /// no LUT takes the LUT off but keeps the file's in the menu; None keeps every setting.
  @MainActor @Test func olderProfilesAndNoneOnTheScreen() throws {
    let edit = EditModel()
    edit.open(image: try Self.picture(), name: "Test")
    edit.applyProfile(Self.profile(Self.referenceOptions))
    edit.applyProfile(try GrainProfile.decoded(from: Data(Self.oldFile.utf8)))
    #expect(edit.options.grain.lum == 3.8 && edit.options.grade.temperature == -20 && edit.lut == Self.table)
    #expect(edit.options.off == [.grain, .match] && edit.reference?.name == "ref.jpg")
    let options = edit.options
    edit.applyProfile(nil)
    #expect(edit.options == options && edit.lut == Self.table && edit.context.realNoise == nil)
    edit.applyProfile(Self.profile(.identity, context: .empty))
    #expect(edit.lut == nil && edit.options.lut.name == nil && edit.fileLUT == Self.table && edit.options.off.isEmpty)
    #expect(edit.reference == nil, "the last profile's reference goes with it")
  }

  /// A library profile changed on the screen is saved under its name again, and a damaged file
  /// leaves the look as it is.
  @MainActor @Test func aChangedLibraryProfileSavesAgain() throws {
    let edit = EditModel()
    edit.open(image: try Self.picture(), name: "Test")
    let name = "GrainProfileLookTests \(UUID().uuidString)"
    edit.options.grade.contrast = 0.2
    try edit.addProfileToLibrary(named: name)
    defer { if let saved = edit.profiles.profile(named: name) { try? edit.profiles.delete(saved) } }
    #expect(edit.profileIsInLibrary)
    edit.options.grade.contrast = 0.4
    #expect(edit.profileIsInLibrary, "Rename and Delete stay on the profile chosen")
    try edit.addProfileToLibrary(named: name)
    edit.profiles.reload()
    #expect(edit.profiles.profile(named: name)?.look?.options.grade.contrast == 0.4 && edit.profileIsInLibrary)

    let damaged = FileManager.default.temporaryDirectory.appending(path: "damaged-\(UUID().uuidString).grain.json")
    defer { try? FileManager.default.removeItem(at: damaged) }
    let text = String(decoding: try Self.profile().encoded(), as: UTF8.self).replacingOccurrences(of: "\"size\": 3,", with: "\"size\": 130,")
    try Data(text.utf8).write(to: damaged)
    let options = edit.options
    #expect(throws: GrainProfile.LookError.lutSize(130)) { try edit.openProfile(at: damaged) }
    #expect(edit.options == options && edit.profile?.name == name)
  }
}
