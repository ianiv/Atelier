@preconcurrency import _MediaGenerationKit
@preconcurrency import Diffusion
@preconcurrency import Downloader
import Foundation
@preconcurrency import ModelOp
@preconcurrency import ModelZoo
import Observation

/// Models and LoRAs in the models folders: the download catalog, downloads, model and LoRA
/// imports, and deletes. Files are looked up in each available models folder in order (the first
/// one with a file wins); downloads, imports and 8-bit copies go to the folder chosen to add to
/// (`addFolder`, the first unless another is chosen).
///
/// `ModelZoo`, `ModelOp` and `Diffusion` aren't products of the engine package, but they're built
/// as dependencies of `_MediaGenerationKit` and import fine from the pinned revision. They're
/// needed for what MGK doesn't cover: giving the running engine the model lists (`ModelZoo`'s
/// and `LoRAZoo`'s tables, `applyRegistries`), checkpoint import, and the LoRA importer's LoHa
/// flag.
@MainActor
@Observable
final class ModelLibrary {
  nonisolated struct LoRA: Identifiable, Hashable {
    var name: String
    var file: String
    var prefix: String
    /// `ModelVersion` raw value, e.g. "moss_image".
    var version: String
    var size: Int64?
    /// The list that has its entry: a models folder's Atelier file, or a Draw Things list.
    var source: ModelRegistry.Source
    /// The models folder its file is in (the first that has it), if any has.
    var folder: URL?
    /// The weight and slider range its entry gives it, if it gives any (Draw Things' LoRA Config
    /// Editor script sets them, for example).
    var weight: Weight?
    /// The other `ModelVersion` raw values it's listed for, from Atelier's own key on its entry
    /// (`LoRAVersions`): MiniMax H3 Image for a "Both" H3 LoRA. Usually none.
    var alsoVersions: [String] = []
    /// The Ideogram 4 version it was trained for, from Atelier's own key on its entry
    /// (`LoRAVersions.trainedForKey`), already checked; nil when it fits both, and for every other
    /// family.
    var trainedFor: String?

    var id: String { file }
    var isDownloaded: Bool { size != nil }
    /// Every version it's for: its own, then `alsoVersions`.
    var versions: [String] { [version] + alsoVersions }
    /// The readable family name of each of `versions`, as `loraFamilies(forModel:file:)` compares
    /// them.
    var families: [String] { versions.map(ModelLibrary.familyName) }
    /// The family name it shows: "MiniMax H3 Image and Video" for one listed for both,
    /// "Ideogram 4.6 dev" for one trained for it.
    var family: String {
      alsoVersions.isEmpty && trainedFor == nil
        ? ModelLibrary.familyName(version) : LoRAVersions.familyName(primary: version, also: alsoVersions, trainedFor: trainedFor)
    }

    /// Whether a run applies it with a model whose LoRA families are `compatible`
    /// (`loraFamilies(forModel:file:refiner:refinerFile:)`).
    func fits(_ compatible: Set<String>) -> Bool {
      families.contains(where: compatible.contains)
    }
    /// The weight it starts at when added in Create.
    var defaultWeight: Double { weight?.value ?? 1 }
    /// The range of its Weight slider in Create.
    var weightRange: ClosedRange<Double> { weight?.range ?? Weight.defaultRange }
  }

  /// A LoRA entry's `weight`, read as Draw Things reads it
  /// (`LoRAZoo.weightForModel`): no value means 1, the default of every LoRA.
  nonisolated struct Weight: Codable, Hashable, Sendable {
    /// `LoRAZoo.Specification.WeightRange`'s range when an entry doesn't give one.
    static let defaultRange: ClosedRange<Double> = -1.5...2.5
    var value: Double?
    var lowerBound: Double
    var upperBound: Double

    init?(_ weight: LoRAZoo.Specification.WeightRange?) {
      guard let weight else { return nil }
      value = weight.value.map(Double.init)
      lowerBound = Double(weight.lowerBound)
      upperBound = Double(weight.upperBound)
    }

    /// The default range when an entry's bounds are unusable.
    var range: ClosedRange<Double> {
      lowerBound.isFinite && upperBound.isFinite && lowerBound < upperBound ? lowerBound...upperBound : Self.defaultRange
    }
  }

  nonisolated struct Download: Equatable {
    var file: String
    var fileIndex: Int
    var totalFiles: Int
    var bytesWritten: Int64
    var totalBytes: Int64
    /// Every byte is in and the file is being checked and moved (`fetch`'s `finishing`).
    var finishing = false
    /// Cancel was pressed while finishing; the download stops once that's done.
    var cancelPending = false

    var fraction: Double? {
      totalBytes > 0 ? Double(bytesWritten) / Double(totalBytes) : nil
    }
  }

  /// A preset whose model isn't here, and the catalog entry that can fetch it.
  struct PresetDownload {
    var preset: Preset
    var model: MediaGenerationResolvedModel
  }

  /// A LoRA file waiting to be imported or being imported.
  struct LoRAImport: Identifiable {
    let id = UUID()
    var source: URL
    var name = ""
    var prefix = ""
    /// Multiplies the LoRA's effect, baked into the converted file, as Draw Things' import dialog
    /// does. The importer applies a stored alpha ÷ rank itself; this is on top of that.
    var scaleFactor = 1.0
    /// The family to import as when the sheet's picker is left on automatic: what the file's header
    /// names, or the user's answer to `h3Question`. Nil leaves it to the engine's detection.
    var version: ModelVersion?
    /// The user answered Both to `h3Question`: converted as H3 video and also listed for H3 Image
    /// (`LoRAVersions`).
    var isBothH3 = false
    /// The Ideogram 4 version the file's header says it was trained for
    /// (`LoRAVersions.trainedForValues`), kept only if the engine converts it as Ideogram 4.
    var trainedFor: String?
    var progress: Double?
    /// The staging folder of the link download that made `source` (`LinkDownload.swift`),
    /// deleted once the import succeeds. Nil for a file the person picked, which is never deleted.
    var ownedFolder: URL?
    /// Holds a picked file open until it's imported or removed (iPad).
    private let access: ScopedAccess

    var hasValidScaleFactor: Bool { scaleFactor.isFinite && scaleFactor > 0 }

    init(source: URL) {
      self.source = source
      access = ScopedAccess(source)
    }
  }

  /// A model checkpoint waiting to be imported or being imported.
  struct ModelImport: Identifiable {
    let id = UUID()
    var source: URL
    /// Holds a picked file open until it's imported or removed (iPad).
    private let access: ScopedAccess
    /// Holds a picked file's `-tensordata`, picked with it, open as long (iPad).
    private let companionAccess: [ScopedAccess]
    var name = ""
    /// `ModelVersion` raw value the importer detected, once the file has been inspected.
    var version: String?
    var isInspecting = true
    /// The file is a MiniMax H3 Image VAE and no models folder has H3 Image's own VAE: it's
    /// converted to that (`H3ImageVAEImporter`). With one there, it's imported as an alternative
    /// VAE (`vae`) instead.
    var isH3ImageVAE = false
    /// For a VAE file imported as an alternative VAE: how, and the families it fits. Nil for a
    /// checkpoint.
    var vae: VAEImport?
    /// Why the file can't be imported, if it can't.
    var problem: String?
    var progress: Double?
    /// What `progress` is for when it isn't the checkpoint's conversion (Fibo 2.0's text encoder).
    var stage: String?
    /// As `LoRAImport.ownedFolder`: a link download's staging folder, deleted after the import.
    var ownedFolder: URL?
    /// For a MiniMax H3 video checkpoint: FL2VA or Ref2VA, as detected (`H3VideoVariant.detect`)
    /// or picked in the sheet. Nil until one is, and the file can't be imported until then.
    var h3Variant: H3VideoVariant?
    /// What `H3VideoVariant.detect` found and what it was based on; nil when nothing said.
    var h3Detected: H3VideoVariant.Detection?

    var isH3Video: Bool { version == ModelVersion.minimaxH3.rawValue }
    var canImport: Bool {
      !isInspecting && problem == nil && (!isH3Video || h3Variant != nil) && (vae == nil || vae?.chosen != nil)
    }
    var family: String? {
      if isH3ImageVAE { return "MiniMax H3 Image VAE" }
      if let vae { return vae.chosen.map { "VAE for \($0.family)" } ?? "VAE" }
      return version.map(ModelLibrary.familyName)
    }

    init(source: URL, companions: [URL] = []) {
      self.source = source
      access = ScopedAccess(source)
      companionAccess = companions.map(ScopedAccess.init)
    }
  }

  let create: CreateModel

  /// Every catalog model (built-in, community and the model lists), downloaded or not.
  private(set) var catalog: [MediaGenerationResolvedModel] = []
  private(set) var isLoadingCatalog = false
  /// Files the model lists name (Atelier's and Draw Things'): imported models, which can't be
  /// downloaded again.
  private(set) var customModels: Set<String> = []
  /// On-disk size of each downloaded model (the file plus its `-tensordata`).
  private(set) var sizes: [String: Int64] = [:]
  /// The models folder each downloaded model's file is in (the first that has it).
  private(set) var folders: [String: URL] = [:]
  private(set) var loras: [LoRA] = []
  /// The VAE files in the models folders and imported VAEs, for the VAEs sheet. Only
  /// `reloadVAEs` sets it.
  var vaes: [VAE] = []
  /// `reloadVAEs()` calls: an older one doesn't overwrite a newer one's list.
  let vaeRuns = NewestRun()
  #if os(macOS)
    /// Lists a LoRA that has no file or list entry, until the next reread: scripted
    /// checks use one to test what a LoRA's details drive (trigger words) without a download.
    func listForChecks(_ lora: LoRA) {
      guard Automation.isRequested else { return }
      loras.removeAll { $0.file == lora.file }
      loras.append(lora)
    }

    func unlistForChecks(_ file: String) {
      guard Automation.isRequested else { return }
      loras.removeAll { $0.file == file }
    }
  #endif
  private(set) var downloads: [String: Download] = [:]
  /// Downloads started by picking a preset, by model file: the preset applies when they finish.
  private(set) var presetDownloads: [String: PresetDownload] = [:]
  private(set) var importing: [LoRAImport] = []
  /// A queued LoRA the engine would import as MiniMax H3 whose file doesn't say whether it's for
  /// H3 Image or H3 video, while the import sheet asks (`answerH3Question`).
  private(set) var h3Question: LoRAImport?
  private var h3Answer: CheckedContinuation<H3Answer?, Never>?

  /// The answers to `h3Question`.
  nonisolated enum H3Answer: Sendable {
    case image, video
    /// Works with both: converted as H3 video and also listed for H3 Image (`LoRAVersions`).
    case both
  }

  private(set) var importingModels: [ModelImport] = []
  /// 8-bit copies being written, by output file, with their progress.
  private(set) var quantizing: [String: Double] = [:]
  /// The staging folder `downloadAndInstallH3Image` is downloading into, for its Cancel.
  private var h3ImageDownloadFolder: String?
  /// The guided MiniMax H3 Image install (`installH3Image`), for its sheet.
  private(set) var h3ImageInstall = H3ImageInstall()
  private(set) var freeSpace: Int64?
  /// The move to another models folder running now (see `ModelMove.swift`); one at a time.
  var moving: MoveProgress?
  /// The LoRA merge running now (`ModelLibrary+Merge.swift`); one at a time.
  var merging: MergeRun?
  var mergeTask: Task<Void, Never>?
  /// Why the last merge failed, for its sheet.
  var mergeError: String?
  /// The file of the last merge that finished.
  var lastMergedFile: String?
  /// The merge sheet is showing, so a merge's error goes there rather than to the alert.
  var mergeSheetIsOpen = false
  /// How each model read so far stores its weights, by file (`readMergeBasePrecisions`): Merge
  /// LoRAs… is turned off for quantized ones.
  var mergeBasePrecisions: [String: ModelMerge.Precision] = [:]
  /// The file each of `mergeBasePrecisions` was read from, so a file replaced since is read again.
  @ObservationIgnored var mergeBaseStamps: [String: MergeBaseStamp] = [:]
  /// How the last move or batch of moves ended.
  var lastMoveOutcome: MoveOutcome?
  /// The Hugging Face token, for link imports (`HuggingFaceAuth.swift`).
  let huggingFace = HuggingFaceAccount()
  /// Downloads from Hugging Face links running now, by staging folder path (`LinkDownload.swift`).
  var linkDownloads: [String: LinkDownloadProgress] = [:]
  var linkDownloadTasks: [String: Task<Void, Never>] = [:]
  /// Link downloads that stopped before their import: cancelled, failed, or downloaded and not
  /// imported yet. Kept until resumed or discarded.
  var unfinishedLinkDownloads: [UnfinishedLinkDownload] = []
  /// Counts link downloads handed to an import sheet, so an open link sheet on either screen closes.
  var linkHandOffCount = 0
  /// Shows the import sheet for a finished link download's kind (switches to Models or LoRAs).
  var onLinkDownloadReady: ((HuggingFaceListing.Kind) -> Void)?
  var errorMessage: String?
  /// The LoRAs screen's search, family filter, selection and sort, kept while it isn't shown.
  var loraScreen = LoRAScreenState()
  /// The Models screen's selection, kept the same way, and settable by the scripted checks.
  var modelScreen = ModelScreenState()
  /// The Models table's sort (empty keeps the catalog's order, by name), kept the same way.
  var modelSortOrder: [KeyPathComparator<ModelTableRow>] = []

  private var downloadTasks: [String: Task<Void, Never>] = [:]
  /// Whether this launch has cleared out stale unfinished files (`StalePartials`), done once the
  /// models folders are first read.
  @ObservationIgnored private var sweptPartials = false
  var importTask: Task<Void, Never>?
  var modelImportTask: Task<Void, Never>?
  var moveTask: Task<Void, Never>?
  /// The saved choice of folder to add to (`AddFolder.swift`), a path.
  var addFolderPath = UserDefaults.standard.string(forKey: ModelLibrary.addFolderKey)

  init(create: CreateModel) {
    self.create = create
    create.library = self
    // The engine's background check of model files waits while the app writes them.
    create.engine.writingModelFiles.withLock { $0 = { [weak self] in self?.isWritingModelFiles ?? false } }
    create.onModelsReloaded = { [weak self] in
      guard let self else { return }
      await reloadLoRAs()
      if !sweptPartials {
        sweptPartials = true
        Task { await self.removeStalePartials([StalePartials.merges, StalePartials.copiesAndDownloads]) }
      }
      // A catalog read before the folders (and their model lists) were loaded leaves out every
      // imported model, and the Models screen only rereads an empty catalog. Once one has been
      // asked for, reread it whenever the folders are.
      if catalogRequested { Task { await self.refresh() } }
    }
  }

  /// Whether model files are being written now: an import, an 8-bit copy, a download, a link
  /// download, a move, a merge or the H3 Image install (`GenerationEngine.writingModelFiles`).
  var isWritingModelFiles: Bool {
    importTask != nil || modelImportTask != nil || !quantizing.isEmpty || !downloads.isEmpty
      || !linkDownloadTasks.isEmpty || moving != nil || merging != nil || h3ImageInstall.isRunning
  }

  /// `refresh()` has been called: the catalog is wanted, so folder reloads keep it current.
  private var catalogRequested = false
  /// `refresh()` calls: one that finishes after a newer one doesn't overwrite it, and waits for it.
  private let refreshRuns = NewestRun()

  /// The first models folder that can be reached, else the models directory setting: where the
  /// engine writes a file no folder has yet (`ModelZoo.filePathForModelDownloaded`).
  var directory: URL {
    directories.first ?? URL(fileURLWithPath: create.modelsDirectory, isDirectory: true)
  }

  /// The models folders that can be reached, in the person's order.
  var directories: [URL] {
    create.availableModelsDirectories.map { URL(fileURLWithPath: $0, isDirectory: true) }
  }

  // MARK: - Models

  /// Reloads the catalog, LoRAs and disk usage, with the community list (`CommunityCatalog`).
  /// `rereadingModelLists` also rereads the model lists, whatever their stamps say, and
  /// `fetchingCatalog` fetches the community list now, however recently it was tried: both are
  /// the Refresh button.
  func refresh(rereadingModelLists: Bool = false, fetchingCatalog: Bool = false) async {
    if !catalogRequested { await removeStalePartials([StalePartials.merges]) }
    catalogRequested = true
    let refresh = refreshRuns.begin()
    isLoadingCatalog = true
    defer { if refreshRuns.isNewest(refresh) { isLoadingCatalog = false } }
    // The engine points MGK at the models folders; wait until it has.
    await create.engine.useModelsDirectories(create.availableModelsDirectories)
    if rereadingModelLists { await create.engine.reloadCustomSpecifications(mode: .force) }
    let generation = CommunityCatalog.generation
    let models = await CommunityCatalog.models(fetching: fetchingCatalog)
    // A newer refresh sets what this one would: wait for it, so a caller never goes on with an
    // older catalog than it asked for.
    guard refreshRuns.isNewest(refresh) else { return await refreshRuns.waitForNewer(refresh) }
    catalog = models.sorted {
      $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
    }
    // A new community list just came in: Create's picker hasn't seen it yet.
    if rereadingModelLists || CommunityCatalog.generation != generation { await create.refreshModelList() }
    customModels = Self.registry.merged.customFiles
    await reloadLoRAs()
    await measure()
    refreshRuns.finish(refresh)
  }

  /// The hidden refiner (`ModelDefaults.hiddenFromModelPicker`) a downloaded model is missing, if
  /// any. That file has no row of its own, so the model's row shows it as partly downloaded and
  /// offers Download, which fetches only the missing file (`downloadModel(_:into:)`); Move and
  /// Delete stay available.
  func missingHiddenRefiner(of model: MediaGenerationResolvedModel) -> String? {
    guard model.isDownloaded else { return nil }
    return Self.hiddenCompanions(of: model.file).first { !ModelZoo.isModelDownloaded($0) }
  }

  /// `file`'s hidden refiner, deleted and moved with it (`ModelDefaults.hiddenCompanions`).
  nonisolated static func hiddenCompanions(of file: String) -> [String] {
    ModelDefaults.hiddenCompanions(of: file, defaultRefiner: ModelZoo.defaultRefinerForModel(file))
  }

  /// Disk sizes of downloaded models and LoRAs, and free space on the volume.
  private func measure() async {
    let directory = addFolder
    let directories = directories
    let files = catalog.filter(\.isDownloaded).map(\.file)
    let (sizes, folders, free) = await Self.measure(files: files, in: directories, volume: directory)
    self.sizes = sizes
    self.folders = folders
    freeSpace = free
  }

  @concurrent private nonisolated static func measure(
    files: [String], in directories: [URL], volume: URL
  ) async -> (sizes: [String: Int64], folders: [String: URL], free: Int64?) {
    var sizes: [String: Int64] = [:]
    var folders: [String: URL] = [:]
    for file in files {
      sizes[file] = size(of: file, in: directories)
      folders[file] = folder(of: file, in: directories)
    }
    let free = try? volume.resourceValues(
      forKeys: [.volumeAvailableCapacityForImportantUsageKey]
    ).volumeAvailableCapacityForImportantUsage
    return (sizes, folders, free)
  }

  var downloadedCount: Int { catalog.filter(\.isDownloaded).count }
  var downloadedSize: Int64 { sizes.values.reduce(0, +) }

  func isCustom(_ model: MediaGenerationResolvedModel) -> Bool {
    customModels.contains(model.file)
  }

  /// What can fetch `preset`'s model, if it's in the catalog. An imported model's file can't be
  /// downloaded again, so that's nil too.
  func presetDownload(for preset: Preset) -> PresetDownload? {
    guard let model = catalog.first(where: { $0.file == preset.model }), !isCustom(model) else { return nil }
    return PresetDownload(preset: preset, model: model)
  }

  /// Downloads a preset's model, then applies the preset, which switches to that model.
  func download(_ download: PresetDownload) {
    presetDownloads[download.model.file] = download
    self.download(download.model)
  }

  func download(_ model: MediaGenerationResolvedModel) {
    let file = model.file
    guard downloadTasks[file] == nil else { return }
    errorMessage = nil
    downloads[file] = Download(
      file: file, fileIndex: 0, totalFiles: 0, bytesWritten: 0, totalBytes: 0)
    let folder = addFolder
    // MGK's `ensure` would try to fetch the H3 Image VAE, which the server doesn't have.
    let viaEngine = isEngineFolder(folder) && !awaitsH3ImageVAE(file) && !Self.needsOwnDownloader(file)
    downloadTasks[file] = Task {
      var finished = false
      let show: @Sendable (Download) -> Void = { progress in
        Task { @MainActor in
          guard self.downloadTasks[file] != nil else { return }
          self.downloads[file] = progress
        }
      }
      defer { Self.endH3VAE(file) }
      do {
        try await Self.waitForH3VAE(file)
        if viaEngine {
          _ = try await MediaGenerationEnvironment.default.ensure(file, offline: false) { state in
            guard case .downloading(let name, let index, let total, let written, let expected) = state
            else { return }
            show(Download(
              file: name, fileIndex: index, totalFiles: total, bytesWritten: written,
              totalBytes: expected))
          }
        } else {
          try await Self.downloadModel(
            file, into: folder,
            progress: { name, index, total, written, expected in
              show(Download(
                file: name, fileIndex: index, totalFiles: total, bytesWritten: written,
                totalBytes: expected))
            },
            finishing: { _, cancelPending in
              Task { @MainActor in
                guard self.downloadTasks[file] != nil else { return }
                self.downloads[file]?.finishing = true
                self.downloads[file]?.cancelPending = cancelPending
              }
            })
        }
        try await Self.downloadAudioEncoder(for: file, into: folder) { name, written, expected in
          let progress = Download(
            file: name, fileIndex: 1, totalFiles: 1, bytesWritten: written, totalBytes: expected)
          Task { @MainActor in
            guard self.downloadTasks[file] != nil else { return }
            self.downloads[file] = progress
          }
        }
        finished = true
      } catch is CancellationError {
        // Cancelled; the partial file stays so a later download resumes.
      } catch {
        errorMessage = "Couldn't download \(model.name): \(error.localizedDescription)"
      }
      // Keep showing progress until the model picker has the new model.
      await afterChange()
      downloads[file] = nil
      downloadTasks[file] = nil
      if let waiting = presetDownloads.removeValue(forKey: file) {
        if finished {
          create.apply(waiting.preset, undoManager: nil)
        } else if let errorMessage {
          // Started from Create, where this library's own message isn't shown.
          create.errorMessage = errorMessage
        }
      }
    }
  }

  /// Downloads the audio encoder `model` needs if no models folder has it. LongCat's Whisper isn't
  /// in `ModelZoo.filesToDownload`, so MGK's `ensure` skips it (draw-things-cli adds it to its own
  /// file list), and none of the specification's file fields can carry it: the engine loads those
  /// or rewrites them for external data. MGK's own downloader is internal; the URL is the one it
  /// uses (`Storage.downloadFile`). Also runs before a generation, for a model downloaded earlier.
  nonisolated static func downloadAudioEncoder(
    for model: String, into folder: URL? = nil,
    progress: @escaping @Sendable (_ file: String, _ written: Int64, _ expected: Int64) -> Void
  ) async throws {
    let directories = MediaGenerationEnvironment.default.externalUrls
    guard let file = ModelZoo.audioEncoderForModel(model), let directory = folder ?? directories.first,
          !directories.contains(where: {
            FileManager.default.fileExists(atPath: $0.appendingPathComponent(file).path)
          }),
          let url = URL(string: "https://static.libnnc.org/\(file)")
    else { return }
    let destination = directory.appendingPathComponent(file)
    // Beside the destination: the system's temporary folder may be on another disk, and a move
    // across disks is a copy that a quit could leave half done under the real name.
    let partial = directory.appendingPathComponent(file + ".part")
    let holder = ObservationHolder()
    let box = DownloadTaskBox()
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
        let task = URLSession.shared.downloadTask(with: url) { location, response, error in
          do {
            if let error { throw error }
            guard let location, (response as? HTTPURLResponse)?.statusCode == 200 else {
              throw URLError(.badServerResponse)
            }
            try? FileManager.default.removeItem(at: partial)
            try FileManager.default.moveItem(at: location, to: partial)
            // URLSession's temporary files are private to the user; the other models aren't.
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: partial.path)
            try FileManager.default.moveItem(at: partial, to: destination)
            continuation.resume()
          } catch {
            continuation.resume(throwing: error)
          }
        }
        holder.observation = task.progress.observe(\.completedUnitCount) { value, _ in
          progress(file, value.completedUnitCount, value.totalUnitCount)
        }
        box.task = task
        task.resume()
      }
    } onCancel: {
      box.task?.cancel()
    }
    _ = holder
  }

  private final nonisolated class ObservationHolder: @unchecked Sendable {
    var observation: NSKeyValueObservation?
  }

  private final nonisolated class DownloadTaskBox: @unchecked Sendable {
    var task: URLSessionDownloadTask?
  }

  func cancelDownload(_ file: String) {
    downloadTasks[file]?.cancel()
  }

  /// Whether `model` can be deleted now: downloaded (or imported, whose entry can go even when
  /// its file is missing), and not a model a queued or running job or a merge uses.
  func canDelete(_ model: MediaGenerationResolvedModel) -> Bool {
    (model.isDownloaded || isCustom(model)) && downloads[model.file] == nil && moving == nil
      && !isMerging(model.file) && !create.queue.uses(model.file)
      && !(create.isLoadingModel && create.selectedModel == model.file)
  }

  /// Moves the model's own files to the Trash. Shared files (text encoders, VAEs) stay. An
  /// imported model also loses its entry in Atelier's list and the companion files its import wrote, and
  /// a model with a hidden refiner (LongCat-Video Avatar 1.6's OPSD half) loses that file too.
  /// A batch of one (`trash(_:)`, in LibraryBatch.swift).
  func delete(_ model: MediaGenerationResolvedModel) async {
    guard canDelete(model), let batch = planTrash([model]) else { return }
    _ = await trash(batch)
  }

  func reveal(_ file: String) {
    reveal([file])
  }

  /// Selects every one of `files` (with its `-tensordata`) in the Finder; on iPad, Files opens the
  /// first one's folder.
  func reveal(_ files: [String]) {
    let urls = files.flatMap { Self.files(of: $0, in: directories) }
    Finder.reveal(urls.isEmpty ? [directory] : urls)
  }

  func afterChange() async {
    await refresh()
    await create.refreshModelList()
  }

  // MARK: - Model import

  nonisolated static let checkpointExtensions: Set<String> = ["safetensors", "ckpt", "pt", "pth"]

  /// Families ModelImporter detects but can't convert: it traps on them (`fatalError`) instead
  /// of throwing, so they're turned away after inspection. MOSS goes through MOSSImporter.
  nonisolated static let unconvertibleVersions: Set<ModelVersion> = [
    .mossImage, .hiDreamO1, .qwenImage2_1, .ltx2, .ltx2_3, .seedvr2_3b, .seedvr2_7b,
    .kandinsky21, .wurstchenStageB,
  ]

  var isImportingModels: Bool { modelImportTask != nil }

  /// Queues checkpoints for import (shown in the import sheet until confirmed) and inspects each
  /// to detect its family.
  func prepareModelImport(_ urls: [URL], ownedFolder: URL? = nil) {
    let accepted = urls.filter {
      Self.checkpointExtensions.contains($0.pathExtension.lowercased())
    }
    // A store's -tensordata picked with it: on iPad only a picked file can be read.
    func companions(of url: URL) -> [URL] {
      urls.filter { $0.lastPathComponent == url.lastPathComponent + "-tensordata" }
    }
    let companionCount = accepted.reduce(0) { $0 + companions(of: $1).count }
    if accepted.count + companionCount < urls.count {
      errorMessage = "Only .safetensors, .ckpt and .pt model checkpoints can be imported, with a .ckpt's -tensordata file."
    }
    for url in accepted {
      var item = ModelImport(source: url, companions: companions(of: url))
      item.ownedFolder = ownedFolder
      importingModels.append(item)
      Task { await inspect(item.id, source: url) }
    }
  }

  @concurrent nonisolated static func isH3ImageVAE(_ source: URL) async -> Bool {
    H3ImageVAEImporter.isVAE(source)
  }

  @concurrent nonisolated static func inspectedVersion(of source: URL) async -> Result<ModelVersion, Error> {
    Result {
      // ModelImporter doesn't know MOSS; MOSSImporter converts it.
      if MOSSImporter.isMOSS(source) { return .mossImage }
      return try ModelImporter(
        filePath: source.path, modelName: "", isTextEncoderCustomized: false,
        autoencoderFilePath: nil, textEncoderFilePath: nil, textEncoder2FilePath: nil
      ).inspect().version
    }
  }

  private func inspect(_ id: UUID, source: URL) async {
    if await Self.isH3ImageVAE(source), Self.folder(of: H3ImageVAEImporter.file, in: directories) == nil {
      guard let index = importingModels.firstIndex(where: { $0.id == id }) else { return }
      importingModels[index].isInspecting = false
      importingModels[index].isH3ImageVAE = true
      return
    }
    let families = VAEFamilies.current()
    switch await Self.inspectVAE(source, references: VAEImporter.references(families: families), families: families) {
    case .notVAE:
      break
    case .vae(let format, let candidates):
      guard let index = importingModels.firstIndex(where: { $0.id == id }) else { return }
      importingModels[index].isInspecting = false
      importingModels[index].vae = VAEImport(format: format, candidates: candidates, chosen: candidates.count == 1 ? candidates[0] : nil)
      return
    case .problem(let problem):
      guard let index = importingModels.firstIndex(where: { $0.id == id }) else { return }
      importingModels[index].isInspecting = false
      importingModels[index].problem = problem
      return
    }
    let result = await Self.inspectedVersion(of: source)
    guard let index = importingModels.firstIndex(where: { $0.id == id }) else { return }
    importingModels[index].isInspecting = false
    switch result {
    case .success(let version):
      importingModels[index].version = version.rawValue
      if version == .minimaxH3 {
        let detected = await Self.detectedH3Variant(of: source)
        guard let index = importingModels.firstIndex(where: { $0.id == id }) else { return }
        importingModels[index].h3Variant = detected?.variant
        importingModels[index].h3Detected = detected
      } else if version != .mossImage, Self.unconvertibleVersions.contains(version) {
        importingModels[index].problem =
          "\(ModelZoo.humanReadableNameForVersion(version)) checkpoints can't be converted yet."
      } else if version == .fibo2, Fibo2TextEncoderImporter.isMissing(in: directories),
                await Self.siblingFibo2TextEncoder(of: source) == nil,
                let index = importingModels.firstIndex(where: { $0.id == id })
      {
        importingModels[index].problem = Self.fibo2NeedsTextEncoder
      }
    case .failure:
      importingModels[index].problem = "Not a model checkpoint the importer recognizes."
    }
  }

  func updateModelImport(_ id: UUID, name: String) {
    guard let index = importingModels.firstIndex(where: { $0.id == id }) else { return }
    importingModels[index].name = name
  }

  /// The family the person picked for a VAE file that fits more than one.
  func updateModelImport(_ id: UUID, vaeFamily: VAEImporter.Candidate) {
    guard let index = importingModels.firstIndex(where: { $0.id == id }), importingModels[index].vae != nil else { return }
    importingModels[index].vae?.chosen = vaeFamily
  }

  /// The FL2VA or Ref2VA the person picked for a MiniMax H3 video checkpoint in the sheet.
  func updateModelImport(_ id: UUID, h3Variant: H3VideoVariant) {
    guard let index = importingModels.firstIndex(where: { $0.id == id }) else { return }
    importingModels[index].h3Variant = h3Variant
  }

  @concurrent nonisolated static func detectedH3Variant(
    of source: URL
  ) async -> H3VideoVariant.Detection? {
    let header = source.pathExtension.lowercased() == "safetensors" ? try? SafetensorsHeader.read(source) : nil
    return H3VideoVariant.detect(header: header, fileName: source.lastPathComponent)
  }

  func removeModelImport(_ id: UUID) {
    guard modelImportTask == nil else { return }
    importingModels.removeAll { $0.id == id }
  }

  func cancelModelImports() {
    guard modelImportTask == nil else { return }
    importingModels.removeAll()
  }

  /// Converts the queued checkpoints one by one into `addFolder`, lists each in that folder's
  /// Atelier file and with the running engine, then downloads the text encoders and VAE it needs.
  func runModelImports() {
    guard modelImportTask == nil, importingModels.contains(where: \.canImport) else { return }
    errorMessage = nil
    modelImportTask = Task {
      var failures: [String] = []
      var imported: [String] = []
      var notices: [String] = []
      // Files from link downloads that imported; a staging folder goes once all of its have.
      var linkFolders = Set<URL>()
      while let item = importingModels.first {
        if item.canImport {
          do {
            if item.isH3ImageVAE {
              try await importH3ImageVAE(item)
            } else if item.vae != nil {
              try await importVAE(item)
            } else {
              // Before the model, so a model whose text encoder can't be made isn't imported.
              try await importFibo2TextEncoderIfNeeded(for: item)
              let file = try await importModel(item)
              imported.append(file)
              if let notice = try await importH3ImageVAEIfNeeded(for: file, model: item) {
                notices.append(notice)
              }
            }
            if let folder = item.ownedFolder {
              Self.recordImport(of: item.source.lastPathComponent, in: folder)
              linkFolders.insert(folder)
            }
          } catch {
            failures.append("\(item.source.lastPathComponent): \(error.localizedDescription)")
          }
        }
        importingModels.removeFirst()
      }
      removeLinkStaging(ifFullyImported: linkFolders)
      await afterChange()
      for file in imported {
        if let model = catalog.first(where: { $0.file == file }) { download(model) }
      }
      modelImportTask = nil
      if !failures.isEmpty {
        errorMessage = "Couldn't import " + failures.joined(separator: "\n")
      }
      if !notices.isEmpty {
        errorMessage = ([errorMessage].compactMap(\.self) + notices).joined(separator: "\n")
      }
    }
  }

  /// Converts a checkpoint to the engine's format in `folder`.
  /// `h3Variant` replaces the FL2VA or Ref2VA the engine reads from the file name for a MiniMax H3
  /// video checkpoint (see `H3VideoVariant`).
  @concurrent private nonisolated static func convert(
    _ source: URL, modelName: String, displayName: String, into folder: URL,
    h3Variant: H3VideoVariant? = nil,
    progress: @escaping @Sendable (Float) -> Void
  ) async throws -> ModelZoo.Specification {
    func convertMOSS() throws -> ModelZoo.Specification {
      try MOSSImporter.convert(source, to: folder.appendingPathComponent(modelName + "_f16.ckpt").path, progress: progress)
      guard
        let specification = MOSSImporter.specification(
          file: modelName + "_f16.ckpt", name: displayName)
      else { throw ImportError.unconvertible("MOSS Image") }
      return specification
    }
    if MOSSImporter.isMOSS(source) { return try convertMOSS() }
    let importer = ModelImporter(
      filePath: source.path, modelName: modelName, isTextEncoderCustomized: false,
      autoencoderFilePath: nil, textEncoderFilePath: nil, textEncoder2FilePath: nil,
      outputDirectory: folder.path)
    // Inspect first: the importer traps on families it can't convert.
    let detected = try importer.inspect().version
    // A MOSS checkpoint isMOSS turned away: MOSSImporter says what about it it can't convert.
    if detected == .mossImage { return try convertMOSS() }
    guard !unconvertibleVersions.contains(detected) else {
      throw ImportError.unconvertible(ModelZoo.humanReadableNameForVersion(detected))
    }
    let (files, version, modifier, inspection) = try importer.import(
      versionCheck: { _ in }, progress: progress)
    var specification = ModelImporter.inferModelSpecification(
      modelName: displayName, fileName: modelName,
      fileNames: files.map { URL(fileURLWithPath: $0).lastPathComponent },
      modelVersion: version, modifier: modifier, inspectionResult: inspection, prefix: "",
      objective: nil, conditioning: nil, noiseDiscretization: nil, upcastAttention: false,
      finetuneScale: defaultImportScale(for: version, fileName: source.lastPathComponent)
    ).specification
    if version == .minimaxH3, let h3Variant {
      specification.modifier = h3Variant == .ref2va ? .ref2va : .fl2va
    }
    return specification
  }

  /// Removes what an import that failed left in `directory`: files it made, which aren't in
  /// `before`. The prefix alone isn't enough: another model's name can start the same way.
  nonisolated static func removeNewFiles(in directory: URL, before: Set<String>, prefix: String) {
    let fileManager = FileManager.default
    for file in (try? fileManager.contentsOfDirectory(atPath: directory.path)) ?? []
      where file.hasPrefix(prefix) && !before.contains(file)
    {
      try? fileManager.removeItem(at: directory.appendingPathComponent(file))
    }
  }

  private nonisolated static func fileNames(in directory: URL) -> Set<String> {
    Set((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
  }

  /// Imports one checkpoint into `addFolder` and returns the model file it registered.
  private func importModel(
    _ item: ModelImport, onProgress: (@MainActor @Sendable (Double) -> Void)? = nil
  ) async throws -> String {
    let stem = item.source.deletingPathExtension().lastPathComponent
    let modelName = Self.availableModelName(for: stem, in: directories)
    let folder = addFolder
    // The main file and the text encoders and autoencoder that come out of it share this prefix.
    let before = Self.fileNames(in: folder)
    var succeeded = false
    defer {
      if !succeeded { Self.removeNewFiles(in: folder, before: before, prefix: modelName + "_") }
    }
    let trimmedName = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
    let displayName = trimmedName.isEmpty ? stem : trimmedName
    let source = item.source
    let id = item.id
    let progress: @Sendable (Float) -> Void = { [weak self] value in
      Task { @MainActor [weak self] in
        guard let self else { return }
        if let index = importingModels.firstIndex(where: { $0.id == id }) {
          importingModels[index].progress = Double(value)
        }
        onProgress?(Double(value))
      }
    }
    if let index = importingModels.firstIndex(where: { $0.id == id }) {
      importingModels[index].progress = 0
    }
    // ModelImporter writes `<modelName>_f16.ckpt` and its encoders to the folder it's given (an
    // `outputDirectory` the fork adds), not just the first models folder.
    let specification = try await Self.convert(
      source, modelName: modelName, displayName: displayName, into: folder, h3Variant: item.h3Variant,
      progress: progress)
    guard
      FileManager.default.fileExists(
        atPath: folder.appendingPathComponent(specification.file).path)
    else {
      throw CocoaError(.fileNoSuchFile)
    }
    // A model missing a text encoder or VAE no folder has and nothing can download would be
    // listed but crash the engine when it loads, so the conversion is removed instead.
    let unobtainable = await Self.unobtainableFiles(of: specification)
    guard unobtainable.isEmpty else { throw ImportError.missingCompanions(unobtainable) }
    try registerImported(specification, in: folder)
    succeeded = true
    return specification.file
  }

  /// The progress callback for the import with `id`.
  func importProgress(_ id: UUID) -> @Sendable (Float) -> Void {
    { [weak self] value in
      Task { @MainActor [weak self] in
        guard let self, let index = importingModels.firstIndex(where: { $0.id == id }) else {
          return
        }
        importingModels[index].progress = Double(value)
      }
    }
  }

  /// Converts the MiniMax H3 Image VAE `source` into `addFolder` as `H3ImageVAEImporter.file`.
  @concurrent private nonisolated static func convertH3ImageVAE(
    _ source: URL, into folder: URL, progress: @escaping @Sendable (Float) -> Void
  ) async throws {
    try H3ImageVAEImporter.convert(
      source, to: folder.appendingPathComponent(H3ImageVAEImporter.file).path, progress: progress)
  }

  /// Imports the VAE file on its own as MiniMax H3 Image's VAE, which no models folder had when
  /// it was inspected. Checked again here: another file in the same import may have installed it
  /// since, and then this one is imported as an alternative VAE, never over it.
  private func importH3ImageVAE(_ item: ModelImport) async throws {
    if Self.folder(of: H3ImageVAEImporter.file, in: directories) != nil {
      let families = VAEFamilies.current()
      let inspection = await Self.inspectVAE(item.source, references: VAEImporter.references(families: families), families: families)
      guard case .vae(let format, let candidates) = inspection, let candidate = candidates.first else {
        if case .problem(let problem) = inspection { throw ImportError.problem(problem) }
        throw H3ImageVAEImporter.Error.notVAE
      }
      var alternative = item
      alternative.vae = VAEImport(format: format, candidates: candidates, chosen: candidate)
      try await importVAE(alternative)
      return
    }
    if let index = importingModels.firstIndex(where: { $0.id == item.id }) {
      importingModels[index].progress = 0
    }
    try await Self.convertH3ImageVAE(item.source, into: addFolder, progress: importProgress(item.id))
  }

  /// After importing `file`: when it's MiniMax H3 Image and no models folder has its VAE, converts
  /// the VAE found beside the checkpoint into the folder the model went to. Returns what to tell
  /// the person when there's none. The VAE isn't on Draw Things' download server.
  private func importH3ImageVAEIfNeeded(for file: String, model item: ModelImport) async throws -> String? {
    guard let specification = ModelZoo.specificationForModel(file),
          specification.version == .minimaxH3Image,
          specification.autoencoder == H3ImageVAEImporter.file,
          Self.folder(of: H3ImageVAEImporter.file, in: directories) == nil,
          // The VAE file was picked too and is converted when its turn comes.
          !importingModels.contains(where: { $0.isH3ImageVAE && $0.canImport })
    else { return nil }
    let source = item.source
    guard let vae = await Self.siblingH3ImageVAE(of: source) else {
      return "MiniMax H3 Image also needs its VAE. Import minimax_h3_image_vae_fp16.safetensors from the same download."
    }
    if let index = importingModels.firstIndex(where: { $0.id == item.id }) {
      importingModels[index].progress = 0
    }
    try await Self.convertH3ImageVAE(vae, into: addFolder, progress: importProgress(item.id))
    return nil
  }

  @concurrent private nonisolated static func siblingH3ImageVAE(of model: URL) async -> URL? {
    H3ImageVAEImporter.sibling(of: model)
  }

  nonisolated static let fibo2NeedsTextEncoder =
    "Fibo 2.0 also needs its text encoder, which the download server doesn't have. Import it with Import… ▸ From Hugging Face Link…, which downloads and converts the text encoder too, or keep the repo's text_encoder folder beside this file."

  @concurrent private nonisolated static func siblingFibo2TextEncoder(of model: URL) async -> URL? {
    Fibo2TextEncoderImporter.sibling(of: model)
  }

  @concurrent private nonisolated static func convertFibo2TextEncoder(
    _ source: URL, into folder: URL, progress: @escaping @Sendable (Float) -> Void
  ) async throws {
    try Fibo2TextEncoderImporter.convert(
      source, to: folder.appendingPathComponent(Fibo2TextEncoderImporter.file).path, progress: progress)
  }

  /// Before importing a Fibo 2.0 checkpoint: when no models folder has its text encoder, converts
  /// the `text_encoder` folder found beside the checkpoint into the folder the model goes to.
  /// Throws when there's none, so the model isn't imported without it.
  private func importFibo2TextEncoderIfNeeded(for item: ModelImport) async throws {
    guard item.version == ModelVersion.fibo2.rawValue, Fibo2TextEncoderImporter.isMissing(in: directories) else { return }
    guard let source = await Self.siblingFibo2TextEncoder(of: item.source) else {
      throw ImportError.missingCompanions([Fibo2TextEncoderImporter.file])
    }
    if let index = importingModels.firstIndex(where: { $0.id == item.id }) {
      importingModels[index].progress = 0
      importingModels[index].stage = "Converting the text encoder…"
    }
    defer {
      if let index = importingModels.firstIndex(where: { $0.id == item.id }) { importingModels[index].stage = nil }
    }
    try await Self.convertFibo2TextEncoder(source, into: addFolder, progress: importProgress(item.id))
  }

  /// Files only an Atelier import makes, which the download server doesn't have.
  nonisolated static let locallyMadeFiles: Set<String> = [Fibo2TextEncoderImporter.file]

  /// The text encoders and VAE `specification` needs that no models folder has, other than its
  /// own file and the MiniMax H3 Image VAE (its import converts it afterwards or says how).
  nonisolated static func missingCompanions(of specification: ModelZoo.Specification) -> [String] {
    ModelZoo.filesToDownload(specification).map(\.file).filter {
      $0 != specification.file && $0 != H3ImageVAEImporter.file && !ModelZoo.isModelDownloaded($0)
    }
  }

  /// The missing companions only an import makes (`locallyMadeFiles`): without them the engine
  /// would crash loading the model, and nothing can download them. No network, for a run's check.
  nonisolated static func missingLocallyMadeFiles(of specification: ModelZoo.Specification) -> [String] {
    missingCompanions(of: specification).filter { locallyMadeFiles.contains($0) }
  }

  /// The missing companions that can't be downloaded: those only an import makes, and those the
  /// download server answers 403 or 404 for. A checksum in `ModelZoo` or a
  /// `ModelDefaults.downloadSources` entry counts as downloadable, and so does a file the server
  /// couldn't be asked about (offline), which the download after the import then reports.
  /// (`ModelZoo` has no checksum for some files the server has, FLUX.2's VAE among them.)
  @concurrent nonisolated static func unobtainableFiles(of specification: ModelZoo.Specification) async -> [String] {
    var unobtainable: [String] = []
    for file in missingCompanions(of: specification) {
      if locallyMadeFiles.contains(file) {
        unobtainable.append(file)
        continue
      }
      guard ModelZoo.fileSHA256ForModelDownloaded(file) == nil, ModelDefaults.downloadSources[file] == nil,
            let url = URL(string: "https://static.libnnc.org/\(file)")
      else { continue }
      let missing = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
        ResumableDownloader.probe(remoteUrl: url) { result in
          if case .failure(ResumableDownloader.DownloadError.server(let status)) = result {
            continuation.resume(returning: status == 403 || status == 404)
          } else {
            continuation.resume(returning: false)
          }
        }
      }
      if missing { unobtainable.append(file) }
    }
    return unobtainable
  }

  /// Whether `file` is a model that needs a VAE the app converts itself and no folder has it yet.
  private func awaitsH3ImageVAE(_ file: String) -> Bool {
    guard let specification = ModelZoo.specificationForModel(file) else { return false }
    return specification.autoencoder == H3ImageVAEImporter.file
      && Self.folder(of: H3ImageVAEImporter.file, in: directories) == nil
  }

  /// Whether `model` can get an 8-bit copy in `format`: an imported full-precision MOSS,
  /// MiniMax H3 (video or Image), LongCat-Video Avatar or Ideogram 4 model without that copy yet.
  /// MiniMax H3 and LongCat only get 8-bit S, the format Draw Things' own files of them use, and
  /// MiniMax H3 Image 4-bit S, 6-bit SH and 8-bit SH too, for its install. Ideogram 4 (4.0 and
  /// 4.6 dev) gets 8-bit, 8-bit S, 6-bit SH and 8-bit SH. A copy left unfinished (its partial
  /// file, or from before those, its file unregistered) was interrupted, and making it again
  /// resumes it.
  func canMake8BitCopy(_ model: MediaGenerationResolvedModel, _ format: MOSSImporter.EightBit)
    -> Bool
  {
    let output = Self.eightBitFile(for: model.file, format)
    let supported = Self.quantizes(ModelZoo.specificationForModel(model.file)?.version, to: format)
    return isCustom(model) && model.isDownloaded && model.file.hasSuffix("_f16.ckpt") && supported
      && quantizing[output] == nil && moving == nil && !isMerging(model.file) && ModelZoo.specificationForModel(output) == nil
  }

  /// Whether `MOSSImporter.quantize` writes `format` for a model of `version`.
  nonisolated static func quantizes(_ version: ModelVersion?, to format: MOSSImporter.EightBit) -> Bool {
    version == .mossImage
      || ((version == .minimaxH3 || version == .minimaxH3Image || version == .longcatVideoAvatar1_5) && format == .rowwise)
      || (version == .minimaxH3Image && (format == .rowwise4Bit || format == .rowwise6BitHadamard || format == .rowwise8BitHadamard))
      || ((version == .ideogram4 || version == .ideogram4_6) && format != .rowwise4Bit)
  }

  /// The copies a model's details offer to make, for a model of `version`: 8-bit and 8-bit S
  /// where `quantizes` writes them, 8-bit SH for a merged MiniMax H3 Image, which its install
  /// can't make (4-bit S and 6-bit SH are made only by the install), and 6-bit SH and 8-bit SH for
  /// Ideogram 4, which has no install.
  nonisolated static func offeredEightBitFormats(_ version: ModelVersion?, merged: Bool) -> [MOSSImporter.EightBit] {
    let rotated: [MOSSImporter.EightBit] =
      version == .ideogram4 || version == .ideogram4_6 ? [.rowwise6BitHadamard, .rowwise8BitHadamard]
        : merged && version == .minimaxH3Image ? [.rowwise8BitHadamard] : []
    let formats: [MOSSImporter.EightBit] = [.palettized, .rowwise] + rotated
    return formats.filter { quantizes(version, to: $0) }
  }

  /// The formats the MiniMax H3 Image install makes, in the order its sheet offers them.
  static let h3ImageFormats: [MOSSImporter.EightBit] = [.rowwise8BitHadamard, .rowwise, .rowwise6BitHadamard, .rowwise4Bit]

  /// Whether `model` is an installed MiniMax H3 Image copy (an import, as only its install makes
  /// one, merged models aside).
  func isInstalledH3Image(_ model: MediaGenerationResolvedModel) -> Bool {
    isCustom(model) && ModelZoo.specificationForModel(model.file)?.version == .minimaxH3Image
      && mergeRecord(of: model.file) == nil
  }

  /// The MiniMax H3 Image copies installed, by format. Each install makes one, so a second
  /// install from the same download adds another beside it.
  var installedH3ImageFormats: Set<MOSSImporter.EightBit> {
    let files = catalog.filter { $0.isDownloaded && isInstalledH3Image($0) }.map(\.file)
    return Set(Self.h3ImageFormats.filter { format in files.contains { $0.hasSuffix("_" + format.fileSuffix) } })
  }

  nonisolated static func eightBitFile(for file: String, _ format: MOSSImporter.EightBit) -> String {
    String(file.dropLast("f16.ckpt".count)) + format.fileSuffix
  }

  @concurrent private nonisolated static func quantize(
    _ source: String, to destination: String, format: MOSSImporter.EightBit, miniMaxH3: Bool,
    longCat: Bool = false, ideogram4: Bool = false, progress: @escaping @Sendable (Float) -> Void
  ) async -> MOSSImporter.QuantizeError? {
    do {
      try MOSSImporter.quantize(
        source, to: destination, format: format, miniMaxH3: miniMaxH3, longCat: longCat,
        ideogram4: ideogram4, progress: progress)
      return nil
    } catch let error as MOSSImporter.QuantizeError {
      return error
    } catch {
      return .writeFailed("", error.localizedDescription)
    }
  }

  /// Writes `<name>_q8p.ckpt` or `<name>_i8x.ckpt` to `addFolder`, about half the model's size,
  /// and registers it there as "<name> (8-bit)" or "(8-bit S)" with the same specification
  /// (`<name>_i4x.ckpt` and "(4-bit S)" for 4-bit S, `<name>_i6xh.ckpt` and "(6-bit SH)" for 6-bit SH, `<name>_i8xh.ckpt` and "(8-bit SH)" for 8-bit SH).
  func make8BitCopy(_ model: MediaGenerationResolvedModel, _ format: MOSSImporter.EightBit) {
    guard canMake8BitCopy(model, format),
          var specification = ModelZoo.specificationForModel(model.file)
    else { return }
    errorMessage = nil
    let output = Self.eightBitFile(for: model.file, format)
    let source = (Self.files(of: model.file, in: directories).first
      ?? directory.appendingPathComponent(model.file)).path
    let folder = addFolder
    let destination = folder.appendingPathComponent(output).path
    // A copy of a merged model is one too: it keeps the recipe, and isn't taken for an install.
    let record = mergeRecord(of: model.file)
    quantizing[output] = 0
    let progress: @Sendable (Float) -> Void = { [weak self] value in
      Task { @MainActor [weak self] in
        guard self?.quantizing[output] != nil else { return }
        self?.quantizing[output] = Double(value)
      }
    }
    Task {
      // Written under a partial name and renamed when whole (`MOSSImporter.quantize`), so it's
      // registered only once every tensor is in it.
      let failure = await Self.quantize(
        source, to: destination, format: format,
        miniMaxH3: specification.version == .minimaxH3 || specification.version == .minimaxH3Image,
        longCat: specification.version == .longcatVideoAvatar1_5, ideogram4: specification.version == .ideogram4 || specification.version == .ideogram4_6,
        progress: progress)
      if let failure {
        Log.library.error("\(format.title, privacy: .public) copy of \(model.file, privacy: .public) failed: \(String(describing: failure), privacy: .public)")
        errorMessage = "Couldn't write the \(format.title) copy of \(model.name). \(failure.localizedDescription)"
      } else if FileManager.default.fileExists(atPath: destination) {
        specification.file = output
        specification.name = "\(model.name) (\(format.title))"
        do {
          if let record {
            try registerMerged(specification, record: record, in: folder)
          } else {
            try registerImported(specification, in: folder)
          }
        } catch {
          errorMessage = "Couldn't list the \(format.title) copy of \(model.name): \(error.localizedDescription)"
        }
      } else {
        errorMessage = "Couldn't write the \(format.title) copy of \(model.name)."
      }
      await afterChange()
      quantizing[output] = nil
    }
  }

  // MARK: - Guided MiniMax H3 Image install

  /// The family name MiniMax H3 Image models show, for its row before it's installed.
  nonisolated static var h3ImageFamily: String { ModelZoo.humanReadableNameForVersion(.minimaxH3Image) }

  /// Where the guided install of MiniMax H3 Image is. The model isn't in the download catalog and
  /// its license keeps Atelier from hosting converted files, so the person downloads two files and
  /// the app does the rest.
  struct H3ImageInstall: Equatable {
    enum Stage: Int, CaseIterable {
      case downloading, importingModel, convertingVAE, makingEightBit

      /// `format` is the copy the install makes.
      func title(_ format: MOSSImporter.EightBit) -> String {
        switch self {
        case .downloading: "Downloading from Hugging Face"
        case .importingModel: "Importing model"
        case .convertingVAE: "Converting VAE"
        case .makingEightBit: "Making \(format.title) copy"
        }
      }
    }

    /// The smaller copy the install makes: 8-bit S, or 4-bit S for Macs with less memory.
    var format = MOSSImporter.EightBit.rowwise

    /// The stage running now.
    var stage: Stage?
    /// Progress of `stage` from 0 to 1, when it reports any.
    var progress: Double?
    /// The file being downloaded, while `stage` is `downloading`.
    var download: Download?
    /// Stages that are done, including ones a previous install finished.
    var completed: Set<Stage> = []
    var error: String?
    var isRunning = false
    var isFinished = false
  }

  nonisolated enum H3ImageInstallError: LocalizedError {
    case notH3Image(String)
    case missingModel
    case missingVAE
    case busy
    case cantMakeCopy(String)
    case copyFailed(String, reason: String?)
    case fullInUse(String)
    case notOnHuggingFace(String)
    case downloadStopped
    case downloadFailed(String)

    var errorDescription: String? {
      switch self {
      case .notOnHuggingFace(let path):
        "Hugging Face's \(ModelLibrary.h3ImageRepo) no longer has \(path). Download the files in your browser and choose them below."
      case .downloadStopped:
        "The download stopped. Download and Install picks it up where it was."
      case .downloadFailed(let reason):
        "Couldn't download from Hugging Face: \(reason)"
      case .notH3Image(let name):
        "\(name) isn't the MiniMax H3 Image model. Choose minimax_h3_image_pruned_bf16.safetensors."
      case .missingModel:
        "Choose minimax_h3_image_pruned_bf16.safetensors, the model file."
      case .missingVAE:
        "The VAE is missing. Choose minimax_h3_image_vae_fp16.safetensors too."
      case .busy:
        "Another import or move is running. Try again when it has finished."
      case .cantMakeCopy(let title):
        "The \(title) copy can't be made right now. Try again when other work on the models has finished."
      case .copyFailed(let title, let reason):
        reason ?? "Couldn't write the \(title) copy."
      case .fullInUse(let title):
        "The \(title) copy is installed, but the full-precision copy is in use, so it wasn't moved to the Trash. Delete it in Models when it's free."
      }
    }
  }

  /// Splits the picked files into the model and the VAE by reading their headers, and turns away
  /// a model file that isn't MiniMax H3 Image.
  @concurrent private nonisolated static func classifyH3ImageFiles(_ urls: [URL]) async throws -> (
    model: URL?, vae: URL?
  ) {
    var model: URL?
    var vae: URL?
    for url in urls {
      if H3ImageVAEImporter.isVAE(url) {
        vae = vae ?? url
        continue
      }
      let version = try await inspectedVersion(of: url).get()
      guard version == .minimaxH3Image else {
        throw H3ImageInstallError.notH3Image(url.lastPathComponent)
      }
      model = model ?? url
    }
    return (model, vae)
  }

  /// Forgets the last install's result when its sheet opens again.
  func resetH3ImageInstall() {
    guard !h3ImageInstall.isRunning else { return }
    h3ImageInstall = H3ImageInstall()
  }

  private func setH3ImageStage(_ stage: H3ImageInstall.Stage) {
    h3ImageInstall.stage = stage
    h3ImageInstall.progress = 0
  }

  private func finishH3ImageStage(_ stage: H3ImageInstall.Stage) {
    h3ImageInstall.completed.insert(stage)
    h3ImageInstall.progress = nil
  }

  private func h3ImageProgress(_ stage: H3ImageInstall.Stage) -> @MainActor @Sendable (Double) -> Void {
    { [weak self] value in
      guard let self, h3ImageInstall.stage == stage else { return }
      h3ImageInstall.progress = value
    }
  }

  /// Installs MiniMax H3 Image from the two downloads: imports the model, converts the VAE, makes
  /// the smaller copy people should run in `format` (8-bit S, or 4-bit S), and optionally trashes the full-precision file the import
  /// wrote (never the picked `.safetensors`). `files` holds the model, the VAE or both; a VAE not
  /// picked is looked for beside the model. A stage a previous install finished is skipped. The
  /// text encoder then downloads like any model's dependencies. Progress and errors are in
  /// `h3ImageInstall`; returns whether the install finished.
  @discardableResult
  func installH3Image(
    files: [URL], format: MOSSImporter.EightBit = .rowwise8BitHadamard, trashFullPrecision: Bool
  ) async -> Bool {
    // Holds picked files open (iPad) until the install ends.
    let held = files.map { ModelImport(source: $0) }
    defer { withExtendedLifetime(held) {} }
    return await runH3ImageInstallSession(format: format) {
      // The person downloaded the files themselves.
      self.finishH3ImageStage(.downloading)
      try await self.runH3ImageInstall(files: files, format: format, trashFullPrecision: trashFullPrecision)
    }
  }

  /// Where the install downloads from: Comfy-Org's repo, which the sheet's links point at too.
  nonisolated static let h3ImageRepo = "Comfy-Org/MiniMax-H3-Image"
  nonisolated static let h3ImageModelPath = "diffusion_models/minimax_h3_image_pruned_bf16.safetensors"
  nonisolated static let h3ImageVAEPath = "vae/minimax_h3_image_vae_fp16.safetensors"

  /// `installH3Image` without the manual downloads: fetches the model, and the VAE when it isn't
  /// installed, from `h3ImageRepo` (each file checked against its SHA-256), installs from them,
  /// then deletes them. They download into a link-download staging folder in `addFolder`, so a
  /// download that stops (Cancel, an error, a quit) is picked up again by the next run, and lists
  /// under the Models screen's unfinished downloads meanwhile.
  @discardableResult
  func downloadAndInstallH3Image(format: MOSSImporter.EightBit, trashFullPrecision: Bool) async -> Bool {
    await runH3ImageInstallSession(format: format) {
      let (folder, files) = try await self.downloadH3ImageFiles()
      try await self.runH3ImageInstall(files: files, format: format, trashFullPrecision: trashFullPrecision)
      self.removeLinkStaging([folder])
      await self.reloadUnfinishedLinkDownloads()
    }
  }

  /// Stops `downloadAndInstallH3Image`'s download; what's downloaded stays for the next run.
  func cancelH3ImageDownload() {
    guard h3ImageInstall.stage == .downloading, let folder = h3ImageDownloadFolder else { return }
    cancelLinkDownload(folder)
  }

  /// Runs `body` as the install the sheet follows: one at a time, never beside a model import or
  /// move, with its outcome in `h3ImageInstall`.
  private func runH3ImageInstallSession(
    format: MOSSImporter.EightBit, _ body: () async throws -> Void
  ) async -> Bool {
    guard !h3ImageInstall.isRunning else { return false }
    guard modelImportTask == nil, moving == nil else {
      h3ImageInstall = H3ImageInstall(format: format, error: H3ImageInstallError.busy.localizedDescription)
      return false
    }
    h3ImageInstall = H3ImageInstall(format: format, isRunning: true)
    do {
      try await body()
      h3ImageInstall.isFinished = true
    } catch {
      h3ImageInstall.error = error.localizedDescription
    }
    h3ImageInstall.isRunning = false
    h3ImageInstall.stage = nil
    h3ImageInstall.progress = nil
    h3ImageInstall.download = nil
    return h3ImageInstall.isFinished
  }

  /// Downloads the files the install needs into a staging folder, resuming one an earlier run
  /// left, and returns it with the downloaded files. Shown in `linkDownloads` like any link
  /// download, so the Models screen lists it and its Cancel stops it.
  private func downloadH3ImageFiles() async throws -> (folder: URL, files: [URL]) {
    setH3ImageStage(.downloading)
    let needsVAE = Self.folder(of: H3ImageVAEImporter.file, in: directories) == nil
    let paths = [Self.h3ImageModelPath] + (needsVAE ? [Self.h3ImageVAEPath] : [])
    let names = paths.map { ($0 as NSString).lastPathComponent }
    await reloadUnfinishedLinkDownloads()
    let record: LinkDownloadRecord
    let folder: URL
    if let unfinished = unfinishedLinkDownloads.first(where: {
      $0.record.repo == Self.h3ImageRepo && Set($0.record.items.map(\.output)).isSuperset(of: names)
    }) {
      (record, folder) = (unfinished.record, unfinished.folder)
    } else {
      guard let link = HuggingFaceLink.parse("https://huggingface.co/\(Self.h3ImageRepo)") else {
        throw HuggingFaceError.unexpectedResponse
      }
      let lookup = try await lookUp(link)
      let files = lookup.listing.entries.flatMap(\.files)
      let items = try paths.map { path in
        guard let file = files.first(where: { $0.path == path }) else { throw H3ImageInstallError.notOnHuggingFace(path) }
        return LinkDownloadRecord.Item(title: file.name, files: [file], index: nil, merges: false, output: file.name)
      }
      record = LinkDownloadRecord(
        link: link.pageURL.absoluteString, repo: Self.h3ImageRepo, sha: lookup.info.sha, kind: .model,
        items: items, created: Date())
      folder = try Self.makeStagingFolder(for: record, in: addFolder)
    }

    let key = folder.path
    let sizes = record.items.flatMap(\.files).map(\.size)
    let total = Double(max(sizes.reduce(0, +), 1))
    let token = huggingFace.token, user = huggingFace.userName
    let download = Task<Error?, Never> {
      do {
        try await Self.performLinkDownload(record, in: folder, token: token, user: user) { download, _ in
          Task { @MainActor in
            guard self.h3ImageInstall.stage == .downloading else { return }
            self.linkDownloads[key]?.download = download
            self.h3ImageInstall.download = download
            if let download {
              let before = sizes.prefix(max(download.fileIndex - 1, 0)).reduce(0, +)
              self.h3ImageInstall.progress = Double(before + download.bytesWritten) / total
            }
          }
        }
        return nil
      } catch {
        return error
      }
    }
    h3ImageDownloadFolder = key
    linkDownloads[key] = LinkDownloadProgress(title: record.title, kind: record.kind)
    // As a link download's own task, so the Models screen's Cancel reaches it.
    linkDownloadTasks[key] = Task {
      await withTaskCancellationHandler { _ = await download.value } onCancel: { download.cancel() }
    }
    let failure = await download.value
    linkDownloads[key] = nil
    linkDownloadTasks[key] = nil
    h3ImageDownloadFolder = nil
    h3ImageInstall.download = nil
    if let failure {
      if Self.isCancellation(failure) || download.isCancelled { throw H3ImageInstallError.downloadStopped }
      throw H3ImageInstallError.downloadFailed(
        Self.describe(failure, repo: Self.h3ImageRepo, user: user, hasToken: token != nil))
    }
    finishH3ImageStage(.downloading)
    return (folder, record.items.map { folder.appendingPathComponent($0.output) })
  }

  private func runH3ImageInstall(
    files: [URL], format: MOSSImporter.EightBit, trashFullPrecision: Bool
  ) async throws {
    let picked = try await Self.classifyH3ImageFiles(files)
    await refresh()
    let installed = catalog.filter {
      $0.isDownloaded && isCustom($0)
        && ModelZoo.specificationForModel($0.file)?.version == .minimaxH3Image
    }
    var full = installed.first { $0.file.hasSuffix("_f16.ckpt") }
    var small = installed.first { $0.file.hasSuffix("_" + format.fileSuffix) }
    let needsModel = full == nil && small == nil
    if needsModel, picked.model == nil { throw H3ImageInstallError.missingModel }
    // Find the VAE before the long import so a missing one fails at once.
    var vae: URL?
    if Self.folder(of: H3ImageVAEImporter.file, in: directories) == nil {
      if let url = picked.vae {
        vae = url
      } else if let model = picked.model, let url = await Self.siblingH3ImageVAE(of: model) {
        vae = url
      } else {
        throw H3ImageInstallError.missingVAE
      }
    }

    if needsModel, let source = picked.model {
      setH3ImageStage(.importingModel)
      var item = ModelImport(source: source)
      item.name = "MiniMax H3 Image"
      let file = try await importModel(item, onProgress: h3ImageProgress(.importingModel))
      await afterChange()
      full = catalog.first { $0.file == file }
    }
    finishH3ImageStage(.importingModel)

    // The model import may have taken long enough for another import to install the VAE.
    if let vae, Self.folder(of: H3ImageVAEImporter.file, in: directories) == nil {
      setH3ImageStage(.convertingVAE)
      let progress = h3ImageProgress(.convertingVAE)
      try await Self.convertH3ImageVAE(vae, into: addFolder) { value in
        Task { @MainActor in progress(Double(value)) }
      }
      await afterChange()
    }
    finishH3ImageStage(.convertingVAE)

    if small == nil, let full {
      setH3ImageStage(.makingEightBit)
      let output = Self.eightBitFile(for: full.file, format)
      guard canMake8BitCopy(full, format) else { throw H3ImageInstallError.cantMakeCopy(format.title) }
      make8BitCopy(full, format)
      while let value = quantizing[output] {
        h3ImageInstall.progress = value
        try? await Task.sleep(for: .milliseconds(250))
      }
      small = catalog.first { $0.file == output && $0.isDownloaded }
      guard small != nil else {
        let reason = errorMessage
        errorMessage = nil
        throw H3ImageInstallError.copyFailed(format.title, reason: reason)
      }
    }
    finishH3ImageStage(.makingEightBit)

    var fullInUse = false
    if trashFullPrecision, let small, let full {
      // As `delete` does, but the copy shares the VAE and text encoder, so only the model's own
      // files go. Create moves to the copy first: the model just imported is often the one it
      // picked, still loading its defaults (which `canDelete` turns away), and otherwise it would
      // fall back to whatever model `refreshModelList` picks.
      if create.selectedModel == full.file { create.selectedModel = small.file }
      // Whatever else was using it (a job, a download) gets a minute to let go.
      let entry = catalog.first { $0.file == full.file } ?? full
      let deadline = Date().addingTimeInterval(60)
      while !canDelete(entry), Date() < deadline {
        try? await Task.sleep(for: .milliseconds(250))
      }
      if canDelete(entry) {
        for url in Self.files(of: full.file, in: directories) {
          try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        }
        try unregisterModels([full.file])
        await afterChange()
      } else {
        fullInUse = true
      }
    }
    // The text encoder and anything else the model lists, as after any import.
    if let model = catalog.first(where: { $0.file == small?.file ?? full?.file }) { download(model) }
    if fullInUse { throw H3ImageInstallError.fullInUse(format.title) }
  }

  nonisolated enum ImportError: LocalizedError {
    case unconvertible(String)
    /// Text encoders or VAE the model needs that no folder has and nothing can download.
    case missingCompanions([String])
    /// A file that can't be imported, and why.
    case problem(String)
    var errorDescription: String? {
      switch self {
      case .problem(let message): message
      case .unconvertible(let family): "\(family) checkpoints can't be converted yet."
      case .missingCompanions(let files) where files == [Fibo2TextEncoderImporter.file]:
        ModelLibrary.fibo2NeedsTextEncoder
      case .missingCompanions(let files):
        "It needs \(files.joined(separator: ", ")), which no models folder has and the download server doesn't carry, so it wasn't imported."
      }
    }
  }

  /// The checkpoint scale (in 64-px units) a new import gets, as draw-things-cli picks it.
  private nonisolated static func defaultImportScale(for version: ModelVersion, fileName: String)
    -> UInt16
  {
    switch version {
    case .minimaxH3Image:
      // Tuned for about 2,048 x 2,048 pixels of area.
      return 32
    case .hunyuanVideo, .wan21_14b, .wan22_5b, .longcatVideoAvatar1_5, .minimaxH3:
      return 12
    case .wan21_1_3b:
      return 8
    case .pixart:
      return fileName.contains("512") ? 8 : 16
    case .v1, .v2, .kandinsky21, .svdI2v, .seedvr2_3b, .seedvr2_7b:
      return 8
    default:
      return 16
    }
  }

  /// `<cleaned stem>`, numbered if `<stem>_f16.ckpt` is taken in any models folder (the
  /// importer would write over a file the engine finds in another folder). ModelImporter adds
  /// `_f16.ckpt` (and `_vae_f16.ckpt` and the like for companion files).
  private static func availableModelName(for stem: String, in directories: [URL]) -> String {
    let base = Importer.cleanup(filename: stem)
    let importedVAEs = Set(registry.merged.vaes.map(\.entry.file))
    // The importer replaces its companions' files too (`<name>_vae_f16.ckpt` and the like), so a
    // name is taken when any of them is there or listed.
    func taken(_ name: String) -> Bool {
      (["f16.ckpt"] + importerCompanionSuffixes).contains { suffix in
        let file = name + "_" + suffix
        return importedVAEs.contains(file) || !files(of: file, in: directories).isEmpty
      }
    }
    var candidate = base
    var counter = 2
    while taken(candidate) {
      candidate = "\(base)_\(counter)"
      counter += 1
    }
    return candidate
  }

  /// What ModelImporter adds to a model's name (after `_`) for the encoders and VAE it writes beside
  /// `<name>_f16.ckpt`.
  nonisolated static let importerCompanionSuffixes = [
    "vae_f16.ckpt", "clip_vit_l14_f16.ckpt", "open_clip_vit_h14_f16.ckpt",
    "open_clip_vit_bigg14_f16.ckpt", "ministral_3_3b_q8p.ckpt",
  ]

  /// Files an import of `file` wrote next to it (`<name>_vae_f16.ckpt` and the like, the
  /// suffixes ModelImporter uses), when its specification names them. Shared encoders and VAEs
  /// stay: one another listed model names is shared, unless that model is in `excluding` (the rest
  /// of a batch going with it, as a model and its 8-bit copy, which name the same VAE).
  static func importedCompanions(of file: String, excluding: Set<String> = []) -> [String] {
    importedCompanions(
      of: file, specification: ModelZoo.specificationForModel(file), others: ModelZoo.availableSpecifications,
      excluding: excluding)
  }

  /// `importedCompanions(of:excluding:)` against a given list of specifications.
  nonisolated static func importedCompanions(
    of file: String, specification: ModelZoo.Specification?, others: [ModelZoo.Specification], excluding: Set<String>
  ) -> [String] {
    guard file.hasSuffix("_f16.ckpt"), let specification else { return [] }
    let stem = String(file.dropLast("f16.ckpt".count))
    let suffixes = importerCompanionSuffixes
    let named = Set(
      [specification.autoencoder, specification.textEncoder, specification.clipEncoder]
        .compactMap(\.self) + (specification.additionalClipEncoders ?? []))
    // An 8-bit copy names the same files, and the H3 Image VAE is shared by every copy even when
    // the model's name would make it look like the import wrote it.
    let shared = Set(
      others.filter { $0.file != file && !excluding.contains($0.file) }.flatMap {
        [$0.autoencoder, $0.textEncoder, $0.clipEncoder].compactMap(\.self) + ($0.additionalClipEncoders ?? [])
      } + [H3ImageVAEImporter.file])
    return suffixes.map { stem + $0 }.filter { named.contains($0) && !shared.contains($0) }
  }

  /// Takes `files` off the model lists: removes their entries from every Atelier file that has
  /// them, keeping every other entry as written, one write per folder, and stops listing Draw
  /// Things' entries for those whose file is gone (Draw Things' lists are left as they are). A
  /// folder whose file can't be read or written doesn't stop the others; the error names each,
  /// and the engine's list loses the entries anyway, since their files are gone.
  func unregisterModels(_ files: Set<String>) throws {
    guard !files.isEmpty else { return }
    let failures = Self.removeFromRegistries(files, .model, in: directories)
    if !failures.isEmpty {
      throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: "Couldn't update " + failures.joined(separator: "; ")])
    }
  }

  /// Removes `files`' entries of `kind` from each of `directories`' Atelier files that lists one,
  /// then applies the lists without them and without Draw Things' entries whose file is gone. A
  /// folder whose file can't be changed still loses them in memory. Returns what couldn't be
  /// written.
  static func removeFromRegistries(_ files: Set<String>, _ kind: ModelRegistry.Kind, in directories: [URL]) -> [String] {
    var failures: [String] = []
    var inputs = registry.inputs
    for directory in directories {
      guard var file = inputs.atelierFile(directory), file.entries(kind).contains(where: { $0.file.map(files.contains) == true }) else { continue }
      do {
        file = try ModelRegistry.edit(folder: directory) { $0.remove(files: files, kind) }
      } catch {
        failures.append("\(ModelRegistry.url(in: directory).path): \(error.localizedDescription)")
        file.remove(files: files, kind)
      }
      inputs = inputs.replacing(directory, with: file)
    }
    inputs.present.subtract(files.filter { folder(of: $0, in: directories) == nil })
    applyRegistries(inputs)
    return failures
  }

  /// Changes `folder`'s Atelier file (`ModelRegistry.edit`) and gives the engine the lists with
  /// the file as written.
  static func editRegistry(in folder: URL, _ change: (inout RegistryFile) throws -> Void) throws {
    let file = try ModelRegistry.edit(folder: folder, change)
    applyRegistries(registry.inputs.replacing(folder, with: file))
  }

  /// The origin an entry Atelier writes for `file` gets: `drawthings` when it copies one a Draw
  /// Things list has, else `fallback`.
  static func origin(of file: String, _ kind: ModelRegistry.Kind, else fallback: String) -> String {
    let fromDrawThings =
      switch kind {
      case .model: registry.merged.models.contains { $0.specification.file == file && !$0.source.isAtelier }
      case .lora: registry.merged.loras.contains { $0.entry.specification.file == file && !$0.source.isAtelier }
      // Draw Things has no list of VAEs.
      case .vae: false
      }
    return fromDrawThings ? "drawthings" : fallback
  }

  /// Lists a model file already in `directory` that nothing explains, from what its owner says it
  /// is. The file can't say: `template`, a catalog model of the same family, supplies the text
  /// encoders, VAE and defaults. Goes in the file's own folder, like everything else about it.
  func registerConverted(file: String, in directory: URL, template: ModelZoo.Specification) throws {
    let entry = try ModelRegistry.entry(Self.specification(for: file, template: template))
    let origin = Self.origin(of: file, .model, else: "listed")
    try Self.editRegistry(in: directory) { $0.upsert(entry, .model, origin: origin) }
  }

  /// Lists a LoRA file already in `directory` under the family its owner says it's for, the other
  /// versions it's also for and the Ideogram 4 version it was trained for (`LoRAVersions`; only
  /// allowed ones are written).
  func registerConverted(
    loRA file: String, in directory: URL, version: ModelVersion, alsoVersions: [String] = [], trainedFor: String? = nil
  ) throws {
    let origin = Self.origin(of: file, .lora, else: "listed")
    try Self.editRegistry(in: directory) {
      try Self.listConverted(loRA: file, version: version, alsoVersions: alsoVersions, trainedFor: trainedFor, origin: origin, in: &$0)
    }
  }

  /// `registerConverted(loRA:)`'s change to a folder's Atelier file: the LoRA's entry, replacing
  /// any for its file and with exactly the versions given (checked, as every write is).
  nonisolated static func listConverted(
    loRA file: String, version: ModelVersion, alsoVersions: [String], trainedFor: String?, origin: String,
    in registry: inout RegistryFile
  ) throws {
    let name = (file as NSString).deletingPathExtension
    let entry = try ModelRegistry.entry(LoRAZoo.Specification(name: name, file: file, prefix: "", version: version, isLoHa: false))
    registry.upsert(
      entry, .lora, alsoVersions: LoRAVersions.alsoVersions(primary: version.rawValue, raw: alsoVersions),
      trainedFor: .some(LoRAVersions.trainedFor(primary: version.rawValue, raw: trainedFor)), origin: origin)
  }

  /// `template` as the entry for `file`, without what describes only the template's own model.
  nonisolated static func specification(for file: String, template: ModelZoo.Specification) -> ModelZoo.Specification {
    var specification = template
    specification.name = (file as NSString).deletingPathExtension
    specification.file = file
    specification.note = nil
    specification.huggingFaceLink = nil
    specification.deprecated = nil
    // Some checkpoints carry their own encoder (LTX's Gemma features, for one).
    if template.clipEncoder == template.file { specification.clipEncoder = file }
    return specification
  }

  // MARK: - LoRAs

  /// `reloadLoRAs()` calls: one that finishes after a newer one doesn't overwrite it, and waits
  /// for it.
  private let loraRuns = NewestRun()

  /// Drops any reread still running, for a change made to `loras` in place: one that started
  /// before the change would land after it and undo it until the next reread.
  private func invalidateLoRAReads() {
    loraRuns.finish(loraRuns.begin())
  }

  /// Lists the LoRAs the model lists last gave the engine (`registry`). The file checks for every
  /// LoRA in every folder and the linking of copies run off the main actor: with hundreds of
  /// entries on a slow drive they took seconds.
  func reloadLoRAs() async {
    let generation = loraRuns.begin()
    let loras = await Self.readLoRAs(Self.registry.merged.loras, in: directories)
    guard loraRuns.isNewest(generation) else { return await loraRuns.waitForNewer(generation) }
    self.loras = loras
    // A LoRA import ends here rather than in `afterChange`.
    create.engine.scheduleModelFileScan(directories.map(\.path))
    loraRuns.finish(generation)
  }

  /// For screens that show LoRAs, on appear: rereads the model lists and LoRAs only if a list
  /// changed (or appeared, or went) since the last read, as when Draw Things writes its own, or a
  /// file was added to or removed from a models folder, as when a LoRA is deleted or copied in
  /// from the Finder. Every change the app makes, and a change of models folders, already rereads
  /// them.
  func reloadLoRAsIfRegistriesChanged() async {
    guard await Self.registryChanged(includingFolders: true) else { return }
    await create.engine.reloadCustomSpecifications(mode: .poll)
    await reloadLoRAs()
  }

  /// The LoRAs `entries` list, linked (`linkingLoRACopies`) and sorted by name. A Draw Things
  /// LoRA whose file is missing only passes its trigger words on to a copy, and is then dropped.
  @concurrent private nonisolated static func readLoRAs(_ entries: [ModelRegistry.Merged.LoRA], in directories: [URL]) async -> [LoRA] {
    let loras = entries.map { entry in
      let specification = entry.entry.specification
      let folder = folder(of: specification.file, in: directories)
      return LoRA(
        name: specification.name, file: specification.file, prefix: specification.prefix,
        version: specification.version.rawValue,
        size: folder.flatMap { size(of: specification.file, inFolder: $0) }, source: entry.source,
        folder: folder, weight: Weight(specification.weight), alsoVersions: entry.entry.also,
        trainedFor: entry.entry.trainedFor)
    }
    return linkingLoRACopies(loras).filter { $0.isDownloaded || $0.source.isAtelier }
      .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }

  /// Model families (readable names, as MGK reports a model's `version`) whose LoRAs a run applies
  /// to a model of `family` (its file `file`), plus its refiner's: the rule LocalImageGenerator
  /// uses, which silently skips any other LoRA. Compared by name because ModelZoo only knows a
  /// community catalog model's version once its pipeline has loaded. A model a server lists as
  /// Ideogram 4 with the `.kontext` modifier is Ideogram 4.6 dev (`Ideogram46.isIdeogram46`).
  nonisolated static func loraFamilies(
    forModel family: String?, file: String?, refiner: String? = nil, refinerFile: String? = nil
  ) -> Set<String> {
    let ideogram4 = ModelZoo.humanReadableNameForVersion(.ideogram4)
    var families = Set(
      [(family, file), (refiner, refinerFile)].compactMap { name, file -> String? in
        guard name == ideogram4, let file, Ideogram46.isIdeogram46(file) else { return name }
        return ModelZoo.humanReadableNameForVersion(.ideogram4_6)
      })
    if families.contains(ModelZoo.humanReadableNameForVersion(.kandinsky21)) {
      families.insert(ModelZoo.humanReadableNameForVersion(.v1))
    }
    return families
  }

  /// Readable family name for a `ModelVersion` raw value, as Draw Things shows it.
  nonisolated static func familyName(_ version: String?) -> String {
    guard let version, let modelVersion = ModelVersion(rawValue: version) else {
      return version ?? "Unknown"
    }
    return ModelZoo.humanReadableNameForVersion(modelVersion)
  }

  /// Every model family, for overriding the importer's detection.
  static let families: [(version: String, name: String)] = {
    let versions: [ModelVersion] = [
      .v1, .v2, .sdxlBase, .ssd1b, .sd3, .sd3Large, .pixart, .auraflow, .flux1, .flux2,
      .flux2_9b, .flux2_4b, .flux3_5b, .hunyuanVideo, .wan21_1_3b, .wan21_14b, .wan22_5b,
      .hiDreamI1, .hiDreamO1, .qwenImage, .qwenImage2_1, .zImage, .ernieImage, .cosmos2_5_2b,
      .ideogram4, .ideogram4_6, .krea2, .ltx2, .ltx2_3, .minimaxH3, .minimaxH3Image, .mossImage, .fibo2,
    ]
    return versions.map { ($0.rawValue, ModelZoo.humanReadableNameForVersion($0)) }
      .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }()

  /// `families` plus Both for MiniMax H3 (`LoRAVersions.bothChoice`) and Ideogram 4.0 and 4.6 dev
  /// each (`LoRAVersions.trainedForValues`), for a LoRA's family (`LoRAVersions.importChoice`).
  /// Ideogram 4 itself, which fits both, is named so; Ideogram 4.6 is the 4.6 dev choice.
  static let loraFamilyChoices: [(version: String, name: String)] = {
    let ideogram4 = ModelVersion.ideogram4.rawValue
    let plain = families.filter { $0.version != ModelVersion.ideogram4_6.rawValue }
      .map { $0.version == ideogram4 ? ($0.version, LoRAVersions.ideogramBothName) : $0 }
    let both = (LoRAVersions.bothChoice, LoRAVersions.familyName(primary: LoRAVersions.h3Both.primary, also: LoRAVersions.h3Both.also))
    let ideogram = LoRAVersions.trainedForValues.map { ($0, LoRAVersions.familyName(trainedFor: $0)) }
    return (plain + [both] + ideogram).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }()

  /// Queues LoRA files for import (shown in the import sheet until confirmed).
  func prepareImport(_ urls: [URL], ownedFolder: URL? = nil) {
    let accepted = urls.filter { Self.loraExtensions.contains($0.pathExtension.lowercased()) }
    importing += accepted.map {
      var item = LoRAImport(source: $0)
      item.ownedFolder = ownedFolder
      return item
    }
    if accepted.count < urls.count {
      errorMessage = "Only .safetensors, .ckpt, .pt and .bin LoRA files can be imported."
    }
  }

  static let loraExtensions: Set<String> = ["safetensors", "ckpt", "pt", "pth", "bin"]

  func updateImport(_ id: UUID, name: String? = nil, prefix: String? = nil, scaleFactor: Double? = nil) {
    guard let index = importing.firstIndex(where: { $0.id == id }) else { return }
    if let name { importing[index].name = name }
    if let prefix { importing[index].prefix = prefix }
    if let scaleFactor { importing[index].scaleFactor = scaleFactor }
  }

  /// Every queued LoRA has a scale factor the importer can use.
  var canRunImports: Bool { !importing.isEmpty && importing.allSatisfy(\.hasValidScaleFactor) }

  func removeImport(_ id: UUID) {
    guard importTask == nil else { return }
    importing.removeAll { $0.id == id }
  }

  var isImporting: Bool { importTask != nil }

  /// Converts the queued files one by one into `addFolder` and registers each with the
  /// engine, so it can be used right away. `version` nil means detect it from the weights, after
  /// the files' headers are read: a family a header names is used, and when `asksH3`, each file the
  /// engine would call MiniMax H3 without saying which is asked about (`h3Question`) before any
  /// file is converted. A file whose question is dismissed isn't imported. Any other `version` is a
  /// choice of `loraFamilyChoices` (`LoRAVersions.importChoice`): `LoRAVersions.bothChoice` imports
  /// every file as MiniMax H3 video also listed for H3 Image, Ideogram 4.0 or 4.6 dev as Ideogram 4
  /// trained for that version.
  func runImports(version: String?, asksH3: Bool = true) {
    guard importTask == nil, canRunImports else { return }
    errorMessage = nil
    let choice = version.flatMap(LoRAVersions.importChoice)
    let forced = choice?.version
    importTask = Task {
      if forced == nil {
        for item in importing where item.version == nil {
          let id = item.id
          var answer: ModelVersion?
          var isBoth = false
          var trainedFor: String?
          switch await Self.loraFamilyHint(of: item.source) {
          case .version(let version):
            answer = version
          case .ideogram4(let version):
            answer = version == LoRAVersions.ideogram46 ? .ideogram4_6 : nil
            trainedFor = version
          case .minimaxH3 where asksH3:
            guard let reply = await askH3(item) else {
              importing.removeAll { $0.id == id }
              continue
            }
            answer = reply == .image ? .minimaxH3Image : .minimaxH3
            isBoth = reply == .both
          case .minimaxH3, nil:
            break
          }
          if let index = importing.firstIndex(where: { $0.id == id }) {
            importing[index].version = answer
            importing[index].isBothH3 = isBoth
            importing[index].trainedFor = trainedFor
          }
        }
      }
      var failures: [String] = []
      var linkFolders = Set<URL>()
      while let item = importing.first {
        do {
          let plan = LoRAVersions.importPlan(
            choice: choice, version: item.version, isBothH3: item.isBothH3, trainedFor: item.trainedFor)
          try await importLoRA(item, version: plan.version, isBothH3: plan.isBothH3, trainedFor: plan.trainedFor)
          if let folder = item.ownedFolder {
            Self.recordImport(of: item.source.lastPathComponent, in: folder)
            linkFolders.insert(folder)
          }
        } catch {
          failures.append("\(item.source.lastPathComponent): \(error.localizedDescription)")
        }
        importing.removeFirst()
      }
      removeLinkStaging(ifFullyImported: linkFolders)
      // Before `isImporting` turns false, so whoever waits for it finds the new LoRAs listed.
      await reloadLoRAs()
      importTask = nil
      if !failures.isEmpty {
        errorMessage = "Couldn't import " + failures.joined(separator: "\n")
      }
    }
  }

  func cancelImports() {
    guard importTask == nil else { return }
    importing.removeAll()
  }

  private func askH3(_ item: LoRAImport) async -> H3Answer? {
    await withCheckedContinuation { continuation in
      h3Answer = continuation
      h3Question = item
    }
  }

  /// What the user picked for the `h3Question` with `id`, or nil to skip that file. Only the
  /// first answer to a question counts, so a late dismissal can't undo a button's answer.
  func answerH3Question(_ answer: H3Answer?, for id: LoRAImport.ID) {
    guard h3Question?.id == id, let continuation = h3Answer else { return }
    h3Answer = nil
    h3Question = nil
    continuation.resume(returning: answer)
  }

  /// What a LoRA file's safetensors header says about its family, before the engine converts it.
  nonisolated enum LoRAFamilyHint: Equatable {
    /// The header names the family.
    case version(ModelVersion)
    /// The engine's `LoRAImporter` would detect MiniMax H3 and nothing says whether it's for H3
    /// Image or H3 video, whose weights have the same names and shapes but convert differently.
    case minimaxH3
    /// The file says which Ideogram 4 version it was trained for (`LoRAVersions.trainedForValues`).
    /// Which family it is stays the engine's to detect.
    case ideogram4(String)
  }

  @concurrent private nonisolated static func loraFamilyHint(of url: URL) async -> LoRAFamilyHint? {
    guard url.pathExtension.lowercased() == "safetensors",
          let header = try? SafetensorsHeader.read(url)
    else { return nil }
    return loraFamilyHint(header: header)
  }

  /// Decides from a safetensors header. ai-toolkit (ostris/ai-toolkit) writes
  /// `ss_base_model_version` `minimax_h3_image` for H3 Image LoRAs; nothing seen so far names H3
  /// video, so an untagged H3 file is `.minimaxH3`, to ask. H3 is recognized the way the engine's
  /// `LoRAImporter.modelVersion` (`isMiniMaxH3`) does: a 5376-wide down weight in the token
  /// refiner or block 49's attention, on keys with dots made underscores as the importer does.
  nonisolated static func loraFamilyHint(header: [String: Any]) -> LoRAFamilyHint? {
    let metadata = header["__metadata__"] as? [String: Any]
    if metadata?["ss_base_model_version"] as? String == ModelVersion.minimaxH3Image.rawValue {
      return .version(.minimaxH3Image)
    }
    if let version = ideogramTrainedFor(header: header) { return .ideogram4(version) }
    let isMiniMaxH3 = header.contains { key, value in
      guard key != "__metadata__",
            let shape = (value as? [String: Any])?["shape"] as? [NSNumber], shape.last?.intValue == 5_376
      else { return false }
      let name = key.replacingOccurrences(of: ".", with: "_")
      // The down-weight spellings the importer reads: kohya, PEFT, PEFT with an adapter name
      // (HiDream E1) and SD-Forge's `::lora::1`.
      let isDown = name.hasSuffix("_lora_down_weight") || name.hasSuffix("_lora_A_weight")
        || name.hasSuffix("_lora_A_default_weight") || name.hasSuffix("::lora::1")
      return isDown
        && (name.contains("token_refiner_refiner_blocks_") || name.contains("token_refiner_blocks_")
          || name.contains("transformer_blocks_49_attn_") || name.contains("blocks_49_attn_qkv_proj"))
    }
    // LoKr factors have no fixed width, so only the layer names can tell, as the importer's
    // `isMiniMaxH3LoKr` reads them.
    let isMiniMaxH3LoKr = header.keys.contains { key in
      let name = key.replacingOccurrences(of: ".", with: "_")
      return name.contains("_lokr_w")
        && (name.contains("blocks_49_attn_qkv_proj") || name.contains("blocks_49_mlp_fc1")
          || name.contains("token_refiner_") || name.contains("transformer_blocks_49_ff_net_"))
    }
    return isMiniMaxH3 || isMiniMaxH3LoKr ? .minimaxH3 : nil
  }

  /// The Ideogram 4 version a LoRA's header says it was trained for. ai-toolkit writes
  /// `ss_base_model_version` `ideogram4.6` for Ideogram 4.6 dev; only 4.6 has `ref_latent_proj`
  /// (its reference-image projection), so a LoRA with weights for it is one too. Only the plain
  /// names of Ideogram 4 count as 4.0: any other tag leaves it fitting both.
  nonisolated static func ideogramTrainedFor(header: [String: Any]) -> String? {
    let tag = ((header["__metadata__"] as? [String: Any])?["ss_base_model_version"] as? String)?.lowercased()
    if let tag, tag.contains("ideogram"), ["4.6", "4_6", "46"].contains(where: tag.contains) {
      return LoRAVersions.ideogram46
    }
    if header.keys.contains(where: { $0 != "__metadata__" && $0.contains("ref_latent_proj") }) {
      return LoRAVersions.ideogram46
    }
    if let tag, ["ideogram4", "ideogram4.0", "ideogram_4"].contains(tag) { return LoRAVersions.ideogram40 }
    return nil
  }

  @concurrent private nonisolated static func importLoRAFile(
    _ source: URL, name: String, file: String, version: String?, scaleFactor: Double, into folder: URL,
    progress: @escaping @Sendable (Float) -> Void
  ) async throws -> (ModelVersion, Bool, Bool) {
    // MOSS Image Edit trainer LoRAs need renamed tensors first; see MOSSEditLoRA.
    // `scaleFactor` is baked in the way the engine's LoRAImporter.import does it: √scale on each
    // up and down weight (on top of alpha ÷ rank when the file has alpha), the fourth root on
    // each LoHa factor, so the LoRA's effect is multiplied by the scale.
    let converted = try MOSSEditLoRA.convertedCopy(of: source)
    defer {
      if let converted {
        try? FileManager.default.removeItem(at: converted.url.deletingLastPathComponent())
      }
    }
    let result = try ModelOp.LoRAImporter.import(
      downloadedFile: (converted?.url ?? source).path, name: name, filename: file, scaleFactor: scaleFactor,
      forceVersion: version.flatMap(ModelVersion.init(rawValue:)), outputDirectory: folder.path,
      progress: progress)
    return (result.0, result.3, converted?.isEdit ?? false)
  }

  /// `isBothH3`: also list it for MiniMax H3 Image (`LoRAVersions`), when it's converted as H3.
  /// `trainedFor`: the Ideogram 4 version it was trained for, when it's converted as Ideogram 4.
  private func importLoRA(
    _ item: LoRAImport, version: ModelVersion?, isBothH3: Bool = false, trainedFor: String? = nil
  ) async throws {
    let folder = addFolder
    let stem = item.source.deletingPathExtension().lastPathComponent
    let file = Self.availableLoRAFileName(for: stem, in: directories)
    let before = Self.fileNames(in: folder)
    var succeeded = false
    defer {
      if !succeeded { Self.removeNewFiles(in: folder, before: before, prefix: file) }
    }
    let source = item.source
    let id = item.id
    let progress: @Sendable (Float) -> Void = { [weak self] value in
      Task { @MainActor [weak self] in
        guard let self, let index = importing.firstIndex(where: { $0.id == id }) else { return }
        importing[index].progress = Double(value)
      }
    }
    if let index = importing.firstIndex(where: { $0.id == id }) { importing[index].progress = 0 }
    // ModelOp writes to the folder it's given (an `outputDirectory` the fork adds). MGK's
    // LoRAImporter swaps externalUrls to a temp folder instead, which would race a running
    // generation.
    let (detected, isLoHa, isEdit) = try await Self.importLoRAFile(
      source, name: stem, file: file, version: version?.rawValue, scaleFactor: item.scaleFactor,
      into: folder, progress: progress)
    guard FileManager.default.fileExists(atPath: folder.appendingPathComponent(file).path)
    else {
      throw CocoaError(.fileNoSuchFile)
    }
    // Checked against the allowed sets as every other write is. With Both the importer is forced
    // to MiniMax H3, so `detected` is H3 here; the check is only defence in depth.
    let also = isBothH3 ? LoRAVersions.alsoVersions(primary: detected.rawValue, raw: LoRAVersions.h3Both.also) : []
    let trainedFor = LoRAVersions.trainedFor(primary: detected.rawValue, raw: trainedFor)
    let trimmedName = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
    let name =
      trimmedName.isEmpty
        ? "\(stem) (\(LoRAVersions.familyName(primary: detected.rawValue, also: also, trainedFor: trainedFor)))" : trimmedName
    try register(
      LoRAZoo.Specification(
        name: name, file: file, prefix: item.prefix, version: detected,
        isLoHa: isLoHa, modifier: isEdit && detected == .mossImage ? .kontext : nil),
      alsoVersions: also, trainedFor: .some(trainedFor), in: folder, origin: "imported")
    succeeded = true
  }

  /// Renames a LoRA or changes its trigger words, keeping every other field of its entry. A LoRA
  /// Draw Things lists gets a full copy of its entry, with the change, in the Atelier file of the
  /// folder its file is in, which wins from then on: Draw Things' list is left as it is.
  func update(_ lora: LoRA, name: String, prefix: String) {
    do {
      switch lora.source {
      case .atelier(let folder):
        try Self.editRegistry(in: folder) { file in
          let found = file.update(lora.file, .lora) { fields in
            fields["name"] = .string(name)
            fields["prefix"] = .string(prefix)
          }
          if !found { throw CocoaError(.fileNoSuchFile) }
        }
      case .drawThings:
        guard let folder = lora.folder,
              var fields = Self.registry.merged.loras.first(where: { $0.entry.specification.file == lora.file })?.raw.object
        else { throw CocoaError(.fileNoSuchFile) }
        fields["name"] = .string(name)
        fields["prefix"] = .string(prefix)
        try Self.editRegistry(in: folder) { $0.upsert(.object(fields), .lora, origin: "drawthings") }
      }
      invalidateLoRAReads()
      // Shown at once; the reread (which also re-sorts) lands a moment later.
      if let index = loras.firstIndex(where: { $0.file == lora.file }) {
        loras[index].name = name
        loras[index].prefix = prefix
      }
    } catch {
      errorMessage = "Couldn't rename \(lora.name): \(error.localizedDescription)"
    }
    Task { await reloadLoRAs() }
  }

  /// Lists `specification` in `directory`'s Atelier file, replacing the entry for its file but
  /// keeping that entry's Atelier keys, and gives the running engine the change. `alsoVersions`
  /// and `trainedFor`, when given, replace its `LoRAVersions.key` and `LoRAVersions.trainedForKey`.
  private func register(
    _ specification: LoRAZoo.Specification, alsoVersions: [String]? = nil, trainedFor: String?? = nil, in directory: URL,
    origin: String
  ) throws {
    let entry = try ModelRegistry.entry(specification)
    try Self.editRegistry(in: directory) {
      $0.upsert(entry, .lora, alsoVersions: alsoVersions, trainedFor: trainedFor, origin: origin)
    }
  }

  /// Moves the LoRA file to the Trash and removes its entry from Atelier's list. A batch of one
  /// (`trashLoRAs(_:)`, in LibraryBatch.swift).
  func delete(_ lora: LoRA) {
    guard let batch = planTrash([lora]) else { return }
    _ = trashLoRAs(batch)
  }

  /// Takes LoRAs off the list at once, so a screen picking the next selection doesn't pick one;
  /// the reread already running is dropped, and the next one lands a moment later.
  func unlistLoRAs(_ files: Set<String>) {
    invalidateLoRAReads()
    loras.removeAll { files.contains($0.file) }
  }

  // MARK: - Files

  /// `file` and its `-tensordata`, from the first models folder that has the file, in the
  /// person's order (`folder(of:in:)`).
  nonisolated static func files(of file: String, in directories: [URL]) -> [URL] {
    guard let directory = folder(of: file, in: directories) else { return [] }
    return [file, file + "-tensordata"].map { directory.appendingPathComponent($0) }
      .filter { FileManager.default.fileExists(atPath: $0.path) }
  }

  /// The first models folder, in the person's order, that has `file`. With copies in several the
  /// engine may read another, since it looks on internal drives first
  /// (`GenerationEngine.lookupOrder`).
  nonisolated static func folder(of file: String, in directories: [URL]) -> URL? {
    directories.first { FileManager.default.fileExists(atPath: $0.appendingPathComponent(file).path) }
  }

  nonisolated static func size(of file: String, in directories: [URL]) -> Int64? {
    folder(of: file, in: directories).flatMap { size(of: file, inFolder: $0) }
  }

  /// `file` and its `-tensordata` in `directory`, which has the file.
  private nonisolated static func size(of file: String, inFolder directory: URL) -> Int64? {
    let urls = [file, file + "-tensordata"].map { directory.appendingPathComponent($0) }
      .filter { FileManager.default.fileExists(atPath: $0.path) }
    guard !urls.isEmpty else { return nil }
    return urls.reduce(Int64(0)) { total, url in
      let size = (try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?
        .totalFileAllocatedSize
      return total + Int64(size ?? 0)
    }
  }

  /// `<stem>_lora_f16.ckpt`, cleaned up the way Draw Things names files, with a numeric suffix if
  /// that file already exists in any models folder.
  private static func availableLoRAFileName(for stem: String, in directories: [URL]) -> String {
    let base = Importer.cleanup(filename: stem)
    var candidate = base + "_lora_f16.ckpt"
    var counter = 2
    while !files(of: candidate, in: directories).isEmpty {
      candidate = "\(base)_\(counter)_lora_f16.ckpt"
      counter += 1
    }
    return candidate
  }

  /// The model files `directory`'s Atelier file lists, read now.
  nonisolated static func atelierModels(in directory: URL) -> [String] {
    ((try? ModelRegistry.read(folder: directory)) ?? nil)?.models.compactMap(\.file) ?? []
  }

  /// Every file a folder's model lists name (its Atelier file and its custom*.json files), with the
  /// files its models depend on. Reads them for any folder, whether it's in use or not, and for
  /// kinds Atelier doesn't import yet (control nets, textual inversions), since those files aren't
  /// strays either.
  nonisolated static func registeredFiles(in directory: URL) -> Set<String> {
    struct Entry: Decodable { var file: String }
    var files = Set(decodeRegistry(ModelZoo.Specification.self, "custom.json", in: directory).flatMap(Self.files(of:)))
    if let atelier = try? ModelRegistry.read(folder: directory) { files.formUnion(ModelRegistry.namedFiles(atelier)) }
    let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    for name in names where name.hasPrefix("custom") && name.hasSuffix(".json") {
      files.formUnion(decodeRegistry(Entry.self, name, in: directory).map(\.file))
    }
    return files
  }

  /// How many models and LoRAs a folder's model lists (its Atelier file, custom.json and
  /// custom_lora.json) name, each file once.
  nonisolated static func registeredCount(in directory: URL) -> Int {
    struct Entry: Decodable { var file: String }
    let atelier = (try? ModelRegistry.read(folder: directory)) ?? nil
    let models = Set(decodeRegistry(Entry.self, "custom.json", in: directory).map(\.file) + (atelier?.models.compactMap(\.file) ?? []))
    let loras = Set(decodeRegistry(Entry.self, "custom_lora.json", in: directory).map(\.file) + (atelier?.loras.compactMap(\.file) ?? []))
    return models.count + loras.count
  }

  /// A model's file and the files it needs, as `ModelZoo.availableFiles(excluding:)` lists them.
  nonisolated static func files(of specification: ModelZoo.Specification) -> Set<String> {
    var files = Set(ModelRegistry.files(of: specification))
    if specification.textEncoder == nil { files.insert("clip_vit_l14_f16.ckpt") }
    if specification.autoencoder == nil { files.insert("vae_ft_mse_840000_f16.ckpt") }
    // Not one of the specification's fields: see `downloadAudioEncoder(for:progress:)`.
    if let audioEncoder = ModelZoo.audioEncoderForModel(specification.file) { files.insert(audioEncoder) }
    return files
  }

  /// The model lists as last read, and what they gave the engine's tables.
  struct RegistryState {
    var inputs = ModelRegistry.Inputs()
    var merged = ModelRegistry.Merged()
  }

  static var registry = RegistryState()

  /// Rebuilds the engine's model and LoRA lists from the built-in ones and every models folder's
  /// lists (`ModelRegistry`), as ModelZoo and LoRAZoo do at first use. They read those only once,
  /// from the one folder they pointed at then, so models imported in Draw Things stayed missing
  /// after the models folder changed, and other folders were never read. The files are read off
  /// the main actor; the tables are set on it.
  static func loadCustomSpecifications(in directories: [URL], mode: DrawThingsLists.Mode) async {
    let request = registryRuns.begin()
    // A newer request (other folders, say) owns the tables: this one returns once that has
    // applied them, so no caller goes on with lists older than its own request. A write applied,
    // or another read landed, while this one read: what it read may be older, so it reads again.
    while true {
      let generation = registryGeneration
      let inputs = await readRegistries(in: directories, mode: mode, configured: configuredDirectories)
      guard registryRuns.isNewest(request) else { return await registryRuns.waitForNewer(request) }
      if generation == registryGeneration {
        applyRegistries(inputs)
        registryRuns.finish(request)
        return
      }
    }
  }

  /// Counts `applyRegistries` calls, so a read that started before one doesn't undo it.
  private static var registryGeneration = 0
  /// `loadCustomSpecifications(in:mode:)` calls: only the newest applies what it read.
  private static let registryRuns = NewestRun()

  /// Copies Draw Things' lists into Atelier files where that hasn't happened yet
  /// (`ModelRegistryMigration`), then reads every list, the Draw Things sources' included.
  @concurrent nonisolated static func readRegistries(
    in directories: [URL], mode: DrawThingsLists.Mode, configured: [URL]
  ) async -> ModelRegistry.Inputs {
    ModelRegistryMigration.migrate(directories: directories, mode: mode)
    return ModelRegistry.read(directories: directories, sources: DrawThingsLists.sources, mode: mode, configured: configured)
  }

  /// Every models folder set, reachable or not (`CreateModel.reloadModels` keeps it current): a
  /// read that can't reach one of them can't tell a file is gone.
  static var configuredDirectories: [URL] = []

  /// How many models and LoRAs the Draw Things lists in `folders` gave the last read.
  static func drawThingsEntryCounts(in folders: [URL]) -> (models: Int, loras: Int) {
    let paths = Set(folders.map(\.standardizedFileURL.path))
    func count(_ lists: [ModelRegistry.DrawThingsList]) -> Int {
      lists.filter { paths.contains($0.url.deletingLastPathComponent().standardizedFileURL.path) }.reduce(0) { $0 + $1.entries.count }
    }
    return (count(registry.inputs.drawThingsModels), count(registry.inputs.drawThingsLoRAs))
  }

  /// Once a launch, before the first read: forgets the snapshots of lists no models folder or
  /// source has any more, and on a Mac whose models folders include Draw Things' own Models,
  /// registers it as a source, so Sync from Draw Things works without an import.
  static func prepareDrawThingsSources(configured: [String]) async {
    guard !preparedDrawThingsSources else { return }
    preparedDrawThingsSources = true
    await prepare(configured: configured.map { URL(fileURLWithPath: $0, isDirectory: true) })
  }

  private static var preparedDrawThingsSources = false

  @concurrent private nonisolated static func prepare(configured: [URL]) async {
    if let models = DrawThingsApp.documents?.appendingPathComponent("Models", isDirectory: true),
       configured.contains(where: { $0.standardizedFileURL.path == models.standardizedFileURL.path })
    {
      DrawThingsLists.addSources([models])
    }
    let lists = ModelRegistry.drawThingsListFiles(in: configured + DrawThingsLists.sources)
    DrawThingsLists.shared.prune(keeping: Set(lists.map(\.standardizedFileURL.path)))
  }

  /// Whether the lists' stamps (and with `includingFolders`, the models folders' too) differ from
  /// those of the last read. `includingContainer`, for activation, also looks at the lists in Draw
  /// Things' container, against their snapshots, and asks again for lists that couldn't be read.
  static func registryChanged(includingFolders: Bool, includingContainer: Bool = false) async -> Bool {
    let read = registry.inputs.stamps
    let directories = registry.inputs.directories
    let sources = DrawThingsLists.sources
    if sources.map(\.standardizedFileURL) != registry.inputs.sources.map(\.standardizedFileURL) { return true }
    let now = await stamps(in: directories, sources: sources)
    if includingFolders ? now != read : now.lists != read.lists { return true }
    return includingContainer ? await containerChanged(in: directories + sources) : false
  }

  @concurrent private nonisolated static func stamps(in directories: [URL], sources: [URL]) async -> ModelRegistry.Stamps {
    ModelRegistry.stamps(in: directories, sources: sources)
  }

  @concurrent private nonisolated static func containerChanged(in folders: [URL]) async -> Bool {
    let store = DrawThingsLists.shared
    return store.hasFailures || ModelRegistry.drawThingsListFiles(in: folders).contains { DrawThingsLists.isInContainer($0) && store.differs($0) }
  }

  /// Sets the engine's tables from `inputs`, merged (`ModelRegistry.merge`).
  static func applyRegistries(_ inputs: ModelRegistry.Inputs) {
    // ModelZoo and LoRAZoo fill their private `specificationMapping` from
    // `availableSpecifications` on its first use and never empty it. Filled before any list is
    // applied, it holds only what the engine read itself, so an entry dropped from the lists later
    // stops being found (`overrideMapping` and `fallbackMapping` are set below).
    _ = ModelZoo.specificationForModel("")
    _ = LoRAZoo.specificationForModel("")
    registryGeneration += 1
    let merged = inputs.merged()
    registry = RegistryState(inputs: inputs, merged: merged)
    DrawThingsSync.shared.update(inputs)
    if merged.undecodable > 0 {
      Log.library.info("\(merged.undecodable) model list entries can't be read by this engine (a newer version, say); they're kept but not listed")
    }
    if merged.namingAPath > 0 {
      Log.library.error("\(merged.namingAPath) model list entries name a file with a folder path; they're kept but not listed")
    }
    let custom = merged.models.map(\.specification)
    let files = Set(custom.map(\.file))
    let builtin = ModelZoo.builtinSpecifications.filter { !files.contains($0.file) }
    let builtinFiles = Set(builtin.map(\.file))
    let uncataloged = ModelDefaults.uncatalogedSpecifications.filter {
      !files.contains($0.file) && !builtinFiles.contains($0.file)
    }
    let uncatalogedFiles = Set(uncataloged.map(\.file))
    let community = CommunityCatalog.fallback.filter {
      !files.contains($0.file) && !builtinFiles.contains($0.file) && !uncatalogedFiles.contains($0.file)
    }
    ModelZoo.availableSpecifications = builtin + community + uncataloged + custom
    // ModelZoo looks a model up in a table it fills once; one it doesn't have is looked up here.
    ModelZoo.fallbackMapping = Dictionary((custom + uncataloged + community).map { ($0.file, $0) }) { first, _ in first }
    // That table (`ModelZoo.specificationMapping`, private) also keeps a list entry as it was
    // when it was filled, so an entry edited since would still load with its old values.
    // `overrideMapping` is looked up before it.
    for file in overriddenFiles.subtracting(files) { ModelZoo.overrideMapping[file] = nil }
    for specification in custom { ModelZoo.overrideMapping[specification.file] = specification }
    overriddenFiles = files
    let listed = merged.loras.filter(\.isListed).map(\.entry)
    let loras = listed.map(\.specification)
    let loraFiles = Set(loras.map(\.file))
    LoRAZoo.availableSpecifications =
      LoRAZoo.builtinSpecifications.filter { !loraFiles.contains($0.file) } + loras
    LoRAZoo.fallbackMapping = Dictionary(loras.map { ($0.file, $0) }) { first, _ in first }
    LoRAVersions.load(listed)
    ModelDefaults.mergeBases.withLock { bases in
      bases = Dictionary(merged.models.compactMap { model in ModelMerge.Record(entry: model.raw).map { (model.specification.file, $0.base) } }) { first, _ in first }
    }
  }

  /// The list entries `applyRegistries` put in `ModelZoo.overrideMapping`, so one that leaves the
  /// lists leaves it too.
  static var overriddenFiles: Set<String> = []

  private nonisolated static func decodeRegistry<Value: Decodable>(
    _: Value.Type, _ name: String, in directory: URL
  ) -> [Value] {
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    guard let data = try? Data(contentsOf: directory.appendingPathComponent(name)),
          let entries = try? decoder.decode([Lenient<Value>].self, from: data)
    else { return [] }
    return entries.compactMap(\.value)
  }
}

nonisolated extension MediaGenerationResolvedModel: @retroactive Identifiable {
  public var id: String { file }
}

/// Decodes an array element as nil instead of failing the whole array.
nonisolated struct Lenient<Value: Decodable>: Decodable {
  var value: Value?
  init(from decoder: Decoder) throws {
    value = try? Value(from: decoder)
  }
}

/// Numbers overlapping runs of one job whose newest result is the one that counts (a reread of
/// the model lists, the catalog, the LoRAs): an older run that finishes late doesn't apply its
/// result, and waits for a newer one to finish instead, so whoever awaited it never goes on with
/// something older than what it asked for. Every run begun must be finished by it or a newer one.
@MainActor
final class NewestRun {
  private var begun = 0
  private var finished = 0
  private var waiting: [(run: Int, continuation: CheckedContinuation<Void, Never>)] = []

  func begin() -> Int {
    begun += 1
    return begun
  }

  func isNewest(_ run: Int) -> Bool { run == begun }

  func finish(_ run: Int) {
    finished = max(finished, run)
    let ready = waiting.filter { $0.run <= finished }
    waiting.removeAll { $0.run <= finished }
    for waiter in ready { waiter.continuation.resume() }
  }

  func waitForNewer(_ run: Int) async {
    guard finished < run else { return }
    await withCheckedContinuation { waiting.append((run, $0)) }
  }
}
