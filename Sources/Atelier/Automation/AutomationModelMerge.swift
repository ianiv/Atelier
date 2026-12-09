#if os(macOS)
  @preconcurrency import _MediaGenerationKit
  import CoreGraphics
  @preconcurrency import Diffusion
  import Foundation
  import ImageIO
  @preconcurrency import ModelZoo
  @preconcurrency import NNC

  /// `--merge-lora-check --model FILE (--lora FILE[:W] | --lora-source FILE[:W])… --project NAME [--steps N]
  /// [--width W --height H] [--expect-db 30] [--prompt TEXT] [--zero-image] [--eight-bit-copy | --eight-bit-copy-only] [--base-eight-bit FILE]
  /// [--keep-outputs DIR] [--snapshot-dir D] [--quit]`
  /// checks Merge LoRAs into a Model end to end on real files, as PASS/FAIL lines.
  ///
  /// It works in a new temporary folder, added to the models folders for this run only (never the
  /// saved settings) and made the Add To folder. `--lora` names a LoRA already in a models folder;
  /// `--lora-source` imports a LoRA file into the temporary folder first, as the import sheet does.
  /// The weight after the colon defaults to 1. A quantized base ends the run at the preflight:
  /// Merge LoRAs… must be off for it and the merge must refuse to start (FAIL, exit 2; exit 1 if
  /// either isn't so). Otherwise: the preflight finds every LoRA fits; a merge
  /// cancelled at once leaves nothing; the merge runs through `ModelLibrary.startMerge`, as the
  /// sheet starts it, into the temporary folder, logging its time and peak memory; the file is
  /// within 5% of the estimate, listed with its `atelier_merge` recipe and the base's family, and
  /// offered in Create; with the base's default settings for every image (steps, size, sampler, shift, guidance;
  /// `--steps`, `--width` and `--height` override them) at one seed, the merged model without LoRAs makes nearly the same image as the base
  /// with them (PSNR at least `--expect-db`, 30 by default) and is closer to it than the base
  /// alone is; loading it leaves a merged file whose
  /// base keeps its weights in `-tensordata` as it was, with JIT Weights Loading too; a merge
  /// cancelled partway leaves no file; a merge at
  /// weight 0 of a sample of the weights gives them back bit for bit. `--zero-image` also merges
  /// the whole model at weight 0 and expects the base alone's image from it (PSNR at least
  /// `--expect-db`). `-performance.merge_lora 1` makes the runtime side merge its LoRAs at load,
  /// for comparing the two merges.
  ///
  /// `--eight-bit-copy` then makes the merged model's 8-bit copy (`eightBitCopyStep`) where its
  /// family has one. `--eight-bit-copy-only` makes no image with a full-precision model: it skips
  /// the images of the base, the merged model and `--zero-image`, and makes that step's images
  /// with the base's 8-bit copy; a family without an 8-bit copy then makes no image at all. `--keep-outputs DIR` (a temporary folder) moves the merged model, its copy and
  /// the folder's model list there instead of deleting them.
  ///
  /// The base and LoRA files are only read: their size, date and first MB's SHA-256 are taken
  /// before and after. Folder flags are refused unless they point into a temporary folder
  /// (`Automation.requireScratch`). Everything it writes is deleted at the end. A merged MiniMax H3
  /// Image is as large as the base twice over: use a Release build for it. With `--quit` it exits 1
  /// when any check failed, 2 when it couldn't start.
  extension Automation {
    static func mergeLoRACheck(_ model: CreateModel) {
      let args = CommandLine.arguments
      func value(_ name: String) -> String? {
        guard let index = args.firstIndex(of: name), index + 1 < args.count else { return nil }
        return args[index + 1]
      }
      func values(_ name: String) -> [String] {
        args.indices.filter { args[$0] == name && $0 + 1 < args.count }.map { args[$0 + 1] }
      }
      func split(_ spec: String) -> (String, Double) {
        guard let colon = spec.lastIndex(of: ":"), let weight = Double(spec[spec.index(after: colon)...]) else { return (spec, 1) }
        return (String(spec[..<colon]), weight)
      }
      let check = "--merge-lora-check"
      if namesModelsFolders {
        requireScratch([model.modelsDirectory] + model.additionalModelsDirectories, for: check)
      }
      if let addTo = value("-addModelsFolder") { requireScratch([addTo], for: check) }
      let keepDir = value("--keep-outputs").map { URL(fileURLWithPath: $0, isDirectory: true) }
      if let keepDir { requireScratch([keepDir.path], for: check) }
      let eightBitOnly = args.contains("--eight-bit-copy-only")
      let named = values("--lora").map(split)
      let sources = values("--lora-source").map(split)
      guard args.contains("--project"), let file = value("--model"), !(named.isEmpty && sources.isEmpty) else {
        print("FAIL \(check): pass --model FILE, --lora FILE[:W] or --lora-source FILE[:W], and --project NAME (a scratch project); nothing was changed")
        fflush(stdout)
        exit(2)
      }
      guard let folder = try? ScratchFolders.make("merge-check") else {
        print("FAIL \(check): couldn't make a temporary folder")
        fflush(stdout)
        exit(2)
      }
      requireScratch([folder.path], for: check)
      let snapshotDir = value("--snapshot-dir").map { URL(fileURLWithPath: $0, isDirectory: true) }
      Task { @MainActor in
        let started = Date()
        var failures = 0
        func log(_ message: String) {
          print(String(format: "[%7.2fs] ", Date().timeIntervalSince(started)) + message)
          fflush(stdout)
        }
        func expect(_ ok: Bool, _ message: String) {
          if !ok { failures += 1 }
          log("\(ok ? "PASS" : "FAIL") \(message)")
        }
        // What `--keep-outputs` keeps: the merged model, its 8-bit copy and the folder's model list.
        var keptFiles: [String] = []
        @MainActor func finish() {
          model.additionalModelsDirectories.removeAll { $0 == folder.path }
          if let keepDir, !keptFiles.isEmpty {
            try? FileManager.default.createDirectory(at: keepDir, withIntermediateDirectories: true)
            for name in keptFiles + [ModelRegistry.url(in: folder).lastPathComponent] {
              for suffix in ["", "-tensordata"] {
                let from = folder.appendingPathComponent(name + suffix)
                guard FileManager.default.fileExists(atPath: from.path) else { continue }
                do {
                  try FileManager.default.moveItem(at: from, to: keepDir.appendingPathComponent(name + suffix))
                  log("kept \(name + suffix) in \(keepDir.path)")
                } catch {
                  expect(false, "\(name + suffix) is kept in \(keepDir.path) (\(error.localizedDescription))")
                }
              }
            }
          }
          try? FileManager.default.removeItem(at: folder)
          log(failures > 0 ? "merge check: \(failures) failed" : "merge check: all passed")
          guard args.contains("--quit") else { return }
          // Registered after the app's own will-terminate work, so that still runs first.
          if failures > 0 { AppLifecycle.onWillTerminate { exit(1) } }
          AppLifecycle.quit()
        }
        guard let library = model.library else {
          expect(false, "the library is there")
          return finish()
        }
        while model.models.isEmpty || model.settings == nil || model.isBusy {
          try? await Task.sleep(for: .milliseconds(100))
        }
        for _ in 0..<60 where !model.models.contains(where: { $0.file == file }) || model.isReloadingModels {
          try? await Task.sleep(for: .milliseconds(500))
        }
        model.additionalModelsDirectories.append(folder.path)
        for _ in 0..<60 where !model.availableModelsDirectories.contains(folder.path) || model.isReloadingModels {
          if !model.isReloadingModels { await model.reloadModels() }
          try? await Task.sleep(for: .milliseconds(500))
        }
        await library.refresh()
        library.setAddFolder(folder)
        log("working in \(folder.path)")
        guard let base = library.catalog.first(where: { $0.file == file && $0.isDownloaded }),
              let basePath = ModelLibrary.files(of: file, in: library.directories).first?.path,
              let specification = ModelZoo.specificationForModel(file)
        else {
          expect(false, "\(file) is a downloaded model")
          return finish()
        }

        var loras = named.map { ModelLibrary.MergeLoRA(file: $0.0, weight: $0.1) }
        for (path, weight) in sources {
          let before = Set(library.loras.map(\.file))
          library.prepareImport([URL(fileURLWithPath: path)])
          library.runImports(version: specification.version.rawValue, asksH3: false)
          while library.isImporting { try? await Task.sleep(for: .milliseconds(100)) }
          guard let added = library.loras.first(where: { !before.contains($0.file) }) else {
            expect(false, "imported \(path) (\(library.errorMessage ?? "no LoRA added"))")
            return finish()
          }
          log("imported \((path as NSString).lastPathComponent) as \(added.file)")
          loras.append(ModelLibrary.MergeLoRA(file: added.file, weight: weight))
        }
        let loraPaths = loras.compactMap { ModelLibrary.files(of: $0.file, in: library.directories).first?.path }
        guard loraPaths.count == loras.count else {
          expect(false, "every LoRA is in a models folder (\(loras.map(\.file)))")
          return finish()
        }
        let watched = ([basePath, TensorData.externalStore(filePath: basePath)] + loraPaths)
          .filter { FileManager.default.fileExists(atPath: $0) }
        let before = watched.map(fingerprint)

        // Preflight.
        guard case .success(let preflight) = await library.preflightMerge(base, loras: loras) else {
          expect(false, "the preflight reads \(file) and the LoRAs")
          return finish()
        }
        for (lora, report) in zip(loras, preflight.reports) {
          log("\(lora.file) @\(lora.weight): \(report.kind.title), \(report.caption)")
        }
        log(
          "preflight: \(preflight.rows.count) of \(preflight.baseKeyCount) weights change (\(preflight.rows.filter(\.hasLoKr).count) from a LoKr), \(preflight.precision.title) base, about \(ModelsView.bytes(preflight.outputBytes))\(preflight.skipped.isEmpty ? "" : ", \(preflight.skipped.count) skipped")")
        guard preflight.isFullPrecision else {
          await refuseQuantizedBase(base, preflight: preflight, loras: loras, folder: folder, library: library, model: model)
          return
        }
        expect(preflight.reports.allSatisfy(\.fits) && preflight.touchesAnything, "every LoRA fits \(file)")
        expect(library.mergeUnavailableReason(base) == nil, "Merge LoRAs… is available for \(file) (\(library.mergeUnavailableReason(base) ?? "yes"))")
        expect(!preflight.isTrailerStore, "\(file) isn't a trailer store, which can't be merged into")
        guard preflight.touchesAnything, !preflight.isTrailerStore else { return finish() }
        let version = specification.version
        let inputs = library.mergeInputs(loras) ?? []

        // What the folder had before any merge: the imported LoRAs and the folder's Atelier file.
        let kept = Set((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
        @MainActor func leftovers() -> [String] {
          ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { !kept.contains($0) && !$0.hasPrefix(".") }
        }

        // Images of the base with the LoRAs at the runtime and alone, before anything is merged.
        let steps = value("--steps").flatMap(Int.init)
        let width = value("--width").flatMap(Int.init)
        let height = value("--height").flatMap(Int.init)
        let expected = value("--expect-db").flatMap(Double.init) ?? 30
        let triggers = loras.compactMap { lora in library.loras.first { $0.file == lora.file }?.prefix }.filter { !$0.isEmpty }
        model.seed = 1_234
        model.seedLocked = true
        model.styleID = nil
        model.negativePrompt = ""
        model.prompt =
          value("--prompt") ?? (triggers + ["a woman reading on a park bench in the afternoon, natural light, deep focus, sharp detail"]).joined(separator: " ")
        log("Merge LoRA setting: \(PerformanceSetting.mergeLoRA.value.map { $0 == 0 ? "off" : "on" } ?? "Automatic")")
        // Every run uses the settings of the first, the base's defaults (with its default preset),
        // changing only the model and the LoRAs: a merged file has no default preset of its own.
        // They're copied setting by setting onto the model's own configuration, which names the
        // model the run loads.
        var shared: PipelineConfiguration?
        @MainActor func run(_ label: String, file: String, loras: [ModelLibrary.MergeLoRA]) async -> CGImage? {
          await select(file, in: model)
          model.resetToModelDefaults(undoManager: nil)
          await waitForSettings(model)
          guard var settings = model.settings, model.selectedModel == file else {
            log("\(label): \(file) didn't load")
            return nil
          }
          if let shared {
            let changed = SettingsRegistry.all.filter { $0.get(settings) != $0.get(shared) }.map(\.id)
            if !changed.isEmpty { log("\(label): the base's settings differ from \(file)'s own in \(changed.joined(separator: ", "))") }
            for descriptor in SettingsRegistry.all { descriptor.set(&settings, descriptor.get(shared)) }
          } else {
            if let steps { settings.steps = steps }
            if let width { settings.width = width }
            if let height { settings.height = height }
            settings.strength = 1
            shared = settings
          }
          settings.loras = loras.map { LoRA(file: $0.file, weight: Float($0.weight), mode: .all) }
          model.settings = settings
          model.clearCanvas()
          model.canvasMode = .generate
          model.errorMessage = nil
          let previous = model.lastSavedStep
          let runStarted = Date()
          model.generate()
          try? await Task.sleep(for: .milliseconds(200))
          while model.isBusy { try? await Task.sleep(for: .milliseconds(100)) }
          guard let step = model.lastSavedStep, step != previous, let item = model.history.item(step) else {
            log("\(label): no step saved (\(model.errorMessage ?? "no error"))")
            return nil
          }
          let image = await model.history.image(for: item)
          log(
            String(
              format: "%@: %@, %d steps, %@, shift %.2f, guidance %.1f, in %.1fs", label, image.map { "\($0.width)x\($0.height)" } ?? "no image",
              settings.steps, "\(settings.sampler)", settings.shift, settings.guidanceScale, Date().timeIntervalSince(runStarted)))
          if let image, let snapshotDir {
            try? FileManager.default.createDirectory(at: snapshotDir, withIntermediateDirectories: true)
            let url = snapshotDir.appendingPathComponent(label.replacingOccurrences(of: " ", with: "-") + ".png")
            if let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) {
              CGImageDestinationAddImage(destination, image, nil)
              CGImageDestinationFinalize(destination)
            }
          }
          return image
        }
        // `--eight-bit-copy-only` makes no image with the full-precision models.
        let runtime = eightBitOnly ? nil : await run("base with LoRAs", file: file, loras: loras)
        let plain = eightBitOnly ? nil : await run("base alone", file: file, loras: [])

        // Cancelled at once: nothing written, nothing listed, no error.
        library.startMerge(base, loras: loras, name: "merge check cancelled", folder: folder, preflight: preflight)
        let cancelledOutput = library.merging?.output
        library.cancelMerge()
        while library.merging != nil { try? await Task.sleep(for: .milliseconds(50)) }
        expect(
          cancelledOutput != nil && library.mergeError == nil && leftovers().isEmpty
            && library.mergeRecord(of: cancelledOutput ?? "") == nil,
          "a merge cancelled at once leaves nothing (\(leftovers()), \(library.mergeError ?? "no error"))")

        // The merge, as the sheet starts it.
        let name = ModelMerge.defaultName(
          base: base.name, loras: loras.map { lora in library.loras.first { $0.file == lora.file }?.name ?? lora.file },
          family: ModelZoo.humanReadableNameForVersion(version))
        let mergeStarted = Date()
        let footprintBefore = footprint().now
        var peak: UInt64 = 0
        library.startMerge(base, loras: loras, name: name, folder: folder, preflight: preflight)
        guard let output = library.merging?.output else {
          expect(false, "the merge starts (\(library.mergeError ?? "no reason"))")
          return finish()
        }
        log("merging into \(output)\(library.mergeCanClone(base, into: folder) ? " (a clone of the base)" : " (a copy of the base)")")
        // Each stage, and the merging in tenths.
        var lastStage: (ModelMerge.Progress.Stage, Int)?
        while let running = library.merging {
          peak = max(peak, footprint().now)
          if let progress = running.progress {
            let stage = (progress.stage, progress.stage == .merging ? Int(progress.fraction * 10) : 0)
            if lastStage.map({ $0 != stage }) ?? true {
              lastStage = stage
              log(running.stageText)
            }
          }
          try? await Task.sleep(for: .milliseconds(250))
        }
        let seconds = Date().timeIntervalSince(mergeStarted)
        let outputPath = folder.appendingPathComponent(output).path
        let size = [outputPath, TensorData.externalStore(filePath: outputPath)].reduce(Int64(0)) { total, path in
          total + (((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.int64Value ?? 0)
        }
        log(
          String(
            format: "merged in %.1fs; memory footprint %@ before, at most %@ while merging (%@ more)", seconds,
            ModelsView.bytes(Int64(footprintBefore)), ModelsView.bytes(Int64(peak)), ModelsView.bytes(Int64(peak) - Int64(footprintBefore))))
        expect(library.mergeError == nil && size > 0, "the merge finished (\(library.mergeError ?? "no error"))")
        guard library.mergeError == nil else { return finish() }
        let estimateError = abs(Double(size) / Double(preflight.outputBytes) - 1)
        expect(
          estimateError <= 0.05,
          String(format: "the file is %@, within 5%% of the estimate %@ (%.1f%%)", ModelsView.bytes(size), ModelsView.bytes(preflight.outputBytes), estimateError * 100))
        expect(output.hasSuffix("_" + ModelMerge.fileSuffix), "it's named as a full-precision model (\(output))")
        expect(!FileManager.default.fileExists(atPath: ModelMerge.partialPath(for: outputPath)), "no partial file is left")

        let entry = ((try? ModelRegistry.read(folder: folder)) ?? nil)?.models.first { $0.file == output }
        let record = entry.flatMap(ModelMerge.Record.init(entry:))
        expect(entry?["name"] == .string(name) && entry?[ModelRegistry.originKey] == .string("imported"), "the folder's Atelier file lists it by name")
        expect(
          record?.base == file && record?.loras.map(\.file) == loras.map(\.file) && record?.loras.map(\.weight) == loras.map(\.weight),
          "its atelier_merge recipe names the base, the LoRAs and their weights (\(record.map { "\($0)" } ?? "none"))")
        let merged = ModelZoo.specificationForModel(output)
        expect(
          merged?.version == specification.version && merged?.modifier == specification.modifier
            && merged?.textEncoder == specification.textEncoder && merged?.autoencoder == specification.autoencoder,
          "the merged model has the base's family, modifier, text encoder and VAE")
        expect(library.mergeRecord(of: output) == record && record != nil, "the Models screen reads its recipe")
        await model.refreshModelList()
        for _ in 0..<40 where !model.models.contains(where: { $0.file == output }) { try? await Task.sleep(for: .milliseconds(250)) }
        expect(model.models.contains { $0.file == output }, "Create offers the merged model")
        expect(!library.isInstalledH3Image(library.catalog.first { $0.file == output } ?? base) || version != .minimaxH3Image, "a merged H3 Image isn't taken for an install")
        keptFiles.append(output)

        // Loading leaves the merged file as written, with JIT Weights Loading too: a base whose
        // weights are in `-tensordata` gives a merged file that keeps them there
        // (`TensorData.externalStoreExists`), so a JIT load doesn't rewrite it.
        let mergedFiles = [outputPath, TensorData.externalStore(filePath: outputPath)]
        let mergedBefore = mergedFiles.map(fingerprint)
        let baseIsExternal = TensorData.externalStoreExists(filePath: basePath)
        expect(
          !baseIsExternal || TensorData.externalStoreExists(filePath: outputPath),
          "the merged file keeps its weights in -tensordata as the base does (\(baseIsExternal ? "it does" : "it doesn't"))")
        if !eightBitOnly {
          let mergedImage = await run("merged", file: output, loras: [])
          if baseIsExternal {
            expect(mergedFiles.map(fingerprint) == mergedBefore, "loading the merged model leaves its files as they were")
          } else {
            log("the base keeps its weights in the SQLite file, so a JIT load may rewrite the merged file as it would the base (\(mergedFiles.map(fingerprint) == mergedBefore ? "unchanged" : "rewritten"))")
          }
          if let runtime, let mergedImage, let psnr = peakSignalToNoise(runtime, mergedImage) {
            expect(psnr >= expected, String(format: "the merged model makes the base with LoRAs' image (PSNR %.1f dB, at least %.0f expected)", psnr, expected))
            if let plain, let alone = peakSignalToNoise(plain, mergedImage) {
              expect(alone < psnr, String(format: "and is closer to it than to the base alone's (%.1f dB)", alone))
            }
          } else {
            expect(false, "the base with LoRAs and the merged model both made an image")
          }
        }

        // A merge cancelled partway, and one at weight 0, in the engine's turn as the library runs them.
        let engine = model.engine
        let sample = sampled(preflight.rows, count: 24)
        let cancelledPath = folder.appendingPathComponent("cancelled_f16.ckpt").path
        let zeroPath = folder.appendingPathComponent("zero_f16.ckpt").path
        let zero = inputs.map { ModelMerge.LoRAInput(path: $0.path, weight: 0, isLoHa: $0.isLoHa) }
        let reduced = {
          var reduced = preflight
          reduced.rows = sample
          return reduced
        }()
        let partway: Result<Void, Error> = await Result {
          try await engine.mergingModel { _ in
            var weights = 0
            try ModelMerge.merge(
              base: basePath, loras: inputs, preflight: preflight, version: version, to: cancelledPath,
              progress: { if $0.stage == .merging { weights = Int($0.done) } }, isCancelled: { weights >= 2 })
          }
        }
        let cancelledFiles = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasPrefix("cancelled_") }
        expect(
          (partway.error as? ModelMerge.MergeError) == .cancelled && cancelledFiles.isEmpty,
          "a merge cancelled partway leaves no file (\(partway.error.map { "\($0)" } ?? "finished"), \(cancelledFiles))")
        let zeroResult: Result<Void, Error> = await Result {
          try await engine.mergingModel { _ in
            try ModelMerge.merge(base: basePath, loras: zero, preflight: reduced, version: version, to: zeroPath)
          }
        }
        if case .failure(let error) = zeroResult {
          expect(false, "the merge at weight 0 ran (\(error))")
        } else {
          let differences = await Task.detached { rowDifferences(sample, base: basePath, other: zeroPath) }.value
          expect(
            differences.count == sample.count && differences.allSatisfy { $0 == 0 },
            String(format: "at weight 0, %d sampled weights are as they were, bit for bit (worst %.3g)", differences.count, differences.max() ?? -1))
          MOSSImporter.removeStore(zeroPath)
        }

        // `--zero-image`: the whole model merged at weight 0, every changed weight rewritten as a
        // merge writes it, must make the base alone's image.
        if args.contains("--zero-image"), !eightBitOnly {
          let zeroFile = "mergecheck_zero_\(ModelMerge.fileSuffix)"
          let zeroWhole = folder.appendingPathComponent(zeroFile).path
          let written: Result<Void, Error> = await Result {
            try await engine.mergingModel { _ in
              try ModelMerge.merge(base: basePath, loras: zero, preflight: preflight, version: version, to: zeroWhole)
            }
          }
          var copy = specification
          copy.file = zeroFile
          copy.name = "merge check at weight 0"
          var failure = written.error
          if failure == nil {
            do {
              let entry = try ModelRegistry.entry(copy)
              try ModelLibrary.editRegistry(in: folder) { $0.upsert(entry, .model, origin: "imported") }
            } catch {
              failure = error
            }
          }
          if let error = failure {
            expect(false, "the whole model merged at weight 0 is written and listed (\(error))")
          } else {
            await library.afterChange()
            let image = await run("merged at weight 0", file: zeroFile, loras: [])
            if let plain, let image, let psnr = peakSignalToNoise(plain, image) {
              expect(
                psnr >= expected,
                String(format: "the whole model merged at weight 0 makes the base alone's image (PSNR %.1f dB, at least %.0f expected)", psnr, expected))
            } else {
              expect(false, "the base alone and the model merged at weight 0 both made an image")
            }
          }
          MOSSImporter.removeStore(zeroWhole)
        }

        if args.contains("--eight-bit-copy") || eightBitOnly, let copy = await eightBitCopyStep(
          merged: output, base: base, loras: loras, folder: folder, library: library, model: model,
          baseEightBit: value("--base-eight-bit"), runtime: runtime, plain: plain, expect: expect, log: log, run: { label, file, loras in
            await run(label, file: file, loras: loras)
          })
        {
          keptFiles.append(copy)
        }

        if !eightBitOnly { await select(file, in: model) }
        expect(watched.map(fingerprint) == before, "the base and LoRA files are unchanged")
        finish()
      }
    }

    /// A quantized base: Merge LoRAs… is off with the reason, and the merge refuses to start. The
    /// check can't run on it, so it ends here, with nothing changed: exit 2 when refused as it
    /// should be, 1 when not.
    @MainActor private static func refuseQuantizedBase(
      _ base: MediaGenerationResolvedModel, preflight: ModelMerge.Preflight, loras: [ModelLibrary.MergeLoRA], folder: URL,
      library: ModelLibrary, model: CreateModel
    ) async -> Never {
      let format = preflight.precision.title
      await library.readMergeBasePrecisions([base])
      let reason = library.mergeUnavailableReason(base)
      library.startMerge(base, loras: loras, name: "merge check", folder: folder, preflight: preflight)
      let started = library.merging != nil
      if started { library.cancelMerge() }
      while library.merging != nil { try? await Task.sleep(for: .milliseconds(50)) }
      let expected = ModelMerge.quantizedReason(format)
      let refused = !started && reason == expected && library.mergeError == expected
      model.additionalModelsDirectories.removeAll { $0 == folder.path }
      try? FileManager.default.removeItem(at: folder)
      if refused {
        print("FAIL --merge-lora-check: \(base.file) is \(format), and LoRAs are merged only into full-precision models. Merge LoRAs… is off (\"\(expected)\") and the merge refused to start. Nothing was changed.")
      } else {
        print("FAIL --merge-lora-check: \(base.file) is \(format), but Merge LoRAs… didn't refuse it (\(reason ?? "available"); \(started ? "the merge started" : library.mergeError ?? "no error")).")
      }
      fflush(stdout)
      exit(refused ? 2 : 1)
    }

    /// `--eight-bit-copy`: the merged model gets its family's Make 8-bit Copy (8-bit SH for MiniMax
    /// H3 Image, 8-bit S for the others that have one), made as Models makes it, and the copy keeps
    /// the recipe. Then three images at the same settings: (b) the base's 8-bit copy with the LoRAs
    /// at the runtime, (c) the base alone (the full one if it made an image, else its 8-bit copy)
    /// and (a) the merged model's copy, which must be closer to (b) than to (c). The base's copy is
    /// `--base-eight-bit FILE`, else one made the same way into the temporary folder; without
    /// either the full base with the LoRAs stands in for (b). Returns the copy's file.
    @MainActor private static func eightBitCopyStep(
      merged: String, base: MediaGenerationResolvedModel, loras: [ModelLibrary.MergeLoRA], folder: URL, library: ModelLibrary,
      model _: CreateModel, baseEightBit: String?, runtime: CGImage?, plain: CGImage?, expect: (Bool, String) -> Void,
      log: (String) -> Void, run: (String, String, [ModelLibrary.MergeLoRA]) async -> CGImage?
    ) async -> String? {
      let version = ModelZoo.specificationForModel(merged)?.version
      guard let format = ModelLibrary.offeredEightBitFormats(version, merged: true).last else {
        log("8-bit copy: \(version.map { ModelZoo.humanReadableNameForVersion($0) } ?? "this family") has no Make 8-bit Copy, so there's no copy to check")
        return nil
      }
      @MainActor func copy(_ source: MediaGenerationResolvedModel, _ label: String) async -> String? {
        let output = ModelLibrary.eightBitFile(for: source.file, format)
        let started = Date()
        library.make8BitCopy(source, format)
        try? await Task.sleep(for: .milliseconds(200))
        while library.quantizing[output] != nil { try? await Task.sleep(for: .milliseconds(500)) }
        let path = folder.appendingPathComponent(output).path
        let listed = library.catalog.contains { $0.file == output && $0.isDownloaded } && FileManager.default.fileExists(atPath: path)
        let size = [path, TensorData.externalStore(filePath: path)].reduce(Int64(0)) { total, path in
          total + (((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.int64Value ?? 0)
        }
        expect(
          listed,
          String(
            format: "%@: the %@ copy %@ is written and listed in %.0fs, %@ (%@)", label, format.title, output, Date().timeIntervalSince(started),
            ModelsView.bytes(size), library.errorMessage ?? "no error"))
        return listed ? output : nil
      }
      guard let mergedModel = library.catalog.first(where: { $0.file == merged }) else {
        expect(false, "the merged model is in Models")
        return nil
      }
      expect(library.canMake8BitCopy(mergedModel, format), "Models offers Make \(format.title) Copy for the merged model")
      guard let mergedCopy = await copy(mergedModel, "merged model") else { return nil }
      let record = library.mergeRecord(of: mergedCopy)
      expect(record != nil && record == library.mergeRecord(of: merged), "the \(format.title) copy keeps the merge recipe")

      var baseCopy = baseEightBit
      if baseCopy == nil, library.canMake8BitCopy(base, format) { baseCopy = await copy(base, "base") }
      if let file = baseCopy, !library.catalog.contains(where: { $0.file == file && $0.isDownloaded }) {
        expect(false, "\(file) is a downloaded model")
        baseCopy = nil
      }
      var reference: (label: String, image: CGImage?) = ("the full base with LoRAs", runtime)
      var alone: (label: String, image: CGImage?) = ("the full base alone", plain)
      if let baseCopy {
        reference = ("the base's \(format.title) copy with LoRAs", await run("base \(format.title) with LoRAs", baseCopy, loras))
        if plain == nil { alone = ("the base's \(format.title) copy alone", await run("base \(format.title) alone", baseCopy, [])) }
      } else {
        log("8-bit copy: no \(format.title) copy of the base (pass --base-eight-bit FILE), so the full base with LoRAs stands in")
      }
      let image = await run("merged \(format.title)", mergedCopy, [])
      guard let image, let referenceImage = reference.image, let aloneImage = alone.image,
            let closeness = peakSignalToNoise(referenceImage, image), let apart = peakSignalToNoise(aloneImage, image)
      else {
        expect(false, "the merged model's \(format.title) copy, \(reference.label) and \(alone.label) all made an image")
        return mergedCopy
      }
      if let gap = peakSignalToNoise(referenceImage, aloneImage) {
        log(String(format: "%@ vs %@: PSNR %.1f dB", reference.label, alone.label, gap))
      }
      if let runtime, referenceImage !== runtime, let full = peakSignalToNoise(runtime, image) {
        log(String(format: "merged %@ vs the full base with LoRAs: PSNR %.1f dB", format.title, full))
      }
      expect(
        closeness > apart,
        String(
          format: "the merged model's %@ copy is closer to %@ (PSNR %.1f dB) than to %@ (%.1f dB)", format.title, reference.label, closeness,
          alone.label, apart))
      return mergedCopy
    }

    /// `count` rows spread evenly through `rows` (sorted by key, so across the model's depth).
    private nonisolated static func sampled(_ rows: [ModelMerge.Row], count: Int) -> [ModelMerge.Row] {
      let sorted = rows.sorted { $0.key < $1.key }
      guard sorted.count > count else { return sorted }
      return (0..<count).map { sorted[$0 * (sorted.count - 1) / (count - 1)] }
    }

    /// The largest difference of each of `rows` in `other` from `base`'s, both decoded.
    private nonisolated static func rowDifferences(_ rows: [ModelMerge.Row], base: String, other: String) -> [Float] {
      var result: [Float] = []
      let graph = DynamicGraph()
      _ = graph.openStore(base, flags: .readOnly, externalStore: TensorData.externalStore(filePath: base)) { baseStore in
        _ = graph.openStore(other, flags: .readOnly, externalStore: TensorData.externalStore(filePath: other)) { otherStore in
          for row in rows {
            guard let a = floats(baseStore, row.key), let b = floats(otherStore, row.key), a.count == b.count else { continue }
            result.append(zip(a, b).reduce(0) { max($0, abs($1.0 - $1.1)) })
          }
        }
      }
      return result
    }

    private nonisolated static func floats(_ store: DynamicGraph.Store, _ key: String) -> [Float]? {
      store.read(key, kind: .CPU, codec: ModelMerge.readCodec).map { Tensor<Float>(from: $0) }.map { tensor in
        tensor.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
      }
    }
  }

  fileprivate extension Result where Failure == Error {
    init(_ body: () async throws -> Success) async {
      do {
        self = .success(try await body())
      } catch {
        self = .failure(error)
      }
    }

    var error: Error? {
      if case .failure(let error) = self { return error }
      return nil
    }
  }
#endif
