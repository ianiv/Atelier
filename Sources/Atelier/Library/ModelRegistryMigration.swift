import CryptoKit
import Foundation

/// Copies a models folder's Draw Things lists (custom.json, custom_lora.json) into its Atelier
/// file (`ModelRegistry`), once per list: every entry whose file the Atelier file doesn't list
/// yet, raw, marked `atelier_origin: "migrated"`. The copies win from then on, so a later rename
/// or removal in Draw Things' list doesn't reach them; entries Draw Things adds later are still
/// listed from its list, which stays a source Atelier reads but never writes.
///
/// A list that's missing, can't be read or isn't a JSON array records nothing, so it's tried
/// again on the next read; so is a folder whose Atelier file can't be read or was written by a
/// newer Atelier. A list's stamp (`RegistryFile.migrated`) is recorded in the same write as its
/// entries, and its presence alone says the list was copied.
nonisolated enum ModelRegistryMigration {
  /// Migrates each of `directories` that may be written: any folder in a normal run, only
  /// temporary ones in a scripted run, which starts from the person's saved folders
  /// (`ScratchFolders`). A read the 5 s check started leaves Draw Things' container alone
  /// (`DrawThingsLists.Mode.poll`).
  static func migrate(directories: [URL], mode: DrawThingsLists.Mode = .activation) {
    for folder in directories where !Automation.isRequested || ScratchFolders.isTemporary(folder.path) {
      if mode == .poll, DrawThingsLists.isInContainer(folder) { continue }
      migrate(folder: folder)
    }
  }

  /// Migrates `folder`'s lists that its Atelier file has no stamp for. Returns whether it wrote.
  @discardableResult
  static func migrate(folder: URL) -> Bool {
    let current: RegistryFile?
    do {
      current = try ModelRegistry.read(folder: folder)
    } catch {
      return false
    }
    if let current, current.format > RegistryFile.currentFormat { return false }
    let names = [(ModelRegistry.drawThingsListNames.models, ModelRegistry.Kind.model), (ModelRegistry.drawThingsListNames.loras, .lora)]
    let pending = names.filter { current?.migrated[$0.0] == nil }.compactMap { name, kind in
      read(folder.appendingPathComponent(name)).map { (name: name, kind: kind, entries: $0.entries, stamp: $0.stamp) }
    }
    guard !pending.isEmpty else { return false }
    do {
      try ModelRegistry.edit(folder: folder) { file in
        for list in pending where file.migrated[list.name] == nil {
          for entry in list.entries {
            guard let name = entry.file, entry.object != nil, !file.lists(name, list.kind) else { continue }
            file.upsert(entry, list.kind, origin: "migrated")
          }
          file.migrated[list.name] = list.stamp
        }
      }
      Log.library.info("Copied Draw Things' lists in \(folder.path, privacy: .public) into Atelier's model list")
      return true
    } catch {
      Log.library.error("Couldn't copy Draw Things' lists in \(folder.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
      return false
    }
  }

  /// A Draw Things list's entries and stamp, nil when it's missing, unreadable or not an array.
  static func read(_ url: URL) -> (entries: [JSONValue], stamp: RegistryFile.MigrationStamp)? {
    guard let data = try? Data(contentsOf: url), let entries = ModelRegistry.parseDrawThingsList(data) else { return nil }
    let modified = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? nil
    let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    return (entries, RegistryFile.MigrationStamp(size: Int64(data.count), modified: modified?.timeIntervalSince1970 ?? 0, sha256: digest))
  }
}
