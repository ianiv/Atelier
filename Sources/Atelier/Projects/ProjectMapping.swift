@preconcurrency import _MediaGenerationKit
@preconcurrency import DataModels
import Foundation
import ProjectFormat

/// Conversion between Atelier's settings dump (MGK's `Configuration` field by field) and Draw
/// Things' `TensorHistoryNode`, following the engine's own bridge (`JSGenerationConfiguration` in
/// Libraries/Scripting/Sources/ScriptModels.swift): sizes and tiles are stored in 64-pixel units, fps/motion/frame-noise use their node names, and
/// causal inference is "enabled" when its value is above zero.
///
/// The two schemas declare their enums in the same order, so enums convert by raw value.
nonisolated enum ProjectMapping {
  struct Step {
    var lineage: Int64
    var logicalTime: Int64
    var model: String
    var prompt: String
    var negativePrompt: String
    var seed: UInt32
    var tensorId: Int64
    var previewId: Int64
    var wallClock: Int64
    var generationTime: Double
    var reason: ProjectFormat.Reason
    /// False for an image brought in from outside (Draw Things' Imported steps).
    var generated = true
    /// How many moodboard images the step has (`tensormoodboarddata` rows).
    var moodboardCount = 0
    /// For a step generated from the canvas (Edit), the image tensor of its input: the step
    /// before it. Kept in `profile_data`, see `Profile`.
    var inputTensorId: Int64?
    /// The image tensor of the step this one follows (its parent), nil for the first step. Kept
    /// in `profile_data`, see `Profile`.
    var parentTensorId: Int64?
    /// A video frame: its clip (a `clip` row) and its place in it.
    var clipId: Int64?
    var indexInAClip = 0
    /// The clip has a soundtrack.
    var hasAudio = false
    /// The audio file a video run took, stored as an `audio_<id>` tensor. Kept in `profile_data`.
    var inputAudioId: Int64?
    /// How long each phase of the run took, kept as `profile_data` timings (first frame only).
    var timings: GenerationTimings?
    /// A refined region merged back into its input (`CanvasMerge`): where the frame was and the
    /// mask. Kept in `profile_data`.
    var refine: RefineRecord?
    /// A step made by Match Colors to Original: how, and from which original. Kept in
    /// `profile_data`.
    var colorMatch: ColorMatch.Record?
    /// A step saved from the Edit screen: its look and everything it was rendered with
    /// (`Edit.Record`). Kept in `profile_data`.
    var edit: Edit.Record?
    /// A step made by Extract Depth Map (`DepthMap.Record`). Kept in `profile_data`.
    var depthMap: DepthMap.Record?
    /// A step made by Keep Unchanged Pixels after a generation (`Snapback.Record`). Kept in
    /// `profile_data`.
    var snapback: Snapback.Record?
    /// The full-size copies of its moodboard pictures. Kept in `profile_data`.
    var fullPictures: [FullPictureRecord] = []
    /// A layered step (a merged refine): how many layers it has (`data_stored`) and the top
    /// layer's position and density, which Draw Things keeps as the node's content offset and
    /// `scale_factor_by_120` (`ImageHistoryManager` reads both back with the step's layers).
    var layerCount: Int32?
    var contentOffset: (x: Int32, y: Int32)?
    var canvasScale: Int32?
    /// An input entry's own key (see `Profile.entryKey`), and the canvas mask it holds. Kept in
    /// `profile_data`.
    var entryKey: Int64?
    var entryMask: CanvasMask?
    /// Written by `Project.appendEntry` (`Profile.inputEntry`).
    var isEntry = false
    /// An Imported entry made by New Sketch (`Profile.sketch`).
    var isSketch = false
    /// A video brought in from outside, kept as a file beside the project (`Media`). Kept in
    /// `profile_data`.
    var media: Media.Record?
    /// An input entry's moodboard clips and audio files (`MoodboardMediaRecord`). Kept in
    /// `profile_data`.
    var moodboardMedia: [MoodboardMediaRecord]?
    /// An H3 Ref2VA run's references in request order (`Ref2VAReferenceRecord`). Kept in
    /// `profile_data`, first frame only.
    var ref2vaReferences: [Ref2VAReferenceRecord]?
    /// The agent job that made it (`Profile.agentJobId`), first frame only.
    var agentJobID: String?
  }

  /// An agent job id as `AgentTasks.newJobID` makes them, `job-` and a UUID; nil for anything else.
  static func validAgentJobID(_ id: String?) -> String? {
    guard let id, id.hasPrefix("job-"), UUID(uuidString: String(id.dropFirst(4))) != nil else { return nil }
    return id
  }

  /// `profile_data`: Draw Things' `GenerationProfile` as snake-case JSON (timings and duration),
  /// plus Atelier's `input_tensor_id` for Edit steps and `parent_tensor_id` for every step. Draw
  /// Things has no field for "this step was made from the canvas": in its model every step's
  /// input is the canvas, i.e. the step before. Atelier's Generate mode ignores the canvas, so
  /// Edit steps carry the input's tensor id here. The parent link keeps branches intact where
  /// Draw Things' own rule (the step one earlier with the greatest lineage not above this one's)
  /// stops holding after a fork renumbers a branch (see `Project.append`). Video frames add
  /// `input_audio_id`: the audio file the run took (H3 Ref2VA, LongCat), which Draw Things doesn't
  /// keep. A step made by refining part of its input and merging the result back adds
  /// `refine_rect` (the frame in the input's pixels), `refine_scale` and `refine_offset` (the
  /// canvas zoom and offset) and `refine_mask` (the painted strokes), so Use Settings can put the
  /// input back as it was; the mask itself is also the step's `binary_mask` layer, as Draw Things
  /// keeps a canvas mask. A step made by Match Colors to Original adds `color_match` (strength,
  /// luminance and the original's tensor), so matching it again uses that original rather than its
  /// input, the image it was matched from. An input entry (a Moodboard, Clear or Mask step, written
  /// as `ImageHistoryManager.pushHistory` writes Draw Things' own with those reasons) adds
  /// `entry_key`, the id History lists it by: it has no image of its own, or shows the canvas's,
  /// which the image's own step is listed by (see `ProjectTree`). Ids are in a band no tensor uses.
  /// It also adds `entry_mask`, the canvas mask as it was, kept as strokes rather than as the
  /// layer's `binary_mask`: the layer rows are the canvas step's own, shared, and a mask on them
  /// would change how that image composites wherever it's read by tensor. A video brought in from
  /// outside adds `media` (`Media.Record`): its file in the project's media folder, whose first
  /// frame the step is. Draw Things decodes the profile with Codable, which skips the extra keys.
  struct Profile: Codable {
    var timings: [Timing] = []
    var duration: Double
    var inputTensorId: Int64?
    /// The parent step's image tensor; 0 records a step with no parent.
    var parentTensorId: Int64?
    var inputAudioId: Int64?
    var refineRect: [Double]?
    var refineScale: Double?
    var refineOffset: [Double]?
    var refineMask: CanvasMask?
    var colorMatch: ColorMatch.Record?
    /// A step saved from the Edit screen (`edit`): its look, and what it was rendered with, the
    /// large data (real noise, histograms, LUT) named by `edit_*` tensors in the store
    /// (`Edit.Record`), so it renders again exactly once the profile is gone.
    var edit: Edit.Record?
    /// A step made by Extract Depth Map (`depth_map`): the depth model's name, nothing more.
    var depthMap: DepthMap.Record?
    /// A step made by Keep Unchanged Pixels after a generation (`snapback`): its settings, its
    /// original's tensor and what it did. Not Draw Things' `snapback_*` settings, which are the
    /// node's configuration fields.
    var snapback: Snapback.Record?
    var entryKey: Int64?
    var entryMask: CanvasMask?
    /// Marks a step `Project.appendEntry` wrote (`input_entry`), an Imported one too, which has no
    /// key: only marked steps are input entries, holding the whole moodboard and the canvas mask.
    /// Imported steps written before entries existed, and Draw Things' own, stay plain inputs.
    var inputEntry: Bool?
    /// Marks an Imported entry made by New Sketch (`sketch`): its image is the blank base, and the
    /// strokes drawn on it are its paint layer (`Project.storedPaint`), which History shows baked
    /// into its tile and image. A flag rather than a reason of its own, so Draw Things still reads
    /// it as the Imported step it is.
    var sketch: Bool?
    /// The step's scheduler (`Denoiser.Scheduler` case name, as the settings dump has it), only
    /// when not the sampler's own. Draw Things' schema has no field for it, and its configuration
    /// would run the step on the sampler's own schedule.
    var scheduler: String?
    /// A video kept as a file in the project's media folder (`Media.Record`): this step is its
    /// first frame and stands for it.
    var media: Media.Record?
    /// The step's Self-Refine settings (`self_refine`), only when it was on. Draw Things has no
    /// such setting; a step without it ran without.
    var selfRefine: SelfRefineRecord?
    /// Empty Picture's step count (`empty_picture_steps`), only for a MiniMax H3 Image text-to-image
    /// step that ran with it (`ProjectMapping.takesEmptyPicture`). Draw Things has no such setting.
    var emptyPictureSteps: Int?
    /// Use Clip's Sound (`use_clip_sound`), for a MiniMax H3 Ref2VA step only
    /// (`ProjectMapping.takesClipSound`), on or off. Draw Things has no such setting; a step without
    /// it was made before the setting existed, and Use Settings leaves the setting as it is.
    var useClipSound: Bool?
    /// Keep Unchanged Pixels (`keep_unchanged_pixels`), on or off, for an image step with an input
    /// (`ProjectMapping.recordsKeepUnchangedPixels`). Draw Things has no such setting. Such a step
    /// without it was made before every model had it: it ran with it on for Ideogram 4.6 dev, off
    /// for every other model, and Use Settings turns it so.
    var keepUnchangedPixels: Bool?
    /// An input entry's moodboard clips and audio files (`moodboard_media`), where they sit among
    /// its images (`MoodboardMediaRecord`): the images are its moodboard rows, as Draw Things
    /// keeps them; these are Atelier's, which Draw Things has no rows for.
    var moodboardMedia: [MoodboardMediaRecord]?
    /// The full-size copies of the step's moodboard pictures (`moodboard_full`,
    /// `FullPictureRecord`): its moodboard rows hold the smaller ones the model gets.
    var moodboardFull: [FullPictureRecord]?
    /// An H3 Ref2VA run's references in the order it took them (`ref2va_references`,
    /// `Ref2VAReferenceRecord`): what its labels counted, and what Use Settings puts back on the
    /// moodboard. Small: ids and places, the sound in the store.
    var ref2vaReferences: [Ref2VAReferenceRecord]?
    /// The step's size (`size`, width and height), only when it's off the 64-pixel grid the
    /// node's `start_width`/`start_height` count in: an upscale to 864×576 (Kandinsky VSR's ×2.25)
    /// or 1920×1080 would otherwise read back as 832×576 or 1920×1024, and a later upscale or
    /// export would take that size. Draw Things reads the node's.
    var size: [Int]?
    /// The VAE file the step was decoded with in place of its model's own (`autoencoder`, the
    /// settings dump's VAE). Draw Things has no such setting and decodes with the model's own.
    var autoencoder: String?
    /// The agent job that made the step (`agent_job_id`, `validAgentJobID`), which `get_image`
    /// finds it by: a step number can't say which of the sibling steps sharing it a job made. The
    /// name is spelled for `convertFromSnakeCase`, which reads `agent_job_id` as `agentJobId`.
    var agentJobId: String?

    /// The band entry keys come from: above the audio tensors' (`Project.append`), so a key is
    /// never a tensor's id.
    static let entryKeys: ClosedRange<Int64> = 2_200_000_000...2_999_999_999

    var refine: RefineRecord? {
      get {
        guard let refineRect, refineRect.count == 4 else { return nil }
        return RefineRecord(rect: refineRect, scale: refineScale, offset: refineOffset ?? [0, 0], mask: refineMask)
      }
      set {
        refineRect = newValue?.rect
        refineScale = newValue?.scale
        refineOffset = newValue?.offset
        refineMask = newValue?.mask
      }
    }

    struct Timing: Codable {
      var durations: [Double]
      var name: String
    }

    var bytes: [UInt8] {
      let encoder = JSONEncoder()
      encoder.keyEncodingStrategy = .convertToSnakeCase
      return (try? encoder.encode(self)).map { [UInt8]($0) } ?? []
    }

    init(
      duration: Double, inputTensorId: Int64?, parentTensorId: Int64?, inputAudioId: Int64? = nil,
      timings: [Timing] = [], refine: RefineRecord? = nil, colorMatch: ColorMatch.Record? = nil,
      edit: Edit.Record? = nil, depthMap: DepthMap.Record? = nil, snapback: Snapback.Record? = nil, entryKey: Int64? = nil,
      entryMask: CanvasMask? = nil,
      inputEntry: Bool? = nil, sketch: Bool? = nil, scheduler: String? = nil, media: Media.Record? = nil,
      selfRefine: SelfRefineRecord? = nil, emptyPictureSteps: Int? = nil, useClipSound: Bool? = nil,
      keepUnchangedPixels: Bool? = nil, moodboardMedia: [MoodboardMediaRecord]? = nil, ref2vaReferences: [Ref2VAReferenceRecord]? = nil,
      moodboardFull: [FullPictureRecord]? = nil,
      size: [Int]? = nil, autoencoder: String? = nil, agentJobId: String? = nil
    ) {
      self.moodboardFull = moodboardFull
      self.autoencoder = autoencoder
      self.agentJobId = agentJobId
      self.moodboardMedia = moodboardMedia
      self.ref2vaReferences = ref2vaReferences
      self.size = size
      self.media = media
      self.selfRefine = selfRefine
      self.emptyPictureSteps = emptyPictureSteps
      self.useClipSound = useClipSound
      self.keepUnchangedPixels = keepUnchangedPixels
      self.timings = timings
      self.duration = duration
      self.inputTensorId = inputTensorId
      self.parentTensorId = parentTensorId
      self.inputAudioId = inputAudioId
      self.refine = refine
      self.colorMatch = colorMatch
      self.edit = edit
      self.depthMap = depthMap
      self.snapback = snapback
      self.entryKey = entryKey
      self.entryMask = entryMask
      self.inputEntry = inputEntry
      self.sketch = sketch
      self.scheduler = scheduler
    }

    private enum CodingKeys: String, CodingKey {
      case timings, duration, inputTensorId, parentTensorId, inputAudioId, refineRect, refineScale, refineOffset
      case refineMask, colorMatch, edit, depthMap, snapback, entryKey, entryMask, inputEntry, sketch, scheduler, media
      case selfRefine, emptyPictureSteps, useClipSound, keepUnchangedPixels, moodboardMedia, moodboardFull, ref2vaReferences, size, autoencoder, agentJobId
    }

    /// Lenient past `duration`: a key that doesn't read (written by a later version, say) is left
    /// out rather than losing the whole profile, and with it the step's parent, input and timings.
    /// Draw Things always writes `duration`.
    init(from decoder: Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      func lenient<T: Decodable>(_ type: T.Type, _ key: CodingKeys) -> T? { (try? c.decodeIfPresent(type, forKey: key)) ?? nil }
      duration = try c.decode(Double.self, forKey: .duration)
      timings = lenient([Timing].self, .timings) ?? []
      inputTensorId = lenient(Int64.self, .inputTensorId)
      parentTensorId = lenient(Int64.self, .parentTensorId)
      inputAudioId = lenient(Int64.self, .inputAudioId)
      refineRect = lenient([Double].self, .refineRect)
      refineScale = lenient(Double.self, .refineScale)
      refineOffset = lenient([Double].self, .refineOffset)
      refineMask = lenient(CanvasMask.self, .refineMask)
      colorMatch = lenient(ColorMatch.Record.self, .colorMatch)
      edit = lenient(Edit.Record.self, .edit)
      depthMap = lenient(DepthMap.Record.self, .depthMap)
      snapback = lenient(Snapback.Record.self, .snapback)
      entryKey = lenient(Int64.self, .entryKey)
      entryMask = lenient(CanvasMask.self, .entryMask)
      inputEntry = lenient(Bool.self, .inputEntry)
      sketch = lenient(Bool.self, .sketch)
      scheduler = lenient(String.self, .scheduler)
      autoencoder = VAEChoices.validFile(lenient(String.self, .autoencoder))
      // Read from a project file: a record that doesn't describe a real video is none.
      media = lenient(Media.Record.self, .media).flatMap { $0.isValid ? $0 : nil }
      selfRefine = lenient(SelfRefineRecord.self, .selfRefine).flatMap(\.validated)
      emptyPictureSteps = lenient(Int.self, .emptyPictureSteps).flatMap { (1...1_000).contains($0) ? $0 : nil }
      useClipSound = lenient(Bool.self, .useClipSound)
      keepUnchangedPixels = lenient(Bool.self, .keepUnchangedPixels)
      // Read from a project file: each record checked, and no more than a board could hold.
      moodboardMedia = MoodboardMediaRecord.validated(lenient([LenientMediaRecord].self, .moodboardMedia)?.compactMap(\.record))
      moodboardFull = FullPictureRecord.validated(lenient([FullPictureRecord].self, .moodboardFull))
      ref2vaReferences = lenient([LenientReference].self, .ref2vaReferences).flatMap { list in
        list.contains { $0.record == nil } ? nil : Ref2VAReferenceRecord.validated(list.compactMap(\.record))
      }
      size = lenient([Int].self, .size).flatMap { $0.count == 2 && $0.allSatisfy { (1...65_536).contains($0) } ? $0 : nil }
      agentJobId = ProjectMapping.validAgentJobID(lenient(String.self, .agentJobId))
    }

    /// A record, or nil for one that doesn't read, so one bad record doesn't lose the rest.
    private struct LenientMediaRecord: Decodable {
      var record: MoodboardMediaRecord?
      init(from decoder: Decoder) throws { record = try? MoodboardMediaRecord(from: decoder) }
    }

    /// As `LenientMediaRecord`; a list with a bad record is dropped whole (`Ref2VAReferenceRecord.validated`).
    private struct LenientReference: Decodable {
      var record: Ref2VAReferenceRecord?
      init(from decoder: Decoder) throws { record = try? Ref2VAReferenceRecord(from: decoder) }
    }

    init?(_ bytes: [UInt8]) {
      guard !bytes.isEmpty else { return nil }
      let decoder = JSONDecoder()
      decoder.keyDecodingStrategy = .convertFromSnakeCase
      guard let profile = try? decoder.decode(Profile.self, from: Data(bytes)) else { return nil }
      self = profile
    }
  }

  /// One reference of an H3 Ref2VA run, in the order the run took them (`Profile.ref2vaReferences`):
  /// the canvas (`canvas_clip`, its tensor, or `canvas_picture`, the step's input), the moodboard's
  /// entries (`picture`, the step's `picture_index`-th moodboard row; `clip`, the project's clip
  /// whose first frame is `tensor_id`; `audio`, an `audio_<audio_id>` tensor at `sample_rate`,
  /// shared as an entry's is, or `left_out` when it couldn't be kept), and the Audio box last
  /// (`audio_box`, the step's `input_audio_id`). `sound` says whether a clip's soundtrack went in,
  /// which its label counted.
  struct Ref2VAReferenceRecord: Codable, Equatable, Sendable {
    var kind: String
    var tensorId: Int64?
    var audioId: Int64?
    var pictureIndex: Int?
    var sound: Bool?
    var sampleRate: Int?
    var name: String?

    static func canvasClip(tensorId: Int64, sound: Bool) -> Self { Self(kind: "canvas_clip", tensorId: tensorId, sound: sound) }
    static let canvasPicture = Self(kind: "canvas_picture")
    static func picture(_ index: Int) -> Self { Self(kind: "picture", pictureIndex: index) }
    static func clip(tensorId: Int64, sound: Bool) -> Self { Self(kind: "clip", tensorId: tensorId, sound: sound) }
    static func audio(id: Int64, sampleRate: Int, name: String) -> Self {
      Self(kind: "audio", audioId: id, sampleRate: sampleRate, name: name)
    }

    static func leftOut(name: String) -> Self { Self(kind: "left_out", name: name) }
    static let audioBox = Self(kind: "audio_box")

    /// The audio's tensor name in the store.
    var audioTensorName: String? { kind == "audio" ? audioId.map { "audio_\($0)" } : nil }
    /// Whether it was one of the moodboard's entries.
    var isBoardEntry: Bool { ["picture", "clip", "audio", "left_out"].contains(kind) }

    /// More than a run takes (`Ref2VAReferences.maximumFiles`, the canvas and Audio box among them,
    /// with room to spare): a list past it isn't one Atelier wrote.
    static let maximumCount = 32

    /// This record as a project file may give it, checked: a known kind with what it needs (a
    /// clip's tensor, an audio file's id in `MoodboardMediaRecord.audioIds` and a rate audio could
    /// have, a picture's row), nothing else kept. Nil for one that doesn't hold up.
    var validated: Self? {
      func named() -> String {
        let name = String((name ?? "").prefix(255))
        return name.isEmpty ? "Audio" : name
      }
      switch kind {
      case "canvas_clip":
        guard let tensorId, tensorId > 0 else { return nil }
        return .canvasClip(tensorId: tensorId, sound: sound == true)
      case "canvas_picture": return .canvasPicture
      case "picture":
        guard let pictureIndex, (0..<MoodboardMediaRecord.maximumCount).contains(pictureIndex) else { return nil }
        return .picture(pictureIndex)
      case "clip":
        guard let tensorId, tensorId > 0 else { return nil }
        return .clip(tensorId: tensorId, sound: sound == true)
      case "audio":
        guard let audioId, MoodboardMediaRecord.audioIds.contains(audioId), let sampleRate, (1_000...768_000).contains(sampleRate)
        else { return nil }
        return .audio(id: audioId, sampleRate: sampleRate, name: named())
      case "left_out": return .leftOut(name: named())
      case "audio_box": return .audioBox
      default: return nil
      }
    }

    /// `records` as a project file gives them, or nil: the order is what the labels counted, so a
    /// list with a record that doesn't hold up, one too long, a canvas anywhere but first, or an
    /// Audio box anywhere but last, isn't trusted at all.
    static func validated(_ records: [Self]?) -> [Self]? {
      guard let records, !records.isEmpty, records.count <= maximumCount else { return nil }
      let checked = records.compactMap(\.validated)
      guard checked.count == records.count else { return nil }
      for (index, record) in checked.enumerated() {
        if record.kind.hasPrefix("canvas_"), index != 0 { return nil }
        if record.kind == "audio_box", index != checked.count - 1 { return nil }
      }
      return checked
    }

    /// The moodboard entries of `records` as an input entry records them (`MoodboardMediaRecord`),
    /// each at its place among the run's moodboard entries, its pictures (the step's moodboard
    /// rows, in order) filling the rest: what Use Settings puts back on the board.
    static func boardMedia(_ records: [Self]) -> [MoodboardMediaRecord] {
      var media: [MoodboardMediaRecord] = []
      for (index, record) in records.filter(\.isBoardEntry).enumerated() {
        switch record.kind {
        case "clip": if let tensorId = record.tensorId { media.append(.clip(tensorId: tensorId, index: index)) }
        case "audio":
          if let id = record.audioId, let rate = record.sampleRate {
            media.append(.audio(id: id, sampleRate: rate, name: record.name ?? "Audio", index: index))
          }
        case "left_out": media.append(.leftOut(name: record.name ?? "Audio", index: index))
        default: break
        }
      }
      return media
    }
  }

  /// One clip or audio file on an input entry's moodboard (`Profile.moodboardMedia`), the H3
  /// Ref2VA references Draw Things' moodboard rows have no place for. `index` is its place on the
  /// whole board, so restoring the entry puts it back among the images. A clip is a link to the
  /// project's clip whose first frame is `tensorId`, as the board held it; an audio file is the
  /// project's `audio_<audioId>` tensor (PCM in [channels, samples] order at `sampleRate`), shared
  /// by every entry holding the same sound (`Project.appendEntry`), never the file's bytes here.
  struct MoodboardMediaRecord: Codable, Equatable, Sendable {
    var kind: String
    var index: Int
    var tensorId: Int64?
    var audioId: Int64?
    var sampleRate: Int?
    /// The name the audio file was added under.
    var name: String?

    static func clip(tensorId: Int64, index: Int) -> MoodboardMediaRecord {
      MoodboardMediaRecord(kind: "clip", index: index, tensorId: tensorId)
    }

    static func audio(id: Int64, sampleRate: Int, name: String, index: Int) -> MoodboardMediaRecord {
      MoodboardMediaRecord(kind: "audio", index: index, audioId: id, sampleRate: sampleRate, name: name)
    }

    /// An audio file the entry couldn't keep (`Project.EntryMedia.leftOut`): only its place and name.
    static func leftOut(name: String, index: Int) -> MoodboardMediaRecord {
      MoodboardMediaRecord(kind: "left_out", index: index, name: name)
    }

    var isClip: Bool { kind == "clip" }
    /// The audio's tensor name in the store.
    var audioTensorName: String? { kind == "audio" ? audioId.map { "audio_\($0)" } : nil }

    /// The most a project file may say a board holds.
    static let maximumCount = 64
    /// The band moodboard audio ids come from: none of the random audio ids' (`Project.append`),
    /// so a soundtrack's or a run's audio tensor is never shared with an entry, whose ref-counts
    /// differ (`Project.delete`).
    static let audioIds: ClosedRange<Int64> = 4_000_000_000...4_999_999_999

    /// This record as a project file may give it, checked: a known kind with its id (a clip's an
    /// image tensor's band, an audio file's in `audioIds`), a place on the board, a sample rate
    /// audio could have, and a name of reasonable length. Nil for one that doesn't hold up.
    var validated: MoodboardMediaRecord? {
      guard (0..<Self.maximumCount * 4).contains(index) else { return nil }
      switch kind {
      case "clip":
        guard let tensorId, tensorId > 0 else { return nil }
        return .clip(tensorId: tensorId, index: index)
      case "audio":
        guard let audioId, Self.audioIds.contains(audioId), let sampleRate, (1_000...768_000).contains(sampleRate) else { return nil }
        let name = String((name ?? "").prefix(255))
        return .audio(id: audioId, sampleRate: sampleRate, name: name.isEmpty ? "Audio" : name, index: index)
      case "left_out":
        let name = String((name ?? "").prefix(255))
        return .leftOut(name: name.isEmpty ? "Audio" : name, index: index)
      default:
        return nil
      }
    }

    /// `records` as a project file gives them: each checked (`validated`), at most `maximumCount`,
    /// one per board place, in board order. Nil when none hold up.
    static func validated(_ records: [MoodboardMediaRecord]?) -> [MoodboardMediaRecord]? {
      guard let records else { return nil }
      var seen = Set<Int>()
      let kept = records.prefix(maximumCount).compactMap(\.validated).filter { seen.insert($0.index).inserted }
        .sorted { $0.index < $1.index }
      return kept.isEmpty ? nil : kept
    }
  }

  /// The full-size copy of one of a step's moodboard pictures (`Profile.moodboardFull`): which, by
  /// its row's place, and the picture, a `moodboard_full_<digest>` tensor of its PNG's bytes. Every
  /// step that went in with the picture shares it.
  struct FullPictureRecord: Codable, Equatable, Sendable {
    var index: Int
    var picture: FullPicture.Record

    /// The most a step keeps, for as many rows: more than a board could hold.
    static let maximumCount = MoodboardMediaRecord.maximumCount * 4
    static let tensorPrefix = "moodboard_full_"
    /// The tensor's name in the store.
    static func tensorName(_ picture: FullPicture.Record) -> String { tensorPrefix + picture.digest }
    var tensorName: String { Self.tensorName(picture) }

    private enum CodingKeys: String, CodingKey { case index }

    init(index: Int, picture: FullPicture.Record) {
      self.index = index
      self.picture = picture
    }

    /// Read from a project file: one that doesn't read is one `validated` leaves out.
    init(from decoder: Decoder) {
      index = (try? decoder.container(keyedBy: CodingKeys.self).decode(Int.self, forKey: .index)) ?? -1
      picture = FullPicture.Record(from: decoder)
    }

    func encode(to encoder: Encoder) throws {
      try picture.encode(to: encoder)
      var c = encoder.container(keyedBy: CodingKeys.self)
      try c.encode(index, forKey: .index)
    }

    /// `records` as a project file gives them: those that hold up, one a row, at most
    /// `maximumCount`. Nil when none do.
    static func validated(_ records: [FullPictureRecord]?) -> [FullPictureRecord]? {
      guard let records else { return nil }
      var seen = Set<Int>()
      let kept = records.prefix(maximumCount).filter {
        (0..<maximumCount).contains($0.index) && $0.picture.validated != nil && seen.insert($0.index).inserted
      }
      return kept.isEmpty ? nil : kept
    }
  }

  /// Self-Refine's settings as a step keeps them (`Profile.selfRefine`), under the settings dump's
  /// names without the prefix. The five keys go back into the dump together, so Use Settings
  /// brings back exactly what ran.
  struct SelfRefineRecord: Codable, Equatable {
    var start: Int
    var end: Int
    var substeps: Int
    var threshold: Float
    var perturb: Float

    /// Read from a project file: steps clamped to Steps' range and sub-steps to what the engine
    /// runs (`SelfRefine.Configuration.maxSubsteps`), and a threshold or perturb that isn't a finite
    /// number at least 0 makes the record none (perturb above 1 is 1, as the engine takes it).
    var validated: SelfRefineRecord? {
      guard threshold.isFinite, threshold >= 0, perturb.isFinite, perturb >= 0 else { return nil }
      return SelfRefineRecord(
        start: min(max(start, 0), 150), end: min(max(end, 0), 150),
        substeps: min(max(substeps, 1), 32), threshold: threshold,
        perturb: min(perturb, 1))
    }
  }

  /// A step for `settings`, given in the history dump format (`JSONValue.fields(of:)` of MGK's
  /// configuration), so old PNG sidecars and live settings take the same path.
  static func node(for step: Step, settings dump: [String: JSONValue]) -> TensorHistoryNode {
    let d = Dump(dump)
    func units(_ key: String, _ fallback: Int) -> UInt16 { UInt16(clamping: d.int(key, fallback) / 64) }
    func u32(_ key: String, _ fallback: Int) -> UInt32 { UInt32(clamping: d.int(key, fallback)) }
    func i32(_ key: String, _ fallback: Int) -> Int32 { Int32(clamping: d.int(key, fallback)) }
    let causalInference = d.int("causalInference", 0)
    return TensorHistoryNode(
      lineage: step.lineage, logicalTime: step.logicalTime,
      startWidth: units("width", 1024), startHeight: units("height", 1024), seed: step.seed,
      steps: u32("steps", 20), guidanceScale: d.float("guidanceScale", 4.5),
      strength: d.float("strength", 1), model: step.model, tensorId: 0, maskId: 0,
      wallClock: step.wallClock, batchSize: UInt32(clamping: max(d.int("batchSize", 1), 1)),
      sampler: d.enumeration("sampler", DataModels.SamplerType.self).flatMap {
        ProjectFormat.SamplerType(rawValue: $0.rawValue)
      },
      hiresFix: d.bool("hiresFix", false), hiresFixStartWidth: units("hiresFixWidth", 0),
      hiresFixStartHeight: units("hiresFixHeight", 0),
      hiresFixStrength: d.float("hiresFixStrength", 0.7), upscaler: d.string("upscaler"),
      scaleFactor: 1, depthMapId: 0, generated: step.generated,
      imageGuidanceScale: d.float("imageGuidanceScale", 1.5),
      seedMode: d.enumeration("seedMode", DataModels.SeedMode.self).flatMap {
        ProjectFormat.SeedMode(rawValue: $0.rawValue)
      },
      clipSkip: u32("clipSkip", 1), controls: d.objects("controls").map(control(_:)),
      loras: d.objects("loras").map(lora(_:)), maskBlur: d.float("maskBlur", 0),
      faceRestoration: d.string("faceRestoration"), clipWeight: d.float("clipWeight", 1),
      negativePromptForImagePrior: d.bool("negativePromptForImagePrior", true),
      imagePriorSteps: u32("imagePriorSteps", 5),
      dataStored: step.layerCount ?? (step.tensorId != 0 ? 1 : 0), previewId: step.previewId,
      contentOffsetX: step.contentOffset?.x ?? 0, contentOffsetY: step.contentOffset?.y ?? 0,
      scaleFactorBy120: step.canvasScale ?? 120,
      refinerModel: d.string("refinerModel"),
      originalImageHeight: u32("originalImageHeight", 0),
      originalImageWidth: u32("originalImageWidth", 0),
      cropTop: i32("cropTop", 0), cropLeft: i32("cropLeft", 0),
      targetImageHeight: u32("targetImageHeight", 0),
      targetImageWidth: u32("targetImageWidth", 0),
      aestheticScore: d.float("aestheticScore", 6),
      negativeAestheticScore: d.float("negativeAestheticScore", 2.5),
      zeroNegativePrompt: d.bool("zeroNegativePrompt", false),
      refinerStart: d.float("refinerStart", 0.85),
      negativeOriginalImageHeight: u32("negativeOriginalImageHeight", 0),
      negativeOriginalImageWidth: u32("negativeOriginalImageWidth", 0),
      shuffleDataStored: Int32(clamping: step.moodboardCount),
      fpsId: u32("fps", 5), motionBucketId: u32("motionScale", 127),
      condAug: d.float("guidingFrameNoise", 0.02),
      startFrameCfg: d.float("startFrameGuidance", 1), numFrames: u32("numFrames", 14),
      maskBlurOutset: i32("maskBlurOutset", 0), sharpness: d.float("sharpness", 0),
      shift: d.float("shift", 1), stage2Steps: u32("stage2Steps", 10),
      stage2Cfg: d.float("stage2Guidance", 1), stage2Shift: d.float("stage2Shift", 1),
      tiledDecoding: d.bool("tiledDecoding", false),
      decodingTileWidth: units("decodingTileWidth", 640),
      decodingTileHeight: units("decodingTileHeight", 640),
      decodingTileOverlap: units("decodingTileOverlap", 128),
      stochasticSamplingGamma: d.float("stochasticSamplingGamma", 0.3),
      preserveOriginalAfterInpaint: d.bool("preserveOriginalAfterInpaint", true),
      tiledDiffusion: d.bool("tiledDiffusion", false),
      diffusionTileWidth: units("diffusionTileWidth", 1024),
      diffusionTileHeight: units("diffusionTileHeight", 1024),
      diffusionTileOverlap: units("diffusionTileOverlap", 128),
      upscalerScaleFactor: UInt8(clamping: d.int("upscalerScaleFactor", 0)),
      t5TextEncoder: d.bool("t5TextEncoder", true),
      separateClipL: d.bool("separateClipL", false), clipLText: d.string("clipLText"),
      separateOpenClipG: d.bool("separateOpenClipG", false),
      openClipGText: d.string("openClipGText"),
      speedUpWithGuidanceEmbed: d.bool("speedUpWithGuidanceEmbed", true),
      guidanceEmbed: d.float("guidanceEmbed", 3.5),
      resolutionDependentShift: d.bool("resolutionDependentShift", true),
      profileData: Profile(
        duration: step.generationTime, inputTensorId: step.inputTensorId,
        parentTensorId: step.parentTensorId ?? 0, inputAudioId: step.inputAudioId,
        timings: step.timings?.profileTimings ?? [], refine: step.refine,
        colorMatch: step.colorMatch, edit: step.edit, depthMap: step.depthMap, snapback: step.snapback,
        entryKey: step.entryKey, entryMask: step.entryMask,
        inputEntry: step.isEntry ? true : nil, sketch: step.isEntry && step.isSketch ? true : nil,
        scheduler: d.string("scheduler").flatMap { $0 == defaultScheduler ? nil : $0 }, media: step.media,
        selfRefine: d.bool("selfRefine", false)
          ? SelfRefineRecord(
            start: d.int("selfRefineStart", 2), end: d.int("selfRefineEnd", 4),
            substeps: d.int("selfRefineSubsteps", 3), threshold: d.float("selfRefineThreshold", 0.15),
            perturb: d.float("selfRefinePerturb", 1)
          ).validated : nil,
        emptyPictureSteps: takesEmptyPicture(
          model: step.model, hasInput: step.inputTensorId != nil, moodboardCount: step.moodboardCount)
          && d.int("emptyPictureSteps", 0) > 0 ? min(d.int("emptyPictureSteps", 0), 1_000) : nil,
        useClipSound: takesClipSound(model: step.model, loras: d.objects("loras").compactMap { $0.string("file") })
          ? d.bool("useClipSound", true) : nil,
        keepUnchangedPixels: recordsKeepUnchangedPixels(model: step.model, hasInput: step.inputTensorId != nil)
          ? d.bool("keepUnchangedPixels", ModelDefaults.keepsUnchangedPixels(step.model)) : nil,
        moodboardMedia: step.moodboardMedia.flatMap { $0.isEmpty ? nil : $0 },
        ref2vaReferences: step.ref2vaReferences.flatMap { $0.isEmpty ? nil : $0 },
        moodboardFull: step.fullPictures.isEmpty ? nil : step.fullPictures,
        size: offGrid(width: d.int("width", 1024), height: d.int("height", 1024)),
        autoencoder: VAEChoices.validFile(d.string("autoencoder")),
        agentJobId: validAgentJobID(step.agentJobID)
      ).bytes,
      teaCacheStart: i32("teaCacheStart", 5), teaCacheEnd: i32("teaCacheEnd", -1),
      teaCacheThreshold: d.float("teaCacheThreshold", 0.06), teaCache: d.bool("teaCache", false),
      separateT5: d.bool("separateT5", false), t5Text: d.string("t5Text"),
      teaCacheMaxSkipSteps: i32("teaCacheMaxSkipSteps", 3),
      textPrompt: step.prompt, negativeTextPrompt: step.negativePrompt,
      clipId: step.clipId ?? -1, indexInAClip: Int32(clamping: step.indexInAClip),
      causalInferenceEnabled: causalInference > 0,
      causalInference: Int32(clamping: causalInference),
      causalInferencePad: i32("causalInferencePad", 0),
      cfgZeroStar: d.bool("cfgZeroStar", false), cfgZeroInitSteps: i32("cfgZeroInitSteps", 0),
      generationTime: step.generationTime, reason: step.reason,
      compressionArtifacts: d.enumeration("compressionArtifacts", DataModels.CompressionMethod.self)
        .flatMap { ProjectFormat.CompressionMethod(rawValue: $0.rawValue) },
      compressionArtifactsQuality: min(max(d.float("compressionArtifactsQuality", 43.1), 0), 100),
      audio: step.hasAudio,
      colorCalibration: d.enumeration("colorCalibration", DataModels.ColorCalibration.self)
        .flatMap { ProjectFormat.ColorCalibration(rawValue: $0.rawValue) },
      expandPromptToJson: false,
      shiftForAudio: d.float("shiftForAudio", 3),
      usesSolAttention: d.bool("usesSolAttention", false),
      solAttentionStart: i32("solAttentionStart", 2),
      solAttentionTau: d.float("solAttentionTau", 0.5)
    )
  }

  /// Typed reads from a dump, with the schema's defaults for missing keys.
  private struct Dump {
    var values: [String: JSONValue]
    init(_ values: [String: JSONValue]) { self.values = values }

    func int(_ key: String, _ fallback: Int) -> Int {
      if case .number(let value)? = values[key] { return Int(value) }
      return fallback
    }
    func float(_ key: String, _ fallback: Float) -> Float {
      if case .number(let value)? = values[key] { return Float(value) }
      return fallback
    }
    func bool(_ key: String, _ fallback: Bool) -> Bool {
      if case .bool(let value)? = values[key] { return value }
      return fallback
    }
    /// Empty strings read as nil, as in the engine's bridge.
    func string(_ key: String) -> String? {
      if case .string(let value)? = values[key], !value.isEmpty { return value }
      return nil
    }
    func enumeration<E: CaseIterable>(_ key: String, _: E.Type) -> E? {
      guard case .string(let name)? = values[key] else { return nil }
      return E.allCases.first { String(describing: $0) == name }
    }
    func objects(_ key: String) -> [Dump] {
      guard case .array(let items)? = values[key] else { return [] }
      return items.compactMap {
        if case .object(let fields) = $0 { return Dump(fields) }
        return nil
      }
    }
    func strings(_ key: String) -> [String] {
      guard case .array(let items)? = values[key] else { return [] }
      return items.compactMap {
        if case .string(let value) = $0 { return value }
        return nil
      }
    }
  }

  /// A node's settings in the history dump format (`JSONValue.fields(of: configuration)`): MGK's
  /// field names, enums as their DataModels case names.
  /// `[width, height]` when either is off the 64-pixel grid (`Profile.size`); nil when the node's
  /// own fields hold them.
  static func offGrid(width: Int, height: Int) -> [Int]? {
    guard width > 0, height > 0, width % 64 != 0 || height % 64 != 0 else { return nil }
    return [width, height]
  }

  /// The step's size: `Profile.size` when it has one, else the node's 64-pixel units.
  static func size(of node: TensorHistoryNode, profile: Profile? = nil) -> (width: Int, height: Int) {
    if let size = (profile ?? Profile(node.profileData))?.size { return (size[0], size[1]) }
    return (Int(node.startWidth) * 64, Int(node.startHeight) * 64)
  }

  static func dump(of node: TensorHistoryNode) -> [String: JSONValue] {
    func n<T: BinaryInteger>(_ value: T) -> JSONValue { .number(Double(value)) }
    func f(_ value: Float) -> JSONValue { JSONValue(value) }
    func s(_ value: String?) -> JSONValue { value.map(JSONValue.string) ?? .null }
    func e(_ value: Any?) -> JSONValue { value.map { JSONValue($0) } ?? .null }
    let causal = node.causalInferenceEnabled
    let profile = Profile(node.profileData)
    // The settings keep the grid's size (Use Settings puts it in the inspector); the exact size,
    // when off the grid, is the sidecar's (`size(of:)`).
    var dump: [String: JSONValue] = [
      "model": s(node.model),
      "width": n(Int(node.startWidth) * 64),
      "height": n(Int(node.startHeight) * 64),
      "seed": n(node.seed),
      "steps": n(node.steps),
      "guidanceScale": f(node.guidanceScale),
      "strength": f(node.strength),
      "seedMode": e(DataModels.SeedMode(rawValue: node.seedMode.rawValue)),
      "clipSkip": n(node.clipSkip),
      "batchCount": n(1),
      "batchSize": n(node.batchSize),
      "numFrames": n(node.numFrames),
      "fps": n(node.fpsId),
      "motionScale": n(node.motionBucketId),
      "sampler": e(DataModels.SamplerType(rawValue: node.sampler.rawValue)),
      "hiresFix": .bool(node.hiresFix),
      "hiresFixWidth": n(Int(node.hiresFixStartWidth) * 64),
      "hiresFixHeight": n(Int(node.hiresFixStartHeight) * 64),
      "hiresFixStrength": f(node.hiresFixStrength),
      "tiledDecoding": .bool(node.tiledDecoding),
      "decodingTileWidth": n(Int(node.decodingTileWidth) * 64),
      "decodingTileHeight": n(Int(node.decodingTileHeight) * 64),
      "decodingTileOverlap": n(Int(node.decodingTileOverlap) * 64),
      "tiledDiffusion": .bool(node.tiledDiffusion),
      "diffusionTileWidth": n(Int(node.diffusionTileWidth) * 64),
      "diffusionTileHeight": n(Int(node.diffusionTileHeight) * 64),
      "diffusionTileOverlap": n(Int(node.diffusionTileOverlap) * 64),
      "upscaler": s(node.upscaler),
      "upscalerScaleFactor": n(node.upscalerScaleFactor),
      "imageGuidanceScale": f(node.imageGuidanceScale),
      "loras": .array(
        node.loras.map {
          JSONValue(
            DataModels.LoRA(
              file: $0.file, weight: $0.weight, mode: DataModels.LoRAMode(rawValue: $0.mode.rawValue)
            ))
        }),
      "controls": .array(node.controls.map { JSONValue(control($0)) }),
      "maskBlur": f(node.maskBlur),
      "maskBlurOutset": n(node.maskBlurOutset),
      "sharpness": f(node.sharpness),
      "faceRestoration": s(node.faceRestoration),
      "clipWeight": f(node.clipWeight),
      "negativePromptForImagePrior": .bool(node.negativePromptForImagePrior),
      "imagePriorSteps": n(node.imagePriorSteps),
      "refinerModel": s(node.refinerModel),
      "originalImageHeight": n(node.originalImageHeight),
      "originalImageWidth": n(node.originalImageWidth),
      "cropTop": n(node.cropTop),
      "cropLeft": n(node.cropLeft),
      "targetImageHeight": n(node.targetImageHeight),
      "targetImageWidth": n(node.targetImageWidth),
      "aestheticScore": f(node.aestheticScore),
      "negativeAestheticScore": f(node.negativeAestheticScore),
      "zeroNegativePrompt": .bool(node.zeroNegativePrompt),
      "refinerStart": f(node.refinerStart),
      "negativeOriginalImageHeight": n(node.negativeOriginalImageHeight),
      "negativeOriginalImageWidth": n(node.negativeOriginalImageWidth),
      "guidingFrameNoise": f(node.condAug),
      "startFrameGuidance": f(node.startFrameCfg),
      "shift": f(node.shift),
      "stage2Steps": n(node.stage2Steps),
      "stage2Guidance": f(node.stage2Cfg),
      "stage2Shift": f(node.stage2Shift),
      "stochasticSamplingGamma": f(node.stochasticSamplingGamma),
      "preserveOriginalAfterInpaint": .bool(node.preserveOriginalAfterInpaint),
      "t5TextEncoder": .bool(node.t5TextEncoder),
      "separateClipL": .bool(node.separateClipL),
      "clipLText": s(node.clipLText),
      "separateOpenClipG": .bool(node.separateOpenClipG),
      "openClipGText": s(node.openClipGText),
      "speedUpWithGuidanceEmbed": .bool(node.speedUpWithGuidanceEmbed),
      "guidanceEmbed": f(node.guidanceEmbed),
      "resolutionDependentShift": .bool(node.resolutionDependentShift),
      "teaCache": .bool(node.teaCache),
      "teaCacheStart": n(node.teaCacheStart),
      "teaCacheEnd": n(node.teaCacheEnd),
      "teaCacheThreshold": f(node.teaCacheThreshold),
      "teaCacheMaxSkipSteps": n(node.teaCacheMaxSkipSteps),
      "separateT5": .bool(node.separateT5),
      "t5Text": s(node.t5Text),
      "causalInference": n(causal ? node.causalInference : 0),
      "causalInferencePad": n(causal ? node.causalInferencePad : 0),
      "cfgZeroStar": .bool(node.cfgZeroStar),
      "cfgZeroInitSteps": n(node.cfgZeroInitSteps),
      "compressionArtifacts": e(
        DataModels.CompressionMethod(rawValue: node.compressionArtifacts.rawValue)),
      "compressionArtifactsQuality": f(node.compressionArtifactsQuality),
      "colorCalibration": e(DataModels.ColorCalibration(rawValue: node.colorCalibration.rawValue)),
      "shiftForAudio": f(node.shiftForAudio),
      "usesSolAttention": .bool(node.usesSolAttention),
      "solAttentionStart": n(node.solAttentionStart),
      "solAttentionTau": f(node.solAttentionTau),
      "scheduler": .string(profile?.scheduler ?? defaultScheduler),
      "selfRefine": .bool(profile?.selfRefine != nil),
      // Always there: a step without one was decoded with its model's own VAE, which Use Settings
      // brings back.
      "autoencoder": profile?.autoencoder.map(JSONValue.string) ?? .null,
    ]
    // Off leaves the five numbers out: Use Settings turns it off, and the numbers come from the
    // model's recommended settings, as every key a step doesn't keep does (`CreateModel.use`).
    if let refine = profile?.selfRefine {
      dump["selfRefineStart"] = n(refine.start)
      dump["selfRefineEnd"] = n(refine.end)
      dump["selfRefineSubsteps"] = n(refine.substeps)
      dump["selfRefineThreshold"] = f(refine.threshold)
      dump["selfRefinePerturb"] = f(refine.perturb)
    }
    // Empty Picture only where it runs: a MiniMax H3 Image step with nothing on the canvas or
    // moodboard. One without the record ran without it (before it existed, or with it off), so Use
    // Settings turns it off; other steps leave the setting as it is.
    if takesEmptyPicture(
      model: node.model, hasInput: profile?.inputTensorId != nil,
      moodboardCount: Int(node.shuffleDataStored))
    {
      dump["emptyPictureSteps"] = n(profile?.emptyPictureSteps ?? 0)
    }
    // Use Clip's Sound only from a Ref2VA step that kept it: one made before it existed says
    // nothing about it.
    if let useClipSound = profile?.useClipSound {
      dump["useClipSound"] = .bool(useClipSound)
    }
    if let keep = keepUnchangedPixels(
      recorded: profile?.keepUnchangedPixels, model: node.model, hasInput: profile?.inputTensorId != nil)
    {
      dump["keepUnchangedPixels"] = .bool(keep)
    }
    return dump
  }

  /// Keep Unchanged Pixels as a step ran it: what it `recorded`, else the model's default, which it
  /// ran with before every model had the setting. Nil for a step it couldn't run on, which Use
  /// Settings leaves the setting as it is for.
  static func keepUnchangedPixels(recorded: Bool?, model: String?, hasInput: Bool) -> Bool? {
    guard let model, recordsKeepUnchangedPixels(model: model, hasInput: hasInput) else { return nil }
    return recorded ?? ModelDefaults.keepsUnchangedPixels(model)
  }

  /// Whether a step keeps Keep Unchanged Pixels: an image model's step with an input (the canvas
  /// image it edited). Asks `RemoteModelTraits`, which knows a server's models too.
  static func recordsKeepUnchangedPixels(model: String?, hasInput: Bool) -> Bool {
    guard let model, hasInput else { return false }
    return VideoModel(model: model) == nil
  }

  /// Whether a step's model and LoRAs are MiniMax H3 Ref2VA (`VideoModel.takesReferences`), whose
  /// steps keep Use Clip's Sound. Asks `RemoteModelTraits`, which knows a server's models too.
  static func takesClipSound(model: String?, loras: [String]) -> Bool {
    guard let model else { return false }
    return VideoModel(model: model, loras: loras)?.takesReferences == true
  }

  /// Whether a step's model and inputs are where the engine runs Empty Picture
  /// (`LocalImageGenerator.emptyPictureSteps`): MiniMax H3 Image text to image, no canvas image
  /// and no moodboard. Asks `RemoteModelTraits`, which knows a server's models too.
  static func takesEmptyPicture(model: String?, hasInput: Bool, moodboardCount: Int) -> Bool {
    guard let model, !hasInput, moodboardCount == 0 else { return false }
    return RemoteModelTraits.version(of: model) == .minimaxH3Image
  }

  /// `Denoiser.Scheduler.samplerDefault` as the settings dump names it.
  static let defaultScheduler = "samplerDefault"

  private static func lora(_ d: Dump) -> ProjectFormat.LoRA {
    ProjectFormat.LoRA(
      file: d.string("file"), weight: d.float("weight", 0.6),
      mode: d.enumeration("mode", DataModels.LoRAMode.self).flatMap {
        ProjectFormat.LoRAMode(rawValue: $0.rawValue)
      })
  }

  private static func control(_ d: Dump) -> ProjectFormat.Control {
    ProjectFormat.Control(
      file: d.string("file"), weight: d.float("weight", 1),
      guidanceStart: d.float("guidanceStart", 0), guidanceEnd: d.float("guidanceEnd", 1),
      noPrompt: d.bool("noPrompt", false),
      globalAveragePooling: d.bool("globalAveragePooling", true),
      downSamplingRate: d.float("downSamplingRate", 1),
      controlMode: d.enumeration("controlMode", DataModels.ControlMode.self).flatMap {
        ProjectFormat.ControlMode(rawValue: $0.rawValue)
      },
      targetBlocks: d.strings("targetBlocks"),
      inputOverride: d.enumeration("inputOverride", DataModels.ControlInputType.self).flatMap {
        ProjectFormat.ControlInputType(rawValue: $0.rawValue)
      })
  }

  private static func control(_ control: ProjectFormat.Control) -> DataModels.Control {
    DataModels.Control(
      file: control.file, weight: control.weight, guidanceStart: control.guidanceStart,
      guidanceEnd: control.guidanceEnd, noPrompt: control.noPrompt,
      globalAveragePooling: control.globalAveragePooling,
      downSamplingRate: control.downSamplingRate,
      controlMode: DataModels.ControlMode(rawValue: control.controlMode.rawValue),
      targetBlocks: control.targetBlocks,
      inputOverride: DataModels.ControlInputType(rawValue: control.inputOverride.rawValue))
  }
}
