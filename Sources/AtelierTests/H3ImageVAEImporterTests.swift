@testable import Atelier
@preconcurrency import Diffusion
import Foundation
import Testing

/// Converting the MiniMax H3 Image VAE: never replacing a file, nothing left behind when it
/// fails, a VAE beside a model picked up only by MiniMax's name, and the diffusers naming read
/// under ComfyUI's names.
@Suite(.tags(.smoke))
struct H3ImageVAEImporterTests {
  private static func folder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("H3ImageVAEImporterTests-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  /// A safetensors file with just the names and shapes `isVAE` reads.
  private static func writeVAEHeader(to url: URL) throws {
    try write([
      ("decoder.transformer_blocks.0.attn.to_qkv.weight", [1], nil),
      ("decoder.transformer_blocks.23.attn.to_qkv.weight", [1], nil),
      ("decoder.x_embedder.weight", [1_024, 1], nil),
      ("encoder.conv_in.weight", [1], nil),
      ("post_quant_conv.weight", [1], nil),
    ], to: url)
  }

  /// A safetensors file of these tensors: FP32 values where given, else FP16 zeros.
  private static func write(_ tensors: [(String, [Int], [Float]?)], to url: URL) throws {
    var header = [String: Any]()
    var data = Data()
    for (name, shape, values) in tensors {
      let start = data.count
      if let values {
        precondition(values.count == shape.reduce(1, *))
        values.withUnsafeBytes { data.append(contentsOf: $0) }
      } else {
        data.append(Data(count: shape.reduce(1, *) * 2))
      }
      header[name] = ["dtype": values == nil ? "F16" : "F32", "shape": shape, "data_offsets": [start, data.count]]
    }
    var json = try JSONSerialization.data(withJSONObject: header, options: [.sortedKeys])
    json.append(contentsOf: [UInt8](repeating: 0x20, count: (8 - json.count % 8) % 8))
    var file = Data()
    withUnsafeBytes(of: UInt64(json.count).littleEndian) { file.append(contentsOf: $0) }
    file.append(json)
    file.append(data)
    try file.write(to: url)
  }

  /// The diffusers naming (`AutoencoderKLMiniMaxH3Image`, ostris's `diffusion_pytorch_model.safetensors`)
  /// with block 0's attention and feed-forward biases filled in.
  private static func writeDiffusersVAE(to url: URL) throws {
    let q = (0..<1_024).map(Float.init)
    let k = q.map { $0 + 10_000 }
    let v = q.map { $0 + 20_000 }
    let up = (0..<4_096).map(Float.init)
    let gate = up.map { -$0 - 1 }
    try write([
      ("decoder.transformer_blocks.0.attn.to_q.weight", [1], nil),
      ("decoder.transformer_blocks.23.attn.to_q.weight", [1], nil),
      ("decoder.transformer_blocks.0.attn.to_q.bias", [1_024], q),
      ("decoder.transformer_blocks.0.attn.to_k.bias", [1_024], k),
      ("decoder.transformer_blocks.0.attn.to_v.bias", [1_024], v),
      ("decoder.transformer_blocks.0.ff.net.0.proj.bias", [8_192], up + gate),
      ("decoder.transformer_blocks.0.ff.net.2.bias", [2], [7, 8]),
      ("decoder.proj_in.weight", [1_024, 24], nil),
      ("encoder.conv_in.weight", [1], nil),
      ("encoder.down_blocks.0.resnets.0.conv1.weight", [1], nil),
      ("encoder.down_blocks.1.resnets.0.conv_shortcut.bias", [2], [3, 4]),
      ("post_quant_conv.weight", [1], nil),
    ], to: url)
  }

  @Test func theDiffusersNamingReadsAsComfyUIs() throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("diffusion_pytorch_model.safetensors")
    try Self.writeDiffusersVAE(to: url)
    #expect(H3ImageVAEImporter.isVAE(url))
    let source = try #require(SafeTensors(url: url).flatMap(H3ImageVAEImporter.Source.init))
    #expect(source.layout == .diffusers)
    // ComfyUI's to_qkv holds each head's 64 query, key and value rows in turn.
    let qkv = try source.read("decoder.transformer_blocks.0.attn.to_qkv.bias")
    #expect(qkv.shape == [3_072])
    #expect(Array(qkv.values[0..<3]) == [0, 1, 2])
    #expect(qkv.values[64] == 10_000 && qkv.values[128] == 20_000 && qkv.values[192] == 64)
    #expect(qkv.values[3_071] == 21_023)
    // ComfyUI's feed-forward input is [gate; up], diffusers' [up; gate].
    let w1 = try source.read("decoder.transformer_blocks.0.ff.w1.bias")
    #expect(w1.values[0] == -1 && w1.values[4_096] == 0)
    #expect(try source.read("decoder.transformer_blocks.0.ff.w2.bias").values == [7, 8])
    #expect(try source.read("encoder.down.1.block.0.nin_shortcut.bias").values == [3, 4])
    #expect(source.contains("encoder.down.1.block.0.nin_shortcut.bias"))
    #expect(!source.contains("encoder.down.2.block.0.nin_shortcut.bias"))

    let renames = [
      "decoder.x_embedder.weight": "decoder.proj_in.weight",
      "decoder.transformer_blocks.3.attn.to_out.bias": "decoder.transformer_blocks.3.attn.to_out.0.bias",
      "decoder.transformer_blocks.3.ff.w2.weight": "decoder.transformer_blocks.3.ff.net.2.weight",
      "decoder.transformer_blocks.3.norm1.weight": "decoder.transformer_blocks.3.norm1.weight",
      "decoder.transformer_blocks.3.scale2": "decoder.transformer_blocks.3.scale2",
      "encoder.down.4.block.1.norm2.weight": "encoder.down_blocks.4.resnets.1.norm2.weight",
      "encoder.down.3.downsample.conv.weight": "encoder.down_blocks.3.downsamplers.0.conv.weight",
      "encoder.conv_out.bias": "encoder.conv_out.bias",
      "quant_conv.weight": "quant_conv.weight",
    ]
    for (comfyUI, diffusers) in renames {
      #expect(H3ImageVAEImporter.Source.diffusersName(comfyUI) == diffusers)
    }
    // A missing tensor is named as the file would have it.
    #expect(throws: H3ImageVAEImporter.Error.missingTensor("decoder.transformer_blocks.1.attn.to_q.bias")) {
      try source.read("decoder.transformer_blocks.1.attn.to_qkv.bias")
    }
  }

  @Test func theComfyUINamingIsReadAsItIs() throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("ostris_h3_image_vae_fp16.safetensors")
    try Self.writeVAEHeader(to: url)
    let source = try #require(SafeTensors(url: url).flatMap(H3ImageVAEImporter.Source.init))
    #expect(source.layout == .comfyUI)
    // Neither naming: an H3 video VAE's decoder is another network.
    let other = folder.appendingPathComponent("other.safetensors")
    try Self.write([("decoder.transformer_blocks.0.attn.to_q.weight", [1], nil), ("encoder.conv_in.weight", [1], nil)], to: other)
    #expect(!H3ImageVAEImporter.isVAE(other))
  }

  @Test func convertNeverReplacesAnInstalledVAE() throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let source = folder.appendingPathComponent("ostris_h3_image_vae_fp16.safetensors")
    try Self.writeVAEHeader(to: source)
    #expect(H3ImageVAEImporter.isVAE(source))
    let installed = folder.appendingPathComponent(H3ImageVAEImporter.file)
    let original = Data("installed".utf8)
    try original.write(to: installed)
    #expect(throws: H3ImageVAEImporter.Error.self) {
      try H3ImageVAEImporter.convert(source, to: installed.path) { _ in }
    }
    #expect(try Data(contentsOf: installed) == original)
    #expect(!FileManager.default.fileExists(atPath: installed.path + ".part"))
  }

  @Test func aFailedConversionLeavesNothing() throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let source = folder.appendingPathComponent("ostris_h3_image_vae_fp16.safetensors")
    try Self.writeVAEHeader(to: source)
    let target = folder.appendingPathComponent("ostris_h3_image_vae_f16.ckpt")
    struct Refused: Error {}
    #expect(throws: (any Error).self) {
      try H3ImageVAEImporter.convert(source, to: target.path, verify: { _ in throw Refused() }) { _ in }
    }
    #expect(!FileManager.default.fileExists(atPath: target.path))
    #expect(!FileManager.default.fileExists(atPath: target.path + ".part"))
  }

  @Test func siblingIsOnlyMiniMaxNamedVAE() throws {
    let root = try Self.folder()
    defer { try? FileManager.default.removeItem(at: root) }
    let models = root.appendingPathComponent("diffusion_models", isDirectory: true)
    let vae = root.appendingPathComponent("vae", isDirectory: true)
    try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: vae, withIntermediateDirectories: true)
    let model = models.appendingPathComponent("minimax_h3_image_pruned_bf16.safetensors")
    try Data([0]).write(to: model)

    let other = models.appendingPathComponent("ostris_h3_image_vae_fp16.safetensors")
    try Self.writeVAEHeader(to: other)
    #expect(H3ImageVAEImporter.isVAE(other))
    #expect(H3ImageVAEImporter.sibling(of: model) == nil)

    let miniMax = vae.appendingPathComponent("MiniMax_H3_Image_VAE_fp16 (1).safetensors")
    try Self.writeVAEHeader(to: miniMax)
    #expect(H3ImageVAEImporter.sibling(of: model)?.lastPathComponent == miniMax.lastPathComponent)
  }

  @Test func siblingIsTheOnlyVAEInAVAEFolder() throws {
    let root = try Self.folder()
    defer { try? FileManager.default.removeItem(at: root) }
    let models = root.appendingPathComponent("transformer", isDirectory: true)
    let vae = root.appendingPathComponent("vae", isDirectory: true)
    try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: vae, withIntermediateDirectories: true)
    let model = models.appendingPathComponent("diffusion_pytorch_model.safetensors")
    try Data([0]).write(to: model)
    // A generic name beside the model itself isn't enough.
    try Self.writeVAEHeader(to: models.appendingPathComponent("vae.safetensors"))
    #expect(H3ImageVAEImporter.sibling(of: model) == nil)

    let only = vae.appendingPathComponent("diffusion_pytorch_model.safetensors")
    try Self.writeVAEHeader(to: only)
    try Data([0]).write(to: vae.appendingPathComponent("config.safetensors"))
    #expect(H3ImageVAEImporter.sibling(of: model)?.lastPathComponent == only.lastPathComponent)

    try Self.writeVAEHeader(to: vae.appendingPathComponent("ostris_h3_image_vae_fp16.safetensors"))
    #expect(H3ImageVAEImporter.sibling(of: model) == nil)

    let miniMax = vae.appendingPathComponent("minimax_h3_image_vae_fp16.safetensors")
    try Self.writeVAEHeader(to: miniMax)
    #expect(H3ImageVAEImporter.sibling(of: model)?.lastPathComponent == miniMax.lastPathComponent)
  }

  @Test func sourceNames() {
    #expect(H3ImageVAEImporter.isSourceName("minimax_h3_image_vae_fp16.safetensors"))
    #expect(H3ImageVAEImporter.isSourceName("minimax_h3_image_vae_fp16-2.safetensors"))
    #expect(!H3ImageVAEImporter.isSourceName("ostris_h3_image_vae_fp16.safetensors"))
    #expect(!H3ImageVAEImporter.isSourceName("minimax_h3_image_vae_fp16.ckpt"))
  }
}
