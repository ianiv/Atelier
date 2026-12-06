@testable import Atelier
@preconcurrency import Diffusion
import Foundation
@preconcurrency import ModelZoo
import Testing

/// `ModelRegistry`: Atelier's own `atelier-models.json` per models folder. Entries pass through
/// as written, a file that can't be read is never written over, and the merge with Draw Things'
/// lists puts Atelier's entries first and lists a Draw Things entry only while its file is here.
@Suite(.tags(.smoke))
struct ModelRegistryTests {
  private func value(_ json: String) throws -> JSONValue {
    try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
  }

  private func write(_ text: String, to folder: URL) throws {
    try Data(text.utf8).write(to: ModelRegistry.url(in: folder))
  }

  private func model(_ file: String, version: String = "flux1", extra: String = "") -> String {
    #"{"name": "\#(file)", "file": "\#(file)", "version": "\#(version)", "prefix": "", "upcast_attention": false, "default_scale": 16\#(extra)}"#
  }

  private func lora(_ file: String, version: String = "flux1", extra: String = "") -> String {
    #"{"name": "\#(file)", "file": "\#(file)", "version": "\#(version)", "prefix": ""\#(extra)}"#
  }

  // MARK: - The file

  @Test func unknownKeysAndValuesSurviveARoundTrip() throws {
    let text = """
    {"format": 1, "future": {"a": [1, true, null, 1.5, "x"]},
     "models": [\(model("m.ckpt", extra: #", "field_this_engine_does_not_know": 7"#)), "not an entry", 42],
     "loras": [\(lora("l.ckpt", extra: #", "atelier_also_versions": ["minimax_h3_image"]"#))]}
    """
    let file = try ModelRegistry.parse(Data(text.utf8))
    #expect(file.models.count == 3)
    #expect(file.models[0]["field_this_engine_does_not_know"] == .number(7))
    #expect(file.other["future"] == (try value(#"{"a": [1, true, null, 1.5, "x"]}"#)))
    let again = try ModelRegistry.parse(ModelRegistry.encode(file))
    #expect(again == file)
  }

  @Test func whatIsUnreadable() {
    for text in ["", "not json", "[]", #"{"models": {}}"#, #"{"loras": "x"}"#, #"{"format": "1"}"#] {
      #expect(throws: ModelRegistry.RegistryError.self, "\(text)") { try ModelRegistry.parse(Data(text.utf8)) }
    }
    // An empty object is an empty list.
    #expect((try? ModelRegistry.parse(Data("{}".utf8))) == RegistryFile())
  }

  @Test func aMissingFileIsMadeOnTheFirstChangeOnly() throws {
    try withTestFolder { folder in
      try ModelRegistry.edit(folder: folder) { _ in }
      #expect(!FileManager.default.fileExists(atPath: ModelRegistry.url(in: folder).path))
      try ModelRegistry.edit(folder: folder) { $0.upsert(try value(model("m.ckpt")), .model) }
      #expect(try ModelRegistry.read(folder: folder)?.models.compactMap(\.file) == ["m.ckpt"])
    }
  }

  @Test func anUnreadableOrNewerFileIsNeverWritten() throws {
    try withTestFolder { folder in
      let url = ModelRegistry.url(in: folder)
      for text in ["{ broken", #"{"models": 3}"#, #"{"format": 2, "models": []}"#] {
        try write(text, to: folder)
        #expect(throws: ModelRegistry.RegistryError.self) {
          try ModelRegistry.edit(folder: folder) { $0.upsert(try value(model("m.ckpt")), .model) }
        }
        #expect(String(decoding: try Data(contentsOf: url), as: UTF8.self) == text)
      }
      // A newer file is still read for what it lists.
      #expect(try ModelRegistry.read(folder: folder)?.format == 2)
    }
  }

  @Test func onlyAMissingFileCountsAsNone() throws {
    #expect(ModelRegistry.isNoSuchFile(CocoaError(.fileReadNoSuchFile)))
    #expect(ModelRegistry.isNoSuchFile(NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT))))
    #expect(!ModelRegistry.isNoSuchFile(CocoaError(.fileReadNoPermission)))
    #expect(!ModelRegistry.isNoSuchFile(NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))))
    try withTestFolder { root in
      // A folder that can be listed but not searched can't say whether the file is there.
      let folder = root.appending(path: "Locked")
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      try write(#"{"models": [\#(model("a.ckpt"))]}"#, to: folder)
      try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: folder.path)
      defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
      #expect(throws: ModelRegistry.RegistryError.self) { try ModelRegistry.read(folder: folder) }
      #expect(throws: ModelRegistry.RegistryError.self) {
        try ModelRegistry.edit(folder: folder) { $0.upsert(try value(model("b.ckpt")), .model) }
      }
      try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
      #expect(try ModelRegistry.read(folder: folder)?.models.compactMap(\.file) == ["a.ckpt"])
    }
  }

  @Test func aWriteAppliedInPlaceDoesntReadAsAChange() throws {
    try withTestFolder { folder in
      let inputs = ModelRegistry.read(directories: [folder])
      let file = try ModelRegistry.edit(folder: folder) { $0.upsert(try value(model("m.ckpt")), .model) }
      #expect(ModelRegistry.stamps(in: [folder]) != inputs.stamps)
      #expect(ModelRegistry.stamps(in: [folder]) == inputs.replacing(folder, with: file).stamps)
    }
  }

  /// The model lists, catalog and LoRAs are reread through `NewestRun`: a superseded reread
  /// returns only once a newer one has finished.
  @MainActor @Test func anOlderRunWaitsForTheNewestToFinish() async {
    let runs = NewestRun()
    let first = runs.begin()
    let second = runs.begin()
    #expect(!runs.isNewest(first))
    #expect(runs.isNewest(second))
    var resumed = false
    let waiter = Task { @MainActor in
      await runs.waitForNewer(first)
      resumed = true
    }
    for _ in 0..<5 {
      await Task.yield()
    }
    #expect(!resumed)
    runs.finish(second)
    await waiter.value
    #expect(resumed)
    // Finished already: no wait.
    await runs.waitForNewer(second)
  }

  @Test func aChangeThatThrowsWritesNothing() throws {
    try withTestFolder { folder in
      try write(#"{"models": [\#(model("a.ckpt"))]}"#, to: folder)
      struct Stop: Error {}
      #expect(throws: Stop.self) {
        try ModelRegistry.edit(folder: folder) { file in
          file.remove(files: ["a.ckpt"], .model)
          throw Stop()
        }
      }
      #expect(try ModelRegistry.read(folder: folder)?.models.compactMap(\.file) == ["a.ckpt"])
    }
  }

  // MARK: - Entries

  @Test func upsertReplacesByFileAndKeepsAtelierKeys() throws {
    var file = RegistryFile()
    file.upsert(try value(lora("a.ckpt", extra: #", "atelier_also_versions": ["x"], "atelier_note": "kept""#)), .lora)
    file.upsert(try value(lora("b.ckpt")), .lora, origin: "imported")
    // Replaced in place, keeping Atelier's keys; the engine's fields are the new entry's.
    file.upsert(try value(#"{"name": "Renamed", "file": "a.ckpt", "version": "flux1", "prefix": "word"}"#), .lora)
    #expect(file.loras.compactMap(\.file) == ["a.ckpt", "b.ckpt"])
    #expect(file.loras[0]["name"] == .string("Renamed"))
    #expect(file.loras[0]["atelier_note"] == .string("kept"))
    #expect(file.loras[0][LoRAVersions.key] == .array([.string("x")]))
    #expect(file.loras[1][ModelRegistry.originKey] == .string("imported"))
    // Versions given replace the key; none removes it.
    file.upsert(try value(lora("a.ckpt")), .lora, alsoVersions: [])
    #expect(file.loras[0][LoRAVersions.key] == nil)
    #expect(file.loras[0]["atelier_note"] == .string("kept"))
    // A model and a LoRA with one file name are separate lists.
    file.upsert(try value(model("a.ckpt")), .model)
    #expect(file.models.count == 1 && file.loras.count == 2)
  }

  @Test func removeKeepsTheRestAsWritten() throws {
    var file = try ModelRegistry.parse(Data(#"{"models": [\#(model("a.ckpt")), "stray", \#(model("b.ckpt"))]}"#.utf8))
    let removed = file.remove(files: ["a.ckpt"], .model)
    #expect(removed)
    #expect(file.models == [.string("stray"), try value(model("b.ckpt"))])
    let none = file.remove(files: ["gone.ckpt"], .model)
    #expect(!none)
  }

  @Test func updateChangesOneEntryInPlace() throws {
    var file = RegistryFile()
    file.upsert(try value(lora("a.ckpt", extra: #", "weight": {"value": 0.8, "lower_bound": -1, "upper_bound": 2}"#)), .lora)
    let updated = file.update("a.ckpt", .lora) { $0["prefix"] = .string("word") }
    #expect(updated)
    #expect(file.loras[0]["prefix"] == .string("word"))
    #expect(file.loras[0]["weight"] == (try value(#"{"value": 0.8, "lower_bound": -1, "upper_bound": 2}"#)))
    let missing = file.update("b.ckpt", .lora) { _ in }
    #expect(!missing)
  }

  @Test func movingAnEntryWritesTheDestinationFirst() throws {
    try withTestFolder { root in
      let a = root.appending(path: "A"), b = root.appending(path: "B")
      for folder in [a, b] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
      try write(#"{"models": [\#(model("m.ckpt", extra: #", "unknown": 1"#)), \#(model("n.ckpt"))]}"#, to: a)
      #expect(try ModelRegistry.moveEntry(file: "m.ckpt", .model, from: a, to: b))
      #expect(try ModelRegistry.read(folder: a)?.models.compactMap(\.file) == ["n.ckpt"])
      #expect(try ModelRegistry.read(folder: b)?.models.first?["unknown"] == .number(1))
      // Nothing to move.
      #expect(try !ModelRegistry.moveEntry(file: "m.ckpt", .model, from: a, to: b))
      // An unreadable destination stops it before the source changes.
      try write("{ broken", to: b)
      #expect(throws: ModelRegistry.RegistryError.self) { try ModelRegistry.moveEntry(file: "n.ckpt", .model, from: a, to: b) }
      #expect(try ModelRegistry.read(folder: a)?.models.compactMap(\.file) == ["n.ckpt"])
    }
  }

  @Test func entriesDecodeLeniently() throws {
    let entries = try [
      lora("both.ckpt", version: "minimax_h3", extra: #", "atelier_also_versions": ["minimax_h3_image"]"#),
      lora("broken.ckpt", version: "minimax_h3", extra: #", "atelier_also_versions": "minimax_h3_image""#),
      lora("future.ckpt", version: "a_version_from_the_future"),
      #""stray""#,
    ].map(value)
    let decoded = ModelRegistry.decodeLoRAs(entries)
    #expect(decoded.map { $0?.specification.file } == ["both.ckpt", "broken.ckpt", nil, nil])
    #expect(decoded.map { $0?.also } == [[ModelVersion.minimaxH3Image.rawValue], [], nil, nil])
    #expect(ModelRegistry.decodeModels([try value(model("m.ckpt")), .number(3)]).map { $0?.version } == [.flux1, nil])
  }

  // MARK: - Merging

  @Test func atelierEntriesWinAndDrawThingsEntriesNeedTheirFile() throws {
    let a = URL(fileURLWithPath: "/A"), b = URL(fileURLWithPath: "/B")
    var fileA = RegistryFile(), fileB = RegistryFile()
    fileA.upsert(try value(#"{"name": "Mine", "file": "shared.ckpt", "version": "flux1", "prefix": "", "upcast_attention": false, "default_scale": 16}"#), .model)
    fileA.upsert(try value(lora("missing_mine.ckpt")), .lora)
    fileB.upsert(try value(#"{"name": "Second", "file": "shared.ckpt", "version": "flux1", "prefix": "", "upcast_attention": false, "default_scale": 16}"#), .model)
    fileB.upsert(try value(model("only_b.ckpt")), .model)
    let dtModels = ModelRegistry.DrawThingsList(url: URL(fileURLWithPath: "/DT/custom.json"), entries: try [
      #"{"name": "Theirs", "file": "shared.ckpt", "version": "flux1", "prefix": "", "upcast_attention": false, "default_scale": 16}"#,
      model("dt_here.ckpt"), model("dt_gone.ckpt"), lora("bad"),
    ].map(value))
    let dtLoRAs = ModelRegistry.DrawThingsList(url: URL(fileURLWithPath: "/DT/custom_lora.json"), entries: try [
      lora("dt_lora_here.ckpt"), lora("dt_lora_gone.ckpt"), lora("missing_mine.ckpt", extra: #", "prefix": "theirs""#),
    ].map(value))
    let present: Set = ["shared.ckpt", "only_b.ckpt", "dt_here.ckpt", "dt_lora_here.ckpt"]
    let merged = ModelRegistry.merge(
      atelier: [(a, fileA), (b, fileB)], drawThingsModels: [dtModels], drawThingsLoRAs: [dtLoRAs], isPresent: present.contains)
    #expect(merged.models.map(\.specification.file) == ["shared.ckpt", "only_b.ckpt", "dt_here.ckpt"])
    #expect(merged.models[0].specification.name == "Mine")
    #expect(merged.models[0].source == .atelier(a))
    #expect(merged.models[2].source == .drawThings(dtModels.url))
    #expect(merged.customFiles == ["shared.ckpt", "only_b.ckpt", "dt_here.ckpt"])
    #expect(merged.atelierModelFiles == ["shared.ckpt", "only_b.ckpt"])
    // Atelier's LoRA without its file is listed; Draw Things' only with its file.
    #expect(merged.loras.map(\.entry.specification.file) == ["missing_mine.ckpt", "dt_lora_here.ckpt", "dt_lora_gone.ckpt"])
    #expect(merged.loras.map(\.isListed) == [true, true, false])
    #expect(merged.loras[0].source == .atelier(a))
    #expect(merged.undecodable == 1)
  }

  @Test func vaesAreAListOfTheirOwn() throws {
    let folder = URL(fileURLWithPath: "/A")
    var file = RegistryFile()
    // A file without VAEs is written without the key, as an older Atelier wrote it.
    let plain = try JSONDecoder().decode(JSONValue.self, from: ModelRegistry.encode(file))
    #expect(plain["vaes"] == nil)
    let entry = try ModelRegistry.entry(vae: RegistryVAE(file: "ostris_h3_image_vae_f16.ckpt", name: "Ostris", version: .minimaxH3Image))
    file.upsert(entry, .vae, origin: "imported")
    file.upsert(try value(#"{"file": "future_vae_f16.ckpt", "name": "Future", "version": "a_version_from_the_future"}"#), .vae)
    // A model with the same file name is another list.
    file.upsert(try value(model("ostris_h3_image_vae_f16.ckpt")), .model)
    #expect(file.vaes.count == 2 && file.models.count == 1 && file.loras.isEmpty)
    #expect(file.vaes[0][ModelRegistry.originKey] == .string("imported"))
    #expect(file.vaes[0]["version"] == .string("minimax_h3_image"))
    #expect(file.vaes[0]["modifier"] == nil)
    let again = try ModelRegistry.parse(ModelRegistry.encode(file))
    #expect(again == file)
    #expect(throws: ModelRegistry.RegistryError.self) { try ModelRegistry.parse(Data(#"{"vaes": {}}"#.utf8)) }

    let merged = ModelRegistry.merge(atelier: [(folder, file), (URL(fileURLWithPath: "/B"), file)], drawThingsModels: [], drawThingsLoRAs: [], isPresent: { _ in false })
    #expect(merged.vaes.map(\.entry.file) == ["ostris_h3_image_vae_f16.ckpt"])
    #expect(merged.vaes.first?.entry.name == "Ostris")
    #expect(merged.vaes.first?.source == .atelier(folder))
    // The future version is kept in the file but not listed.
    #expect(merged.undecodable == 2)
    #expect(ModelRegistry.namedFiles(file).contains("future_vae_f16.ckpt"))
    let removed = file.remove(files: ["ostris_h3_image_vae_f16.ckpt"], .vae)
    #expect(removed)
    #expect(file.vaes.compactMap(\.file) == ["future_vae_f16.ckpt"] && file.models.count == 1)
  }

  @Test func entriesNamingAPathAreNotListed() throws {
    let file = try ModelRegistry.parse(Data("""
    {"models": [\(model("../../Documents/m.ckpt")), \(model("ok.ckpt")), \(model("c.ckpt", extra: #", "autoencoder": "../v.ckpt""#)),
                \(model("s.ckpt", extra: #", "stage_models": ["fine.ckpt", "/etc/x.ckpt"]"#))],
     "loras": [\(lora("sub/l.ckpt")), \(lora("ok_lora.ckpt"))],
     "vaes": [{"file": "../x.ckpt", "name": "X", "version": "flux1"}, {"file": "..", "name": "Y", "version": "flux1"},
              {"file": "fine-vae_f16.ckpt", "name": "Fine", "version": "flux1"}]}
    """.utf8))
    // An empty companion name names nothing, in Atelier's files and Draw Things' lists alike.
    let empty = #", "autoencoder": "", "stage_models": [""]"#
    let withEmpty = try ModelRegistry.parse(Data(#"{"models": [\#(model("e.ckpt", extra: empty))]}"#.utf8))
    let dtModels = ModelRegistry.DrawThingsList(url: URL(fileURLWithPath: "/DT/custom.json"), entries: try [
      model("dt_e.ckpt", extra: empty), model("dt_path.ckpt", extra: #", "text_encoder": "../t.ckpt""#),
    ].map(value))
    let merged = ModelRegistry.merge(
      atelier: [(URL(fileURLWithPath: "/A"), file), (URL(fileURLWithPath: "/B"), withEmpty)], drawThingsModels: [dtModels],
      drawThingsLoRAs: [], isPresent: { _ in true })
    #expect(merged.models.map(\.specification.file) == ["ok.ckpt", "e.ckpt", "dt_e.ckpt"])
    #expect(!ModelLibrary.files(of: merged.models[1].specification).contains(""))
    #expect(merged.loras.map(\.entry.specification.file) == ["ok_lora.ckpt"])
    #expect(merged.vaes.map(\.entry.file) == ["fine-vae_f16.ckpt"])
    #expect(merged.namingAPath == 7 && merged.undecodable == 0)
  }

  // MARK: - Reading

  @Test func readingFindsEveryListAndSkipsAnUnreadableFile() throws {
    try withTestFolder { root in
      let a = root.appending(path: "A"), b = root.appending(path: "B")
      for folder in [a, b] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
      try write(#"{"models": [\#(model("a.ckpt"))]}"#, to: a)
      try Data("[\(model("dt.ckpt")), 3]".utf8).write(to: a.appending(path: "custom.json"))
      try Data("not json".utf8).write(to: a.appending(path: "custom_lora.json"))
      try write("{ broken", to: b)
      try Data("[\(lora("l.ckpt"))]".utf8).write(to: b.appending(path: "custom_lora.json"))
      touch(b.appending(path: "dt.ckpt"))
      let inputs = ModelRegistry.read(directories: [a, b])
      #expect(inputs.atelier.map(\.folder) == [a])
      #expect(inputs.unreadable == [b])
      #expect(inputs.drawThingsModels.map(\.entries.count) == [2])
      #expect(inputs.drawThingsLoRAs.map(\.url) == [b.appending(path: "custom_lora.json")])
      #expect(inputs.present.contains("dt.ckpt"))
      let merged = inputs.merged()
      #expect(merged.models.map(\.specification.file) == ["a.ckpt", "dt.ckpt"])
      // A file written into B takes its place in folder order.
      var file = RegistryFile()
      file.upsert(try value(model("b.ckpt")), .model)
      let replaced = inputs.replacing(b, with: file)
      #expect(replaced.atelier.map(\.folder) == [a, b] && replaced.unreadable.isEmpty)
      // Counted once per file, from every list.
      #expect(ModelLibrary.registeredCount(in: a) == 2)
      #expect(ModelLibrary.registeredFiles(in: a).isSuperset(of: ["a.ckpt", "dt.ckpt"]))
    }
  }

  @Test func stampsFollowEveryList() throws {
    try withTestFolder { folder in
      let before = ModelRegistry.stamps(in: [folder])
      #expect(before.lists.count == 3 && before.folders.count == 1)
      try write("{}", to: folder)
      #expect(ModelRegistry.stamps(in: [folder]).lists != before.lists)
    }
  }
}
