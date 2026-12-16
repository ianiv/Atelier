#if os(macOS)
import AVFoundation
import Foundation
import SwiftUI

/// `--canvas-clip-check --project NAME [--snapshot-dir DIR] [--quit]` checks the Create canvas's
/// shared clip player and opening videos from History, as PASS/FAIL lines: a picked clip shows its
/// first frame straight from the project (no video file is written first), picking another
/// drops the previous clip (the old one never stands in for the new one), playing keeps up with
/// the clip's frame rate (from its cached video when there is one, and from the project's frames
/// too), pause, seeking and the frame steps land on the right frame, a quick pick of B then C ends
/// on C, and opening a video made from an input image (History's double-click) shows the clip
/// rather than its input still, while a rerun and an image edit step still bring back their input
/// in Edit mode. It picks the project's shortest clips itself. The project needs at least three
/// video clips (five for the quick-switch part), including one made from an input image. It writes
/// nothing to the project, but run it on a scratch copy anyway (`--project` with a copy of a video
/// project's `.sqlite3`, `-wal` and `-shm`). `--snapshot-dir` saves window shots while playing
/// and after. `--video-write` deletes A's cached video and plays A while it's written again (as
/// for a clip just made; ~0.15 s a frame): the picture moves over to the file once it's there,
/// where it was. `--rename-project` renames the project and back, checking B's cached video goes
/// with it.
extension Automation {
  static func canvasClipCheck(
    _ model: CreateModel, navigation: Navigation, layouts: LayoutStore, presets: PresetStore
  ) {
    let args = CommandLine.arguments
    func value(_ name: String) -> String? {
      guard let index = args.firstIndex(of: name), index + 1 < args.count else { return nil }
      return args[index + 1]
    }
    let snapshotDir = value("--snapshot-dir").map { URL(fileURLWithPath: $0) }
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
        log(failures == 0 ? "canvas clip check: all passed" : "canvas clip check: \(failures) failed")
        if args.contains("--quit") { AppLifecycle.quit() }
      }
      @MainActor func wait(seconds: Double, until condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
          if Date() > deadline { return false }
          try? await Task.sleep(for: .milliseconds(20))
        }
        return true
      }
      // `canUse` asks `availableModels`, which can still change after the first models are listed,
      // while the model lists are reread; too few usable clips fails below once this gives up.
      @MainActor func usableClips() -> [HistoryItem] { model.history.items.filter { $0.isVideo && model.canUse($0) } }
      let loadDeadline = Date().addingTimeInterval(60)
      while !model.history.isLoaded || model.isBusy || model.isReloadingModels || usableClips().count < 3,
            Date() < loadDeadline
      {
        try? await Task.sleep(for: .milliseconds(100))
      }
      navigation.section = .create
      ensureWindow(model, navigation: navigation, layouts: layouts, presets: presets)
      let playback = model.canvasPlayback
      let originalMode = model.canvasMode
      defer { model.canvasMode = originalMode }
      func name(_ item: HistoryItem) -> String { "\(item.tensorId)" }
      @MainActor func shown() -> String { playback.shownFrameTensorId.map(String.init) ?? "none" }
      /// Waits for `item`'s frame `index` to be on screen; the time it took, nil if it never was.
      @MainActor func waitForFrame(_ index: Int, of item: HistoryItem, seconds: Double = 5) async -> Double? {
        let start = Date()
        let id = item.clip?.frames[index]
        guard await wait(seconds: seconds, until: { playback.shownFrameTensorId == id }) else { return nil }
        return Date().timeIntervalSince(start)
      }

      let videos = usableClips()
      log("project \(model.history.project.name): \(videos.count) usable clips")
      guard videos.count >= 3 else {
        check(false, "need at least three usable clips")
        return finish()
      }
      let picks = videos.sorted { ($0.clip?.frames.count ?? 0) < ($1.clip?.frames.count ?? 0) }
      let a = picks[0], b = picks[1], c = picks[2]
      log("A \(name(a)) (\(a.clip?.frames.count ?? 0) frames), B \(name(b)) (\(b.clip?.frames.count ?? 0), audio \(b.clip?.audioId != nil)), C \(name(c)) (\(c.clip?.frames.count ?? 0))")

      // Picking clips, as the strip does.
      model.use(a, restoreInput: false)
      let aFirst = await waitForFrame(0, of: a)
      check(aFirst.map { $0 < 1 } ?? false, "A's first frame shows from the project (\(aFirst.map { String(format: "%.0f ms", $0 * 1000) } ?? "never"))")
      check(model.canvasClip?.tensorId == a.tensorId, "the canvas clip is A")
      try? await Task.sleep(for: .milliseconds(500))

      model.use(b, restoreInput: false)
      // Watch the load: A's frames must never stand in for B.
      let aFrames = Set(a.clip?.frames ?? [])
      var staleSamples = 0, samples = 0
      let bFirstId = b.clip?.frames.first
      let loadedB = await wait(seconds: 5) {
        samples += 1
        if let id = playback.shownFrameTensorId, aFrames.contains(id) { staleSamples += 1 }
        return playback.shownFrameTensorId == bFirstId
      }
      check(loadedB, "B's first frame shows after A (\(samples) samples of 20 ms)")
      // The first sample comes before the view has re-rendered with B (its task resets then).
      check(staleSamples <= 1, "A's frame stayed up for \(staleSamples) of \(samples) samples while B loaded")

      // Playing: the clock runs and the picture keeps up with it.
      // A clip shorter than 2 s has only so many frames to show.
      let expected = min(Int(2 * playback.framesPerSecond), b.clip?.frames.count ?? Int.max)
      /// Plays 2 s and checks the picture kept up, from whichever frames `path` names.
      @MainActor func checkKeepsUp(_ path: String) async {
        var seen = Set<Int64>()
        let playStart = Date()
        while Date().timeIntervalSince(playStart) < 2 {
          if let id = playback.shownFrameTensorId { seen.insert(id) }
          try? await Task.sleep(for: .milliseconds(10))
        }
        log("played 2 s from \(path): time \(String(format: "%.2f", playback.time)) s, \(seen.count) distinct frames of \(expected)")
        let keepsUp = seen.count >= expected * 3 / 4
        // Debug builds decode frames several times slower, so only a Release build's rate counts.
        #if DEBUG
          log("\(keepsUp ? "PASS" : "WARN") the picture keeps up from \(path): \(seen.count) of \(expected) frames shown in 2 s (Debug build, not counted)")
        #else
          check(keepsUp, "the picture keeps up from \(path): \(seen.count) of \(expected) frames shown in 2 s")
        #endif
      }
      let fromFile = playback.playsFromVideoFile
      log("B plays from \(fromFile ? "its cached video file" : "the project's frames")")
      playback.play()
      await checkKeepsUp(fromFile ? "the cached video file" : "the project's frames")
      check(playback.isPlaying && playback.time > 0.5, "B plays (time \(String(format: "%.2f", playback.time)))")
      if let snapshotDir {
        try? FileManager.default.createDirectory(at: snapshotDir, withIntermediateDirectories: true)
        snapshot(to: snapshotDir.appendingPathComponent("playing.png"))
      }
      playback.pause()
      let pausedAt = playback.time
      try? await Task.sleep(for: .milliseconds(500))
      check(!playback.isPlaying && playback.time == pausedAt, "pause holds the time (\(String(format: "%.2f", pausedAt)))")
      // The project's frames play whenever the file can't, so they're timed too.
      if fromFile {
        playback.readsVideoFile = false
        playback.seek(to: 0)
        playback.play()
        await checkKeepsUp("the project's frames")
        playback.pause()
        playback.readsVideoFile = true
        check(playback.playsFromVideoFile, "B goes back to its cached video file")
      }
      let count = b.clip?.frames.count ?? 1
      let target = count / 2
      playback.seek(to: Double(target) / playback.framesPerSecond + 0.001)
      let seekTime = await waitForFrame(target, of: b)
      check(seekTime != nil, "seeking while paused shows frame \(target) (\(seekTime.map { String(format: "%.0f ms", $0 * 1000) } ?? "shown \(shown())"))")
      check(playback.pauseOnFrame(count: count) == target, "the frame on screen is the one Use This Frame takes")
      // The cached video's frames are known by their times: the picture is the project's frame
      // `target` (closer to it than to either neighbour), not one beside it.
      if playback.playsFromVideoFile, let onScreen = playback.frame {
        var deltas: [Int: Double] = [:]
        for index in [target - 1, target, target + 1] {
          if let frame = await model.history.frame(index, of: b), let delta = pixelDifference(onScreen, frame)?.meanDelta {
            deltas[index] = delta
          }
        }
        let closest = deltas.min { $0.value < $1.value }?.key
        let report = deltas.sorted { $0.key < $1.key }.map { "\($0.key): \(String(format: "%.2f", $0.value))" }.joined(separator: ", ")
        check(deltas.count == 3 && closest == target, "the cached video's frame \(target) is the project's (mean difference \(report))")
      }
      playback.step(1)
      check(await waitForFrame(target + 1, of: b) != nil, "Next Frame shows frame \(target + 1) (\(shown()))")
      playback.step(-1)
      playback.step(-1)
      check(await waitForFrame(target - 1, of: b) != nil, "Previous Frame twice shows frame \(target - 1) (\(shown()))")
      check(playback.pauseOnFrame(count: count) == target - 1, "Use This Frame takes the stepped-to frame")
      playback.seek(to: 0)
      playback.step(-1)
      check(await waitForFrame(0, of: b) != nil, "Previous Frame stops at the first frame (\(shown()))")

      if args.contains("--video-write"), let clip = a.clip {
        let project = model.history.project.url
        if let old = HistoryStore.cachedVideoFile(of: clip, tensorId: a.tensorId, project: project) {
          try? FileManager.default.removeItem(at: old)
        }
        let write = Task { try? await model.history.videoFile(for: a) }
        let writing = await wait(seconds: 2) { model.history.videoFileBeingWritten(for: a) != nil }
        check(writing, "A's video is being written")
        model.use(a, restoreInput: false)
        check(await waitForFrame(0, of: a) != nil, "A shows while its video is written")
        playback.play()
        try? await Task.sleep(for: .milliseconds(500))
        check(!playback.playsFromVideoFile, "A plays from the project's frames until its video is written")
        var before = playback.time, after = before
        let started = Date()
        let moved = await wait(seconds: 240) {
          if playback.playsFromVideoFile {
            after = playback.time
            return true
          }
          before = playback.time
          return false
        }
        _ = await write.value
        log(String(format: "A's video written after %.1f s", Date().timeIntervalSince(started)))
        check(moved, "A moves over to its video once it's written")
        // The clip loops, so a step back past its end is a step forward.
        let step = (after - before + clip.duration).truncatingRemainder(dividingBy: max(clip.duration, 0.01))
        check(moved && step < 0.5, String(format: "where it was: %.2f s, then %.2f s", before, after))
        await checkKeepsUp("A's new video file")
        playback.pause()
      }
      if args.contains("--rename-project"), let clip = b.clip {
        let original = model.history.project.name
        let renamed = original + "-renamed"
        let oldFile = HistoryStore.cachedVideoFile(of: clip, tensorId: b.tensorId, project: model.history.project.url)
        model.use(b, restoreInput: false)
        let onCanvas = await wait(seconds: 5) { playback.loadedTensorId == b.tensorId && playback.playsFromVideoFile }
        check(onCanvas, "B is on the canvas, from its cached video")
        /// After a rename the canvas still shows B's frames from its (renamed) video.
        @MainActor func stillFromFile(_ index: Int, _ when: String) async {
          playback.seek(to: Double(index) / playback.framesPerSecond + 0.001)
          let shownAt = await waitForFrame(index, of: b)
          try? await Task.sleep(for: .milliseconds(300))
          check(shownAt != nil && playback.playsFromVideoFile, "\(when), B's frame \(index) still shows from its cached video (\(shown()), from file \(playback.playsFromVideoFile))")
        }
        do {
          try await model.history.renameCurrent(to: renamed)
          let newFile = HistoryStore.cachedVideoFile(of: clip, tensorId: b.tensorId, project: model.history.project.url)
          check(
            oldFile != nil && newFile != nil && !FileManager.default.fileExists(atPath: oldFile!.path),
            "renamed, B's cached video goes with the project (\(newFile?.lastPathComponent ?? "none"))")
          await stillFromFile(100, "renamed")
          try await model.history.renameCurrent(to: original)
          let back = HistoryStore.cachedVideoFile(of: clip, tensorId: b.tensorId, project: model.history.project.url)
          check(back == oldFile && back != nil, "renamed back, so does it (\(back?.lastPathComponent ?? "none"))")
          await stillFromFile(200, "renamed back")
        } catch {
          check(false, "rename: \(error.localizedDescription)")
        }
      }

      // Quick B then C: the next two clips.
      guard picks.count >= 5 else {
        log("only \(picks.count) clips: quick switch skipped")
        return finish()
      }
      let b2 = picks[3], c2 = picks[4]
      log("quick switch: B \(name(b2)) then C \(name(c2))")
      model.use(b2, restoreInput: false)
      try? await Task.sleep(for: .milliseconds(150))
      model.use(c2, restoreInput: false)
      let cFirst = await waitForFrame(0, of: c2)
      check(cFirst != nil, "C's first frame shows")
      try? await Task.sleep(for: .seconds(1))
      check(playback.loadedTensorId == c2.tensorId, "a second later the canvas still has C (loaded \(playback.loadedTensorId.map(String.init) ?? "nil"))")
      check(playback.shownFrameTensorId == c2.clip?.frames.first, "and shows C's first frame (\(shown()))")
      check(model.canvasClip?.tensorId == c2.tensorId, "the canvas clip is C")
      if let snapshotDir { snapshot(to: snapshotDir.appendingPathComponent("c.png")) }

      // Opening from History, as `HistoryView.use` does: restoreInput is `newSeed || !item.isVideo`.
      if let made = videos.first(where: { $0.inputTensorId != nil }) {
        model.canvasMode = .generate
        log("video with input: \(name(made)) from input \(made.inputTensorId!)")
        let newSeed = false
        model.use(made, newSeed: newSeed, restoreInput: newSeed || !made.isVideo)
        navigation.section = .create
        try? await Task.sleep(for: .seconds(2))
        check(model.canvasClip?.tensorId == made.tensorId, "History open: the canvas clip is the video (\(model.canvasClip.map(name) ?? "nil"))")
        check(model.canvasMode != .edit, "History open: not in Edit mode (\(model.canvasMode))")
        log("current \(model.history.currentTensorId.map(String.init) ?? "nil"), clip frames first \(made.clip?.frames.first ?? 0) last \(made.clip?.frames.last ?? 0)")
        check(model.history.currentTensorId != made.inputTensorId, "History open: the input isn't current")
        check(await waitForFrame(0, of: made) != nil, "History open: the clip shows (\(shown()), playing \(playback.isPlaying))")
        if let snapshotDir { snapshot(to: snapshotDir.appendingPathComponent("history-open.png")) }

        // A rerun (newSeed true) passes restoreInput true: that path restores the input.
        model.canvasMode = .generate
        model.use(made, newSeed: false, restoreInput: true)
        let restored = await wait(seconds: 20) { model.history.currentTensorId == made.inputTensorId }
        check(restored, "restoreInput brings back the input (current \(model.history.currentTensorId.map(String.init) ?? "nil"))")
        try? await Task.sleep(for: .milliseconds(500))
        check(model.canvasMode == .edit && model.canvasClip == nil, "restoreInput: Edit mode, still on the canvas")
      } else {
        log("FAIL no video with an input image in the project")
        failures += 1
      }
      // Image edit steps: restoreInput stays true (not video).
      if let edit = model.history.items.first(where: { !$0.isVideo && $0.inputTensorId != nil && model.canUse($0) }) {
        model.canvasMode = .generate
        let newSeed = false
        model.use(edit, newSeed: newSeed, restoreInput: newSeed || !edit.isVideo)
        let restored = await wait(seconds: 20) { model.history.currentTensorId == edit.inputTensorId }
        try? await Task.sleep(for: .milliseconds(500))
        check(restored && model.canvasMode == .edit, "image edit step opens its input in Edit mode")
      } else {
        log("no image edit step in the project; skipped")
      }
      finish()
    }
  }
}
#endif
