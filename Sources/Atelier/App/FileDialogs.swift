import Observation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// The main window's Open and Save panels: one SwiftUI file importer, one file exporter and one
/// photo picker for the whole window, which every screen asks for a panel. Two file importers in
/// one view hierarchy compete for the same presentation.
@MainActor
@Observable
final class FileDialogs {
  struct Open {
    var types: [UTType]
    var multiple = false
    var directory: URL?
    /// The panel's default button, in place of "Open".
    var confirmation: String?
    var message: String?
    /// The chosen files, not called on cancel. Wrap their use in security-scoped access.
    var completion: @MainActor ([URL]) -> Void
  }

  struct Save {
    var file: ExportedFile
    var name: String
    /// Where it was written, or why it wasn't; not called on cancel.
    var completion: @MainActor (Result<URL, Error>) -> Void = { _ in }
    /// Called instead of `completion` when the panel is cancelled.
    var cancelled: @MainActor () -> Void = {}
  }

  /// A pick from the photo library. The picker runs outside the app, so it needs no permission
  /// to read the library.
  struct Photos {
    var multiple = false
    /// Videos rather than photos, which go to `videoCompletion`.
    var videos = false
    /// The picked photos' files as they are in the library, in the order they were picked, and how
    /// many couldn't be loaded; not called on cancel.
    var completion: @MainActor ([Data], _ failed: Int) -> Void
    /// The picked videos, each a copy of its own in the temporary exports (`CanvasDrop.Movie`), to
    /// move or remove, and how many couldn't be loaded; not called on cancel.
    var videoCompletion: @MainActor ([URL], _ failed: Int) -> Void = { _, _ in }
  }

  var photos: Photos? {
    didSet { if let photos { presentedPhotos = photos } }
  }

  var open: Open? {
    didSet { if let open { presentedOpen = open } }
  }

  var save: Save? {
    didSet { if let save { presentedSave = save } }
  }

  /// How many sheets that present these panels themselves (`fileDialogs(_:inSheet:)`) are up. The
  /// window leaves the panels to them: UIKit drops a Files panel presented under a sheet, and the
  /// request would stay set, so no later one would show either.
  fileprivate var sheets = 0

  /// The last requests, kept for the completion handlers: the panel may clear `open` and `save`
  /// before it reports.
  @ObservationIgnored fileprivate var presentedOpen: Open?
  @ObservationIgnored fileprivate var presentedSave: Save?
  @ObservationIgnored fileprivate var presentedPhotos: Photos?
}

/// A file a Save panel writes: PNG, JSON, an MP4 video, Markdown, HTML, a LUT or a zip (a skill),
/// made when the panel confirms.
nonisolated struct ExportedFile: Transferable {
  let type: UTType
  let data: @MainActor () async throws -> Data

  static var transferRepresentation: some TransferRepresentation {
    DataRepresentation(exportedContentType: .png) { try await $0.data() }
    DataRepresentation(exportedContentType: .json) { try await $0.data() }
    DataRepresentation(exportedContentType: .mpeg4Movie) { try await $0.data() }
    DataRepresentation(exportedContentType: .quickTimeMovie) { try await $0.data() }
    DataRepresentation(exportedContentType: .markdownText) { try await $0.data() }
    DataRepresentation(exportedContentType: .html) { try await $0.data() }
    DataRepresentation(exportedContentType: .cubeLUT) { try await $0.data() }
    DataRepresentation(exportedContentType: .zip) { try await $0.data() }
  }
}

nonisolated extension UTType {
  /// Markdown, as style files are written (docs/styles.md).
  static let markdownText = UTType("net.daringfireball.markdown") ?? .plainText
  /// A 3D LUT in Adobe's `.cube` text format (the Edit screen's Load .cube… and Export LUT…),
  /// which the system declares no type for. Declared as an imported type in both Info.plists
  /// (UTImportedTypeDeclarations) under the identifier DaVinci Resolve exports for it, so a
  /// Save panel, the iPad's included, names the file `.cube` (a dynamic type made from the
  /// extension carries no extension Files will use), and an app that declares it wins.
  static let cubeLUT = UTType(importedAs: "com.blackmagicdesign.cube", conformingTo: .text)

  /// What Load .cube… lets through: the declared type, whatever other installed apps call a
  /// `.cube` file (Final Cut Pro declares its own), and plain text.
  static var cubeLUTFiles: [UTType] {
    [.cubeLUT] + UTType.types(tag: "cube", tagClass: .filenameExtension, conformingTo: nil).filter { $0 != .cubeLUT } + [.plainText]
  }
}

extension View {
  /// Presents the window's Open and Save panels: on the window itself, or `inSheet` on the content
  /// of a sheet over it, which presents them for the whole window while it's up.
  func fileDialogs(_ dialogs: FileDialogs, inSheet: Bool = false) -> some View {
    modifier(FileDialogsModifier(dialogs: dialogs, inSheet: inSheet))
  }
}

private struct FileDialogsModifier: ViewModifier {
  let dialogs: FileDialogs
  let inSheet: Bool
  @State private var pickedPhotos: [PhotosPickerItem] = []
  /// This sheet is counted in the dialogs' `sheets`.
  @State private var counted = false
  @Environment(\.isPresented) private var isPresented

  private func count(_ isUp: Bool) {
    guard inSheet, isUp != counted else { return }
    counted = isUp
    dialogs.sheets += isUp ? 1 : -1
  }

  func body(content: Content) -> some View {
    let open = dialogs.open
    let presents = inSheet == (dialogs.sheets > 0)
    content
      // An inspector's content appears while it's closed too, but isn't presented then.
      .onChange(of: inSheet && isPresented, initial: true) { _, isUp in count(isUp) }
      .onDisappear { count(false) }
      .fileExporter(
        isPresented: Binding(get: { presents && dialogs.save != nil }, set: { if !$0, presents { dialogs.save = nil } }),
        item: dialogs.save?.file,
        contentTypes: dialogs.save.map { [$0.file.type] } ?? [],
        defaultFilename: dialogs.save?.name
      ) { result in
        let request = dialogs.presentedSave
        dialogs.save = nil
        request?.completion(result)
      } onCancellation: {
        let request = dialogs.presentedSave
        dialogs.save = nil
        request?.cancelled()
      }
      .fileImporter(
        isPresented: Binding(get: { presents && dialogs.open != nil }, set: { if !$0, presents { dialogs.open = nil } }),
        allowedContentTypes: open?.types ?? [],
        allowsMultipleSelection: open?.multiple ?? false
      ) { result in
        let request = dialogs.presentedOpen
        dialogs.open = nil
        guard let request, case .success(let urls) = result else { return }
        request.completion(urls)
      }
      .fileDialogDefaultDirectory(open?.directory)
      .fileDialogConfirmationLabel(open?.confirmation.map { Text($0) })
      .fileDialogMessage(open?.message.map { Text($0) })
      // `.current` keeps each photo's original file rather than a converted copy, so a PNG saved by
      // Atelier or Draw Things still carries its settings.
      .photosPicker(
        isPresented: Binding(get: { presents && dialogs.photos != nil }, set: { if !$0, presents { dialogs.photos = nil } }),
        selection: $pickedPhotos,
        maxSelectionCount: dialogs.photos?.multiple == true ? nil : 1,
        selectionBehavior: .ordered,
        matching: dialogs.photos?.videos == true ? .videos : .images,
        preferredItemEncoding: .current
      )
      .onChange(of: pickedPhotos) {
        guard !pickedPhotos.isEmpty, let request = dialogs.presentedPhotos else { return }
        let items = pickedPhotos
        pickedPhotos = []
        Task {
          if request.videos {
            var videos: [URL] = []
            for item in items {
              if let movie = try? await item.loadTransferable(type: CanvasDrop.Movie.self) { videos.append(movie.file) }
            }
            request.videoCompletion(videos, items.count - videos.count)
            return
          }
          var photos: [Data] = []
          for item in items {
            if let data = try? await item.loadTransferable(type: Data.self) { photos.append(data) }
          }
          request.completion(photos, items.count - photos.count)
        }
      }
  }
}
