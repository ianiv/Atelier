@testable import Atelier
@preconcurrency import Diffusion
import Foundation
@preconcurrency import ModelZoo
@preconcurrency import NNC
import Testing

/// Merging LoRAs into a model file (`ModelMerge`): a synthetic base whose rows the LoRAs change
/// are FP16, BF16 and in `-tensordata`, beside untouched FP32, 8-bit SH and 8-bit palettized rows,
/// merged with a LoRA (low-rank and full-delta layers), a LoHa and a LoKr (fused q+k+v with the
/// RoPE row order, gate+up), checked against the same sums made in Swift; and a base whose changed
/// rows are quantized, which is refused.
@Suite(.serialized)
final class ModelMergeTests {
  private struct Generator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
      state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      return state
    }
  }

  /// A row-major matrix.
  private struct Matrix {
    var rows: Int
    var columns: Int
    var values: [Double]

    subscript(row: Int, column: Int) -> Double { values[row * columns + column] }

    static func * (a: Matrix, b: Matrix) -> Matrix {
      var values = [Double](repeating: 0, count: a.rows * b.columns)
      for i in 0..<a.rows {
        for k in 0..<a.columns {
          let left = a[i, k]
          for j in 0..<b.columns { values[i * b.columns + j] += left * b[k, j] }
        }
      }
      return Matrix(rows: a.rows, columns: b.columns, values: values)
    }

    /// Element by element.
    static func .* (a: Matrix, b: Matrix) -> Matrix {
      Matrix(rows: a.rows, columns: a.columns, values: zip(a.values, b.values).map { $0 * $1 })
    }

    func kron(_ b: Matrix) -> Matrix {
      var values = [Double](repeating: 0, count: rows * b.rows * columns * b.columns)
      let width = columns * b.columns
      for i in 0..<rows {
        for j in 0..<columns {
          for k in 0..<b.rows {
            for l in 0..<b.columns {
              values[(i * b.rows + k) * width + j * b.columns + l] = self[i, j] * b[k, l]
            }
          }
        }
      }
      return Matrix(rows: rows * b.rows, columns: width, values: values)
    }

    func rows(_ range: Range<Int>) -> Matrix {
      Matrix(rows: range.count, columns: columns, values: Array(values[(range.lowerBound * columns)..<(range.upperBound * columns)]))
    }

    /// MiniMax H3's q / k RoPE order: within each 128 rows, row 2j + h is row 48h + j for j < 48.
    func interleaved() -> Matrix {
      var result = self
      for head in 0..<(rows / 128) {
        for j in 0..<48 {
          for h in 0..<2 {
            let to = head * 128 + 2 * j + h
            let from = head * 128 + 48 * h + j
            for c in 0..<columns { result.values[to * columns + c] = self[from, c] }
          }
        }
      }
      return result
    }
  }

  private var generator = Generator(state: 7)

  private func random(_ rows: Int, _ columns: Int, scale: Double) -> Matrix {
    Matrix(rows: rows, columns: columns, values: (0..<(rows * columns)).map { _ in Double.random(in: -scale...scale, using: &generator) })
  }

  private static func tensor(_ matrix: Matrix) -> Tensor<Float16> {
    Tensor<Float16>(matrix.values.map { Float16(Float($0)) }, .CPU, .NC(matrix.rows, matrix.columns))
  }

  /// The values a store gives back for `key`, decoded.
  private static func decoded(_ path: String, _ key: String) -> [Double] {
    var values = [Double]()
    DynamicGraph().openStore(path, flags: .readOnly, externalStore: TensorData.externalStore(filePath: path)) { store in
      guard let tensor = store.read(key, kind: .CPU, codec: ModelMerge.readCodec.union([.q6p, .q8p])) else { return }
      let floats = Tensor<Float>(from: tensor)
      values = floats.withUnsafeBytes { Array($0.bindMemory(to: Float.self)).map(Double.init) }
    }
    return values
  }

  /// The bytes of the decoded row, to compare untouched rows exactly.
  private static func decodedBytes(_ path: String, _ key: String) -> Data? {
    var data: Data?
    DynamicGraph().openStore(path, flags: .readOnly, externalStore: TensorData.externalStore(filePath: path)) { store in
      guard let tensor = store.read(key, kind: .CPU, codec: ModelMerge.readCodec.union([.q6p, .q8p])) else { return }
      switch tensor.dataType {
      case .Float32: data = Tensor<Float>(tensor).withUnsafeBytes { Data($0) }
      case .BFloat16: data = Tensor<BFloat16>(tensor).withUnsafeBytes { Data($0) }
      default: data = Tensor<Float16>(tensor).withUnsafeBytes { Data($0) }
      }
    }
    return data
  }

  private static func codec(_ path: String, _ key: String) -> DynamicGraph.Store.Codec? {
    var codec: DynamicGraph.Store.Codec?
    DynamicGraph().openStore(path, flags: .readOnly) { codec = $0.codec(for: key) }
    return codec
  }

  private static func key(_ name: String, bias: Bool = false) -> String { "__dit__[t-\(name)-0-\(bias ? 1 : 0)]" }

  /// The synthetic models and what merging them should give.
  private struct Fixture {
    var folder: URL
    var base: String
    var lora: String
    var loHa: String
    var loKr: String
    /// Every key's delta per unit weight, per file: [file: [key: Δ]].
    var deltas: [String: [String: Matrix]]
    var untouched: [String]

    func inputs(_ weights: (Double, Double, Double)) -> [ModelMerge.LoRAInput] {
      [
        ModelMerge.LoRAInput(path: lora, weight: weights.0, isLoHa: false),
        ModelMerge.LoRAInput(path: loHa, weight: weights.1, isLoHa: true),
        ModelMerge.LoRAInput(path: loKr, weight: weights.2, isLoHa: false),
      ]
    }
  }

  private func fixture() throws -> Fixture {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ModelMergeTests-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let base = folder.appendingPathComponent("base_f16.ckpt").path
    let lora = folder.appendingPathComponent("lora_lora_f16.ckpt").path
    let loHa = folder.appendingPathComponent("loha_lora_f16.ckpt").path
    let loKr = folder.appendingPathComponent("lokr_lora_f16.ckpt").path
    let graph = DynamicGraph()
    let w = 256
    // Base.
    let q = random(w, w, scale: 0.1), k = random(w, w, scale: 0.1), v = random(w, w, scale: 0.1)
    let up = random(64, w, scale: 0.1), gate = random(64, w, scale: 0.1)
    let o = random(w, w, scale: 0.1), full = random(w, w, scale: 0.1), palettized = random(64, w, scale: 0.1)
    let external = random(32, w, scale: 0.1), big = random(512, w, scale: 0.1)
    let keptExternal = random(64, w, scale: 0.1), keptPalettized = random(64, w, scale: 0.1)
    graph.openStore(base, externalStore: TensorData.externalStore(filePath: base)) { store in
      for (name, matrix) in [("q", q), ("k", k), ("v", v), ("up", up), ("gate", gate)] {
        store.write(Self.key(name), tensor: Self.tensor(matrix))
      }
      store.write(Self.key("o"), tensor: Tensor<BFloat16>(from: Tensor<Float>(o.values.map(Float.init), .CPU, .NC(w, w))))
      store.write(Self.key("norm"), tensor: Tensor<Float>((0..<w).map { Float($0) / 256 }, .CPU, .C(w)))
      store.write(Self.key("x_full"), tensor: Self.tensor(full))
      store.write(Self.key("x_q8"), tensor: Self.tensor(palettized), codec: [.q8p, .ezm7])
      store.write(Self.key("x_ext"), tensor: Self.tensor(external), codec: .externalData)
      store.write(Self.key("x_big"), tensor: Self.tensor(big), codec: [.i8x(.hadamard256), .ezm7])
      store.write(Self.key("y_ext"), tensor: Self.tensor(keptExternal), codec: .externalData)
      store.write(Self.key("y_q8"), tensor: Self.tensor(keptPalettized), codec: [.q8p, .externalData])
    }
    var deltas = [String: [String: Matrix]]()
    // LoRA: low-rank q, x_full, o (BF16) and x_ext (in `-tensordata`), a full delta for
    // k, a layer the base doesn't have and a text-encoder layer.
    let loraDown = random(4, w, scale: 0.3)
    graph.openStore(lora) { store in
      for name in ["q", "x_full", "o", "x_ext", "missing"] {
        let a = random(name == "missing" || name == "x_ext" ? 32 : w, 4, scale: 0.3)
        let b = name == "q" ? loraDown : random(4, w, scale: 0.3)
        store.write(Self.key(name) + "__up__", tensor: Self.tensor(a))
        store.write(Self.key(name) + "__down__", tensor: Self.tensor(b))
        deltas[lora, default: [:]][Self.key(name)] = Self.rounded(a) * Self.rounded(b)
      }
      let diff = random(w, w, scale: 0.02)
      store.write(Self.key("k"), tensor: Self.tensor(diff))
      deltas[lora, default: [:]][Self.key("k")] = Self.rounded(diff)
      store.write("__text_model__[t-0-0]__up__", tensor: Self.tensor(random(8, 2, scale: 0.1)))
      store.write("__text_model__[t-0-0]__down__", tensor: Self.tensor(random(2, 8, scale: 0.1)))
    }
    deltas[lora]?[Self.key("missing")] = nil
    // LoHa on up.
    graph.openStore(loHa) { store in
      let factors = [random(64, 2, scale: 0.4), random(2, w, scale: 0.4), random(64, 2, scale: 0.4), random(2, w, scale: 0.4)]
      for (suffix, factor) in zip(["__w1_a__", "__w1_b__", "__w2_a__", "__w2_b__"], factors) {
        store.write(Self.key("up") + suffix, tensor: Self.tensor(factor))
      }
      let rounded = factors.map(Self.rounded)
      deltas[loHa] = [Self.key("up"): (rounded[0] * rounded[1]) .* (rounded[2] * rounded[3])]
    }
    // LoKr: fused q+k+v (full W1, low-rank W2) and gate+up (low-rank W1, full W2).
    graph.openStore(loKr) { store in
      func write(_ targets: [String], _ factor: String, _ matrix: Matrix) {
        store.write(LoKr.key(modelPrefix: "dit", targets: targets, layer: 0, factor: factor), tensor: Self.tensor(matrix))
      }
      let w1 = random(8, 4, scale: 0.3), w2a = random(96, 3, scale: 0.3), w2b = random(3, 64, scale: 0.3)
      write(["q", "k", "v"], "w1", w1)
      write(["q", "k", "v"], "w2_a", w2a)
      write(["q", "k", "v"], "w2_b", w2b)
      let qkv = Self.rounded(w1).kron(Self.rounded(w2a) * Self.rounded(w2b))
      deltas[loKr, default: [:]][Self.key("q")] = qkv.rows(0..<256).interleaved()
      deltas[loKr, default: [:]][Self.key("k")] = qkv.rows(256..<512).interleaved()
      deltas[loKr, default: [:]][Self.key("v")] = qkv.rows(512..<768)
      let w1a = random(4, 2, scale: 0.3), w1b = random(2, 2, scale: 0.3), w2 = random(32, 128, scale: 0.3)
      write(["gate", "up"], "w1_a", w1a)
      write(["gate", "up"], "w1_b", w1b)
      write(["gate", "up"], "w2", w2)
      let gateUp = (Self.rounded(w1a) * Self.rounded(w1b)).kron(Self.rounded(w2))
      deltas[loKr, default: [:]][Self.key("gate")] = gateUp.rows(0..<64)
      deltas[loKr, default: [:]][Self.key("up")] = gateUp.rows(64..<128)
    }
    return Fixture(
      folder: folder, base: base, lora: lora, loHa: loHa, loKr: loKr, deltas: deltas,
      untouched: [Self.key("norm"), Self.key("x_q8"), Self.key("x_big"), Self.key("y_ext"), Self.key("y_q8")])
  }

  private static func rounded(_ matrix: Matrix) -> Matrix {
    Matrix(rows: matrix.rows, columns: matrix.columns, values: matrix.values.map { Double(Float(Float16(Float($0)))) })
  }

  @Test func preflightFindsWhatEachLoRAChanges() throws {
    let fixture = try fixture()
    defer { try? FileManager.default.removeItem(at: fixture.folder) }
    let preflight = try ModelMerge.preflight(base: fixture.base, loras: fixture.inputs((0.7, -0.5, 0.7)), version: .minimaxH3Image)
    #expect(Set(preflight.rows.map(\.key)) == Set(["q", "k", "v", "up", "gate", "o", "x_full", "x_ext"].map { Self.key($0) }))
    #expect(preflight.rows.filter(\.isExternal).map(\.key) == [Self.key("x_ext")])
    #expect(preflight.rows.filter(\.hasLoKr).map(\.key).sorted() == ["gate", "k", "q", "up", "v"].map { Self.key($0) })
    #expect(preflight.rows.first { $0.key == Self.key("o") }?.dataType == .BFloat16)
    #expect(preflight.rows.first { $0.key == Self.key("x_full") }?.dataType == .Float16)
    // Untouched 8-bit rows don't count: only the weights the merge changes.
    #expect(preflight.precision == .full("FP16") && preflight.isFullPrecision)
    #expect(preflight.baseKeyCount == 13)
    let reports = preflight.reports
    #expect(reports.map(\.kind) == [.lora, .loha, .lokr])
    #expect(reports[0].layers == 6 && reports[0].fitting == 5 && reports[0].textEncoder == 1)
    #expect(reports[0].caption == "5 of 6 layers fit; 1 text-encoder weight isn't merged")
    #expect(reports[1].layers == 1 && reports[1].fitting == 1)
    #expect(reports[2].layers == 5 && reports[2].fitting == 5)
    // A LoHa read as a plain LoRA has nothing the engine would merge.
    let asLoRA = try ModelMerge.preflight(
      base: fixture.base, loras: [ModelMerge.LoRAInput(path: fixture.loHa, weight: 1, isLoHa: false)], version: nil)
    #expect(asLoRA.reports[0].fits == false && asLoRA.rows.isEmpty)
    let fullRow = try #require(preflight.rows.first { $0.key == Self.key("x_full") })
    #expect(fullRow.outputBytes == 256 * 256 * 2 && fullRow.storedBytes >= fullRow.outputBytes)
    // y_ext's 32 KiB, and y_q8's 16 KiB of codes and its palette, each from a 16 KiB boundary.
    #expect(preflight.keptExternalBytes == 4 * 16384)
  }

  @Test func mergedWeightsMatchTheSumsAndTheRestIsUntouched() throws {
    let fixture = try fixture()
    defer { try? FileManager.default.removeItem(at: fixture.folder) }
    let weights = (0.7, -0.5, 0.7)
    let inputs = fixture.inputs(weights)
    let preflight = try ModelMerge.preflight(base: fixture.base, loras: inputs, version: .minimaxH3Image)
    let output = fixture.folder.appendingPathComponent("merged_f16.ckpt").path
    var stages = [ModelMerge.Progress.Stage]()
    try ModelMerge.merge(
      base: fixture.base, loras: inputs, preflight: preflight, version: .minimaxH3Image, to: output,
      progress: { if stages.last != $0.stage { stages.append($0.stage) } })
    #expect(stages == [.copying, .merging, .checking])
    #expect(FileManager.default.fileExists(atPath: output))
    #expect(FileManager.default.fileExists(atPath: TensorData.externalStore(filePath: output)))
    #expect(!FileManager.default.fileExists(atPath: ModelMerge.partialPath(for: output)))
    let weightOf = [fixture.lora: weights.0, fixture.loHa: weights.1, fixture.loKr: weights.2]
    for row in preflight.rows {
      let base = Self.decoded(fixture.base, row.key)
      var expected = base
      for (file, deltas) in fixture.deltas {
        guard let delta = deltas[row.key] else { continue }
        for i in expected.indices { try expected[i] += #require(weightOf[file]) * delta.values[i] }
      }
      let actual = Self.decoded(output, row.key)
      #expect(actual.count == expected.count, "\(row.key)")
      let error = zip(actual, expected).reduce(0) { $0 + ($1.0 - $1.1) * ($1.0 - $1.1) }
      let change = zip(base, expected).reduce(0) { $0 + ($1.0 - $1.1) * ($1.0 - $1.1) }
      #expect(change > 0, "\(row.key)")
      // FP16 (BF16 for o) rounding of the merged weight, against the size of the change.
      let tolerance = row.dataType == .BFloat16 ? 0.05 : 0.01
      #expect((error / change).squareRoot() < tolerance, "\(row.key): \((error / change).squareRoot())")
      #expect(Self.codec(output, row.key) == (row.isExternal ? .externalData : []), "\(row.key) is written uncompressed, where the base kept it")
    }
    for key in fixture.untouched {
      #expect(Self.codec(output, key) == Self.codec(fixture.base, key), "\(key)")
      #expect(Self.decodedBytes(output, key) == Self.decodedBytes(fixture.base, key), "\(key)")
    }
  }

  @Test func aZeroWeightLeavesEveryWeightAsItWas() throws {
    let fixture = try fixture()
    defer { try? FileManager.default.removeItem(at: fixture.folder) }
    let inputs = fixture.inputs((0, 0, 0))
    // Preflight drops LoRAs at weight 0, so the rows to rewrite come from the LoRAs at weight 1.
    let zeroPreflight = try ModelMerge.preflight(base: fixture.base, loras: inputs, version: .minimaxH3Image)
    #expect(!zeroPreflight.touchesAnything && zeroPreflight.reports.allSatisfy(\.fits))
    let preflight = try ModelMerge.preflight(base: fixture.base, loras: fixture.inputs((1, 1, 1)), version: .minimaxH3Image)
    let output = fixture.folder.appendingPathComponent("zero_f16.ckpt").path
    try ModelMerge.merge(base: fixture.base, loras: inputs, preflight: preflight, version: .minimaxH3Image, to: output)
    for key in try ModelMerge.storedRows(path: fixture.base).keys {
      #expect(Self.decodedBytes(output, key) == Self.decodedBytes(fixture.base, key), "\(key)")
    }
  }

  @Test func cancelOrAFailedWriteLeavesNothing() throws {
    let fixture = try fixture()
    defer { try? FileManager.default.removeItem(at: fixture.folder) }
    let inputs = fixture.inputs((1, 1, 1))
    let preflight = try ModelMerge.preflight(base: fixture.base, loras: inputs, version: .minimaxH3Image)
    let output = fixture.folder.appendingPathComponent("cancelled_f16.ckpt").path
    func leftovers() -> [String] {
      ((try? FileManager.default.contentsOfDirectory(atPath: fixture.folder.path)) ?? []).filter { $0.hasPrefix("cancelled") }
    }
    var checks = 0
    #expect(throws: ModelMerge.MergeError.cancelled) {
      try ModelMerge.merge(
        base: fixture.base, loras: inputs, preflight: preflight, version: .minimaxH3Image, to: output,
        isCancelled: {
          checks += 1
          return checks > 3
        })
    }
    #expect(leftovers().isEmpty)
    // The partial file turns read-only once copied, so the first strict write fails.
    let partial = ModelMerge.partialPath(for: output)
    #expect(throws: (any Error).self) {
      try ModelMerge.merge(
        base: fixture.base, loras: inputs, preflight: preflight, version: .minimaxH3Image, to: output,
        progress: { progress in
          if progress.stage == .merging, progress.done == 0 {
            try? FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: partial)
          }
        })
    }
    #expect(leftovers().isEmpty)
    // An existing output is never written over.
    FileManager.default.createFile(atPath: output, contents: Data([1]))
    #expect(throws: ModelMerge.MergeError.outputExists("cancelled_f16.ckpt")) {
      try ModelMerge.merge(base: fixture.base, loras: inputs, preflight: preflight, version: .minimaxH3Image, to: output)
    }
    #expect(try Data(contentsOf: URL(fileURLWithPath: output)) == Data([1]))
  }

  @Test func fluxBiasesPatchedAtLoadAreLeftAlone() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ModelMergeTests-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let base = folder.appendingPathComponent("flux_f16.ckpt").path
    let lora = folder.appendingPathComponent("flux_lora_f16.ckpt").path
    let bias = "__dit__[t-x_out_proj-17-1]"
    let weight = "__dit__[t-x_out_proj-17-0]"
    let graph = DynamicGraph()
    graph.openStore(base) { store in
      store.write(bias, tensor: Self.tensor(random(1, 64, scale: 0.1)).reshaped(.C(64)))
      store.write(weight, tensor: Self.tensor(random(64, 64, scale: 0.1)))
    }
    graph.openStore(lora) { store in
      store.write(bias, tensor: Self.tensor(random(1, 64, scale: 0.1)).reshaped(.C(64)))
      store.write(weight + "__up__", tensor: Self.tensor(random(64, 2, scale: 0.1)))
      store.write(weight + "__down__", tensor: Self.tensor(random(2, 64, scale: 0.1)))
    }
    let input = [ModelMerge.LoRAInput(path: lora, weight: 1, isLoHa: false)]
    let flux = try ModelMerge.preflight(base: base, loras: input, version: .flux1)
    #expect(flux.rows.map(\.key) == [weight])
    #expect(flux.skipped == [bias])
    #expect(flux.precision == .full("FP16") && flux.isFullPrecision)
    let other = try ModelMerge.preflight(base: base, loras: input, version: .zImage)
    #expect(Set(other.rows.map(\.key)) == [weight, bias])
  }

  /// A base JIT Weights Loading rewrote: every matrix in `-tensordata`, as the engine's
  /// `TensorData.makeExternalData` leaves a model. The merged file keeps the rows no LoRA touches
  /// readable and as they were, holds only them and the merged rows, and comes out the size the
  /// preflight says.
  @Test func aBaseInTensorDataKeepsItsOtherRowsAndItsEstimate() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ModelMergeTests-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let base = folder.appendingPathComponent("jit_f16.ckpt").path
    let lora = folder.appendingPathComponent("jit_lora_f16.ckpt").path
    let names = ["a", "b", "c", "d"]
    let w = 1024
    let graph = DynamicGraph()
    graph.openStore(base, externalStore: TensorData.externalStore(filePath: base)) { store in
      for name in names {
        store.write(Self.key(name), tensor: Self.tensor(random(w, w, scale: 0.1)), codec: .externalData)
      }
      store.write(Self.key("norm"), tensor: Tensor<Float>((0..<w).map { Float($0) / Float(w) }, .CPU, .C(w)))
    }
    var deltas = [String: Matrix]()
    graph.openStore(lora) { store in
      for name in ["a", "c"] {
        let up = random(w, 4, scale: 0.2), down = random(4, w, scale: 0.2)
        store.write(Self.key(name) + "__up__", tensor: Self.tensor(up))
        store.write(Self.key(name) + "__down__", tensor: Self.tensor(down))
        deltas[Self.key(name)] = Self.rounded(up) * Self.rounded(down)
      }
    }
    let inputs = [ModelMerge.LoRAInput(path: lora, weight: 1, isLoHa: false)]
    let preflight = try ModelMerge.preflight(base: base, loras: inputs, version: .minimaxH3Image)
    #expect(preflight.rows.map(\.key) == ["a", "c"].map { Self.key($0) })
    #expect(preflight.rows.count == 2 && preflight.rows.allSatisfy(\.isExternal))
    #expect(try ModelMerge.basePrecision(path: base) == .full("FP16"))
    let output = folder.appendingPathComponent("merged_f16.ckpt").path
    try ModelMerge.merge(base: base, loras: inputs, preflight: preflight, version: .minimaxH3Image, to: output)
    for name in ["b", "d", "norm"] {
      #expect(Self.decodedBytes(output, Self.key(name)) == Self.decodedBytes(base, Self.key(name)), "\(name)")
      #expect(Self.codec(output, Self.key(name)) == Self.codec(base, Self.key(name)), "\(name)")
    }
    for (key, delta) in deltas {
      let expected = zip(Self.decoded(base, key), delta.values).map { $0 + $1 }
      let actual = Self.decoded(output, key)
      let error = zip(actual, expected).reduce(0) { $0 + ($1.0 - $1.1) * ($1.0 - $1.1) }
      let change = delta.values.reduce(0) { $0 + $1 * $1 }
      #expect(actual.count == expected.count && (error / change).squareRoot() < 0.01, "\(key)")
    }
    let size = [output, TensorData.externalStore(filePath: output)].reduce(Int64(0)) { total, path in
      total + (((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.int64Value ?? 0)
    }
    #expect(abs(Double(size) / Double(preflight.outputBytes) - 1) < 0.02, "\(size) bytes, estimated \(preflight.outputBytes)")
  }

  /// A base whose changed weights are quantized (8-bit SH, and 8-bit palettized in `-tensordata`
  /// as JIT Weights Loading leaves one) is refused, by the preflight, the whole-file check and the
  /// merge, which writes nothing.
  /// A base whose weights are stored with a float codec (zip, fpzip, ezm7) is full precision: its
  /// rows decode exactly, and the merged ones are their sums, written uncompressed in the row's
  /// own type.
  @Test func aBaseInAFloatCodecIsMerged() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ModelMergeTests-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let w = 256
    let graph = DynamicGraph()
    let base = folder.appendingPathComponent("packed_f16.ckpt").path
    let lora = folder.appendingPathComponent("p_lora_f16.ckpt").path
    let codecs: [(name: String, codec: DynamicGraph.Store.Codec)] = [
      ("z", .zip), ("f", .fpzip), ("e", .ezm7), ("ze", [.zip, .externalData]),
    ]
    graph.openStore(base, externalStore: TensorData.externalStore(filePath: base)) { store in
      for (name, codec) in codecs {
        // Steps of 1/256, few enough values for zip and fpzip to make smaller, or they store it plain.
        let matrix = random(w, w, scale: 0.1)
        let stepped = Matrix(rows: w, columns: w, values: matrix.values.map { ($0 * 256).rounded() / 256 })
        // fpzip makes FP16 smaller only when it's smooth, so its row is FP32, which it does.
        let tensor: AnyTensor = codec.contains(.fpzip) ? Tensor<Float>(from: Self.tensor(stepped)) : Self.tensor(stepped)
        store.write(Self.key(name), tensor: tensor, codec: codec)
      }
      store.write(Self.key("norm"), tensor: Tensor<Float16>((0..<w).map { Float16(Float($0) / Float(w)) }, .CPU, .C(w)), codec: .ezm7)
    }
    for (name, codec) in codecs {
      #expect(Self.codec(base, Self.key(name)) == codec, "\(name) is stored with its codec")
    }
    var deltas = [String: Matrix]()
    graph.openStore(lora) { store in
      for (name, _) in codecs {
        let a = random(w, 4, scale: 0.3), b = random(4, w, scale: 0.3)
        store.write(Self.key(name) + "__up__", tensor: Self.tensor(a))
        store.write(Self.key(name) + "__down__", tensor: Self.tensor(b))
        deltas[Self.key(name)] = Self.rounded(a) * Self.rounded(b)
      }
    }
    #expect(try ModelMerge.basePrecision(path: base) == .full("FP32"))
    let inputs = [ModelMerge.LoRAInput(path: lora, weight: 0.8, isLoHa: false)]
    let preflight = try ModelMerge.preflight(base: base, loras: inputs, version: .minimaxH3Image)
    #expect(preflight.isFullPrecision && preflight.precision == .full("FP32"))
    #expect(Set(preflight.rows.map(\.key)) == Set(codecs.map { Self.key($0.name) }))
    let output = folder.appendingPathComponent("merged_f16.ckpt").path
    try ModelMerge.merge(base: base, loras: inputs, preflight: preflight, version: .minimaxH3Image, to: output)
    for row in preflight.rows {
      let before = Self.decoded(base, row.key)
      let delta = try #require(deltas[row.key])
      let expected = before.indices.map { before[$0] + 0.8 * delta.values[$0] }
      let actual = Self.decoded(output, row.key)
      #expect(actual.count == expected.count, "\(row.key)")
      let error = zip(actual, expected).reduce(0) { $0 + ($1.0 - $1.1) * ($1.0 - $1.1) }
      let change = zip(before, expected).reduce(0) { $0 + ($1.0 - $1.1) * ($1.0 - $1.1) }
      #expect(change > 0 && (error / change).squareRoot() < 0.01, "\(row.key): \((error / change).squareRoot())")
      #expect(Self.codec(output, row.key) == (row.isExternal ? .externalData : []), "\(row.key) is written uncompressed")
      #expect(row.outputDataType == (row.key == Self.key("f") ? .Float32 : .Float16), "\(row.key)")
    }
    #expect(Self.decodedBytes(output, Self.key("norm")) == Self.decodedBytes(base, Self.key("norm")))
  }

  /// Qwen Image 2.1's attention rows (`x_q`, `x_k`) are in the source's order, so a LoKr on them
  /// merges as the plain Kronecker product: the RoPE interleave is MiniMax H3's `q` / `k` only.
  @Test func aQwenImageLoKrOnQAndKKeepsItsRowOrder() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ModelMergeTests-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let w = 256
    let graph = DynamicGraph()
    let base = folder.appendingPathComponent("qwen_f16.ckpt").path
    let loKr = folder.appendingPathComponent("qwen_lokr_lora_f16.ckpt").path
    graph.openStore(base) { store in
      for name in ["x_q", "x_k"] {
        store.write(Self.key(name), tensor: Self.tensor(random(w, w, scale: 0.1)))
      }
    }
    var deltas = [String: Matrix]()
    graph.openStore(loKr) { store in
      func write(_ targets: [String], _ factor: String, _ matrix: Matrix) {
        store.write(LoKr.key(modelPrefix: "dit", targets: targets, layer: 0, factor: factor), tensor: Self.tensor(matrix))
      }
      let w1 = random(4, 4, scale: 0.3), w2 = random(64, 64, scale: 0.3)
      write(["x_q"], "w1", w1)
      write(["x_q"], "w2", w2)
      deltas[Self.key("x_q")] = Self.rounded(w1).kron(Self.rounded(w2))
      let w1a = random(8, 2, scale: 0.3), w1b = random(2, 4, scale: 0.3), w2b = random(32, 64, scale: 0.3)
      write(["x_k"], "w1_a", w1a)
      write(["x_k"], "w1_b", w1b)
      write(["x_k"], "w2", w2b)
      deltas[Self.key("x_k")] = (Self.rounded(w1a) * Self.rounded(w1b)).kron(Self.rounded(w2b))
    }
    let inputs = [ModelMerge.LoRAInput(path: loKr, weight: 0.7, isLoHa: false)]
    let preflight = try ModelMerge.preflight(base: base, loras: inputs, version: .qwenImage2_1)
    #expect(Set(preflight.rows.filter(\.hasLoKr).map(\.key)) == Set(["x_q", "x_k"].map { Self.key($0) }))
    let output = folder.appendingPathComponent("merged_f16.ckpt").path
    try ModelMerge.merge(base: base, loras: inputs, preflight: preflight, version: .qwenImage2_1, to: output)
    for row in preflight.rows {
      let before = Self.decoded(base, row.key)
      let delta = try #require(deltas[row.key])
      let expected = before.indices.map { before[$0] + 0.7 * delta.values[$0] }
      let actual = Self.decoded(output, row.key)
      #expect(actual.count == expected.count, "\(row.key)")
      let error = zip(actual, expected).reduce(0) { $0 + ($1.0 - $1.1) * ($1.0 - $1.1) }
      let change = zip(before, expected).reduce(0) { $0 + ($1.0 - $1.1) * ($1.0 - $1.1) }
      #expect(change > 0 && (error / change).squareRoot() < 0.01, "\(row.key): \((error / change).squareRoot())")
    }
  }

  @Test func aQuantizedBaseIsRefused() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ModelMergeTests-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let w = 256
    let graph = DynamicGraph()
    let lora = folder.appendingPathComponent("q_lora_f16.ckpt").path
    graph.openStore(lora) { store in
      store.write(Self.key("a") + "__up__", tensor: Self.tensor(random(w, 4, scale: 0.2)))
      store.write(Self.key("a") + "__down__", tensor: Self.tensor(random(4, w, scale: 0.2)))
    }
    let inputs = [ModelMerge.LoRAInput(path: lora, weight: 1, isLoHa: false)]
    let bases: [(file: String, codec: DynamicGraph.Store.Codec, format: String)] = [
      ("sh_i8xh.ckpt", [.i8x(.hadamard256), .ezm7], "8-bit SH"),
      ("jit_q8p.ckpt", [.q8p, .externalData], "8-bit"),
    ]
    for (file, codec, format) in bases {
      let base = folder.appendingPathComponent(file).path
      graph.openStore(base, externalStore: TensorData.externalStore(filePath: base)) { store in
        store.write(Self.key("a"), tensor: Self.tensor(random(w, w, scale: 0.1)), codec: codec)
        store.write(Self.key("big"), tensor: Self.tensor(random(2 * w, w, scale: 0.1)))
        store.write(Self.key("norm"), tensor: Tensor<Float>((0..<w).map { Float($0) / Float(w) }, .CPU, .C(w)))
      }
      let preflight = try ModelMerge.preflight(base: base, loras: inputs, version: .minimaxH3Image)
      #expect(preflight.rows.map(\.key) == [Self.key("a")], "\(file)")
      #expect(preflight.precision == .quantized(format) && !preflight.isFullPrecision, "\(file)")
      #expect(try ModelMerge.basePrecision(path: base) == .quantized(format), "\(file)")
      let output = folder.appendingPathComponent("merged_f16.ckpt").path
      #expect(throws: ModelMerge.MergeError.quantizedBase(file, format)) {
        try ModelMerge.merge(base: base, loras: inputs, preflight: preflight, version: .minimaxH3Image, to: output)
      }
      let left = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix("merged") }
      #expect(left.isEmpty, "\(file): \(left)")
    }
  }
}

/// `ModelMerge`'s naming, sizes and model list entry.
@Suite(.tags(.smoke))
struct ModelMergeNamingTests {
  @Test func defaultNames() {
    #expect(ModelMerge.defaultName(base: "Z-Image", loras: ["Lenovo"]) == "Z-Image + Lenovo")
    #expect(ModelMerge.defaultName(base: "Z-Image", loras: ["A", "B"]) == "Z-Image + A + B")
    #expect(ModelMerge.defaultName(base: "Z-Image", loras: ["A", "B", "C"]) == "Z-Image + A + B + C")
    #expect(
      ModelMerge.defaultName(
        base: "MiniMax H3 Image", loras: ["h3-image-lira-v01_000001360 (MiniMax H3 Image)", "Other (FLUX.1)"],
        family: "MiniMax H3 Image") == "MiniMax H3 Image + h3-image-lira-v01_000001360 + Other (FLUX.1)")
    #expect(ModelMerge.defaultName(base: "Z", loras: [" (Z Image)"], family: "Z Image") == "Z +  (Z Image)")
  }

  @Test func fileStemsComeFromTheInputsFiles() {
    #expect(
      ModelMerge.fileStem(base: "minimax_h3_image_pruned_bf16_f16.ckpt", loras: ["h3_image_lira_v01_000001360_lora_f16.ckpt"])
        == "minimax_h3_image_pruned_h3_image_lira_v01_000001360")
    #expect(ModelMerge.fileStem(base: "moodypromix_zitv13_f16.ckpt", loras: ["lenovo_z_lora_f16.ckpt"]) == "moodypromix_zitv13_lenovo_z")
    #expect(
      ModelMerge.fileStem(base: "My Model__v2 (Final)_f16.ckpt", loras: ["Détail--LoKr_q8p.safetensors", "a_lora_f16.ckpt"])
        == "my_model_v2_final_d_tail_a")
    #expect(ModelMerge.fileStem(base: "f16.ckpt", loras: ["lora_f16.ckpt"]) == "f16_lora")
    let long = ModelMerge.fileStem(base: "base_f16.ckpt", loras: (1...12).map { "a_long_lora_name_\($0)_lora_f16.ckpt" })
    let other = ModelMerge.fileStem(base: "base_f16.ckpt", loras: (1...12).map { "a_long_lora_name_\($0 + 1)_lora_f16.ckpt" })
    #expect(long.count <= ModelMerge.maxStemLength && other.count <= ModelMerge.maxStemLength)
    #expect(long != other && long.hasPrefix("base_a_long_lora_name_1_a_long"))
    #expect(!long.contains("__") && long == ModelMerge.fileStem(base: "base_f16.ckpt", loras: (1...12).map { "a_long_lora_name_\($0)_lora_f16.ckpt" }))
    #expect(
      ModelLibrary.eightBitFile(for: ModelMerge.fileName(stem: "minimax_h3_image_pruned_h3_image_lira_v01_000001360") { _ in false }, .rowwise8BitHadamard)
        == "minimax_h3_image_pruned_h3_image_lira_v01_000001360_i8xh.ckpt")
  }

  @Test func fileNamesAreNumberedWhenTaken() {
    let taken: Set = ["mine_f16.ckpt", "mine_2_f16.ckpt"]
    #expect(ModelMerge.fileName(stem: "mine", taken: taken.contains) == "mine_3_f16.ckpt")
    #expect(ModelMerge.fileName(stem: "other", taken: taken.contains) == "other_f16.ckpt")
    #expect(ModelMerge.fileName(stem: "", taken: { _ in false }) == "merged_f16.ckpt")
  }

  /// A new temporary folder with a one-byte file for each name, last changed that many seconds ago.
  private func partialsFolder(_ ages: [String: TimeInterval]) throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("StalePartials-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    for (name, age) in ages {
      let path = folder.appendingPathComponent(name).path
      FileManager.default.createFile(atPath: path, contents: Data([1]))
      try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -age)], ofItemAtPath: path)
    }
    return folder
  }

  private func names(in folder: URL) throws -> Set<String> {
    try Set(FileManager.default.contentsOfDirectory(atPath: folder.path))
  }

  @Test func staleMergesAreRemovedAndNothingElse() throws {
    let hour: TimeInterval = 3_600
    let folder = try partialsFolder([
      "a_f16.ckpt.merging": hour, "a_f16.ckpt.merging-tensordata": hour, "a_f16.ckpt.merging-journal": hour,
      "b_i8x.ckpt.partial": hour, "c_f16.ckpt": hour, "c_f16.ckpt-tensordata": hour, "d.ckpt.merging.txt": hour,
      "e_f16.ckpt.merging": 0, "f.safetensors.merging": hour,
    ])
    defer { try? FileManager.default.removeItem(at: folder) }
    let removed = StalePartials.remove(in: [folder], rules: [StalePartials.merges])
    #expect(Set(removed) == ["a_f16.ckpt.merging", "a_f16.ckpt.merging-tensordata", "a_f16.ckpt.merging-journal"])
    #expect(try names(in: folder) == [
      "b_i8x.ckpt.partial", "c_f16.ckpt", "c_f16.ckpt-tensordata", "d.ckpt.merging.txt", "e_f16.ckpt.merging",
      "f.safetensors.merging",
    ])
  }

  /// 8-bit copies (with their store's sidecars) and downloads (with their `.partial.map`) are
  /// kept for three days, so they can resume, and go whole after that.
  @Test func staleCopiesAndDownloadsGoAfterThreeDays() throws {
    let day: TimeInterval = 86_400
    let folder = try partialsFolder([
      // An 8-bit copy left four days ago, with every sidecar a store can have.
      "old_i8x.ckpt.partial": 4 * day, "old_i8x.ckpt.partial-journal": 4 * day, "old_i8x.ckpt.partial-wal": 4 * day,
      "old_i8x.ckpt.partial-shm": 4 * day, "old_i8x.ckpt.partial-tensordata": 4 * day,
      // One two days old, and one whose data changed two days ago though the store is older.
      "young_q8p.ckpt.partial": 2 * day, "mixed_i8xh.ckpt.partial": 4 * day, "mixed_i8xh.ckpt.partial-tensordata": 2 * day,
      // Downloads: old with its map, young with its map, and an old map alone.
      "download_f16.ckpt.partial": 4 * day, "download_f16.ckpt.partial.map": 4 * day,
      "fresh.safetensors.partial": 2 * day, "fresh.safetensors.partial.map": 2 * day,
      "orphan_f16.ckpt.partial.map": 5 * day,
      // Another app's downloads, which aren't model files.
      "foreign.dmg.partial": 9 * day, "foreign.dmg.partial.map": 9 * day, "movie.mov.partial": 9 * day,
      // Not partials: models, other sidecar-like names, Kandinsky/ReCaVSR parts, and a bare name.
      "model_f16.ckpt": 9 * day, "model_f16.ckpt-tensordata": 9 * day, "kvae.safetensors.part": 9 * day,
      "notes.partial.txt": 9 * day, "x.partial.bak": 9 * day, ".partial": 9 * day, "custom.json": 9 * day,
    ])
    defer { try? FileManager.default.removeItem(at: folder) }
    let removed = StalePartials.remove(in: [folder], rules: [StalePartials.merges, StalePartials.copiesAndDownloads])
    #expect(Set(removed) == [
      "old_i8x.ckpt.partial", "old_i8x.ckpt.partial-journal", "old_i8x.ckpt.partial-wal", "old_i8x.ckpt.partial-shm",
      "old_i8x.ckpt.partial-tensordata", "download_f16.ckpt.partial", "download_f16.ckpt.partial.map",
      "orphan_f16.ckpt.partial.map",
    ])
    #expect(try names(in: folder) == [
      "young_q8p.ckpt.partial", "mixed_i8xh.ckpt.partial", "mixed_i8xh.ckpt.partial-tensordata",
      "fresh.safetensors.partial", "fresh.safetensors.partial.map", "model_f16.ckpt", "model_f16.ckpt-tensordata",
      "kvae.safetensors.part", "notes.partial.txt", "x.partial.bak", ".partial", "custom.json",
      "foreign.dmg.partial", "foreign.dmg.partial.map", "movie.mov.partial",
    ])
  }

  /// A file being written now, by this app or named by the library, stays whatever its age.
  @Test func stalePartialsBeingWrittenStay() throws {
    let day: TimeInterval = 86_400
    let folder = try partialsFolder([
      "copying_i8x.ckpt.partial": 4 * day, "downloading_f16.ckpt.partial": 4 * day,
      "downloading_f16.ckpt.partial.map": 4 * day, "merging_f16.ckpt.merging": 4 * day, "idle_i8x.ckpt.partial": 4 * day,
    ])
    defer { try? FileManager.default.removeItem(at: folder) }
    let copy = folder.appendingPathComponent("copying_i8x.ckpt").path
    StalePartials.beginWriting(copy)
    StalePartials.beginWriting(copy)
    StalePartials.endWriting(copy)
    #expect(StalePartials.writingNow.contains("copying_i8x.ckpt"))
    let removed = StalePartials.remove(
      in: [folder], rules: [StalePartials.merges, StalePartials.copiesAndDownloads],
      inUse: ["downloading_f16.ckpt", "merging_f16.ckpt"])
    StalePartials.endWriting(copy)
    #expect(!StalePartials.writingNow.contains("copying_i8x.ckpt"))
    #expect(removed == ["idle_i8x.ckpt.partial"])
  }

  @Test func weightsAreGroupedByLayer() {
    #expect(ModelMerge.layer(of: "__dit__[t-q-12-0]") == "__dit-12-0")
    #expect(ModelMerge.layer(of: "__dit__[t-refiner_k-3-1]") == "__dit-3-1")
    #expect(ModelMerge.layer(of: "__dit__[t-q-12-0]") == ModelMerge.layer(of: "__dit__[t-v-12-0]"))
    #expect(ModelMerge.layer(of: "__dit__[t-q-12-0]") != ModelMerge.layer(of: "__dit__[t-q-13-0]"))
    #expect(ModelMerge.layer(of: "plain") == "plain")
  }

  @Test func precisionNamesTheCopies() {
    #expect(ModelMerge.precision(codec: [], dataType: .BFloat16) == .full("BF16"))
    #expect(ModelMerge.precision(codec: .externalData, dataType: .Float16) == .full("FP16"))
    #expect(ModelMerge.precision(codec: .i8x(.hadamard256), dataType: .Float16) == .quantized("8-bit SH"))
    #expect(ModelMerge.precision(codec: [.i8x, .externalData], dataType: .Float16) == .quantized("8-bit S"))
    #expect(ModelMerge.precision(codec: .i8x([.q6k, .hadamard256]), dataType: .Float16) == .quantized("6-bit SH"))
    #expect(ModelMerge.precision(codec: .q8p, dataType: .Float16) == .quantized("8-bit"))
    #expect(ModelMerge.precision(codec: .ezm7, dataType: .Float16) == .full("FP16"))
    #expect(ModelMerge.precision(codec: [.zip, .externalData], dataType: .BFloat16) == .full("BF16"))
    #expect(ModelMerge.precision(codec: .fpzip, dataType: .Float32) == .full("FP32"))
    #expect(ModelMerge.precision(codec: [.q8p, .ezm7], dataType: .Float16) == .quantized("8-bit"))
  }

  /// s4nnc's codec identifiers (`Store.codec(for:)`): none, or a float codec, with or without
  /// `-tensordata`'s marker, is full precision.
  @Test func fullPrecisionIsNoCodecOrAFloatCodec() {
    // None, ezm7, zip, fpzip, each also in `-tensordata`.
    for identifier: Int64 in [0, 0x511, 0x217, 0xF7217, 0x1000_0000, 0x1000_0511, 0x1000_0217, 0x100F_7217] {
      #expect(ModelMerge.isFullPrecision(codecIdentifier: identifier), "\(identifier)")
    }
    // q8p, q4p, 8-bit S, 8-bit SH (H256 flag), 8-bit S in `-tensordata`, an unknown bit, ezm7 with one.
    for identifier: Int64 in [0x8A1E8B, 0x8A1E4B, 0x8A1E9B, 0x018A_1E9B, 0x108A_1E9B, 0x2000_0000, 0x2000_0511] {
      #expect(!ModelMerge.isFullPrecision(codecIdentifier: identifier), "\(identifier)")
    }
  }

  /// A base is full precision only when every weight asked about is; otherwise it's named for
  /// the largest one that isn't, even beside larger full-precision ones.
  @Test func basePrecisionTakesTheWeightsItIsAskedAbout() {
    func row(_ count: Int, _ dataType: DataType, _ identifier: Int64 = 0) -> ModelMerge.StoredRow {
      ModelMerge.StoredRow(dimensions: [count, 64], dataType: dataType, payloadBytes: 0, codecIdentifier: identifier)
    }
    let rows: [String: ModelMerge.StoredRow] = [
      "embed": row(4096, .BFloat16), "big": row(1024, .Float16), "q8": row(256, .Float16, 0x8A1E8B),
      "sh": row(512, .Float16, 0x018A_1E9B), "odd": row(64, .Float16, 0x4000_0000), "ext": row(128, .Float32, 0x1000_0000),
    ]
    let codecs: [String: DynamicGraph.Store.Codec] = ["q8": .q8p, "sh": .i8x(.hadamard256), "ext": .externalData]
    func precision(_ keys: [String]) -> ModelMerge.Precision {
      ModelMerge.precision(of: rows, keys: keys) { codecs[$0] }
    }
    #expect(precision(["big", "ext"]) == .full("FP16"))
    #expect(precision(["embed", "big"]) == .full("BF16"))
    #expect(precision(["embed", "big", "q8", "sh"]) == .quantized("8-bit SH"))
    #expect(precision(["big", "q8"]) == .quantized("8-bit"))
    // A codec this build can't name still counts as one.
    #expect(precision(["big", "odd"]) == .quantized("compressed"))
    #expect(precision(["missing"]) == .full("FP16"))
  }

  /// Make 8-bit Copy for a merged model: the families with a quantizer, and none for the rest.
  @Test func mergedModelsGetTheirFamilysEightBitCopy() {
    #expect(ModelLibrary.offeredEightBitFormats(.minimaxH3Image, merged: true) == [.rowwise, .rowwise8BitHadamard])
    #expect(ModelLibrary.offeredEightBitFormats(.minimaxH3Image, merged: false) == [.rowwise])
    #expect(ModelLibrary.offeredEightBitFormats(.mossImage, merged: true) == [.palettized, .rowwise])
    #expect(ModelLibrary.offeredEightBitFormats(.minimaxH3, merged: true) == [.rowwise])
    #expect(ModelLibrary.offeredEightBitFormats(.longcatVideoAvatar1_5, merged: true) == [.rowwise])
    for version: ModelVersion in [.zImage, .flux1, .sdxlBase, .qwenImage] {
      #expect(ModelLibrary.offeredEightBitFormats(version, merged: true).isEmpty, "\(version)")
    }
    #expect(ModelMerge.quantizedReason("8-bit SH").hasPrefix("This model is 8-bit SH,"))
  }

  @Test func spaceNeededForACloneAndACopy() {
    let row = ModelMerge.Row(
      key: "k", shape: [1024, 1024], dataType: .Float16, storedBytes: 1 << 20, isExternal: false, hasLoKr: false)
    let preflight = ModelMerge.Preflight(
      rows: [row, row], reports: [], precision: .full("FP16"), baseKeyCount: 2, baseFileBytes: 10 << 20,
      keptExternalBytes: 0, skipped: [], isTrailerStore: false)
    #expect(preflight.outputBytes == (10 << 20) + 2 * ((2 << 20) - (1 << 20)))
    #expect(preflight.neededBytes(cloning: true) == (4 << 20) + (1 << 30))
    #expect(preflight.neededBytes(cloning: false) == (12 << 20) + (1 << 30))
    #expect(!preflight.sharesLittle)
    // A base in `-tensordata` (JIT Weights Loading's form): its file is small, and the merged
    // file's `-tensordata` holds the rows kept and the rows merged, and nothing of the base's old.
    var external = row
    external.isExternal = true
    external.storedBytes = 16
    let jit = ModelMerge.Preflight(
      rows: [external], reports: [], precision: .full("FP16"), baseKeyCount: 2, baseFileBytes: 1 << 16,
      keptExternalBytes: 3 << 20, skipped: [], isTrailerStore: false)
    #expect(jit.outputBytes == (1 << 16) + (3 << 20) + (2 << 20))
    #expect(jit.neededBytes(cloning: true) == (5 << 20) + (1 << 30))
    #expect(jit.sharesLittle)
    #expect(ModelMerge.externalChunk(1) == 16384 && ModelMerge.externalChunk(16384) == 16384)
  }

  @Test func specificationAndRecordRoundTrip() throws {
    let base = try #require(ModelZoo.specificationForModel(MOSSImporter.baseModel))
    var edit = LoRAZoo.Specification(name: "Edit", file: "edit_lora_f16.ckpt", prefix: "", version: .mossImage, isLoHa: false)
    edit.modifier = .kontext
    var fast = LoRAZoo.Specification(name: "Fast", file: "fast_lora_f16.ckpt", prefix: "", version: .mossImage, isLoHa: false)
    fast.isConsistencyModel = true
    let record = ModelMerge.Record(
      base: base.file, baseName: base.name,
      loras: [
        .init(file: edit.file, name: edit.name, weight: 0.8, kind: .lora, trigger: "l1r4"),
        .init(file: fast.file, name: fast.name, weight: 1, kind: .lokr, trigger: nil),
      ])
    let note = ModelMerge.note(record)
    #expect(note == "Merged from \(base.name) with Edit at 0.80 and Fast at 1.00. Trigger words: l1r4.")
    let specification = try ModelMerge.specification(
      base: base, file: "mine_f16.ckpt", name: "Mine",
      loras: [(edit.name, edit, 0.8), (fast.name, fast, 1)], note: note)
    #expect(specification.file == "mine_f16.ckpt" && specification.name == "Mine")
    #expect(specification.modifier == .kontext && specification.isConsistencyModel == true)
    #expect(specification.version == base.version && specification.autoencoder == base.autoencoder)
    // A zero-weight LoRA's modifier doesn't count; two different ones can't be merged.
    var other = edit
    other.modifier = .inpainting
    #expect(try ModelMerge.specification(base: base, file: "x_f16.ckpt", name: "X", loras: [(other.name, other, 0), (edit.name, edit, 1)], note: "").modifier == .kontext)
    #expect(throws: ModelMerge.MergeError.modifierConflict("Edit", "Edit")) {
      try ModelMerge.specification(base: base, file: "x_f16.ckpt", name: "X", loras: [(edit.name, edit, 1), (other.name, other, 1)], note: "")
    }
    // The record survives the model list.
    guard case .object(var fields) = try ModelRegistry.entry(specification) else { Issue.record("not an object"); return }
    fields[ModelMerge.Record.key] = try record.json()
    var file = RegistryFile()
    file.upsert(.object(fields), .model, origin: "imported")
    let entry = try #require(file.entry(for: "mine_f16.ckpt", .model))
    #expect(ModelMerge.Record(entry: entry) == record)
    // An edit that doesn't set it keeps it.
    file.upsert(try ModelRegistry.entry(specification), .model)
    #expect(ModelMerge.Record(entry: try #require(file.entry(for: "mine_f16.ckpt", .model))) == record)
  }
}
