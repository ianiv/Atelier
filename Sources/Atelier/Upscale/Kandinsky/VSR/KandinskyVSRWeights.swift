import Foundation

/// Kandinsky 6.0 VSR 2.0's files, as the model page
/// (huggingface.co/kandinskylab/Kandinsky-6.0-VSR-2.0-distilled2steps-Diffusers, MIT) publishes
/// them at `revision`, in a "Kandinsky-VSR-2.0" folder of the models directory, in the page's own
/// layout (so the reference code's `from_pretrained` reads the same folder): the SR DiT
/// `transformer/` (BF16, with F32 modulation), the KVAE `vae/` (F32), the latent upscaler bank
/// `latent_upscaler/` (BF16; ×2 and ×4) and the small configs. Read in place. The optional 8-bit
/// copy holds all three networks in one file, so with the configs it's enough for 8-bit runs: the
/// published 17.5 GB are only read by Full runs and to make the copy.
///
/// Macs only: dense attention over up to 47,616 tokens and a 1.5B-parameter decoder don't fit an
/// iPad's memory; an iPad sends it to a paired Mac (`runsHere`).
///
/// The network follows the reference inference code (github.com/kandinskylab/kandinsky-video-sr,
/// `src/kandinsky_sr/`).
nonisolated struct KandinskyVSRFiles {
  enum Failure: LocalizedError, Equatable {
    case missing, missingEightBit, missingCompanions, notOnThisDevice

    var errorDescription: String? {
      switch self {
      case .missing: "Download Kandinsky VSR 2.0 to use it."
      case .missingEightBit: "Make Kandinsky VSR's 8-bit copy to use 8-bit."
      case .missingCompanions:
        "8-bit needs Kandinsky VSR's configs (\(ByteCountFormatter.string(fromByteCount: KandinskyVSRFiles.companionBytes, countStyle: .file))): click Download."
      case .notOnThisDevice: "Kandinsky VSR runs on a paired Mac: choose one that has it in Run on."
      }
    }
  }

  /// Whether this device runs it itself: Macs only. An iPad can still send it to a paired Mac.
  static var runsHere: Bool {
    #if os(macOS)
      true
    #else
      false
    #endif
  }

  /// The files a job with `weights` reads, or why it can't run here.
  static func forJob(_ weights: UpscaleWeights) throws -> KandinskyVSRFiles {
    guard runsHere else { throw Failure.notOnThisDevice }
    let root = folder
    if let failure = missing(weights, in: root) { throw failure }
    return KandinskyVSRFiles(root: root, weights: weights)
  }

  static let folderName = "Kandinsky-VSR-2.0"
  /// Where they're downloaded from, and the commit they're pinned to: the page changes (it did on
  /// 2026-12-01), and the sizes below and the constants in `KandinskyVSRConfig` are this commit's.
  static let repository = "kandinskylab/Kandinsky-6.0-VSR-2.0-distilled2steps-Diffusers"
  static let revision = "02a370a0c968e56dfb5522c6fc9a13c5edc8059f"

  let root: URL
  let weights: UpscaleWeights

  var transformer: URL { root.appending(path: Self.transformerName) }
  var vae: URL { root.appending(path: Self.vaeName) }
  var latentUpscaler: URL { root.appending(path: Self.latentUpscalerName) }
  var eightBit: URL { root.appending(path: Self.eightBitName) }

  /// The published networks.
  static let transformerName = "transformer/diffusion_pytorch_model.safetensors"
  static let vaeName = "vae/diffusion_pytorch_model.safetensors"
  static let latentUpscalerName = "latent_upscaler/diffusion_pytorch_model.safetensors"
  /// The 8-bit copy of all three. A copy being written has another name until it's finished.
  static let eightBitName = "kandinsky_vsr_i8x.ckpt"

  /// The configs: `KandinskyVSRConfig.verify` checks them.
  static let pipelineConfigName = "model_index.json"
  static let schedulerConfigName = "scheduler/scheduler_config.json"
  static let transformerConfigName = "transformer/config.json"
  static let vaeConfigName = "vae/config.json"
  static let latentUpscalerConfigName = "latent_upscaler/config.json"

  /// The published files, relative to the folder, with their sizes in bytes at `revision`.
  static let required: [(path: String, bytes: Int64)] = [
    (pipelineConfigName, 359),
    (schedulerConfigName, 231),
    (transformerConfigName, 1214),
    (vaeConfigName, 569),
    (latentUpscalerConfigName, 2258),
    (transformerName, 3_187_645_192),
    (vaeName, 6_955_556_660),
    (latentUpscalerName, 7_308_101_968),
  ]

  /// The three networks' files.
  static let networkNames: Set<String> = [transformerName, vaeName, latentUpscalerName]

  /// The folder in the models directory.
  static var folder: URL {
    folderForChecks ?? URL(fileURLWithPath: AppSettings.modelsDirectory).appending(path: folderName)
  }

  /// Replaces `folder` for scripted checks, which read the weights from a folder named on the
  /// command line, never the models folder (as `KandinskyImageSRFiles.folderForChecks`).
  nonisolated(unsafe) static var folderForChecks: URL?

  /// Where a required file downloads from: at the pinned commit, never `main`.
  static func source(_ path: String) -> URL {
    URL(string: "https://huggingface.co/\(repository)/resolve/\(revision)/\(path)")!
  }

  /// The published files every run reads, whichever weights: the configs.
  static var companions: [(path: String, bytes: Int64)] { required.filter { !networkNames.contains($0.path) } }

  /// The published files in the order they're downloaded: the configs first (so a folder with an
  /// 8-bit copy runs as soon as they're there), then the networks, smallest first.
  static var downloadOrder: [(path: String, bytes: Int64)] {
    companions + required.filter { networkNames.contains($0.path) }.sorted { $0.bytes < $1.bytes }
  }

  /// What Download fetches for `weights` in `root`: only the configs when it's for 8-bit and the
  /// 8-bit copy is already there, else everything (the copy is made from the published networks).
  static func downloads(for weights: UpscaleWeights, in root: URL) -> [(path: String, bytes: Int64)] {
    weights == .eightBit && hasEightBitCopy(in: root) ? companions : downloadOrder
  }

  /// The companions' size together, for messages.
  static var companionBytes: Int64 { companions.reduce(0) { $0 + $1.bytes } }
  /// Every published file's size together.
  static var totalBytes: Int64 { required.reduce(0) { $0 + $1.bytes } }

  /// Whether `file` is in `root` at its full size.
  static func present(_ file: (path: String, bytes: Int64), in root: URL) -> Bool {
    let size = (try? FileManager.default.attributesOfItem(
      atPath: root.appending(path: file.path).path)[.size] as? Int64) ?? nil
    return size == file.bytes
  }

  /// Whether the configs are in `root` at their full sizes.
  static func companionsDownloaded(in root: URL) -> Bool {
    companions.allSatisfy { present($0, in: root) }
  }

  /// Whether the three published networks are in `root` at their full sizes.
  static func networksDownloaded(in root: URL) -> Bool {
    required.filter { networkNames.contains($0.path) }.allSatisfy { present($0, in: root) }
  }

  /// Whether `root` has an 8-bit copy. A copy being made has another name until it's finished,
  /// so the file being there is enough.
  static func hasEightBitCopy(in root: URL) -> Bool {
    FileManager.default.fileExists(atPath: root.appending(path: eightBitName).path)
  }

  /// Whether every published file is there at its full size.
  static var downloaded: Bool {
    let root = folder
    return companionsDownloaded(in: root) && networksDownloaded(in: root)
  }

  /// What a job with `weights` would still need in `root`; nil when the files it reads are there.
  /// Full reads every published file; 8-bit reads the configs and the 8-bit copy.
  static func missing(_ weights: UpscaleWeights, in root: URL) -> Failure? {
    switch weights {
    case .full:
      return companionsDownloaded(in: root) && networksDownloaded(in: root) ? nil : .missing
    case .eightBit:
      guard hasEightBitCopy(in: root) else { return .missingEightBit }
      return companionsDownloaded(in: root) ? nil : .missingCompanions
    }
  }

  /// The files `weights` reads in `root`, when they're all there (`missing`).
  static func installed(_ weights: UpscaleWeights, in root: URL) -> KandinskyVSRFiles? {
    missing(weights, in: root) == nil ? KandinskyVSRFiles(root: root, weights: weights) : nil
  }

  /// In the models directory, when this device runs it and the files `weights` reads are there.
  static func installed(_ weights: UpscaleWeights) -> KandinskyVSRFiles? {
    runsHere ? installed(weights, in: folder) : nil
  }
}

/// The released bundle's fixed configuration, from its configs (`transformer/config.json`,
/// `scheduler/scheduler_config.json`, `vae/config.json`, `latent_upscaler/config.json`) and the
/// reference's pipeline (`sr_pipeline.py`, `piflow_sampler.py`, `train_utils.degrade_lq_latent`).
nonisolated enum KandinskyVSRConfig {
  /// DiT width, depth, feed-forward width and time-embedding width (`model_dim`,
  /// `num_visual_blocks`, `ff_dim`, `time_dim`).
  static let hidden = 1792
  static let layers = 32
  static let feedForward = 7168
  static let timeDimension = 512
  /// RoPE's per-axis widths, time | height | width (`axes_dims`): each head is their sum, 64 wide,
  /// so 28 heads; 8 | 12 | 12 frequency pairs.
  static let ropeAxes = [16, 24, 24]
  static let headDimension = 64
  static let heads = 28
  static let ropeBase = 10000.0
  /// The angle divisors per axis (`sr_params.scale_factor["512"]`): rows and columns turn at half
  /// the rate.
  static let ropeScale: [Float] = [1, 2, 2]
  /// The RoPE tables' length per axis (`RoPE3D`'s `max_pos`): latent frames, rows and columns of
  /// one window's tile must stay under it.
  static let ropePositions = 128
  /// Latent channels (the KVAE's `z_channels`), the DiT's input (latent | anchor | mask:
  /// `in_visual_dim` doubled plus one, `visual_cond`) and its output (`out_visual_dim`: π-Flow's
  /// `n_grid` x0 grids of 64, grid-major).
  static let latentChannels = 64
  static let inputChannels = 2 * latentChannels + 1
  static let grids = 10
  static let outputChannels = grids * latentChannels

  /// The KVAE's compression and scale (`spatial_factor`, `temporal_factor`, `scaling_factor`):
  /// the latent upscaler takes the raw latent times it, the DiT works in that space and the
  /// decoder takes its result divided by it.
  static let spatialFactor = 16
  static let temporalFactor = 4
  static let vaeScale: Float = 0.910344004631042

  /// The start latent is the upscaled latent degraded like the training's LR (`lq_noise_type`
  /// `ddpm`, `lq_noise_scale` 0.7): `√(1 − 0.7²)·lq + 0.7·ε`.
  static let noiseScale: Float = 0.7
  static var signalScale: Float { (1 - noiseScale * noiseScale).squareRoot() }

  /// π-Flow's settings (scheduler_config.json): network calls, policy substeps over the whole
  /// trajectory, the last segment's size relative to the others, the time shift, the guard.
  static let calls = 2
  static let policySubsteps = 128
  static let finalStepSizeScale = 0.5
  static let shift = 5.0
  static let epsilon = 1e-6

  /// The DiT's trained bases (h, w) for `visual_size` 512 (constants.py `RESOLUTIONS[512]`), in the
  /// reference's order (ties go to the first).
  static let bases: [(height: Int, width: Int)] = [(512, 512), (512, 768), (768, 512)]
  /// Neighbouring tiles overlap by at least this fraction (`overlap`, the pipeline's default).
  static let minimumOverlap = 0.20
  /// ×2.25 enlarges the source by this first, bilinear, then runs ×2 (`pre_upscale_video`).
  static let preUpscale = 1.125

  /// Long clips run in windows this many frames long (the trained length, 1 + 8·15), neighbouring
  /// windows sharing `windowOverlap` frames (1 + 8·3) that are crossfaded.
  static let windowFrames = 121
  static let windowOverlap = 25

  enum Mismatch: LocalizedError {
    case unreadable(String), differs(String, String)

    var errorDescription: String? {
      switch self {
      case .unreadable(let file): "Couldn't read Kandinsky VSR's \(file)."
      case .differs(let file, let what): "Kandinsky VSR's \(file) isn't the version Atelier knows: its \(what) differs."
      }
    }
  }

  /// Checks that the configs in `root` describe the bundle these constants are for: the DiT's
  /// shape and conditioning, π-Flow's schedule, the KVAE's compression and scale, the latent
  /// upscaler bank's scales.
  static func verify(in root: URL) throws {
    func json(_ name: String) throws -> [String: Any] {
      guard let data = try? Data(contentsOf: root.appending(path: name)),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
      else { throw Mismatch.unreadable(name) }
      return object
    }
    func number(_ value: Any?) -> Double? { (value as? NSNumber)?.doubleValue }
    func close(_ a: Double?, _ b: Double) -> Bool {
      guard let a else { return false }
      return abs(a - b) <= 1e-9
    }
    func expect(_ ok: Bool, _ file: String, _ what: String) throws {
      if !ok { throw Mismatch.differs(file, what) }
    }

    let file = KandinskyVSRFiles.transformerConfigName
    let transformer = try json(file)
    try expect((transformer["model_dim"] as? Int) == hidden, file, "model_dim")
    try expect((transformer["num_visual_blocks"] as? Int) == layers, file, "num_visual_blocks")
    try expect((transformer["ff_dim"] as? Int) == feedForward, file, "ff_dim")
    try expect((transformer["time_dim"] as? Int) == timeDimension, file, "time_dim")
    try expect((transformer["axes_dims"] as? [Int]) == ropeAxes, file, "axes_dims")
    try expect((transformer["patch_size"] as? [Int]) == [1, 1, 1], file, "patch_size")
    try expect((transformer["in_visual_dim"] as? Int) == latentChannels, file, "in_visual_dim")
    try expect((transformer["out_visual_dim"] as? Int) == outputChannels, file, "out_visual_dim")
    try expect((transformer["visual_cond"] as? Bool) == true, file, "visual_cond")
    try expect((transformer["use_text"] as? Bool) == false, file, "use_text")
    let sr = transformer["sr_params"] as? [String: Any]
    try expect(number(sr?["lq_noise_scale"]).map { Float($0) } == noiseScale, file, "lq_noise_scale")
    try expect((sr?["lq_noise_type"] as? String) == "ddpm", file, "lq_noise_type")
    try expect(close(number(sr?["lq_channel_noise_scale"]), 0), file, "lq_channel_noise_scale")
    let scale = ((sr?["scale_factor"] as? [String: Any])?["512"] as? [NSNumber])?.map { Float(truncating: $0) }
    try expect(scale == ropeScale, file, "scale_factor")

    let schedulerFile = KandinskyVSRFiles.schedulerConfigName
    let scheduler = try json(schedulerFile)
    try expect((scheduler["nfe"] as? Int) == calls, schedulerFile, "nfe")
    try expect((scheduler["n_grid"] as? Int) == grids, schedulerFile, "n_grid")
    try expect((scheduler["num_policy_substeps"] as? Int) == policySubsteps, schedulerFile, "num_policy_substeps")
    try expect(close(number(scheduler["final_step_size_scale"]), finalStepSizeScale), schedulerFile, "final_step_size_scale")
    try expect(close(number(scheduler["shift"]), shift), schedulerFile, "shift")
    try expect(close(number(scheduler["eps"]), epsilon), schedulerFile, "eps")

    let vaeFile = KandinskyVSRFiles.vaeConfigName
    let vae = try json(vaeFile)
    try expect(number(vae["scaling_factor"]).map { Float($0) } == vaeScale, vaeFile, "scaling_factor")
    try expect((vae["spatial_factor"] as? Int) == spatialFactor, vaeFile, "spatial_factor")
    try expect((vae["temporal_factor"] as? Int) == temporalFactor, vaeFile, "temporal_factor")
    try expect((vae["z_channels"] as? Int) == latentChannels, vaeFile, "z_channels")

    let upscalerFile = KandinskyVSRFiles.latentUpscalerConfigName
    let upscaler = try json(upscalerFile)
    let targets = (upscaler["models"] as? [[String: Any]])?.compactMap { $0["target_scale"] as? String }
    try expect(targets.map(Set.init) == ["2x", "4x"], upscalerFile, "target_scale")
    try expect(number(upscaler["scaling_factor"]).map { Float($0) } == vaeScale, upscalerFile, "scaling_factor")
  }
}
