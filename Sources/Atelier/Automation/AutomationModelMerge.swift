#if os(macOS)
  @preconcurrency import _MediaGenerationKit
  import CoreGraphics
  @preconcurrency import Diffusion
  import Foundation
  import ImageIO
  @preconcurrency import ModelZoo
  @preconcurrency import NNC
  import Synchronization

  /// `--merge-lora-check --model FILE (--lora FILE[:W] | --lora-source FILE[:W])… --project NAME [--steps N]
  /// [--width 512 --height 512] [--expect-db 30] [--prompt TEXT] [--zero-image] [--precision-report] [--snapshot-dir D] [--quit]`
  /// checks Merge LoRAs into a Model end to end on real files, as PASS/FAIL lines.
  ///
  /// It works in a new temporary folder, added to the models folders for this run only (never the
  /// saved settings) and made the Add To folder. `--lora` names a LoRA already in a models folder;
  /// `--lora-source` imports a LoRA file into the temporary folder first, as the import sheet does.
  /// The weight after the colon defaults to 1. Then: the preflight finds every LoRA fits; a merge
  /// cancelled at once leaves nothing; the merge runs through `ModelLibrary.startMerge`, as the
  /// sheet starts it, into the temporary folder, logging its time and peak memory; the file is
  /// within 5% of the estimate, listed with its `atelier_merge` recipe and the base's family, and
  /// offered in Create; with the base's default settings for every image (`--steps` overrides its
  /// steps) at one seed, the merged model without LoRAs makes nearly the same image as the base
  /// with them (PSNR at least `--expect-db`: 30 by default, 18 for a quantized base's mixed
  /// output) and is closer to it than the base alone is; loading it leaves a merged file whose
  /// base keeps its weights in `-tensordata` as it was, with JIT Weights Loading too; a merge
  /// cancelled partway leaves no file; a merge at
  /// weight 0 of a sample of the weights gives them back as they were. `--zero-image` also merges
  /// the whole model at weight 0 and expects the base alone's image from it (PSNR at least
  /// `--expect-db`). `-performance.merge_lora 1` makes the runtime side merge its LoRAs at load,
  /// for comparing the two merges.
  ///
  /// `--precision-report` (for a quantized base) prints, for a sample of the merged weights, how
  /// much of each change (Δ) survives three ways of storing it: full precision (what the merge
  /// writes), re-quantized to the base's format with round to nearest, and re-quantized with
  /// dithered rounding (uniform noise of one step, in the format's rotated domain for 8-bit SH):
  /// retention ⟨W − W_base, Δ⟩ / ‖Δ‖² and residual ‖W − W_base − Δ‖ / ‖Δ‖, read back from a store.
  /// The grid check says how well the simulated format matches the codec (0 is exact). Then it
  /// writes both re-quantized models whole and compares their images with the base and LoRAs'.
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
        @MainActor func finish() {
          model.additionalModelsDirectories.removeAll { $0 == folder.path }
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
          "preflight: \(preflight.rows.count) of \(preflight.baseKeyCount) weights change (\(preflight.rows.filter(\.hasLoKr).count) from a LoKr), \(preflight.precision.title) base, output \(preflight.output.rawValue), about \(ModelsView.bytes(preflight.outputBytes))\(preflight.skipped.isEmpty ? "" : ", \(preflight.skipped.count) skipped")")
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
        let width = value("--width").flatMap(Int.init) ?? 512
        let height = value("--height").flatMap(Int.init) ?? 512
        // A quantized base's mixed output computes its changed weights in FP16 where the base runs
        // them quantized, which alone takes MiniMax H3 Image 8-bit SH to about 21 dB at weight 0.
        let expected = value("--expect-db").flatMap(Double.init) ?? (preflight.output == .mixed ? 18 : 30)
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
            settings.width = width
            settings.height = height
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
              format: "%@: %@, %d steps, %@, guidance %.1f, in %.1fs", label, image.map { "\($0.width)x\($0.height)" } ?? "no image", settings.steps,
              "\(settings.sampler)", settings.guidanceScale, Date().timeIntervalSince(runStarted)))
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
        let runtime = await run("base with LoRAs", file: file, loras: loras)
        let plain = await run("base alone", file: file, loras: [])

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
        let name = "merge check"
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
        expect(output.hasSuffix(preflight.output == .mixed ? "_f16mix.ckpt" : "_f16.ckpt"), "it's named for its precision (\(output))")
        expect(!FileManager.default.fileExists(atPath: ModelMerge.partialPath(for: outputPath)), "no partial file is left")

        let entry = ((try? ModelRegistry.read(folder: folder)) ?? nil)?.models.first { $0.file == output }
        let record = entry.flatMap(ModelMerge.Record.init(entry:))
        expect(entry?["name"] == .string(name) && entry?[ModelRegistry.originKey] == .string("imported"), "the folder's Atelier file lists it by name")
        expect(
          record?.base == file && record?.loras.map(\.file) == loras.map(\.file) && record?.loras.map(\.weight) == loras.map(\.weight)
            && record?.output == preflight.output,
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

        // Loading leaves the merged file as written, with JIT Weights Loading too: a base whose
        // weights are in `-tensordata` gives a merged file that keeps them there
        // (`TensorData.externalStoreExists`), so a JIT load doesn't rewrite it.
        let mergedFiles = [outputPath, TensorData.externalStore(filePath: outputPath)]
        let mergedBefore = mergedFiles.map(fingerprint)
        let baseIsExternal = TensorData.externalStoreExists(filePath: basePath)
        expect(
          !baseIsExternal || TensorData.externalStoreExists(filePath: outputPath),
          "the merged file keeps its weights in -tensordata as the base does (\(baseIsExternal ? "it does" : "it doesn't"))")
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
          let exact = differences.filter(\.exactExpected)
          expect(
            !differences.isEmpty && differences.allSatisfy(\.withinRounding) && exact.allSatisfy { $0.maxDifference == 0 },
            String(
              format: "at weight 0, %d sampled weights are as they were (%d full precision ones bit for bit; worst %.3g)", differences.count,
              exact.count, differences.map(\.maxDifference).max() ?? -1))
          MOSSImporter.removeStore(zeroPath)
        }

        // `--zero-image`: the whole model merged at weight 0, every changed weight rewritten as a
        // merge writes it, must make the base alone's image.
        if args.contains("--zero-image") {
          let zeroFile = "mergecheck_zero_\(preflight.output.fileSuffix)"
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

        if args.contains("--precision-report") {
          await precisionReport(
            base: basePath, inputs: inputs, preflight: preflight, version: version, sample: sample, merged: outputPath,
            folder: folder, specification: specification, library: library, engine: engine, log: log
          ) { label, file in
            await run(label, file: file, loras: [])
          } compare: { label, image in
            guard let runtime, let image, let psnr = peakSignalToNoise(runtime, image) else {
              return log("\(label): no image to compare")
            }
            log(String(format: "%@ vs the base with LoRAs: PSNR %.2f dB", label, psnr))
          }
        }

        await select(file, in: model)
        expect(watched.map(fingerprint) == before, "the base and LoRA files are unchanged")
        finish()
      }
    }

    /// `count` rows spread evenly through `rows` (sorted by key, so across the model's depth).
    private nonisolated static func sampled(_ rows: [ModelMerge.Row], count: Int) -> [ModelMerge.Row] {
      let sorted = rows.sorted { $0.key < $1.key }
      guard sorted.count > count else { return sorted }
      return (0..<count).map { sorted[$0 * (sorted.count - 1) / (count - 1)] }
    }

    private nonisolated struct RowDifference: Sendable {
      var key: String
      var maxDifference: Float
      /// Stored uncompressed in the base, in the type the merge writes, so written back bit for bit.
      var exactExpected: Bool
      /// Within an FP16 rounding of the base's value.
      var withinRounding: Bool
    }

    /// How far each of `rows` in `other` is from `base`'s, both decoded.
    private nonisolated static func rowDifferences(_ rows: [ModelMerge.Row], base: String, other: String) -> [RowDifference] {
      var result: [RowDifference] = []
      let graph = DynamicGraph()
      _ = graph.openStore(base, flags: .readOnly, externalStore: TensorData.externalStore(filePath: base)) { baseStore in
        _ = graph.openStore(other, flags: .readOnly, externalStore: TensorData.externalStore(filePath: other)) { otherStore in
          for row in rows {
            let codec = storageCodec(baseStore.codec(for: row.key))
            guard let a = floats(baseStore, row.key), let b = floats(otherStore, row.key), a.count == b.count else { continue }
            var worst: Float = 0
            var rounded = true
            for index in a.indices {
              let difference = abs(a[index] - b[index])
              worst = max(worst, difference)
              if difference > abs(a[index]) * 0x1p-11 + 0x1p-24 { rounded = false }
            }
            result.append(RowDifference(key: row.key, maxDifference: worst, exactExpected: codec.isEmpty && row.dataType == row.outputDataType, withinRounding: rounded))
          }
        }
      }
      return result
    }

    private nonisolated static func floats(_ store: DynamicGraph.Store, _ key: String) -> [Float]? {
      store.read(key, kind: .CPU, codec: [.q6p, .q8p, .ezm7, .i8x, .externalData]).map { Tensor<Float>(from: $0) }.map { tensor in
        tensor.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
      }
    }

    // MARK: - Precision report

    /// The base's codec for a row, without the flags that only say where its data lives.
    private nonisolated static func storageCodec(_ codec: DynamicGraph.Store.Codec?) -> DynamicGraph.Store.Codec {
      (codec ?? []).subtracting([.externalData, .externalData(.mmap), .externalOnDemand, .jit])
    }

    /// Whether `codec` is plain row-wise int8 (8-bit S), and whether it rotates by H256 (8-bit SH):
    /// the formats dithered rounding is simulated for.
    private nonisolated static func rowwiseInt8(_ codec: DynamicGraph.Store.Codec) -> (isRowwise: Bool, rotates: Bool) {
      let codec = codec.subtracting(.ezm7)
      if codec == .i8x { return (true, false) }
      if codec == .i8x(.hadamard256) { return (true, true) }
      return (false, false)
    }

    /// The orthonormal Walsh–Hadamard transform of each 256 values of `values` (its own inverse).
    private nonisolated static func hadamard256(_ values: inout [Float]) {
      let scale: Float = 1 / 16
      values.withUnsafeMutableBufferPointer { buffer in
        var start = 0
        while start + 256 <= buffer.count {
          var span = 1
          while span < 256 {
            var block = start
            while block < start + 256 {
              for index in block..<(block + span) {
                let a = buffer[index]
                let b = buffer[index + span]
                buffer[index] = a + b
                buffer[index + span] = a - b
              }
              block += span * 2
            }
            span *= 2
          }
          for index in start..<(start + 256) { buffer[index] *= scale }
          start += 256
        }
      }
    }

    /// `merged` quantized to row-wise int8 (rotated first for 8-bit SH) with dithered rounding: in
    /// each row a step of max/127, uniform noise of one step added before rounding. `reference`, the
    /// same values through the codec with round to nearest, gives the grid check: how far its
    /// values sit from that grid, in steps (0 when the simulated format is the codec's).
    private nonisolated static func dithered(
      _ merged: [Float], columns: Int, rotates: Bool, reference: [Float]?, generator: inout SystemRandomNumberGenerator
    ) -> (values: [Float], gridError: Float?) {
      var values = merged
      var nearest = reference
      if rotates {
        hadamard256(&values)
        if nearest != nil { hadamard256(&nearest!) }
      }
      var gridError: Float = 0
      let rows = values.count / max(columns, 1)
      for row in 0..<rows {
        let range = (row * columns)..<((row + 1) * columns)
        let largest = values[range].reduce(Float(0)) { max($0, abs($1)) }
        guard largest > 0 else { continue }
        let step = largest / 127
        if let nearest {
          let codecLargest = nearest[range].reduce(Float(0)) { max($0, abs($1)) }
          let codecStep = codecLargest / 127
          if codecStep > 0 {
            for index in range { gridError = max(gridError, abs(nearest[index] / codecStep - (nearest[index] / codecStep).rounded())) }
          }
        }
        for index in range {
          let noise = Float.random(in: -0.5..<0.5, using: &generator)
          values[index] = min(127, max(-127, (values[index] / step + noise).rounded())) * step
        }
      }
      if rotates { hadamard256(&values) }
      return (values, reference == nil ? nil : gridError)
    }

    private nonisolated struct Survival {
      var retention: Double
      var residual: Double
    }

    /// How much of `delta` the stored `written` keeps over `original`.
    private nonisolated static func survival(original: [Float], delta: [Float], written: [Float]) -> Survival {
      var dot = 0.0
      var deltaSquares = 0.0
      var residualSquares = 0.0
      for index in delta.indices {
        let change = Double(written[index]) - Double(original[index])
        let d = Double(delta[index])
        dot += change * d
        deltaSquares += d * d
        residualSquares += (change - d) * (change - d)
      }
      guard deltaSquares > 0 else { return Survival(retention: 1, residual: 0) }
      return Survival(retention: dot / deltaSquares, residual: (residualSquares / deltaSquares).squareRoot())
    }

    private nonisolated static func array(_ tensor: Tensor<Float>) -> [Float] {
      tensor.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }

    private nonisolated static func tensor(_ values: [Float], shape: [Int]) -> Tensor<Float16> {
      var result = Tensor<Float16>(.CPU, format: .NCHW, shape: TensorShape(shape))
      result.withUnsafeMutableBytes { bytes in
        let pointer = bytes.bindMemory(to: Float16.self)
        for index in values.indices { pointer[index] = Float16(values[index]) }
      }
      return result
    }

    @MainActor private static func precisionReport(
      base: String, inputs: [ModelMerge.LoRAInput], preflight: ModelMerge.Preflight, version: ModelVersion,
      sample: [ModelMerge.Row], merged: String, folder: URL, specification: ModelZoo.Specification, library: ModelLibrary,
      engine: GenerationEngine, log: @escaping (String) -> Void,
      generate: (String, String) async -> CGImage?, compare: (String, CGImage?) -> Void
    ) async {
      guard preflight.precision.isQuantized else {
        return log("precision report: \(preflight.precision.title) base, so there's nothing to re-quantize")
      }
      log("precision report: \(sample.count) sampled weights of \(preflight.rows.count), \(preflight.precision.title) base")
      let scratch = folder.appendingPathComponent("precision-scratch.sqlite3").path
      // In the engine's turn, as merges run: ccv's Metal kernel cache is filled from one thread.
      let collected = Mutex<[String]>([])
      let reported: Result<Void, Error> = await Result { try await engine.mergingModel { _ in
        var lines: [String] = []
        var generator = SystemRandomNumberGenerator()
        var totals: [String: [Survival]] = [:]
        let graph = DynamicGraph()
        _ = graph.openStore(base, flags: .readOnly, externalStore: TensorData.externalStore(filePath: base)) { baseStore in
          _ = graph.openStore(merged, flags: .readOnly, externalStore: TensorData.externalStore(filePath: merged)) { mergedStore in
            _ = graph.openStore(scratch) { scratchStore in
              try? ModelMerge.eachMergedRow(base: base, loras: inputs, rows: sample, version: version, graph: graph) { _, row, original, value in
                guard let originalTensor = original() else { return }
                let w = array(originalTensor)
                let m = array(value)
                let delta = zip(m, w).map { $0 - $1 }
                let columns = row.shape.dropFirst().reduce(1, *)
                let codec = storageCodec(baseStore.codec(for: row.key))
                let norm = (w.reduce(0.0) { $0 + Double($1) * Double($1) }).squareRoot()
                let deltaNorm = (delta.reduce(0.0) { $0 + Double($1) * Double($1) }).squareRoot()
                var parts = [String(format: "%@ %@ |Δ|/|W| %.4f", row.key, codec.isEmpty ? "full" : "codec \(codec.rawValue)", norm > 0 ? deltaNorm / norm : 0)]
                func record(_ label: String, _ written: [Float]) {
                  let result = survival(original: w, delta: delta, written: written)
                  totals[label, default: []].append(result)
                  parts.append(String(format: "%@ %.3f/%.3f", label, result.retention, result.residual))
                }
                if let stored = floats(mergedStore, row.key) { record("mixed", stored) }
                guard !codec.isEmpty else {
                  lines.append(parts.joined(separator: "  "))
                  return
                }
                try? scratchStore.write(row.key, tensor: tensor(m, shape: row.shape), strict: true, codec: codec)
                let nearest = floats(scratchStore, row.key)
                if let nearest { record("rtn", nearest) }
                let format = rowwiseInt8(codec)
                if format.isRowwise {
                  let (values, gridError) = dithered(m, columns: columns, rotates: format.rotates, reference: nearest, generator: &generator)
                  try? scratchStore.write(row.key, tensor: tensor(values, shape: row.shape), strict: true, codec: codec)
                  if let stored = floats(scratchStore, row.key) { record("dithered", stored) }
                  parts.append(String(format: "grid %.3f", gridError ?? -1))
                }
                lines.append(parts.joined(separator: "  "))
              }
            }
          }
        }
        for label in ["mixed", "rtn", "dithered"] {
          guard let results = totals[label], !results.isEmpty else { continue }
          let retention = results.map(\.retention).sorted()
          let residual = results.map(\.residual).sorted()
          lines.append(
            String(
              format: "%@: retention median %.3f (min %.3f), residual median %.3f (max %.3f) over %d weights", label,
              retention[retention.count / 2], retention.first!, residual[residual.count / 2], residual.last!, results.count))
        }
        collected.withLock { $0 = lines }
      } }
      if case .failure(let error) = reported { log("precision report: the sampled weights weren't read (\(error))") }
      for line in collected.withLock({ $0 }) { log("  " + line) }
      MOSSImporter.removeStore(scratch)

      // The two re-quantized models whole, and their images.
      let dithersAny = await Task.detached {
        var any = false
        _ = DynamicGraph().openStore(base, flags: .readOnly) { store in
          any = preflight.rows.contains { rowwiseInt8(storageCodec(store.codec(for: $0.key))).isRowwise }
        }
        return any
      }.value
      let codecs: [String: DynamicGraph.Store.Codec] = await Task.detached {
        var codecs: [String: DynamicGraph.Store.Codec] = [:]
        _ = DynamicGraph().openStore(base, flags: .readOnly) { store in
          for row in preflight.rows { codecs[row.key] = storageCodec(store.codec(for: row.key)) }
        }
        return codecs
      }.value
      for kind in ["rtn"] + (dithersAny ? ["dithered"] : []) {
        let file = "mergecheck_\(kind)_f16.ckpt"
        let path = folder.appendingPathComponent(file).path
        let started = Date()
        let result: Result<Void, Error> = await Result {
          try await engine.mergingModel { _ in
            var generator = SystemRandomNumberGenerator()
            try ModelMerge.merge(
              base: base, loras: inputs, preflight: preflight, version: version, to: path,
              encoder: { row, _, merged in
                let codec = codecs[row.key] ?? []
                guard kind == "dithered", case let format = rowwiseInt8(codec), format.isRowwise else {
                  return (Tensor<Float16>(from: merged), codec)
                }
                let values = dithered(
                  array(merged), columns: row.shape.dropFirst().reduce(1, *), rotates: format.rotates, reference: nil, generator: &generator
                ).values
                return (tensor(values, shape: row.shape), codec)
              })
          }
        }
        if case .failure(let error) = result {
          log("\(kind) model: not written (\(error))")
          continue
        }
        log(String(format: "%@ model written in %.1fs", kind, Date().timeIntervalSince(started)))
        var copy = specification
        copy.file = file
        copy.name = "merge check \(kind)"
        do {
          let entry = try ModelRegistry.entry(copy)
          try ModelLibrary.editRegistry(in: folder) { $0.upsert(entry, .model, origin: "imported") }
        } catch {
          log("\(kind) model: not listed (\(error))")
          continue
        }
        await library.afterChange()
        compare("re-quantized (\(kind))", await generate("requantized \(kind)", file))
        MOSSImporter.removeStore(path)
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
