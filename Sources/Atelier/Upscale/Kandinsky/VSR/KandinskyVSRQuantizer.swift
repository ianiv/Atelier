@preconcurrency import Diffusion
import Foundation
@preconcurrency import NNC

/// Kandinsky VSR's 8-bit copy, open for reading while a pass loads its networks. The DiT's block
/// matrices are read with `.jit`, so they stay 8-bit and are multiplied that way (as
/// `KandinskyImageSRQuantizedSource`); everything else decodes to float. Names are the published
/// checkpoints' (the three never share one).
nonisolated struct KandinskyVSRQuantizedSource: KandinskyWeightSource {
  enum Failure: LocalizedError {
    case missing(String)

    var errorDescription: String? {
      switch self {
      case .missing(let name): "Kandinsky VSR's 8-bit copy has no \(name). Make the copy again."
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

  /// Every slot by its parameter's name in the compiled model, read under the checkpoint's name.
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

/// Writes Kandinsky VSR's 8-bit copy, as `KandinskyImageSRQuantizer` writes ImageSR's: one tensor at
/// a time from the published checkpoints into one s4nnc store under their names, so 8-bit runs read
/// only it and the configs (the published 17.5 GB can then go).
///
/// - The DiT: its blocks' six matrices 8-bit SH (row-wise int8 of the rows rotated by H256,
///   `[.i8x(.hadamard256), .ezm7]`; every input width, 1792 and 7168, is a multiple of 256); what it
///   runs in float32 stays float32 (the modulation and time MLPs, `pooled_bias`, the q/k norms, the
///   embedding and the head); the matrices' biases half precision, compressed (ezm7).
/// - The latent upscaler: half precision (its BF16 weights fit), only what the two scales run: ×2's
///   `mid_input_proj` and `x2_branch`, ×4's `_models.1` without its training-only
///   `mid_output_head`. `_models.0`'s copy of the ×4 trunk (bit-identical to `_models.1`'s) and the
///   heads are left out, 1.45 GB.
/// - The KVAE: half precision (from F32); both run their convolutions in half precision anyway, and
///   the decoder's float32 fallback reads these too.
///
/// The convolutions stay 16-bit. ccv's convolutions do take row-wise int8 weights (decoded to half
/// precision before each call, `ccv_nnc_conv_mps.m`), but a row is the weight's last axis, and in
/// OIHW that's the kernel's width (3): int8 with a scale for every 3 values is no smaller than
/// half precision. The upscaler and the KVAE are under a fifth of a tile's time anyway.
///
/// It writes to a `.part` file recording the sources' size and the format, keeps what an interrupted
/// copy wrote (so it resumes) and starts over when the marker doesn't match; every tensor is checked
/// to be there before the finished file is renamed into place.
nonisolated enum KandinskyVSRQuantizer {
  enum Failure: LocalizedError {
    case incomplete(String), outOfRange(String), sharedName(String)

    var errorDescription: String? {
      switch self {
      case .sharedName(let name): "Two of Kandinsky VSR's networks have a tensor named \(name); the copy keeps one name each."
      case .incomplete(let name): "The 8-bit copy came out without \(name). Make it again."
      case .outOfRange(let name): "Kandinsky VSR's \(name) doesn't fit half precision."
      }
    }
  }

  /// Where the .part records the size of the sources and the copy's format.
  static let sourceKey = "__kandinsky_vsr_source_bytes__"

  /// The copy's format, recorded in the .part with the sources' size: 1, the DiT 8-bit SH.
  static let format: Int32 = 1

  /// What the .part records for sources of `sourceBytes`.
  static func marker(sourceBytes: Int64) -> Tensor<Int32> {
    Tensor<Int32>([Int32(sourceBytes >> 31), Int32(sourceBytes & 0x7fff_ffff), format], .CPU, .C(3))
  }

  /// The copy's size, as written from the pinned revision (for the button).
  static let expectedBytes: Int64 = 9_871_462_400

  /// How the DiT's block matrices are stored: 8-bit SH.
  static let eightBitCodec: DynamicGraph.Store.Codec = [.i8x(.hadamard256), .ezm7]

  /// The DiT's block matrices' module names (`KandinskyVSRTransformer.names`).
  static let matrices = KandinskyVSRTransformer.names.matrices

  /// Whether `name` is a DiT block matrix the copy stores 8-bit.
  static func isEightBit(_ name: String) -> Bool {
    guard name.hasPrefix("visual_transformer_blocks."), name.hasSuffix(".weight") else { return false }
    return matrices.contains { name.hasSuffix(".\($0).weight") }
  }

  /// Whether the DiT reads `name` in float32 (`KandinskyVSRTransformer`'s float slots and the
  /// tables it computes the modulation from on the CPU).
  static func isFloat32(_ name: String) -> Bool {
    name.hasPrefix("time_embeddings.") || name == "pooled_bias" || name.contains(".visual_modulation.")
      || name.hasSuffix("_norm.weight") || name.hasPrefix("visual_embeddings.") || name.hasPrefix("out_layer.")
  }

  /// Whether the latent upscaler runs `name` (see the type's comment).
  static func isUsedUpscalerTensor(_ name: String) -> Bool {
    if name.hasPrefix("_models.1.") { return !name.hasPrefix("_models.1.mid_output_head.") }
    return name.hasPrefix("_models.0.mid_input_proj.") || name.hasPrefix("_models.0.x2_branch.")
  }

  /// The tensors the copy holds from each published file in `root`, in order (DiT, upscaler, KVAE),
  /// with a reader for each in float32. The copy keeps them under their own names in one store, so
  /// a name two of them share stops it (`sharedName`) rather than one silently standing for both.
  static func open(_ root: URL) throws -> [(name: String, read: () throws -> Tensor<Float>)] {
    let files = KandinskyVSRFiles(root: root, weights: .full)
    var entries: [(name: String, read: () throws -> Tensor<Float>)] = []
    let all: (String) -> Bool = { _ in true }
    let networks: [(URL, String, (String) -> Bool)] = [
      (files.transformer, "Kandinsky VSR", all),
      (files.latentUpscaler, "Kandinsky VSR latent upscaler", { isUsedUpscalerTensor($0) }),
      (files.vae, "Kandinsky VSR KVAE", all),
    ]
    for (url, label, keep) in networks {
      let checkpoint = try ReCaVSRCheckpoint(url, label: label)
      entries += checkpoint.names.filter(keep).map { name in (name, { try checkpoint.tensor(name) }) }
    }
    var seen = Set<String>()
    for entry in entries where !seen.insert(entry.name).inserted { throw Failure.sharedName(entry.name) }
    return entries
  }

  /// Writes `name`'s `tensor` (float32, from the source) into `out` as the copy stores it.
  static func write(_ name: String, tensor: Tensor<Float>, into out: DynamicGraph.Store) throws {
    if isFloat32(name) {
      try out.write(name, tensor: tensor, strict: true)
      return
    }
    let half = Tensor<Float16>(from: tensor)
    let fits = half.withUnsafeBytes { raw in raw.bindMemory(to: Float16.self).allSatisfy(\.isFinite) }
    guard fits else { throw Failure.outOfRange(name) }
    if isEightBit(name) {
      try out.write(name, tensor: half, strict: true, codec: eightBitCodec)
    } else if half.shape.filter({ $0 > 1 }).count > 1 {
      try out.write(name, tensor: half, strict: true)
    } else {
      try out.write(name, tensor: half, strict: true, codec: .ezm7)
    }
  }

  /// The published networks' size together, as the marker records it.
  static func sourceBytes(_ root: URL) -> Int64 {
    let files = KandinskyVSRFiles(root: root, weights: .full)
    return [files.transformer, files.latentUpscaler, files.vae].reduce(0) { sum, url in
      sum + (((try? FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path)[.size] as? Int64) ?? nil) ?? 0)
    }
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

  /// Writes the copy of the published networks in `root` (only read) to `destination`
  /// (`files.eightBit` in the app, a temporary folder's in checks), calling `progress` with the
  /// fraction done. Returns false when `shouldContinue` stopped it (what's written is kept for next
  /// time); it's asked before each tensor.
  static func quantize(
    from root: URL, into destination: URL, progress: (Double) -> Void, shouldContinue: () -> Bool
  ) throws -> Bool {
    let entries = try open(root)
    let part = destination.path + ".part"
    let graph = DynamicGraph()
    // Copies from other weights (a replaced or partly downloaded file) or another format start over.
    let marker = Self.marker(sourceBytes: sourceBytes(root))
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
      for (index, entry) in entries.enumerated() {
        guard shouldContinue() else {
          finished = false
          return
        }
        defer { progress(Double(index + 1) / Double(entries.count)) }
        guard !written.contains(entry.name) else { continue }
        do {
          try autoreleasepool { try write(entry.name, tensor: entry.read(), into: out) }
        } catch {
          failure = error
          return
        }
      }
    }.get()
    if let failure { throw failure }
    guard finished else { return false }
    // Only a copy with every tensor goes into place: anything less would count as installed.
    if let missing = try firstMissing(entries.map(\.name), in: part) { throw Failure.incomplete(missing) }
    try? FileManager.default.removeItem(at: destination)
    try FileManager.default.moveItem(atPath: part, toPath: destination.path)
    return true
  }
}
