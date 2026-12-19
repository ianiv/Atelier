@preconcurrency import DataModels
@preconcurrency import Diffusion
import Foundation
@preconcurrency import ImageGenerator
@preconcurrency import LocalImageGenerator
@preconcurrency import ModelZoo
@preconcurrency import NNC
import Synchronization

/// What keeps a scripted run (`Automation`) from changing the person's model files by loading them.
///
/// The engine rewrites a model file the first time it loads it: `TensorData.makeExternalData`
/// moves the file's weights out into `<file>-tensordata`. Most text encoders do it whenever they
/// load, whatever JIT Weights Loading says (`TextEncoder`'s `encode…` functions), and
/// `LocalImageGenerator`'s runs do it to the model, its stage models, the refiner, the text
/// encoder, the controls, the VAEs and the diffusion mapping when it loads them on demand. It
/// passes over a file whose weights are already mostly in `-tensordata`
/// (`TensorData.externalStoreExists`) and trailer stores (`DynamicGraph.Store.isTrailerStore`),
/// which are read only, and makes a store where a file is missing. A scripted run refuses to load
/// any file outside a temporary folder that would be rewritten or made, before the engine sees it.
nonisolated enum ModelRewriteGuard {
  /// What decides whether a load can rewrite a file.
  struct FileState: Equatable {
    var exists: Bool
    var isTemporary: Bool
    var isSQLite: Bool
    var isTrailerStore: Bool
    var hasExternalStore: Bool
  }

  /// Whether the engine's first load of the file would write it in a folder a scripted run must
  /// leave alone: rewrite a SQLite store, or make one where there's no file (`makeExternalData`
  /// opens the path writable, which creates it). Any other file it leaves alone.
  static func wouldRewrite(_ state: FileState) -> Bool {
    guard !state.isTemporary else { return false }
    guard state.exists else { return true }
    return state.isSQLite && !state.isTrailerStore && !state.hasExternalStore
  }

  static func state(of path: String, isTemporary: (String) -> Bool = ScratchFolders.isTemporary) -> FileState {
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue else {
      return FileState(exists: false, isTemporary: isTemporary(path), isSQLite: false, isTrailerStore: false, hasExternalStore: false)
    }
    let isSQLite = Self.isSQLite(path)
    return FileState(
      exists: true, isTemporary: isTemporary(path), isSQLite: isSQLite,
      isTrailerStore: isSQLite && DynamicGraph.Store.isTrailerStore(path),
      hasExternalStore: TensorData.externalStoreExists(filePath: path))
  }

  /// The paths in `paths` a load would rewrite, in order, each once.
  static func refused(_ paths: [String], state: (String) -> FileState = { ModelRewriteGuard.state(of: $0) }) -> [String] {
    var seen = Set<String>()
    return paths.filter { seen.insert($0).inserted && wouldRewrite(state($0)) }
  }

  private static func isSQLite(_ path: String) -> Bool {
    guard let handle = FileHandle(forReadingAtPath: path) else { return false }
    defer { try? handle.close() }
    let header = (try? handle.read(upToCount: 16)) ?? Data()
    return header == Data("SQLite format 3\0".utf8)
  }

  /// What a run loads weights for, as `ModelPreloader.externalOnDemand`'s `variant` names it.
  enum Part {
    case model, textEncoder, autoencoder, control, diffusionMapping
  }

  /// Whether a run loads `part` on demand, which first moves its weights into `-tensordata`:
  /// `ModelPreloader.externalOnDemand` with JIT Weights Loading at `jit`, and for the model, its
  /// stage models and the refiner `externalOnDemandPartially` too (`LocalImageGenerator`'s
  /// `generateTextOnly`). `is8BitModel` as the generator passes it, which it does for the model only.
  static func loadsOnDemand(
    _ part: Part, version: ModelVersion, scale: DeviceCapability.Scale, jit: JITWeightsLoading, is8BitModel: Bool,
    memoryCapacity: MemoryCapacity = DeviceCapability.memoryCapacity
  ) -> Bool {
    func device(force: Bool) -> Bool {
      DeviceCapability.externalOnDemand(version: version, scale: scale, force: force, is8BitModel: part == .model && is8BitModel)
    }
    let onDemand: Bool
    switch jit {
    case .alwaysFully:
      onDemand = device(force: true)
    case .never:
      onDemand = false
    case .automatic, .alwaysPartially:
      if DeviceCapability.isLowPerformance {
        onDemand = device(force: false)
      } else {
        switch part {
        case .model:
          onDemand = device(force: false)
        case .textEncoder:
          onDemand = version == .minimaxH3 || version == .minimaxH3Image
        case .autoencoder:
          onDemand = false
        case .diffusionMapping:
          onDemand = device(force: !DeviceCapability.isGoodPerformance)
        case .control:
          // Below Max Performance the preloader weighs the version and the number of controls;
          // taken as on demand there.
          onDemand = DeviceCapability.isMaxPerformance ? device(force: false) : true
        }
      }
    }
    guard part == .model, !onDemand else { return onDemand }
    return externalOnDemandPartially(
      version: version, memoryCapacity: memoryCapacity, externalOnDemand: false,
      isPartialOffloadPreferred: jit == .alwaysPartially)
  }

  /// `loadsOnDemand` for a run of `model` at `width` × `height` with the app's JIT Weights Loading.
  static func loadsOnDemand(model: String, width: Int, height: Int, hasLoRAs: Bool) -> (Part) -> Bool {
    let version = ModelZoo.versionForModel(model)
    let scale = DeviceCapability.Scale(
      widthScale: UInt16(clamping: max(width, 64) / 64), heightScale: UInt16(clamping: max(height, 64) / 64))
    let jit = PerformanceSetting.jitWeightsLoading.value.flatMap(JITWeightsLoading.init(rawValue:)) ?? .automatic
    // With LoRAs the generator may merge them into the weights, which it treats as a full-precision
    // model; taken as one then.
    let is8BitModel = ModelZoo.is8BitModel(model) && !hasLoRAs
    return { loadsOnDemand($0, version: version, scale: scale, jit: jit, is8BitModel: is8BitModel) }
  }

  /// Which of a run's text encoder files (`textEncoderFiles`) the text encoder for `version`
  /// rewrites whenever it loads them: the `TensorData.makeExternalData(for: filePaths[n])` in each
  /// of `TextEncoder.encode`'s encoders.
  static func textEncodersRewritten(by version: ModelVersion, textEncoderVersion: TextEncoderVersion?) -> [Int] {
    switch version {
    case .v1, .v2, .kandinsky21, .svdI2v, .wurstchenStageB, .wurstchenStageC, .seedvr2_3b, .seedvr2_7b, .hiDreamO1:
      []
    case .sdxlBase, .sdxlRefiner, .ssd1b:
      textEncoderVersion == .chatglm3_6b ? [0] : []
    case .sd3, .sd3Large:
      [2]
    case .qwenImage:
      [0, 1]
    case .hiDreamI1:
      [0, 3]
    case .minimaxH3, .minimaxH3Image, .pixart, .auraflow, .flux1, .zImage, .ernieImage, .flux2, .fibo2, .flux3_5b,
         .mossImage, .flux2_9b, .flux2_4b, .ideogram4, .ideogram4_6, .krea2, .cosmos2_5_2b, .cosmos2_5_2_9b, .ltx2, .ltx2_3,
         .hunyuanVideo, .wan21_1_3b, .wan21_14b, .wan22_5b, .longcatVideoAvatar1_5, .qwenImage2_1:
      [0]
    }
  }

  /// The files a run of `model` would rewrite as it loads them, by the names
  /// `LocalImageGenerator`'s `generateTextOnly` (and its image, inpaint and video siblings) gives
  /// them: the model, its stage models and `refiner` when it loads them on demand; of the text
  /// encoders (`textEncoderFiles`: the model's text encoder, or the engine's default when it has
  /// none or it isn't there, then its CLIP and T5 encoders that are there) those its text encoder
  /// rewrites, and the first when it loads it on demand; the VAEs (`autoencoderFiles(forModel:)`:
  /// the run's `autoencoderForDecoding` and `autoencoderForEncoding`, each in place of the model's
  /// own or the default), the diffusion mapping and `controls` when it loads them on demand. LoRAs
  /// never: `LoRALoader` opens them read only.
  static func engineFiles(
    model: String, refiner: String?, controls: [String] = [], vae: VAEChoices.Override = .none,
    onDemand: (Part) -> Bool, isDownloaded: (String) -> Bool = { ModelZoo.isModelDownloaded($0) }
  ) -> [String] {
    var files: [String] = []
    if onDemand(.model) {
      files += [model] + ModelZoo.stageModelsForModel(model)
      if let refiner, refiner != model, isDownloaded(refiner) { files.append(refiner) }
    }
    let textEncoders =
      [ModelZoo.textEncoderForModel(model).flatMap { isDownloaded($0) ? $0 : nil } ?? ImageGeneratorUtils.defaultTextEncoder]
        + ModelZoo.CLIPEncodersForModel(model).filter(isDownloaded)
        + (ModelZoo.T5EncoderForModel(model).flatMap { isDownloaded($0) ? [$0] : nil } ?? [])
    var rewritten = Set(textEncodersRewritten(
      by: ModelZoo.versionForModel(model), textEncoderVersion: ModelZoo.textEncoderVersionForModel(model)))
    if onDemand(.textEncoder) { rewritten.insert(0) }
    files += textEncoders.indices.filter(rewritten.contains).map { textEncoders[$0] }
    if onDemand(.autoencoder) {
      let modelVAE = ModelZoo.autoencoderForModel(model).flatMap { isDownloaded($0) ? $0 : nil } ?? ImageGeneratorUtils.defaultAutoencoder
      files += [vae.decoding ?? modelVAE, vae.encoding ?? modelVAE]
    }
    if onDemand(.diffusionMapping), let mapping = ModelZoo.diffusionMappingForModel(model), isDownloaded(mapping) {
      files.append(mapping)
    }
    if onDemand(.control) { files += controls }
    var seen = Set<String>()
    return files.filter { !$0.isEmpty && seen.insert($0).inserted }
  }

  /// The paths the engine reads a run's `engineFiles` from.
  static func enginePaths(
    model: String, refiner: String?, controls: [String] = [], vae: VAEChoices.Override = .none, width: Int, height: Int,
    hasLoRAs: Bool
  ) -> [String] {
    engineFiles(
      model: model, refiner: refiner, controls: controls, vae: vae,
      onDemand: loadsOnDemand(model: model, width: width, height: height, hasLoRAs: hasLoRAs)
    ).map { ModelZoo.filePathForModelDownloaded($0) }
  }

  static func refusal(_ path: String, exists: Bool = true) -> String {
    let name = (path as NSString).lastPathComponent
    guard exists else {
      return "FAIL scripted run: refusing to load \(path): it isn't there, and the engine would create it as it loads it. "
        + "Install it, or run with a temporary models folder (-modelsDirectory or -additionalModelsDirectories). Nothing was loaded."
    }
    return "FAIL scripted run: refusing to load \(path): the engine would rewrite it on its first load, moving its weights into \(name)-tensordata. "
      + "Load the model once in Atelier, or run on a copy in a temporary models folder (-modelsDirectory or -additionalModelsDirectories). Nothing was loaded."
  }

  /// In a scripted run, ends the run (status 2) before the engine loads any of `paths` when it
  /// would write one of them. `paths` is worked out only in a scripted run.
  static func refuseRewritesInScriptedRun(_ paths: @autoclosure () -> [String]) {
    guard Automation.isRequested else { return }
    let refused = refused(paths())
    guard !refused.isEmpty else { return }
    for path in refused { print(refusal(path, exists: FileManager.default.fileExists(atPath: path))) }
    fflush(stdout)
    // Nothing was loaded, so the exit check has nothing to report.
    ModelFileStamps.reportsUnchanged(false)
    exit(2)
  }
}

/// The size and date of every model file in the models folders outside a temporary folder, taken
/// when a scripted run starts and compared when it exits (`exit`, which quitting also calls): a
/// change to any of them, by the run or by anything else writing there meanwhile (Atelier or Draw
/// Things open, a download), is reported (`FAIL model file changed during the run`) and the run
/// exits with status 1. A crash, a signal (a timeout's SIGTERM) or `_exit` skips the check. Stats
/// only.
nonisolated enum ModelFileStamps {
  struct Stamp: Equatable {
    var size: Int64
    var modified: Date
  }

  /// Weights files: engine stores and their `-tensordata`, and the formats imports and the
  /// upscalers read.
  static func isModelFile(_ name: String) -> Bool {
    name.hasSuffix("-tensordata")
      || ["ckpt", "safetensors", "pth", "pt", "bin", "gguf", "mlmodel"].contains((name as NSString).pathExtension.lowercased())
  }

  /// The engine's own models folder, which it reads ahead of the others
  /// (`ModelZoo.internalFilePathForModelDownloaded`, which also makes it).
  static var documentsModels: String {
    FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("Models").path ?? ""
  }

  /// Keyed by `folder` + the file's path inside it, as spelled in `folders`.
  static func take(in folders: [String]) -> [String: Stamp] {
    var stamps: [String: Stamp] = [:]
    for folder in folders {
      guard let files = FileManager.default.enumerator(atPath: folder) else { continue }
      while let relative = files.nextObject() as? String {
        let name = (relative as NSString).lastPathComponent
        if name.hasPrefix(".") {
          files.skipDescendants()
          continue
        }
        guard isModelFile(name) else { continue }
        let path = (folder as NSString).appendingPathComponent(relative)
        var info = stat()
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { continue }
        let modified = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
        stamps[path] = Stamp(size: Int64(info.st_size), modified: modified)
      }
    }
    return stamps
  }

  /// The paths that changed, appeared or went away between `before` and `after`, sorted.
  static func changes(from before: [String: Stamp], to after: [String: Stamp]) -> [String] {
    Set(before.keys).union(after.keys).filter { before[$0] != after[$0] }.sorted()
  }

  private static let watched = Mutex<(folders: [String], stamps: [String: Stamp])?>(nil)
  private static let printsUnchanged = Atomic<Bool>(true)

  /// Whether the exit check says so when nothing changed (a FAIL is always printed).
  static func reportsUnchanged(_ reports: Bool) {
    printsUnchanged.store(reports, ordering: .relaxed)
  }

  /// Stamps the files in `folders` (those outside a temporary folder) and compares them at exit.
  /// Called once a run.
  static func watch(_ folders: [String]) {
    let outside = Array(Set(folders.filter { !$0.isEmpty && !ScratchFolders.isTemporary($0) })).sorted()
    let stamps = take(in: outside)
    watched.withLock { $0 = (outside, stamps) }
    atexit { ModelFileStamps.compareAtExit() }
  }

  private static func compareAtExit() {
    guard let (folders, before) = watched.withLock({ $0 }) else { return }
    let changed = changes(from: before, to: take(in: folders))
    guard !changed.isEmpty else {
      if printsUnchanged.load(ordering: .relaxed) {
        print("PASS model files unchanged (\(before.count) files in \(folders.count) models folders)")
        fflush(stdout)
      }
      return
    }
    for path in changed { print("FAIL model file changed during the run: \(path)") }
    fflush(stdout)
    // Status 1 whatever the run's own was; `_exit`, as `exit` can't be called again from here.
    _exit(1)
  }
}
