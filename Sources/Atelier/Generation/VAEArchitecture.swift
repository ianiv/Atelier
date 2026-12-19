@preconcurrency import Diffusion
import Foundation
@preconcurrency import ModelZoo

/// Which VAE a model's latents need: the decoder the engine builds for its version and the latent
/// space it was trained in. Two models whose architectures are equal can use each other's VAE
/// files; a file of another architecture would build the wrong network or decode the latents into
/// noise. Mirrors the builder cases of `FirstStage.decode` and `FirstStage.encode`, `FirstStage`'s
/// scale factors, and `ModelZoo.latentsScalingForModel`'s latent statistics.
nonisolated struct VAEArchitecture: Hashable, Sendable, CustomStringConvertible {
  /// The network `FirstStage` builds: the same builder with the same channels and scale.
  var builder: String
  /// The latents it decodes: models whose latents share a scale and statistics.
  var latentSpace: String
  /// Qwen Image Layered and Qwen Image 2.1 decode to RGBA with a four-channel output layer
  /// (`AlternativeDecoderVersion.transparent`, set from the model in `LocalImageGenerator`).
  var isTransparent = false

  var description: String { "\(builder)/\(latentSpace)\(isTransparent ? "/transparent" : "")" }

  /// The architecture of a model of `version`, nil for one with no VAE (HiDream O1 makes pixels
  /// itself). A version this table doesn't know is an architecture of its own, which other models'
  /// files join only when their specifications share its VAE file (`VAEFamilies`).
  static func of(_ version: ModelVersion, modifier: SamplerModifier = .none) -> VAEArchitecture? {
    // The engine decodes Qwen Image Layered with its transparent decoder
    // (`LocalImageGenerator.generateTextOnly` and `generateImageOnly`:
    // `modifier == .qwenimageLayered || modelVersion == .qwenImage2_1`).
    let isTransparent = modifier == .qwenimageLayered || version == .qwenImage2_1
    let (builder, latentSpace): (String, String)
    switch version {
    case .hiDreamO1:
      return nil
    // KL-f8, 4 channels (`Decoder` with inputChannels 4); SD 1/2 scale latents by 0.18215, SDXL
    // and the models on its VAE by 0.13025.
    case .v1, .v2:
      (builder, latentSpace) = ("kl-f8-4", "sd")
    case .svdI2v:
      (builder, latentSpace) = ("kl-f8-4", "svd")
    case .sdxlBase, .sdxlRefiner, .ssd1b, .pixart, .auraflow:
      (builder, latentSpace) = ("kl-f8-4", "sdxl")
    // KL-f8, 16 channels without a quantization layer: SD3's scale and shift differ from FLUX.1's.
    case .sd3, .sd3Large:
      (builder, latentSpace) = ("kl-f8-16", "sd3")
    case .flux1, .hiDreamI1, .zImage:
      (builder, latentSpace) = ("kl-f8-16", "flux1")
    // KL-f8, 32 channels with a quantization layer (FLUX.2's VAE, `FirstStage.decode`).
    case .ernieImage, .flux2, .flux2_9b, .flux2_4b, .flux3_5b, .fibo2, .mossImage:
      (builder, latentSpace) = ("kl-f8-32", "flux2")
    case .ideogram4, .ideogram4_6:
      (builder, latentSpace) = ("kl-f8-32", "ideogram4")
    // Wan 2.1's causal 3D VAE (`WanDecoderCausal3D`, wan22 false), whose latent mean and std the
    // engine shares between these (`ModelZoo.latentsScalingForModel`).
    case .wan21_1_3b, .wan21_14b, .qwenImage, .krea2, .cosmos2_5_2b, .cosmos2_5_2_9b,
         .longcatVideoAvatar1_5:
      (builder, latentSpace) = ("wan21", "wan21")
    case .qwenImage2_1:
      (builder, latentSpace) = ("qwen-image-2.1", "qwen-image-2.1")
    case .wan22_5b:
      (builder, latentSpace) = ("wan22", "wan22")
    case .hunyuanVideo:
      (builder, latentSpace) = ("hunyuan", "hunyuan")
    case .ltx2:
      (builder, latentSpace) = ("ltx2", "ltx2")
    case .ltx2_3:
      (builder, latentSpace) = ("ltx2.3", "ltx2.3")
    // H3 video and H3 Image share latent statistics but not a network: video's is causal 3D with
    // an audio VAE beside it.
    case .minimaxH3:
      (builder, latentSpace) = ("minimax-h3", "minimax-h3")
    case .minimaxH3Image:
      (builder, latentSpace) = ("minimax-h3-image", "minimax-h3")
    case .seedvr2_3b, .seedvr2_7b:
      (builder, latentSpace) = ("seedvr2", "seedvr2")
    case .kandinsky21:
      (builder, latentSpace) = ("movq", "kandinsky2.1")
    // Stable Cascade decodes stage B's latents with stage A, whatever the stage.
    case .wurstchenStageC, .wurstchenStageB:
      (builder, latentSpace) = ("wurstchen-a", "wurstchen")
    @unknown default:
      (builder, latentSpace) = ("version:" + version.rawValue, version.rawValue)
    }
    return VAEArchitecture(builder: builder, latentSpace: latentSpace, isTransparent: isTransparent)
  }

  /// Stable Cascade encodes with an EfficientNet inside its stage C model
  /// (`LocalImageGenerator.generateImageOnly`), which no VAE file replaces; its VAE (stage A) only
  /// decodes.
  var encodesWithModel: Bool { builder == "wurstchen-a" }
}

/// Every model specification's VAE, grouped by architecture: which files belong to which models,
/// and which architectures share a network but not a latent space, so a file with no
/// specification can't say which one it was trained for.
nonisolated struct VAEFamilies: Sendable {
  /// What the families are built from: a model specification, reduced to what matters here.
  struct Model: Sendable {
    var file: String
    var version: ModelVersion
    var modifier: SamplerModifier
    /// The specification's own `autoencoder`, nil when it names none.
    var autoencoder: String?
  }

  /// A VAE Atelier imported (`RegistryVAE`), with the family it was imported for.
  struct Imported: Sendable {
    var file: String
    var name: String
    var version: ModelVersion
    var modifier: SamplerModifier
  }

  /// Each architecture's joined form: architectures whose models name the same VAE file are one
  /// (a version this table doesn't know, or two the engine treats alike).
  private var canonical: [VAEArchitecture: VAEArchitecture] = [:]
  /// VAE files named by specifications, with their architecture.
  private(set) var architectureOfFile: [String: VAEArchitecture] = [:]
  /// Imported VAE files no specification names, with the architecture of the family each was
  /// imported for: what a signature alone can't tell where networks are shared (SD 1 and SDXL).
  private(set) var architectureOfImportedFile: [String: VAEArchitecture] = [:]
  /// The names imported VAEs were given, by file.
  private(set) var importedNames: [String: String] = [:]
  private var architectures: Set<VAEArchitecture> = []
  /// The model versions of each joined architecture, in the order the models listed them.
  private var versionsOfArchitecture: [VAEArchitecture: [ModelVersion]] = [:]

  init(models: [Model], imported: [Imported] = []) {
    var parent: [VAEArchitecture: VAEArchitecture] = [:]
    func find(_ architecture: VAEArchitecture) -> VAEArchitecture {
      var current = architecture
      while let next = parent[current], next != current { current = next }
      return current
    }
    func union(_ a: VAEArchitecture, _ b: VAEArchitecture) {
      let (rootA, rootB) = (find(a), find(b))
      guard rootA != rootB else { return }
      // The smaller name roots the group, so the result doesn't depend on the models' order.
      if rootA.description < rootB.description { parent[rootB] = rootA } else { parent[rootA] = rootB }
    }
    var firstArchitectureOfFile: [String: VAEArchitecture] = [:]
    for model in models {
      guard let architecture = VAEArchitecture.of(model.version, modifier: model.modifier) else { continue }
      architectures.insert(architecture)
      if parent[architecture] == nil { parent[architecture] = architecture }
      guard let file = model.autoencoder else { continue }
      if let other = firstArchitectureOfFile[file] {
        // One file decoding both: the same network and latents. Never across networks or
        // transparency, which a shared file can't make the same.
        if other.builder == architecture.builder || other.builder.hasPrefix("version:")
          || architecture.builder.hasPrefix("version:"), other.isTransparent == architecture.isTransparent
        {
          union(other, architecture)
        }
      } else {
        firstArchitectureOfFile[file] = architecture
      }
    }
    for architecture in architectures { canonical[architecture] = find(architecture) }
    architectureOfFile = firstArchitectureOfFile.mapValues { find($0) }
    for model in models {
      guard let architecture = VAEArchitecture.of(model.version, modifier: model.modifier) else { continue }
      let root = find(architecture)
      if versionsOfArchitecture[root]?.contains(model.version) != true { versionsOfArchitecture[root, default: []].append(model.version) }
    }
    // A file a specification names is that specification's, whatever an import recorded.
    for vae in imported where architectureOfFile[vae.file] == nil && architectureOfImportedFile[vae.file] == nil {
      guard let architecture = VAEArchitecture.of(vae.version, modifier: vae.modifier) else { continue }
      architectureOfImportedFile[vae.file] = canonical[architecture] ?? architecture
      importedNames[vae.file] = vae.name
    }
  }

  /// The families of every model the engine knows (`ModelZoo.availableSpecifications`), with the
  /// VAEs imported into the models folders' Atelier files.
  @MainActor static func current() -> VAEFamilies {
    VAEFamilies(
      models: ModelZoo.availableSpecifications.map {
        Model(file: $0.file, version: $0.version, modifier: $0.modifier ?? .none, autoencoder: $0.autoencoder)
      },
      imported: ModelLibrary.registry.merged.vaes.map {
        Imported(file: $0.entry.file, name: $0.entry.name, version: $0.entry.version, modifier: $0.entry.modifier ?? .none)
      })
  }

  /// The architecture `file` belongs to by where it's listed: a specification's VAE, or an
  /// imported one. Nil for a file neither names.
  func listedArchitecture(of file: String) -> VAEArchitecture? {
    architectureOfFile[file] ?? architectureOfImportedFile[file]
  }

  /// The name a VAE file shows: the one it was imported with, else the file name without its
  /// extension.
  func name(of file: String) -> String {
    importedNames[file] ?? (file as NSString).deletingPathExtension
  }

  /// The model families whose models decode with `architecture`, readable, as the VAE import and
  /// the VAEs sheet name them.
  func familyName(of architecture: VAEArchitecture) -> String {
    var names: [String] = []
    for version in versionsOfArchitecture[architecture] ?? [] {
      let name = ModelZoo.humanReadableNameForVersion(version)
      if !names.contains(name) { names.append(name) }
    }
    return names.isEmpty ? architecture.description : names.formatted(.list(type: .and))
  }

  /// A model's architecture, joined with those sharing its files.
  func architecture(of version: ModelVersion, modifier: SamplerModifier = .none) -> VAEArchitecture? {
    guard let architecture = VAEArchitecture.of(version, modifier: modifier) else { return nil }
    return canonical[architecture] ?? architecture
  }

  /// The VAE files specifications of `architecture` name.
  func files(of architecture: VAEArchitecture) -> [String] {
    architectureOfFile.filter { $0.value == architecture }.keys.sorted()
  }

  /// Whether another architecture builds the same network for other latents (SD 1 and SDXL, SD3
  /// and FLUX.1): a file no specification names could be either's, so it isn't offered for them.
  func isAmbiguous(_ architecture: VAEArchitecture) -> Bool {
    !siblings(of: architecture).isEmpty
  }

  /// The other architectures that build the same network for other latents, in a fixed order.
  func siblings(of architecture: VAEArchitecture) -> [VAEArchitecture] {
    Set(canonical.values).filter {
      $0 != architecture && $0.builder == architecture.builder && $0.isTransparent == architecture.isTransparent
    }.sorted { $0.description < $1.description }
  }

  /// The model versions whose models decode with `architecture`, in the order the models listed them.
  func versions(of architecture: VAEArchitecture) -> [ModelVersion] {
    versionsOfArchitecture[architecture] ?? []
  }
}
