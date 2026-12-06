@testable import Atelier
import Foundation
import Testing

/// `DrawThingsLists`: Draw Things' lists are read only when they change, kept as snapshots so a
/// list that can't be read still lists what it last did, and diffed by entry file.
@Suite(.tags(.smoke))
struct DrawThingsListsTests {
  private func entry(_ file: String, name: String? = nil) -> String {
    #"{"name": "\#(name ?? file)", "file": "\#(file)", "version": "flux1", "prefix": "", "upcast_attention": false, "default_scale": 16}"#
  }

  /// Writes `entries` as a list and gives it a date of its own, so two writes in a row never
  /// share a stamp.
  private func write(_ entries: [String], to url: URL, at seconds: TimeInterval) throws {
    try Data("[\(entries.joined(separator: ", "))]".utf8).write(to: url)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: seconds)], ofItemAtPath: url.path)
  }

  private func files(_ entries: [JSONValue]?) -> [String]? {
    entries?.compactMap(\.file)
  }

  private func withStore(_ body: (DrawThingsLists.Store, URL) throws -> Void) throws {
    try withTestFolder { root in
      let folder = root.appending(path: "Models")
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      try body(DrawThingsLists.Store(folder: root.appending(path: "Snapshots")), folder)
    }
  }

  @Test func diffsByFile() throws {
    func values(_ entries: [String]) throws -> [JSONValue] {
      try entries.map { try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
    }
    let diff = try DrawThingsLists.Diff(
      from: values([entry("a"), entry("b"), entry("c")]), to: values([entry("a"), entry("b", name: "B2"), entry("d"), entry("d", name: "later")]))
    #expect(diff == DrawThingsLists.Diff(added: 1, changed: 1, removed: 1))
  }

  @Test func readsOnceAndKeepsASnapshot() throws {
    try withStore { store, folder in
      let url = folder.appending(path: "custom.json")
      try write([entry("a"), entry("b")], to: url, at: 1000)
      let first = store.load(url, mode: .activation)
      #expect(files(first.entries) == ["a", "b"])
      #expect(first.diff.added == 2)
      #expect(FileManager.default.fileExists(atPath: store.folder.appending(path: DrawThingsLists.Store.fileName(url.standardizedFileURL.path)).path))
      // An unchanged stamp isn't read again: a list that can't be read now still gives its copy.
      try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
      defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path) }
      let again = store.load(url, mode: .activation)
      #expect(files(again.entries) == ["a", "b"])
      #expect(again.diff.isEmpty)
      #expect(!store.hasFailures)
      // A new store finds the snapshot on disk.
      let reopened = DrawThingsLists.Store(folder: store.folder)
      #expect(files(reopened.load(url, mode: .poll).entries) == ["a", "b"])
    }
  }

  @Test func aChangedListIsDiffed() throws {
    try withStore { store, folder in
      let url = folder.appending(path: "custom_lora.json")
      try write([entry("a"), entry("b")], to: url, at: 1000)
      _ = store.load(url, mode: .poll)
      try write([entry("a", name: "Renamed"), entry("c")], to: url, at: 2000)
      // b's file is gone: its entry goes with it.
      let changed = store.load(url, mode: .poll) { $0 != "b" }
      #expect(files(changed.entries) == ["a", "c"])
      #expect(changed.diff == DrawThingsLists.Diff(added: 1, changed: 1, removed: 1))
    }
  }

  @Test func anEntryRemovedFromTheListStaysWhileItsFileIsHere() throws {
    try withStore { store, folder in
      let url = folder.appending(path: "custom.json")
      try write([entry("a"), entry("b", name: "Bee")], to: url, at: 1000)
      _ = store.load(url, mode: .poll)
      try write([entry("a", name: "Renamed")], to: url, at: 2000)
      let removed = store.load(url, mode: .poll)
      #expect(files(removed.entries) == ["a", "b"])
      #expect(removed.entries?.last?["name"]?.string == "Bee")
      #expect(removed.diff == DrawThingsLists.Diff(added: 0, changed: 1, removed: 0))
      // Kept across a new store, and still without a read while the list is unchanged.
      let reopened = DrawThingsLists.Store(folder: store.folder)
      #expect(files(reopened.load(url, mode: .activation).entries) == ["a", "b"])
      // Back in Draw Things' list, its entry is the list's again.
      try write([entry("a"), entry("b", name: "Bee 2")], to: url, at: 3000)
      #expect(reopened.load(url, mode: .poll).entries?.last?["name"]?.string == "Bee 2")
      try write([entry("a")], to: url, at: 4000)
      _ = reopened.load(url, mode: .poll)
      // Its file goes: the entry goes for good, with no read of the unchanged list.
      let gone = reopened.load(url, mode: .poll) { $0 != "b" }
      #expect(files(gone.entries) == ["a"])
      #expect(gone.diff.removed == 1)
      #expect(files(reopened.load(url, mode: .poll).entries) == ["a"])
    }
  }

  @Test func anUnreadableListKeepsItsCopyAndIsRetriedOnlyWhenAllowed() throws {
    try withStore { store, folder in
      let url = folder.appending(path: "custom.json")
      try write([entry("a")], to: url, at: 1000)
      _ = store.load(url, mode: .activation)
      try write([entry("a"), entry("b")], to: url, at: 2000)
      try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
      defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path) }
      let failed = store.load(url, mode: .poll)
      #expect(files(failed.entries) == ["a"])
      #expect(failed.diff.isEmpty)
      #expect(store.hasFailures)
      let status = store.status(for: [url.standardizedFileURL.path])
      #expect(status.failures.first?.copyRead != nil)
      #expect(status.text?.hasPrefix("Couldn't read \(url.standardizedFileURL.path)") == true)
      // Readable again at the same stamp: the 5 s check doesn't try it again, activation does.
      try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
      #expect(files(store.load(url, mode: .poll).entries) == ["a"])
      let retried = store.load(url, mode: .activation)
      #expect(files(retried.entries) == ["a", "b"])
      #expect(retried.diff.added == 1)
      #expect(!store.hasFailures)
    }
  }

  @Test func aBrokenListKeepsItsCopy() throws {
    try withStore { store, folder in
      let url = folder.appending(path: "custom.json")
      try write([entry("a")], to: url, at: 1000)
      _ = store.load(url, mode: .poll)
      try Data("[{ half written".utf8).write(to: url)
      #expect(files(store.load(url, mode: .poll).entries) == ["a"])
      #expect(store.hasFailures)
      try Data(#"{"not": "a list"}"#.utf8).write(to: url)
      #expect(files(store.load(url, mode: .force).entries) == ["a"])
    }
  }

  @Test func aRemovedListRemovesItsEntriesButAMissingFolderDoesnt() throws {
    try withStore { store, folder in
      let url = folder.appending(path: "custom.json")
      try write([entry("a"), entry("b")], to: url, at: 1000)
      _ = store.load(url, mode: .poll)
      // The folder is gone (a drive unplugged): the copy stays, and that's no failure.
      let moved = folder.deletingLastPathComponent().appending(path: "Elsewhere")
      try FileManager.default.moveItem(at: folder, to: moved)
      #expect(files(store.load(url, mode: .activation).entries) == ["a", "b"])
      #expect(!store.hasFailures)
      try FileManager.default.moveItem(at: moved, to: folder)
      // The folder lists fine without the list: Draw Things removed it. Entries whose file is
      // here stay; the rest go, and with none left so does the snapshot.
      try FileManager.default.removeItem(at: url)
      let removed = store.load(url, mode: .activation) { $0 == "a" }
      #expect(files(removed.entries) == ["a"])
      #expect(removed.diff.removed == 1)
      #expect(!store.differs(url))
      let gone = store.load(url, mode: .activation) { _ in false }
      #expect(gone.entries == nil)
      #expect(gone.diff.removed == 1)
      #expect(store.snapshot(for: url.standardizedFileURL.path) == nil)
      #expect(store.load(url, mode: .activation).diff.isEmpty)
    }
  }

  @Test func aKeptEntryIsPurgedOnlyWhenEveryFolderWasSeen() throws {
    try withStore { store, folder in
      let url = folder.appending(path: "custom.json")
      try write([entry("a"), entry("b")], to: url, at: 1000)
      _ = store.load(url, mode: .poll)
      try write([entry("a")], to: url, at: 2000)
      _ = store.load(url, mode: .poll)
      // A models folder was unplugged or couldn't be listed: b's file not being seen proves nothing.
      let unsure = store.load(url, mode: .poll, isPresent: { $0 == "a" }, knowsAbsence: false)
      #expect(files(unsure.entries) == ["a", "b"])
      #expect(unsure.diff.isEmpty)
      try write([entry("a", name: "A2")], to: url, at: 3000)
      #expect(files(store.load(url, mode: .poll, isPresent: { $0 == "a" }, knowsAbsence: false).entries) == ["a", "b"])
      // Every folder seen, and b's file isn't there: it goes.
      let sure = store.load(url, mode: .poll, isPresent: { $0 == "a" }, knowsAbsence: true)
      #expect(files(sure.entries) == ["a"])
      #expect(sure.diff.removed == 1)
    }
  }

  @Test func aReadThatCantReachEveryConfiguredFolderDoesntKnowAFileIsGone() throws {
    try withTestFolder { root in
      let models = root.appending(path: "Models"), unplugged = root.appending(path: "Unplugged")
      try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
      let store = DrawThingsLists.Store(folder: root.appending(path: "Snapshots"))
      let list = models.appending(path: "custom.json")
      try write([entry("a"), entry("b")], to: list, at: 1000)
      _ = ModelRegistry.read(directories: [models], mode: .poll, store: store, configured: [models, unplugged])
      try write([entry("a")], to: list, at: 2000)
      // Neither file is in Models, and Unplugged can't be reached: b stays.
      let unsure = ModelRegistry.read(directories: [models], mode: .poll, store: store, configured: [models, unplugged])
      #expect(files(unsure.drawThingsModels.first?.entries) == ["a", "b"])
      let sure = ModelRegistry.read(directories: [models], mode: .poll, store: store, configured: [models])
      #expect(files(sure.drawThingsModels.first?.entries) == ["a"])
    }
  }

  @Test func forceReadsAnUnchangedList() throws {
    try withStore { store, folder in
      let url = folder.appending(path: "custom.json")
      try write([entry("a")], to: url, at: 1000)
      _ = store.load(url, mode: .poll)
      try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
      defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path) }
      #expect(files(store.load(url, mode: .force).entries) == ["a"])
      #expect(store.hasFailures)
    }
  }

  @Test func pruneKeepsOnlyListsStillInUse() throws {
    try withStore { store, folder in
      let kept = folder.appending(path: "custom.json"), dropped = folder.appending(path: "custom_lora.json")
      try write([entry("a")], to: kept, at: 1000)
      try write([entry("l")], to: dropped, at: 1000)
      _ = store.load(kept, mode: .poll)
      _ = store.load(dropped, mode: .poll)
      store.prune(keeping: [kept.standardizedFileURL.path])
      let names = try FileManager.default.contentsOfDirectory(atPath: store.folder.path)
      #expect(names == [DrawThingsLists.Store.fileName(kept.standardizedFileURL.path)])
    }
  }

  @Test func statusText() {
    var status = DrawThingsLists.Status()
    #expect(status.text == nil)
    status.synced = Date()
    #expect(status.text?.hasPrefix("Up to date") == true)
    status.diff = DrawThingsLists.Diff(added: 3, changed: 0, removed: 2)
    #expect(status.text?.hasSuffix(": 3 added, 2 removed.") == true)
  }

  @Test func statusTextSaysWhenMacOSRefusesDrawThingsFolder() {
    var status = DrawThingsLists.Status(failures: [
      DrawThingsLists.Failure(path: "/a/custom.json", since: Date(), copyRead: Date()),
      DrawThingsLists.Failure(path: "/b/custom.json", since: Date(), copyRead: nil, blocked: true),
    ])
    #expect(status.text?.hasPrefix("macOS hasn't allowed Atelier to read Draw Things' folder, so it can't show Draw Things' list yet.") == true)
    #expect(status.text?.hasSuffix("choose Draw Things' Documents folder to allow it.") == true)
    status.failures.removeLast()
    #expect(status.text?.hasPrefix("Couldn't read /a/custom.json") == true)
  }

  @Test func passesThatChangeNothingKeepTheLastSync() {
    let store = DrawThingsLists.Store(folder: URL(filePath: "/nonexistent"))
    store.finishPass(DrawThingsLists.Diff(), mode: .poll)
    #expect(store.status(for: []).synced == nil)
    store.finishPass(DrawThingsLists.Diff(added: 1, changed: 0, removed: 0), mode: .poll)
    #expect(store.status(for: []).diff.added == 1)
    store.finishPass(DrawThingsLists.Diff(), mode: .force)
    #expect(store.status(for: []).diff.isEmpty)
    #expect(store.status(for: []).synced != nil)
  }

  @Test func sourcesAreAddedOnceInOrder() {
    let saved = DrawThingsLists.sources.map(\.path)
    defer { RunDefaults.set(saved, forKey: DrawThingsLists.sourcesKey) }
    RunDefaults.set([String](), forKey: DrawThingsLists.sourcesKey)
    let a = URL(filePath: "/tmp/atelier-tests-a"), b = URL(filePath: "/tmp/atelier-tests-b")
    #expect(DrawThingsLists.addSources([a, b, a]))
    #expect(!DrawThingsLists.addSources([URL(filePath: "/tmp/atelier-tests-b/")]))
    #expect(DrawThingsLists.sources.map(\.path) == [a.path, b.path])
  }

  @Test func sourcesComeAfterTheModelsFoldersListsAndAreReadOnce() throws {
    try withTestFolder { root in
      let models = root.appending(path: "Models"), source = root.appending(path: "Draw Things")
      for folder in [models, source] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      }
      try Data().write(to: models.appending(path: "a"))
      try write([entry("a", name: "Folder's")], to: models.appending(path: "custom.json"), at: 1000)
      try write([entry("a", name: "Source's"), entry("b")], to: source.appending(path: "custom.json"), at: 1000)
      try write([entry("l")], to: source.appending(path: "custom_lora.json"), at: 1000)
      let store = DrawThingsLists.Store(folder: root.appending(path: "Snapshots"))
      let inputs = ModelRegistry.read(directories: [models], sources: [source, models], mode: .activation, store: store)
      #expect(inputs.drawThingsModels.map(\.url.standardizedFileURL) == [models, source].map { $0.appending(path: "custom.json").standardizedFileURL })
      #expect(inputs.drawThingsLoRAs.count == 1)
      #expect(inputs.drawThingsStatus.synced != nil)
      #expect(inputs.drawThingsStatus.diff.added == 4)
      // The models folder's own list wins, and only a file that's here is listed.
      let merged = inputs.merged()
      #expect(merged.models.map(\.specification.name) == ["Folder's"])
      // A source's lists count for the 5 s check; its folder doesn't.
      #expect(inputs.stamps.lists.contains { $0.path == source.appending(path: "custom.json").path })
      #expect(!inputs.stamps.folders.contains { $0.path == source.path })
    }
  }
}
