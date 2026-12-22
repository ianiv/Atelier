import Foundation

/// The whole look in a profile (`GrainProfile.look`): what grain.py's settings can't hold. Shared by
/// the Edit screen and `edit_image_look`, so a profile saved by either applies the same from both:
/// `GrainProfile.saving` is the only way either makes one of a look, `applied(to:context:)` the only
/// way either puts one on.
nonisolated extension GrainProfile {
  /// The look and what it's rendered with beyond the profile's own grain data: the LUT's table and
  /// the reference photo's measurements, so the file stands on its own, on this device or another.
  ///
  /// What belongs to a picture rather than a look isn't here: the crop and Heal strokes, the grain's
  /// seed, the whole look being off (`EditOptions.lookOff`), and the measurements of a step's own
  /// input, which each picture's own are taken for (`Match.Target.original`). A reference that
  /// nothing matches to isn't kept; a step's input picked as one is a match to the step's input, on
  /// whichever step the look goes; and a match to a reference with no measurements, which renders
  /// nothing, has its amounts at 0.
  struct Look: Hashable, Sendable {
    /// The reference photo's measurements and file name, never the photo.
    struct Reference: Hashable, Sendable {
      var name: String
      var lab: Edit.LabStats?
      var histogram: Edit.HistogramTable?

      /// The name of a step's own input picked as the reference.
      static let stepsInput = "Step's Input"
    }

    /// The layout this version writes. A later one's reads as well as it can: settings it adds are
    /// skipped, as `EditOptions` decodes, and `isNewer` says so.
    static let currentVersion = 1

    /// The layout of the file it was read from.
    let version: Int
    /// Saved by a later version, which may have settings this one doesn't know.
    var isNewer: Bool { version > Self.currentVersion }

    /// Always snapped, with the seed at grain.py's default.
    let options: EditOptions
    let lut: Edit.LUTTable?
    let reference: Reference?

    init(options: EditOptions, lut: Edit.LUTTable? = nil, reference: Reference? = nil, version: Int = Look.currentVersion) {
      self.version = version
      var options = options.snapped
      options.lookOff = false
      options.grain.seed = EditOptions.identity.grain.seed
      // Named by the table itself, so a digest is never taken from a file.
      options.lut = EditOptions.LUTRef(name: lut?.name, digest: lut?.digest, strength: options.lut.strength)
      if options.match.target == .reference, reference?.name == Reference.stepsInput { options.match.target = .original }
      var kept: Reference?
      if options.match.target == .reference {
        if reference?.lab == nil {
          options.match = EditOptions.Match(target: .reference, colour: options.match.colour)
        }
        if reference?.histogram == nil { options.histogram.amount = 0 }
        if options.match.matchesLab || !options.histogram.isIdentity { kept = reference }
      }
      self.options = options
      self.lut = lut
      self.reference = kept
    }
  }

  /// A look as a profile: `options` with the grain data, LUT and reference measurements of the
  /// `context` it renders with. `referenceName` names the reference those are of.
  static func saving(
    name: String, source: String? = nil, created: String? = nil, options: EditOptions, context: EditPipeline.Context,
    referenceName: String? = nil
  ) -> GrainProfile {
    var reference: Look.Reference?
    if context.referenceLab != nil || context.referenceHistogram != nil {
      reference = Look.Reference(name: referenceName ?? "Reference", lab: context.referenceLab, histogram: context.referenceHistogram)
    }
    let look = Look(options: options, lut: options.lut.name == nil ? nil : context.lut, reference: reference)
    var settings = Settings(look.options)
    settings.seed = nil
    return GrainProfile(
      name: name, source: source, created: created, refWidth: context.refWidth, settings: settings, curve: context.curve,
      refStats: context.refStats, real: context.realNoise, look: look)
  }

  /// This profile put on a picture that has `options`, rendered with `context`.
  ///
  /// One with a whole look replaces all of it but the seed: every setting, the sections turned off,
  /// the LUT (none takes one off) and, when it matches to a reference, that reference's
  /// measurements. The whole look comes on, as choosing one is asking to see it. When it matches to
  /// the step's input, the context's measurements are left for the caller, who knows the picture.
  /// grain.py's settings go over the look's, so a file changed in grain.py or Grain Studio, which
  /// know only those, shows the change.
  ///
  /// One without (grain.py's, Grain Studio's, Match Reference's, or an earlier Atelier's) changes
  /// only grain.py's settings and the grain data.
  func applied(to options: EditOptions, context: EditPipeline.Context) -> (options: EditOptions, context: EditPipeline.Context) {
    var context = context.using(self)
    guard let look else { return (settings.applied(to: options), context) }
    var applied = settings.applied(to: look.options)
    applied.grain.seed = options.grain.seed
    context.lut = look.lut
    if applied.match.target == .reference {
      context.referenceLab = look.reference?.lab
      context.referenceHistogram = look.reference?.histogram
    }
    return (applied, context)
  }

  /// What to say when this profile is put on a picture and may not look as it did where it was
  /// saved; nil when it's all known.
  var newerNote: String? {
    guard look?.isNewer == true else { return nil }
    return "“\(name)” was saved by a newer version of Atelier. Any settings this version doesn't know are left out."
  }

  /// What to say when this profile matches to the step's input and `step` ("step 12") has none.
  static func noInputNote(_ step: String) -> String {
    "The profile matches to the step's input, and \(step) wasn't made from an image, so that match is off."
  }

  /// Why a profile's look can't be used. The whole profile is refused rather than the look applied
  /// without the part, which would pass for the look that was saved.
  enum LookError: LocalizedError, Equatable {
    case settings
    case lut
    case lutSize(Int)
    case lutLength(name: String, size: Int, bytes: Int)
    case lutDomain(String)
    case lutValues(String)
    case reference
    /// Any of these in a look a later version saved: it may well be whole there.
    case newer

    var errorDescription: String? {
      switch self {
      case .settings: "The profile's look is damaged: its settings can't be read."
      case .lut: "The profile's LUT is damaged: its table can't be read."
      case .lutSize(let size):
        "The profile's LUT can't be used: its size, \(size), isn't one Atelier takes (\(CubeLUT.sizeRange.lowerBound) to \(CubeLUT.sizeRange.upperBound))."
      case .lutLength(let name, let size, let bytes):
        "The profile's LUT “\(name)” is damaged: a \(size)³ table is \(Look.bytes(ofSize: size)) bytes, and it has \(bytes)."
      case .lutDomain(let name): "The profile's LUT “\(name)” is damaged: its input range can't be read."
      case .lutValues(let name): "The profile's LUT “\(name)” is damaged: some of its colors aren't numbers."
      case .newer: "The profile was saved by a newer version of Atelier, and this one can't read its look."
      case .reference: "The profile's look is damaged: its reference's measurements can't be read."
      }
    }
  }
}

// MARK: - File

nonisolated extension GrainProfile.Look: Codable {
  private enum CodingKeys: String, CodingKey { case version, look, lut, reference }
  private enum LUTKeys: String, CodingKey { case name, size, domainMin, domainMax, data }
  private enum ReferenceKeys: String, CodingKey { case name, lab, histogram }

  /// The bytes of a `size`³ table's Float16 RGB entries (`Edit.LUTTable.data`).
  static func bytes(ofSize size: Int) -> Int { size * size * size * 3 * 2 }

  /// The look as the file has it. The settings are `EditOptions`' own encoding rather than a list
  /// of keys, so every setting it has is written; the seed, and the LUT's name and digest, which
  /// `lut` has or gives, are left out.
  func jsonValue() throws -> PythonJSON.Value {
    func numbers(_ values: [Double]) -> PythonJSON.Value { .array(values.map { .double($0) }) }
    var written = options
    written.lut = EditOptions.LUTRef(strength: options.lut.strength)
    var settings = try JSONDecoder().decode(PythonJSON.Value.self, from: JSONEncoder().encode(written))
    settings.remove("seed", in: "grain")
    let table: PythonJSON.Value = lut.map { lut in
      .object([
        ("name", .string(lut.name)), ("size", .int(lut.size)), ("domainMin", numbers(lut.domainMin)), ("domainMax", numbers(lut.domainMax)),
        ("data", .string(lut.data.base64EncodedString())),
      ])
    } ?? .null
    let measured: PythonJSON.Value = reference.map { reference in
      .object([
        ("name", .string(reference.name)),
        ("lab", reference.lab.map { .object([("mean", numbers($0.mean)), ("std", numbers($0.std))]) } ?? .null),
        (
          "histogram",
          reference.histogram.map {
            .object([("luma", numbers($0.luma)), ("red", numbers($0.red)), ("green", numbers($0.green)), ("blue", numbers($0.blue))])
          } ?? .null
        ),
      ])
    } ?? .null
    return .object([("version", .int(Self.currentVersion)), ("look", settings), ("lut", table), ("reference", measured)])
  }

  func encode(to encoder: Encoder) throws {
    try jsonValue().encode(to: encoder)
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let version = (try? c.decode(Int.self, forKey: .version)) ?? Self.currentVersion
    do {
      try self.init(c, version: version)
    } catch where version > Self.currentVersion {
      throw GrainProfile.LookError.newer
    }
  }

  private init(_ c: KeyedDecodingContainer<CodingKeys>, version: Int) throws {
    typealias LookError = GrainProfile.LookError
    guard let options = try? c.decode(EditOptions.self, forKey: .look), GrainProfile.Settings(options).isInRange else { throw LookError.settings }
    var lut: Edit.LUTTable?
    if c.contains(.lut), (try? c.decodeNil(forKey: .lut)) != true {
      guard let table = try? c.nestedContainer(keyedBy: LUTKeys.self, forKey: .lut) else { throw LookError.lut }
      lut = try Self.lut(table)
    }
    var reference: Reference?
    if c.contains(.reference), (try? c.decodeNil(forKey: .reference)) != true {
      guard let measured = try? c.nestedContainer(keyedBy: ReferenceKeys.self, forKey: .reference) else { throw LookError.reference }
      reference = try Self.reference(measured)
    }
    self.init(options: options, lut: lut, reference: reference, version: version)
  }

  /// The table, checked before it's used: `CubeLUT.apply` skips one that's the wrong length, which
  /// would show the look without its LUT. The size comes first, so a huge one is never read.
  private static func lut(_ c: KeyedDecodingContainer<LUTKeys>) throws -> Edit.LUTTable {
    typealias LookError = GrainProfile.LookError
    guard let size = try? c.decode(Int.self, forKey: .size) else { throw LookError.lut }
    guard CubeLUT.sizeRange.contains(size) else { throw LookError.lutSize(size) }
    let name = (try? c.decode(String.self, forKey: .name)) ?? "LUT"
    guard let data = try? c.decode(Data.self, forKey: .data) else { throw LookError.lut }
    guard data.count == bytes(ofSize: size) else { throw LookError.lutLength(name: name, size: size, bytes: data.count) }
    guard isFinite(data) else { throw LookError.lutValues(name) }
    var table = Edit.LUTTable(name: name, size: size, values: [])
    table.data = data
    guard let low = try? c.decodeIfPresent([Double].self, forKey: .domainMin) ?? table.domainMin,
          let high = try? c.decodeIfPresent([Double].self, forKey: .domainMax) ?? table.domainMax,
          low.count == 3, high.count == 3, (low + high).allSatisfy({ Float($0).isFinite }), zip(low, high).allSatisfy({ $0 < $1 })
    else { throw LookError.lutDomain(name) }
    table.domainMin = low
    table.domainMax = high
    return table
  }

  /// Whether every little-endian Float16 is a number: one whose exponent bits, in its second byte,
  /// are all set is infinite or not a number.
  private static func isFinite(_ data: Data) -> Bool {
    data.withUnsafeBytes { bytes in
      !stride(from: 1, to: bytes.count, by: 2).contains { bytes[$0] & 0x7C == 0x7C }
    }
  }

  /// The measurements, kept to what a photo can measure (Lab's own ranges, and shares of its
  /// pixels): a number far past them overflows in the match.
  private static func reference(_ c: KeyedDecodingContainer<ReferenceKeys>) throws -> Reference {
    let lab: Edit.LabStats?
    let histogram: Edit.HistogramTable?
    do {
      lab = try c.decodeIfPresent(Edit.LabStats.self, forKey: .lab)
      histogram = try c.decodeIfPresent(Edit.HistogramTable.self, forKey: .histogram)
    } catch {
      throw GrainProfile.LookError.reference
    }
    if let lab {
      guard lab.stats != nil, (lab.mean + lab.std).allSatisfy((-1_000.0...1_000.0).contains) else { throw GrainProfile.LookError.reference }
    }
    if let histogram {
      for channel in [histogram.luma, histogram.red, histogram.green, histogram.blue] {
        guard channel.count == HistogramMatch.levels, channel.allSatisfy((-0.001...1.001).contains) else { throw GrainProfile.LookError.reference }
      }
    }
    return Reference(name: (try? c.decode(String.self, forKey: .name)) ?? "Reference", lab: lab, histogram: histogram)
  }
}

/// Any JSON, for writing another type's encoding as Python does. Every number reads as a float, and
/// an object's keys are sorted, as `JSONEncoder` gives them in no order.
nonisolated extension PythonJSON.Value: Codable {
  private struct Key: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init(_ name: String) { stringValue = name }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue _: Int) { nil }
  }

  init(from decoder: Decoder) throws {
    if let c = try? decoder.container(keyedBy: Key.self) {
      self = .object(try c.allKeys.sorted { $0.stringValue < $1.stringValue }.map { ($0.stringValue, try c.decode(Self.self, forKey: $0)) })
    } else if var c = try? decoder.unkeyedContainer() {
      var items: [Self] = []
      while !c.isAtEnd { items.append(try c.decode(Self.self)) }
      self = .array(items)
    } else {
      let c = try decoder.singleValueContainer()
      if c.decodeNil() {
        self = .null
      } else if let flag = try? c.decode(Bool.self) {
        self = .bool(flag)
      } else if let number = try? c.decode(Double.self) {
        self = .double(number)
      } else {
        self = .string(try c.decode(String.self))
      }
    }
  }

  func encode(to encoder: Encoder) throws {
    switch self {
    case .object(let items):
      var c = encoder.container(keyedBy: Key.self)
      for (name, value) in items { try c.encode(value, forKey: Key(name)) }
    case .array(let items):
      var c = encoder.unkeyedContainer()
      for item in items { try c.encode(item) }
    case .string(let text): try Self.encode(text, to: encoder)
    case .int(let number): try Self.encode(number, to: encoder)
    case .double(let number): try Self.encode(number, to: encoder)
    case .bool(let flag): try Self.encode(flag, to: encoder)
    case .null:
      var c = encoder.singleValueContainer()
      try c.encodeNil()
    }
  }

  private static func encode(_ value: some Encodable, to encoder: Encoder) throws {
    var c = encoder.singleValueContainer()
    try c.encode(value)
  }

  /// Takes `key` out of the object at `section` of this object.
  fileprivate mutating func remove(_ key: String, in section: String) {
    guard case .object(var items) = self, let index = items.firstIndex(where: { $0.0 == section }), case .object(var inner) = items[index].1 else { return }
    inner.removeAll { $0.0 == key }
    items[index].1 = .object(inner)
    self = .object(items)
  }
}
