@preconcurrency import _MediaGenerationKit
import Foundation
@preconcurrency import ModelZoo

/// The community model list, fetched by the app rather than MGK. `ModelZooLoader.specifications(from: .remote)`
/// stores an empty list when its one fetch fails and never tries again, and its cache is private,
/// so a failed fetch at launch would hide every community model until a relaunch. Here the list is
/// fetched at most once per `interval` (`CatalogFetcher`), and the last good copy is kept on disk;
/// until one exists, the copy shipped with the app (community-models.json) stands in. The list joins
/// `ModelZoo.availableSpecifications`, which MGK lists as its built-in source, and listings ask MGK
/// offline, so MGK never fetches the catalog for them. models.drawthings.ai is hosted on GitHub
/// Pages, which firewalls show as github.com.
///
/// To refresh the copy before a release:
///   curl -fsS https://models.drawthings.ai/models.json -o Sources/Atelier/Library/community-models.json
@MainActor
enum CommunityCatalog {
  private static let url = URL(string: "https://models.drawthings.ai/models.json")!
  /// How long after an attempt, worked or not, the list is fetched again without Refresh.
  static let interval: TimeInterval = 12 * 60 * 60

  private static let fetcher = CatalogFetcher<[ModelZoo.Specification]>(
    interval: interval, allowsFetching: allowsFetching, store: makeStore(), download: download,
    decode: { data in
      let specifications = parse(data)
      return specifications.isEmpty ? nil : specifications
    })

  /// What `ModelLibrary.applyRegistries` adds: the saved or fetched list, else the shipped copy.
  private(set) static var fallback: [ModelZoo.Specification] = []
  /// Counts the times `fallback` was filled, so a caller can tell the listing just changed.
  private(set) static var generation = 0
  /// The `CatalogFetcher.version` in `fallback`.
  private static var installedVersion: Int?
  /// Fetches tried this run, for `--catalog-retry-check`.
  static var attempts: Int { fetcher.attempts }

  /// Every catalog model, as MGK lists them, with the community list. `fetching` fetches the list
  /// now (Refresh), however recently it was tried.
  static func models(fetching: Bool = false) async -> [MediaGenerationResolvedModel] {
    if let latest = await specifications(fetching: fetching), installedVersion != fetcher.version {
      installedVersion = fetcher.version
      install(latest)
    } else if fallback.isEmpty {
      install(shipped)
    }
    return await MediaGenerationEnvironment.default.downloadableModels(includeDownloaded: true, offline: true)
  }

  private static func install(_ specifications: [ModelZoo.Specification]) {
    fallback = specifications
    generation += 1
    let known = Set(ModelZoo.availableSpecifications.map(\.file))
    let added = specifications.filter { !known.contains($0.file) }
    ModelZoo.availableSpecifications += added
    ModelZoo.fallbackMapping.merge(added.map { ($0.file, $0) }) { first, _ in first }
  }

  /// The copy shipped with the app, so that a network that can't reach the server still gets the
  /// list, if not the newest models on it.
  static let shipped: [ModelZoo.Specification] = {
    guard let url = Bundle.main.url(forResource: "community-models", withExtension: "json"),
          let data = try? Data(contentsOf: url)
    else { return [] }
    return parse(data)
  }()

  /// The community list, fetched or saved, fetching it first when it's due or `fetching`; nil if
  /// no fetch has worked yet.
  static func specifications(fetching: Bool = false) async -> [ModelZoo.Specification]? {
    await fetcher.current(force: fetching)
  }

  private static func download() async -> Data? {
    var request = URLRequest(url: url)
    request.timeoutInterval = 10
    guard let (data, response) = try? await URLSession.shared.data(for: request),
          let status = (response as? HTTPURLResponse)?.statusCode, 200...299 ~= status
    else { return nil }
    return data
  }

  /// A scripted run fetches only for the checks that need the live list, never otherwise.
  private static var allowsFetching: Bool {
    guard Automation.isRequested else { return true }
    let arguments = CommandLine.arguments
    return ["--catalog-retry-check", "--hf-link-check", "--download"].contains { arguments.contains($0) }
  }

  /// Application Support/Atelier, or memory in a scripted run, which leaves the person's copy and
  /// last attempt alone.
  private static func makeStore() -> any CatalogStore {
    if Automation.isRequested { return MemoryCatalogStore() }
    return PersistentCatalogStore(
      defaults: .standard, key: "communityCatalogLastAttempt",
      file: URL.applicationSupportDirectory.appending(path: "Atelier/Community Models.json"))
  }

  /// Decodes models.json as `ModelZooLoader.parse` does. Failable entries: one that a newer catalog
  /// writes in a way this engine can't read shouldn't cost the rest.
  nonisolated static func parse(_ data: Data) -> [ModelZoo.Specification] {
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    guard let entries = try? decoder.decode([FailableDecodable<ModelZoo.Specification>].self, from: data)
    else { return [] }
    return entries.compactMap(\.value).filter { $0.remoteApiModelConfig == nil }
  }
}

/// Where a `CatalogFetcher` keeps the time of its last attempt and the last response that decoded.
@MainActor
protocol CatalogStore: AnyObject {
  var lastAttempt: Date? { get set }
  func load() -> Data?
  func save(_ data: Data)
}

/// The time in the user defaults, the response in a file, so both outlast a relaunch.
final class PersistentCatalogStore: CatalogStore {
  let defaults: UserDefaults
  let key: String
  let file: URL

  init(defaults: UserDefaults, key: String, file: URL) {
    self.defaults = defaults
    self.key = key
    self.file = file
  }

  var lastAttempt: Date? {
    get { defaults.object(forKey: key) as? Date }
    set { defaults.set(newValue, forKey: key) }
  }

  func load() -> Data? { try? Data(contentsOf: file) }

  func save(_ data: Data) {
    try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? data.write(to: file, options: .atomic)
  }
}

final class MemoryCatalogStore: CatalogStore {
  var lastAttempt: Date?
  var data: Data?

  func load() -> Data? { data }
  func save(_ data: Data) { self.data = data }
}

/// A remote list fetched at most once per `interval`, counted from the last attempt whether it
/// worked or not, so a network that can't reach the server isn't asked again and again. Callers
/// while a fetch is under way wait for that one. Between fetches it serves the last response that
/// decoded, kept in `store`.
@MainActor
final class CatalogFetcher<Value> {
  let interval: TimeInterval
  let allowsFetching: Bool
  private let store: any CatalogStore
  private let now: () -> Date
  private let download: () async -> Data?
  private let decode: (Data) -> Value?

  private var loaded = false
  private var savedData: Data?
  private var value: Value?
  /// Counts the times the value changed, so a caller can tell a new list from the one it has.
  private(set) var version = 0
  /// Fetches tried by this fetcher.
  private(set) var attempts = 0
  private var task: Task<Void, Never>?

  init(
    interval: TimeInterval, allowsFetching: Bool, store: any CatalogStore, now: @escaping () -> Date = Date.init,
    download: @escaping () async -> Data?, decode: @escaping (Data) -> Value?
  ) {
    self.interval = interval
    self.allowsFetching = allowsFetching
    self.store = store
    self.now = now
    self.download = download
    self.decode = decode
  }

  /// Whether a fetch would go out without `force`. An attempt dated in the future (the clock was
  /// set back) doesn't hold fetches off until then.
  var isDue: Bool {
    guard allowsFetching else { return false }
    guard let last = store.lastAttempt else { return true }
    let elapsed = now().timeIntervalSince(last)
    return elapsed >= interval || elapsed < 0
  }

  /// The newest value, fetching first when one is due or `force` says so; nil if none has decoded yet.
  func current(force: Bool = false) async -> Value? {
    loadSaved()
    if let task {
      await task.value
      return value
    }
    guard allowsFetching, force || isDue else { return value }
    let task = Task {
      await fetch()
      self.task = nil
    }
    self.task = task
    await task.value
    return value
  }

  private func fetch() async {
    attempts += 1
    store.lastAttempt = now()
    guard let data = await download(), data != savedData, let decoded = decode(data) else { return }
    savedData = data
    value = decoded
    version += 1
    store.save(data)
  }

  private func loadSaved() {
    guard !loaded else { return }
    loaded = true
    guard let data = store.load(), let decoded = decode(data) else { return }
    savedData = data
    value = decoded
    version += 1
  }
}
