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

  /// Every setting `value` stores, by its path: its own properties and those of the types in it,
  /// not what a coder says they are.
  private static func fields(_ value: Any, _ path: String = "") -> Set<String> {
    let mirror = Mirror(reflecting: value)
    guard mirror.displayStyle == .struct, !mirror.children.isEmpty, !(value is any Collection) else { return [path] }
    return mirror.children.reduce(into: []) { found, child in
      let name = child.label ?? "?"
      found.formUnion(fields(child.value, path.isEmpty ? name : "\(path).\(name)"))
    }
  }

  private static func file(_ profile: GrainProfile) throws -> [String: Any] {
    try #require(try JSONSerialization.jsonObject(with: profile.encoded()) as? [String: Any])
  }

  // MARK: File

  /// Every setting `EditOptions` stores, found by reflection so that one added later, or left out of
  /// its coding, is covered: each is encoded, each is away from its default here, each but the seed and the Look checkbox is in
  /// the file, and each comes back on another picture.
  @Test func everySettingRoundTrips() throws {
    let set = try Self.leaves(of: Self.options)
    #expect(Set(set.keys) == Self.fields(Self.options))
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
    for bits: UInt16 in [0x7E00, 0x7C00, 0xFC00] {
      // Not a number, infinity and minus infinity, in place of the last entry.
      let entry = withUnsafeBytes(of: bits.littleEndian) { Data($0) }
      #expect(try refusal("lut") { $0["data"] = (Self.table.data.dropLast(2) + entry).base64EncodedString() } == .lutValues("Film"))
    }
    #expect(try refusal("lut") { $0["domainMax"] = [1, 1e300, 1] } == .lutDomain("Film"))
    #expect(try refusal("lut") { $0["domainMax"] = [1, 0.1, 1] } == .lutDomain("Film"))
    #expect(try refusal("lut") { $0["domainMin"] = [0, 0] } == .lutDomain("Film"))
    #expect(try refusal("reference") { $0["lab"] = ["mean": [1, 2], "std": [1, 2, 3]] } == .reference)
    #expect(try refusal("reference") { $0["lab"] = ["mean": [1e300, 2, 3], "std": [1, 2, 3]] } == .reference)
    #expect(try refusal("reference") { $0["histogram"] = ($0["histogram"] as? [String: Any])?.merging(["red": [Double](repeating: 1e300, count: 256)]) { $1 } } == .reference)
    #expect(try refusal("look") { $0["lens"] = ["blur": 1e300] } == .settings)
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

  /// A LUT entry past what Float16 holds is kept at its largest, so a saved profile opens again.
  @Test func hugeLUTEntriesStayNumbers() throws {
    var values = Self.table.values
    values[0] = 1e6
    values[1] = -.infinity
    let huge = Edit.LUTTable(name: "Huge", size: 3, values: values)
    #expect(huge.values[0] == 65_504 && huge.values[1] == -65_504 && huge.values[2] == Self.table.values[2])
    let profile = Self.profile(context: Self.context(lut: huge))
    #expect(try GrainProfile.decoded(from: profile.encoded()) == profile)
  }

  /// A number no profile has refuses the file by the name of its key: worked with, it would overflow,
  /// and the library is read at every launch.
  @Test(arguments: [
    ("refWidth", 1e300), ("refWidth", -1e300), ("refWidth", 0), ("curve", 1e300), ("refStats", 1e300),
    ("settings.seed", 1e300), ("settings.seed", -1e300), ("settings.blur", 1e300), ("settings.motion", 1e300), ("settings.angle", -1e300),
    ("settings.lum", 1e300), ("settings.chroma", 1e300), ("settings.size", 1e300), ("settings.csize", 1e300), ("settings.colour", 1e300),
    ("settings.tint", 1e300), ("settings.expo", 1e300), ("settings.real", 1e300),
    ("real.patch", 4e18), ("real.patch", 0), ("real.count", 4e18), ("real.count", -1), ("real.enc", 0), ("real.enc", 1e300), ("real.curve", 1e300),
  ])
  func hugeNumbersAreRefused(_ key: String, _ number: Double) throws {
    var object = try Self.file(Self.profile())
    object["atelier"] = nil
    let parts = key.split(separator: ".").map(String.init)
    let whole: Any = Int(exactly: number) ?? number
    switch key {
    case "curve": object[key] = [1, number, 1, 1]
    case "refStats": object[key] = ["m": [1, 2, 3], "s": [1, number, 3]]
    case "real.curve": object["real"] = (object["real"] as? [String: Any])?.merging(["curve": [number, 1, 1, 1]]) { $1 }
    default:
      if parts.count == 2 {
        object[parts[0]] = (object[parts[0]] as? [String: Any])?.merging([parts[1]: whole]) { $1 }
      } else {
        object[key] = whole
      }
    }
    let named = parts[0] == "settings" ? parts[1] : key
    #expect(throws: GrainProfile.NumberError(key: named)) {
      try GrainProfile.decoded(from: JSONSerialization.data(withJSONObject: object))
    }
  }

  /// The largest settings a look can have are ones its file can: a look saved can be opened.
  @Test func theLargestSettingsAreReadBack() throws {
    var options = Self.options
    options.lens = .init(motion: 1e300, angle: -1e300, blur: 1e300)
    options.grain = .init(lum: 1e300, size: 1e300, chroma: 1e300, csize: 1e300, real: 1e300)
    options.match.colour = 1e300
    options.grade.exposure = 1e300
    options.grade.tint = -1e300
    let profile = Self.profile(options)
    #expect(try GrainProfile.decoded(from: profile.encoded()) == profile)
    #expect(profile.settings.blur == EditOptions.largest && profile.settings.angle == -EditOptions.largest)
  }

  // MARK: Later versions

  /// `profile()` as a later version might save it: settings, a section and keys this one doesn't know.
  private static func newerFile() throws -> Data {
    var text = String(decoding: try profile().encoded(), as: UTF8.self)
    text = text.replacingOccurrences(of: "\"atelier\": {\n  \"version\": 1,", with: "\"atelier\": {\n  \"version\": 2, \"name\": \"not this\",")
    text = text.replacingOccurrences(of: "\"look\": {", with: "\"look\": {\"bloom\": {\"amount\": 0.4},")
    return Data(text.utf8)
  }

  /// A look a later version saved goes on with what this one knows, and says so; one it can't read
  /// at all says why.
  @MainActor @Test func aNewerLookSaysSo() throws {
    let profile = try GrainProfile.decoded(from: Self.newerFile())
    #expect(profile.look?.isNewer == true && profile.look?.options == Self.profile().look?.options)
    #expect(profile.newerNote?.contains("“Night” was saved by a newer version") == true)
    #expect(Self.profile().newerNote == nil && GrainProfile(name: "Old").newerNote == nil)
    #expect(AgentTools.profileSummary(profile)["newer_version"] as? Bool == true)
    let changed = String(decoding: try Self.newerFile(), as: UTF8.self).replacingOccurrences(of: "\"size\": 3,", with: "\"grid\": 3,")
    #expect(throws: GrainProfile.LookError.newer) { try GrainProfile.decoded(from: Data(changed.utf8)) }
  }

  /// Renaming changes the name and nothing else in the file, wherever the name is and whatever
  /// else has that key.
  @Test func renamingKeepsEverythingElse() throws {
    func renamed(_ text: String, to name: String = "B") -> String? {
      GrainProfile.renaming(Data(text.utf8), to: name).map { String(decoding: $0, as: UTF8.self) }
    }
    #expect(renamed(#"{"name": "A", "x": 1.50}"#) == #"{"name": "B", "x": 1.50}"#)
    #expect(renamed(#"{"a": {"name": "A"}, "b": ["name", ":"], "name" : "q\"}", "c": "name"}"#) == #"{"a": {"name": "A"}, "b": ["name", ":"], "name" : "B", "c": "name"}"#)
    #expect(renamed(#"{"source": "name", "name":null}"#) == #"{"source": "name", "name":"B"}"#)
    #expect(renamed(#" {"type": "grain-profile"}"#) == #" {"name": "B", "type": "grain-profile"}"#)
    #expect(renamed(#"{"name": "A"}"#, to: "Dusk “2”") == #"{"name": "Dusk \u201c2\u201d"}"#)
    #expect(renamed(#"["name", "A"]"#) == nil && renamed("") == nil && renamed(#"{"name":"#) == nil)
    let file = try Self.newerFile()
    let text = String(decoding: file, as: UTF8.self)
    #expect(renamed(text) == text.replacingOccurrences(of: "\"name\": \"Night\"", with: "\"name\": \"B\""))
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

    #expect(AgentTools.asksToMatch(["match": ["tint": 0.5]]) && AgentTools.asksToMatch(["histogram": ["amount": 1]]))
    #expect(!AgentTools.asksToMatch(["match": ["target": "original", "tint": 0], "histogram": ["amount": 0, "space": "rgb"]]))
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

  /// Renaming a later version's profile keeps what this one doesn't know of it.
  @MainActor @Test func renamingANewerProfileKeepsIt() throws {
    try Self.library { store in
      try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
      let file = try Self.newerFile()
      try file.write(to: store.directory.appending(path: "Night.grain.json"))
      store.reload()
      let renamed = try store.rename("Night", to: "Dusk")
      #expect(renamed.name == "Dusk" && renamed.look?.isNewer == true && store.profiles.map(\.name) == ["Dusk"])
      let kept = String(decoding: try Data(contentsOf: store.directory.appending(path: "Dusk.grain.json")), as: UTF8.self)
      #expect(kept.contains("\"bloom\"") && kept.contains("\"version\": 2"))
      #expect(kept.replacingOccurrences(of: "\"Dusk\"", with: "\"Night\"") == String(decoding: file, as: UTF8.self))
    }
  }

  /// An agent's call as `edit_image_look` saves its look.
  @MainActor private static func save(
    _ arguments: [String: Any], _ options: EditOptions = options, own: String = "Own", created: String = "2026-12-22", in store: GrainProfileStore
  ) throws -> [String: Any] {
    guard let destination = try AgentTools.profileDestination(arguments) else { return [:] }
    return try AgentTools.saveProfile(to: destination, library: store, replaces: arguments["replace_profile"] as? Bool == true) { name in
      GrainProfile.saving(name: name ?? own, created: created, options: options, context: context())
    }
  }

  /// However its path is written, a file in the library is replaced only when asked to: through a
  /// folder that isn't there and back, a link, or another case.
  @MainActor @Test func noPathGetsRoundReplaceProfile() throws {
    try Self.library { store in
      _ = try Self.save(["save_profile": "Night"], in: store)
      let night = store.profile(named: "Night"), folder = store.directory.path
      let link = FileManager.default.temporaryDirectory.appending(path: "GrainProfileLookTests-link-\(UUID().uuidString)")
      let fileLink = FileManager.default.temporaryDirectory.appending(path: "link-\(UUID().uuidString).grain.json")
      defer { for url in [link, fileLink] { try? FileManager.default.removeItem(at: url) } }
      try FileManager.default.createSymbolicLink(at: link, withDestinationURL: store.directory)
      try FileManager.default.createSymbolicLink(at: fileLink, withDestinationURL: store.url(for: "Night"))
      var paths = [
        "\(folder)/nope/../Night.grain.json", "\(folder)/./Night.grain.json", "\(folder)/nope/../Night", "\(link.path)/Night.grain.json", fileLink.path,
      ]
      let otherCase = store.directory.deletingLastPathComponent().path + "/" + store.directory.lastPathComponent.uppercased()
      if FileManager.default.fileExists(atPath: otherCase) { paths.append("\(otherCase)/Night.grain.json") }
      for path in paths {
        #expect(throws: AgentTools.ToolError.self, "\(path)") { try Self.save(["save_profile_to": path], .identity, in: store) }
      }
      store.reload()
      #expect(store.profile(named: "Night") == night && store.profiles.count == 1)
      #expect(!FileManager.default.fileExists(atPath: "\(folder)/nope"))
      #expect(try Self.save(["save_profile_to": paths[0], "replace_profile": true], .identity, in: store)["saved_profile_name"] as? String == "Night")
      #expect(store.profile(named: "Night")?.look?.options.isIdentity == true && !FileManager.default.fileExists(atPath: "\(folder)/nope"))
    }
  }

  /// A file written into the library can't take a name another file's profile has.
  @MainActor @Test func aFileInTheLibraryNeedsAFreeName() throws {
    try Self.library { store in
      _ = try Self.save(["save_profile": "Night"], in: store)
      try FileManager.default.moveItem(at: store.url(for: "Night"), to: store.directory.appending(path: "Other.grain.json"))
      let path = store.directory.appending(path: "Night.grain.json").path
      for arguments: [String: Any] in [["save_profile_to": path], ["save_profile_to": path, "replace_profile": true]] {
        #expect(throws: AgentTools.ToolError.self) { try Self.save(arguments, .identity, in: store) }
      }
      #expect(throws: AgentTools.ToolError.self) { try Self.save(["save_profile_to": store.directory.path], .identity, own: "Night", in: store) }
      store.reload()
      #expect(store.profiles.map(\.name) == ["Night"] && store.profile(named: "Night")?.look?.options.grade == Self.options.grade)
      #expect(!FileManager.default.fileExists(atPath: path))
    }
  }

  /// A call sent again, on another day too, is answered as it was the first time.
  @MainActor @Test func theSameSaveTwiceIsAnswered() throws {
    try Self.library { store in
      let file = store.directory.appending(path: "Dusk.grain.json").path
      for arguments in [["save_profile": "Night"], ["save_profile_to": file], ["save_profile_to": store.directory.path]] {
        let first = try Self.save(arguments, in: store)
        let again = try Self.save(arguments, created: "2027-01-01", in: store)
        #expect(first["saved_profile_name"] as? String == again["saved_profile_name"] as? String && first["saved_profile_name"] != nil)
        #expect(throws: AgentTools.ToolError.self) { try Self.save(arguments, .identity, in: store) }
      }
      #expect(store.profiles.map(\.name) == ["Dusk", "Night", "Own"] && store.profiles.allSatisfy { $0.created == "2026-12-22" })
    }
  }

  /// An agent's `save_profile` replaces a profile only with `replace_profile`, as does
  /// `save_profile_to` in the library's folder, whose file is listed at once.
  @MainActor @Test func agentsReplaceAProfileOnlyWhenAskedTo() throws {
    try Self.library { store in
      @MainActor func save(_ arguments: [String: Any], _ options: EditOptions = Self.options) throws -> [String: Any] {
        try Self.save(arguments, options, in: store)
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
      #expect(throws: AgentTools.ToolError.self) { try save(["save_profile_to": path], .identity) }
      #expect(try save(["save_profile_to": store.directory.path])["saved_profile_name"] as? String == "Own")
      #expect(throws: AgentTools.ToolError.self) { try save(["save_profile_to": store.directory.path], .identity) }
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
    #expect(edit.reference?.name == "ref.jpg" && edit.reference?.origin == .profile && !edit.canMatchReference)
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
    #expect(!undoManager.canUndo && edit.reference?.origin == .profile)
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

  /// What a step with no look of its own keeps of the last reference: a profile's or an edited
  /// step's, never one picked by hand, nor any step's input. (`--edit-screen-check` opens the steps.)
  @MainActor @Test func onlyTheLooksReferenceStays() async throws {
    typealias Reference = EditModel.Reference
    for origin in [Reference.Origin.profile, .edit] {
      let reference = Reference(name: "ref.jpg", tensorId: 5, lab: Self.context().referenceLab, origin: origin)
      let same = reference.kept(inSameProject: true), other = reference.kept(inSameProject: false)
      #expect(same?.name == "ref.jpg" && same?.tensorId == 5 && same?.lab == reference.lab && same?.origin == origin)
      #expect(other?.name == "ref.jpg" && other?.tensorId == nil && other?.lab == reference.lab)
      #expect(Reference(name: Reference.stepsInput, tensorId: 5, origin: origin).kept(inSameProject: true) == nil)
    }
    #expect(Reference(name: "photo.jpg", tensorId: 5).kept(inSameProject: true) == nil)
    #expect(Reference(name: Reference.stepsInput, tensorId: 5).kept(inSameProject: true) == nil)

    // One picked by hand is the profile's once a profile with it is chosen, and its photo is still
    // at hand to measure. An image file keeps whichever there is.
    let edit = EditModel()
    let picture = try Self.picture()
    edit.open(image: picture, name: "Test")
    await edit.setReference(image: picture, name: "photo.jpg")
    #expect(edit.reference?.origin == .picked)
    edit.options.match.tint = 0.5
    edit.open(image: picture, name: "Other")
    #expect(edit.reference?.name == "photo.jpg")
    edit.applyProfile(edit.profileToSave)
    #expect(edit.reference?.origin == .profile && edit.canMatchReference)
  }

  /// A photo picked by hand is the profile's once the look is added to the library, and Step's Input
  /// picked as the reference is saved as a match to each step's own input.
  @MainActor @Test func addingMakesTheReferenceTheProfiles() async throws {
    let edit = EditModel()
    let picture = try Self.picture()
    let name = "GrainProfileLookTests \(UUID().uuidString)"
    defer { if let saved = edit.profiles.profile(named: name) { try? edit.profiles.delete(saved) } }
    edit.open(image: picture, name: "Test")
    await edit.setReference(image: picture, name: "photo.jpg")
    let unmatched = try edit.addProfileToLibrary(named: name).look
    #expect(unmatched?.reference == nil && edit.reference?.origin == .picked, "nothing matches to it yet")
    edit.options.match.tint = 0.5
    let matched = try edit.addProfileToLibrary(named: name).look
    #expect(matched?.reference?.name == "photo.jpg")
    #expect(edit.reference?.origin == .profile && edit.canMatchReference)

    await edit.setReference(image: picture, name: EditModel.Reference.stepsInput)
    let look = try edit.addProfileToLibrary(named: name).look
    #expect(look?.options.match.target == .original && look?.options.match.tint == 0.5 && look?.reference == nil)
    // A picture with no input: the last one's isn't matched to, and the profile's match is still whole.
    edit.open(image: picture, name: "Other")
    #expect(edit.reference == nil && edit.context.referenceLab == nil && edit.note == GrainProfile.noInputNote("this image"))
    let again = try edit.addProfileToLibrary(named: name).look
    #expect(again == look)
    edit.reset()
    #expect(edit.note == nil)
  }

  /// A profile matching to the step's input, on a picture with none, says that match is off and
  /// keeps its amounts, so saving it again loses nothing.
  @MainActor @Test func aMissingInputKeepsTheProfilesMatch() throws {
    let edit = EditModel()
    edit.open(image: try Self.picture(), name: "Test")
    edit.applyProfile(Self.profile())
    #expect(edit.note == GrainProfile.noInputNote("this image") && edit.context.referenceLab == nil)
    #expect(edit.profileToSave.look?.options.match == Self.options.match && edit.profileToSave.look?.options.histogram == Self.options.histogram)
    edit.open(image: try Self.picture(), name: "Other")
    #expect(edit.note == GrainProfile.noInputNote("this image"))
    edit.applyProfile(Self.profile(.identity, context: .empty))
    #expect(edit.note == nil)
  }

  /// Choosing a later version's profile says some settings are left out, until another is chosen.
  @MainActor @Test func aNewerProfileSaysSoOnTheScreen() throws {
    let edit = EditModel()
    edit.open(image: try Self.picture(), name: "Test")
    let newer = try GrainProfile.decoded(from: Self.newerFile())
    edit.applyProfile(newer)
    let said = try #require(newer.newerNote)
    #expect(edit.note?.contains(said) == true)
    edit.applyProfile(Self.profile(.identity, context: .empty))
    #expect(edit.note == nil)
  }

  /// A reference still being measured when a profile is chosen, or the look is reset, doesn't land
  /// on the new look.
  @MainActor @Test func aLateReferenceIsDropped() async throws {
    let edit = EditModel()
    let picture = try Self.picture()
    edit.open(image: picture, name: "Test")
    let night = Self.profile(Self.referenceOptions)
    let changes: [@MainActor (EditModel) -> Void] = [{ $0.applyProfile(night) }, { $0.reset() }, { $0.clearReference() }]
    for change in changes {
      edit.reset()
      var changed: (options: EditOptions, context: EditPipeline.Context, reference: String?)?
      edit.referenceMeasured = {
        #expect(edit.isMeasuring)
        change(edit)
        changed = (edit.options, edit.context, edit.reference?.name)
      }
      await edit.setReference(image: picture, name: "Late")
      let expected = try #require(changed)
      #expect(!edit.isMeasuring && edit.reference?.name == expected.reference && expected.reference != "Late")
      #expect(edit.options == expected.options && edit.context == expected.context)
    }
    edit.referenceMeasured = nil
    await edit.setReference(image: picture, name: "In time")
    #expect(edit.reference?.name == "In time")
  }

  /// The same for Match Reference, whose profile would replace the one chosen.
  @MainActor @Test func aLateMatchIsDropped() async throws {
    let edit = EditModel()
    let noisy = try #require(Automation.healTestImage(width: 768, height: 768, spots: [], spotRadius: 1))
    edit.open(image: try Self.picture(), name: "Test")
    await edit.setReference(image: noisy, name: "Noisy")
    await edit.matchReference()
    #expect(edit.profile?.name == "Noisy" && edit.matchReport != nil, "Match Reference fits this picture when it's left to finish")
    let night = Self.profile(Self.referenceOptions)
    var isChanged = false
    edit.referenceMeasured = {
      edit.applyProfile(night)
      isChanged = true
    }
    await edit.matchReference()
    #expect(isChanged && !edit.isMeasuring && edit.profile == night && edit.matchReport == nil && edit.context == Self.context())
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
