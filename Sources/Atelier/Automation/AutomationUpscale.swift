#if os(macOS)
import AVFoundation
import SwiftUI
import VideoToolbox

extension Automation {
  /// Upscales a clip already in the project (the one with the fewest frames, then the smallest,
  /// or `--clip STEP_TENSOR_ID`) and prints how long it took and what came out. With
  /// `--export DIR`, writes the result as an MP4 there.
  ///
  ///   Atelier --upscale-check --project NAME [--method flashVSR|recaVSR|system] [--scale 2]
  ///           [--variant turbo|base] [--weights full|eightBit] [--clip ID] [--frames N] [--export DIR]
  ///           [--export-clip ID|latest] [--image] [--upscaler FILE] [--seedvr FILE] [--limit-pixels N]
  ///           [--kandinsky full|eightBit --kandinsky-folder DIR [--creativity N]] [--input-image FILE]
  ///           [--image-sheet-shots DIR --input-image FILE [--kandinsky-folder DIR]] [--upscale-sheet-shots DIR] [--quit]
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
      /// Finishes, first deleting the scratch project: the one `--project` names, when that name
      /// starts with `kis-` (so a mistyped `--project` can't take a real one), closed first, with
      /// its sidecars and media folder (as `AutomationRemote.removeScratchFiles`).
      @MainActor func finishRemovingScratch() async {
        if let index = args.firstIndex(of: "--project"), index + 1 < args.count, args[index + 1].hasPrefix("kis-") {
          let name = args[index + 1]
          if model.history.project.name == name { await model.history.project.close() }
          let file = HistoryStore.url(for: name)
          for suffix in ["", "-wal", "-shm", Media.suffix] { try? FileManager.default.removeItem(atPath: file.path + suffix) }
          log("removed the scratch project \(name)")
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
      // A large project can still be reading in.
      for _ in 0..<300 where model.history.items.isEmpty {
        try? await Task.sleep(for: .milliseconds(100))
      }
      // `--image`: the smallest image instead, with `--method`, `--upscaler FILE` or the first
      // model installed.
      // `--image-sheet-shots DIR --input-image FILE`: the Upscale Image sheet with each kind of
      // upscaler selected, as PNGs. What was chosen is put back.
      if let directory = value("--image-sheet-shots"), let input = value("--input-image"),
         let image = ImageLoader.image(at: URL(fileURLWithPath: input))
      {
        model.setCanvasImage(image, metadata: nil)
        let defaults = UserDefaults.standard
        let saved = defaults.object(forKey: "imageUpscaler")
        let tags = (ImageUpscale.installed.first.map { ["model:\($0.file)"] } ?? [])
          + ["flashVSR:turbo", "flashVSR:base", "system", "kandinsky:full", "kandinsky:eightBit"]
          + ImageUpscale.seedVR2Models(in: model.modelFiles).prefix(1).map { "seedVR2:\($0.file)" }
        model.upscalingCanvasImage = true
        let savedScale = defaults.object(forKey: "imageUpscaleScale")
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
        if let saved { defaults.set(saved, forKey: "imageUpscaler") } else { defaults.removeObject(forKey: "imageUpscaler") }
        if let savedScale { defaults.set(savedScale, forKey: "imageUpscaleScale") } else { defaults.removeObject(forKey: "imageUpscaleScale") }
        return await finishRemovingScratch()
      }
      // `--upscale-sheet-shots DIR [--clip ID]`: Upscale Video and Export Video with each method
      // chosen, for the clip (or the project's shortest), as PNGs. What was chosen is put back.
      if let directory = value("--upscale-sheet-shots") {
        let clips = model.history.items.filter { $0.isVideo && $0.clip != nil }
        guard
          let item = value("--clip").flatMap(Int64.init).flatMap({ id in clips.first { $0.tensorId == id } })
            ?? clips.min(by: { $0.clip!.frames.count < $1.clip!.frames.count })
        else {
          log("FAIL no clip in \(model.history.project.name)")
          return finish()
        }
        let defaults = UserDefaults.standard
        let keys = ["upscaleMethod", "exportUpscale", "upscaleReCaVSRWeights"]
        let saved = keys.map { defaults.object(forKey: $0) }
        for method in ClipUpscale.Method.allCases {
          defaults.set(method.rawValue, forKey: "upscaleMethod")
          defaults.set(method.rawValue, forKey: "exportUpscale")
          let weights: [ReCaVSRFiles.Weights] = method == .recaVSR ? ReCaVSRFiles.Weights.allCases : [.full]
          for weight in weights {
            defaults.set(weight.rawValue, forKey: "upscaleReCaVSRWeights")
            try? await Task.sleep(for: .milliseconds(300))
            let suffix = method == .recaVSR ? "-\(weight.rawValue)" : ""
            let upscaleURL = URL(fileURLWithPath: directory).appending(path: "upscale-\(method.rawValue)\(suffix).png")
            let shot = AutomationWindows.snapshot(
              UpscaleSheet(item: item).environment(model), size: CGSize(width: 500, height: 440), to: upscaleURL)
            log("\(shot ? "PASS" : "FAIL") \(upscaleURL.path)")
            let exportURL = URL(fileURLWithPath: directory).appending(path: "export-\(method.rawValue)\(suffix).png")
            let exportShot = AutomationWindows.snapshot(
              VideoExportSheet(
                width: item.sidecar.width, height: item.sidecar.height, frameCount: item.clip?.frames.count ?? 0
              ) { _ in }.environment(model),
              size: CGSize(width: 500, height: 520), to: exportURL)
            log("\(exportShot ? "PASS" : "FAIL") \(exportURL.path)")
          }
        }
        for (key, value) in zip(keys, saved) {
          if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
        }
        return finish()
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
        guard let image = picked,
              let upscaler = value("--kandinsky").flatMap(UpscaleWeights.init(rawValue:)).map(ImageUpscale.Upscaler.kandinsky)
              ?? value("--seedvr").map(ImageUpscale.Upscaler.seedVR2) ?? value("--method").flatMap(ClipUpscale.Method.init(rawValue:)).map({ ImageUpscale.Upscaler.video($0, $0 == .flashVSR ? .turbo : nil) })
              ?? (value("--upscaler") ?? ImageUpscale.installed.first?.file).map(ImageUpscale.Upscaler.model)
        else {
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
        ?? clips.min {
          ($0.clip!.frames.count, $0.sidecar.width * $0.sidecar.height)
            < ($1.clip!.frames.count, $1.sidecar.width * $1.sidecar.height)
        }
      guard let source, let clip = source.clip else {
        log("FAIL no clip in \(model.history.project.name) (\(model.history.items.count) items, \(clips.count) clips)")
        return finish()
      }
      let method = value("--method").flatMap(ClipUpscale.Method.init(rawValue:)) ?? .flashVSR
      let scale = value("--scale").flatMap(Int.init) ?? 2
      let variant = value("--variant").flatMap(FlashVSRFiles.Variant.init(rawValue:)) ?? .turbo
      let weights = value("--weights").flatMap(ReCaVSRFiles.Weights.init(rawValue:)) ?? .full
      log(
        "source \(source.tensorId): \(clip.frames.count) frames, \(source.sidecar.width)x\(source.sidecar.height), \(source.sidecar.model)"
      )
      if let problem = ClipUpscale.problem(
        width: source.sidecar.width, height: source.sidecar.height, scale: scale, method: method,
        variant: variant, weights: weights)
      {
        log("FAIL \(problem)")
        return finish()
      }
      let methodName =
        switch method {
        case .flashVSR: "FlashVSR+ \(variant.title)"
        case .recaVSR: "ReCaVSR \(weights.title)"
        case .system: "Apple Super Resolution"
        }
      log("upscaling \(scale)x with \(methodName)")
      let before = model.queue.recent.count
      let upscaleStarted = Date()
      let frameLimit = value("--frames").flatMap(Int.init)
      await model.upscale(
        source, method: method, scale: scale, variant: variant, weights: weights, frameLimit: frameLimit)
      var lastPhase = ""
      while model.queue.recent.count == before || !model.queue.isEmpty {
        if case .running(let text) = model.phase, text != lastPhase {
          lastPhase = text
          log(text)
        }
        try? await Task.sleep(for: .milliseconds(100))
      }
      let seconds = Date().timeIntervalSince(upscaleStarted)
      guard let job = model.queue.recent.first, case .finished(let tensorId) = job.status,
        let result = model.history.item(tensorId: tensorId), let out = result.clip
      else {
        log("FAIL \(model.queue.recent.first.map { "\($0.status)" } ?? "no job") \(model.errorMessage ?? "")")
        return finish()
      }
      log(
        String(
          format: "PASS clip %lld: %d frames at %dx%d in %.1fs (%.2fs a frame), audio %@, model %@",
          result.tensorId, out.frames.count, result.sidecar.width, result.sidecar.height, seconds,
          seconds / Double(max(out.frames.count, 1)), out.audioId == nil ? "none" : "kept",
          result.sidecar.model))
      if let directory = value("--export") {
        let url = URL(fileURLWithPath: directory).appendingPathComponent(
          "upscale-\(method.rawValue)-\(scale)x-\(source.tensorId).mp4")
        do {
          try await model.history.exportVideo(result, to: url)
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
      finish()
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
  ///   Atelier --timeline-export-check --project NAME [--method none|system|flashVSR|recaVSR] [--scale 4]
  ///           [--variant turbo|base] [--weights full|eightBit] [--clip ID] [--input FILE] [--crossfade N] [--trim N]
  ///           [--cancel-at PERCENT] --export DIR [--quit]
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
      while !model.history.isLoaded || model.models.isEmpty || model.isBusy {
        try? await Task.sleep(for: .milliseconds(100))
      }
      model.timelines.load()
      if let input = value("--input"), let directory = value("--export") {
        // A file as the canvas takes it when dropped: its name and frames, then the Queue.
        do {
          let file = URL(fileURLWithPath: input)
          let composition = try await TimelineComposition.make(file: file)
          let method = value("--method").flatMap(ClipUpscale.Method.init(rawValue:)) ?? .system
          let upscale = TimelineUpscale(
            method: method, scale: value("--scale").flatMap(Int.init) ?? 2,
            variant: value("--variant").flatMap(FlashVSRFiles.Variant.init(rawValue:)) ?? .turbo,
            weights: value("--weights").flatMap(ReCaVSRFiles.Weights.init(rawValue:)) ?? .full)
          log("file: \(composition.frameCount) frames at \(composition.width)x\(composition.height), \(composition.framesPerSecond) fps")
          if let problem = ClipUpscale.problem(
            width: composition.width, height: composition.height, scale: upscale.scale,
            method: method, variant: upscale.variant, weights: upscale.weights)
          {
            log("FAIL \(problem)")
            return finish()
          }
          let url = URL(fileURLWithPath: directory).appending(path: "file-\(method.rawValue)-\(upscale.scale)x.mp4")
          let exportStarted = Date()
          model.queue(
            TimelineExportJob(
              composition: composition, upscale: upscale,
              title: file.deletingPathExtension().lastPathComponent, destination: url))
          while !model.queue.isEmpty {
            try? await Task.sleep(for: .milliseconds(200))
          }
          guard let job = model.queue.recent.first, case .exported(let written) = job.status, written == url else {
            log("FAIL \(model.queue.recent.first.map { "\($0.status)" } ?? "no job") \(model.errorMessage ?? "")")
            return finish()
          }
          log(String(format: "PASS exported %@ in %.1fs", url.path, Date().timeIntervalSince(exportStarted)))
        } catch {
          log("FAIL \(error as NSError)")
        }
        return finish()
      }
      let clip = value("--clip").flatMap(Int64.init).flatMap(model.history.item(tensorId:))
      guard var timeline = model.timelines.timelines.first, let directory = value("--export") else {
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
      let upscale = TimelineUpscale(
        method: method, scale: value("--scale").flatMap(Int.init) ?? (method == .system ? 4 : 2),
        variant: value("--variant").flatMap(FlashVSRFiles.Variant.init(rawValue:)) ?? .turbo,
        weights: value("--weights").flatMap(ReCaVSRFiles.Weights.init(rawValue:)) ?? .full)
      do {
        var files: [URL] = []
        for segment in layout.segments {
          files.append(try await model.history.videoFile(for: segment.item))
        }
        let composition: TimelineComposition
        if let clip, value("--trim") == nil {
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
          "timeline \(timeline.name): \(composition.frameCount) frames at \(composition.width)x\(composition.height), runs \(composition.runs), \(method.rawValue) \(upscale.scale)x to \(size.width)x\(size.height), estimate \(Int(upscale.estimatedSeconds(frames: composition.frameCount, width: composition.width, height: composition.height)))s"
        )
        let url = URL(fileURLWithPath: directory).appending(
          path: "\(clip == nil ? "timeline" : "clip")-\(method.rawValue)-\(upscale.scale)x.mp4")
        let exportStarted = Date()
        // Through the Queue, as Export Upscaled Video… runs it.
        model.queue(
          TimelineExportJob(
            composition: composition, upscale: upscale, title: timeline.name, destination: url))
        log("queued: \(model.queue.running.map { _ in "running" } ?? "waiting"), \(model.queue.waiting.count) waiting")
        var lastTenth = -1
        var cancelled = false
        while !model.queue.isEmpty {
          if model.queue.running?.export != nil, model.totalSteps > 0 {
            let tenth = model.step * 10 / model.totalSteps
            if tenth > lastTenth {
              lastTenth = tenth
              log("\(tenth * 10)% (status bar: \(model.phase))")
            }
            if let cancelAt = value("--cancel-at").flatMap(Int.init), !cancelled, tenth * 10 >= cancelAt {
              cancelled = true
              model.cancel()
            }
          }
          try? await Task.sleep(for: .milliseconds(200))
        }
        if cancelled {
          let status = model.queue.recent.first?.status
          log(
            status == .cancelled && !FileManager.default.fileExists(atPath: url.path)
              ? "PASS cancelling stopped the export and wrote nothing"
              : "FAIL after cancelling: \(status.map { "\($0)" } ?? "no job")")
          return finish()
        }
        guard let job = model.queue.recent.first, case .exported(let written) = job.status,
          written == url
        else {
          log("FAIL \(model.queue.recent.first.map { "\($0.status)" } ?? "no job") \(model.errorMessage ?? "")")
          return finish()
        }
        log(
          String(
            format: "PASS exported %@ in %.1fs, recent row: %@, took %@", url.path,
            Date().timeIntervalSince(exportStarted), "\(job.status)",
            job.elapsed.map { GenerationTime.text($0) } ?? "none"))
      } catch {
        log("FAIL \(error as NSError)")
      }
      finish()
    }
  }
}

extension Automation {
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
}

#endif
