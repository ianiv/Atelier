@preconcurrency import Diffusion
import Foundation
@preconcurrency import ModelZoo
@preconcurrency import NNC

/// Converts the MiniMax H3 Image VAE as ComfyUI ships it (`minimax_h3_image_vae_fp16.safetensors`,
/// in Hugging Face's Comfy-Org/MiniMax-H3-Image `vae/` folder) into the file an imported MiniMax H3
/// Image model names as its autoencoder. ModelImporter can't, and Draw Things' download server
/// doesn't have it. This follows `convertMiniMaxH3ImageVAE()` in the engine's
/// Apps/ModelConverter/Converter.swift, tensor for tensor: the encoder is the H3 video encoder
/// (`MiniMaxH3VideoEncoder`, names `__video_encoder__[t-…]`, NCHW) and the decoder is
/// `MiniMaxH3ImageDecoder`'s 24-layer, 1,024-wide ViT (`__video_decoder__[t-…]`, NHWC). The same
/// VAE in diffusers' names (`AutoencoderKLMiniMaxH3Image`, a `vae/` folder's
/// `diffusion_pytorch_model.safetensors`) is read through `Source`, which gives each ComfyUI name
/// the diffusers tensors it was made from.
nonisolated enum H3ImageVAEImporter {
  /// The file MiniMax H3 Image's specification names as its autoencoder.
  static let file = "minimax_h3_image_vae_f16.ckpt"

  /// A decoder's size: H3 Image's 24-layer, 1,024-wide ViT, or H3 video's 36-layer, 2,048-wide
  /// one (`MiniMaxH3VideoDecoder`), which is the same network otherwise. Heads are 64 wide, and the
  /// feed-forward is 4 × `hiddenSize` wide.
  struct Network: Equatable, Sendable {
    var hiddenSize: Int
    var layers: Int
    /// The leading rows of each head the rotary embedding turns (the reference's
    /// `rope_dim_ratio` of 64: 0.5 for H3 Image, 0.75 for H3 video).
    var rotaryRows: Int

    static let image = Network(hiddenSize: 1_024, layers: 24, rotaryRows: 32)
    static let video = Network(hiddenSize: 2_048, layers: 36, rotaryRows: 48)
  }

  /// The start of the name MiniMax's VAE has on Hugging Face (`minimax_h3_image_vae_fp16.safetensors`),
  /// also when a browser numbers a second download of it.
  static let sourceNamePrefix = "minimax_h3_image_vae"

  enum Error: LocalizedError, Equatable {
    case notVAE
    case missingTensor(String)
    case alreadyInstalled

    var errorDescription: String? {
      switch self {
      case .notVAE: "Not the MiniMax H3 Image VAE."
      case .missingTensor(let key): "The VAE is missing the tensor \(key)."
      case .alreadyInstalled: "A file with the VAE's name is already there, and an import never replaces one."
      }
    }
  }

  /// Whether `url` is the MiniMax H3 Image VAE, from its safetensors header. The decoder's width
  /// and depth tell it from MiniMax H3's video VAE, which shares some names.
  static func isVAE(_ url: URL) -> Bool {
    guard url.pathExtension.lowercased() == "safetensors", let archive = SafeTensors(url: url)
    else { return false }
    return Layout(archive.states) != nil
  }

  /// The two namings the VAE comes in, told apart by the decoder's attention: ComfyUI's one
  /// `to_qkv` projection, diffusers' three.
  enum Layout {
    case comfyUI
    case diffusers

    init?(_ states: [String: TensorDescriptor]) {
      guard ["encoder.conv_in.weight", "post_quant_conv.weight"].allSatisfy({ states[$0] != nil }),
            let layout = Layout(decoder: states.mapValues(\.shape), network: .image)
      else { return nil }
      if layout == .diffusers, states["encoder.down_blocks.0.resnets.0.conv1.weight"] == nil { return nil }
      self = layout
    }

    /// The naming of a decoder of `network`'s size, from its tensors' shapes by name, whatever the
    /// file has beside it.
    init?(decoder shapes: [String: [Int]], network: Network) {
      let block = "decoder.transformer_blocks"
      let last = network.layers - 1
      func isDecoder(projection: String, embedder: String) -> Bool {
        shapes["\(block).0.attn.\(projection).weight"] != nil
          && shapes["\(block).\(last).attn.\(projection).weight"] != nil
          && shapes["\(block).\(network.layers).attn.\(projection).weight"] == nil
          && shapes[embedder]?.first == network.hiddenSize
      }
      if isDecoder(projection: "to_qkv", embedder: "decoder.x_embedder.weight") {
        self = .comfyUI
      } else if isDecoder(projection: "to_q", embedder: "decoder.proj_in.weight") {
        self = .diffusers
      } else {
        return nil
      }
    }
  }

  /// The VAE's tensors under ComfyUI's names, whichever naming the file has. Diffusers splits the
  /// decoder's `to_qkv` into `to_q`, `to_k` and `to_v` (ComfyUI's rows are grouped by head: each
  /// head's 64 query, key and value rows in turn), and orders the feed-forward's first projection
  /// [up; gate] where ComfyUI has [gate; up]; everything else is a rename.
  struct Source {
    let archive: SafeTensors
    let layout: Layout
    let network: Network

    init?(_ archive: SafeTensors) {
      guard let layout = Layout(archive.states) else { return nil }
      self.init(archive, layout: layout, network: .image)
    }

    init(_ archive: SafeTensors, layout: Layout, network: Network) {
      self.archive = archive
      self.layout = layout
      self.network = network
    }

    func contains(_ key: String) -> Bool {
      layout == .comfyUI ? archive.states[key] != nil : archive.states[Self.diffusersName(key)] != nil
    }

    /// The tensor ComfyUI names `key`, as FP32 values and a shape.
    func read(_ key: String) throws -> (values: [Float], shape: [Int]) {
      guard layout == .diffusers else { return try load(key) }
      let parts = key.split(separator: ".").map(String.init)
      if parts.count == 6, parts[0] == "decoder", parts[1] == "transformer_blocks", parts[3] == "attn", parts[4] == "to_qkv" {
        let prefix = parts[0...3].joined(separator: ".")
        let projections = try ["to_q", "to_k", "to_v"].map { try load("\(prefix).\($0).\(parts[5])") }
        let columns = projections[0].values.count / network.hiddenSize
        var values = [Float]()
        values.reserveCapacity(3 * projections[0].values.count)
        for head in 0..<(network.hiddenSize / 64) {
          for projection in projections {
            values.append(contentsOf: projection.values[(head * 64 * columns)..<((head + 1) * 64 * columns)])
          }
        }
        var shape = projections[0].shape
        shape[0] *= 3
        return (values, shape)
      }
      let loaded = try load(Self.diffusersName(key))
      if parts.count == 6, parts[0] == "decoder", parts[4] == "w1" {
        let half = loaded.values.count / 2
        return (Array(loaded.values[half...] + loaded.values[..<half]), loaded.shape)
      }
      return loaded
    }

    private func load(_ name: String) throws -> (values: [Float], shape: [Int]) {
      guard let descriptor = archive.states[name] else { throw Error.missingTensor(name) }
      let tensor = try archive.with(descriptor) { Tensor<Float>(from: $0).toCPU() }
      let count = tensor.shape.reduce(1, *)
      let values = tensor.withUnsafeBytes {
        Array(UnsafeBufferPointer(start: $0.baseAddress!.assumingMemoryBound(to: Float.self), count: count))
      }
      return (values, Array(tensor.shape))
    }

    /// Diffusers' name for a tensor ComfyUI names `key`, but for the decoder's `to_qkv`, which is
    /// three tensors there.
    static func diffusersName(_ key: String) -> String {
      var parts = key.split(separator: ".").map(String.init)
      if parts.count > 2, parts[0] == "decoder", parts[1] == "x_embedder" {
        parts[1] = "proj_in"
      } else if parts.count == 6, parts[0] == "decoder", parts[1] == "transformer_blocks" {
        switch (parts[3], parts[4]) {
        case ("attn", "to_out"): parts.insert("0", at: 5)
        case ("ff", "w1"): parts.replaceSubrange(4...4, with: ["net", "0", "proj"])
        case ("ff", "w2"): parts.replaceSubrange(4...4, with: ["net", "2"])
        default: break
        }
      } else if parts.count > 4, parts[0] == "encoder", parts[1] == "down" {
        if parts[3] == "block" {
          if parts[5] == "nin_shortcut" { parts[5] = "conv_shortcut" }
          parts.replaceSubrange(1...3, with: ["down_blocks", parts[2], "resnets"])
        } else if parts[3] == "downsample" {
          parts.replaceSubrange(1...3, with: ["down_blocks", parts[2], "downsamplers", "0"])
        }
      }
      return parts.joined(separator: ".")
    }
  }

  /// A VAE to pick up with `model`, in the model file's folder, or in a `vae` folder beside it or
  /// beside its parent (Hugging Face's layout: `diffusion_models/…` next to `vae/…`): a
  /// `.safetensors` named like MiniMax's (`sourceNamePrefix`) that passes `isVAE`, or else the only
  /// file in one of those `vae` folders that passes it. Other VAEs pass `isVAE` too, so beside the
  /// model only the name, or being alone in its `vae` folder, says a file is the one it ships with.
  static func sibling(of model: URL) -> URL? {
    let folder = model.deletingLastPathComponent()
    let vaeFolders = [
      folder.appendingPathComponent("vae", isDirectory: true),
      folder.deletingLastPathComponent().appendingPathComponent("vae", isDirectory: true),
    ]
    func names(in directory: URL) -> [String] {
      ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
    }
    for directory in [folder] + vaeFolders {
      for name in names(in: directory) where isSourceName(name) {
        let url = directory.appendingPathComponent(name)
        if url != model, isVAE(url) { return url }
      }
    }
    for directory in vaeFolders {
      let vaes = names(in: directory).filter { $0.lowercased().hasSuffix(".safetensors") }
        .map { directory.appendingPathComponent($0) }
        .filter { $0 != model && isVAE($0) }
      if vaes.count == 1 { return vaes[0] }
    }
    return nil
  }

  static func isSourceName(_ name: String) -> Bool {
    let lowercased = name.lowercased()
    return lowercased.hasPrefix(sourceNamePrefix) && lowercased.hasSuffix(".safetensors")
  }

  /// Writes the converted VAE to `path` (an s4nnc store, FP16). It's written under a temporary
  /// name, which `verify` gets, and moved into place when that passes, so a failed conversion
  /// leaves no half-written file. Never replaces a file already at `path`: it may be the VAE
  /// installed models depend on.
  static func convert(
    _ url: URL, to path: String, verify: (String) throws -> Void = { _ in }, progress: (Float) -> Void
  ) throws {
    let fileManager = FileManager.default
    guard !fileManager.fileExists(atPath: path) else { throw Error.alreadyInstalled }
    guard let archive = SafeTensors(url: url), let source = Source(archive) else { throw Error.notVAE }
    let partial = path + ".part"
    try? fileManager.removeItem(atPath: partial)
    do {
      try write(source, to: partial, progress: progress)
      try verify(partial)
      // moveItem fails rather than replace a file that appeared meanwhile.
      try fileManager.moveItem(atPath: partial, toPath: path)
    } catch {
      try? fileManager.removeItem(atPath: partial)
      throw error
    }
  }

  private static func write(_ source: Source, to path: String, progress: (Float) -> Void) throws {
    let graph = DynamicGraph()
    try graph.openStore(path) { store in
      try store.withTransaction {
        try writeEncoder(source, to: store)
        progress(0.1)
        try writeDecoder(source, to: store) { progress(0.1 + 0.9 * $0) }
      }
    }
  }

  private static func tensor(_ values: [Float], format: TensorFormat, shape: [Int]) -> Tensor<Float16> {
    precondition(values.count == shape.reduce(1, *))
    return Tensor<Float16>(from: Tensor<Float>(values, kind: .CPU, format: format, shape: TensorShape(shape)))
  }

  /// Rows of a [rows, columns] matrix (or a vector), with the first `rotaryRows` rows of every
  /// 64-row head interleaved: rows i and i + `rotaryRows` / 2 become rows 2i and 2i + 1. The
  /// reference rotates the two halves of those channels, the engine rotates adjacent pairs.
  static func interleave(_ values: [Float], rows: Int, rotaryRows: Int) -> [Float] {
    let columns = values.count / rows
    let half = rotaryRows / 2
    var result = values
    for row in 0..<rows {
      let head = row / 64
      let i = row % 64
      guard i < rotaryRows else { continue }
      let target = head * 64 + (i < half ? i * 2 : (i - half) * 2 + 1)
      for column in 0..<columns {
        result[target * columns + column] = values[row * columns + column]
      }
    }
    return result
  }

  /// Writes the encoder (`MiniMaxH3VideoEncoder`, H3 Image's and H3 video's alike): causal 3D
  /// convolutions and group norms, named by order of appearance, NCHW.
  static func writeEncoder(_ source: Source, to store: DynamicGraph.Store) throws {
    func encoder(_ name: String, _ index: Int, _ key: String, norm: Bool = false) throws {
      for (parameter, suffix) in ["weight", "bias"].enumerated() {
        let loaded = try source.read("\(key).\(suffix)")
        var shape = loaded.shape
        if norm {
          shape = [1, shape[0], 1, 1]
        }
        try store.write(
          "__video_encoder__[t-\(name)-\(index)-\(parameter)]",
          tensor: tensor(loaded.values, format: .NCHW, shape: shape), strict: true)
      }
    }
    try encoder("conv_in", 0, "encoder.conv_in")
    var shortcuts = 0
    for level in 0..<6 {
      for block in 0..<2 {
        let prefix = "encoder.down.\(level).block.\(block)"
        let index = level * 2 + block
        try encoder("norm1", index, "\(prefix).norm1", norm: true)
        try encoder("conv1", index, "\(prefix).conv1")
        try encoder("norm2", index, "\(prefix).norm2", norm: true)
        try encoder("conv2", index, "\(prefix).conv2")
        if source.contains("\(prefix).nin_shortcut.weight") {
          try encoder("nin_shortcut", shortcuts, "\(prefix).nin_shortcut")
          shortcuts += 1
        }
      }
      if level < 4 {
        try encoder("downsample_\(level)", 0, "encoder.down.\(level).downsample.conv")
      }
    }
    try encoder("norm_out", 0, "encoder.norm_out", norm: true)
    try encoder("conv_out", 0, "encoder.conv_out")
    try encoder("quant_conv", 0, "quant_conv")
  }

  /// Writes the decoder, a ViT of `source.network`'s size (`MiniMaxH3ImageDecoder`,
  /// `MiniMaxH3VideoDecoder`), NHWC, reporting progress from 0 to 1.
  static func writeDecoder(_ source: Source, to store: DynamicGraph.Store, progress: (Float) -> Void) throws {
    let network = source.network
    let hiddenSize = network.hiddenSize
    func decoder(_ name: String, _ index: Int, _ parameter: Int, _ values: [Float], shape: [Int]) throws {
      try store.write(
        "__video_decoder__[t-\(name)-\(index)-\(parameter)]",
        tensor: tensor(values, format: .NHWC, shape: shape), strict: true)
    }
    func dense(_ name: String, _ index: Int, _ key: String) throws {
      let weight = try source.read("\(key).weight")
      let bias = try source.read("\(key).bias")
      try decoder(name, index, 0, weight.values, shape: [weight.shape[0], weight.shape[1]])
      try decoder(name, index, 1, bias.values, shape: [bias.shape[0]])
    }
    try dense("post_quant_conv", 0, "post_quant_conv")
    try dense("decoder_proj_in", 0, "decoder.x_embedder")
    try dense("decoder_proj_out", 0, "decoder.proj_out")
    try decoder(
      "decoder_norm_out", 0, 0, try source.read("decoder.norm_out.weight").values,
      shape: [1, 1, hiddenSize])
    try decoder(
      "decoder_norm_out", 0, 1, try source.read("decoder.norm_out.bias").values,
      shape: [1, 1, hiddenSize])
    try decoder(
      "register_tokens", 0, 0, try source.read("decoder.register_tokens").values,
      shape: [1, 4, hiddenSize])
    for layer in 0..<network.layers {
      let prefix = "decoder.transformer_blocks.\(layer)"
      let qkvWeight = try source.read("\(prefix).attn.to_qkv.weight").values
      let qkvBias = try source.read("\(prefix).attn.to_qkv.bias").values
      for (index, projection) in ["to_q", "to_k", "to_v"].enumerated() {
        // The reference views the output as [heads, 3 * 64] and chunks it, so each head's
        // query, key and value rows sit together.
        var weight = [Float]()
        var bias = [Float]()
        weight.reserveCapacity(hiddenSize * hiddenSize)
        for head in 0..<(hiddenSize / 64) {
          let row = head * 192 + index * 64
          weight.append(contentsOf: qkvWeight[(row * hiddenSize)..<((row + 64) * hiddenSize)])
          bias.append(contentsOf: qkvBias[row..<(row + 64)])
        }
        if index < 2 {
          weight = interleave(weight, rows: hiddenSize, rotaryRows: network.rotaryRows)
          bias = interleave(bias, rows: hiddenSize, rotaryRows: network.rotaryRows)
        }
        try decoder(projection, layer, 0, weight, shape: [hiddenSize, hiddenSize])
        try decoder(projection, layer, 1, bias, shape: [hiddenSize])
      }
      try dense("to_out", layer, "\(prefix).attn.to_out")
      // The feed-forward's first projection is [gate; up].
      let inner = 4 * hiddenSize
      let w1Weight = try source.read("\(prefix).ff.w1.weight").values
      let w1Bias = try source.read("\(prefix).ff.w1.bias").values
      try decoder(
        "ff_gate", layer, 0, Array(w1Weight[0..<(inner * hiddenSize)]),
        shape: [inner, hiddenSize])
      try decoder("ff_gate", layer, 1, Array(w1Bias[0..<inner]), shape: [inner])
      try decoder(
        "ff_up", layer, 0, Array(w1Weight[(inner * hiddenSize)...]), shape: [inner, hiddenSize])
      try decoder("ff_up", layer, 1, Array(w1Bias[inner...]), shape: [inner])
      try dense("ff_down", layer, "\(prefix).ff.w2")
      for name in ["norm1", "norm2", "scale1", "scale2"] {
        try decoder(
          name, layer, 0,
          try source.read("\(prefix).\(name)\(name.hasPrefix("norm") ? ".weight" : "")").values,
          shape: [1, 1, hiddenSize])
      }
      progress(Float(layer + 1) / Float(network.layers))
    }
  }
}
