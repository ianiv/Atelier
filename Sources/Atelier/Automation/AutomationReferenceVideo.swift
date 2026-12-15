#if os(macOS)
import CoreGraphics
import Foundation
@preconcurrency import NNC

extension Automation {
  /// `--reference-video-check --model FILE --project NAME [--steps N] [--quit]` checks H3
  /// Ref2VA's reference video (`ReferenceVideo`) with real runs, as PASS/FAIL lines. FILE is an H3
  /// Ref2VA model. In the scratch project it makes a 56-frame clip at 256×256 (2.3 s: Ref2VA takes
  /// reference clips of 2 to 15 s; Generate mode, a synthetic moodboard image as Picture 1, which
  /// Ref2VA needs), puts it on the canvas in Edit and checks: it's the reference clip, labelled
  /// `Audio 1 · Video 1` (H3 made it with sound, and Use Clip's Sound is on) or `Video 1` with it
  /// off; an audio file leaves Generate on (it's `<Audio 2>`, a reference after the clip's sound);
  /// Strength 50% and a Length of 5 each disable
  /// Generate with a reason; the moodboard image is still Picture 1;
  /// `screenRequest()` names the clip and sends no canvas image; generate's `reference_video`
  /// refuses what the screen refuses, lists of clips and audio files past Ref2VA's limits included,
  /// and get_create_screen lists the screen's labels; the queued job comes back from a saved queue with its clip
  /// in its own project only; and a run with the reference reads its frames when it starts and
  /// makes 73 frames after the clip, the engine given the 56-frame clip unpadded at its own 768×768
  /// canvas, with its soundtrack (`Audio 1 · Video 1, Picture 1`). Steps default
  /// to 2. Before the run, the moodboard's clips and audio files (`boardMediaChecks`: labels,
  /// request, refusals, the History round trip), with no run of their own. `--probe-no-pictures` then runs once more with an empty moodboard and logs what
  /// happens (the distilled Ref2VA models need a picture), as no PASS or FAIL.
  static func referenceVideoCheck(_ model: CreateModel, presets: PresetStore) {
    let args = CommandLine.arguments
    func value(_ name: String) -> String? {
      guard let index = args.firstIndex(of: name), index + 1 < args.count else { return nil }
      return args[index + 1]
    }
    Task { @MainActor in
      let started = Date()
      var failures = 0
      func log(_ message: String) {
        print(String(format: "[%7.2fs] ", Date().timeIntervalSince(started)) + message)
        fflush(stdout)
      }
      func check(_ ok: Bool, _ message: String) {
        if !ok { failures += 1 }
        log("\(ok ? "PASS" : "FAIL") \(message)")
      }
      @MainActor func finish() {
        log(failures == 0 ? "reference video check: all passed" : "reference video check: \(failures) failed")
        if args.contains("--quit") { AppLifecycle.quit() }
      }
      @MainActor func wait(seconds: Double, until condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
          if Date() > deadline { return false }
          try? await Task.sleep(for: .milliseconds(50))
        }
        return true
      }
      /// The job Generate just queued: it may first wait for History to record the moodboard.
      @MainActor func queuedJob(after known: Set<UUID>) async -> JobQueue.Job? {
        var job: JobQueue.Job?
        _ = await wait(seconds: 30) {
          job = ([model.queue.running].compactMap(\.self) + model.queue.waiting + model.queue.recent).first { !known.contains($0.id) }
          return job != nil
        }
        return job
      }
      @MainActor func knownJobs() -> Set<UUID> {
        Set(([model.queue.running].compactMap(\.self) + model.queue.waiting + model.queue.recent).map(\.id))
      }
      /// Waits for job `id` to end; its saved item when it finished.
      @MainActor func result(of id: UUID?) async -> HistoryItem? {
        guard let id else { return nil }
        _ = await wait(seconds: 1800) { model.queue.recent.contains { $0.id == id } }
        let status = model.queue.recent.first { $0.id == id }?.status
        guard case .finished(let tensorId)? = status else {
          log("job ended: \(status.map { "\($0)" } ?? "never") \(model.errorMessage ?? "")")
          return nil
        }
        return model.history.item(tensorId: tensorId)
      }

      while !model.history.isLoaded || model.models.isEmpty || model.settings == nil || model.isBusy {
        try? await Task.sleep(for: .milliseconds(100))
      }
      guard let file = value("--model") else {
        log("FAIL pass --model with an H3 Ref2VA model")
        return finish()
      }
      model.selectedModel = file
      _ = await wait(seconds: 120) { !model.isLoadingModel && model.settings != nil }
      model.resetToModelDefaults(undoManager: nil)
      guard model.videoModel?.takesReferences == true, var settings = model.settings, let video = model.videoModel else {
        log("FAIL \(file) isn't an H3 Ref2VA model")
        return finish()
      }
      log("model \(file), project \(model.history.project.name)")
      let steps = value("--steps").flatMap(Int.init) ?? 2
      settings.steps = steps
      settings.width = 256
      settings.height = 256
      settings.strength = 1
      settings.numFrames = video.snapped(ReferenceVideo.minimumFrames)
      model.settings = settings
      model.audio.clear()
      model.seedLocked = true
      model.seed = 7
      model.count = 1

      // Ref2VA needs a reference image: a synthetic one, Picture 1 in both runs.
      let context = CGContext(
        data: nil, width: 256, height: 256, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
      context.setFillColor(CGColor(red: 0.8, green: 0.2, blue: 0.1, alpha: 1))
      context.fill(CGRect(x: 0, y: 0, width: 256, height: 256))
      context.setFillColor(CGColor(red: 0.1, green: 0.3, blue: 0.9, alpha: 1))
      context.fillEllipse(in: CGRect(x: 64, y: 64, width: 128, height: 128))
      model.moodboard.removeAll()
      model.moodboard.add(context.makeImage()!)

      // The clip: text and Picture 1 only, long enough to be a reference (2 s or more).
      let clipFrames = video.snapped(56)
      var clipSettings = settings
      clipSettings.numFrames = clipFrames
      model.settings = clipSettings
      model.canvasMode = .generate
      model.prompt = "A blue ball rolls slowly across a red table, like the ball in Picture 1."
      check(model.referenceClip == nil && model.screenRequest()?.referenceVideo == nil, "Generate mode sends no reference video")
      let clipStart = Date()
      var known = knownJobs()
      model.generate()
      guard let clip = await result(of: await queuedJob(after: known)?.id), clip.isVideo else {
        log("FAIL the clip wasn't made")
        return finish()
      }
      log(String(format: "clip %lld: %d frames in %.1f s", clip.tensorId, clip.clip?.frames.count ?? 0, Date().timeIntervalSince(clipStart)))
      check(clip.clip?.frames.count == clipFrames, "the clip has \(clipFrames) frames (\(clip.clip?.frames.count ?? 0))")
      if model.canvasClip?.tensorId != clip.tensorId { model.use(clip, restoreInput: false) }
      _ = await wait(seconds: 10) { model.canvasClip?.tensorId == clip.tensorId }
      // Use brings back the clip's settings; the next run is the same size and length.
      model.settings = settings
      model.canvasMode = .edit
      check(model.referenceClip?.tensorId == clip.tensorId, "in Edit, the clip on the canvas is the reference video")
      check(model.referenceVideoProblem == nil && model.canGenerate, "Generate can take it (\(model.referenceVideoProblem ?? "no problem"))")
      // Its sound goes with it, unless Use Clip's Sound is off.
      @MainActor func labels() -> String {
        model.ref2vaOrder?.entries.map { $0.labels.joined(separator: " · ") }.joined(separator: ", ") ?? "none"
      }
      check(labels() == "Audio 1 · Video 1, Picture 1", "the clip is Audio 1 · Video 1 with its sound (\(labels()))")
      var silent = settings
      silent.useClipSound = false
      model.settings = silent
      check(labels() == "Video 1, Picture 1", "with Use Clip's Sound off, Video 1 only (\(labels()))")
      model.settings = settings

      // An audio file goes with the clip: Ref2VA takes both as references.
      // 3 s: Ref2VA takes audio references of 2 to 15 s.
      try? model.audio.set(
        samples: Tensor<Float>(Array(repeating: 0, count: 48_000), .CPU, .NC(1, 48_000)), sampleRate: 16_000, name: "silence.wav")
      check(
        model.audio.url != nil && model.canGenerate && model.referenceVideoProblem == nil,
        "an audio file leaves Generate on (\(model.referenceVideoProblem ?? "no problem"))")
      check(labels() == "Audio 1 · Video 1, Picture 1, Audio 2", "the audio file comes last, Audio 2 (\(labels()))")
      model.audio.clear()

      // What the settings can't take disables Generate, with a reason.
      var changed = settings
      changed.strength = 0.5
      model.settings = changed
      check(!model.canGenerate && model.referenceVideoProblem?.contains("Strength") == true, "Strength 50% disables Generate (\(model.referenceVideoProblem ?? "no problem"))")
      changed = settings
      changed.numFrames = 5
      model.settings = changed
      check(!model.canGenerate && model.referenceVideoProblem?.contains("22") == true, "a Length of 5 disables Generate (\(model.referenceVideoProblem ?? "no problem"))")
      model.settings = settings
      check(model.canGenerate, "back at Strength 100% and 22 frames, Generate is on")

      await boardMediaChecks(model, clip: clip, settings: settings, check: check, log: log, wait: wait)

      // The moodboard image is Picture 1: a clip is no picture.
      let tools = AgentTools(create: model, presets: presets)
      @MainActor func structured(_ name: String, _ arguments: [String: Any] = [:]) async -> (result: [String: Any], error: String?) {
        do {
          let answer = try await tools.call(name, arguments: arguments) { _ in }
          if let structured = answer["structuredContent"] as? [String: Any] { return (structured, nil) }
          let text = ((answer["content"] as? [[String: Any]])?.first?["text"] as? String) ?? "{}"
          let json = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
          return (json ?? [:], nil)
        } catch {
          return ([:], error.localizedDescription)
        }
      }
      let board = await structured("get_moodboard").result
      let picture = ((board["images"] as? [[String: Any]])?.first?["picture"] as? NSNumber)?.intValue
      check(picture == 1, "the moodboard image is Picture 1 (\(picture.map(String.init) ?? "none"))")
      let screen = await structured("get_create_screen").result
      let reference = screen["reference_video"] as? [String: Any]
      check(
        (reference?["history_step"] as? NSNumber)?.int64Value == clip.id.logicalTime && (reference?["step_id"] as? NSNumber)?.int64Value == clip.tensorId
          && (reference?["frames"] as? NSNumber)?.intValue == clipFrames,
        "get_create_screen names the reference video (\(reference.map { "\($0)" } ?? "none"))")

      // The request names the clip and sends no canvas image; its frames come when it starts.
      let request = model.screenRequest()
      check(
        request?.referenceVideo?.sourceTensorId == clip.tensorId && request?.referenceVideo?.frames.isEmpty == true
          && request?.canvas == nil && request?.moodboard.count == 1,
        "screenRequest sends the clip as the reference video, no canvas, the moodboard image")

      // generate's reference_video refuses what the screen refuses, before running anything.
      let step = clip.tensorId
      let base: [String: Any] = [
        "prompt": "x", "model": file, "width": 256, "height": 256, "steps": steps, "num_frames": 22,
        "reference_video": ["history_step_id": step],
      ]
      @MainActor func refusal(_ extra: [String: Any]) async -> String? {
        await structured("generate", base.merging(extra) { _, new in new }).error
      }
      let jobsBefore = model.queue.recent.count
      let short = await refusal(["num_frames": 5])
      check(short?.contains("num_frames") == true, "reference_video with num_frames 5 is refused (\(short ?? "ran"))")
      let partial = await refusal(["strength": 0.5])
      check(partial?.contains("strength") == true, "reference_video with strength 0.5 is refused (\(partial ?? "ran"))")
      let image = await refusal(["input_image": "data:image/png;base64," + (ImageTensor.png(context.makeImage()!)?.base64EncodedString() ?? "")])
      check(image?.contains("input_image") == true, "reference_video with input_image is refused (\(image ?? "ran"))")
      let still = model.history.items.first { !$0.isVideo && !$0.isEntry }
      if let still {
        let notVideo = await refusal(["reference_video": ["history_step_id": still.tensorId]])
        check(notVideo?.contains("not a video") == true, "reference_video naming an image is refused (\(notVideo ?? "ran"))")
      }
      // Several clips and audio files: refused past Ref2VA's limits, as the screen refuses them.
      let tooMany = await refusal(["reference_video": Array(repeating: ["history_step_id": step], count: 4)])
      check(tooMany?.contains("at most 3 reference videos") == true, "four reference videos are refused (\(tooMany ?? "ran"))")
      let shortAudio = URL.temporaryDirectory.appending(path: "Atelier-AgentAudio-\(UUID().uuidString).wav")
      try? AudioClip.writeWAV(
        Tensor<Float>(Array(repeating: 0, count: 16_000), .CPU, .WC(1, 16_000)), sampleRate: 16_000, to: shortAudio)
      let fourAudio = await refusal(["audio": Array(repeating: shortAudio.path, count: 4)])
      check(fourAudio?.contains("at most 3 audio files") == true, "four audio files are refused (\(fourAudio ?? "ran"))")
      let oneSecond = await refusal([
        "reference_video": [["history_step_id": step], ["history_step_id": step]], "audio": [shortAudio.path, shortAudio.path],
      ])
      check(oneSecond?.contains("2 to 15 s") == true, "a 1 s audio file among several is refused (\(oneSecond ?? "ran"))")
      let notBoolean = await refusal(["use_clip_sound": "yes"])
      check(notBoolean?.contains("use_clip_sound") == true, "use_clip_sound must be true or false (\(notBoolean ?? "ran"))")
      try? FileManager.default.removeItem(at: shortAudio)
      let screenLabels = (screen["labels"] as? [[String: Any]])?.map { ($0["labels"] as? [String] ?? []).joined(separator: " · ") }
      check(
        screenLabels == ["Audio 1 · Video 1", "Picture 1"], "get_create_screen lists the screen's labels (\(screenLabels ?? []))")
      check(model.queue.recent.count == jobsBefore && model.queue.isEmpty, "nothing was queued by the refusals")
      let listed = (try? await tools.call("list_models", arguments: [:]) { _ in })
        .flatMap { ($0["content"] as? [[String: Any]])?.first?["text"] as? String }
        .flatMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [[String: Any]] }
      let inputs = listed?.first { $0["file"] as? String == file }?["video_inputs"] as? [String]
      check(inputs?.contains("reference_video") == true, "list_models says it takes a reference_video (\(inputs ?? []))")
      let limits = listed?.first { $0["file"] as? String == file }?["reference_limits"] as? [String: Any]
      check(
        inputs?.contains("use_clip_sound") == true && (limits?["reference_videos"] as? NSNumber)?.intValue == 3,
        "list_models gives use_clip_sound and Ref2VA's limits (\(limits.map { "\($0)" } ?? "none"))")

      // Queued and saved, it comes back with its clip in its own project only.
      // The run is longer than the clip: the reference stays the clip's frames, never padded.
      let longerFrames = video.snapped(clipFrames + 17)
      var longer = settings
      longer.numFrames = longerFrames
      model.settings = longer
      model.setQueuePaused(true)
      known = knownJobs()
      model.generate()
      let queued = await queuedJob(after: known)
      check(queued?.request?.referenceVideo?.sourceTensorId == clip.tensorId, "the queued job keeps the clip, not its frames")
      if let queued {
        let folder = URL.temporaryDirectory.appending(path: "Atelier-ReferenceVideoCheck-\(UUID().uuidString)", directoryHint: .isDirectory)
        SavedQueue.save([queued], in: folder)
        let restored = await model.savedRequests(SavedQueue.load(from: folder)).map(\.request)
        check(
          restored.count == 1 && restored.first?.referenceVideo?.sourceTensorId == clip.tensorId
            && restored.first?.referenceVideo?.project == model.history.project.name,
          "a saved queue brings the job back with its clip")
        // For its own project, whichever is open; one that's gone takes it with it.
        SavedQueue.save([queued], in: folder)
        check(SavedQueue.load(from: folder, projectExists: { _ in false }).isEmpty, "but not once its project is gone")
        try? FileManager.default.removeItem(at: folder)
      }

      // The run: frames and sound read as it starts, `longerFrames` frames after the clip.
      var sawReading = false
      let runStart = Date()
      model.setQueuePaused(false)
      let id = queued?.id
      let watcher = Task { @MainActor in
        while !Task.isCancelled {
          if case .running(let message) = model.phase, message.hasPrefix("Reading") { sawReading = true }
          try? await Task.sleep(for: .milliseconds(20))
        }
      }
      let made = await result(of: id)
      watcher.cancel()
      log(String(format: "reference run: %.1f s", Date().timeIntervalSince(runStart)))
      check(sawReading, "the job read the clip's frames when it started")
      check(
        made?.isVideo == true && made?.clip?.frames.count == longerFrames,
        "the run made \(longerFrames) frames from a \(clipFrames)-frame clip (\(made?.clip?.frames.count ?? 0))")
      if let made {
        let parent = model.history.parent(of: made)
        check(parent?.tensorId == clip.tensorId, "it follows the clip (parent \(parent.map { "\($0.tensorId)" } ?? "none"))")
        check(made.inputTensorId == nil, "the result records no input image")
      }
      let shape = await model.engine.lastVideoImageShape
      // A 256×256 clip goes on MiniMax's 768×768 canvas, its own shape.
      check(
        shape == [clipFrames, 768, 768, 3],
        "the engine got the clip as \(clipFrames) frames at its own 768×768 canvas, not padded to \(longerFrames) (\(shape.map { "\($0)" } ?? "none"))")
      let engineLabels = await model.engine.lastVideoLabels
      check(engineLabels == "Audio 1 · Video 1, Picture 1", "the engine got the clip with its sound (\(engineLabels ?? "no references"))")
      let soundtrack = await model.engine.lastVideoReferences.first { $0.hasPrefix("canvas") }
      check(soundtrack?.contains("soundtrack") == true, "and its soundtrack (\(soundtrack ?? "none"))")
      model.moodboard.removeAll()
      if args.contains("--probe-no-pictures") {
        // Only the reference video: what the model makes of it is logged, not judged.
        _ = await wait(seconds: 10) { !model.isRunning }
        if model.canvasClip?.tensorId != clip.tensorId { model.use(clip, restoreInput: false) }
        _ = await wait(seconds: 10) { model.canvasClip?.tensorId == clip.tensorId }
        model.settings = settings
        model.canvasMode = .edit
        known = knownJobs()
        model.generate()
        let probe = await queuedJob(after: known)
        let probed = await result(of: probe?.id)
        let status = model.queue.recent.first { $0.id == probe?.id }?.status
        log("probe, no pictures: \(probed.map { "made \($0.clip?.frames.count ?? 0) frames" } ?? "no result") (status \(status.map { "\($0)" } ?? "none"), error \(model.errorMessage ?? "none"))")
      }
      finish()
    }
  }

  /// The moodboard's clips and audio files (H3 Ref2VA's references beyond the canvas), with the
  /// clip `clip` on the canvas in Edit and the synthetic picture on the board: a second clip (the
  /// same clip, linked) and an audio entry take their labels in request order ("Audio 2 · Video 2",
  /// "Audio 3", the Audio box "Audio 4"); `screenRequest()` sends them in board order; a clip of
  /// another project is shown and left out; a fourth audio file is refused; the Moodboard entry
  /// History records brings them back, and a saved queue brings back a job with them. Leaves
  /// the board as it found it.
  static func boardMediaChecks(
    _ model: CreateModel, clip: HistoryItem, settings: PipelineConfiguration, check: (Bool, String) -> Void,
    log: (String) -> Void, wait: (Double, () -> Bool) async -> Bool
  ) async {
    let before = model.moodboard.items
    let project = model.history.project.name
    @MainActor func roles() -> [String?] {
      guard let roles = model.ref2vaRoles else { return [] }
      return [roles.canvas] + roles.board + [roles.audioBox]
    }
    @MainActor func audioFile(seconds: Double, name: String) -> URL? {
      let url = URL.temporaryDirectory.appending(path: "Atelier-BoardMedia-\(UUID().uuidString)-\(name)")
      let count = Int(seconds * 16_000)
      let samples = Tensor<Float>(Array(repeating: 0, count: count), .CPU, .WC(1, count))
      return (try? AudioClip.writeWAV(samples, sampleRate: 16_000, to: url)) != nil ? url : nil
    }
    model.settings = settings
    await model.addClipToMoodboard(project: project, tensorId: clip.tensorId)
    if let voice = audioFile(seconds: 3, name: "voice.wav") {
      await model.addAudioToMoodboard([voice])
      try? FileManager.default.removeItem(at: voice)
    }
    let kinds = model.moodboard.items.map { $0.isImage ? "image" : $0.isClip ? "clip" : "audio" }
    check(kinds == ["image", "clip", "audio"], "the board holds the picture, the clip and the audio file (\(kinds))")
    check(
      roles() == ["Audio 1 · Video 1", "Picture 1", "Audio 2 · Video 2", "Audio 3", nil],
      "their badges count in request order (\(roles()))")
    try? model.audio.set(
      samples: Tensor<Float>(Array(repeating: 0, count: 48_000), .CPU, .NC(1, 48_000)), sampleRate: 16_000, name: "box.wav")
    check(roles().last == "Audio 4", "the Audio box comes last, Audio 4 (\(roles().last.map { $0 ?? "none" } ?? "none"))")
    check(model.referenceVideoProblem == nil && model.canGenerate, "Generate takes them (\(model.referenceVideoProblem ?? "no problem"))")
    let summary = model.ref2vaRoles?.summary ?? ""
    check(
      summary == "Audio 1 · Video 1 (canvas), Picture 1, Audio 2 · Video 2, Audio 3, Audio 4 (Audio box)",
      "the column's help lists the labels (\(summary))")

    // The request takes them in board order, an audio entry as its file.
    let references = model.screenRequest()?.references ?? []
    let sent = references.map { entry -> String in
      switch entry {
      case .picture: "picture"
      case .clip(let video): video.sourceTensorId == clip.tensorId && video.project == project ? "clip" : "other clip"
      case .audio(let url, _): FileManager.default.fileExists(atPath: url.path) ? "audio" : "missing audio"
      }
    }
    check(sent == ["picture", "clip", "audio"], "screenRequest sends them in board order (\(sent))")
    check(model.screenRequest()?.moodboard.count == 1, "and the picture as its one moodboard image")

    // A clip of another project shows it and isn't sent; nor counted.
    var items = model.moodboard.items
    items.append(MoodboardItem(image: items[1].image, kind: .clip(project: project + " elsewhere", tensorId: clip.tensorId)))
    model.moodboard.set(items)
    check(roles()[4] == Ref2VAReferences.BoardSlot.otherProject, "a clip of another project says so (\(roles()))")
    check((model.screenRequest()?.references.count ?? 0) == 3, "and isn't sent")
    items.removeLast()
    model.moodboard.set(items)

    // A fourth audio file is more than Ref2VA takes: Generate says so.
    let extra = (0..<2).compactMap { audioFile(seconds: 2.5, name: "extra\($0).wav") }
    await model.addAudioToMoodboard(extra)
    extra.forEach { try? FileManager.default.removeItem(at: $0) }
    check(
      !model.canGenerate && model.referenceVideoProblem?.contains("at most 3 audio files") == true,
      "a fourth audio file disables Generate (\(model.referenceVideoProblem ?? "no problem"))")
    for item in model.moodboard.items.suffix(2) { model.moodboard.remove(item.id) }
    model.audio.clear()
    check(model.canGenerate, "without them Generate is on again")

    // History: the Moodboard entry keeps them, and opening it brings them back where they were.
    await model.flushEntries()
    let entry = model.history.currentEntry
    let media = entry?.entryMedia.map { "\($0.kind)@\($0.index)" } ?? []
    check(media == ["clip@1", "audio@2"], "the Moodboard entry records the clip and the audio file (\(media))")
    if let entry {
      let names = await model.history.project.read { $0.storedTensorNames() }
      let audioName = entry.entryMedia.last?.audioTensorName
      check(audioName.map(names.contains) == true, "its sound is a tensor of the project (\(audioName ?? "none"))")
      model.moodboard.removeAll()
      await model.flushEntries()
      model.restore(entry: entry)
      _ = await wait(20) { model.moodboard.items.count == 3 }
      let restored = model.moodboard.items.map { item -> String in
        switch item.kind {
        case .image: "image"
        case .clip(let other, let tensorId): other == project && tensorId == clip.tensorId ? "clip" : "other clip"
        case .audio(let audio): abs(audio.duration - 3) < 0.05 ? "audio" : "audio \(audio.duration) s"
        }
      }
      check(restored == ["image", "clip", "audio"], "opening the entry brings them back in place (\(restored))")
    }

    // A queued job with them is flagged in a saved queue, which can't keep them yet.
    model.setQueuePaused(true)
    let known = Set((model.queue.waiting + model.queue.recent).map(\.id))
    model.generate()
    var job: JobQueue.Job?
    _ = await wait(30) {
      job = model.queue.waiting.first { !known.contains($0.id) }
      return job != nil
    }
    let copies = job?.request?.audioCopies ?? []
    check(copies.count == 1 && copies.allSatisfy { FileManager.default.fileExists(atPath: $0.path) }, "the job has its own copy of the audio file")
    if let job {
      let folder = URL.temporaryDirectory.appending(path: "Atelier-BoardMediaQueue-\(UUID().uuidString)", directoryHint: .isDirectory)
      SavedQueue.save([job], in: folder)
      let saved = SavedQueue.load(from: folder)
      let restored = await model.savedRequests(saved).first?.request
      let kept = restored?.references.map { entry -> String in
        switch entry {
        case .picture: "picture"
        case .clip(let video): video.sourceTensorId == clip.tensorId && video.project == project ? "clip" : "other clip"
        case .audio(let url, _): copies.contains(url) && FileManager.default.fileExists(atPath: url.path) ? "audio" : "other audio"
        }
      } ?? []
      check(
        saved.first?.leavesOutBoardReferences == false && kept == ["picture", "clip", "audio"],
        "a saved queue brings it back with its clip and its audio copy (\(kept))")
      // Its copy gone, it can't come back as it was queued: left out at launch.
      if let copy = copies.first {
        let aside = copy.appendingPathExtension("aside")
        try? FileManager.default.moveItem(at: copy, to: aside)
        SavedQueue.save([job], in: folder)
        check(SavedQueue.load(from: folder).first?.leavesOutBoardReferences == true, "without its audio copy it's left out")
        try? FileManager.default.moveItem(at: aside, to: copy)
      }
      try? FileManager.default.removeItem(at: folder)
      _ = model.queue.removeWaiting(job.id)
    }
    model.setQueuePaused(false)
    // Back as the check left it: the clip on the canvas in Edit (opening the entry may have
    // changed it), the next run following it, and the board as it was.
    model.show(clip)
    model.settings = settings
    model.canvasMode = .edit
    _ = await wait(10) { model.referenceClip?.tensorId == clip.tensorId }
    model.moodboard.replace(withItems: before)
    log("board media: \(model.moodboard.items.count) item(s) back on the board")
  }
}
#endif
