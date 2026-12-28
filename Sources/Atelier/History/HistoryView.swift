import ImageIO
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

struct HistoryView: View {
  @Environment(HistoryStore.self) private var history
  @Environment(CreateModel.self) private var create
  @Environment(Navigation.self) private var navigation
  @Environment(EditModel.self) private var edit
  @Environment(FileDialogs.self) private var fileDialogs
  @Environment(TimelineStore.self) private var timelines
  @Environment(\.undoManager) private var undoManager
  /// Selected images by image tensor, which stays the same when a fork or delete renumbers steps.
  @State private var selection: Set<Int64> = []
  /// Counts selections made by hand, not the one the screen starts with, so a narrow window opens
  /// the detail pane only for those.
  @State private var picks = 0
  #if os(iOS)
    /// Select mode: taps add and remove images, as ⌘-click does on the Mac.
    @State private var selecting = false
  #endif
  /// The item arrows move from, ⇧-click extends from and Quick Look shows.
  @State private var anchor: Int64?
  @State private var search = ""
  @State private var modelFilter: String?
  @State private var kindFilter = Kind.all
  @State private var ratingFilter = RatingFilter.any
  /// Whether input entries (the canvas and moodboard before runs) are listed; shared with the
  /// Create strip.
  @AppStorage(EntryBadge.showsEntriesKey, store: RunDefaults.store) private var showsEntries = true
  @State private var pendingDelete: [HistoryItem]?
  @State private var deleteError: String?
  @State private var columns = 1
  @State private var gridWidth: CGFloat = 0
  @State private var viewportHeight: CGFloat = 0
  /// Each cell's frame in the grid, for marquee selection.
  @State private var frames: [Int64: CGRect] = [:]
  @State private var marquee: CGRect?
  @State private var quickLookURL: URL?
  /// The image open full size (Space or ⌘Y), by tensor id.
  @State private var viewingImage: Int64?
  @State private var upscaling: HistoryItem?
  /// Export Video… is choosing how.
  @State private var exportingVideo: HistoryItem?
  @FocusState private var gridFocused: Bool
  @AppStorage("historyLayout", store: RunDefaults.store) private var layout = Layout.grid
  /// The grid's thumbnail width, in points. On the Mac cells stay this size and the column count
  /// follows, so every move of the slider shows. On iPad, whose sizes are a menu, the cells
  /// closest to this size that fill the row.
  @AppStorage("historyThumbnailSize", store: RunDefaults.store) private var thumbnailSize = Self.defaultThumbnailSize
  /// The size when a pinch began.
  @State private var pinchStart: Double?

  static let defaultThumbnailSize = 150.0
  static let thumbnailSizes = 90.0...400.0
  /// The width of each cell: the thumbnail size, narrowed only when one doesn't fit the window;
  /// on iPad, `columnCount` cells across the whole row.
  private var cellWidth: Double {
    let room = gridWidth - Self.gridInsets
    #if os(iOS)
      let columns = Double(columnCount)
      return room > 0 ? (room - 10 * (columns - 1)) / columns : chosenCellWidth
    #else
      return room > 0 ? min(chosenCellWidth, room) : chosenCellWidth
    #endif
  }

  private var chosenCellWidth: Double {
    min(max(thumbnailSize, Self.thumbnailSizes.lowerBound), Self.thumbnailSizes.upperBound)
  }

  /// The grid's 12 pt padding on each side, plus room for a scroll bar. `gridWidth` is the scroll
  /// view's whole width, but with always-shown scroll bars (a mouse attached) the content is about
  /// 15 pt narrower. Cells sized to the whole width then overflowed it, the layout widened, and
  /// on macOS 26 the window looped through layout passes until AppKit aborted.
  /// iPad's scroll indicators are always drawn over the content.
  #if os(macOS)
    private static let gridInsets = 24.0 + 16
  #else
    private static let gridInsets = 24.0
  #endif

  /// Whether the grid shows the small JPEG previews: they're at least 384 px on the short side
  /// (`ImageTensor.downsampled`), enough for cells up to about 200 points on a Retina display.
  private var usesHalfPreviews: Bool { cellWidth <= 200 * 1.1 }

  enum Layout: String {
    case grid, graph
  }

  enum Kind {
    case all, images, videos
  }

  /// Which ratings History shows: any, only unrated, or at least some stars.
  enum RatingFilter: Hashable {
    case any, unrated, atLeast(Int)

    func matches(_ stars: Int) -> Bool {
      switch self {
      case .any: true
      case .unrated: stars == 0
      case .atLeast(let minimum): stars >= minimum
      }
    }
  }

  private var filtered: [HistoryItem] {
    let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
    return history.items.filter { item in
      (modelFilter == nil || item.sidecar.model == modelFilter)
        && (kindFilter == .all || item.isVideo == (kindFilter == .videos))
        && ratingFilter.matches(history.rating(of: item))
        && EntryBadge.isListed(item, showsEntries: showsEntries)
        && (query.isEmpty || item.sidecar.prompt.localizedCaseInsensitiveContains(query))
    }
  }

  /// The selected items, in grid order.
  private var selectedItems: [HistoryItem] {
    history.items.filter { selection.contains($0.tensorId) }
  }

  /// What an action on `item` applies to: the whole selection when it includes `item`.
  private func targets(_ item: HistoryItem) -> [HistoryItem] {
    selection.contains(item.tensorId) ? selectedItems : [item]
  }

  var body: some View {
    grid
      .toolbar {
        ToolbarItem(placement: .navigation) { ProjectMenu() }
        ToolbarItem {
          Picker("Layout", selection: $layout) {
            Label("Grid", systemImage: "square.grid.2x2").tag(Layout.grid)
            Label("Graph", systemImage: "arrow.triangle.branch").tag(Layout.graph)
          }
          .pickerStyle(.segmented)
          .toolbarNaturalWidth()
          .help("Show the images as a grid, or as a graph of their branches")
        }
        .segmentedToolbarItem()
        ToolbarItem { thumbnailSizeControl }
        #if os(iOS)
          ToolbarSpacer(.fixed)
          // One button: a picker for each would run out of room in anything but a wide window.
          ToolbarItem {
            Menu {
              kindPicker.pickerStyle(.menu).disabled(!history.items.contains(where: \.isVideo))
              ratingPicker.pickerStyle(.menu)
              modelPicker.pickerStyle(.menu)
              inputsToggle
            } label: {
              Label("Filter", systemImage: isFiltering ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
            }
            .help("Show only some kinds, ratings or models")
          }
          ToolbarItem {
            Button(selecting ? "Done" : "Select") { selecting.toggle() }
              .help("Select several images to copy, export, save or delete together")
          }
        #else
          if history.items.contains(where: \.isVideo) {
            ToolbarItem { ToolbarPickerMenu(title: kindTitle, width: 120) { kindPicker } }
          }
          ToolbarItem { ToolbarPickerMenu(title: ratingTitle, width: 90) { ratingPicker } }
          ToolbarItem { ToolbarPickerMenu(title: modelFilter ?? "All models", width: 150) { modelPicker } }
          ToolbarItem { inputsToggle }
        #endif
        HelpToolbarItem(section: .history)
      }
      .searchable(text: $search, placement: .toolbar, prompt: "Filter by prompt")
      .detailInspector(selection: picks, isEmpty: selection.isEmpty, clearSelection: { selection = [] }) {
        Group {
          let selected = selectedItems
          if selected.count == 1, let item = selected.first {
            HistoryDetail(
              item: item, use: { use(item, newSeed: false, loadImage: false) },
              rerun: { use(item, newSeed: true) },
              export: { export([item]) },
              delete: { pendingDelete = [item] }, saveToPhotos: { saveToPhotos([item]) },
              upscale: { upscaling = item })
          } else if selected.count > 1 {
            HistorySelectionDetail(
              items: selected, export: { export(selected) },
              delete: { pendingDelete = selected }, saveToPhotos: { saveToPhotos(selected) })

          } else {
            ContentUnavailableView(
              "No selection", systemImage: "photo.on.rectangle",
              description: Text("Select an image to see its settings."))
          }
        }
        .inspectorColumnWidth(min: 300, ideal: 340, max: 900)
      }
      .debugPresents("historySelection", Binding(get: { !selection.isEmpty }, set: { if $0 { selectOnly(filtered.first?.tensorId) } }))
      .debugPresents("historySelectionSeveral", Binding(get: { !selection.isEmpty }, set: { if $0 { selection = Set(filtered.prefix(3).map(\.tensorId)) } }))
      .sheet(item: $upscaling) { UpscaleSheet(item: $0) }
      // Presented while there's an image to show, not per image, so the arrow keys in it change
      // the image without closing and reopening it.
      .sheet(isPresented: Binding(get: { viewingImage != nil }, set: { if !$0 { viewingImage = nil } })) {
        HistoryImageViewer(tensorId: viewingImage) { key in
          moveSelection(by: offset(for: key), extending: false)
          if let item = fullSizeItem { viewingImage = item.tensorId }
          return .handled
        }
      }
      .focusedSceneValue(\.showHistoryImageFullSize, fullSizeItem.map { item in { viewingImage = item.tensorId } })
      .sheet(item: $exportingVideo) { item in
        VideoExportSheet(
          width: item.clip?.media?.width ?? item.sidecar.width, height: item.clip?.media?.height ?? item.sidecar.height,
          frameCount: item.clip?.frameCount ?? 0
        ) { upscale in
          if let upscale {
            queueUpscaledExport(item, upscale)
          } else {
            ClipActions.save(item, history: history, dialogs: fileDialogs)
          }
        }
      }
      .historyDeleteConfirmation($pendingDelete) { delete($0) }
      .alert(
        "Something went wrong",
        isPresented: Binding(get: { deleteError != nil }, set: { if !$0 { deleteError = nil } }),
        actions: { Button("OK") { deleteError = nil } },
        message: { Text(deleteError ?? "") })
      .deleteCommand {
        let selected = selectedItems
        if !selected.isEmpty { pendingDelete = selected }
      }
      .task(id: history.isLoaded) {
        if selection.isEmpty { selectOnly(history.currentItem?.tensorId ?? filtered.first?.tensorId) }
      }
      .safeAreaBar(edge: .bottom) {
        if let progress = history.importProgress {
          HStack {
            ProgressView(value: Double(progress.done), total: Double(max(progress.total, 1)))
              .frame(maxWidth: 200)
            Text("Importing earlier images into “\(HistoryStore.defaultProjectName)”: \(progress.done) of \(progress.total)")
              .foregroundStyle(.secondary)
          }
          .padding(8)
          .frame(maxWidth: .infinity)
        }
      }
  }

  @ViewBuilder
  private var grid: some View {
    if !history.isLoaded {
      ProgressView()
    } else if history.items.isEmpty {
      ContentUnavailableView(
        "No images in “\(history.project.name)”", systemImage: "clock",
        description: Text("Images you generate in Create are saved to the current project."))
    } else if filtered.isEmpty, ratingFilter != .any, search.isEmpty {
      ContentUnavailableView {
        Label("No images with this rating", systemImage: "star")
      } actions: {
        Button("Show All Ratings") { ratingFilter = .any }
      }
    } else if filtered.isEmpty {
      ContentUnavailableView.search(text: search)
    } else {
      ScrollViewReader { scroller in
        ScrollView {
          Group {
            if layout == .graph { graph } else { gridCells }
          }
          .dragContainer(for: PNGExport.self) { ids in
            ids.compactMap { history.item(tensorId: $0).map(history.dragExport) }
          }
          .dragContainerSelection(selectedItems.map(\.tensorId))
        }
        // Whole points, so a fraction of a point of rounding can't start another layout pass.
        .onGeometryChange(for: CGSize.self) {
          CGSize(width: $0.size.width.rounded(.down), height: $0.size.height.rounded(.down))
        } action: { size in
          gridWidth = size.width
          viewportHeight = size.height
        }
        .onChange(of: columnCount, initial: true) { columns = columnCount }
        .simultaneousGesture(pinchGesture, including: layout == .grid ? .all : .subviews)
        .focusable()
        .focusEffectDisabled()
        .focused($gridFocused)
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { press in
          moveSelection(by: offset(for: press.key), extending: press.modifiers.contains(.shift))
          if let anchor { withAnimation { scroller.scrollTo(anchor) } }
          return .handled
        }
        // The arrow keys in the full-size viewer move the selection; the grid follows.
        .onChange(of: viewingImage) { _, shown in
          if let shown { withAnimation { scroller.scrollTo(shown) } }
        }
        .onKeyPress(keys: ["a"]) { press in
          guard press.modifiers == .command else { return .ignored }
          selection = Set(filtered.map(\.tensorId))
          return .handled
        }
        .onKeyPress(.space) {
          showFullSize()
          return .handled
        }
        // 1 to 5 rate the selection, 0 clears its rating, as in Photos and Lightroom.
        .onKeyPress(characters: .decimalDigits) { press in
          guard press.modifiers.isEmpty, let stars = Int(press.characters), stars <= 5,
                !selection.isEmpty
          else { return .ignored }
          history.setRating(stars, for: selectedItems)
          return .handled
        }
        .quickLookPreview($quickLookURL)
        .onChange(of: quickLookURL) { old, new in
          if let old, old != new { Self.removeQuickLookFile(old) }
        }
        .onDisappear {
          if let quickLookURL { Self.removeQuickLookFile(quickLookURL) }
          quickLookURL = nil
        }
        .background(Color.underPageBackground)
      }
    }
  }

  private nonisolated static let gridSpace = "HistoryGrid"

  /// How many cells fit across: 10 pt spacing, padding and scroll bar room (`gridInsets`). The
  /// arrow keys use it too.
  private var columnCount: Int {
    #if os(iOS)
      max(1, Int(((gridWidth - Self.gridInsets + 10) / (chosenCellWidth + 10)).rounded()))
    #else
      max(1, Int((gridWidth - Self.gridInsets + 10) / (cellWidth + 10)))
    #endif
  }

  /// A slider on the Mac, as in Photos; a menu of sizes on iPad, where a toolbar has less room.
  /// Both also follow a pinch on the grid.
  private var thumbnailSizeControl: some View {
    #if os(macOS)
      HStack(spacing: 8) {
        Button("Smaller Thumbnails", systemImage: "photo") { stepThumbnailSize(by: -1) }
          .font(.system(size: 9))
        Slider(value: $thumbnailSize, in: Self.thumbnailSizes)
          .frame(width: 130)
          .accessibilityLabel("Thumbnail Size")
        Button("Larger Thumbnails", systemImage: "photo") { stepThumbnailSize(by: 1) }
          .font(.system(size: 14))
      }
      .buttonStyle(.borderless)
      .labelStyle(.iconOnly)
      .controlSize(.mini)
      .padding(.horizontal, 6)
      .foregroundStyle(.secondary)
      .disabled(layout != .grid)
      .help("Thumbnail size")
    #else
      Menu {
        Picker("Thumbnail Size", selection: $thumbnailSize) {
          Text("Small").tag(100.0)
          Text("Medium").tag(Self.defaultThumbnailSize)
          Text("Large").tag(220.0)
          Text("Extra Large").tag(320.0)
        }
        .pickerStyle(.inline)
      } label: {
        Label("Thumbnail Size", systemImage: "arrow.up.left.and.arrow.down.right")
      }
      .disabled(layout != .grid)
      .help("Thumbnail size")
    #endif
  }

  /// The icons beside the slider move it a tenth of its range, as in Photos.
  private func stepThumbnailSize(by direction: Double) {
    let range = Self.thumbnailSizes
    let step = (range.upperBound - range.lowerBound) / 10
    thumbnailSize = min(max(thumbnailSize + direction * step, range.lowerBound), range.upperBound)
  }

  private var pinchGesture: some Gesture {
    MagnifyGesture()
      .onChanged { value in
        let start = pinchStart ?? thumbnailSize
        pinchStart = start
        thumbnailSize = min(max(start * value.magnification, Self.thumbnailSizes.lowerBound), Self.thumbnailSizes.upperBound)
      }
      .onEnded { _ in pinchStart = nil }
  }

  private var gridCells: some View {
    LazyVGrid(columns: Array(repeating: GridItem(.fixed(cellWidth), spacing: 10), count: columnCount), alignment: .leading, spacing: 10) {
      ForEach(filtered, id: \.tensorId) { item in
        cell(
          Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
              if item.isVideo {
                ClipThumbnail(item: item, half: usesHalfPreviews)
              } else {
                Thumbnail(item: item, half: usesHalfPreviews)
              }
            }
            .overlay(alignment: .bottomLeading) {
              if let clip = item.clip { ClipBadge(clip: clip).padding(5) }
            }
            .overlay(alignment: .topLeading) {
              if item.isEntry {
                EntryBadge(item: item).padding(5)
              } else {
                let stars = history.rating(of: item)
                HStack(spacing: 4) {
                  if item.isImported { ImportedBadge() }
                  if stars > 0 { RatingBadge(stars: stars) }
                }
                .padding(5)
              }
            }
            .overlay(alignment: .bottomTrailing) {
              if !item.isEntry {
                Text(GenerationTime.text(item.sidecar.durationSeconds))
                  .font(.caption2.monospacedDigit())
                  .padding(.horizontal, 5)
                  .padding(.vertical, 2)
                  .background(.black.opacity(0.55), in: .capsule)
                  .foregroundStyle(.white)
                  .padding(5)
                  .help("Generation time")
              }
            }
            .clipShape(.rect(cornerRadius: 6))
            .overlay {
              SelectionRing(shown: selection.contains(item.tensorId), cornerRadius: 6, lineWidth: 3)
            },
          item: item)
      }
    }
    .padding(12)
    // Its minimum width is 0, so the fixed columns can never ask the window for more room.
    .frame(minWidth: 0, maxWidth: .infinity, minHeight: viewportHeight, alignment: .topLeading)
    .coordinateSpace(.named(Self.gridSpace))
    .background {
      // Clicking between images clears the selection; dragging there draws a marquee.
      Color.clear
        .contentShape(.rect)
        .onTapGesture {
          selection = []
          gridFocused = true
        }
        .gesture(marqueeGesture)
    }
    .overlay(alignment: .topLeading) {
      if let marquee {
        Rectangle()
          .fill(Color.accentColor.opacity(0.15))
          .strokeBorder(Color.accentColor.opacity(0.6))
          .frame(width: marquee.width, height: marquee.height)
          .offset(x: marquee.minX, y: marquee.minY)
          .allowsHitTesting(false)
      }
    }
  }

  /// One row per image, newest first, with the branches drawn in a lane column as `git log
  /// --graph` does: each image's line runs down to the image it follows.
  private var graph: some View {
    let items = filtered
    let layout = HistoryGraph(items: items, parent: { visibleParent(of: $0, in: items) })
    let current = history.currentItem?.tensorId
    return LazyVStack(spacing: 0) {
      ForEach(Array(zip(items, layout.rows)), id: \.0.tensorId) { item, row in
        cell(
          HistoryGraphRow(
            item: item, row: row, lanes: layout.lanes, isCurrent: item.tensorId == current,
            isSelected: selection.contains(item.tensorId), stars: history.rating(of: item)),
          item: item)
      }
    }
    .padding(.vertical, 8)
    .frame(minHeight: viewportHeight, alignment: .top)
    .background {
      Color.clear
        .contentShape(.rect)
        .onTapGesture {
          selection = []
          gridFocused = true
        }
    }
  }

  /// The nearest image `item` follows among those listed (a filter can hide the ones between).
  private func visibleParent(of item: HistoryItem, in items: [HistoryItem]) -> HistoryItem? {
    var next = history.parent(of: item)
    var seen: Set<Int64> = []
    while let parent = next {
      guard seen.insert(parent.tensorId).inserted else {
        Log.once(Log.history, site: "visibleParent", "the parents above \(item.tensorId) loop at \(parent.tensorId)")
        return nil
      }
      if items.contains(parent) { return parent }
      next = history.parent(of: parent)
    }
    return nil
  }

  /// Double-click uses the image; a click picks it, ⌘-click toggles it, ⇧-click extends to it. On
  /// iPad, a tap picks and a double tap uses (tap gestures there take no modifier keys); in Select
  /// mode a tap toggles.
  private func tapGesture(_ item: HistoryItem) -> some Gesture {
    #if os(macOS)
      let pickItem = TapGesture().onEnded {
        pick(item)
        gridFocused = true
      }
      return TapGesture(count: 2).onEnded { use(item, newSeed: false) }
        .exclusively(before: TapGesture().modifiers(.command).onEnded { toggle(item.tensorId) })
        .exclusively(before: TapGesture().modifiers(.shift).onEnded { extend(to: item.tensorId) })
        .exclusively(before: pickItem)
    #else
      return TapGesture(count: 2).onEnded { if !selecting { use(item, newSeed: false) } }
        .exclusively(
          before: TapGesture().onEnded {
            if selecting { toggle(item.tensorId) } else { pick(item) }
            gridFocused = true
          })
    #endif
  }

  private var kindTitle: String {
    switch kindFilter {
    case .all: "Images and Videos"
    case .images: "Images"
    case .videos: "Videos"
    }
  }

  private var ratingTitle: String {
    switch ratingFilter {
    case .any: "Any rating"
    case .atLeast(let stars): StarRating.text(stars) + (stars < 5 ? " or more" : "")
    case .unrated: "Unrated"
    }
  }

  private var kindPicker: some View {
    Picker("Kind", selection: $kindFilter) {
      Text("Images and Videos").tag(Kind.all)
      Text("Images").tag(Kind.images)
      Text("Videos").tag(Kind.videos)
    }
    .help("Show images, videos or both")
  }

  private var ratingPicker: some View {
    Picker("Rating", selection: $ratingFilter) {
      Text("Any rating").tag(RatingFilter.any)
      Divider()
      ForEach((1...5).reversed(), id: \.self) { stars in
        Text(StarRating.text(stars) + (stars < 5 ? " or more" : "")).tag(RatingFilter.atLeast(stars))
      }
      Divider()
      Text("Unrated").tag(RatingFilter.unrated)
    }
    .help("Show only images with at least this many stars, or only unrated ones")
  }

  private var modelPicker: some View {
    Picker("Model", selection: $modelFilter) {
      Text("All models").tag(String?.none)
      ForEach(modelNames, id: \.self) { Text($0).tag(Optional($0)) }
    }
  }

  private var inputsToggle: some View {
    Toggle(isOn: $showsEntries) {
      Label("Show Inputs", systemImage: "square.and.arrow.down.on.square")
    }
    .help("Show the inputs runs went in with: images brought in, moodboard changes, cleared canvases and masks")
  }

  #if os(iOS)
    private var isFiltering: Bool {
      kindFilter != .all || ratingFilter != .any || modelFilter != nil || !showsEntries
    }
  #endif

  /// Selection, use, drag and the context menu, shared by grid cells and graph rows.
  private func cell(_ content: some View, item: HistoryItem) -> some View {
    content
      .contentShape(.rect)
      .gesture(tapGesture(item))
      .help(item.sidecar.prompt)
      .accessibleButton(
        item.accessibilityDescription, isSelected: selection.contains(item.tensorId)
      ) {
        pick(item)
        gridFocused = true
      }
      .accessibilityActions {
        Button("Use") { use(item, newSeed: false) }
      }
      .draggable(containerItemID: item.tensorId)
      .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.gridSpace)) } action: {
        frames[item.tensorId] = $0
      }
      .id(item.tensorId)
      .contextMenu { contextMenu(for: item) }
      .shareAnchor(ShareAnchor.historyCell(item.tensorId))
  }

  @ViewBuilder
  private func contextMenu(for item: HistoryItem) -> some View {
    let items = targets(item)
    if items.count > 1 {
      if items.allSatisfy(\.isVideo) {
        Button("Add \(items.count) Videos to Timeline") { addToTimeline(items) }
        Divider()
      }
      Button("Copy \(items.count) Images") { Task { await history.copyImages(items) } }
      Button("Export \(items.count) Files…") { export(items) }
      Button("Save \(items.count) Images to Photos") { saveToPhotos(items) }
      ShareItem(
        exports: shareExports(items), title: "Share \(items.count) Files",
        anchor: ShareAnchor.historyCell(item.tensorId))
      Divider()
      ratingMenu(items)
      Divider()
      Button("Delete \(items.count) Images", role: .destructive) { pendingDelete = items }
    } else {
      Button("Use Settings") { use(item, newSeed: false, loadImage: false) }
        .disabled(!create.canUse(item))
      Button("Rerun with New Seed") { use(item, newSeed: true) }
        .disabled(!create.canUse(item))
      Button(item.isVideo ? "Copy First Frame" : "Copy Image") { Task { await history.copyImage(item) } }
        .disabled(!item.hasImage)
      Button("Copy Prompt") { copy(item.sidecar.prompt) }
        .disabled(item.isEntry)
      Button("Copy Seed") { copy(String(item.sidecar.seed)) }
        .disabled(item.isEntry)
      Button(item.isVideo ? "Export Video…" : "Export PNG…") { export([item]) }
        .disabled(!item.hasImage)
      Button("Save to Photos") { saveToPhotos([item]) }
        .disabled(!item.hasImage)
      ShareItem(exports: shareExports([item]), anchor: ShareAnchor.historyCell(item.tensorId))
      Divider()
      Button("Open in Edit") {
        Task { await edit.open(item) }
        navigation.section = .edit
      }
      .disabled(item.isVideo || !item.hasImage)
      MaskMenu(item: item, undoManager: undoManager)
      if item.isVideo {
        Divider()
        Button("Add to Timeline") { addToTimeline([item]) }
          .disabled(item.isImported)
          .help(item.isImported ? HistoryItem.notInVideoEditor : "")
        Button("Upscale…") { upscaling = item }
          .disabled(item.isImported)
          .help(item.isImported ? HistoryItem.notUpscaled : "")
      }
      Divider()
      ratingMenu(items)
        .disabled(item.isEntry)
      Divider()
      Button("Delete", role: .destructive) { pendingDelete = [item] }
    }
  }

  /// The items with something to share (an input entry with an empty canvas has none), as
  /// exports that write their files only when a share target asks.
  private func shareExports(_ items: [HistoryItem]) -> [PNGExport] {
    items.filter(\.hasImage).map(history.dragExport)
  }

  /// Rating: a check on the items' rating when they share one.
  private func ratingMenu(_ items: [HistoryItem]) -> some View {
    let ratings = Set(items.map(history.rating(of:)))
    return Menu("Rating") {
      ForEach(0...5, id: \.self) { stars in
        Toggle(
          stars == 0 ? "None" : StarRating.text(stars),
          isOn: Binding(
            get: { ratings == [stars] }, set: { _ in history.setRating(stars, for: items) }))
          .keyboardShortcut(KeyEquivalent(Character(String(stars))), modifiers: [])
      }
    }
  }

  /// Selects the images the marquee touches.
  private var marqueeGesture: some Gesture {
    DragGesture(minimumDistance: 4, coordinateSpace: .named(Self.gridSpace))
      .onChanged { drag in
        let rect = CGRect(
          x: min(drag.startLocation.x, drag.location.x),
          y: min(drag.startLocation.y, drag.location.y),
          width: abs(drag.location.x - drag.startLocation.x),
          height: abs(drag.location.y - drag.startLocation.y))
        marquee = rect
        let hit = filtered.filter { frames[$0.tensorId]?.intersects(rect) == true }
        selection = Set(hit.map(\.tensorId))
        anchor = hit.first?.tensorId
        gridFocused = true
      }
      .onEnded { _ in marquee = nil }
  }

  private func selectOnly(_ id: Int64?) {
    selection = id.map { [$0] } ?? []
    anchor = id
  }

  /// A click (or arrow) on one image: selects it and makes it the current step, on the canvas, so
  /// the next run follows it.
  private func pick(_ item: HistoryItem) {
    selectOnly(item.tensorId)
    picks += 1
    create.show(item)
  }

  /// ⌘-click: adds or removes one image.
  private func toggle(_ id: Int64) {
    if selection.remove(id) == nil { selection.insert(id) }
    anchor = id
    picks += 1
    gridFocused = true
  }

  /// ⇧-click: adds the images from the anchor to `id`.
  private func extend(to id: Int64) {
    let items = filtered
    guard let from = items.firstIndex(where: { $0.tensorId == anchor }),
          let to = items.firstIndex(where: { $0.tensorId == id })
    else { return selectOnly(id) }
    selection.formUnion(items[min(from, to)...max(from, to)].map(\.tensorId))
    picks += 1
    gridFocused = true
  }

  private func moveSelection(by offset: Int, extending: Bool) {
    let items = filtered
    guard !items.isEmpty else { return }
    let index = items.firstIndex { $0.tensorId == anchor } ?? 0
    let next = items[min(max(index + offset, 0), items.count - 1)]
    if extending {
      selection.insert(next.tensorId)
      anchor = next.tensorId
    } else {
      pick(next)
    }
    // Quick Look follows the selection while it's open, for videos.
    if quickLookURL != nil {
      quickLookURL = nil
      if let item = fullSizeItem, item.isVideo { quickLook(item) }
    }
  }

  /// How far an arrow key moves the selection: a row in the grid, one step in the graph.
  private func offset(for key: KeyEquivalent) -> Int {
    let rows = layout == .graph ? 1 : columns
    return switch key {
    case .leftArrow: -1
    case .rightArrow: 1
    case .upArrow: -rows
    default: rows
    }
  }

  /// The selected item Space and ⌘Y open: the anchor.
  private var fullSizeItem: HistoryItem? {
    history.items.first { $0.tensorId == anchor && selection.contains($0.tensorId) }
  }

  /// Space: an image opens in the full-size viewer Create uses for ⌘Y, which Space closes again; a
  /// video, which that viewer can't play, in Quick Look.
  private func showFullSize() {
    if quickLookURL != nil {
      quickLookURL = nil
      return
    }
    guard let item = fullSizeItem else { return }
    if item.isVideo { quickLook(item) } else { viewingImage = item.tensorId }
  }

  /// A video in Quick Look.
  private func quickLook(_ item: HistoryItem) {
    Task {
      // A folder of its own: the file keeps its name, and removing it can't hit a later preview.
      let file = TemporaryFiles.newFolder(in: .quickLook).appendingPathComponent(history.fileName(for: item))
        .appendingPathExtension(item.isVideo ? item.videoExtension : "png")
      if item.isVideo {
        guard (try? await history.exportVideo(item, to: file)) != nil else { return }
      } else {
        guard let data = try? await history.pngData(item), (try? data.write(to: file)) != nil
        else { return }
      }
      guard anchor == item.tensorId else { return Self.removeQuickLookFile(file) }
      quickLookURL = file
    }
  }

  private static func removeQuickLookFile(_ file: URL) {
    try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
  }

  private func copy(_ text: String) {
    Clipboard.copy(text)
  }

  private var modelNames: [String] {
    Array(Set(history.items.map(\.sidecar.model))).sorted()
  }

  private func use(_ item: HistoryItem, newSeed: Bool, loadImage: Bool = true) {
    // An input entry has no settings: opening it puts its canvas and moodboard back.
    if item.isEntry, loadImage, !newSeed {
      create.restore(entry: item)
      navigation.section = .create
      return
    }
    guard create.canUse(item) else { return }
    // Opening a clip shows the clip, as the strip does, not the still it was made from; a rerun
    // still needs that input to generate from.
    create.use(
      item, newSeed: newSeed, loadImage: loadImage, restoreInput: newSeed || !item.isVideo,
      undoManager: undoManager)
    navigation.section = .create
  }

  /// Adds the images to Photos as PNGs carrying their settings, like Export.
  private func saveToPhotos(_ items: [HistoryItem]) {
    Task {
      do {
        var pngs: [Data] = []
        var videos: [URL] = []
        for item in items {
          if item.isVideo {
            videos.append(try await history.videoFile(for: item))
          } else {
            pngs.append(try await history.pngData(item))
          }
        }
        try await PhotoLibrary.save(pngs, videos: videos)
      } catch {
        deleteError = error.localizedDescription
      }
    }
  }

  /// One clip: the export sheet (as it is, or upscaled). One image: a save panel. Several: a
  /// folder, each named like a single export.
  private func export(_ items: [HistoryItem]) {
    if items.count == 1, let item = items.first, item.isVideo {
      exportingVideo = item
    } else if items.count == 1, let item = items.first {
      let history = history
      fileDialogs.save = FileDialogs.Save(
        file: ExportedFile(type: .png) { try await history.pngData(item) },
        name: history.fileName(for: item) + ".png"
      ) { result in
        if case .failure(let error) = result { deleteError = error.localizedDescription }
      }
    } else {
      fileDialogs.open = FileDialogs.Open(
        types: [.folder], confirmation: "Export",
        message: "Choose a folder for \(items.count) files: images as PNG, videos as MP4."
      ) { urls in
        guard let folder = urls.first else { return }
        let destinations = items.map { item in
          (
            item,
            Self.unusedURL(
              in: folder, name: history.fileName(for: item), extension: item.isVideo ? item.videoExtension : "png")
          )
        }
        Task {
          let access = folder.startAccessingSecurityScopedResource()
          defer { if access { folder.stopAccessingSecurityScopedResource() } }
          do {
            for (item, url) in destinations {
              if item.isVideo {
                try await history.exportVideo(item, to: url)
              } else {
                try await history.exportPNG(item, to: url)
              }
            }
          } catch {
            deleteError = error.localizedDescription
          }
        }
      }
    }
  }

  /// Asks where to save `item` upscaled, then queues the export.
  private func queueUpscaledExport(_ item: HistoryItem, _ upscale: TimelineUpscale) {
    let history = history, create = create
    let name = "\(history.fileName(for: item)) \(ClipUpscale.fileLabel(upscale.factor))"
    fileDialogs.save = FileDialogs.Save(
      // An empty file holds the place until the export replaces it.
      file: ExportedFile(type: .mpeg4Movie) { Data() }, name: name + ".mp4"
    ) { result in
      guard case .success(let url) = result else { return }
      Task {
        do {
          let composition = try await TimelineComposition.make(clip: item, history: history)
          create.queue(
            TimelineExportJob(
              composition: composition, upscale: upscale, title: history.fileName(for: item),
              destination: url))
        } catch {
          deleteError = error.localizedDescription
        }
      }
    }
  }

  /// `name.png` in `folder`, or `name 2.png`, … when that's taken.
  private static func unusedURL(in folder: URL, name: String, extension ext: String) -> URL {
    var url = folder.appendingPathComponent(name).appendingPathExtension(ext)
    var n = 2
    while FileManager.default.fileExists(atPath: url.path) {
      url = folder.appendingPathComponent("\(name) \(n)").appendingPathExtension(ext)
      n += 1
    }
    return url
  }

  /// Appends videos to the timeline on screen in the Video Editor (a new one when there's none).
  private func addToTimeline(_ items: [HistoryItem]) {
    timelines.append(items, undoManager: undoManager)
  }

  private func delete(_ items: [HistoryItem]) {
    pendingDelete = nil
    Task {
      do {
        try await create.deleteHistoryItems(items)
      } catch {
        deleteError = error.localizedDescription
      }
      selectOnly(history.currentItem?.tensorId ?? filtered.first?.tensorId)
    }
  }
}

/// History's delete confirmation, shared with Create's strip and canvas so a delete asks the same
/// way wherever it starts: confirming calls `delete` with the items.
struct HistoryDeleteConfirmation: ViewModifier {
  @Environment(HistoryStore.self) private var history
  @Environment(TimelineStore.self) private var timelines
  @Binding var pending: [HistoryItem]?
  let delete: ([HistoryItem]) -> Void

  func body(content: Content) -> some View {
    content.confirmationDialog(
      pending?.count ?? 0 > 1
        ? "Delete \(pending?.count ?? 0) items from the project?"
        : pending?.first?.isVideo == true
        ? "Delete this video from the project?" : "Delete this image from the project?",
      isPresented: Binding(
        get: { pending != nil }, set: { if !$0 { pending = nil } }),
      presenting: pending
    ) { items in
      Button("Delete", role: .destructive) { delete(items) }
      Button("Cancel", role: .cancel) { pending = nil }
    } message: { items in
      Text("\(items.count > 1 ? "They and their" : items.first?.isVideo == true ? "The video and its" : "The image and its") settings are removed from “\(history.project.name)”\(timelineNote(items)). This can't be undone.")
    }
  }

  /// ", and from the timeline “Timeline 1”" when deleting takes clips off timelines.
  private func timelineNote(_ items: [HistoryItem]) -> String {
    let names = Set(items.filter(\.isVideo).flatMap { timelines.timelines(using: $0.tensorId) }.map(\.name))
    guard !names.isEmpty else { return "" }
    let list = names.sorted().map { "“\($0)”" }.formatted(.list(type: .and))
    return ", and from the timeline\(names.count > 1 ? "s" : "") \(list)"
  }
}

extension View {
  /// Asks before deleting `pending` from the project, as History does (`HistoryDeleteConfirmation`).
  func historyDeleteConfirmation(_ pending: Binding<[HistoryItem]?>, delete: @escaping ([HistoryItem]) -> Void) -> some View {
    modifier(HistoryDeleteConfirmation(pending: pending, delete: delete))
  }
}

/// The inspector when several images are selected.
struct HistorySelectionDetail: View {
  @Environment(HistoryStore.self) private var history
  var items: [HistoryItem]
  var export: () -> Void
  var delete: () -> Void
  var saveToPhotos: () -> Void = {}

  var body: some View {
    Form {
      Section {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 64), spacing: 6)], spacing: 6) {
          ForEach(items.prefix(24)) { item in
            Color.clear
              .aspectRatio(1, contentMode: .fit)
              .overlay { Thumbnail(item: item) }
              .clipShape(.rect(cornerRadius: 4))
          }
        }
        Text("\(items.count) selected")
          .foregroundStyle(.secondary)
        LabeledContent("Rating") {
          let ratings = Set(items.map(history.rating(of:)))
          StarRating(stars: ratings.count == 1 ? ratings.first ?? 0 : 0) {
            history.setRating($0, for: items)
          }
        }
        ButtonRow {
          Button("Copy Images") { Task { await history.copyImages(items) } }
          Button("Export…", action: export)
          ShareItem(exports: items.filter(\.hasImage).map(history.dragExport))
        }
        ButtonRow {
          Button("Save to Photos", action: saveToPhotos)
          Button("Delete", role: .destructive, action: delete)
        }
      }
    }
    .formStyle(.grouped)
  }
}

/// A LoRA an entry was made with, as the History detail panel lists it.
nonisolated struct HistoryLoRA: Equatable {
  var file: String
  /// The LoRA library's name for it, or the file name when no list on this device names it (an
  /// entry made on a server, or from a LoRA since removed).
  var name: String
  var weight: Double
  var isInstalled: Bool

  /// The LoRAs in a step's settings dump. Read from the dump rather than the sidecar's own
  /// fields because every step, made here or imported from a Draw Things project, gets its
  /// dump from the project row (`ProjectMapping.dump(of:)`), which keeps the node's LoRAs.
  /// Only this device's library names them: History shows what this device can use, as the
  /// model row does.
  static func rows(of configuration: [String: JSONValue], installed: [ModelLibrary.LoRA]) -> [HistoryLoRA] {
    guard case .array(let entries)? = configuration["loras"] else { return [] }
    return entries.compactMap { entry in
      guard case .object(let fields) = entry, case .string(let file)? = fields["file"], !file.isEmpty
      else { return nil }
      let lora = installed.first { $0.file == file }
      return HistoryLoRA(
        file: file, name: lora?.name ?? file, weight: fields["weight"]?.doubleValue ?? 1,
        isInstalled: lora?.isDownloaded == true)
    }
  }
}

struct HistoryDetail: View {
  @Environment(CreateModel.self) private var create
  @Environment(ModelLibrary.self) private var library
  @Environment(HistoryStore.self) private var history
  @Environment(TimelineStore.self) private var timelines
  @Environment(\.undoManager) private var undoManager
  var item: HistoryItem
  var use: () -> Void
  var rerun: () -> Void
  var export: () -> Void
  var delete: () -> Void
  var saveToPhotos: () -> Void = {}
  var upscale: () -> Void = {}

  var body: some View {
    let sidecar = item.sidecar
    Form {
      Section {
        if item.isVideo {
          ClipPlayer(item: item)
            .frame(maxWidth: .infinity)
            .frame(height: 260)
        } else {
          Thumbnail(item: item, half: false, fill: false)
            .frame(maxWidth: .infinity)
            .frame(height: 260)
        }
        ButtonRow {
          Button("Use Settings", action: use)
          Button("Rerun with New Seed", action: rerun)
        }
        .disabled(!create.canUse(item))
        LabeledContent("Rating") {
          StarRating(stars: history.rating(of: item)) { history.setRating($0, for: [item]) }
        }
        .disabled(item.isEntry)
        if !item.isImported, !create.models.contains(where: { $0.file == sidecar.model }) {
          Label("\(sidecar.model) isn't downloaded.", systemImage: "exclamationmark.triangle")
            .font(.caption).foregroundStyle(.secondary)
        }
        ButtonRow {
          Button(item.isVideo ? "Copy Frame" : "Copy Image") { Task { await history.copyImage(item) } }
          Button(item.isVideo ? "Export Video…" : "Export PNG…", action: export)
          ShareItem(exports: [history.dragExport(item)])
        }
        .disabled(!item.hasImage)
        ButtonRow {
          Button("Save to Photos", action: saveToPhotos)
            .disabled(!item.hasImage)
          Button("Delete", role: .destructive, action: delete)
        }
        if item.isVideo {
          ButtonRow {
            Button("Add to Timeline") { timelines.append([item], undoManager: undoManager) }
              .disabled(item.isImported)
              .help(item.isImported ? HistoryItem.notInVideoEditor : "Add the video to the end of the timeline open in the Video Editor")
            Button("Upscale…", action: upscale)
              .disabled(item.isImported)
              .help(
                item.isImported
                  ? HistoryItem.notUpscaled : "Make a sharper, larger copy of the video with FlashVSR+, ReCaVSR, Kandinsky VSR, H3, SeedVR2 or Apple Super Resolution")
          }
        }
      }
      if let title = item.entryTitle {
        Section("Input") {
          LabeledContent("Kind", value: title)
          LabeledContent("Canvas", value: item.hasImage ? "\(sidecar.width) × \(sidecar.height) frame" : "Empty")
          LabeledContent("Mask", value: item.entryMask?.mayHavePaint == true ? "Painted" : "None")
          LabeledContent(
            "Moodboard",
            value: item.entryMoodboard.isEmpty
              ? "Empty"
              : item.entryMoodboard.map { "\(Int(($0.weight * 100).rounded()))%" }.joined(separator: ", "))
          LabeledContent("Created", value: sidecar.createdAt.formatted(date: .abbreviated, time: .shortened))
        }
      } else {
        Section("Prompt") {
          Text(sidecar.prompt).textSelection(.enabled)
          if !sidecar.negativePrompt.isEmpty {
            LabeledContent("Negative") { Text(sidecar.negativePrompt).textSelection(.enabled) }
          }
        }
        Section("Settings") {
          LabeledContent("Model", value: item.isImported ? "None (imported video)" : modelName(sidecar.model))
          LabeledContent("LoRAs") {
            let loras = HistoryLoRA.rows(of: sidecar.configuration, installed: library.loras)
            if loras.isEmpty {
              Text("None")
            } else {
              VStack(alignment: .trailing, spacing: 4) {
                ForEach(Array(loras.enumerated()), id: \.offset) { _, lora in
                  VStack(alignment: .trailing, spacing: 0) {
                    HStack(spacing: 6) {
                      Text(lora.name).lineLimit(1).truncationMode(.middle)
                      Text(lora.weight, format: .number.precision(.fractionLength(0...2)))
                        .monospacedDigit()
                    }
                    if !lora.isInstalled {
                      Text("Not installed").font(.caption).foregroundStyle(.secondary)
                    }
                  }
                  .help(lora.file)
                }
              }
              .textSelection(.enabled)
            }
          }
          LabeledContent("Size", value: "\(sidecar.width) × \(sidecar.height)")
          if let clip = item.clip {
            LabeledContent("Length", value: ClipBadge.length(clip))
          }
          LabeledContent("Seed") { Text(String(sidecar.seed)).textSelection(.enabled) }
          LabeledContent("Steps", value: "\(sidecar.steps)")
          LabeledContent("Guidance", value: sidecar.guidanceScale.formatted())
          LabeledContent("Shift", value: sidecar.shift.formatted())
          LabeledContent("Sampler", value: sidecar.sampler)
          LabeledContent(
            "Resolution-dependent shift", value: sidecar.resolutionDependentShift ? "On" : "Off")
          LabeledContent("Hires fix", value: sidecar.hiresFix ? "On" : "Off")
          LabeledContent(
            "Created",
            value: sidecar.createdAt.formatted(date: .abbreviated, time: .shortened))
          LabeledContent(
            "Duration", value: Duration.seconds(sidecar.durationSeconds).formatted(.units(width: .abbreviated, fractionalPart: .show(length: 1))))
          LabeledContent("Timings") {
            Text(sidecar.timings.map { $0.lines.joined(separator: "\n") } ?? "Not recorded")
              .multilineTextAlignment(.trailing)
              .textSelection(.enabled)
          }
        }
      }
    }
    .formStyle(.grouped)
  }

  private func modelName(_ file: String) -> String {
    create.models.first { $0.file == file }?.name ?? file
  }
}

/// Five stars to click: a star sets that rating, the current rating's star clears it.
struct StarRating: View {
  var stars: Int
  var set: (Int) -> Void

  var body: some View {
    HStack(spacing: 2) {
      ForEach(1...5, id: \.self) { n in
        Button {
          set(n == stars ? 0 : n)
        } label: {
          Image(systemName: n <= stars ? "star.fill" : "star")
            .foregroundStyle(n <= stars ? Color.yellow : Color.secondary)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(n == stars ? "Clear the rating" : "Rate \(Self.text(n))")
        .accessibilityLabel(n == 1 ? "1 star" : "\(n) stars")
      }
    }
    .accessibilityElement(children: .contain)
    .accessibilityValue(stars == 0 ? "Unrated" : "\(stars) of 5 stars")
  }

  /// "★★★".
  static func text(_ stars: Int) -> String {
    String(repeating: "★", count: stars)
  }
}

/// An image's rating in grids and graph rows.
struct RatingBadge: View {
  let stars: Int
  /// Without the dark capsule grids draw over images.
  var plain = false

  var body: some View {
    let label = Text(StarRating.text(stars))
      .font(.caption2)
      .foregroundStyle(.yellow)
      .help(stars == 1 ? "Rated 1 star" : "Rated \(stars) stars")
      .accessibilityLabel(stars == 1 ? "Rated 1 star" : "Rated \(stars) stars")
    if plain {
      label
    } else {
      label
        .padding(.horizontal, 5)
        .padding(.vertical, 2)
        .background(.black.opacity(0.55), in: .capsule)
    }
  }
}

/// A clip's mark in grids: a film icon and how long it plays (a speaker when it has sound).
struct ClipBadge: View {
  let clip: ClipInfo

  var body: some View {
    HStack(spacing: 3) {
      Image(systemName: "film")
      Text(clip.duration.formatted(.number.precision(.fractionLength(1))) + "s")
      if clip.audioId != nil { Image(systemName: "speaker.wave.2.fill") }
    }
    .font(.caption2.monospacedDigit())
    .padding(.horizontal, 5)
    .padding(.vertical, 2)
    .background(.black.opacity(0.55), in: .capsule)
    .foregroundStyle(.white)
    .help(Self.length(clip))
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(Self.length(clip))
  }

  /// "5.0 seconds, 121 frames at 24 fps, with sound".
  static func length(_ clip: ClipInfo) -> String {
    let seconds = clip.duration.formatted(.number.precision(.fractionLength(1)))
    let fps = clip.framesPerSecond.formatted(.number.precision(.fractionLength(0...2)))
    return "\(seconds) seconds, \(clip.frameCount) frames at \(fps) fps"
      + (clip.audioId != nil || clip.media?.hasAudio == true ? ", with sound" : "")
  }
}

/// A clip in grids: its first frame; on the Mac, moving the pointer across it scrubs through the
/// frames.
struct ClipThumbnail: View {
  let item: HistoryItem
  /// The small grid preview, or the full-size one.
  var half = true
  @State private var shown: Int?

  var body: some View {
    var frame = item
    if let clip = item.clip, let shown, clip.frames.indices.contains(shown) {
      frame.previewId = clip.previewId(shown)
    }
    return Thumbnail(item: frame, half: half)
      .onContinuousHover { phase in
        guard let count = item.clip?.frames.count, count > 1 else { return }
        switch phase {
        case .active(let location):
          // The width maps onto the frames, through the thumbnail's own coordinates.
          shown = min(max(Int(location.x / max(width, 1) * Double(count)), 0), count - 1)
        case .ended:
          shown = nil
        }
      }
      .onGeometryChange(for: Double.self) { $0.size.width } action: { width = $0 }
  }

  @State private var width: Double = 1
}

/// A History image full size in `ImageViewer`, the viewer Create's Show Image Full Size (⌘Y) uses:
/// at full detail when its step has layers finer than the image (`HistoryStore.fullDetailImage`),
/// else the image. A video shows its first frame. The arrow keys go to `arrow`.
private struct HistoryImageViewer: View {
  let tensorId: Int64?
  let arrow: (KeyEquivalent) -> KeyPress.Result
  @Environment(HistoryStore.self) private var history
  @State private var image: CGImage?
  @State private var shown: Int64?

  var body: some View {
    // A full-resolution image can take seconds to decode: a spinner shows until it's the one asked for.
    ImageViewer(
      image: image, imageID: shown, loaded: tensorId == nil || shown == tensorId, accessibilityLabel: "Image, full size",
      emptyTitle: "No Image", arrow: arrow
    )
    // Kept from the last image while the next loads or the sheet closes, so it doesn't empty.
    .task(id: tensorId) {
      guard let tensorId else { return }
      guard let item = history.item(tensorId: tensorId) else {
        (image, shown) = (nil, tensorId)
        return
      }
      let full: CGImage? = if let detailed = await history.fullDetailImage(tensorId: tensorId) {
        detailed
      } else {
        await history.image(for: item)
      }
      guard !Task.isCancelled else { return }
      image = full
      shown = tensorId
    }
  }
}

/// A step's JPEG preview from the project, loaded off the main thread.
/// The accent ring around a selected or current image. With a grey accent (Graphite) it has a line
/// of the window's colour inside it: the ring is then the colour of an empty step's tile.
struct SelectionRing: View {
  var shown: Bool
  var cornerRadius: CGFloat
  var lineWidth: CGFloat
  @Environment(\.self) private var environment

  var body: some View {
    RoundedRectangle(cornerRadius: cornerRadius)
      .strokeBorder(Color.accentColor, lineWidth: shown ? lineWidth : 0)
    RoundedRectangle(cornerRadius: max(cornerRadius - lineWidth, 0))
      .inset(by: lineWidth)
      .strokeBorder(.background, lineWidth: shown && accentIsGrey ? lineWidth / 2 : 0)
  }

  private var accentIsGrey: Bool {
    let accent = Color.accentColor.resolve(in: environment)
    return max(accent.red, accent.green, accent.blue) - min(accent.red, accent.green, accent.blue) < 0.08
  }
}

struct Thumbnail: View {
  @Environment(HistoryStore.self) private var history
  var item: HistoryItem
  /// The small grid preview, or the full-size one.
  var half = true
  var fill = true
  @State private var image: CGImage?

  var body: some View {
    ZStack {
      if fill { Color.quaternaryLabel }
      if let image {
        Image(decorative: image, scale: 1)
          .resizable()
          .interpolation(.high)
          .aspectRatio(contentMode: fill ? .fill : .fit)
      }
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(item.accessibilityDescription)
    .accessibilityAddTraits(.isImage)
    // A sketch's tile is redrawn as it's drawn on (`HistoryStore.saveSketch`).
    .task(id: "\(item.previewId)#\(half)#\(history.thumbnailRevisions[item.previewId] ?? 0)") {
      image = await history.thumbnail(for: item, half: half)
    }
  }
}

/// The current project, with switching, New Project…, Rename…, Delete… and Compact….
struct ProjectMenu: View {
  @Environment(HistoryStore.self) private var history
  @Environment(CreateModel.self) private var create
  @State private var naming: Naming?
  @State private var error: (title: String, message: String)?
  @State private var editingOutput = false
  /// The project Delete… asks about, while it asks.
  @State private var deleting: String?

  enum Naming: Identifiable {
    case new(suggested: String), rename(current: String)
    var id: String { title }
    var title: String {
      if case .new = self { "New Project" } else { "Rename Project" }
    }
    var initialName: String {
      switch self {
      case .new(let suggested): suggested
      case .rename(let current): current
      }
    }
  }

  var body: some View {
    Menu {
      ForEach(history.projectNames, id: \.self) { project in
        Toggle(
          project,
          isOn: Binding(
            get: { project == history.project.name },
            set: { if $0 { open(project) } }))
      }
      Divider()
      Button("New Project…") { naming = .new(suggested: history.availableName()) }
      Button("Rename “\(history.project.name)”…") { naming = .rename(current: history.project.name) }
      Button("Delete “\(history.project.name)”…", role: .destructive) { deleting = history.project.name }
        .disabled(!history.isLoaded)
      Button("Compact “\(history.project.name)”…") { create.showsCompactProject = true }
        .disabled(!history.isLoaded)
      Button("Output Folder…") { editingOutput = true }
      Button(Finder.showTitle) {
        Finder.reveal([history.project.url])
      }
    } label: {
      Label(history.project.name, systemImage: "folder")
        .labelStyle(.titleAndIcon)
    }
    .help("Project: images are saved to the current project")
    // A sheet rather than an alert with a text field: the alert showed an empty field and put
    // keyboard focus on Cancel.
    .sheet(item: $naming) { naming in
      ProjectNameSheet(naming: naming) { commit(naming, name: $0) }
    }
    .debugPresents(
      "newProject",
      Binding(get: { naming != nil }, set: { if $0 { naming = .new(suggested: history.availableName()) } }))
    .debugPresents("projectOutput", $editingOutput)
    .sheet(isPresented: $editingOutput) {
      ProjectOutputSheet(projectName: history.project.name, output: history.output) {
        history.setOutput($0)
      }
    }
    .confirmationDialog(
      "Delete “\(deleting ?? "")”?",
      isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
      titleVisibility: .visible,
      presenting: deleting
    ) { name in
      // Read live: a job queued while the dialog is open is cancelled too (`deleteProject`).
      Button(ProjectDeletion.confirmTitle(jobCount: create.jobs(in: name).count), role: .destructive) { delete(name) }
      Button("Cancel", role: .cancel) {}
    } message: { name in
      Text(deleteMessage(name))
    }
    .debugPresents(
      "deleteProject",
      Binding(get: { deleting != nil }, set: { if $0 { deleting = history.project.name } }))
    .alert(
      error?.title ?? "",
      isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } }),
      actions: { Button("OK") { error = nil } },
      message: { Text(error?.message ?? "") })
  }

  /// What deleting `name` does: where its files go, which project opens in its place, and that
  /// its jobs in the queue are cancelled. Other projects' jobs carry on into their own.
  private func deleteMessage(_ name: String) -> String {
    let isCurrent = name == history.project.name
    let count = isCurrent ? history.items.count(where: { !$0.isEntry }) : 0
    let contents = count == 0 ? "" : count == 1 ? ", with its 1 image or video," : ", with its \(count) images and videos,"
    #if os(macOS)
      var parts = ["The project file\(contents) moves to the Trash."]
    #else
      var parts = ["The project\(contents) is deleted. This can't be undone."]
    #endif
    if isCurrent {
      let next = history.projectToOpen(afterDeleting: name)
      parts.append(
        history.projectNames.contains(next) ? "“\(next)” opens in its place." : "A new project, “\(next)”, opens in its place.")
    }
    let jobs = create.jobs(in: name)
    let waiting = jobs.count { $0.status == .waiting }
    if let sentence = ProjectDeletion.jobsMessage(project: name, running: jobs.count - waiting, waiting: waiting) {
      parts.append(sentence)
    }
    return parts.joined(separator: " ")
  }

  private func delete(_ name: String) {
    Task {
      do {
        try await create.deleteProject(name)
      } catch {
        self.error = ("Couldn't delete the project", error.localizedDescription)
      }
    }
  }

  /// Switches projects, the canvas image remembering its mask first: it's in the project going.
  private func open(_ project: String) {
    create.rememberCanvasMask()
    Task { await history.open(project) }
  }

  private func commit(_ kind: Naming, name: String) {
    let name = name.trimmingCharacters(in: .whitespaces)
    guard HistoryStore.isValidName(name) else { return }
    // A rename changes the project's name, a switch the project: either way, first.
    create.rememberCanvasMask()
    Task {
      switch kind {
      case .new:
        // A name that's taken, or still being deleted, gets a number (`availableName`).
        await history.open(history.availableName(name))
      case .rename:
        do {
          // What's queued for it follows as the files move (`HistoryStore.didRenameProject`).
          try await history.renameCurrent(to: name)
        } catch {
          self.error = ("Couldn't rename the project", error.localizedDescription)
        }
      }
    }
  }
}

/// The current project's output folder: whether its new images are saved there, and where. Each
/// follows Settings until the project sets its own.
private struct ProjectOutputSheet: View {
  let projectName: String
  let output: ProjectOutput
  let commit: (ProjectOutput) -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var saves: Bool?
  @State private var hasFolder = false
  @State private var folder = ""
  @State private var choosing = false

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Output Folder for “\(projectName)”").font(.headline)
      Form {
        Picker("Save generated images", selection: $saves) {
          Text("As in Settings (\(AppSettings.savesToOutputFolder ? "On" : "Off"))").tag(Bool?.none)
          Divider()
          Text("On").tag(Bool?.some(true))
          Text("Off").tag(Bool?.some(false))
        }
        Toggle("Use a different folder for this project", isOn: $hasFolder)
        LabeledContent("Folder") {
          HStack {
            #if os(macOS)
              TextField("Path", text: $folder, prompt: Text(AppSettings.outputFolder))
                .labelsHidden()
                .disabled(!hasFolder)
            #else
              // As in Settings: a typed path means nothing outside the app's own folders.
              Text(FolderSetting.location(of: hasFolder && !folder.isEmpty ? folder : AppSettings.outputFolder))
                .lineLimit(2)
                .truncationMode(.middle)
                .multilineTextAlignment(.trailing)
            #endif
            Button("Choose…") { choosing = true }
              .disabled(!hasFolder)
          }
        }
      }
      .formStyle(.grouped)
      #if os(iOS)
        // A grouped Form is a scrolling list with no height of its own to fit a sheet to.
        .frame(idealHeight: 250)
      #endif
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.folder]) { result in
          if case .success(let url) = result {
            FolderBookmarks.remember(url)
            folder = url.path
          }
        }
      HStack {
        Spacer()
        Button("Cancel", role: .cancel) { dismiss() }
          .keyboardShortcut(.cancelAction)
        Button("Save", action: confirm)
          .keyboardShortcut(.defaultAction)
          .disabled(hasFolder && trimmedFolder.isEmpty)
      }
    }
    .sheetPadding()
    .sheetFrame(width: 520)
    .onAppear {
      saves = output.saves
      hasFolder = output.folder != nil
      folder = output.folder ?? ""
    }
  }

  private var trimmedFolder: String { folder.trimmingCharacters(in: .whitespaces) }

  private func confirm() {
    dismiss()
    commit(ProjectOutput(saves: saves, folder: hasFolder ? trimmedFolder : nil))
  }
}

/// Names a new project or renames the current one. Opens with the name filled in and selected,
/// and Return confirms.
private struct ProjectNameSheet: View {
  let naming: ProjectMenu.Naming
  let commit: (String) -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var name = ""
  @FocusState private var nameFocused: Bool

  private var isNew: Bool {
    if case .new = naming { true } else { false }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text(naming.title).font(.headline)
      TextField("Name", text: $name)
        .focused($nameFocused)
        .onSubmit(confirm)
      HStack {
        Spacer()
        Button("Cancel", role: .cancel) { dismiss() }
          .keyboardShortcut(.cancelAction)
        Button(isNew ? "Create" : "Rename", action: confirm)
          .keyboardShortcut(.defaultAction)
          .disabled(!HistoryStore.isValidName(name))
      }
    }
    .sheetPadding()
    .sheetFrame(width: 320)
    .onAppear {
      name = naming.initialName
      nameFocused = true
    }
  }

  private func confirm() {
    guard HistoryStore.isValidName(name) else { return }
    dismiss()
    commit(name)
  }
}

/// History's graph lanes, laid out as `git log --graph` does: rows newest first, each image in a
/// lane whose line runs down to the image it follows, where the lines of the images following
/// the same one meet.
struct HistoryGraph {
  struct Row {
    var column: Int
    /// Lanes whose line ends at this image: the images following it, above.
    var incoming: [Int]
    /// Lanes passing by.
    var through: [Int]
    /// Whether a line leaves this image downward, to the one it follows.
    var continues: Bool
  }

  private(set) var rows: [Row] = []
  private(set) var lanes = 1

  init(items: [HistoryItem], parent: (HistoryItem) -> HistoryItem?) {
    // The image each lane is waiting for, by tensor; nil while the lane is free.
    var open: [Int64?] = []
    for item in items {
      let incoming = open.indices.filter { open[$0] == item.tensorId }
      let column = incoming.first ?? open.firstIndex { $0 == nil } ?? open.count
      if column == open.count { open.append(nil) }
      let through = open.indices.filter { open[$0] != nil && !incoming.contains($0) }
      for lane in incoming { open[lane] = nil }
      let next = parent(item)?.tensorId
      open[column] = next
      while let last = open.last, last == nil { open.removeLast() }
      rows.append(Row(column: column, incoming: incoming, through: through, continues: next != nil))
      lanes = max(lanes, column + 1, (through.max() ?? 0) + 1, (incoming.max() ?? 0) + 1)
    }
  }
}

/// A row of History's graph: the lanes, then the thumbnail, prompt, model and time.
struct HistoryGraphRow: View {
  @Environment(CreateModel.self) private var create
  var item: HistoryItem
  var row: HistoryGraph.Row
  var lanes: Int
  var isCurrent: Bool
  var isSelected: Bool
  var stars = 0

  private static let height: CGFloat = 60
  private static let laneWidth: CGFloat = 14
  private static let colors: [Color] = [.blue, .orange, .green, .pink, .purple, .teal, .yellow, .red]

  var body: some View {
    let sidecar = item.sidecar
    HStack(spacing: 10) {
      Canvas { context, size in draw(in: &context, size: size) }
        .frame(width: CGFloat(min(lanes, 16)) * Self.laneWidth, height: Self.height)
      Thumbnail(item: item)
        .frame(width: 48, height: 48)
        .clipShape(.rect(cornerRadius: 4))
      VStack(alignment: .leading, spacing: 2) {
        Text(sidecar.prompt.isEmpty ? "No prompt" : sidecar.prompt)
          .lineLimit(2)
        Text(
          [
            item.isImported ? "Imported" : modelName(sidecar.model),
            item.clip.map { "Video, " + $0.duration.formatted(.number.precision(.fractionLength(1))) + " s" },
            sidecar.createdAt.formatted(date: .abbreviated, time: .shortened),
          ].compactMap(\.self).joined(separator: " · "))
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }
      Spacer(minLength: 0)
      if item.isEntry { EntryBadge(item: item) }
      if stars > 0 { RatingBadge(stars: stars, plain: true) }
      if isCurrent {
        Text("Current")
          .font(.caption)
          .foregroundStyle(.secondary)
          .help("The next image follows this one")
      }
    }
    .padding(.horizontal, 12)
    .frame(height: Self.height)
    .background(isSelected ? Color.accentColor.opacity(0.18) : .clear)
  }

  private func draw(in context: inout GraphicsContext, size: CGSize) {
    let middle = size.height / 2
    func x(_ lane: Int) -> CGFloat { Self.laneWidth * (CGFloat(lane) + 0.5) }
    func color(_ lane: Int) -> Color { Self.colors[lane % Self.colors.count] }
    func stroke(_ path: Path, _ lane: Int) {
      context.stroke(path, with: .color(color(lane)), style: StrokeStyle(lineWidth: 2, lineCap: .round))
    }
    for lane in row.through {
      stroke(Path { $0.move(to: CGPoint(x: x(lane), y: 0)); $0.addLine(to: CGPoint(x: x(lane), y: size.height)) }, lane)
    }
    let dot = CGPoint(x: x(row.column), y: middle)
    for lane in row.incoming {
      stroke(
        Path {
          $0.move(to: CGPoint(x: x(lane), y: 0))
          $0.addCurve(
            to: dot, control1: CGPoint(x: x(lane), y: middle * 0.8),
            control2: CGPoint(x: dot.x, y: middle * 0.4))
        }, lane)
    }
    if row.continues {
      stroke(Path { $0.move(to: dot); $0.addLine(to: CGPoint(x: dot.x, y: size.height)) }, row.column)
    }
    let radius: CGFloat = 4.5
    context.fill(
      Path(ellipseIn: CGRect(x: dot.x - radius, y: dot.y - radius, width: radius * 2, height: radius * 2)),
      with: .color(color(row.column)))
    if isCurrent {
      let ring = radius + 2.5
      context.stroke(
        Path(ellipseIn: CGRect(x: dot.x - ring, y: dot.y - ring, width: ring * 2, height: ring * 2)),
        with: .color(.primary), lineWidth: 1.5)
    }
  }

  private func modelName(_ file: String) -> String {
    create.models.first { $0.file == file }?.name ?? file
  }
}

/// The badge on an imported video's tile (`HistoryItem.isImported`).
struct ImportedBadge: View {
  var body: some View {
    Text("Imported")
      .font(.system(size: 9, weight: .semibold))
      .padding(.horizontal, 4)
      .padding(.vertical, 1)
      .background(.black.opacity(0.6), in: .capsule)
      .foregroundStyle(.white)
      .help("A video brought in from outside: its file is kept with the project")
  }
}

/// The badge on an input entry's tile: what it records, or Sketch for one New Sketch made.
struct EntryBadge: View {
  var item: HistoryItem

  /// The setting History's and the Create strip's Show Inputs share.
  static let showsEntriesKey = "showsInputEntries"

  /// Whether History and the strip list `item` with Show Inputs `showsEntries`. A sketch is always
  /// listed: it's a picture the user drew, not a record of an input.
  nonisolated static func isListed(_ item: HistoryItem, showsEntries: Bool) -> Bool {
    showsEntries || !item.isEntry || item.isSketch
  }

  var body: some View {
    Text(item.entryTitle ?? "")
      .font(.system(size: 9, weight: .semibold))
      .padding(.horizontal, 4)
      .padding(.vertical, 1)
      .background(.black.opacity(0.6), in: .capsule)
      .foregroundStyle(.white)
      .help(help)
  }

  private var help: String {
    if item.isSketch { return "A sketch drawn on a blank canvas with New Sketch" }
    return switch item.entryReason ?? .imported {
    case .imported: "Input: an image brought onto the canvas"
    case .moodboard: "Input: the moodboard changed"
    case .cleared: "Input: the canvas was cleared"
    case .mask: "Input: the mask a run went in with"
    case .draw: "Input: the canvas image with the colors painted on it, as a run went in with it"
    }
  }
}
