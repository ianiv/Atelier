import Foundation
@preconcurrency import LocalImageGenerator
@preconcurrency import ModelZoo
import Observation

/// Whether an H3 upscale refines the enlarged video. The raw values are what AppStorage and saved
/// queues hold, so they never change.
nonisolated enum H3SecondPass: String, CaseIterable, Codable, Sendable {
  case off, subtle

  var title: String {
    switch self {
    case .off: "Off"
    case .subtle: "Subtle"
    }
  }
}

/// An H3 upscale's own settings.
nonisolated struct H3UpscaleSettings: Codable, Hashable, Sendable {
  var secondPass = H3SecondPass.subtle
  /// The model file the second pass runs; empty for none.
  var model = ""

  /// The model a run loads; nil without a second pass.
  var secondPassModel: String? { secondPass == .subtle && !model.isEmpty ? model : nil }

  /// The method as the Queue names it.
  var label: String {
    secondPassModel.map { "H3 with \(ModelZoo.humanReadableNameForModel($0))" } ?? "H3, no second pass"
  }
}

/// An installed MiniMax H3 video model, any of which can run the second pass.
nonisolated struct H3UpscaleModel: Identifiable, Hashable, Sendable {
  var file: String
  var name: String
  /// The file's size with its `-tensordata`.
  var bytes: Int64
  var isHyperFlow: Bool
  /// Its text encoder and VAE, those that no models folder has.
  var missing: [String] = []

  var id: String { file }

  /// HyperFlow first (its schedule has the second pass's steps), then the smallest: every kind
  /// runs two steps, so size decides the rest.
  static func preferred(_ models: [H3UpscaleModel]) -> H3UpscaleModel? {
    models.min { ($0.isHyperFlow ? 0 : 1, $0.bytes, $0.file) < ($1.isHyperFlow ? 0 : 1, $1.bytes, $1.file) }
  }

  /// `saved` while it's installed, else the preferred one; empty when there are none.
  static func resolved(_ saved: String, in models: [H3UpscaleModel]) -> String {
    models.contains { $0.file == saved } ? saved : preferred(models)?.file ?? ""
  }

  /// The H3 video models among `files`, never H3 Image's or a LoRA.
  static func files(in files: [String]) -> [String] {
    files.filter { ModelZoo.versionForModel($0) == .minimaxH3 && ModelZoo.specificationForModel($0) != nil }
  }

  /// Why `file` can't run a second pass: files it needs aren't there. Nil when it can.
  static func problem(_ file: String, in models: [H3UpscaleModel]) -> String? {
    guard let model = models.first(where: { $0.file == file }), !model.missing.isEmpty else { return nil }
    let one = model.missing.count == 1
    return "\(model.name) needs \(model.missing.joined(separator: " and ")), which \(one ? "isn't" : "aren't") in the models folder. Download \(one ? "it" : "them") in Models, or choose another H3 Model or Second Pass Off."
  }

  /// What `file` weighs, for an estimate; 0 for none, or one that isn't there.
  @concurrent static func bytes(of file: String?) async -> Int64 {
    guard let file else { return 0 }
    let path = ModelZoo.filePathForModelDownloaded(file)
    return [path, path + "-tensordata"].reduce(0) { $0 + (H3UpscalerFiles.size(of: URL(fileURLWithPath: $1)) ?? 0) }
  }

  @concurrent static func installed(in files: [String]) async -> [H3UpscaleModel] {
    var models: [H3UpscaleModel] = []
    for file in Self.files(in: files) {
      let bytes = await bytes(of: file)
      guard bytes > 0, let kind = MiniMaxH3VideoUpscale.kind(ofModel: file) else { continue }
      models.append(
        H3UpscaleModel(
          file: file, name: ModelZoo.humanReadableNameForModel(file), bytes: bytes, isHyperFlow: kind == .hyperFlow,
          missing: [ModelZoo.textEncoderForModel(file), ModelZoo.autoencoderForModel(file)].compactMap(\.self)
            .filter { !ModelZoo.isModelDownloaded($0) }))
    }
    return models.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }
}

/// The installed H3 video models as last looked, for the upscale sheets.
@MainActor
@Observable
final class H3UpscaleModelList {
  static let shared = H3UpscaleModelList()

  private var found: (files: [String], models: [H3UpscaleModel])?
  @ObservationIgnored private var looks = 0
  /// The files last asked about.
  @ObservationIgnored private var files: [String]?

  /// The models among `files`; nil until those files have been looked at, which isn't the same as
  /// there being none.
  func models(in files: [String]) -> [H3UpscaleModel]? {
    found?.files == files ? found?.models : nil
  }

  /// Looks again at the same files: what a model needs besides its own can have come or gone.
  func refresh() async {
    if let files { await refresh(files) }
  }

  func refresh(_ files: [String]) async {
    self.files = files
    looks += 1
    let look = looks
    let models = await H3UpscaleModel.installed(in: files)
    // A later look knows better, whichever ends first.
    guard look == looks else { return }
    found = (files, models)
  }
}
