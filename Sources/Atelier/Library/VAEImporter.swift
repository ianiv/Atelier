@preconcurrency import Diffusion
import Foundation
@preconcurrency import ModelOp
@preconcurrency import ModelZoo
@preconcurrency import NNC

/// Converts one family's VAE from a safetensors layout into the engine's format, for
/// `VAEImporter`. Each family's layout needs its own tensor mapping, so a family is importable
/// from safetensors once it has one here (`VAEImporter.converters`).
nonisolated protocol VAEConverter: Sendable {
  /// A model family whose VAE architecture the converted file fits.
  var version: ModelVersion { get }
  /// Whether `url` is in the layout this converter reads.
  func accepts(_ url: URL) -> Bool
  /// Writes the converted VAE at `path`, under a temporary name that `verify` gets before the
  /// file takes its own; never replaces a file already at `path`.
  func convert(_ url: URL, to path: String, verify: (String) throws -> Void, progress: @escaping (Float) -> Void) throws
}

/// MiniMax H3 Image's VAE as ComfyUI ships it, MiniMax's or another with its tensor names and
/// shapes (ostris's fine-tune).
nonisolated struct H3ImageVAEConverter: VAEConverter {
  var version: ModelVersion { .minimaxH3Image }

  func accepts(_ url: URL) -> Bool { H3ImageVAEImporter.isVAE(url) }

  func convert(_ url: URL, to path: String, verify: (String) throws -> Void, progress: @escaping (Float) -> Void) throws {
    try H3ImageVAEImporter.convert(url, to: path, verify: verify, progress: progress)
  }
}

/// Imports a VAE file as an alternative VAE: one already in the engine's format (an s4nnc store)
/// is copied, a safetensors one in a layout a `VAEConverter` reads is converted. Either way the
/// result must have the decoder (and the encoder, if it has one) of a VAE in the models folders,
/// tensor for tensor (`VAESignature`), which is also how the VAE setting decides a file fits a
/// model. The file goes in under a name of its own (`fileName(for:taken:)`), never a name a model
/// specification gives its VAE, so it can't take the place of a model's own VAE.
nonisolated enum VAEImporter {
  /// The families importable from safetensors, by the converter that reads their layout.
  static let converters: [any VAEConverter] = [H3ImageVAEConverter()]

  /// A family a VAE file can be imported for.
  struct Candidate: Hashable, Sendable, Identifiable {
    var architecture: VAEArchitecture
    /// The family recorded in the VAE's entry (`RegistryVAE`).
    var version: ModelVersion
    var modifier: SamplerModifier
    /// The model families that decode with the architecture, readable.
    var family: String
    /// The VAE in a models folder the file was measured against, and where it is.
    var reference: String
    var referencePath: String

    var id: String { architecture.description }
  }

  /// How the file becomes a VAE file in a models folder.
  enum Format: Hashable, Sendable {
    /// Already the engine's format: copied as it is.
    case engine
    /// Converted by `converters[index]`.
    case converted(Int)
  }

  enum Inspection: Sendable {
    /// Not a VAE file: imported as a model, if it's one.
    case notVAE
    /// A VAE file that fits each of `candidates` (more than one where architectures share a
    /// network, SD 1 and SDXL).
    case vae(Format, candidates: [Candidate])
    /// A VAE file that can't be imported, and why.
    case problem(String)
  }

  enum ImportError: LocalizedError {
    case notReadable
    case referenceUnreadable(String)
    case incomplete
    case exists(String)
    case missingTensorData(String)

    var errorDescription: String? {
      switch self {
      case .notReadable: "The VAE couldn't be read."
      case .referenceUnreadable(let file): "\(file), the VAE it was checked against, couldn't be read."
      case .incomplete: "The written VAE doesn't have every tensor it needs, so it was removed."
      case .exists(let file): "\(file) is already in the models folder, and an import never replaces a file."
      case .missingTensorData(let file):
        "\(file) keeps its weights in \(file)-tensordata beside it, which couldn't be read. Keep the two files together; on iPad, pick both of them."
      }
    }
  }

  // MARK: - What a file fits

  /// One VAE file in a models folder for each architecture whose models name one: what files are
  /// measured against. The engine's default VAE (Stable Diffusion's, for a specification naming
  /// none) counts for SD 1 and 2.
  @MainActor static func references(families: VAEFamilies) -> [Candidate] {
    var named: [String: ModelZoo.Specification] = [:]
    for specification in ModelZoo.availableSpecifications {
      let file = VAEChoices.modelDefault(named: specification.autoencoder)
      guard named[file] == nil, specification.autoencoder != nil || [.v1, .v2].contains(specification.version) else { continue }
      named[file] = specification
    }
    return named.keys.sorted().compactMap { file in
      guard let specification = named[file],
            let architecture = families.architecture(of: specification.version, modifier: specification.modifier ?? .none),
            let path = VAEChoices.downloadedPath(file)
      else { return nil }
      // Only a modifier that changes the decoder (Qwen Image Layered's) is recorded: most say what
      // the model does (H3 Image's edit), not what decodes its latents.
      let modifier = specification.modifier ?? .none
      let decoderModifier = VAEArchitecture.of(specification.version, modifier: modifier) == VAEArchitecture.of(specification.version) ? .none : modifier
      return Candidate(
        architecture: architecture, version: specification.version, modifier: decoderModifier,
        family: families.familyName(of: architecture), reference: file, referencePath: path)
    }
  }

  /// What `url` is as a VAE, against the VAEs in the models folders (`references`). Reads the
  /// file's header or tensor table, so off the main actor.
  static func inspect(_ url: URL, references: [Candidate], families: VAEFamilies) -> Inspection {
    let pathExtension = url.pathExtension.lowercased()
    if pathExtension == "safetensors" {
      if let index = converters.firstIndex(where: { $0.accepts(url) }) {
        let version = converters[index].version
        let architecture = families.architecture(of: version)
        let candidates = withSiblings(unique(references.filter { $0.architecture == architecture }), families: families)
        guard !candidates.isEmpty else {
          let family = ModelZoo.humanReadableNameForVersion(version)
          return .problem("This is a \(family) VAE. It can be imported once a \(family) model's own VAE is in a models folder.")
        }
        return .vae(.converted(index), candidates: candidates)
      }
      guard let header = try? SafetensorsHeader.read(url) else { return .notVAE }
      return unsupportedProblem(header: header).map(Inspection.problem) ?? .notVAE
    }
    guard isEngineStore(url), let signature = VAESignature.read(path: url.path) else { return .notVAE }
    let candidates = matches(signature, references: references, families: families)
    if candidates.isEmpty {
      return looksLikeVAE(signature)
        ? .problem("This VAE doesn't fit any model whose own VAE is in a models folder: its tensors match none of theirs.")
        : .notVAE
    }
    return .vae(.engine, candidates: candidates)
  }

  /// The references `signature` can stand in for, one per architecture, with the architectures
  /// sharing their network (`withSiblings`).
  static func matches(_ signature: VAESignature, references: [Candidate], families: VAEFamilies) -> [Candidate] {
    withSiblings(
      unique(references.filter { reference in
        VAESignature.cached(path: reference.referencePath).map { signature.fit(replacing: $0) != nil } ?? false
      }), families: families)
  }

  /// `candidates` and, for each whose network also decodes other latents (SD 1 and SDXL, SD3 and
  /// FLUX.1, FLUX.2 and Ideogram 4), those families too, checked against the same reference: the
  /// tensors fit them all, so only the person can say which the file was made for, whichever of
  /// them has its own VAE in a models folder.
  static func withSiblings(_ candidates: [Candidate], families: VAEFamilies) -> [Candidate] {
    var result = candidates
    for candidate in candidates {
      for sibling in families.siblings(of: candidate.architecture) where !result.contains(where: { $0.architecture == sibling }) {
        guard let version = families.versions(of: sibling).first(where: { families.architecture(of: $0) == sibling }) else { continue }
        result.append(Candidate(
          architecture: sibling, version: version, modifier: .none, family: families.familyName(of: sibling),
          reference: candidate.reference, referencePath: candidate.referencePath))
      }
    }
    return result
  }

  private static func unique(_ candidates: [Candidate]) -> [Candidate] {
    var seen = Set<VAEArchitecture>()
    return candidates.filter { seen.insert($0.architecture).inserted }
  }

  /// Whether the file is an s4nnc store (SQLite), the engine's format.
  static func isEngineStore(_ url: URL) -> Bool {
    guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
    defer { try? handle.close() }
    return (try? handle.read(upToCount: 16)) == Data("SQLite format 3\0".utf8)
  }

  /// Whether every part of a store is a VAE's: the engine names a VAE's parts `__decoder__`,
  /// `__encoder__`, `__video_decoder__` and so on, a model's `__unet__`, `__dit__` and the like.
  static func looksLikeVAE(_ signature: VAESignature) -> Bool {
    let names = signature.decoder.keys.map(\.self) + signature.encoder.keys.map(\.self)
    return !signature.decoder.isEmpty && names.allSatisfy { name in
      (name.split(separator: "[", maxSplits: 1).first.map(String.init) ?? name).contains("coder")
    }
  }

  /// Why a safetensors file that holds only a VAE can't be imported: its family's layout has no
  /// converter yet. Nil for a file that isn't a VAE alone (a model checkpoint, which has a VAE
  /// inside it, goes on to the model importer).
  static func unsupportedProblem(header: [String: Any]) -> String? {
    var shapes: [String: [Int]] = [:]
    for (key, value) in header where key != "__metadata__" {
      var name = key
      for prefix in ["first_stage_model.", "vae."] where name.hasPrefix(prefix) { name.removeFirst(prefix.count) }
      shapes[name] = ((value as? [String: Any])?["shape"] as? [NSNumber])?.map(\.intValue) ?? []
    }
    let roots: Set = [
      "encoder", "decoder", "quant_conv", "post_quant_conv", "conv1", "conv2", "bn", "latents_mean", "latents_std",
      "per_channel_statistics",
    ]
    guard shapes.keys.contains(where: { $0.hasPrefix("decoder.") }),
          shapes.keys.allSatisfy({ roots.contains(String($0.split(separator: ".").first ?? "")) })
    else { return nil }
    let ckptHint = "A VAE already in Draw Things' format (.ckpt) can be imported."
    if shapes["decoder.x_embedder.weight"] != nil, shapes.keys.contains(where: { $0.hasPrefix("decoder.transformer_blocks.") }) {
      return "MiniMax H3 Image VAEs in the diffusers layout can't be converted yet; the ComfyUI layout (one file, with to_qkv tensors) can. \(ckptHint)"
    }
    var family: String?
    if let conv = shapes["decoder.conv_in.weight"], conv.count == 4 {
      family = switch conv[1] {
      case 4: "Stable Diffusion and SDXL"
      case 16: "SD3 and FLUX.1"
      case 32: "FLUX.2"
      default: nil
      }
    } else if let conv = shapes["decoder.conv1.weight"], conv.count == 5 {
      family = switch conv[1] {
      case 16: "Wan 2.1, Qwen Image and Krea 2"
      case 48: "Wan 2.2"
      default: nil
      }
    }
    guard let family else {
      return "This VAE's .safetensors layout can't be converted yet. \(ckptHint)"
    }
    return "\(family) VAEs can't be converted from .safetensors yet. \(ckptHint)"
  }

  // MARK: - Writing

  /// `<stem>-vae_f16.ckpt` for `source`, numbered (`<stem>-2-vae_f16.ckpt`) while `taken` says a
  /// name is (in a models folder, or named by a specification or a list entry, whether its file is
  /// there or not). The stem is the source's name cleaned up as Draw Things names files, without the
  /// precision and "vae" endings that the new name adds back. The hyphen is what ModelImporter's
  /// names can't have (`Importer.cleanup` turns it into `_`), so a checkpoint imported later never
  /// writes its own `<name>_vae_f16.ckpt` over an imported VAE.
  static func fileName(for source: URL, taken: (String) -> Bool) -> String {
    var stem = Importer.cleanup(filename: source.deletingPathExtension().lastPathComponent)
    let endings = ["_fp16", "_bf16", "_fp32", "_fp8", "_f16", "_f32", ".fp16", ".bf16", "_vae", ".vae"]
    while let ending = endings.first(where: { stem.hasSuffix($0) && stem.count > $0.count }) {
      stem.removeLast(ending.count)
    }
    if stem.isEmpty { stem = "vae" }
    var candidate = stem + "-vae_f16.ckpt"
    var counter = 2
    while taken(candidate) {
      candidate = "\(stem)-\(counter)-vae_f16.ckpt"
      counter += 1
    }
    return candidate
  }

  /// Writes `source` as a VAE file at `path`: copied (with its `-tensordata`, if it has one) or
  /// converted, under a `.part` name until it reads back with every tensor `referencePath`'s VAE
  /// decodes with, then moved into place. s4nnc's writes don't report a tensor they skip, so the
  /// read-back is what says the file is whole. Never replaces a file.
  static func write(
    _ source: URL, format: Format, referencePath: String, to path: String, progress: @escaping (Float) -> Void
  ) throws {
    let fileManager = FileManager.default
    let name = (path as NSString).lastPathComponent
    guard !fileManager.fileExists(atPath: path), !fileManager.fileExists(atPath: path + "-tensordata") else {
      throw ImportError.exists(name)
    }
    guard let reference = VAESignature.cached(path: referencePath) else {
      throw ImportError.referenceUnreadable((referencePath as NSString).lastPathComponent)
    }
    switch format {
    case .converted(let index):
      try converters[index].convert(source, to: path, verify: { try verify($0, fits: reference, as: nil) }, progress: progress)
    case .engine:
      guard let expected = VAESignature.read(path: source.path) else { throw ImportError.notReadable }
      let partial = path + ".part"
      let sidecar = source.path + "-tensordata"
      let hasSidecar = fileManager.fileExists(atPath: sidecar)
      if hasSidecar, !fileManager.isReadableFile(atPath: sidecar) { throw ImportError.missingTensorData(source.lastPathComponent) }
      func removePartial() {
        try? fileManager.removeItem(atPath: partial)
        try? fileManager.removeItem(atPath: partial + "-tensordata")
      }
      removePartial()
      var movedSidecar = false
      do {
        progress(0)
        try fileManager.copyItem(atPath: source.path, toPath: partial)
        if hasSidecar {
          do {
            try fileManager.copyItem(atPath: sidecar, toPath: partial + "-tensordata")
          } catch {
            throw ImportError.missingTensorData(source.lastPathComponent)
          }
        }
        progress(0.9)
        do {
          try verify(partial, fits: reference, as: expected)
        } catch ImportError.incomplete where !hasSidecar && readsTable(partial, matching: expected) {
          // Every tensor is listed but the weights don't read: they're in a -tensordata file
          // that wasn't there to copy.
          throw ImportError.missingTensorData(source.lastPathComponent)
        }
        if hasSidecar {
          try fileManager.moveItem(atPath: partial + "-tensordata", toPath: path + "-tensordata")
          movedSidecar = true
        }
        // moveItem fails rather than replace a file that appeared meanwhile.
        try fileManager.moveItem(atPath: partial, toPath: path)
        progress(1)
      } catch {
        removePartial()
        if movedSidecar { try? fileManager.removeItem(atPath: path + "-tensordata") }
        throw error
      }
    }
  }

  /// Throws unless the file at `path` can stand in for `reference`, and, when given, has exactly
  /// the tensors of `expected` (the file it was copied from).
  static func verify(_ path: String, fits reference: VAESignature, as expected: VAESignature?) throws {
    guard let written = VAESignature.read(path: path), written.fit(replacing: reference) != nil,
          expected.map({ $0 == written }) ?? true, readsWeights(path, signature: written)
    else { throw ImportError.incomplete }
  }

  /// Whether the file at `path` lists exactly `expected`'s tensors.
  private static func readsTable(_ path: String, matching expected: VAESignature) -> Bool {
    VAESignature.read(path: path) == expected
  }

  /// Whether the largest decoder tensor reads with its data, from the file or its `-tensordata`
  /// (`TensorData.externalStore`), as the engine reads it: the tensor table alone doesn't say the
  /// weights are there. The largest is the one most likely kept in the `-tensordata` file.
  /// Every codec the engine reads weights with (`FirstStage` reads VAEs with `.q6p, .q8p, .i8x,
  /// .ezm7` and the external store; other loaders add `.q4p, .q5p, .q7p, .fpzip`), without `.jit`,
  /// whose loading may rewrite the file.
  private static let weightCodecs: DynamicGraph.Store.Codec = [
    .externalData, .q4p, .q5p, .q6p, .q7p, .q8p, .i8x, .ezm7, .fpzip, .zip,
  ]

  static func readsWeights(_ path: String, signature: VAESignature) -> Bool {
    guard let name = signature.decoder.max(by: { $0.value.reduce(1, *) < $1.value.reduce(1, *) })?.key else { return false }
    let graph = DynamicGraph()
    var read = false
    graph.openStore(path, flags: .readOnly, externalStore: TensorData.externalStore(filePath: path)) { store in
      read = store.read(name, codec: weightCodecs) != nil
    }
    return read
  }
}
