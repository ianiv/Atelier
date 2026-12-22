import AVFoundation
@preconcurrency import NNC
import SwiftUI

/// Plays a clip from History or the canvas, looping: its frames are decoded just ahead of the
/// playhead, from the clip's cached video once it's written (`ClipPlayback`) and from the
/// project's tensors until then, and its soundtrack from its audio tensor, so a clip plays at
/// once instead of waiting for its video file. The frames are drawn here rather than by the system
/// player, whose own controls showed over the video beside this transport and took over the
/// context menu once one of them had focus; the menu (Save Video, Use This Frame as Input, …)
/// stays Atelier's.
struct ClipPlayer: View {
  let item: HistoryItem
  /// Starts playing once loaded. Neither the canvas nor History's detail does: both wait for Play.
  var autoplay = false
  /// Plays the canvas's playback and offers the canvas menu; otherwise (History) its own and
  /// the frame menu, since opening, clearing and zooming are about the canvas.
  var onCanvas = false
  @Environment(HistoryStore.self) private var history
  @Environment(CreateModel.self) private var model
  @State private var ownPlayback = ClipPlayback()
  @State private var hovering = false

  private var playback: ClipPlayback { onCanvas ? model.canvasPlayback : ownPlayback }

  var body: some View {
    ZStack {
      // The canvas's playback is shared, so it may still hold the clip shown before this one.
      if playback.isReady(for: item.tensorId) {
        ClipFrames(item: item, playback: playback)
          .contentShape(.rect)
          .onTapGesture { playback.togglePlaying() }
          .overlay {
            if playback.failed {
              Label("The video's frames couldn't be read.", systemImage: "exclamationmark.triangle")
                .padding(8)
                .glassEffect(in: .rect(cornerRadius: 8))
            }
          }
          .overlay(alignment: .bottom) {
            // Always there on iPad, where there's no pointer to hover with.
            if hovering || !playback.isPlaying || Self.alwaysShowsControls {
              ClipTransport(playback: playback, duration: item.clip?.duration ?? 0)
                .padding(8)
            }
          }
          .onHover { hovering = $0 }
      } else {
        Thumbnail(item: item, half: false, fill: false)
      }
    }
    .contextMenu {
      if onCanvas {
        CanvasClipMenu(item: item, playback: playback)
      } else {
        ClipFrameMenu(item: item, playback: playback)
      }
    }
    // On the canvas, the canvas is the anchor (`CreateView`).
    .shareAnchor(onCanvas ? nil : AnyHashable(ShareAnchor.player(item.tensorId)))
    .task(id: item.tensorId) {
      // Coming back to the clip the canvas already has keeps its place.
      guard !playback.isReady(for: item.tensorId), let clip = item.clip else { return }
      playback.load(
        clip, tensorId: item.tensorId, project: history.project, videoFileWrite: history.videoFileBeingWritten(for: item),
        audioSampleRate: RemoteModelTraits.audioSampleRate(of: item.sidecar.model), play: autoplay)
    }
    .onDisappear { playback.pause() }
  }

  /// Shared with the canvas's video preview control (`VideoPreviewTransport`), so both show the
  /// same way.
  #if os(iOS)
    static let alwaysShowsControls = true
  #else
    static let alwaysShowsControls = false
  #endif
}

/// The clip's frames, fitted, on black; its first frame's thumbnail until that's decoded.
private struct ClipFrames: View {
  let item: HistoryItem
  let playback: ClipPlayback

  var body: some View {
    // Paced by the display, and paused by SwiftUI while the view isn't on screen.
    TimelineView(.animation(paused: !playback.isPlaying)) { timeline in
      ZStack {
        Color.black
        if let frame = playback.frame {
          Image(decorative: frame, scale: 1)
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
        } else {
          Thumbnail(item: item, half: false, fill: false)
        }
      }
      .onChange(of: timeline.date) { playback.displayDidTick() }
    }
  }
}

/// Play/pause, a scrubber with the time, and mute, over the bottom of the video.
private struct ClipTransport: View {
  let playback: ClipPlayback
  let duration: Double

  var body: some View {
    HStack(spacing: 8) {
      Button("Previous Frame", systemImage: "backward.frame.fill") { playback.step(-1) }
        .touchTarget()
      Button(playback.isPlaying ? "Pause" : "Play", systemImage: playback.isPlaying ? "pause.fill" : "play.fill") {
        playback.togglePlaying()
      }
      .touchTarget()
      Button("Next Frame", systemImage: "forward.frame.fill") { playback.step(1) }
        .touchTarget()
      Slider(
        value: Binding(get: { playback.time }, set: { playback.seek(to: $0) }),
        in: 0...max(duration, 0.01)
      ) { editing in
        if editing { playback.pause() }
      }
      .controlSize(.small)
      Text(Duration.seconds(playback.time).formatted(.time(pattern: .minuteSecond(padMinuteToLength: 1, fractionalSecondsLength: 1))))
        .font(.caption.monospacedDigit())
      Button(
        playback.isMuted ? "Unmute" : "Mute",
        systemImage: playback.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill"
      ) {
        playback.isMuted.toggle()
      }
      .touchTarget()
    }
    .transportStyle()
  }
}

/// Play/stop for a video run's step preview on the canvas, in the clip transport's look. The
/// preview's rough frames change completely every step, so playing them flickers and flashes;
/// stopped, the canvas shows the first frame as a still.
struct VideoPreviewTransport: View {
  @Binding var isPlaying: Bool

  var body: some View {
    Button(
      isPlaying ? "Stop Video Preview" : "Play Video Preview",
      systemImage: isPlaying ? "stop.fill" : "play.fill"
    ) {
      isPlaying.toggle()
    }
    .touchTarget()
    .help(isPlaying ? "Stop the preview and show its first frame" : "Play the preview's frames as they form")
    .transportStyle()
  }
}

private extension View {
  /// The clip transport's look: icon-only borderless buttons on a glass capsule.
  func transportStyle() -> some View {
    labelStyle(.iconOnly)
      .buttonStyle(.borderless)
      .padding(.horizontal, 10)
      .padding(.vertical, 6)
      .glassEffect(in: .capsule)
  }
}

/// A looping player for one clip, reading it from its project. Frames are decoded a second
/// ahead of the playhead, several at once: one frame's fpzip tensor takes ~75 ms to read at
/// 1280×832 and ~145 ms at 1920×1088 (longer still while a generation shares the cores), longer
/// than a frame lasts at 24 fps, but each read opens the store on its own (`Project.clipFrame`),
/// so reads on half the cores together keep up. While playing, decoding starts as many frames past
/// the playhead as pass during one read (`ClipPrefetch.lead`), so a frame is ready when it's due
/// rather than just after. The soundtrack, when there is one, is the clock (an
/// `AVAudioPlayerNode` looping it), so the picture follows the sound; a silent clip runs on the
/// system clock. A frame that isn't decoded in time is skipped: the one before it stays up, or a
/// frame that lands a little late if nothing newer has.
///
/// When the clip's video is in the caches folder (`HistoryStore.cachedVideoFile`; for a clip just
/// made, once its write finishes, `HistoryStore.videoFileBeingWritten`) and its size and length
/// are the clip's, the frames shown come from it instead, decoded in hardware one after another
/// (`ClipVideo.Reader`), each frame known by its time so a step or seek lands on the exact frame.
/// A read that fails opens again once before the picture goes back to the project's frames. Only
/// the picture: anything that takes a frame (Use This Frame, Copy, Upscale…) reads the project's
/// own.
///
/// An imported video (`ClipInfo.media`) plays from its file instead, through the Video Editor's
/// player (`TimelinePlayback`, on `TimelineComposition.make(file:)`), looping, with its sound: its
/// frames aren't in the project.
@MainActor
@Observable
final class ClipPlayback {
  private(set) var isReady = false
  /// The clip loaded, by first-frame tensor id, so a view can tell its own clip from the one a
  /// shared playback held before.
  private(set) var loadedTensorId: Int64?
  private var projectPlaying = false
  var isPlaying: Bool { file?.isPlaying ?? projectPlaying }
  /// Seconds into the clip, kept current while it plays.
  private var projectTime: Double = 0
  var time: Double {
    get { file?.time ?? projectTime }
    set { projectTime = newValue }
  }
  private(set) var framesPerSecond: Double = 24
  /// The frame on screen, nil until the clip's first one is decoded.
  private var projectFrame: CGImage?
  var frame: CGImage? { file?.frame ?? projectFrame }
  /// The clip's first frame couldn't be read.
  private(set) var failed = false
  var isMuted = false {
    didSet {
      if engineState == .running { audioPlayer.volume = isMuted ? 0 : 1 }
      file?.isMuted = isMuted
    }
  }
  /// An imported video's player, while one is loaded.
  private var file: TimelinePlayback?
  /// How many frames the clip has (an imported video's file's).
  @ObservationIgnored private var frameCount = 0

  /// The tensor of the frame on screen, for `--canvas-clip-check`.
  @ObservationIgnored private(set) var shownFrameTensorId: Int64?
  @ObservationIgnored private var project: Project?
  @ObservationIgnored private var frameIds: [Int64] = []
  @ObservationIgnored private var duration: Double = 0
  @ObservationIgnored private var shownIndex: Int?
  @ObservationIgnored private var decoded: [Int: CGImage] = [:]
  /// Decodes running, by frame index, each with a token so a cancelled one that finishes late
  /// can't clear the entry of a newer one for the same frame.
  @ObservationIgnored private var decoding: [Int: (token: Int, task: Task<Void, Never>)] = [:]
  @ObservationIgnored private var nextToken = 0
  /// A moving mean of how long a frame takes from asking for it to having it, in seconds; nil
  /// until one has been read.
  @ObservationIgnored private var averageDecode: Double?
  /// The clip's cached video, once it's known to be this clip's, and the reads from it: a reader
  /// running (`fileTask`) or waiting (`fileReader`) to give frame `fileNext` next, and a token that
  /// goes up whenever another reader takes over, so an old one's frames are dropped.
  @ObservationIgnored private var matchedVideoFile: URL?
  private var videoFile: URL? { readsVideoFile ? matchedVideoFile : nil }
  /// Off, the frames come from the project's tensors even with a cached video, for checks
  /// (`--canvas-clip-check` times both).
  @ObservationIgnored var readsVideoFile = true {
    didSet {
      // Timed from nothing decoded, as a clip without a cached video would be.
      if !readsVideoFile { decoded = [:] }
      stopReadingFile()
      showPlayhead()
    }
  }
  /// Whether a read of the cached video failed and was opened again since its last frame: a second
  /// failure in a row gives the file up. A decoder can go away under a reader (sleep, an iPad
  /// going to the background) and the file still be good.
  @ObservationIgnored private var fileReopened = false
  /// Lets the reader waiting while paused go after a while (`releaseIdleReader`).
  @ObservationIgnored private var idleRelease: Task<Void, Never>?
  @ObservationIgnored private var fileTask: Task<Void, Never>?
  @ObservationIgnored private var fileReader: ClipVideo.Reader?
  @ObservationIgnored private var fileNext = 0
  @ObservationIgnored private var fileToken = 0
  /// A cached video waiting to be compared with the clip's first frame: its URL and picture.
  @ObservationIgnored private var fileCandidate: (url: URL, width: Int, height: Int, frames: Int)?
  @ObservationIgnored private var firstFrameSize: (width: Int, height: Int)?
  /// The frames `prefetch` last wanted and kept.
  @ObservationIgnored private var window: (wanted: [Int], keep: Set<Int>) = ([], [])
  /// Goes up when the clip changes, so nothing of the old one lands in the new one.
  @ObservationIgnored private var generation = 0
  @ObservationIgnored private var audioTask: Task<Void, Never>?

  /// The clock: the clip time it started at, and when (the system clock), or the audio player's
  /// own time since it started when it plays the soundtrack.
  @ObservationIgnored private var clockStart: Double = 0
  @ObservationIgnored private var clockDate = Date()
  @ObservationIgnored private var audioClock = false
  @ObservationIgnored private let engine = AVAudioEngine()
  @ObservationIgnored private let audioPlayer = AVAudioPlayerNode()
  @ObservationIgnored private var soundtrack: AVAudioPCMBuffer?
  /// The engine's start and stop wait on coreaudiod, which can stop answering (a coreaudiod
  /// stuck for a day froze the app on Play, 2026-11-17), and so can graph changes while one is
  /// waiting. So all three run on this queue, never the main actor, and the main actor touches
  /// the player only once the engine is running. Until then the picture runs on the system clock.
  @ObservationIgnored private let audioQueue = DispatchQueue(label: "Atelier.ClipPlayback.audio")
  @ObservationIgnored private var engineState = EngineState.stopped
  private enum EngineState { case stopped, starting, running }

  /// How far ahead frames are decoded, and how many at once.
  private static let lookahead = 24
  private static let concurrentDecodes = max(4, ProcessInfo.processInfo.activeProcessorCount / 2)
  /// How far behind the playhead, in seconds, a frame still decoding is let finish and shown.
  private static let lateness = 0.25

  init() {
    engine.attach(audioPlayer)
  }

  func isReady(for tensorId: Int64) -> Bool { isReady && loadedTensorId == tensorId }

  /// For checks: whether the frames shown come from the clip's cached video.
  var playsFromVideoFile: Bool { videoFile != nil }

  /// For checks: whether the clip's sound is attached (its soundtrack read, an imported video's
  /// audio track in the player) and whether it's going out now (playing, not muted).
  var sound: (attached: Bool, playing: Bool) {
    if let file { return file.sound }
    return (soundtrack != nil, engineState == .running && audioClock && audioPlayer.isPlaying && !isMuted)
  }

  /// Unloads the clip, so nothing plays until the next `load`.
  func reset() {
    pause()
    generation += 1
    for entry in decoding.values { entry.task.cancel() }
    decoding = [:]
    decoded = [:]
    averageDecode = nil
    stopReadingFile()
    idleRelease?.cancel()
    idleRelease = nil
    matchedVideoFile = nil
    fileReopened = false
    fileCandidate = nil
    firstFrameSize = nil
    window = ([], [])
    audioTask?.cancel()
    audioTask = nil
    soundtrack = nil
    if engineState != .stopped {
      engineState = .stopped
      nonisolated(unsafe) let engine = engine
      audioQueue.async { engine.stop() }
    }
    project = nil
    file?.load(nil)
    file = nil
    frameIds = []
    frameCount = 0
    duration = 0
    projectFrame = nil
    shownIndex = nil
    shownFrameTensorId = nil
    failed = false
    isReady = false
    projectTime = 0
    loadedTensorId = nil
  }

  /// `videoFileWrite` is the write of the clip's cached video still going, if any (a clip just
  /// made): the picture moves over to the file once it's there.
  func load(
    _ clip: ClipInfo, tensorId: Int64, project: Project, videoFileWrite: Task<URL, Error>? = nil, audioSampleRate: Int,
    play: Bool
  ) {
    reset()
    guard !clip.frames.isEmpty else { return }
    if let media = clip.media { return loadFile(media, tensorId: tensorId, project: project, play: play) }
    self.project = project
    frameIds = clip.frames
    frameCount = clip.frames.count
    framesPerSecond = clip.framesPerSecond > 0 ? clip.framesPerSecond : 24
    duration = Double(clip.frames.count) / framesPerSecond
    isReady = true
    loadedTensorId = tensorId
    if let audioId = clip.audioId, audioSampleRate > 0 {
      let current = generation
      // As long as the picture, so the sound loops with it.
      let length = Int((duration * Double(audioSampleRate)).rounded())
      audioTask = Task { [weak self] in
        let samples = await project.read { $0.audio(id: audioId) }
        guard let self, current == self.generation, let samples,
              let buffer = Self.buffer(samples, sampleRate: audioSampleRate, length: length)
        else { return }
        self.soundtrack = buffer
        nonisolated(unsafe) let engine = self.engine, player = self.audioPlayer, format = buffer.format
        self.audioQueue.async {
          engine.disconnectNodeOutput(player)
          engine.connect(player, to: engine.mainMixerNode, format: format)
        }
        // Already playing on the system clock: the sound takes over from here.
        if self.isPlaying { self.startClock(at: self.clockTime) }
      }
    }
    show(index: 0)
    if play { self.play() }
    let cached = HistoryStore.cachedVideoFile(of: clip, tensorId: tensorId, project: project.url)
    guard cached != nil || videoFileWrite != nil else { return }
    let current = generation, rate = framesPerSecond, url = project.url
    Task { [weak self] in
      var file = cached
      if file == nil, let videoFileWrite {
        _ = try? await videoFileWrite.value
        file = HistoryStore.cachedVideoFile(of: clip, tensorId: tensorId, project: url)
      }
      guard let file, let picture = await ClipVideo.picture(of: file, framesPerSecond: rate),
            let self, current == self.generation
      else { return }
      self.fileCandidate = (file, picture.width, picture.height, picture.frames)
      self.adoptVideoFile()
    }
  }

  /// Plays from the cached video once its picture is known to be the clip's: the first frame's
  /// size and as many frames. From where the playhead is: frames already decoded stay.
  private func adoptVideoFile() {
    guard matchedVideoFile == nil, let candidate = fileCandidate, let size = firstFrameSize else { return }
    fileCandidate = nil
    guard candidate.width == size.width, candidate.height == size.height, candidate.frames == frameIds.count
    else { return }
    matchedVideoFile = candidate.url
    showPlayhead()
  }

  /// The clip's project was renamed to `project`'s name: its frames are read from the file now
  /// there, and its cached video, renamed with it (`HistoryStore.renameClipFiles`), under its new
  /// name. A clip of another project stays as it is.
  func projectRenamed(from old: String, to project: Project) {
    guard let loaded = self.project, loaded.name == old, file == nil else { return }
    self.project = project
    func renamed(_ url: URL) -> URL {
      let file = url.lastPathComponent
      guard file.hasPrefix(old + "-") else { return url }
      return url.deletingLastPathComponent().appendingPathComponent(project.name + file.dropFirst(old.count))
    }
    if let candidate = fileCandidate { fileCandidate?.url = renamed(candidate.url) }
    if let matched = matchedVideoFile {
      stopReadingFile()
      matchedVideoFile = renamed(matched)
      showPlayhead()
    }
  }

  /// Plays an imported video from its file (`Media`).
  private func loadFile(_ media: Media.Record, tensorId: Int64, project: Project, play: Bool) {
    framesPerSecond = media.framesPerSecond > 0 ? media.framesPerSecond : 30
    frameCount = max(media.frameCount, 1)
    duration = Double(frameCount) / framesPerSecond
    isReady = true
    loadedTensorId = tensorId
    let player = TimelinePlayback(registers: false)
    player.isLooping = true
    player.isMuted = isMuted
    file = player
    let current = generation
    guard let url = project.mediaURL(media) else {
      failed = true
      return
    }
    Task { [weak self] in
      let composition = FileManager.default.fileExists(atPath: url.path) ? try? await TimelineComposition.make(file: url) : nil
      guard let self, current == self.generation else { return }
      guard let composition else {
        self.failed = true
        return
      }
      player.load(composition)
      if play { player.play() }
    }
  }

  func play() {
    guard isReady else { return }
    if let file { return file.play() }
    projectPlaying = true
    startClock(at: time)
  }

  func pause() {
    if let file { return file.pause() }
    releaseIdleReader()
    if projectPlaying { projectTime = clockTime }
    projectPlaying = false
    if engineState == .running { audioPlayer.stop() }
  }

  func togglePlaying() {
    if isPlaying { pause() } else { play() }
  }

  func seek(to seconds: Double) {
    guard isReady else { return }
    if let file {
      // As below: the end is the start again, so stay on the last frame.
      return file.seek(to: min(max(seconds, 0), max(duration - 1 / framesPerSecond, 0)))
    }
    // The slider's end is the clip's end, which is its start again; stay on the last frame.
    time = min(max(seconds, 0), max(duration - 1 / framesPerSecond, 0))
    if isPlaying { startClock(at: time) }
    show(index: index(at: time))
  }

  /// Pauses and moves `frames` frames from the one on screen, stopping at the clip's ends (as
  /// the Video Editor's frame steps do).
  func step(_ frames: Int) {
    guard isReady, frameCount > 0 else { return }
    pause()
    // From the playhead's frame, not the one up now: a step back waits for its frame to decode,
    // and a second step made meanwhile goes on from the first.
    let index = min(max(index(at: time) + frames, 0), frameCount - 1)
    if let file { return file.seek(to: Double(index) / framesPerSecond + 0.0001) }
    time = Double(index) / framesPerSecond
    show(index: index)
  }

  /// The frame on screen (pausing playback, so it stays there).
  func pauseOnFrame(count: Int) -> Int {
    pause()
    // Nothing loaded yet: the clip's first frame is what's on screen.
    guard isReady else { return 0 }
    // The playhead's frame: on screen, or about to be once it's decoded.
    return min(index(at: time), max(count - 1, 0))
  }

  /// Moves the picture along while playing: `ClipFrames` calls this for each frame of the display.
  func displayDidTick() {
    if let file { return file.displayDidTick() }
    guard isPlaying else { return }
    time = clockTime
    show(index: index(at: time))
  }

  // MARK: Clock

  private func startClock(at start: Double) {
    clockStart = start
    clockDate = Date()
    audioClock = false
    // The engine stops on its own when the output device changes.
    if engineState == .running, !engine.isRunning { engineState = .stopped }
    if engineState == .running { audioPlayer.stop() }
    guard let soundtrack else { return }
    guard engineState == .running else {
      startEngine()
      return
    }
    audioPlayer.volume = isMuted ? 0 : 1
    // From here to the end, then the whole soundtrack over and over.
    let offset = Int(start * soundtrack.format.sampleRate)
    if let rest = Self.tail(of: soundtrack, from: offset) {
      audioPlayer.scheduleBuffer(rest)
    }
    audioPlayer.scheduleBuffer(soundtrack, at: nil, options: .loops)
    audioPlayer.play()
    audioClock = true
  }

  /// Starts the engine on `audioQueue`; once it's running, a clip still playing moves over to
  /// the sound's clock. A start that never returns leaves the clip playing silently.
  private func startEngine() {
    guard engineState == .stopped else { return }
    engineState = .starting
    let current = generation
    nonisolated(unsafe) let engine = engine
    audioQueue.async { [weak self] in
      let started = (try? engine.start()) != nil
      Task { @MainActor in
        guard let self, current == self.generation, self.engineState == .starting else { return }
        self.engineState = started ? .running : .stopped
        if started, self.isPlaying { self.startClock(at: self.clockTime) }
      }
    }
  }

  /// Where the clock is in the clip, wrapped round as it loops.
  private var clockTime: Double {
    guard isPlaying, duration > 0 else { return time }
    var elapsed = Date().timeIntervalSince(clockDate)
    if audioClock {
      // Before the player has rendered anything it has no time yet: it hasn't started.
      elapsed = 0
      if let now = audioPlayer.lastRenderTime, let played = audioPlayer.playerTime(forNodeTime: now) {
        elapsed = max(Double(played.sampleTime) / played.sampleRate, 0)
      }
    }
    return (clockStart + elapsed).truncatingRemainder(dividingBy: duration)
  }

  private func index(at seconds: Double) -> Int {
    // A hair over, so a frame's own start time (index / rate) isn't rounded into the frame before.
    let position = seconds * framesPerSecond + 1e-6
    guard position.isFinite else { return 0 }
    return min(max(Int(min(position, Double(Int32.max)).rounded(.down)), 0), max(frameCount - 1, 0))
  }

  // MARK: Frames

  /// Puts frame `index` up if it's decoded (otherwise the one up now stays until it is, or while
  /// playing a late frame newer than it), and keeps the frames after it decoding.
  private func show(index: Int) {
    if index != shownIndex, let image = decoded[index] {
      put(index, image)
    } else if isPlaying, index != shownIndex,
              let late = ClipPrefetch.lateFrame(
                playhead: index, shown: shownIndex, late: lateFrames, count: frameIds.count,
                isDecoded: { decoded[$0] != nil }),
              let image = decoded[late]
    {
      put(late, image)
    }
    prefetch(from: index)
  }

  private func put(_ index: Int, _ image: CGImage) {
    projectFrame = image
    shownIndex = index
    shownFrameTensorId = frameIds[index]
  }

  private var lateFrames: Int { Int((Self.lateness * framesPerSecond).rounded(.up)) }

  /// Paused, the frame wanted is the playhead's; playing, the next tick shows it.
  private func showPlayhead() {
    show(index: isPlaying ? index(at: clockTime) : index(at: time))
  }

  private func prefetch(from index: Int) {
    guard let project, !frameIds.isEmpty else { return }
    let count = frameIds.count
    // A cached video decodes far faster than a frame lasts: from the playhead on.
    let lead = ClipPrefetch.lead(
      averageDecode: videoFile == nil ? averageDecode : nil, framesPerSecond: framesPerSecond, playing: isPlaying,
      lookahead: Self.lookahead, count: count)
    let window = ClipPrefetch.window(
      playhead: index, lead: lead, lookahead: Self.lookahead, late: isPlaying ? lateFrames : 0, count: count)
    let keep = window.keep.union(shownIndex.map { [$0] } ?? [])
    self.window = (window.wanted, keep)
    for key in decoded.keys where !keep.contains(key) {
      decoded[key] = nil
    }
    for (key, entry) in decoding where !keep.contains(key) {
      entry.task.cancel()
      decoding[key] = nil
    }
    if let videoFile { return readFile(videoFile) }
    for next in window.wanted where decoded[next] == nil && decoding[next] == nil {
      guard decoding.count < Self.concurrentDecodes else { break }
      let id = frameIds[next], current = generation, token = nextToken
      nextToken += 1
      let task = Task { [weak self] in
        let clock = ContinuousClock(), started = clock.now
        let image = await project.read { $0.clipFrame(tensorId: id) }
        guard let self, current == self.generation else { return }
        if next == 0, let image {
          self.firstFrameSize = (image.width, image.height)
          self.adoptVideoFile()
        }
        if image != nil {
          let seconds = (clock.now - started) / .seconds(1)
          self.averageDecode = self.averageDecode.map { $0 + (seconds - $0) * 0.2 } ?? seconds
        }
        guard self.decoding[next]?.token == token else { return }
        self.decoding[next] = nil
        if let image {
          self.decoded[next] = image
        } else if next == 0, self.projectFrame == nil, !Task.isCancelled {
          self.failed = true
          return
        }
        self.showPlayhead()
      }
      decoding[next] = (token, task)
    }
  }

  /// Keeps the cached video's reader on the first wanted frame not decoded yet: a reader already
  /// headed there goes on (one waiting goes on once its next frame is wanted), any other gives way
  /// to one opened there.
  private func readFile(_ url: URL) {
    guard let first = window.wanted.firstIndex(where: { decoded[$0] == nil }) else { return }
    if fileTask != nil || fileReader != nil, let next = window.wanted.firstIndex(of: fileNext), next <= first {
      if fileTask == nil, let reader = fileReader {
        fileReader = nil
        readFrames(from: reader, url: url, at: fileNext)
      }
      return
    }
    stopReadingFile()
    readFrames(from: nil, url: url, at: window.wanted[first])
  }

  /// Reads frames from `reader` (or one opened at frame `start`) into `decoded` while they're
  /// wanted, then leaves the reader waiting for the playhead to come on.
  private func readFrames(from reader: ClipVideo.Reader?, url: URL, at start: Int) {
    fileToken += 1
    let token = fileToken, count = frameIds.count, rate = framesPerSecond
    // Paused, a new reader waits a moment first, so scrubbing opens one where it stops rather than
    // one per position passed.
    let settles = reader == nil && !isPlaying
    fileNext = start
    fileTask = Task { [weak self] in
      if settles {
        try? await Task.sleep(for: .milliseconds(40))
        guard self?.fileToken == token, !Task.isCancelled else { return }
      }
      let opened: ClipVideo.Reader?
      if let reader { opened = reader } else { opened = await ClipVideo.Reader.open(url, from: start, count: count, framesPerSecond: rate) }
      guard let reader = opened else {
        if let self, self.fileToken == token { self.readFailed() }
        return
      }
      guard self?.fileToken == token, !Task.isCancelled else { return reader.cancel() }
      while true {
        let read = await Self.read(reader)
        guard let self, self.fileToken == token, !Task.isCancelled else {
          reader.cancel()
          return
        }
        switch read {
        case .failed:
          return self.readFailed()
        case .mismatch:
          return self.dropVideoFile()
        case .end:
          reader.cancel()
          self.fileTask = nil
          // Short of the clip's last frame: not this clip's video after all.
          guard self.fileNext == count else { return self.dropVideoFile() }
          return self.showPlayhead()
        case .frame(let index, let image):
          self.fileReopened = false
          self.fileNext = index + 1
          if self.decoded[index] == nil, self.window.keep.contains(index) {
            self.decoded[index] = image
            self.showPlayhead()
            guard self.fileToken == token else { return reader.cancel() }
          }
          if index + 1 < count, !self.window.wanted.contains(index + 1) {
            self.fileReader = reader
            self.fileTask = nil
            if !self.isPlaying { self.releaseIdleReader() }
            return
          }
        }
      }
    }
  }

  @concurrent private nonisolated static func read(_ reader: ClipVideo.Reader) async -> ClipVideo.Reader.Read {
    reader.next()
  }

  /// Stops reading the cached video; a read in flight drops its frame and closes its reader.
  private func stopReadingFile() {
    fileToken += 1
    fileTask?.cancel()
    fileTask = nil
    fileReader?.cancel()
    fileReader = nil
  }

  /// A read that failed opens again, once: failing again before a frame comes, the file is given up.
  private func readFailed() {
    guard !fileReopened else { return dropVideoFile() }
    fileReopened = true
    stopReadingFile()
    showPlayhead()
  }

  /// Back to the project's frames, for good, for this clip.
  private func dropVideoFile() {
    stopReadingFile()
    matchedVideoFile = nil
    showPlayhead()
  }

  /// Paused, a reader waiting for the playhead holds on to a decoder: it goes after a few seconds,
  /// and the next frame wanted opens another.
  private func releaseIdleReader() {
    idleRelease?.cancel()
    idleRelease = Task { [weak self] in
      try? await Task.sleep(for: .seconds(3))
      guard let self, !Task.isCancelled, !self.isPlaying, self.fileTask == nil, let reader = self.fileReader else { return }
      reader.cancel()
      self.fileReader = nil
    }
  }

  // MARK: Sound

  /// The soundtrack (PCM in [channels, samples] order) as a buffer `length` samples long,
  /// trimmed or padded with silence to the picture's length.
  private static func buffer(_ samples: Tensor<Float>, sampleRate: Int, length: Int) -> AVAudioPCMBuffer? {
    let shape = samples.shape
    guard shape.count == 2, shape[0] > 0, shape[1] > 0, length > 0,
          let format = AVAudioFormat(
            standardFormatWithSampleRate: Double(sampleRate), channels: AVAudioChannelCount(shape[0])),
          let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(length)),
          let channels = buffer.floatChannelData
    else { return nil }
    buffer.frameLength = AVAudioFrameCount(length)
    let available = min(shape[1], length)
    samples.withUnsafeBytes { raw in
      let values = raw.bindMemory(to: Float.self)
      for channel in 0..<shape[0] {
        let row = channels[channel]
        for sample in 0..<length {
          row[sample] = sample < available ? values[channel * shape[1] + sample] : 0
        }
      }
    }
    return buffer
  }

  /// `buffer` from sample `start` on; nil when that's at or past its end.
  private static func tail(of buffer: AVAudioPCMBuffer, from start: Int) -> AVAudioPCMBuffer? {
    let count = Int(buffer.frameLength) - start
    guard start >= 0, count > 0,
          let rest = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: AVAudioFrameCount(count)),
          let source = buffer.floatChannelData, let destination = rest.floatChannelData
    else { return nil }
    rest.frameLength = AVAudioFrameCount(count)
    for channel in 0..<Int(buffer.format.channelCount) {
      destination[channel].update(from: source[channel] + start, count: count)
    }
    return rest
  }
}

/// Which of a looping clip's frames `ClipPlayback` decodes, by index, around a playhead.
nonisolated enum ClipPrefetch {
  /// How many frames past the playhead decoding starts. Paused, none: the playhead's own frame is
  /// the one wanted. Playing, as many as pass during one read: a frame asked for sooner is due
  /// before it's read, so it would be skipped anyway, and its read would hold up one in time.
  static func lead(averageDecode: Double?, framesPerSecond: Double, playing: Bool, lookahead: Int, count: Int) -> Int {
    guard playing, let averageDecode, averageDecode.isFinite, averageDecode > 0, framesPerSecond > 0 else { return 0 }
    let frames = (averageDecode * framesPerSecond).rounded(.up)
    return Int(min(frames, Double(max(min(lookahead, count - 1), 0))))
  }

  /// The frames to decode, in order, from `lead` past the playhead for `lookahead` frames, and
  /// which to keep: those, the ones from the playhead to them (decoded or decoding, they're due
  /// first), and the `late` frames just behind it, whose reads are let finish.
  static func window(playhead: Int, lead: Int, lookahead: Int, late: Int, count: Int) -> (wanted: [Int], keep: Set<Int>) {
    guard count > 0 else { return ([], []) }
    let wrap = { (offset: Int) in ((playhead + offset) % count + count) % count }
    let wanted = (0..<min(lookahead, count)).map { wrap(lead + $0) }
    var keep = Set(wanted)
    for offset in -min(late, count - 1)..<min(lead, count) {
      keep.insert(wrap(offset))
    }
    return (wanted, keep)
  }

  /// The newest decoded frame at most `late` frames behind the playhead, when it's newer than the
  /// frame `shown`; nil otherwise, so an older frame never replaces a newer one.
  static func lateFrame(playhead: Int, shown: Int?, late: Int, count: Int, isDecoded: (Int) -> Bool) -> Int? {
    guard count > 1, late > 0 else { return nil }
    let behind = { (index: Int) in ((playhead - index) % count + count) % count }
    let shownBehind = shown.map(behind) ?? Int.max
    for distance in 1...min(late, count - 1) where distance < shownBehind {
      let index = ((playhead - distance) % count + count) % count
      if isDecoded(index) { return index }
    }
    return nil
  }
}

/// What can be done with the frame a clip shows: start a new run from it (extending the clip
/// from its last frame, or branching at any frame), copy it, or add it to the moodboard.
struct ClipFrameMenu: View {
  let item: HistoryItem
  let playback: ClipPlayback
  @Environment(CreateModel.self) private var model
  @Environment(HistoryStore.self) private var history
  @Environment(Navigation.self) private var navigation
  @Environment(FileDialogs.self) private var fileDialogs

  var body: some View {
    let count = item.clip?.frameCount ?? 0
    // Until this clip loads, the playback's time belongs to no frame of it (or to another clip).
    let frameKnown = playback.isReady(for: item.tensorId)
    Button("Save Video…") { ClipActions.save(item, history: history, dialogs: fileDialogs) }
    Button("Save to Photos") { ClipActions.saveToPhotos(item, history: history, model: model) }
    ShareItem(exports: [history.dragExport(item)], anchor: ShareAnchor.player(item.tensorId))
    Divider()
    Button("Use This Frame as Input") {
      let index = playback.pauseOnFrame(count: count)
      model.useFrame(index, of: item)
      navigation.section = .create
    }
    .disabled(!frameKnown)
    Button("Use Last Frame as Input") {
      playback.pause()
      model.useFrame(count - 1, of: item)
      navigation.section = .create
    }
    Divider()
    Button("Copy Frame") {
      let index = playback.pauseOnFrame(count: count)
      Task { if let frame = await history.frame(index, of: item) { HistoryStore.copy(frame) } }
    }
    .disabled(!frameKnown)
    Button("Add Frame to Moodboard") {
      let index = playback.pauseOnFrame(count: count)
      Task { if let frame = await history.frame(index, of: item) { model.moodboard.add(frame) } }
    }
    .disabled(!frameKnown)
  }
}

/// The canvas menu while the canvas plays a clip: the image menu's groups in its order, with the
/// frame actions a video adds. Copy and Add to Moodboard take the frame on screen; Upscale… makes
/// a new clip in History, as from there.
struct CanvasClipMenu: View {
  let item: HistoryItem
  let playback: ClipPlayback
  @Environment(CreateModel.self) private var model
  @Environment(HistoryStore.self) private var history
  @Environment(FileDialogs.self) private var fileDialogs
  @Environment(\.undoManager) private var undoManager

  var body: some View {
    let count = item.clip?.frameCount ?? 0
    // The canvas's playback is shared: until this clip loads it may hold another one's time.
    let frameKnown = playback.isReady(for: item.tensorId)
    Button("Copy Frame") {
      let index = playback.pauseOnFrame(count: count)
      Task { if let frame = await history.frame(index, of: item) { HistoryStore.copy(frame) } }
    }
    .disabled(!frameKnown)
    Button("Save Video…") { ClipActions.save(item, history: history, dialogs: fileDialogs) }
    Button("Save to Photos") { ClipActions.saveToPhotos(item, history: history, model: model) }
    ShareItem(exports: [history.dragExport(item)], anchor: ShareAnchor.canvas)
    Divider()
    Button("Upscale…") { model.upscalingCanvasClip = item }
      .disabled(item.isImported)
      .help(item.isImported ? HistoryItem.notUpscaled : "")
    Divider()
    Button("Use This Frame as Input") {
      let index = playback.pauseOnFrame(count: count)
      model.useFrame(index, of: item)
    }
    .disabled(!frameKnown)
    Button("Use Last Frame as Input") {
      playback.pause()
      model.useFrame(count - 1, of: item)
    }
    Divider()
    CanvasContentItems(
      noun: "Video", addToMoodboardTitle: "Add Frame to Moodboard",
      canLoadSettings: model.canLoadSettings(of: item),
      loadSettings: { model.loadSettings(of: item, undoManager: undoManager) },
      addToMoodboard: {
        let index = playback.pauseOnFrame(count: count)
        Task { if let frame = await history.frame(index, of: item) { model.moodboard.add(frame) } }
      },
      canAddToMoodboard: frameKnown)
    Divider()
    // A clip always fills the frame: canvas zoom doesn't reach it.
    ZoomMenuItems(canvas: model.canvas)
      .disabled(true)
    Divider()
    Button("Delete Video", role: .destructive) { model.pendingHistoryDelete = [item] }
  }
}

/// A video run's live preview: its frames played in a loop at the clip's rate.
struct FlipBook: View {
  let frames: [CGImage]
  var framesPerSecond: Double = 12

  var body: some View {
    TimelineView(.animation(minimumInterval: 1 / max(framesPerSecond, 1))) { context in
      let index = Int(context.date.timeIntervalSinceReferenceDate * framesPerSecond) % max(frames.count, 1)
      if frames.indices.contains(index) {
        Image(decorative: frames[index], scale: 1).resizable()
      }
    }
  }
}

/// Saving a clip, from the canvas and History.
@MainActor
enum ClipActions {
  /// Asks where to save the clip as an MP4 carrying its settings (an imported video as its own
  /// file).
  static func save(_ item: HistoryItem, history: HistoryStore, dialogs: FileDialogs) {
    dialogs.save = FileDialogs.Save(
      file: ExportedFile(type: item.videoType) {
        try Data(contentsOf: try await history.videoFile(for: item))
      },
      name: history.fileName(for: item) + "." + item.videoExtension)
  }

  static func saveToPhotos(_ item: HistoryItem, history: HistoryStore, model: CreateModel) {
    Task {
      do {
        try await PhotoLibrary.save([], videos: [try await history.videoFile(for: item)])
      } catch {
        model.errorMessage = error.localizedDescription
      }
    }
  }
}
