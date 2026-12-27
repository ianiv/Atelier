@preconcurrency import _MediaGenerationKit
@preconcurrency import DataModels
import Foundation

/// User-facing settings persisted in UserDefaults.
nonisolated enum AppSettings {
  private static let modelsDirectoryKey = "modelsDirectory"

  /// Models directory: the saved setting, else `DRAWTHINGS_MODELS_DIR`, else ~/Documents/Models
  /// (MGK's own default).
  static var modelsDirectory: String {
    get {
      if let saved = RunDefaults.store.string(forKey: modelsDirectoryKey), !saved.isEmpty {
        return saved
      }
      return defaultModelsDirectory
    }
    set {
      RunDefaults.set(newValue, forKey: modelsDirectoryKey)
    }
  }

  /// The models directory without a saved setting.
  static var defaultModelsDirectory: String {
    if let env = ProcessInfo.processInfo.environment["DRAWTHINGS_MODELS_DIR"], !env.isEmpty {
      return env
    }
    return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("Models", isDirectory: true).path
  }

  private static let additionalModelsDirectoriesKey = "additionalModelsDirectories"

  /// More folders models and LoRAs are read from, after `modelsDirectory`. Downloads and imports
  /// still go to `modelsDirectory`.
  static var additionalModelsDirectories: [String] {
    get { RunDefaults.store.stringArray(forKey: additionalModelsDirectoriesKey) ?? [] }
    set { RunDefaults.set(newValue, forKey: additionalModelsDirectoriesKey) }
  }

  /// The models folders that can be read now, in the order a file is looked up: the models
  /// directory, then the additional folders as listed, without duplicates. A folder that's missing
  /// (on a disconnected drive, say) is left out until it's back. The default models directory
  /// always counts: it's made on first use.
  static func availableModelsDirectories(primary: String, additional: [String])
    -> [String]
  {
    var seen = Set<String>()
    var folders: [String] = []
    for (index, path) in ([primary] + additional).enumerated() {
      let key = URL(fileURLWithPath: path).standardizedFileURL.path
      guard !path.isEmpty, seen.insert(key).inserted else { continue }
      if FolderBookmarks.isReachable(path) || (index == 0 && path == defaultModelsDirectory) {
        folders.append(path)
      }
    }
    return folders
  }

  /// Forgets the saved models directory, back to the default. The default isn't saved: on iPad
  /// it's inside the app's container, whose path can change when the app is updated.
  static func useDefaultModelsDirectory() {
    RunDefaults.store.removeObject(forKey: modelsDirectoryKey)
  }

  /// Whether exported, saved and dragged images carry their generation settings (on by default).
  static let embedsSettingsKey = "embedSettingsInImages"
  static var embedsSettings: Bool {
    RunDefaults.store.object(forKey: embedsSettingsKey) as? Bool ?? true
  }

  /// Whether exported, copied, dragged and output-folder images keep the detail of a step's finer
  /// layers (a zoomed refine, a Draw Things upscale), larger than the image (on by default), or
  /// come at the image's own size, as the canvas and History show it.
  static let exportsFullDetailKey = "exportRefinedImagesAtFullDetail"
  static var exportsFullDetail: Bool {
    RunDefaults.store.object(forKey: exportsFullDetailKey) as? Bool ?? true
  }

  /// Whether each generated image is also written to the output folder (off by default, as in
  /// Draw Things). A project can override it (`ProjectOutput`).
  static let savesToOutputFolderKey = "saveToOutputFolder"
  static var savesToOutputFolder: Bool {
    RunDefaults.store.object(forKey: savesToOutputFolderKey) as? Bool ?? false
  }

  /// Whether Atelier badges its icon and posts a notification when a generation finishes in the
  /// background (on by default).
  static let notifiesKey = "notifyWhenFinished"
  static var notifies: Bool {
    RunDefaults.store.object(forKey: notifiesKey) as? Bool ?? true
  }

  /// Whether the Mac is kept from sleeping on its own while a job runs (on by default). Only
  /// system sleep: the display may still turn off.
  static let keepsAwakeKey = "keepMacAwakeWhileGenerating"
  static let keepsAwakeDefault = true
  static var keepsAwake: Bool {
    RunDefaults.store.object(forKey: keepsAwakeKey) as? Bool ?? keepsAwakeDefault
  }

  /// Whether the canvas plays a video run's step preview (off by default: it shows the first
  /// frame). The preview's few rough frames change completely every step, so playing them
  /// flickers and flashes. Set by the play/stop control over the preview, and kept for every run.
  static let playsVideoPreviewsKey = "playVideoPreviews"

  /// The default output folder; a project can name its own (`ProjectOutput`).
  static let outputFolderKey = "outputFolder"
  static var outputFolder: String {
    if let saved = RunDefaults.store.string(forKey: outputFolderKey), !saved.isEmpty {
      return saved
    }
    return defaultOutputFolder
  }
  static var defaultOutputFolder: String {
    historyDirectory.appendingPathComponent("Output", isDirectory: true).path
  }

  /// Root of the history folder: ~/Pictures/Atelier on the Mac; on iPad, Atelier in the app's
  /// Documents, which Files shows.
  static var historyDirectory: URL {
    #if os(macOS)
      let parent = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask)[0]
    #else
      let parent = URL.documentsDirectory
    #endif
    return parent.appendingPathComponent("Atelier", isDirectory: true)
  }
}

/// Engine settings from Draw Things' Machine Settings. Each is stored in UserDefaults and handed to
/// the engine under the dictionary key and raw values Draw Things uses (`ModelPreloader.swift`).
/// No value means Automatic: the engine picks from the device, as Draw Things does.
nonisolated enum PerformanceSetting: String, CaseIterable, Identifiable {
  case jitWeightsLoading = "external_store_v2"
  case weightsCacheSize = "total_weights_cache"
  case metalFlashAttention = "use_mfa_v4"
  case appleNeuralEngine = "use_mfa_apple_neural_engine_v2"
  case mergeLoRA = "merge_lora"

  var id: String { rawValue }

  /// UserDefaults key; `automatic` (-1) or no value means Automatic.
  var defaultsKey: String { "performance." + rawValue }
  static let automatic = -1

  var value: Int? {
    // A launch argument (`-performance.merge_lora 1`, for scripted runs) arrives as a string.
    let object = RunDefaults.store.object(forKey: defaultsKey)
    let saved = object as? Int ?? (object as? String).flatMap { Int($0) }
    return saved == Self.automatic ? nil : saved
  }

  var title: String {
    switch self {
    case .jitWeightsLoading: "JIT Weights Loading"
    case .weightsCacheSize: "Weights Cache Size"
    case .metalFlashAttention: "Metal Flash Attention"
    case .appleNeuralEngine: "Use Apple Neural Engine for 8-bit S Models"
    case .mergeLoRA: "Merge LoRA"
    }
  }

  var detail: String {
    switch self {
    case .jitWeightsLoading:
      #if os(macOS)
        "Loads weights only when they're needed. Saves RAM on smaller Macs at some cost in speed."
      #else
        "Loads weights only when they're needed. Saves RAM on iPads with less memory at some cost in speed."
      #endif
    case .weightsCacheSize:
      "Keeps copies of model weights in memory so large models reload in under a second instead of several. Lower it to use less RAM."
    case .metalFlashAttention:
      "Faster attention on Apple silicon. Quantized attention is faster still on M5 and later."
    case .appleNeuralEngine:
      "Runs 8-bit S models on the Neural Engine. Usually faster on M4; on M5 often slower but more power efficient."
    case .mergeLoRA:
      "Merging LoRA weights into the model is 10–30% faster. Always merges only on full-precision models; quantized (8-bit, 4-bit) models run LoRAs separately, which keeps their weights small and the LoRA intact."
    }
  }

  /// Choices as (raw value, label), in Draw Things' order.
  var options: [(value: Int, label: String)] {
    switch self {
    case .jitWeightsLoading:
      [(1, "Always (Partial)"), (2, "Always"), (3, "Never")]
    case .weightsCacheSize:
      // Stored in units of 8 GiB, like the engine; offered up to the Mac's RAM less 8 GiB.
      (0..<max(Int(ProcessInfo.processInfo.physicalMemory >> 33), 1)).map {
        ($0, $0 == 0 ? "Off" : "\($0 * 8) GiB")
      }
    case .metalFlashAttention:
      [(0, "No"), (1, "Yes, Prefer Quantized Attention"), (2, "Yes, Prefer Non-Quantized Attention")]
    case .appleNeuralEngine:
      [(0, "No"), (1, "Yes, Prefer Apple Neural Engine Only"), (2, "Yes, Prefer Apple Neural Engine and GPU")]
    case .mergeLoRA:
      [(0, "Never"), (1, "Always")]
    }
  }

  /// What the engine picks on this Mac when nothing is set (`ModelPreloader.update…(nil)`).
  var automaticValue: Int {
    switch self {
    case .jitWeightsLoading: 0
    case .weightsCacheSize: Int(DeviceCapability.maxTotalWeightsCacheSize >> 33)
    case .metalFlashAttention: DeviceCapability.isMFASupported ? 1 : 0
    case .appleNeuralEngine: DeviceCapability.isMFAAppleNeuralEngineFaster ? 2 : 0
    case .mergeLoRA: 0
    }
  }

  var automaticLabel: String {
    // Automatic JIT loading decides per model and device; the others resolve to one choice.
    if self == .jitWeightsLoading { return "Automatic" }
    let label = options.first { $0.value == automaticValue }?.label ?? "\(automaticValue)"
    return "Automatic (\(label))"
  }

  /// Decode step previews with the tiny autoencoder (TAESD, on the Neural Engine when it can)
  /// instead of the low-resolution latent preview. The default is the engine's
  /// `DeviceCapability.isTAESDPreferred`.
  static let highResolutionPreviewKey = "performance.highResolutionPreview"
  static var highResolutionPreview: Bool {
    RunDefaults.store.object(forKey: highResolutionPreviewKey) as? Bool
      ?? DeviceCapability.isTAESDPreferred
  }
}
