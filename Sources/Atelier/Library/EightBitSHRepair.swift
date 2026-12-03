import Foundation
import SQLite3

/// Mends model files the engine's external-store rewrite broke before Atelier's s4nnc fork fixed
/// its encoders, so they load again without being made or downloaded again (MiniMax H3 Image's
/// download is 40 GB), and recognizes the ones it can't mend.
///
/// The rewrite (`TensorData.makeExternalData`, run when JIT Weights Loading is Always or Always
/// (Partial), when Automatic picks it on a Mac with less memory, or by another app sharing the
/// folder) reads each matrix with `.jit` and writes it back with `.externalData`. Two of s4nnc's
/// encoders got that wrong:
///
/// - `ezm7EncodeWithExternalStore` wrote the payload to `-tensordata` and the offset and length to
///   the row, but never set the external bit. Matrices reach it as the fallback of the Hadamard
///   codecs (8-bit SH, 6-bit SH) for rows that don't divide into 256-value blocks, such as H3
///   Image's `proj_in`; plain Q4_K, Q5_K, Q6_K and row-wise int8 pad uneven rows instead, but any
///   file with an ezm7 matrix had it. Read back as inline ezm7, those 16 bytes are decoded as
///   compressed data: a wild write in `ezm7Decode` (SIGBUS). The payload in `-tensordata` is right;
///   the row only needs the external bit (`0x1000_0511`). This is looked for in every model file.
/// - `i8xEncodeHadamard256` turned an already-rotated QX tensor away (`i8xEncode` and `i8xXEncode`
///   pass theirs through), so ccv's `ccv_nnc_tensor_write` stored 8-bit SH matrices as they were:
///   no codec, the in-memory datatype (`CCV_QX | CCV_NNC_QX_8I_ROWWISE` over 16F) and reserved
///   (`CCV_NNC_QX_8I_ROWWISE_HADAMARD_256`). The bytes are right: a QX row-wise tensor's data is
///   the i8x payload itself (`i8xDecodeJit` copies the payload straight into one). Mended by giving
///   the row the identifier the fixed encoder writes, `0x8a1e9b` with the Hadamard bit, and
///   datatype 16F with reserved 0. Looked for only in 8-bit SH files (`_i8xh.ckpt`, which only
///   Atelier's H3 Image install writes).
///
/// In an 8-bit SH file the first rewrite leaves the raw QX rows in the file itself (identifier 0),
/// so the file is still bigger than its `-tensordata` and the next load rewrites it again (other
/// files shrink on the first rewrite and aren't rewritten again): the raw QX rows move out through
/// `encodeWithExternalStore` (identifier `0x1000_0000`), harmless, but the ezm7 rows are read as
/// inline ezm7, decoded from their 16 bytes into garbage and written back as that garbage, and the
/// first rewrite's `-tensordata` (the only copy of their weights) is truncated. A file with raw QX
/// rows in `-tensordata` and ezm7 rows missing the external bit has been through that, and is
/// reported as damaged rather than mended.
///
/// Only rows with exactly those shapes are touched: raw QX rows must have the payload size their
/// shape needs, and an ezm7 row's 16 bytes must point at an ezm7 payload in `-tensordata` whose
/// header matches its size (a real inline ezm7 payload holds a byte per value, so a matrix's can't
/// be 16 bytes). Anything else is left alone and reported. All rows change in one transaction, so
/// it's done whole or not at all, and a file with nothing to mend isn't even locked.
nonisolated enum EightBitSHRepair {
  enum Outcome: Equatable {
    /// Opened, but not a tensor store.
    case notApplicable
    /// Missing, or couldn't be opened (an unmounted drive): not looked at.
    case unavailable
    /// Needs mending, but the file can't be written (a read-only volume, another user's file).
    case readOnly
    /// Needs mending, but the caller didn't allow writing (a scripted run, outside a temporary
    /// folder); left as it was.
    case needsRepair(Int)
    /// Nothing to mend.
    case clean
    /// This many rows were mended.
    case repaired(Int)
    /// Another connection held the file, so it was left as it was.
    case busy
    /// Broken in a way this can't mend (or doesn't recognize), left as it was.
    case unrepairable(String)
    /// Couldn't be read (an I/O error, SQLite's own): nothing about the file is known.
    case failed(String)
  }

  // ccv's values (ccv.h, ccv_nnc.h, ccv_nnc_tensor_io.c) and s4nnc's codec identifiers (Store.swift).
  static let qxType: Int64 = 0x40000 // CCV_QX
  static let rowwiseSubtype: Int64 = 0x900 // CCV_NNC_QX_8I_ROWWISE
  static let float16Type: Int64 = 0x20000 // CCV_16F
  static let hadamard256Reserved: Int64 = 0x100 // CCV_NNC_QX_8I_ROWWISE_HADAMARD_256
  static let splitFormat: Int64 = 1 << 32 // CCV_NNC_TENSOR_IO_SPLIT_FORMAT
  static let i8xIdentifier: Int64 = 0x8A_1E9B
  static let ezm7Identifier: Int64 = 0x511
  static let hadamardIdentifier: Int64 = 0x0100_0000 // i8xHadamard256Identifier
  static let externalIdentifier: Int64 = 0x1000_0000
  /// `DynamicGraph._Store.writeBytes` starts each payload at a multiple of the store's chunk size
  /// (`openStore`'s default, which the engine's rewrite uses).
  static let externalAlignment: UInt64 = 16384
  /// Bumped whenever what the repair looks for changes, so files checked by older rules are read
  /// again (`ModelFileChecks`).
  static let rulesVersion = 1

  /// Whether raw QX rows are looked for in `path`: 8-bit SH copies, the only files whose
  /// rotated matrices the unfixed rewrite stored raw.
  static func mayHoldRawQX(_ path: String) -> Bool {
    path.hasSuffix("_" + MOSSImporter.EightBit.rowwise8BitHadamard.fileSuffix)
  }

  enum Damage: Equatable {
    /// An 8-bit SH matrix stored as its in-memory QX tensor.
    case rawQX
    /// An ezm7 row in `-tensordata` without the external bit.
    case ezm7NotMarkedExternal
  }

  /// A row with one of the shapes the rewrite left.
  struct Row: Equatable {
    var name: String
    var type: Int64
    var format: Int64 = 0
    var datatype: Int64
    var dimensions: [Int]
    /// The payload's size in the file: the row's data and, for a split row, its `tensor_splits`
    /// parts (ccv splits a payload too big for one blob).
    var payloadBytes: Int
    /// The offset and length the row points at, when its data is those 16 bytes.
    var external: Pointer?

    struct Pointer: Equatable {
      var offset: UInt64
      var length: UInt64
    }

    var identifier: Int64 { (type >> 32) & 0xFFFF_FFFF }
    var damage: Damage { identifier == ezm7Identifier ? .ezm7NotMarkedExternal : .rawQX }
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
    guard dimensions.count > 1, let rowLength = dimensions.last, let count = elementCount(dimensions), count % rowLength == 0 else { return nil }
    return ((count + 127) & -128) + (count / rowLength) * 2
  }

  static func elementCount(_ dimensions: [Int]) -> Int? {
    guard !dimensions.isEmpty, dimensions.allSatisfy({ $0 > 0 }) else { return nil }
    let (count, overflow) = dimensions.reduce((1, false)) { partial, dimension in
      let (product, overflowed) = partial.0.multipliedReportingOverflow(by: dimension)
      return (product, partial.1 || overflowed)
    }
    return overflow ? nil : count
  }

  /// Whether an inline ezm7 row's 16 bytes can only be the rewrite's offset and length:
  /// `ezm7Encode`'s payload is a 4-byte exponents size, the zipped exponents, then a byte per
  /// value, so it's never 16 bytes for more than 12 values; and the rewrite only moves tensors
  /// with more than one axis over 1 (`TensorData.makeExternalData`), in 16F.
  static func mayBeEzm7Pointer(_ row: Row) -> Bool {
    guard row.payloadBytes == 16, row.external != nil, row.datatype == float16Type,
          row.dimensions.filter({ $0 > 1 }).count > 1, let count = elementCount(row.dimensions)
    else { return false }
    return count > 12
  }

  /// What `row` becomes, or why it can't be mended. `externalBytes` is the size of `-tensordata`,
  /// nil when there's none; `ezm7Header` reads the Int32 at an offset in it (ezm7's compressed
  /// exponents size).
  static func fix(for row: Row, externalBytes: Int64?, ezm7Header: (UInt64) -> Int32?) -> Result<Fix, RepairError> {
    let unexpected = RepairError.unexpectedRow(row.name)
    func pointsIntoStore(_ external: Row.Pointer, length: UInt64?) -> Result<Void, RepairError> {
      guard let externalBytes else { return .failure(.missingExternalStore) }
      guard length.map({ external.length == $0 }) ?? true, external.length > 0,
            !external.offset.addingReportingOverflow(external.length).overflow,
            external.offset + external.length <= UInt64(max(externalBytes, 0))
      else { return .failure(.wrongSize(row.name)) }
      return .success(())
    }
    switch row.damage {
    case .ezm7NotMarkedExternal:
      guard mayBeEzm7Pointer(row), let external = row.external, let count = elementCount(row.dimensions)
      else { return .failure(unexpected) }
      if case .failure(let error) = pointsIntoStore(external, length: nil) { return .failure(error) }
      guard external.offset % externalAlignment == 0, external.length >= UInt64(count) + 4,
            let zipped = ezm7Header(external.offset), zipped >= 0,
            UInt64(zipped) + 4 + UInt64(count) == external.length
      else { return .failure(.wrongSize(row.name)) }
      return .success(Fix(type: ((ezm7Identifier | externalIdentifier) << 32) | (row.type & 0xFFFF_FFFF), datatype: row.datatype))
    case .rawQX:
      let identifier = row.identifier
      let datatype = row.datatype & 0xFFFF_FFFF
      let reserved = (row.datatype >> 32) & 0xFFFF_FFFF
      // QX row-wise int8 over 16F (what the H3 Image install writes), rotated: never stored this
      // way on purpose, since the rotation lives in the codec's identifier, not the stored type.
      guard identifier == 0 || identifier == externalIdentifier,
            datatype & 0xFF000 == qxType, datatype & 0xF00 == rowwiseSubtype,
            (datatype & 0xFF) << 12 == float16Type, reserved == hadamard256Reserved,
            // Only rotated rows of whole 256-value blocks can have that reserved.
            let rowLength = row.dimensions.last, rowLength % 256 == 0,
            let expected = payloadBytes(row.dimensions)
      else { return .failure(unexpected) }
      if identifier == externalIdentifier {
        guard let external = row.external, row.payloadBytes == 16 else { return .failure(unexpected) }
        if case .failure(let error) = pointsIntoStore(external, length: UInt64(expected)) { return .failure(error) }
      } else {
        guard row.payloadBytes == expected else { return .failure(.wrongSize(row.name)) }
      }
      let newIdentifier = i8xIdentifier | hadamardIdentifier | (identifier & externalIdentifier)
      return .success(Fix(type: (newIdentifier << 32) | (row.type & 0xFFFF_FFFF), datatype: float16Type))
    }
  }

  /// The fixes for all of `rows`, or why the file can't be mended.
  static func fixes(for rows: [Row], externalBytes: Int64?, ezm7Header: (UInt64) -> Int32?) -> Result<[Fix], RepairError> {
    // Raw QX rows in -tensordata mean the rewrite ran twice; the second time re-encoded the ezm7
    // rows from their 16 bytes, so their weights are gone (see the type's comment).
    if let lost = rows.first(where: { $0.damage == .ezm7NotMarkedExternal }),
       rows.contains(where: { $0.damage == .rawQX && $0.identifier == externalIdentifier })
    {
      return .failure(.weightsLost(lost.name))
    }
    var fixes: [Fix] = []
    for row in rows {
      switch fix(for: row, externalBytes: externalBytes, ezm7Header: ezm7Header) {
      case .failure(let error): return .failure(error)
      case .success(let fix): fixes.append(fix)
      }
    }
    return .success(fixes)
  }

  enum RepairError: Error, Equatable, CustomStringConvertible {
    case unexpectedRow(String)
    case wrongSize(String)
    case missingExternalStore
    case weightsLost(String)
    case busy
    /// A journal from a write that never finished (`SQLITE_READONLY_ROLLBACK`).
    case hotJournal
    case readOnly
    case sqlite(String)

    var description: String {
      switch self {
      case .unexpectedRow(let name): "\(name) isn't stored the way the rewrite breaks tensors"
      case .wrongSize(let name): "\(name)'s data isn't the size its shape needs"
      case .missingExternalStore: "its -tensordata file is missing"
      case .weightsLost(let name): "the rewrite ran twice and re-encoded \(name) from its offset, so its weights are lost"
      case .busy: "another connection holds the file"
      case .readOnly: "the file can't be written"
      case .hotJournal: "a write to it never finished"
      case .sqlite(let message): message
      }
    }
  }

  /// Mends the model file at `path` if the rewrite broke it; see the type's comment. Call it only in
  /// the engine's turn (`GenerationEngine`), never beside a run that's loading: this uses the
  /// system's SQLite and the engine its own, and closing this connection drops the process's POSIX
  /// locks on the file, including any the engine's SQLite holds while it reads. Between runs the
  /// engine has no read open on a model file, so nothing is lost then.
  /// `rollsBackHotJournal`: whether a journal left beside the file may be rolled back, which any
  /// read-write open does: only when the caller knows the app isn't writing the file. Apple's
  /// SQLite reads such a file read-only as if rolled back; a build that refuses instead
  /// (`SQLITE_READONLY_ROLLBACK`) gets one read-write open, then the file is looked at again. A file
  /// that needs mending is opened read-write only then, too.
  static func repairIfNeeded(at path: String, allowsWrites: Bool = true, rollsBackHotJournal: Bool = true) -> Outcome {
    guard FileManager.default.fileExists(atPath: path) else { return .unavailable }
    let rawQX = mayHoldRawQX(path)
    let name = (path as NSString).lastPathComponent
    func outcome(_ error: RepairError) -> Outcome {
      switch error {
      case .busy:
        return .busy
      case .readOnly:
        Log.library.error("Model file \(name, privacy: .public) needs mending but can't be written")
        return .readOnly
      case .hotJournal:
        // Not rolled back (the app may be writing it, or the caller can't write): tried again.
        return .busy
      case .sqlite(let message):
        // Not about the file's shape (an I/O error, a file being written): tried again next time.
        Log.library.error("Model file \(name, privacy: .public) couldn't be checked: \(message, privacy: .public)")
        return .failed(message)
      default:
        Log.library.error("Model file \(name, privacy: .public) left as it was: \(error.description, privacy: .public)")
        return .unrepairable(error.description)
      }
    }
    let externalPath = path + "-tensordata"
    let externalBytes = (try? FileManager.default.attributesOfItem(atPath: externalPath)[.size] as? Int64) ?? nil
    let externalFile = FileHandle(forReadingAtPath: externalPath)
    defer { try? externalFile?.close() }

    // Looked at read-only first: most files have nothing to mend, and a read-only connection never
    // rolls back another connection's journal. The app's own importers write through ccv's SQLite,
    // whose locks this one can't see; a read-write connection would take their unfinished write's
    // journal for a crashed one and roll it back. Read-only, that fails instead (`.hotJournal`),
    // and is rolled back only when the caller knows the app isn't writing the file.
    func look() -> (Result<Bool, RepairError>, Result<[Row], RepairError>)? {
      var reader: OpaquePointer?
      guard sqlite3_open_v2(path, &reader, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let reader else {
        sqlite3_close(reader)
        return nil
      }
      defer { sqlite3_close(reader) }
      sqlite3_busy_timeout(reader, 250)
      let table = hasTable("tensors", reader)
      return (table, (try? table.get()) == true ? brokenRows(reader, rawQX: rawQX) : .success([]))
    }
    guard var result = look() else { return .unavailable }
    let isHot = { (result: (Result<Bool, RepairError>, Result<[Row], RepairError>)) in
      if case .failure(.hotJournal) = result.0 { return true }
      if case .failure(.hotJournal) = result.1 { return true }
      return false
    }
    if isHot(result), allowsWrites, rollsBackHotJournal {
      // Opening it read-write and reading rolls the journal back; then look again.
      var database: OpaquePointer?
      if sqlite3_open_v2(path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let database {
        sqlite3_busy_timeout(database, 250)
        sqlite3_exec(database, "SELECT count(*) FROM sqlite_master", nil, nil, nil)
        Log.library.notice("Model file \(name, privacy: .public) had a journal from an unfinished write; rolled back")
      }
      sqlite3_close(database)
      guard let again = look() else { return .unavailable }
      result = again
    }
    let (table, looked) = result
    let found: [Row]
    switch (table, looked) {
    case (.failure(let error), _), (_, .failure(let error)): return outcome(error)
    case (.success(false), _): return .notApplicable
    case (.success(true), .success(let rows)): found = rows
    }
    guard !found.isEmpty else { return .clean }
    switch fixes(for: found, externalBytes: externalBytes, ezm7Header: { Self.header(externalFile, $0) }) {
    case .failure(let error): return outcome(error)
    case .success: break
    }
    // A scripted run outside a temporary folder: checked like a repair would be, nothing written.
    guard allowsWrites else { return .needsRepair(found.count) }
    // A read-write open rolls back a journal beside the file; while the app may be writing it,
    // that could be its own write's (see above), so not now.
    guard rollsBackHotJournal || !FileManager.default.fileExists(atPath: path + "-journal") else { return .busy }

    // Mending: read-write but never create, and no journal mode change (s4nnc's stores use the
    // default rollback journal).
    var database: OpaquePointer?
    guard sqlite3_open_v2(path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let database else {
      sqlite3_close(database)
      return .unavailable
    }
    defer { sqlite3_close(database) }
    // Short: this runs before a generation, and another writer means another app is rewriting the
    // file, which takes minutes, not moments.
    sqlite3_busy_timeout(database, 250)
    // SQLite opens a file it can't write read-only without saying so.
    guard sqlite3_db_readonly(database, "main") != 1 else { return outcome(.readOnly) }
    // BEGIN IMMEDIATE takes the write lock now, so no other writer (another app's engine
    // rewriting the file) can come between the check and the change.
    guard sqlite3_exec(database, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else {
      return outcome(writeError(database))
    }
    func rollBack(_ result: Outcome) -> Outcome {
      sqlite3_exec(database, "ROLLBACK", nil, nil, nil)
      return result
    }
    // Again inside the transaction: what's there now is what gets changed.
    let rows: [Row]
    switch brokenRows(database, rawQX: rawQX) {
    case .failure(let error): return rollBack(outcome(error))
    case .success(let found): rows = found
    }
    guard !rows.isEmpty else { return rollBack(.clean) }
    let fixes: [Fix]
    switch Self.fixes(for: rows, externalBytes: externalBytes, ezm7Header: { Self.header(externalFile, $0) }) {
    case .failure(let error): return rollBack(outcome(error))
    case .success(let found): fixes = found
    }
    var update: OpaquePointer?
    guard sqlite3_prepare_v2(
      database, "UPDATE tensors SET type = ?1, datatype = ?2 WHERE name = ?3 AND type = ?4 AND datatype = ?5", -1,
      &update, nil
    ) == SQLITE_OK
    else { return rollBack(outcome(.sqlite(message(database)))) }
    defer { sqlite3_finalize(update) }
    for (row, fix) in zip(rows, fixes) {
      sqlite3_reset(update)
      sqlite3_bind_int64(update, 1, fix.type)
      sqlite3_bind_int64(update, 2, fix.datatype)
      sqlite3_bind_text(update, 3, row.name, -1, sqliteTransient)
      sqlite3_bind_int64(update, 4, row.type)
      sqlite3_bind_int64(update, 5, row.datatype)
      guard sqlite3_step(update) == SQLITE_DONE, sqlite3_changes(database) == 1 else {
        let error = writeError(database)
        return rollBack(outcome(error == .sqlite(message(database)) ? .sqlite("\(row.name): \(message(database))") : error))
      }
    }
    guard sqlite3_exec(database, "COMMIT", nil, nil, nil) == SQLITE_OK else {
      return rollBack(outcome(writeError(database)))
    }
    let qx = rows.filter { $0.damage == .rawQX }
    let inStore = qx.filter { $0.external != nil }.count
    let ezm7 = rows.count - qx.count
    Log.library.notice(
      "Repaired model file \(name, privacy: .public): \(qx.count) 8-bit SH tensors (\(inStore) in -tensordata) given back their i8x codec, \(ezm7) ezm7 tensors marked external")
    return .repaired(rows.count)
  }

  /// The rows with one of the rewrite's shapes: no codec (identifier 0, or only the external bit)
  /// and a QX type, or inline ezm7 whose data is 16 bytes.
  static func brokenRows(_ database: OpaquePointer, rawQX: Bool) -> Result<[Row], RepairError> {
    var select: OpaquePointer?
    // length() of a blob comes from its header; overflow pages aren't read.
    let rawQXRows = rawQX ? "((datatype & 1044480) = 262144 AND ((type >> 32) & 4294967295) IN (0, 268435456)) OR " : ""
    let query = """
    SELECT name, type, format, datatype, dim, length(data), CASE WHEN length(data) = 16 THEN data END FROM tensors
    WHERE \(rawQXRows)(((type >> 32) & 4294967295) = 1297 AND length(data) = 16)
    """
    guard sqlite3_prepare_v2(database, query, -1, &select, nil) == SQLITE_OK else {
      return .failure(readFailure(database))
    }
    defer { sqlite3_finalize(select) }
    var rows: [Row] = []
    while true {
      let step = sqlite3_step(select)
      if step == SQLITE_DONE { break }
      guard step == SQLITE_ROW else { return .failure(readFailure(database)) }
      let name = sqlite3_column_text(select, 0).map { String(cString: $0) } ?? ""
      var dimensions: [Int] = []
      if let blob = sqlite3_column_blob(select, 4) {
        // `ccv_nnc_tensor_param_t.dim`: Int32s, as many as `ccv_nnc_tensor_nd` counts before a 0.
        let count = Int(sqlite3_column_bytes(select, 4)) / MemoryLayout<Int32>.size
        let values = UnsafeRawBufferPointer(start: blob, count: count * MemoryLayout<Int32>.size)
        for index in 0..<count {
          let value = Int(Int32(littleEndian: values.loadUnaligned(fromByteOffset: index * 4, as: Int32.self)))
          guard value != 0 else { break }
          dimensions.append(value)
        }
      }
      var external: Row.Pointer?
      if sqlite3_column_bytes(select, 6) == 16, let blob = sqlite3_column_blob(select, 6) {
        let bytes = UnsafeRawBufferPointer(start: blob, count: 16)
        external = Row.Pointer(
          offset: UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: 0, as: UInt64.self)),
          length: UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: 8, as: UInt64.self)))
      }
      let row = Row(
        name: name, type: sqlite3_column_int64(select, 1), format: sqlite3_column_int64(select, 2),
        datatype: sqlite3_column_int64(select, 3), dimensions: dimensions,
        payloadBytes: Int(sqlite3_column_int64(select, 5)), external: external)
      // An inline ezm7 payload of a few values can be 16 bytes too: only a matrix of more values
      // than 16 bytes can hold (`mayBeEzm7Pointer`) is one the rewrite left pointing outside.
      if row.damage == .ezm7NotMarkedExternal, !mayBeEzm7Pointer(row) { continue }
      rows.append(row)
    }
    // A payload too big for one blob continues in tensor_splits (`_ccv_nnc_tensor_io_write_splits`),
    // which ccv reads only for rows with the split flag: parts left from an earlier write of the
    // same name don't count.
    let split = rows.indices.filter { rows[$0].format & splitFormat != 0 }
    if !split.isEmpty {
      var splits: OpaquePointer?
      guard sqlite3_prepare_v2(
        database, "SELECT COALESCE(SUM(length(data)), 0) FROM tensor_splits WHERE name = ?1", -1, &splits, nil
      ) == SQLITE_OK
      else { return .failure(readFailure(database)) }
      defer { sqlite3_finalize(splits) }
      for index in split {
        sqlite3_reset(splits)
        sqlite3_bind_text(splits, 1, rows[index].name, -1, sqliteTransient)
        guard sqlite3_step(splits) == SQLITE_ROW else { return .failure(readFailure(database)) }
        rows[index].payloadBytes += Int(sqlite3_column_int64(splits, 0))
      }
    }
    return .success(rows)
  }

  /// The Int32 at `offset` in `-tensordata`: an ezm7 payload's compressed exponents size.
  private static func header(_ file: FileHandle?, _ offset: UInt64) -> Int32? {
    guard let file, (try? file.seek(toOffset: offset)) != nil, let bytes = try? file.read(upToCount: 4), bytes.count == 4
    else { return nil }
    return bytes.withUnsafeBytes { Int32(littleEndian: $0.loadUnaligned(as: Int32.self)) }
  }

  private static func hasTable(_ table: String, _ database: OpaquePointer) -> Result<Bool, RepairError> {
    var select: OpaquePointer?
    // Not a database at all (`SQLITE_NOTADB`) is no tensor store; any other failure (I/O, a
    // corrupt file, busy) says nothing about it.
    func failure() -> Result<Bool, RepairError> {
      sqlite3_errcode(database) & 0xFF == SQLITE_NOTADB ? .success(false) : .failure(readFailure(database))
    }
    guard sqlite3_prepare_v2(database, "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?1", -1, &select, nil) == SQLITE_OK
    else { return failure() }
    defer { sqlite3_finalize(select) }
    sqlite3_bind_text(select, 1, table, -1, sqliteTransient)
    switch sqlite3_step(select) {
    case SQLITE_ROW: return .success(true)
    case SQLITE_DONE: return .success(false)
    default: return failure()
    }
  }

  /// What a failed write means: busy, can't be written (`SQLITE_READONLY`; `SQLITE_CANTOPEN` or
  /// `SQLITE_PERM` when the rollback journal can't be made beside the file), or another error.
  private static func writeError(_ database: OpaquePointer) -> RepairError {
    if isBusy(database) { return .busy }
    if [SQLITE_READONLY, SQLITE_CANTOPEN, SQLITE_PERM].contains(sqlite3_errcode(database) & 0xFF) { return .readOnly }
    return .sqlite(message(database))
  }

  /// What a failed read means: busy when another connection holds the file or is part way through
  /// a write (`SQLITE_READONLY_ROLLBACK`: a read-only connection won't roll back its journal),
  /// else an SQLite error.
  private static func readFailure(_ database: OpaquePointer) -> RepairError {
    // SQLITE_READONLY_ROLLBACK, (SQLITE_READONLY | (3 << 8)): Swift doesn't import the macro.
    if sqlite3_extended_errcode(database) == 776 { return .hotJournal }
    if isBusy(database) || sqlite3_errcode(database) & 0xFF == SQLITE_READONLY { return .busy }
    return .sqlite(message(database))
  }

  private static func isBusy(_ database: OpaquePointer) -> Bool {
    let code = sqlite3_errcode(database) & 0xFF
    return code == SQLITE_BUSY || code == SQLITE_LOCKED
  }

  private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

  private static func message(_ database: OpaquePointer?) -> String {
    database.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? "unknown SQLite error"
  }
}
