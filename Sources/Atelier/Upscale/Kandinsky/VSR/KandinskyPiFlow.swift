import Foundation

/// Kandinsky VSR's sampler: π-Flow with a DX policy over 10 x0 grids, two network calls
/// (kandinsky-video-sr `piflow_sampler.piflow_generate` with no scheduler object, `piflow_math`
/// `DXPolicy`, `policy_rollout_fm`).
///
/// Each call evaluates the DiT once at the segment's start, turning its 10 velocity grids into x0
/// grids `x − σ·v_k`, then integrates a network-free policy over the segment in `substeps` small
/// Euler steps: at each, x0 is the grids interpolated linearly at the step's place in the segment,
/// and x moves towards it. Every token shares the schedule's scalars, so each step is
/// `x ← a·x + (1 − a)·x0` with scalars only, and the whole call collapses to
/// `x_end = c_x·x + Σ_k c_k·v_k`: one weighted sum instead of 128 elementwise steps (the harness
/// measured the closed form against the loop at ≤ 2e-7 relative L2). `coefficients` derives them by
/// running the loop on the coefficients themselves, with the schedule's scalars in float32 as the
/// reference's tensors; `rollout` is the loop itself, the CPU reference the tests compare with.
nonisolated enum KandinskyPiFlow {
  /// One network call's segment.
  struct Call: Equatable, Sendable {
    /// Unwarped time at the start and end, and the segment's size (Python floats in the reference).
    var rawSource: Double
    var segment: Double
    var rawDestination: Double
    /// The shifted time at the start (float32), and the timestep the DiT is given:
    /// `float32(σ·1000)`, 1000 and 714.28564453125 (the reference's DiT runs in float32, so no
    /// bf16 rounding to 716 as ComfyUI does).
    var sigma: Float
    var timestep: Float
    /// Policy substeps: `round(128·(raw_src − raw_dst))` in float32, 85 then 43.
    var substeps: Int
  }

  /// `shift(r) = 5r / (1 + 4r)` (`shift_timesteps`), float32.
  static func shift(_ raw: Float) -> Float {
    let s = Float(KandinskyVSRConfig.shift)
    return s * raw / (1 + (s - 1) * raw)
  }

  /// The inverse: `σ / (5 − 4σ)` (`DXPolicy._unwarp_t`, as `shift + (1 − shift)·σ`), float32.
  static func unwarp(_ sigma: Float) -> Float {
    let s = Float(KandinskyVSRConfig.shift)
    return sigma / (s + (1 - s) * sigma)
  }

  /// The two calls (`piflow_generate`'s segment loop): segments of `1/(nfe − (1 − 0.5))`, the
  /// last one half that, from 1 down to 0.
  static let calls: [Call] = {
    let nfe = KandinskyVSRConfig.calls
    let epsilon = KandinskyVSRConfig.epsilon
    let finalScale = max(KandinskyVSRConfig.finalStepSizeScale, epsilon)
    let oneMinusFinal = 1 - finalScale
    let base = 1 / (Double(nfe) - oneMinusFinal)
    let final = finalScale * base
    return (0..<nfe).map { step in
      let index = nfe - step
      let rawSource = min(max((Double(index) - oneMinusFinal) * base, epsilon), 1)
      let segment = index == 1 ? final : base
      let rawDestination = max(rawSource - segment, 0)
      let sigma = shift(Float(rawSource))
      let delta = Float(rawSource) - Float(rawDestination)
      let substeps = max(1, Int((delta * Float(KandinskyVSRConfig.policySubsteps)).rounded(.toNearestOrEven)))
      return Call(
        rawSource: rawSource, segment: segment, rawDestination: rawDestination, sigma: sigma,
        timestep: Float(Double(sigma) * 1000), substeps: substeps)
    }
  }()

  /// The scalars of one policy substep: where it interpolates the grids (`lower` and the weights of
  /// grids `lower` and `lower + 1`), and how far x moves to x0 (`x ← x + (x − x0)·step`).
  struct Substep {
    var lower: Int
    var lowerWeight: Float
    var upperWeight: Float
    /// `(σ' − σ) / max(σ, eps)`.
    var step: Float
  }

  /// The call's substeps, with every scalar in float32 as the reference's tensors.
  static func substeps(_ call: Call) -> [Substep] {
    let epsilon = Float(KandinskyVSRConfig.epsilon)
    let grids = KandinskyVSRConfig.grids
    // DXPolicy: the segment in unwarped time, from σ_src.
    let rawPolicySource = unwarp(call.sigma)
    let rawPolicyDestination = max(rawPolicySource - Float(call.segment), 0)
    let segmentSize = max(rawPolicySource - rawPolicyDestination, epsilon)
    // policy_rollout_fm: the substep size from the call's own raw bounds.
    let rawStart = Float(call.rawSource)
    let delta = rawStart - Float(call.rawDestination)
    let size = delta / Float(call.substeps)
    var raw = rawStart
    var sigma = call.sigma
    return (0..<call.substeps).map { _ in
      let place = min(max((unwarp(sigma) - rawPolicyDestination) / segmentSize, 0), 1) * Float(grids - 1)
      let lower = min(max(Int(place.rounded(.down)), 0), grids - 2)
      let nextRaw = max(raw - size, 0)
      let nextSigma = shift(nextRaw)
      let substep = Substep(
        lower: lower, lowerWeight: Float(lower + 1) - place, upperWeight: place - Float(lower),
        step: (nextSigma - sigma) / max(sigma, epsilon))
      raw = nextRaw
      sigma = nextSigma
      return substep
    }
  }

  /// The call as `x_end = x·x + Σ_k v[k]·v_k` (the grids' velocities, k = 0 at the segment's end).
  /// Derived in double precision from the float32 schedule.
  static func coefficients(_ call: Call) -> (x: Double, v: [Double]) {
    let grids = KandinskyVSRConfig.grids
    // x as [c_x, c_0 … c_9]; grid k's x0 is x_src − σ·v_k.
    var x = [1.0] + [Double](repeating: 0, count: grids)
    func grid(_ k: Int) -> [Double] {
      var g = [1.0] + [Double](repeating: 0, count: grids)
      g[1 + k] = -Double(call.sigma)
      return g
    }
    for substep in substeps(call) {
      let lower = grid(substep.lower)
      let upper = grid(substep.lower + 1)
      let step = Double(substep.step)
      for i in x.indices {
        let x0 = Double(substep.lowerWeight) * lower[i] + Double(substep.upperWeight) * upper[i]
        x[i] += (x[i] - x0) * step
      }
    }
    return (x[0], Array(x[1...]))
  }

  /// The policy loop itself on the CPU in float32, as `policy_rollout_fm` runs it: `x` the call's
  /// input latent, `v` its 10 velocity grids (each as long as `x`). For tests.
  static func rollout(x start: [Float], v: [[Float]], call: Call) -> [Float] {
    precondition(v.count == KandinskyVSRConfig.grids && v.allSatisfy { $0.count == start.count })
    let epsilon = Float(KandinskyVSRConfig.epsilon)
    let last = KandinskyVSRConfig.grids - 1
    let grids = v.map { grid in zip(start, grid).map { $0 - call.sigma * $1 } }
    let rawPolicySource = unwarp(call.sigma)
    let rawPolicyDestination = max(rawPolicySource - Float(call.segment), 0)
    let segmentSize = max(rawPolicySource - rawPolicyDestination, epsilon)
    let size = (Float(call.rawSource) - Float(call.rawDestination)) / Float(call.substeps)
    var x = start
    var raw = Float(call.rawSource)
    var sigma = call.sigma
    for _ in 0..<call.substeps {
      let place = min(max((unwarp(sigma) - rawPolicyDestination) / segmentSize, 0), 1) * Float(last)
      let k0 = min(max(Int(place.rounded(.down)), 0), last - 1)
      let nextRaw = max(raw - size, 0)
      let nextSigma = shift(nextRaw)
      for i in x.indices {
        let x0 = (Float(k0 + 1) - place) * grids[k0][i] + (place - Float(k0)) * grids[k0 + 1][i]
        x[i] += (x[i] - x0) / max(sigma, epsilon) * (nextSigma - sigma)
      }
      raw = nextRaw
      sigma = nextSigma
    }
    return x
  }

  /// The DiT's start latent from the upscaled latent `lq` and noise `epsilon`
  /// (`degrade_lq_latent`): `√(1 − 0.7²)·lq + 0.7·ε`.
  static func degrade(_ lq: Float, noise: Float) -> Float {
    KandinskyVSRConfig.signalScale * lq + KandinskyVSRConfig.noiseScale * noise
  }
}
