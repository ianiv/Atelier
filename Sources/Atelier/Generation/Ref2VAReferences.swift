@preconcurrency import Diffusion
import Foundation

/// The references of a MiniMax H3 Ref2VA run in the order the model sees them, and the limits that
/// order has to stay inside. MiniMax's server lays references out in request order (sglang
/// `packed_sequence.py`, labels in `text_encoding.py`): the canvas (a clip, or a picture), the
/// moodboard's entries in board order, and the Audio box last, so its number floats ("Audio 3")
/// when soundtracks and audio files come before it. Pure, so the Create screen, a queued job and
/// the agents' tools can all ask the same thing.
///
/// The labels are the engine's (`MiniMaxH3ReferenceBlock.labels`), wrapped rather than mirrored:
/// the prompt the model reads and the numbers shown on the screen then can't drift apart.
nonisolated enum Ref2VAReferences {
  /// One reference as it comes from the screen, before it is read: what the limits need to know
  /// and nothing more.
  enum Source: Equatable, Sendable {
    /// A picture: the canvas image or a moodboard image.
    case picture
    /// A clip, its length in frames at 24 fps (what `ReferenceVideo.length` takes as `available`),
    /// its pixel size, and whether the file has a soundtrack.
    case clip(frames: Int, width: Int, height: Int, hasSound: Bool)
    /// An audio file (the Audio box or a moodboard entry), its length in seconds.
    case audio(seconds: Double)
  }

  /// A moodboard entry a run takes, in board order (`GenerationEngine.Request.references`): a
  /// picture is the next of the request's `moodboard` images; a clip's frames and sound, and an
  /// audio file's samples, are read when the job starts (`CreateModel.run`, `GenerationEngine`).
  enum BoardEntry: Sendable {
    case picture
    case clip(ReferenceVideo)
    /// The file (a job's own copy, `CreateModel.snapshotBoardAudio`) and the name it was added
    /// under, which the step's record keeps.
    case audio(URL, name: String)

    /// The audio file's URL, for an audio entry.
    var audioURL: URL? { if case .audio(let url, _) = self { url } else { nil } }
  }

  /// Whether a run's references need the engine's ordered layout (`MiniMaxH3References`): a
  /// reference clip's sound in use, or clips and audio files on the moodboard. The rest (the
  /// canvas, the moodboard's pictures, the Audio box last) is already the order the engine takes
  /// them in without it, and that path also runs what isn't made from noise (a canvas picture below
  /// Strength 100%), which the ordered layout refuses (`LocalImageGenerator.generateImageOnly`).
  static func needsOrder(canvasHasSound: Bool, board: [BoardEntry]) -> Bool {
    canvasHasSound || board.contains { if case .picture = $0 { false } else { true } }
  }

  /// One reference in request order, with the names the prompt gives it.
  struct Entry: Equatable, Sendable {
    var source: Source
    /// Whether the clip's soundtrack goes in: it has one and "Use Clip's Sound" is on. Always
    /// false for a picture or an audio file.
    var soundInUse: Bool
    /// The prompt's labels for it, e.g. `["Audio 2", "Video 2"]` for a clip with sound,
    /// `["Picture 1"]`, `["Audio 3"]`.
    var labels: [String]
  }

  struct Order: Equatable, Sendable {
    var entries: [Entry]
    /// What goes ahead of the prompt (`MiniMaxH3ReferenceBlock.labels`), the vision blocks
    /// included, for logs and tests; the engine builds the same string itself.
    var promptLabels: String
  }

  /// The most clips (the canvas's counts), audio files (the Audio box's counts; clip soundtracks
  /// don't, as MiniMax's README counts files), pictures, and files in all.
  static let maximumClips = 3
  static let maximumAudioFiles = 3
  static let maximumPictures = 9
  static let maximumFiles = 12
  /// Each clip's and audio file's source length, and the most all of one type add up to.
  static let minimumSeconds = 2.0
  static let maximumSeconds = 15.0

  /// The references in request order: `canvas`, `moodboard` in board order, then `audioBox`, with
  /// the labels each takes. `numFrames` is the run's length: a clip is a reference of that many
  /// frames at most (`ReferenceVideo.length`), and the text encoder sees two of them a second
  /// (engine `LocalImageGenerator`'s `clipSamples`: (frames − 1) / 12 + 1).
  static func order(
    canvas: Source?, moodboard: [Source], audioBox: Source?, useClipSound: Bool, numFrames: Int
  ) -> Order {
    let sources = (canvas.map { [$0] } ?? []) + moodboard + (audioBox.map { [$0] } ?? [])
    var kinds: [MiniMaxH3ReferenceBlock.Kind] = []
    var clipSamples: [Int] = []
    var entries: [Entry] = []
    var pictures = 0, audios = 0, videos = 0
    for source in sources {
      switch source {
      case .picture:
        pictures += 1
        kinds.append(.picture)
        entries.append(Entry(source: source, soundInUse: false, labels: ["Picture \(pictures)"]))
      case .audio:
        audios += 1
        kinds.append(.audio)
        entries.append(Entry(source: source, soundInUse: false, labels: ["Audio \(audios)"]))
      case .clip(let frames, _, _, let hasSound):
        let sound = useClipSound && hasSound
        var labels: [String] = []
        if sound {
          audios += 1
          labels.append("Audio \(audios)")
        }
        videos += 1
        labels.append("Video \(videos)")
        kinds.append(.clip(sound: sound))
        let reference = ReferenceVideo.length(available: frames, numFrames: numFrames)
        clipSamples.append(reference > 0 ? (reference - 1) / 12 + 1 : 0)
        entries.append(Entry(source: source, soundInUse: sound, labels: labels))
      }
    }
    return Order(
      entries: entries, promptLabels: MiniMaxH3ReferenceBlock.labels(kinds, clipSamples: clipSamples))
  }

  /// One moodboard entry as the screen sees it: sent as a reference, or kept on the board but left
  /// out, with what the board shows for it (a weight-0 picture shows nothing; a clip from another
  /// project or one gone from it says so).
  enum BoardSlot: Equatable, Sendable {
    case sent(Source)
    case unused(String?)

    /// What a clip from another project shows: the run reads its frames from the project it's
    /// queued in, so it can't take one.
    static let otherProject = "Other project"
    /// What a clip no longer in the project shows.
    static let missing = "Not in project"
  }

  /// What each reference shows on the Create screen, from one `order`: the canvas's badge, each
  /// moodboard entry's, the Audio box's, e.g. "Audio 1 · Video 1", "Picture 1", "Audio 3", so the
  /// screen's numbers are the prompt's.
  struct Roles: Equatable, Sendable {
    var canvas: String?
    /// One per moodboard entry, in board order; nil for one that shows nothing.
    var board: [String?]
    var audioBox: String?
    var order: Order

    /// The labels in request order, for the moodboard column's help: "Audio 1 · Video 1 (canvas),
    /// Picture 1, Audio 2 (Audio box)".
    var summary: String {
      var parts: [String] = []
      if let canvas { parts.append("\(canvas) (canvas)") }
      parts += board.compactMap(\.self).filter { $0 != BoardSlot.otherProject && $0 != BoardSlot.missing }
      if let audioBox { parts.append("\(audioBox) (Audio box)") }
      return parts.joined(separator: ", ")
    }
  }

  /// `order` for the screen's references, with what each one shows (`Roles`). `board` is every
  /// moodboard entry in board order, sent or not, so each gets its own badge.
  static func roles(
    canvas: Source?, board: [BoardSlot], audioBox: Source?, useClipSound: Bool, numFrames: Int
  ) -> Roles {
    let sent = board.compactMap { slot -> Source? in if case .sent(let source) = slot { source } else { nil } }
    let order = order(canvas: canvas, moodboard: sent, audioBox: audioBox, useClipSound: useClipSound, numFrames: numFrames)
    func shown(_ entry: Entry) -> String { entry.labels.joined(separator: " · ") }
    var entries = order.entries.makeIterator()
    let canvasRole = canvas != nil ? entries.next().map(shown) : nil
    let boardRoles = board.map { slot -> String? in
      switch slot {
      case .sent: entries.next().map(shown)
      case .unused(let note): note
      }
    }
    let audioBoxRole = audioBox != nil ? entries.next().map(shown) : nil
    return Roles(canvas: canvasRole, board: boardRoles, audioBox: audioBoxRole, order: order)
  }

  /// Why a run can't take these references, or nil when it can, in the style of
  /// `ReferenceVideo.problem`. `numFrames` is the length the run makes and `strength` the Strength
  /// setting: a clip is a reference for a video made from noise, so with one Strength must be 100%
  /// and the Length a whole reference (the CLI's `--video` rules). Without a clip neither applies:
  /// audio references start from noise whatever Strength says (the engine's audio path), and
  /// MiniMax's server has no Strength at all. Source
  /// lengths are checked, not the cut a run makes of them, so a clip over 15 s is refused even
  /// though only the run's length of it would be used.
  static func problem(order: Order, numFrames: Int, strength: Float) -> String? {
    let sources = order.entries.map(\.source)
    if sources.isEmpty { return nil }
    let hasClip = sources.contains { if case .clip = $0 { true } else { false } }
    if hasClip, !(strength >= 1) {
      return "References need Strength 100%: the new video is made from noise, with them as its references."
    }
    if hasClip, numFrames < ReferenceVideo.minimumFrames {
      return "Reference videos need a Length of at least \(ReferenceVideo.minimumFrames) frames."
    }
    var clips = 0, audioFiles = 0, pictures = 0
    var clipSeconds = 0.0, audioSeconds = 0.0
    for source in sources {
      switch source {
      case .picture:
        pictures += 1
      case .clip(let frames, let width, let height, _):
        clips += 1
        let seconds = Double(frames) / 24
        clipSeconds += seconds
        if !ReferenceVideo.isTakenShape(width: width, height: height) {
          return "Clip \(clips)'s shape is outside the 1:4 to 4:1 MiniMax H3 takes, so it can't be a reference video."
        }
        if !(seconds >= minimumSeconds) {
          return "Clip \(clips) is \(format(seconds)) s: MiniMax H3 Ref2VA takes reference videos of \(Int(minimumSeconds)) to \(Int(maximumSeconds)) s. Remove it."
        }
        if seconds > maximumSeconds {
          return "Clip \(clips) is \(format(seconds)) s: MiniMax H3 Ref2VA takes reference videos of \(Int(minimumSeconds)) to \(Int(maximumSeconds)) s. Trim or remove it."
        }
        if ReferenceVideo.length(available: frames, numFrames: numFrames) == 0 {
          return "Clip \(clips) is too short for this run: it needs \(ReferenceVideo.minimumFrames) frames at 24 fps."
        }
      case .audio(let seconds):
        audioFiles += 1
        audioSeconds += seconds.isFinite ? seconds : 0
        if !(seconds >= minimumSeconds) {
          return "Audio file \(audioFiles) is \(format(seconds)) s: MiniMax H3 Ref2VA takes audio references of \(Int(minimumSeconds)) to \(Int(maximumSeconds)) s. Remove it."
        }
        if seconds > maximumSeconds {
          return "Audio file \(audioFiles) is \(format(seconds)) s: MiniMax H3 Ref2VA takes audio references of \(Int(minimumSeconds)) to \(Int(maximumSeconds)) s. Trim or remove it."
        }
      }
    }
    if clips > maximumClips {
      return "MiniMax H3 Ref2VA takes at most \(maximumClips) reference videos; there are \(clips). Remove \(clips - maximumClips)."
    }
    if audioFiles > maximumAudioFiles {
      return "MiniMax H3 Ref2VA takes at most \(maximumAudioFiles) audio files; there are \(audioFiles). Remove \(audioFiles - maximumAudioFiles)."
    }
    if pictures > maximumPictures {
      return "MiniMax H3 Ref2VA takes at most \(maximumPictures) pictures; there are \(pictures). Remove \(pictures - maximumPictures)."
    }
    if sources.count > maximumFiles {
      return "MiniMax H3 Ref2VA takes at most \(maximumFiles) reference files in all; there are \(sources.count). Remove \(sources.count - maximumFiles)."
    }
    if clipSeconds > maximumSeconds {
      return "MiniMax H3 Ref2VA takes at most \(Int(maximumSeconds)) s of reference video; these add up to \(format(clipSeconds)) s. Remove a clip."
    }
    if audioSeconds > maximumSeconds {
      return "MiniMax H3 Ref2VA takes at most \(Int(maximumSeconds)) s of reference audio; these add up to \(format(audioSeconds)) s. Remove an audio file."
    }
    return nil
  }

  private static func format(_ seconds: Double) -> String {
    seconds.isFinite ? String(format: "%.1f", seconds) : "?"
  }
}
