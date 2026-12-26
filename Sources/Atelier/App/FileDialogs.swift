import Observation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// The main window's Open and Save panels: one SwiftUI file importer, one file exporter and one
/// photo picker for the whole window, which every screen asks for a panel. Two file importers in
/// one view hierarchy compete for the same presentation. On iPad each window has its own
/// (`ContentView`), so a panel opens in the window that asked for it.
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
    didSet {
      guard let photos else { return }
      presentedPhotos = photos
      place(\.photos, again: oldValue != nil)
    }
  }

  var open: Open? {
    didSet {
      guard let open else { return }
      presentedOpen = open
      place(\.open, again: oldValue != nil)
    }
  }

  var save: Save? {
    didSet {
      guard let save else { return }
      presentedSave = save
      #if os(iOS)
        oldValue?.cancelled()
      #endif
      place(\.save, again: oldValue != nil)
    }
  }

  /// The sheets over the window that present these panels themselves (`fileDialogs(_:inSheet:)`),
  /// the topmost last, until they're off the screen. UIKit drops a Files panel that the window
  /// presents under one.
  @ObservationIgnored private var sheets: [UUID] = []
  /// The sheet that presents the panel asked for, nil for the window. Settled when it's asked for,
  /// so a sheet that opens meanwhile doesn't take a panel off the screen.
  fileprivate private(set) var presenter: UUID?
  /// No panel is presented while this is set: UIKit drops one presented under a sheet that's on its
  /// way out, and tells no one.
  fileprivate private(set) var isHeld = false
  @ObservationIgnored private var hold: Task<Void, Never>?
  @ObservationIgnored private var holdEnds = ContinuousClock.now

  /// Chooses what presents a new request, which takes the place of any still waiting. On the Mac
  /// it's always the window, at once.
  private func place(_ kind: PartialKeyPath<FileDialogs>, again: Bool) {
    #if os(iOS)
      drop(except: kind)
      presenter = sheets.last
      // Long enough for a sheet whose screen is left in the same update to go first. In place of a
      // request still waiting, long enough for its panel to go, or SwiftUI sees no change and
      // presents nothing.
      holdPanels(until: max(holdEnds, .now + .seconds(again ? 0.7 : 0.05)))
    #endif
  }

  /// Forgets what's asked for, except `kept`.
  private func drop(except kept: PartialKeyPath<FileDialogs>) {
    if kept != \FileDialogs.open { open = nil }
    if kept != \FileDialogs.photos { photos = nil }
    if kept != \FileDialogs.save, let save {
      self.save = nil
      save.cancelled()
    }
  }

  private func holdPanels(until end: ContinuousClock.Instant) {
    isHeld = true
    holdEnds = end
    hold?.cancel()
    hold = Task {
      try? await Task.sleep(until: end)
      if !Task.isCancelled { isHeld = false }
    }
  }

  fileprivate func sheetOpened(_ id: UUID) {
    if !sheets.contains(id) { sheets.append(id) }
  }

  /// `id` is gone, or going with its screen. A panel it was asked for, or had up, goes to what's
  /// under it.
  fileprivate func sheetClosed(_ id: UUID) {
    sheets.removeAll { $0 == id }
    if presenter == id { presenter = sheets.last }
    holdPanels(until: .now + .seconds(0.6))
  }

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
  @State private var id = UUID()

  func body(content: Content) -> some View {
    let open = dialogs.open
    let presents = !dialogs.isHeld && dialogs.presenter == (inSheet ? id : nil)
    content
      .onAppear { if inSheet { dialogs.sheetOpened(id) } }
      .onDisappear { if inSheet { dialogs.sheetClosed(id) } }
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

/// Create's Open and Add panels, for the canvas and the moodboard.
extension FileDialogs {
  /// Open Image… and Add Images… from a view: in its own window on iPad.
  func requestImages(into target: CreateModel.ImageImportTarget, for create: CreateModel) {
    #if os(macOS)
      create.imageImport = target
    #else
      openImages(into: target, for: create)
    #endif
  }

  /// Open from Photos… and Add from Photos…, likewise.
  func requestPhotos(into target: CreateModel.ImageImportTarget, for create: CreateModel) {
    #if os(macOS)
      create.photosImport = target
    #else
      openPhotos(into: target, for: create)
    #endif
  }

  /// Open Video…, likewise.
  func requestVideo(for create: CreateModel) {
    #if os(macOS)
      create.videoOpen = true
    #else
      openVideo(for: create)
    #endif
  }

  /// Open Video from Photos…, likewise.
  func requestVideoFromPhotos(for create: CreateModel) {
    #if os(macOS)
      create.videoPhotosOpen = true
    #else
      openVideoFromPhotos(for: create)
    #endif
  }

  func openImages(into target: CreateModel.ImageImportTarget, for create: CreateModel) {
    open = Open(types: [.image], multiple: target == .moodboard) { urls in
      create.importImages(urls, into: target)
    }
  }

  func openPhotos(into target: CreateModel.ImageImportTarget, for create: CreateModel) {
    photos = Photos(multiple: target == .moodboard) { photos, failed in
      create.importPhotos(photos, failed: failed, into: target)
    }
  }

  /// The video joins the project.
  func openVideo(for create: CreateModel) {
    open = Open(types: [.movie]) { urls in create.importVideos(urls) }
  }

  func openVideoFromPhotos(for create: CreateModel) {
    photos = Photos(videos: true) { _, _ in } videoCompletion: { videos, failed in
      if let video = videos.first { create.importVideo(video, name: "Video from Photos", moving: true) }
      if failed > 0 { create.errorMessage = "Couldn't load the video." }
    }
  }
}
