@testable import Atelier
@preconcurrency import Diffusion
import Foundation
@preconcurrency import NNC
import Testing

/// Importing MOSS Image fine-tunes saved by ComfyUI: the ConvRot Hadamard matrix, INT8 + ConvRot
/// dequantization against a quantizer written the way comfy-kitchen's is, and a whole (tiny)
/// ComfyUI-layout checkpoint converted to a store: prefixed names, fused q/k/v split.
@Suite(.tags(.smoke))
struct MOSSImportTests {
  /// A fixed sequence, so failures repeat.
  private struct Generator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
      state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      return state
    }
  }

  private struct Entry {
    var name: String
    var dtype: String
    var shape: [Int]
    var bytes: Data
  }

  private static func bf16(_ values: [Float]) -> Data {
    var data = Data()
    for value in values {
      withUnsafeBytes(of: UInt16(value.bitPattern >> 16).littleEndian) { data.append(contentsOf: $0) }
    }
    return data
  }

  private static func f32(_ values: [Float]) -> Data {
    var data = Data()
    for value in values {
      withUnsafeBytes(of: value.bitPattern.littleEndian) { data.append(contentsOf: $0) }
    }
    return data
  }

  /// A safetensors file of `entries` in a new temporary folder.
  private static func write(_ entries: [Entry]) throws -> URL {
    var header = [String: Any]()
    var body = Data()
    for entry in entries {
      header[entry.name] = ["dtype": entry.dtype, "shape": entry.shape, "data_offsets": [body.count, body.count + entry.bytes.count]]
      body.append(entry.bytes)
    }
    var json = try JSONSerialization.data(withJSONObject: header, options: [.sortedKeys])
    json.append(contentsOf: [UInt8](repeating: 0x20, count: (8 - json.count % 8) % 8))
    var file = Data()
    withUnsafeBytes(of: UInt64(json.count).littleEndian) { file.append(contentsOf: $0) }
    file.append(json)
    file.append(body)
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("MOSSImportTests-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appendingPathComponent("model.safetensors")
    try file.write(to: url)
    return url
  }

  /// `weight` (row-major [rows, columns]) rotated and quantized the way comfy-kitchen's
  /// `quantize_int8_convrot_weight` does: `W @ H.T` per block, then per-row absmax / 127 scales and
  /// round-to-nearest. The rotation is written out here, independent of `ConvRot.rotate`.
  private static func quantizeConvRot(_ weight: [Float], rows: Int, columns: Int, groupSize: Int) -> (q: [Int8], scale: [Float]) {
    let h = ConvRot.hadamard(groupSize)
    var rotated = [Float](repeating: 0, count: weight.count)
    for r in 0..<rows {
      for block in 0..<(columns / groupSize) {
        let base = r * columns + block * groupSize
        for j in 0..<groupSize {
          var sum: Float = 0
          for k in 0..<groupSize { sum += weight[base + k] * h[j * groupSize + k] }
          rotated[base + j] = sum
        }
      }
    }
    var q = [Int8](repeating: 0, count: weight.count)
    var scales = [Float]()
    for r in 0..<rows {
      let row = rotated[(r * columns)..<((r + 1) * columns)]
      let scale = max(row.map(abs).max()! / 127, 1e-30)
      scales.append(scale)
      for c in 0..<columns {
        q[r * columns + c] = Int8(max(-128, min(127, (rotated[r * columns + c] / scale).rounded())))
      }
    }
    return (q, scales)
  }

  private static func quantizedEntries(_ name: String, weight: [Float], rows: Int, columns: Int) -> [Entry] {
    let (q, scale) = quantizeConvRot(weight, rows: rows, columns: columns, groupSize: 256)
    let quant = Data(#"{"format":"int8_tensorwise","convrot":true,"convrot_groupsize":256}"#.utf8)
    return [
      Entry(name: name + ".weight", dtype: "I8", shape: [rows, columns], bytes: q.withUnsafeBytes { Data($0) }),
      Entry(name: name + ".weight_scale", dtype: "F32", shape: [rows, 1], bytes: f32(scale)),
      Entry(name: name + ".comfy_quant", dtype: "U8", shape: [quant.count], bytes: quant),
    ]
  }

  @Test func hadamardIsSymmetricOrthogonal() {
    for size in [4, 16, 64, 256] {
      let h = ConvRot.hadamard(size)
      let h4: [Float] = [1, 1, 1, -1, 1, 1, -1, 1, 1, -1, 1, 1, -1, 1, 1, 1]
      for i in 0..<size {
        for j in 0..<size {
          // A Kronecker power of H4: the product of H4 over the base-4 digits.
          var expected: Float = 1 / Float(size).squareRoot()
          var (a, b) = (i, j)
          for _ in 0..<Int(log2(Double(size)) / 2) {
            expected *= h4[(a % 4) * 4 + b % 4]
            (a, b) = (a / 4, b / 4)
          }
          #expect(h[i * size + j] == expected)
          #expect(h[i * size + j] == h[j * size + i])
          var dot: Float = 0
          for k in 0..<size { dot += h[i * size + k] * h[j * size + k] }
          #expect(abs(dot - (i == j ? 1 : 0)) < 1e-5)
        }
      }
    }
    #expect(!ConvRot.isValid(128))
    #expect(ConvRot.isValid(256))
  }

  @Test func int8ConvRotRoundTrip() throws {
    let rows = 6
    let columns = 512
    var generator = Generator(state: 7)
    let weight = (0..<(rows * columns)).map { _ in Float.random(in: -1...1, using: &generator) }
    let url = try Self.write(Self.quantizedEntries("blk.proj", weight: weight, rows: rows, columns: columns))
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let reader = try SafeTensorsReader(url: url)
    let tensor = try reader.weight("blk.proj.weight")
    #expect(Array(tensor.shape) == [rows, columns])
    var squared: Float = 0
    var worst: Float = 0
    for r in 0..<rows {
      for c in 0..<columns {
        let error = abs(tensor[r, c] - weight[r * columns + c])
        squared += error * error
        worst = max(worst, error)
      }
    }
    let rms = (squared / Float(rows * columns)).squareRoot()
    // Rounding error is at most half a step (≈ 0.01 here) per rotated value; un-rotating spreads it.
    #expect(rms < 0.01)
    #expect(worst < 0.05)
  }

  @Test func comfyUILayoutConverts() throws {
    let prefix = "model.diffusion_model."
    var generator = Generator(state: 3)
    var entries = [Entry]()
    // Rows tagged by index (r / 64, r % 64, exact in BF16) to follow them through the split.
    let qkv: [Float] = (0..<9_216).flatMap { r -> [Float] in [Float(r / 64), Float(r % 64), 0, 0] }
    let o = (0..<(8 * 256)).map { _ in Float.random(in: -0.5...0.5, using: &generator) }
    for key in MOSSImporter.mapping(layers: 1, fusedQKV: true).keys {
      if key == "layers.0.proj.o.weight" {
        entries += Self.quantizedEntries(prefix + "layers.0.proj.o", weight: o, rows: 8, columns: 256)
        continue
      }
      let shape: [Int] =
        if key.contains("q_norm") || key.contains("k_norm") { [128] }
        else if key.hasSuffix("qkv.weight") { [9_216, 4] }
        else if key.hasSuffix("qkv.bias") { [9_216] }
        else if key.hasSuffix(".bias") || key.contains("norm") { [12] }
        else { [12, 4] }
      let values: [Float] =
        if key == "layers.0.proj.qkv.weight" { qkv }
        else { (0..<shape.reduce(1, *)).map { _ in Float.random(in: -1...1, using: &generator) } }
      entries.append(
        key.hasPrefix("time_embedding.2.")
          ? Entry(name: prefix + key, dtype: "F32", shape: shape, bytes: Self.f32(values))
          : Entry(name: prefix + key, dtype: "BF16", shape: shape, bytes: Self.bf16(values)))
    }
    let url = try Self.write(entries)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    #expect(MOSSImporter.isMOSS(url))
    let output = url.deletingLastPathComponent().appendingPathComponent("moss_f16.ckpt").path
    try MOSSImporter.convert(url, to: output, progress: { _ in })

    let graph = DynamicGraph()
    var tensors = [String: Tensor<Float>]()
    graph.openStore(output, flags: .readOnly) { store in
      for name in ["x_q", "x_k", "x_v", "x_o"] {
        if let tensor = store.read("__dit__[t-\(name)-0-0]") { tensors[name] = Tensor<Float>(from: tensor) }
      }
    }
    func tag(_ tensor: Tensor<Float>, _ row: Int) -> Int { Int(tensor[row, 0]) * 64 + Int(tensor[row, 1]) }
    let q = try #require(tensors["x_q"])
    let k = try #require(tensors["x_k"])
    let v = try #require(tensors["x_v"])
    #expect(Array(q.shape) == [3_072, 4])
    // q and k: the first and second thirds, each head's split halves interleaved for the engine's
    // rotary embedding (row h·128 + 2j + s came from h·128 + 64s + j); v: the last third as is.
    for head in 0..<24 {
      for j in 0..<64 {
        for s in 0..<2 {
          let row = head * 128 + 2 * j + s
          let source = head * 128 + 64 * s + j
          #expect(tag(q, row) == source)
          #expect(tag(k, row) == 3_072 + source)
        }
      }
    }
    #expect((0..<3_072).allSatisfy { tag(v, $0) == 6_144 + $0 })
    let x = try #require(tensors["x_o"])
    var worst: Float = 0
    for r in 0..<8 {
      for c in 0..<256 { worst = max(worst, abs(x[r, c] - o[r * 256 + c])) }
    }
    #expect(worst < 0.03)
  }

  /// An 8-bit copy of a store holding BFloat16 weights keeps their values: ccv's direct BFloat16
  /// to Float16 conversion reads its output buffer, so `quantize` has to go by way of Float32.
  @Test func eightBitCopyOfBFloat16Weights() throws {
    let rows = 64
    let columns = 64
    var generator = Generator(state: 11)
    let values = (0..<(rows * columns)).map { _ in Float.random(in: -1...1, using: &generator) }
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("MOSSImportTests-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let source = folder.appendingPathComponent("model_f16.ckpt").path
    let output = folder.appendingPathComponent("model_q8p.ckpt").path
    let key = "__dit__[t-x_q-0-0]"
    let bf16 = Tensor<BFloat16>(from: Tensor<Float>(values, .CPU, .NC(rows, columns)))
    let graph = DynamicGraph()
    graph.openStore(source) { $0.write(key, tensor: bf16) }
    try MOSSImporter.quantize(source, to: output, format: .palettized, progress: { _ in })

    var copied: Tensor<Float>?
    graph.openStore(output, flags: .readOnly) { store in
      copied = store.read(key, codec: [.q8p, .ezm7]).map { Tensor<Float>(from: $0) }
    }
    let tensor = try #require(copied)
    #expect(Array(tensor.shape) == [rows, columns])
    let expected = Tensor<Float>(from: bf16)
    var worst: Float = 0
    for r in 0..<rows {
      for c in 0..<columns { worst = max(worst, abs(tensor[r, c] - expected[r, c])) }
    }
    // q8p keeps 256 levels per block; over [-1, 1] that's well under 0.02.
    #expect(worst < 0.02)
  }

  /// A store of a few MiniMax H3-like tensors to copy, and where the copy goes.
  private static func quantizeFixture() throws -> (folder: URL, source: String, output: String, keys: [String]) {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("MOSSImportTests-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let source = folder.appendingPathComponent("model_f16.ckpt").path
    let output = folder.appendingPathComponent("model_i8xh.ckpt").path
    let keys = ["__dit__[t-x_q-0-0]", "__dit__[t-x_k-0-0]", "__dit__[t-x_norm1-0-0]", "__dit__[t-proj_out-0-0]"]
    let graph = DynamicGraph()
    graph.openStore(source) { store in
      for (index, key) in keys.enumerated() {
        let isVector = key.contains("norm")
        let values = (0..<(isVector ? 256 : 8 * 256)).map { Float16(Float(($0 * 7 + index) % 31) / 31 - 0.5) }
        store.write(key, tensor: Tensor<Float16>(values, .CPU, isVector ? .C(256) : .NC(8, 256)))
      }
    }
    return (folder, source, output, keys)
  }

  private static func keys(of path: String) -> Set<String> {
    var keys = Set<String>()
    DynamicGraph().openStore(path, flags: .readOnly) { keys = Set($0.keys) }
    return keys
  }

  /// A copy appears at its name only when whole: it's written under the partial name, which is no
  /// checkpoint name, and renamed at the end.
  @Test func eightBitCopyIsRenamedWhenWhole() throws {
    let fixture = try Self.quantizeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.folder) }
    var sawPartial = false
    try MOSSImporter.quantize(fixture.source, to: fixture.output, format: .rowwise8BitHadamard, miniMaxH3: true) { _ in
      sawPartial = sawPartial
        || (FileManager.default.fileExists(atPath: MOSSImporter.partialPath(for: fixture.output))
          && !FileManager.default.fileExists(atPath: fixture.output))
    }
    #expect(sawPartial)
    #expect(!FileManager.default.fileExists(atPath: MOSSImporter.partialPath(for: fixture.output)))
    #expect(Self.keys(of: fixture.output) == Set(fixture.keys))
    #expect(!ModelLibrary.checkpointExtensions.contains(
      (MOSSImporter.partialPath(for: fixture.output) as NSString).pathExtension.lowercased()))
  }

  /// An interrupted copy resumes from its partial file, and one interrupted before partial files
  /// (left unregistered at its own name) is taken up the same way.
  @Test func eightBitCopyResumes() throws {
    for oldStyle in [false, true] {
      let fixture = try Self.quantizeFixture()
      defer { try? FileManager.default.removeItem(at: fixture.folder) }
      let started = oldStyle ? fixture.output : MOSSImporter.partialPath(for: fixture.output)
      let marker = Tensor<Float16>([1, 2, 3], .CPU, .C(3))
      // A tensor the copy would write differently: kept, so it really resumed.
      DynamicGraph().openStore(started) { $0.write(fixture.keys[2], tensor: marker) }
      try MOSSImporter.quantize(fixture.source, to: fixture.output, format: .rowwise, miniMaxH3: true) { _ in }
      #expect(!FileManager.default.fileExists(atPath: MOSSImporter.partialPath(for: fixture.output)))
      #expect(Self.keys(of: fixture.output) == Set(fixture.keys))
      var kept: Tensor<Float16>?
      DynamicGraph().openStore(fixture.output, flags: .readOnly) { kept = $0.read(fixture.keys[2]).map { Tensor<Float16>($0) } }
      #expect(kept?.shape == [3], "old style \(oldStyle)")
    }
  }

  /// A source that isn't there (an unmounted drive) or isn't a store opens as an empty store; that
  /// fails the copy instead of making and registering an empty one, and keeps a partial copy to
  /// resume.
  @Test func eightBitCopyFailsWithoutASource() throws {
    let fixture = try Self.quantizeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.folder) }
    let partial = MOSSImporter.partialPath(for: fixture.output)
    DynamicGraph().openStore(partial) { $0.write(fixture.keys[0], tensor: Tensor<Float16>([1, 2], .CPU, .C(2))) }
    let notAStore = fixture.folder.appendingPathComponent("text_f16.ckpt").path
    try Data("not a database".utf8).write(to: URL(fileURLWithPath: notAStore))
    for source in [fixture.folder.appendingPathComponent("missing_f16.ckpt").path, notAStore] {
      #expect(throws: MOSSImporter.QuantizeError.sourceMissing((source as NSString).lastPathComponent)) {
        try MOSSImporter.quantize(source, to: fixture.output, format: .rowwise8BitHadamard, miniMaxH3: true) { _ in }
      }
      #expect(!FileManager.default.fileExists(atPath: fixture.output))
      #expect(Self.keys(of: partial) == [fixture.keys[0]])
    }
  }

  @Test func otherQuantizationIsRefusedByName() throws {
    let quant = Data(#"{"format":"mxfp8"}"#.utf8)
    let url = try Self.write([
      Entry(name: "a.weight", dtype: "U8", shape: [4], bytes: Data([1, 2, 3, 4])),
      Entry(name: "a.comfy_quant", dtype: "U8", shape: [quant.count], bytes: quant),
      Entry(name: "b.weight", dtype: "I8", shape: [4], bytes: Data([1, 2, 3, 4])),
    ])
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let reader = try SafeTensorsReader(url: url)
    #expect(throws: SafeTensorsReader.Error.self) { try reader.weight("a.weight") }
    #expect(throws: SafeTensorsReader.Error.self) { try reader.weight("b.weight") }
  }

  /// A raw file: an 8-byte header length (`length`, or the header's real size), the header, `body`.
  private static func writeRaw(_ header: [String: Any], body: Data, length: UInt64? = nil) throws -> URL {
    let json = try JSONSerialization.data(withJSONObject: header, options: [.sortedKeys])
    var file = Data()
    withUnsafeBytes(of: (length ?? UInt64(json.count)).littleEndian) { file.append(contentsOf: $0) }
    file.append(json)
    file.append(body)
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("MOSSImportTests-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appendingPathComponent("model.safetensors")
    try file.write(to: url)
    return url
  }

  @Test func malformedHeaderEntriesAreSkipped() throws {
    let header: [String: Any] = [
      "good": ["dtype": "F32", "shape": [2], "data_offsets": [0, 8]],
      "negativeOffset": ["dtype": "F32", "shape": [2], "data_offsets": [-8, 0]],
      "pastEnd": ["dtype": "F32", "shape": [2], "data_offsets": [0, Int.max]],
      "reversed": ["dtype": "F32", "shape": [2], "data_offsets": [8, 0]],
      "hugeDims": ["dtype": "F32", "shape": [Int.max / 2, 4], "data_offsets": [0, 8]],
      "hugeBytes": ["dtype": "F64", "shape": [Int.max / 4], "data_offsets": [0, 8]],
      "negativeDim": ["dtype": "F32", "shape": [-2, -1], "data_offsets": [0, 8]],
      "wrongSize": ["dtype": "F32", "shape": [3], "data_offsets": [0, 8]],
      "empty": ["dtype": "F32", "shape": [0, 4], "data_offsets": [8, 8]],
    ]
    let url = try Self.writeRaw(header, body: Self.f32([1, 2]))
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let reader = try SafeTensorsReader(url: url)
    #expect(Set(reader.entries.keys) == ["good", "empty"])
    #expect(try reader.floats(try #require(reader.entries["good"]), name: "good") == [1, 2])
    #expect(throws: SafeTensorsReader.Error.self) { try reader.weight("empty") }
    #expect(throws: SafeTensorsReader.Error.self) { try reader.weight("hugeDims") }

    for length in [UInt64.max, UInt64(Int.max), 1 << 40] {
      let bad = try Self.writeRaw(header, body: Data(), length: length)
      defer { try? FileManager.default.removeItem(at: bad.deletingLastPathComponent()) }
      #expect(throws: SafeTensorsReader.Error.self) { try SafeTensorsReader(url: bad) }
    }
  }
}
