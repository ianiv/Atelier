@preconcurrency import Diffusion
import Foundation
@preconcurrency import NNC

/// Kandinsky ImageSR's 8-bit copy, open for reading while the DiT loads. The blocks' matrices are
/// read with `.jit`, so they stay 8-bit and are multiplied that way (as the engine reads its
/// `_i8x.ckpt` models, and `ReCaVSRQuantizedSource`); everything else decodes to float. Names are
/// the published checkpoint's.
nonisolated struct KandinskyImageSRQuantizedSource: KandinskyWeightSource {
  enum Failure: LocalizedError {
    case missing(String)

    var errorDescription: String? {
      switch self {
      case .missing(let name): "Kandinsky ImageSR's 8-bit copy has no \(name). Make the copy again."
      }
    }
  }

  let store: DynamicGraph.Store

  func tensor(_ name: String) throws -> Tensor<Float> {
    try autoreleasepool {
      guard let tensor = store.read(name, kind: .CPU, codec: [.ezm7, .i8x]) else { throw Failure.missing(name) }
      return Tensor<Float>(from: tensor)
    }
  }

  /// Every slot by its parameter's name in the compiled model (what the store's reader is asked
  /// for, as `__[name]`), read under the checkpoint's name.
  func load(_ model: Model, slots: [KandinskyDiT.Slot]) throws {
    var names: [String: String] = [:]
    for slot in slots { names[slot.parameter.name] = slot.name }
    try autoreleasepool {
      try store.read("", model: model, strict: true, codec: [.jit, .i8x, .ezm7]) { key, _, _, _ in
        var key = Substring(key)
        if let open = key.firstIndex(of: "["), key.hasSuffix("]") {
          key = key[key.index(after: open)..<key.index(before: key.endIndex)]
        }
        guard let name = names[String(key)] else { return .fail }
        return .continue(name)
      }
    }
  }
}

/// Kandinsky's INT8 ConvRot release (`KandinskyImageSRFiles.convRotFile`) as the 8-bit copy's
/// source. Its block matrices are ComfyUI's ConvRot int8 (`int8_tensorwise` with `convrot`, group
/// 256: each row rotated by the regular H256 per 256-value block, then row-wise int8 with an F32
/// scale per row, comfy-kitchen int8_utils.py); everything else is the published tensors, bit for
/// bit. `tensor(_:)` gives a matrix back un-rotated in float32 (`SafeTensorsReader.weight`), and
/// the copy's `.i8x(.hadamard256)` rotates it by the same H256 (ccv's
/// `_ccv_nnc_8i_rowwise_hadamard_256`: the same H4 ⊗ H4 ⊗ H4 ⊗ H4 / 16) before its row-wise int8, so
/// the copy's int8 values are the file's and only the scales round to half precision.
///
/// The file is checked before anything is written: its header's transformer config is the bundle
/// Atelier's constants describe (`KandinskyImageSRConfig`), and its 8-bit tensors are exactly the
/// 50 blocks' six matrices at their shapes, each with an F32 `[rows, 1]` scale and that format.
nonisolated struct KandinskyImageSRConvRotSource {
  enum Failure: LocalizedError, Equatable {
    case notConvRot(String)

    var errorDescription: String? {
      switch self {
      case .notConvRot(let what): "This isn't Kandinsky ImageSR 2.0's INT8 ConvRot file: \(what)."
      }
    }
  }

  let reader: SafeTensorsReader
  /// The tensors the copy holds, in file order: everything but the scales and formats.
  let names: [String]

  init(_ url: URL) throws {
    let reader: SafeTensorsReader
    do {
      reader = try SafeTensorsReader(url: url)
    } catch {
      throw Failure.notConvRot("it isn't a safetensors file")
    }
    try Self.verify(reader)
    self.reader = reader
    names = reader.entries.filter { !Self.isSidecar($0.key) }.sorted { $0.value.range.lowerBound < $1.value.range.lowerBound }
      .map(\.key)
  }

  /// Where the header keeps the transformer's config.
  static let configKey = "kandinsky-imagesr.transformer_config"

  static func isSidecar(_ name: String) -> Bool {
    name.hasSuffix(".weight_scale") || name.hasSuffix(".comfy_quant")
  }

  /// The 300 block matrices and their shapes, from the config's constants.
  static var matrices: [String: [Int]] {
    let d = KandinskyImageSRConfig.hidden, ff = KandinskyImageSRConfig.feedForward
    let names = KandinskyDiT.Names.imageSR
    var shapes: [String: [Int]] = [:]
    for block in 0..<KandinskyImageSRConfig.layers {
      for (module, shape) in [
        (names.query, [d, d]), (names.key, [d, d]), (names.value, [d, d]), (names.out, [d, d]),
        (names.feedForwardIn, [ff, d]), (names.feedForwardOut, [d, ff]),
      ] {
        shapes["visual_transformer_blocks.\(block).\(module).weight"] = shape
      }
    }
    return shapes
  }

  /// Throws unless `reader` is the release this is for (see the type's comment).
  static func verify(_ reader: SafeTensorsReader) throws {
    func fail(_ what: String) -> Failure { .notConvRot(what) }
    guard let text = reader.metadata[configKey],
          let config = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
    else { throw fail("its header has no transformer config") }
    let integers: [(String, Int)] = [
      ("model_dim", KandinskyImageSRConfig.hidden), ("num_visual_blocks", KandinskyImageSRConfig.layers),
      ("ff_dim", KandinskyImageSRConfig.feedForward), ("time_dim", KandinskyImageSRConfig.timeDimension),
      ("in_visual_dim", KandinskyImageSRConfig.latentChannels), ("out_visual_dim", KandinskyImageSRConfig.latentChannels),
      ("baked_latent_size", KandinskyImageSRConfig.latentSize),
    ]
    for (key, value) in integers where (config[key] as? Int) != value {
      throw fail("its \(key) differs")
    }
    guard (config["axes_dims"] as? [Int]) == KandinskyImageSRConfig.ropeAxes,
          (config["patch_size"] as? [Int]) == [1, KandinskyImageSRConfig.patch, KandinskyImageSRConfig.patch],
          (config["baked_visual_modulation"] as? Bool) == true, (config["visual_cond"] as? Bool) == false
    else { throw fail("its network differs") }
    let timesteps = (config["baked_timesteps"] as? [NSNumber])?.map(\.doubleValue) ?? []
    guard timesteps.count == KandinskyImageSRConfig.timesteps.count,
          zip(timesteps, KandinskyImageSRConfig.timesteps).allSatisfy({ abs($0 - $1) <= 1e-9 })
    else { throw fail("its baked timesteps differ") }

    let matrices = matrices
    let int8 = Set(reader.entries.filter { $0.value.dtype == "I8" }.keys)
    guard int8 == Set(matrices.keys) else { throw fail("its 8-bit tensors aren't the 300 block matrices") }
    for (name, shape) in matrices {
      let module = String(name.dropLast(".weight".count))
      guard let entry = reader.entries[name], entry.shape == shape, shape[1] % 256 == 0 else {
        throw fail("\(name) has the wrong shape")
      }
      guard let scale = reader.entries[module + ".weight_scale"], scale.dtype == "F32", scale.shape == [shape[0], 1]
      else { throw fail("\(name) has no float32 scale per row") }
      guard let quant = reader.entries[module + ".comfy_quant"], quant.dtype == "U8",
            let object = (try? JSONSerialization.jsonObject(with: reader.bytes(quant))) as? [String: Any],
            object.count == 3, object["format"] as? String == "int8_tensorwise", object["convrot"] as? Bool == true,
            (object["convrot_groupsize"] as? NSNumber)?.intValue == 256
      else { throw fail("\(name) isn't ConvRot int8 in groups of 256") }
    }
    for (name, entry) in reader.entries where !isSidecar(name) && matrices[name] == nil {
      guard entry.dtype == "BF16" || entry.dtype == "F32" else { throw fail("\(name) is \(entry.dtype)") }
    }
  }

  /// The tensor in float32: a matrix dequantized and un-rotated, anything else as stored.
  func tensor(_ name: String) throws -> Tensor<Float> {
    try autoreleasepool { try reader.weight(name) }
  }
}

/// Writes Kandinsky ImageSR's 8-bit copy of the DiT, as `ReCaVSRQuantizer` writes ReCaVSR's: one
/// tensor at a time from a source (`KandinskyImageSRFiles.CopySource`: the published safetensors
/// or the INT8 ConvRot file) into an s4nnc store under the checkpoint's names. The blocks' six
/// matrices row-wise 8-bit of the rows rotated by H256 ("8-bit SH", `[.i8x(.hadamard256), .ezm7]`,
/// from Atelier's ccv and s4nnc forks, as `MOSSImporter`'s 8-bit SH), which spreads each row's
/// outliers before rounding: 41.3 dB from the published weights where plain row-wise int8 ("8-bit
/// S", what copies made before were) gave 39.3, and from the ConvRot file the same int8 values it
/// holds. Copies of either kind load the same way (`KandinskyImageSRQuantizedSource`: the codec
/// is in each row). What the DiT runs in float32 stays float32 (the baked modulation, bias and
/// time tables, the head's modulation, the q/k RMSNorm weights, the patch embedding and the output
/// projection, which together are under 0.2 GB); the matrices' biases half precision, compressed
/// (ezm7). It writes to a `.part` file and keeps what an interrupted copy wrote, so it resumes;
/// the finished file is renamed into place.
nonisolated enum KandinskyImageSRQuantizer {
  enum Failure: LocalizedError {
    case incomplete(String)

    var errorDescription: String? {
      switch self {
      case .incomplete(let name): "The 8-bit copy came out without \(name). Make it again."
      }
    }
  }

  /// Where the .part records the size of the source it's copying, and the copy's format.
  static let sourceKey = "__kandinsky_imagesr_source_bytes__"

  /// The copy's format, recorded in the .part with the source's size: 2 is 8-bit SH. A .part an
  /// older build started (8-bit S, its marker the size alone) starts over rather than resuming
  /// into a copy with both kinds of matrices.
  static let format: Int32 = 2

  /// What the .part records for a source of `sourceBytes`.
  static func marker(sourceBytes: Int64) -> Tensor<Int32> {
    Tensor<Int32>([Int32(sourceBytes >> 31), Int32(sourceBytes & 0x7fff_ffff), format], .CPU, .C(3))
  }

  /// The copy's size, as written from the pinned revision: 50 blocks of 78.6 M 8-bit weights with
  /// their row scales, plus the float32 tables.
  static let expectedBytes: Int64 = 4_049_862_656

  /// How the block matrices are stored: 8-bit SH.
  static let eightBitCodec: DynamicGraph.Store.Codec = [.i8x(.hadamard256), .ezm7]

  /// Whether `name` is a block matrix the copy stores 8-bit (`KandinskyDiT.Names.matrices`).
  static func isEightBit(_ name: String) -> Bool {
    guard name.hasPrefix("visual_transformer_blocks."), name.hasSuffix(".weight") else { return false }
    return KandinskyDiT.Names.imageSR.matrices.contains { name.hasSuffix(".\($0).weight") }
  }

  /// Whether the DiT reads `name` in float32: the baked tables, the head's modulation, the q/k
  /// norms, and the patch embedding and output projection (`KandinskyImageSRTransformer`'s float
  /// slots).
  static func isFloat32(_ name: String) -> Bool {
    name.hasSuffix("_table") || name.hasPrefix("out_layer.modulation.") || name.hasSuffix("_norm.weight")
      || name.hasPrefix("visual_embeddings.") || name.hasPrefix("out_layer.out_layer.")
  }

  /// Writes `name`'s `tensor` (float32, from the source) into `out` as the copy stores it.
  static func write(_ name: String, tensor: Tensor<Float>, into out: DynamicGraph.Store) throws {
    if isFloat32(name) {
      try out.write(name, tensor: tensor, strict: true)
      return
    }
    let half = Tensor<Float16>(from: tensor)
    if isEightBit(name) {
      try out.write(name, tensor: half, strict: true, codec: eightBitCodec)
    } else if half.shape.filter({ $0 > 1 }).count > 1 {
      try out.write(name, tensor: half, strict: true)
    } else {
      try out.write(name, tensor: half, strict: true, codec: .ezm7)
    }
  }

  /// The tensors `source` holds, and a reader for each in float32. The ConvRot file is checked
  /// first (`KandinskyImageSRConvRotSource.verify`).
  static func open(_ source: KandinskyImageSRFiles.CopySource) throws -> (names: [String], tensor: (String) throws -> Tensor<Float>) {
    switch source {
    case .published(let url):
      let checkpoint = try ReCaVSRCheckpoint(url, label: "Kandinsky ImageSR")
      return (checkpoint.names, checkpoint.tensor)
    case .convRot(let url):
      let file = try KandinskyImageSRConvRotSource(url)
      return (file.names, file.tensor)
    }
  }

  /// How `name` is stored in `store`, for checks: its row-wise int8 values as the GEMM reads them
  /// (a `.jit` read keeps the payload: the int8 values, then a scale per row) and whether the
  /// rows were rotated by H256 first (8-bit SH); nil when it isn't row-wise int8.
  static func storedInt8(_ name: String, in store: DynamicGraph.Store) -> (values: [Int8], rotated: Bool)? {
    guard let tensor = store.read(name, kind: .CPU, codec: [.jit, .i8x, .ezm7]) else { return nil }
    let info = tensor.cTensor.pointee.info
    // CCV_QX | CCV_NNC_QX_8I_ROWWISE (`EightBitSHRepair`'s values).
    guard Int64(info.datatype) & 0xF_FF00 == EightBitSHRepair.qxType | EightBitSHRepair.rowwiseSubtype else { return nil }
    let count = tensor.shape.reduce(1, *)
    let values = [Int8](UnsafeBufferPointer(
      start: UnsafeRawPointer(tensor.cTensor.pointee.data.u8).assumingMemoryBound(to: Int8.self), count: count))
    return (values, Int64(info.reserved) == EightBitSHRepair.hadamard256Reserved)
  }

  /// The first of `names` that isn't in the store at `path`; nil when they all are.
  static func firstMissing(_ names: [String], in path: String) throws -> String? {
    var missing: String?
    try DynamicGraph().openStore(path, flags: .readOnly) { store in
      let keys = Set(store.keys)
      missing = names.first { !keys.contains($0) }
    }.get()
    return missing
  }

  /// Writes the copy of `source` to `destination` (the 8-bit copy's path: `files.eightBitTransformer`
  /// in the app, a temporary folder's in checks), calling `progress` with the fraction done.
  /// Returns false when `shouldContinue` stopped it (what's written is kept for next time).
  /// `shouldContinue` is asked before each tensor. The source is only read.
  static func quantize(
    from source: KandinskyImageSRFiles.CopySource, into destination: URL, progress: (Double) -> Void,
    shouldContinue: () -> Bool
  ) throws -> Bool {
    let (names, read) = try open(source)
    let part = destination.path + ".part"
    let graph = DynamicGraph()
    // The source's size and the format are recorded in the .part, so a copy started from other
    // weights (the other source, a replaced or partly downloaded file) or by an older build starts
    // over instead of resuming.
    let sourceBytes = ((try? FileManager.default.attributesOfItem(
      atPath: source.url.resolvingSymlinksInPath().path)[.size] as? Int64) ?? nil) ?? 0
    let marker = Self.marker(sourceBytes: sourceBytes)
    if FileManager.default.fileExists(atPath: part) {
      var matches = false
      graph.openStore(part, flags: .readOnly) { store in
        if let recorded = store.read(sourceKey, kind: .CPU) {
          let values = Tensor<Int32>(recorded)
          matches = values.shape == [3] && (0..<3).allSatisfy { values[$0] == marker[$0] }
        }
      }
      if !matches {
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: part + suffix) }
      }
    }
    var failure: Error?
    var finished = true
    // Strict writes: a write that fails (a full disk) stops the copy instead of leaving a hole.
    try graph.openStore(part) { out in
      if out.read(sourceKey, kind: .CPU) == nil {
        do {
          try out.write(sourceKey, tensor: marker, strict: true)
        } catch {
          failure = error
          return
        }
      }
      let written = Set(out.keys)
      for (index, name) in names.enumerated() {
        guard shouldContinue() else {
          finished = false
          return
        }
        defer { progress(Double(index + 1) / Double(names.count)) }
        guard !written.contains(name) else { continue }
        do {
          try autoreleasepool { try write(name, tensor: read(name), into: out) }
        } catch {
          failure = error
          return
        }
      }
    }.get()
    if let failure { throw failure }
    guard finished else { return false }
    // Only a copy with every tensor goes into place: anything less would count as installed.
    if let missing = try firstMissing(names, in: part) { throw Failure.incomplete(missing) }
    try? FileManager.default.removeItem(at: destination)
    try FileManager.default.moveItem(atPath: part, toPath: destination.path)
    return true
  }
}
