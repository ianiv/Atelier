@testable import Atelier
import Foundation
import Testing

/// What scripted checks may change (`ScratchFolders`, `Automation.requireScratch`): only folders
/// inside a temporary directory, however the path is spelled.
@Suite(.tags(.smoke)) struct ScratchFoldersTests {
  @Test func temporaryFoldersAreScratch() throws {
    let folder = try ScratchFolders.make("ScratchFoldersTests")
    defer { try? FileManager.default.removeItem(at: folder) }
    #expect(ScratchFolders.isTemporary(folder.path))
    // Not made yet: C of --model-folders-check.
    #expect(ScratchFolders.isTemporary(folder.appendingPathComponent("C/deeper").path))
    #expect(ScratchFolders.isTemporary("/tmp/atelier-check-A"))
    #expect(ScratchFolders.isTemporary("/private/tmp/atelier-check-A"))
    #expect(ScratchFolders.isTemporary(ScratchFolders.temporaryDirectory.appendingPathComponent("x").path))
  }

  @Test func otherFoldersAreNot() {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    for path in [
      // Made-up folders: reading real ones (Documents, another volume) can wait on a privacy prompt.
      home, home + "/no-such-folder-\(UUID().uuidString)/Atelier", "/Volumes/No Such Volume \(UUID().uuidString)/Models", "/",
      // The temporary directories themselves.
      NSTemporaryDirectory(), "/tmp", "/private/tmp/",
      // Spelled to look temporary.
      "/tmp/../Users/x/Atelier", NSTemporaryDirectory() + "../../x", home + "/tmp/x",
    ] {
      #expect(!ScratchFolders.isTemporary(path), "\(path)")
    }
  }

  /// A link inside a temporary folder to a real one is the real one.
  @Test func linksAreFollowed() throws {
    let folder = try ScratchFolders.make("ScratchFoldersTests")
    defer { try? FileManager.default.removeItem(at: folder) }
    let real = try ScratchFolders.make("ScratchFoldersTests-target")
    defer { try? FileManager.default.removeItem(at: real) }
    let outside = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library")
    let link = folder.appendingPathComponent("models")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
    #expect(!ScratchFolders.isTemporary(link.path))
    #expect(!ScratchFolders.isTemporary(link.appendingPathComponent("A").path))
    let inside = folder.appendingPathComponent("inside")
    try FileManager.default.createSymbolicLink(at: inside, withDestinationURL: real)
    #expect(ScratchFolders.isTemporary(inside.appendingPathComponent("A").path))
    // A link to a folder that isn't there yet would create it wherever it points.
    let dangling = folder.appendingPathComponent("dangling")
    try FileManager.default.createSymbolicLink(at: dangling, withDestinationURL: outside.appendingPathComponent("not-there-\(UUID().uuidString)"))
    #expect(!ScratchFolders.isTemporary(dangling.path))
    #expect(!ScratchFolders.isTemporary(dangling.appendingPathComponent("A").path))
  }

  /// A scripted run's presets and layouts are a temporary copy of the person's, made once.
  @MainActor @Test func scriptedCopiesAreTemporaryAndKeepTheFiles() throws {
    let source = try ScratchFolders.make("ScratchFoldersTests-source")
    defer { try? FileManager.default.removeItem(at: source) }
    try Data("{}".utf8).write(to: source.appendingPathComponent("One.json"))
    let name = "Copy \(UUID().uuidString)"
    let copy = ScratchFolders.copy(of: source, named: name)
    defer { try? FileManager.default.removeItem(at: copy) }
    #expect(ScratchFolders.isTemporary(copy.path))
    #expect(FileManager.default.fileExists(atPath: copy.appendingPathComponent("One.json").path))
    #expect(ScratchFolders.copy(of: source, named: name) == copy)
    // The unit tests run as a scripted run: the app's stores use such copies.
    #expect(ScratchFolders.isTemporary(LayoutStore.directory.path))
    #expect(ScratchFolders.isTemporary(PresetStore().directory.path))
  }
}
