#if os(macOS)
import SwiftUI

extension Automation {
  /// Checks Keep Unchanged Pixels after a generation end to end, with no model run: appends a
  /// gradient original and an edit of it (the original nudged everywhere by less than the
  /// threshold, with a block pasted in) as an Edit step after it, puts the edit on the canvas,
  /// runs the canvas menu's one-click action and prints PASS/FAIL lines: it's unavailable for a
  /// step with no input, one made from a moodboard image alone, a video, a depth map, an Edit
  /// screen step and one made with an upscaler; an edit of another size is refused with both sizes
  /// named; the job runs on this device with progress even with a server picked in Run on, and
  /// isn't queued twice; the result is a new step after the edit recording the settings and the
  /// original, every pixel away from the block is the original's exactly and the block is kept;
  /// the canvas shows it; run again from the result it goes back to the edit, and the result's
  /// own settings are refused; Match Colors on the result matches to the same original; run on a
  /// Match Colors step it keeps the match and compares with the match's original; the one-click
  /// action uses the default settings whatever the sheet last applied, and leaves those as they
  /// were; a job left waiting while another project opens saves into its own. The agent tool
  /// (`keep_unchanged_pixels`) answers with the new step, what it compared and put back, joins a
  /// job already waiting, and refuses bad numbers, a video and an original that's the step itself.
  /// `--snapshot-dir DIR` saves the Keep Unchanged Pixels… sheet in each comparison mode
  /// (keep-unchanged-sheet-side.png, keep-unchanged-sheet-slider.png) and for the result with its
  /// changed areas marked (keep-unchanged-sheet-result.png, which starts from the result's
  /// settings). The sheet's remembered values and size are set for the run only (`RunDefaults`).
  ///
  ///   Atelier --keep-unchanged-check --project NAME [--snapshot-dir DIR] [--quit]
  ///
  /// Always pass a scratch `--project`: it adds steps to it, and opens (creating it) the project
  /// "NAME other" for the other-project case.
  static func keepUnchangedCheck(_ model: CreateModel, presets: PresetStore) {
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
        print(failures == 0 ? "keep unchanged check: all passed" : "keep unchanged check: \(failures) failed")
        fflush(stdout)
        if args.contains("--quit") { AppLifecycle.quit() }
      }
      // What the sheet last applied, set away from the defaults for the run: the one-click action
      // mustn't read them. A scripted run's settings are never saved (`RunDefaults`).
      let remembered: [String: Any] = [
        KeepUnchangedSheet.thresholdKey: 40, KeepUnchangedSheet.blurKey: 3, KeepUnchangedSheet.featherKey: 20,
        KeepUnchangedSheet.shadeMatchKey: false, "keepUnchangedCompareMode": ColorMatchSheet.CompareMode.sideBySide.rawValue,
        RememberedSheetSize.widthKey(KeepUnchangedSheet.sizeKey): Double(KeepUnchangedSheet.defaultSize.width),
        RememberedSheetSize.heightKey(KeepUnchangedSheet.sizeKey): Double(KeepUnchangedSheet.defaultSize.height),
      ]
      for (key, value) in remembered { RunDefaults.set(value, forKey: key) }
      let rememberedOptions = Snapback.Options(changeThreshold: 40, blur: 3, feather: 20, shadeMatch: false)

      /// Waits (up to 10 s) for the canvas to show `item`'s image.
      @MainActor func shown(_ item: HistoryItem) async -> Bool {
        for _ in 0..<100 {
          if model.imageItem?.tensorId == item.tensorId, model.image != nil, !model.isLoadingCanvasImage { return true }
          try? await Task.sleep(for: .milliseconds(100))
        }
        return false
      }
      /// Waits (up to 60 s) for job `id` to show in Recent, noting the most progress seen.
      @MainActor func ended(_ id: UUID) async -> (job: JobQueue.Job?, step: Int) {
        var most = 0
        for _ in 0..<60_000 {
          if let job = model.queue.recent.first(where: { $0.id == id }) { return (job, most) }
          if let running = model.queue.running, running.id == id { most = max(most, model.runProgress(of: running)?.step ?? 0) }
          try? await Task.sleep(for: .milliseconds(1))
        }
        return (nil, most)
      }
      while !model.history.isLoaded || model.settings == nil || model.isBusy {
        try? await Task.sleep(for: .milliseconds(100))
      }
      guard let settings = model.settings else { return finish() }
      let history = model.history
      let projectName = history.project.name

      // The original, a gradient; the edit, the original nudged by up to 6 with a block pasted in.
      let width = 768, height = 512
      let block = (x: 320..<448, y: 192..<320)
      let blockColor: [UInt8] = [40, 190, 90]
      var originalPixels = [UInt8](), editPixels = [UInt8]()
      for y in 0..<height {
        for x in 0..<width {
          let pixel = [UInt8(40 + x * 160 / width), UInt8(50 + y * 150 / height), UInt8(70 + (x + 3 * y) % 120)]
          originalPixels += pixel
          if block.x.contains(x), block.y.contains(y) {
            editPixels += blockColor
          } else {
            let ripple = (x * 7 + y * 13) % 5 - 2
            editPixels += pixel.enumerated().map { c, value in UInt8(clamping: Int(value) + ripple + (c == 0 ? 3 : 0)) }
          }
        }
      }
      guard let original = Snapback.cgImage(rgb: originalPixels, width: width, height: height),
            let edited = Snapback.cgImage(rgb: editPixels, width: width, height: height),
            let originalTensor = ImageTensor.tensor(from: original), let editTensor = ImageTensor.tensor(from: edited),
            let smallEdit = Snapback.cgImage(rgb: [UInt8](editPixels.prefix(width / 2 * height / 2 * 3)), width: width / 2, height: height / 2),
            let smallTensor = ImageTensor.tensor(from: smallEdit)
      else {
        check(false, "the check's images couldn't be made")
        return finish()
      }

      // Steps made by a made-up image model at Strength 60%, which edits the canvas whatever the model.
      var configuration = settings
      configuration.width = width
      configuration.height = height
      configuration.strength = 0.6
      configuration.upscaler = nil
      configuration.keepUnchangedPixels = false
      let modelFile = "keep-unchanged-check.ckpt"
      var request = GenerationEngine.Request(
        model: modelFile, prompt: "keep unchanged check: a block", negativePrompt: "", seed: 1, configuration: configuration)
      request.canvas = original
      request.canvasIsImported = true
      let edit: HistoryItem, plain: HistoryItem, moodboarded: HistoryItem, video: HistoryItem, depth: HistoryItem
      let screen: HistoryItem, upscaled: HistoryItem, small: HistoryItem
      do {
        edit = try await history.save(GenerationEngine.Output(frames: [editTensor]), request: request, startedAt: Date(), finishedAt: Date())
        guard let input = edit.inputTensorId else {
          check(false, "the edit records the original as its input")
          return finish()
        }
        // The rest from the same original, already in the project.
        var again = request
        again.canvasTensorId = input
        again.canvasIsImported = false
        again.parentTensorId = input
        var none = GenerationEngine.Request(
          model: modelFile, prompt: "keep unchanged check: no input", negativePrompt: "", seed: 2, configuration: configuration)
        plain = try await history.save(GenerationEngine.Output(frames: [editTensor]), request: none, startedAt: Date(), finishedAt: Date())
        none.moodboard = [GenerationEngine.Reference(image: original, weight: 1)]
        moodboarded = try await history.save(GenerationEngine.Output(frames: [editTensor]), request: none, startedAt: Date(), finishedAt: Date())
        var clip = GenerationEngine.Output(frames: [originalTensor, editTensor])
        clip.framesPerSecond = 8
        video = try await history.save(clip, request: again, startedAt: Date(), finishedAt: Date())
        var depthRequest = again
        depthRequest.depthMap = DepthMap.Job(project: projectName, sourceTensorId: input)
        depth = try await history.save(GenerationEngine.Output(frames: [editTensor]), request: depthRequest, startedAt: Date(), finishedAt: Date())
        var screenRequest = again
        screenRequest.edit = Edit.Job(project: projectName, sourceTensorId: input, options: EditOptions())
        screen = try await history.save(GenerationEngine.Output(frames: [editTensor]), request: screenRequest, startedAt: Date(), finishedAt: Date())
        var upscaleRequest = again
        upscaleRequest.configuration.upscaler = "keep_unchanged_check_upscaler.ckpt"
        upscaled = try await history.save(GenerationEngine.Output(frames: [editTensor]), request: upscaleRequest, startedAt: Date(), finishedAt: Date())
        var smallRequest = again
        smallRequest.configuration.width = width / 2
        smallRequest.configuration.height = height / 2
        small = try await history.save(GenerationEngine.Output(frames: [smallTensor]), request: smallRequest, startedAt: Date(), finishedAt: Date())
      } catch {
        check(false, "saving the check's steps: \(error.localizedDescription)")
        return finish()
      }
      await history.reload()
      // The original's image tensor, as the edit's input names it (an Imported step isn't listed).
      guard let originalTensorId = model.keepUnchangedTarget(for: history.item(tensorId: edit.tensorId) ?? edit)?.originalTensorId,
            await history.image(tensorId: originalTensorId, in: projectName) != nil
      else {
        check(false, "the original is in the project")
        return finish()
      }
      print("project \(projectName): original \(originalTensorId), edit \(edit.tensorId)")

      // Where it doesn't run.
      for (item, what) in [
        (plain, "a step with no input"), (moodboarded, "a step made from a moodboard image alone"), (video, "a video"),
        (depth, "a depth map"), (screen, "a step saved from the Edit screen"), (upscaled, "a step made with an upscaler"),
      ] {
        let listed = history.item(tensorId: item.tensorId) ?? item
        check(model.keepUnchangedJob(for: listed) == nil, "unavailable for \(what)")
      }
      model.show(plain)
      check(await shown(plain) && !model.canKeepCanvasUnchanged && !model.canOpenKeepUnchanged, "both menu items are disabled for it on the canvas")
      // An edit of another size: offered, but its images don't line up.
      let smallListed = history.item(tensorId: small.tensorId) ?? small
      let expected = "The original is \(width)×\(height) and this image \(width / 2)×\(height / 2), so they don't line up."
      if case .failure(let failure) = await model.keepUnchangedPreview(for: smallListed) {
        check(failure.localizedDescription == expected, "the sheet refuses an edit of another size: “\(failure.localizedDescription)”")
      } else {
        check(false, "the sheet refuses an edit of another size")
      }
      if let id = try? model.queueKeepUnchanged(smallListed) {
        let (job, _) = await ended(id)
        if case .failed(let message)? = job?.status {
          check(message == expected, "the job of an edit of another size fails saying so: “\(message)”")
        } else {
          check(false, "the job of an edit of another size fails (\(job.map { "\($0.status)" } ?? "still running"))")
        }
      } else {
        check(false, "a job of an edit of another size could be queued")
      }
      model.errorMessage = nil

      // From the canvas, as the menu item does, with a server picked in Run on.
      model.show(edit)
      guard await shown(edit), model.canKeepCanvasUnchanged, model.canOpenKeepUnchanged else {
        check(false, "available for the edit on the canvas")
        return finish()
      }
      check(true, "available for the edit on the canvas")
      model.setQueuePaused(true)
      let target = model.runTarget
      model.runTarget = .remote(serverID: UUID())
      let before = Set(history.items.map(\.tensorId))
      model.keepCanvasUnchanged()
      model.runTarget = target
      guard let queued = model.queue.waiting.last, let job = queued.request?.snapback else {
        check(false, "the job joined the queue (\(model.errorMessage ?? "no error"))")
        return finish()
      }
      check(
        job.project == projectName && job.sourceTensorId == edit.tensorId && job.originalTensorId == originalTensorId && queued.target == .local,
        "the job joined the queue on this device, for the edit and its original, with a server picked in Run on")
      check(job.options == Snapback.Options(), "the one-click action uses the default settings, not the sheet's last (\(job.options))")
      check(!model.canKeepCanvasUnchanged && model.canOpenKeepUnchanged, "while it waits the one-click item is disabled and the sheet can open")
      let twice = try? model.queueKeepUnchanged(edit)
      check(twice == queued.id && model.queue.waiting.count(where: { $0.request?.snapback != nil }) == 1, "a second job of the same is not queued")
      check(!model.queue.uses(modelFile), "the job doesn't count as using its step's model")
      model.setQueuePaused(false)
      let (endedJob, most) = await ended(queued.id)
      guard let endedJob, case .finished(let resultTensorId) = endedJob.status else {
        check(false, "the job finished (\(endedJob.map { "\($0.status)" } ?? "still running"), \(model.errorMessage ?? "no error"))")
        return finish()
      }
      check(most > 0, "the running job showed progress (step \(most) of 1000)")
      check(endedJob.request?.snapback?.record?.restored != nil, "the Recent entry keeps what it put back")
      try? await Task.sleep(for: .milliseconds(200))
      guard let result = history.items.first(where: { !before.contains($0.tensorId) }), result.tensorId == resultTensorId else {
        check(false, "a result was saved (\(model.errorMessage ?? "no error"))")
        return finish()
      }
      check(history.parent(of: result)?.tensorId == edit.tensorId && result.inputTensorId == edit.tensorId, "the result is a new step after the edit")
      check(
        result.sidecar.snapback.map { $0.options == Snapback.Options() && $0.originalTensorId == originalTensorId && $0.restored != nil } == true,
        "the result records its settings and original (\(result.sidecar.snapback.map { "\($0)" } ?? "none"))")
      guard let made = await history.image(tensorId: result.tensorId, in: projectName), let madePixels = Snapback.rgb8(made)?.rgb else {
        check(false, "the result can be read back")
        return finish()
      }
      // Away from the block by more than the blend and the smoothing's reach, the original exactly.
      var away = 0, exact = 0
      for y in 0..<height {
        for x in 0..<width {
          let dx = max(block.x.lowerBound - x, x - block.x.upperBound + 1, 0)
          let dy = max(block.y.lowerBound - y, y - block.y.upperBound + 1, 0)
          guard max(dx, dy) > 100 else { continue }
          away += 1
          let i = (y * width + x) * 3
          if madePixels[i] == originalPixels[i], madePixels[i + 1] == originalPixels[i + 1], madePixels[i + 2] == originalPixels[i + 2] { exact += 1 }
        }
      }
      check(away > 0 && exact == away, "every pixel away from the block is the original's exactly (\(exact) of \(away))")
      let center = ((block.y.lowerBound + 64) * width + block.x.lowerBound + 64) * 3
      let kept = Array(madePixels[center..<center + 3])
      // Match shading moves it a little toward the gradient around it.
      check(zip(kept, blockColor).allSatisfy { abs(Int($0) - Int($1)) <= 16 }, "the block is kept (\(kept))")
      check(await shown(result) && model.image?.width == width, "the canvas shows the result")
      check(
        RunDefaults.store.integer(forKey: KeepUnchangedSheet.thresholdKey) == 40 && KeepUnchangedSheet.remembered == rememberedOptions,
        "the sheet's remembered settings are untouched")

      // From the result: back to the edit; its own settings refused, others queued from the edit.
      check(model.keepUnchangedTarget(for: result)?.source.tensorId == edit.tensorId, "run from the result, it goes back to the edit")
      check(!model.canKeepCanvasUnchanged && model.canOpenKeepUnchanged, "the one-click item is disabled for the result, the sheet isn't")
      check(
        model.keepUnchangedProblem(for: result, options: Snapback.Options())?.localizedDescription == "This image already has these settings.",
        "the result's own settings are refused")
      let other = Snapback.Options(changeThreshold: 30, blur: 4, feather: 30, shadeMatch: false)
      do {
        let again = try await model.keepUnchanged(forAgent: result, options: other) { _, _ in }.item
        check(
          again.inputTensorId == edit.tensorId && again.sidecar.snapback?.options == other && again.sidecar.snapback?.originalTensorId == originalTensorId,
          "other settings from the result run on the edit against the same original")
      } catch {
        check(false, "running the result again with other settings: \(error.localizedDescription)")
      }
      check(await model.originalImage(for: result)?.tensorId == originalTensorId, "Match Colors on the result matches to the same original")

      // On a Match Colors step: the match is kept and compared with its original.
      do {
        let matched = try await model.matchColors(forAgent: edit, options: ColorMatch.Options()) { _, _ in }.item
        let listed = history.item(tensorId: matched.tensorId) ?? matched
        let target = model.keepUnchangedTarget(for: listed)
        check(
          target?.source.tensorId == matched.tensorId && target?.originalTensorId == originalTensorId,
          "on a Match Colors step it compares the match with the match's original")
        let kept = try await model.keepUnchanged(forAgent: listed, options: Snapback.Options()) { _, _ in }.item
        check(
          kept.inputTensorId == matched.tensorId && kept.sidecar.snapback?.originalTensorId == originalTensorId,
          "and saves after the match")
      } catch {
        check(false, "Keep Unchanged Pixels on a Match Colors step: \(error.localizedDescription)")
      }

      // The agent tool.
      let tools = AgentTools(create: model, presets: presets)
      @MainActor func call(_ arguments: [String: Any], tool: String = "keep_unchanged_pixels") async throws -> [String: Any] {
        let result = try await tools.call(tool, arguments: arguments) { _ in }
        if let structured = result["structuredContent"] as? [String: Any] { return structured }
        let text = (result["content"] as? [[String: Any]])?.first?["text"] as? String ?? "{}"
        return (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
      }
      @MainActor func refused(_ arguments: [String: Any], _ hint: String, _ what: String) async {
        do {
          _ = try await call(arguments)
          check(false, "\(what): keep_unchanged_pixels should fail")
        } catch {
          check(error.localizedDescription.contains(hint), "\(what): keep_unchanged_pixels refuses (“\(error.localizedDescription)”)")
        }
      }
      do {
        let answer = try await call(["history_step_id": edit.tensorId, "threshold": 12, "blur": 2, "feather": 24, "shade_match": false])
        let made = (answer["step_id"] as? NSNumber).flatMap { history.item(tensorId: $0.int64Value) }
        check(
          made?.inputTensorId == edit.tensorId && (answer["source_step_id"] as? NSNumber)?.int64Value == edit.tensorId
            && answer["threshold"] as? Int == 12 && answer["feather"] as? Int == 24 && answer["shade_match"] as? Bool == false
            && (answer["restored_fraction"] as? Double).map { $0 > 0.5 && $0 < 1 } == true && answer["summary"] is String
            && answer["shade_shift"] == nil,
          "keep_unchanged_pixels waits and returns the new step, what it compared and put back (\(answer))")
      } catch {
        check(false, "keep_unchanged_pixels on the edit: \(error.localizedDescription)")
      }
      do {
        model.setQueuePaused(true)
        let first = try await call(["history_step_id": edit.tensorId, "threshold": 18, "background": true])
        let second = try await call(["history_step_id": edit.tensorId, "threshold": 18.2, "background": true])
        let id = first["job_id"] as? String
        check(id != nil && id == second["job_id"] as? String, "a second call with the same settings joins the first's job")
        model.setQueuePaused(false)
        let done = try await call(["job_id": id ?? "", "wait_seconds": 60], tool: "get_job")
        check(
          (done["step_id"] as? NSNumber).flatMap { history.item(tensorId: $0.int64Value) }?.sidecar.snapback?.options.changeThreshold == 18,
          "get_job collects the background job")
      } catch {
        model.setQueuePaused(false)
        check(false, "keep_unchanged_pixels in the background: \(error.localizedDescription)")
      }
      await refused(["history_step_id": edit.tensorId, "threshold": 0], "from 1 to 255", "a threshold of 0")
      await refused(["history_step_id": edit.tensorId, "feather": Double.nan], "from 0 to 512", "a feather that isn't a number")
      await refused(["history_step_id": edit.tensorId, "shade_match": "yes"], "true or false", "a shade_match that's no boolean")
      await refused(["history_step_id": video.tensorId], "not videos", "a video")
      await refused(["history_step_id": plain.tensorId], "nothing to compare", "a step with no input")
      await refused(["history_step_id": edit.tensorId, "original_history_step_id": edit.tensorId], "the image being compared", "an original that's the step itself")
      await refused(["history_step_id": result.tensorId], "already has these settings", "the result's own settings")

      // The sheet.
      model.show(edit)
      _ = await shown(edit)
      if let folder = value("--snapshot-dir") {
        for mode in ColorMatchSheet.CompareMode.allCases {
          RunDefaults.set(mode.rawValue, forKey: "keepUnchangedCompareMode")
          model.openKeepUnchanged()
          try? await Task.sleep(for: .seconds(4))
          let url = URL(fileURLWithPath: folder).appendingPathComponent("keep-unchanged-sheet-\(mode.rawValue).png")
          try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
          print("\(AutomationWindows.snapshotSheet(to: url) ? "saved" : "couldn't save") \(url.path)")
          model.keepUnchangedSheetItem = nil
          try? await Task.sleep(for: .seconds(1))
        }
        RunDefaults.set(ColorMatchSheet.CompareMode.sideBySide.rawValue, forKey: "keepUnchangedCompareMode")
        RunDefaults.set(true, forKey: "keepUnchangedShowsChanges")
        model.keepUnchangedSheetItem = history.item(tensorId: result.tensorId) ?? result
        try? await Task.sleep(for: .seconds(4))
        let url = URL(fileURLWithPath: folder).appendingPathComponent("keep-unchanged-sheet-result.png")
        print("\(AutomationWindows.snapshotSheet(to: url) ? "saved" : "couldn't save") \(url.path)")
        model.keepUnchangedSheetItem = nil
        try? await Task.sleep(for: .seconds(1))
      } else {
        model.openKeepUnchanged()
        check(model.keepUnchangedSheetItem?.tensorId == edit.tensorId, "Keep Unchanged Pixels… opens for the canvas image")
        try? await Task.sleep(for: .seconds(2))
        model.keepUnchangedSheetItem = nil
      }
      check(KeepUnchangedSheet.remembered == rememberedOptions, "opening the sheet leaves its remembered settings as they were")

      // Left waiting while another project opens: it saves into its own.
      model.setQueuePaused(true)
      guard let waitingID = try? model.queueKeepUnchanged(edit, options: Snapback.Options(changeThreshold: 22, blur: 8, feather: 60, shadeMatch: true))
      else {
        check(false, "another job of the edit could be queued")
        return finish()
      }
      let otherName = "\(projectName) other"
      await history.open(otherName)
      while !history.isLoaded { try? await Task.sleep(for: .milliseconds(50)) }
      try? await Task.sleep(for: .milliseconds(500))
      let otherBefore = Set(history.items.map(\.tensorId))
      model.setQueuePaused(false)
      let (otherJob, _) = await ended(waitingID)
      guard let otherJob, case .finished(let otherTensorId) = otherJob.status else {
        check(false, "the job left waiting finished after another project opened (\(otherJob.map { "\($0.status)" } ?? "still running"))")
        return finish()
      }
      await history.reload()
      check(history.project.name == otherName && Set(history.items.map(\.tensorId)) == otherBefore, "the open project is untouched")
      if let own = history.project(named: projectName) {
        let tree = await own.read { $0.tree() }
        let saved = tree.step(tensorId: otherTensorId).flatMap { tree.items[$0] }
        check(saved?.inputTensorId == edit.tensorId && saved?.sidecar.snapback?.options.changeThreshold == 22, "it saved into its own project, after the edit")
      } else {
        check(false, "the job's project is still there")
      }
      await history.open(projectName)
      while !history.isLoaded { try? await Task.sleep(for: .milliseconds(50)) }
      finish()
    }
  }
}
#endif
