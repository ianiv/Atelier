@testable import Atelier
@preconcurrency import DataModels
@preconcurrency import Diffusion
import Foundation
@preconcurrency import LocalImageGenerator
@preconcurrency import NNC
import Testing

/// The engine's Self-Refine core (`SelfRefine`, SwiftDiffusion Samplers/SelfRefine.swift): the
/// perturb coefficients, the samplers' scales, settings validation, the certain mask and the
/// sub-step loop, run in float64 on a CPU latent with a toy denoiser
/// D(x, σ) = x / (1 + σ²) + 0.1 sin(3x) and injected noise, as ComfySamplerTests checks the ComfyUI
/// samplers' arithmetic.
@Suite(.tags(.smoke))
struct SelfRefineTests {
  /// A CPU latent: `values` holds positions × `channels`, channels innermost (NHWC order).
  struct Latent: SelfRefine.Latent, Equatable {
    static let channels = 2
    var values: [Double]

    static func combination(_ terms: [(Double, Latent)]) -> Latent {
      Latent(values: (0..<terms[0].1.values.count).map { index in terms.reduce(0) { $0 + $1.0 * $1.1.values[index] } })
    }

    func meanAbsoluteDifference(to other: Latent) -> [Float] {
      stride(from: 0, to: values.count, by: Self.channels).map { start in
        Float((start..<(start + Self.channels)).reduce(0) { $0 + abs(values[$1] - other.values[$1]) } / Double(Self.channels))
      }
    }

    func blended(withPrevious previous: Latent, keepingPreviousWhere mask: [Bool]) -> Latent {
      Latent(values: values.indices.map { mask[$0 / Self.channels] ? previous.values[$0] : values[$0] })
    }
  }

  private static func toyDenoise(_ x: Latent, sigma: Double) -> Latent {
    Latent(values: x.values.map { $0 / (1 + sigma * sigma) + 0.1 * sin(3 * $0) })
  }

  /// Noise call k returns a fixed sequence, so runs are reproducible.
  private static func noise(_ k: Int, count: Int) -> Latent {
    Latent(values: (0..<count).map { sin(Double(k * count + $0 + 1)) })
  }

  private static let x0 = Latent(values: [0.5, -1.2, 2.0, 0.3, -0.7, 1.1])

  private static func configuration(
    substeps: Int = 3, threshold: Double = 0, perturb: Double = 1
  ) -> SelfRefine.Configuration {
    SelfRefine.Configuration(start: 0, end: 10, substeps: substeps, threshold: threshold, perturb: perturb)!
  }

  private static func close(_ a: Double, _ b: Double, _ tolerance: Double = 1e-12) -> Bool {
    abs(a - b) <= tolerance * max(1, abs(b))
  }

  private static func close(_ a: Latent, _ b: Latent) -> Bool {
    a.values.count == b.values.count && zip(a.values, b.values).allSatisfy { close($0, $1, 1e-9) }
  }

  /// One run in the Euler A (VE, eps output) form, counting evaluations and noise draws.
  private struct Counted {
    var outcome: SelfRefine.Outcome<Latent>
    var evaluations: Int
    var noises: Int
    /// Each sub-step's perturbed input, in order.
    var inputs: [Latent]
    var log: [String]
  }

  private static func runVE(
    x: Latent = x0, sigma: Double = 2, configuration: SelfRefine.Configuration,
    cancelAfter: Int? = nil, denoise: ((Latent, Int) -> Latent)? = nil
  ) -> Counted {
    let scale = SelfRefine.Scale.ve(sigma: sigma)
    let d0 = toyDenoise(x, sigma: sigma)
    let eps0 = combination([(1 / sigma, x), (-1 / sigma, d0)])
    var evaluations = 0
    var noises = 0
    var inputs: [Latent] = []
    var lines: [String] = []
    let outcome = SelfRefine.run(
      x: x, output: eps0, denoised: d0, configuration: configuration, scale: scale,
      noise: {
        defer { noises += 1 }
        return noise(noises, count: x.values.count)
      },
      evaluate: { xIn in
        evaluations += 1
        inputs.append(xIn)
        let d = denoise?(xIn, evaluations) ?? toyDenoise(xIn, sigma: sigma)
        return (combination([(1 / sigma, xIn), (-1 / sigma, d)]), d)
      },
      isCancelled: { cancelAfter.map { evaluations >= $0 } ?? false }, log: { lines.append($0) })
    return Counted(outcome: outcome, evaluations: evaluations, noises: noises, inputs: inputs, log: lines)
  }

  private static func combination(_ terms: [(Double, Latent)]) -> Latent {
    Latent.combination(terms)
  }

  private static func refined(_ counted: Counted) -> (x: Latent, output: Latent)? {
    if case .refined(let x, let output) = counted.outcome { return (x, output) }
    return nil
  }

  // MARK: - Coefficients and scales

  @Test func coefficients() {
    let full = SelfRefine.perturbCoefficients(a: 0.25, b: 0.75, perturb: 1)
    #expect(full.denoised == 0.25 && full.x == 0 && full.noise == 0.75)
    let none = SelfRefine.perturbCoefficients(a: 0.25, b: 0.75, perturb: 0)
    #expect(none.denoised == 0 && none.x == 1 && none.noise == 0)
    let partial = SelfRefine.perturbCoefficients(a: 0.25, b: 0.75, perturb: 0.6)
    #expect(Self.close(partial.x, 0.8) && Self.close(partial.denoised, 0.25 * 0.2) && Self.close(partial.noise, 0.75 * 0.6))
  }

  /// k² + p² = 1: the mixed noise keeps unit variance for any perturb.
  @Test func perturbPreservesVariance() {
    for p in stride(from: 0.05, through: 1, by: 0.05) {
      let (_, k, noise) = SelfRefine.perturbCoefficients(a: 1, b: 1, perturb: p)
      #expect(Self.close(k * k + noise * noise, 1), "perturb \(p)")
    }
  }

  @Test func scales() {
    #expect(SelfRefine.Scale.flow(sigma: 0.75) == SelfRefine.Scale(denoised: 0.25, noise: 0.75))
    #expect(SelfRefine.Scale.ve(sigma: 2) == SelfRefine.Scale(denoised: 1, noise: 2))
    let vp = SelfRefine.Scale.vp(alphaCumprod: 0.36)
    #expect(Self.close(vp.denoised, 0.6) && Self.close(vp.noise, 0.8))
  }

  // MARK: - Configuration

  @Test func configurationValidation() {
    let valid = SelfRefine.Configuration(start: 2, end: 4, substeps: 3, threshold: 0.03, perturb: 1)
    #expect(valid != nil)
    #expect(SelfRefine.Configuration(start: 2, end: 2, substeps: 1, threshold: 0, perturb: 0.05) != nil)
    #expect(SelfRefine.Configuration(start: -1, end: 4, substeps: 3, threshold: 0.03, perturb: 1) == nil)
    #expect(SelfRefine.Configuration(start: 5, end: 4, substeps: 3, threshold: 0.03, perturb: 1) == nil)
    #expect(SelfRefine.Configuration(start: 2, end: 4, substeps: 0, threshold: 0.03, perturb: 1) == nil)
    #expect(SelfRefine.Configuration(start: 2, end: 4, substeps: 3, threshold: .nan, perturb: 1) == nil)
    #expect(SelfRefine.Configuration(start: 2, end: 4, substeps: 3, threshold: .infinity, perturb: 1) == nil)
    #expect(SelfRefine.Configuration(start: 2, end: 4, substeps: 3, threshold: -0.01, perturb: 1) == nil)
    #expect(SelfRefine.Configuration(start: 2, end: 4, substeps: 3, threshold: 0.03, perturb: 0) == nil)
    #expect(SelfRefine.Configuration(start: 2, end: 4, substeps: 3, threshold: 0.03, perturb: -0.5) == nil)
    #expect(SelfRefine.Configuration(start: 2, end: 4, substeps: 3, threshold: 0.03, perturb: .nan) == nil)
    let clamped = SelfRefine.Configuration(start: 0, end: 1, substeps: 1000, threshold: 0.03, perturb: 2)
    #expect(clamped?.substeps == SelfRefine.Configuration.maxSubsteps)
    #expect(clamped?.perturb == 1)
  }

  @Test func refinesInclusiveRange() throws {
    let configuration = try #require(SelfRefine.Configuration(start: 2, end: 4, substeps: 3, threshold: 0.03, perturb: 1))
    #expect((0..<7).filter { configuration.refines(step: $0) } == [2, 3, 4])
  }

  // MARK: - Certain mask

  @Test func certainMask() {
    let first = SelfRefine.CertainMask.update(uncertainty: [0.01, 0.5, 0.02, 0.3], previous: nil, threshold: 0.03)
    #expect(first.mask == [true, false, true, false])
    #expect(first.share == 0.5)
    // Frozen stays frozen, even when its uncertainty rises.
    let second = SelfRefine.CertainMask.update(uncertainty: [0.9, 0.01, 0.5, 0.3], previous: first.mask, threshold: 0.03)
    #expect(second.mask == [true, true, true, false])
    #expect(second.share == 0.75)
    // A threshold of 0 makes nothing newly certain.
    let zero = SelfRefine.CertainMask.update(uncertainty: [0, 0, 0], previous: nil, threshold: 0)
    #expect(zero.mask == [false, false, false] && zero.share == 0)
    // NaN is never certain.
    #expect(SelfRefine.CertainMask.update(uncertainty: [.nan], previous: nil, threshold: 1).mask == [false])
  }

  // MARK: - The sub-step loop

  @Test func thresholdZeroRunsEverySubstep() {
    let counted = Self.runVE(configuration: Self.configuration(substeps: 3, threshold: 0))
    #expect(counted.evaluations == 3 && counted.noises == 3)
    #expect(Self.refined(counted) != nil)
  }

  @Test func noEarlyStopBelowShare() {
    // A tiny threshold: the toy's predictions keep changing, so nothing gets certain.
    let counted = Self.runVE(configuration: Self.configuration(substeps: 4, threshold: 1e-9))
    #expect(counted.evaluations == 4)
  }

  @Test func everythingCertainStopsAfterOneSubstep() {
    let counted = Self.runVE(configuration: Self.configuration(substeps: 5, threshold: 100))
    #expect(counted.evaluations == 1 && counted.noises == 1)
  }

  /// Positions 0 and 1 settle at sub-step 1, position 2 at sub-step 2: the share passes 0.999 there
  /// and the loop stops with sub-steps left.
  @Test func earlyStopAfterTheSubstepThatPassesTheShare() {
    let d0 = Self.toyDenoise(Self.x0, sigma: 2)
    let counted = Self.runVE(configuration: Self.configuration(substeps: 5, threshold: 0.03)) { _, call in
      var d = d0.values
      if call <= 2 { d[4] += 1; d[5] += 1 }
      if call >= 3 { d = d.map { $0 + 5 } }
      return Latent(values: d)
    }
    #expect(counted.evaluations == 2)
  }

  /// Position 0 settles at sub-step 1, so it keeps the values it had before that sub-step (KJNodes
  /// keeps `prev_x_next` where certain); later sub-steps' wild predictions don't move its latent or
  /// output, while the other positions follow them.
  @Test func frozenPositionsKeepTheirValues() {
    let sigma = 2.0
    let d0 = Self.toyDenoise(Self.x0, sigma: sigma)
    var lastInput: Latent?
    var calls = 0
    let configuration = Self.configuration(substeps: 3, threshold: 0.03)
    let outcome = SelfRefine.run(
      x: Self.x0, output: Self.combination([(1 / sigma, Self.x0), (-1 / sigma, d0)]), denoised: d0,
      configuration: configuration, scale: .ve(sigma: sigma),
      noise: { Self.noise(calls, count: Self.x0.values.count) },
      evaluate: { xIn in
        calls += 1
        lastInput = xIn
        var d = d0.values
        // Position 0 matches the previous prediction at sub-step 1 only; the rest never settle.
        if calls > 1 { d[0] += Double(calls); d[1] -= Double(calls) }
        for i in 2..<d.count { d[i] += Double(calls) }
        return (Self.combination([(1 / sigma, xIn), (-1 / sigma, Latent(values: d))]), Latent(values: d))
      },
      isCancelled: { false }, log: nil)
    guard case .refined(let x, let output) = outcome, let lastInput else {
      Issue.record("not refined")
      return
    }
    #expect(calls == 3)
    #expect(x.values[0] == Self.x0.values[0] && x.values[1] == Self.x0.values[1])
    #expect(x.values[2] == lastInput.values[2] && x.values[5] == lastInput.values[5])
    // Output at position 0 is the original eps, from x0 and d0.
    #expect(Self.close(output.values[0], (Self.x0.values[0] - d0.values[0]) / sigma))
    #expect(Self.close(output.values[1], (Self.x0.values[1] - d0.values[1]) / sigma))
  }

  /// D stays consistent with (x, output) after blending: D is linear in both at a fixed σ. At this
  /// threshold the toy's masks are mixed (position 1 settles at sub-step 2, position 2 at 3), so a
  /// frozen position's x is not the last sub-step's input there.
  @Test func blendedStateStaysConsistent() {
    let sigma = 2.0
    let counted = Self.runVE(sigma: sigma, configuration: Self.configuration(substeps: 4, threshold: 0.05))
    guard let (x, output) = Self.refined(counted), let lastInput = counted.inputs.last else {
      Issue.record("not refined")
      return
    }
    let mixed = counted.log.filter { !$0.contains("certain 0.0%") && !$0.contains("certain 100.0%") }
    #expect(!mixed.isEmpty, "no mixed mask: \(counted.log)")
    #expect(x.values[2] != lastInput.values[2] && x.values[3] != lastInput.values[3])
    let denoised = Self.combination([(1, x), (-sigma, output)])
    #expect(Self.close(denoised, Self.toyDenoise(x, sigma: sigma)))
  }

  /// The engine's tensor conformance on a CPU graph, no model: a (2, 2, 3, 4) NHWC latent, so 12
  /// positions of 4 channels.
  @Test func tensorLatentConformance() {
    let graph = DynamicGraph()
    let count = 48
    let a = (0..<count).map { Float($0) * 0.5 - 3 }
    let b = (0..<count).map { Float(sin(Double($0))) }
    let c = (0..<count).map { Float(cos(Double($0))) }
    func values(_ tensor: DynamicGraph.Tensor<Float>) -> [Float] {
      let raw = tensor.rawValue.toCPU().reshaped(.C(count))
      return (0..<count).map { raw[$0] }
    }
    func near(_ x: [Float], _ y: [Float]) -> Bool {
      x.count == y.count && zip(x, y).allSatisfy { abs($0 - $1) <= 1e-5 * max(1, abs($1)) }
    }
    graph.withNoGrad {
      func variable(_ v: [Float]) -> DynamicGraph.Tensor<Float> {
        graph.variable(Tensor<Float>(v, .CPU, .NHWC(2, 2, 3, 4)))
      }
      let ta = variable(a), tb = variable(b), tc = variable(c)
      typealias T = DynamicGraph.Tensor<Float>
      #expect(near(values(T.combination([(2, ta)])), a.map { 2 * $0 }))
      #expect(near(values(T.combination([(2, ta), (-0.5, tb)])), (0..<count).map { 2 * a[$0] - 0.5 * b[$0] }))
      #expect(near(
        values(T.combination([(2, ta), (-0.5, tb), (0.25, tc)])),
        (0..<count).map { 2 * a[$0] - 0.5 * b[$0] + 0.25 * c[$0] }))

      let difference = ta.meanAbsoluteDifference(to: tb)
      let expected = (0..<12).map { p in (0..<4).reduce(Float(0)) { $0 + abs(a[p * 4 + $1] - b[p * 4 + $1]) } / 4 }
      #expect(difference.count == 12)
      #expect(near(difference, expected))

      let mask = (0..<12).map { $0 % 3 == 0 }
      let blended = values(ta.blended(withPrevious: tb, keepingPreviousWhere: mask))
      #expect(blended == (0..<count).map { mask[$0 / 4] ? b[$0] : a[$0] })
    }
  }

  /// The ComfyUI form: the prediction is both output and denoised.
  @Test func comfyFormOutputIsThePrediction() {
    let sigma = 0.6
    let d0 = Self.toyDenoise(Self.x0, sigma: sigma)
    var calls = 0
    let outcome = SelfRefine.run(
      x: Self.x0, output: d0, denoised: d0, configuration: Self.configuration(substeps: 4, threshold: 0.05),
      scale: .flow(sigma: sigma), noise: { defer { calls += 1 }; return Self.noise(calls, count: 6) },
      evaluate: { xIn in let d = Self.toyDenoise(xIn, sigma: sigma); return (d, d) },
      isCancelled: { false }, log: nil)
    guard case .refined(let x, let output) = outcome else {
      Issue.record("not refined")
      return
    }
    #expect(Self.close(output, Self.toyDenoise(x, sigma: sigma)))
  }

  @Test func fullPerturbIgnoresX() {
    let configuration = Self.configuration(substeps: 2, threshold: 0, perturb: 1)
    let d0 = Self.toyDenoise(Self.x0, sigma: 2)
    var inputs: [Latent] = []
    for x in [Self.x0, Latent(values: Self.x0.values.map { $0 * 3 - 1 })] {
      var noises = 0
      _ = SelfRefine.run(
        x: x, output: d0, denoised: d0, configuration: configuration, scale: .ve(sigma: 2),
        noise: { defer { noises += 1 }; return Self.noise(noises, count: 6) },
        evaluate: { xIn in inputs.append(xIn); return (d0, d0) }, isCancelled: { false }, log: nil)
    }
    #expect(inputs.count == 4)
    #expect(inputs[0] == inputs[2] && inputs[1] == inputs[3])
    // x_in = a·D + b·ε exactly.
    #expect(Self.close(inputs[0], Self.combination([(1, d0), (2, Self.noise(0, count: 6))])))
  }

  @Test func partialPerturbKeepsPartOfX() {
    let p = 0.6
    let configuration = Self.configuration(substeps: 1, threshold: 0, perturb: p)
    let d0 = Self.toyDenoise(Self.x0, sigma: 2)
    var input: Latent?
    _ = SelfRefine.run(
      x: Self.x0, output: d0, denoised: d0, configuration: configuration, scale: .ve(sigma: 2),
      noise: { Self.noise(0, count: 6) }, evaluate: { xIn in input = xIn; return (d0, d0) },
      isCancelled: { false }, log: nil)
    let k = (1 - p * p).squareRoot()
    let expected = Self.combination([(1 - k, d0), (k, Self.x0), (2 * p, Self.noise(0, count: 6))])
    #expect(input.map { Self.close($0, expected) } == true)
  }

  @Test func cancellationStopsBeforeTheNextEvaluation() {
    let counted = Self.runVE(configuration: Self.configuration(substeps: 5, threshold: 0), cancelAfter: 2)
    #expect(counted.evaluations == 2)
    guard case .cancelled = counted.outcome else {
      Issue.record("not cancelled")
      return
    }
  }

  @Test func cancelledEvaluation() {
    let d0 = Self.toyDenoise(Self.x0, sigma: 2)
    let outcome = SelfRefine.run(
      x: Self.x0, output: d0, denoised: d0, configuration: Self.configuration(), scale: .ve(sigma: 2),
      noise: { Self.noise(0, count: 6) }, evaluate: { _ in nil }, isCancelled: { false }, log: nil)
    guard case .cancelled = outcome else {
      Issue.record("not cancelled")
      return
    }
  }

  @Test func notANumber() {
    let counted = Self.runVE(configuration: Self.configuration(threshold: 0.03)) { x, _ in
      Latent(values: x.values.map { _ in .nan })
    }
    #expect(counted.evaluations == 1)
    guard case .notANumber = counted.outcome else {
      Issue.record("expected NaN")
      return
    }
  }

  @Test func logsEachSubstep() {
    var lines: [String] = []
    let d0 = Self.toyDenoise(Self.x0, sigma: 2)
    _ = SelfRefine.run(
      x: Self.x0, output: d0, denoised: d0, configuration: Self.configuration(substeps: 2, threshold: 1e-9),
      scale: .ve(sigma: 2), noise: { Self.noise(0, count: 6) },
      evaluate: { xIn in let d = Self.toyDenoise(xIn, sigma: 2); return (d, d) },
      isCancelled: { false }, log: { lines.append($0) })
    #expect(lines.count == 2)
    #expect(lines.first?.hasPrefix("sub 1/2: certain 0.0%, max U ") == true)
  }

  // MARK: - Samplers

  @Test func supportedSamplers() {
    let supported: Set<DataModels.SamplerType> = [
      .eulerA, .eulerATrailing, .eulerAAYS, .DDIM, .dDIMTrailing, .dPMPP2MKarras, .DPMPP2MAYS,
      .dPMPP2MTrailing, .DPMPP2MSDE, .resMultistep, .heun, .ERSDE,
    ]
    for sampler in DataModels.SamplerType.allCases {
      #expect(sampler.supportsSelfRefine == supported.contains(sampler), "\(sampler)")
    }
    #expect(!DataModels.SamplerType.eulerASubstep.supportsSelfRefine)
    #expect(!DataModels.SamplerType.uniPCTrailing.supportsSelfRefine)
  }
}
