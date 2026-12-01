@testable import Atelier
@preconcurrency import Diffusion
import Foundation
@preconcurrency import NNC
import SQLite3
import Testing

/// Mending 8-bit SH files the engine's external-store rewrite broke before s4nnc passed rotated
/// tensors through (`EightBitSHRepair`). The broken files are made the way the unfixed rewrite left
/// them (checked against it, byte for byte): the rows' type and datatype columns as ccv wrote the
/// raw QX tensors, in the file (the first rewrite) or in `-tensordata` (the next one); the bytes
/// are the i8x payload itself either way.
struct EightBitSHRepairTests {
  /// What a mended file must give back: each matrix's payload and flag read kept quantized, and
  /// its values read dense.
  private struct Snapshot: Equatable {
    var columns: [String: [Int64]]
    var packed: [String: Data]
    var reserved: [String: Int32]
    var dense: [String: [Float]]
  }

  private static let matrices = ["t-x_q-0-0", "t-x_k-0-0"]

  /// A small 8-bit SH store: two rotated matrices, a vector, an FP16 matrix and a palettized one,
  /// as the H3 Image install writes them.
  private static func makeStore(in folder: URL, name: String = "model_i8xh.ckpt") -> String {
    let path = folder.appendingPathComponent(name).path
    func tensor(_ rows: Int, _ columns: Int, _ seed: Int) -> Tensor<Float16> {
      Tensor<Float16>((0..<(rows * columns)).map { Float16(sin(Float($0 * 13 + seed) * 0.07) + Float($0 % columns == seed ? 3 : 0)) }, .CPU, .NC(rows, columns))
    }
    DynamicGraph().openStore(path) { store in
      // Big enough that the matrices outweigh everything else, as in a real file: the rewrite then
      // runs again on the next load and moves the raw rows out.
      store.write(matrices[0], tensor: tensor(64, 2048, 1), codec: [.i8x(.hadamard256), .ezm7])
      store.write(matrices[1], tensor: tensor(8, 512, 2), codec: [.i8x(.hadamard256), .ezm7])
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

  private static func execute(_ path: String, _ sql: String) throws {
    try withDatabase(path) { database in
      guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
    }
  }

  private static func snapshot(_ path: String) throws -> Snapshot {
    var result = Snapshot(columns: try columns(path), packed: [:], reserved: [:], dense: [:])
    let graph = DynamicGraph()
    graph.openStore(path, flags: .readOnly, externalStore: TensorData.externalStore(filePath: path)) { store in
      for key in matrices {
        guard let codec = store.codec(for: key)?.subtracting(.externalData) else { continue }
        for (label, read) in [
          ("fread", codec.union([.jit, .externalData])), ("mmap", codec.union([.jit, .externalData(.mmap)])),
          ("on demand", codec.union([.jit, .externalOnDemand])),
        ] {
          guard let tensor = store.read(key, codec: read) else { continue }
          result.reserved[key + " " + label] = tensor.cTensor.pointee.info.reserved
          if label == "fread" {
            let count = tensor.shape.reduce(1, *)
            let bytes = ((count + 127) & -128) + (count / tensor.shape[tensor.shape.count - 1]) * 2
            result.packed[key] = Data(bytes: tensor.cTensor.pointee.data.u8, count: bytes)
          }
        }
        if let dense = store.read(key, codec: codec.union(.externalData)) {
          let values = Tensor<Float>(from: Tensor<Float16>(dense))
          result.dense[key] = values.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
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

  /// What the unfixed rewrite left of a rotated row: no codec (identifier 0, or only the external
  /// bit), datatype `CCV_QX | CCV_NNC_QX_8I_ROWWISE` over 16F, reserved Hadamard-256.
  private static func breakRows(_ path: String, external: Bool) throws {
    let identifier: Int64 = external ? 0x1000_0000 : 0
    try execute(path, """
    UPDATE tensors SET type = (\(identifier) << 32) | (type & 4294967295), datatype = (256 << 32) | 264480
    WHERE ((type >> 32) & 4294967295) IN (\(0x018a_1e9b), \(0x118a_1e9b))
    """)
  }

  private static func contents(_ path: String) -> [Data?] {
    [path, path + "-tensordata", path + "-journal"].map { FileManager.default.contents(atPath: $0) }
  }

  /// The first rewrite left the raw rows in the file itself.
  @Test func mendsRowsLeftInTheFile() throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let path = Self.makeStore(in: folder)
    let before = try Self.snapshot(path)
    #expect(before.reserved.count == 6 && before.reserved.values.allSatisfy { $0 == 0x100 })
    try Self.breakRows(path, external: false)
    #expect(EightBitSHRepair.repairIfNeeded(at: path) == .repaired(2))
    #expect(try Self.snapshot(path) == before)
    #expect(EightBitSHRepair.repairIfNeeded(at: path) == .clean)
    #expect(!FileManager.default.fileExists(atPath: path + "-journal"))
  }

  /// The next rewrite moved them to `-tensordata` raw; mended, they read as a correct rewrite
  /// does, every way the engine reads them.
  @Test func mendsRowsMovedToTensorData() throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let path = Self.makeStore(in: folder)
    let inline = try Self.snapshot(path)
    TensorData.makeExternalData(for: path, graph: DynamicGraph())
    let before = try Self.snapshot(path)
    #expect(before.columns[Self.matrices[0]].map { ($0[0] >> 32) & 0xffff_ffff } == 0x118a_1e9b)
    #expect(before.packed == inline.packed && before.dense == inline.dense && before.reserved == inline.reserved)
    try Self.breakRows(path, external: true)
    let tensorData = FileManager.default.contents(atPath: path + "-tensordata")
    #expect(EightBitSHRepair.repairIfNeeded(at: path) == .repaired(2))
    #expect(try Self.snapshot(path) == before)
    #expect(FileManager.default.contents(atPath: path + "-tensordata") == tensorData)
    #expect(EightBitSHRepair.repairIfNeeded(at: path) == .clean)
  }

  /// A file mended after the first rewrite can still be rewritten (the next JIT load does).
  @Test func mendedFileRewritesCleanly() throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let path = Self.makeStore(in: folder)
    let inline = try Self.snapshot(path)
    try Self.breakRows(path, external: false)
    #expect(EightBitSHRepair.repairIfNeeded(at: path) == .repaired(2))
    TensorData.makeExternalData(for: path, graph: DynamicGraph())
    let after = try Self.snapshot(path)
    #expect(after.packed == inline.packed && after.dense == inline.dense && after.reserved == inline.reserved)
    #expect(EightBitSHRepair.repairIfNeeded(at: path) == .clean)
  }

  /// Only files named as 8-bit SH copies are touched, and a sound one isn't written to at all.
  @Test func leavesOtherFilesAlone() throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let other = Self.makeStore(in: folder, name: "model_i8x.ckpt")
    try Self.breakRows(other, external: false)
    let otherContents = Self.contents(other)
    #expect(EightBitSHRepair.repairIfNeeded(at: other) == .notApplicable)
    #expect(Self.contents(other) == otherContents)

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
    #expect(EightBitSHRepair.repairIfNeeded(at: folder.appendingPathComponent("missing_i8xh.ckpt").path) == .notApplicable)
  }

  /// Anything not exactly the rewrite's damage leaves the whole file as it was.
  @Test func refusesWhatItDoesNotRecognize() throws {
    let cases: [(String, Bool, String)] = [
      // A raw QX row with another reserved.
      ("other reserved", false, "UPDATE tensors SET datatype = (512 << 32) | 264480 WHERE name = 't-x_k-0-0'"),
      // A payload that isn't the size its shape needs.
      ("short payload", false, "UPDATE tensors SET data = substr(data, 1, 100) WHERE name = 't-x_k-0-0'"),
      // An offset past the end of -tensordata.
      ("bad offset", true, "UPDATE tensors SET data = x'0000000001000000' || substr(data, 9, 8) WHERE name = 't-x_k-0-0'"),
    ]
    for (label, external, damage) in cases {
      let folder = try Self.folder()
      defer { try? FileManager.default.removeItem(at: folder) }
      let path = Self.makeStore(in: folder)
      if external { TensorData.makeExternalData(for: path, graph: DynamicGraph()) }
      try Self.breakRows(path, external: external)
      try Self.execute(path, damage)
      let contents = Self.contents(path)
      guard case .unrepairable = EightBitSHRepair.repairIfNeeded(at: path) else {
        Issue.record("\(label) was mended")
        continue
      }
      #expect(Self.contents(path) == contents, "\(label)")
    }

    // Rows in -tensordata with no -tensordata to point into.
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let path = Self.makeStore(in: folder)
    TensorData.makeExternalData(for: path, graph: DynamicGraph())
    try Self.breakRows(path, external: true)
    try FileManager.default.removeItem(atPath: path + "-tensordata")
    let contents = Self.contents(path)
    #expect(EightBitSHRepair.repairIfNeeded(at: path) == .unrepairable(EightBitSHRepair.RepairError.missingExternalStore.description))
    #expect(Self.contents(path) == contents)
  }

  /// While another connection is writing the file (another app's engine rewriting it), nothing
  /// changes.
  @Test func waitsForOtherWriters() throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let path = Self.makeStore(in: folder)
    try Self.breakRows(path, external: false)
    let broken = try Self.columns(path)
    try Self.withDatabase(path) { other in
      #expect(sqlite3_exec(other, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK)
      #expect(EightBitSHRepair.repairIfNeeded(at: path) == .busy)
      sqlite3_exec(other, "ROLLBACK", nil, nil, nil)
    }
    #expect(try Self.columns(path) == broken)
    #expect(EightBitSHRepair.repairIfNeeded(at: path) == .repaired(2))
  }

  @Test func fixFollowsTheEncoder() {
    let shape = [8, 512]
    let bytes = ((8 * 512 + 127) & -128) + 8 * 2
    let inline = EightBitSHRepair.Row(
      name: "w", type: 1, datatype: (0x100 << 32) | 0x40920, dimensions: shape, payloadBytes: bytes, external: nil)
    #expect(EightBitSHRepair.fix(for: inline, externalBytes: nil) == .success(.init(type: (0x018a_1e9b << 32) | 1, datatype: 0x20000)))
    var external = inline
    external.type = (0x1000_0000 << 32) | 1
    external.payloadBytes = 16
    external.external = (offset: 4096, length: UInt64(bytes))
    #expect(EightBitSHRepair.fix(for: external, externalBytes: Int64(4096 + bytes)) == .success(.init(type: (0x118a_1e9b << 32) | 1, datatype: 0x20000)))
    #expect(EightBitSHRepair.fix(for: external, externalBytes: Int64(4096 + bytes - 1)) == .failure(.wrongSize("w")))
    external.external = (offset: UInt64.max - 1, length: UInt64(bytes))
    #expect(EightBitSHRepair.fix(for: external, externalBytes: Int64.max) == .failure(.wrongSize("w")))
    // Rows of 100 can't have been rotated; 32F scales aren't what the install writes.
    var odd = inline
    odd.dimensions = [8, 100]
    #expect(EightBitSHRepair.fix(for: odd, externalBytes: nil) == .failure(.unexpectedRow("w")))
    var float32 = inline
    float32.datatype = (0x100 << 32) | 0x40904
    #expect(EightBitSHRepair.fix(for: float32, externalBytes: nil) == .failure(.unexpectedRow("w")))
    var coded = inline
    coded.type = (0x0511 << 32) | 1
    #expect(EightBitSHRepair.fix(for: coded, externalBytes: nil) == .failure(.unexpectedRow("w")))
    #expect(EightBitSHRepair.payloadBytes([3]) == nil)
    #expect(EightBitSHRepair.payloadBytes([2, 3, 256]) == ((6 * 256 + 127) & -128) + 6 * 2)
    #expect(EightBitSHRepair.isEightBitSH("/m/minimax_h3_image_pruned_bf16_i8xh.ckpt"))
    #expect(!EightBitSHRepair.isEightBitSH("/m/minimax_h3_image_pruned_bf16_i8x.ckpt"))
    #expect(!EightBitSHRepair.isEightBitSH("/m/minimax_h3_image_pruned_bf16_i8xh.ckpt.partial"))
  }
}
