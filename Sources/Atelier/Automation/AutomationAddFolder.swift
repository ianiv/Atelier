#if os(macOS)
  @preconcurrency import _MediaGenerationKit
  @preconcurrency import Diffusion
  import Foundation
  @preconcurrency import ModelOp
  @preconcurrency import ModelZoo

  extension Automation {
    /// `--add-folder-check`: choosing which models folder new files go to, on small stand-in files.
    /// Without folder flags it makes two empty temporary folders A and B and works there; folders
    /// given as argument defaults must be inside a temporary folder, or it refuses and changes
    /// nothing (`Automation.scratchModelFolders`):
    ///
    ///   Atelier --add-folder-check [-modelsDirectory A -additionalModelsDirectories '(B)'] \
    ///     [--lora FILE.safetensors] [--download FILE] [--show models --snapshot-dir DIR] [--quit]
    ///
    /// Both must be empty or missing. Chooses B, lists a stand-in model in B's Atelier file as an
    /// import there does, and checks the file and what the engine and the library find. Lists one
    /// in A too, and checks a missing chosen folder falls back to A. Stand-in Draw Things lists in
    /// both folders must come out byte for byte as they went in. With
    /// `--lora FILE`, imports that LoRA (as SDXL) and checks it was converted straight into B.
    /// With `--download FILE`, also downloads that catalog file (a small one:
    /// realesrgan_x2plus_f16.ckpt is 34 MB) into B.
    static func addFolderCheck(_ model: CreateModel, library: ModelLibrary) {
      Task { @MainActor in
        func log(_ message: String) { print(message); fflush(stdout) }
        func check(_ ok: Bool, _ message: String) { log((ok ? "PASS " : "FAIL ") + message) }
        let args = CommandLine.arguments
        // The choice is saved like any other setting; put back what was there before exiting.
        let saved = UserDefaults.standard.string(forKey: ModelLibrary.addFolderKey)
        // Draw Things' lists, which Atelier must never write: stand-ins whose bytes are checked at the end.
        var drawThingsLists: [URL: Data] = [:]
        @MainActor func finish() {
          RunDefaults.set(saved, forKey: ModelLibrary.addFolderKey)
          if let index = args.firstIndex(of: "--snapshot-dir"), index + 1 < args.count {
            snapshot(to: URL(fileURLWithPath: args[index + 1]).appendingPathComponent("add-folder.png"))
          }
          checkDrawThingsListsUntouched()
          log("DONE add folder check")
          if args.contains("--quit") { exit(0) }
        }
        let fm = FileManager.default
        // Temporary folders only: its own, or the ones named on the command line (refused unless
        // temporary), never the saved ones.
        let folders = await scratchModelFolders(model, count: 2, for: "--add-folder-check")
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
        await model.reloadModels()
        await library.refresh()
        func here(_ file: String, _ folder: URL) -> Bool { fm.fileExists(atPath: folder.appendingPathComponent(file).path) }
        func registered(_ folder: URL) -> [String] {
          ModelLibrary.atelierModels(in: folder).filter { !$0.contains("canary") }
        }
        for folder in [a, b] {
          for (name, text) in [("custom.json", #"[{"name": "Canary", "file": "add_check_canary_f16.ckpt", "version": "sdxl_base_v0.9", "prefix": "", "upcast_attention": false, "default_scale": 16}]"#), ("custom_lora.json", #"[{"name": "Canary", "file": "add_check_canary_lora_f16.ckpt", "version": "sdxl_base_v0.9", "prefix": ""}]"#)] {
            let url = folder.appendingPathComponent(name)
            fm.createFile(atPath: url.path, contents: Data(text.utf8))
            drawThingsLists[url] = Data(text.utf8)
          }
        }
        func checkDrawThingsListsUntouched() {
          check(drawThingsLists.allSatisfy { fm.contents(atPath: $0.key.path) == $0.value }, "Draw Things' lists in A and B are byte for byte as they were")
        }

        check(library.addFolder.standardizedFileURL == a.standardizedFileURL, "adds to the first folder by default")
        library.setAddFolder(b)
        check(library.addFolder.standardizedFileURL == b.standardizedFileURL, "adds to the chosen folder")
        check(!library.isEngineFolder(b), "the chosen folder isn't the one the engine writes to")

        // What an import into B does once the converter has written there.
        let file = "add_check_f16.ckpt", encoder = "add_check_clip_vit_l14_f16.ckpt"
        for (name, size) in [(file, 3 << 20), (file + "-tensordata", 1 << 20), (encoder, 4096)] {
          fm.createFile(atPath: b.appendingPathComponent(name).path, contents: Data(count: size))
        }
        var specification = ModelLibrary.specification(for: file, template: template)
        specification.clipEncoder = encoder
        do {
          try library.registerImported(specification, in: b)
        } catch {
          log("FAIL listing the import: \(error.localizedDescription)")
        }
        check(registered(b) == [file] && registered(a).isEmpty, "listed in B's Atelier file only")
        check(ModelZoo.specificationForModel(file) != nil, "the engine knows the imported model")
        await library.afterChange()
        check(library.catalog.contains { $0.file == file && $0.isDownloaded }, "the library lists it as downloaded")
        check(library.folders[file]?.standardizedFileURL == b.standardizedFileURL, "the library finds it in B")

        // The Atelier file edited outside the app, then Refresh.
        let registry = ModelRegistry.url(in: b)
        if let data = fm.contents(atPath: registry.path), var file = try? ModelRegistry.parse(data), !file.models.isEmpty {
          file.update(file.models[0].file ?? "", .model) { fields in
            fields["name"] = .string("Renamed Outside")
            fields["default_scale"] = .number(12)
          }
          try? ModelRegistry.encode(file).write(to: registry)
          await library.refresh(rereadingModelLists: true)
          check(model.models.contains { $0.file == file.models[0].file && $0.name == "Renamed Outside" }, "Refresh shows a name edited in the Atelier file")
          check(ModelZoo.specificationForModel(file.models[0].file ?? "")?.defaultScale == 12, "Refresh gives the engine a field edited in the Atelier file")
          try? Data(#"{"format": 1, "models": [], "loras": []}"#.utf8).write(to: registry)
          await library.refresh(rereadingModelLists: true)
          check(!model.models.contains { $0.file == file.models[0].file }, "Refresh drops a model removed from the Atelier file")
          try? data.write(to: registry)
          await library.refresh(rereadingModelLists: true)
        }

        // The first folder, which the engine writes new files to, lists in its own Atelier file too.
        let first = "add_check_first_f16.ckpt"
        fm.createFile(atPath: a.appendingPathComponent(first).path, contents: Data(count: 1024))
        try? library.registerImported(ModelLibrary.specification(for: first, template: template), in: a)
        check(registered(a) == [first], "listed in A's Atelier file")

        // An Atelier file that can't be read is never written over: the listing fails instead.
        let unreadable = Data("{ not json".utf8)
        fm.createFile(atPath: ModelRegistry.url(in: a).path + ".saved", contents: fm.contents(atPath: ModelRegistry.url(in: a).path))
        fm.createFile(atPath: ModelRegistry.url(in: a).path, contents: unreadable)
        var refused = false
        do {
          try library.registerImported(ModelLibrary.specification(for: "add_check_refused_f16.ckpt", template: template), in: a)
        } catch {
          refused = true
        }
        check(refused && fm.contents(atPath: ModelRegistry.url(in: a).path) == unreadable, "an unreadable Atelier file refuses the write and stays as it was")
        try? fm.removeItem(at: ModelRegistry.url(in: a))
        try? fm.moveItem(atPath: ModelRegistry.url(in: a).path + ".saved", toPath: ModelRegistry.url(in: a).path)

        // A chosen folder that's gone falls back to the first; one that's still a models folder
        // but can't be reached says so.
        let missing = b.appendingPathComponent("missing")
        library.addFolderPath = missing.path
        check(library.addFolder.standardizedFileURL == a.standardizedFileURL, "a missing chosen folder falls back to A")
        check(library.addFolderNotice == nil, "a folder that's no longer a models folder needs no notice")
        let additional = model.additionalModelsDirectories
        model.additionalModelsDirectories = additional + [missing.path]
        check(
          library.addFolderNotice == "missing isn't connected; adding to \(library.folderName(a))",
          "an unplugged chosen folder says where new files go instead (\(library.addFolderNotice ?? "none"))")
        model.additionalModelsDirectories = additional
        library.setAddFolder(b)
        check(library.addFolderNotice == nil, "a reachable chosen folder needs no notice")

        if let index = args.firstIndex(of: "--lora"), index + 1 < args.count {
          let source = URL(fileURLWithPath: args[index + 1])
          library.prepareImport([source])
          library.runImports(version: ModelVersion.sdxlBase.rawValue)
          while library.isImporting { try? await Task.sleep(for: .milliseconds(100)) }
          let stem = Importer.cleanup(filename: source.deletingPathExtension().lastPathComponent)
          let lora = stem + "_lora_f16.ckpt"
          if let message = library.errorMessage { log("FAIL LoRA import: \(message)") }
          check(here(lora, b) && !here(lora, a), "the LoRA was converted straight into B")
          check(library.loras.contains { $0.file == lora && $0.source == .atelier(b) } && ((try? ModelRegistry.read(folder: b)) ?? nil)?.lists(lora, .lora) == true, "the LoRA is listed in B's Atelier file")
        }

        if let index = args.firstIndex(of: "--download"), index + 1 < args.count {
          let download = args[index + 1]
          log("downloading \(download) into B")
          do {
            try await ModelLibrary.downloadModel(download, into: b) { name, index, total, written, expected in
              if written == expected { print("  \(name) \(index) of \(total): \(written) bytes") }
            }
            check(here(download, b) && !here(download, a), "the download is in B, not A")
          } catch {
            log("FAIL download: \(error.localizedDescription)")
          }
        }
        await library.refresh()
        if let index = args.firstIndex(of: "--show"), index + 1 < args.count { try? await Task.sleep(for: .seconds(1)) }
        finish()
      }
    }
  }
#endif
