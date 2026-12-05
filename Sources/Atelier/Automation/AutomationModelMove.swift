#if os(macOS)
  @preconcurrency import _MediaGenerationKit
  import Foundation
  @preconcurrency import ModelZoo

  extension Automation {
    /// `--model-move-check`: moving a model and a LoRA between models folders, on small stand-in
    /// files. Without folder flags it makes two empty temporary folders A and B and works there;
    /// folders given as argument defaults must be inside a temporary folder, or it refuses and
    /// changes nothing (`Automation.scratchModelFolders`):
    ///
    ///   Atelier --model-move-check [-modelsDirectory A -additionalModelsDirectories '(B)'] \
    ///     [--show models --snapshot-dir DIR] [--quit]
    ///
    /// Both must be empty or missing. Writes two imported models in A that share a text encoder,
    /// one with its own VAE, and a LoRA; moves the first model and the LoRA to B, checks the files,
    /// the shared encoder being copied, the custom.json and custom_lora.json entries and what the
    /// engine finds, then moves the LoRA back.
    static func modelMoveCheck(_ model: CreateModel, library: ModelLibrary) {
      Task { @MainActor in
        func log(_ message: String) { print(message); fflush(stdout) }
        func check(_ ok: Bool, _ message: String) { log((ok ? "PASS " : "FAIL ") + message) }
        @MainActor func finish() {
          // With --show models (or loras) and --snapshot-dir DIR, a picture of the list.
          let args = CommandLine.arguments
          if let index = args.firstIndex(of: "--snapshot-dir"), index + 1 < args.count {
            snapshot(to: URL(fileURLWithPath: args[index + 1]).appendingPathComponent("model-move.png"))
          }
          log("DONE model move check")
          if CommandLine.arguments.contains("--quit") { exit(0) }
        }
        let fm = FileManager.default
        // Temporary folders only: its own, or the ones named on the command line (refused unless
        // temporary), never the saved ones.
        let folders = await scratchModelFolders(model, count: 2, for: "--model-move-check")
        guard folders.count == 2 else {
          log("FAIL pass -additionalModelsDirectories '(B)' with -modelsDirectory A, or no folder flags")
          return finish()
        }
        let a = folders[0], b = folders[1]
        for folder in [a, b] {
          try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
          guard ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).isEmpty else {
            log("FAIL \(folder.path) isn't empty: use scratch folders")
            return finish()
          }
        }
        guard let template = ModelZoo.builtinSpecifications.first(where: { $0.version == .sdxlBase }) else {
          log("FAIL no SDXL template")
          return finish()
        }
        let moving = "move_check_f16.ckpt", other = "move_check_other_f16.ckpt"
        let vae = "move_check_vae_f16.ckpt", encoder = "move_check_te_f16.ckpt"
        let lora = "move_check_lora_f16.ckpt"
        for (file, size) in [(moving, 3 << 20), (moving + "-tensordata", 1 << 20), (other, 1024), (vae, 2048), (encoder, 4096), (lora, 512)] {
          fm.createFile(atPath: a.appendingPathComponent(file).path, contents: Data((0..<size).map { UInt8(truncatingIfNeeded: $0) }))
        }
        for file in [moving, other] {
          var specification = ModelLibrary.specification(for: file, template: template)
          specification.textEncoder = encoder
          specification.autoencoder = file == moving ? vae : encoder
          specification.clipEncoder = encoder
          specification.additionalClipEncoders = nil
          if let entry = try? ModelRegistry.entry(specification) { _ = try? ModelRegistry.edit(folder: a) { $0.upsert(entry, .model) } }
        }
        if let entry = try? ModelRegistry.entry(LoRAZoo.Specification(name: "Move Check", file: lora, prefix: "", version: .sdxlBase)) {
          _ = try? ModelRegistry.edit(folder: a) { $0.upsert(entry, .lora) }
        }
        // Draw Things' lists, which Atelier must never write: stand-ins checked byte for byte at the end.
        var drawThingsLists: [URL: Data] = [:]
        for folder in [a, b] {
          for name in ["custom.json", "custom_lora.json"] {
            let data = Data(#"[{"name": "Canary", "file": "move_check_canary.ckpt", "version": "sdxl_base_v0.9", "prefix": ""}]"#.utf8)
            fm.createFile(atPath: folder.appendingPathComponent(name).path, contents: data)
            drawThingsLists[folder.appendingPathComponent(name)] = data
          }
        }
        await model.reloadModels()
        await library.refresh()

        @MainActor func wait() async {
          while library.moving != nil { try? await Task.sleep(for: .milliseconds(100)) }
          await library.refresh()
        }
        func here(_ file: String, _ folder: URL) -> Bool { fm.fileExists(atPath: folder.appendingPathComponent(file).path) }
        func registered(_ kind: ModelRegistry.Kind, _ folder: URL) -> [String] {
          (((try? ModelRegistry.read(folder: folder)) ?? nil)?.entries(kind).compactMap(\.file) ?? []).filter { !$0.contains("canary") }
        }

        guard let entry = library.catalog.first(where: { $0.file == moving }) else {
          log("FAIL the stand-in model isn't in the catalog")
          return finish()
        }
        check(library.folders[moving]?.standardizedFileURL == a.standardizedFileURL, "the model is listed in A")
        check(library.canMove(entry), "the model can be moved")
        guard let plan = library.planMove(entry, to: b) else {
          log("FAIL no plan: \(library.errorMessage ?? "")")
          return finish()
        }
        check(
          Set(plan.moved) == [moving, moving + "-tensordata", vae] && plan.copied == [encoder] && plan.movesEntry,
          "the plan moves the model and its VAE and copies the shared encoder: \(plan.moved), \(plan.copied)")
        log(library.describe(plan))
        library.runMove(plan)
        check(!library.canMove(entry), "no second move while one runs")
        await wait()
        check(library.errorMessage == nil, "no error: \(library.errorMessage ?? "")")
        check(
          [moving, moving + "-tensordata", vae, encoder].allSatisfy { here($0, b) } && !here(moving, a) && !here(vae, a),
          "the files are in B and gone from A")
        check(here(encoder, a) && here(other, a), "the shared encoder and the other model stay in A")
        check(
          fm.contents(atPath: b.appendingPathComponent(moving).path) == Data((0..<(3 << 20)).map { UInt8(truncatingIfNeeded: $0) }),
          "the moved file is intact")
        check(registered(.model, b) == [moving] && registered(.model, a) == [other], "the entry in Atelier's list moved")
        check(library.folders[moving]?.standardizedFileURL == b.standardizedFileURL, "the library lists the model in B")
        check(ModelZoo.specificationForModel(moving) != nil, "the engine still knows the model")
        check(ModelZoo.isModelDownloaded(moving, memorizedBy: []), "the engine finds the model")
        check(!fm.fileExists(atPath: a.appendingPathComponent("custom.json.bak-atelier").path), "no backup was written beside Draw Things' list")

        guard let loraEntry = library.loras.first(where: { $0.file == lora }),
              let loraPlan = library.planMove(loraEntry, to: b)
        else {
          log("FAIL no LoRA plan: \(library.errorMessage ?? "")")
          return finish()
        }
        library.runMove(loraPlan)
        await wait()
        check(here(lora, b) && !here(lora, a), "the LoRA moved to B")
        check(registered(.lora, b) == [lora] && registered(.lora, a).isEmpty, "its entry moved")
        check(
          library.loras.first { $0.file == lora }?.folder?.standardizedFileURL == b.standardizedFileURL,
          "the library lists the LoRA in B")
        check(LoRAZoo.specificationForModel(lora) != nil, "the engine knows the LoRA")
        if let back = library.loras.first(where: { $0.file == lora }).flatMap({ library.planMove($0, to: a) }) {
          library.runMove(back)
          await wait()
        }
        check(here(lora, a) && !here(lora, b) && registered(.lora, a) == [lora], "the LoRA moved back")
        check(library.planMove(entry, to: b) == nil, "a folder that has the file can't be chosen again")
        check(drawThingsLists.allSatisfy { fm.contents(atPath: $0.key.path) == $0.value }, "Draw Things' lists in A and B are byte for byte as they were")
        finish()
      }
    }
  }
#endif
