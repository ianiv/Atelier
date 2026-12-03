@testable import Atelier
@preconcurrency import Diffusion
import Foundation
@preconcurrency import NNC
import Testing

/// 8-bit SH: plain row-wise int8 of W R (`.i8x(.hadamard256)`, from Atelier's ccv and s4nnc forks).
/// Every way a Dense reads such a weight must give X Wᵀ: the scaled GEMM that rotates the
/// activations (neural accelerators, small and large M; the Int8MatMul path without them), the
/// fallback that dequantizes W R on the GPU and rotates it back (few rows without neural
/// accelerators), and the CPU decode (a read without `.jit`). Without the rotation undone, the
/// error is as large as the output itself.
@Suite(.serialized) struct Hadamard8Tests {
  static let n = 512
  static let k = 1024

  /// Deterministic values: SplitMix64, Box–Muller.
  private struct Random {
    var state: UInt64
    mutating func next() -> Double {
      state &+= 0x9E37_79B9_7F4A_7C15
      var z = state
      z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
      z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
      return Double((z ^ (z >> 31)) >> 11) / Double(1 << 53)
    }
    mutating func normal() -> Float {
      Float((-2 * log(max(next(), 1e-12))).squareRoot() * cos(2 * .pi * next()))
    }
  }

  /// Weights like a transformer's: small, with a few large values per row (what rotation helps).
  private static func weights() -> [Float] {
    var random = Random(state: 1)
    var w = (0..<(n * k)).map { _ in 0.02 * random.normal() }
    for row in 0..<n {
      for _ in 0..<4 { w[row * k + Int(random.next() * Double(k))] *= 20 }
    }
    return w
  }

  private static func inputs(_ m: Int) -> [Float] {
    var random = Random(state: UInt64(m) &+ 7)
    return (0..<(m * k)).map { _ in random.normal() }
  }

  private static func reference(_ x: [Float], _ w: [Float], m: Int) -> [Float] {
    var y = [Float](repeating: 0, count: m * n)
    for i in 0..<m {
      for j in 0..<n {
        var sum: Float = 0
        for l in 0..<k { sum += x[i * k + l] * w[j * k + l] }
        y[i * n + j] = sum
      }
    }
    return y
  }

  /// Root-mean-square error relative to the reference's RMS.
  private static func relativeError(_ y: [Float], _ reference: [Float]) -> Float {
    var error: Float = 0
    var power: Float = 0
    for (a, b) in zip(y, reference) {
      error += (a - b) * (a - b)
      power += b * b
    }
    return (error / power).squareRoot()
  }

  /// Writes the weights with `codec`, reads them back (kept quantized with `jit`), and runs a
  /// Dense on the GPU for `m` rows.
  private static func run(codec: DynamicGraph.Store.Codec, jit: Bool, m: Int) throws -> [Float] {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
      "Hadamard8Tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let path = folder.appendingPathComponent("dense.ckpt").path
    let graph = DynamicGraph()
    let x = Tensor<Float16>(inputs(m).map(Float16.init), .CPU, .NC(m, k))
    let input = graph.variable(x.toGPU(0))
    let writer = Dense(count: n, noBias: true)
    writer.compile(inputs: input)
    writer.weight.copy(from: Tensor<Float16>(weights().map(Float16.init), .CPU, .NC(n, k)))
    graph.openStore(path) { $0.write("dense", model: writer, codec: codec) }
    let reader = Dense(count: n, noBias: true)
    reader.compile(inputs: input)
    graph.openStore(path, flags: .readOnly) {
      $0.read("dense", model: reader, codec: jit ? [.jit, .i8x, .ezm7] : [.i8x, .ezm7])
    }
    let y = reader(inputs: input)[0].as(of: Float16.self).toCPU()
    return (0..<(m * n)).map { Float(y[$0 / n, $0 % n]) }
  }

  private static let rows = [1, 2, 3, 4, 7, 16, 64, 1024]

  private func check(neuralAccelerators: Bool) throws {
    let saved = DynamicGraph.flags
    defer { DynamicGraph.flags = saved }
    if !neuralAccelerators { DynamicGraph.flags.insert(.disableMFANeuralAccelerators) }
    let w = Self.weights()
    for m in Self.rows {
      let reference = Self.reference(Self.inputs(m), w, m: m)
      let plain = Self.relativeError(try Self.run(codec: [.i8x, .ezm7], jit: true, m: m), reference)
      let rotated = Self.relativeError(
        try Self.run(codec: [.i8x(.hadamard256), .ezm7], jit: true, m: m), reference)
      // Plain int8 of these weights is off by a few percent; a lost rotation by about 100%.
      #expect(rotated < 0.05, "8-bit SH, \(m) rows, neural accelerators \(neuralAccelerators): \(rotated)")
      #expect(rotated < plain * 1.5, "8-bit SH \(rotated) vs 8-bit S \(plain) at \(m) rows")
    }
  }

  @Test func withNeuralAccelerators() throws {
    try check(neuralAccelerators: true)
  }

  @Test func withoutNeuralAccelerators() throws {
    try check(neuralAccelerators: false)
  }

  /// Read without `.jit`, the weight is dequantized on the CPU and rotated back there.
  @Test func cpuDecode() throws {
    let m = 16
    let reference = Self.reference(Self.inputs(m), Self.weights(), m: m)
    let rotated = Self.relativeError(
      try Self.run(codec: [.i8x(.hadamard256), .ezm7], jit: false, m: m), reference)
    #expect(rotated < 0.05, "8-bit SH decoded on the CPU: \(rotated)")
  }

  /// The engine's JIT external-store rewrite (`TensorData.makeExternalData`, JIT Weights Loading
  /// Always, or Automatic on Macs with less memory) reads each matrix with `.jit` and writes it back
  /// with `.externalData`. The rotated payload has to come through whole with its Hadamard bit
  /// (s4nnc's `i8xEncodeHadamard256` passing an already-quantized tensor through; without it the
  /// matrix was stored raw and loading crashed), and every way of reading it from `-tensordata` has
  /// to mark the tensor rotated (the eager-file, eager-mmap and on-demand decoders), or the GEMM
  /// would multiply by W R without rotating the activations.
  @Test func externalStoreRewrite() throws {
    let m = 16
    let reference = Self.reference(Self.inputs(m), Self.weights(), m: m)
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
      "Hadamard8Tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let path = folder.appendingPathComponent("dense_i8xh.ckpt").path
    let externalStore = TensorData.externalStore(filePath: path)
    let graph = DynamicGraph()
    let x = Tensor<Float16>(Self.inputs(m).map(Float16.init), .CPU, .NC(m, Self.k))
    let input = graph.variable(x.toGPU(0))
    let writer = Dense(count: Self.n, noBias: true)
    writer.compile(inputs: input)
    writer.weight.copy(from: Tensor<Float16>(Self.weights().map(Float16.init), .CPU, .NC(Self.n, Self.k)))
    graph.openStore(path) { $0.write("dense", model: writer, codec: [.i8x(.hadamard256), .ezm7]) }
    // A matrix whose rows don't divide into 256, as H3 Image's proj_in: written by the ezm7
    // fallback, which has to come out of the rewrite marked external too (s4nnc's
    // `ezm7EncodeWithExternalStore`), or its offset and length are decoded as ezm7 data.
    let oddWidth = 96
    let oddInput = graph.variable(Tensor<Float16>(Self.inputs(m).prefix(m * oddWidth).map(Float16.init), .CPU, .NC(m, oddWidth)).toGPU(0))
    let oddWeights = Array(Self.weights().prefix(Self.n * oddWidth))
    let oddWriter = Dense(count: Self.n, noBias: true)
    oddWriter.compile(inputs: oddInput)
    oddWriter.weight.copy(from: Tensor<Float16>(oddWeights.map(Float16.init), .CPU, .NC(Self.n, oddWidth)))
    graph.openStore(path) { $0.write("odd", model: oddWriter, codec: [.i8x(.hadamard256), .ezm7]) }
    var oddReference = [Float](repeating: 0, count: m * Self.n)
    let oddX = Array(Self.inputs(m).prefix(m * oddWidth))
    for i in 0..<m {
      for j in 0..<Self.n {
        oddReference[i * Self.n + j] = (0..<oddWidth).reduce(0) { $0 + oddX[i * oddWidth + $1] * oddWeights[j * oddWidth + $1] }
      }
    }
    TensorData.makeExternalData(for: path, graph: graph)
    #expect(TensorData.externalStoreExists(filePath: path))
    graph.openStore(path, flags: .readOnly, externalStore: externalStore) { store in
      let codecs = store.keys.compactMap { store.codec(for: $0) }
      #expect(codecs.contains([.i8x(.hadamard256), .externalData]))
      #expect(codecs.contains([.ezm7, .externalData]))
      #expect(!codecs.contains(.externalData), "a matrix was moved out raw")
      #expect(!codecs.contains(.ezm7), "an ezm7 matrix in -tensordata isn't marked external")
    }
    let reads: [(String, DynamicGraph.Store.Codec)] = [
      ("fread", [.jit, .i8x, .ezm7, .externalData]),
      ("mmap", [.jit, .i8x, .ezm7, .externalData(.mmap)]),
      ("whole file", [.jit, .i8x, .ezm7, .externalData(.wholeFile)]),
      ("on demand", [.jit, .i8x, .ezm7, .externalOnDemand]),
      ("CPU decode", [.i8x, .ezm7, .externalData]),
    ]
    for (label, codec) in reads {
      let reader = Dense(count: Self.n, noBias: true)
      reader.compile(inputs: input)
      graph.openStore(path, flags: .readOnly, externalStore: externalStore) {
        $0.read("dense", model: reader, codec: codec)
      }
      let y = reader(inputs: input)[0].as(of: Float16.self).toCPU()
      let error = Self.relativeError((0..<(m * Self.n)).map { Float(y[$0 / Self.n, $0 % Self.n]) }, reference)
      #expect(error < 0.05, "8-bit SH after the external-store rewrite, read \(label): \(error)")
      let oddReader = Dense(count: Self.n, noBias: true)
      oddReader.compile(inputs: oddInput)
      graph.openStore(path, flags: .readOnly, externalStore: externalStore) {
        $0.read("odd", model: oddReader, codec: codec)
      }
      let oddY = oddReader(inputs: oddInput)[0].as(of: Float16.self).toCPU()
      let oddError = Self.relativeError((0..<(m * Self.n)).map { Float(oddY[$0 / Self.n, $0 % Self.n]) }, oddReference)
      #expect(oddError < 0.02, "ezm7 matrix after the external-store rewrite, read \(label): \(oddError)")
    }
  }

  /// Rows that aren't a multiple of 256 can't be rotated; the codec falls through to ezm7.
  @Test func oddRowsFallBack() throws {
    let graph = DynamicGraph()
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
      "Hadamard8Tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let path = folder.appendingPathComponent("odd.ckpt").path
    let odd = Tensor<Float16>((0..<(8 * 100)).map { Float16(Float($0 % 13) / 13) }, .CPU, .NC(8, 100))
    graph.openStore(path) { $0.write("odd", tensor: odd, codec: [.i8x(.hadamard256), .ezm7]) }
    graph.openStore(path, flags: .readOnly) { store in
      #expect(store.codec(for: "odd")?.contains(.i8x) == false)
      // ezm7 keeps 7 mantissa bits, so the value comes back close, not exact.
      let read = store.read("odd", codec: [.i8x, .ezm7]).map { Tensor<Float16>(from: $0) }
      #expect(abs(Float(read?[3, 7] ?? 0) - Float(odd[3, 7])) < 0.01)
    }
  }
}
