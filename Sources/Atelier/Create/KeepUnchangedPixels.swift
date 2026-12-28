import CoreGraphics
import Foundation

/// Keep Unchanged Pixels after a generation: the canvas command that runs `Snapback` on a saved
/// edit, against the image it was edited from (its canvas, or with nothing on the canvas its
/// moodboard picture), and saves the result as a new step after it. The
/// same comparison a run makes with the setting on (`keepingUnchangedPixels`), but on any edit
/// once it's made, with its four settings chosen (the Keep Unchanged Pixels… sheet,
/// `KeepUnchangedSheet`) or the script's defaults (the one-click item).
///
/// A step this makes records it (`Record`, `profile_data` `snapback`), and running it again on
/// that step goes back to the step it was made from (its input) and the same original, so other
/// settings start from the edit and not from what was already put back. A Match Colors step is
/// taken as it is and compared with its own original, which keeps the match; a mask on the canvas
/// doesn't count, since the original and the edit line up wherever the model left them alone.
///
/// The job runs in `CreateModel.runKeepUnchanged(_:request:job:)`.
nonisolated extension Snapback {
  /// The menu command's and Queue row's symbol.
  static let symbol = "square.dashed.inset.filled"

  /// The four settings, in the image's own pixels. Whole numbers, kept to what agents may ask for;
  /// the sheet's sliders cover the useful part (`sheetThreshold` and the rest). And the changes
  /// erased in the sheet (`erased`), which only it makes.
  struct Options: Codable, Sendable, Hashable {
    /// The average RGB difference (out of 255) from which a pixel counts as changed and is kept
    /// as made; anything under it is put back from the original.
    var changeThreshold: Int
    /// How far the differences are blurred before that, in pixels (the Gaussian's sigma), so
    /// grain and fine noise don't count as change.
    var blur: Int
    /// How far a changed area fades into what's put back, in pixels.
    var feather: Int
    /// Whether the changed part is moved in Lab to the color of what's around it.
    var shadeMatch: Bool
    /// Where the original comes back whatever the difference: brush strokes in the image's pixels,
    /// as `cleaned` keeps them.
    var erased: CanvasMask

    static let thresholdRange = 1...255
    static let blurRange = 0...64
    static let featherRange = 0...512
    static let sheetThreshold = 1...64
    static let sheetBlur = 0...32
    static let sheetFeather = 0...200

    /// The script's defaults (`snapback.py`), as a run with the setting on uses them.
    init() {
      self.init(
        changeThreshold: Int(Snapback.changeThreshold), blur: Int(Snapback.blur), feather: Int(Snapback.feather), shadeMatch: true)
    }

    init(changeThreshold: Int, blur: Int, feather: Int, shadeMatch: Bool, erased: CanvasMask = CanvasMask()) {
      self.changeThreshold = changeThreshold
      self.blur = blur
      self.feather = feather
      self.shadeMatch = shadeMatch
      self.erased = erased
    }

    /// Each kept to its range, so the same settings always make the same job (`Job.isSameJob`).
    var snapped: Options {
      Options(
        changeThreshold: min(max(changeThreshold, Self.thresholdRange.lowerBound), Self.thresholdRange.upperBound),
        blur: min(max(blur, Self.blurRange.lowerBound), Self.blurRange.upperBound),
        feather: min(max(feather, Self.featherRange.lowerBound), Self.featherRange.upperBound), shadeMatch: shadeMatch,
        erased: Self.cleaned(erased))
    }

    /// The most strokes kept, and the most points in all of them: a step's settings are read with
    /// the project's whole list.
    static let maxStrokes = 1_000
    static let maxPoints = 20_000
    /// Beyond any image and any brush on one.
    private static let maxCoordinate = 65_536.0
    private static let radiusRange = 0.5...16_384.0

    /// The strokes `erased` keeps of `mask`, which may come from a file: brush strokes that paint,
    /// with finite numbers, to a tenth of a pixel, their points an eighth of the brush apart, up to
    /// `maxStrokes` and `maxPoints`. Cleaning them again changes nothing, so the same strokes
    /// always make the same job.
    static func cleaned(_ mask: CanvasMask) -> CanvasMask {
      func tenths(_ value: Double) -> Double { (min(max(value, -maxCoordinate), maxCoordinate) * 10).rounded() / 10 }
      var strokes: [CanvasMask.Stroke] = []
      var room = maxPoints
      for stroke in mask.strokes {
        guard stroke.kind == .brush, !stroke.erases, stroke.radius.isFinite, stroke.radius > 0 else { continue }
        let radius = tenths(min(max(stroke.radius, radiusRange.lowerBound), radiusRange.upperBound))
        let points = thinned(
          stroke.points.filter { $0.x.isFinite && $0.y.isFinite }.map { CGPoint(x: tenths($0.x), y: tenths($0.y)) }, spacing: radius / 8)
        guard !points.isEmpty else { continue }
        guard strokes.count < maxStrokes, points.count <= room else { break }
        room -= points.count
        strokes.append(CanvasMask.Stroke(kind: .brush, points: points, radius: radius))
      }
      return CanvasMask(strokes: strokes)
    }

    /// `points` without those closer than `spacing` to the one kept before; the last always stays,
    /// so the stroke ends where it did.
    static func thinned(_ points: [CGPoint], spacing: Double) -> [CGPoint] {
      guard let first = points.first, let last = points.last else { return [] }
      var kept = [first]
      for point in points.dropFirst() where hypot(point.x - kept[kept.count - 1].x, point.y - kept[kept.count - 1].y) >= spacing {
        kept.append(point)
      }
      if kept[kept.count - 1] != last { kept.append(last) }
      return kept
    }

    /// How far what's kept fades out next to an erased change: short, so a small brush takes out
    /// what it covers and no more, and never past Blend.
    var erasedFade: Double { Double(min(feather, 12)) }

    /// How far from a pixel the image can still decide what it becomes: a part of the image
    /// compared with this much around it comes out as it does in the whole.
    var reach: Int { 4 * blur + feather + 12 }

    /// `value` as a whole number in `range`; nil when it isn't a finite number.
    static func whole(_ value: Double?, in range: ClosedRange<Int>) -> Int? {
      guard let value, value.isFinite else { return nil }
      return Int(min(max(value.rounded(), Double(range.lowerBound)), Double(range.upperBound)))
    }

    private enum CodingKeys: String, CodingKey { case changeThreshold, blur, feather, shadeMatch, erased }

    /// The erased strokes as a file has them: ones that can't be read are left out, not the rest.
    private struct ErasedStrokes: Decodable {
      struct Lenient: Decodable {
        let stroke: CanvasMask.Stroke?
        init(from decoder: Decoder) throws { stroke = try? CanvasMask.Stroke(from: decoder) }
      }

      var strokes: [Lenient]
    }

    /// Read from a saved step or queue, which are untrusted: numbers are read as any number, kept
    /// to their ranges, and a missing or unreadable one is the default.
    init(from decoder: Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      func number(_ key: CodingKeys) -> Double? { (try? c.decodeIfPresent(Double.self, forKey: key)) ?? nil }
      let defaults = Options()
      changeThreshold = Self.whole(number(.changeThreshold), in: Self.thresholdRange) ?? defaults.changeThreshold
      blur = Self.whole(number(.blur), in: Self.blurRange) ?? defaults.blur
      feather = Self.whole(number(.feather), in: Self.featherRange) ?? defaults.feather
      shadeMatch = ((try? c.decodeIfPresent(Bool.self, forKey: .shadeMatch)) ?? nil) ?? defaults.shadeMatch
      let strokes = (try? c.decodeIfPresent(ErasedStrokes.self, forKey: .erased)) ?? nil
      erased = Self.cleaned(CanvasMask(strokes: strokes?.strokes.compactMap(\.stroke) ?? []))
    }

    /// `erased` only when there's any: without, the settings are written as they are for every
    /// other way to make them.
    func encode(to encoder: Encoder) throws {
      var c = encoder.container(keyedBy: CodingKeys.self)
      try c.encode(changeThreshold, forKey: .changeThreshold)
      try c.encode(blur, forKey: .blur)
      try c.encode(feather, forKey: .feather)
      try c.encode(shadeMatch, forKey: .shadeMatch)
      if !erased.strokes.isEmpty { try c.encode(erased, forKey: .erased) }
    }
  }

  /// What a step Keep Unchanged Pixels made keeps in its `profile_data` (`snapback`): how, against
  /// which original, and what it did. The edit it was made from is the step's input, as for Match
  /// Colors to Original. Draw Things ignores the key; its own `snapback_*` settings are configuration
  /// fields, not profile ones.
  struct Record: Codable, Hashable, Sendable {
    var options: Options
    /// The original's image tensor; nil when it's the first moodboard picture with weight, which the
    /// step it was made from holds, and so does this one.
    var originalTensorId: Int64?
    /// The share of the picture put back exactly, and the share that changed by the threshold or
    /// more.
    var restored: Double?
    var changed: Double?
    /// What shade matching moved the changed part by, L, a and b; nil when it didn't.
    var shift: [Float]?

    init(options: Options, originalTensorId: Int64?, restored: Double? = nil, changed: Double? = nil, shift: SIMD3<Float>? = nil) {
      self.options = options
      self.originalTensorId = originalTensorId
      self.restored = restored
      self.changed = changed
      self.shift = shift.map { [$0.x, $0.y, $0.z] }
    }

    private enum CodingKeys: String, CodingKey { case originalTensorId, originalIsMoodboard, restored, changed, shift }

    /// Read from a project file: a record without an original, which one compared with a moodboard
    /// picture says it is, is none; shares outside 0...1, a
    /// shift that isn't three finite numbers and the like are left out.
    init(from decoder: Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      options = try Options(from: decoder)
      if !c.contains(.originalTensorId), (try? c.decodeIfPresent(Bool.self, forKey: .originalIsMoodboard)) == true {
        originalTensorId = nil
      } else {
        let original = try c.decode(Int64.self, forKey: .originalTensorId)
        guard original > 0 else { throw DecodingError.dataCorruptedError(forKey: .originalTensorId, in: c, debugDescription: "No original") }
        originalTensorId = original
      }
      func share(_ key: CodingKeys) -> Double? {
        let value = (try? c.decodeIfPresent(Double.self, forKey: key)) ?? nil
        return value.flatMap { $0.isFinite && (0...1).contains($0) ? $0 : nil }
      }
      restored = share(.restored)
      changed = share(.changed)
      shift = ((try? c.decodeIfPresent([Float].self, forKey: .shift)) ?? nil).flatMap {
        $0.count == 3 && $0.allSatisfy { $0.isFinite && abs($0) <= 200 } ? $0 : nil
      }
    }

    func encode(to encoder: Encoder) throws {
      try options.encode(to: encoder)
      var c = encoder.container(keyedBy: CodingKeys.self)
      if let originalTensorId {
        try c.encode(originalTensorId, forKey: .originalTensorId)
      } else {
        try c.encode(true, forKey: .originalIsMoodboard)
      }
      try c.encodeIfPresent(restored, forKey: .restored)
      try c.encodeIfPresent(changed, forKey: .changed)
      try c.encodeIfPresent(shift, forKey: .shift)
    }

    /// For the status bar and agents, in plain words.
    var summary: String {
      guard let restored else { return "Kept the unchanged pixels." }
      return "Put back \(Snapback.percent(restored)) of the picture exactly."
    }
  }

  /// `fraction` as a whole percent, never 0% or 100% for a share that isn't quite.
  static func percent(_ fraction: Double) -> String {
    var value = Int((fraction * 100).rounded())
    if value == 0, fraction > 0 { value = 1 }
    if value == 100, fraction < 1 { value = 99 }
    return "\(value)%"
  }

  /// A queued Keep Unchanged Pixels (`GenerationEngine.Request.snapback`): which step, in which
  /// project, against which original, and how. It names its project, as `ColorMatch.Job` does,
  /// because it reads from and saves into that one whichever project is open when it runs. Both
  /// images are found when it's queued, so it's kept across a quit with no images of its own.
  struct Job: Codable, Hashable, Sendable {
    var project: String
    /// The step whose image is compared, by the key History lists it by, which stays the same
    /// when steps are renumbered. For a step this made, the step it was made from.
    var sourceTensorId: Int64
    /// The original's image tensor; nil for the step's first moodboard picture with weight.
    var originalTensorId: Int64?
    var options: Options
    /// What the saved step records, once the job has run.
    var record: Record?

    /// The same step against the same original with the same settings: its result would be the
    /// same image, so it's never queued twice.
    func isSameJob(as other: Job) -> Bool {
      project == other.project && sourceTensorId == other.sourceTensorId && originalTensorId == other.originalTensorId
        && options.snapped == other.options.snapped
    }
  }

  /// What's known of a step without reading its images: enough to say whether Keep Unchanged
  /// Pixels can run on it (`unavailable`) and what it compares (`pair`).
  struct StepFacts: Sendable {
    var tensorId: Int64
    var isVideo = false
    /// An input entry (Imported, Moodboard and the like): not an edit a model made, as a depth map
    /// and a step saved from the Edit screen aren't either.
    var isEntry = false
    var isDepthMap = false
    var isEditScreen = false
    /// The step's input: the canvas image it was made from (an entry's key, sometimes).
    var inputTensorId: Int64?
    /// How many moodboard pictures with weight above 0 it went in with.
    var weightedMoodboardCount = 0
    var model = ""
    var loras: [String] = []
    var strength: Float = 1
    var upscaler: String?
    /// Keep Unchanged Pixels as the step ran it (`ProjectMapping.keepUnchangedPixels`).
    var keepUnchangedPixels = false
    var colorMatch: ColorMatch.Record?
    var snapback: Record?
  }

  /// A step's facts, read from its settings as `ProjectMapping` writes them.
  static func facts(of item: HistoryItem) -> StepFacts {
    let settings = item.sidecar.configuration
    var facts = StepFacts(tensorId: item.tensorId)
    facts.isVideo = item.isVideo
    facts.isEntry = item.isEntry
    facts.isDepthMap = item.sidecar.depthMap != nil
    facts.isEditScreen = item.sidecar.edit != nil
    facts.inputTensorId = item.inputTensorId
    facts.weightedMoodboardCount = item.weightedMoodboardCount
    facts.model = item.sidecar.model
    if case .array(let loras)? = settings["loras"] {
      facts.loras = loras.compactMap {
        guard case .object(let fields) = $0, case .string(let file)? = fields["file"], !file.isEmpty else { return nil }
        return file
      }
    }
    if case .number(let strength)? = settings["strength"], strength.isFinite { facts.strength = Float(min(max(strength, 0), 1)) }
    if case .string(let upscaler)? = settings["upscaler"], !upscaler.isEmpty { facts.upscaler = upscaler }
    facts.keepUnchangedPixels = settings["keepUnchangedPixels"] == .bool(true)
    facts.colorMatch = item.sidecar.colorMatch
    facts.snapback = item.sidecar.snapback
    return facts
  }

  /// Why Keep Unchanged Pixels can't run on `step`, as far as its facts say; nil when it may (its
  /// images can still not line up: `pixels(edited:original:)`, `lineUp`). It runs on an image a
  /// model made by editing the canvas (`editsCanvas`), or its moodboard picture with nothing on the
  /// canvas (`readsReferences`), on a Match Colors to Original result with an original in the
  /// project or a moodboard picture, and on its own results; never on one made with an upscaler,
  /// which is larger than what it was made from.
  static func unavailable(_ step: StepFacts) -> Failure? {
    if step.isVideo { return .video }
    if step.isEntry || step.isDepthMap || step.isEditScreen { return .notAnEdit }
    if step.upscaler != nil { return .upscaled }
    if step.snapback != nil { return step.inputTensorId == nil ? .noOriginal : nil }
    if let match = step.colorMatch { return match.originalTensorId == nil && step.weightedMoodboardCount == 0 ? .noOriginal : nil }
    let isEdit = step.inputTensorId != nil
      ? editsCanvas(model: step.model, loras: step.loras, strength: step.strength)
      : step.weightedMoodboardCount > 0 && readsReferences(model: step.model, loras: step.loras)
    return isEdit ? nil : .notAnEdit
  }

  /// What a run on `step` compares: the step whose image it takes (a key History lists steps by)
  /// and the original. The original is an image tensor, or with `originalIsKey` the step's input,
  /// whose image is the original (an entry's key names its canvas's), or nil for the source step's
  /// first moodboard picture with weight. Nil altogether when it can't run (`unavailable`).
  static func pair(_ step: StepFacts) -> (source: Int64, original: Int64?, originalIsKey: Bool)? {
    guard unavailable(step) == nil else { return nil }
    if let record = step.snapback, let input = step.inputTensorId { return (input, record.originalTensorId, false) }
    if let match = step.colorMatch { return (step.tensorId, match.originalTensorId, false) }
    guard let input = step.inputTensorId else { return (step.tensorId, nil, false) }
    return (step.tensorId, input, true)
  }

  /// Whether `step` was made with Keep Unchanged Pixels on, so what it already put back can't come
  /// back however the settings are set (the sheet says so). A mask on the canvas would have
  /// stopped it, which a step doesn't record; the note holds either way.
  static func ranDuringGeneration(_ step: StepFacts) -> Bool {
    step.snapback == nil && step.colorMatch == nil && step.keepUnchangedPixels && step.inputTensorId != nil
      && editsCanvas(model: step.model, loras: step.loras, strength: step.strength)
  }

  /// What the sheet says for a step made with it on (`ranDuringGeneration`).
  static let ranDuringGenerationNote = "Made with Keep Unchanged Pixels on: a higher threshold puts back more; nothing can bring back what was put back."

  /// Whether running `options` against `original` on `step` would make the image it already is: a
  /// step this made, with its own settings and original.
  static func repeats(_ step: StepFacts, options: Options, original: Int64?) -> Bool {
    guard let record = step.snapback else { return false }
    return record.options.snapped == options.snapped && record.originalTensorId == original
  }

  /// Both images as interleaved 8-bit RGB, once they're known to line up: the same size, and the
  /// original opaque (a transparent pixel has nothing to put back).
  static func pixels(edited: CGImage, original: CGImage) throws(Failure) -> (edited: [UInt8], original: [UInt8]) {
    guard edited.width == original.width, edited.height == original.height else {
      throw .sizeMismatch(original: (original.width, original.height), image: (edited.width, edited.height))
    }
    guard let reference = rgb8(original), let made = rgb8(edited) else { throw .unreadable }
    guard reference.isOpaque else { throw .transparentOriginal }
    return (made.rgb, reference.rgb)
  }

  /// How far, in pixels a side, a moodboard picture scaled to an image's area may miss the image's
  /// sides and still be compared with it. Sizes go in steps of 64, so few pictures match exactly;
  /// past this what's put back would sit visibly beside where the model drew it.
  static let referenceSlack = 8

  /// Why the `picture`-sized moodboard picture an image was made from can't be compared with it,
  /// nil when it can: as it is at the image's size, or resized to it when it has the same shape
  /// within `referenceSlack` and isn't smaller, since enlarging it would put back blur. `isFull` says
  /// the picture is as it came in.
  static func lineUp(
    picture: (width: Int, height: Int), image: (width: Int, height: Int), isFull: Bool = true, maxSide: Int = SizePreset.largeMaxSide
  ) -> Failure? {
    if picture == image { return nil }
    guard matchesShape(picture: picture, image: image) else {
      let suggested = suggestedSize(picture: picture, near: image, maxSide: maxSide)
      return .referenceMismatch(
        picture: (picture.width, picture.height), image: (image.width, image.height), suggested: suggested.map { ($0.width, $0.height) })
    }
    guard isLargeEnough(picture: picture, image: image) else {
      return .referenceTooSmall(
        picture: (picture.width, picture.height), image: (image.width, image.height),
        mayBeLarger: !isFull && max(picture.width, picture.height) == Moodboard.maxSide)
    }
    return nil
  }

  /// Whether an image is enough smaller than `given`, its moodboard picture at the size the model
  /// got it, that details may sit a few pixels from where they are in the picture: models place
  /// them exactly only at about the size they were given. Not for an image of another shape, which
  /// `lineUp` refuses. The full-size copy doesn't count: the model never saw it.
  static func mayDrift(given: (width: Int, height: Int), image: (width: Int, height: Int)) -> Bool {
    max(given.width, given.height) - max(image.width, image.height) > referenceSlack && matchesShape(picture: given, image: image)
  }

  /// Shown in the sheet, and told agents, for an image that may have drifted (`mayDrift`).
  static let driftNote = "This image is smaller than the moodboard picture, so details may not line up exactly. Check the result at 100%."

  private static func matchesShape(picture: (width: Int, height: Int), image: (width: Int, height: Int)) -> Bool {
    guard picture.width > 0, picture.height > 0, image.width > 0, image.height > 0 else { return false }
    let width = Double(picture.width), height = Double(picture.height)
    let scale = (Double(image.width) * Double(image.height) / (width * height)).squareRoot()
    let slack = Double(referenceSlack)
    return abs(width * scale - Double(image.width)) <= slack && abs(height * scale - Double(image.height)) <= slack
  }

  private static func isLargeEnough(picture: (width: Int, height: Int), image: (width: Int, height: Int)) -> Bool {
    image.width <= picture.width + referenceSlack && image.height <= picture.height + referenceSlack
  }

  /// The size on Create's 64-pixel grid nearest `image` that lines up with `picture`, no side past
  /// `maxSide`; nil when there's none. One smaller than the model gets the picture at, which may
  /// drift (`mayDrift`), only when every size is.
  static func suggestedSize(
    picture: (width: Int, height: Int), near image: (width: Int, height: Int), maxSide: Int
  ) -> (width: Int, height: Int)? {
    guard picture.width > 0, picture.height > 0 else { return nil }
    let scale = min(Double(Moodboard.maxSide) / Double(max(picture.width, picture.height)), 1)
    let given = (width: Int((Double(picture.width) * scale).rounded()), height: Int((Double(picture.height) * scale).rounded()))
    var best: (width: Int, height: Int)?, smaller: (width: Int, height: Int)?
    var nearest = Int.max, nearestSmaller = Int.max
    for width in stride(from: 64, through: min(picture.width + referenceSlack, maxSide), by: 64) {
      let height = SizePreset.snap(Double(width) * Double(picture.height) / Double(picture.width))
      let size = (width: width, height: height)
      guard height <= maxSide, matchesShape(picture: picture, image: size), isLargeEnough(picture: picture, image: size) else { continue }
      let distance = abs(width - image.width) + abs(height - image.height)
      if mayDrift(given: given, image: size) {
        if distance < nearestSmaller { (smaller, nearestSmaller) = (size, distance) }
      } else if distance < nearest {
        (best, nearest) = (size, distance)
      }
    }
    return best ?? smaller
  }

  /// `reference` of the moodboard picture `full`, or of `picture`, the moodboard's copy of it, when
  /// there's no full-size one.
  @concurrent static func reference(
    _ picture: CGImage, full: FullPicture.Stored?, width: Int, height: Int
  ) async throws(Failure) -> CGImage {
    if let image = full.flatMap(FullPicture.image) { return try await reference(image, width: width, height: height) }
    return try await reference(picture, isFull: false, width: width, height: height)
  }

  /// The moodboard `picture` as the original an image of `width` × `height` made from it is
  /// compared with: untouched at that size, else resized to it. Throws when they don't line up
  /// (`lineUp`), or the picture has transparent areas.
  @concurrent static func reference(_ picture: CGImage, isFull: Bool = true, width: Int, height: Int) async throws(Failure) -> CGImage {
    if let failure = lineUp(picture: (picture.width, picture.height), image: (width, height), isFull: isFull) { throw failure }
    guard let pixels = rgb8(picture) else { throw .unreadable }
    guard pixels.isOpaque else { throw .transparentReference }
    if picture.width == width, picture.height == height { return picture }
    let resized = Resample.resizeRGB8(pixels.rgb, width: picture.width, height: picture.height, toWidth: width, height: height)
    guard let image = cgImage(rgb: resized, width: width, height: height) else { throw .unreadable }
    return image
  }

  /// `edited` with its unchanged pixels put back from `original` with `options`, away from the
  /// main actor; `progress` hears how far it is (0 to 1). Stops with `CancellationError` between
  /// stages when the task is cancelled.
  @concurrent static func keepingUnchanged(
    _ edited: CGImage, original: CGImage, options: Options, progress: @escaping @Sendable (Double) -> Void = { _ in }
  ) async throws -> (image: CGImage, outcome: Outcome) {
    let options = options.snapped
    var outcome: Outcome
    // Both inputs go before the image is made, so at most the result and its copy are held then.
    do {
      let (made, reference) = try pixels(edited: edited, original: original)
      try Task.checkCancellation()
      progress(0.1)
      outcome = try run(
        output: made, reference: reference, width: edited.width, height: edited.height,
        changeThreshold: Float(options.changeThreshold), blur: Double(options.blur), feather: Double(options.feather),
        shadeMatch: options.shadeMatch, erased: coverage(of: options.erased, width: edited.width, height: edited.height),
        erasedFade: options.erasedFade, keepsAlpha: false
      ) { fraction in
        try Task.checkCancellation()
        progress(0.1 + 0.85 * fraction)
      }
    }
    let image = cgImage(rgb: outcome.pixels, width: edited.width, height: edited.height)
    // The image holds its own copy; the outcome is wanted for its figures.
    outcome.pixels = []
    guard let image else { throw Failure.unreadable }
    return (image, outcome)
  }

  /// The pixels `erased` covers in a `width` × `height` image, or in a scaled part of one
  /// (`CanvasMask.coverage`); nil with no strokes.
  static func coverage(
    of erased: CanvasMask, width: Int, height: Int, scale: (x: Double, y: Double) = (1, 1), origin: CGPoint = .zero
  ) -> [UInt8]? {
    erased.strokes.isEmpty ? nil : erased.coverage(width: width, height: height, scale: scale, origin: origin)
  }

  /// An opaque image of interleaved 8-bit RGB.
  static func cgImage(rgb: [UInt8], width: Int, height: Int) -> CGImage? {
    guard width > 0, height > 0, rgb.count == width * height * 3,
          let provider = CGDataProvider(data: Data(rgb) as CFData)
    else { return nil }
    return CGImage(
      width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 24, bytesPerRow: width * 3,
      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
      provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
  }

  /// What the Keep Unchanged Pixels… sheet previews with: both images fit to `side`, compared
  /// with the blur and feather scaled down as far as the images were, so the preview shows close to
  /// what the full-size job makes (the threshold is a pixel difference, which doesn't scale).
  /// Zoomed in past that, the part in view comes from the full images (`renderingWindow`).
  struct Preview: Sendable {
    var edited: [UInt8]
    var original: [UInt8]
    var width: Int
    var height: Int
    /// The shown size over the full size.
    var scale: Double
    /// The edit as shown, beside the result.
    var editedImage: CGImage
    /// The full-size images, which are the same size.
    var fullEdited: CGImage
    var fullOriginal: CGImage
    /// Whether the edit's details may sit beside the original's (`Snapback.mayDrift`).
    var mayDrift = false

    var fullWidth: Int { fullEdited.width }
    var fullHeight: Int { fullEdited.height }
    /// Whether zooming in shows more than the fitted preview has: not for images small enough to
    /// be previewed at their own size.
    var rendersWindows: Bool { width < fullWidth || height < fullHeight }

    /// As Match Colors… shows its pictures.
    static let side = ColorMatch.Preview.side

    /// The result of `options` at the preview's size, with the changed areas marked over it, and
    /// the shares put back exactly and changed.
    struct Rendered: Sendable {
      var image: CGImage
      var marked: CGImage
      var restored: Double
      var changed: Double
      /// What shade matching moved the changed part by, for the zoomed-in part to use too.
      var shift: SIMD3<Float>?
    }

    /// A part of the full-size result (`renderingWindow`), and where it lies in the image, in its
    /// pixels.
    struct RenderedWindow: Sendable {
      var window: EditPipeline.Window
      var image: CGImage
      var marked: CGImage
      var rect: CGRect
    }

    /// `options` at the preview's size (`scale`). `check` runs between the comparison's stages and
    /// can throw to stop.
    func render(_ options: Options, check: () throws -> Void) rethrows -> Rendered? {
      let options = options.snapped
      let outcome = try Snapback.run(
        output: edited, reference: original, width: width, height: height, changeThreshold: Float(options.changeThreshold),
        blur: Double(options.blur) * scale, feather: Double(options.feather) * scale, shadeMatch: options.shadeMatch,
        erased: Snapback.coverage(
          of: options.erased, width: width, height: height,
          scale: (Double(width) / Double(fullWidth), Double(height) / Double(fullHeight))),
        erasedFade: options.erasedFade * scale, keepsAlpha: true
      ) { _ in try check() }
      guard let alpha = outcome.alpha, let image = cgImage(rgb: outcome.pixels, width: width, height: height),
            let marked = cgImage(rgb: Self.marked(outcome.pixels, alpha: alpha), width: width, height: height)
      else { return nil }
      return Rendered(image: image, marked: marked, restored: outcome.restored, changed: outcome.changed, shift: outcome.shift)
    }

    /// `pixels` with the kept part tinted toward a strong magenta, as far as it was kept.
    static func marked(_ pixels: [UInt8], alpha: [Float]) -> [UInt8] {
      var marked = pixels
      let tint: (Float, Float, Float) = (255, 0, 160)
      for i in 0..<alpha.count where alpha[i] > 0 {
        let a = alpha[i] * 0.55
        marked[i * 3] = UInt8(Float(marked[i * 3]) * (1 - a) + tint.0 * a)
        marked[i * 3 + 1] = UInt8(Float(marked[i * 3 + 1]) * (1 - a) + tint.1 * a)
        marked[i * 3 + 2] = UInt8(Float(marked[i * 3 + 2]) * (1 - a) + tint.2 * a)
      }
      return marked
    }

    /// What's compared to make `window` as it is in the whole image: `reach` more on every side
    /// (and a pixel or two for the rounding of a scaled one), inside the image.
    static func compared(for window: EditPipeline.Window, reach: Int, imageWidth: Int, imageHeight: Int) -> EditPipeline.Window {
      let margin = reach + (window.scale < 1 ? Int((2 / max(window.scale, 1e-3)).rounded(.up)) : 0)
      let left = max(window.x - margin, 0), top = max(window.y - margin, 0)
      let right = min(window.x + window.width + margin, imageWidth), bottom = min(window.y + window.height + margin, imageHeight)
      return EditPipeline.Window(x: left, y: top, width: max(right - left, 0), height: max(bottom - top, 0), scale: window.scale)
    }

    /// The part of the result `window` covers, compared at the window's scale from the full-size
    /// images: at 100% and closer, the pixels the job makes. `shift` is the fitted preview's shade
    /// shift, which takes the whole image to measure. Away from the main actor, stopping with
    /// `CancellationError` when the task is cancelled.
    @concurrent func renderingWindow(
      _ window: EditPipeline.Window, options: Options, shift: SIMD3<Float>?
    ) async throws -> RenderedWindow? {
      let options = options.snapped
      let compared = Self.compared(for: window, reach: options.reach, imageWidth: fullWidth, imageHeight: fullHeight)
      guard compared.width > 0, compared.height > 0 else { return nil }
      let edited = try await EditOriginal.window(fullEdited, compared)
      let original = try await EditOriginal.window(fullOriginal, compared)
      guard let made = rgb8(edited)?.rgb, let reference = rgb8(original)?.rgb else { return nil }
      try Task.checkCancellation()
      let width = edited.width, height = edited.height
      let scale = (x: Double(width) / Double(compared.width), y: Double(height) / Double(compared.height))
      let outcome = try Snapback.run(
        output: made, reference: reference, width: width, height: height, changeThreshold: Float(options.changeThreshold),
        blur: Double(options.blur) * window.scale, feather: Double(options.feather) * window.scale, shadeMatch: false,
        erased: Snapback.coverage(
          of: options.erased, width: width, height: height, scale: scale,
          origin: CGPoint(x: -Double(compared.x) * scale.x, y: -Double(compared.y) * scale.y)),
        erasedFade: options.erasedFade * window.scale, fixedShift: options.shadeMatch ? shift : nil, keepsAlpha: true
      ) { _ in try Task.checkCancellation() }
      guard let alpha = outcome.alpha else { return nil }
      // The whole pixels inside the window.
      let left = Int((Double(window.x - compared.x) * scale.x).rounded(.up))
      let top = Int((Double(window.y - compared.y) * scale.y).rounded(.up))
      let right = min(Int((Double(window.x + window.width - compared.x) * scale.x).rounded(.down)), width)
      let bottom = min(Int((Double(window.y + window.height - compared.y) * scale.y).rounded(.down)), height)
      guard right > left, bottom > top else { return nil }
      var pixels = [UInt8](), weights = [Float]()
      pixels.reserveCapacity((right - left) * (bottom - top) * 3)
      weights.reserveCapacity((right - left) * (bottom - top))
      for y in top..<bottom {
        pixels += outcome.pixels[(y * width + left) * 3..<(y * width + right) * 3]
        weights += alpha[y * width + left..<y * width + right]
      }
      guard let image = cgImage(rgb: pixels, width: right - left, height: bottom - top),
            let marked = cgImage(rgb: Self.marked(pixels, alpha: weights), width: right - left, height: bottom - top)
      else { return nil }
      return RenderedWindow(
        window: window, image: image, marked: marked,
        rect: CGRect(
          x: Double(compared.x) + Double(left) / scale.x, y: Double(compared.y) + Double(top) / scale.y,
          width: Double(right - left) / scale.x, height: Double(bottom - top) / scale.y))
    }

    /// `render` away from the main actor, stopping with `CancellationError` when the task is
    /// cancelled: a slider being dragged asks for many, and only the last matters.
    @concurrent func rendering(_ options: Options) async throws -> Rendered? {
      try render(options) { try Task.checkCancellation() }
    }

    /// Reads both images and fits them to `side`, away from the main actor; throws when they don't
    /// line up (`pixels(edited:original:)`).
    @concurrent static func make(edited: CGImage, original: CGImage) async throws(Failure) -> Preview {
      guard edited.width == original.width, edited.height == original.height else {
        throw .sizeMismatch(original: (original.width, original.height), image: (edited.width, edited.height))
      }
      guard let editedRGBA = ColorMatch.rgba(edited), let originalRGBA = ColorMatch.rgba(original) else { throw .unreadable }
      guard !stride(from: 3, to: originalRGBA.count, by: 4).contains(where: { originalRGBA[$0] != 255 }) else {
        throw .transparentOriginal
      }
      let size = ColorMatch.fitSize(width: edited.width, height: edited.height, side: side)
      func rgb(_ rgba: [UInt8]) -> [UInt8] {
        let small = ColorMatch.downsampled(rgba, width: edited.width, height: edited.height, fit: side)
        var rgb = [UInt8](repeating: 0, count: size.width * size.height * 3)
        for i in 0..<(size.width * size.height) {
          rgb[i * 3] = small[i * 4]
          rgb[i * 3 + 1] = small[i * 4 + 1]
          rgb[i * 3 + 2] = small[i * 4 + 2]
        }
        return rgb
      }
      let shownEdit = rgb(editedRGBA)
      guard let editedImage = cgImage(rgb: shownEdit, width: size.width, height: size.height) else { throw .unreadable }
      return Preview(
        edited: shownEdit, original: rgb(originalRGBA), width: size.width, height: size.height,
        scale: Double(size.width) / Double(edited.width), editedImage: editedImage, fullEdited: edited, fullOriginal: original)
    }
  }

  /// Why Keep Unchanged Pixels can't run, or didn't.
  enum Failure: LocalizedError, Equatable {
    case video, noImage, notAnEdit, noOriginal, upscaled, transparentOriginal, sameSettings, unreadable, noSettings
    case sizeMismatch(original: (Int, Int), image: (Int, Int))
    /// A moodboard picture of another shape, with the size nearest the image's that would line up.
    case referenceMismatch(picture: (Int, Int), image: (Int, Int), suggested: (Int, Int)?)
    /// One smaller than the image; `mayBeLarger` when it's the moodboard's own copy, at the size
    /// larger pictures are scaled down to.
    case referenceTooSmall(picture: (Int, Int), image: (Int, Int), mayBeLarger: Bool)
    case transparentReference
    /// The one-click command on an image that may have drifted (`mayDrift`), which the sheet takes.
    case mayDrift
    case projectMissing(String), stepMissing(String), failed(String)

    var errorDescription: String? {
      switch self {
      case .video: "Keep Unchanged Pixels works on images, not videos."
      case .noImage: "This step has no image of its own to compare."
      case .notAnEdit: "This image wasn't made by editing another, so there's nothing to compare it with."
      case .noOriginal: "This image has no original in the project that it lines up with."
      case .upscaled: "This image was upscaled as it was made, so it doesn't line up with its original."
      case .transparentOriginal: "The original has transparent areas, so there's nothing to put back there."
      case .sameSettings: "This image already has these settings."
      case .unreadable: "The image or its original couldn't be read."
      case .noSettings: "There are no settings to save the result with yet: wait for the model list to load."
      case .sizeMismatch(let original, let image):
        "The original is \(original.0)×\(original.1) and this image \(image.0)×\(image.1), so they don't line up."
      case .referenceMismatch(let picture, let image, let suggested):
        "The moodboard picture is \(picture.0)×\(picture.1) and this image \(image.0)×\(image.1), so they don't line up."
          + (suggested.map { " A size of \($0.0)×\($0.1) would." } ?? "")
      case .referenceTooSmall(let picture, let image, let mayBeLarger):
        "The moodboard picture is \(picture.0)×\(picture.1), smaller than this image (\(image.0)×\(image.1))."
          + (mayBeLarger ? " If your picture is larger, add it to the moodboard again, which keeps it at full size, and generate again." : "")
      case .transparentReference: "The moodboard picture has transparent areas, so there's nothing to put back there."
      case .mayDrift:
        "This image is smaller than the moodboard picture, so details may not line up. Use Keep Unchanged Pixels… to check it first."
      case .projectMissing(let name): "The project “\(name)” the image was in is no longer there."
      case .stepMissing(let name): "The image is no longer in the project “\(name)”."
      case .failed(let message): message
      }
    }

    static func == (lhs: Failure, rhs: Failure) -> Bool {
      lhs.errorDescription == rhs.errorDescription
    }
  }
}
