#if os(macOS)
import AVFoundation
import SwiftUI
import VideoToolbox

extension Automation {
  /// Upscales a clip already in the project (the one with the fewest frames, then the smallest,
  /// or `--clip STEP_TENSOR_ID`) and prints how long it took and what came out. With
  /// `--export DIR`, writes the result as an MP4 there.
  ///
  ///   Atelier --upscale-check --project NAME [--method flashVSR|recaVSR|kandinskyVSR|h3|seedVR2|system] [--scale 2|2.25|4|max]
  ///           [--variant turbo|base] [--weights full|eightBit] [--clip ID] [--frames N] [--export DIR]
  ///           [--kandinsky-vsr-folder DIR] [--input-clip FILE [--start N] [--source-size WxH]] [--recheck-sizes]
  ///           [--export-clip ID|latest] [--image] [--upscaler FILE] [--seedvr FILE] [--limit-pixels N]
  ///           [--kandinsky full|eightBit --kandinsky-folder DIR [--creativity N]] [--input-image FILE]
  ///           [--image-sheet-shots DIR --input-image FILE [--kandinsky-folder DIR]] [--upscale-sheet-shots DIR] [--quit]
  ///
  /// `--method seedVR2` upscales a clip with `--seedvr FILE`, a SeedVR2 model in the models folder
  /// (without it, the first there); for an image, `--seedvr FILE` runs that model on it.
  ///
  /// `--kandinsky` upscales the image with Kandinsky ImageSR (`--scale 1|2|4`), reading its files
  /// from DIR instead of the models folder: a folder laid out as the model page publishes it, or
  /// one `--kandinsky-image-check --make-8bit` wrote for 8-bit. It's only read, and the models
  /// folders are refused. A project named `kis-…` is a scratch one: it's deleted when the check
  /// ends.
  ///
  /// `--kandinsky-states DIR` (a temporary folder, emptied first) lays out Kandinsky ImageSR's
  /// files in DIR in each state the Upscale Image sheet tells apart (sparse files of their exact
  /// sizes, a stub 8-bit copy, a stopped copy's `.part`), and checks what the sheet then shows
  /// for both weights: the picker's name and the main button's title, as the sheet computes them
  /// from the downloader:
  ///
  ///   Atelier --upscale-check --kandinsky-states DIR [--quit]
  ///
  /// `--kandinsky-vsr-folder DIR` reads Kandinsky VSR's files from DIR instead of the models
  /// folder (as `--kandinsky-folder` does Kandinsky ImageSR's): a folder laid out as the model page
  /// publishes it, or one `--kandinsky-video-check --make-8bit` wrote, only read; the models
  /// folders are refused. `--input-clip FILE` first puts `--frames` frames of FILE (from `--start`,
  /// at `--source-size` when given) into the project as a clip of its own, and upscales that: the
  /// project must be a scratch one, named `kvsr-…` or `h3-upscale-…`, which is deleted when the check
  /// ends.
  /// `--recheck-sizes` then checks that the result's exact size goes on (it's off the 64-pixel grid
  /// at ×2.25): History records it, a Fast upscale of it starts from it, and a timeline starting
  /// with it takes it and exports at it.
  ///
  /// `--kandinsky-vsr-states DIR` does for Kandinsky VSR what `--kandinsky-states` does for
  /// ImageSR: lays out its files in each state the video upscale controls tell apart and checks
  /// the Download and Make 8-bit Copy titles, whether each is enabled, and the problem shown, for
  /// both weights:
  ///
  ///   Atelier --upscale-check --kandinsky-vsr-states DIR [--quit]
  ///
  /// H3's flags are at the top of `AutomationH3Upscale.swift`. `--cancel-at PERCENT` stops the
  /// upscale once it's that far along, and checks how soon it ends and that it saved nothing.
  /// `--rename-at PERCENT` and `--delete-source-at PERCENT` rename the project (a scratch one, to
  /// `NAME-renamed`) and delete the source clip once it's that far along: the result is to be saved
  /// in the renamed project, whole and with the clip's sound.
  /// `--frame-pngs DIR` writes the middle frame of the source and of the result there, at full size
  /// as the project holds them.
  static func upscaleCheck(_ model: CreateModel) {
    let args = CommandLine.arguments
    func value(_ name: String) -> String? {
      guard let index = args.firstIndex(of: name), index + 1 < args.count else { return nil }
      return args[index + 1]
    }
    Task { @MainActor in
      let started = Date()
      func log(_ message: String) {
        print(String(format: "[%7.2fs] ", Date().timeIntervalSince(started)) + message)
        fflush(stdout)
      }
      @MainActor func finish() {
        if args.contains("--quit") { AppLifecycle.quit() }
      }
      /// Finishes, first deleting the scratch project: the one `--project` names, when that's a
      /// scratch name (`isScratchProject`, so a mistyped `--project` can't take a real one).
      @MainActor func finishRemovingScratch() async {
        if let name = value("--project") {
          let open = model.history.project.name
          if open.hasPrefix(name) { await removeScratchProject(open, model: model, log: log) }
          if open != name { await removeScratchProject(name, model: model, log: log) }
        }
        finish()
      }
      // Needs no models or project: the files are laid out in the folder named.
      if let folder = value("--kandinsky-states") {
        requireScratch([folder], for: "--upscale-check --kandinsky-states")
        let failed = kandinskySheetStates(in: URL(fileURLWithPath: folder, isDirectory: true), log: log)
        log(failed ? "FAIL --upscale-check --kandinsky-states" : "PASS --upscale-check --kandinsky-states")
        return finish()
      }
      if let folder = value("--kandinsky-vsr-states") {
        requireScratch([folder], for: "--upscale-check --kandinsky-vsr-states")
        let failed = kandinskyVSRStates(in: URL(fileURLWithPath: folder, isDirectory: true), log: log)
        log(failed ? "FAIL --upscale-check --kandinsky-vsr-states" : "PASS --upscale-check --kandinsky-vsr-states")
        return finish()
      }
      while !model.history.isLoaded || model.models.isEmpty || model.isBusy {
        try? await Task.sleep(for: .milliseconds(100))
      }
      // Kandinsky ImageSR's files from a folder named on the command line, never a models folder.
      if let folder = value("--kandinsky-folder") {
        let path = URL(fileURLWithPath: folder).standardizedFileURL.path
        let modelFolders = ([model.modelsDirectory] + model.additionalModelsDirectories).map {
          URL(fileURLWithPath: $0).standardizedFileURL.path
        }
        guard !modelFolders.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) else {
          log("FAIL --kandinsky-folder \(folder) is in a models folder; pass a copy or a scratch folder")
          return finish()
        }
        KandinskyImageSRFiles.folderForChecks = URL(fileURLWithPath: path, isDirectory: true)
        KandinskyImageSRDownload.shared.refresh()
      } else if value("--kandinsky") != nil {
        log("FAIL --kandinsky needs --kandinsky-folder DIR (the files are never read from the models folder here)")
        return finish()
      }
      // Kandinsky VSR's likewise.
      if let folder = value("--kandinsky-vsr-folder") {
        guard let url = kandinskyVSRFolder(folder, model: model, log: log) else { return finish() }
        KandinskyVSRFiles.folderForChecks = url
        KandinskyVSRDownload.shared.refresh()
      } else if value("--method") == ClipUpscale.Method.kandinskyVSR.rawValue {
        log("FAIL --method kandinskyVSR needs --kandinsky-vsr-folder DIR (the files are never read from the models folder here)")
        return finish()
      }
      if value("--method") == ClipUpscale.Method.h3.rawValue || args.contains("--h3-download") || value("--h3-upscaler-folder") != nil {
        guard await prepareH3Upscaler(model, value: value, log: log) else { return finish() }
        if args.contains("--h3-download") {
          await h3DownloadCheck(stopsOnce: args.contains("--stop-once"), log: log)
          return await finishRemovingScratch()
        }
      }
      // A large project can still be reading in.
      for _ in 0..<300 where model.history.items.isEmpty {
        try? await Task.sleep(for: .milliseconds(100))
      }
      // `--input-clip FILE`: a clip of the file's frames, saved into the scratch project.
      var inputClip: HistoryItem?
      if let input = value("--input-clip") {
        guard isScratchProject(model.history.project.name) else {
          log("FAIL --input-clip writes a clip into the project: name a scratch one kvsr-… or h3-upscale-… with --project")
          return finish()
        }
        let count = value("--frames").flatMap(Int.init) ?? 33
        let start = value("--start").flatMap(Int.init) ?? 0
        let size = value("--source-size").map { $0.split(separator: "x").compactMap { Int($0) } }
        do {
          let item = try await saveInputClip(input, model: model, start: start, count: count, size: size, withSound: value("--method") == ClipUpscale.Method.h3.rawValue)
          inputClip = item
          log("clip \(item.tensorId): \(item.clip?.frames.count ?? 0) frames of \(input) from \(start) at \(item.sidecar.width)x\(item.sidecar.height)")
        } catch {
          log("FAIL --input-clip: \(error.localizedDescription)")
          return await finishRemovingScratch()
        }
      }
      // `--image`: the smallest image instead, with `--method`, `--upscaler FILE` or the first
      // model installed.
      // `--image-sheet-shots DIR --input-image FILE`: the Upscale Image sheet with each kind of
      // upscaler selected, as PNGs.
      if let directory = value("--image-sheet-shots"), let input = value("--input-image"),
         let image = ImageLoader.image(at: URL(fileURLWithPath: input))
      {
        model.setCanvasImage(image, metadata: nil)
        let defaults = RunDefaults.store
        let tags = (ImageUpscale.installed.first.map { ["model:\($0.file)"] } ?? [])
          + ["flashVSR:turbo", "flashVSR:base", "system", "kandinsky:full", "kandinsky:eightBit"]
          + ImageUpscale.seedVR2Models(in: model.modelFiles).prefix(1).map { "seedVR2:\($0.file)" }
        model.upscalingCanvasImage = true
        // Then Kandinsky at 1×, and another upscaler chosen while 1× is stored (it shows 4×).
        let shots = tags.map { ($0, 4) } + [("kandinsky:full", 1), ("system", 1)]
        for (tag, scale) in shots {
          defaults.set(tag, forKey: "imageUpscaler")
          defaults.set(scale, forKey: "imageUpscaleScale")
          try? await Task.sleep(for: .seconds(1.5))
          let name = tag.prefix { $0 != "." }.replacingOccurrences(of: ":", with: "-") + (scale == 1 ? "-1x" : "")
          let url = URL(fileURLWithPath: directory).appending(path: "sheet-\(image.width)-\(name).png")
          // Off screen only when there's no window to present the sheet from; with one, a sheet
          // that doesn't show fails.
          let shot = AutomationWindows.windowFrame != nil
            ? AutomationWindows.snapshotSheet(to: url)
            : AutomationWindows.snapshot(
              ImageUpscaleSheet(width: image.width, height: image.height).environment(model),
              size: CGSize(width: 460, height: 310), to: url)
          log("\(shot ? "PASS" : "FAIL") \(url.path)")
        }
        model.upscalingCanvasImage = false
        return await finishRemovingScratch()
      }
      // `--upscale-sheet-shots DIR [--clip ID]`: Upscale Video and Export Video with each method
      // chosen, for the clip (or the project's shortest), as PNGs.
      if let directory = value("--upscale-sheet-shots") {
        let clips = model.history.items.filter { $0.isVideo && $0.clip != nil }
        guard
          let item = value("--clip").flatMap(Int64.init).flatMap({ id in clips.first { $0.tensorId == id } })
            ?? inputClip ?? clips.min(by: { $0.clip!.frames.count < $1.clip!.frames.count })
        else {
          log("FAIL no clip in \(model.history.project.name)")
          return finish()
        }
        let defaults = RunDefaults.store
        // Each method at 2× (both weights for those that have them), then Kandinsky VSR at 2.25×
        // and the others' Max.
        let shots: [(ClipUpscale.Method, ReCaVSRFiles.Weights?, Double)] =
          ClipUpscale.Method.allCases.flatMap { method -> [(ClipUpscale.Method, ReCaVSRFiles.Weights?, Double)] in
            method == .recaVSR || method == .kandinskyVSR
              ? ReCaVSRFiles.Weights.allCases.map { (method, $0, 2) } : [(method, nil, 2)]
          } + [(.kandinskyVSR, .full, ClipUpscale.twoAndAQuarter)]
          + ClipUpscale.Method.allCases.filter(ClipUpscale.maxMethods.contains).map { ($0, nil, ClipUpscale.maxFactor) }
        for (method, weight, scale) in shots {
          defaults.set(method.rawValue, forKey: "upscaleMethod")
          defaults.set(method.rawValue, forKey: "exportUpscale")
          defaults.set(scale, forKey: "upscaleScale")
          defaults.set(scale, forKey: "exportUpscaleScale")
          do {
            defaults.set((weight ?? .full).rawValue, forKey: "upscaleReCaVSRWeights")
            try? await Task.sleep(for: .milliseconds(300))
            let suffix = (weight.map { "-\($0.rawValue)" } ?? "") + (scale == 2 ? "" : "-\(ClipUpscale.fileLabel(scale))")
            let upscaleURL = URL(fileURLWithPath: directory).appending(path: "upscale-\(method.rawValue)\(suffix).png")
            let shot = AutomationWindows.snapshot(
              UpscaleSheet(item: item).environment(model), size: CGSize(width: 500, height: 610), to: upscaleURL)
            log("\(shot ? "PASS" : "FAIL") \(upscaleURL.path)")
            let exportURL = URL(fileURLWithPath: directory).appending(path: "export-\(method.rawValue)\(suffix).png")
            let exportShot = AutomationWindows.snapshot(
              VideoExportSheet(
                width: item.sidecar.width, height: item.sidecar.height, frameCount: item.clip?.frames.count ?? 0
              ) { _ in }.environment(model),
              size: CGSize(width: 500, height: 670), to: exportURL)
            log("\(exportShot ? "PASS" : "FAIL") \(exportURL.path)")
          }
        }
        return await finishRemovingScratch()
      }
      if args.contains("--image") {
        ImageUpscale.pixelLimitForChecks = value("--limit-pixels").flatMap(Int.init)
        // `--input-image FILE`: that file, as an imported image on the canvas.
        let images = model.history.items.filter { !$0.isVideo }
        let source = value("--input-image") == nil
          ? images.min(by: { $0.sidecar.width * $0.sidecar.height < $1.sidecar.width * $1.sidecar.height })
          : nil
        var picked: CGImage?
        if let input = value("--input-image") {
          picked = ImageLoader.image(at: URL(fileURLWithPath: input))
        } else if let source {
          picked = await model.history.image(tensorId: source.tensorId, in: model.history.project.name)
        }
        let kandinsky: ImageUpscale.Upscaler? = value("--kandinsky").flatMap(UpscaleWeights.init(rawValue:)).map { .kandinsky($0) }
        let seedVR2: ImageUpscale.Upscaler? = value("--seedvr").map { .seedVR2($0) }
        let video: ImageUpscale.Upscaler? = value("--method").flatMap(ClipUpscale.Method.init(rawValue:)).map {
          .video($0, $0 == .flashVSR ? .turbo : nil)
        }
        let esrgan: ImageUpscale.Upscaler? = (value("--upscaler") ?? ImageUpscale.installed.first?.file).map { .model($0) }
        guard let image = picked, let upscaler = kandinsky ?? seedVR2 ?? video ?? esrgan else {
          log("FAIL no image in \(model.history.project.name), or no upscaler")
          return await finishRemovingScratch()
        }
        let scale = value("--scale").flatMap(Int.init) ?? 4
        log("source \(source?.tensorId ?? 0): \(image.width)x\(image.height), \(upscaler) \(scale)x")
        let before = model.queue.recent.count
        let upscaleStarted = Date()
        let upscale = ImageUpscale(upscaler: upscaler, scale: scale, creativity: value("--creativity").flatMap(Int.init))
        if let problem = upscale.problem(width: image.width, height: image.height) {
          log("FAIL \(problem)")
          return await finishRemovingScratch()
        }
        model.upscale(image: image, item: source, as: upscale)
        while model.queue.recent.count == before || !model.queue.isEmpty {
          try? await Task.sleep(for: .milliseconds(100))
        }
        guard let job = model.queue.recent.first, case .finished(let tensorId) = job.status,
              let result = model.history.item(tensorId: tensorId),
              let made = await model.history.image(tensorId: tensorId, in: model.history.project.name)
        else {
          log("FAIL \(model.queue.recent.first.map { "\($0.status)" } ?? "no job") \(model.errorMessage ?? "")")
          return await finishRemovingScratch()
        }
        let size = upscale.outputSize(width: image.width, height: image.height)
        let right = made.width == size.width && made.height == size.height
        log(
          "\(right ? "PASS" : "FAIL") image \(result.tensorId): \(made.width)x\(made.height) (sidecar \(result.sidecar.width)x\(result.sidecar.height)) in \(String(format: "%.1f", Date().timeIntervalSince(upscaleStarted)))s, prompt kept: \(result.sidecar.prompt == source?.sidecar.prompt), input \(result.inputTensorId.map(String.init) ?? "none"), \(model.history.items.count) items")
        if let directory = value("--export") {
          let name = value("--kandinsky").map { "kandinsky-\($0)" } ?? (value("--seedvr") == nil ? value("--method") ?? "model" : "seedvr")
          let url = URL(fileURLWithPath: directory).appendingPathComponent("image-\(name)-\(scale)x.png")
          try? await model.history.exportPNG(result, to: url)
          let sourceURL = URL(fileURLWithPath: directory).appendingPathComponent("source.png")
          if let source { try? await model.history.exportPNG(source, to: sourceURL) }
        }
        return await finishRemovingScratch()
      }
      let clips = model.history.items.filter(\.isVideo)
      // `--export-clip ID`: only export that clip (to `--export DIR`), to retry a failed export.
      // `latest` is the newest clip.
      if let wanted = value("--export-clip"), let directory = value("--export"),
        let item = wanted == "latest"
          ? clips.first : Int64(wanted).flatMap({ id in clips.first { $0.tensorId == id } })
      {
        let url = URL(fileURLWithPath: directory).appendingPathComponent(
          "clip-\(item.tensorId).mp4")
        do {
          try await model.history.exportVideo(item, to: url)
          log("exported \(url.path)")
        } catch {
          log("FAIL export: \(error as NSError)")
        }
        return finish()
      }
      let source =
        value("--clip").flatMap(Int64.init).flatMap { id in clips.first { $0.tensorId == id } }
        ?? inputClip ?? clips.min {
          ($0.clip!.frames.count, $0.sidecar.width * $0.sidecar.height)
            < ($1.clip!.frames.count, $1.sidecar.width * $1.sidecar.height)
        }
      guard let source, let clip = source.clip else {
        log("FAIL no clip in \(model.history.project.name) (\(model.history.items.count) items, \(clips.count) clips)")
        return await finishRemovingScratch()
      }
      let method = value("--method").flatMap(ClipUpscale.Method.init(rawValue:)) ?? .flashVSR
      let scale = value("--scale").map { $0 == "max" ? ClipUpscale.maxFactor : Double($0) ?? 2 } ?? 2
      let variant = value("--variant").flatMap(FlashVSRFiles.Variant.init(rawValue:)) ?? .turbo
      let weights = value("--weights").flatMap(ReCaVSRFiles.Weights.init(rawValue:)) ?? .full
      let seedVR2Model = value("--seedvr") ?? ImageUpscale.seedVR2Models(in: model.modelFiles).first?.file ?? ""
      log(
        "source \(source.tensorId): \(clip.frames.count) frames, \(source.sidecar.width)x\(source.sidecar.height), \(source.sidecar.model)"
      )
      let h3 = h3Settings(model, value: value)
      if let problem = ClipUpscale.problem(
        width: source.sidecar.width, height: source.sidecar.height, scale: scale, method: method,
        variant: variant, weights: weights, seedVR2Model: seedVR2Model)
      {
        log("FAIL \(problem)")
        return await finishRemovingScratch()
      }
      let methodName =
        switch method {
        case .flashVSR: "FlashVSR+ \(variant.title)"
        case .recaVSR: "ReCaVSR \(weights.title)"
        case .kandinskyVSR: "Kandinsky VSR \(weights.title)"
        case .seedVR2: seedVR2Model
        case .h3: h3.settings.label
        case .system: "Apple Super Resolution"
        }
      log("upscaling \(ClipUpscale.label(scale)) with \(methodName)")
      let before = model.queue.recent.count
      let upscaleStarted = Date()
      let frameLimit = value("--frames").flatMap(Int.init)
      await model.upscale(
        source, method: method, scale: scale, variant: variant, weights: weights, seedVR2Model: seedVR2Model,
        h3: h3.settings, frameLimit: frameLimit)
      let cancelAt = value("--cancel-at").flatMap(Int.init)
      let itemsBefore = model.history.items.count
      let sound = await model.history.audio(of: source)
      let bytesBefore = projectBytes(model.history.project.url)
      var renameAt = value("--rename-at").flatMap(Int.init), deleteAt = value("--delete-source-at").flatMap(Int.init)
      guard renameAt == nil && deleteAt == nil || isScratchProject(model.history.project.name) else {
        log("FAIL --rename-at and --delete-source-at need a scratch project")
        return finish()
      }
      var stopped: Date?
      var lastTenth = -1
      var lastPhase = ""
      // What the Queue's progress counted: the largest total and the steps seen.
      var totalSteps = 0
      var stepsSeen = Set<Int>()
      // How often it went back to Preparing once a step was counted (a network loading).
      var preparingAgain = 0
      while model.queue.recent.count == before || !model.queue.isEmpty {
        if case .running(let text) = model.phase, text != lastPhase {
          lastPhase = text
          log(text)
          if text == "Preparing…", stepsSeen.contains(where: { $0 > 0 }) { preparingAgain += 1 }
        }
        if model.totalSteps > 0 {
          totalSteps = max(totalSteps, model.totalSteps)
          stepsSeen.insert(model.step)
          let percent = model.step * 100 / model.totalSteps
          if percent / 10 > lastTenth {
            lastTenth = percent / 10
            log("\(percent)%, \(memoryNote)")
          }
          if let at = renameAt, percent >= at {
            renameAt = nil
            do {
              let names = try await model.history.renameCurrent(to: model.history.project.name + "-renamed")
              log("renamed \(names.from) to \(names.to) at \(percent)%")
            } catch {
              log("FAIL renaming: \(error.localizedDescription)")
            }
          }
          if let at = deleteAt, percent >= at {
            deleteAt = nil
            try? await model.history.delete([source])
            log("\(model.history.item(tensorId: source.tensorId) == nil ? "PASS" : "FAIL") deleted the source clip at \(percent)%")
          }
          if let cancelAt, stopped == nil, percent >= cancelAt {
            stopped = Date()
            model.cancel()
          }
        }
        try? await Task.sleep(for: .milliseconds(100))
      }
      let seconds = Date().timeIntervalSince(upscaleStarted)
      log(memoryNote)
      if let stopped {
        let wait = Date().timeIntervalSince(stopped)
        let ok = model.queue.recent.first?.status == .cancelled && model.history.items.count == itemsBefore
        log("\(ok && wait < 10 ? "PASS" : "FAIL") stopped \(String(format: "%.1f", wait))s after Stop: \(model.queue.recent.first.map { "\($0.status)" } ?? "no job"), nothing saved: \(model.history.items.count == itemsBefore)")
        return await finishRemovingScratch()
      }
      guard let job = model.queue.recent.first, case .finished(let tensorId) = job.status,
        let result = model.history.item(tensorId: tensorId), let out = result.clip
      else {
        log("FAIL \(model.queue.recent.first.map { "\($0.status)" } ?? "no job") \(model.errorMessage ?? "")")
        return await finishRemovingScratch()
      }
      // The frames' own size: the project keeps the settings' size in 64-pixel units, so a size
      // off that grid (×2.25's 864) reads back rounded there (832).
      let sourceFrame = await model.history.image(tensorId: source.tensorId, in: model.history.project.name)
      let firstFrame = await model.history.image(tensorId: result.tensorId, in: model.history.project.name)
      let expected = ClipUpscale.outputSize(
        width: sourceFrame?.width ?? source.sidecar.width, height: sourceFrame?.height ?? source.sidecar.height,
        scale: scale, method: method)
      guard firstFrame?.width == expected.width, firstFrame?.height == expected.height,
            out.frames.count == min(clip.frames.count, frameLimit ?? .max)
      else {
        log("FAIL clip \(result.tensorId): \(out.frames.count) frames at \(firstFrame?.width ?? 0)x\(firstFrame?.height ?? 0), expected \(expected.width)x\(expected.height)")
        return await finishRemovingScratch()
      }
      log(
        String(
          format: "PASS clip %lld: %d frames at %dx%d in %.1fs (%.2fs a frame), audio %@, model %@",
          result.tensorId, out.frames.count, expected.width, expected.height, seconds,
          seconds / Double(max(out.frames.count, 1)), out.audioId == nil ? "none" : "kept",
          result.sidecar.model))
      if let directory = value("--frame-pngs") {
        let middle = out.frames.count / 2
        for (name, id) in [("source", clip.frames[middle]), ("result", out.frames[middle])] {
          let url = URL(fileURLWithPath: directory).appendingPathComponent("\(name)-\(expected.width)x\(expected.height)-frame\(middle).png")
          do {
            guard let frame = await model.history.project.read({ $0.clipFrame(tensorId: id) }), let png = ImageTensor.png(frame) else {
              throw ProjectError.badImage
            }
            try png.write(to: url)
            log("wrote \(url.path) (\(frame.width)x\(frame.height))")
          } catch {
            log("FAIL \(url.path): \(error.localizedDescription)")
          }
        }
      }
      if method == .h3 {
        // What `FrameFile.projectShare` allows for.
        let grew = projectBytes(model.history.project.url) - bytesBefore
        let share = Double(grew) / Double(out.frames.count * expected.width * expected.height * 6)
        log("\(share <= FrameFile.projectShare ? "PASS" : "FAIL") the project grew \(String(format: "%.3f GB, %.2f", Double(grew) / 1e9, share)) of the frames' bytes")
        let used = job.request?.upscale?.h3
        let wanted = value("--h3-model-menu") ?? value("--h3-model") ?? h3.settings.model
        log("\(used == h3.settings && used?.model == wanted ? "PASS" : "FAIL") the job ran with \(used?.model ?? "no H3 settings"), the model chosen")
      }
      if method == .h3, frameLimit == nil || frameLimit == clip.frames.count {
        let same = await sameSound(sound, model.history.audio(of: result)) && out.framesPerSecond == clip.framesPerSecond
        log("\(same ? "PASS" : "FAIL") its sound and \(out.framesPerSecond) frames a second are the source's")
      }
      // Kandinsky VSR's progress is its work units (`KandinskyVSRUpscaler.work`).
      if method == .kandinskyVSR, let kandinskyScale = ClipUpscale.kandinskyScale(scale) {
        let units = KandinskyVSRUpscaler.work(
          frames: out.frames.count, width: source.sidecar.width, height: source.sidecar.height, scale: kandinskyScale)
        let ok = totalSteps == units && stepsSeen.count > 2
        log("\(ok ? "PASS" : "FAIL") the Queue counted \(totalSteps) units (expected \(units)), \(stepsSeen.count) distinct steps seen")
        log("\(preparingAgain == 0 ? "PASS" : "FAIL") it stayed upscaling once started (back to Preparing \(preparingAgain) times)")
      }
      // `--recheck-sizes`: the result's own size goes on: History records it exactly, a Fast
      // upscale of it starts from it, and a timeline starting with it takes it.
      if args.contains("--recheck-sizes") {
        let recorded = (result.sidecar.width, result.sidecar.height)
        log("\(recorded == (expected.width, expected.height) ? "PASS" : "FAIL") History records the result at \(recorded.0)x\(recorded.1) (its frames \(expected.width)x\(expected.height))")
        if let fast = ClipUpscale.offeredScales(width: expected.width, height: expected.height, method: .system).first {
          let again = model.queue.recent.count
          await model.upscale(result, method: .system, scale: fast)
          while model.queue.recent.count == again || !model.queue.isEmpty {
            try? await Task.sleep(for: .milliseconds(100))
          }
          let wanted = ClipUpscale.outputSize(width: expected.width, height: expected.height, scale: fast, method: .system)
          if case .finished(let id) = model.queue.recent.first?.status, let second = model.history.item(tensorId: id),
             let frame = await model.history.image(tensorId: id, in: model.history.project.name)
          {
            let ok = frame.width == wanted.width && frame.height == wanted.height
              && second.sidecar.width == wanted.width && second.sidecar.height == wanted.height
            log("\(ok ? "PASS" : "FAIL") a Fast \(ClipUpscale.label(fast)) upscale of it makes \(frame.width)x\(frame.height), recorded \(second.sidecar.width)x\(second.sidecar.height) (expected \(wanted.width)x\(wanted.height))")
          } else {
            log("FAIL the Fast upscale of it: \(model.queue.recent.first.map { "\($0.status)" } ?? "no job")")
          }
        } else {
          log("SKIP Apple Super Resolution offers no scale at \(expected.width)x\(expected.height) here")
        }
        do {
          let composition = try await TimelineComposition.make(clip: result, history: model.history)
          let url = FileManager.default.temporaryDirectory.appending(path: "atelier-recheck-\(UUID().uuidString).mp4")
          defer { try? FileManager.default.removeItem(at: url) }
          try await composition.export(to: url, codec: .current, title: "Check") { _ in }
          let track = try await AVURLAsset(url: url).loadTracks(withMediaType: .video).first
          let size = try await track?.load(.naturalSize) ?? .zero
          let ok = composition.width == expected.width && composition.height == expected.height
            && Int(size.width) == expected.width && Int(size.height) == expected.height
          log("\(ok ? "PASS" : "FAIL") a timeline starting with it is \(composition.width)x\(composition.height) and exports at \(Int(size.width))x\(Int(size.height))")
        } catch {
          log("FAIL a timeline starting with it: \(error.localizedDescription)")
        }
      }
      if let directory = value("--export") {
        let url = URL(fileURLWithPath: directory).appendingPathComponent(
          "upscale-\(method.rawValue)-\(scale)x-\(source.tensorId).mp4")
        do {
          // The clip's video file may still be being written for the canvas; once more if so.
          do {
            try await model.history.exportVideo(result, to: url)
          } catch {
            try? await Task.sleep(for: .seconds(3))
            try await model.history.exportVideo(result, to: url)
          }
          log("exported \(url.path)")
          // The source too, once, to compare against.
          let sourceURL = URL(fileURLWithPath: directory).appendingPathComponent(
            "source-\(source.tensorId).mp4")
          if !FileManager.default.fileExists(atPath: sourceURL.path) {
            try await model.history.exportVideo(source, to: sourceURL)
            log("exported \(sourceURL.path)")
          }
        } catch {
          log("FAIL export: \(error as NSError)")
        }
      }
      await finishRemovingScratch()
    }
  }

  /// Exports the project's first timeline upscaled and prints how long it took. `--crossfade N`
  /// fades the first clip into the second over N frames and `--trim N` keeps N frames of each (the end
  /// of the first, the start of the rest), both only for the export: the saved timeline is left
  /// as it is.
  ///
  /// `--clip ID` exports that History video instead (the first `--trim` frames when given), and
  /// `--method none` exports as it is, as Export Video… does without upscaling. `--input FILE`
  /// upscales a video file as dropping it on the canvas does, with no timeline needed.
  ///
  ///   Atelier --timeline-export-check --project NAME [--method none|system|flashVSR|recaVSR|kandinskyVSR|h3|seedVR2] [--scale 4|max]
  ///           [--variant turbo|base] [--weights full|eightBit] [--seedvr FILE] [--clip ID] [--input FILE] [--crossfade N] [--trim N]
  ///           [--kandinsky-vsr-folder DIR] [--cancel-at PERCENT] --export DIR [--quit]
  ///
  /// `--kandinsky-vsr-folder DIR` reads Kandinsky VSR's files from DIR, as for `--upscale-check`.
  ///
  /// `--cancel-at` stops the export once it's that far along and checks that nothing was written.
  static func timelineExportCheck(_ model: CreateModel) {
    let args = CommandLine.arguments
    func value(_ name: String) -> String? {
      guard let index = args.firstIndex(of: name), index + 1 < args.count else { return nil }
      return args[index + 1]
    }
    Task { @MainActor in
      let started = Date()
      func log(_ message: String) {
        print(String(format: "[%7.2fs] ", Date().timeIntervalSince(started)) + message)
        fflush(stdout)
      }
      @MainActor func finish() {
        if args.contains("--quit") { AppLifecycle.quit() }
      }
      @MainActor func finishRemovingScratch() async {
        if value("--scratch-timeline") != nil, let name = value("--project") {
          await removeScratchProject(name, model: model, log: log)
        }
        finish()
      }
      while !model.history.isLoaded || model.models.isEmpty || model.isBusy {
        try? await Task.sleep(for: .milliseconds(100))
      }
      model.timelines.load()
      if let folder = value("--kandinsky-vsr-folder") {
        guard let url = kandinskyVSRFolder(folder, model: model, log: log) else { return finish() }
        KandinskyVSRFiles.folderForChecks = url
        KandinskyVSRDownload.shared.refresh()
      } else if value("--method") == ClipUpscale.Method.kandinskyVSR.rawValue {
        log("FAIL --method kandinskyVSR needs --kandinsky-vsr-folder DIR (the files are never read from the models folder here)")
        return finish()
      }
      if value("--method") == ClipUpscale.Method.h3.rawValue {
        guard await prepareH3Upscaler(model, value: value, log: log) else { return finish() }
      }
      let h3 = h3Settings(model, value: value)
      let factor = value("--scale").flatMap { $0 == "max" ? ClipUpscale.maxFactor : Double($0) }
      if let input = value("--input"), let directory = value("--export") {
        // A file as the canvas takes it when dropped: its name and frames, then the Queue.
        do {
          let file = URL(fileURLWithPath: input)
          let composition = try await TimelineComposition.make(file: file)
          let method = value("--method").flatMap(ClipUpscale.Method.init(rawValue:)) ?? .system
          let split = ClipUpscale.split(factor ?? 2)
          let upscale = TimelineUpscale(
            method: method, scale: split.scale,
            variant: value("--variant").flatMap(FlashVSRFiles.Variant.init(rawValue:)) ?? .turbo,
            weights: value("--weights").flatMap(ReCaVSRFiles.Weights.init(rawValue:)) ?? .full,
            fractionalScale: split.fractionalScale,
            seedVR2Model: value("--seedvr") ?? ImageUpscale.seedVR2Models(in: model.modelFiles).first?.file ?? "",
            h3: h3.settings, h3ModelBytes: h3.bytes)
          log("file: \(composition.frameCount) frames at \(composition.width)x\(composition.height), \(composition.framesPerSecond) fps")
          if let problem = ClipUpscale.problem(
            width: composition.width, height: composition.height, scale: upscale.factor,
            method: method, variant: upscale.variant, weights: upscale.weights, seedVR2Model: upscale.seedVR2Model)
          {
            log("FAIL \(problem)")
            return finish()
          }
          let url = URL(fileURLWithPath: directory).appending(path: "file-\(method.rawValue)-\(upscale.factor)x.mp4")
          let exportStarted = Date()
          model.queue(
            TimelineExportJob(
              composition: composition, upscale: upscale,
              title: file.deletingPathExtension().lastPathComponent, destination: url))
          if await watchExport(to: url, model: model, cancelAt: value("--cancel-at").flatMap(Int.init), log: log) { return finish() }
          guard let job = model.queue.recent.first, case .exported(let written) = job.status, written == url else {
            log("FAIL \(model.queue.recent.first.map { "\($0.status)" } ?? "no job") \(model.errorMessage ?? "")")
            return finish()
          }
          let size = upscale.outputSize(width: composition.width, height: composition.height)
          await checkExport(url, of: composition, size: size, log: log)
          log(String(format: "PASS exported %@ in %.1fs, %@", url.path, Date().timeIntervalSince(exportStarted), memoryNote))
        } catch {
          log("FAIL \(error as NSError)")
        }
        return finish()
      }
      let clip = value("--clip").flatMap(Int64.init).flatMap(model.history.item(tensorId:))
      var scratch: (Timeline, TimelineComposition)?
      if let input = value("--scratch-timeline") {
        guard isScratchProject(model.history.project.name) else {
          log("FAIL --scratch-timeline writes clips into the project: name a scratch one h3-upscale-… with --project")
          return finish()
        }
        do {
          scratch = try await scratchTimeline(
            input, model: model, size: value("--source-size").map { $0.split(separator: "x").compactMap { Int($0) } })
        } catch {
          log("FAIL --scratch-timeline: \(error.localizedDescription)")
          return await finishRemovingScratch()
        }
      }
      guard var timeline = scratch?.0 ?? model.timelines.timelines.first, let directory = value("--export") else {
        log("FAIL no timeline in \(model.history.project.name), or no --export")
        return finish()
      }
      if let clip, let frames = clip.clip?.frames.count {
        // The video alone, as History's Export Video… makes it.
        timeline = Timeline(name: model.history.fileName(for: clip))
        let end = min(frames, value("--trim").flatMap(Int.init) ?? frames)
        timeline.entries = [Timeline.Entry(clip: clip.tensorId, start: 0, end: end)]
      } else if let trim = value("--trim").flatMap(Int.init) {
        for index in timeline.entries.indices {
          var entry = timeline.entries[index]
          if index == 0 {
            entry.start = max(entry.start, entry.end - trim)
          } else {
            entry.end = min(entry.end, entry.start + trim)
          }
          timeline.entries[index] = entry
        }
      }
      if let crossfade = value("--crossfade").flatMap(Int.init), timeline.entries.count > 1 {
        timeline.entries[0].crossfadeFrames = crossfade
      }
      let layout = TimelineLayout(timeline, item: model.history.item(tensorId:))
      let none = value("--method") == "none"
      let method = value("--method").flatMap(ClipUpscale.Method.init(rawValue:)) ?? .system
      let split = ClipUpscale.split(factor ?? (method == .system ? 4 : 2))
      let upscale = TimelineUpscale(
        method: method, scale: split.scale,
        variant: value("--variant").flatMap(FlashVSRFiles.Variant.init(rawValue:)) ?? .turbo,
        weights: value("--weights").flatMap(ReCaVSRFiles.Weights.init(rawValue:)) ?? .full,
        fractionalScale: split.fractionalScale,
        seedVR2Model: value("--seedvr") ?? ImageUpscale.seedVR2Models(in: model.modelFiles).first?.file ?? "",
        h3: h3.settings, h3ModelBytes: h3.bytes)
      do {
        var files: [URL] = []
        for segment in layout.segments where scratch == nil {
          files.append(try await model.history.videoFile(for: segment.item))
        }
        let composition: TimelineComposition
        if let scratch {
          composition = scratch.1
        } else if let clip, value("--trim") == nil {
          composition = try await TimelineComposition.make(clip: clip, history: model.history)
        } else if let made = try await TimelineComposition.make(layout, files: files) {
          composition = made
        } else {
          log("FAIL empty timeline")
          return finish()
        }
        if none {
          let url = URL(fileURLWithPath: directory).appending(
            path: "\(clip == nil ? "timeline" : "clip")-export.mp4")
          let exportStarted = Date()
          try await composition.export(to: url, codec: .current, title: timeline.name) { _ in }
          log(String(format: "PASS exported %@ (%d frames, no upscale) in %.1fs", url.path, composition.frameCount, Date().timeIntervalSince(exportStarted)))
          return finish()
        }
        let size = upscale.outputSize(width: composition.width, height: composition.height)
        log(
          "timeline \(timeline.name): \(composition.frameCount) frames at \(composition.width)x\(composition.height), runs \(composition.runs), \(method.rawValue) \(upscale.factor)x to \(size.width)x\(size.height), estimate \(Int(upscale.estimatedSeconds(frames: composition.frameCount, width: composition.width, height: composition.height)))s"
        )
        let url = URL(fileURLWithPath: directory).appending(
          path: "\(clip == nil ? "timeline" : "clip")-\(method.rawValue)-\(upscale.factor)x.mp4")
        let exportStarted = Date()
        // Through the Queue, as Export Upscaled Video… runs it.
        model.queue(
          TimelineExportJob(
            composition: composition, upscale: upscale, title: timeline.name, destination: url))
        log("queued: \(model.queue.running.map { _ in "running" } ?? "waiting"), \(model.queue.waiting.count) waiting")
        if await watchExport(to: url, model: model, cancelAt: value("--cancel-at").flatMap(Int.init), log: log) {
          return await finishRemovingScratch()
        }
        guard let job = model.queue.recent.first, case .exported(let written) = job.status,
          written == url
        else {
          log("FAIL \(model.queue.recent.first.map { "\($0.status)" } ?? "no job") \(model.errorMessage ?? "")")
          return await finishRemovingScratch()
        }
        await checkExport(url, of: composition, size: size, log: log)
        log(
          String(
            format: "PASS exported %@ in %.1fs, recent row: %@, took %@", url.path,
            Date().timeIntervalSince(exportStarted), "\(job.status)",
            job.elapsed.map { GenerationTime.text($0) } ?? "none"))
      } catch {
        log("FAIL \(error as NSError)")
      }
      await finishRemovingScratch()
    }
  }
}

extension Automation {
  /// Logs a queued export's progress until the Queue is empty, stopping it at `cancelAt` percent;
  /// true when it was stopped, once it's checked that nothing is left at `url`.
  @MainActor private static func watchExport(
    to url: URL, model: CreateModel, cancelAt: Int?, log: (String) -> Void
  ) async -> Bool {
    var lastTenth = -1
    var stopped: Date?
    while !model.queue.isEmpty {
      if model.queue.running?.export != nil, model.totalSteps > 0 {
        let tenth = model.step * 10 / model.totalSteps
        if tenth > lastTenth {
          lastTenth = tenth
          log("\(tenth * 10)% (status bar: \(model.phase)), \(memoryNote)")
        }
        if let cancelAt, stopped == nil, tenth * 10 >= cancelAt {
          stopped = Date()
          model.cancel()
        }
      }
      try? await Task.sleep(for: .milliseconds(200))
    }
    guard let stopped else { return false }
    let status = model.queue.recent.first?.status
    log(
      status == .cancelled && !FileManager.default.fileExists(atPath: url.path)
        ? "PASS cancelling stopped the export in \(String(format: "%.1f", Date().timeIntervalSince(stopped)))s and wrote nothing"
        : "FAIL after cancelling: \(status.map { "\($0)" } ?? "no job")")
    return true
  }

  /// Upscales the first frames of an MP4 with FlashVSR+ and writes the result as an MP4, with
  /// how long each part took. Reads the weights from the models folder's "FlashVSR+".
  ///
  ///   Atelier --flashvsr-check --input FILE.mp4 [--frames 33] [--variant turbo|base]
  ///           [--width 1920 --height 1152] --export DIR [--quit]
  static func flashVSRCheck() {
    let args = CommandLine.arguments
    let value: @Sendable (String) -> String? = { name in
      guard let index = args.firstIndex(of: name), index + 1 < args.count else { return nil }
      return args[index + 1]
    }
    let started = Date()
    let log: @Sendable (String) -> Void = { message in
      print(String(format: "[%7.2fs] ", Date().timeIntervalSince(started)) + message)
      fflush(stdout)
    }
    let finish: @Sendable () -> Void = {
      if args.contains("--quit") { Task { @MainActor in AppLifecycle.quit() } }
    }
    guard let input = value("--input"), let directory = value("--export") else {
      log("FAIL --input and --export are needed")
      return finish()
    }
    let variant = value("--variant").flatMap(FlashVSRFiles.Variant.init(rawValue:)) ?? .turbo
    guard let files = FlashVSRFiles.installed(variant) else {
      log("FAIL FlashVSR+ \(variant.rawValue) isn't in \(AppSettings.modelsDirectory)/FlashVSR+")
      return finish()
    }
    DispatchQueue.global(qos: .userInitiated).async {
      do {
        let asset = AVURLAsset(url: URL(fileURLWithPath: input))
        let reader = try AVAssetReader(asset: asset)
        let semaphore = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var track: AVAssetTrack?
        nonisolated(unsafe) var fps: Double = 24
        Task {
          track = try? await asset.loadTracks(withMediaType: .video).first
          if let track, let rate = try? await track.load(.nominalFrameRate) { fps = Double(rate) }
          semaphore.signal()
        }
        semaphore.wait()
        guard let track else { throw ClipVideoError.noFrames }
        let output = AVAssetReaderTrackOutput(
          track: track,
          outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)])
        reader.add(output)
        reader.startReading()
        let limit = value("--frames").flatMap(Int.init) ?? 33
        var sources: [CGImage] = []
        while sources.count < limit, let sample = output.copyNextSampleBuffer(),
          let buffer = sample.imageBuffer
        {
          var image: CGImage?
          VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &image)
          if let image, let copy = image.copy() { sources.append(copy) }
        }
        guard let first = sources.first else { throw ClipVideoError.noFrames }
        let size = FlashVSRUpscaler.outputSize(width: first.width, height: first.height)
        let width = value("--width").flatMap(Int.init) ?? size.width
        let height = value("--height").flatMap(Int.init) ?? size.height
        log("\(sources.count) frames at \(first.width)x\(first.height) -> \(width)x\(height), \(variant.rawValue)")
        let upscaler = FlashVSRUpscaler(files: files, width: width, height: height)
        var frames: [CGImage] = []
        let runStarted = Date()
        try upscaler.run(
          count: sources.count, frame: { sources[$0] },
          progress: { phase, done, total in log("\(phase) \(done)/\(total)") },
          shouldContinue: { true }
        ) { tensor in
          if let image = ImageTensor.cgImage(from: tensor) { frames.append(image) }
        }
        let seconds = Date().timeIntervalSince(runStarted)
        log(String(format: "PASS %d frames in %.1fs (%.2fs a frame)", frames.count, seconds, seconds / Double(max(frames.count, 1))))
        let url = URL(fileURLWithPath: directory).appending(
          path: "flashvsr-\(variant.rawValue)-\(width)x\(height)-\(frames.count)f.mp4")
        let written = frames
        Task {
          do {
            try await ClipVideo.write(
              to: url, count: written.count, frame: { written[$0] }, framesPerSecond: fps,
              audio: nil, audioSampleRate: 0, codec: .h264, metadata: nil)
            log("exported \(url.path)")
          } catch {
            log("FAIL export \(error)")
          }
          finish()
        }
      } catch {
        log("FAIL \(error)")
        finish()
      }
    }
  }

  /// `--kandinsky-states`: each state of Kandinsky ImageSR's folder against what the Upscale Image
  /// sheet should show. Returns whether anything was wrong.
  @MainActor static func kandinskySheetStates(in root: URL, log: (String) -> Void) -> Bool {
    typealias Files = KandinskyImageSRFiles
    let manager = FileManager.default
    func sparse(_ path: String, _ bytes: Int64) throws {
      let url = root.appending(path: path)
      try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      manager.createFile(atPath: url.path, contents: nil)
      let handle = try FileHandle(forWritingTo: url)
      try handle.truncate(atOffset: UInt64(bytes))
      try handle.close()
    }
    func bytes(_ count: Int64) -> String { ByteCountFormatter.string(fromByteCount: count, countStyle: .file) }
    let companions = Files.companions.map { ($0.path, $0.bytes) }
    let companionBytes = Files.companionBytes
    let published = Files.required.reduce(0) { $0 + $1.bytes }
    let convRot = Files.convRotFile
    let copy = KandinskyImageSRDownload.eightBitBytes
    let part: Int64 = 1_000_000_000
    let notDownloaded = " (not downloaded)", noCopy = " (no 8-bit copy)"
    // Name, files, then the Full entry's suffix and title, the 8-bit entry's suffix and title.
    let states: [(String, [(String, Int64)], String, String, String, String)] = [
      ("nothing", [], notDownloaded, "Download \(bytes(published))", notDownloaded,
       "Download \(bytes(companionBytes + convRot.bytes))"),
      ("companions", companions, notDownloaded, "Download \(bytes(published - companionBytes))", notDownloaded,
       "Download \(bytes(convRot.bytes))"),
      ("ConvRot only", [(convRot.path, convRot.bytes)], notDownloaded, "Download \(bytes(published))", noCopy,
       "Download \(bytes(companionBytes))"),
      ("ConvRot and companions", companions + [(convRot.path, convRot.bytes)], notDownloaded,
       "Download \(bytes(published - companionBytes))", noCopy, "Make 8-bit Copy (\(bytes(copy)))"),
      ("a short ConvRot file and companions", companions + [(convRot.path, 10)], notDownloaded,
       "Download \(bytes(published - companionBytes))", notDownloaded, "Download \(bytes(convRot.bytes))"),
      ("the published files", Files.required.map { ($0.path, $0.bytes) }, "", "Upscale", noCopy,
       "Make 8-bit Copy (\(bytes(copy)))"),
      ("a stopped copy", companions + [(convRot.path, convRot.bytes), (Files.eightBitName + ".part", part)], notDownloaded,
       "Download \(bytes(published - companionBytes))", noCopy, "Make 8-bit Copy (\(bytes(copy - part)))"),
      ("the 8-bit copy only", [(Files.eightBitName, copy)], notDownloaded, "Download \(bytes(published))", "",
       "Download \(bytes(companionBytes))"),
      ("the 8-bit copy and companions", companions + [(Files.eightBitName, copy)], notDownloaded,
       "Download \(bytes(published - companionBytes))", "", "Upscale"),
    ]
    let saved = Files.folderForChecks
    defer {
      Files.folderForChecks = saved
      KandinskyImageSRDownload.shared.refresh()
    }
    Files.folderForChecks = root
    let download = KandinskyImageSRDownload.shared
    var failed = false
    for (name, files, fullSuffix, fullTitle, eightSuffix, eightTitle) in states {
      do {
        try? manager.removeItem(at: root)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        for (path, size) in files { try sparse(path, size) }
      } catch {
        log("FAIL \(name): couldn't lay out the files: \(error.localizedDescription)")
        failed = true
        continue
      }
      download.refresh()
      let shown = UpscaleWeights.allCases.map { weights in
        (ImageUpscaleSheet.kandinskyLabel(weights, download),
         ImageUpscaleSheet.kandinskyTitle(ImageUpscaleSheet.kandinskyAction(weights, download), download))
      }
      let expected = [
        ("Kandinsky ImageSR 2.0" + fullSuffix, fullTitle), ("Kandinsky ImageSR 2.0 8-bit" + eightSuffix, eightTitle),
      ]
      for (ours, theirs) in zip(shown, expected) {
        let ok = ours == theirs
        if !ok { failed = true }
        log(
          "\(ok ? "PASS" : "FAIL") \(name): \"\(ours.0)\" -> \"\(ours.1)\""
            + (ok ? "" : " (expected \"\(theirs.0)\" -> \"\(theirs.1)\")"))
      }
    }
    try? manager.removeItem(at: root)
    return failed
  }
  /// `count` frames of the video at `input` from frame `start` (at `size` when given) saved into
  /// the open project as a clip of its own, made with the selected model's settings, for checks
  /// that upscale a clip: an imported video isn't one (`HistoryItem.notUpscaled`).
  @MainActor static func saveInputClip(
    _ input: String, model: CreateModel, start: Int, count: Int, size: [Int]?, withSound: Bool = false
  ) async throws -> HistoryItem {
    let (images, fps) = try await Task.detached {
      try readVideoFrames(input, start: start, limit: count, size: size)
    }.value
    let tensors = images.compactMap(ImageTensor.tensor(from:))
    guard let first = images.first, tensors.count == images.count, var configuration = model.settings,
          let file = model.selectedModel
    else { throw ClipVideoError.noFrames }
    configuration.width = first.width
    configuration.height = first.height
    let request = GenerationEngine.Request(
      model: file, prompt: "a clip for an upscale check", negativePrompt: "", seed: 7, configuration: configuration)
    var output = GenerationEngine.Output(frames: tensors)
    output.framesPerSecond = fps
    if withSound {
      output.audioSampleRate = RemoteModelTraits.audioSampleRate(of: file)
      output.audio = tone(seconds: Double(count) / fps, rate: output.audioSampleRate)
    }
    return try await model.history.save(output, request: request, startedAt: Date(), finishedAt: Date())
  }

  /// `--kandinsky-vsr-folder`'s folder, refused when it's in a models folder (they're never read
  /// here); nil after logging why.
  @MainActor static func kandinskyVSRFolder(_ folder: String, model: CreateModel, log: (String) -> Void) -> URL? {
    let path = URL(fileURLWithPath: folder).standardizedFileURL.path
    let modelFolders = ([model.modelsDirectory] + model.additionalModelsDirectories).map {
      URL(fileURLWithPath: $0).standardizedFileURL.path
    }
    guard !modelFolders.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) else {
      log("FAIL --kandinsky-vsr-folder \(folder) is in a models folder; pass a copy or a scratch folder")
      return nil
    }
    return URL(fileURLWithPath: path, isDirectory: true)
  }

  /// `--kandinsky-vsr-states`: each state of Kandinsky VSR's folder against what the video upscale
  /// controls should show for each weights: the Download title and whether it's enabled, Make 8-bit
  /// Copy's title and whether it's enabled, and the problem. Returns whether anything was wrong.
  @MainActor static func kandinskyVSRStates(in root: URL, log: (String) -> Void) -> Bool {
    typealias Files = KandinskyVSRFiles
    let manager = FileManager.default
    func sparse(_ path: String, _ bytes: Int64) throws {
      let url = root.appending(path: path)
      try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      manager.createFile(atPath: url.path, contents: nil)
      let handle = try FileHandle(forWritingTo: url)
      try handle.truncate(atOffset: UInt64(bytes))
      try handle.close()
    }
    func bytes(_ count: Int64) -> String { ByteCountFormatter.string(fromByteCount: count, countStyle: .file) }
    let companions = Files.companions.map { ($0.path, $0.bytes) }
    let published = Files.required.map { ($0.path, $0.bytes) }
    let all = Files.totalBytes, companionBytes = Files.companionBytes
    let copy = KandinskyVSRDownload.eightBitBytes
    let part: Int64 = 2_000_000_000
    let download = "Download Kandinsky VSR"
    let make = "Make 8-bit Copy"
    let missing = KandinskyVSRFiles.Failure.missing.localizedDescription
    let noCopy = KandinskyVSRFiles.Failure.missingEightBit.localizedDescription
    let noCompanions = KandinskyVSRFiles.Failure.missingCompanions.localizedDescription
    // A shown control: its title and whether it's enabled.
    typealias Shown = (title: String, enabled: Bool)
    // Name, files, then for Full and for 8-bit: Download, then the problem (nil: none); and Make 8-bit Copy.
    let states: [(String, [(String, Int64)], (Shown, String?), (Shown, String?), Shown)] = [
      ("nothing", [], (("\(download) (\(bytes(all)))", true), missing), (("\(download) (\(bytes(all)))", true), noCopy),
       ("\(make) (\(bytes(copy)))", false)),
      ("companions", companions, (("\(download) (\(bytes(all - companionBytes)))", true), missing),
       (("\(download) (\(bytes(all - companionBytes)))", true), noCopy), ("\(make) (\(bytes(copy)))", false)),
      ("the published files", published, (("\(download) (\(bytes(0)))", false), nil),
       (("\(download) (\(bytes(0)))", false), noCopy), ("\(make) (\(bytes(copy)))", true)),
      ("a stopped copy", published + [(Files.eightBitName + ".part", part)], (("\(download) (\(bytes(0)))", false), nil),
       (("\(download) (\(bytes(0)))", false), noCopy), ("\(make) (\(bytes(copy - part)))", true)),
      ("the 8-bit copy only", [(Files.eightBitName, copy)], (("\(download) (\(bytes(all)))", true), missing),
       (("\(download) (\(bytes(companionBytes)))", true), noCompanions), ("\(make) (\(bytes(copy)))", false)),
      ("the 8-bit copy and companions", companions + [(Files.eightBitName, copy)],
       (("\(download) (\(bytes(all - companionBytes)))", true), missing), (("\(download) (\(bytes(0)))", false), nil),
       ("\(make) (\(bytes(copy)))", false)),
      ("everything", published + [(Files.eightBitName, copy)], (("\(download) (\(bytes(0)))", false), nil),
       (("\(download) (\(bytes(0)))", false), nil), ("\(make) (\(bytes(copy)))", false)),
    ]
    let saved = Files.folderForChecks
    defer {
      Files.folderForChecks = saved
      KandinskyVSRDownload.shared.refresh()
    }
    Files.folderForChecks = root
    let kandinsky = KandinskyVSRDownload.shared
    var failed = false
    for (name, files, full, eightBit, copyButton) in states {
      do {
        try? manager.removeItem(at: root)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        for (path, size) in files { try sparse(path, size) }
      } catch {
        log("FAIL \(name): couldn't lay out the files: \(error.localizedDescription)")
        failed = true
        continue
      }
      kandinsky.refresh()
      for (weights, (downloadButton, problem)) in zip(UpscaleWeights.allCases, [full, eightBit]) {
        // As `UpscaleControls` decides them, on this Mac with no server.
        let shown: Shown = (
          UpscaleControls.kandinskyDownloadTitle(weights, kandinsky), (kandinsky.remaining[weights] ?? 0) > 0
        )
        let made = ClipUpscale.problem(
          width: 768, height: 512, scale: 2, method: .kandinskyVSR, weights: weights,
          kandinskyMissing: { kandinsky.missing[$0] })
        let ok = shown == downloadButton && made == problem
        if !ok { failed = true }
        log(
          "\(ok ? "PASS" : "FAIL") \(name), \(weights.title): \"\(shown.title)\" \(shown.enabled ? "enabled" : "disabled"), problem \(made ?? "none")"
            + (ok ? "" : " (expected \"\(downloadButton.title)\" \(downloadButton.enabled ? "enabled" : "disabled"), \(problem ?? "none"))"))
      }
      let copyShown: Shown = (UpscaleControls.kandinskyCopyTitle(kandinsky), kandinsky.canMakeCopy)
      let ok = copyShown == copyButton
      if !ok { failed = true }
      log(
        "\(ok ? "PASS" : "FAIL") \(name): \"\(copyShown.title)\" \(copyShown.enabled ? "enabled" : "disabled")"
          + (ok ? "" : " (expected \"\(copyButton.title)\" \(copyButton.enabled ? "enabled" : "disabled"))"))
    }
    try? manager.removeItem(at: root)
    return failed
  }
  /// Checks the `upscale` agent tool (through `AgentTools`, as an agent calls it) with the queue
  /// paused, so no upscale runs: on a made-up image step and a two-frame clip it adds to the
  /// project, each call queues the job the Upscale Image or Upscale Video sheet queues for the
  /// same choices (the request `CreateModel.imageUpscaleRequest` / `clipUpscaleRequest` builds:
  /// upscaler, scale, options, source step, size, model, project and where it runs), and
  /// cancel_job takes it off the queue. ESRGAN, FlashVSR+, ReCaVSR and SeedVR2 are queued when
  /// their files are in the models folders and refused with the sheet's reason when they aren't;
  /// Kandinsky ImageSR and VSR read an empty temporary folder, so they're refused as missing,
  /// with the note that the tool downloads nothing. The canvas is the source without
  /// history_step: its image, or the clip playing there. Refused too: a scale the sheet doesn't
  /// offer, an option for another upscaler, ESRGAN for a video and ReCaVSR for an image. Prints
  /// PASS/FAIL lines.
  ///
  /// `--run` then upscales the image with Apple Super Resolution for real, at the first scale it
  /// takes on this Mac, waiting for the answer: a step that size after the source.
  ///
  ///   Atelier --agent-upscale-check --project NAME [--run] [--quit]
  ///
  /// Always pass a scratch `--project`: it adds steps to it. The queue's pause is put back, and
  /// no weights are read or downloaded.
  static func agentUpscaleCheck(_ model: CreateModel, presets: PresetStore) {
    let args = CommandLine.arguments
    Task { @MainActor in
      var failures = 0
      func check(_ ok: Bool, _ message: String) {
        if !ok { failures += 1 }
        print("\(ok ? "PASS" : "FAIL") \(message)")
        fflush(stdout)
      }
      let wasPaused = model.queue.isPaused
      let empty = FileManager.default.temporaryDirectory.appending(path: "atelier-agent-upscale-\(UUID().uuidString)", directoryHint: .isDirectory)
      @MainActor func finish() {
        model.queue.isPaused = wasPaused
        KandinskyImageSRFiles.folderForChecks = nil
        KandinskyVSRFiles.folderForChecks = nil
        try? FileManager.default.removeItem(at: empty)
        print(failures == 0 ? "agent upscale check: all passed" : "agent upscale check: \(failures) failed")
        fflush(stdout)
        if args.contains("--quit") { AppLifecycle.quit() }
      }
      while !model.history.isLoaded || model.settings == nil || model.isBusy {
        try? await Task.sleep(for: .milliseconds(100))
      }
      guard let settings = model.settings else { return finish() }
      model.queue.isPaused = true
      try? FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
      KandinskyImageSRFiles.folderForChecks = empty
      KandinskyVSRFiles.folderForChecks = empty
      let history = model.history
      let projectName = history.project.name

      // A gradient image and a two-frame clip of it, by a made-up model, so nothing loads one.
      let side = 256
      var pixels = [UInt8]()
      for y in 0..<side {
        for x in 0..<side { pixels += [UInt8(x), UInt8(y), UInt8((x + y) / 2)] }
      }
      guard let picture = Snapback.cgImage(rgb: pixels, width: side, height: side), let tensor = ImageTensor.tensor(from: picture) else {
        check(false, "the check's image couldn't be made")
        return finish()
      }
      var configuration = settings
      configuration.width = side
      configuration.height = side
      configuration.upscaler = nil
      let modelFile = "agent-upscale-check.ckpt"
      let request = GenerationEngine.Request(
        model: modelFile, prompt: "agent upscale check: a gradient", negativePrompt: "", seed: 7, configuration: configuration)
      let image: HistoryItem, clip: HistoryItem
      do {
        image = try await history.save(GenerationEngine.Output(frames: [tensor]), request: request, startedAt: Date(), finishedAt: Date())
        var frames = GenerationEngine.Output(frames: [tensor, tensor])
        frames.framesPerSecond = 8
        clip = try await history.save(frames, request: request, startedAt: Date(), finishedAt: Date())
      } catch {
        check(false, "saving the check's steps: \(error.localizedDescription)")
        return finish()
      }
      await history.reload()
      guard let image = history.item(tensorId: image.tensorId), let clip = history.item(tensorId: clip.tensorId) else {
        check(false, "the check's steps are in History")
        return finish()
      }
      print("project \(projectName): image \(image.tensorId), clip \(clip.tensorId)")

      let tools = AgentTools(create: model, presets: presets)
      @MainActor func call(_ tool: String, _ arguments: [String: Any]) async throws -> [String: Any] {
        let result = try await tools.call(tool, arguments: arguments) { _ in }
        if let structured = result["structuredContent"] as? [String: Any] { return structured }
        let text = (result["content"] as? [[String: Any]])?.first?["text"] as? String ?? "{}"
        return (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
      }
      /// Calls upscale in the background and returns the job it queued, once it's waiting.
      @MainActor func queued(_ arguments: [String: Any], _ what: String) async -> (job: JobQueue.Job, id: String)? {
        var arguments = arguments
        arguments["background"] = true
        do {
          let answer = try await call("upscale", arguments)
          guard let id = answer["job_id"] as? String else {
            check(false, "\(what): upscale answers with a job_id (\(answer))")
            return nil
          }
          for _ in 0..<200 {
            if let job = model.queue.waiting.first(where: { $0.request?.agentJobID == id }) { return (job, id) }
            try? await Task.sleep(for: .milliseconds(50))
          }
          check(false, "\(what): job \(id) joins the queue")
        } catch {
          check(false, "\(what): upscale fails: \(error.localizedDescription)")
        }
        return nil
      }
      /// cancel_job takes `id` off the queue, and get_job then says it was cancelled.
      @MainActor func cancelled(_ id: String, _ what: String) async {
        _ = try? await call("cancel_job", ["job_id": id])
        var gone = false
        for _ in 0..<100 {
          gone = !model.queue.waiting.contains { $0.request?.agentJobID == id }
          if gone { break }
          try? await Task.sleep(for: .milliseconds(50))
        }
        // A cancelled job's get_job ends in cancellation, and list_jobs says so.
        var ended = "no answer"
        do {
          ended = "answered \(try await call("get_job", ["job_id": id, "wait_seconds": 5]))"
        } catch is CancellationError {
          ended = "cancelled"
        } catch {
          ended = "failed: \(error.localizedDescription)"
        }
        let listed = (try? await tools.call("list_jobs", arguments: [:]) { _ in })
          .flatMap { ($0["content"] as? [[String: Any]])?.first?["text"] as? String }
          .flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [[String: Any]] }?
          .first { $0["job_id"] as? String == id }?["status"] as? String
        check(
          gone && ended == "cancelled" && listed == "cancelled",
          "\(what): cancel_job takes it off the queue (get_job \(ended), list_jobs \(listed ?? "doesn't list it"))")
      }
      @MainActor func refused(_ arguments: [String: Any], _ hint: String, _ what: String) async {
        do {
          let answer = try await call("upscale", arguments)
          check(false, "\(what): upscale should refuse (\(answer))")
          if let id = answer["job_id"] as? String { _ = try? await call("cancel_job", ["job_id": id]) }
        } catch {
          check(error.localizedDescription.contains(hint), "\(what): refused (“\(error.localizedDescription)”)")
        }
      }
      /// An image job: the request the sheet's path builds for the same source and choice.
      @MainActor func imageJob(
        _ arguments: [String: Any], _ upscale: ImageUpscale, source: HistoryItem, picture: CGImage, _ what: String
      ) async {
        guard let (job, id) = await queued(arguments, what), let queuedRequest = job.request else { return }
        let sheet = model.imageUpscaleRequest(image: picture, item: source, as: upscale)
        let size = upscale.outputSize(width: picture.width, height: picture.height)
        check(
          queuedRequest.imageUpscale == upscale && sheet?.imageUpscale == upscale
            && queuedRequest.canvasTensorId == source.tensorId && queuedRequest.canvasIsImported == false
            && queuedRequest.parentTensorId == HistoryStore.tip(of: source) && queuedRequest.parentTensorId == sheet?.parentTensorId
            && queuedRequest.model == modelFile && queuedRequest.seed == sheet?.seed && queuedRequest.prompt == sheet?.prompt
            && queuedRequest.configuration.width == size.width && queuedRequest.configuration.height == size.height
            && queuedRequest.canvas?.width == picture.width && queuedRequest.upscale == nil
            && job.project == projectName && job.target == .local && job.fromAgent,
          "\(what): queues \(upscale.upscaler) at \(upscale.scale == ImageUpscale.maxScale ? "Max" : "\(upscale.scale)×") of step_id \(source.tensorId), \(size.width) × \(size.height), on this Mac in \(projectName)")
        await cancelled(id, what)
      }
      /// A clip job, likewise.
      @MainActor func clipJob(_ arguments: [String: Any], _ choice: UpscaleArguments.ClipChoice, _ what: String) async {
        guard let (job, id) = await queued(arguments, what), let queuedRequest = job.request else { return }
        let target = model.runTarget
        let sheet = await model.clipUpscaleRequest(
          clip, method: choice.method, scale: choice.scale, variant: choice.variant, weights: choice.weights,
          seedVR2Model: choice.seedVR2Model, target: target)
        let size = ClipUpscale.outputSize(width: side, height: side, scale: choice.scale, method: choice.method)
        check(
          queuedRequest.upscale != nil && queuedRequest.upscale == sheet?.upscale && queuedRequest.upscale?.sourceTensorId == clip.tensorId
            && queuedRequest.upscale?.method == choice.method && queuedRequest.upscale?.factor == (choice.scale == ClipUpscale.maxFactor ? 0 : choice.scale)
            && queuedRequest.parentTensorId == HistoryStore.tip(of: clip) && queuedRequest.imageUpscale == nil
            && queuedRequest.configuration.width == size.width && queuedRequest.configuration.height == size.height
            && job.project == projectName && job.target == target && job.fromAgent,
          "\(what): queues \(queuedRequest.upscale.map { "\($0)" } ?? "nothing") of step_id \(clip.tensorId), \(size.width) × \(size.height)")
        await cancelled(id, what)
      }

      // Images, by step_id. Apple's scales are this Mac's.
      let imageStep: [String: Any] = ["history_step_id": image.tensorId]
      func with(_ base: [String: Any], _ more: [String: Any]) -> [String: Any] { base.merging(more) { _, new in new } }
      let appleImage = SystemSuperResolution.scaleFactors(width: side, height: side, input: .image).first
      // A clip's default is the sheet's: 2×, else the first scale Apple's model takes.
      let appleFactors = SystemSuperResolution.scaleFactors(width: side, height: side)
      let appleClip = appleFactors.first.map { Double(appleFactors.contains(2) ? 2 : $0) }
      if let appleImage {
        await imageJob(
          with(imageStep, ["method": "apple_super_resolution", "scale": appleImage]), ImageUpscale(upscaler: .video(.system, nil), scale: appleImage),
          source: image, picture: picture, "Apple Super Resolution on an image")
      } else {
        await refused(with(imageStep, ["method": "apple_super_resolution"]), "Apple Super Resolution", "Apple Super Resolution where it isn't offered")
      }
      if let first = ImageUpscale.installed.first?.file {
        await imageJob(with(imageStep, ["method": "esrgan"]), ImageUpscale(upscaler: .model(first), scale: 4), source: image, picture: picture, "ESRGAN, the first model, 4× by default")
      } else {
        await refused(with(imageStep, ["method": "esrgan"]), "no ESRGAN upscaler", "ESRGAN with none installed")
      }
      if !ImageUpscale.installed.isEmpty {
        await refused(with(imageStep, ["method": "esrgan", "model": "not-an-upscaler.ckpt"]), "isn't one of the ESRGAN upscalers", "an unknown ESRGAN model")
      }
      if let seedVR2 = ImageUpscale.seedVR2Models(in: model.modelFiles).first?.file {
        await imageJob(
          with(imageStep, ["method": "seedvr2", "scale": "max"]), ImageUpscale(upscaler: .seedVR2(seedVR2), scale: ImageUpscale.maxScale),
          source: image, picture: picture, "SeedVR2 at Max")
      } else {
        await refused(with(imageStep, ["method": "seedvr2"]), "no SeedVR2 model", "SeedVR2 with none installed")
      }
      if FlashVSRFiles.installed(.base) != nil {
        await imageJob(
          with(imageStep, ["method": "flashvsr", "variant": "base", "scale": 2]), ImageUpscale(upscaler: .video(.flashVSR, .base), scale: 2),
          source: image, picture: picture, "FlashVSR+ Base on an image")
      } else {
        await refused(with(imageStep, ["method": "flashvsr", "variant": "base", "scale": 2]), "isn't downloaded yet." + UpscaleArguments.setUpHint, "FlashVSR+ Base not downloaded")
      }
      await refused(
        with(imageStep, ["method": "kandinsky", "scale": 1, "creativity": 6]),
        KandinskyImageSRFiles.Failure.missing.localizedDescription + UpscaleArguments.setUpHint, "Kandinsky ImageSR without its files")
      await refused(with(imageStep, ["method": "esrgan", "scale": 1]), "scales by 2, 4", "1× for ESRGAN")
      await refused(with(imageStep, ["method": "apple_super_resolution", "variant": "base"]), "`variant`", "a FlashVSR+ variant for Apple's")
      await refused(with(imageStep, ["method": "recavsr"]), "ReCaVSR upscales videos", "ReCaVSR for an image")

      // The clip, by step_id.
      let clipStep: [String: Any] = ["history_step_id": clip.tensorId]
      if let appleClip {
        await clipJob(with(clipStep, ["method": "apple_super_resolution"]), .init(method: .system, scale: appleClip), "Apple Super Resolution on a clip, the sheet's scale by default")
      }
      if FlashVSRFiles.installed(.base) != nil {
        await clipJob(with(clipStep, ["method": "flashvsr", "variant": "base", "scale": 4]), .init(method: .flashVSR, scale: 4, variant: .base), "FlashVSR+ Base 4× on a clip")
      } else {
        await refused(with(clipStep, ["method": "flashvsr", "variant": "base"]), "Download FlashVSR+ Base to use Quality." + UpscaleArguments.setUpHint, "FlashVSR+ Base not downloaded")
      }
      if ReCaVSRFiles.missing(.eightBit, in: ReCaVSRFiles.folder) == nil {
        await clipJob(with(clipStep, ["method": "recavsr", "weights": "8bit", "scale": "max"]), .init(method: .recaVSR, scale: ClipUpscale.maxFactor, weights: .eightBit), "ReCaVSR 8-bit at Max")
      } else {
        await refused(with(clipStep, ["method": "recavsr", "weights": "8bit"]), UpscaleArguments.setUpHint, "ReCaVSR 8-bit not set up")
      }
      if let seedVR2 = ImageUpscale.seedVR2Models(in: model.modelFiles).first?.file {
        await clipJob(with(clipStep, ["method": "seedvr2", "model": seedVR2]), .init(method: .seedVR2, scale: 2, seedVR2Model: seedVR2), "SeedVR2 on a clip")
      } else {
        await refused(with(clipStep, ["method": "seedvr2"]), "Add a SeedVR2 model", "SeedVR2 on a clip with none installed")
      }
      await refused(
        with(clipStep, ["method": "kandinsky", "scale": 2.25, "weights": "8bit"]),
        KandinskyVSRFiles.runsHere
          ? (KandinskyVSRFiles.missing(.eightBit, in: empty)?.localizedDescription ?? "?") + UpscaleArguments.setUpHint
          : KandinskyVSRFiles.Failure.notOnThisDevice.localizedDescription,
        KandinskyVSRFiles.runsHere ? "Kandinsky VSR 8-bit without its files" : "Kandinsky VSR where it doesn't run")
      await refused(with(clipStep, ["method": "apple_super_resolution", "scale": 2.25]), "Only Kandinsky VSR scales by 2.25×", "2.25× for Apple's")
      await refused(with(clipStep, ["method": "esrgan"]), "not videos", "ESRGAN for a clip")
      await refused(with(clipStep, ["method": "kandinsky", "creativity": 3]), "`creativity`", "creativity for a clip")

      // The canvas: its image, then the clip playing there.
      model.show(image)
      for _ in 0..<100 where !(model.imageItem?.tensorId == image.tensorId && model.image != nil && !model.isLoadingCanvasImage) {
        try? await Task.sleep(for: .milliseconds(100))
      }
      if let canvas = model.canvasUpscaleSource, canvas.item?.tensorId == image.tensorId {
        if let first = ImageUpscale.installed.first?.file {
          await imageJob(["method": "esrgan", "scale": 2], ImageUpscale(upscaler: .model(first), scale: 2), source: image, picture: canvas.image, "the canvas image")
        } else if let appleImage {
          await imageJob(
            ["method": "apple_super_resolution", "scale": appleImage], ImageUpscale(upscaler: .video(.system, nil), scale: appleImage),
            source: image, picture: canvas.image, "the canvas image")
        } else {
          await refused(["method": "apple_super_resolution"], "Apple Super Resolution", "the canvas image with Apple's not offered")
        }
      } else {
        check(false, "the canvas shows the image")
      }
      model.show(clip)
      for _ in 0..<100 where model.canvasClip?.tensorId != clip.tensorId {
        try? await Task.sleep(for: .milliseconds(100))
      }
      if model.canvasClip?.tensorId == clip.tensorId {
        if let seedVR2 = ImageUpscale.seedVR2Models(in: model.modelFiles).first?.file,
           ClipUpscale.offeredScales(width: side, height: side, method: .seedVR2).contains(ClipUpscale.maxFactor)
        {
          await clipJob(["method": "seedvr2", "scale": "max"], .init(method: .seedVR2, scale: ClipUpscale.maxFactor, seedVR2Model: seedVR2), "the clip on the canvas")
        } else if let appleClip {
          await clipJob(["method": "apple_super_resolution"], .init(method: .system, scale: appleClip), "the clip on the canvas")
        } else {
          await refused(["method": "apple_super_resolution"], "Apple Super Resolution", "the clip on the canvas with Apple's not offered")
        }
      } else {
        check(false, "the canvas plays the clip")
      }
      check(!model.queue.waiting.contains { $0.fromAgent }, "nothing the check queued is left waiting")

      if args.contains("--run"), let appleImage {
        model.queue.isPaused = false
        do {
          let answer = try await call("upscale", with(imageStep, ["method": "apple_super_resolution", "scale": appleImage]))
          let made = (answer["step_id"] as? NSNumber).flatMap { history.item(tensorId: $0.int64Value) }
          check(
            made?.sidecar.width == appleImage * side && made?.sidecar.height == appleImage * side && answer["width"] as? Int == appleImage * side
              && (answer["source_step_id"] as? NSNumber)?.int64Value == image.tensorId && answer["method"] as? String == "apple_super_resolution"
              && answer["project"] as? String == projectName && answer["job_id"] != nil,
            "Apple Super Resolution runs: \(answer)")
          if let made, let upscaled = await history.image(for: made) {
            check(upscaled.width == appleImage * side && upscaled.height == appleImage * side, "its image is \(upscaled.width) × \(upscaled.height)")
          }
        } catch {
          check(false, "Apple Super Resolution runs: \(error.localizedDescription)")
        }
      }
      finish()
    }
  }
}

#endif
