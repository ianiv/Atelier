import SwiftUI
import UniformTypeIdentifiers

/// The Edit screen (sidebar "Edit"): grain and colour grading of one image, previewed live and
/// saved to History as a new step after it, or exported. The preview takes the room the
/// inspector leaves; the bottom bar holds the comparison, zoom and what to do with the result.
struct EditScreen: View {
  @Environment(EditModel.self) private var edit
  @Environment(HistoryStore.self) private var history
  @Environment(FileDialogs.self) private var fileDialogs
  /// Hold for Original is pressed (or, with VoiceOver, turned on).
  @State private var holding = false
  @State private var error: String?

  var body: some View {
    VStack(spacing: 0) {
      EditPreview(holding: holding)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      Divider()
      bottomBar
    }
    .editBarScreen()
    .toolbar {
      ToolbarItemGroup {
        Button("Open Image…", systemImage: "folder") { EditFiles.openImage(edit, fileDialogs) }
          .help("Open an image file to edit")
        Button("Open from Photos…", systemImage: "photo.on.rectangle") { EditFiles.openPhoto(edit, fileDialogs) }
          .help("Open a photo from the library to edit")
        Button("Use Canvas Image", systemImage: "paintbrush") { Task { await edit.openCanvasImage() } }
          .disabled(!edit.canUseCanvasImage)
          .help("Edit the image on the Create screen's canvas")
      }
      HelpToolbarItem(section: .edit)
    }
    .panelInspector("Inspector", rememberedAs: "editInspectorShown") {
      EditInspector()
        .inspectorColumnWidth(min: 280, ideal: 320, max: 440)
    }
    .windowTitle("Edit")
    // Leaving the screen, the look is remembered now rather than after the save's wait.
    .onDisappear { edit.flushRemembered() }
    // The step open at the last quit, once its project has loaded.
    .task(id: history.isLoaded ? history.project.name : nil) {
      guard history.isLoaded else { return }
      await edit.restoreSession()
    }
    .alert(
      "Something went wrong", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } }),
      actions: { Button("OK") { error = nil } }, message: { Text(error ?? "") })
  }

  /// Tools lead and what to do with the result trails, as one group right-aligned on the last
  /// row: a window too narrow for one row wraps the bar onto more rather than asking for more
  /// width than the column has.
  private var bottomBar: some View {
    @Bindable var edit = edit
    // At least 32 between the tools and the actions on the row they share.
    return FlowLayout(spacing: 12, lineSpacing: 6, trailingGap: 32) {
      HStack(spacing: 12) {
        EditToolPicker()
        HealBrushSizeMenu()
      }
      .editBarUnit("tools")
      // The Hold segment is itself what's held: a stock segmented Picker can't say when one
      // segment is pressed and let go, so this is drawn as one.
      EditCompareControl(mode: $edit.compareMode, holding: $holding, canHold: edit.hasSource)
        .editBarUnit("compare")
      EditZoomControls(canvas: edit.canvas)
        .disabled(!edit.hasSource || edit.compareMode == .slider)
        .editBarUnit("zoom")
      Group {
        if edit.isExporting {
          HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text("Exporting…")
          }
        } else {
          let status = edit.note ?? (edit.hasSource ? edit.saveProblem : nil) ?? edit.sourceTitle
          Text(status)
            .lineLimit(1)
            .truncationMode(.middle)
            .help(status)
        }
      }
      .font(.callout)
      .foregroundStyle(.secondary)
      .frame(maxWidth: 240)
      .editBarUnit("status")
      // Rows break as if it were 120 wide, whatever name it shows, so they don't jump as it changes.
      .flowFlexible(minWidth: 120)
      Button("Reset") { edit.reset() }
        .disabled(!edit.hasSource)
        .help("Back to the default look, with no profile, reference or LUT")
        .editBarUnit("reset")
        .flowTrailing()
      Button("Add to History") {
        Task {
          do {
            try await edit.addToHistory()
          } catch is CancellationError {
            // Another image opened meanwhile: the entry is in History, nothing was queued.
          } catch {
            self.error = error.localizedDescription
          }
        }
      }
      .disabled(!edit.isFromFile || !history.isLoaded || edit.isAdding)
      .help("Put the opened image in the current project and save the edit after it")
      .editBarUnit("add")
      .flowTrailing()
      Button("Save to History") {
        do { try edit.save() } catch { self.error = error.localizedDescription }
      }
      .disabled(edit.saveProblem != nil)
      .help("Render the edit at full size and save it as a new step after the image")
      .editBarUnit("save")
      .flowTrailing()
      Button("Export…") { EditFiles.exportPNG(edit, fileDialogs) { self.error = $0 } }
        .disabled(!edit.hasSource || edit.isExporting)
        .help("Save the edit at full size as a PNG")
        .editBarUnit("export")
        .flowTrailing()
    }
    .padding(.horizontal, 12)
    // A single row is 40 high, iPad's 36-point comparison control included; wrapped rows add theirs.
    .padding(.vertical, Self.barVerticalPadding)
    .frame(minHeight: 40)
  }

  #if os(macOS)
  private static let barVerticalPadding: CGFloat = 4
  #else
  private static let barVerticalPadding: CGFloat = 2
  #endif
}

#if os(macOS)
/// Where the Edit screen is in its window and its bottom bar's units are in the screen (`space`),
/// for `--edit-screen-check`, which checks that a narrow window keeps every unit in the column.
/// Measured only in a scripted run (`isOn`, fixed for the launch, so the views' identity is too).
@MainActor
enum EditBarFrames {
  static let isOn = Automation.isRequested
  static let space = "editScreen"
  static var screen: CGRect = .zero
  static var units: [String: CGRect] = [:]
}

private struct EditBarProbe: ViewModifier {
  /// The unit's name; nil for the screen itself.
  let unit: String?

  func body(content: Content) -> some View {
    if !EditBarFrames.isOn {
      content
    } else if let unit {
      content.onGeometryChange(for: CGRect.self) { $0.frame(in: .named(EditBarFrames.space)) } action: { EditBarFrames.units[unit] = $0 }
    } else {
      content
        .coordinateSpace(.named(EditBarFrames.space))
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { EditBarFrames.screen = $0 }
    }
  }
}

fileprivate extension View {
  func editBarUnit(_ name: String) -> some View { modifier(EditBarProbe(unit: name)) }
  func editBarScreen() -> some View { modifier(EditBarProbe(unit: nil)) }
}
#else
fileprivate extension View {
  func editBarUnit(_: String) -> some View { self }
  func editBarScreen() -> some View { self }
}
#endif

/// The comparison choice, drawn as a segmented control so that its Hold for Original segment
/// can be pressed and held: pressing it chooses Hold and shows the original until it's let go,
/// so a plain click just chooses Hold. With VoiceOver, each segment is a button marked selected
/// as a picker's are, and the Hold segment's action turns the original on and off once Hold is
/// chosen, since VoiceOver can't press and hold.
private struct EditCompareControl: View {
  @Binding var mode: Compare.Mode
  @Binding var holding: Bool
  /// There's an image whose original can show.
  let canHold: Bool
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.isEnabled) private var isEnabled
  /// The Hold segment is down.
  @State private var pressed = false

  var body: some View {
    HStack(spacing: 0) {
      ForEach(Compare.Mode.allCases, id: \.self) { segment($0) }
    }
    .padding(2)
    .background(.fill.tertiary, in: .capsule)
    .fixedSize()
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Comparison")
    .onChange(of: canHold) { if !canHold { holding = false } }
    .onChange(of: mode) { if mode != .hold { holding = false } }
  }

  @ViewBuilder private func segment(_ option: Compare.Mode) -> some View {
    let selected = mode == option
    let label = Text(option.title)
      .lineLimit(1)
      .padding(.horizontal, Self.horizontalPadding)
      .padding(.vertical, Self.verticalPadding)
      .foregroundStyle(isEnabled ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
      .background { if selected { selection(down: option == .hold && pressed) } }
      .contentShape(.capsule)
    if option == .hold {
      label
        .gesture(
          DragGesture(minimumDistance: 0)
            .onChanged { _ in
              guard !pressed else { return }
              pressed = true
              mode = .hold
              holding = canHold
            }
            .onEnded { _ in
              pressed = false
              holding = false
            }
        )
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityValue(selected && canHold ? (holding ? "Showing the original" : "Showing the edit") : "")
        // VoiceOver can't press and hold: once Hold is chosen, its action turns the original on and off.
        .accessibilityAction {
          if mode != .hold { mode = .hold } else if canHold { holding.toggle() }
        }
        .help("Press and hold to see the original in place of the edit")
    } else {
      label
        .onTapGesture { mode = option }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { mode = option }
        .help(option == .sideBySide ? "Show the original and the edit next to each other" : "Show one picture with a divider you drag across it to compare")
    }
  }

  /// The selected segment's raised capsule, as the system draws it: white over the grey track in
  /// light mode, a lighter grey in dark mode, and tinted while Hold is held down.
  private func selection(down: Bool) -> some View {
    Capsule()
      .fill(down ? AnyShapeStyle(.tint.opacity(0.35)) : AnyShapeStyle(colorScheme == .dark ? Color.white.opacity(0.22) : Color.white))
      .shadow(color: .black.opacity(colorScheme == .dark ? 0 : 0.12), radius: 1, y: 0.5)
  }

  #if os(macOS)
  private static let horizontalPadding: CGFloat = 10
  private static let verticalPadding: CGFloat = 3
  #else
  private static let horizontalPadding: CGFloat = 12
  private static let verticalPadding: CGFloat = 6
  #endif
}

/// − / zoom level / +, as the Create screen's status bar has them. Keep Unchanged Pixels…'s too.
struct EditZoomControls: View {
  let canvas: CanvasState
  var levelHelp = "Zoom level. Pinch or use ⌘+ and ⌘− to zoom, drag to move, double-click for actual size or to fit."

  var body: some View {
    HStack(spacing: 2) {
      Button { canvas.zoomOut() } label: { Label("Zoom Out", systemImage: "minus").touchTarget() }
        .help("Zoom Out (⌘−)")
      Menu {
        Button("Zoom to Fit") { canvas.zoomToFit() }
        Button("Zoom to Fill") { canvas.zoomToFill() }
        Divider()
        ForEach([0.25, 0.5, 1, 2, 4], id: \.self) { scale in
          Button(scale.formatted(.percent)) { canvas.zoom(to: scale) }
        }
      } label: {
        Text(canvas.scale == nil ? "Fit" : canvas.effectiveScale.formatted(.percent.precision(.fractionLength(0))))
          .monospacedDigit()
          .frame(minWidth: 44)
          .touchTarget()
      }
      .menuIndicator(.hidden)
      .fixedSize()
      .help(levelHelp)
      Button { canvas.zoomIn() } label: { Label("Zoom In", systemImage: "plus").touchTarget() }
        .help("Zoom In (⌘+)")
    }
    .labelStyle(.iconOnly)
    .buttonStyle(.borderless)
  }
}

/// The Open and Save panels the screen and its inspector ask for.
@MainActor
enum EditFiles {
  static func openImage(_ edit: EditModel, _ dialogs: FileDialogs) {
    dialogs.open = FileDialogs.Open(types: [.image]) { urls in
      if let url = urls.first { Task { await edit.open(url: url) } }
    }
  }

  static func openPhoto(_ edit: EditModel, _ dialogs: FileDialogs) {
    dialogs.photos = FileDialogs.Photos { photos, _ in
      if let data = photos.first { Task { await edit.open(photo: data) } } else { edit.note = "The photo couldn't be loaded." }
    }
  }

  static func exportPNG(_ edit: EditModel, _ dialogs: FileDialogs, failed: @escaping @MainActor (String) -> Void) {
    dialogs.save = FileDialogs.Save(
      file: ExportedFile(type: .png) { try await edit.exportPNG() }, name: edit.exportName + ".png"
    ) { result in
      if case .failure(let error) = result { failed(error.localizedDescription) }
    }
  }
}

// MARK: - Preview

/// Where the image sits in a pane, worked out from the zoom: what the preview renders (the whole
/// image fitted, or zoomed past that only the part in view) and where it's drawn. `scale` is
/// screen pixels per image pixel, so 100% is the image's own pixels on the screen's; `offset`
/// moves the image's centre from the pane's, in points.
nonisolated struct EditViewport: Equatable {
  var imageWidth: Int
  var imageHeight: Int
  var viewSize: CGSize
  var displayScale: Double
  var scale: Double?
  var offset: CGSize = .zero
  /// Points left clear on each side of the fitted image. Zoomed in, it still fills the pane.
  var fitMargin: Double = 0

  /// Screen pixels per image pixel that fit the image in the pane.
  var fitScale: Double {
    guard imageWidth > 0, imageHeight > 0 else { return 1 }
    let width = viewSize.width - 2 * fitMargin, height = viewSize.height - 2 * fitMargin
    return max(1e-3, min(width * displayScale / Double(imageWidth), height * displayScale / Double(imageHeight)))
  }

  /// Screen pixels per image pixel that cover the pane.
  var fillScale: Double {
    guard imageWidth > 0, imageHeight > 0 else { return 1 }
    return max(1e-3, max(viewSize.width * displayScale / Double(imageWidth), viewSize.height * displayScale / Double(imageHeight)))
  }

  var zoom: Double { scale ?? fitScale }
  var pointsPerPixel: Double { zoom / max(displayScale, 1e-3) }

  /// The whole image's rectangle in the pane, in points.
  var imageFrame: CGRect {
    let width = Double(imageWidth) * pointsPerPixel, height = Double(imageHeight) * pointsPerPixel
    return CGRect(
      x: viewSize.width / 2 + offset.width - width / 2, y: viewSize.height / 2 + offset.height - height / 2,
      width: width, height: height)
  }

  /// `rect` in image pixels, in the pane's points.
  func viewRect(_ rect: CGRect) -> CGRect {
    let frame = imageFrame, ppp = pointsPerPixel
    return CGRect(x: frame.minX + rect.minX * ppp, y: frame.minY + rect.minY * ppp, width: rect.width * ppp, height: rect.height * ppp)
  }

  /// `point` in image pixels, in the pane's points.
  func viewPoint(_ point: CGPoint) -> CGPoint {
    let frame = imageFrame, ppp = pointsPerPixel
    return CGPoint(x: frame.minX + point.x * ppp, y: frame.minY + point.y * ppp)
  }

  /// The image pixel under `point` in the pane (not kept inside the image).
  func imagePoint(_ point: CGPoint) -> CGPoint {
    let frame = imageFrame, ppp = max(pointsPerPixel, 1e-6)
    return CGPoint(x: (point.x - frame.minX) / ppp, y: (point.y - frame.minY) / ppp)
  }

  /// The fitted preview's size in pixels: the image at the fit scale, never above its own size.
  var fitPixels: (width: Int, height: Int) {
    let scale = min(1, fitScale)
    return (max(1, Int((Double(imageWidth) * scale).rounded())), max(1, Int((Double(imageHeight) * scale).rounded())))
  }

  /// The scale a zoomed view renders at for `zoom`: 1 from 100% up, and below it the zoom snapped
  /// up to the next quarter octave, 2^(k/4) (… 50%, 59%, 71%, 84%), which SwiftUI then draws at
  /// the zoom itself (at most 19% smaller, so never enlarged). A pinch passes through a few of
  /// these rather than a new scale every frame, and a scale's tiles and scaled source copy come
  /// back when the zoom does.
  static func renderScale(zoom: Double) -> Double {
    guard zoom < 1 else { return 1 }
    // The tolerance keeps a zoom that's on a level (50%) at it rather than the next one up.
    let level = (4 * log2(max(zoom, 1e-4)) - 1e-9).rounded(.up)
    return min(1, pow(2, level / 4))
  }

  var renderScale: Double { Self.renderScale(zoom: zoom) }

  /// The fitted preview isn't enough: the zoom is past what it shows.
  var isZoomedIn: Bool { imageWidth > 0 && imageHeight > 0 && zoom > min(1, fitScale) * 1.01 }

  /// The part of the image in view, in image pixels; nil when none is.
  private var visible: (x0: Double, y0: Double, x1: Double, y1: Double)? {
    let frame = imageFrame
    let ppp = pointsPerPixel
    let x0 = max(0, -frame.minX / ppp), y0 = max(0, -frame.minY / ppp)
    let x1 = min(Double(imageWidth), (viewSize.width - frame.minX) / ppp)
    let y1 = min(Double(imageHeight), (viewSize.height - frame.minY) / ppp)
    return x1 > x0 && y1 > y0 ? (x0, y0, x1, y1) : nil
  }

  /// What the edit renders on its own when the zoom is closer than the fitted preview shows: the
  /// part in view at `renderScale`, in the scaled image's pixels, plus a margin, on a 64 px grid
  /// there (so a small move asks for the same view). Nil when the fitted preview is enough.
  var zoomed: EditPipeline.Zoomed? {
    guard isZoomedIn, let visible else { return nil }
    let scale = renderScale
    let size = EditPipeline.scaledSize(width: imageWidth, height: imageHeight, scale: scale)
    let sx = Double(size.width) / Double(imageWidth), sy = Double(size.height) / Double(imageHeight)
    let grid = 64.0
    let left = max(0, ((visible.x0 * sx - grid / 2) / grid).rounded(.down) * grid)
    let top = max(0, ((visible.y0 * sy - grid / 2) / grid).rounded(.down) * grid)
    let right = min(Double(size.width), ((visible.x1 * sx + grid / 2) / grid).rounded(.up) * grid)
    let bottom = min(Double(size.height), ((visible.y1 * sy + grid / 2) / grid).rounded(.up) * grid)
    guard right > left, bottom > top else { return nil }
    return EditPipeline.Zoomed(
      scale: scale, region: .init(x: Int(left), y: Int(top), width: Int(right - left), height: Int(bottom - top)))
  }

  /// Where a zoomed view's render is drawn, in points.
  func frame(of zoomed: EditPipeline.Zoomed) -> CGRect {
    let frame = imageFrame
    let size = EditPipeline.scaledSize(width: imageWidth, height: imageHeight, scale: zoomed.scale)
    let px = Double(imageWidth) / Double(size.width) * pointsPerPixel, py = Double(imageHeight) / Double(size.height) * pointsPerPixel
    let region = zoomed.region
    return CGRect(
      x: frame.minX + Double(region.x) * px, y: frame.minY + Double(region.y) * py,
      width: Double(region.width) * px, height: Double(region.height) * py)
  }

  /// The part of the image in view as a window on a 64 px grid of image pixels, at `renderScale`
  /// (`window(grid:)`): what the original's side crops; the edit renders `zoomed` instead.
  var window: EditPipeline.Window? { window(grid: 64) }

  /// `window` on a grid of `grid` pixels (the margin half of it): a coarser grid makes a larger
  /// window that a pan leaves less often.
  func window(grid: Double) -> EditPipeline.Window? {
    guard isZoomedIn, let visible else { return nil }
    let (x0, y0, x1, y1) = visible
    let left = max(0, ((x0 - grid / 2) / grid).rounded(.down) * grid)
    let top = max(0, ((y0 - grid / 2) / grid).rounded(.down) * grid)
    let right = min(Double(imageWidth), ((x1 + grid / 2) / grid).rounded(.up) * grid)
    let bottom = min(Double(imageHeight), ((y1 + grid / 2) / grid).rounded(.up) * grid)
    guard right > left, bottom > top else { return nil }
    return EditPipeline.Window(
      x: Int(left), y: Int(top), width: Int(right - left), height: Int(bottom - top), scale: renderScale)
  }

  /// Where a window's render is drawn, in points.
  func frame(of window: EditPipeline.Window) -> CGRect {
    let frame = imageFrame
    let ppp = pointsPerPixel
    return CGRect(
      x: frame.minX + Double(window.x) * ppp, y: frame.minY + Double(window.y) * ppp,
      width: Double(window.width) * ppp, height: Double(window.height) * ppp)
  }
}

/// The preview, arranged as the comparison mode says: the edit (the original while Hold is
/// pressed), the two side by side, or the slider.
private struct EditPreview: View {
  @Environment(EditModel.self) private var edit
  @Environment(FileDialogs.self) private var fileDialogs
  let holding: Bool
  @State private var isTargeted = false

  var body: some View {
    let _ = EditViewCounts.note("EditPreview")
    Group {
      if let source = edit.image, let image = edit.workingImage {
        let original = edit.workingOriginal ?? image
        Group {
          switch edit.compareMode {
          case .hold:
            EditPane(image: image, original: original, showsOriginal: holding)
              // The tool's own bar (Crop's), over the bottom of the image.
              .toolBarOverlay {
                switch edit.tool {
                case .move: EmptyView()
                case .crop: CropBar()
                case .heal: HealBar()
                }
              }
          case .sideBySide:
            HStack(spacing: 1) {
              EditPane(image: image, original: original, showsOriginal: true, title: "Original")
              EditPane(image: image, original: original, showsOriginal: false, title: "Edited")
            }
          case .slider:
            EditSliderPane(image: image, original: original)
              .padding(16)
          }
        }
        // New panes for a new source: their renders are of the old one, and drawn in the new
        // one's frame they'd show the old image stretched until the first render lands. Keyed on
        // the source, not the working image, so a crop applied keeps the panes (no spinner
        // flash): their fitted render stands in while the size is the same (`fitted`).
        .id(ObjectIdentifier(source))
      } else {
        ContentUnavailableView {
          Label(edit.isLoading ? "Opening…" : "No image to edit", systemImage: Edit.symbol)
        } description: {
          Text("Open an image, take the one on the Create canvas, or drop an image here. Open in Edit, in History's and the canvas's menus, brings a step here.")
        } actions: {
          Button("Open Image…") { EditFiles.openImage(edit, fileDialogs) }
          Button("Use Canvas Image") { Task { await edit.openCanvasImage() } }
            .disabled(!edit.canUseCanvasImage)
        }
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(Color.underPageBackground)
    .overlay {
      if isTargeted { Rectangle().strokeBorder(Color.accentColor, lineWidth: 2).allowsHitTesting(false) }
    }
    // What the canvas takes (`CanvasDrop`): image files and image data, which Photos and
    // browsers drag rather than a file.
    .onDrop(of: CanvasDrop.types, isTargeted: $isTargeted) { providers in
      guard let provider = providers.first else { return false }
      Task { await edit.open(dropped: provider) }
      return true
    }
  }
}

/// One pane of the preview: the edit rendered for what's in view, or the original, zoomed and
/// moved with the screen's `CanvasState` (both panes of Side by Side share it).
///
/// The edit is drawn in two layers: the whole image fitted to the pane (rendered once per look
/// and pane size), and, zoomed past that, the part in view rendered at the zoom (up to 1:1),
/// laid over it where it belongs. Each is a lane of `EditPaneRenders`, which decides when its
/// renders start and which result goes up; the last one stays up until the next arrives, with
/// the pane's spinner in its corner once a render takes a while (`EditRenderingIndicator`).
private struct EditPane: View {
  @Environment(EditModel.self) private var edit
  @Environment(\.displayScale) private var displayScale
  @Environment(\.undoManager) private var undoManager
  /// The working image (`EditModel.workingImage`), which the edit renders.
  let image: CGImage
  /// The comparison's original (`EditModel.workingOriginal`), the same size.
  let original: CGImage
  let showsOriginal: Bool
  var title: String?
  /// A Crop drag under way: only `CropOverlay` reads it.
  @State private var cropDrag = CropDrag()
  /// A Heal touch under way: only `HealOverlay` reads it.
  @State private var healDrag = HealDrag()
  #if os(macOS)
  /// Space is held: a drag moves the image whatever the tool, as on the Create canvas.
  @State private var spaceDown = false
  /// Option is held: a Heal click sets the source.
  @State private var optionDown = false
  @FocusState private var focused: Bool
  #endif
  /// This pane's render lanes (`EditModel.RenderLane`).
  @State private var paneID = UUID()
  @State private var renders = EditPaneRenders.forScreen()
  /// Showing the original zoomed in, the part of it in view (`EditOriginal.window`). A lane of its own,
  /// so Hold for Original pressed and let go leaves the edit's window as it was.
  @State private var originalWindow = EditPaneRenders.Loop()
  @State private var gestureStart: (scale: Double, offset: CGSize)?
  /// A pinch or drag is moving the view (`EditModel.isMovingView`): reset by SwiftUI when the
  /// gesture ends or is cancelled.
  @GestureState private var moving = false

  /// The look the original's window lane keys its renders on: one that never changes, as the
  /// original doesn't.
  private static let originalLook = EditRenderLook(options: .grainDefaults, context: -1)

  #if os(macOS)
  private static let fitMargin: Double = 0
  #else
  private static let fitMargin: Double = 12
  #endif

  /// The fitted preview, only if it's of this pane's source: never another image's stretched
  /// into this one's frame.
  private var fitted: CGImage? {
    renders.fitted.shown.flatMap { $0.key.target.stands(for: ObjectIdentifier(image), width: image.width, height: image.height, origin: edit.workingOrigin) ? $0.output : nil }
  }
  private var failure: String? { renders.fitted.failure }

  var body: some View {
    let _ = EditViewCounts.note("EditPane")
    GeometryReader { geometry in
      let _ = EditViewCounts.note("EditPane geometry")
      let canvas = edit.canvas
      let viewport = EditViewport(
        imageWidth: image.width, imageHeight: image.height, viewSize: geometry.size, displayScale: displayScale,
        scale: canvas.scale, offset: canvas.offset, fitMargin: Self.fitMargin)
      let frame = viewport.imageFrame
      // The original's crop on a coarse grid: it costs nothing to make again, but each new one
      // costs the main thread a moment to put up, so a pan should need few.
      let window = viewport.window(grid: showsOriginal ? 512 : 64)
      let targets = showsOriginal
        ? EditPaneRenders.Targets(fitted: nil, window: window.map { .init(source: ObjectIdentifier(original), window: $0) })
        : EditPaneRenders.targets(image, viewport, origin: edit.workingOrigin)
      ZStack(alignment: .topLeading) {
        if showsOriginal {
          // The fitted copy, and zoomed past it the part in view at the zoom (the window lane's
          // `originalWindow`) laid over it, as the edit is drawn: drawing the whole source
          // zoomed in held up the main thread while it got the image ready to draw.
          Image(decorative: edit.originalPreview ?? original, scale: 1)
            .resizable()
            .interpolation(viewport.pointsPerPixel > 2 ? .none : .high)
            .frame(width: frame.width, height: frame.height)
            .offset(x: frame.minX, y: frame.minY)
        } else if let fitted {
          Image(decorative: fitted, scale: 1)
            .resizable()
            .interpolation(.high)
            .frame(width: frame.width, height: frame.height)
            .offset(x: frame.minX, y: frame.minY)
        }
        // The last zoomed render up, wherever it's of: during a pinch or pan none starts, and
        // this one is drawn scaled and moved as the view is. A partial one (tiles still to come
        // transparent) goes over the last complete one.
        if viewport.isZoomedIn {
          let lane = showsOriginal ? originalWindow : renders.window
          if let complete = lane.complete, complete.key != lane.shown?.key, current(complete.key.look, lane.completeSerial) {
            zoomedLayer(complete.key.target, complete.output, viewport)
          }
          if let shown = lane.shown, current(shown.key.look, lane.shownSerial) { zoomedLayer(shown.key.target, shown.output, viewport) }
          if !showsOriginal {
            ForEach(renders.overlays, id: \.serial) { overlay in
              if overlay.serial > lane.completeSerial, current(overlay.look, overlay.serial) { zoomedLayer(overlay.target, overlay.image, viewport) }
            }
          }
        }
        if !showsOriginal, fitted == nil {
          ProgressView().frame(width: geometry.size.width, height: geometry.size.height)
        }
        if edit.tool == .crop { CropOverlay(drag: cropDrag, viewport: viewport) }
        if edit.tool == .heal {
          HealOverlay(
            drag: healDrag, viewport: viewport, origin: CGPoint(x: edit.workingOrigin.x, y: edit.workingOrigin.y),
            showsOutline: heals && !healSourcing)
        }
      }
      .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
      .clipped()
      .overlay(alignment: .topLeading) {
        if let title {
          Text(title).font(.caption.weight(.medium))
            .padding(.horizontal, 8).padding(.vertical, 4)
            .glassEffect(.regular, in: .capsule)
            .padding(8)
        }
      }
      .overlay(alignment: .bottom) {
        if let failure, !showsOriginal {
          Text(failure).font(.caption).foregroundStyle(.red).padding(8)
        }
      }
      .contentShape(.rect)
      .gesture(
        // From the first point with Heal, so a click heals a spot (or sets the source).
        DragGesture(minimumDistance: edit.tool == .heal ? 0 : 1)
          .onChanged { value in
            if crops || cropDrag.isDragging || cropDrag.pinched {
              // A pinch's drag (two fingers on iPad) pans the view with the zoom; else the crop.
              if cropDrag.dragChanged(translation: value.translation) {
                cropChanged(value, viewport: viewport)
              } else {
                applyPinch(canvas, zoom: cropDrag.pinchZoom, pan: cropDrag.pinchPan)
              }
              return
            }
            if heals || healDrag.isActive || healDrag.pinched {
              // As Crop: a pinch's drag pans the view with the zoom, never the brush.
              if healDrag.dragChanged(translation: value.translation) {
                healChanged(value, viewport: viewport)
              } else {
                applyPinch(canvas, zoom: healDrag.pinchZoom, pan: healDrag.pinchPan)
              }
              return
            }
            let start = gestureStart ?? (canvas.effectiveScale, canvas.offset)
            gestureStart = start
            canvas.scale = start.scale
            canvas.offset = CGSize(width: start.offset.width + value.translation.width, height: start.offset.height + value.translation.height)
          }
          .onEnded { _ in
            cropEnded()
            healEnded()
            // A pinch still going keeps the view it started from.
            if !cropDrag.pinchActive, !healDrag.pinchActive { gestureStart = nil }
          }
          .simultaneously(
            with: MagnifyGesture()
              .onChanged { value in
                let anchor = CGPoint(
                  x: value.startLocation.x - geometry.size.width / 2, y: value.startLocation.y - geometry.size.height / 2)
                if edit.tool == .crop {
                  // Never the crop: the drag on its way is dropped, and the pinch zooms and pans.
                  cropDrag.pinchChanged()
                  cropDrag.pinchZoom = (value.magnification, anchor)
                  applyPinch(canvas, zoom: cropDrag.pinchZoom, pan: cropDrag.pinchPan)
                  return
                }
                if edit.tool == .heal {
                  // Never a stroke: the one on its way is dropped, and the pinch zooms and pans.
                  healDrag.pinchChanged()
                  healDrag.pinchZoom = (value.magnification, anchor)
                  applyPinch(canvas, zoom: healDrag.pinchZoom, pan: healDrag.pinchPan)
                  return
                }
                let start = gestureStart ?? (canvas.effectiveScale, canvas.offset)
                gestureStart = start
                canvas.offset = start.offset
                canvas.scale = start.scale
                canvas.zoom(to: start.scale * value.magnification, around: anchor)
              }
              .onEnded { _ in
                cropDrag.pinchEnded()
                healDrag.pinchEnded()
                if !cropDrag.dragActive, !healDrag.dragActive { gestureStart = nil }
              })
          // Moving: no window renders start until the gesture ends; what's up is drawn scaled
          // and moved meanwhile.
          .updating($moving) { _, moving, _ in moving = true })
      .onScrollWheelZoom { factor, location in
        guard gestureStart == nil, !cropDrag.isDragging, !healDrag.isActive else { return }
        canvas.zoom(
          to: canvas.effectiveScale * factor,
          around: CGPoint(x: location.x - geometry.size.width / 2, y: location.y - geometry.size.height / 2))
      }
      #if os(macOS)
        .focusable(edit.tool != .move)
        .focusEffectDisabled()
        .focused($focused)
        .onKeyPress(.space, phases: .all) { press in
          spaceDown = press.phase != .up
          return .handled
        }
        .onOptionKeyChanged { optionDown = $0 }
        // A Space let go after focus moved elsewhere never arrives here.
        .onChange(of: focused) { if !focused { spaceDown = false } }
      #endif
        // Heal's outline stands in for the pointer, except while a click sets the source (it aims,
        // so the crosshair does) or Space pans; Crop drags out a rectangle.
        .toolPointer(heals && !healSourcing ? .hidden : crops || heals ? .crosshair : .standard)
        // The brush outline follows the pointer: on iPad too, a trackpad's or a hovering Pencil's.
        // Outside the pointer's modifier, so nothing it does to the pointer comes between.
        .onContinuousHover { phase in
          guard edit.tool == .heal else { return }
          switch phase {
          case .active(let location): healDrag.hover = location
          case .ended: healDrag.hover = nil
          }
        }
        .onTapGesture(count: 2) {
          // With Heal each click is a spot healed: a double-click is two, not a zoom.
          guard edit.tool != .heal else { return }
          if canvas.scale == nil { canvas.zoom(to: 1) } else { canvas.zoomToFit() }
        }
        .onChange(of: edit.tool) {
          cropDrag.cancel()
          healDrag.cancel()
          if edit.tool != .heal { healDrag.hover = nil }
          #if os(macOS)
          // So Space pans before any drag has focused the pane.
          if edit.tool != .move { focused = true }
          #endif
        }
        #if os(macOS)
        .onAppear { if edit.tool != .move { focused = true } }
        #endif
        .onChange(of: viewport.fitScale, initial: true) { canvas.fitScale = viewport.fitScale }
        .onChange(of: viewport.fillScale, initial: true) { canvas.fillScale = viewport.fillScale }
        .onChange(of: targets, initial: true) { _, targets in schedule(targets) }
        .onChange(of: moving) { _, moving in
          edit.isMovingView = moving
          // Ended or cancelled (no `onEnded` for a cancelled gesture): nothing stays set. On the
          // next turn, so a gesture that did end commits its crop in `onEnded` first.
          if !moving {
            Task { @MainActor in
              guard !edit.isMovingView else { return }
              cropDrag.reset()
              healDrag.reset()
              gestureStart = nil
            }
          }
        }
        // The gesture's end: the view as it's left.
        .onChange(of: edit.isMovingView) { _, moving in if !moving { schedule(targets) } }
        // Back after going away (which cancelled its lanes) with the same keys: onChange won't
        // fire, so ask again; asking for what's shown or rendering does nothing.
        .onAppear { schedule(targets) }
        .background {
          if !showsOriginal { EditLookChanges { schedule(targets) } }
        }
    }
    .accessibilityElement()
    .accessibilityLabel(showsOriginal ? "Original image" : "Edited image")
    .accessibilityAddTraits(.isImage)
    // Outside the pane's accessibility element, so VoiceOver can find it.
    .overlay(alignment: .topTrailing) { EditRenderingIndicator(pane: paneID, hidden: fitted == nil) }
    // A slider let go: its last value is final, so a render of an older one stops for it.
    .onChange(of: edit.isAdjusting) { _, adjusting in if !adjusting { renders.settle() } }
    .onChange(of: renders.fitted.deliveries) { EditViewCounts.timeToNextTurn("fitted shown") }
    .onChange(of: renders.window.deliveries) { EditViewCounts.timeToNextTurn("window shown") }
    .onChange(of: originalWindow.deliveries) { EditViewCounts.timeToNextTurn("original window shown") }
    .onChange(of: renders.fitted.isBusy, initial: true) { _, busy in mark(.fitted, busy) }
    .onChange(of: renders.window.isBusy, initial: true) { _, busy in mark(.window, busy) }
    .onDisappear {
      if moving { edit.isMovingView = false }
      cropDrag.reset()
      healDrag.reset()
      gestureStart = nil
      renders.cancel()
      originalWindow.cancel()
      edit.endRenders(pane: paneID)
    }
  }

  /// Whether a drag now moves the crop: Crop is the tool and (on the Mac) Space isn't held.
  private var crops: Bool {
    #if os(macOS)
    edit.tool == .crop && !spaceDown
    #else
    edit.tool == .crop
    #endif
  }

  /// Whether a drag now heals (or sets the source): Heal is the tool and (on the Mac) Space isn't held.
  private var heals: Bool {
    #if os(macOS)
    edit.tool == .heal && !spaceDown
    #else
    edit.tool == .heal
    #endif
  }

  /// Whether a Heal click now sets the source (Set Source on, or Option held on the Mac): the pointer
  /// is a crosshair then, not the brush outline.
  private var healSourcing: Bool {
    #if os(macOS)
    edit.isSettingHealSource || optionDown
    #else
    edit.isSettingHealSource
    #endif
  }

  /// A Heal touch moved: its first event decides whether it sets the source (Set Source on, or
  /// Option held on the Mac) or paints; the point goes in the source's pixels.
  private func healChanged(_ value: DragGesture.Value, viewport: EditViewport) {
    if !healDrag.isActive {
      #if os(macOS)
      focused = true
      let sourcing = edit.isSettingHealSource || optionDown
      #else
      let sourcing = edit.isSettingHealSource
      #endif
      // Painting needs a source: with none the touch does nothing, and nothing is drawn.
      if sourcing { healDrag.begin(.source) } else if edit.healSource != nil { healDrag.begin(.paint) }
    }
    let point = viewport.imagePoint(value.location)
    let origin = edit.workingOrigin
    healDrag.move(to: CGPoint(x: point.x + Double(origin.x), y: point.y + Double(origin.y)), spacing: max(edit.healBrushSize / 8, 0.5))
  }

  /// A Heal touch let go: the source set where it ended, or one undo step, "Heal" (nothing with
  /// no source set, or after a pinch).
  private func healEnded() {
    guard let done = healDrag.dragEnded(), let last = done.points.last else { return }
    switch done.mode {
    case .source: edit.setHealSource(at: last)
    case .paint: edit.addHealStroke(points: done.points, undoManager: undoManager)
    }
  }

  /// A Crop drag moved: the handle, the rectangle or a new one follows (`CropDrag`).
  private func cropChanged(_ value: DragGesture.Value, viewport: EditViewport) {
    #if os(macOS)
    focused = true
    #endif
    cropDrag.changed(
      from: value.startLocation, to: value.location, crop: edit.retouch.crop, image: (image.width, image.height), viewport: viewport)
  }

  /// A Crop drag let go: one undo step, "Crop"; nothing after a pinch.
  private func cropEnded() {
    if let crop = cropDrag.dragEnded(crop: edit.retouch.crop, image: (image.width, image.height)) {
      edit.setCrop(crop, undoManager: undoManager)
    }
  }

  /// A pinch with Crop or Heal: the view zoomed about where it began, and moved as far as the
  /// fingers' centre has (`CropDrag.pinchPan`, `HealDrag.pinchPan`), from the view at the pinch's start.
  private func applyPinch(_ canvas: CanvasState, zoom: (magnification: Double, anchor: CGPoint)?, pan: CGSize) {
    let start = gestureStart ?? (canvas.effectiveScale, canvas.offset)
    gestureStart = start
    canvas.offset = start.offset
    canvas.scale = start.scale
    if let zoom { canvas.zoom(to: start.scale * zoom.magnification, around: zoom.anchor) }
    canvas.offset = CGSize(width: canvas.offset.width + pan.width, height: canvas.offset.height + pan.height)
  }

  /// Whether a window lane's result of `look`, up at `serial`, is still the newest picture: not
  /// when the fitted preview has since gone up with another look (zoomed out, the look changed,
  /// zoomed back in: the old window would cover the newer fitted preview until its render lands).
  /// The pane's body reads the fitted lane's look, never the model's, so a slider's tick doesn't
  /// work it out again. The original's window always is.
  private func current(_ look: EditRenderLook, _ serial: Int) -> Bool {
    guard !showsOriginal, let fitted = renders.fitted.shown else { return true }
    return fitted.key.look == look || renders.fitted.shownSerial < serial
  }

  /// A window lane's render, drawn where its window or zoomed view is; nothing for another source.
  @ViewBuilder private func zoomedLayer(_ target: EditRenderTarget, _ output: CGImage, _ viewport: EditViewport) -> some View {
    if target.source == ObjectIdentifier(showsOriginal ? original : image),
       let rect = target.zoomed.map({ viewport.frame(of: $0) }) ?? target.window.map({ viewport.frame(of: $0) })
    {
      Image(decorative: output, scale: 1)
        .resizable()
        .interpolation(viewport.pointsPerPixel > 2 ? .none : .high)
        .frame(width: rect.width, height: rect.height)
        .offset(x: rect.minX, y: rect.minY)
    }
  }

  /// Hands the lanes the newest keys: `targets` with the look as it is now, each with a render of
  /// it. Showing the original, the edit's lanes have nothing to do and its own window lane crops
  /// the source.
  private func schedule(_ targets: EditPaneRenders.Targets) {
    let image = image
    if showsOriginal {
      renders.update(fitted: nil, window: nil, settled: true)
      // Moving, what's up stays (drawn scaled and moved) until the gesture ends.
      if edit.isMovingView { return }
      if let target = targets.window, let window = target.window {
        let original = original
        originalWindow.request(.init(target: target, look: Self.originalLook)) { try await EditOriginal.window(original, window) }
      } else {
        originalWindow.cancel()
      }
      return
    }
    originalWindow.cancel()
    renders.schedule(
      targets, image: image, renderer: edit.renderer, context: edit.context,
      look: EditRenderLook(options: edit.renderedOptions, context: edit.contextVersion), settled: edit.lastChangeIsFinal && !edit.isAdjusting,
      moving: edit.isMovingView)
  }

  /// The pane's lanes as the model keeps them, for its spinner.
  private func mark(_ kind: EditModel.RenderLane.Kind, _ busy: Bool) {
    let lane = EditModel.RenderLane(pane: paneID, kind: kind)
    if busy { edit.beginRender(lane) } else { edit.endRender(lane) }
  }
}

/// The original as the preview draws it zoomed in.
nonisolated enum EditOriginal {
  /// The part of the source `window` covers, at its scale: what the original's side draws zoomed
  /// in, over the fitted copy. Drawing the whole source there instead (a 24–96 MP image) kept the
  /// main thread getting it ready to draw for 90–220 ms the first frame. Made off the main actor in
  /// the source's colour space and depth (8-bit in the layout the screen draws from; a deeper or
  /// floating-point source, extended range included, in 16-bit half floats), so it looks as the
  /// source drawn there did. Should a context not be made for it, the crop of the source itself is
  /// drawn. Sources come decoded (`ImageLoader` decodes through the thumbnail API, project images
  /// are bitmaps); one that wasn't would be decoded here, still off the main actor.
  @concurrent static func window(_ source: CGImage, _ window: EditPipeline.Window) async throws -> CGImage {
    try Task.checkCancellation()
    let width = window.outputWidth, height = window.outputHeight
    guard let part = source.cropping(to: CGRect(x: window.x, y: window.y, width: window.width, height: window.height)) else {
      throw EditPipeline.RenderError.unreadableSource
    }
    let space = source.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
    let deep = source.bitsPerComponent > 8 || source.bitmapInfo.contains(.floatComponents)
    let context = deep
      ? CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 16, bytesPerRow: 0, space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
      : CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    guard let context else { return part }
    context.interpolationQuality = .high
    context.draw(part, in: CGRect(x: 0, y: 0, width: width, height: height))
    try Task.checkCancellation()
    return context.makeImage() ?? part
  }
}

/// Asks a pane for its renders again whenever the look changes: the one view of a pane that reads
/// the look, so a slider's tick works out this and not the pane, whose body only changes when a
/// render lands or the zoom does.
private struct EditLookChanges: View {
  @Environment(EditModel.self) private var edit
  let changed: () -> Void

  var body: some View {
    Color.clear
      .onChange(of: EditRenderLook(options: edit.renderedOptions, context: edit.contextVersion)) { changed() }
  }
}

/// A pane's busy spinner, in its top trailing corner: always in the layout, shown (by opacity)
/// once one of the pane's renders has been under way for `delay`, while the last preview stays
/// up as it is. `hidden` while the pane's own first-render spinner shows instead.
private struct EditRenderingIndicator: View {
  @Environment(EditModel.self) private var edit
  let pane: UUID
  var hidden = false
  @State private var shown = false

  static let delay = Duration.milliseconds(300)
  /// The spinner's square: a small ProgressView's size.
  #if os(macOS)
  private static let side: CGFloat = 16
  #else
  private static let side: CGFloat = 20
  #endif

  var body: some View {
    let rendering = edit.isRendering(pane: pane)
    let visible = shown && !hidden
    // Not shown, a clear square of the spinner's size holds its place: an indeterminate
    // ProgressView keeps animating at opacity 0.
    Group {
      if visible {
        ProgressView().controlSize(.small)
      } else {
        Color.clear
      }
    }
    .frame(width: Self.side, height: Self.side)
    .padding(6)
    .glassEffect(.regular, in: .circle)
    .padding(8)
    .opacity(visible ? 1 : 0)
    .allowsHitTesting(false)
    .accessibilityLabel("Rendering")
    .accessibilityHidden(!visible)
    .task(id: rendering) {
      guard rendering else {
        shown = false
        return
      }
      try? await Task.sleep(for: Self.delay)
      if !Task.isCancelled { shown = true }
    }
  }
}

/// The Slider comparison: the fitted edit and the original, as Match Colors… compares them.
private struct EditSliderPane: View {
  @Environment(EditModel.self) private var edit
  @Environment(\.displayScale) private var displayScale
  let image: CGImage
  let original: CGImage
  @State private var paneID = UUID()
  @State private var loop = EditPaneRenders.sliderLoop()

  var body: some View {
    GeometryReader { geometry in
      let viewport = EditViewport(
        imageWidth: image.width, imageHeight: image.height,
        viewSize: CGSize(width: geometry.size.width, height: max(1, geometry.size.height - 22)), displayScale: displayScale)
      let fit = viewport.fitPixels
      // The target only, as `EditPane` works out: the look goes with it when it schedules.
      let target = EditRenderTarget(
        source: ObjectIdentifier(image), width: fit.width, height: fit.height, sourceWidth: image.width, sourceHeight: image.height,
        sourceX: edit.workingOrigin.x, sourceY: edit.workingOrigin.y)
      SliderComparison(
        matched: loop.shown.flatMap { $0.key.target.stands(for: ObjectIdentifier(image), width: image.width, height: image.height, origin: edit.workingOrigin) ? $0.output : nil },
        original: edit.originalPreview ?? original, matchedNote: "Rendering…",
        shape: CGSize(width: image.width, height: image.height), matchedTitle: "Edited")
        .onChange(of: target, initial: true) { _, target in schedule(target) }
        // As `EditPane`: back after going away, ask again.
        .onAppear { schedule(target) }
        .background { EditLookChanges { schedule(target) } }
    }
    .overlay(alignment: .topTrailing) { EditRenderingIndicator(pane: paneID, hidden: loop.shown == nil) }
    .onChange(of: edit.isAdjusting) { _, adjusting in if !adjusting { loop.settle() } }
    .onChange(of: loop.isBusy, initial: true) { _, busy in
      let lane = EditModel.RenderLane(pane: paneID, kind: .slider)
      if busy { edit.beginRender(lane) } else { edit.endRender(lane) }
    }
    .onDisappear {
      loop.cancel()
      edit.endRenders(pane: paneID)
    }
  }

  private func schedule(_ target: EditRenderTarget) {
    let renderer = edit.renderer, context = edit.context, image = image
    let key = EditPaneRenders.Loop.Key(target: target, look: .init(options: edit.renderedOptions, context: edit.contextVersion))
    loop.request(key, settled: edit.lastChangeIsFinal && !edit.isAdjusting) {
      try await renderer.preview(source: image, options: key.look.options, context: context, fitting: key.target.width, height: key.target.height)
    }
  }
}

#if os(macOS)
/// How many times the Edit screen's views worked out their bodies, by name, while `isOn`: for
/// `--edit-ui-bench`, which drags a slider and counts what each tick re-evaluates. Off, noting
/// is one branch.
@MainActor
enum EditViewCounts {
  static var isOn = false
  private(set) static var counts: [String: Int] = [:]

  static func note(_ name: String) {
    if isOn { counts[name, default: 0] += 1 }
  }

  /// Milliseconds from a change until the main queue's next turn (the update and the draw it
  /// commits), by name, while `isOn`.
  private(set) static var turns: [String: [Double]] = [:]

  static func timeToNextTurn(_ name: String) {
    guard isOn else { return }
    let start = ContinuousClock.now
    DispatchQueue.main.async {
      MainActor.assumeIsolated {
        let took = start.duration(to: .now)
        turns[name, default: []].append(Double(took.components.attoseconds) / 1e15 + Double(took.components.seconds) * 1000)
      }
    }
  }

  static func reset() {
    counts = [:]
    turns = [:]
  }
}
#else
/// The bench that reads these is Mac only (`--edit-ui-bench`); on iPad noting does nothing.
@MainActor
enum EditViewCounts {
  @inline(__always) static func note(_: String) {}
  @inline(__always) static func timeToNextTurn(_: String) {}
}
#endif
