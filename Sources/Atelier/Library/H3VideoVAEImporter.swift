@preconcurrency import Diffusion
import Foundation
@preconcurrency import ModelZoo
@preconcurrency import NNC

/// MiniMax H3's video VAE or its audio VAE, as ComfyUI ships them (Comfy-Org's
/// `minimax_h3_video_vae_fp16.safetensors` and `minimax_h3_audio_vae_fp32.safetensors`, and
/// fine-tunes with their names and shapes, such as lovartai's H3-VAE-MT), or a video decoder alone
/// in diffusers' names (FastVideo's quality-36L decoder). `H3VideoVAEImporter` converts them.
nonisolated struct H3VideoVAEConverter: VAEConverter {
  func inspect(_ url: URL) -> VAEConversionMatch? {
    switch H3VideoVAEImporter.inspect(url) {
    case nil: nil
    case .problem(let problem)?: .problem(problem)
    case .fits?: .fits(versions: [.minimaxH3], modifier: .none, family: ModelZoo.humanReadableNameForVersion(.minimaxH3))
    }
  }

  func convert(
    _ url: URL, for candidate: VAEImporter.Candidate, latentStatistics: VAEImporter.LatentStatistics?, to path: String,
    verify: (String) throws -> Void, progress: @escaping (Float) -> Void
  ) throws {
    try H3VideoVAEImporter.convert(
      url, reference: candidate.referencePath, statistics: latentStatistics, to: path, verify: verify, progress: progress)
  }
}

@MainActor
extension VAEImporter {
  /// The latent statistics a conversion for `candidate` is checked against: MiniMax H3's, video
  /// and audio (`ModelZoo.latentsScalingForModel`), for an H3 video VAE; FLUX.2's
  /// (`flux2LatentStatistics`) otherwise, which only a FLUX.2 VAE's batch norm is checked against.
  static func latentStatistics(for candidate: Candidate) -> LatentStatistics? {
    guard candidate.version == .minimaxH3 else { return flux2LatentStatistics() }
    guard let file = ModelZoo.availableSpecifications.first(where: { $0.version == .minimaxH3 && $0.latentsMean != nil })?.file
    else { return nil }
    let scaling = ModelZoo.latentsScalingForModel(file)
    guard let mean = scaling.mean, let std = scaling.std else { return nil }
    return LatentStatistics(mean: mean, std: std, audioMean: scaling.audioMean, audioStd: scaling.audioStd)
  }
}

/// Converts a MiniMax H3 video or audio VAE into the engine's format, completed from the model's
/// own VAE (`minimax_h3_vae_f16.ckpt`). That file has four parts, which `FirstStage` and
/// `LocalImageGenerator` read by name: `__video_decoder__` (`MiniMaxH3VideoDecoder`, H3 Image's ViT
/// at 36 layers and 2,048 wide, written by `H3ImageVAEImporter.writeDecoder`), `__video_encoder__`
/// (H3 Image's encoder, `writeEncoder`), `__audio_decoder__` (`MiniMaxH3AudioDecoder`, a BigVGAN
/// vocoder) and `__audio_encoder__`. A video file brings the video parts, an audio file the audio
/// decoder; the rest comes from the model's own VAE. A video file without an encoder makes a
/// decoder-only VAE: the model's own file keeps encoding both pictures and sound.
nonisolated enum H3VideoVAEImporter {
  enum Kind: Equatable, Sendable {
    case video(H3ImageVAEImporter.Layout, hasEncoder: Bool)
    case audio
  }

  enum Inspection: Equatable, Sendable {
    case fits(Kind)
    /// An H3 VAE this can't convert, and why.
    case problem(String)
  }

  /// A tensor in a safetensors header: its element type (`F16`, `BF16`, `I8`, …) and shape.
  struct TensorInfo: Equatable, Sendable {
    var dtype: String
    var shape: [Int]
  }

  private static let network = H3ImageVAEImporter.Network.video

  /// What `url` is, from its safetensors header: nil when it isn't an H3 video or audio VAE.
  static func inspect(_ url: URL) -> Inspection? {
    guard url.pathExtension.lowercased() == "safetensors", let header = try? SafetensorsHeader.read(url) else { return nil }
    var tensors: [String: TensorInfo] = [:]
    for (name, value) in header where name != "__metadata__" {
      guard let value = value as? [String: Any], let dtype = value["dtype"] as? String, let shape = value["shape"] as? [Int]
      else { continue }
      tensors[name] = TensorInfo(dtype: dtype.uppercased(), shape: shape)
    }
    return inspect(tensors, metadata: header["__metadata__"] as? [String: String] ?? [:])
  }

  /// What a file of these tensors is. An audio VAE is told by its decoder's input projection and
  /// BigVGAN resblocks, a video VAE by its decoder's register tokens, 2,048 wide (H3 Image's are
  /// 1,024): every H3 video decoder has them, so a variant the engine can't run is refused with
  /// the reason rather than taken for another family's. `metadata` is the header's
  /// `__metadata__`.
  static func inspect(_ tensors: [String: TensorInfo], metadata: [String: String] = [:]) -> Inspection? {
    if tensors["dec_in_proj.weight"] != nil, tensors.keys.contains(where: { $0.hasPrefix("decoder.resblocks.") }) {
      return inspectAudio(tensors)
    }
    let hasRegisterTokens = tensors.contains { name, info in
      (name == "register_tokens" || name.hasSuffix(".register_tokens")) && info.shape == [1, 4, network.hiddenSize]
    }
    guard hasRegisterTokens else { return nil }
    if decodesSingleFrames(metadata) {
      return .problem(
        "This MiniMax H3 video decoder was trained to decode single frames only, so Atelier can't use it for video: MiniMax H3's decoder decodes every frame of a video together.")
    }
    return inspectVideo(tensors)
  }

  /// Whether a file's metadata says its decoder was trained on single-frame latents (a "T1"
  /// decoder): dully's records its `h3_t1_*` settings, iamkaikai's names its training run
  /// `minimax_h3_t1_…`, and copies of iamkaikai's Single-Frame VAE name it as their source. Their
  /// weights have the stock shapes, but `MiniMaxH3VideoDecoder` attends across every latent frame.
  static func decodesSingleFrames(_ metadata: [String: String]) -> Bool {
    if metadata.keys.contains(where: { $0.lowercased().hasPrefix("h3_t1_") }) { return true }
    let runName = metadata["source_run_name"]?.lowercased() ?? ""
    if runName.contains("_t1_") || runName.hasPrefix("t1_") { return true }
    let source = metadata["converted_from"]?.lowercased() ?? ""
    return source.contains("single-frame") || source.contains("single_frame")
  }

  /// Element types the engine reads weights in. Anything else is a quantized copy.
  private static let floatTypes: Set = ["F16", "BF16", "F32", "F64"]

  private static func quantized(_ dtype: String, part: String) -> Inspection {
    .problem("This copy of MiniMax H3's \(part) VAE is quantized (\(dtype) weights), which Atelier can't convert. Use an FP16, BF16 or FP32 copy.")
  }

  private static func shapeText(_ shape: [Int]) -> String {
    shape.map(String.init).joined(separator: "×")
  }

  /// Shapes compared as the engine reads them: ComfyUI keeps a 1×1×1 convolution's trailing ones,
  /// the engine a dense layer's matrix.
  private static func squeezed(_ shape: [Int]) -> [Int] {
    shape.filter { $0 != 1 }
  }

  private static func listed(_ names: [String]) -> String {
    let shown = names.prefix(3).joined(separator: ", ")
    return names.count > 3 ? "\(shown) and \(names.count - 3) more" : shown
  }

  // MARK: - Video

  /// The decoder's tensors under ComfyUI's names, with their shapes.
  static func comfyUIDecoder() -> [String: [Int]] {
    let width = network.hiddenSize
    let inner = 4 * width
    var shapes: [String: [Int]] = [
      "post_quant_conv.weight": [24, 24, 1, 1, 1],
      "post_quant_conv.bias": [24],
      "decoder.x_embedder.weight": [width, 24],
      "decoder.x_embedder.bias": [width],
      "decoder.proj_out.weight": [3_072, width],
      "decoder.proj_out.bias": [3_072],
      "decoder.norm_out.weight": [width],
      "decoder.norm_out.bias": [width],
      "decoder.register_tokens": [1, 4, width],
    ]
    for layer in 0..<network.layers {
      let prefix = "decoder.transformer_blocks.\(layer)"
      shapes["\(prefix).attn.to_qkv.weight"] = [3 * width, width]
      shapes["\(prefix).attn.to_qkv.bias"] = [3 * width]
      shapes["\(prefix).attn.to_out.weight"] = [width, width]
      shapes["\(prefix).attn.to_out.bias"] = [width]
      shapes["\(prefix).ff.w1.weight"] = [2 * inner, width]
      shapes["\(prefix).ff.w1.bias"] = [2 * inner]
      shapes["\(prefix).ff.w2.weight"] = [width, inner]
      shapes["\(prefix).ff.w2.bias"] = [width]
      for name in ["norm1.weight", "norm2.weight", "scale1", "scale2"] {
        shapes["\(prefix).\(name)"] = [width]
      }
    }
    return shapes
  }

  /// The decoder's tensors as a file in `layout` names them, with their shapes.
  static func expectedDecoder(_ layout: H3ImageVAEImporter.Layout) -> [String: [Int]] {
    let comfyUI = comfyUIDecoder()
    guard layout == .diffusers else { return comfyUI }
    var shapes: [String: [Int]] = [:]
    for (name, shape) in comfyUI {
      if name.contains(".attn.to_qkv.") {
        for projection in ["to_q", "to_k", "to_v"] {
          shapes[name.replacingOccurrences(of: "to_qkv", with: projection)] = [shape[0] / 3] + shape.dropFirst()
        }
      } else {
        shapes[H3ImageVAEImporter.Source.diffusersName(name)] = shape
      }
    }
    return shapes
  }

  /// The encoder's tensors under ComfyUI's names, with their shapes: H3 Image's encoder
  /// (`MiniMaxH3VideoEncoder`, as `H3ImageVAEImporter.writeEncoder` reads it), 128 to 1,024
  /// channels over six levels, the first four downsampling.
  static func comfyUIEncoder() -> [String: [Int]] {
    let channels = [128, 256, 256, 512, 512, 1_024]
    var shapes: [String: [Int]] = [:]
    func convolution(_ name: String, _ output: Int, _ input: Int, kernel: Int = 3) {
      shapes["\(name).weight"] = [output, input, kernel, kernel, kernel]
      shapes["\(name).bias"] = [output]
    }
    func norm(_ name: String, _ width: Int) {
      shapes["\(name).weight"] = [width]
      shapes["\(name).bias"] = [width]
    }
    convolution("encoder.conv_in", channels[0], 3)
    var input = channels[0]
    for (level, output) in channels.enumerated() {
      for block in 0..<2 {
        let prefix = "encoder.down.\(level).block.\(block)"
        norm("\(prefix).norm1", input)
        convolution("\(prefix).conv1", output, input)
        norm("\(prefix).norm2", output)
        convolution("\(prefix).conv2", output, output)
        if input != output { convolution("\(prefix).nin_shortcut", output, input, kernel: 1) }
        input = output
      }
      if level < 4 { convolution("encoder.down.\(level).downsample.conv", output, output) }
    }
    norm("encoder.norm_out", input)
    convolution("encoder.conv_out", 48, input)
    convolution("quant_conv", 48, 48, kernel: 1)
    return shapes
  }

  /// The encoder's tensors as a file in `layout` names them, with their shapes.
  static func expectedEncoder(_ layout: H3ImageVAEImporter.Layout) -> [String: [Int]] {
    let comfyUI = comfyUIEncoder()
    guard layout == .diffusers else { return comfyUI }
    return Dictionary(uniqueKeysWithValues: comfyUI.map { (H3ImageVAEImporter.Source.diffusersName($0.key), $0.value) })
  }

  /// Tensors a video VAE file may have that decoding doesn't use: the decoder's mask token (for
  /// training), the latent statistics (checked against the engine's before converting), and the
  /// activation ranges FastVideo's quantization measured.
  private static func isIgnored(_ name: String) -> Bool {
    ["decoder.mask_token", "latents_mean", "latents_std"].contains(name) || name.hasSuffix(".input_amax")
  }

  private static func inspectVideo(_ tensors: [String: TensorInfo]) -> Inspection {
    let blocks = Set(tensors.keys.compactMap { name -> Int? in
      var parts = name.split(separator: ".")
      if parts.first == "decoder" { parts.removeFirst() }
      guard parts.count > 2, parts[0] == "transformer_blocks" || parts[0] == "blocks" else { return nil }
      // An index beyond any real decoder's is left to the check for tensors H3's doesn't have.
      guard let index = Int(parts[1]), (0..<1_000).contains(index) else { return nil }
      return index
    })
    let layers = (blocks.max() ?? -1) + 1
    guard layers == network.layers else {
      return .problem(
        "This MiniMax H3 video decoder has \(layers) layers where MiniMax H3's own has \(network.layers): it's a different network (a distilled or Sol decoder), which the engine can't run.")
    }
    guard let layout = H3ImageVAEImporter.Layout(decoder: tensors.mapValues(\.shape), network: network) else {
      return .problem(
        "This MiniMax H3 video decoder isn't laid out as MiniMax H3's own, in ComfyUI's or diffusers' names, so Atelier can't convert it.")
    }
    let decoder = expectedDecoder(layout)
    if let problem = shapeProblem(tensors, expected: decoder, part: "decoder") { return problem }
    let hasEncoder = tensors.keys.contains { $0.hasPrefix("encoder.") || $0.hasPrefix("quant_conv.") }
    let encoder = hasEncoder ? expectedEncoder(layout) : [:]
    if let problem = shapeProblem(tensors, expected: encoder, part: "encoder") { return problem }
    let extras = tensors.keys.filter { decoder[$0] == nil && encoder[$0] == nil && !isIgnored($0) }.sorted()
    guard extras.isEmpty else {
      return .problem(
        "The VAE has tensors MiniMax H3's doesn't (\(listed(extras))): it's a different network, which the engine can't run.")
    }
    return .fits(.video(layout, hasEncoder: hasEncoder))
  }

  /// Why `tensors` don't hold each of `expected`'s at its shape in a type the engine reads, if
  /// they don't.
  private static func shapeProblem(_ tensors: [String: TensorInfo], expected: [String: [Int]], part: String) -> Inspection? {
    for name in expected.keys.sorted() {
      guard let info = tensors[name] else { return .problem("The VAE is missing the \(part) tensor \(name).") }
      guard floatTypes.contains(info.dtype) else { return quantized(info.dtype, part: "video") }
      let shape = expected[name] ?? []
      guard squeezed(info.shape) == squeezed(shape) else {
        return .problem(
          "The tensor \(name) is \(shapeText(info.shape)), where MiniMax H3's is \(shapeText(shape)): it's a different network, which the engine can't run.")
      }
    }
    return nil
  }

  // MARK: - Audio

  /// What a ComfyUI tensor's values become in the engine.
  enum AudioTransform: Equatable, Sendable {
    case copy
    /// BigVGAN's SnakeBeta keeps α in log scale; the engine's (`H3AudioSnakeBeta`) multiplies by
    /// exp(α).
    case snakeAlpha
    /// …and divides by exp(β) + 1e-9, which the engine stores as its reciprocal.
    case snakeBeta

    func apply(_ value: Float) -> Float {
      switch self {
      case .copy: value
      case .snakeAlpha: exp(value)
      case .snakeBeta: 1 / (exp(value) + 1e-9)
      }
    }
  }

  /// One tensor of the audio decoder: its name in the engine's file and its shape there, the
  /// ComfyUI tensor it comes from (whose shape is the same without the 1s the engine's 2D
  /// convolutions add), and how its values change.
  struct AudioTensor: Equatable, Sendable {
    var engine: String
    var shape: [Int]
    var source: String
    var transform: AudioTransform
  }

  /// The audio decoder's 779 tensors, following `MiniMaxH3AudioDecoder` (MiniMaxH3AudioVAE.swift):
  /// the input projection and first convolution, then 7 upsampling layers, each followed by 3
  /// AMP blocks (`audio_amp_<layer × 3 + branch>`, kernels 3, 7 and 11) of 3 pairs of an activation
  /// and a convolution, and the last activation and convolution. BigVGAN's AMP block runs
  /// `activations[2i]`, `convs1[i]`, `activations[2i + 1]`, `convs2[i]` for each i, which the engine
  /// names `a<i>_0`, `c<i>_0`, `a<i>_1`, `c<i>_1`.
  static let audioDecoder: [AudioTensor] = {
    var tensors: [AudioTensor] = []
    func add(_ name: String, _ parameter: Int, _ shape: [Int], _ source: String, _ transform: AudioTransform = .copy) {
      tensors.append(AudioTensor(engine: "__audio_decoder__[t-\(name)-0-\(parameter)]", shape: shape, source: source, transform: transform))
    }
    func convolution(_ name: String, _ shape: [Int], _ source: String) {
      add(name, 0, shape, "\(source).weight")
      add(name, 1, [shape[0]], "\(source).bias")
    }
    func activation(_ name: String, channels: Int, _ source: String) {
      add("\(name)_snake_alpha", 0, [1, channels, 1, 1], "\(source).act.alpha", .snakeAlpha)
      add("\(name)_snake_beta", 0, [1, channels, 1, 1], "\(source).act.beta", .snakeBeta)
      add("\(name)_upsample", 0, [1, 1, 1, 12], "\(source).upsample.filter")
      add("\(name)_downsample", 0, [1, 1, 1, 12], "\(source).downsample.lowpass.filter")
    }
    convolution("dec_in_proj", [2_048, 32, 1, 1], "dec_in_proj")
    convolution("audio_conv_pre", [1_024, 2_048, 1, 7], "decoder.conv_pre")
    let kernels = [9, 9, 4, 4, 4, 4, 4]
    let resKernels = [3, 7, 11]
    for layer in 0..<kernels.count {
      let channels = 1_024 >> (layer + 1)
      // A transposed convolution's weight is [in, out, 1, k]; its bias is [out].
      add("audio_up_\(layer)", 0, [channels * 2, channels, 1, kernels[layer]], "decoder.ups.\(layer).0.weight")
      add("audio_up_\(layer)", 1, [channels], "decoder.ups.\(layer).0.bias")
      for branch in 0..<resKernels.count {
        let block = layer * resKernels.count + branch
        let name = "audio_amp_\(block)"
        let source = "decoder.resblocks.\(block)"
        for index in 0..<3 {
          activation("\(name)_a\(index)_0", channels: channels, "\(source).activations.\(2 * index)")
          convolution("\(name)_c\(index)_0", [channels, channels, 1, resKernels[branch]], "\(source).convs1.\(index)")
          activation("\(name)_a\(index)_1", channels: channels, "\(source).activations.\(2 * index + 1)")
          convolution("\(name)_c\(index)_1", [channels, channels, 1, resKernels[branch]], "\(source).convs2.\(index)")
        }
      }
    }
    activation("audio_post", channels: 8, "decoder.activation_post")
    add("audio_conv_post", 0, [1, 8, 1, 7], "decoder.conv_post.weight")
    return tensors
  }()

  /// The audio VAE's tensors decoding doesn't use: its encoder (the model's own is kept), and
  /// its latent statistics, checked against the engine's before converting.
  private static func isAudioEncoder(_ name: String) -> Bool {
    ["encoder.", "pre_block.", "mean_proj.", "logs_proj."].contains { name.hasPrefix($0) } || ["latents_mean", "latents_std"].contains(name)
  }

  private static func inspectAudio(_ tensors: [String: TensorInfo]) -> Inspection {
    if tensors.keys.contains(where: { $0.hasSuffix(".weight_v") || $0.hasSuffix(".weight_g") }) {
      return .problem(
        "This copy of MiniMax H3's audio VAE keeps its weights split for weight normalization (diffusers' layout), which Atelier can't convert. Use ComfyUI's minimax_h3_audio_vae_fp32.safetensors.")
    }
    let expected = Dictionary(audioDecoder.map { ($0.source, $0.shape) }, uniquingKeysWith: { first, _ in first })
    for tensor in audioDecoder {
      guard let info = tensors[tensor.source] else { return .problem("The audio VAE is missing the decoder tensor \(tensor.source).") }
      guard floatTypes.contains(info.dtype) else { return quantized(info.dtype, part: "audio") }
      guard squeezed(info.shape) == squeezed(tensor.shape) else {
        return .problem(
          "The tensor \(tensor.source) is \(shapeText(info.shape)), where MiniMax H3's is \(shapeText(squeezed(tensor.shape))): it's a different network, which the engine can't run.")
      }
    }
    let extras = tensors.keys.filter { expected[$0] == nil && !isAudioEncoder($0) }.sorted()
    guard extras.isEmpty else {
      return .problem(
        "The audio VAE has tensors MiniMax H3's doesn't (\(listed(extras))): it's a different network, which the engine can't run.")
    }
    return .fits(.audio)
  }

  // MARK: - Latent statistics

  /// Why the file's latent statistics (`latents_mean`, `latents_std`) can't be imported, nil when
  /// they're MiniMax H3's or the file has none. The engine decodes with its own
  /// (`ModelZoo.latentsScalingForModel`), so a VAE trained with others would decode latents in the
  /// wrong scale. Differences within 1% of a channel's standard deviation are a copy's rounding
  /// (FP16 keeps about 0.05%).
  static func latentProblem(mean: [Float], std: [Float], expectedMean: [Float], expectedStd: [Float], part: String) -> String? {
    let matches = mean.count == expectedMean.count && std.count == expectedStd.count
      && zip(zip(mean, std), zip(expectedMean, expectedStd)).allSatisfy { file, stock in
        abs(file.0 - stock.0) <= 0.01 * stock.1 && abs(file.1 - stock.1) <= 0.01 * stock.1
      }
    return matches
      ? nil
      : "This VAE was trained with its own latent statistics (latents_mean and latents_std), and the engine decodes with MiniMax H3's, so its \(part) would come out wrong."
  }

  private static func latentProblem(_ archive: SafeTensors, kind: Kind, statistics: VAEImporter.LatentStatistics?) throws -> String? {
    guard let statistics, let mean = archive.states["latents_mean"], let std = archive.states["latents_std"] else { return nil }
    let (expectedMean, expectedStd, part): ([Float]?, [Float]?, String) =
      kind == .audio ? (statistics.audioMean, statistics.audioStd, "sound") : (statistics.mean, statistics.std, "videos")
    guard let expectedMean, let expectedStd else { return nil }
    return latentProblem(
      mean: try values(archive, mean), std: try values(archive, std), expectedMean: expectedMean, expectedStd: expectedStd, part: part)
  }

  private static func values(_ archive: SafeTensors, _ descriptor: TensorDescriptor) throws -> [Float] {
    let tensor = try archive.with(descriptor) { Tensor<Float>(from: $0).toCPU() }
    let count = tensor.shape.reduce(1, *)
    return tensor.withUnsafeBytes {
      Array(UnsafeBufferPointer(start: $0.baseAddress!.assumingMemoryBound(to: Float.self), count: count))
    }
  }

  // MARK: - Writing

  /// Writes the converted VAE to `path` (an s4nnc store, FP16) with the parts the file doesn't
  /// have read from `reference`, the model's own VAE (only read). It's written under a temporary
  /// name, which `verify` gets, and moved into place when that passes, so a failed conversion
  /// leaves no half-written file. Never replaces a file already at `path`.
  static func convert(
    _ url: URL, reference: String, statistics: VAEImporter.LatentStatistics?, to path: String,
    verify: (String) throws -> Void, progress: (Float) -> Void
  ) throws {
    let fileManager = FileManager.default
    guard !fileManager.fileExists(atPath: path) else { throw VAEImporter.ImportError.exists((path as NSString).lastPathComponent) }
    let kind: Kind
    switch inspect(url) {
    case .fits(let fits)?: kind = fits
    case .problem(let problem)?: throw VAEImporter.ImportError.conversion(problem)
    case nil: throw VAEImporter.ImportError.conversion("This file isn't a MiniMax H3 video or audio VAE.")
    }
    guard let archive = SafeTensors(url: url) else { throw VAEImporter.ImportError.notReadable }
    if let problem = try latentProblem(archive, kind: kind, statistics: statistics) {
      throw VAEImporter.ImportError.conversion(problem)
    }
    let partial = path + ".part"
    try? fileManager.removeItem(atPath: partial)
    do {
      let graph = DynamicGraph()
      try graph.openStore(partial) { store in
        try store.withTransaction {
          let written: Set<String>
          let keepsEncoders: Bool
          switch kind {
          case .video(let layout, let hasEncoder):
            let source = H3ImageVAEImporter.Source(archive, layout: layout, network: network)
            if hasEncoder { try H3ImageVAEImporter.writeEncoder(source, to: store) }
            progress(0.05)
            try H3ImageVAEImporter.writeDecoder(source, to: store) { progress(0.05 + 0.7 * $0) }
            written = hasEncoder ? ["__video_decoder__", "__video_encoder__"] : ["__video_decoder__"]
            keepsEncoders = hasEncoder
          case .audio:
            try writeAudioDecoder(archive, to: store) { progress(0.25 * $0) }
            written = ["__audio_decoder__"]
            keepsEncoders = true
          }
          let carried = kind == .audio ? Float(0.25) : 0.75
          try carryOver(
            from: reference, to: store,
            carries: { part in !written.contains(part) && (keepsEncoders || !part.contains("encoder")) },
            progress: { progress(carried + (0.95 - carried) * $0) })
        }
      }
      progress(0.95)
      try verify(partial)
      // moveItem fails rather than replace a file that appeared meanwhile.
      try fileManager.moveItem(atPath: partial, toPath: path)
      progress(1)
    } catch {
      try? fileManager.removeItem(atPath: partial)
      throw error
    }
  }

  private static func writeAudioDecoder(_ archive: SafeTensors, to store: DynamicGraph.Store, progress: (Float) -> Void) throws {
    for (index, tensor) in audioDecoder.enumerated() {
      progress(Float(index) / Float(audioDecoder.count))
      guard let descriptor = archive.states[tensor.source] else { throw H3ImageVAEImporter.Error.missingTensor(tensor.source) }
      let converted = try values(archive, descriptor).map(tensor.transform.apply)
      guard converted.count == tensor.shape.reduce(1, *) else {
        throw VAEImporter.ImportError.conversion("The tensor \(tensor.source) has \(converted.count) values, where MiniMax H3's has \(tensor.shape.reduce(1, *)).")
      }
      // FP16 holds up to 65,504: a snake parameter beyond it would decode as infinity.
      guard converted.allSatisfy({ Float16($0).isFinite }) else {
        throw VAEImporter.ImportError.conversion("The audio VAE's \(tensor.source) has values too large for the engine's FP16 weights.")
      }
      try store.write(
        tensor.engine,
        tensor: Tensor<Float16>(from: Tensor<Float>(converted, kind: .CPU, format: .NCHW, shape: TensorShape(tensor.shape))),
        strict: true)
    }
  }

  /// Copies the reference's tensors whose part (`__audio_decoder__`, …) `carries` says, as the
  /// engine's `AutoencoderImporter.carryOver` copies an LTX-2 VAE's audio parts.
  private static func carryOver(
    from reference: String, to store: DynamicGraph.Store, carries: (String) -> Bool, progress: (Float) -> Void
  ) throws {
    let name = (reference as NSString).lastPathComponent
    var failed = false
    let result = try DynamicGraph().openStore(
      reference, flags: .readOnly, externalStore: TensorData.externalStore(filePath: reference)
    ) { referenceStore in
      let keys = referenceStore.keys.filter { key in
        carries(key.split(separator: "[", maxSplits: 1).first.map(String.init) ?? key)
      }
      for (index, key) in keys.enumerated() {
        progress(Float(index) / Float(keys.count))
        guard let tensor = referenceStore.read(key, codec: [.jit, .q6p, .q8p, .ezm7, .externalData]) else {
          failed = true
          return
        }
        try store.write(key, tensor: tensor, strict: true)
      }
    }
    guard case .success = result, !failed else { throw VAEImporter.ImportError.referenceUnreadable(name) }
  }
}
