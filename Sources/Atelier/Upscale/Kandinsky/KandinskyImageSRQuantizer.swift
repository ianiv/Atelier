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

/// Writes Kandinsky ImageSR's 8-bit copy of the DiT, as `ReCaVSRQuantizer` writes ReCaVSR's: one
/// tensor at a time from the published safetensors into an s4nnc store under the checkpoint's
/// names. The blocks' six matrices row-wise 8-bit ("8-bit S", `[.i8x, .ezm7]`, as the engine's
/// `_i8x.ckpt` files); what the DiT runs in float32 stays float32 (the baked modulation, bias and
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

  /// Where the .part records the size of the transformer it's copying.
  static let sourceKey = "__kandinsky_imagesr_source_bytes__"

  /// The copy's size, as written from the pinned revision: 50 blocks of 78.6 M 8-bit weights with
  /// their row scales, plus the float32 tables.
  static let expectedBytes: Int64 = 4_049_862_656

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

  /// Writes the copy of `files`' published transformer to `destination` (the 8-bit copy's path:
  /// `files.eightBitTransformer` in the app, a temporary folder's in checks), calling `progress`
  /// with the fraction done. Returns false when `shouldContinue` stopped it (what's written is kept
  /// for next time). `shouldContinue` is asked before each tensor.
  static func quantize(
    from files: KandinskyImageSRFiles, into destination: URL, progress: (Double) -> Void, shouldContinue: () -> Bool
  ) throws -> Bool {
    let source = try ReCaVSRCheckpoint(files.transformer, label: "Kandinsky ImageSR")
    let names = source.names
    let part = destination.path + ".part"
    let graph = DynamicGraph()
    // The source's size is recorded in the .part, so a copy started from other weights (a
    // replaced or partly downloaded transformer) starts over instead of resuming.
    let sourceBytes = ((try? FileManager.default.attributesOfItem(
      atPath: files.transformer.resolvingSymlinksInPath().path)[.size] as? Int64) ?? nil) ?? 0
    let marker = Tensor<Int32>([Int32(sourceBytes >> 31), Int32(sourceBytes & 0x7fff_ffff)], .CPU, .C(2))
    if FileManager.default.fileExists(atPath: part) {
      var matches = false
      graph.openStore(part, flags: .readOnly) { store in
        if let recorded = store.read(sourceKey, kind: .CPU) {
          let values = Tensor<Int32>(recorded)
          matches = values.shape == [2] && values[0] == marker[0] && values[1] == marker[1]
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
          try autoreleasepool {
            let tensor = try source.tensor(name)
            if isFloat32(name) {
              try out.write(name, tensor: tensor, strict: true)
              return
            }
            let half = Tensor<Float16>(from: tensor)
            if isEightBit(name) {
              try out.write(name, tensor: half, strict: true, codec: [.i8x, .ezm7])
            } else if half.shape.filter({ $0 > 1 }).count > 1 {
              try out.write(name, tensor: half, strict: true)
            } else {
              try out.write(name, tensor: half, strict: true, codec: .ezm7)
            }
          }
        } catch {
          failure = error
          return
        }
      }
    }.get()
    if let failure { throw failure }
    guard finished else { return false }
    // Only a copy with every tensor goes into place: anything less would count as installed.
    var missing: String?
    try graph.openStore(part, flags: .readOnly) { store in
      let keys = Set(store.keys)
      missing = names.first { !keys.contains($0) }
    }.get()
    if let missing { throw Failure.incomplete(missing) }
    try? FileManager.default.removeItem(at: destination)
    try FileManager.default.moveItem(atPath: part, toPath: destination.path)
    return true
  }
}
