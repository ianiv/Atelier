@testable import Atelier
@preconcurrency import DataModels
@preconcurrency import Diffusion
import Foundation
@preconcurrency import LocalImageGenerator
@preconcurrency import ModelZoo
@preconcurrency import NNC
import Testing

/// What keeps scripted runs from rewriting the person's model files (`ModelRewriteGuard`,
/// `ModelFileStamps`): which files the engine's first load would rewrite, which files a run loads,
/// and the stamps compared when a run exits. Files are made in a temporary folder; "outside a
/// temporary folder" is the probe's `isTemporary` answering false.
struct ModelRewriteGuardTests {
  private static let unsafe = ModelRewriteGuard.FileState(
    exists: true, isTemporary: false, isSQLite: true, isTrailerStore: false, hasExternalStore: false)

  @Test func onlyAPlainStoreOutsideTemporaryFoldersIsRefused() {
    #expect(ModelRewriteGuard.wouldRewrite(Self.unsafe))
    var state = Self.unsafe
    // `makeExternalData` would create it.
    state.exists = false
    state.isSQLite = false
    #expect(ModelRewriteGuard.wouldRewrite(state))
    state.isTemporary = true
    #expect(!ModelRewriteGuard.wouldRewrite(state))
    state = Self.unsafe
    state.isTemporary = true
    #expect(!ModelRewriteGuard.wouldRewrite(state))
    state = Self.unsafe
    state.isSQLite = false
    #expect(!ModelRewriteGuard.wouldRewrite(state))
    state = Self.unsafe
    state.isTrailerStore = true
    #expect(!ModelRewriteGuard.wouldRewrite(state))
    state = Self.unsafe
    state.hasExternalStore = true
    #expect(!ModelRewriteGuard.wouldRewrite(state))
  }

  @Test func refusedKeepsOrderOnce() {
    let safe = ModelRewriteGuard.FileState(
      exists: true, isTemporary: false, isSQLite: true, isTrailerStore: true, hasExternalStore: false)
    let refused = ModelRewriteGuard.refused(["/m/a.ckpt", "/m/b.ckpt", "/m/a.ckpt", "/m/c.ckpt"]) { path in
      path.hasSuffix("b.ckpt") ? safe : Self.unsafe
    }
    #expect(refused == ["/m/a.ckpt", "/m/c.ckpt"])
    #expect(ModelRewriteGuard.refused([]) { _ in Self.unsafe }.isEmpty)
    let message = ModelRewriteGuard.refusal("/Volumes/Models/qwen_3_vl_4b_instruct_q8p.ckpt")
    #expect(message.hasPrefix("FAIL "))
    #expect(message.contains("/Volumes/Models/qwen_3_vl_4b_instruct_q8p.ckpt"))
    #expect(message.contains("qwen_3_vl_4b_instruct_q8p.ckpt-tensordata"))
  }

  /// The real probe on real stores: a plain store is refused until the engine's own
  /// `makeExternalData` has moved its weights out; a trailer store never is; other files never are.
  @Test func probeFollowsTheEngine() throws {
    let folder = try ScratchFolders.make("ModelRewriteGuardTests")
    defer { try? FileManager.default.removeItem(at: folder) }
    let outside: (String) -> Bool = { _ in false }
    let store = folder.appendingPathComponent("model_f16.ckpt").path
    let graph = DynamicGraph()
    graph.openStore(store) { store in
      store.write("weight", tensor: Tensor<Float>(Array(repeating: 0.5, count: 512 * 512), .CPU, .NC(512, 512)))
      store.write("bias", tensor: Tensor<Float>(Array(repeating: 0.5, count: 512), .CPU, .C(512)))
    }
    let plain = ModelRewriteGuard.state(of: store, isTemporary: outside)
    #expect(plain == Self.unsafe)
    #expect(ModelRewriteGuard.refused([store]) { ModelRewriteGuard.state(of: $0, isTemporary: outside) } == [store])
    // In its temporary folder, the same file may be loaded.
    #expect(!ModelRewriteGuard.wouldRewrite(ModelRewriteGuard.state(of: store)))

    TensorData.makeExternalData(for: store, graph: graph)
    let external = ModelRewriteGuard.state(of: store, isTemporary: outside)
    #expect(external.hasExternalStore && external.isSQLite && !external.isTrailerStore)
    #expect(!ModelRewriteGuard.wouldRewrite(external))

    let trailer = folder.appendingPathComponent("model_trailer.ckpt").path
    try DynamicGraph.Store.makeTrailerStore(store, externalStore: TensorData.externalStore(filePath: store), to: trailer)
    let trailerState = ModelRewriteGuard.state(of: trailer, isTemporary: outside)
    #expect(trailerState.isSQLite && trailerState.isTrailerStore && !trailerState.hasExternalStore)
    #expect(!ModelRewriteGuard.wouldRewrite(trailerState))

    let other = folder.appendingPathComponent("model.safetensors").path
    try Data(repeating: 7, count: 64).write(to: URL(fileURLWithPath: other))
    #expect(!ModelRewriteGuard.wouldRewrite(ModelRewriteGuard.state(of: other, isTemporary: outside)))
    let missing = folder.appendingPathComponent("missing.ckpt").path
    #expect(ModelRewriteGuard.wouldRewrite(ModelRewriteGuard.state(of: missing, isTemporary: outside)))
    #expect(!ModelRewriteGuard.wouldRewrite(ModelRewriteGuard.state(of: missing)))
    #expect(ModelRewriteGuard.refusal(missing, exists: false).contains("isn't there"))
  }

  /// As `LocalImageGenerator` names them for FLUX.1 [schnell]: the text encoder its encoder
  /// rewrites (T5, or the engine's default when it isn't there; never the CLIP encoder) on every
  /// load; the model, refiner, VAEs (an override in place of the model's) and controls only when
  /// loaded on demand. Never LoRAs.
  @Test func engineFilesFollowTheGenerator() {
    let model = "flux_1_schnell_q5p.ckpt"
    let never: (ModelRewriteGuard.Part) -> Bool = { _ in false }
    let always: (ModelRewriteGuard.Part) -> Bool = { _ in true }
    #expect(
      ModelRewriteGuard.engineFiles(model: model, refiner: "refiner_f16.ckpt", controls: ["control_f16.ckpt"], onDemand: never, isDownloaded: { _ in true })
        == ["t5_xxl_encoder_q6p.ckpt"])
    #expect(
      ModelRewriteGuard.engineFiles(model: model, refiner: nil, onDemand: never, isDownloaded: { _ in false })
        == ["clip_vit_l14_f16.ckpt"])
    #expect(
      ModelRewriteGuard.engineFiles(model: model, refiner: nil, onDemand: always, isDownloaded: { _ in false })
        == [model, "clip_vit_l14_f16.ckpt", "vae_ft_mse_840000_f16.ckpt"])
    #expect(
      ModelRewriteGuard.engineFiles(
        model: model, refiner: "refiner_f16.ckpt", controls: ["control_f16.ckpt"],
        vae: VAEChoices.Override(decoding: "other_vae_f16.ckpt", encoding: nil), onDemand: always, isDownloaded: { _ in true })
        == [model, "refiner_f16.ckpt", "t5_xxl_encoder_q6p.ckpt", "other_vae_f16.ckpt", "flux_1_vae_f16.ckpt", "control_f16.ckpt"])
    #expect(
      ModelRewriteGuard.engineFiles(model: model, refiner: nil, onDemand: { $0 == .autoencoder }, isDownloaded: { _ in true })
        == ["t5_xxl_encoder_q6p.ckpt", "flux_1_vae_f16.ckpt"])
  }

  /// `TextEncoder.encode`'s encoders: which of `filePaths` each rewrites.
  @Test func textEncodersEachVersionRewrites() {
    #expect(ModelRewriteGuard.textEncodersRewritten(by: .v1, textEncoderVersion: nil).isEmpty)
    #expect(ModelRewriteGuard.textEncodersRewritten(by: .sdxlBase, textEncoderVersion: nil).isEmpty)
    #expect(ModelRewriteGuard.textEncodersRewritten(by: .sdxlBase, textEncoderVersion: .chatglm3_6b) == [0])
    #expect(ModelRewriteGuard.textEncodersRewritten(by: .sd3, textEncoderVersion: nil) == [2])
    #expect(ModelRewriteGuard.textEncodersRewritten(by: .qwenImage, textEncoderVersion: nil) == [0, 1])
    #expect(ModelRewriteGuard.textEncodersRewritten(by: .hiDreamI1, textEncoderVersion: nil) == [0, 3])
    for version in [ModelVersion.zImage, .qwenImage2_1, .minimaxH3Image, .ideogram4, .ideogram4_6, .mossImage, .flux2_9b, .ltx2_3] {
      #expect(ModelRewriteGuard.textEncodersRewritten(by: version, textEncoderVersion: nil) == [0], "\(version)")
    }
  }

  /// JIT Weights Loading Always loads every part on demand; Never leaves all but the model alone
  /// (which a partial offload may still take, by the device's memory).
  @Test func jitSettingDecidesOnDemand() {
    let scale = DeviceCapability.Scale(widthScale: 16, heightScale: 16)
    for part in [ModelRewriteGuard.Part.model, .textEncoder, .autoencoder, .control, .diffusionMapping] {
      #expect(ModelRewriteGuard.loadsOnDemand(part, version: .zImage, scale: scale, jit: .alwaysFully, is8BitModel: true))
    }
    for part in [ModelRewriteGuard.Part.textEncoder, .autoencoder, .control, .diffusionMapping] {
      #expect(!ModelRewriteGuard.loadsOnDemand(part, version: .zImage, scale: scale, jit: .never, is8BitModel: false))
    }
  }

  /// With JIT Weights Loading off, a partial offload still takes the model by the device's memory
  /// (`externalOnDemandPartially`): MiniMax H3 Image's at 24 to 31 GB, not above; Z Image's not at 24 to 31 GB.
  @Test func partialOffloadTakesTheModel() {
    let scale = DeviceCapability.Scale(widthScale: 16, heightScale: 16)
    #expect(ModelRewriteGuard.loadsOnDemand(.model, version: .minimaxH3Image, scale: scale, jit: .never, is8BitModel: false, memoryCapacity: .high))
    #expect(!ModelRewriteGuard.loadsOnDemand(.model, version: .minimaxH3Image, scale: scale, jit: .never, is8BitModel: false, memoryCapacity: .veryHigh))
    #expect(!ModelRewriteGuard.loadsOnDemand(.model, version: .zImage, scale: scale, jit: .never, is8BitModel: false, memoryCapacity: .high))
    #expect(!ModelRewriteGuard.loadsOnDemand(.autoencoder, version: .minimaxH3Image, scale: scale, jit: .never, is8BitModel: false, memoryCapacity: .high))
  }

  @Test func stampsSeeChangedNewAndGoneModelFiles() throws {
    let folder = try ScratchFolders.make("ModelRewriteGuardTests-stamps")
    defer { try? FileManager.default.removeItem(at: folder) }
    let sub = folder.appendingPathComponent("FlashVSR+", isDirectory: true)
    try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
    func write(_ url: URL, _ count: Int) throws { try Data(repeating: 1, count: count).write(to: url) }
    let model = folder.appendingPathComponent("a_f16.ckpt")
    let gone = folder.appendingPathComponent("b_f16.ckpt")
    let nested = sub.appendingPathComponent("TCDecoder.ckpt")
    try write(model, 10)
    try write(gone, 10)
    try write(nested, 10)
    try write(folder.appendingPathComponent("custom.json"), 10)
    try write(folder.appendingPathComponent(".hidden.ckpt"), 10)
    let before = ModelFileStamps.take(in: [folder.path])
    #expect(Set(before.keys) == Set([model, gone, nested].map(\.path)))
    #expect(ModelFileStamps.changes(from: before, to: ModelFileStamps.take(in: [folder.path])).isEmpty)

    try write(model, 20)
    try FileManager.default.removeItem(at: gone)
    let tensordata = folder.appendingPathComponent("a_f16.ckpt-tensordata")
    try write(tensordata, 10)
    try write(folder.appendingPathComponent("custom.json"), 30)
    #expect(
      ModelFileStamps.changes(from: before, to: ModelFileStamps.take(in: [folder.path]))
        == [model.path, tensordata.path, gone.path].sorted())

    // The same size, a later date.
    let stamped = ModelFileStamps.take(in: [folder.path])
    try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: nested.path)
    #expect(ModelFileStamps.changes(from: stamped, to: ModelFileStamps.take(in: [folder.path])) == [nested.path])
  }

  @Test func modelFilesByName() {
    for name in ["x_f16.ckpt", "x_f16.ckpt-tensordata", "x.safetensors", "Wan2.1_VAE.pth", "x.gguf", "model.mlmodel"] {
      #expect(ModelFileStamps.isModelFile(name), "\(name)")
    }
    for name in ["custom.json", "download.log", "x.ckpt.partial", "README.md", "atelier-models.json"] {
      #expect(!ModelFileStamps.isModelFile(name), "\(name)")
    }
  }
}
