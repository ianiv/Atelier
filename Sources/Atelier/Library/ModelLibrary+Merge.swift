@preconcurrency import _MediaGenerationKit
@preconcurrency import Diffusion
import Foundation
@preconcurrency import ModelOp
@preconcurrency import ModelZoo

/// Merge LoRAs into a Model (`ModelMerge`), as the Models screen runs it: one merge at a time,
/// written to a folder the person picks (the Add To folder unless they pick another) and listed
/// there like an import.
extension ModelLibrary {
  /// One LoRA of a merge, as the sheet has it.
  struct MergeLoRA: Hashable, Sendable {
    var file: String
    var weight: Double
  }

  /// The merge running now.
  struct MergeRun: Equatable {
    /// The base model's file.
    var base: String
    var loras: [String]
    /// The merged model's file and name.
    var output: String
    var name: String
    var destination: URL
    var progress: ModelMerge.Progress?

    /// Files nothing may delete or move while it runs.
    var files: Set<String> { Set([base, output] + loras) }

    var stageText: String {
      guard let progress else { return "Waiting to merge…" }
      switch progress.stage {
      case .copying: return "Copying the model…"
      case .merging: return "Merging \(progress.done) of \(progress.total) weights…"
      case .checking: return "Checking the merged model…"
      }
    }
  }

  /// Whether `file` is the base, a LoRA or the output of the merge running now.
  func isMerging(_ file: String) -> Bool {
    merging?.files.contains(file) ?? false
  }

  /// The downloaded LoRAs that can be merged into `model`: made for its family.
  func mergeableLoRAs(for model: MediaGenerationResolvedModel) -> [LoRA] {
    let families = Self.loraFamilies(forModel: model.version, file: model.file)
    return loras.filter { $0.isDownloaded && $0.fits(families) }
  }

  /// Why Merge LoRAs… can't start for `model` now, or nil when it can. A quantized model is
  /// known as one once `readMergeBasePrecisions` has read it; the sheet's preflight checks the
  /// weights the LoRAs change again.
  func mergeUnavailableReason(_ model: MediaGenerationResolvedModel) -> String? {
    guard model.isDownloaded else { return "Download the model first." }
    guard ModelZoo.specificationForModel(model.file) != nil else { return "Atelier doesn't know this model's details." }
    if case .quantized(let format)? = mergeBasePrecisions[model.file] { return ModelMerge.quantizedReason(format) }
    guard !mergeableLoRAs(for: model).isEmpty else {
      return "There are no downloaded LoRAs for \(model.version ?? "this model")."
    }
    guard merging == nil else { return "Another merge is running." }
    guard !isWritingModelFiles else { return "Wait for the other work on the models to finish." }
    return nil
  }

  /// The merge's inputs for `loras`, with each file's path and LoHa flag; nil when one isn't in
  /// a models folder.
  func mergeInputs(_ loras: [MergeLoRA]) -> [ModelMerge.LoRAInput]? {
    var inputs = [ModelMerge.LoRAInput]()
    for lora in loras {
      guard let url = Self.files(of: lora.file, in: directories).first else { return nil }
      inputs.append(
        ModelMerge.LoRAInput(
          path: url.path, weight: lora.weight, isLoHa: LoRAZoo.specificationForModel(lora.file)?.isLoHa ?? false))
    }
    return inputs
  }

  /// Reads how each of `models` stores its weights (`ModelMerge.basePrecision`), off the main
  /// actor, one file at a time: those not read yet, and those whose file is another, or was
  /// changed, since (`MergeBaseStamp`). A file that can't be read, or is gone, is unknown.
  func readMergeBasePrecisions(_ models: [MediaGenerationResolvedModel]) async {
    for model in models where model.isDownloaded {
      guard ModelZoo.specificationForModel(model.file) != nil, let url = Self.files(of: model.file, in: directories).first,
            let stamp = MergeBaseStamp(url)
      else {
        mergeBasePrecisions[model.file] = nil
        mergeBaseStamps[model.file] = nil
        continue
      }
      guard mergeBaseStamps[model.file] != stamp || mergeBasePrecisions[model.file] == nil else { continue }
      mergeBaseStamps[model.file] = stamp
      mergeBasePrecisions[model.file] = await Self.readBasePrecision(url.path)
    }
  }

  /// A model file as `readMergeBasePrecisions` read it: where, how large and when it was changed.
  struct MergeBaseStamp: Equatable {
    var path: String
    var size: Int64
    var modified: Date

    init?(_ url: URL) {
      guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
            let size = (attributes[.size] as? NSNumber)?.int64Value, let modified = attributes[.modificationDate] as? Date
      else { return nil }
      self.path = url.path
      self.size = size
      self.modified = modified
    }
  }

  @concurrent private nonisolated static func readBasePrecision(_ path: String) async -> ModelMerge.Precision? {
    try? ModelMerge.basePrecision(path: path)
  }

  /// Reads what merging `loras` into `model` would do (`ModelMerge.preflight`), off the main actor.
  func preflightMerge(_ model: MediaGenerationResolvedModel, loras: [MergeLoRA]) async -> Result<ModelMerge.Preflight, Error> {
    guard let base = Self.files(of: model.file, in: directories).first else {
      return .failure(ModelMerge.MergeError.baseUnreadable(model.file))
    }
    guard let inputs = mergeInputs(loras) else {
      return .failure(ModelMerge.MergeError.loraUnreadable(loras.map(\.file).joined(separator: ", ")))
    }
    let version = ModelZoo.specificationForModel(model.file)?.version
    return await Self.runPreflight(base: base.path, loras: inputs, version: version)
  }

  @concurrent private nonisolated static func runPreflight(
    base: String, loras: [ModelMerge.LoRAInput], version: ModelVersion?
  ) async -> Result<ModelMerge.Preflight, Error> {
    Result { try ModelMerge.preflight(base: base, loras: loras, version: version) }
  }

  /// The file a merge of `loras` into `base` would write: `ModelMerge.fileStem` with
  /// `ModelMerge.fileSuffix`, numbered when any models folder has the file, or a list or the
  /// engine names it. The model's name doesn't change it.
  func mergeFileName(base: String, loras: [String]) -> String {
    let reserved = reservedFileNames()
    return ModelMerge.fileName(stem: ModelMerge.fileStem(base: base, loras: loras)) { file in
      reserved.contains(file) || !Self.files(of: file, in: directories).isEmpty
    }
  }

  /// Whether a merge from `model` into `folder` can clone the base: same volume, which can clone.
  func mergeCanClone(_ model: MediaGenerationResolvedModel, into folder: URL) -> Bool {
    guard let base = Self.files(of: model.file, in: directories).first else { return false }
    let keys: Set<URLResourceKey> = [.volumeIdentifierKey, .volumeSupportsFileCloningKey]
    guard let from = try? base.resourceValues(forKeys: keys), let to = try? folder.resourceValues(forKeys: keys),
          let fromVolume = from.volumeIdentifier as? NSObject, let toVolume = to.volumeIdentifier as? NSObject
    else { return false }
    return fromVolume.isEqual(toVolume) && to.volumeSupportsFileCloning == true
  }

  /// Free space on `folder`'s volume.
  nonisolated static func freeBytes(in folder: URL) -> Int64? {
    let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
    return values?.volumeAvailableCapacityForImportantUsage ?? values?.volumeAvailableCapacity.map(Int64.init)
  }

  /// Removes what merges stopped by a quit or a crash left in the models folders.
  func removeStaleMergePartials() async {
    let folders = directories
    let removed = await Task.detached { ModelMerge.removeStalePartials(in: folders) }.value
    if !removed.isEmpty { Log.library.info("Removed unfinished merges: \(removed.joined(separator: ", "), privacy: .public)") }
  }

  /// Starts the merge, written to `folder` and listed there as `name`. `preflight` is what the
  /// sheet read for these LoRAs; the space is checked again here. Errors go to `mergeError`.
  func startMerge(
    _ model: MediaGenerationResolvedModel, loras: [MergeLoRA], name: String, folder: URL, preflight: ModelMerge.Preflight
  ) {
    mergeError = nil
    lastMergedFile = nil
    if let reason = mergeUnavailableReason(model)
      ?? (preflight.isFullPrecision ? nil : ModelMerge.quantizedReason(preflight.precision.title))
    {
      mergeError = reason
      return
    }
    guard var specification = ModelZoo.specificationForModel(model.file),
          let base = Self.files(of: model.file, in: directories).first,
          let inputs = mergeInputs(loras)
    else {
      mergeError = "The merge can't start right now."
      return
    }
    let name = name.trimmingCharacters(in: .whitespaces)
    let output = mergeFileName(base: model.file, loras: loras.map(\.file))
    let needed = preflight.neededBytes(cloning: mergeCanClone(model, into: folder))
    if let free = Self.freeBytes(in: folder), free < needed {
      mergeError = ModelMerge.MergeError.notEnoughSpace(needed: needed, free: free).localizedDescription
      return
    }
    let loraEntries = loras.map { lora in self.loras.first { $0.file == lora.file } }
    let record = ModelMerge.Record(
      base: model.file, baseName: model.name,
      loras: zip(loras, zip(loraEntries, preflight.reports)).map { lora, entry in
        ModelMerge.Record.LoRA(
          file: lora.file, name: entry.0?.name ?? lora.file, weight: lora.weight, kind: entry.1.kind,
          trigger: entry.0.map(\.prefix).flatMap { $0.isEmpty ? nil : $0 })
      })
    do {
      specification = try ModelMerge.specification(
        base: specification, file: output, name: name,
        loras: zip(loras, loraEntries).map { lora, entry in
          (entry?.name ?? lora.file, LoRAZoo.specificationForModel(lora.file), lora.weight)
        },
        note: ModelMerge.note(record))
    } catch {
      mergeError = error.localizedDescription
      return
    }
    let version = specification.version.rawValue
    let destination = folder.appendingPathComponent(output).path
    merging = MergeRun(base: model.file, loras: loras.map(\.file), output: output, name: name, destination: folder)
    let progress: @Sendable (ModelMerge.Progress) -> Void = { [weak self] value in
      Task { @MainActor [weak self] in
        guard let self, self.merging?.output == output else { return }
        self.merging?.progress = value
      }
    }
    mergeTask = Task {
      // Keeps a picked folder open while it's written (iPad).
      let access = FolderBookmarks.open(folder.path)
      defer { _ = access }
      await removeStaleMergePartials()
      let failure = await Self.runMerge(
        base: base.path, loras: inputs, preflight: preflight, version: version, to: destination, engine: create.engine,
        progress: progress)
      if let failure {
        if failure != .cancelled {
          Log.library.error("Merge into \(output, privacy: .public) failed: \(String(describing: failure), privacy: .public)")
          let message = "Couldn't merge \(name). \(failure.localizedDescription)"
          mergeError = message
          if !mergeSheetIsOpen { errorMessage = message }
        }
      } else {
        do {
          try registerMerged(specification, record: record, in: folder)
          lastMergedFile = output
        } catch {
          // Unlisted, the file would only take space: nothing shows it or offers to delete it.
          MOSSImporter.removeStore(destination)
          let message = "Couldn't list the merged model \(name), so it was removed: \(error.localizedDescription)"
          mergeError = message
          if !mergeSheetIsOpen { errorMessage = message }
        }
      }
      await afterChange()
      merging = nil
      mergeTask = nil
    }
  }

  func cancelMerge() {
    mergeTask?.cancel()
  }

  @concurrent private nonisolated static func runMerge(
    base: String, loras: [ModelMerge.LoRAInput], preflight: ModelMerge.Preflight, version: String,
    to output: String, engine: GenerationEngine, progress: @escaping @Sendable (ModelMerge.Progress) -> Void
  ) async -> ModelMerge.MergeError? {
    do {
      try await engine.mergingModel { shouldContinue in
        guard let version = ModelVersion(rawValue: version) else { throw ModelMerge.MergeError.baseUnreadable(base) }
        // Reported at most every quarter second: a merge of thousands of small weights would
        // otherwise queue a main-actor hop for each.
        var last = Date.distantPast
        try ModelMerge.merge(
          base: base, loras: loras, preflight: preflight, version: version, to: output,
          progress: { value in
            let now = Date()
            guard now.timeIntervalSince(last) > 0.25 || value.done == value.total else { return }
            last = now
            progress(value)
          },
          isCancelled: { !shouldContinue() })
      }
      return nil
    } catch let error as ModelMerge.MergeError {
      return error
    } catch is CancellationError {
      return .cancelled
    } catch {
      return .writeFailed("", error.localizedDescription)
    }
  }

  /// Lists a merged model, or a copy of one, in `folder` with its recipe.
  func registerMerged(_ specification: ModelZoo.Specification, record: ModelMerge.Record, in folder: URL) throws {
    var entry = try ModelRegistry.entry(specification)
    if case .object(var fields) = entry {
      fields[ModelMerge.Record.key] = try record.json()
      entry = .object(fields)
    }
    try Self.editRegistry(in: folder) { $0.upsert(entry, .model, origin: "imported") }
  }

  /// The recipe of a merged model or a copy of one, from its entry in a models folder's Atelier file.
  func mergeRecord(of file: String) -> ModelMerge.Record? {
    Self.registry.merged.models.first { $0.specification.file == file && $0.source.isAtelier }
      .flatMap { ModelMerge.Record(entry: $0.raw) }
  }
}
