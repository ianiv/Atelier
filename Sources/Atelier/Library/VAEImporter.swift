@preconcurrency import Diffusion
@preconcurrency import Fickling
import Foundation
@preconcurrency import ModelOp
@preconcurrency import ModelZoo
@preconcurrency import NNC
import Synchronization
import ZIPFoundation

/// What a `VAEConverter` makes of a file in a layout it reads.
nonisolated enum VAEConversionMatch: Sendable {
  /// A VAE for the model families of `versions`, with `modifier` when it decodes differently
  /// (Qwen Image Layered's transparent decoder). `family` names them for messages.
  case fits(versions: [ModelVersion], modifier: SamplerModifier, family: String)
  /// A VAE this converter recognizes but can't convert, and why.
  case problem(String)
}

/// Converts VAE files in a third-party layout (safetensors, or a PyTorch pickle) into the engine's
/// format, for `VAEImporter`.
nonisolated protocol VAEConverter: Sendable {
  /// What `url` is, nil when it isn't a VAE in a layout this converter reads.
  func inspect(_ url: URL) -> VAEConversionMatch?
  /// Writes the converted VAE for `candidate`'s family at `path`, under a temporary name that
  /// `verify` gets before the file takes its own; never replaces a file already at `path`.
  /// `latentStatistics` are the mean and standard deviation the engine decodes the family's
  /// latents with (`VAEImporter.latentStatistics(for:)`): FLUX.2's, which a FLUX.2 VAE's batch
  /// norm must hold, or MiniMax H3's for video and sound, which an H3 VAE's recorded statistics
  /// must match. The caller reads the source within its security scope.
  func convert(
    _ url: URL, for candidate: VAEImporter.Candidate, latentStatistics: VAEImporter.LatentStatistics?, to path: String,
    verify: (String) throws -> Void, progress: @escaping (Float) -> Void
  ) throws
}

/// MiniMax H3 Image's VAE as ComfyUI ships it, MiniMax's or another with its tensor names and
/// shapes (ostris's fine-tune), or in diffusers' names (`H3ImageVAEImporter.Source`).
nonisolated struct H3ImageVAEConverter: VAEConverter {
  func inspect(_ url: URL) -> VAEConversionMatch? {
    H3ImageVAEImporter.isVAE(url)
      ? .fits(versions: [.minimaxH3Image], modifier: .none, family: ModelZoo.humanReadableNameForVersion(.minimaxH3Image))
      : nil
  }

  func convert(
    _ url: URL, for _: VAEImporter.Candidate, latentStatistics _: VAEImporter.LatentStatistics?, to path: String,
    verify: (String) throws -> Void, progress: @escaping (Float) -> Void
  ) throws {
    try H3ImageVAEImporter.convert(url, to: path, verify: verify, progress: progress)
  }
}

/// Every family the engine's `AutoencoderImporter` converts (ModelOp, AutoencoderImporter.swift):
/// KL-f8 with 4, 16 and 32 latent channels (Stable Diffusion and SDXL, SD3 and FLUX.1, FLUX.2),
/// Wan 2.1 and 2.2, Qwen Image 2.1, Hunyuan Video, LTX-2 and LTX-2.3, and Stable Cascade's stage
/// A, in their original names (and ComfyUI's, which for these are the same, LDM's for Hunyuan, or
/// Wan's for Qwen Image 2.1, whose diffusers layout converts too), from safetensors or a PyTorch
/// pickle. Only a file that holds a VAE alone is one: a whole checkpoint has a VAE inside it too,
/// and goes to the model importer.
nonisolated struct EngineVAEConverter: VAEConverter {
  func inspect(_ url: URL) -> VAEConversionMatch? {
    guard let names = VAEImporter.tensorNames(of: url), VAEImporter.holdsVAEAlone(names) else { return nil }
    let detection: AutoencoderImporter.Detection?
    do {
      detection = try AutoencoderImporter.detect(filePath: url.path)
    } catch {
      return .problem(VAEImporter.message(for: error, candidate: nil))
    }
    guard let detection else {
      return .problem(
        "This VAE's layout isn't one Atelier can convert. A VAE already in Draw Things' format (a .ckpt) can be imported.")
    }
    let family = VAEImporter.familyName(of: detection.architecture, isTransparent: detection.isTransparent)
    guard detection.isConvertible else {
      return .problem(VAEImporter.layoutProblem(detection.layout, family: family))
    }
    return .fits(versions: detection.versions, modifier: detection.isTransparent ? .qwenimageLayered : .none, family: family)
  }

  func convert(
    _ url: URL, for candidate: VAEImporter.Candidate, latentStatistics: VAEImporter.LatentStatistics?, to path: String,
    verify: (String) throws -> Void, progress: @escaping (Float) -> Void
  ) throws {
    let fileManager = FileManager.default
    guard !fileManager.fileExists(atPath: path) else { throw VAEImporter.ImportError.exists((path as NSString).lastPathComponent) }
    // The engine writes `<destination>.part` and moves it to its destination once it reads back,
    // so its destination is this conversion's temporary name, which `verify` checks before the file
    // takes its own.
    let partial = path + ".part"
    try? fileManager.removeItem(atPath: partial)
    let importer = AutoencoderImporter(
      filePath: url.path, version: candidate.version, modifier: candidate.modifier == .qwenimageLayered ? .qwenimageLayered : .none)
    do {
      let conversion: AutoencoderImporter.Conversion
      do {
        conversion = try importer.import(to: partial, reference: candidate.referencePath, progress: progress)
      } catch {
        throw VAEImporter.ImportError.conversion(VAEImporter.message(for: error, candidate: candidate))
      }
      if let statistics = conversion.batchNormStatistics, let latentStatistics,
         let problem = VAEImporter.batchNormProblem(mean: statistics.mean, variance: statistics.variance, expected: latentStatistics)
      {
        throw VAEImporter.ImportError.conversion(problem)
      }
      try verify(partial)
      // moveItem fails rather than replace a file that appeared meanwhile.
      try fileManager.moveItem(atPath: partial, toPath: path)
    } catch {
      try? fileManager.removeItem(atPath: partial)
      throw error
    }
  }
}

/// Imports a VAE file as an alternative VAE: one already in the engine's format (an s4nnc store)
/// is copied, a safetensors or PyTorch one in a layout a `VAEConverter` reads is converted. Either way the
/// result must have the decoder (and the encoder, if it has one) of a VAE in the models folders,
/// tensor for tensor (`VAESignature`), which is also how the VAE setting decides a file fits a
/// model. The file goes in under a name of its own (`fileName(for:taken:)`), never a name a model
/// specification gives its VAE, so it can't take the place of a model's own VAE.
nonisolated enum VAEImporter {
  /// The converters for files not in the engine's format, asked in turn.
  static let converters: [any VAEConverter] = [H3ImageVAEConverter(), H3VideoVAEConverter(), EngineVAEConverter()]

  /// The latents' per-channel mean and standard deviation the engine decodes a family's latents
  /// with (`ModelZoo.latentsScalingForModel`).
  struct LatentStatistics: Hashable, Sendable {
    var mean: [Float]
    var std: [Float]
    /// MiniMax H3's audio latents', for its audio VAE.
    var audioMean: [Float]?
    var audioStd: [Float]?
  }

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
    /// A conversion failed or was refused, with the reason in words.
    case conversion(String)
    /// Another import is writing the same file.
    case busy(String)

    var errorDescription: String? {
      switch self {
      case .notReadable: "The VAE couldn't be read."
      case .referenceUnreadable(let file): "\(file), the VAE it was checked against, couldn't be read."
      case .incomplete: "The written VAE doesn't have every tensor it needs, so it was removed."
      case .exists(let file): "\(file) is already in the models folder, and an import never replaces a file."
      case .missingTensorData(let file):
        "\(file) keeps its weights in \(file)-tensordata beside it, which couldn't be read. Keep the two files together; on iPad, pick both of them."
      case .conversion(let message): message
      case .busy(let file): "Another import is writing \(file) right now."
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
    let access = ScopedAccess(url)
    defer { withExtendedLifetime(access) {} }
    if isEngineStore(url) {
      guard let signature = VAESignature.read(path: url.path) else { return .notVAE }
      let candidates = matches(signature, references: references, families: families)
      if candidates.isEmpty {
        return looksLikeVAE(signature)
          ? .problem("This VAE doesn't fit any model whose own VAE is in a models folder: its tensors match none of theirs.")
          : .notVAE
      }
      return .vae(.engine, candidates: candidates)
    }
    for (index, converter) in converters.enumerated() {
      switch converter.inspect(url) {
      case nil:
        continue
      case .problem(let problem):
        return .problem(problem)
      case .fits(let versions, let modifier, let family):
        let candidates = candidates(for: versions, modifier: modifier, references: references, families: families)
        guard !candidates.isEmpty else { return .problem(noReferenceProblem(family: family, versions: versions)) }
        return .vae(.converted(index), candidates: candidates)
      }
    }
    return .notVAE
  }

  /// The references of the families a converted VAE is for (`versions`, decoding with `modifier`),
  /// one per architecture, with the architectures sharing their network (`withSiblings`).
  static func candidates(
    for versions: [ModelVersion], modifier: SamplerModifier, references: [Candidate], families: VAEFamilies
  ) -> [Candidate] {
    let architectures = Set(versions.compactMap { families.architecture(of: $0, modifier: modifier) })
    return withSiblings(unique(references.filter { architectures.contains($0.architecture) }), families: families)
  }

  /// Why a VAE of `family` can't be imported yet: no model of it has its own VAE in a models
  /// folder, which the converted file is checked against (and for LTX-2, completed from).
  static func noReferenceProblem(family: String, versions: [ModelVersion]) -> String {
    let problem = "This is a \(family) VAE. It can be imported once a \(family) model's own VAE is in a models folder."
    if versions.contains(.minimaxH3) {
      return problem + " The parts the file doesn't have (the audio VAE beside a video VAE, or the video VAE beside an audio VAE) come from that VAE."
    }
    guard versions.contains(where: { [.ltx2, .ltx2_3].contains($0) }) else { return problem }
    return problem + " Its audio decoder and vocoder come from that VAE."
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
  /// FLUX.1), those families too, checked against the same reference: the tensors fit them all, so
  /// only the person can say which the file was made for, whichever of them has its own VAE in a
  /// models folder. Families whose models name the same VAE file (FLUX.2 and Ideogram 4) are one
  /// architecture in `VAEFamilies`, so they're one candidate, not siblings.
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

  /// What a link's file is as a VAE, from a stand-in with its header and no weights
  /// (`LinkDownload`): a family to import it for, a reason it can't be, or nil when it isn't a VAE
  /// a converter reads.
  static func linkInspection(_ url: URL) -> VAEConversionMatch? {
    for converter in converters {
      if let match = converter.inspect(url) { return match }
    }
    return nil
  }

  // MARK: - Third-party files

  /// The tensor names in a safetensors file or a PyTorch zip pickle, nil for anything else. Reads
  /// the header or the pickle, not the weights.
  static func tensorNames(of url: URL) -> [String]? {
    if let header = try? SafetensorsHeader.read(url) {
      return header.keys.filter { $0 != "__metadata__" }
    }
    guard let zip = Archive(url: url, accessMode: .read), let root = try? Interpreter.unpickle(zip: zip) else { return nil }
    // As AutoencoderImporter.load reads a pickle: its `state_dict` or `module` key, or the root object itself.
    let dictionary = root["state_dict"] as? Interpreter.Dictionary ?? root["module"] as? Interpreter.Dictionary ?? root
    var names: [String] = []
    dictionary.forEach { key, value in
      if value is TensorDescriptor { names.append(key) }
    }
    return names
  }

  /// Whether `names` are a VAE's alone: every name, without the prefixes a VAE has inside a
  /// checkpoint or a trainer's save (as `AutoencoderImporter` strips them), starts with a part a VAE
  /// has. A model checkpoint also has its diffusion model and text encoder, and isn't one.
  static func holdsVAEAlone(_ names: [String]) -> Bool {
    let stripsModel = !names.isEmpty && names.allSatisfy { $0.hasPrefix("model.") }
    let roots: Set = [
      "encoder", "decoder", "quant_conv", "post_quant_conv", "conv1", "conv2", "bn", "latents_mean", "latents_std",
      "per_channel_statistics", "model_ema", "in_block", "down_blocks", "up_blocks", "out_block", "vquantizer",
    ]
    var hasDecoder = false
    for name in names {
      var name = stripsModel ? String(name.dropFirst("model.".count)) : name
      for prefix in ["first_stage_model.", "vae."] where name.hasPrefix(prefix) { name.removeFirst(prefix.count) }
      let root = String(name.split(separator: ".", maxSplits: 1).first ?? "")
      guard roots.contains(root) else { return false }
      if root == "decoder" || root == "up_blocks" { hasDecoder = true }
    }
    return hasDecoder
  }

  /// The model families a VAE architecture of the engine's converter decodes for, readable.
  static func familyName(of architecture: AutoencoderImporter.Architecture, isTransparent: Bool = false) -> String {
    switch architecture {
    case .klF8(4): "Stable Diffusion and SDXL"
    case .klF8(16): "SD3 and FLUX.1"
    case .klF8(32): "FLUX.2"
    case .klF8(let channels): "KL-f8 (\(channels) channels)"
    case .wan2_1: isTransparent ? "Qwen Image Layered" : "Wan 2.1, Qwen Image and Krea 2"
    case .wan2_2: "Wan 2.2"
    case .qwenImage2_1: "Qwen Image 2.1"
    case .hunyuanVideo: "Hunyuan Video"
    case .ltx2: "LTX-2"
    case .ltx2_3: "LTX-2.3"
    case .wurstchenStageA: "Stable Cascade"
    }
  }

  /// Why a VAE in `layout` can't be converted.
  static func layoutProblem(_ layout: AutoencoderImporter.Layout, family: String?) -> String {
    let copy = family.map { "This copy of the \($0) VAE" } ?? "This VAE"
    return switch layout {
    case .twoDimensional:
      "\(copy) has its 3D convolutions cut down to 2D, which Atelier can't convert. Use the original or ComfyUI file."
    case .diffusers:
      "\(copy) uses the diffusers layout, which Atelier can't convert for it. Use the original or ComfyUI file."
    default:
      "\(copy) is laid out in a way Atelier can't convert. Use the original or ComfyUI file."
    }
  }

  /// `error` from `AutoencoderImporter` in words, for a conversion for `candidate` (nil while
  /// inspecting).
  static func message(for error: Error, candidate: Candidate?) -> String {
    let family = candidate?.family
    let reference = candidate?.reference
    func listed(_ names: [String]) -> String {
      let shown = names.prefix(3).joined(separator: ", ")
      return names.count > 3 ? "\(shown) and \(names.count - 3) more" : shown
    }
    func shape(_ dimensions: [Int]) -> String { dimensions.map(String.init).joined(separator: "×") }
    let against = reference ?? "the model's own VAE"
    if error is UnpickleError { return "This file isn't a PyTorch file Atelier can read." }
    guard let error = error as? AutoencoderImporter.Error else {
      return "The VAE couldn't be read: \(error.localizedDescription)"
    }
    switch error {
    case .unsupportedVersion(let version):
      return "Atelier can't convert VAEs for \(ModelZoo.humanReadableNameForVersion(version))."
    case .notAnAutoencoder:
      return "This file isn't a VAE Atelier can convert."
    case .architectureMismatch(let detected):
      if let candidate, AutoencoderImporter.Architecture(version: candidate.version) == detected {
        return candidate.modifier == .qwenimageLayered
          ? "This VAE's decoder has no alpha channel, so it isn't a VAE for Qwen Image Layered."
          : "This VAE's decoder has an alpha channel (Qwen Image Layered's), so it isn't a VAE for \(candidate.family)."
      }
      return "This is a \(familyName(of: detected)) VAE, not one for \(family ?? "this family")."
    case .layoutNotSupported(let layout):
      return layoutProblem(layout, family: family)
    case .duplicateTensor(let name):
      return "The file has the tensor \(name) twice, under two names."
    case .unmappedTensors(let names):
      return "The VAE has tensors Atelier doesn't know how to convert: \(listed(names))."
    case .destinationExists:
      return "A file with the VAE's name is already there, and an import never replaces one."
    case .referenceNotReadable:
      return "\(against), the VAE it's converted against, couldn't be read."
    case .shapeMismatch(let name, let expected, let actual):
      return "The tensor \(name) is \(shape(actual)), where \(against) has \(shape(expected)): it's a different network."
    case .unexpectedTensor(let name):
      // The engine names the converted tensor by its store key (`__decoder__[t-x]`), which says
      // nothing to a person; its part does.
      let part = name.hasPrefix("__encoder__") ? "encoder" : "decoder"
      return "The VAE's \(part) has a tensor that \(against) doesn't: it's a different network."
    case .missingDecoderWeights(let names):
      return "The VAE is missing decoder tensors: \(listed(names))."
    case .incompleteEncoder(let names):
      return "The VAE's encoder is incomplete, missing \(listed(names))."
    case .verificationFailed(let name):
      return "The converted VAE didn't read back into the engine's network (\(name))."
    case .tensorWritesFailed:
      return "Writing the converted VAE failed."
    }
  }

  /// Why a FLUX.2 VAE's latent batch norm (`bn.running_mean`, `bn.running_var`) can't be
  /// imported: the engine doesn't read it from the file but decodes with the family's own
  /// statistics (`ModelZoo.latentsScalingForModel`, whose standard deviation is
  /// √(running_var + 1e-4), FLUX.2's batch-norm epsilon), so a VAE trained with others would decode
  /// latents in the wrong scale. Differences within 1% of a channel's standard deviation are a
  /// copy's rounding (BF16 keeps about 0.4%). Nil when the statistics are the family's.
  static func batchNormProblem(mean: [Float], variance: [Float], expected: LatentStatistics) -> String? {
    let matches = mean.count == expected.mean.count && variance.count == expected.std.count
      && zip(zip(mean, variance), zip(expected.mean, expected.std)).allSatisfy { file, stock in
        let std = (file.1 + 1e-4).squareRoot()
        return abs(file.0 - stock.0) <= 0.01 * stock.1 && abs(std - stock.1) <= 0.01 * stock.1
      }
    return matches
      ? nil
      : "This VAE was trained with its own latent statistics (bn.running_mean and bn.running_var), and the engine decodes with the model's own, so its images would come out wrong."
  }

  /// The latent statistics the engine decodes FLUX.2's latent space with, which a FLUX.2 VAE's
  /// batch norm must hold (`batchNormProblem`), nil when no specification of it is known
  /// (`ModelZoo.latentsScalingForModel` reads them from a model's specification). Ideogram 4 shares
  /// FLUX.2's VAE file but decodes with statistics of its own, so they come from a model in FLUX.2's
  /// latent space whichever family the VAE is imported for.
  @MainActor static func flux2LatentStatistics() -> LatentStatistics? {
    guard let file = ModelZoo.availableSpecifications.first(where: { VAEArchitecture.of($0.version)?.latentSpace == "flux2" })?.file
    else { return nil }
    let scaling = ModelZoo.latentsScalingForModel(file)
    guard let mean = scaling.mean, let std = scaling.std else { return nil }
    return LatentStatistics(mean: mean, std: std)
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
    _ source: URL, format: Format, candidate: Candidate, latentStatistics: LatentStatistics? = nil, to path: String,
    progress: @escaping (Float) -> Void
  ) throws {
    let fileManager = FileManager.default
    let name = (path as NSString).lastPathComponent
    guard writing.withLock({ $0.insert(path).inserted }) else { throw ImportError.busy(name) }
    defer { _ = writing.withLock { $0.remove(path) } }
    guard !fileManager.fileExists(atPath: path), !fileManager.fileExists(atPath: path + "-tensordata") else {
      throw ImportError.exists(name)
    }
    let access = ScopedAccess(source)
    defer { withExtendedLifetime(access) {} }
    let referencePath = candidate.referencePath
    guard let reference = VAESignature.cached(path: referencePath) else {
      throw ImportError.referenceUnreadable((referencePath as NSString).lastPathComponent)
    }
    switch format {
    case .converted(let index):
      try converters[index].convert(
        source, for: candidate, latentStatistics: latentStatistics, to: path, verify: { try verify($0, fits: reference, as: nil) },
        progress: progress)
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

  /// The files being written now, so two imports never write the same file at once.
  private static let writing = Mutex<Set<String>>([])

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
