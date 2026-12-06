@preconcurrency import Diffusion
import Foundation
@preconcurrency import ModelZoo

/// A VAE file queued in the import sheet (`ModelLibrary.ModelImport.vae`).
nonisolated struct VAEImport: Sendable {
  var format: VAEImporter.Format
  /// The families it fits, one per VAE architecture.
  var candidates: [VAEImporter.Candidate]
  /// The family it's imported for: the only candidate, or the one picked in the sheet.
  var chosen: VAEImporter.Candidate?
}

extension ModelLibrary {
  /// A VAE file the VAEs sheet lists.
  nonisolated struct VAE: Identifiable, Hashable, Sendable {
    enum Kind: Hashable, Sendable {
      /// Imported by Atelier, with an entry in a models folder's Atelier file.
      case imported
      /// The VAE a model specification names as its own.
      case modelsOwn
      /// Neither: a `*vae*.ckpt` in a models folder, offered where its family is unambiguous.
      case found
    }

    var file: String
    var name: String
    /// The model families it fits, readable; for a found file, each family its tensors fit.
    var family: String
    var kind: Kind
    /// The downloaded models whose specification names it as their own VAE.
    var usedBy: [String] = []
    /// The models folder it's in, nil for an imported VAE whose file is gone.
    var folder: URL?
    /// The models folder whose Atelier file has its entry.
    var registryFolder: URL?

    var id: String { file }
  }

  /// A model specification, reduced to what the VAEs sheet needs, read on the main actor.
  nonisolated struct VAEOwner: Sendable {
    var file: String
    var name: String
    var autoencoder: String
    /// Listed in an Atelier file: its model is the person's even while its file is on a drive that
    /// isn't connected.
    var isRegistered: Bool
  }

  @concurrent nonisolated static func inspectVAE(
    _ source: URL, references: [VAEImporter.Candidate], families: VAEFamilies
  ) async -> VAEImporter.Inspection {
    VAEImporter.inspect(source, references: references, families: families)
  }

  @concurrent nonisolated static func linkVAEInspection(_ standIn: URL) async -> VAEConversionMatch? {
    VAEImporter.linkInspection(standIn)
  }

  @concurrent nonisolated static func writeVAE(
    _ source: URL, format: VAEImporter.Format, candidate: VAEImporter.Candidate,
    latentStatistics: VAEImporter.LatentStatistics?, to path: String, progress: @escaping @Sendable (Float) -> Void
  ) async throws {
    try VAEImporter.write(
      source, format: format, candidate: candidate, latentStatistics: latentStatistics, to: path, progress: progress)
  }

  /// The names an imported VAE can't take: every file a model specification or list entry names,
  /// whether a models folder has it or not (a Draw Things entry whose model isn't here included),
  /// so a model never finds an import in place of its own.
  func reservedFileNames() -> Set<String> {
    var names = Set(ModelZoo.availableSpecifications.flatMap(Self.files(of:)))
    let entries = Self.registry.inputs.atelier.flatMap(\.file.models) + Self.registry.inputs.drawThingsModels.flatMap(\.entries)
    names.formUnion(ModelRegistry.decodeModels(entries).compactMap(\.self).flatMap(Self.files(of:)))
    names.formUnion(Self.registry.merged.vaes.map(\.entry.file))
    names.formUnion(Self.registry.merged.loras.map(\.entry.specification.file))
    return names
  }

  /// Imports the queued VAE file `item` (`ModelImport.vae`, with a family chosen) into `folder`
  /// (the folder imports go to, unless given) under a name of its own, and lists it in that
  /// folder's Atelier file with its name and family. A file whose entry can't be written is
  /// removed again: without one, its family would be lost. Returns the file's name.
  @discardableResult
  func importVAE(_ item: ModelImport, into folder: URL? = nil) async throws -> String {
    guard let vae = item.vae, let candidate = vae.chosen else { throw VAEImporter.ImportError.notReadable }
    let folder = folder ?? addFolder
    let reserved = reservedFileNames()
    let searched = directories + [folder]
    let file = VAEImporter.fileName(for: item.source) { name in
      reserved.contains(name) || [name, name + "-tensordata", name + ".part", name + ".part-tensordata", name + ".part.part"].contains {
        Self.folder(of: $0, in: searched) != nil
      }
    }
    importProgress(item.id)(0)
    try await Self.writeVAE(
      item.source, format: vae.format, candidate: candidate, latentStatistics: VAEImporter.latentStatistics(of: candidate.version),
      to: folder.appendingPathComponent(file).path, progress: importProgress(item.id))
    let trimmed = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
    let name = trimmed.isEmpty ? item.source.deletingPathExtension().lastPathComponent : trimmed
    do {
      let entry = try ModelRegistry.entry(vae: RegistryVAE(
        file: file, name: name, version: candidate.version, modifier: candidate.modifier == .none ? nil : candidate.modifier))
      try Self.editRegistry(in: folder) { $0.upsert(entry, .vae, origin: "imported") }
    } catch {
      for written in [file, file + "-tensordata"] {
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(written))
      }
      throw error
    }
    return file
  }

  /// Rereads the VAE files in the models folders for the VAEs sheet: imported ones (from the
  /// Atelier files), the ones models name as their own, and other `*vae*.ckpt` files, whose family
  /// comes from their tensors. Reads files off the main actor.
  func reloadVAEs() async {
    let run = vaeRuns.begin()
    let families = VAEFamilies.current()
    let references = VAEImporter.references(families: families)
    let registered = Self.registry.merged.atelierModelFiles
    let owners = ModelZoo.availableSpecifications.compactMap { specification -> VAEOwner? in
      guard VAEArchitecture.of(specification.version, modifier: specification.modifier ?? .none) != nil else { return nil }
      return VAEOwner(
        file: specification.file, name: specification.name, autoencoder: VAEChoices.modelDefault(named: specification.autoencoder),
        isRegistered: registered.contains(specification.file))
    }
    let imported = Self.registry.merged.vaes.map { ($0.entry, $0.source.atelierFolder) }
    let listed = await Self.listVAEs(
      in: directories, families: families, references: references, owners: owners, imported: imported)
    guard vaeRuns.isNewest(run) else { return await vaeRuns.waitForNewer(run) }
    vaes = listed
    vaeRuns.finish(run)
  }

  @concurrent nonisolated static func listVAEs(
    in directories: [URL], families: VAEFamilies, references: [VAEImporter.Candidate], owners: [VAEOwner],
    imported: [(RegistryVAE, URL?)]
  ) async -> [VAE] {
    let fileManager = FileManager.default
    var folderOf: [String: URL] = [:]
    for directory in directories {
      for name in (try? fileManager.contentsOfDirectory(atPath: directory.path)) ?? [] where folderOf[name] == nil {
        folderOf[name] = directory
      }
    }
    var usedBy: [String: [String]] = [:]
    for owner in owners where folderOf[owner.file] != nil || owner.isRegistered {
      usedBy[owner.autoencoder, default: []].append(owner.name)
    }
    func family(of architecture: VAEArchitecture?) -> String {
      architecture.map(families.familyName(of:)) ?? "Unknown"
    }
    var vaes: [VAE] = []
    var listed = Set<String>()
    for (entry, registryFolder) in imported where listed.insert(entry.file).inserted {
      vaes.append(VAE(
        file: entry.file, name: entry.name,
        family: family(of: families.architecture(of: entry.version, modifier: entry.modifier ?? .none)),
        kind: .imported, usedBy: usedBy[entry.file] ?? [], folder: folderOf[entry.file], registryFolder: registryFolder))
    }
    let named = Set(owners.map(\.autoencoder))
    var own: [VAE] = []
    var found: [VAE] = []
    for file in folderOf.keys.sorted() where !listed.contains(file) && !file.hasSuffix(".part") {
      if named.contains(file) {
        let architecture = families.architectureOfFile[file]
          ?? (file == VAEChoices.modelDefault(named: nil) ? families.architecture(of: .v1) : nil)
        own.append(VAE(
          file: file, name: families.name(of: file), family: family(of: architecture), kind: .modelsOwn,
          usedBy: usedBy[file] ?? [], folder: folderOf[file]))
      } else if file.hasSuffix(".ckpt"), file.localizedCaseInsensitiveContains("vae"),
                let folder = folderOf[file],
                let signature = VAESignature.cached(path: folder.appendingPathComponent(file).path),
                VAEImporter.looksLikeVAE(signature)
      {
        let fits = VAEImporter.matches(signature, references: references, families: families).map(\.family)
        found.append(VAE(
          file: file, name: families.name(of: file), family: fits.isEmpty ? "Unknown" : fits.formatted(.list(type: .or)),
          kind: .found, folder: folder))
      }
    }
    func byName(_ a: VAE, _ b: VAE) -> Bool { a.name.localizedStandardCompare(b.name) == .orderedAscending }
    return vaes.sorted(by: byName) + own.sorted(by: byName) + found.sorted(by: byName)
  }

  /// Why `vae` can't go to the Trash now, nil when it can: a downloaded or listed model names it
  /// as its own VAE (or, for a VAE models name, a models folder isn't connected, where one might),
  /// or files are being written or moved.
  func trashProblem(_ vae: VAE) -> String? {
    if let model = vae.usedBy.first {
      return vae.usedBy.count == 1
        ? "\(model) uses it as its own VAE. Delete the model to remove it."
        : "\(model) and \(vae.usedBy.count - 1) other models use it as their own VAE."
    }
    let reachable = Set(directories.map(\.standardizedFileURL.path))
    if vae.kind == .modelsOwn, Self.configuredDirectories.contains(where: { !reachable.contains($0.standardizedFileURL.path) }) {
      return "A models folder isn't connected, and a model there may use it as its own VAE. Connect it first."
    }
    if vae.folder == nil, vae.registryFolder == nil { return "Its file isn't in any models folder." }
    if isWritingModelFiles { return "Wait until the import, download or move running now finishes." }
    return nil
  }

  /// Moves `vae`'s file (and `-tensordata`) to the Trash from every models folder that has a copy,
  /// and removes its entry from every Atelier file that has one, so no entry is left pointing at
  /// another copy. An imported VAE whose file is already gone just loses its entry.
  func trashVAE(_ vae: VAE) async {
    guard trashProblem(vae) == nil else { return }
    errorMessage = nil
    let fileManager = FileManager.default
    do {
      for directory in directories {
        for name in [vae.file, vae.file + "-tensordata"] {
          let url = directory.appendingPathComponent(name)
          if fileManager.fileExists(atPath: url.path) { _ = try Self.moveToTrash(url) }
        }
      }
    } catch {
      errorMessage = "Couldn't move \(vae.name) to the Trash: \(error.localizedDescription)"
      return
    }
    let failures = Self.removeFromRegistries([vae.file], .vae, in: directories)
    if !failures.isEmpty {
      errorMessage = "Couldn't update " + failures.joined(separator: "; ")
    }
    await create.refreshModelList()
    await reloadVAEs()
  }

  /// Gives an imported VAE another name, in its entry; the file keeps its own.
  func renameVAE(_ vae: VAE, to name: String) async {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard vae.kind == .imported, let folder = vae.registryFolder, !trimmed.isEmpty, trimmed != vae.name else { return }
    errorMessage = nil
    do {
      try Self.editRegistry(in: folder) { file in
        guard file.update(vae.file, .vae, { $0["name"] = .string(trimmed) }) else {
          throw CocoaError(.fileNoSuchFile, userInfo: [NSLocalizedDescriptionKey: "\(ModelRegistry.url(in: folder).path) no longer lists it."])
        }
      }
    } catch {
      errorMessage = "Couldn't rename \(vae.name): \(error.localizedDescription)"
    }
    create.refreshVAEOffer()
    await reloadVAEs()
  }
}
