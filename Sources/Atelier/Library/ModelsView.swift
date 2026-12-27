@preconcurrency import _MediaGenerationKit
@preconcurrency import ModelZoo
import SwiftUI
import UniformTypeIdentifiers

struct ModelsView: View {
  enum Filter: String, CaseIterable, Identifiable {
    case downloaded = "Downloaded"
    case available = "Available"
    case all = "All"
    var id: String { rawValue }
  }

  @Environment(ModelLibrary.self) private var library
  #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
  #endif
  @Environment(FileDialogs.self) private var fileDialogs
  @State private var search = ""
  @AppStorage("modelsFilter", store: RunDefaults.store) private var filter = Filter.downloaded
  @State private var pendingTrash: ModelLibrary.TrashBatch?
  @State private var pendingMove: ModelLibrary.MoveBatch?
  /// Counts the rows picked on iPad outside Select mode, the selected one again included.
  @State private var picks = 0
  #if os(iOS)
    /// Select mode, for picking several rows by touch (a pointer's ⌘- and ⇧-click work anyway).
    @State private var editMode = EditMode.inactive
    /// The selection when Select mode began: the inspector follows it rather than each tap, so
    /// in a narrow window it doesn't open over the list until Done.
    @State private var selectionBeforeSelecting: Set<String> = []
    /// Whether the table has room for the Size and Folder columns beside a readable Name.
    @State private var showsSizeAndFolder = true
  #endif
  /// Lives on the library, so it's still there after visiting another screen.
  private var selection: Set<String> {
    get { library.modelScreen.selection }
    nonmutating set { library.modelScreen.selection = newValue }
  }
  @State private var dropTargeted = false
  @State private var showingH3ImageInstall = false
  @State private var showingVAEs = false
  @State private var linkRequest: LinkSheetRequest?
  @State private var mergeRequest: ModelMergeRequest?

  private var filtered: [MediaGenerationResolvedModel] {
    let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
    // A refiner-only file downloads, and goes, with its model (`ModelDefaults.hiddenFromModelPicker`).
    return library.catalog.filter { model in
      guard !ModelDefaults.hiddenFromModelPicker.contains(model.file) else { return false }
      let downloading = library.downloads[model.file] != nil
      let shown =
        switch filter {
        case .downloaded: model.isDownloaded || downloading
        case .available: !model.isDownloaded
        case .all: true
        }
      return shown
        && (query.isEmpty || model.name.localizedCaseInsensitiveContains(query)
          || model.file.localizedCaseInsensitiveContains(query)
          || (model.version ?? "").localizedCaseInsensitiveContains(query))
    }
  }

  /// The selected rows the list shows, in its order; actions never reach a hidden one.
  private var visibleSelection: [String] {
    ModelLibrary.visibleSelection(selection, visible: tableRows.map(\.id))
  }

  /// The selected models the list shows (not the MiniMax H3 Image row).
  private var selectedModels: [MediaGenerationResolvedModel] {
    models(visibleSelection)
  }

  private func models(_ files: some Sequence<String>) -> [MediaGenerationResolvedModel] {
    let files = Set(files)
    return library.catalog.filter { files.contains($0.file) }
  }

  /// The one selected model, when exactly one row is selected.
  private var selected: MediaGenerationResolvedModel? {
    let visible = visibleSelection
    guard visible.count == 1 else { return nil }
    return library.catalog.first { $0.file == visible[0] }
  }

  private var tableSelection: Binding<Set<String>> {
    #if os(iOS)
      Binding(
        get: { selection },
        set: {
          selection = $0
          if !editMode.isEditing { picks += 1 }
        })
    #else
      Bindable(library).modelScreen.selection
    #endif
  }

  /// What the inspector follows: on iPad in Select mode, the selection as it was.
  private var inspectorSelection: Set<String> {
    #if os(iOS)
      editMode.isEditing ? selectionBeforeSelecting : selection
    #else
      selection
    #endif
  }

  /// Atelier's MiniMax H3 Image install (converted on this device, 8-bit SH by default) has a row of its
  /// own, shown like a model that isn't downloaded: under Available and All, under Downloaded while
  /// it installs, and by the filter. It stays until an 8-bit SH copy is installed, beside the
  /// community catalog's ready-made H3 Image downloads, which don't count: they aren't 8-bit SH.
  private var showsH3ImageRow: Bool {
    let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
    let shown =
      switch filter {
      case .downloaded: library.h3ImageInstall.isRunning
      case .available, .all: true
      }
    return !library.installedH3ImageFormats.contains(.rowwise8BitHadamard) && shown
      && (query.isEmpty || ModelRow.h3ImageName.localizedCaseInsensitiveContains(query))
  }

  /// The filtered catalog, with the MiniMax H3 Image row in its place by name.
  private var rows: [ModelRow] {
    var rows = filtered.map(ModelRow.model)
    if showsH3ImageRow {
      let index = rows.firstIndex {
        $0.name.localizedCaseInsensitiveCompare(ModelRow.h3ImageName) == .orderedDescending
      } ?? rows.endIndex
      rows.insert(.h3Image, at: index)
    }
    return rows
  }

  /// `rows` with the values each column sorts by, in the order the column headers ask for.
  private var tableRows: [ModelTableRow] {
    let rows = rows.map { row in
      ModelTableRow(
        row: row,
        name: row.name,
        family: row.model.map { $0.version ?? "" } ?? ModelLibrary.h3ImageFamily,
        size: row.model.flatMap { library.sizes[$0.file] } ?? 0,
        folder: row.model.flatMap { library.folders[$0.file] }.map(library.folderName) ?? "",
        status: status(rank: row))
    }
    let sortOrder = library.modelSortOrder
    return sortOrder.isEmpty ? rows : rows.sorted(using: sortOrder)
  }

  /// Orders the status column: downloading, downloaded, then the rest.
  private func status(rank row: ModelRow) -> Int {
    guard let model = row.model else { return 2 }
    if library.downloads[model.file] != nil { return 0 }
    return model.isDownloaded ? 1 : 2
  }

  /// The list, in Select mode on iPad while that's on.
  private var selectableTable: some View {
    #if os(iOS)
      table.environment(\.editMode, $editMode)
        .onGeometryChange(for: Bool.self) { $0.size.width >= 670 } action: { showsSizeAndFolder = $0 }
    #else
      table
    #endif
  }

  var body: some View {
    selectableTable
      .overlay {
        if dropTargeted {
          RoundedRectangle(cornerRadius: 8)
            .strokeBorder(Color.accentColor, lineWidth: 3)
            .padding(4)
        }
      }
      .dropDestination(for: URL.self) { urls, _ in
        // A link dropped from a browser opens the link sheet; files go to the import sheet.
        if let link = urls.first(where: { !$0.isFileURL }) {
          linkRequest = LinkSheetRequest(kind: .model, link: link.absoluteString)
        } else {
          library.prepareModelImport(urls)
        }
        return true
      } isTargeted: { dropTargeted = $0 }
      .toolbar {
        ToolbarItem {
          Picker("Show", selection: $filter) {
            ForEach(Filter.allCases) { Text($0.rawValue).tag($0) }
          }
          .pickerStyle(.segmented)
          .toolbarNaturalWidth()
        }
        .segmentedToolbarItem()
        #if os(iOS)
          ToolbarSpacer(.fixed)
        #endif
        ToolbarItem {
          Button("Refresh", systemImage: "arrow.clockwise") {
            Task { await library.refresh(rereadingModelLists: true, fetchingCatalog: true) }
          }
          .disabled(library.isLoadingCatalog)
          .help("Reload the model catalog, the models folders and the model lists, Atelier's and Draw Things'")
        }
        ToolbarItem {
          Menu {
            Button("Choose Files…", systemImage: "folder") { chooseFiles() }
            Button("From Hugging Face Link…", systemImage: "link") { linkRequest = LinkSheetRequest(kind: .model) }
            Divider()
            Button("VAEs…", systemImage: "square.stack.3d.down.right") { showingVAEs = true }
          } label: {
            Label("Import…", systemImage: "plus")
          }
          .help("Import model checkpoints and VAEs from files (or drop them here) or a Hugging Face link, or see the VAEs")
        }
        #if os(iOS)
          ToolbarItem {
            Button(editMode.isEditing ? "Done" : "Select") {
              if !editMode.isEditing { selectionBeforeSelecting = selection }
              editMode = editMode.isEditing ? .inactive : .active
            }
            .help("Select several models to move or delete together")
          }
        #endif
        HelpToolbarItem(section: .models)
      }
      .searchable(text: $search, placement: .toolbar, prompt: "Filter models")
      .safeAreaBar(edge: .bottom, spacing: 0) { footer }
      .detailInspector(
        selection: inspectorSelection, picks: picks, isEmpty: visibleSelection.isEmpty, clearSelection: { selection = [] }
      ) {
        Group {
          let visible = visibleSelection
          if visible == [ModelRow.h3ImageID] {
            H3ImageDetail { showingH3ImageInstall = true }
          } else if let selected {
            ModelDetail(
              model: selected, delete: { pendingTrash = library.planTrash([selected]) },
              move: { pendingMove = library.planMoves([selected], to: $0) },
              installH3Image: { showingH3ImageInstall = true },
              mergeLoRAs: { mergeRequest = ModelMergeRequest(base: selected.file) })
          } else if visible.count > 1 {
            LibrarySelectionSummary(
              models: selectedModels, includesH3Image: visible.contains(ModelRow.h3ImageID),
              trash: { pendingTrash = library.planTrash(selectedModels) },
              move: { pendingMove = library.planMoves(selectedModels, to: $0) })
          } else {
            ContentUnavailableView(
              "No selection", systemImage: "shippingbox",
              description: Text("Select a model to see its details."))
          }
        }
        .inspectorColumnWidth(min: 280, ideal: 320, max: 460)
      }
      .sheet(
        isPresented: Binding(
          get: { !library.importingModels.isEmpty && linkRequest == nil },
          set: { if !$0 { library.cancelModelImports() } })
      ) {
        ModelImportSheet()
      }
      .sheet(item: $linkRequest) { HuggingFaceImportSheet(request: $0) }
      // A link download that finishes while a link sheet is open hands over to the import sheet,
      // on this screen or the other kind's, so the link sheet closes either way.
      .onChange(of: library.linkHandOffCount) { linkRequest = nil }
      .sheet(isPresented: $showingH3ImageInstall) {
        H3ImageInstallSheet()
      }
      .sheet(isPresented: $showingVAEs) {
        VAEsSheet()
      }
      .sheet(item: $mergeRequest) { ModelMergeSheet(base: $0.base) }
      .task(id: library.catalog.filter(\.isDownloaded).map(\.file)) {
        await library.readMergeBasePrecisions(library.catalog)
      }
      .debugPresents("vaes", $showingVAEs)
      .debugPresents("h3ImageInstall", $showingH3ImageInstall)
      .debugPresents(
        "modelLink",
        Binding(get: { linkRequest != nil }, set: { if $0 { linkRequest = LinkSheetRequest(kind: .model) } }))
      .debugPresents(
        "mergeLoRAs",
        Binding(
          get: { mergeRequest != nil },
          set: { if $0 { mergeRequest = library.catalog.first(where: \.isDownloaded).map { ModelMergeRequest(base: $0.file) } } }))
      #if DEBUG
        // Download checks: -AtelierDownload FILE starts that model's download once the catalog
        // is in, and logs its progress and any error.
        .task {
          guard let file = UserDefaults.standard.string(forKey: "AtelierDownload") else { return }
          await waitUntil { [library] in !library.catalog.isEmpty }
          guard let model = library.catalog.first(where: { $0.file == file }) else {
            return NSLog("AtelierDownload: %@ isn't in the catalog", file)
          }
          library.download(model)
          while library.downloads[file] != nil {
            if let progress = library.downloads[file] {
              NSLog("AtelierDownload: %@ %lld of %lld", progress.file, progress.bytesWritten, progress.totalBytes)
            }
            try? await Task.sleep(for: .seconds(2))
          }
          NSLog("AtelierDownload: finished, error: %@", library.errorMessage ?? "none")
        }
      #endif
        .debugPresents("modelImport", .constant(false)) {
          library.prepareModelImport([URL(fileURLWithPath: "/tmp/Example Checkpoint.safetensors")])
        }
        .trashConfirmation($pendingTrash) { _ in
          // A trashed model can drop out of the list (or the catalog); with nothing selected
          // left, show the first one.
          let visible = tableRows.map(\.id)
          selection.formIntersection(visible)
          if selection.isEmpty, let first = visible.first { selection = [first] }
        }
        .moveConfirmation($pendingMove)
        .libraryErrorAlert()
        .deleteCommand {
          if library.selectionKinds(selectedModels).canTrash { pendingTrash = library.planTrash(selectedModels) }
        }
        // ⌘A, then a search or filter that hides rows, mustn't leave hidden rows selected.
        .onChange(of: tableRows.map(\.id)) { _, visible in
          if !library.catalog.isEmpty { selection.formIntersection(visible) }
        }
        .task {
          if library.catalog.isEmpty { await library.refresh() }
        }
        .onChange(of: library.create.availableModelsDirectories) {
          Task { await library.refresh() }
        }
  }

  @ViewBuilder
  private var table: some View {
    if library.catalog.isEmpty {
      if library.isLoadingCatalog {
        ProgressView("Loading catalog…")
      } else {
        ContentUnavailableView(
          "No models", systemImage: "shippingbox",
          description: Text("The model catalog couldn't be loaded."))
      }
    } else if rows.isEmpty, !search.isEmpty {
      ContentUnavailableView.search(text: search)
    } else {
      Table(tableRows, selection: tableSelection, sortOrder: Bindable(library).modelSortOrder) {
        TableColumn("Name", value: \.name) { item in
          let row = item.row
          HStack(spacing: 6) {
            Text(row.name).lineLimit(1)
            if case .model(let model) = row, library.isCustom(model) {
              Text("Imported").font(.caption).foregroundStyle(.secondary)
            }
            #if os(iOS)
              // A compact-width table shows only this column, so it carries the status too.
              if horizontalSizeClass == .compact {
                Spacer()
                status(row)
              }
            #endif
          }
          .help(row.model?.file ?? "")
        }
        #if os(iOS)
        .width(min: 200, ideal: 260)
        #endif
        TableColumn("Family", value: \.family) { item in
          Text(item.family)
            .foregroundStyle(.secondary)
        }
        .width(min: Self.minFamilyWidth, ideal: 140)
        #if os(iOS)
          if showsSizeAndFolder { sizeAndFolder }
        #else
          sizeAndFolder
        #endif
        TableColumn("", value: \.status) { item in
          status(item.row)
        }
        .width(min: minStatusWidth, ideal: 150)
      }
      .contextMenu(forSelectionType: String.self) { files in
        if files.count > 1 {
          multipleMenu(files)
        } else if files.first == ModelRow.h3ImageID {
          Button("Install…") { showingH3ImageInstall = true }
            .disabled(library.h3ImageInstall.isRunning)
        } else if let file = files.first, let model = library.catalog.first(where: { $0.file == file }) {
          if model.isDownloaded {
            // Always there for a model with a hidden refiner, enabled while that file is missing.
            if !ModelLibrary.hiddenCompanions(of: model.file).isEmpty {
              Button("Download Missing File") { library.download(model) }
                .disabled(library.missingHiddenRefiner(of: model) == nil || library.downloads[model.file] != nil)
            }
            Button(Finder.revealTitle) { library.reveal(model.file) }
            MoveToFolderMenu(library: library, file: model.file, folder: library.folders[model.file], enabled: library.canMove(model)) {
              pendingMove = library.planMoves([model], to: $0)
            }
            Button("Merge LoRAs…") { mergeRequest = ModelMergeRequest(base: model.file) }
              .disabled(library.mergeUnavailableReason(model) != nil)
            Divider()
            Button("Move to Trash", role: .destructive) { pendingTrash = library.planTrash([model]) }
              .disabled(!library.canDelete(model))
          } else if library.downloads[model.file] != nil {
            Button("Cancel Download") { library.cancelDownload(model.file) }
          } else if library.isCustom(model) {
            Button("Remove from Library", role: .destructive) { pendingTrash = library.planTrash([model]) }
          } else {
            Button("Download") { library.download(model) }
          }
        }
      }
    }
  }

  /// On iPad, the narrow table's minimums add up to the room beside the detail panel in a mini's
  /// portrait window; any wider and its rows run off both sides.
  #if os(macOS)
    private static let minFamilyWidth: CGFloat = 90
    private let minStatusWidth: CGFloat = 130
  #else
    private static let minFamilyWidth: CGFloat = 70
    private var minStatusWidth: CGFloat { showsSizeAndFolder ? 130 : 100 }
  #endif

  /// Both are in the detail panel too, so an iPad table too narrow for them leaves them out.
  @TableColumnBuilder<ModelTableRow, KeyPathComparator<ModelTableRow>>
  private var sizeAndFolder: some TableColumnContent<ModelTableRow, KeyPathComparator<ModelTableRow>> {
    TableColumn("Size", value: \.size) { item in
      Text(item.size > 0 ? Self.bytes(item.size) : "")
        .monospacedDigit().foregroundStyle(.secondary)
    }
    .width(min: 60, ideal: 80)
    TableColumn("Folder", value: \.folder) { item in
      Text(item.folder)
        .foregroundStyle(.secondary)
    }
    .width(min: 70, ideal: 110)
  }

  /// The context menu for several rows: the same commands whatever they are, always there, each
  /// enabled when it fits one of them and acting on those it fits.
  @ViewBuilder
  private func multipleMenu(_ files: Set<String>) -> some View {
    let models = models(ModelLibrary.visibleSelection(files, visible: tableRows.map(\.id)))
    let kinds = library.selectionKinds(models)
    Button("Download") {
      for model in models where !model.isDownloaded && !library.isCustom(model) && library.downloads[model.file] == nil {
        library.download(model)
      }
    }
    .disabled(!kinds.canDownload)
    Button("Cancel Download") {
      for model in models where library.downloads[model.file] != nil { library.cancelDownload(model.file) }
    }
    .disabled(!kinds.canCancelDownload)
    Button("Download Missing File") {
      for model in models where library.missingHiddenRefiner(of: model) != nil && library.downloads[model.file] == nil {
        library.download(model)
      }
    }
    .disabled(!kinds.canDownloadMissing)
    Button(Finder.revealTitle) { library.reveal(models.filter(\.isDownloaded).map(\.file)) }
      .disabled(!LibrarySelectionSummary.canReveal(models.filter(\.isDownloaded).map { library.folders[$0.file] }))
    MoveToFolderMenu(
      library: library, files: models.filter(\.isDownloaded).map(\.file),
      folders: models.filter(\.isDownloaded).map { library.folders[$0.file] }, enabled: kinds.canMove
    ) {
      pendingMove = library.planMoves(models, to: $0)
    }
    // The MiniMax H3 Image install is a guided sheet, for that row alone, and a merge starts from
    // one model.
    Button("Merge LoRAs…") {}.disabled(true)
    Button("Install…") {}.disabled(true)
    Divider()
    Button("Move to Trash", role: .destructive) { pendingTrash = library.planTrash(models) }
      .disabled(!kinds.canTrash)
  }

  @ViewBuilder
  private func status(_ row: ModelRow) -> some View {
    switch row {
    case .model(let model):
      ModelStatus(model: model, library: library)
    case .h3Image:
      H3ImageStatus(library: library) { showingH3ImageInstall = true }
    }
  }

  private var footer: some View {
    HStack {
      Text("\(library.downloadedCount) downloaded, \(Self.bytes(library.downloadedSize))")
      Spacer()
      if library.isLoadingCatalog { ProgressView().controlSize(.small) }
      LinkDownloadsStatus(library: library, kind: .model)
      AddFolderPicker().controlSize(.small)
      if let free = library.freeSpace { Text("\(Self.bytes(free)) free") }
    }
    .font(.callout)
    .foregroundStyle(.secondary)
    .padding(.horizontal, 12)
    .padding(.vertical, 6)
  }

  private func chooseFiles() {
    var types = ModelLibrary.checkpointExtensions.compactMap { UTType(filenameExtension: $0) }
    #if os(iOS)
      // A .ckpt's -tensordata has no extension, and on iPad it can only be read when picked too.
      types.append(.data)
    #endif
    fileDialogs.open = FileDialogs.Open(
      types: types,
      multiple: true,
      directory: FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first,
      message: "Choose model checkpoints to import"
    ) { urls in
      library.prepareModelImport(urls)
    }
  }

  static func bytes(_ count: Int64) -> String {
    count.formatted(.byteCount(style: .file))
  }
}

/// A row of the Models list: a catalog model, or MiniMax H3 Image before it's installed, which
/// isn't in the catalog until its install (`H3ImageInstallSheet`) has imported it.
/// A Models table row with the values its columns sort by.
struct ModelTableRow: Identifiable {
  let row: ModelRow
  let name: String
  let family: String
  let size: Int64
  let folder: String
  let status: Int
  var id: String { row.id }
}

/// This device, in the middle of a sentence.
private let thisDevice: String = {
  #if os(macOS)
    "this Mac"
  #else
    "this iPad"
  #endif
}()

enum ModelRow: Identifiable {
  case model(MediaGenerationResolvedModel)
  case h3Image

  static let h3ImageID = "minimax-h3-image-install"
  static let h3ImageName = "MiniMax H3 Image (8-bit SH, converted on \(thisDevice))"

  var id: String { model?.file ?? Self.h3ImageID }
  var name: String { model?.name ?? Self.h3ImageName }
  var model: MediaGenerationResolvedModel? {
    if case .model(let model) = self { model } else { nil }
  }
}

/// The MiniMax H3 Image row's Install button, or the install's progress while it runs.
struct H3ImageStatus: View {
  let library: ModelLibrary
  let install: () -> Void

  var body: some View {
    let state = library.h3ImageInstall
    if state.isRunning {
      Group {
        if let progress = state.progress {
          ProgressView(value: progress).controlSize(.small)
        } else {
          ProgressView().controlSize(.small)
        }
      }
      .help(state.stage.map { $0.title(state.format) } ?? "Installing…")
    } else {
      Button("Install…", action: install)
        .controlSize(.small)
        .formRowButtons()
        .help("Download the MiniMax H3 Image files and convert them on \(thisDevice)")
    }
  }
}

/// The detail of the MiniMax H3 Image row, before it's installed.
struct H3ImageDetail: View {
  let install: () -> Void
  @Environment(ModelLibrary.self) private var library

  var body: some View {
    Form {
      Section {
        Text(ModelRow.h3ImageName).font(.headline)
        LabeledContent("Family", value: ModelLibrary.h3ImageFamily)
        Button("Install…", action: install)
          .disabled(library.h3ImageInstall.isRunning)
        Text("Installed from two downloads, converted on \(thisDevice).")
          .font(.caption).foregroundStyle(.secondary)
      }
      Section("Description") {
        Text("Text to image and editing, in 6 steps.").textSelection(.enabled)
      }
    }
    .formStyle(.grouped)
  }
}

/// Download button, progress or "Downloaded" for one catalog row. Gets the library passed in:
/// Table cells can be rebuilt in hosting views that lack the window's environment objects.
struct ModelStatus: View {
  let model: MediaGenerationResolvedModel
  let library: ModelLibrary

  var body: some View {
    if let download = library.downloads[model.file] {
      HStack(spacing: 6) {
        if let fraction = download.fraction {
          ProgressView(value: fraction).controlSize(.small)
        } else {
          ProgressView().controlSize(.small)
        }
        Button {
          library.cancelDownload(model.file)
        } label: {
          Image(systemName: "xmark.circle.fill")
        }
        .buttonStyle(.borderless)
        // While the file is checked and moved, a cancel waits for that; once asked, it's pending.
        .disabled(download.cancelPending)
        .help(download.cancelPending ? "Cancels when the file is finished" : "Cancel download")
        .accessibilityLabel("Cancel download")
      }
      .help(Self.describe(download))
    } else if model.isDownloaded, library.missingHiddenRefiner(of: model) != nil {
      Button("Download Missing File") { library.download(model) }
        .controlSize(.small)
        .help("Part of this model isn't downloaded: the refiner it finishes with.")
        .formRowButtons()
    } else if model.isDownloaded {
      let label = Label("Downloaded", systemImage: "checkmark.circle.fill")
        .foregroundStyle(.secondary)
      #if os(macOS)
        label.labelStyle(.titleAndIcon)
      #else
        ViewThatFits(in: .horizontal) {
          label.labelStyle(.titleAndIcon).lineLimit(1)
          label.labelStyle(.iconOnly)
        }
      #endif
    } else if library.isCustom(model) {
      Text("File missing").foregroundStyle(.secondary)
        .help("This imported model's file isn't in the models folder.")
    } else {
      Button("Download") { library.download(model) }
        .controlSize(.small)
        // In a table row on iPad, a plain button's tap selects the row instead.
        .formRowButtons()
    }
  }

  static func describe(_ download: ModelLibrary.Download) -> String {
    guard download.totalFiles > 0 else { return "Checking files…" }
    let file = "\(download.file) (\(download.fileIndex) of \(download.totalFiles))"
    if download.finishing { return "\(file): Finishing…" + (download.cancelPending ? " (cancels when done)" : "") }
    guard download.totalBytes > 0 else { return file }
    return
      "\(file): \(ModelsView.bytes(download.bytesWritten)) of \(ModelsView.bytes(download.totalBytes))"
  }
}

struct ModelDetail: View {
  let model: MediaGenerationResolvedModel
  let delete: () -> Void
  let move: (URL) -> Void
  /// Opens the MiniMax H3 Image install, to add a copy in another format.
  var installH3Image: () -> Void = {}
  /// Opens Merge LoRAs into a Model on this model.
  var mergeLoRAs: () -> Void = {}
  @Environment(ModelLibrary.self) private var library
  @Environment(FileDialogs.self) private var fileDialogs

  var body: some View {
    Form {
      Section {
        Text(model.name).font(.headline)
        LabeledContent("File") { Text(model.file).textSelection(.enabled) }
        if let version = model.version { LabeledContent("Family", value: version) }
        if let size = library.sizes[model.file] {
          LabeledContent("Size on disk", value: ModelsView.bytes(size))
        }
        if let folder = library.folders[model.file] {
          LabeledContent("Folder", value: library.folderName(folder))
        }
        if let download = library.downloads[model.file] {
          VStack(alignment: .leading) {
            ProgressView(value: download.fraction)
            Text(ModelStatus.describe(download)).font(.caption).foregroundStyle(.secondary)
          }
          Button("Cancel Download") { library.cancelDownload(model.file) }
        } else if model.isDownloaded {
          ButtonRow {
            Button(Finder.revealTitle) { library.reveal(model.file) }
            MoveToFolderMenu(
              library: library, file: model.file, folder: library.folders[model.file], enabled: library.canMove(model), choose: move)
            Button("Move to Trash", role: .destructive, action: delete)
              .disabled(!library.canDelete(model))
          }
          MoveProgressRow(file: model.file)
          let mergeReason = library.mergeUnavailableReason(model)
          Button("Merge LoRAs…", action: mergeLoRAs)
            .disabled(mergeReason != nil)
            .help(mergeReason ?? "Writes a new model with LoRAs merged into its weights.")
          MergeProgressRow(file: model.file)
          // Always there for a model with a hidden refiner, enabled while that file is missing.
          if let companion = ModelLibrary.hiddenCompanions(of: model.file).first {
            let missing = library.missingHiddenRefiner(of: model) != nil
            Button("Download Missing File") { library.download(model) }
              .disabled(!missing)
            Text(missing ? "Its refiner file, \(companion), isn't downloaded." : "Its refiner file, \(companion), is downloaded.")
              .font(.caption).foregroundStyle(.secondary)
          }
          ForEach(eightBitFormats, id: \.self) { format in
            let output = ModelLibrary.eightBitFile(for: model.file, format)
            if let progress = library.quantizing[output] {
              VStack(alignment: .leading) {
                ProgressView(value: progress)
                Text("Writing an \(format.title) copy…").font(.caption)
                  .foregroundStyle(.secondary)
              }
            } else if library.canMake8BitCopy(model, format) {
              Button("Make \(format.title) Copy") { library.make8BitCopy(model, format) }
                .help(Self.copyHelp(format))
            }
          }
          // The install is the only way to make the 6-bit SH and 4-bit S copies, and it can add
          // one beside a copy already installed.
          if library.isInstalledH3Image(model) {
            Button("Install Another Copy…", action: installH3Image)
              .disabled(library.installedH3ImageFormats.count == ModelLibrary.h3ImageFormats.count)
              .help("Installs MiniMax H3 Image again in another format (8-bit S, 6-bit SH or 4-bit S), beside this one, from the same download.")
          }
        } else if library.isCustom(model) {
          Text("This imported model's file isn't in the models folder.")
            .font(.caption).foregroundStyle(.secondary)
          Button("Remove from Library", role: .destructive, action: delete)
            .disabled(!library.canDelete(model))
        } else {
          Button("Download") { library.download(model) }
          Text("Also downloads the text encoders and other files it needs.")
            .font(.caption).foregroundStyle(.secondary)
        }
        if let link = model.huggingFaceLink, let url = URL(string: link) {
          Link("Hugging Face page", destination: url)
        }
      }
      if let record = library.mergeRecord(of: model.file) {
        Section("Merged From") {
          LabeledContent("Model", value: record.baseName)
          ForEach(Array(record.loras.enumerated()), id: \.offset) { _, lora in
            LabeledContent(lora.name) {
              Text("\(lora.kind == .lora ? "" : lora.kind.title + ", ")\(lora.weight.formatted(.number.precision(.fractionLength(2))))")
            }
          }
        }
      }
      if !model.description.isEmpty {
        Section("Description") {
          Text(model.description).textSelection(.enabled)
        }
      }
    }
    .formStyle(.grouped)
  }

  private static func copyHelp(_ format: MOSSImporter.EightBit) -> String {
    switch format {
    case .palettized: "Writes an 8-bit version, about half the size, like Draw Things' \"8-bit\" models. Slow to write."
    case .rowwise8BitHadamard: "Writes an 8-bit SH version, about half the size, rotated to stay closer to full precision than 8-bit S."
    case .rowwise6BitHadamard: "Writes a 6-bit SH version, about 40% of the size, rotated to stay close to full precision."
    case .rowwise4Bit: "Writes a 4-bit S version, about a quarter of the size."
    case .rowwise: "Writes an 8-bit S version, about half the size, like Draw Things' \"8-bit S\" models."
    }
  }

  private var eightBitFormats: [MOSSImporter.EightBit] {
    ModelLibrary.offeredEightBitFormats(
      ModelZoo.specificationForModel(model.file)?.version, merged: library.mergeRecord(of: model.file) != nil)
  }
}

/// The progress of a merge whose base or output is `file`, while there is one.
struct MergeProgressRow: View {
  let file: String
  @Environment(ModelLibrary.self) private var library

  var body: some View {
    if let merging = library.merging, merging.base == file || merging.output == file {
      HStack(spacing: 6) {
        VStack(alignment: .leading) {
          ProgressView(value: merging.progress?.fraction ?? 0)
          Text("\(merging.name): \(merging.stageText)").font(.caption).foregroundStyle(.secondary)
        }
        Button {
          library.cancelMerge()
        } label: {
          Image(systemName: "xmark.circle.fill")
        }
        .buttonStyle(.borderless)
        .help("Cancel merge")
        .accessibilityLabel("Cancel merge")
      }
    }
  }
}

/// "Move to" with the other models folders. Always there, disabled when a move can't start now
/// or there's only one folder; a folder that already has the file is disabled in it. For several
/// files, a folder is left out only when all of them are in it, and disabled when each one is
/// there already (`ModelLibrary.destinationDisabled`).
/// Gets the library passed in, for context menus built without the window's environment.
struct MoveToFolderMenu: View {
  let library: ModelLibrary
  let files: [String]
  let folders: [URL?]
  let enabled: Bool
  let choose: (URL) -> Void

  init(library: ModelLibrary, files: [String], folders: [URL?], enabled: Bool, choose: @escaping (URL) -> Void) {
    self.library = library
    self.files = files
    self.folders = folders
    self.enabled = enabled
    self.choose = choose
  }

  init(library: ModelLibrary, file: String, folder: URL?, enabled: Bool, choose: @escaping (URL) -> Void) {
    self.init(library: library, files: [file], folders: [folder], enabled: enabled, choose: choose)
  }

  var body: some View {
    Menu("Move To") {
      ForEach(ModelLibrary.batchDestinations(all: library.directories, folders: folders), id: \.self) { destination in
        Button(library.folderName(destination)) { choose(destination) }
          .disabled(ModelLibrary.destinationDisabled(destination, files: files, folders: folders, has: library.has))
      }
    }
    .disabled(!enabled)
    .help(
      library.hasOtherFolders
        ? (files.count == 1 ? "Move its files to another models folder" : "Move their files to another models folder")
        : "Add another models folder in Settings to move files between folders")
  }
}

/// The progress of a move of any of `files`, while there is one: "Moving 2 of 5…" for a batch.
struct MoveProgressRow: View {
  let files: [String]
  @Environment(ModelLibrary.self) private var library

  init(file: String) {
    files = [file]
  }

  init(files: [String]) {
    self.files = files
  }

  var body: some View {
    if let moving = library.moving, !Set(moving.files).isDisjoint(with: files) {
      let folder = library.folderName(moving.destination)
      HStack(spacing: 6) {
        VStack(alignment: .leading) {
          ProgressView(value: moving.fraction)
          Text(
            moving.fraction == nil
              ? "Waiting to move to \(folder)…"
              : moving.count > 1 ? "Moving \(moving.index + 1) of \(moving.count) to \(folder)…" : "Moving to \(folder)…"
          )
          .font(.caption).foregroundStyle(.secondary)
        }
        Button {
          library.cancelMove()
        } label: {
          Image(systemName: "xmark.circle.fill")
        }
        .buttonStyle(.borderless)
        .help("Cancel move")
        .accessibilityLabel("Cancel move")
      }
    }
  }
}

extension View {
  /// Asks before running a planned move, saying what it moves and copies.
  func moveConfirmation(_ move: Binding<ModelLibrary.MoveBatch?>) -> some View {
    modifier(MoveConfirmation(move: move))
  }

  /// Asks before a planned Move to Trash, saying how much goes; `done` gets what went.
  func trashConfirmation(
    _ batch: Binding<ModelLibrary.TrashBatch?>, done: @escaping (ModelLibrary.TrashResult) -> Void
  ) -> some View {
    modifier(TrashConfirmation(batch: batch, done: done))
  }
}

private struct MoveConfirmation: ViewModifier {
  @Binding var move: ModelLibrary.MoveBatch?
  @Environment(ModelLibrary.self) private var library

  func body(content: Content) -> some View {
    content.confirmationDialog(
      "Move \(move?.title ?? "it") to \(move.map { library.folderName($0.destination) } ?? "another folder")?",
      isPresented: Binding(get: { move != nil }, set: { if !$0 { move = nil } }),
      presenting: move
    ) { planned in
      Button("Move") {
        move = nil
        library.runMoves(planned)
      }
      Button("Cancel", role: .cancel) { move = nil }
    } message: { planned in
      Text(library.describe(planned))
    }
  }
}

private struct TrashConfirmation: ViewModifier {
  @Binding var batch: ModelLibrary.TrashBatch?
  let done: (ModelLibrary.TrashResult) -> Void
  @Environment(ModelLibrary.self) private var library

  func body(content: Content) -> some View {
    content.confirmationDialog(
      batch.map(ModelLibrary.trashTitle) ?? "Move to the Trash?",
      isPresented: Binding(get: { batch != nil }, set: { if !$0 { batch = nil } }),
      presenting: batch
    ) { planned in
      Button("Move to Trash", role: .destructive) {
        batch = nil
        Task { done(await library.trash(planned)) }
      }
      Button("Cancel", role: .cancel) { batch = nil }
    } message: { planned in
      Text(ModelLibrary.trashMessage(planned))
    }
  }
}

struct ModelImportSheet: View {
  @Environment(ModelLibrary.self) private var library
  @Environment(FileDialogs.self) private var fileDialogs

  private var importable: Int { library.importingModels.count(where: \.canImport) }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Import Models").font(.headline)
      Text(
        "Each checkpoint is converted into the folder below and listed in Atelier's model list there, then the text encoders and VAE it needs are downloaded there. Leave the name empty to use the file name."
      )
      .font(.callout).foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
      ScrollView {
        VStack(spacing: 10) {
          ForEach(library.importingModels) { item in
            row(item)
            Divider()
          }
        }
      }
      .frame(minHeight: 120, maxHeight: 320)
      if library.isImportingModels {
        Text("Converting a checkpoint takes a few minutes and a lot of memory.")
          .font(.caption).foregroundStyle(.secondary)
      }
      AddFolderPicker()
        .disabled(library.isImportingModels)
      HStack {
        Spacer()
        Button("Cancel", role: .cancel) { library.cancelModelImports() }
          .keyboardShortcut(.cancelAction)
          .disabled(library.isImportingModels)
        Button(importable == 1 ? "Import" : "Import \(importable)") {
          library.runModelImports()
        }
        .keyboardShortcut(.defaultAction)
        .disabled(library.isImportingModels || importable == 0)
      }
    }
    .sheetPadding()
    .sheetFrame(width: 520)
  }

  private func row(_ item: ModelLibrary.ModelImport) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        Text(item.source.lastPathComponent).bold().lineLimit(1).truncationMode(.middle)
        Spacer()
        if let progress = item.progress {
          ProgressView(value: progress).frame(width: 120)
        } else if !library.isImportingModels {
          Button {
            library.removeModelImport(item.id)
          } label: {
            Image(systemName: "minus.circle")
          }
          .buttonStyle(.borderless)
          .help("Don't import this file")
          .accessibilityLabel("Don't import this file")
        }
      }
      Group {
        if item.isInspecting {
          Text("Detecting model family…")
        } else if let problem = item.problem {
          Label(problem, systemImage: "exclamationmark.triangle")
        } else if let family = item.family {
          Text("Detected: \(family)" + (item.stage.map { ". \($0)" } ?? ""))
        }
      }
      .font(.caption).foregroundStyle(.secondary)
      if item.isH3Video, item.problem == nil {
        h3VariantPicker(item)
      }
      if item.problem == nil, item.isH3ImageVAE || item.vae != nil {
        vaeRow(item)
      }
      if item.problem == nil {
        TextField(
          "Name",
          text: Binding(
            get: { item.name }, set: { library.updateModelImport(item.id, name: $0) }),
          prompt: Text(item.source.deletingPathExtension().lastPathComponent)
        )
        .labelsHidden()
        .disabled(library.isImportingModels)
      }
    }
  }
}

extension ModelImportSheet {
  /// What becomes of a VAE file: MiniMax H3 Image's own VAE while no folder has one, else another
  /// VAE for the family it fits, with a picker when it fits more than one (SD 1 and SDXL share a
  /// network). Starts empty then, and the file can't be imported until one is picked.
  private func vaeRow(_ item: ModelLibrary.ModelImport) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      if let vae = item.vae, vae.candidates.count > 1 {
        Picker(
          "Family",
          selection: Binding(
            get: { vae.chosen },
            set: { if let candidate = $0 { library.updateModelImport(item.id, vaeFamily: candidate) } })
        ) {
          if vae.chosen == nil {
            Text("Choose…").tag(VAEImporter.Candidate?.none)
          }
          ForEach(vae.candidates) { candidate in
            Text(candidate.family).tag(VAEImporter.Candidate?.some(candidate))
          }
        }
        .disabled(library.isImportingModels)
      }
      Text(vaeNote(item))
        .font(.caption).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  private func vaeNote(_ item: ModelLibrary.ModelImport) -> String {
    if item.isH3ImageVAE {
      return "No models folder has MiniMax H3 Image's VAE yet, so this becomes that VAE."
    }
    guard let vae = item.vae else { return "" }
    if vae.candidates.count > 1, vae.chosen == nil {
      return "Its tensors fit more than one family's VAE. Choose the family it was made for."
    }
    return "Imported as another VAE for these models, to pick in the VAE setting. Their own VAE stays as it is. The name is what the VAE setting shows."
  }

  /// FL2VA or Ref2VA for a MiniMax H3 video checkpoint, which the engine would otherwise take from
  /// the file name. Preset to what `H3VideoVariant.detect` found; with nothing found it starts
  /// empty and the file can't be imported until one is picked.
  private func h3VariantPicker(_ item: ModelLibrary.ModelImport) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      Picker(
        "Model",
        selection: Binding(
          get: { item.h3Variant },
          set: { if let variant = $0 { library.updateModelImport(item.id, h3Variant: variant) } })
      ) {
        if item.h3Variant == nil {
          Text("Choose…").tag(H3VideoVariant?.none)
        }
        ForEach(H3VideoVariant.allCases, id: \.self) { variant in
          Text(variant.title).tag(H3VideoVariant?.some(variant))
        }
      }
      .disabled(library.isImportingModels)
      Text(h3VariantNote(item))
        .font(.caption).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  private func h3VariantNote(_ item: ModelLibrary.ModelImport) -> String {
    guard let detected = item.h3Detected else {
      return "FL2VA and Ref2VA weights look the same and the file name doesn't say which this is."
    }
    if item.h3Variant != detected.variant {
      return "Detected as \(detected.variant == .ref2va ? "Ref2VA" : "FL2VA") from the \(detected.evidence == .weights ? "weights" : "file name")."
    }
    switch detected.evidence {
    case .weights: return "Detected from the weights."
    case .name: return "Detected from the file name. FL2VA and Ref2VA weights look the same, so check it's right."
    }
  }
}

/// Guided install of MiniMax H3 Image: links to the two files, a picker for the downloads, and the
/// progress of `ModelLibrary.installH3Image`.
struct H3ImageInstallSheet: View {
  @Environment(ModelLibrary.self) private var library
  @Environment(\.dismiss) private var dismiss
  @State private var choosing = false
  /// The downloads picked, held open (iPad) until Install starts with them.
  @State private var picked: [ModelLibrary.ModelImport] = []
  @State private var trashFullPrecision = true
  @State private var format = MOSSImporter.EightBit.rowwise8BitHadamard

  private var install: ModelLibrary.H3ImageInstall { library.h3ImageInstall }
  private var installedFormats: Set<MOSSImporter.EightBit> { library.installedH3ImageFormats }

  private static let modelURL = URL(
    string: "https://huggingface.co/Comfy-Org/MiniMax-H3-Image/resolve/main/diffusion_models/minimax_h3_image_pruned_bf16.safetensors")!
  private static let vaeURL = URL(
    string: "https://huggingface.co/Comfy-Org/MiniMax-H3-Image/resolve/main/vae/minimax_h3_image_vae_fp16.safetensors")!
  private static let licenseURL = URL(
    string: "https://huggingface.co/MiniMaxAI/MiniMax-H3-Image/blob/main/LICENSE")!

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Install MiniMax H3 Image").font(.headline)
      #if os(iOS)
        // Taller than a landscape iPad: it scrolls, with how it went and the buttons in view.
        ScrollView { steps }
          .scrollBounceBehavior(.basedOnSize)
      #else
        steps
      #endif
      if let error = install.error {
        Label(error, systemImage: "exclamationmark.triangle")
          .font(.callout)
          .fixedSize(horizontal: false, vertical: true)
      } else if install.isFinished {
        Label("MiniMax H3 Image is installed.", systemImage: "checkmark.circle")
          .font(.callout)
      }

      HStack {
        Spacer()
        // While it downloads, Cancel stops the download (kept for next time); otherwise it closes.
        Button(install.isFinished ? "Done" : "Cancel", role: install.isFinished ? nil : .cancel) {
          if install.isRunning { library.cancelH3ImageDownload() } else { dismiss() }
        }
        .keyboardShortcut(install.isFinished ? .defaultAction : .cancelAction)
        .disabled(install.isRunning && install.stage != .downloading)
      }
    }
    .sheetPadding()
    .sheetFrame(width: 520)
    .interactiveDismissDisabled(install.isRunning)
    .onAppear {
      library.resetH3ImageInstall()
      // Opened to add a copy: start on a format that isn't installed yet.
      if installedFormats.contains(format),
         let missing = ModelLibrary.h3ImageFormats.first(where: { !installedFormats.contains($0) })
      {
        format = missing
      }
    }
    .fileImporter(
      isPresented: $choosing,
      allowedContentTypes: [UTType(filenameExtension: "safetensors") ?? .data],
      allowsMultipleSelection: true
    ) { result in
      guard case .success(let urls) = result, !urls.isEmpty else { return }
      picked = urls.map { ModelLibrary.ModelImport(source: $0) }
    }
    .fileDialogDefaultDirectory(FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first)
  }

  private var steps: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text(
        "MiniMax H3 Image makes images from text and edits pictures, in 6 steps. It's converted on \(thisDevice) from Comfy-Org's files on Hugging Face. The install needs about 105 GB of free space while it runs (90 GB with files you downloaded yourself) and about \(Self.totalSize(format)) afterwards: the \(Self.size(format)) model, the 1.2 GB VAE and the 26 GB text encoder, if you don't have it yet. Its license, the MiniMax-H3-Image Community License, doesn't cover use in the European Union, the United Kingdom, South Korea or the United States."
      )
      .font(.callout).foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
      Link("Read the license", destination: Self.licenseURL).font(.callout)

      Divider()
      Picker("Install", selection: $format) {
        ForEach(ModelLibrary.h3ImageFormats, id: \.self) { format in
          let installed = installedFormats.contains(format) && !install.isFinished
          Text(Self.label(format) + (installed ? " (installed)" : ""))
            .tag(format)
            .selectionDisabled(installed)
        }
      }
      .disabled(install.isRunning)
      if !installedFormats.isEmpty {
        Text("Installed: \(ModelLibrary.h3ImageFormats.filter(installedFormats.contains).map(\.title).joined(separator: ", ")). Another format is made from the same model download and installed beside it; the VAE and text encoder are shared.")
          .font(.caption).foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      Toggle("Move the full-precision copy to the Trash afterwards", isOn: $trashFullPrecision)
        .disabled(install.isRunning)
      AddFolderPicker()
        .disabled(install.isRunning)

      Divider()
      HStack {
        Button("Download and Install") { startDownload() }
          .disabled(!canStart)
        Spacer()
      }
      Text("Downloads the model (40 GB) and, if you don't have it, the VAE (1.2 GB) from Hugging Face, installs, then deletes the downloads. A download that stops picks up where it was the next time.")
        .font(.caption).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)

      Divider()
      Text("Or install from files you downloaded").font(.subheadline.bold())
      VStack(alignment: .leading, spacing: 4) {
        Link("minimax_h3_image_pruned_bf16.safetensors (40 GB)", destination: Self.modelURL)
        Link("minimax_h3_image_vae_fp16.safetensors (1.2 GB)", destination: Self.vaeURL)
      }
      .font(.callout)
      HStack {
        Button("Choose Downloaded Files…") { choosing = true }
          .disabled(install.isRunning)
        Text(picked.isEmpty ? "No files chosen" : picked.map(\.source.lastPathComponent).joined(separator: ", "))
          .font(.callout).foregroundStyle(.secondary)
          .lineLimit(2).truncationMode(.middle)
        Spacer()
        Button("Install") { startInstall() }
          .disabled(!canStart || picked.isEmpty)
      }

      VStack(alignment: .leading, spacing: 6) {
        ForEach(ModelLibrary.H3ImageInstall.Stage.allCases, id: \.self) { stage in
          stageRow(stage)
        }
        Text("The text encoder then downloads in the Models list.")
          .font(.caption).foregroundStyle(.secondary)
      }
    }
  }

  /// The format isn't installed yet, and no install has run in this sheet.
  private var canStart: Bool {
    !install.isRunning && !install.isFinished && !installedFormats.contains(format)
  }

  private func startDownload() {
    let trash = trashFullPrecision
    let format = format
    Task { await library.downloadAndInstallH3Image(format: format, trashFullPrecision: trash) }
  }

  private func startInstall() {
    let urls = picked.map(\.source)
    let held = picked
    let trash = trashFullPrecision
    let format = format
    Task {
      await library.installH3Image(files: urls, format: format, trashFullPrecision: trash)
      withExtendedLifetime(held) {}
    }
  }

  /// The picker's title for `format`.
  private static func label(_ format: MOSSImporter.EightBit) -> String {
    switch format {
    case .rowwise8BitHadamard: "8-bit SH (\(size(format)), closest to full precision)"
    case .rowwise6BitHadamard: "6-bit SH (\(size(format)), closer to full precision than 8-bit S)"
    case .rowwise4Bit: "4-bit S (\(size(format)), for Macs with less memory; takes a few hours to write)"
    default: "8-bit S (\(size(format)))"
    }
  }

  /// The size of the copy the install makes in `format`.
  private static func size(_ format: MOSSImporter.EightBit) -> String {
    switch format {
    case .rowwise4Bit: "12 GB"
    case .rowwise6BitHadamard: "17 GB"
    default: "21 GB"
    }
  }

  /// The model, VAE and text encoder together after an install in `format`.
  private static func totalSize(_ format: MOSSImporter.EightBit) -> String {
    switch format {
    case .rowwise4Bit: "40 GB"
    case .rowwise6BitHadamard: "45 GB"
    default: "50 GB"
    }
  }

  private func stageRow(_ stage: ModelLibrary.H3ImageInstall.Stage) -> some View {
    HStack(spacing: 8) {
      if install.completed.contains(stage) {
        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
      } else if install.stage == stage {
        ProgressView().controlSize(.small)
      } else {
        Image(systemName: "circle").foregroundStyle(.secondary)
      }
      Text(stage.title(install.isRunning || install.isFinished ? install.format : format))
      Spacer()
      if install.stage == stage, let download = install.download, download.totalBytes > 0 {
        Text("\(ModelsView.bytes(download.bytesWritten)) of \(ModelsView.bytes(download.totalBytes))")
          .font(.caption).foregroundStyle(.secondary).monospacedDigit()
      }
      if install.stage == stage, let progress = install.progress {
        ProgressView(value: progress).frame(width: 120)
      }
    }
    .font(.callout)
    .foregroundStyle(install.completed.contains(stage) || install.stage == stage ? .primary : .secondary)
  }
}
