import Foundation
import SQLite3

/// Mends 8-bit SH copies (`_i8xh.ckpt`) that the engine's external-store rewrite broke, so they
/// load again without being made again (the MiniMax H3 Image download is 40 GB).
///
/// The rewrite (`TensorData.makeExternalData`, run when JIT Weights Loading is Always or Always
/// (Partial), when Automatic picks it on a Mac with less memory, or by another app sharing the
/// folder) reads each matrix with `.jit` and writes it back with `.externalData`. Before Atelier's
/// s4nnc fork passed an already-rotated tensor through `i8xEncodeHadamard256` (as `i8xEncode`
/// and `i8xXEncode` always did), that encoder turned the QX tensor away and ccv's
/// `ccv_nnc_tensor_write` stored it as it was: no codec, the in-memory datatype (QX row-wise,
/// `CCV_QX | CCV_NNC_QX_8I_ROWWISE` over 16F) and reserved (`CCV_NNC_QX_8I_ROWWISE_HADAMARD_256`).
/// The first rewrite leaves those rows in the file itself (identifier 0); the file is then still
/// bigger than its `-tensordata`, so the next load rewrites again and moves them out raw through
/// s4nnc's `encodeWithExternalStore` (identifier `0x1000_0000`, the data an offset and length).
/// Loading either into a Float16 parameter fails: an assertion in `ccv_nnc_tensor_read`, or a
/// SIGBUS writing into the read-only mapping (`ezm7Decode`).
///
/// The bytes are right: a QX row-wise tensor's data is the i8x payload itself (`i8xDecodeJit`
/// copies the payload straight into one, and `i8xEncode`'s QX pass-through copies it straight
/// back). Only the row's codec and type are wrong, so the repair rewrites those two columns, as
/// the fixed encoder would have written them: identifier `0x8a1e9b` with the Hadamard bit (plus
/// the external bit for a row in `-tensordata`), datatype 16F and reserved 0. Nothing in
/// `-tensordata` changes.
///
/// It only acts on a file named `_i8xh.ckpt` (only Atelier's H3 Image install writes them) whose
/// rows with no codec and a QX type all have exactly that shape and the size the payload must have;
/// anything else is left alone and reported. All rows change in one transaction, so it's done
/// whole or not at all, and a file that has none is left untouched (it isn't even locked).
nonisolated enum EightBitSHRepair {
  enum Outcome: Equatable {
    /// Not an 8-bit SH file, or not a tensor store.
    case notApplicable
    /// Nothing to mend.
    case clean
    /// This many rows were mended.
    case repaired(Int)
    /// Another connection held the file, so it was left as it was.
    case busy
    /// Broken in a way this doesn't recognize, left as it was.
    case unrepairable(String)
  }

  // ccv's values (ccv.h, ccv_nnc.h) and s4nnc's codec identifiers (Store.swift).
  static let qxType: Int64 = 0x40000  // CCV_QX
  static let rowwiseSubtype: Int64 = 0x900  // CCV_NNC_QX_8I_ROWWISE
  static let float16Type: Int64 = 0x20000  // CCV_16F
  static let hadamard256Reserved: Int64 = 0x100  // CCV_NNC_QX_8I_ROWWISE_HADAMARD_256
  static let i8xIdentifier: Int64 = 0x8a_1e9b
  static let hadamardIdentifier: Int64 = 0x0100_0000  // i8xHadamard256Identifier
  static let externalIdentifier: Int64 = 0x1000_0000

  static func isEightBitSH(_ path: String) -> Bool {
    path.hasSuffix("_" + MOSSImporter.EightBit.rowwise8BitHadamard.fileSuffix)
  }

  /// A row with no codec and a QX type: what the broken rewrite left.
  struct Row: Equatable {
    var name: String
    var type: Int64
    var datatype: Int64
    var dimensions: [Int]
    /// The payload's size in the file: the row's data and any `tensor_splits` parts (ccv splits
    /// a payload too big for one blob).
    var payloadBytes: Int
    /// The offset and length a row in `-tensordata` points at, when its data is those 16 bytes.
    var external: (offset: UInt64, length: UInt64)?

    static func == (a: Row, b: Row) -> Bool {
      a.name == b.name && a.type == b.type && a.datatype == b.datatype && a.dimensions == b.dimensions
        && a.payloadBytes == b.payloadBytes && a.external?.offset == b.external?.offset
        && a.external?.length == b.external?.length
    }
  }

  /// A mended row's new columns.
  struct Fix: Equatable {
    var type: Int64
    var datatype: Int64
  }

  /// The bytes a row-wise int8 payload of `dimensions` takes over 16F scales, as ccv's
  /// `ccv_nnc_tensor_data_size_without_padding` counts them for `CCV_NNC_QX_8I_ROWWISE`: the int8
  /// values padded to 128, then one scale per row.
  static func payloadBytes(_ dimensions: [Int]) -> Int? {
    guard dimensions.count > 1, let rowLength = dimensions.last, rowLength > 0, dimensions.allSatisfy({ $0 > 0 }) else { return nil }
    let (count, overflow) = dimensions.reduce((1, false)) { partial, dimension in
      let (product, overflowed) = partial.0.multipliedReportingOverflow(by: dimension)
      return (product, partial.1 || overflowed)
    }
    guard !overflow, count % rowLength == 0 else { return nil }
    return ((count + 127) & -128) + (count / rowLength) * 2
  }

  /// What `row` becomes, or why it can't be mended. `externalBytes` is the size of `-tensordata`,
  /// nil when there's none.
  static func fix(for row: Row, externalBytes: Int64?) -> Result<Fix, RepairError> {
    let identifier = (row.type >> 32) & 0xffff_ffff
    let datatype = row.datatype & 0xffff_ffff
    let reserved = (row.datatype >> 32) & 0xffff_ffff
    let unexpected = RepairError.unexpectedRow(row.name)
    // QX row-wise int8 over 16F (what the H3 Image install writes), rotated: never stored this way
    // on purpose, since the rotation lives in the codec's identifier, not the stored type.
    guard identifier == 0 || identifier == externalIdentifier,
          datatype & 0xff000 == qxType, datatype & 0xf00 == rowwiseSubtype,
          (datatype & 0xff) << 12 == float16Type, reserved == hadamard256Reserved,
          // Only rotated rows of whole 256-value blocks can have that reserved.
          let rowLength = row.dimensions.last, rowLength % 256 == 0,
          let expected = payloadBytes(row.dimensions)
    else { return .failure(unexpected) }
    if identifier == externalIdentifier {
      guard let external = row.external, row.payloadBytes == 16 else { return .failure(unexpected) }
      guard let externalBytes else { return .failure(.missingExternalStore) }
      guard external.length == UInt64(expected),
            external.offset.addingReportingOverflow(external.length).overflow == false,
            external.offset + external.length <= UInt64(max(externalBytes, 0))
      else { return .failure(.wrongSize(row.name)) }
    } else {
      guard row.payloadBytes == expected else { return .failure(.wrongSize(row.name)) }
    }
    let newIdentifier = i8xIdentifier | hadamardIdentifier | (identifier & externalIdentifier)
    return .success(Fix(type: (newIdentifier << 32) | (row.type & 0xffff_ffff), datatype: float16Type))
  }

  enum RepairError: Error, Equatable, CustomStringConvertible {
    case unexpectedRow(String)
    case wrongSize(String)
    case missingExternalStore
    case sqlite(String)

    var description: String {
      switch self {
      case .unexpectedRow(let name): "\(name) isn't stored the way the rewrite breaks 8-bit SH tensors"
      case .wrongSize(let name): "\(name)'s data isn't the size its shape needs"
      case .missingExternalStore: "its -tensordata file is missing"
      case .sqlite(let message): message
      }
    }
  }

  /// Mends the file at `path` if it's an 8-bit SH copy the rewrite broke; see the type's comment.
  /// Call it only where nothing else in the app has the file open for writing: before the engine
  /// loads it, in the engine's turn.
  static func repairIfNeeded(at path: String) -> Outcome {
    guard isEightBitSH(path), FileManager.default.fileExists(atPath: path) else { return .notApplicable }
    let name = (path as NSString).lastPathComponent
    var database: OpaquePointer?
    // Read-write but never create, and no journal mode change: s4nnc's stores use the default
    // rollback journal.
    guard sqlite3_open_v2(path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let database else {
      sqlite3_close(database)
      return .notApplicable
    }
    defer { sqlite3_close(database) }
    sqlite3_busy_timeout(database, 2000)
    guard hasTable("tensors", database) else { return .notApplicable }

    // Looking needs no lock beyond a read; most files have nothing to mend.
    switch brokenRows(database) {
    case .failure(let error):
      Log.library.error("8-bit SH check of \(name, privacy: .public) failed: \(error.description, privacy: .public)")
      return .unrepairable(error.description)
    case .success(let rows) where rows.isEmpty:
      return .clean
    case .success:
      break
    }

    // BEGIN IMMEDIATE takes the write lock now, so no other writer (another app's engine
    // rewriting the file) can come between the check and the change.
    guard sqlite3_exec(database, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else {
      let busy = sqlite3_errcode(database) == SQLITE_BUSY || sqlite3_errcode(database) == SQLITE_LOCKED
      Log.library.error("8-bit SH repair of \(name, privacy: .public) couldn't lock the file: \(message(database), privacy: .public)")
      return busy ? .busy : .unrepairable(message(database))
    }
    func rollBack(_ outcome: Outcome) -> Outcome {
      sqlite3_exec(database, "ROLLBACK", nil, nil, nil)
      return outcome
    }
    // Again inside the transaction: what's there now is what gets changed.
    let rows: [Row]
    switch brokenRows(database) {
    case .failure(let error): return rollBack(.unrepairable(error.description))
    case .success(let found): rows = found
    }
    guard !rows.isEmpty else { return rollBack(.clean) }
    let externalPath = path + "-tensordata"
    let externalBytes = (try? FileManager.default.attributesOfItem(atPath: externalPath)[.size] as? Int64) ?? nil
    var fixes: [(Row, Fix)] = []
    for row in rows {
      switch fix(for: row, externalBytes: externalBytes) {
      case .failure(let error):
        Log.library.error("8-bit SH repair of \(name, privacy: .public) left the file as it was: \(error.description, privacy: .public)")
        return rollBack(.unrepairable(error.description))
      case .success(let fix):
        fixes.append((row, fix))
      }
    }
    var update: OpaquePointer?
    guard sqlite3_prepare_v2(
      database, "UPDATE tensors SET type = ?1, datatype = ?2 WHERE name = ?3 AND type = ?4 AND datatype = ?5", -1,
      &update, nil) == SQLITE_OK
    else { return rollBack(.unrepairable(message(database))) }
    defer { sqlite3_finalize(update) }
    for (row, fix) in fixes {
      sqlite3_reset(update)
      sqlite3_bind_int64(update, 1, fix.type)
      sqlite3_bind_int64(update, 2, fix.datatype)
      sqlite3_bind_text(update, 3, row.name, -1, sqliteTransient)
      sqlite3_bind_int64(update, 4, row.type)
      sqlite3_bind_int64(update, 5, row.datatype)
      guard sqlite3_step(update) == SQLITE_DONE, sqlite3_changes(database) == 1 else {
        Log.library.error("8-bit SH repair of \(name, privacy: .public) failed at \(row.name, privacy: .public): \(message(database), privacy: .public)")
        return rollBack(.unrepairable(message(database)))
      }
    }
    guard sqlite3_exec(database, "COMMIT", nil, nil, nil) == SQLITE_OK else {
      let busy = sqlite3_errcode(database) == SQLITE_BUSY
      Log.library.error("8-bit SH repair of \(name, privacy: .public) couldn't commit: \(message(database), privacy: .public)")
      return rollBack(busy ? .busy : .unrepairable(message(database)))
    }
    let inStore = fixes.filter { $0.0.external != nil }.count
    Log.library.notice(
      "Repaired 8-bit SH \(name, privacy: .public): \(fixes.count) tensors (\(inStore) in -tensordata) given back their i8x codec")
    return .repaired(fixes.count)
  }

  /// The rows with no codec (identifier 0, or only the external bit) and a QX type.
  static func brokenRows(_ database: OpaquePointer) -> Result<[Row], RepairError> {
    var select: OpaquePointer?
    // length() of a blob comes from its header; overflow pages aren't read.
    let query = """
    SELECT name, type, datatype, dim, length(data), CASE WHEN length(data) = 16 THEN data END FROM tensors
    WHERE (datatype & 1044480) = 262144 AND ((type >> 32) & 4294967295) IN (0, 268435456)
    """
    guard sqlite3_prepare_v2(database, query, -1, &select, nil) == SQLITE_OK else {
      return .failure(.sqlite(message(database)))
    }
    defer { sqlite3_finalize(select) }
    var rows: [Row] = []
    while true {
      let step = sqlite3_step(select)
      if step == SQLITE_DONE { break }
      guard step == SQLITE_ROW else { return .failure(.sqlite(message(database))) }
      let name = sqlite3_column_text(select, 0).map { String(cString: $0) } ?? ""
      var dimensions: [Int] = []
      if let blob = sqlite3_column_blob(select, 3) {
        // `ccv_nnc_tensor_param_t.dim`: Int32s, as many as `ccv_nnc_tensor_nd` counts before a 0.
        let count = Int(sqlite3_column_bytes(select, 3)) / MemoryLayout<Int32>.size
        let values = UnsafeRawBufferPointer(start: blob, count: count * MemoryLayout<Int32>.size)
        for index in 0..<count {
          let value = Int(Int32(littleEndian: values.loadUnaligned(fromByteOffset: index * 4, as: Int32.self)))
          guard value != 0 else { break }
          dimensions.append(value)
        }
      }
      var external: (offset: UInt64, length: UInt64)?
      if sqlite3_column_bytes(select, 5) == 16, let blob = sqlite3_column_blob(select, 5) {
        let bytes = UnsafeRawBufferPointer(start: blob, count: 16)
        external = (
          UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: 0, as: UInt64.self)),
          UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: 8, as: UInt64.self))
        )
      }
      rows.append(Row(
        name: name, type: sqlite3_column_int64(select, 1), datatype: sqlite3_column_int64(select, 2),
        dimensions: dimensions, payloadBytes: Int(sqlite3_column_int64(select, 4)), external: external))
    }
    // Payloads too big for one blob continue in tensor_splits (`_ccv_nnc_tensor_io_write_splits`).
    if !rows.isEmpty, hasTable("tensor_splits", database) {
      var splits: OpaquePointer?
      guard sqlite3_prepare_v2(
        database, "SELECT COALESCE(SUM(length(data)), 0) FROM tensor_splits WHERE name = ?1", -1, &splits, nil) == SQLITE_OK
      else { return .failure(.sqlite(message(database))) }
      defer { sqlite3_finalize(splits) }
      for index in rows.indices {
        sqlite3_reset(splits)
        sqlite3_bind_text(splits, 1, rows[index].name, -1, sqliteTransient)
        guard sqlite3_step(splits) == SQLITE_ROW else { return .failure(.sqlite(message(database))) }
        rows[index].payloadBytes += Int(sqlite3_column_int64(splits, 0))
      }
    }
    return .success(rows)
  }

  private static func hasTable(_ table: String, _ database: OpaquePointer) -> Bool {
    var select: OpaquePointer?
    guard sqlite3_prepare_v2(database, "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?1", -1, &select, nil) == SQLITE_OK
    else { return false }
    defer { sqlite3_finalize(select) }
    sqlite3_bind_text(select, 1, table, -1, sqliteTransient)
    return sqlite3_step(select) == SQLITE_ROW
  }

  private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

  private static func message(_ database: OpaquePointer?) -> String {
    database.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? "unknown SQLite error"
  }
}
