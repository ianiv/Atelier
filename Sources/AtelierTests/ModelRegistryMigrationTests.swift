@testable import Atelier
import Foundation
import Testing

/// `ModelRegistryMigration`: each models folder's Draw Things lists are copied into its Atelier
/// file once, raw, without overriding Atelier's own entries, and are never written.
@Suite(.tags(.smoke))
struct ModelRegistryMigrationTests {
  private let models = #"[{"name": "M", "file": "m.ckpt", "version": "flux1", "prefix": "", "unknown_key": [1, 2]}, {"name": "Second M", "file": "m.ckpt", "version": "flux1", "prefix": ""}, {"name": "N", "file": "n.ckpt", "version": "flux1", "prefix": "", "atelier_also_versions": ["x"]}, "not an entry"]"#
  private let loras = #"[{"name": "L", "file": "l.ckpt", "version": "flux1", "prefix": "", "weight": {"value": 0.6}}]"#

  private func write(_ text: String, _ name: String, in folder: URL) throws {
    try Data(text.utf8).write(to: folder.appending(path: name))
  }

  private func text(_ url: URL) -> String? {
    (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) }
  }

  @Test func copiesEveryEntryRawAndRecordsTheLists() throws {
    try withTestFolder { folder in
      try write(models, "custom.json", in: folder)
      try write(loras, "custom_lora.json", in: folder)
      #expect(ModelRegistryMigration.migrate(folder: folder))
      let file = try #require(try ModelRegistry.read(folder: folder))
      // The first entry for a file wins, as Draw Things reads it; what isn't an entry stays out.
      #expect(file.models.compactMap(\.file) == ["m.ckpt", "n.ckpt"])
      #expect(file.models[0]["name"]?.string == "M")
      #expect(file.models[0]["unknown_key"] == .array([.number(1), .number(2)]))
      #expect(file.models[1]["atelier_also_versions"] == .array([.string("x")]))
      #expect(file.models.allSatisfy { $0[ModelRegistry.originKey] == .string("migrated") })
      #expect(file.loras.first?["weight"] == .object(["value": .number(0.6)]))
      #expect(Set(file.migrated.keys) == ["custom.json", "custom_lora.json"])
      #expect(file.migrated["custom.json"]?.size == Int64(models.utf8.count))
      #expect(file.migrated["custom.json"]?.sha256.count == 64)
      // Draw Things' lists are left byte for byte.
      #expect(text(folder.appending(path: "custom.json")) == models)
      #expect(text(folder.appending(path: "custom_lora.json")) == loras)
    }
  }

  @Test func runsOnceAndLaterChangesStayInDrawThingsList() throws {
    try withTestFolder { folder in
      try write(models, "custom.json", in: folder)
      #expect(ModelRegistryMigration.migrate(folder: folder))
      let first = try ModelRegistry.read(folder: folder)
      #expect(!ModelRegistryMigration.migrate(folder: folder))
      try write(#"[{"name": "Renamed", "file": "m.ckpt", "version": "flux1", "prefix": ""}, {"name": "O", "file": "o.ckpt", "version": "flux1", "prefix": ""}]"#, "custom.json", in: folder)
      #expect(!ModelRegistryMigration.migrate(folder: folder))
      #expect(try ModelRegistry.read(folder: folder) == first)
    }
  }

  @Test func atelierEntriesWin() throws {
    try withTestFolder { folder in
      try ModelRegistry.edit(folder: folder) {
        $0.upsert(.object(["name": .string("Mine"), "file": .string("m.ckpt"), "version": .string("flux1")]), .model, origin: "imported")
      }
      try write(models, "custom.json", in: folder)
      #expect(ModelRegistryMigration.migrate(folder: folder))
      let file = try #require(try ModelRegistry.read(folder: folder))
      #expect(file.models.compactMap(\.file) == ["m.ckpt", "n.ckpt"])
      #expect(file.models[0]["name"]?.string == "Mine")
      #expect(file.models[0][ModelRegistry.originKey] == .string("imported"))
    }
  }

  @Test func anUnreadableListIsTriedAgain() throws {
    try withTestFolder { folder in
      try write("[{ broken", "custom.json", in: folder)
      try write(#"{"not": "an array"}"#, "custom_lora.json", in: folder)
      #expect(!ModelRegistryMigration.migrate(folder: folder))
      #expect(!FileManager.default.fileExists(atPath: ModelRegistry.url(in: folder).path))
      try write(models, "custom.json", in: folder)
      #expect(ModelRegistryMigration.migrate(folder: folder))
      let file = try #require(try ModelRegistry.read(folder: folder))
      #expect(Set(file.migrated.keys) == ["custom.json"])
      try write(loras, "custom_lora.json", in: folder)
      #expect(ModelRegistryMigration.migrate(folder: folder))
      #expect(try ModelRegistry.read(folder: folder)?.loras.compactMap(\.file) == ["l.ckpt"])
    }
  }

  @Test func anUnreadableOrNewerAtelierFileIsLeftAndTriedAgain() throws {
    try withTestFolder { folder in
      try write(models, "custom.json", in: folder)
      let url = ModelRegistry.url(in: folder)
      for broken in ["{ broken", #"{"format": 2, "models": []}"#] {
        try Data(broken.utf8).write(to: url)
        #expect(!ModelRegistryMigration.migrate(folder: folder))
        #expect(text(url) == broken)
      }
      try Data(#"{"format": 1}"#.utf8).write(to: url)
      #expect(ModelRegistryMigration.migrate(folder: folder))
      #expect(try ModelRegistry.read(folder: folder)?.models.count == 2)
    }
  }

  @Test func aFolderWithoutListsGetsNoFile() throws {
    try withTestFolder { folder in
      #expect(!ModelRegistryMigration.migrate(folder: folder))
      ModelRegistryMigration.migrate(directories: [folder])
      #expect(!FileManager.default.fileExists(atPath: ModelRegistry.url(in: folder).path))
    }
  }

  @Test func temporaryFoldersMigrateInAScriptedRun() throws {
    try withTestFolder { folder in
      try write(loras, "custom_lora.json", in: folder)
      ModelRegistryMigration.migrate(directories: [folder])
      #expect(try ModelRegistry.read(folder: folder)?.loras.compactMap(\.file) == ["l.ckpt"])
    }
  }
}
