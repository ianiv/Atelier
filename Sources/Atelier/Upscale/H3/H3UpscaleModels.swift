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

  @concurrent static func installed(in files: [String]) async -> [H3UpscaleModel] {
    var models: [H3UpscaleModel] = []
    for file in Self.files(in: files) {
      let path = ModelZoo.filePathForModelDownloaded(file)
      guard let size = H3UpscalerFiles.size(of: URL(fileURLWithPath: path)), size > 0,
            let kind = MiniMaxH3VideoUpscale.kind(ofModel: file)
      else { continue }
      let weights = H3UpscalerFiles.size(of: URL(fileURLWithPath: path + "-tensordata")) ?? 0
      models.append(
        H3UpscaleModel(
          file: file, name: ModelZoo.humanReadableNameForModel(file), bytes: size + weights, isHyperFlow: kind == .hyperFlow))
    }
    return models.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }
}

/// The installed H3 video models as last looked, for the upscale sheets.
@MainActor
@Observable
final class H3UpscaleModelList {
  static let shared = H3UpscaleModelList()

  private(set) var models: [H3UpscaleModel] = []
  /// Whether the first look is done: until then an empty list doesn't mean there are none.
  private(set) var isLoaded = false

  func refresh(_ files: [String]) async {
    let found = await H3UpscaleModel.installed(in: files)
    models = found
    isLoaded = true
  }
}
