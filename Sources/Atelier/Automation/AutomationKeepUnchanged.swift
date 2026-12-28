#if os(macOS)
import SwiftUI

extension Automation {
  /// Checks Keep Unchanged Pixels after a generation end to end, with no model run: appends a
  /// gradient original and an edit of it (the original nudged everywhere by less than the
  /// threshold, with a block pasted in) as an Edit step after it, puts the edit on the canvas,
  /// runs the canvas menu's one-click action and prints PASS/FAIL lines: it's unavailable for a
  /// step with no input, one a model that takes no references made with a moodboard image, a video, a depth map, an Edit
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
  ///
  /// Changes erased with the brush: the saved step has the original's pixels exactly under the
  /// strokes and records them, the same strokes again are refused and others aren't, and they're
  /// never remembered for another image. In the open sheet, on that step, its strokes are there;
  /// after another stroke less counts as changed, Undo takes it back and brings back what Clear took; and
  /// switching between Side by Side and Slider keeps the zoom, the tool and the strokes.
  ///
  /// Edits of a moodboard picture alone, by a reference model's name: a 3000 × 2000 picture, whose
  /// full size the project keeps, against an edit of that size and one of 1536 × 1024, with a brush
  /// stroke that puts its exact pixels back; the first picture with weight is the one used; an
  /// edit of another shape is refused naming a size that fits, and a picture with transparent areas is refused; run again it goes back to the edit; Match Colors on
  /// the result finds the picture; the agent tool says what it compared with; an
  /// image smaller than the picture as the model got it is refused by the one-click action, cautioned
  /// about in the sheet and in the agent tool's answer, and still made by both; and a Moodboard entry
  /// brings the picture back at full size.
  ///
  /// On a 2048 × 1280 pair, larger than the sheet's fitted preview, the part in view at 100% is drawn
  /// from the full images, and a stroke puts the original's exact pixels back in it.
  ///
  /// The strokes, the zoom and the tool are set on the sheet's `KeepUnchangedModel`: no gesture,
  /// pointer or key is sent, so the drags, the pinch, the wheel, the divider, Space, double-clicks
  /// and the shortcuts aren't covered.
  ///
  /// `--snapshot-dir DIR` saves the Keep Unchanged Pixels… sheet in each comparison mode
  /// (keep-unchanged-sheet-side.png, keep-unchanged-sheet-slider.png), for the result with its
  /// changed areas marked (keep-unchanged-sheet-result.png, which starts from the result's
  /// settings), and for the step with erased changes, fitted and zoomed in, in each mode
  /// (keep-unchanged-erased-fit-side.png and so on; the large pair's are -large-side.png and
  /// -large-slider.png). The sheet's remembered values and size are set
  /// for the run only (`RunDefaults`).
  ///
  /// `--render-times` also prints how long the sheet's renders take on a 24-megapixel pair (time a
  /// Release build).
  ///
  ///   Atelier --keep-unchanged-check --project NAME [--snapshot-dir DIR] [--render-times] [--quit]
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
        (plain, "a step with no input"), (moodboarded, "a step a model that takes no references made with a moodboard image"), (video, "a video"),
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

      // Changes erased with the brush: a stroke down the block's left side.
      let stroke = CanvasMask.Stroke(
        kind: .brush, points: [CGPoint(x: block.x.lowerBound + 20, y: block.y.lowerBound - 40), CGPoint(x: block.x.lowerBound + 20, y: block.y.upperBound + 40)],
        radius: 24)
      let erased = Snapback.Options(changeThreshold: 15, blur: 8, feather: 60, shadeMatch: true, erased: CanvasMask(strokes: [stroke]))
      var erasedStep: HistoryItem?
      do {
        let step = try await model.keepUnchanged(forAgent: edit, options: erased) { _, _ in }.item
        let listed = history.item(tensorId: step.tensorId) ?? step
        erasedStep = listed
        check(listed.sidecar.snapback?.options == erased, "a step with erased changes records the strokes")
        if let image = await history.image(tensorId: step.tensorId, in: projectName), let pixels = Snapback.rgb8(image)?.rgb {
          let covered = CanvasMask(strokes: [stroke]).coverage(width: width, height: height)
          let under = covered.indices.filter { covered[$0] != 0 }
          let same = under.count { pixels[$0 * 3..<$0 * 3 + 3] == originalPixels[$0 * 3..<$0 * 3 + 3] }
          check(!under.isEmpty && same == under.count, "under the stroke every pixel is the original's exactly (\(same) of \(under.count))")
          let right = (256 * width + block.x.upperBound - 20) * 3
          check(
            zip(pixels[right..<right + 3], blockColor).allSatisfy { abs(Int($0) - Int($1)) <= 16 },
            "the rest of the block is kept (\(Array(pixels[right..<right + 3])))")
        } else {
          check(false, "the step with erased changes can be read back")
        }
        check(
          model.keepUnchangedProblem(for: listed, options: erased) == .sameSettings,
          "the same settings and strokes are refused")
        var others = erased
        others.erased.strokes[0].radius = 30
        check(
          model.keepUnchangedProblem(for: listed, options: others) == nil && model.keepUnchangedProblem(for: listed, options: Snapback.Options()) == nil,
          "other strokes, or none, aren't")
      } catch {
        check(false, "Keep Unchanged Pixels with erased changes: \(error.localizedDescription)")
      }
      KeepUnchangedSheet.remember(erased)
      check(KeepUnchangedSheet.remembered == Snapback.Options(), "erased changes aren't remembered with the settings")
      KeepUnchangedSheet.remember(rememberedOptions)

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

      check(await !model.keepUnchangedMayDrift(edit), "an edit of the canvas is never cautioned about")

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
        // Another opens only once this one has gone.
        try? await Task.sleep(for: .seconds(1))
      }
      if let erasedStep { await checkKeepUnchangedBrush(model, step: erasedStep, folder: value("--snapshot-dir"), check: check) }
      await checkKeepUnchangedPart(model, settings: configuration, folder: value("--snapshot-dir"), check: check)
      await checkKeepUnchangedMoodboard(model, settings: configuration, folder: value("--snapshot-dir"), agent: { try await call($0) }, check: check)
      check(KeepUnchangedSheet.remembered == rememberedOptions, "opening the sheet leaves its remembered settings as they were")
      if args.contains("--render-times") { await timeKeepUnchangedRenders() }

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

  /// The open sheet on `step`, made with one stroke: zooming, erasing, Undo and Clear, and the two
  /// comparisons sharing it all (`KeepUnchangedModel`).
  private static func checkKeepUnchangedBrush(
    _ model: CreateModel, step: HistoryItem, folder: String?, check: (Bool, String) -> Void
  ) async {
    @MainActor func snapshot(_ name: String) {
      guard let folder else { return }
      let url = URL(fileURLWithPath: folder).appendingPathComponent("keep-unchanged-erased-\(name).png")
      print("\(AutomationWindows.snapshotSheet(to: url) ? "saved" : "couldn't save") \(url.path)")
    }
    /// Waits (up to 10 s) for `condition`.
    @MainActor func reached(_ condition: () -> Bool) async -> Bool {
      for _ in 0..<200 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(50))
      }
      return false
    }
    let modeKey = "keepUnchangedCompareMode"
    RunDefaults.set(ColorMatchSheet.CompareMode.sideBySide.rawValue, forKey: modeKey)
    RunDefaults.set(false, forKey: "keepUnchangedShowsChanges")
    KeepUnchangedModel.current = nil
    model.keepUnchangedSheetItem = step
    guard await reached({ KeepUnchangedModel.current?.shown != nil }), let sheet = KeepUnchangedModel.current else {
      return check(false, "the sheet opens on the step with erased changes")
    }
    check(sheet.strokes == step.sidecar.snapback?.options.erased.strokes && sheet.unapplied.isEmpty, "the sheet starts with the step's strokes")
    sheet.tool = .erase
    check(
      await reached { RunDefaults.store.bool(forKey: "keepUnchangedShowsChanges") }, "Erase Changes turns on Show Changed Areas")
    try? await Task.sleep(for: .seconds(1))
    snapshot("fit-side")

    // These images are small enough to be previewed whole, so no part is rendered on its own
    // (`checkKeepUnchangedPart` has one that is).
    sheet.canvas.zoom(to: 3)
    try? await Task.sleep(for: .milliseconds(500))
    check(sheet.window != nil && sheet.canvas.scale == 3, "zoomed in, the sheet knows the part in view (\(sheet.window.map { "\($0)" } ?? "none"))")
    let kept = sheet.shown?.fitted.changed ?? 0
    sheet.erase([CGPoint(x: 400, y: 200), CGPoint(x: 430, y: 240)], radius: 14, width: 768, height: 512)
    check(await reached { sheet.unapplied.isEmpty && sheet.shown?.options.erased.strokes.count == 2 }, "a stroke is drawn into the result")
    check((sheet.shown?.fitted.changed ?? 1) < kept, "less counts as changed after it")
    try? await Task.sleep(for: .milliseconds(500))
    snapshot("zoomed-side")
    let strokes = sheet.strokes
    RunDefaults.set(ColorMatchSheet.CompareMode.slider.rawValue, forKey: modeKey)
    try? await Task.sleep(for: .seconds(1))
    check(
      KeepUnchangedModel.current === sheet && sheet.canvas.scale == 3 && sheet.tool == .erase && sheet.strokes == strokes,
      "switching to Slider keeps the zoom, the tool and the strokes")
    snapshot("zoomed-slider")
    sheet.canvas.zoomToFit()
    try? await Task.sleep(for: .seconds(1))
    snapshot("fit-slider")
    sheet.clear()
    check(await reached { sheet.shown?.options.erased.strokes.isEmpty == true }, "Clear brings every change back")
    sheet.undo()
    check(sheet.strokes == strokes, "Undo brings back what Clear took")
    sheet.undo()
    check(sheet.strokes.count == 1 && !sheet.canUndo, "and then takes back the stroke")
    model.keepUnchangedSheetItem = nil
    RunDefaults.set(ColorMatchSheet.CompareMode.sideBySide.rawValue, forKey: modeKey)
    RunDefaults.set(false, forKey: "keepUnchangedShowsChanges")
    try? await Task.sleep(for: .seconds(1))
  }

  /// The sheet zoomed in on an image larger than its fitted preview: the part in view drawn from
  /// the full-size images, before and after a stroke, in both comparisons.
  private static func checkKeepUnchangedPart(
    _ model: CreateModel, settings: PipelineConfiguration, folder: String?, check: (Bool, String) -> Void
  ) async {
    let width = 2048, height = 1280
    let block = (x: 800..<1248, y: 400..<880)
    let blockColor: [UInt8] = [40, 190, 90]
    var originalPixels = [UInt8](repeating: 0, count: width * height * 3), editPixels = originalPixels
    for y in 0..<height {
      for x in 0..<width {
        let i = (y * width + x) * 3
        let inBlock = block.x.contains(x) && block.y.contains(y)
        for c in 0..<3 {
          let value = UInt8(40 + x * 100 / width + y * 60 / height + (x + 3 * y) % 7 + c * 10)
          originalPixels[i + c] = value
          editPixels[i + c] = inBlock ? blockColor[c] : value + 4
        }
      }
    }
    guard let original = Snapback.cgImage(rgb: originalPixels, width: width, height: height),
          let edited = Snapback.cgImage(rgb: editPixels, width: width, height: height), let tensor = ImageTensor.tensor(from: edited)
    else { return check(false, "the large pair could be made") }
    var configuration = settings
    configuration.width = width
    configuration.height = height
    var request = GenerationEngine.Request(
      model: "keep-unchanged-check.ckpt", prompt: "keep unchanged check: a large block", negativePrompt: "", seed: 3, configuration: configuration)
    request.canvas = original
    request.canvasIsImported = true
    let step: HistoryItem
    do {
      let saved = try await model.history.save(GenerationEngine.Output(frames: [tensor]), request: request, startedAt: Date(), finishedAt: Date())
      await model.history.reload()
      step = model.history.item(tensorId: saved.tensorId) ?? saved
    } catch {
      return check(false, "saving the large pair: \(error.localizedDescription)")
    }
    /// Waits (up to 20 s) for `condition`.
    @MainActor func reached(_ condition: () -> Bool) async -> Bool {
      for _ in 0..<400 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(50))
      }
      return false
    }
    @MainActor func snapshot(_ name: String) {
      guard let folder else { return }
      let url = URL(fileURLWithPath: folder).appendingPathComponent("keep-unchanged-erased-large-\(name).png")
      print("\(AutomationWindows.snapshotSheet(to: url) ? "saved" : "couldn't save") \(url.path)")
    }
    let modeKey = "keepUnchangedCompareMode"
    RunDefaults.set(ColorMatchSheet.CompareMode.sideBySide.rawValue, forKey: modeKey)
    RunDefaults.set(false, forKey: "keepUnchangedShowsChanges")
    KeepUnchangedModel.current = nil
    model.keepUnchangedSheetItem = step
    guard await reached({ KeepUnchangedModel.current?.shown != nil }), let sheet = KeepUnchangedModel.current else {
      return check(false, "the sheet opens on the large pair")
    }
    let stroke = [CGPoint(x: 1000, y: 610), CGPoint(x: 1060, y: 660)]
    let covered = CanvasMask(strokes: [.init(kind: .brush, points: stroke, radius: 40)]).coverage(width: width, height: height)
    /// Of the stroke's pixels in the part in view: how many there are, and how many are the
    /// original's exactly. Nil unless the part is drawn pixel for pixel.
    @MainActor func restored() -> (covered: Int, same: Int)? {
      guard let part = sheet.shown?.part, part.window == sheet.window, part.window.scale == 1, let pixels = Snapback.rgb8(part.image)?.rgb
      else { return nil }
      let left = Int(part.rect.minX), top = Int(part.rect.minY)
      var count = 0, same = 0
      for y in 0..<part.image.height {
        for x in 0..<part.image.width where covered[(top + y) * width + left + x] != 0 {
          count += 1
          let i = (y * part.image.width + x) * 3, o = ((top + y) * width + left + x) * 3
          if pixels[i..<i + 3] == originalPixels[o..<o + 3] { same += 1 }
        }
      }
      return (count, same)
    }

    sheet.canvas.zoom(to: 1)
    check(
      await reached { sheet.window != nil && sheet.shown?.part?.window == sheet.window && sheet.editPart?.window == sheet.window },
      "zoomed to 100%, the part in view is drawn from the full images (\(sheet.shown?.part.map { "\($0.rect)" } ?? "none"))")
    let before = restored()
    check(before.map { $0.covered > 0 && $0.same == 0 } == true, "before a stroke the change is there (\(before.map { "\($0)" } ?? "no part"))")
    sheet.tool = .erase
    sheet.erase(stroke, radius: 40, width: width, height: height)
    check(await reached { sheet.unapplied.isEmpty && sheet.shown?.options.erased.strokes.count == 1 }, "the stroke is drawn into the part in view")
    let after = restored()
    check(
      after.map { $0.covered > 0 && $0.covered == before?.covered && $0.same == $0.covered } == true,
      "under it the part in view is the original's exactly (\(after.map { "\($0.same) of \($0.covered)" } ?? "no part"))")
    try? await Task.sleep(for: .milliseconds(500))
    snapshot("side")
    let sideWindow = sheet.window
    RunDefaults.set(ColorMatchSheet.CompareMode.slider.rawValue, forKey: modeKey)
    check(
      await reached { sheet.window != sideWindow && sheet.shown?.part?.window == sheet.window }, "Slider draws the part it has in view")
    let slider = restored()
    check(slider.map { $0.covered > 0 && $0.same == $0.covered } == true, "with the original under the stroke there too")
    try? await Task.sleep(for: .milliseconds(500))
    snapshot("slider")
    model.keepUnchangedSheetItem = nil
    RunDefaults.set(ColorMatchSheet.CompareMode.sideBySide.rawValue, forKey: modeKey)
    RunDefaults.set(false, forKey: "keepUnchangedShowsChanges")
    try? await Task.sleep(for: .seconds(1))
  }

  /// Edits of a moodboard picture with nothing on the canvas, saved as a reference model's: no
  /// model runs, only its name says what it edits.
  private static func checkKeepUnchangedMoodboard(
    _ model: CreateModel, settings: PipelineConfiguration, folder: String?,
    agent: ([String: Any]) async throws -> [String: Any], check: (Bool, String) -> Void
  ) async {
    let history = model.history
    let projectName = history.project.name
    let width = 3000, height = 2000
    // Stripes a pixel wide, which any resampling would blur.
    var pixels = [UInt8](repeating: 0, count: width * height * 3)
    for y in 0..<height {
      for x in 0..<width {
        let i = (y * width + x) * 3
        for c in 0..<3 { pixels[i + c] = UInt8(60 + x * 80 / width + y * 40 / height + (x + y) % 2 * 30 + c * 10) }
      }
    }
    guard let picture = Snapback.cgImage(rgb: pixels, width: width, height: height),
          let decoy = Snapback.cgImage(rgb: [UInt8](repeating: 128, count: 1536 * 1024 * 3), width: 1536, height: 1024)
    else { return check(false, "the moodboard pictures could be made") }
    let item = Moodboard.item(picture)
    guard let full = await item.full?.stored() else { return check(false, "the moodboard keeps the picture at full size") }
    check(item.image.width == 1536 && full.record.width == width, "the model's copy is 1536 wide, the kept one \(full.record.width)")

    /// Saves an edit of `reference` with a block in it, made from `moodboard` alone.
    @MainActor func edit(_ reference: CGImage, moodboard: [GenerationEngine.Reference]) async throws -> HistoryItem {
      let width = reference.width, height = reference.height
      guard var made = Snapback.rgb8(reference)?.rgb else { throw Snapback.Failure.unreadable }
      for y in 0..<height {
        for x in 0..<width {
          let inBlock = (width / 3..<width / 2).contains(x) && (height / 3..<height / 2).contains(y)
          for c in 0..<3 { made[(y * width + x) * 3 + c] = inBlock ? [40, 220, 90][c] : made[(y * width + x) * 3 + c] + 4 }
        }
      }
      guard let image = Snapback.cgImage(rgb: made, width: width, height: height), let tensor = ImageTensor.tensor(from: image)
      else { throw Snapback.Failure.unreadable }
      var configuration = settings
      configuration.width = width
      configuration.height = height
      configuration.strength = 1
      var request = GenerationEngine.Request(
        model: "flux_2_klein_4b_q8p.ckpt", prompt: "keep unchanged check: a moodboard edit", negativePrompt: "", seed: 4, configuration: configuration)
      request.moodboard = moodboard
      let saved = try await history.save(GenerationEngine.Output(frames: [tensor]), request: request, startedAt: Date(), finishedAt: Date())
      await history.reload()
      return history.item(tensorId: saved.tensorId) ?? saved
    }
    /// How many of the pixels `covered` marks are `original`'s exactly in step `item`, of how many.
    @MainActor func same(_ item: HistoryItem, as original: [UInt8], where covered: (Int, Int) -> Bool) async -> (same: Int, of: Int) {
      guard let image = await history.image(tensorId: item.tensorId, in: projectName), let made = Snapback.rgb8(image)?.rgb, made.count == original.count
      else { return (0, 0) }
      var same = 0, count = 0
      for y in 0..<image.height {
        for x in 0..<image.width where covered(x, y) {
          count += 1
          let i = (y * image.width + x) * 3
          if made[i] == original[i], made[i + 1] == original[i + 1], made[i + 2] == original[i + 2] { same += 1 }
        }
      }
      return (same, count)
    }
    /// Waits (up to 60 s) for `condition`.
    @MainActor func reached(_ condition: () -> Bool) async -> Bool {
      for _ in 0..<600 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(100))
      }
      return false
    }
    let moodboard = [
      GenerationEngine.Reference(image: decoy, weight: 0), GenerationEngine.Reference(image: item.image, weight: 1, full: item.full),
      GenerationEngine.Reference(image: decoy, weight: 1),
    ]
    do {
      for (w, h) in [(width, height), (1536, 1024)] {
        let what = "a \(w)×\(h) edit of a moodboard picture"
        let reference = try await Snapback.reference(picture, width: w, height: h)
        guard let expected = Snapback.rgb8(reference)?.rgb else { return check(false, "the reference can be read") }
        let step = try await edit(reference, moodboard: moodboard)
        check(
          step.inputTensorId == nil && model.keepUnchangedTarget(for: step).map { $0.originalTensorId == nil } == true
            && model.keepUnchangedJob(for: step) != nil,
          "available for \(what)")
        // Down through the block's left part.
        let stroke = CanvasMask.Stroke(
          kind: .brush, points: [CGPoint(x: w * 2 / 5, y: h / 4), CGPoint(x: w * 2 / 5, y: h * 3 / 5)], radius: Double(w) / 40)
        let options = Snapback.Options(changeThreshold: 15, blur: 8, feather: 60, shadeMatch: true, erased: CanvasMask(strokes: [stroke]))
        let result = try await model.keepUnchanged(forAgent: step, options: options) { _, _ in }.item
        let covered = CanvasMask(strokes: [stroke]).coverage(width: w, height: h)
        let under = await same(result, as: expected) { x, y in covered[y * w + x] != 0 }
        check(under.of > 0 && under.same == under.of, "\(what): under the brush, the picture's pixels exactly (\(under.same) of \(under.of))")
        let away = await same(result, as: expected) { x, y in x < w / 3 - 100 || x > w / 2 + 100 || y < h / 4 - 100 || y > h * 3 / 5 + 100 }
        check(away.of > 0 && away.same == away.of, "\(what): away from the block, the picture's pixels exactly (\(away.same) of \(away.of))")
        let listed = history.item(tensorId: result.tensorId) ?? result
        check(
          listed.inputTensorId == step.tensorId && listed.sidecar.snapback.map { $0.originalTensorId == nil } == true,
          "\(what): the result is after the edit and records the moodboard picture as its original")
        check(
          model.keepUnchangedTarget(for: listed)?.source.tensorId == step.tensorId
            && model.keepUnchangedProblem(for: listed, options: options) == .sameSettings,
          "\(what): run from the result it goes back to the edit, and refuses its settings")
        let again = try await model.keepUnchanged(forAgent: listed, options: Snapback.Options()) { _, _ in }.item
        check(again.inputTensorId == step.tensorId, "\(what): other settings run on the edit")
        let matchOriginal = await model.originalImage(for: listed)
        check(matchOriginal != nil, "\(what): Match Colors on the result finds the picture")
        let answer = try await agent(["history_step_id": step.tensorId, "threshold": 20])
        check(answer["original"] as? String == "moodboard" && answer["original_step_id"] == nil, "\(what): keep_unchanged_pixels says what it compared with")
        check(answer["note"] == nil, "\(what): with no caution")
        model.show(step)
        let waited = await reached { model.imageItem?.tensorId == step.tensorId && model.image != nil && !model.isLoadingCanvasImage }
        let count = history.items.count
        // A double click.
        model.keepCanvasUnchanged()
        model.keepCanvasUnchanged()
        let saved = await reached { history.items.count > count && !model.isBusy }
        try? await Task.sleep(for: .milliseconds(500))
        let settled = await reached { !model.isBusy && model.queue.waiting.isEmpty }
        check(
          waited && saved && settled && history.items.count == count + 1,
          "\(what): the one-click action, clicked twice, makes one result (\(history.items.count - count); \(model.errorMessage ?? "no error"))")
      }

      let small = try await edit(Snapback.reference(picture, width: 1152, height: 768), moodboard: moodboard)
      model.show(small)
      let waited = await reached { model.imageItem?.tensorId == small.tensorId && model.image != nil && !model.isLoadingCanvasImage }
      model.errorMessage = nil
      let count = history.items.count
      model.keepCanvasUnchanged()
      let answered = await reached { model.errorMessage != nil }
      check(
        waited && answered && model.errorMessage == Snapback.Failure.mayDrift.localizedDescription
          && model.queue.waiting.isEmpty && !model.isBusy && history.items.count == count,
        "a smaller image is refused by the one-click action: “\(model.errorMessage ?? "no error")”")
      model.errorMessage = nil
      if case .success(let preview) = await model.keepUnchangedPreview(for: small) {
        check(preview.mayDrift && model.keepUnchangedProblem(for: small, options: Snapback.Options()) == nil, "the sheet takes it, with a caution")
      } else {
        check(false, "the sheet takes a smaller image")
      }
      if let folder {
        model.keepUnchangedSheetItem = small
        try? await Task.sleep(for: .seconds(4))
        let url = URL(fileURLWithPath: folder).appendingPathComponent("keep-unchanged-sheet-smaller.png")
        print("\(AutomationWindows.snapshotSheet(to: url) ? "saved" : "couldn't save") \(url.path)")
        model.keepUnchangedSheetItem = nil
        try? await Task.sleep(for: .seconds(1))
      }
      let answer = try await agent(["history_step_id": small.tensorId])
      check(answer["note"] as? String == Snapback.driftNote && answer["step_id"] != nil, "keep_unchanged_pixels makes it, with a caution: “\(answer["note"] ?? "none")”")

      guard let stretched = Snapback.cgImage(
        rgb: Resample.resizeRGB8(pixels, width: width, height: height, toWidth: 1280, height: 832), width: 1280, height: 832)
      else { return check(false, "a stretched picture could be made") }
      let wide = try await edit(stretched, moodboard: moodboard)
      let expected = "The moodboard picture is 3000×2000 and this image 1280×832, so they don't line up. A size of 1536×1024 would."
      if case .failure(let failure) = await model.keepUnchangedPreview(for: wide) {
        check(failure.localizedDescription == expected, "an edit of another shape is refused naming a size: “\(failure.localizedDescription)”")
      } else {
        check(false, "an edit of another shape is refused")
      }
      if let context = CGContext(
        data: nil, width: 512, height: 512, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
      {
        context.setFillColor(CGColor(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 512, height: 256))
        if let clear = context.makeImage(), let plain = Snapback.cgImage(rgb: [UInt8](repeating: 128, count: 512 * 512 * 3), width: 512, height: 512) {
          let step = try await edit(plain, moodboard: [GenerationEngine.Reference(image: clear, weight: 1, full: FullPicture(clear))])
          if case .failure(let failure) = await model.keepUnchangedPreview(for: step) {
            check(failure == .transparentReference, "a picture with transparent areas is refused: “\(failure.localizedDescription)”")
          } else {
            check(false, "a picture with transparent areas is refused")
          }
        }
      }
    } catch {
      check(false, "Keep Unchanged Pixels on a moodboard edit: \(error.localizedDescription)")
    }

    // The board, recorded in History and brought back from there.
    model.moodboard.removeAll()
    model.moodboard.add(picture)
    await model.flushEntries()
    await history.fullPicturesLanded()
    await history.reload()
    guard let entry = history.currentItem, entry.entryReason == .moodboard else {
      return check(false, "the moodboard is recorded as an entry")
    }
    model.moodboard.replace(withItems: [])
    model.restore(entry: entry)
    for _ in 0..<100 where model.moodboard.items.isEmpty { try? await Task.sleep(for: .milliseconds(100)) }
    let back = await model.moodboard.items.first?.full?.stored()
    check(back?.record == full.record && back?.png == full.png, "a Moodboard entry brings the picture back at full size")

    // A copy finished after its project was renamed and another opened.
    let (gate, open) = AsyncStream.makeStream(of: Void.self)
    let making = FullPicture(nil) {
      for await _ in gate {}
      return full
    }
    model.moodboard.removeAll()
    model.moodboard.add(item.image, full: making)
    await model.flushEntries()
    let late = history.currentItem
    let renamed = "\(projectName) renamed"
    do {
      _ = try await history.renameCurrent(to: renamed)
      await history.open("\(projectName) other")
      open.finish()
      await history.fullPicturesLanded()
      await history.open(renamed)
      await history.reload()
      var kept: [FullPicture.Record] = []
      if let late { kept = await history.moodboard(of: late).map { Array($0.fullPictures.values) } ?? [] }
      check(kept == [full.record], "a copy finished after its project was renamed and closed goes in the entry it's for")
      _ = try await history.renameCurrent(to: projectName)
    } catch {
      open.finish()
      check(false, "the project could be renamed and back: \(error.localizedDescription)")
    }
    model.moodboard.removeAll()
    await model.flushEntries()
  }

  /// Prints how long the sheet's renders take on a 6000 × 4000 edit with one large change and a
  /// stroke through it: the best and the median of five.
  @concurrent private static func timeKeepUnchangedRenders() async {
    let width = 6000, height = 4000
    var original = [UInt8](repeating: 0, count: width * height * 3), edited = original
    for y in 0..<height {
      for x in 0..<width {
        let i = (y * width + x) * 3
        let changed = (2000..<3500).contains(x) && (1200..<2600).contains(y)
        for c in 0..<3 {
          let value = UInt8(30 + x * 100 / width + y * 60 / height + (x &* 31 ^ y &* 17) % 8 + c * 10)
          original[i + c] = value
          edited[i + c] = changed ? UInt8(200 - c * 60) : value + 4
        }
      }
    }
    guard let editedImage = Snapback.cgImage(rgb: edited, width: width, height: height),
          let originalImage = Snapback.cgImage(rgb: original, width: width, height: height),
          let preview = try? await Snapback.Preview.make(edited: editedImage, original: originalImage)
    else { return print("render times: the images couldn't be made") }
    let plain = Snapback.Options()
    var erased = plain
    erased.erased = CanvasMask(strokes: [.init(kind: .brush, points: [CGPoint(x: 1900, y: 1500), CGPoint(x: 3000, y: 2000)], radius: 150)])
    func time(_ name: String, _ work: () async throws -> Bool) async {
      var times: [Double] = []
      for _ in 0..<5 {
        let start = ContinuousClock.now
        guard (try? await work()) == true else { return print("render times: \(name) failed") }
        times.append(start.duration(to: .now) / .milliseconds(1))
      }
      times.sort()
      print(String(format: "render times: %@ best %.0f ms, median %.0f ms", name, times[0], times[2]))
    }
    await time("fitted \(preview.width)×\(preview.height)") { try await preview.rendering(plain) != nil }
    await time("fitted with a stroke") { try await preview.rendering(erased) != nil }
    let shift = (try? await preview.rendering(erased))??.shift
    // What a pane of 480 × 420 points (Side by Side) or 968 × 420 (Slider) shows on a 2× display.
    for (name, size) in [("Side by Side", CGSize(width: 480, height: 420)), ("Slider", CGSize(width: 968, height: 420))] {
      for zoom in [0.25, 0.5, 1] {
        let viewport = EditViewport(imageWidth: width, imageHeight: height, viewSize: size, displayScale: 2, scale: zoom)
        guard let window = viewport.window else { continue }
        await time("\(name) at \(Int(zoom * 100))% (\(window.outputWidth)×\(window.outputHeight))") {
          try await preview.renderingWindow(window, options: erased, shift: shift) != nil
        }
      }
    }
  }
}
#endif
