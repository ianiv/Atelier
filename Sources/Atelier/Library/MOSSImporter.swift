@preconcurrency import Diffusion
@preconcurrency import DiffusionMappings
import Foundation
@preconcurrency import ModelZoo
@preconcurrency import NNC

/// Converts a MOSS Image checkpoint in OpenMOSS' safetensors layout (what fine-tunes ship) into
/// Draw Things' MOSS weights. ModelImporter can't: it traps on MOSS. The tensor names follow the
/// engine's own weight mappers, `MOSSImage` and `MOSSImageFixed` in
/// SwiftDiffusion/Sources/Models/MOSSImage.swift, and the store keys the official
/// `moss_image_sft_*.ckpt` files use (`__dit__[t-<name>-<layer>-<0 weight, 1 bias>]`).
nonisolated enum MOSSImporter {
  /// The built-in model whose specification (text encoder, VAE, objective, scales) an import
  /// copies: a fine-tune is a drop-in replacement for it.
  static let baseModel = "moss_image_sft_q8p.ckpt"

  /// Whether `url` is a MOSS Image checkpoint, from its safetensors header.
  static func isMOSS(_ url: URL) -> Bool {
    guard let reader = try? SafeTensorsReader(url: url) else { return false }
    return prefix(of: Set(reader.entries.keys)) != nil
  }

  /// The markers of a MOSS Image DiT, unprefixed.
  private static let markers = [
    "shared_block_modulation.weight", "video_head_modulation.weight", "text_embedder.proj.weight",
  ]

  /// What every tensor name starts with: nothing in OpenMOSS' layout, `model.diffusion_model.` in a
  /// checkpoint saved by ComfyUI (which prefixes the whole diffusion model's state dict; its MOSS
  /// detection in comfy/model_detection.py reads the same names under that `key_prefix`). Nil
  /// when the markers aren't all there under one prefix.
  static func prefix(of keys: Set<String>) -> String? {
    let first = markers[0]
    for key in keys where key.hasSuffix(first) {
      let prefix = String(key.dropLast(first.count))
      if prefix.isEmpty || prefix.hasSuffix("."), markers.allSatisfy({ keys.contains(prefix + $0) }) {
        return prefix
      }
    }
    return nil
  }

  enum Error: LocalizedError {
    case unknownLayout(missing: [String])
    case missingTensors([String])

    var errorDescription: String? {
      switch self {
      case .unknownLayout(let missing):
        "This MOSS Image checkpoint's layout isn't one Atelier can convert: it has no \(missing.joined(separator: ", "))."
      case .missingTensors(let keys):
        "The checkpoint is missing \(keys.count) MOSS tensors, such as \(keys.prefix(3).joined(separator: ", "))."
      }
    }
  }

  /// Writes the converted weights to `path` (an s4nnc store, FP16 apart from the time
  /// embedding's output layer, which the engine keeps in FP32 as the official files do).
  ///
  /// Takes OpenMOSS' layout and ComfyUI's: the latter prefixes every name (see `prefix(of:)`),
  /// fuses each block's q, k and v into `proj.qkv` (ComfyUI's `Block` in
  /// comfy/ldm/moss_image/model.py splits it with `.chunk(3, dim=-1)`: q, k, v rows in that order,
  /// which `mapping(fusedQKV:)` splits the same way), and may store linears quantized (INT8 with
  /// ConvRot, FP8), which `SafeTensorsReader.weight(_:)` dequantizes.
  static func convert(_ url: URL, to path: String, progress: (Float) -> Void) throws {
    let reader = try SafeTensorsReader(url: url)
    let names = Set(reader.entries.keys)
    guard let prefix = prefix(of: names) else {
      // The likeliest prefix, for naming what's missing.
      let guess = names.first { $0.contains("layers.") && $0.hasSuffix(".norm1.weight") }
        .map { String($0[..<$0.range(of: "layers.")!.lowerBound]) } ?? ""
      throw Error.unknownLayout(missing: markers.filter { !names.contains(guess + $0) })
    }
    let keys = Set(names.compactMap { $0.hasPrefix(prefix) ? String($0.dropFirst(prefix.count)) : nil })
    let layers =
      (keys.compactMap { key -> Int? in
        guard key.hasPrefix("layers."), key.hasSuffix(".norm1.weight") else { return nil }
        return Int(key.split(separator: ".")[1])
      }.max() ?? -1) + 1
    let mapping = mapping(layers: layers, fusedQKV: keys.contains("layers.0.proj.qkv.weight"))
    let missing = mapping.keys.filter { !keys.contains($0) }.sorted()
    guard missing.isEmpty else { throw Error.missingTensors(missing) }
    let graph = DynamicGraph()
    var done = 0
    try graph.openStore(path) { store in
      for (key, element) in mapping.sorted(by: { $0.key < $1.key }) {
        let tensor = try reader.weight(prefix + key)
        let renamer: (String) -> String = { "__dit__[\($0)]" }
        if key.hasPrefix("time_embedding.2.") {
          element.write(
            graph: graph, to: store, tensor: tensor, format: element.format,
            isDiagonalUp: false, isDiagonalDown: false, renamer: renamer)
        } else {
          element.write(
            graph: graph, to: store, tensor: Tensor<Float16>(from: tensor),
            format: element.format, isDiagonalUp: false, isDiagonalDown: false,
            renamer: renamer)
        }
        done += 1
        progress(Float(done) / Float(mapping.count))
      }
    }
  }

  /// Draw Things' two 8-bit formats for MOSS, and the 4-bit S, 6-bit SH and 8-bit SH formats, which
  /// only the MiniMax H3 Image install writes.
  enum EightBit: CaseIterable {
    /// Palettized ("8-bit", `_q8p.ckpt`): slow to write (k-means per tensor).
    case palettized
    /// Row-wise integer ("8-bit S", `_i8x.ckpt`): quick to write.
    case rowwise
    /// Row-wise 4-bit ("4-bit S", `_i4x.ckpt`, the i8x codec's Q4_K format, as Draw Things'
    /// `moss_image_sft_i4x.ckpt`): about half the size of 8-bit S, for Macs with less memory.
    case rowwise4Bit
    /// Row-wise 6-bit with rotation ("6-bit SH", `_i6xh.ckpt`): the i8x codec's Q6_K format with
    /// its Hadamard-256 modifier (`CCV_NNC_QX_8I_ROWWISE_HADAMARD_256`, ccv's form of ComfyUI's
    /// ConvRot), so the weights are stored as W·R and the GEMM rotates the activations. For MiniMax
    /// H3 Image it's 17 GB against 8-bit S's 21 GB and closer to full precision (28.9 against
    /// 26.6 dB PSNR at 1024 x 1024 on an M5 Max), at about the same speed. Matrices whose rows
    /// don't divide into 256 can't be rotated and fall back to the next codec (ezm7).
    case rowwise6BitHadamard
    /// Row-wise 8-bit with rotation ("8-bit SH", `_i8xh.ckpt`): 8-bit S's plain row-wise int8,
    /// of the weights rotated by H256 (`.i8x(.hadamard256)`, from Atelier's ccv and s4nnc forks:
    /// `ccv_nnc_quantize_8i_rowwise_hadamard_256`), so the GEMM rotates the activations as for
    /// 6-bit SH. For MiniMax H3 Image it's the same size and speed as 8-bit S and the closest to
    /// full precision of the copies (2048 x 2048 on an M5 Max: 27.1 dB PSNR and 0.037 LPIPS,
    /// against 8-bit S's 22.6 dB and 0.075, and 6-bit SH's 25.7 dB and 0.041).
    case rowwise8BitHadamard

    var fileSuffix: String {
      switch self {
      case .palettized: "q8p.ckpt"
      case .rowwise: "i8x.ckpt"
      case .rowwise4Bit: "i4x.ckpt"
      case .rowwise6BitHadamard: "i6xh.ckpt"
      case .rowwise8BitHadamard: "i8xh.ckpt"
      }
    }

    var title: String {
      switch self {
      case .palettized: "8-bit"
      case .rowwise: "8-bit S"
      case .rowwise4Bit: "4-bit S"
      case .rowwise6BitHadamard: "6-bit SH"
      case .rowwise8BitHadamard: "8-bit SH"
      }
    }

    /// The codecs a matrix is written with. The Hadamard formats rotate 256-value blocks; a matrix
    /// whose rows don't divide into them is turned away by that encoder and written by the next one
    /// (ezm7). Plain Q4_K and row-wise int8 pad uneven rows and take every matrix.
    var matrixCodec: DynamicGraph.Store.Codec {
      switch self {
      case .palettized: [.q8p, .ezm7]
      case .rowwise: [.i8x, .ezm7]
      case .rowwise4Bit: [.i8x(.q4k), .ezm7]
      case .rowwise6BitHadamard: [.i8x([.q6k, .hadamard256]), .ezm7]
      case .rowwise8BitHadamard: [.i8x(.hadamard256), .ezm7]
      }
    }
  }

  /// Writes an 8-bit (or 4-bit S) copy of the MOSS weights at `path` to `output`, matching Draw
  /// Things' own files: `palettized` as draw-things' ModelQuantizer makes
  /// `moss_image_sft_q8p.ckpt`, `rowwise` as `moss_image_sft_i8x.ckpt` stores its tensors (row-wise 8-bit matrices, the modulation
  /// matrices palettized). Both keep the embedders and final linear layer in FP16, FP32 tensors
  /// as they are, and compress vectors (ezm7).
  ///
  /// The copy is written to `partialPath(for: output)` and renamed to `output` only once every
  /// tensor of the source is in it, so a file at `output` is always whole (registering it comes
  /// after). An interrupted copy resumes: tensors already in the partial file are kept (each write
  /// is its own transaction). A copy interrupted before partial files, left at `output` itself,
  /// is taken up the same way. Throws if a source tensor can't be read (the partial file goes:
  /// the copy can't be finished from this source) or a write fails (it stays, to resume once
  /// there's room); nothing is renamed then.
  ///
  /// `miniMaxH3` writes MiniMax H3 checkpoints (stock imports and compressed ones such as HyperFlow
  /// H3 Flash) the way Draw Things' own `minimax_h3_*_i8x.ckpt` files store them: block linears
  /// (including the factored `*_down` / `*_up` pairs) and the input patch projections row-wise
  /// 8-bit (4-bit for `rowwise4Bit`), the AdaLN matrices palettized, the token refiner, timestep / endpoint embedders, text
  /// projection and output projections in FP16, and vectors (norms, biases) ezm7. The AdaLN
  /// matrices of a curve-form checkpoint (MiniMax H3 Image from ComfyUI) are a few columns wide,
  /// where a palette would cost precision and save nothing, so they stay FP16.
  ///
  /// `longCat` writes LongCat-Video Avatar checkpoints as Draw Things'
  /// `longcat_video_avatar_1.5_dmd_i8x.ckpt` stores them: every matrix row-wise 8-bit, the AdaLN
  /// and audio projections included, the patch, text and timestep embedders and final linear
  /// layer as they are, and vectors ezm7. The importer writes some of LongCat's tensors in BF16
  /// (the attention projections and FFN, and their biases), and Draw Things' file keeps them BF16:
  /// those keep their type, quantized as BF16, and BF16 vectors stay uncompressed.
  ///
  /// `ideogram4` writes Ideogram 4 checkpoints (4.0 and 4.6 dev), whose tensors are named after
  /// the engine's `Ideogram4` and `Ideogram4Fixed` (SwiftDiffusion/Sources/Models/Ideogram4.swift):
  /// the attention, feed-forward, text-projection and AdaLN-projection matrices in `format`, the
  /// AdaLN matrices (`ada_ln_<i>` per block, `final_ada_ln`) palettized as in MOSS, and in FP16 the
  /// input and reference projections (`input_proj`, 4.6's `ref_latent_proj`), the final linear
  /// layer, the indicator embeddings (4.6 adds `reference_indicator_embedding`), the timestep MLP
  /// (`t_embedding_mlp_*`) and the text-projection norm (`llm_cond_norm`). Vectors are ezm7.
  static func quantize(
    _ path: String, to output: String, format: EightBit, miniMaxH3: Bool = false,
    longCat: Bool = false, ideogram4: Bool = false, progress: (Float) -> Void
  ) throws {
    let fileManager = FileManager.default
    let partial = partialPath(for: output)
    StalePartials.beginWriting(output)
    defer { StalePartials.endWriting(output) }
    if !fileManager.fileExists(atPath: partial), fileManager.fileExists(atPath: output) {
      // Before partial files the copy was written at `output` itself; that file is only here
      // unregistered, as an interrupted copy (the caller makes copies only of models without one).
      try moveStore(from: output, to: partial)
    } else if fileManager.fileExists(atPath: output) {
      throw QuantizeError.outputExists((output as NSString).lastPathComponent)
    }
    var unreadable: String?
    var sourceMissing = false
    var partialOpened = true
    let graph = DynamicGraph()
    let sourceOpened = try graph.openStore(
      path, flags: .readOnly, externalStore: TensorData.externalStore(filePath: path)
    ) { store in
      let keys = store.keys
      // s4nnc opens a missing, unmounted or non-SQLite file as an empty store: nothing to copy is
      // a source that couldn't be read, not a finished copy.
      guard !keys.isEmpty else {
        sourceMissing = true
        return
      }
      let opened = try graph.openStore(partial) { out in
        let written = Set(out.keys)
        func write(_ key: String, _ tensor: AnyTensor, _ codec: DynamicGraph.Store.Codec = []) throws {
          do {
            try out.write(key, tensor: tensor, strict: true, codec: codec)
          } catch {
            throw QuantizeError.writeFailed(key, String(describing: error))
          }
        }
        for (index, key) in keys.enumerated() {
          defer { progress(Float(index + 1) / Float(keys.count)) }
          guard !written.contains(key) else { continue }
          guard let tensor = store.read(key, codec: [.q8p, .i8x, .ezm7, .externalData]) else {
            unreadable = key
            return
          }
          if tensor.dataType == .Float32 {
            try write(key, tensor)
            continue
          }
          if longCat {
            let isMatrix = tensor.shape.filter { $0 > 1 }.count > 1
            if key.contains("embedder") || key.contains("-linear-") {
              try write(key, tensor)
            } else if isMatrix {
              try write(key, tensor, format.matrixCodec)
            } else if tensor.dataType == .Float16 {
              try write(key, tensor, .ezm7)
            } else {
              try write(key, tensor)
            }
            continue
          }
          // Not Tensor(from:): ccv's direct BFloat16 to Float16 conversion reads its output instead
          // of its input, and the engine's helper (LoRALoader.swift) goes by way of Float32.
          let fp16 = Tensor<Float16>(bfloat16SafeFrom: tensor)
          if miniMaxH3 {
            let isMatrix = fp16.shape.filter { $0 > 1 }.count > 1
            let isSmallAdaLN =
              (key.contains("adaln") || key.contains("norm_out")) && fp16.shape.reduce(1, *) < 1 << 20
            let keepsFP16 =
              ["refiner", "embedder", "proj_out"].contains { key.contains($0) } || isSmallAdaLN
            if keepsFP16 {
              try write(key, fp16)
            } else if !isMatrix {
              try write(key, fp16, .ezm7)
            } else {
              try write(key, fp16, key.contains("adaln") ? [.q8p, .ezm7] : format.matrixCodec)
            }
            continue
          }
          if ideogram4 {
            try write(key, fp16, ideogram4Codec(key: key, shape: fp16.shape, format: format))
            continue
          }
          if key.contains("embedder") || key.contains("final_linear") {
            try write(key, fp16)
          } else if fp16.shape.filter({ $0 > 1 }).count > 1 {
            try write(key, fp16, key.contains("ada_ln") ? [.q8p, .ezm7] : format.matrixCodec)
          } else {
            try write(key, fp16, .ezm7)
          }
        }
        let missing = Set(keys).subtracting(out.keys)
        if unreadable == nil, let key = missing.first {
          throw QuantizeError.incomplete(key, count: missing.count)
        }
      }
      if case .failure = opened { partialOpened = false }
    }
    // Kept: the partial file may be a copy to resume once the source is back.
    if case .failure = sourceOpened { sourceMissing = true }
    if sourceMissing {
      throw QuantizeError.sourceMissing((path as NSString).lastPathComponent)
    }
    guard partialOpened else {
      throw QuantizeError.writeFailed("", "couldn't open \((partial as NSString).lastPathComponent)")
    }
    if let unreadable {
      removeStore(partial)
      throw QuantizeError.unreadable(unreadable)
    }
    // A rollback journal left beside it would belong to the partial name; renaming without it
    // would lose its rollback.
    guard !fileManager.fileExists(atPath: partial + "-journal") else {
      throw QuantizeError.writeFailed("", "the copy's journal is still open")
    }
    try moveStore(from: partial, to: output)
  }

  /// The codec `quantize` writes an Ideogram 4 tensor with (see `quantize`'s `ideogram4`); empty
  /// keeps it FP16.
  static func ideogram4Codec(key: String, shape: TensorShape, format: EightBit) -> DynamicGraph.Store.Codec {
    let keepsFP16 = ["input_proj", "ref_latent_proj", "final_linear", "indicator_embedding", "t_embedding_mlp_", "llm_cond_norm"]
      .contains { key.contains($0) }
    if keepsFP16 { return [] }
    guard shape.filter({ $0 > 1 }).count > 1 else { return .ezm7 }
    return key.contains("ada_ln") ? [.q8p, .ezm7] : format.matrixCodec
  }

  /// Where `quantize` writes a copy until it's whole: not a checkpoint name, so neither the
  /// engine nor the Models screen ever takes it for a model.
  static func partialPath(for output: String) -> String {
    output + ".partial"
  }

  /// The files a store can have beside it: the SQLite files (s4nnc's stores use the rollback
  /// journal) and the engine's external tensor data (`TensorData.externalStore`).
  private static let storeSidecars = ["-journal", "-wal", "-shm", "-tensordata"]

  /// Renames a store with any sidecar files it has.
  static func moveStore(from source: String, to destination: String) throws {
    let fileManager = FileManager.default
    do {
      for suffix in storeSidecars where fileManager.fileExists(atPath: source + suffix) {
        try? fileManager.removeItem(atPath: destination + suffix)
        try fileManager.moveItem(atPath: source + suffix, toPath: destination + suffix)
      }
      try fileManager.moveItem(atPath: source, toPath: destination)
    } catch {
      throw QuantizeError.renameFailed((destination as NSString).lastPathComponent, error.localizedDescription)
    }
  }

  static func removeStore(_ path: String) {
    for suffix in [""] + storeSidecars { try? FileManager.default.removeItem(atPath: path + suffix) }
  }

  enum QuantizeError: LocalizedError, Equatable {
    case unreadable(String)
    case sourceMissing(String)
    case writeFailed(String, String)
    case incomplete(String, count: Int)
    case outputExists(String)
    case renameFailed(String, String)

    var errorDescription: String? {
      switch self {
      case .unreadable(let key): "The model's \(key) couldn't be read, so its file may be damaged."
      case .sourceMissing(let name): "\(name) couldn't be read. Check that its drive is connected and try again."
      case .writeFailed(_, let reason): "Writing it failed (\(reason)). Check there's room on the drive and try again: it picks up where it stopped."
      case .incomplete(let key, let count): "\(count) of the model's tensors, \(key) among them, didn't get written."
      case .outputExists(let name): "\(name) is already there. Move it to the Trash and try again."
      case .renameFailed(let name, let reason): "Couldn't name the finished copy \(name): \(reason)"
      }
    }
  }

  /// Source tensor → store names. `fusedQKV`: the image blocks pack q, k and v in one
  /// `proj.qkv` (as some exports do) instead of the separate `proj.q/k/v` the engine maps.
  static func mapping(layers: Int, fusedQKV: Bool) -> [String: ModelWeightElement] {
    let k = 128
    let heads = 3_072 / k
    func name(_ name: String, _ index: Int = 0, bias: Bool = false) -> String {
      "t-\(name)-\(index)-\(bias ? 1 : 0)"
    }
    func norm(_ name: String) -> ModelWeightElement {
      // The q / k norms are reordered like the q / k rows, for the interleaved rotary embedding.
      ModelWeightElement([name], interleavedIndices: [0], numberOfHeads: 1, headDimension: k)
    }
    var mapping = [String: ModelWeightElement]()
    for i in 0..<layers {
      let prefix = "layers.\(i)"
      mapping["\(prefix).norm1.weight"] = [name("x_norm1", i)]
      mapping["\(prefix).norm2.weight"] = [name("x_norm2", i)]
      mapping["\(prefix).q_norm.weight"] = norm(name("x_norm_q", i))
      mapping["\(prefix).k_norm.weight"] = norm(name("x_norm_k", i))
      if fusedQKV {
        mapping["\(prefix).proj.qkv.weight"] = ModelWeightElement(
          [name("x_q", i), name("x_k", i), name("x_v", i)], interleavedIndices: [0, 1],
          numberOfHeads: heads, headDimension: k)
      } else {
        mapping["\(prefix).proj.q.weight"] = ModelWeightElement(
          [name("x_q", i)], interleavedIndices: [0], numberOfHeads: heads, headDimension: k)
        mapping["\(prefix).proj.k.weight"] = ModelWeightElement(
          [name("x_k", i)], interleavedIndices: [0], numberOfHeads: heads, headDimension: k)
        mapping["\(prefix).proj.v.weight"] = [name("x_v", i)]
      }
      mapping["\(prefix).proj.o.weight"] = [name("x_o", i)]
      // The packed projection is the hidden (up) half followed by the gate half.
      mapping["\(prefix).proj.ffn_up_gate.weight"] = [
        name("ffn_up_proj", i), name("ffn_gate_proj", i),
      ]
      mapping["\(prefix).proj.ffn_down.weight"] = [name("ffn_down_proj", i)]
    }
    for i in 0..<2 {
      let prefix = "text_embedder.blocks.\(i)"
      mapping["\(prefix).norm1.weight"] = [name("context_norm1", i)]
      mapping["\(prefix).norm2.weight"] = [name("context_norm2", i)]
      mapping["\(prefix).q_norm.weight"] = norm(name("context_norm_q", i))
      mapping["\(prefix).k_norm.weight"] = norm(name("context_norm_k", i))
      for bias in [false, true] {
        let suffix = bias ? "bias" : "weight"
        mapping["\(prefix).qkv.\(suffix)"] = ModelWeightElement(
          [
            name("context_q", i, bias: bias), name("context_k", i, bias: bias),
            name("context_v", i, bias: bias),
          ], interleavedIndices: [0, 1], numberOfHeads: heads, headDimension: k)
        mapping["\(prefix).proj.\(suffix)"] = [name("context_o", i, bias: bias)]
        mapping["\(prefix).ffn_gate.\(suffix)"] = [name("context_ffn_gate_proj", i, bias: bias)]
        mapping["\(prefix).ffn_up.\(suffix)"] = [name("context_ffn_up_proj", i, bias: bias)]
        mapping["\(prefix).ffn_down.\(suffix)"] = [name("context_ffn_down_proj", i, bias: bias)]
      }
    }
    for bias in [false, true] {
      let suffix = bias ? "bias" : "weight"
      mapping["video_embedder.\(suffix)"] = [name("x_embedder", bias: bias)]
      mapping["text_embedder.proj.\(suffix)"] = [name("context_embedder", bias: bias)]
      mapping["time_embedding.0.\(suffix)"] = [name("time_embedder_0", bias: bias)]
      mapping["time_embedding.2.\(suffix)"] = [name("time_embedder_2", bias: bias)]
      mapping["shared_block_modulation.\(suffix)"] = ModelWeightElement(
        (0..<6).map { name("x_ada_ln_\($0)", bias: bias) })
      // Shift, then scale.
      mapping["video_head_modulation.\(suffix)"] = [
        name("ada_ln_1", bias: bias), name("ada_ln_0", bias: bias),
      ]
    }
    mapping["final_norm_video.weight"] = [name("final_norm")]
    mapping["final_linear_video.weight"] = [name("final_linear")]
    return mapping
  }

  /// The base model's specification with this import's file and name.
  static func specification(file: String, name: String) -> ModelZoo.Specification? {
    guard var specification = ModelZoo.specificationForModel(baseModel) else { return nil }
    specification.file = file
    specification.name = name
    specification.note = nil
    specification.huggingFaceLink = nil
    return specification
  }
}

/// Reads a safetensors file's JSON header: an 8-byte little-endian length, then that many bytes of
/// JSON (tensor names to dtype, shape and data offsets, plus an optional `__metadata__` of strings).
nonisolated enum SafetensorsHeader {
  /// The header of the file at `url`, or nil when it isn't a safetensors file.
  static func read(_ url: URL) throws -> [String: Any]? {
    let input = try FileHandle(forReadingFrom: url)
    defer { try? input.close() }
    return try read(from: input)
  }

  /// Reads the header from the start of `input`, leaving it at the first byte of tensor data.
  static func read(from input: FileHandle) throws -> [String: Any]? {
    guard let lengthData = try input.read(upToCount: 8), lengthData.count == 8 else { return nil }
    let length = lengthData.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }
    // Checked as UInt64 first: any file can be named .safetensors, and its first 8 bytes can be
    // anything, which Int() would trap on. The header can't be longer than the rest of the file.
    let end: UInt64 = (try? input.seekToEnd()) ?? 0
    let rest: UInt64 = end > 8 ? end - 8 : 0
    guard length > 0, length < 100_000_000, length <= rest else { return nil }
    try input.seek(toOffset: 8)
    let headerLength = Int(length)
    guard
      let headerData = try input.read(upToCount: headerLength), headerData.count == headerLength
    else { return nil }
    return (try? JSONSerialization.jsonObject(with: headerData)) as? [String: Any]
  }
}

/// Rewrites a LoRA from the MOSS Image Edit trainer (github.com/Chenkin-x/Moss-Image-Edit, header
/// format "moss-edit-lora") into names LoRAImporter reads. Its tensors are `<module>.lora_A` and
/// `<module>.lora_B` with no `.weight`, so the importer matched none of them; the module names
/// (`layers.N.proj.q`, `proj.ffn_up_gate`, …) already match the engine's MOSS mapper. Each
/// module's alpha, kept in the header's adapter config, is added as a `<module>.alpha` tensor.
///
/// These LoRAs edit: they read the canvas as a reference image, which the engine's MOSS graph takes
/// when the LoRA has the Kontext modifier.
nonisolated enum MOSSEditLoRA {
  /// A converted copy of `url` in a new temporary folder, or nil when `url` isn't in this format.
  /// `isEdit` is whether the header says it's a MOSS edit LoRA. The caller removes the copy's
  /// folder.
  static func convertedCopy(of url: URL) throws -> (url: URL, isEdit: Bool)? {
    let input = try FileHandle(forReadingFrom: url)
    defer { try? input.close() }
    // Not a safetensors file means not this format; the import goes on as usual.
    guard let header = try SafetensorsHeader.read(from: input) else { return nil }
    let suffixes = [".lora_A", ".lora_B"]
    guard header.keys.contains(where: { key in suffixes.contains { key.hasSuffix($0) } }) else {
      return nil
    }
    var alphas: [String: Double] = [:]
    var isEdit = false
    if let metadata = header["__metadata__"] as? [String: String],
       let config = metadata["adapter_config"]?.data(using: .utf8),
       let object = try? JSONSerialization.jsonObject(with: config) as? [String: Any],
       let modules = object["modules"] as? [String: [String: Any]]
    {
      isEdit = object["format"] as? String == "moss-edit-lora"
      for (module, info) in modules {
        if let alpha = (info["alpha"] as? NSNumber)?.doubleValue { alphas[module] = alpha }
      }
    }
    var renamed: [String: Any] = [:]
    var dataLength = 0
    for (key, value) in header {
      if key == "__metadata__" {
        renamed[key] = value
        continue
      }
      if let end = (value as? [String: Any])?["data_offsets"] as? [NSNumber], end.count == 2 {
        dataLength = max(dataLength, end[1].intValue)
      }
      renamed[suffixes.contains { key.hasSuffix($0) } ? key + ".weight" : key] = value
    }
    // Alphas go after the original tensor data as FP32 scalars.
    var alphaData = Data()
    for (module, alpha) in alphas.sorted(by: { $0.key < $1.key })
      where header[module + ".lora_A"] != nil && header[module + ".alpha"] == nil
    {
      let start = dataLength + alphaData.count
      withUnsafeBytes(of: Float(alpha).bitPattern.littleEndian) { alphaData.append(contentsOf: $0) }
      renamed[module + ".alpha"] = [
        "dtype": "F32", "shape": [Int](), "data_offsets": [start, start + 4],
      ]
    }
    var newHeader = try JSONSerialization.data(withJSONObject: renamed, options: [.sortedKeys])
    // Pads the header to 8 bytes so the tensor data stays aligned.
    newHeader.append(contentsOf: [UInt8](repeating: 0x20, count: (8 - newHeader.count % 8) % 8))

    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("AtelierLoRA-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let output = folder.appendingPathComponent(url.lastPathComponent)
    do {
      FileManager.default.createFile(atPath: output.path, contents: nil)
      let handle = try FileHandle(forWritingTo: output)
      defer { try? handle.close() }
      try handle.write(contentsOf: withUnsafeBytes(of: UInt64(newHeader.count).littleEndian) { Data($0) })
      try handle.write(contentsOf: newHeader)
      var remaining = dataLength
      while remaining > 0 {
        guard let chunk = try input.read(upToCount: min(remaining, 64 << 20)), !chunk.isEmpty else {
          throw CocoaError(.fileReadCorruptFile)
        }
        try handle.write(contentsOf: chunk)
        remaining -= chunk.count
      }
      try handle.write(contentsOf: alphaData)
    } catch {
      try? FileManager.default.removeItem(at: folder)
      throw error
    }
    return (output, isEdit)
  }
}
