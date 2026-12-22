#if os(macOS)
import SwiftUI

extension Automation {
  /// Checks that an image run's finished picture is on the canvas while its step is still being
  /// saved (`CreateModel.showUnsaved`), as PASS/FAIL lines. The runs are image upscales with Apple
  /// Super Resolution, which need no model files; saves are held (`oneSaveAtATime`) to look at the
  /// moment between.
  ///
  /// 1. Held: the picture shows at full size, nothing is saved, and what needs its step is off.
  ///    Released: the same picture has its step, and a zoom made meanwhile stays.
  /// 2. The canvas is given another image while the save waits: it keeps it, and the step is saved.
  /// 3. Another project would open while the save waits: the canvas shows what was beneath (nothing,
  ///    when it was empty), then the result, its project being the open one still.
  /// 4. Generate in Edit mode waits for the save, then takes the result as its input (a SKIP line
  ///    when the model selected doesn't edit).
  /// 5. Stop while the save waits still saves it.
  /// 6. Not held: how long after decoding the picture shows, and how long after it the step lands.
  /// 7. With `--model`, the same for a 2-step generation at 512×512; no late preview replaces its
  ///    picture.
  /// 8. The save fails (the project is closed under it): the error shows and the picture is gone.
  ///
  ///   Atelier --show-first-check --project NAME [--model M] [--side N] [--snapshot-dir DIR] [--quit]
  ///
  /// `--side` is the source image's (default 256; with Apple Super Resolution's largest factor, 4,
  /// 1024 makes 16 MP). `--snapshot-dir` gets the window in (1), saving and saved. It
  /// adds steps to the project, which must be a scratch one.
  static func showFirstCheck(_ model: CreateModel) {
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
      guard let name = value("--project") else {
        check(false, "run with --project NAME, a scratch project")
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
      let side = value("--side").flatMap(Int.init) ?? 256
      guard let source = gradient(width: side, height: side, seed: 1),
            let factor = SystemSuperResolution.scaleFactors(width: side, height: side, input: .image).max()
      else {
        check(false, "Apple Super Resolution takes a \(side)×\(side) image")
        return finish()
      }
      let upscale = ImageUpscale(upscaler: .video(.system, nil), scale: factor)

      /// Queues an upscale with its save held, and waits for its picture. Nil when it never shows.
      @MainActor func heldPicture() async -> (hold: SaveHold, picture: CGImage)? {
        let hold = SaveHold(model)
        model.upscale(image: source, item: nil, as: upscale)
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

      // 3. What a project switch does to the canvas, with this project still the open one after.
      await place()
      if let (hold, picture) = await heldPicture() {
        await history.willSwitchProject?()
        check(model.image === source && model.canvasShowsImage, "leaving the project puts back what was beneath")
        await release(hold)
        check(model.image?.width == picture.width && model.imageItem?.id == model.lastSavedStep, "back in it, the result lands")
      }
      model.clearCanvas()
      if let (hold, _) = await heldPicture() {
        await history.willSwitchProject?()
        check(model.image == nil && !model.canvasShowsImage, "with nothing beneath, the canvas is empty")
        await release(hold)
      }

      // 4. Generate in Edit mode.
      await place()
      if let (hold, _) = await heldPicture() {
        model.canvasMode = .edit
        // The result's own size, so it goes in as it is, by its step; and below Strength 100%, for
        // models that only edit there.
        if var settings = model.settings {
          settings.width = side * factor
          settings.height = side * factor
          settings.strength = min(settings.strength, 0.6)
          model.settings = settings
        }
        if model.effectiveCanvasMode == .edit, model.canPressGenerate {
          model.setQueuePaused(true)
          model.generate()
          check(model.waitsForSave && !model.canPressGenerate && queue.waiting.isEmpty, "Generate in Edit waits for the save, and is off meanwhile")
          await hold.release()
          _ = await wait(until: { !queue.waiting.isEmpty || !model.isBusy }, seconds: 30)
          let request = queue.waiting.last?.request
          check(
            request?.canvasTensorId != nil && request?.canvasTensorId == model.imageItem?.tensorId,
            "then it takes the result as its input (\(request == nil ? model.statusNote ?? "nothing queued" : "canvas \(request?.canvasTensorId.map(String.init) ?? "not a step")"))")
          for job in queue.waiting { model.cancel(job.id) }
          model.setQueuePaused(false)
        } else {
          print("SKIP Generate in Edit: the selected model doesn't edit at its settings")
          await release(hold)
        }
      }

      // 5. Stop.
      if let (hold, picture) = await heldPicture() {
        let count = history.items.count
        model.cancel()
        await release(hold)
        check(history.items.count == count + 1 && model.image === picture && model.imageItem != nil, "Stop meanwhile still saves it")
      }

      // 6 and 7. How long each takes, not held.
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

      // 8. A save that fails, last: the project takes none after this.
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
