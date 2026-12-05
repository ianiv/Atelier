#if os(macOS)
  import Foundation
  @preconcurrency import ModelZoo

  extension Automation {
    /// `--registry-check`: Atelier's own model lists (`atelier-models.json`) and the read-only copy
    /// of Draw Things' lists, in temporary folders only.
    ///
    ///     Atelier --registry-check [-modelsDirectory A -additionalModelsDirectories '(B)'] [--quit]
    ///
    /// Without folder flags it makes its own A and B; folders named on the command line must be
    /// empty and temporary, or the run is refused. The stand-in Draw Things source is a temporary
    /// folder it makes itself. It checks that A's custom.json and custom_lora.json are copied into
    /// A's Atelier file once (migration); that a write to an Atelier file that can't be read is
    /// refused and leaves it as it was; that Sync from Draw Things brings a source's added,
    /// changed entries over, keeps one the source removes while its file is here and drops it,
    /// from the engine too, once the file goes, listing only those whose file is in a models folder; that
    /// a source that can't be read keeps listing from its copy; that Atelier's own entry beats a
    /// change in Draw Things' list; and that no Draw Things list is ever written.
    static func registryCheck(_ model: CreateModel, library: ModelLibrary) {
      Task { @MainActor in
        func log(_ message: String) { print(message); fflush(stdout) }
        func check(_ ok: Bool, _ message: String) { log((ok ? "PASS " : "FAIL ") + message) }
        let args = CommandLine.arguments
        let fm = FileManager.default
        let savedSources = DrawThingsLists.sources.map(\.path)
        var restore: [URL] = []
        @MainActor func finish() {
          for url in restore {
            try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
          }
          RunDefaults.set(savedSources, forKey: DrawThingsLists.sourcesKey)
          log("DONE registry check")
          if args.contains("--quit") { exit(0) }
        }
        let folders = await scratchModelFolders(model, count: 2, for: "--registry-check")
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
        guard let source = try? ScratchFolders.make("registry-check source") else {
          log("FAIL couldn't make a temporary source folder")
          return finish()
        }
        requireScratch([source.path], for: "--registry-check")

        let migrated = "registry_check_migrated_f16.ckpt"
        let lora = "registry_check_lora_f16.ckpt"
        let fromSource = "registry_check_source_f16.ckpt"
        let overridden = "registry_check_override_f16.ckpt"
        let absent = "registry_check_absent_f16.ckpt"
        for file in [migrated, lora, fromSource, overridden] {
          fm.createFile(atPath: a.appendingPathComponent(file).path, contents: Data("stand-in".utf8))
        }
        func entry(_ file: String, _ name: String) -> String {
          #"{"name": "\#(name)", "file": "\#(file)", "version": "sdxl_base_v0.9", "prefix": "", "upcast_attention": false, "default_scale": 16}"#
        }
        func write(_ entries: [String], to url: URL) -> Data {
          let data = Data("[\(entries.joined(separator: ", "))]".utf8)
          fm.createFile(atPath: url.path, contents: data)
          return data
        }
        func name(_ file: String) -> String? { ModelZoo.specificationForModel(file)?.name }
        var drawThingsLists: [URL: Data] = [:]
        func listsUntouched() -> Bool {
          drawThingsLists.allSatisfy { fm.contents(atPath: $0.key.path) == $0.value }
        }

        // Migration: A's own Draw Things lists are copied into A's Atelier file.
        drawThingsLists[a.appendingPathComponent("custom.json")] = write([entry(migrated, "Migrated")], to: a.appendingPathComponent("custom.json"))
        drawThingsLists[a.appendingPathComponent("custom_lora.json")] = write(
          [#"{"name": "Check LoRA", "file": "\#(lora)", "version": "sdxl_base_v0.9", "prefix": ""}"#], to: a.appendingPathComponent("custom_lora.json"))
        await model.reloadModels()
        await library.refresh()
        let file = (try? ModelRegistry.read(folder: a)) ?? nil
        check(
          file?.models.compactMap(\.file) == [migrated] && file?.loras.compactMap(\.file) == [lora]
            && file?.models.first?[ModelRegistry.originKey] == .string("migrated"),
          "A's custom.json and custom_lora.json entries were copied into A's Atelier file")
        check(Set(file?.migrated.keys.map(\.self) ?? []) == ["custom.json", "custom_lora.json"], "both lists are recorded as copied")
        check(name(migrated) == "Migrated", "the engine knows the migrated model")
        check(library.loras.contains { $0.file == lora && $0.source.isAtelier }, "the library lists the migrated LoRA from Atelier's file")
        check(listsUntouched(), "A's Draw Things lists are byte for byte as they were")

        // A write to an Atelier file that can't be read is refused.
        let locked = ModelRegistry.url(in: b)
        let lockedText = Data(#"{"format": 1, "models": []}"#.utf8)
        fm.createFile(atPath: locked.path, contents: lockedText)
        try? fm.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        restore.append(locked)
        let template = ModelZoo.builtinSpecifications.first { $0.version == .sdxlBase }
        var refused = false
        if let template {
          do {
            try library.registerConverted(file: "registry_check_refused_f16.ckpt", in: b, template: template)
          } catch {
            refused = true
          }
        }
        try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: locked.path)
        check(refused && fm.contents(atPath: locked.path) == lockedText, "a write to an Atelier file that can't be read is refused and leaves it as it was")

        // A Draw Things source, synced with the button's call.
        let sourceList = source.appendingPathComponent("custom.json")
        var sourceText = write([entry(fromSource, "Source One"), entry(overridden, "DT Original"), entry(absent, "Absent")], to: sourceList)
        DrawThingsLists.addSources([source])
        await model.syncFromDrawThings()
        check(DrawThingsSync.shared.sources.contains { $0.standardizedFileURL == source.standardizedFileURL }, "the source is registered")
        check(name(fromSource) == "Source One" && name(overridden) == "DT Original", "Sync from Draw Things lists the source's models")
        check(name(absent) == nil, "an entry whose file isn't in a models folder isn't listed")
        check(DrawThingsSync.shared.status.diff.added == 3, "the status counts 3 added (\(DrawThingsSync.shared.status.text ?? "none"))")

        // Atelier's own entry beats a change in Draw Things' list.
        if let template {
          try? library.registerConverted(file: overridden, in: a, template: template)
        }
        sourceText = write([entry(fromSource, "Source Renamed"), entry(overridden, "DT Changed"), entry(absent, "Absent")], to: sourceList)
        await model.syncFromDrawThings()
        check(name(fromSource) == "Source Renamed", "a rename in the source comes over")
        check(name(overridden) != "DT Changed" && name(overridden) != nil, "Atelier's own entry beats the source's change")
        check(DrawThingsSync.shared.status.diff.changed == 2, "the status counts 2 changed (\(DrawThingsSync.shared.status.text ?? "none"))")

        // Removed in the source: still listed, as last read, while its file is here; gone, from
        // the engine too, once the file is.
        sourceText = write([entry(overridden, "DT Changed"), entry(absent, "Absent")], to: sourceList)
        await model.syncFromDrawThings()
        check(name(fromSource) == "Source Renamed", "an entry removed from the source stays listed while its file is here")
        check(DrawThingsSync.shared.status.diff.removed == 0, "the status counts nothing removed (\(DrawThingsSync.shared.status.text ?? "none"))")
        try? fm.removeItem(at: a.appendingPathComponent(fromSource))
        await model.syncFromDrawThings()
        check(name(fromSource) == nil, "once its file is deleted, the engine no longer knows it")
        await library.refresh()
        check(!library.catalog.contains { $0.file == fromSource }, "and the library doesn't list it")
        check(DrawThingsSync.shared.status.diff.removed == 1, "the status counts 1 removed (\(DrawThingsSync.shared.status.text ?? "none"))")
        fm.createFile(atPath: a.appendingPathComponent(fromSource).path, contents: Data("stand-in".utf8))
        await model.syncFromDrawThings()
        check(name(fromSource) == nil, "the file coming back doesn't bring back an entry the source no longer has")

        // A source that can't be read keeps listing from its copy.
        sourceText = write([entry(fromSource, "Source Back"), entry(overridden, "DT Changed")], to: sourceList)
        await model.syncFromDrawThings()
        check(name(fromSource) == "Source Back", "the entry is back")
        try? fm.setAttributes([.posixPermissions: 0], ofItemAtPath: sourceList.path)
        restore.append(sourceList)
        await model.syncFromDrawThings()
        check(name(fromSource) == "Source Back", "an unreadable source keeps listing from its copy")
        check(DrawThingsSync.shared.status.text?.hasPrefix("Couldn't read") == true, "the status says it couldn't read the list (\(DrawThingsSync.shared.status.text ?? "none"))")
        try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: sourceList.path)
        await model.syncFromDrawThings()
        check(DrawThingsSync.shared.status.failures.isEmpty, "readable again, the failure clears")

        check(fm.contents(atPath: sourceList.path) == sourceText, "the source's list is as the check last wrote it")
        check(!fm.fileExists(atPath: source.appendingPathComponent("custom_lora.json").path), "no list was made in the source")
        check(!fm.fileExists(atPath: b.appendingPathComponent("custom.json").path), "no Draw Things list was made in B")
        check(listsUntouched(), "A's Draw Things lists are still byte for byte as they were")
        finish()
      }
    }
  }
#endif
