import Foundation

/// Kandinsky ImageSR 2.0's files, as the model page (huggingface.co/kandinskylab/Kandinsky-ImageSR-2.0,
/// MIT) publishes them at `revision`, in a "Kandinsky-ImageSR-2.0" folder of the models directory,
/// in the page's own layout (so the reference code's `from_pretrained` reads the same folder): the
/// baked DiT `transformer/diffusion_pytorch_model.safetensors` (BF16, with F32 tables), the VAE
/// `vae/diffusion_pytorch_model.safetensors` and the small configs. Read in place; the optional
/// 8-bit copy of the DiT is written beside them, and with the VAE and the configs it's enough for
/// 8-bit runs: the published transformer is only read by Full runs and to make the copy.
///
/// The VAE is FLUX.1's autoencoder: its file is byte-identical to FLUX.1-schnell's and FLUX.1-dev's
/// diffusers `vae/` (same git-LFS oid and size), and the engine's catalog `flux_1_vae_f16.ckpt` is an
/// fp16 cast of the same weights. It's downloaded from this page all the same, so the upscaler
/// never depends on a catalog file in whichever models folder holds it, and its numbers match the
/// reference's.
///
/// The network follows the reference inference code (github.com/kandinskylab/kandinsky-image-sr,
/// `src/kandinsky_image_sr/`).
///
/// The 8-bit copy is made from either of two sources: the published transformer, or Kandinsky's
/// own INT8 release (huggingface.co/kandinskylab/Kandinsky-ImageSR-2.0-INT8-ConvRot, MIT), a single
/// 4.0 GB file of the same weights whose block matrices ComfyUI's ConvRot quantized: each row
/// rotated by the regular H256 per 256-value block, then row-wise int8. That's exactly what the
/// copy stores as 8-bit SH (`.i8x(.hadamard256)`), so converting it is lossless, and 8-bit's
/// Download fetches it (with the companions) instead of the 7.9 GB transformer: it's only the
/// copy's source, deleted once the copy is made.
nonisolated struct KandinskyImageSRFiles {
  enum Failure: LocalizedError, Equatable {
    case missing, missingEightBit, missingCompanions

    var errorDescription: String? {
      switch self {
      case .missing: "Download Kandinsky ImageSR 2.0 to use it."
      case .missingEightBit: "Kandinsky ImageSR 8-bit needs its 8-bit copy: Download makes it, or Make 8-bit Copy when the weights are here."
      case .missingCompanions:
        "8-bit needs Kandinsky ImageSR's VAE (\(ByteCountFormatter.string(fromByteCount: KandinskyImageSRFiles.companionBytes, countStyle: .file))): click Download."
      }
    }
  }

  /// Whether this device runs it itself: Macs and iPads both (one 1024-pixel tile at a time).
  static let runsHere = true

  /// The files a job with `weights` reads, or why it can't run.
  static func forJob(_ weights: UpscaleWeights) throws -> KandinskyImageSRFiles {
    let root = folder
    if let failure = missing(weights, in: root) { throw failure }
    return KandinskyImageSRFiles(root: root, weights: weights)
  }

  static let folderName = "Kandinsky-ImageSR-2.0"
  /// Where they're downloaded from, and the commit they're pinned to: the page changes (it did on
  /// 2026-12-01), and the sizes below, the timesteps and the creativity table are this commit's.
  static let repository = "kandinskylab/Kandinsky-ImageSR-2.0"
  static let revision = "2b5a3acd2f42c87d9a5125c51cc15a47e21bffe2"

  let root: URL
  let weights: UpscaleWeights

  var transformer: URL { root.appending(path: Self.transformerName) }
  var eightBitTransformer: URL { root.appending(path: Self.eightBitName) }
  var vae: URL { root.appending(path: Self.vaeName) }

  /// The published DiT.
  static let transformerName = "transformer/diffusion_pytorch_model.safetensors"
  /// The VAE, which Full and 8-bit runs both read.
  static let vaeName = "vae/diffusion_pytorch_model.safetensors"
  /// The 8-bit copy of the DiT. A copy being written has another name until it's finished.
  static let eightBitName = "transformer_i8x.ckpt"

  /// The pipeline's settings (`model_index.json`), the bundle's provenance and baked timesteps
  /// (`SOURCE.json`), the DiT's and the VAE's configs: `KandinskyImageSRConfig.verify` checks them.
  static let pipelineConfigName = "model_index.json"
  static let sourceName = "SOURCE.json"
  static let transformerConfigName = "transformer/config.json"
  static let vaeConfigName = "vae/config.json"

  /// Kandinsky's INT8 ConvRot release, pinned like the published files: one file, which 8-bit's
  /// Download puts in the folder as the copy's source (no configs or VAE of its own: those are
  /// the companions).
  static let convRotRepository = "kandinskylab/Kandinsky-ImageSR-2.0-INT8-ConvRot"
  static let convRotRevision = "3d159c9842944eb509e954cc718c5ec83f88df15"
  static let convRotName = "Kandinsky-ImageSR-2.0-INT8-ConvRot.safetensors"
  static let convRotFile: (path: String, bytes: Int64) = (convRotName, 4_002_479_920)

  /// Where the 8-bit copy is made from.
  enum CopySource: Equatable {
    /// The published BF16 transformer.
    case published(URL)
    /// Kandinsky's INT8 ConvRot file, converted without loss.
    case convRot(URL)

    var url: URL {
      switch self {
      case .published(let url), .convRot(let url): url
      }
    }
  }

  /// What a copy in `root` would be made from: the ConvRot file when it's there at its full size
  /// (it's only downloaded for that, and converts without loss), else the published transformer;
  /// nil when neither is.
  static func copySource(in root: URL) -> CopySource? {
    if present(convRotFile, in: root) { return .convRot(root.appending(path: convRotName)) }
    if fullDownloaded(in: root) { return .published(root.appending(path: transformerName)) }
    return nil
  }

  /// A ConvRot file left in `root` beside a finished 8-bit copy (the app quit, or deleting it
  /// failed, between the copy going into place and the file being deleted): it's only there to
  /// make the copy, so it's deleted when found (`KandinskyImageSRDownload.refresh`).
  static func leftoverConvRot(in root: URL) -> URL? {
    hasEightBitCopy(in: root) && present(convRotFile, in: root) ? root.appending(path: convRotName) : nil
  }

  /// The published files, relative to the folder, with their sizes in bytes at `revision`.
  static let required: [(path: String, bytes: Int64)] = [
    (pipelineConfigName, 477),
    (sourceName, 599),
    (transformerConfigName, 737),
    (vaeConfigName, 824),
    (vaeName, 167_666_902),
    (transformerName, 7_929_931_224),
  ]

  /// The folder in the models directory, or the one `--upscale-check --kandinsky-folder` names.
  static var folder: URL {
    folderForChecks ?? URL(fileURLWithPath: AppSettings.modelsDirectory).appending(path: folderName)
  }

  /// Replaces `folder` for scripted checks, which read the weights from a folder named on the
  /// command line, never the models folder.
  nonisolated(unsafe) static var folderForChecks: URL?

  /// Where a required file (or the ConvRot file) downloads from: at the pinned commit, never `main`.
  static func source(_ path: String) -> URL {
    if path == convRotName {
      return URL(string: "https://huggingface.co/\(convRotRepository)/resolve/\(convRotRevision)/\(path)")!
    }
    return URL(string: "https://huggingface.co/\(repository)/resolve/\(revision)/\(path)")!
  }

  /// The published files every run reads, whichever weights: the configs and the VAE.
  static var companions: [(path: String, bytes: Int64)] { required.filter { $0.path != transformerName } }

  /// The published files in the order they're downloaded: the companions first, so a folder that
  /// already has an 8-bit copy can run 8-bit before the transformer has arrived.
  static var downloadOrder: [(path: String, bytes: Int64)] {
    companions + required.filter { $0.path == transformerName }
  }

  /// What Download fetches for `weights` in `root`. Full: every published file. 8-bit: the
  /// companions, and the ConvRot file unless the 8-bit copy or something to make it from
  /// (`copySource`) is already there; the copy is then made from it.
  static func downloads(for weights: UpscaleWeights, in root: URL) -> [(path: String, bytes: Int64)] {
    switch weights {
    case .full: downloadOrder
    case .eightBit: hasEightBitCopy(in: root) || copySource(in: root) != nil ? companions : companions + [convRotFile]
    }
  }

  /// The companions' size together, for messages.
  static var companionBytes: Int64 { companions.reduce(0) { $0 + $1.bytes } }

  /// Whether `file` is in `root` at its full size (a link counts as the file it points to).
  static func present(_ file: (path: String, bytes: Int64), in root: URL) -> Bool {
    let size = (try? FileManager.default.attributesOfItem(
      atPath: root.appending(path: file.path).resolvingSymlinksInPath().path)[.size] as? Int64) ?? nil
    return size == file.bytes
  }

  /// Whether the configs and the VAE are in `root` at their full sizes.
  static func companionsDownloaded(in root: URL) -> Bool {
    companions.allSatisfy { present($0, in: root) }
  }

  /// Whether the published transformer is in `root` at its full size.
  static func fullDownloaded(in root: URL) -> Bool {
    required.filter { $0.path == transformerName }.allSatisfy { present($0, in: root) }
  }

  /// Whether `root` has an 8-bit copy. A copy being made has another name until it's finished,
  /// so the file being there is enough.
  static func hasEightBitCopy(in root: URL) -> Bool {
    FileManager.default.fileExists(atPath: root.appending(path: eightBitName).path)
  }

  /// Whether every published file is there at its full size.
  static var downloaded: Bool {
    let root = folder
    return companionsDownloaded(in: root) && fullDownloaded(in: root)
  }

  /// What a job with `weights` would still need in `root`; nil when the files it reads are there.
  /// Full reads every published file; 8-bit reads the configs, the VAE and the 8-bit copy, and not
  /// the published transformer.
  static func missing(_ weights: UpscaleWeights, in root: URL) -> Failure? {
    switch weights {
    case .full:
      return companionsDownloaded(in: root) && fullDownloaded(in: root) ? nil : .missing
    case .eightBit:
      guard hasEightBitCopy(in: root) else { return .missingEightBit }
      return companionsDownloaded(in: root) ? nil : .missingCompanions
    }
  }

  /// The files `weights` reads in `root`, when they're all there (`missing`).
  static func installed(_ weights: UpscaleWeights, in root: URL) -> KandinskyImageSRFiles? {
    missing(weights, in: root) == nil ? KandinskyImageSRFiles(root: root, weights: weights) : nil
  }

  /// In the models directory, when the files `weights` reads are there.
  static func installed(_ weights: UpscaleWeights) -> KandinskyImageSRFiles? {
    installed(weights, in: folder)
  }
}

/// The released bundle's fixed configuration, from `transformer/config.json`, `model_index.json`,
/// `vae/config.json` and the reference's `pipeline.py`.
nonisolated enum KandinskyImageSRConfig {
  /// DiT width, depth, feed-forward width and time-embedding width (transformer/config.json
  /// `model_dim`, `num_visual_blocks`, `ff_dim`, `time_dim`).
  static let hidden = 2560
  static let layers = 50
  static let feedForward = 10240
  static let timeDimension = 512
  /// RoPE's per-axis widths, time | height | width (`axes_dims`): each head is their sum, 128 wide.
  static let ropeAxes = [32, 48, 48]
  static let headDimension = 128
  static let heads = 20
  /// RoPE's base (`Kandinsky5RoPE3D`).
  static let ropeBase = 10000.0
  /// Latent channels in and out (`in_visual_dim`, `out_visual_dim`; FLUX.1's VAE) and the
  /// spatial patch (`patch_size` (1, 2, 2)).
  static let latentChannels = 16
  static let patch = 2
  /// The latent side every tile has (`baked_latent_size`): the modulation tables were baked for
  /// it, so a tile is always 1024 pixels and 4096 tokens.
  static let latentSize = 128
  static let tileSize = 1024
  static var tokens: Int { (latentSize / patch) * (latentSize / patch) }
  /// How much neighbouring source tiles overlap (model_index.json `overlap`).
  static let overlap = 0.25
  /// Latents are the VAE's mode times this (vae/config.json `scaling_factor`), and decoding divides
  /// by it. The pipeline uses no `shift_factor` (0.1159 in the config), unlike the engine's FLUX.1
  /// path (`FirstStage`), so the VAE isn't routed through it (pipeline.py `_encode`, `_decode`).
  static let vaeScale: Float = 0.3611
  /// LayerNorm's epsilon (`nn.LayerNorm`'s default, no affine weights) and the q/k RMSNorm's
  /// (`nn.RMSNorm(eps=None)`: float32's machine epsilon).
  static let layerNormEpsilon: Float = 1e-5
  static let rmsNormEpsilon: Float = .ulpOfOne

  /// The timesteps the bundle's modulation tables were baked for (transformer/config.json
  /// `baked_timesteps`), in table order: a run's timestep must be one of them, and its index picks
  /// the tables' row. The model is given the timestep times 1000.
  static let timesteps: [Double] = [
    0.005, 0.01, 0.015, 0.02, 0.025, 0.035, 0.05, 0.07, 0.086, 0.1, 0.118, 0.134, 0.15,
    0.17, 0.18, 0.1885, 0.207, 0.21, 0.2255, 0.244, 0.27, 0.278, 0.3, 0.312, 0.346, 0.38,
  ]

  /// The scales it runs at: 1× enhances at the original size.
  static let scales = [1, 2, 4]
  /// Creativity levels, and the one the reference uses when none is given (each scale's default
  /// timestep in model_index.json `one_step_t_by_factor` is level 4's).
  static let creativityLevels = 0...8
  static let defaultCreativity = 4

  /// The timestep at each creativity level, per scale (pipeline.py `CREATIVITY_TIMESTEPS`). Its 1×
  /// row is the recalibrated one: pipeline.py uses `LEGACY_X1_CREATIVITY_TIMESTEPS` (which
  /// SOURCE.json's `x1_creativity_timesteps` still lists) only for a bundle whose 1× default is the
  /// legacy 0.025, and this one's is 0.05.
  static let creativityTimesteps: [Int: [Double]] = [
    1: [0.005, 0.015, 0.025, 0.035, 0.05, 0.07, 0.086, 0.10, 0.118],
    2: [0.07, 0.086, 0.118, 0.134, 0.15, 0.18, 0.21, 0.27, 0.30],
    4: [0.17, 0.1885, 0.207, 0.2255, 0.244, 0.278, 0.312, 0.346, 0.38],
  ]

  /// The timestep for `scale` at `creativity` (nil for the default, level 4); nil for a scale or a
  /// level it doesn't have (pipeline.py `_resolve_timestep`).
  static func timestep(scale: Int, creativity: Int? = nil) -> Double? {
    let level = creativity ?? defaultCreativity
    guard creativityLevels.contains(level), let row = creativityTimesteps[scale] else { return nil }
    return row[level]
  }

  /// The row of the baked tables for `timestep`: the baked value within 1e-6 of it, else nil
  /// (baked_transformer.py `_timestep_indices`).
  static func timestepIndex(_ timestep: Double) -> Int? {
    guard timestep.isFinite else { return nil }
    return timesteps.indices.first { abs(timesteps[$0] - timestep) <= 1e-6 }
  }

  enum Mismatch: LocalizedError {
    case unreadable(String), differs(String, String)

    var errorDescription: String? {
      switch self {
      case .unreadable(let file): "Couldn't read Kandinsky ImageSR's \(file)."
      case .differs(let file, let what): "Kandinsky ImageSR's \(file) isn't the version Atelier knows: its \(what) differs."
      }
    }
  }

  /// Checks that the configs in `root` describe the bundle these constants are for: the network's
  /// shape, the baked timesteps, the 1024-pixel tile, each scale's default timestep (which also
  /// tells the recalibrated 1× creativity row from the legacy one) and the VAE's scale.
  static func verify(in root: URL) throws {
    func json(_ name: String) throws -> [String: Any] {
      guard let data = try? Data(contentsOf: root.appending(path: name)),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
      else { throw Mismatch.unreadable(name) }
      return object
    }
    func number(_ value: Any?) -> Double? { (value as? NSNumber)?.doubleValue }
    func numbers(_ value: Any?) -> [Double]? { (value as? [NSNumber])?.map(\.doubleValue) }
    func close(_ a: Double?, _ b: Double?) -> Bool {
      guard let a, let b else { return false }
      return abs(a - b) <= 1e-9
    }
    func same(_ a: [Double]?, _ b: [Double]) -> Bool {
      guard let a, a.count == b.count else { return false }
      return zip(a, b).allSatisfy { close($0, $1) }
    }
    func expect(_ ok: Bool, _ file: String, _ what: String) throws {
      if !ok { throw Mismatch.differs(file, what) }
    }

    let transformer = try json(KandinskyImageSRFiles.transformerConfigName)
    let file = KandinskyImageSRFiles.transformerConfigName
    try expect(same(numbers(transformer["baked_timesteps"]), timesteps), file, "baked_timesteps")
    try expect((transformer["model_dim"] as? Int) == hidden, file, "model_dim")
    try expect((transformer["num_visual_blocks"] as? Int) == layers, file, "num_visual_blocks")
    try expect((transformer["ff_dim"] as? Int) == feedForward, file, "ff_dim")
    try expect((transformer["time_dim"] as? Int) == timeDimension, file, "time_dim")
    try expect((transformer["axes_dims"] as? [Int]) == ropeAxes, file, "axes_dims")
    try expect((transformer["patch_size"] as? [Int]) == [1, patch, patch], file, "patch_size")
    try expect((transformer["in_visual_dim"] as? Int) == latentChannels, file, "in_visual_dim")
    try expect((transformer["out_visual_dim"] as? Int) == latentChannels, file, "out_visual_dim")
    try expect((transformer["baked_latent_size"] as? Int) == latentSize, file, "baked_latent_size")
    try expect((transformer["baked_visual_modulation"] as? Bool) == true, file, "baked_visual_modulation")
    try expect((transformer["visual_cond"] as? Bool) == false, file, "visual_cond")

    let pipeline = try json(KandinskyImageSRFiles.pipelineConfigName)
    let pipelineFile = KandinskyImageSRFiles.pipelineConfigName
    try expect((pipeline["upscale_factors"] as? [Int]) == scales, pipelineFile, "upscale_factors")
    try expect((pipeline["tile_size"] as? Int) == tileSize, pipelineFile, "tile_size")
    try expect(close(number(pipeline["overlap"]), overlap), pipelineFile, "overlap")
    let defaults = pipeline["one_step_t_by_factor"] as? [String: Any]
    for scale in scales {
      try expect(
        close(number(defaults?[String(scale)]), timestep(scale: scale)), pipelineFile, "one_step_t_by_factor[\(scale)]")
    }

    let source = try json(KandinskyImageSRFiles.sourceName)
    try expect(same(numbers(source["baked_timesteps"]), timesteps), KandinskyImageSRFiles.sourceName, "baked_timesteps")

    let vae = try json(KandinskyImageSRFiles.vaeConfigName)
    let vaeFile = KandinskyImageSRFiles.vaeConfigName
    try expect(number(vae["scaling_factor"]).map { Float($0) } == vaeScale, vaeFile, "scaling_factor")
    try expect((vae["latent_channels"] as? Int) == latentChannels, vaeFile, "latent_channels")
  }
}
