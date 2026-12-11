@testable import Atelier
@preconcurrency import Diffusion
import Foundation
import Testing

/// `ModelLibrary.linkingLoRACopies`: a missing LoRA and the 8-bit copy Draw Things left in its
/// place are shown as one. The indexed version must give exactly what the pairwise one it replaced
/// gave (`reference` below, kept verbatim), and stay fast with hundreds of each.
@Suite(.tags(.smoke))
struct LoRACopiesTests {
  // MARK: - LoRA family from the safetensors header (`ModelLibrary.loraFamilyHint(header:)`)

  /// A header shaped like ai-toolkit's H3 LoRAs (both H3 Image test files have exactly these
  /// names and shapes), with `metadata` as its `__metadata__`.
  private static func h3Header(metadata: [String: String]?, separator: String = ".") -> [String: Any] {
    let prefix = ["diffusion_model", "blocks", "0", "attn", "qkv_proj"].joined(separator: separator)
    let refiner = ["diffusion_model", "token_refiner", "blocks", "0", "attn", "qkv_proj"].joined(separator: separator)
    var header: [String: Any] = [
      prefix + ".lora_A.weight": ["dtype": "BF16", "shape": [32, 5376], "data_offsets": [0, 1]],
      prefix + ".lora_B.weight": ["dtype": "BF16", "shape": [21504, 32], "data_offsets": [1, 2]],
      refiner + ".lora_A.weight": ["dtype": "BF16", "shape": [32, 5376], "data_offsets": [2, 3]],
      refiner + ".lora_B.weight": ["dtype": "BF16", "shape": [21504, 32], "data_offsets": [3, 4]],
    ]
    if let metadata { header["__metadata__"] = metadata }
    return header
  }

  @Test func taggedH3ImageLoRAImportsAsH3Image() {
    let header = Self.h3Header(metadata: ["ss_base_model_version": "minimax_h3_image", "format": "pt"])
    #expect(ModelLibrary.loraFamilyHint(header: header) == .version(.minimaxH3Image))
  }

  @Test func untaggedH3LoRAAsks() {
    #expect(ModelLibrary.loraFamilyHint(header: Self.h3Header(metadata: nil)) == .minimaxH3)
    #expect(ModelLibrary.loraFamilyHint(header: Self.h3Header(metadata: ["ss_base_model_version": "something_else"])) == .minimaxH3)
    // Kohya-style names with underscores and lora_down, as the engine's check reads them.
    let kohya: [String: Any] = [
      "lora_unet_token_refiner_blocks_0_attn_qkv_proj.lora_down.weight": ["dtype": "F16", "shape": [16, 5376], "data_offsets": [0, 1]],
    ]
    #expect(ModelLibrary.loraFamilyHint(header: kohya) == .minimaxH3)
    // PEFT with an adapter name (HiDream E1 style) and SD-Forge's `::lora::1` down weights.
    let peft: [String: Any] = [
      "base_model.model.token_refiner.blocks.0.attn.qkv_proj.lora_A.default.weight": ["dtype": "F16", "shape": [16, 5376], "data_offsets": [0, 1]],
    ]
    #expect(ModelLibrary.loraFamilyHint(header: peft) == .minimaxH3)
    let forge: [String: Any] = [
      "diffusion_model.token_refiner.blocks.0.attn.qkv_proj::lora::1": ["dtype": "F16", "shape": [16, 5376], "data_offsets": [0, 1]],
    ]
    #expect(ModelLibrary.loraFamilyHint(header: forge) == .minimaxH3)
  }

  @Test func h3LoKrAsks() {
    let comfy: [String: Any] = [
      "diffusion_model.blocks.49.attn.qkv_proj.lokr_w1": ["dtype": "F16", "shape": [16, 16], "data_offsets": [0, 1]],
      "diffusion_model.blocks.49.attn.qkv_proj.lokr_w2": ["dtype": "F16", "shape": [1344, 336], "data_offsets": [1, 2]],
    ]
    #expect(ModelLibrary.loraFamilyHint(header: comfy) == .minimaxH3)
    let lycoris: [String: Any] = [
      "lycoris_token_refiner_refiner_blocks_0_attn_to_q.lokr_w2_a": ["dtype": "F16", "shape": [448, 8], "data_offsets": [0, 1]],
    ]
    #expect(ModelLibrary.loraFamilyHint(header: lycoris) == .minimaxH3)
    // A LoKr on another model's blocks.
    let flux: [String: Any] = [
      "lora_unet_double_blocks_18_img_attn_qkv.lokr_w1": ["dtype": "F16", "shape": [16, 16], "data_offsets": [0, 1]],
    ]
    #expect(ModelLibrary.loraFamilyHint(header: flux) == nil)
    // Qwen Image 2.1's (its attention is 4,096 wide, H3's 5,376): left to the engine, which
    // tells it from the layer names and factor widths.
    let qwen: [String: Any] = [
      "diffusion_model.transformer_blocks.31.attn.to_q.lokr_w1": ["dtype": "BF16", "shape": [4, 16], "data_offsets": [0, 1]],
      "diffusion_model.transformer_blocks.31.attn.to_q.lokr_w2": ["dtype": "BF16", "shape": [1024, 256], "data_offsets": [1, 2]],
      "diffusion_model.transformer_blocks.0.img_mlp.gate_up.lokr_w1": ["dtype": "BF16", "shape": [8, 8], "data_offsets": [2, 3]],
      "diffusion_model.transformer_blocks.0.img_mlp.gate_up.lokr_w2_a": ["dtype": "BF16", "shape": [3072, 16], "data_offsets": [3, 4]],
      "diffusion_model.transformer_blocks.0.img_mlp.gate_up.lokr_w2_b": ["dtype": "BF16", "shape": [16, 512], "data_offsets": [4, 5]],
    ]
    #expect(ModelLibrary.loraFamilyHint(header: qwen) == nil)
  }

  @Test func otherLoRAsAreLeftToTheEngine() {
    // Same names, another width: not H3.
    let narrow: [String: Any] = [
      "diffusion_model.token_refiner.blocks.0.attn.qkv_proj.lora_A.weight": ["dtype": "BF16", "shape": [32, 3072], "data_offsets": [0, 1]],
    ]
    #expect(ModelLibrary.loraFamilyHint(header: narrow) == nil)
    // H3-wide, but not in the blocks the engine checks.
    let elsewhere: [String: Any] = [
      "diffusion_model.blocks.0.mlp.fc1.lora_A.weight": ["dtype": "BF16", "shape": [32, 5376], "data_offsets": [0, 1]],
    ]
    #expect(ModelLibrary.loraFamilyHint(header: elsewhere) == nil)
    #expect(ModelLibrary.loraFamilyHint(header: ["__metadata__": ["ss_base_model_version": "flux_1"]]) == nil)
  }

  /// A header shaped like ai-toolkit's Ideogram 4.6 dev LoRA (plain lora_A/B on the layers'
  /// attention, feed-forward and AdaLN), with `metadata` as its `__metadata__`.
  private static func ideogramHeader(metadata: [String: String]?, referenceProjection: Bool = false) -> [String: Any] {
    var header: [String: Any] = [
      "diffusion_model.layers.0.attention.qkv.lora_A.weight": ["dtype": "BF16", "shape": [32, 4608], "data_offsets": [0, 1]],
      "diffusion_model.layers.0.attention.qkv.lora_B.weight": ["dtype": "BF16", "shape": [13824, 32], "data_offsets": [1, 2]],
      "diffusion_model.layers.0.adaln_modulation.lora_A.weight": ["dtype": "BF16", "shape": [32, 512], "data_offsets": [2, 3]],
    ]
    if referenceProjection {
      header["diffusion_model.ref_latent_proj.lora_A.weight"] = ["dtype": "BF16", "shape": [32, 128], "data_offsets": [3, 4]]
    }
    if let metadata { header["__metadata__"] = metadata }
    return header
  }

  @Test func ideogramLoRAsSayWhichVersionTheyWereTrainedFor() {
    let hint = { (tag: String?) in
      ModelLibrary.loraFamilyHint(header: Self.ideogramHeader(metadata: tag.map { ["ss_base_model_version": $0] }))
    }
    // ai-toolkit's tag for 4.6, and other spellings of it.
    for tag in ["ideogram4.6", "Ideogram_4_6", "ideogram46", "ideogram-4.6-dev"] {
      #expect(hint(tag) == .ideogram4(LoRAVersions.ideogram46), "\(tag)")
    }
    // Only the plain names of Ideogram 4 are 4.0, in any case.
    for tag in ["ideogram4", "ideogram4.0", "ideogram_4", "IDEOGRAM4", "Ideogram4.0"] {
      #expect(hint(tag) == .ideogram4(LoRAVersions.ideogram40), "\(tag)")
    }
    // Anything else, or nothing, leaves it fitting both, and the family to the engine.
    for tag in ["ideogram", "ideogram_4.0", "ideogram4-dev", "z_image", "flux_46"] {
      #expect(hint(tag) == nil, "\(tag)")
    }
    #expect(hint(nil) == nil)
    // Only 4.6 has the reference-image projection: a LoRA with weights for it is for 4.6,
    // whatever its tag says.
    #expect(ModelLibrary.loraFamilyHint(header: Self.ideogramHeader(metadata: nil, referenceProjection: true)) == .ideogram4(LoRAVersions.ideogram46))
    #expect(
      ModelLibrary.loraFamilyHint(header: Self.ideogramHeader(metadata: ["ss_base_model_version": "ideogram4"], referenceProjection: true))
        == .ideogram4(LoRAVersions.ideogram46))
    // H3 Image's tag still wins over everything.
    #expect(ModelLibrary.loraFamilyHint(header: Self.h3Header(metadata: ["ss_base_model_version": "minimax_h3_image"])) == .version(.minimaxH3Image))
  }

  /// `SafetensorsHeader.read` on a file written here: the length prefix, then the JSON.
  @Test func readsSafetensorsHeader() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("LoRAHeader-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("h3.safetensors")
    let json = try JSONSerialization.data(withJSONObject: Self.h3Header(metadata: ["ss_base_model_version": "minimax_h3_image"]))
    var data = withUnsafeBytes(of: UInt64(json.count).littleEndian) { Data($0) }
    data.append(json)
    data.append(Data(count: 4))
    try data.write(to: url)
    let header = try #require(try SafetensorsHeader.read(url))
    #expect(ModelLibrary.loraFamilyHint(header: header) == .version(.minimaxH3Image))
    let notSafetensors = folder.appendingPathComponent("x.safetensors")
    try Data("hello".utf8).write(to: notSafetensors)
    #expect(try SafetensorsHeader.read(notSafetensors) == nil)
    // A length prefix too big for Int, or longer than the file, is not a header.
    for length in [UInt64.max, UInt64(Int.max) + 1, 1_000] {
      let bogus = folder.appendingPathComponent("bogus.safetensors")
      var bytes = withUnsafeBytes(of: length.littleEndian) { Data($0) }
      bytes.append(Data("{}".utf8))
      try bytes.write(to: bogus)
      #expect(try SafetensorsHeader.read(bogus) == nil)
    }
  }

  private static let folder = URL(fileURLWithPath: "/tmp/models", isDirectory: true)

  private static func lora(
    _ name: String, _ file: String, prefix: String = "", version: String = "flux1", present: Bool,
    weight: ModelLibrary.Weight? = nil
  ) -> ModelLibrary.LoRA {
    ModelLibrary.LoRA(
      name: name, file: file, prefix: prefix, version: version, size: present ? 1 : nil,
      source: .atelier(folder), folder: present ? folder : nil, weight: weight)
  }

  /// The pairwise version this replaced, as it was.
  private static func reference(_ loras: [ModelLibrary.LoRA]) -> [ModelLibrary.LoRA] {
    func normalized(_ text: String) -> String {
      text.lowercased()
        .replacingOccurrences(of: "[^a-z0-9.]+", with: "_", options: .regularExpression)
        .replacingOccurrences(of: "\\.ckpt$", with: "", options: .regularExpression)
        .replacingOccurrences(of: "(_lora)?(_(f16|q8p|q6p|q5p|i8x|8_?bit))?_*$", with: "", options: .regularExpression)
        .replacingOccurrences(of: "^_+", with: "", options: .regularExpression)
    }
    func keys(_ lora: ModelLibrary.LoRA) -> Set<String> { [normalized(lora.file), normalized(lora.name)] }
    let present = loras.filter(\.isDownloaded)
    var missing = loras.filter { !$0.isDownloaded }
    var result = present
    for index in result.indices {
      let copy = result[index]
      guard let match = missing.firstIndex(where: { $0.version == copy.version && !keys($0).isDisjoint(with: keys(copy)) }) else { continue }
      if copy.prefix.trimmingCharacters(in: .whitespaces).isEmpty { result[index].prefix = missing[match].prefix }
      if copy.weight == nil { result[index].weight = missing[match].weight }
      if normalized(copy.name) == normalized(copy.file), normalized(copy.name) != copy.name.lowercased() || copy.name.contains("_") {
        result[index].name = missing[match].name
      }
      missing.remove(at: match)
    }
    return result + missing
  }

  @Test func copyTakesTheOriginalsNameAndTriggerWords() {
    let original = Self.lora("Age Slider v1 Krea", "age_slider_v1_krea_lora_f16.ckpt", prefix: "aged", present: false)
    let copy = Self.lora("age_slider_v1_krea_lora_q8p", "age_slider_v1_krea_lora_q8p.ckpt", present: true)
    let linked = ModelLibrary.linkingLoRACopies([original, copy])
    #expect(linked.count == 1)
    #expect(linked[0].file == copy.file)
    #expect(linked[0].name == "Age Slider v1 Krea")
    #expect(linked[0].prefix == "aged")
    #expect(linked == Self.reference([original, copy]))
  }

  @Test func otherFamiliesAndOwnTriggerWordsAreLeftAlone() {
    let original = Self.lora("Style", "style_lora_f16.ckpt", prefix: "old", version: "v1", present: false)
    let copy = Self.lora("Style", "style_lora_q8p.ckpt", prefix: "", version: "flux1", present: true)
    let keeps = Self.lora("Ink", "ink_lora_q8p.ckpt", prefix: "mine", present: true)
    let inkOriginal = Self.lora("Ink", "ink_lora_f16.ckpt", prefix: "theirs", present: false)
    let input = [original, copy, keeps, inkOriginal]
    let linked = ModelLibrary.linkingLoRACopies(input)
    #expect(linked == Self.reference(input))
    #expect(linked.map(\.file) == ["style_lora_q8p.ckpt", "ink_lora_q8p.ckpt", "style_lora_f16.ckpt"])
    #expect(linked[1].prefix == "mine")
  }

  @Test func eachOriginalLinksOnceInListOrder() {
    // Two copies match the same two originals: the first copy takes the first original.
    let input = [
      Self.lora("Dup", "dup_lora_f16.ckpt", prefix: "a", present: false),
      Self.lora("Dup", "dup_lora_q6p.ckpt", prefix: "b", present: false),
      Self.lora("dup_lora_q8p", "dup_lora_q8p.ckpt", present: true),
      Self.lora("dup_8bit", "dup_8bit.ckpt", present: true),
      Self.lora("dup_i8x", "dup_i8x.ckpt", present: true),
    ]
    let linked = ModelLibrary.linkingLoRACopies(input)
    #expect(linked == Self.reference(input))
    #expect(linked.map(\.prefix) == ["a", "b", ""])
  }

  /// A generated set with many near-collisions, compared against the pairwise version.
  @Test func matchesThePairwiseVersionOnAGeneratedSet() throws {
    var seeded = SplitMix(seed: 42)
    let half = try JSONDecoder().decode(ModelLibrary.Weight.self, from: Data(#"{"value": 0.5, "lowerBound": -1, "upperBound": 2}"#.utf8))
    let versions = ["flux1", "sdxl_base_v0.9", "v1"]
    let suffixes = ["_lora_f16.ckpt", "_lora_q8p.ckpt", "_q6p.ckpt", "_8_bit.ckpt", "_lora.ckpt", ".ckpt", "__lora_i8x.ckpt"]
    var input: [ModelLibrary.LoRA] = []
    for index in 0..<800 {
      let stem = "Pack \(Int.random(in: 0..<120, using: &seeded))"
      let fileStem = stem.lowercased().replacingOccurrences(of: " ", with: Bool.random(using: &seeded) ? "_" : "-")
      let file = fileStem + suffixes[Int.random(in: 0..<suffixes.count, using: &seeded)]
      let name = Bool.random(using: &seeded) ? stem : (file as NSString).deletingPathExtension
      let weight = Bool.random(using: &seeded) ? half : nil
      input.append(Self.lora(
        name, "\(index)_" + file, prefix: Bool.random(using: &seeded) ? "trigger \(index)" : " ",
        version: versions[Int.random(in: 0..<versions.count, using: &seeded)], present: Bool.random(using: &seeded), weight: weight))
      // Some without the index, so file keys collide too.
      if index % 3 == 0 {
        input.append(Self.lora(name, file, version: versions[index % 3], present: index % 2 == 0))
      }
    }
    let linked = ModelLibrary.linkingLoRACopies(input)
    #expect(linked == Self.reference(input))
    // The set does exercise linking: plenty of pairs merge, and some names change.
    #expect(input.count - linked.count > 50)
    #expect(Set(linked.map(\.name)) != Set(input.filter(\.isDownloaded).map(\.name)))
  }

  @Test func fiveHundredByFiveHundredIsQuick() {
    var input: [ModelLibrary.LoRA] = []
    for index in 0..<500 {
      input.append(Self.lora("Style \(index)", "style_\(index)_lora_f16.ckpt", prefix: "t\(index)", present: false))
    }
    for index in 0..<500 {
      // Half are copies of a missing original; half match nothing, the slow case pairwise.
      let file = index % 2 == 0 ? "style_\(index)_lora_q8p.ckpt" : "other_\(index)_lora_q8p.ckpt"
      input.append(Self.lora((file as NSString).deletingPathExtension, file, present: true))
    }
    let start = ContinuousClock.now
    let linked = ModelLibrary.linkingLoRACopies(input)
    let elapsed = start.duration(to: .now)
    #expect(linked.count == 750)
    #expect(elapsed < .milliseconds(500), "took \(elapsed)")
  }
}

/// A seeded generator, so the generated set is the same on every run.
private struct SplitMix: RandomNumberGenerator {
  var state: UInt64
  init(seed: UInt64) { state = seed }
  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var z = state
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
  }
}
