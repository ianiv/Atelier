@preconcurrency import Diffusion
import Foundation
@preconcurrency import ImageGenerator
@preconcurrency import LocalImageGenerator
@preconcurrency import ModelZoo

/// The VAE files a model can decode (and encode) with in place of its own, and the check a run
/// makes before it uses one. A file fits when it's of the model's architecture (`VAEFamilies`) and
/// has the decoder of the model's own VAE file, tensor for tensor (`VAESignature`).
nonisolated enum VAEChoices {
  /// One VAE file a model can use.
  struct Option: Hashable, Sendable {
    var file: String
    var name: String
    /// Whether the file has no encoder of its own: the model's encoder then keeps making the
    /// latents the file decodes.
    var decoderOnly: Bool
  }

  /// What the VAE setting offers for one model.
  struct Offer: Equatable, Sendable {
    /// The model's own VAE file, nil for a model with none (HiDream O1).
    var modelDefault: String?
    var options: [Option]
    /// Why nothing can be picked: the model's own VAE is missing, or a server is too old to use another.
    var unavailableReason: String?
    /// The names imported VAEs were given, by file, for a chosen file the options don't list (one on
    /// a drive that isn't connected).
    var names: [String: String] = [:]

    static let none = Offer(modelDefault: nil, options: [])
  }

  /// What `model` can use on a server, from its catalog's `vaes` (nil from a server that predates
  /// `RemoteProtocol.vaeFeature`).
  static func offer(for model: String, serverOffers: [RemoteVAEOffer]?, serverName: String) -> Offer {
    guard let serverOffers else {
      return Offer(
        modelDefault: nil, options: [],
        unavailableReason: "\(serverName)'s Atelier is too old to use another VAE. Update Atelier there, or run on this device.")
    }
    // A catalog from before the model came to the server.
    guard let offer = serverOffers.first(where: { $0.models.contains(model) }) else {
      return Offer(
        modelDefault: nil, options: [],
        unavailableReason: "\(serverName) hasn't listed this model's VAEs. Pick it again in Run on to refresh its models.")
    }
    return Offer(
      modelDefault: offer.modelDefault,
      options: offer.options.map { Option(file: $0.file, name: $0.name, decoderOnly: $0.decoderOnly) },
      unavailableReason: offer.unavailableReason.map { "On \(serverName): \($0)" })
  }

  /// How a run uses a chosen file: the engine's `autoencoderForDecoding` / `autoencoderForEncoding`.
  struct Override: Equatable, Sendable {
    var decoding: String?
    var encoding: String?

    static let none = Override(decoding: nil, encoding: nil)
  }

  /// `file` when it can name a file in a models folder: a plain file name, as settings read from a
  /// project, an image, a preset, an agent or a paired device must be before the engine looks it
  /// up. Nil for an empty value or a path.
  static func validFile(_ file: String?) -> String? {
    guard let file, !file.isEmpty, file.count <= 255, !file.contains("/"), !file.contains("\\"), file != "..", file != "."
    else { return nil }
    return file
  }

  /// A readable name for a VAE file: its name without the extension.
  static func name(of file: String) -> String {
    (file as NSString).deletingPathExtension
  }

  /// The VAE file `model` decodes with: the one its specification names, or the engine's default
  /// for a model that names none, as `ModelLibrary.files(of:)` lists it among the files a run needs.
  /// The engine falls back to its default (Stable Diffusion's) when the named file is missing
  /// (`LocalImageGenerator.autoencoderFiles`), but a run without the file is refused first
  /// (`ownVAEMissing`, in `GenerationEngine.generate`), so that fallback never decodes another
  /// kind's latents.
  static func modelDefault(of model: String) -> String {
    modelDefault(named: ModelZoo.autoencoderForModel(model))
  }

  /// `modelDefault` for a specification naming `autoencoder`, whether a models folder has it or not.
  static func modelDefault(named autoencoder: String?) -> String {
    autoencoder ?? ImageGeneratorUtils.defaultAutoencoder
  }

  /// Where a VAE file is, nil for one in no models folder.
  static func downloadedPath(_ file: String) -> String? {
    ModelZoo.isModelDownloaded(file) ? ModelZoo.filePathForModelDownloaded(file) : nil
  }

  /// The architecture of `model`'s VAE, nil when it has none.
  static func architecture(of model: String, families: VAEFamilies) -> VAEArchitecture? {
    families.architecture(of: ModelZoo.versionForModel(model), modifier: ModelZoo.modifierForModel(model))
  }

  /// Whether `file` could be a VAE of `architecture` by its name and where it's listed: one a
  /// specification of that architecture names, one imported for a family of it, or a `*vae*.ckpt`
  /// neither names, unless
  /// the architecture's network also serves another latent space (SD 1 and SDXL), where a file
  /// alone can't say which it was made for.
  static func isCandidate(_ file: String, of architecture: VAEArchitecture, families: VAEFamilies) -> Bool {
    if let owner = families.listedArchitecture(of: file) { return owner == architecture }
    return file.hasSuffix(".ckpt") && file.localizedCaseInsensitiveContains("vae") && !families.isAmbiguous(architecture)
  }

  /// The VAE files in the models folders (`folderFiles`, names) that fit `model`, besides its
  /// own. Reads the files' tensor tables: call it off the main actor.
  static func offer(for model: String, folderFiles: [String], families: VAEFamilies) -> Offer {
    guard let architecture = architecture(of: model, families: families) else { return .none }
    return offer(
      modelName: ModelZoo.specificationForModel(model)?.name ?? model, architecture: architecture,
      own: modelDefault(of: model), files: Set(folderFiles).union(families.files(of: architecture)),
      families: families, path: downloadedPath)
  }

  /// `offer`'s rules for a model named `modelName` of `architecture` whose own VAE file is `own`,
  /// among `files`; `path` is where a file is, nil for one in no models folder. Other files are
  /// measured against the model's own, so with it missing nothing is offered, and the row says why:
  /// the model can't run until it's there.
  static func offer(
    modelName: String, architecture: VAEArchitecture, own: String, files: Set<String>, families: VAEFamilies,
    path: (String) -> String?
  ) -> Offer {
    guard let ownPath = path(own) else {
      return Offer(
        modelDefault: own, options: [], unavailableReason: ownMissing(modelName: modelName, own: own), names: families.importedNames)
    }
    guard let reference = VAESignature.cached(path: ownPath) else {
      return Offer(modelDefault: own, options: [], names: families.importedNames)
    }
    let options = files.sorted().compactMap { file -> Option? in
      guard file != own, isCandidate(file, of: architecture, families: families), let filePath = path(file),
            let signature = VAESignature.cached(path: filePath),
            let fit = signature.fit(replacing: reference)
      else { return nil }
      return Option(file: file, name: families.name(of: file), decoderOnly: fit == .decoderOnly || architecture.encodesWithModel)
    }
    return Offer(modelDefault: own, options: options, names: families.importedNames)
  }

  /// Why a run of `model` can't start: it has a VAE and its own file (`modelDefault`, the one its
  /// specification names or the engine's default) is in no models folder. Nil when it's there, or
  /// the model has no VAE.
  static func ownVAEMissing(model: String, families: VAEFamilies) -> String? {
    guard architecture(of: model, families: families) != nil else { return nil }
    return ownVAEMissing(
      modelName: ModelZoo.specificationForModel(model)?.name ?? model, own: modelDefault(of: model), path: downloadedPath)
  }

  /// `ownVAEMissing`'s rule for a model named `modelName` whose own VAE file is `own`; `path` is
  /// where a file is, nil for one in no models folder.
  static func ownVAEMissing(modelName: String, own: String, path: (String) -> String?) -> String? {
    path(own) == nil ? ownMissing(modelName: modelName, own: own) : nil
  }

  private static func ownMissing(modelName: String, own: String) -> String {
    "\(modelName)'s own VAE, \(name(of: own)), isn't in any models folder, so it can't run, with that VAE or another."
  }

  /// Why a run of `model` can't use `file` as its VAE, on the device that runs it: the file is
  /// gone, belongs to another kind of model, doesn't have the model's decoder, or a LoRA brings a
  /// decoder of its own (LayerDiffuse, `LoRAZoo.alternativeDecoderForModel`). Otherwise how the
  /// engine uses it. Never falls back to the model's own VAE: a run asked for this file.
  static func override(model: String, file: String?, loras: [String], families: VAEFamilies) throws(Refusal) -> Override {
    guard let file else { return .none }
    let decoderLoRA = loras.first { LoRAZoo.alternativeDecoderForModel($0) != nil }
    return try override(
      file: file, modelName: ModelZoo.specificationForModel(model)?.name ?? model,
      architecture: architecture(of: model, families: families), own: modelDefault(of: model),
      decoderLoRA: decoderLoRA.map { LoRAZoo.specificationForModel($0)?.name ?? $0 }, families: families,
      path: downloadedPath)
  }

  /// `override`'s rules, in the order a run meets them, for a model named `modelName` of
  /// `architecture` whose own VAE file is `own`, with a LoRA named `decoderLoRA` that brings its
  /// own decoder, if any. `path` is where a file is, nil for one in no models folder.
  static func override(
    file: String, modelName: String, architecture: VAEArchitecture?, own: String, decoderLoRA: String?,
    families: VAEFamilies, path: (String) -> String?
  ) throws(Refusal) -> Override {
    guard file != own else { return .none }
    guard let architecture else {
      throw Refusal("\(modelName) has no VAE, so it can't use \(families.name(of: file)). Set VAE to Model Default.")
    }
    guard let filePath = path(file) else {
      throw Refusal("The VAE \(families.name(of: file)) isn't in any models folder. Pick another VAE, or Model Default.")
    }
    if let decoderLoRA {
      throw Refusal("\(decoderLoRA) brings its own decoder, so it can't run with the VAE \(families.name(of: file)). Set VAE to Model Default or remove the LoRA.")
    }
    guard let ownPath = path(own) else { throw Refusal(ownMissing(modelName: modelName, own: own)) }
    guard isCandidate(file, of: architecture, families: families),
          let reference = VAESignature.cached(path: ownPath),
          let signature = VAESignature.cached(path: filePath),
          let fit = signature.fit(replacing: reference)
    else {
      throw Refusal("The VAE \(families.name(of: file)) doesn't fit \(modelName). Pick another VAE, or Model Default.")
    }
    let encodes = fit == .full && !architecture.encodesWithModel
    return Override(decoding: file, encoding: encodes ? file : nil)
  }

  /// `override`, off the main actor: it may read the files' tensor tables.
  @concurrent static func checked(
    model: String, file: String?, loras: [String], families: VAEFamilies
  ) async throws(Refusal) -> Override {
    try override(model: model, file: file, loras: loras, families: families)
  }

  /// What each of `models` can use for VAE, worked out once per architecture and own VAE file,
  /// as a server lists them (`RemoteVAEOffer`) and agents see them. Reads the files' tensor
  /// tables, so off the main actor.
  @concurrent static func offers(models: [String], folderFiles: [String], families: VAEFamilies) async -> [RemoteVAEOffer] {
    struct Key: Hashable {
      var architecture: VAEArchitecture?
      var modelDefault: String
      /// A model whose own VAE is missing gets an offer of its own: its reason names it.
      var alone: String?
    }
    var offers: [Key: RemoteVAEOffer] = [:]
    var order: [Key] = []
    for model in models {
      let own = modelDefault(of: model)
      let key = Key(
        architecture: architecture(of: model, families: families), modelDefault: own,
        alone: ownVAEMissing(model: model, families: families) == nil ? nil : model)
      if offers[key] == nil {
        let offer = offer(for: model, folderFiles: folderFiles, families: families)
        offers[key] = RemoteVAEOffer(
          models: [], modelDefault: offer.modelDefault,
          options: offer.options.map { .init(file: $0.file, name: $0.name, decoderOnly: $0.decoderOnly) },
          unavailableReason: offer.unavailableReason)
        order.append(key)
      }
      offers[key]?.models.append(model)
    }
    return order.compactMap { offers[$0] }
  }

  /// A VAE that can't be used, with the message to show.
  struct Refusal: Error, LocalizedError {
    var message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
  }

  /// What the VAE choice becomes when the model changes from one whose VAE is of architecture
  /// `from` to one of `to`, whose own VAE file is `toDefault`: a file is kept when both are of one
  /// architecture; otherwise, and for Model Default or the new model's own file, it's the new
  /// model's `recommended` VAE (Model Default, unless its Default preset picks one).
  static func afterModelSwitch(
    _ file: String?, from: VAEArchitecture?, to: VAEArchitecture?, toDefault: String?, recommended: String?
  ) -> String? {
    guard let file, let from, from == to, file != toDefault else { return recommended }
    return file
  }
}
