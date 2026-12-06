#if os(macOS)
  import CoreGraphics
  import CryptoKit
  @preconcurrency import Diffusion
  import Foundation
  @preconcurrency import ModelZoo
  @preconcurrency import NNC

  /// `--vae-check --model FILE --project NAME [--other-model FILE] [--vae-source FILE [--vae-source-stock]] [--steps N]
  /// [--width W] [--height H] [--frames N] [--quit]` checks the VAE setting end to end on a real model, as PASS/FAIL lines.
  /// It makes VAE files of its own in a new temporary folder, which it adds to the models folders
  /// for this run only (never the saved settings), from the model's own VAE: an exact copy
  /// (`vaecheck_copy_vae_f16.ckpt`), one whose decoder is all zeros (`vaecheck_flat_vae_f16.ckpt`),
  /// a decoder-only one (`vaecheck_dec_vae_f16.ckpt`), and, when the model encodes with its VAE, one
  /// whose encoder is all zeros (`vaecheck_encflat_vae_f16.ckpt`). Then: the copies are offered;
  /// the copy makes the same pixels as Model Default, text to image and image to image (its
  /// encoder); the flat decoder makes a flat image; the decoder-only file keeps the model's
  /// encoder (same pixels as Model Default image to image); the zero encoder changes the image
  /// (the file's encoder is used); the saved step records the VAE and Use Settings brings it back;
  /// `--other-model` of another architecture resets it to Model Default; with the copy deleted the
  /// row reads "(missing)" and Generate refuses with a message, saving nothing. `--vae-source`
  /// imports a real VAE file (only read) into the temporary folder as the import sheet does
  /// (`VAEImporter`, `ModelLibrary.importVAE`), then checks its entry, that the row offers it by its
  /// name for the model's family, and that it decodes close to Model Default but not the same
  /// (PSNR at least 20 dB, not identical), or with `--vae-source-stock` (a stock copy, such as
  /// FLUX.1's own `ae.safetensors`) at least 20 dB, identical allowed, and every tensor of the
  /// imported file within an FP16 step of the model's own VAE (two for MiniMax H3's audio decoder,
  /// whose snake parameters are exponentiated); when it has an encoder the model uses, image to
  /// image with it (its encoder and decoder) has a PSNR of at least 20 dB against Model Default's
  /// image to image. A MiniMax H3 audio VAE that isn't a stock copy (a fine-tune of
  /// `minimax_h3_audio_vae_fp32.safetensors`) must make the same pictures as Model Default and a
  /// different sound. For a model that makes sound, the run's sound beside Model Default's is
  /// logged. A model whose own VAE is missing can't run: with `--vae-source` the import alone is
  /// checked then, against another VAE of its architecture in a models folder.
  ///
  /// The model's own files are only read. Their size, date and first MB's SHA-256 are taken
  /// before and after, and any change FAILs. Folder flags (`-modelsDirectory`,
  /// `-additionalModelsDirectories`, `-addModelsFolder`) are refused unless they point into a
  /// temporary folder (`Automation.requireScratch`). Generations go into `--project`, which must be
  /// a scratch project. Use a Release build for MiniMax H3 Image (Debug asserts in NNC on it).
  extension Automation {
    static func vaeCheck(_ model: CreateModel) {
      let args = CommandLine.arguments
      func value(_ name: String) -> String? {
        guard let index = args.firstIndex(of: name), index + 1 < args.count else { return nil }
        return args[index + 1]
      }
      let check = "--vae-check"
      if namesModelsFolders {
        requireScratch([model.modelsDirectory] + model.additionalModelsDirectories, for: check)
      }
      if let addTo = value("-addModelsFolder") { requireScratch([addTo], for: check) }
      guard args.contains("--project"), let file = value("--model") else {
        print("FAIL \(check): pass --model FILE and --project NAME (a scratch project); nothing was changed")
        fflush(stdout)
        exit(2)
      }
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
        @MainActor func finish(_ folder: URL?, skipped: String? = nil) {
          if let folder {
            model.additionalModelsDirectories.removeAll { $0 == folder.path }
            try? FileManager.default.removeItem(at: folder)
          }
          if failures > 0 {
            log("vae check: \(failures) failed")
          } else {
            log(skipped.map { "vae check: skipped (\($0))" } ?? "vae check: all passed")
          }
          if args.contains("--quit") { AppLifecycle.quit() }
        }
        while model.models.isEmpty || model.settings == nil || model.isBusy {
          try? await Task.sleep(for: .milliseconds(100))
        }
        // The launch lists the models more than once (`CreateModel.reloadModels` after the first
        // read, as models folders answer), so the first list may not have the model yet.
        for _ in 0..<60 where !model.models.contains(where: { $0.file == file }) || model.isReloadingModels {
          try? await Task.sleep(for: .milliseconds(500))
        }
        guard model.models.contains(where: { $0.file == file }) else {
          expect(false, "\(file) is a downloaded model")
          return finish(nil)
        }
        await select(file, in: model)
        let families = VAEFamilies.current()
        guard let architecture = VAEChoices.architecture(of: file, families: families) else {
          for _ in 0..<40 where model.vaeOffer?.model != file { try? await Task.sleep(for: .milliseconds(250)) }
          let reason = SettingsRegistry.byID["autoencoder"]?.unavailable?(model.settingContext)
          expect(reason == "This model has no VAE.", "\(file) has no VAE: the row is disabled (\(reason ?? "enabled"))")
          return finish(nil)
        }
        let ownFile = VAEChoices.modelDefault(of: file)
        // Without its own VAE the model can't run, and nothing can be measured against it: the row
        // says so, and there's nothing more to check.
        guard ModelZoo.isModelDownloaded(ownFile) else {
          for _ in 0..<40 where model.vaeOffer?.model != file { try? await Task.sleep(for: .milliseconds(250)) }
          let reason = SettingsRegistry.byID["autoencoder"]?.unavailable?(model.settingContext)
          expect(
            reason?.contains("own VAE, \(VAEChoices.name(of: ownFile)), isn't in any models folder") == true,
            "\(file)'s VAE \(ownFile) is in no models folder: the row says so (\(reason ?? "enabled"))")
          // The import alone can still be checked, against another VAE of the architecture.
          if let sourcePath = value("--vae-source"), let library = model.library,
             let folder = try? ScratchFolders.make("vae-check")
          {
            requireScratch([folder.path], for: check)
            let source = URL(fileURLWithPath: sourcePath)
            let sourceBefore = fingerprint(sourcePath)
            if let result = await importSource(source, for: file, architecture: architecture, into: folder, library: library, expect: expect, log: log) {
              let (imported, chosen) = result
              let signature = VAESignature.read(path: folder.appendingPathComponent(imported).path)
              let reference = VAESignature.cached(path: chosen.referencePath)
              expect(
                signature.flatMap { written in reference.flatMap { written.fit(replacing: $0) } } != nil,
                "it fits \(chosen.reference) tensor for tensor (\(signature.map { "\($0.decoder.count) decoder, \($0.encoder.count) encoder tensors" } ?? "unreadable"))")
            }
            expect(fingerprint(sourcePath) == sourceBefore, "\(source.lastPathComponent) is unchanged")
            return finish(folder, skipped: failures > 0 ? nil : "\(file) can't run without \(ownFile); the import was checked, not decoding")
          }
          return finish(nil, skipped: "\(file) can't run without \(ownFile)")
        }
        let ownPath = ModelZoo.filePathForModelDownloaded(ownFile)
        let modelPath = ModelZoo.filePathForModelDownloaded(file)
        log("model \(file), VAE \(ownFile) (\(architecture)) at \(ownPath)")
        guard let ownSignature = VAESignature.cached(path: ownPath) else {
          expect(false, "the model's VAE \(ownPath) reads")
          return finish(nil)
        }
        log("its VAE: \(ownSignature.decoder.count) decoder tensors, \(ownSignature.encoder.count) encoder tensors")
        let watched = [modelPath, modelPath + "-tensordata", ownPath, ownPath + "-tensordata"]
          .filter { FileManager.default.fileExists(atPath: $0) }
        let before = watched.map(fingerprint)

        guard let folder = try? ScratchFolders.make("vae-check") else {
          expect(false, "made a temporary folder")
          return finish(nil)
        }
        requireScratch([folder.path], for: check)
        log("working in \(folder.path)")
        let copy = "vaecheck_copy_vae_f16.ckpt"
        let flat = "vaecheck_flat_vae_f16.ckpt"
        let decoderOnly = "vaecheck_dec_vae_f16.ckpt"
        let flatEncoder = "vaecheck_encflat_vae_f16.ckpt"
        let encodesWithVAE = ownSignature.hasEncoder && !architecture.encodesWithModel
        do {
          let target = folder.appendingPathComponent(copy).path
          try FileManager.default.copyItem(atPath: ownPath, toPath: target)
          if FileManager.default.fileExists(atPath: ownPath + "-tensordata") {
            try FileManager.default.copyItem(atPath: ownPath + "-tensordata", toPath: target + "-tensordata")
          }
          try writeVAE(folder.appendingPathComponent(flat).path, source: ownPath, signature: ownSignature, zeroDecoder: true, encoder: .none)
          try writeVAE(folder.appendingPathComponent(decoderOnly).path, source: ownPath, signature: ownSignature, zeroDecoder: false, encoder: .none)
          if encodesWithVAE {
            try writeVAE(folder.appendingPathComponent(flatEncoder).path, source: ownPath, signature: ownSignature, zeroDecoder: false, encoder: .zeros)
          }
        } catch {
          expect(false, "made the stand-in VAE files: \(error.localizedDescription)")
          return finish(folder)
        }
        for name in [copy, flat, decoderOnly] + (encodesWithVAE ? [flatEncoder] : []) {
          let signature = VAESignature.read(path: folder.appendingPathComponent(name).path)
          log("\(name): \(signature.map { "\($0.decoder.count) decoder, \($0.encoder.count) encoder tensors" } ?? "unreadable")")
        }

        // For this run only: the folder joins the models folders in memory, as the checks that
        // write stand-in models do (`scratchModelFolders`).
        model.additionalModelsDirectories.append(folder.path)
        for _ in 0..<60 where !model.availableModelsDirectories.contains(folder.path) || model.isReloadingModels {
          if !model.isReloadingModels { await model.reloadModels() }
          try? await Task.sleep(for: .milliseconds(500))
        }
        await model.refreshModelList()
        let expected = Set([copy, flat, decoderOnly] + (encodesWithVAE ? [flatEncoder] : []))
        var offered: Set<String> = []
        for _ in 0..<120 {
          offered = Set(model.settingContext.vae?.options.map(\.file) ?? [])
          if offered.isSuperset(of: expected) { break }
          try? await Task.sleep(for: .milliseconds(250))
        }
        log("offered: \(model.settingContext.vae?.options.map { "\($0.file)\($0.decoderOnly ? " (decoder only)" : "")" }.joined(separator: ", ") ?? "nothing")")
        expect(offered.isSuperset(of: expected), "the VAE row offers the stand-in files")
        let options = model.settingContext.vae?.options ?? []
        expect(options.first { $0.file == copy }?.decoderOnly == !encodesWithVAE, "the copy is \(encodesWithVAE ? "a full VAE" : "decoder only, as the model encodes with its own")")
        expect(options.first { $0.file == decoderOnly }?.decoderOnly == true, "the decoder-only file is offered as decoder only")
        expect(!options.contains { $0.file == ownFile }, "the model's own VAE isn't listed again beside Model Default")

        // Runs at a fixed seed; returns the saved step's image.
        let size = (value("--width").flatMap(Int.init), value("--height").flatMap(Int.init))
        let steps = value("--steps").flatMap(Int.init) ?? 4
        let frames = value("--frames").flatMap(Int.init)
        model.seed = 1_234
        model.seedLocked = true
        model.styleID = nil
        model.negativePrompt = ""
        model.prompt = "an old stone lighthouse on a rocky shore at dusk, waves breaking on the rocks, deep focus, sharp detail"
        @MainActor func run(_ label: String, vae: String?, canvas: CGImage? = nil, strength: Float = 1) async -> (image: CGImage?, item: HistoryItem?, error: String?) {
          guard var settings = model.settings else { return (nil, nil, "no settings") }
          settings.autoencoder = vae
          settings.steps = steps
          if let frames { settings.numFrames = frames }
          if let width = size.0 { settings.width = width }
          if let height = size.1 { settings.height = height }
          settings.strength = strength
          model.settings = settings
          if let canvas {
            model.setCanvasImage(canvas, filling: true)
            model.canvasMode = .edit
          } else {
            model.clearCanvas()
            model.canvasMode = .generate
          }
          model.errorMessage = nil
          let previous = model.lastSavedStep
          model.generate()
          try? await Task.sleep(for: .milliseconds(200))
          while model.isBusy { try? await Task.sleep(for: .milliseconds(100)) }
          var error = model.errorMessage
          if error == nil, case .failed(let message)? = model.queue.recent.first?.status { error = message }
          guard let step = model.lastSavedStep, step != previous, let item = model.history.item(step) else {
            log("\(label): no step saved\(error.map { " (\($0))" } ?? "")")
            return (nil, nil, error)
          }
          let image = await model.history.image(for: item)
          log("\(label): step \(step.logicalTime), \(image.map { "\($0.width)x\($0.height)" } ?? "no image")")
          return (image, item, error)
        }
        @MainActor func same(_ a: CGImage?, _ b: CGImage?, _ message: String) {
          guard let a, let b, let difference = pixelDifference(a, b) else {
            return expect(false, message + " (no images to compare)")
          }
          expect(difference.count == 0, message + " (\(difference.count) of \(difference.total) pixels differ, at most by \(difference.maxDelta))")
        }

        let base = await run("Model Default", vae: nil)
        let again = await run("Model Default again", vae: nil)
        same(base.image, again.image, "Model Default repeats exactly at one seed")
        let copied = await run("copy of its VAE", vae: copy)
        same(base.image, copied.image, "the copy of its VAE decodes the same pixels as Model Default")
        expect(copied.item?.sidecar.configuration["autoencoder"] == .string(copy), "the saved step records the VAE")
        expect(base.item?.sidecar.configuration["autoencoder"] == .null, "a Model Default step records no VAE")
        let flattened = await run("zero decoder", vae: flat)
        let deviation = flattened.image.flatMap(standardDeviation)
        expect(deviation.map { $0 < 2 / 255 } == true, "the zero decoder makes a flat image (std \(deviation.map { String(format: "%.5f", $0) } ?? "?"))")
        expect(base.image.flatMap(standardDeviation).map { $0 > 0.02 } == true, "Model Default's image isn't flat")

        if let input = base.image {
          let img2img = await run("Model Default, image to image", vae: nil, canvas: input, strength: 0.5)
          let decoded = await run("decoder only, image to image", vae: decoderOnly, canvas: input, strength: 0.5)
          same(img2img.image, decoded.image, "the decoder-only VAE keeps the model's encoder")
          let encoded = await run("copy, image to image", vae: copy, canvas: input, strength: 0.5)
          same(img2img.image, encoded.image, "the copy encodes and decodes the same pixels as Model Default")
          if encodesWithVAE {
            let zeroEncoded = await run("zero encoder, image to image", vae: flatEncoder, canvas: input, strength: 0.5)
            if let a = img2img.image, let b = zeroEncoded.image, let difference = pixelDifference(a, b) {
              expect(difference.meanDelta > 2, "a VAE's own encoder makes the latents (zero encoder: mean change \(String(format: "%.1f", difference.meanDelta)))")
            } else {
              expect(false, "the zero-encoder run made an image")
            }
          }
        }

        // Use Settings brings the step's VAE back, and Model Default for a step without one.
        if let item = copied.item {
          model.settings?.autoencoder = nil
          model.use(item, loadImage: false)
          await waitForSettings(model)
          expect(model.settings?.autoencoder == copy, "Use Settings on the copy's step sets VAE to \(copy) (\(model.settings?.autoencoder ?? "Model Default"))")
        }
        if let item = base.item {
          model.use(item, loadImage: false)
          await waitForSettings(model)
          expect(model.settings?.autoencoder == nil, "Use Settings on a Model Default step sets Model Default")
        }

        // Another model: kept within the architecture, else Model Default.
        if let other = value("--other-model") {
          if model.models.contains(where: { $0.file == other }) {
            let otherArchitecture = VAEChoices.architecture(of: other, families: families)
            model.settings?.autoencoder = copy
            await select(other, in: model)
            if otherArchitecture == architecture {
              expect(model.settings?.autoencoder == copy, "\(other) decodes the same latents (\(architecture)): the VAE is kept")
            } else {
              expect(model.settings?.autoencoder == nil, "\(other) is \(otherArchitecture.map(\.description) ?? "without a VAE"): the VAE goes back to Model Default")
            }
            await select(file, in: model)
          } else {
            expect(false, "\(other) is a downloaded model")
          }
        }

        if let sourcePath = value("--vae-source") {
          let source = URL(fileURLWithPath: sourcePath)
          let sourceBefore = fingerprint(sourcePath)
          if let library = model.library,
             let imported = await importSource(source, for: file, architecture: architecture, into: folder, library: library, expect: expect, log: log)?.0
          {
            if args.contains("--vae-source-stock") {
              let importedPath = folder.appendingPathComponent(imported).path
              let distances = await Task.detached { tensorDistances(importedPath, ownPath) }.value
              if distances.isEmpty { expect(false, "the imported file's tensors read beside \(ownFile)'s") }
              for (part, distance) in distances.sorted(by: { $0.key < $1.key }) {
                // MiniMax H3's audio decoder stores exp(α) and 1 / (exp(β) + 1e-9), computed here
                // from ComfyUI's FP32 values and by Draw Things' converter its own way.
                let limit: Float = part == "__audio_decoder__" ? 2 : 1
                expect(
                  distance.missing == 0 && distance.maxSteps <= limit,
                  String(
                    format: "%@: %d tensors within %.0f FP16 step%@ of %@ (worst %.2f steps, %.3g absolute, %d missing)", part,
                    distance.count, limit, limit == 1 ? "" : "s", ownFile, distance.maxSteps, distance.maxAbsolute, distance.missing))
              }
            }
            expect(VAEFamilies.current().listedArchitecture(of: imported) == architecture, "it's of \(file)'s VAE architecture")
            await model.refreshModelList()
            var option: VAEChoices.Option?
            for _ in 0..<120 {
              option = model.settingContext.vae?.options.first { $0.file == imported }
              if option != nil { break }
              try? await Task.sleep(for: .milliseconds(250))
            }
            expect(option?.name == "vaecheck source", "the VAE row offers it as \(option?.name ?? "nothing")\(option?.decoderOnly == true ? " (decoder only)" : "")")
            await library.reloadVAEs()
            let listed = library.vaes.first { $0.file == imported }
            expect(
              listed?.kind == .imported && listed?.family == families.familyName(of: architecture),
              "the VAEs sheet lists it as imported, for \(listed?.family ?? "nothing")")
            // Measured against Model Default made now: Use Settings and another model have
            // changed settings the runs don't set since `base`.
            let reference = await run("Model Default, beside the import", vae: nil)
            let decoded = await run("imported \(source.lastPathComponent)", vae: imported)
            let sound = await soundDifference(reference.item, decoded.item, in: model)
            if let sound {
              log(String(format: "sound beside Model Default's: %d of %d samples differ, at most by %.4g (RMS %.4g)", sound.differing, sound.count, sound.maxDelta, sound.rms))
            }
            if !args.contains("--vae-source-stock"), case .fits(.audio)? = H3VideoVAEImporter.inspect(source) {
              // An audio VAE brings only the audio decoder: the pictures are the model's own VAE's.
              same(reference.image, decoded.image, "the audio VAE makes Model Default's pictures")
              expect(sound.map { $0.count > 0 && $0.differing > 0 } == true, "the audio VAE makes a different sound (\(sound.map { "\($0.differing) of \($0.count) samples differ" } ?? "no sound to compare"))")
            } else if let a = reference.image, let b = decoded.image, let psnr = peakSignalToNoise(a, b) {
              // A stock copy (`--vae-source-stock`) may decode exactly as Model Default, or all
              // but; any other VAE is close to it but not the same.
              if args.contains("--vae-source-stock") {
                expect(psnr >= 20, String(format: "the stock copy decodes as Model Default (PSNR %.1f dB, at least 20 expected)", psnr))
              } else {
                expect(psnr >= 20 && psnr.isFinite, String(format: "it decodes close to Model Default, not the same (PSNR %.1f dB, at least 20 and not identical expected)", psnr))
              }
            } else {
              expect(false, "the imported VAE's run made an image (\(decoded.error ?? "no message"))")
            }
            if encodesWithVAE, option?.decoderOnly == false, let input = reference.image {
              let modelDefault = await run("Model Default, image to image beside the import", vae: nil, canvas: input, strength: 0.5)
              let encoded = await run("imported \(source.lastPathComponent), image to image", vae: imported, canvas: input, strength: 0.5)
              if let a = modelDefault.image, let b = encoded.image, let psnr = peakSignalToNoise(a, b) {
                expect(psnr >= 20, String(format: "image to image with its encoder and decoder is close to Model Default's (PSNR %.1f dB, at least 20 expected)", psnr))
              } else if modelDefault.image == nil {
                expect(false, "Model Default's image to image run made an image (\(modelDefault.error ?? "no message"))")
              } else {
                expect(false, "the imported VAE's image to image run made an image (\(encoded.error ?? "no message"))")
              }
            }
          }
          expect(fingerprint(sourcePath) == sourceBefore, "\(source.lastPathComponent) is unchanged")
        }

        // A VAE that's gone: the row says so and Generate refuses, saving nothing.
        model.settings?.autoencoder = copy
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(copy))
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(copy + "-tensordata"))
        await model.refreshModelList()
        try? await Task.sleep(for: .milliseconds(500))
        let title = SettingsRegistry.byID["autoencoder"]?.unlistedTitle?(model.settingContext, copy)
        expect(title == "\(VAEChoices.name(of: copy)) (missing)", "the row reads \(title ?? "nothing") for the deleted file")
        let missing = await run("deleted VAE", vae: copy)
        expect(missing.item == nil, "Generate with a deleted VAE saves nothing")
        expect(missing.error?.contains("isn't in any models folder") == true, "and says why: \(missing.error ?? "no message")")
        model.settings?.autoencoder = nil

        let after = watched.map(fingerprint)
        for (path, (old, new)) in zip(watched, zip(before, after)) {
          expect(old == new, "\((path as NSString).lastPathComponent) is unchanged (\(new))")
        }
        finish(folder)
      }
    }

    /// Selects `file` and waits for its settings.
    @MainActor private static func select(_ file: String, in model: CreateModel) async {
      model.selectedModel = file
      await waitForSettings(model)
    }

    @MainActor private static func waitForSettings(_ model: CreateModel) async {
      try? await Task.sleep(for: .milliseconds(200))
      while model.isBusy || model.isLoadingModel { try? await Task.sleep(for: .milliseconds(100)) }
    }

    /// `--vae-source`'s import, as the import sheet does it: inspects `source`, picks the family of
    /// `architecture`, imports it into `folder` and checks the entry it gets. Returns the file and
    /// the family, nil when it wasn't imported.
    @MainActor private static func importSource(
      _ source: URL, for file: String, architecture: VAEArchitecture, into folder: URL, library: ModelLibrary,
      expect: (Bool, String) -> Void, log: (String) -> Void
    ) async -> (String, VAEImporter.Candidate)? {
      let families = VAEFamilies.current()
      switch await ModelLibrary.inspectVAE(source, references: VAEImporter.references(families: families), families: families) {
      case .vae(let format, let candidates):
        log("\(source.lastPathComponent) fits: \(candidates.map { "\($0.family) (against \($0.reference))" }.joined(separator: "; "))")
        guard let chosen = candidates.first(where: { $0.architecture == architecture }) else {
          expect(false, "\(source.lastPathComponent) fits \(file)'s VAE (\(architecture))")
          return nil
        }
        expect(true, "\(source.lastPathComponent) fits \(file)'s VAE (\(architecture))")
        var item = ModelLibrary.ModelImport(source: source)
        item.name = "vaecheck source"
        item.vae = VAEImport(format: format, candidates: candidates, chosen: chosen)
        do {
          let started = Date()
          let imported = try await library.importVAE(item, into: folder)
          log(String(format: "imported as %@ in %.1fs", imported, Date().timeIntervalSince(started)))
          let entry = ((try? ModelRegistry.read(folder: folder)) ?? nil)?.vaes.first { $0.file == imported }
          expect(
            entry?["version"] == .string(chosen.version.rawValue) && entry?["name"] == .string(item.name)
              && entry?[ModelRegistry.originKey] == .string("imported")
              && (chosen.modifier != .none || entry?["modifier"] == nil),
            "the folder's Atelier file lists it with its name and family (\(entry.map { "\($0)" } ?? "no entry"))")
          return (imported, chosen)
        } catch {
          expect(false, "imported \(source.lastPathComponent): \(error.localizedDescription)")
          return nil
        }
      case .problem(let problem):
        expect(false, "\(source.lastPathComponent) is imported, not refused: \(problem)")
        return nil
      case .notVAE:
        expect(false, "\(source.lastPathComponent) is taken for a VAE")
        return nil
      }
    }

    /// A file's size, modification date and the SHA-256 of its first megabyte.
    private nonisolated static func fingerprint(_ path: String) -> String {
      let attributes = try? FileManager.default.attributesOfItem(atPath: path)
      let size = (attributes?[.size] as? NSNumber)?.int64Value ?? -1
      let date = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? -1
      let head = FileHandle(forReadingAtPath: path).flatMap { handle in
        defer { try? handle.close() }
        return try? handle.read(upToCount: 1 << 20)
      } ?? Data()
      let hash = SHA256.hash(data: head).prefix(8).map { String(format: "%02x", $0) }.joined()
      return "\(size) bytes, \(date), \(hash)"
    }

    private nonisolated enum EncoderPart { case none, zeros }

    /// Writes a VAE file at `path` (in the check's temporary folder) from the model's own VAE at
    /// `source`, which is only read: its decoder tensors, or zeros of their shapes, and its
    /// encoder's shapes as zeros or nothing. Every tensor is written strictly and read back.
    private nonisolated static func writeVAE(
      _ path: String, source: String, signature: VAESignature, zeroDecoder: Bool, encoder: EncoderPart
    ) throws {
      struct WriteError: Error, LocalizedError {
        var errorDescription: String?
      }
      func zeros(_ shape: [Int]) -> AnyTensor {
        Tensor<Float16>(
          [Float16](repeating: 0, count: shape.reduce(1, *)), kind: .CPU, format: .NCHW, shape: TensorShape(shape))
      }
      var tensors: [(String, AnyTensor)] = []
      if zeroDecoder {
        tensors = signature.decoder.map { ($0.key, zeros($0.value)) }
      } else {
        let graph = DynamicGraph()
        var read: [(String, AnyTensor)] = []
        var missing: [String] = []
        graph.openStore(source, flags: .readOnly, externalStore: TensorData.externalStore(filePath: source)) { store in
          for name in signature.decoder.keys.sorted() {
            if let tensor = store.read(name, codec: [.externalData, .q6p, .q8p, .ezm7, .fpzip, .zip]) {
              read.append((name, tensor))
            } else {
              missing.append(name)
            }
          }
        }
        guard missing.isEmpty, read.count == signature.decoder.count else {
          throw WriteError(errorDescription: "couldn't read \(missing.count) of the VAE's decoder tensors")
        }
        tensors = read
      }
      if encoder == .zeros {
        tensors += signature.encoder.map { ($0.key, zeros($0.value)) }
      }
      try? FileManager.default.removeItem(atPath: path)
      let graph = DynamicGraph()
      var failure: Error?
      graph.openStore(path) { store in
        do {
          try store.withTransaction {
            for (name, tensor) in tensors { try store.write(name, tensor: tensor, strict: true) }
          }
        } catch {
          failure = error
        }
      }
      if let failure { throw failure }
      guard let written = VAESignature.read(path: path),
            written.decoder == signature.decoder,
            written.encoder == (encoder == .zeros ? signature.encoder : [:])
      else {
        throw WriteError(errorDescription: "\((path as NSString).lastPathComponent) didn't read back with every tensor")
      }
    }

    /// How two steps' soundtracks differ: samples compared, how many differ, the largest and RMS
    /// difference. Nil unless both have one.
    @MainActor private static func soundDifference(
      _ a: HistoryItem?, _ b: HistoryItem?, in model: CreateModel
    ) async -> (count: Int, differing: Int, maxDelta: Float, rms: Float)? {
      guard let a, let b, let first = await model.history.audio(of: a)?.samples, let second = await model.history.audio(of: b)?.samples
      else { return nil }
      func samples(_ tensor: Tensor<Float>) -> [Float] {
        let count = tensor.shape.reduce(1, *)
        return tensor.withUnsafeBytes { Array(UnsafeBufferPointer(start: $0.baseAddress!.assumingMemoryBound(to: Float.self), count: count)) }
      }
      let x = samples(first)
      let y = samples(second)
      let count = min(x.count, y.count)
      var differing = x.count == y.count ? 0 : abs(x.count - y.count)
      var maxDelta: Float = 0
      var squares: Double = 0
      for index in 0..<count {
        let delta = abs(x[index] - y[index])
        if delta > 0 { differing += 1 }
        maxDelta = max(maxDelta, delta)
        squares += Double(delta * delta)
      }
      return (count, differing, maxDelta, Float((squares / Double(max(count, 1))).squareRoot()))
    }

    /// How far each part's tensors (`__video_decoder__`, …) in the VAE file at `path` are from the
    /// same tensors in `reference`, in FP16 steps of the reference's values: the tensors compared,
    /// the worst distance in steps and absolute, and how many of `path`'s the reference lacks or
    /// that don't read.
    private nonisolated static func tensorDistances(
      _ path: String, _ reference: String
    ) -> [String: (count: Int, maxSteps: Float, maxAbsolute: Float, missing: Int)] {
      let codec: DynamicGraph.Store.Codec = [.externalData, .jit, .q6p, .q8p, .ezm7, .fpzip, .zip]
      func values(_ tensor: AnyTensor) -> [Float] {
        let converted = Tensor<Float>(from: tensor).toCPU()
        let count = converted.shape.reduce(1, *)
        return converted.withUnsafeBytes { Array(UnsafeBufferPointer(start: $0.baseAddress!.assumingMemoryBound(to: Float.self), count: count)) }
      }
      var distances: [String: (count: Int, maxSteps: Float, maxAbsolute: Float, missing: Int)] = [:]
      let graph = DynamicGraph()
      graph.openStore(path, flags: .readOnly, externalStore: TensorData.externalStore(filePath: path)) { store in
        graph.openStore(reference, flags: .readOnly, externalStore: TensorData.externalStore(filePath: reference)) { referenceStore in
          for key in store.keys {
            let part = key.split(separator: "[", maxSplits: 1).first.map(String.init) ?? key
            var distance = distances[part] ?? (0, 0, 0, 0)
            defer { distances[part] = distance }
            guard let tensor = store.read(key, codec: codec), let stock = referenceStore.read(key, codec: codec),
                  tensor.shape.reduce(1, *) == stock.shape.reduce(1, *)
            else {
              distance.missing += 1
              continue
            }
            distance.count += 1
            for (value, expected) in zip(values(tensor), values(stock)) {
              let absolute = abs(value - expected)
              let step = max(Float(Float16(expected).ulp), Float(Float16.leastNonzeroMagnitude))
              distance.maxAbsolute = max(distance.maxAbsolute, absolute)
              distance.maxSteps = max(distance.maxSteps, absolute / step)
            }
          }
        }
      }
      return distances
    }

    /// The peak signal-to-noise ratio of two images of one size, in dB, over their RGB channels;
    /// nil for images of different sizes, infinity for identical ones.
    private static func peakSignalToNoise(_ a: CGImage, _ b: CGImage) -> Double? {
      guard a.width == b.width, a.height == b.height else { return nil }
      func pixels(_ image: CGImage) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        guard let context = CGContext(
          data: &bytes, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return bytes
      }
      guard let first = pixels(a), let second = pixels(b) else { return nil }
      var squares = 0.0
      for index in first.indices where index % 4 != 3 {
        let difference = Double(first[index]) - Double(second[index])
        squares += difference * difference
      }
      let mean = squares / Double(a.width * a.height * 3)
      return mean == 0 ? .infinity : 10 * log10(255 * 255 / mean)
    }

    /// The largest of an image's per-channel standard deviations, 0…1: 0 for a flat image of any
    /// colour. A zero decoder makes one, but not always grey: MiniMax H3's decoders map their output
    /// through ImageNet's channel means and deviations (`FirstStage.decode`).
    private static func standardDeviation(_ image: CGImage) -> Double? {
      let (width, height) = (image.width, image.height)
      var bytes = [UInt8](repeating: 0, count: width * height * 4)
      guard let context = CGContext(
        data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
      else { return nil }
      context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
      let count = Double(width * height)
      return (0..<3).map { channel in
        var sum = 0.0
        var squares = 0.0
        for pixel in 0..<(width * height) {
          let value = Double(bytes[pixel * 4 + channel]) / 255
          sum += value
          squares += value * value
        }
        let mean = sum / count
        return max(squares / count - mean * mean, 0).squareRoot()
      }.max()
    }
  }
#endif
