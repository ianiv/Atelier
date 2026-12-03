#if os(macOS)
  import Foundation

  extension Automation {
    /// Refuses a scripted check that would change files outside a temporary folder: prints FAIL
    /// lines naming each folder and exits (status 2) before anything is touched. Every check that
    /// creates, writes, moves or deletes in a folder it didn't make itself calls this first, with
    /// every such folder (`ScratchFolders`).
    @MainActor static func requireScratch(_ paths: [String], for check: String) {
      let outside = paths.filter { !ScratchFolders.isTemporary($0) }
      guard !outside.isEmpty else { return }
      for path in outside {
        print("FAIL \(check): refusing to change \(path): it isn't in a temporary folder (\(ScratchFolders.roots.joined(separator: " or ")))")
      }
      print("FAIL \(check): nothing was changed. Run it without folder flags (it makes its own temporary folders) or point them inside a temporary folder.")
      fflush(stdout)
      exit(2)
    }

    /// Whether the command line names the models folders (`-modelsDirectory`,
    /// `-additionalModelsDirectories`), rather than the saved settings supplying them.
    nonisolated static var namesModelsFolders: Bool {
      CommandLine.arguments.contains("-modelsDirectory") || CommandLine.arguments.contains("-additionalModelsDirectories")
    }

    /// The models folders a check that writes stand-in models works in: the ones the command line
    /// names, which must all be in a temporary folder (else the run is refused), or, without folder
    /// flags, `count` new empty folders it makes in the temporary directory and points the app at
    /// (the first as the models folder, the rest as additional folders). Never the saved ones.
    @MainActor static func scratchModelFolders(_ model: CreateModel, count: Int, for check: String) async -> [URL] {
      if namesModelsFolders {
        let folders = [model.modelsDirectory] + model.additionalModelsDirectories
        requireScratch(folders, for: check)
        return folders.map { URL(fileURLWithPath: $0, isDirectory: true) }
      }
      guard let root = try? ScratchFolders.make(check) else {
        print("FAIL \(check): couldn't make a temporary folder")
        fflush(stdout)
        exit(2)
      }
      let folders = (0..<count).map { root.appendingPathComponent(String(UnicodeScalar(UInt8(65 + $0))), isDirectory: true) }
      for folder in folders {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      }
      print("\(check): working in \(root.path)")
      fflush(stdout)
      // Set on the model only (not the saved settings), and reread as a change of folders would.
      // The launch's own read of the saved folders may still be running and would put them back
      // when it ends, so read again until the temporary folders are the ones in use, and stay so.
      model.modelsDirectory = folders[0].path
      model.additionalModelsDirectories = folders.dropFirst().map(\.path)
      let expected = folders.map(\.path)
      var steady = 0
      for _ in 0..<60 where steady < 3 {
        if model.availableModelsDirectories == expected, !model.isReloadingModels {
          steady += 1
        } else {
          steady = 0
          if !model.isReloadingModels { await model.reloadModels() }
        }
        try? await Task.sleep(for: .milliseconds(500))
      }
      requireScratch(model.availableModelsDirectories, for: check)
      guard model.availableModelsDirectories == expected else {
        print("FAIL \(check): the app didn't switch to its temporary folders (\(model.availableModelsDirectories)); nothing was changed")
        fflush(stdout)
        exit(2)
      }
      return folders
    }

    /// The flags that make the engine rewrite model files in place (JIT Weights Loading forced on).
    nonisolated static var forcesModelRewrite: Bool {
      let args = CommandLine.arguments
      guard let index = args.firstIndex(of: "-performance.external_store_v2"), index + 1 < args.count else { return false }
      return args[index + 1] != "0"
    }
  }
#endif
