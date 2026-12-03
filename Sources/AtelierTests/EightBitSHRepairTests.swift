@testable import Atelier
@preconcurrency import Diffusion
import Foundation
@preconcurrency import NNC
import SQLite3
import Testing

/// Mending SH copies the engine's external-store rewrite broke before Atelier's s4nnc fixed its
/// encoders (`EightBitSHRepair`). The broken files are made from a sound rewrite the way the
/// unfixed one left them (checked against it, and against the user's own broken file): 8-bit SH
/// matrices stored as raw QX tensors (in the file after the first rewrite, in `-tensordata` after
/// the next), and ezm7 matrices in `-tensordata` without the external bit. The store has the shapes
/// of a real H3 Image copy that matter: rotated matrices, and a matrix whose rows don't divide into
/// 256 (`proj_in`), which the ezm7 fallback writes.
struct EightBitSHRepairTests {
  /// What a mended file must give back, each way the engine reads it (JIT off: CPU decode; JIT
  /// on: fread, mmap and on-demand reads from `-tensordata`): a rotated matrix's payload and flag,
  /// kept quantized, and every matrix's values.
  private struct Snapshot: Equatable {
    var columns: [String: [Int64]]
    var packed: [String: Data]
    var reserved: [String: Int32]
    var dense: [String: [Float]]

    func sameReads(as other: Snapshot) -> Bool {
      packed == other.packed && reserved == other.reserved && dense == other.dense
    }
  }

  private static let rotated = ["t-x_q-0-0", "t-x_k-0-0"]
  private static let odd = "t-proj_in-0-0"

  /// A small 8-bit SH store as the H3 Image install writes one: two rotated matrices, an odd-width
  /// matrix (ezm7), a vector, an FP16 matrix and a palettized one.
  private static func makeStore(in folder: URL, name: String = "model_i8xh.ckpt", oddMatrix: Bool = true) -> String {
    let path = folder.appendingPathComponent(name).path
    func tensor(_ rows: Int, _ columns: Int, _ seed: Int) -> Tensor<Float16> {
      Tensor<Float16>((0..<(rows * columns)).map { Float16(sin(Float($0 * 13 + seed) * 0.07) + Float($0 % columns == seed ? 3 : 0)) }, .CPU, .NC(rows, columns))
    }
    DynamicGraph().openStore(path) { store in
      // Big enough that the matrices outweigh everything else, as in a real file: after the first
      // unfixed rewrite the file is still bigger than its -tensordata, so the next load rewrites again.
      store.write(rotated[0], tensor: tensor(64, 2048, 1), codec: [.i8x(.hadamard256), .ezm7])
      store.write(rotated[1], tensor: tensor(8, 512, 2), codec: [.i8x(.hadamard256), .ezm7])
      if oddMatrix { store.write(odd, tensor: tensor(16, 96, 5), codec: [.i8x(.hadamard256), .ezm7]) }
      store.write("t-x_norm1-0-0", tensor: Tensor<Float16>((0..<512).map { Float16(Float($0) / 512) }, .CPU, .C(512)), codec: .ezm7)
      store.write("t-proj_out-0-0", tensor: tensor(4, 64, 3))
      store.write("t-x_ada_ln_0-0-0", tensor: tensor(16, 64, 4), codec: [.q8p, .ezm7])
    }
    return path
  }

  private static func withDatabase<T>(_ path: String, _ body: (OpaquePointer) throws -> T) throws -> T {
    var database: OpaquePointer?
    guard sqlite3_open_v2(path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let database else {
      sqlite3_close(database)
      throw CocoaError(.fileReadUnknown)
    }
    defer { sqlite3_close(database) }
    return try body(database)
  }

  private static func columns(_ path: String) throws -> [String: [Int64]] {
    try withDatabase(path) { database in
      var select: OpaquePointer?
      sqlite3_prepare_v2(database, "SELECT name, type, datatype, length(data) FROM tensors", -1, &select, nil)
      defer { sqlite3_finalize(select) }
      var columns: [String: [Int64]] = [:]
      while sqlite3_step(select) == SQLITE_ROW {
        columns[String(cString: sqlite3_column_text(select, 0))] = (1...3).map { sqlite3_column_int64(select, $0) }
      }
      return columns
    }
  }

  private static func identifier(_ path: String, _ name: String) throws -> Int64? {
    try columns(path)[name].map { ($0[0] >> 32) & 0xFFFF_FFFF }
  }

  private static func execute(_ path: String, _ sql: String) throws {
    try withDatabase(path) { database in
      guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
    }
  }

  private static func snapshot(_ path: String) throws -> Snapshot {
    var result = try Snapshot(columns: columns(path), packed: [:], reserved: [:], dense: [:])
    let graph = DynamicGraph()
    graph.openStore(path, flags: .readOnly, externalStore: TensorData.externalStore(filePath: path)) { store in
      for key in rotated + [odd] {
        guard let codec = store.codec(for: key)?.subtracting(.externalData) else { continue }
        for (label, read) in [
          ("CPU", codec.union(.externalData)), ("fread", codec.union([.jit, .externalData])),
          ("mmap", codec.union([.jit, .externalData(.mmap)])), ("on demand", codec.union([.jit, .externalOnDemand])),
        ] {
          guard let tensor = store.read(key, codec: read) else { continue }
          if tensor.cTensor.pointee.info.datatype & 0xFF000 == 0x40000 {
            result.reserved[key + " " + label] = tensor.cTensor.pointee.info.reserved
            if label == "fread" {
              let count = tensor.shape.reduce(1, *)
              let bytes = ((count + 127) & -128) + (count / tensor.shape[tensor.shape.count - 1]) * 2
              result.packed[key] = Data(bytes: tensor.cTensor.pointee.data.u8, count: bytes)
            }
          } else if label != "on demand" {
            let values = Tensor<Float>(from: Tensor<Float16>(tensor))
            result.dense[key + " " + label] = values.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
          }
        }
      }
    }
    return result
  }

  private static func folder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("EightBitSHRepairTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
  }

  /// The pointer a row in -tensordata holds.
  private static func pointer(_ path: String, _ name: String) throws -> (offset: UInt64, length: Int) {
    try withDatabase(path) { database in
      var select: OpaquePointer?
      sqlite3_prepare_v2(database, "SELECT data FROM tensors WHERE name = ?1", -1, &select, nil)
      defer { sqlite3_finalize(select) }
      sqlite3_bind_text(select, 1, name, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
      guard sqlite3_step(select) == SQLITE_ROW, sqlite3_column_bytes(select, 0) == 16 else { throw CocoaError(.fileReadCorruptFile) }
      let bytes = UnsafeRawBufferPointer(start: sqlite3_column_blob(select, 0), count: 16)
      return (bytes.loadUnaligned(fromByteOffset: 0, as: UInt64.self), Int(bytes.loadUnaligned(fromByteOffset: 8, as: UInt64.self)))
    }
  }

  private static let rawQXDatatype = "(256 << 32) | 264480" // reserved Hadamard-256; CCV_QX | ROWWISE | 16F

  /// What the unfixed first rewrite left: the rotated matrices raw in the file itself, and the
  /// ezm7 matrix in -tensordata without the external bit.
  private static func firstRewrite(_ path: String) throws {
    TensorData.makeExternalData(for: path, graph: DynamicGraph())
    let store = try FileHandle(forReadingFrom: URL(fileURLWithPath: path + "-tensordata"))
    defer { try? store.close() }
    for name in rotated {
      let (offset, length) = try pointer(path, name)
      try store.seek(toOffset: offset)
      let payload = try #require(try store.read(upToCount: length))
      try withDatabase(path) { database in
        var update: OpaquePointer?
        sqlite3_prepare_v2(database, "UPDATE tensors SET type = type & 4294967295, datatype = \(rawQXDatatype), data = ?1 WHERE name = ?2", -1, &update, nil)
        defer { sqlite3_finalize(update) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        _ = payload.withUnsafeBytes { sqlite3_bind_blob(update, 1, $0.baseAddress, Int32(length), transient) }
        sqlite3_bind_text(update, 2, name, -1, transient)
        guard sqlite3_step(update) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
      }
    }
    try execute(path, "UPDATE tensors SET type = (1297 << 32) | (type & 4294967295) WHERE ((type >> 32) & 4294967295) = \(0x1000_0511)")
  }

  /// What the next unfixed rewrite leaves: the raw rotated matrices moved out (identifier
  /// 0x1000_0000), and the ezm7 matrix still without the external bit (its weights, in a real file,
  /// now garbage).
  private static func secondRewrite(_ path: String) throws {
    TensorData.makeExternalData(for: path, graph: DynamicGraph())
    try execute(path, """
    UPDATE tensors SET type = (268435456 << 32) | (type & 4294967295), datatype = \(rawQXDatatype)
    WHERE ((type >> 32) & 4294967295) = \(0x118A_1E9B)
    """)
    try execute(path, "UPDATE tensors SET type = (1297 << 32) | (type & 4294967295) WHERE ((type >> 32) & 4294967295) = \(0x1000_0511)")
  }

  private static func contents(_ path: String) -> [Data?] {
    [path, path + "-tensordata", path + "-journal"].map { FileManager.default.contents(atPath: $0) }
  }

  /// After the first rewrite: the rotated matrices get their codec back, the ezm7 matrix its
  /// external bit, and every read gives what the file gave before it was rewritten. The next JIT
  /// load's rewrite (now sound) keeps it so.
  @Test func mendsTheFirstRewrite() throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let path = Self.makeStore(in: folder)
    let before = try Self.snapshot(path)
    #expect(before.reserved.count == 6 && before.reserved.values.allSatisfy { $0 == 0x100 })
    #expect(before.dense.keys.contains(Self.odd + " fread"))
    try Self.firstRewrite(path)
    #expect(try Self.identifier(path, Self.odd) == 0x511)
    #expect(try Self.identifier(path, Self.rotated[0]) == 0)
    // A part left in tensor_splits from an earlier write of a row without the split flag doesn't
    // count toward its size (ccv doesn't read it).
    try Self.execute(path, """
    CREATE TABLE IF NOT EXISTS tensor_splits (name TEXT, part INTEGER, data BLOB, PRIMARY KEY (name, part));
    INSERT INTO tensor_splits VALUES ('\(Self.rotated[1])', 1, x'00112233');
    """)
    #expect(EightBitSHRepair.repairIfNeeded(at: path) == .repaired(3))
    #expect(try Self.identifier(path, Self.odd) == 0x1000_0511)
    #expect(try Self.snapshot(path).sameReads(as: before))
    #expect(EightBitSHRepair.repairIfNeeded(at: path) == .clean)
    #expect(!FileManager.default.fileExists(atPath: path + "-journal"))
    if TensorData.externalStoreExists(filePath: path) { TensorData.makeCompactStore(for: path, graph: DynamicGraph()) }
    TensorData.makeExternalData(for: path, graph: DynamicGraph())
    #expect(try Self.identifier(path, Self.rotated[0]) == 0x118A_1E9B)
    #expect(try Self.snapshot(path).sameReads(as: before))
    #expect(EightBitSHRepair.repairIfNeeded(at: path) == .clean)
  }

  /// After the second rewrite of a copy with no ezm7 matrices: the rotated matrices, now in
  /// -tensordata, get their codec back; -tensordata isn't touched.
  @Test func mendsTheSecondRewriteWithoutEzm7Matrices() throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let path = Self.makeStore(in: folder, oddMatrix: false)
    let inline = try Self.snapshot(path)
    TensorData.makeExternalData(for: path, graph: DynamicGraph())
    let before = try Self.snapshot(path)
    #expect(before.sameReads(as: inline))
    try Self.secondRewrite(path)
    let tensorData = FileManager.default.contents(atPath: path + "-tensordata")
    #expect(EightBitSHRepair.repairIfNeeded(at: path) == .repaired(2))
    #expect(try Self.snapshot(path) == before)
    #expect(FileManager.default.contents(atPath: path + "-tensordata") == tensorData)
    #expect(EightBitSHRepair.repairIfNeeded(at: path) == .clean)
  }

  /// After the second rewrite of a copy with an ezm7 matrix (every H3 Image copy: its proj_in),
  /// that matrix was decoded from its offset and length and written back as garbage, and the first
  /// rewrite's -tensordata is gone: the user's own broken file. Reported, not touched.
  @Test func refusesTheSecondRewriteWithEzm7Matrices() throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let path = Self.makeStore(in: folder)
    try Self.secondRewrite(path)
    let contents = Self.contents(path)
    #expect(EightBitSHRepair.repairIfNeeded(at: path) == .unrepairable(EightBitSHRepair.RepairError.weightsLost(Self.odd).description))
    #expect(Self.contents(path) == contents)
  }

  /// Any model file gets its ezm7 matrices marked external (Draw Things' downloads the engine
  /// rewrote, 6-bit SH copies), but raw QX rows are taken only in 8-bit SH files, the one format
  /// whose rewrite left them; a sound file isn't written to at all.
  @Test func mendsEzm7InAnyFileAndRawQXOnlyIn8BitSH() throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let other = Self.makeStore(in: folder, name: "model_i6xh.ckpt")
    let before = try Self.snapshot(other)
    try Self.firstRewrite(other)
    let rawQX = try Self.columns(other).filter { Self.rotated.contains($0.key) }
    #expect(EightBitSHRepair.repairIfNeeded(at: other) == .repaired(1))
    #expect(try Self.identifier(other, Self.odd) == 0x1000_0511)
    #expect(try Self.columns(other).filter { Self.rotated.contains($0.key) } == rawQX)
    #expect(try Self.snapshot(other).dense.filter { $0.key.hasPrefix(Self.odd) } == before.dense.filter { $0.key.hasPrefix(Self.odd) })
    #expect(EightBitSHRepair.repairIfNeeded(at: other) == .clean)

    let sound = Self.makeStore(in: folder)
    TensorData.makeExternalData(for: sound, graph: DynamicGraph())
    let soundContents = Self.contents(sound)
    let date = try FileManager.default.attributesOfItem(atPath: sound)[.modificationDate] as? Date
    #expect(EightBitSHRepair.repairIfNeeded(at: sound) == .clean)
    #expect(Self.contents(sound) == soundContents)
    #expect(try FileManager.default.attributesOfItem(atPath: sound)[.modificationDate] as? Date == date)

    let notAStore = folder.appendingPathComponent("text_i8xh.ckpt")
    try Data("not a database".utf8).write(to: notAStore)
    #expect(EightBitSHRepair.repairIfNeeded(at: notAStore.path) == .notApplicable)
    // Missing (an unmounted drive): not looked at, so looked at again once it's back.
    #expect(EightBitSHRepair.repairIfNeeded(at: folder.appendingPathComponent("missing_i8xh.ckpt").path) == .unavailable)
  }

  /// Which formats write a matrix whose rows don't divide into 256 (H3 Image's proj_in) with the
  /// ezm7 fallback: only the Hadamard ones. Plain Q4_K (4-bit S) and row-wise int8 (8-bit S) pad
  /// uneven rows.
  @Test func onlyHadamardFormatsWriteEzm7Matrices() throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let path = folder.appendingPathComponent("formats.ckpt").path
    let proj = Tensor<Float16>((0..<(5376 * 96)).map { Float16(sin(Float($0) * 0.01)) }, .CPU, .NC(5376, 96))
    var codecs: [MOSSImporter.EightBit: DynamicGraph.Store.Codec] = [:]
    DynamicGraph().openStore(path) { store in
      for format in MOSSImporter.EightBit.allCases {
        store.write("\(format)", tensor: proj, codec: format.matrixCodec)
        codecs[format] = store.codec(for: "\(format)")
      }
    }
    for format in MOSSImporter.EightBit.allCases {
      let isHadamard = format == .rowwise8BitHadamard || format == .rowwise6BitHadamard
      #expect((codecs[format] == .ezm7) == isHadamard, "\(format.title): \(String(describing: codecs[format]?.rawValue))")
    }
  }

  /// Anything not exactly the rewrite's damage leaves the whole file as it was.
  @Test func refusesWhatItDoesNotRecognize() throws {
    let cases: [(String, Bool, String)] = [
      // A raw QX row with another reserved.
      ("other reserved", false, "UPDATE tensors SET datatype = (512 << 32) | 264480 WHERE name = 't-x_k-0-0'"),
      // A payload that isn't the size its shape needs.
      ("short payload", false, "UPDATE tensors SET data = substr(data, 1, 100) WHERE name = 't-x_k-0-0'"),
      // An ezm7 pointer whose length doesn't match the payload's header.
      ("ezm7 length", false, "UPDATE tensors SET data = unhex(hex(substr(data, 1, 8)) || '0100000000000000') WHERE name = '\(Self.odd)'"),
      // An ezm7 pointer that isn't at a chunk boundary.
      ("ezm7 offset", false, "UPDATE tensors SET data = unhex('0100000000000000' || hex(substr(data, 9, 8))) WHERE name = '\(Self.odd)'"),
      // An offset past the end of -tensordata.
      ("bad offset", true, "UPDATE tensors SET data = unhex('0000000001000000' || hex(substr(data, 9, 8))) WHERE name = 't-x_k-0-0'"),
    ]
    for (label, second, damage) in cases {
      let folder = try Self.folder()
      defer { try? FileManager.default.removeItem(at: folder) }
      let path = Self.makeStore(in: folder, oddMatrix: !second)
      if second { try Self.secondRewrite(path) } else { try Self.firstRewrite(path) }
      try Self.execute(path, damage)
      let contents = Self.contents(path)
      let outcome = EightBitSHRepair.repairIfNeeded(at: path)
      if label.hasPrefix("ezm7") {
        #expect(outcome == .unrepairable(EightBitSHRepair.RepairError.wrongSize(Self.odd).description), "\(label)")
      }
      guard case .unrepairable = outcome else {
        Issue.record("\(label) was mended")
        continue
      }
      #expect(Self.contents(path) == contents, "\(label)")
    }

    // Rows in -tensordata with no -tensordata to point into.
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let path = Self.makeStore(in: folder, oddMatrix: false)
    try Self.secondRewrite(path)
    try FileManager.default.removeItem(atPath: path + "-tensordata")
    let contents = Self.contents(path)
    #expect(EightBitSHRepair.repairIfNeeded(at: path) == .unrepairable(EightBitSHRepair.RepairError.missingExternalStore.description))
    #expect(Self.contents(path) == contents)
  }

  /// While another connection is writing the file (another app's engine rewriting it), nothing
  /// changes, whether it holds the write lock or has the file locked for reading too.
  @Test func waitsForOtherWriters() throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let path = Self.makeStore(in: folder)
    try Self.firstRewrite(path)
    let broken = try Self.columns(path)
    for lock in ["BEGIN IMMEDIATE", "BEGIN EXCLUSIVE"] {
      try Self.withDatabase(path) { other in
        #expect(sqlite3_exec(other, lock, nil, nil, nil) == SQLITE_OK)
        #expect(EightBitSHRepair.repairIfNeeded(at: path) == .busy, "\(lock)")
        sqlite3_exec(other, "ROLLBACK", nil, nil, nil)
      }
    }
    #expect(try Self.columns(path) == broken)
    #expect(EightBitSHRepair.repairIfNeeded(at: path) == .repaired(3))
  }

  /// A file that needs mending but can't be written (a read-only volume, another user's file)
  /// says so instead of being called damaged, and is left as it was.
  @Test func saysWhenItCantWrite() throws {
    let folder = try Self.folder()
    defer {
      try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
      try? FileManager.default.removeItem(at: folder)
    }
    let path = Self.makeStore(in: folder)
    try Self.firstRewrite(path)
    let contents = Self.contents(path)
    try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: path)
    #expect(EightBitSHRepair.repairIfNeeded(at: path) == .readOnly)
    #expect(Self.contents(path) == contents)
    // Writable file in a folder where the journal can't be made.
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
    try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
    #expect(EightBitSHRepair.repairIfNeeded(at: path) == .readOnly)
    #expect(Self.contents(path) == contents)
  }

  /// A real inline ezm7 payload of a few values can be exactly 16 bytes (seven equal values make
  /// one): it's not a pointer the rewrite left, so a file with one is sound, and one beside real
  /// damage doesn't stop the repair.
  @Test func smallInlineEzm7IsNotDamage() throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    for damaged in [false, true] {
      let path = Self.makeStore(in: folder, name: "small\(damaged)_i8xh.ckpt")
      DynamicGraph().openStore(path) { $0.write("t-small-0-1", tensor: Tensor<Float16>([Float16](repeating: 0, count: 7), .CPU, .C(7)), codec: .ezm7) }
      #expect(try Self.columns(path)["t-small-0-1"].map { [($0[0] >> 32) & 0xFFFF_FFFF, $0[2]] } == [0x511, 16])
      if damaged {
        try Self.firstRewrite(path)
        #expect(try Self.identifier(path, "t-small-0-1") == 0x511)
        #expect(EightBitSHRepair.repairIfNeeded(at: path) == .repaired(3))
      } else {
        let contents = Self.contents(path)
        #expect(EightBitSHRepair.repairIfNeeded(at: path) == .clean)
        #expect(Self.contents(path) == contents)
      }
      var small: Tensor<Float16>?
      DynamicGraph().openStore(path, flags: .readOnly, externalStore: path + "-tensordata") { small = $0.read("t-small-0-1", codec: [.ezm7, .externalData]).map { Tensor<Float16>($0) } }
      #expect(small?.shape == [7])
    }
  }

  /// A journal left by a write that never finished (a crash, a power cut). The read-only look
  /// reads the file as if rolled back and changes nothing; mending (a read-write open, which rolls
  /// it back) waits while the app may be writing the file, and goes ahead otherwise.
  @Test func journalLeftByAnUnfinishedWrite() throws {
    for broken in [false, true] {
      let folder = try Self.folder()
      defer { try? FileManager.default.removeItem(at: folder) }
      let source = Self.makeStore(in: folder, name: "source_i8xh.ckpt")
      let before = try Self.snapshot(source)
      if broken { try Self.firstRewrite(source) }
      let crashed = folder.appendingPathComponent("crashed_i8xh.ckpt").path
      try Self.withDatabase(source) { database in
        // A tiny cache spills the changed pages to the file, so the journal is written and synced
        // first, as in a long write cut short.
        sqlite3_exec(database, "PRAGMA cache_size = 1", nil, nil, nil)
        #expect(sqlite3_exec(database, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK)
        #expect(sqlite3_exec(database, "UPDATE tensors SET format = format + 1", nil, nil, nil) == SQLITE_OK)
        // The file and its journal as a crash right now would leave them.
        try FileManager.default.copyItem(atPath: source, toPath: crashed)
        try FileManager.default.copyItem(atPath: source + "-journal", toPath: crashed + "-journal")
        if FileManager.default.fileExists(atPath: source + "-tensordata") {
          try FileManager.default.copyItem(atPath: source + "-tensordata", toPath: crashed + "-tensordata")
        }
        sqlite3_exec(database, "ROLLBACK", nil, nil, nil)
      }
      let contents = Self.contents(crashed)
      #expect(contents[2] != nil)
      #expect(EightBitSHRepair.repairIfNeeded(at: crashed, rollsBackHotJournal: false) == (broken ? EightBitSHRepair.Outcome.busy : .clean))
      #expect(Self.contents(crashed) == contents, "broken \(broken)")
      #expect(EightBitSHRepair.repairIfNeeded(at: crashed) == (broken ? EightBitSHRepair.Outcome.repaired(3) : .clean))
      if broken { #expect(!FileManager.default.fileExists(atPath: crashed + "-journal")) }
      #expect(try Self.snapshot(crashed).sameReads(as: before), "broken \(broken)")
    }
  }

  @Test func fixFollowsTheEncoders() {
    let noHeader: (UInt64) -> Int32? = { _ in nil }
    let shape = [8, 512]
    let bytes = ((8 * 512 + 127) & -128) + 8 * 2
    let inline = EightBitSHRepair.Row(
      name: "w", type: 1, datatype: (0x100 << 32) | 0x40920, dimensions: shape, payloadBytes: bytes, external: nil)
    #expect(EightBitSHRepair.fix(for: inline, externalBytes: nil, ezm7Header: noHeader) == .success(.init(type: (0x018A_1E9B << 32) | 1, datatype: 0x20000)))
    var external = inline
    external.type = (0x1000_0000 << 32) | 1
    external.payloadBytes = 16
    external.external = .init(offset: 4096, length: UInt64(bytes))
    #expect(EightBitSHRepair.fix(for: external, externalBytes: Int64(4096 + bytes), ezm7Header: noHeader) == .success(.init(type: (0x118A_1E9B << 32) | 1, datatype: 0x20000)))
    #expect(EightBitSHRepair.fix(for: external, externalBytes: Int64(4096 + bytes - 1), ezm7Header: noHeader) == .failure(.wrongSize("w")))
    external.external = .init(offset: UInt64.max - 1, length: UInt64(bytes))
    #expect(EightBitSHRepair.fix(for: external, externalBytes: Int64.max, ezm7Header: noHeader) == .failure(.wrongSize("w")))
    // Rows of 100 can't have been rotated; 32F scales aren't what the install writes.
    var oddRows = inline
    oddRows.dimensions = [8, 100]
    #expect(EightBitSHRepair.fix(for: oddRows, externalBytes: nil, ezm7Header: noHeader) == .failure(.unexpectedRow("w")))
    var float32 = inline
    float32.datatype = (0x100 << 32) | 0x40904
    #expect(EightBitSHRepair.fix(for: float32, externalBytes: nil, ezm7Header: noHeader) == .failure(.unexpectedRow("w")))

    // An ezm7 matrix's pointer: the payload's header must give the length, at a chunk boundary.
    let count = 16 * 96
    let ezm7 = EightBitSHRepair.Row(
      name: "p", type: (0x511 << 32) | 1, datatype: 0x20000, dimensions: [16, 96], payloadBytes: 16,
      external: .init(offset: 32768, length: UInt64(4 + 100 + count)))
    let header: (UInt64) -> Int32? = { $0 == 32768 ? 100 : nil }
    #expect(EightBitSHRepair.fix(for: ezm7, externalBytes: 1 << 20, ezm7Header: header) == .success(.init(type: (0x1000_0511 << 32) | 1, datatype: 0x20000)))
    #expect(EightBitSHRepair.fix(for: ezm7, externalBytes: 1 << 20, ezm7Header: { _ in 99 }) == .failure(.wrongSize("p")))
    #expect(EightBitSHRepair.fix(for: ezm7, externalBytes: nil, ezm7Header: header) == .failure(.missingExternalStore))
    var vector = ezm7
    vector.dimensions = [1536]
    #expect(EightBitSHRepair.fix(for: vector, externalBytes: 1 << 20, ezm7Header: header) == .failure(.unexpectedRow("p")))
    var tiny = ezm7
    tiny.dimensions = [3, 4]
    #expect(EightBitSHRepair.fix(for: tiny, externalBytes: 1 << 20, ezm7Header: header) == .failure(.unexpectedRow("p")))
    // Both kinds together, with raw QX rows in -tensordata: the rewrite ran twice.
    #expect(EightBitSHRepair.fixes(for: [external, ezm7], externalBytes: 1 << 40, ezm7Header: header) == .failure(.weightsLost("p")))
    #expect(EightBitSHRepair.fixes(for: [inline, ezm7], externalBytes: 1 << 20, ezm7Header: header).map(\.count) == .success(2))

    #expect(EightBitSHRepair.payloadBytes([3]) == nil)
    #expect(EightBitSHRepair.payloadBytes([2, 3, 256]) == ((6 * 256 + 127) & -128) + 6 * 2)
    #expect(EightBitSHRepair.mayHoldRawQX("/m/minimax_h3_image_pruned_bf16_i8xh.ckpt"))
    #expect(!EightBitSHRepair.mayHoldRawQX("/m/minimax_h3_image_pruned_bf16_i6xh.ckpt"))
    #expect(!EightBitSHRepair.mayHoldRawQX("/m/minimax_h3_image_pruned_bf16_i8x.ckpt"))
  }
}
