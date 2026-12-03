import Foundation
@preconcurrency import NNC

/// The pieces of Kandinsky 5's visual DiT that ImageSR's transformer uses, written to be shared
/// with VSR's (whose blocks differ only in width, head split and having no baked cross-attention
/// bias): one block, and the 3D RoPE table. Follows diffusers' transformer_kandinsky.py
/// (`Kandinsky5Attention`, `Kandinsky5FeedForward`, `Kandinsky5RoPE3D`) and the ImageSR bundle's
/// block (baked_transformer.py `KandinskyImageSRBakedBlock.forward`).
///
/// Numerics as `ReCaVSRDenoiser`'s: the residual stream, norms, modulation and RoPE in float32,
/// matrices in half precision, attention with float32 intermediates.
nonisolated enum KandinskyDiT {
  /// A parameter, the checkpoint tensor it's read from, and whether it's float32 (the norms; the
  /// rest are half precision).
  typealias Slot = (parameter: Model.Parameters, name: String, isFloat: Bool)

  /// The checkpoint names of a block's modules, relative to the block.
  struct Names {
    var query, key, value, out, queryNorm, keyNorm, feedForwardIn, feedForwardOut: String

    /// ImageSR's (`Kandinsky5Attention`'s and `Kandinsky5FeedForward`'s own names).
    static let imageSR = Names(
      query: "self_attention.to_query", key: "self_attention.to_key", value: "self_attention.to_value",
      out: "self_attention.out_layer", queryNorm: "self_attention.query_norm", keyNorm: "self_attention.key_norm",
      feedForwardIn: "feed_forward.in_layer", feedForwardOut: "feed_forward.out_layer")

    /// The block's matrices, which an 8-bit copy stores 8-bit.
    var matrices: [String] { [query, key, value, out, feedForwardIn, feedForwardOut] }
  }

  /// What a block's taps are called, in the order its model outputs them after the residual
  /// stream (the reference harness's `block_0_*` names).
  static let tapNames = ["attn_in", "q", "k", "v_proj", "sdpa", "attn_out", "after_attn", "after_bias", "ff_in", "ff_out"]

  /// The taps of a block without the cross-attention bias (VSR's): no `after_bias`, which would
  /// be `after_attn` again (a model can't output one tensor twice).
  static func tapNames(crossBias: Bool) -> [String] { crossBias ? tapNames : tapNames.filter { $0 != "after_bias" } }

  /// One block for `tokens` tokens. Inputs: the residual stream `[tokens, dim]` float32, the RoPE
  /// table `[1, tokens, 1, headDimension]` float32 (`ropeTable`), and the block's conditioning
  /// row `[1, 6·dim]` (`[1, 7·dim]` with `crossBias`) float32: self-attention shift, scale, gate,
  /// feed-forward shift, scale, gate, then the baked cross-attention bias. Outputs the stream after
  /// the block, then with `taps` the intermediates named by `tapNames(crossBias:)`, all float32.
  ///
  /// `x + gate·Attn(LN(x)·(1+scale)+shift)`, `+ bias`, `x + gate·FF(LN(x)·(1+scale)+shift)`:
  /// LayerNorm without affine weights, eps 1e-5; q, k, v and the output projection with bias;
  /// per-head RMSNorm on q and k (eps float32's epsilon, as `nn.RMSNorm(eps=None)`) and RoPE in
  /// float32; attention scaled by 1/√headDimension; the feed-forward Linear, exact GELU, Linear,
  /// without biases. The reference casts the rotated q and k to bf16 (`Kandinsky5Attention`); here
  /// they go to half precision for attention.
  static func block(
    dim: Int, heads: Int, headDimension: Int, feedForward: Int, crossBias: Bool, tokens: Int, prefix: String,
    names: Names = .imageSR, taps: Bool = false, slots: inout [Slot]
  ) -> Model {
    let width = (crossBias ? 7 : 6) * dim
    let x = Input()
    let rot = Input()
    let cond = Input()
    func row(_ k: Int) -> Model.IO { cond.reshaped([1, dim], offset: [0, k * dim], strides: [width, 1]) }
    func dense(_ count: Int, _ name: String, bias: Bool = true) -> Dense {
      let layer = Dense(count: count, noBias: !bias, name: name)
      slots.append((layer.weight, "\(prefix)\(name).weight", false))
      if bias { slots.append((layer.bias, "\(prefix)\(name).bias", false)) }
      return layer
    }
    func rmsNorm(_ name: String) -> RMSNorm {
      let norm = RMSNorm(epsilon: .ulpOfOne, axis: [3], name: name)
      slots.append((norm.weight, "\(prefix)\(name).weight", true))
      return norm
    }
    let attentionNorm = LayerNorm(epsilon: 1e-5, axis: [1], elementwiseAffine: false)
    let attentionIn = attentionNorm(x) .* (1 + row(1)) + row(0)
    let y = attentionIn.to(.Float16)
    let q = rmsNorm(names.queryNorm)(dense(dim, names.query)(y).to(.Float32).reshaped([1, tokens, heads, headDimension]))
    let k = rmsNorm(names.keyNorm)(dense(dim, names.key)(y).to(.Float32).reshaped([1, tokens, heads, headDimension]))
    let v = dense(dim, names.value)(y).reshaped([1, tokens, heads, headDimension])
    let rotatedQ = Functional.cmul(left: q, right: rot)
    let rotatedK = Functional.cmul(left: k, right: rot)
    // Float32 intermediates (no `.Float16` flag), as `ReCaVSRDenoiser`'s.
    let attention = ScaledDotProductAttention(scale: 1 / Float(headDimension).squareRoot())(
      rotatedQ.to(.Float16), rotatedK.to(.Float16), v
    ).reshaped([tokens, dim])
    let attentionOut = dense(dim, names.out)(attention).to(.Float32)
    let afterAttention = x + row(2) .* attentionOut
    let afterBias = crossBias ? afterAttention + row(6) : afterAttention
    let feedForwardNorm = LayerNorm(epsilon: 1e-5, axis: [1], elementwiseAffine: false)
    let feedForwardIn = feedForwardNorm(afterBias) .* (1 + row(4)) + row(3)
    // Scaled down by 8 around the second projection, so its sums stay in half-float range, and
    // back up in float32 (as `ReCaVSRDenoiser.pieces`).
    let hidden = (1.0 / 8) * dense(feedForward, names.feedForwardIn, bias: false)(feedForwardIn.to(.Float16)).GELU()
    let feedForwardOut = 8 * dense(dim, names.feedForwardOut, bias: false)(hidden).to(.Float32)
    let out = afterBias + row(5) .* feedForwardOut
    var outputs: [Model.IO] = [out]
    if taps {
      outputs += [attentionIn, rotatedQ, rotatedK, v.to(.Float32), attention.to(.Float32), attentionOut, afterAttention]
      if crossBias { outputs.append(afterBias) }
      outputs += [feedForwardIn, feedForwardOut]
    }
    return Model([x, rot, cond], outputs)
  }

  /// The 3D RoPE table for `positions` (time, row, column), `[1, positions, 1, Σ axes]` float32,
  /// as `Functional.cmul` takes it: per axis `axes[a] / 2` frequency pairs (cos, sin), the axes
  /// one after another (`Kandinsky5RoPE3D.forward`). Pair i of an axis `d` wide turns at
  /// `exp(−ln(10000)·i/(d/2))` (`get_freqs(d // 2)`: the index divides by the axis's half-width,
  /// not the head's), its angle the position times that, divided by the axis's `scale`
  /// (`scale_factor`; VSR halves rows and columns). Float arithmetic, as the reference's float32
  /// tensors; positions must stay under its 128-position tables.
  static func ropeTable(
    axes: [Int], positions: [(t: Int, h: Int, w: Int)], scale: [Float] = [1, 1, 1], base: Float = 10000
  ) -> Tensor<Float> {
    precondition(axes.count == 3 && scale.count == 3 && axes.allSatisfy { $0 % 2 == 0 })
    let width = axes.reduce(0, +)
    let frequencies = axes.map { axis in
      let pairs = axis / 2
      return (0..<pairs).map { i in Foundation.exp(-Foundation.log(base) * Float(i) / Float(pairs)) }
    }
    var tensor = Tensor<Float>(.CPU, .NHWC(1, positions.count, 1, width))
    tensor.withUnsafeMutableBytes { raw in
      let out = raw.bindMemory(to: Float.self)
      for (token, position) in positions.enumerated() {
        var pair = 0
        for (axis, coordinate) in [position.t, position.h, position.w].enumerated() {
          for frequency in frequencies[axis] {
            let angle = Float(coordinate) * frequency / scale[axis]
            out[token * width + pair * 2] = Foundation.cos(angle)
            out[token * width + pair * 2 + 1] = Foundation.sin(angle)
            pair += 1
          }
        }
      }
    }
    return tensor
  }
}
