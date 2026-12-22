#if os(macOS)
import SwiftUI

extension Automation {
  /// Checks that an image run's finished picture is on the canvas while its step is still being
  /// saved (`CreateModel.showUnsaved`), as PASS/FAIL lines. The runs are image upscales with Apple
  /// Super Resolution, which need no model files; saves are held (`oneSaveAtATime`) to look at the
  /// moment between. A server's runs are stood in for by upscales queued for a server that isn't
  /// there: those run here whatever their target, and take the foreground as a server's do.
  ///
  /// 1. Held: the picture shows at full size, nothing is saved, and what needs its step is off.
  ///    Released: the same picture has its step, and a zoom made meanwhile stays.
  /// 2. The canvas is given another image while the save waits: it keeps it, and the step is saved.
  /// 3. Another project opens while the save waits: the canvas shows what was beneath (nothing, when
  ///    it was empty), and the step goes into its own project; back there before it's saved, the
  ///    result lands.
  /// 4. In Edit mode, Generate waits for the save, then takes the result as its input; so does an
  ///    agent's `generate` with use_canvas, and Generate when another server's picture covers the
  ///    result as it lands (a SKIP line when the model selected doesn't edit).
  /// 5. Stop while the save waits still saves it.
  /// 6. A server's run saves while a run here has the foreground: its picture stays until it
  ///    has its step, and its rating never goes.
  /// 7. A server's run has saved and still writes to the output folder, or waits for its server: a
  ///    run here shows and lands, the saved picture doesn't come back when that ends, and Generate
  ///    in Edit doesn't wait for it.
  /// 8. In Generate mode, Generate is still recording a moodboard change when a run lands: it's
  ///    queued all the same.
  /// 9. The project is renamed while a server's run saves: the result lands under the new name. It's
  ///    deleted, after a paired device's run took the foreground and ended: the canvas shows what
  ///    was beneath, and nothing is saved.
  /// 10. Not held: how long after decoding the picture shows, and how long after it the step lands.
  /// 11. With `--model`, the same for a 2-step generation at 512×512; no late preview replaces its
  ///    picture.
  /// 12. The save fails (the project is closed under it): the error shows and the picture is gone.
  ///
  ///   Atelier --show-first-check --project NAME [--model M] [--side N] [--snapshot-dir DIR] [--quit]
  ///
  /// `--side` is the source image's (default 256; with Apple Super Resolution's largest factor, 4,
  /// 1024 makes 16 MP). `--snapshot-dir` gets the window in (1), saving and saved. It adds steps to
  /// the project, whose name must start with `h3speed-` or `show-first-`, and makes `<name>-b` (renamed `<name>-b2`) and
  /// `<name>-c` beside it, which must be new and which it deletes, their files from the Trash too.
  static func showFirstCheck(_ model: CreateModel, presets: PresetStore) {
    let args = CommandLine.arguments
    func value(_ name: String) -> String? {
      guard let index = args.firstIndex(of: name), index + 1 < args.count else { return nil }
      return args[index + 1]
    }
    Task { @MainActor in
      var failures = 0
      func check(_ ok: Bool, _ message: String) {
        if !ok { failures += 1 }
        print("\(ok ? "PASS" : "FAIL") \(message)")
        fflush(stdout)
      }
      @MainActor func finish() {
        print(failures == 0 ? "show first check: all passed" : "show first check: \(failures) failed")
        fflush(stdout)
        if args.contains("--quit") { AppLifecycle.quit() }
      }
      let history = model.history, queue = model.queue
      guard let name = value("--project"), ["h3speed-", "show-first-"].contains(where: name.hasPrefix) else {
        check(false, "run with --project h3speed-NAME or show-first-NAME, a scratch project")
        return finish()
      }
      @MainActor func wait(until condition: () -> Bool, seconds: Double = 120) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
          if Date() > deadline { return false }
          try? await Task.sleep(for: .milliseconds(10))
        }
        return true
      }
      while !history.isLoaded || model.models.isEmpty || model.settings == nil || model.isBusy {
        try? await Task.sleep(for: .milliseconds(100))
      }
      guard history.project.name == name else {
        check(false, "“\(name)” is open (got “\(history.project.name)”)")
        return finish()
      }
      let other = name + "-b", renamed = name + "-b2", last = name + "-c"
      guard !HistoryStore.scanProjectNames().contains(where: { [other, renamed, last].contains($0) }) else {
        check(false, "“\(name)”'s siblings must be new")
        return finish()
      }
      let side = value("--side").flatMap(Int.init) ?? 256
      guard let source = gradient(width: side, height: side, seed: 1),
            let factor = SystemSuperResolution.scaleFactors(width: side, height: side, input: .image).max()
      else {
        check(false, "Apple Super Resolution takes a \(side)×\(side) image")
        return finish()
      }
      let upscale = ImageUpscale(upscaler: .video(.system, nil), scale: factor)

      /// Queues an upscale as a server's run, of a server of its own.
      @MainActor func upscaleOnServer() async {
        guard let request = model.imageUpscaleRequest(image: source, item: nil, as: upscale) else { return }
        await model.queueForCheck(request, target: .remote(serverID: UUID()))
      }
      /// Queues an upscale, `onServer` or here, with its save held, and waits for its picture. Nil
      /// when it never shows.
      @MainActor func heldPicture(onServer: Bool = false) async -> (hold: SaveHold, picture: CGImage)? {
        let hold = SaveHold(model)
        if onServer {
          await upscaleOnServer()
        } else {
          model.upscale(image: source, item: nil, as: upscale)
        }
        guard await wait(until: { model.canvasShowsUnsavedResult || queue.isEmpty }), model.canvasShowsUnsavedResult,
              let picture = model.image
        else {
          await hold.release()
          _ = await wait(until: { queue.isEmpty })
          check(false, "the picture shows while its save waits (\(queue.recent.first?.status.description ?? "no job"))")
          return nil
        }
        return (hold, picture)
      }
      @MainActor func release(_ hold: SaveHold) async {
        await hold.release()
        _ = await wait(until: { queue.isEmpty && !model.isBusy })
        // The views' own turn: the Select tool follows the canvas from there.
        try? await Task.sleep(for: .milliseconds(200))
      }
      @MainActor func place() async {
        model.setCanvasImage(source)
        _ = await wait(until: { model.canvasShowsImage && model.canvasImageStep != nil }, seconds: 20)
      }

      @MainActor func finishedTensor(_ id: UUID?) -> Int64? {
        guard let job = queue.recent.first(where: { $0.id == id }), case .finished(let tensorId) = job.status else { return nil }
        return tensorId
      }
      /// Removes a project file this check made from where its delete put it in the Trash. Only that
      /// file: where its -wal, -shm or media folder went, if it had any, isn't known.
      func emptyTrashed(_ trashed: URL?) {
        guard let trashed else { return }
        try? FileManager.default.removeItem(at: trashed)
      }

      @MainActor func snapshot(_ name: String) async {
        guard let folder = value("--snapshot-dir").map({ URL(fileURLWithPath: $0) }) else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? await Task.sleep(for: .milliseconds(500))
        Automation.snapshot(to: folder.appendingPathComponent("\(name).png"))
      }

      // 1. While the save waits, and once it's done.
      await place()
      let before = history.items.count
      if let (hold, picture) = await heldPicture() {
        check(picture.width == side * factor && picture.height == side * factor, "the picture is full size: \(picture.width)×\(picture.height)")
        check(history.items.count == before && queue.running != nil, "nothing is saved yet, and its job still runs")
        check(model.phase == .running("Saving…"), "the status bar says it's being saved (\(model.phase))")
        check(
          !model.canvasShowsImage && model.imageItem == nil && !model.canUpscaleCanvasImage && !model.canEditMask
            && editModel?.canUseCanvasImage != true && !model.canMatchCanvasColors && !model.canKeepCanvasUnchanged
            && !model.canExtractCanvasDepthMap,
          "what needs its step is off: the rating, delete, Upscale…, Edit, the mask, Match Colors, Keep Unchanged Pixels, depth map")
        await snapshot("saving")
        model.canvas.zoom(to: 2, around: CGPoint(x: 10, y: 10))
        let zoom = (model.canvas.scale, model.canvas.offset)
        await release(hold)
        check(model.image === picture && model.canvasShowsImage, "saved, the same picture is the canvas's image")
        check(
          model.imageItem != nil && model.imageItem?.id == model.lastSavedStep && history.items.count == before + 1,
          "with its step, the one just saved")
        check(model.canvas.scale == zoom.0 && model.canvas.offset == zoom.1, "a zoom made meanwhile stays")
        check(model.canUpscaleCanvasImage && model.canvasUndoImage === picture, "Upscale… and the mask's undo steps are the result's")
        check(model.autoMask.image === picture, "and the Select tool follows it")
        model.canvas.zoomToFit()
        await snapshot("saved")
      }

      // 2. Another image on the canvas meanwhile.
      if let (hold, _) = await heldPicture(), let mine = gradient(width: 64, height: 64, seed: 5) {
        let count = history.items.count { !$0.isEntry }
        model.setCanvasImage(mine)
        await release(hold)
        check(model.image === mine, "an image put on the canvas meanwhile stays there")
        check(history.items.count { !$0.isEntry } == count + 1, "and the result is in History")
      }

      // 3. Another project opens meanwhile.
      await history.open(last)
      await place()
      let lastSteps = history.items.count
      await history.open(other)
      await place()
      let otherSteps = history.items.count
      await history.open(name)
      await place()
      if let (hold, picture) = await heldPicture() {
        let id = queue.running?.id, count = history.items.count
        await history.open(other)
        check(model.image === source && !model.canvasShowsUnsavedResult, "opening another project puts back what was beneath")
        await release(hold)
        check(model.image === source && history.items.count == otherSteps, "and the save changes neither it nor its canvas")
        await history.open(name)
        check(
          finishedTensor(id).map { history.item(tensorId: $0) != nil } == true && history.items.count == count + 1 && model.image !== picture,
          "the step is in the project it was queued in")
      }
      await place()
      if let (hold, picture) = await heldPicture() {
        await history.open(other)
        await history.open(name)
        await release(hold)
        check(
          model.image?.width == picture.width && model.imageItem != nil && model.imageItem?.id == model.lastSavedStep,
          "back in it before it's saved, the result lands")
      }
      model.clearCanvas()
      if let (hold, picture) = await heldPicture() {
        await history.open(other)
        check(model.image !== picture && !model.canvasShowsUnsavedResult, "with nothing beneath, the picture goes too")
        await release(hold)
        await history.open(name)
      }

      // 4. Edit mode, whose runs take the canvas.
      let modeBefore = model.canvasMode
      model.canvasMode = .edit
      // The result's own size, so it goes in as it is, by its step; and below Strength 100%, for
      // models that only edit there.
      if var settings = model.settings {
        settings.width = side * factor
        settings.height = side * factor
        settings.strength = min(settings.strength, 0.6)
        model.settings = settings
      }
      if model.effectiveCanvasMode == .edit, model.canGenerate {
        /// Checks that the job waiting takes what `run` saved, and removes it.
        @MainActor func checkInput(is run: UUID?, _ message: String) {
          let request = queue.waiting.last?.request
          check(
            request?.canvasTensorId != nil && request?.canvasTensorId == finishedTensor(run),
            "\(message) (\(request == nil ? model.statusNote ?? "nothing queued" : "canvas \(request?.canvasTensorId.map(String.init) ?? "not a step")"))")
          for job in queue.waiting { model.cancel(job.id) }
          model.setQueuePaused(false)
        }
        await place()
        if let (hold, _) = await heldPicture() {
          let run = queue.running?.id
          model.setQueuePaused(true)
          model.generate()
          check(model.waitsForSave && !model.canPressGenerate && queue.waiting.isEmpty, "Generate in Edit waits for the save, and is off meanwhile")
          await hold.release()
          _ = await wait(until: { !queue.waiting.isEmpty || !model.isBusy }, seconds: 30)
          checkInput(is: run, "then it takes the result as its input")
          _ = await wait(until: { queue.isEmpty && !model.isBusy })
        }

        await place()
        if let (hold, _) = await heldPicture() {
          let run = queue.running?.id
          model.setQueuePaused(true)
          var ended: String?
          let tools = AgentTools(create: model, presets: presets)
          let call = Task { @MainActor in
            do {
              _ = try await tools.call("generate", arguments: ["use_canvas": true, "use_app_settings": true]) { _ in }
              ended = "it ran"
            } catch {
              ended = error.localizedDescription
            }
          }
          try? await Task.sleep(for: .milliseconds(500))
          check(queue.waiting.isEmpty && ended == nil, "an agent's use_canvas waits for the save (\(ended ?? "waiting"))")
          await hold.release()
          _ = await wait(until: { !queue.waiting.isEmpty || ended != nil }, seconds: 30)
          checkInput(is: run, "then it takes the result as its input\(ended.map { ": \($0)" } ?? "")")
          await call.value
          _ = await wait(until: { queue.isEmpty && !model.isBusy })
        }

        // The other server's picture covers the result as soon as it lands.
        await place()
        if let (hold, picture) = await heldPicture(onServer: true) {
          let run = queue.runningRemote.first?.id
          await upscaleOnServer()
          model.setQueuePaused(true)
          // Its picture is made while the first one's save is held; its own save waits behind that.
          try? await Task.sleep(for: .seconds(2))
          check(model.image === picture, "another server's run doesn't cover the picture being saved")
          model.generate()
          await hold.release()
          _ = await wait(until: { !queue.waiting.isEmpty || (queue.isEmpty && !model.isBusy) }, seconds: 30)
          checkInput(is: run, "with two servers' runs, Generate takes the picture it was pressed on")
          _ = await wait(until: { queue.isEmpty && !model.isBusy })
        }

        // Saved, its run still waits for its server.
        await place()
        if let (hold, _) = await heldPicture(onServer: true) {
          let run = queue.runningRemote.first?.id
          let stageHold = StageHold(model, at: .acknowledging)
          model.setQueuePaused(true)
          model.generate()
          await hold.release()
          _ = await wait(until: { !queue.waiting.isEmpty || !model.waitsForSave }, seconds: 30)
          let request = queue.waiting.last?.request
          check(
            queue.runningRemote.contains { $0.id == run } && request?.canvasTensorId != nil
              && request?.canvasTensorId == model.imageItem?.tensorId,
            "Generate goes on once the result is saved, though its server hasn't answered")
          for job in queue.waiting { model.cancel(job.id) }
          model.setQueuePaused(false)
          stageHold.release()
          _ = await wait(until: { queue.isEmpty && !model.isBusy })
        }
      } else {
        print("SKIP Generate in Edit: the selected model doesn't edit at its settings")
      }
      model.canvasMode = modeBefore

      // 5. Stop.
      await place()
      if let (hold, picture) = await heldPicture() {
        let count = history.items.count
        model.cancel()
        await release(hold)
        check(history.items.count == count + 1 && model.image === picture && model.imageItem != nil, "Stop meanwhile still saves it")
      }

      // 6. A run here takes the foreground from a server's that's saving.
      await place()
      if let (hold, picture) = await heldPicture(onServer: true) {
        model.upscale(image: source, item: nil, as: upscale)
        check(model.phase != .running("Saving…"), "a run here takes the foreground")
        // Its own picture is made meanwhile; its save waits behind this one.
        _ = await wait(until: { model.phase == .running("Saving…") })
        check(model.image === picture, "but doesn't cover the picture being saved")
        var rated = true, landed = false
        let released = Task { await hold.release() }
        while !queue.isEmpty || model.isBusy {
          rated = rated && model.canvasShowsRating
          if model.image === picture, let item = model.imageItem { landed = landed || item.id == model.lastSavedStep }
          await Task.yield()
        }
        await released.value
        check(landed, "saved, the picture has its step, though its run hasn't the foreground")
        check(model.image !== picture && model.imageItem != nil && model.imageItem?.id == model.lastSavedStep, "then the run here lands its own")
        check(rated && model.canvasShowsRating, "and the rating is there throughout")
      }

      // 7. A server's run is held once it has saved.
      for stage in [CreateModel.RunStage.writingOutput, .acknowledging] {
        await place()
        guard let (hold, picture) = await heldPicture(onServer: true) else { continue }
        let run = queue.runningRemote.first?.id
        let stageHold = StageHold(model, at: stage)
        await hold.release()
        _ = await wait(until: { stageHold.isReached }, seconds: 30)
        let step = model.imageItem?.tensorId
        check(
          model.image === picture && model.canvasShowsImage && step != nil && queue.runningRemote.contains { $0.id == run },
          "\(stage): saved, the picture has its step before its run ends")
        model.upscale(image: source, item: nil, as: upscale)
        _ = await wait(until: { queue.running == nil && !queue.recent.isEmpty && model.imageItem?.tensorId != step }, seconds: 30)
        let mine = model.image
        check(
          mine !== picture && model.canvasShowsImage && model.imageItem?.id == model.lastSavedStep,
          "\(stage): a run here lands meanwhile, and the saved picture doesn't come back over it")
        check(!model.isBusy && queue.runningRemote.contains { $0.id == run }, "\(stage): with the screen idle while the first one ends")
        stageHold.release()
        _ = await wait(until: { queue.isEmpty })
        check(model.image === mine && model.canvasShowsImage && finishedTensor(run) == step, "\(stage): nor as its run ends")
      }

      // 8. A moodboard change being recorded in Generate mode as a run lands.
      let earlierMode = model.canvasMode, moodboard = model.moodboard.items
      await place()
      model.canvasMode = .generate
      if let (hold, picture) = await heldPicture() {
        let stageHold = StageHold(model, at: .recordingEntries)
        model.setQueuePaused(true)
        model.moodboard.add(source)
        model.generate()
        _ = await wait(until: { stageHold.isReached }, seconds: 30)
        await hold.release()
        _ = await wait(until: { model.image === picture && model.canvasShowsImage }, seconds: 30)
        check(model.waitsForEntries && queue.waiting.isEmpty, "the run lands while Generate records the moodboard")
        stageHold.release()
        _ = await wait(until: { !model.waitsForEntries }, seconds: 30)
        check(queue.waiting.count == model.count, "and it's queued (\(model.statusNote ?? "\(queue.waiting.count) waiting"))")
        for job in queue.waiting { model.cancel(job.id) }
        model.setQueuePaused(false)
        _ = await wait(until: { queue.isEmpty && !model.isBusy })
      }
      model.moodboard.replace(withItems: moodboard)
      model.canvasMode = earlierMode

      // 9. The project is renamed, then deleted, while a server's run saves.
      await history.open(other)
      await place()
      if let (hold, picture) = await heldPicture(onServer: true) {
        let run = queue.runningRemote.first?.id
        let rename = Task { @MainActor in try await history.renameCurrent(to: renamed) }
        _ = await wait(until: { model.image !== picture }, seconds: 10)
        await release(hold)
        do {
          _ = try await rename.value
        } catch {
          check(false, "the project is renamed: \(error.localizedDescription)")
        }
        check(
          history.project.name == renamed && model.image === picture && model.imageItem != nil && model.imageItem?.tensorId == finishedTensor(run),
          "renamed meanwhile, the project has the step and the canvas its picture")
        check(!HistoryStore.scanProjectNames().contains(other), "and nothing came back under the old name")
      }
      if history.project.name == renamed, history.projectToOpen(afterDeleting: renamed) == last {
        await place()
        if let (hold, picture) = await heldPicture(onServer: true),
           let request = model.imageUpscaleRequest(image: source, item: nil, as: upscale)
        {
          let run = queue.runningRemote.first?.id
          var answered = false
          _ = model.runForDevice(request, device: "Check Device", progress: { _ in }, completion: { _ in answered = true })
          check(model.phase != .running("Saving…"), "a paired device's run takes the foreground")
          _ = await wait(until: { answered && queue.running == nil })
          check(model.image === picture && model.canvasShowsUnsavedResult && model.phase == .running("Saving…"), "and gives it back, the picture still there")
          let delete = Task { @MainActor in try await model.deleteProject(renamed) }
          try? await Task.sleep(for: .milliseconds(100))
          await hold.release()
          _ = await wait(until: { queue.isEmpty })
          check(model.image === source && !model.canvasShowsUnsavedResult, "deleted meanwhile, the canvas shows what was beneath")
          check(finishedTensor(run) == nil, "and nothing was saved")
          do {
            try await emptyTrashed(delete.value)
          } catch {
            check(false, "“\(renamed)” is deleted: \(error.localizedDescription)")
          }
          _ = await wait(until: { !model.isBusy && history.isLoaded })
          check(
            history.project.name == last && history.items.count == lastSteps && !HistoryStore.scanProjectNames().contains(renamed),
            "not in the project opened in its place, nor under the deleted one's name")
        }
      } else {
        check(false, "deleting “\(renamed)” would open “\(last)” (got “\(history.projectToOpen(afterDeleting: renamed))”)")
      }
      await history.open(name)
      for project in [other, renamed, last] where HistoryStore.scanProjectNames().contains(project) {
        do {
          try await emptyTrashed(model.deleteProject(project))
        } catch {
          check(false, "“\(project)” is deleted: \(error.localizedDescription)")
        }
      }
      // One let go just before its delete closes in the background, and can put its -wal and -shm
      // back beside where the file was.
      try? await Task.sleep(for: .seconds(1))
      for project in [other, renamed, last] {
        ProjectFiles.sweepSidecars(of: HistoryStore.url(for: project)) { file in
          try FileManager.default.removeItem(at: file)
          return nil
        }
      }

      // 10 and 11. How long each takes, not held.
      @MainActor func timeRun(_ label: String, start: () -> Void) async {
        let count = history.items.count
        var decoded: Date?, shown: Date?, landed: Date?, picture: CGImage?, replaced = false
        start()
        while !queue.isEmpty || model.isBusy {
          if decoded == nil, model.phase == .running("Finishing…") { decoded = Date() }
          if shown == nil, model.canvasShowsUnsavedResult {
            shown = Date()
            picture = model.image
          }
          if shown != nil, model.image !== picture { replaced = true }
          if shown != nil, landed == nil, model.canvasShowsImage { landed = Date() }
          // Every turn of the main actor.
          await Task.yield()
        }
        // The step can land and the run end in one turn.
        if shown != nil, landed == nil, model.canvasShowsImage { landed = Date() }
        check(
          shown != nil && landed != nil && !replaced && model.image === picture && history.items.count > count,
          "\(label): the picture shows before it's saved, and nothing replaces it (shown \(shown != nil), landed \(landed != nil), replaced \(replaced), still there \(model.image === picture), steps +\(history.items.count - count), \(queue.recent.first?.status.description ?? "no job"))")
        guard let shown, let landed, let picture else { return }
        let first = decoded.map { String(format: "%.0f ms after decoding", shown.timeIntervalSince($0) * 1000) } ?? "decoding wasn't reported"
        print("TIME \(label), \(picture.width)×\(picture.height): shown \(first), saved \(String(format: "%.0f", landed.timeIntervalSince(shown) * 1000)) ms later")
        if let tensor = ImageTensor.tensor(from: picture) {
          let started = Date()
          let made = ImageTensor.cgImage(from: tensor)
          print("TIME making the picture from the output: \(made == nil ? "failed" : String(format: "%.0f ms", Date().timeIntervalSince(started) * 1000))")
        }
        fflush(stdout)
      }
      for index in 1...3 {
        await timeRun("upscale \(index)") { model.upscale(image: source, item: nil, as: upscale) }
      }
      if let file = value("--model") {
        model.selectedModel = file
        _ = await wait(until: { !model.isLoadingModel })
        model.resetToModelDefaults(undoManager: nil)
        if var settings = model.settings {
          settings.steps = 2
          settings.width = 512
          settings.height = 512
          model.settings = settings
        }
        model.canvasMode = .generate
        model.count = 1
        model.prompt = "a small wooden boat on a calm lake"
        await timeRun("generation") { model.generate() }
      }

      // 12. A save that fails, last: the project takes none after this.
      await place()
      if let (hold, _) = await heldPicture() {
        let count = history.items.count
        await history.project.close()
        await release(hold)
        check(model.errorMessage != nil, "a failed save says so: \(model.errorMessage ?? "no error")")
        check(model.image === source && !model.canvasShowsUnsavedResult, "and the canvas shows what it did before")
        check(history.items.count == count, "with no step added")
      }
      finish()
    }
  }

  /// Holds the first run to reach `stage` (`CreateModel.stageHold`) there until released.
  @MainActor private final class StageHold {
    private(set) var isReached = false
    private var released = false

    init(_ model: CreateModel, at stage: CreateModel.RunStage) {
      model.stageHold = { [weak model] reached in
        guard reached == stage else { return }
        model?.stageHold = nil
        self.isReached = true
        while !self.released { try? await Task.sleep(for: .milliseconds(10)) }
      }
    }

    func release() { released = true }
  }

  /// Holds the runs' saves (`CreateModel.oneSaveAtATime`) until released.
  @MainActor private final class SaveHold {
    private var released = false
    private var held: Task<Void, Never>?

    init(_ model: CreateModel) {
      held = Task { @MainActor in
        try? await model.oneSaveAtATime { while !self.released { try? await Task.sleep(for: .milliseconds(10)) } }
      }
    }

    func release() async {
      released = true
      await held?.value
    }
  }
}
#endif
