@testable import Atelier
import Foundation
import Testing

/// Converting the MiniMax H3 Image VAE: never replacing a file, nothing left behind when it
/// fails, and a VAE beside a model picked up only by MiniMax's name.
@Suite(.tags(.smoke))
struct H3ImageVAEImporterTests {
  private static func folder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("H3ImageVAEImporterTests-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  /// A safetensors file with just the names and shapes `isVAE` reads.
  private static func writeVAEHeader(to url: URL) throws {
    let tensors: [(String, [Int])] = [
      ("decoder.transformer_blocks.0.attn.to_qkv.weight", [1]),
      ("decoder.transformer_blocks.23.attn.to_qkv.weight", [1]),
      ("decoder.x_embedder.weight", [1_024, 1]),
      ("encoder.conv_in.weight", [1]),
      ("post_quant_conv.weight", [1]),
    ]
    var header = [String: Any]()
    var length = 0
    for (name, shape) in tensors {
      let bytes = shape.reduce(1, *) * 2
      header[name] = ["dtype": "F16", "shape": shape, "data_offsets": [length, length + bytes]]
      length += bytes
    }
    var json = try JSONSerialization.data(withJSONObject: header, options: [.sortedKeys])
    json.append(contentsOf: [UInt8](repeating: 0x20, count: (8 - json.count % 8) % 8))
    var file = Data()
    withUnsafeBytes(of: UInt64(json.count).littleEndian) { file.append(contentsOf: $0) }
    file.append(json)
    file.append(Data(count: length))
    try file.write(to: url)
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
