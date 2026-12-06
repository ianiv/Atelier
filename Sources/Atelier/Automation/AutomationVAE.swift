#if os(macOS)
  import CoreGraphics
  import CryptoKit
  @preconcurrency import Diffusion
  import Foundation
  @preconcurrency import ModelZoo
  @preconcurrency import NNC

  /// `--vae-check --model FILE --project NAME [--other-model FILE] [--vae-source FILE] [--steps N]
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
  /// (PSNR 20–45 dB).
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
        model.prompt = "a red bicycle leaning on a yellow wall, deep focus, sharp detail"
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
          let families = VAEFamilies.current()
          switch await ModelLibrary.inspectVAE(source, references: VAEImporter.references(families: families), families: families) {
          case .vae(let format, let candidates):
            log("\(source.lastPathComponent) fits: \(candidates.map(\.family).joined(separator: "; "))")
            let chosen = candidates.first { $0.architecture == architecture }
            expect(chosen != nil, "\(source.lastPathComponent) fits \(file)'s VAE (\(architecture))")
            if let chosen, let library = model.library {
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
                expect(VAEFamilies.current().listedArchitecture(of: imported) == architecture, "it's of \(file)'s VAE architecture")
                await model.refreshModelList()
                var option: VAEChoices.Option?
                for _ in 0..<120 {
                  option = model.settingContext.vae?.options.first { $0.file == imported }
                  if option != nil { break }
                  try? await Task.sleep(for: .milliseconds(250))
                }
                expect(option?.name == item.name, "the VAE row offers it as \(option?.name ?? "nothing")\(option?.decoderOnly == true ? " (decoder only)" : "")")
                await library.reloadVAEs()
                let listed = library.vaes.first { $0.file == imported }
                expect(
                  listed?.kind == .imported && listed?.family == families.familyName(of: architecture),
                  "the VAEs sheet lists it as imported, for \(listed?.family ?? "nothing")")
                // Measured against a Model Default run made just before it, not the first one: after
                // Use Settings above, a run at the same seed and settings can make another picture.
                let reference = await run("Model Default, before the imported VAE", vae: nil)
                let decoded = await run("imported \(source.lastPathComponent)", vae: imported)
                if let a = reference.image, let b = decoded.image, let psnr = peakSignalToNoise(a, b) {
                  expect((20...45).contains(psnr), String(format: "it decodes close to Model Default, not the same (PSNR %.1f dB, 20–45 expected)", psnr))
                } else {
                  expect(false, "the imported VAE's run made an image (\(decoded.error ?? "no message"))")
                }
              } catch {
                expect(false, "imported \(source.lastPathComponent): \(error.localizedDescription)")
              }
            }
          case .problem(let problem):
            expect(false, "\(source.lastPathComponent) is imported, not refused: \(problem)")
          case .notVAE:
            expect(false, "\(source.lastPathComponent) is taken for a VAE")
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
