@preconcurrency import Diffusion
import Foundation
@preconcurrency import ModelZoo
@preconcurrency import NNC
import SQLite3

/// Writes a new model file: a base model with LoRAs (LoRA, LoHa, LoKr), each at its own weight,
/// merged into its weights. The base and the LoRAs are only read.
///
/// The merge is the engine's own: every weight a LoRA adapts goes through
/// `LoRALoader.mergeLoRA` (SwiftDiffusion/Sources/LoRALoader.swift), which is what
/// `performance.merge_lora` runs at load (the UNet / DiT readers in UNetProtocol.swift and
/// UNetFixedEncoder.swift call it with each weight's own store key). `LoRAImporter` already wrote
/// every LoRA under the engine's key names for its family, so walking the base file's keys and
/// merging each is the same for every family. LoKr, which the engine only runs beside the base
/// layer, is formed by `LoRALoader.loKrDelta` (SwiftDiffusion/Sources/LoKr.swift) and added.
///
/// The output starts as a clone of the base's SQLite file: untouched weights stay bit for bit as
/// they were, whatever their codec. A base that keeps weights in `-tensordata` (JIT Weights
/// Loading's form) gets a new one, written whole: s4nnc opens a store's `-tensordata` for writing
/// truncated (`_Store.writeBytes`), so a merge can't add to a clone of the base's. Its untouched
/// weights are copied into it as their encoded payload, as the engine's
/// `TensorData.makeExternalData` moves them. Touched weights are written uncompressed in the
/// type the base row declares (FP16, BF16 or FP32), computed in FP32.
///
/// Only full-precision bases are merged into (`isFullPrecision`): rounding `dequant(W) + ΔW` back
/// onto a quantized base's grid, where `dequant(W)` already lies, would round most of each delta
/// away. A smaller merged model is the full-precision merge's 8-bit copy, made afterwards. Rows
/// in s4nnc's float codecs (`floatCodecs`) count as full precision: they decode to the float
/// type the row declares, and the merged row is written in that type.
nonisolated enum ModelMerge {
  enum LoRAKind: String, Codable, Sendable {
    case lora, loha, lokr

    var title: String {
      switch self {
      case .lora: "LoRA"
      case .loha: "LoHa"
      case .lokr: "LoKr"
      }
    }
  }

  /// What a merged model's file name ends with, after its name and `_`: the 8-bit copies of a
  /// model are named from an `_f16.ckpt` file (`ModelLibrary.eightBitFile`).
  static let fileSuffix = "f16.ckpt"

  /// One LoRA to merge.
  struct LoRAInput: Sendable, Hashable {
    /// The file's absolute path.
    var path: String
    var weight: Double
    /// From the LoRA's entry (`LoRAZoo.isLoHaForModel`): the engine reads a LoHa's factors only
    /// when it's flagged as one.
    var isLoHa: Bool

    var file: String { (path as NSString).lastPathComponent }
  }

  /// A weight of the base the merge rewrites.
  struct Row: Sendable, Equatable {
    var key: String
    var shape: [Int]
    /// The type the base row declares.
    var dataType: DataType
    /// Its payload's size in the base's SQLite file (16 bytes for a row in `-tensordata`).
    var storedBytes: Int64
    /// Its payload is in the base's `-tensordata`.
    var isExternal: Bool
    /// A LoKr feeds it (`LoRALoader.loKrDelta`).
    var hasLoKr: Bool

    /// What it's written as: the type the base row declares. ccv reads FP16 and FP32 into each
    /// other, nothing else (`ccv_nnc_tensor_read`), and the engine builds a model its
    /// specification marks BF16 (`isBf16`) with BF16 parameters, so a BF16 row stays BF16 and
    /// keeps the precision the engine runs it at.
    var outputDataType: DataType { dataType == .BFloat16 ? .BFloat16 : dataType == .Float32 ? .Float32 : .Float16 }

    var outputBytes: Int64 {
      Int64(shape.reduce(1, *)) * Int64(dataType == .Float32 ? 4 : 2)
    }

    /// What it adds to the merged file: in `-tensordata`, its payload at a chunk boundary.
    var writtenBytes: Int64 { isExternal ? ModelMerge.externalChunk(outputBytes) : outputBytes }
  }

  /// `bytes` rounded up to s4nnc's `-tensordata` alignment (`openStore`'s `chunkSize`, 16 KiB).
  static func externalChunk(_ bytes: Int64) -> Int64 {
    (bytes + 16383) / 16384 * 16384
  }

  /// What one LoRA does to the base.
  struct LoRAReport: Sendable, Equatable {
    var path: String
    var kind: LoRAKind
    /// Model weights it adapts, text encoders' left out.
    var layers: Int
    /// Of those, the ones the base has with a shape the LoRA fits.
    var fitting: Int
    /// Text-encoder weights it adapts, which aren't in a model file and aren't merged.
    var textEncoder: Int

    var fits: Bool { fitting > 0 }

    var caption: String {
      guard fits else {
        return textEncoder > 0 && layers == 0
          ? "Adapts only the text encoder, which isn't merged." : "Doesn't fit this model."
      }
      var parts = ["\(fitting) of \(layers) \(layers == 1 ? "layer fits" : "layers fit")"]
      if textEncoder > 0 {
        parts.append("\(textEncoder) text-encoder \(textEncoder == 1 ? "weight isn't" : "weights aren't") merged")
      }
      return parts.joined(separator: "; ")
    }
  }

  /// How the base stores the weights a merge changes.
  enum Precision: Sendable, Equatable {
    /// Uncompressed, of this type ("FP16", "BF16", "FP32").
    case full(String)
    /// Quantized or compressed, in this format ("8-bit SH", "8-bit S", …).
    case quantized(String)

    var isQuantized: Bool {
      if case .quantized = self { return true }
      return false
    }

    var title: String {
      switch self {
      case .full(let title), .quantized(let title): title
      }
    }
  }

  struct Preflight: Sendable, Equatable {
    var rows: [Row]
    var reports: [LoRAReport]
    var precision: Precision
    var baseKeyCount: Int
    /// The base's SQLite file, without its `-tensordata`.
    var baseFileBytes: Int64
    /// The base's `-tensordata` payloads of the weights the merge leaves alone, which go into the
    /// merged file's new `-tensordata`.
    var keptExternalBytes: Int64
    /// Weights a LoRA adapts that are left as they are, because the engine patches them at load
    /// before merging (FLUX.1's `*_out_proj-17-1]` / `-18-1]` biases, scaled by 1/8 in
    /// UNetProtocol.swift), so a merged file loads the same way.
    var skipped: [String]
    /// The base is a trailer store (data appended after the SQLite file), which can't be written
    /// in place.
    var isTrailerStore: Bool

    /// Every weight the merge changes is stored full precision in the base.
    var isFullPrecision: Bool { !precision.isQuantized }

    /// The merged file's size, with its `-tensordata`.
    var outputBytes: Int64 {
      baseFileBytes + keptExternalBytes + rows.reduce(0) { $0 + $1.writtenBytes - ($1.isExternal ? 0 : $1.storedBytes) }
    }

    /// Free space the merge needs on the destination: a clone shares the SQLite file's untouched
    /// data and takes new blocks only for what's written; a copy takes the whole file. A gigabyte
    /// to spare.
    func neededBytes(cloning: Bool) -> Int64 {
      let written = keptExternalBytes + rows.reduce(0) { $0 + $1.writtenBytes }
      return (cloning ? written : max(outputBytes, baseFileBytes + written / 2)) + (1 << 30)
    }

    /// The merged file shares nothing but its SQLite file with a clone of the base: its weights
    /// are all in `-tensordata`, which is written anew.
    var sharesLittle: Bool { keptExternalBytes > baseFileBytes }

    /// Whether anything would change.
    var touchesAnything: Bool { !rows.isEmpty }
  }

  enum MergeError: LocalizedError, Equatable {
    case baseUnreadable(String)
    case quantizedBase(String, String)
    case loraUnreadable(String)
    case trailerStore(String)
    case nothingToMerge
    case modifierConflict(String, String)
    case outputExists(String)
    case notEnoughSpace(needed: Int64, free: Int64)
    case copyFailed(String)
    case writeFailed(String, String)
    case incomplete(String)
    case renameFailed(String, String)
    case cancelled

    var errorDescription: String? {
      func bytes(_ count: Int64) -> String { count.formatted(.byteCount(style: .file)) }
      return switch self {
      case .baseUnreadable(let name): "\(name) couldn't be read. Check that its drive is connected and try again."
      case .loraUnreadable(let name): "The LoRA \(name) couldn't be read. Check that its drive is connected and try again."
      case .trailerStore(let name): "\(name) is stored in a format that can't be merged into."
      case .quantizedBase(_, let format): ModelMerge.quantizedReason(format)
      case .nothingToMerge: "None of the LoRAs fit this model, so there's nothing to merge."
      case .modifierConflict(let a, let b): "\(a) and \(b) are for different kinds of model (their modifiers differ), so they can't be merged into one."
      case .outputExists(let name): "\(name) is already there. Choose another name."
      case .notEnoughSpace(let needed, let free): "The merge needs about \(bytes(needed)) free on the destination drive, and it has \(bytes(free))."
      case .copyFailed(let reason): "Copying the model failed: \(reason)"
      case .writeFailed(_, let reason): "Writing the merged weights failed (\(reason)). Check there's room on the drive and try again."
      case .incomplete(let key): "The merged file came out incomplete (\(key)), so it was removed."
      case .renameFailed(let name, let reason): "Couldn't name the merged model \(name): \(reason)"
      case .cancelled: "The merge was cancelled."
      }
    }
  }

  // MARK: - Preflight

  /// The text encoders' key prefixes in LoRA files (`LoRAImporter`); a model file has none of them.
  static let textEncoderPrefixes = ["__text_model__[", "__te2__"]

  /// The factor suffixes of a LoRA's low-rank (and Tucker) layers, and of a LoHa's.
  private static let loRASuffixes = ["__up__", "__down__", "__mid__"]
  private static let loHaSuffixes = ["__w1_a__", "__w1_b__", "__w2_a__", "__w2_b__"]

  /// Reads what merging `loras` into `base` would do, without writing anything. `version` is the
  /// base's family, for the weights the engine patches at load (`Preflight.skipped`).
  static func preflight(base: String, loras: [LoRAInput], version: ModelVersion?) throws -> Preflight {
    let baseName = (base as NSString).lastPathComponent
    let rows = try storedRows(path: base)
    guard !rows.isEmpty else { throw MergeError.baseUnreadable(baseName) }
    let graph = DynamicGraph()
    var shapes = [String: [Int]]()
    var touched = [String: Bool]()
    var reports = [LoRAReport]()
    var skipped = Set<String>()
    func skips(_ key: String) -> Bool {
      version == .flux1 && (key.hasSuffix("_out_proj-17-1]") || key.hasSuffix("_out_proj-18-1]"))
    }
    func baseCount(_ key: String) -> Int? {
      rows[key].map { $0.dimensions.reduce(1, *) }
    }
    for lora in loras {
      // A LoRA at weight 0 is reported but changes nothing.
      let changes = lora.weight != 0
      var report = LoRAReport(path: lora.path, kind: lora.isLoHa ? .loha : .lora, layers: 0, fitting: 0, textEncoder: 0)
      var readable = false
      graph.openStore(lora.path, flags: .readOnly) { store in
        let keys = Set(store.keys)
        readable = !keys.isEmpty
        func elements(_ key: String) -> [Int]? {
          store.read(like: key).map { Array($0.shape) }
        }
        // LoKr factors, per source layer: `__<prefix>__[lokr~<targets>~<layer>]__<factor>__`.
        var groups = [String: (prefix: String, group: String)]()
        for key in keys {
          guard key.hasPrefix("__"), let open = key.range(of: "__[lokr~"), let close = key.range(of: "]__", range: open.upperBound..<key.endIndex) else { continue }
          let prefix = String(key[key.index(key.startIndex, offsetBy: 2)..<open.lowerBound])
          let group = String(key[open.upperBound..<close.lowerBound])
          groups["__\(prefix)__[lokr~\(group)]"] = (prefix, group)
        }
        if !groups.isEmpty { report.kind = .lokr }
        for (head, entry) in groups.sorted(by: { $0.key < $1.key }) {
          guard let (targets, layer) = LoKr.parseGroupKey(entry.group) else { continue }
          let names = targets.map { "__\(entry.prefix)__[t-\($0)-\(layer)-0]" }
          report.layers += names.count
          func factor(_ name: String) -> (Int, Int)? {
            if let full = elements("\(head)__\(name)__"), full.count == 2 { return (full[0], full[1]) }
            guard let a = elements("\(head)__\(name)_a__"), let b = elements("\(head)__\(name)_b__"), a.count == 2, b.count == 2 else { return nil }
            return (a[0], b[1])
          }
          let shapesOfTargets = names.map { rows[$0]?.dimensions }
          guard let (m, n) = factor("w1"), let (p, q) = factor("w2"),
                shapesOfTargets.allSatisfy({ $0?.count == 2 && $0?[1] == n * q }),
                shapesOfTargets.reduce(0, { $0 + ($1?[0] ?? 0) }) == m * p
          else { continue }
          for name in names where changes && !skips(name) {
            touched[name] = true
            shapes[name] = rows[name]?.dimensions
          }
          report.fitting += names.count
        }
        // Low-rank, LoHa and full-weight (`diff`) layers, under the model weight's own key.
        var layers = [String: Set<String>]()
        for key in keys where key.hasPrefix("__") && !key.contains("[lokr~") {
          if let suffix = (loRASuffixes + loHaSuffixes).first(where: { key.hasSuffix($0) }) {
            layers[String(key.dropLast(suffix.count)), default: []].insert(suffix)
          } else if key.hasSuffix("]") {
            layers[key, default: []].insert("")
          }
        }
        for (layer, parts) in layers {
          if textEncoderPrefixes.contains(where: { layer.hasPrefix($0) }) {
            report.textEncoder += 1
            continue
          }
          // `mergeLoRA` reads a LoHa file's four factors only, and another file's up and down or
          // its full delta.
          func outerProduct(_ outer: String, _ inner: String) -> Int? {
            guard let outer = elements(layer + outer), let inner = elements(layer + inner), !outer.isEmpty else { return nil }
            return outer[0] * inner.dropFirst().reduce(1, *)
          }
          let product: Int?
          if lora.isLoHa {
            guard Set(loHaSuffixes).isSubset(of: parts) else { continue }
            product = outerProduct("__w1_a__", "__w1_b__")
          } else if parts.contains("__up__"), parts.contains("__down__") {
            product = parts.contains("__mid__") ? baseCount(layer) : outerProduct("__up__", "__down__")
          } else if parts.contains("") {
            product = elements(layer).map { $0.reduce(1, *) }
          } else {
            continue
          }
          report.layers += 1
          guard let row = rows[layer], let product else { continue }
          let count = row.dimensions.reduce(1, *)
          // A 4-D weight can take a delta over fewer input channels (`addWeight`).
          let fits = product == count
            || (row.dimensions.count == 4 && product % (row.dimensions[0] * row.dimensions[2] * row.dimensions[3]) == 0
              && product / (row.dimensions[0] * row.dimensions[2] * row.dimensions[3]) < row.dimensions[1])
          guard fits else { continue }
          report.fitting += 1
          guard changes else { continue }
          if skips(layer) {
            skipped.insert(layer)
            continue
          }
          if touched[layer] == nil { touched[layer] = false }
          shapes[layer] = row.dimensions
        }
      }
      guard readable else { throw MergeError.loraUnreadable(lora.file) }
      reports.append(report)
    }
    let codecs = try baseCodecs(base, keys: Set(touched.keys))
    let merged = touched.keys.sorted().compactMap { key -> Row? in
      guard let row = rows[key], let shape = shapes[key] else { return nil }
      return Row(
        key: key, shape: shape, dataType: row.dataType, storedBytes: row.payloadBytes,
        isExternal: codecs[key]?.contains(.externalData) ?? false, hasLoKr: touched[key] ?? false)
    }
    let precision = Self.precision(of: rows, keys: touched.keys) { codecs[$0] }
    let kept = rows.reduce(Int64(0)) { total, entry in
      guard let bytes = entry.value.externalBytes, touched[entry.key] == nil else { return total }
      return total + externalChunk(bytes)
    }
    return Preflight(
      rows: merged, reports: reports, precision: precision, baseKeyCount: rows.count, baseFileBytes: fileSize(base),
      keptExternalBytes: kept, skipped: skipped.sorted(), isTrailerStore: DynamicGraph.Store.isTrailerStore(base))
  }

  /// A base row as the SQLite file has it.
  struct StoredRow: Equatable {
    var dimensions: [Int]
    var dataType: DataType
    /// The row's data and, for a split row, its `tensor_splits` parts.
    var payloadBytes: Int64
    /// Its payload's length in `-tensordata`, for a row kept there.
    var externalBytes: Int64?
    /// s4nnc's codec identifier: the high 32 bits of the row's `type` (`Store.codec(for:)`).
    var codecIdentifier: Int64 = 0
  }

  /// Every tensor of the store at `path`, read from its SQLite tables (ccv_nnc_tensor_io.c:
  /// `tensors (name, type, format, datatype, dim, data)` and, for payloads too big for one blob,
  /// `tensor_splits (name, part, data)`), without decoding any.
  static func storedRows(path: String) throws -> [String: StoredRow] {
    var connection: OpaquePointer?
    guard sqlite3_open_v2(path, &connection, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let connection else {
      sqlite3_close(connection)
      throw MergeError.baseUnreadable((path as NSString).lastPathComponent)
    }
    defer { sqlite3_close(connection) }
    func query(_ sql: String, _ row: (OpaquePointer) -> Void) -> Bool {
      var statement: OpaquePointer?
      guard sqlite3_prepare_v2(connection, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return false }
      defer { sqlite3_finalize(statement) }
      while sqlite3_step(statement) == SQLITE_ROW { row(statement) }
      return true
    }
    var splits = [String: Int64]()
    _ = query("SELECT name, SUM(length(data)) FROM tensor_splits GROUP BY name") { statement in
      guard let name = sqlite3_column_text(statement, 0) else { return }
      splits[String(cString: name)] = sqlite3_column_int64(statement, 1)
    }
    var rows = [String: StoredRow]()
    // A row in `-tensordata` has s4nnc's external flag (0x1000_0000) in its identifier, the
    // `type` column's high 32 bits, and its data ends with the payload's length (UInt64,
    // little-endian), after the offset (`encodeWithExternalStore` and the codecs' variants).
    let sql = """
    SELECT name, datatype, dim, length(data),
      CASE WHEN ((type >> 32) & 268435456) != 0 AND length(data) >= 16 THEN substr(data, length(data) - 7, 8) END,
      (type >> 32) & 4294967295
    FROM tensors
    """
    let read = query(sql) { statement in
      guard let name = sqlite3_column_text(statement, 0) else { return }
      let key = String(cString: name)
      // ccv's datatype codes (ccv.h): CCV_32F 0x04000, CCV_16F 0x20000, CCV_16BF 0x80000; the low
      // bits carry a QX tensor's subtype.
      let dataType: DataType
      switch sqlite3_column_int64(statement, 1) & 0xFF000 {
      case 0x04000: dataType = .Float32
      case 0x80000: dataType = .BFloat16
      default: dataType = .Float16
      }
      var dimensions = [Int]()
      if let blob = sqlite3_column_blob(statement, 2) {
        let count = Int(sqlite3_column_bytes(statement, 2)) / 4
        let values = blob.assumingMemoryBound(to: Int32.self)
        for index in 0..<count where values[index] > 0 { dimensions.append(Int(values[index])) }
      }
      var externalBytes: Int64?
      if sqlite3_column_bytes(statement, 4) == 8, let blob = sqlite3_column_blob(statement, 4) {
        externalBytes = Int64(UInt64(littleEndian: blob.loadUnaligned(as: UInt64.self)))
      }
      rows[key] = StoredRow(
        dimensions: dimensions, dataType: dataType, payloadBytes: sqlite3_column_int64(statement, 3) + (splits[key] ?? 0),
        externalBytes: externalBytes, codecIdentifier: sqlite3_column_int64(statement, 5))
    }
    guard read else { throw MergeError.baseUnreadable((path as NSString).lastPathComponent) }
    return rows
  }

  private static func baseCodecs(_ path: String, keys: Set<String>) throws -> [String: DynamicGraph.Store.Codec] {
    var codecs = [String: DynamicGraph.Store.Codec]()
    let opened = DynamicGraph().openStore(path, flags: .readOnly) { store in
      for key in keys { codecs[key] = store.codec(for: key) }
    }
    if case .failure = opened { throw MergeError.baseUnreadable((path as NSString).lastPathComponent) }
    return codecs
  }

  /// s4nnc's codecs that store a float row as floats: zip and fpzip losslessly, ezm7 with FP16's
  /// exponent and 7 of its mantissa bits, BF16's precision. None rounds onto a quantization grid.
  static let floatCodecs: DynamicGraph.Store.Codec = [.zip, .fpzip, .ezm7]
  /// `floatCodecs`' identifiers in a row's `type` column (`zipEncode`, `fpzipEncode`, `ezm7Encode`).
  private static let floatCodecIdentifiers: Set<Int64> = [0x217, 0xF7217, 0x511]
  /// What a base row is read with: `-tensordata`, and `floatCodecs` decoded.
  static let readCodec = floatCodecs.union(.externalData)

  /// Whether a weight whose row has this codec identifier (`StoredRow.codecIdentifier`) is full
  /// precision: none, or one of `floatCodecs`, besides `-tensordata`'s marker (0x1000_0000). Any
  /// other identifier, one this build doesn't know included, is a quantized format.
  static func isFullPrecision(codecIdentifier: Int64) -> Bool {
    let identifier = codecIdentifier & 0xEFFF_FFFF
    return identifier == 0 || floatCodecIdentifiers.contains(identifier)
  }

  /// How `keys` of a base with `rows` are stored: full precision when every one is
  /// (`isFullPrecision`), else named for the largest one that isn't (`codec` reads its codec). A
  /// quantized model keeps some weights (norms, embeddings) full precision, so a single
  /// quantized weight makes the base a quantized one.
  static func precision(
    of rows: [String: StoredRow], keys: some Sequence<String>, codec: (String) -> DynamicGraph.Store.Codec?
  ) -> Precision {
    func bytes(_ row: StoredRow) -> Int { row.dimensions.reduce(1, *) * (row.dataType == .Float32 ? 4 : 2) }
    let entries = keys.compactMap { key in rows[key].map { (key: key, row: $0) } }
      .sorted { (bytes($0.row), $1.key) > (bytes($1.row), $0.key) }
    if let quantized = entries.first(where: { !isFullPrecision(codecIdentifier: $0.row.codecIdentifier) }) {
      let named = precision(codec: codec(quantized.key) ?? [], dataType: quantized.row.dataType)
      return named.isQuantized ? named : .quantized("compressed")
    }
    return precision(codec: [], dataType: entries.first?.row.dataType ?? .Float16)
  }

  /// How the base at `path` stores its weights, which decides whether LoRAs can be merged into it
  /// at all: `precision(of:keys:codec:)` over the rows of two or more dimensions, the matrices and
  /// convolutions LoRAs change, as a preflight judges the ones they do.
  static func basePrecision(path: String) throws -> Precision {
    let rows = try storedRows(path: path)
    let keys = rows.filter { $0.value.dimensions.count >= 2 }.keys
    guard !keys.isEmpty else { throw MergeError.baseUnreadable((path as NSString).lastPathComponent) }
    guard keys.contains(where: { !isFullPrecision(codecIdentifier: rows[$0]?.codecIdentifier ?? 0) }) else {
      return precision(of: rows, keys: keys) { _ in nil }
    }
    var precision = Precision.quantized("compressed")
    _ = DynamicGraph().openStore(path, flags: .readOnly) { store in
      precision = Self.precision(of: rows, keys: keys) { store.codec(for: $0) }
    }
    return precision
  }

  /// Why a base stored as `format` can't be merged into, in one line.
  static func quantizedReason(_ format: String) -> String {
    "This model is \(format), which can't keep a LoRA's small changes: merge into the full-precision model, then make an 8-bit copy."
  }

  /// The format a row's codec stores it in, as the Models screen names the copies.
  static func precision(codec: DynamicGraph.Store.Codec, dataType: DataType) -> Precision {
    let codec = codec.subtracting(floatCodecs.union([.externalData, .externalOnDemand, .jit]))
    if codec.isEmpty {
      return .full(dataType == .Float32 ? "FP32" : dataType == .BFloat16 ? "BF16" : "FP16")
    }
    for format in MOSSImporter.EightBit.allCases where format != .palettized {
      if codec == format.matrixCodec.subtracting(.ezm7) { return .quantized(format.title) }
    }
    switch codec {
    case .q8p: return .quantized("8-bit")
    case .q6p: return .quantized("6-bit")
    case .q5p: return .quantized("5-bit")
    case .q4p: return .quantized("4-bit")
    default: return .quantized(codec.contains(.i8x) ? "quantized" : "compressed")
    }
  }

  private static func fileSize(_ path: String) -> Int64 {
    ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.int64Value ?? 0
  }

  // MARK: - Merge

  struct Progress: Sendable, Equatable {
    enum Stage: Sendable, Equatable {
      case copying, merging, checking
    }

    var stage: Stage
    var done: Int64
    var total: Int64

    var fraction: Double { total > 0 ? Double(done) / Double(total) : 0 }
  }

  /// Writes the merged model to `output`: a clone (or copy) of `base` at `partialPath(for:)`,
  /// whose `preflight.rows` are then rewritten one at a time, each write its own transaction,
  /// checked and renamed to `output` once whole. Cancelled (`isCancelled`, checked between
  /// weights and copy chunks) or failed, the partial files go: a partial merge isn't resumed,
  /// since it may come from another recipe. `version` only fills `LoRAConfiguration`.
  static func merge(
    base: String, loras: [LoRAInput], preflight: Preflight, version: ModelVersion, to output: String,
    progress: (Progress) -> Void = { _ in }, isCancelled: () -> Bool = { Task.isCancelled }
  ) throws {
    let fileManager = FileManager.default
    let outputName = (output as NSString).lastPathComponent
    guard !preflight.isTrailerStore else { throw MergeError.trailerStore((base as NSString).lastPathComponent) }
    guard preflight.isFullPrecision else {
      throw MergeError.quantizedBase((base as NSString).lastPathComponent, preflight.precision.title)
    }
    guard preflight.touchesAnything else { throw MergeError.nothingToMerge }
    guard !fileManager.fileExists(atPath: output), !fileManager.fileExists(atPath: TensorData.externalStore(filePath: output)) else {
      throw MergeError.outputExists(outputName)
    }
    let partial = partialPath(for: output)
    MOSSImporter.removeStore(partial)
    do {
      try cloneOrCopy(base, to: partial, progress: progress, isCancelled: isCancelled)
      try mergeRows(
        base: base, loras: loras, rows: preflight.rows, version: version, into: partial, progress: progress,
        isCancelled: isCancelled)
      progress(Progress(stage: .checking, done: 0, total: 1))
      try verify(partial, against: base, rows: preflight.rows)
      // A rollback journal left beside it would belong to the partial name.
      guard !fileManager.fileExists(atPath: partial + "-journal") else {
        throw MergeError.writeFailed("", "the merged file's journal is still open")
      }
      do {
        try MOSSImporter.moveStore(from: partial, to: output)
      } catch {
        throw MergeError.renameFailed(outputName, error.localizedDescription)
      }
    } catch {
      MOSSImporter.removeStore(partial)
      throw error
    }
  }

  /// Where `merge` writes until the file is whole: not a checkpoint name, so neither the engine
  /// nor the Models screen takes it for a model, and not an 8-bit copy's `.partial`, which a new
  /// copy picks up from.
  static func partialPath(for output: String) -> String {
    output + ".merging"
  }

  /// Removes what merges stopped by a quit or a crash left in `folders`: `partialPath` files and
  /// their sidecars, unless changed in the last `minimumAge` seconds (another copy of the app may
  /// be merging into the same folder). Returns the names removed.
  @discardableResult
  static func removeStalePartials(in folders: [URL], minimumAge: TimeInterval = 600, now: Date = Date()) -> [String] {
    let fileManager = FileManager.default
    var removed = [String]()
    for folder in folders {
      let names = (try? fileManager.contentsOfDirectory(atPath: folder.path)) ?? []
      for name in names {
        guard let range = name.range(of: ".ckpt.merging"),
              ["", "-journal", "-wal", "-shm", "-tensordata"].contains(String(name[range.upperBound...]))
        else { continue }
        let path = folder.appendingPathComponent(name).path
        let modified = (try? fileManager.attributesOfItem(atPath: path)[.modificationDate] as? Date) ?? .distantPast
        guard now.timeIntervalSince(modified) >= minimumAge else { continue }
        if (try? fileManager.removeItem(atPath: path)) != nil { removed.append(name) }
      }
    }
    return removed
  }

  /// Clones `source`'s SQLite file (APFS, same volume), else copies it in chunks. Its
  /// `-tensordata` isn't: `mergeRows` writes a new one.
  private static func cloneOrCopy(
    _ source: String, to destination: String, progress: (Progress) -> Void, isCancelled: () -> Bool
  ) throws {
    let pairs = [(source, destination)]
    let total = pairs.reduce(0) { $0 + fileSize($1.0) }
    var done: Int64 = 0
    progress(Progress(stage: .copying, done: 0, total: total))
    for (from, to) in pairs {
      if copyfile(from, to, nil, copyfile_flags_t(COPYFILE_CLONE_FORCE)) == 0 {
        done += fileSize(from)
        progress(Progress(stage: .copying, done: done, total: total))
        continue
      }
      unlink(to)
      guard FileManager.default.createFile(atPath: to, contents: nil),
            let input = FileHandle(forReadingAtPath: from), let writer = FileHandle(forWritingAtPath: to)
      else { throw MergeError.copyFailed("couldn't open \((from as NSString).lastPathComponent)") }
      defer {
        try? input.close()
        try? writer.close()
      }
      do {
        while true {
          if isCancelled() { throw MergeError.cancelled }
          // Each chunk is autoreleased, so without a pool of its own the whole file stays in memory.
          let count = try autoreleasepool { () throws -> Int in
            guard let chunk = try input.read(upToCount: 64 << 20), !chunk.isEmpty else { return 0 }
            try writer.write(contentsOf: chunk)
            return chunk.count
          }
          guard count > 0 else { break }
          done += Int64(count)
          progress(Progress(stage: .copying, done: done, total: total))
        }
        try writer.synchronize()
      } catch let error as MergeError {
        throw error
      } catch {
        throw MergeError.copyFailed(error.localizedDescription)
      }
    }
  }

  private static func mergeRows(
    base: String, loras: [LoRAInput], rows: [Row], version: ModelVersion, into partial: String,
    progress: (Progress) -> Void, isCancelled: () -> Bool
  ) throws {
    var failure: Error?
    let kept = try keptExternalKeys(base, rows: rows)
    let total = Int64(rows.count + kept.count)
    progress(Progress(stage: .merging, done: 0, total: total))
    let graph = DynamicGraph()
    let outOpened = graph.openStore(partial, externalStore: TensorData.externalStore(filePath: partial)) { out in
      do {
        try eachMergedRow(base: base, loras: loras, rows: rows, version: version, graph: graph, isCancelled: isCancelled) {
          index, row, merged in
          let tensor = converted(merged, to: row.outputDataType)
          var codec: DynamicGraph.Store.Codec = []
          // A row the base keeps in `-tensordata` goes there too: written into the SQLite file, the
          // file could outgrow its `-tensordata`, and JIT Weights Loading then rewrites the whole
          // model (`TensorData.externalStoreExists`, `makeExternalData`).
          if row.isExternal { codec.insert(.externalData) }
          do {
            try out.write(row.key, tensor: tensor, strict: true, codec: codec)
          } catch {
            throw MergeError.writeFailed(row.key, String(describing: error))
          }
          progress(Progress(stage: .merging, done: Int64(index + 1), total: total))
        }
        try copyExternalRows(kept, from: base, to: out, graph: graph, isCancelled: isCancelled) { index in
          progress(Progress(stage: .merging, done: Int64(rows.count + index + 1), total: total))
        }
      } catch {
        failure = error
      }
    }
    if let failure { throw failure }
    if case .failure = outOpened { throw MergeError.writeFailed("", "couldn't open the merged file") }
  }

  /// The base's rows in `-tensordata` that the merge leaves alone.
  private static func keptExternalKeys(_ base: String, rows: [Row]) throws -> [String] {
    let touched = Set(rows.map(\.key))
    return try storedRows(path: base).filter { $0.value.externalBytes != nil && !touched.contains($0.key) }.keys.sorted()
  }

  /// Writes `keys` of `base` into `out`'s `-tensordata` as they're encoded, the way
  /// `TensorData.makeExternalData` moves a row: read with `.jit`, which leaves the payload
  /// encoded, and written with its codec and `.externalData`, whose encoders copy an encoded
  /// payload as it is.
  private static func copyExternalRows(
    _ keys: [String], from base: String, to out: DynamicGraph.Store, graph: DynamicGraph, isCancelled: () -> Bool,
    progress: (Int) -> Void
  ) throws {
    guard !keys.isEmpty else { return }
    var failure: Error?
    let opened = graph.openStore(base, flags: .readOnly, externalStore: TensorData.externalStore(filePath: base)) { store in
      for (index, key) in keys.enumerated() {
        if isCancelled() {
          failure = MergeError.cancelled
          return
        }
        do {
          try autoreleasepool {
            guard let codec = store.codec(for: key)?.subtracting([.externalData, .jit, .externalOnDemand]),
                  let tensor = store.read(key, kind: .CPU, codec: codec.union([.jit, .externalData]))
            else { throw MergeError.baseUnreadable(key) }
            do {
              try out.write(key, tensor: tensor, strict: true, codec: codec.union(.externalData))
            } catch {
              throw MergeError.writeFailed(key, String(describing: error))
            }
          }
        } catch {
          failure = error
          return
        }
        progress(index)
      }
    }
    if case .failure = opened { throw MergeError.baseUnreadable((base as NSString).lastPathComponent) }
    if let failure { throw failure }
  }

  /// Calls `body` with each of `rows` of `base` merged with `loras`, in FP32, a layer at a time, skipping
  /// any no LoRA changes. One row at a time on the GPU, collected every few rows. Throws `cancelled` when `isCancelled` turns true.
  static func eachMergedRow(
    base: String, loras: [LoRAInput], rows: [Row], version: ModelVersion, graph: DynamicGraph = DynamicGraph(),
    isCancelled: () -> Bool = { false },
    _ body: (_ index: Int, _ row: Row, _ merged: Tensor<Float>) throws -> Void
  ) throws {
    // A layer's weights together, so `products` forms a fused LoKr layer's product once for all.
    let rows = rows.sorted { (layer(of: $0.key), $0.key) < (layer(of: $1.key), $1.key) }
    let products = LoKr.ProductCache()
    let configurations = loras.map {
      LoRAConfiguration(file: $0.path, weight: Float($0.weight), version: version, isLoHa: $0.isLoHa, modifier: .none, mode: .all)
    }
    var failure: Error?
    let baseOpened = graph.openStore(base, flags: .readOnly, externalStore: TensorData.externalStore(filePath: base)) { baseStore in
      LoRALoader.openStore(graph, lora: configurations) { loader in
        graph.withNoGrad {
          for (index, row) in rows.enumerated() {
            if isCancelled() {
              failure = MergeError.cancelled
              return
            }
            do {
              try autoreleasepool {
                if let value = merged(row, graph: graph, base: baseStore, loader: loader, products: products) {
                  try body(index, row, value)
                }
              }
            } catch {
              failure = error
              return
            }
            if index % 8 == 7 { graph.garbageCollect() }
          }
        }
      }
    }
    if case .failure = baseOpened { throw MergeError.baseUnreadable((base as NSString).lastPathComponent) }
    if let failure { throw failure }
  }

  /// A base row as the engine reads it, decoded to FP32 in the row's shape.
  private static func read(_ row: Row, from store: DynamicGraph.Store) -> Tensor<Float>? {
    store.read(row.key, kind: .CPU, codec: readCodec).map {
      Tensor<Float>(from: $0).reshaped(format: .NCHW, shape: TensorShape(row.shape))
    }
  }

  private static func converted(_ value: Tensor<Float>, to dataType: DataType) -> AnyTensor {
    switch dataType {
    case .Float32: value
    case .BFloat16: Tensor<BFloat16>(from: value)
    default: Tensor<Float16>(from: value)
    }
  }

  /// `row` of the base with every LoRA merged in, in FP32; nil when none changes it.
  /// `__<prefix>__[t-<name>-<layer>-<n>]`'s prefix and layer, or `key` itself for another name.
  static func layer(of key: String) -> String {
    guard let open = key.range(of: "__[t-"), key.hasSuffix("]") else { return key }
    let parts = key[open.upperBound..<key.index(before: key.endIndex)].components(separatedBy: "-")
    guard parts.count == 3 else { return key }
    return "\(key[..<open.lowerBound])-\(parts[1])-\(parts[2])"
  }

  private static func merged(
    _ row: Row, graph: DynamicGraph, base: DynamicGraph.Store, loader: LoRALoader, products: LoKr.ProductCache
  ) -> Tensor<Float>? {
    let shape = TensorShape(row.shape)
    var sum: DynamicGraph.Tensor<Float>?
    if case .final(let tensor) = loader.mergeLoRA(graph, name: row.key, store: base, dataType: .Float32, shape: shape, of: Float.self) {
      sum = graph.variable(Tensor<Float>(from: tensor).toGPU(0))
    }
    if row.hasLoKr, let delta = loader.loKrDelta(graph, name: row.key, shape: shape, rows: { base.read(like: $0)?.shape[0] }, cache: products) {
      let original = sum ?? read(row, from: base).map { graph.variable($0.toGPU(0)) }
      sum = original.map { Functional.add(left: $0, right: graph.variable(delta.reshaped(format: .NCHW, shape: shape).toGPU(0))) }
    }
    return sum.map { $0.rawValue.toCPU().reshaped(format: .NCHW, shape: shape) }
  }

  /// Every base key is in the merged file, every row the base keeps in `-tensordata` is there
  /// too, and every merged weight has its shape and type.
  private static func verify(_ partial: String, against base: String, rows: [Row]) throws {
    let baseRows = try storedRows(path: base)
    let written = try storedRows(path: partial)
    if let missing = Set(baseRows.keys).subtracting(written.keys).sorted().first { throw MergeError.incomplete(missing) }
    let touched = Set(rows.map(\.key))
    let externalBytes = fileSize(TensorData.externalStore(filePath: partial))
    for (key, row) in baseRows where !touched.contains(key) {
      guard row.externalBytes != nil else { continue }
      guard let copied = written[key]?.externalBytes, copied > 0, copied <= externalBytes else { throw MergeError.incomplete(key) }
    }
    for row in rows {
      guard let stored = written[row.key], stored.dimensions == row.shape, stored.dataType == row.outputDataType else {
        throw MergeError.incomplete(row.key)
      }
    }
  }

  // MARK: - Naming and metadata

  /// "<base> + <LoRA> + <LoRA>…". A LoRA's name ending in its family, " (<family>)" as LoRA
  /// imports name them, drops it: every LoRA in a merge is the base's family.
  static func defaultName(base: String, loras: [String], family: String? = nil) -> String {
    let suffix = family.map { " (\($0))" }
    let names = loras.map { name in
      guard let suffix, name.hasSuffix(suffix), name.count > suffix.count else { return name }
      return String(name.dropLast(suffix.count))
    }
    return ([base] + names).joined(separator: " + ")
  }

  /// Trailing name parts that say how a file is stored, or that it's a LoRA, not what it is.
  private static let storageParts: Set<String> = [
    "f16", "bf16", "f32", "fp16", "fp32", "fp8", "q8p", "q6p", "q5p", "q4p", "i8x", "i4x", "i6xh", "i8xh", "8bit",
  ]
  private static let loraParts: Set<String> = ["lora", "lokr", "loha", "lycoris"]

  /// Longest stem `fileStem` writes before it shortens it, which leaves room for `fileName`'s
  /// numbering and suffix within the 255 bytes a file name can have.
  static let maxStemLength = 96

  /// A merge's file stem from its inputs' files: the base's stem, then each LoRA's, without their
  /// extensions and trailing storage parts (`_bf16_f16`, `_lora_f16`), lowercased, with single
  /// underscores. Past `maxStemLength` it's cut and ends in a hash of the whole stem, so merges
  /// of different LoRAs still get different files.
  static func fileStem(base: String, loras: [String]) -> String {
    func parts(_ file: String, dropping: Set<String>) -> [String] {
      var parts = (file as NSString).deletingPathExtension.lowercased()
        .split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }.map(String.init)
      while parts.count > 1, let last = parts.last, dropping.contains(last) { parts.removeLast() }
      return parts
    }
    let stem = (parts(base, dropping: storageParts) + loras.flatMap { parts($0, dropping: storageParts.union(loraParts)) })
      .joined(separator: "_")
    guard stem.count > maxStemLength else { return stem }
    let hash = stem.utf8.reduce(UInt32(2_166_136_261)) { ($0 ^ UInt32($1)) &* 16_777_619 }
    var kept = stem.prefix(maxStemLength - 9)
    while kept.last == "_" { kept.removeLast() }
    return kept + "_" + String(format: "%08x", hash)
  }

  /// `<stem>_<suffix>`, numbered (`<stem>_2_<suffix>`) while `taken` says the file is there.
  static func fileName(stem: String, taken: (String) -> Bool) -> String {
    let stem = stem.isEmpty ? "merged" : stem
    var candidate = stem
    var counter = 2
    while taken("\(candidate)_\(fileSuffix)") {
      candidate = "\(stem)_\(counter)"
      counter += 1
    }
    return "\(candidate)_\(fileSuffix)"
  }

  /// The recipe, kept on the merged model's entry (`Record.key`) for its details.
  struct Record: Codable, Equatable, Sendable {
    static let key = ModelRegistry.atelierPrefix + "merge"

    struct LoRA: Codable, Equatable, Sendable {
      var file: String
      var name: String
      var weight: Double
      var kind: LoRAKind
      var trigger: String?
    }

    var base: String
    var baseName: String
    var loras: [LoRA]
    var date: String

    enum CodingKeys: String, CodingKey {
      case base, baseName = "base_name", loras, date
    }

    func json() throws -> JSONValue {
      try JSONValue.encoding(self)
    }

    /// The record on a model list entry, if it has one.
    init?(entry: JSONValue) {
      guard let value = entry[Self.key], let data = try? JSONEncoder().encode(value),
            let record = try? JSONDecoder().decode(Record.self, from: data)
      else { return nil }
      self = record
    }

    init(base: String, baseName: String, loras: [LoRA], date: Date = Date()) {
      self.base = base
      self.baseName = baseName
      self.loras = loras
      self.date = ISO8601DateFormatter().string(from: date)
    }
  }

  /// A readable recipe for the entry's note: the merged model has no LoRA rows to show the LoRAs'
  /// trigger words, so they go here too.
  static func note(_ record: Record) -> String {
    let parts = record.loras.map { "\($0.name) at \($0.weight.formatted(.number.precision(.fractionLength(2))))" }
    var note = "Merged from \(record.baseName) with \(ListFormatter.localizedString(byJoining: parts))."
    let triggers = record.loras.compactMap(\.trigger).filter { !$0.isEmpty }
    if !triggers.isEmpty { note += " Trigger words: \(triggers.joined(separator: ", "))." }
    return note
  }

  /// The merged model's entry: the base's specification (`ModelLibrary.specification(for:template:)`)
  /// under its new file and name. Its modifier is the base's, else the one LoRA modifier among the
  /// LoRAs that count (weight not 0); two different ones can't be merged. It's a consistency
  /// model when the base is or any LoRA says it makes one.
  static func specification(
    base: ModelZoo.Specification, file: String, name: String,
    loras: [(name: String, specification: LoRAZoo.Specification?, weight: Double)], note: String
  ) throws -> ModelZoo.Specification {
    var specification = ModelLibrary.specification(for: file, template: base)
    specification.name = name
    specification.note = note
    if base.modifier == nil || base.modifier == SamplerModifier.none {
      var chosen: (name: String, modifier: SamplerModifier)?
      for lora in loras where lora.weight != 0 {
        guard let modifier = lora.specification?.modifier, modifier != .none else { continue }
        if let chosen, chosen.modifier != modifier { throw MergeError.modifierConflict(chosen.name, lora.name) }
        chosen = (lora.name, modifier)
      }
      if let chosen { specification.modifier = chosen.modifier }
    }
    if loras.contains(where: { $0.weight != 0 && $0.specification?.isConsistencyModel == true }) {
      specification.isConsistencyModel = true
    }
    return specification
  }
}
