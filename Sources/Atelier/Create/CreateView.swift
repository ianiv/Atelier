@preconcurrency import _MediaGenerationKit
import SwiftUI
import UniformTypeIdentifiers

/// Create's side panels in an iPad window: the choices saved for every window, and what this one
/// makes of them, by its size and what's been opened in it. Built for the Mac too, where its tests run.
nonisolated struct CreatePanels: Equatable {
  /// Where the inspector goes.
  enum InspectorPlace {
    /// Beside the canvas, as the saved choice has it.
    case beside
    /// Over a canvas too narrow to share the window, closed until it's opened there.
    case overCanvas
    /// Over the room the layout editor left the canvas, closed until it's opened there.
    case overLayout
  }

  /// Still beside the canvas though the saved choice is closed: it was open as the sidebar was
  /// hidden.
  var inspectorHeldBeside = false
  var inspectorOverCanvas = false
  var inspectorOverLayout = false
  /// The moodboard would cover much of the canvas, so it's closed until it's opened here.
  var moodboardStartsClosed = false
  /// Open or closed as last set in this window, which holds however the window changes; nil until
  /// it's set.
  private(set) var moodboard: Bool?

  func showsInspector(_ place: InspectorPlace, saved: Bool) -> Bool {
    switch place {
    case .beside: saved || inspectorHeldBeside
    case .overCanvas: inspectorOverCanvas
    case .overLayout: inspectorOverLayout
    }
  }

  mutating func showInspector(_ shown: Bool, _ place: InspectorPlace, saved: inout Bool) {
    switch place {
    case .beside:
      saved = shown
      inspectorHeldBeside = false
    case .overCanvas: inspectorOverCanvas = shown
    case .overLayout: inspectorOverLayout = shown
    }
  }

  /// Keeps an open inspector open as the sidebar changes its place, leaving the saved choice. Not
  /// over the layout editor, where only one opened there shows.
  mutating func moveOpenInspector(to place: InspectorPlace) {
    switch place {
    case .beside: inspectorHeldBeside = true
    case .overCanvas: inspectorOverCanvas = true
    case .overLayout: break
    }
  }

  func showsMoodboard(saved: Bool) -> Bool {
    moodboard ?? (saved && !moodboardStartsClosed)
  }

  mutating func showMoodboard(_ shown: Bool, saved: inout Bool) {
    moodboard = shown
    // Opened or closed over a narrow canvas says nothing about a wide one.
    if !moodboardStartsClosed { saved = shown }
  }

  /// Whether the sidebar and the inspector, where there's room for them, leave the canvas under
  /// 700 points. Judged by the window alone, so opening and closing those doesn't move the moodboard.
  static func moodboardStartsClosed(windowWidth: CGFloat, inspectorMinimumWidth: CGFloat) -> Bool {
    let inspector: CGFloat = 340
    return (windowWidth < inspectorMinimumWidth ? windowWidth : windowWidth - iPadSidebarWidth - inspector) < 700
  }
}

extension FocusedValues {
  /// Create's panels as the window shows them, for the View menu.
  @Entry var createInspectorShown: Binding<Bool>?
  @Entry var createMoodboardShown: Binding<Bool>?
}

struct CreateView: View {
  @Environment(CreateModel.self) private var model
  @AppStorage("inspectorShown", store: RunDefaults.store) private var inspectorShown = true
  @AppStorage("moodboardShown", store: RunDefaults.store) private var moodboardShown = true
  #if os(iOS)
    /// What the window has room for; nil until it's measured.
    @State private var room: Room?
    @State private var windowWidth: CGFloat?
    @State private var panels = CreatePanels()
    @Environment(\.horizontalSizeClass) private var sizeClass
    /// The prompt box's heights the composer has room for.
    @State private var promptLimits = PromptSplitter.lines

    private nonisolated struct Room: Equatable {
      let panel: PanelRoom
      /// The layout editor and the inspector together would leave the canvas under about 400 points.
      let layoutCrowdsInspector: Bool
      let moodboardStartsClosed: Bool

      init(width: CGFloat, windowWidth: CGFloat) {
        panel = PanelRoom(screenWidth: width)
        layoutCrowdsInspector = width - LayoutPanel.width - 340 < 400
        moodboardStartsClosed = CreatePanels.moodboardStartsClosed(
          windowWidth: windowWidth, inspectorMinimumWidth: iPadInspectorMinimumWidth)
      }
    }

    /// What there's height for over the inspector, where that's under the canvas; nil until it's
    /// measured.
    @State private var headroom: Headroom?

    private nonisolated struct Headroom: Equatable {
      /// So short (a small window, or a keyboard on an iPad mini) that the recent strip would
      /// take the canvas's last room.
      let short: Bool
      /// Short enough for the composer's controls to be smaller.
      let tight: Bool
      /// How many lines of prompt leave the canvas about 160 points, with the composer's controls
      /// beside the prompt. At most the splitter's own limit.
      let promptLines: Int

      init(height: CGFloat) {
        short = height < 450
        tight = height < 560
        promptLines = min(max(Int((height - 320) / 22), 1), PromptSplitter.lines.upperBound)
      }
    }

    private var inspectorPlace: CreatePanels.InspectorPlace { inspectorPlace(in: room) }

    private func inspectorPlace(in room: Room?) -> CreatePanels.InspectorPlace {
      if model.layout != nil, room?.layoutCrowdsInspector == true { return .overLayout }
      // The size class changes before the room is measured.
      return (room?.panel ?? .wide) != .wide || sizeClass == .compact ? .overCanvas : .beside
    }
  #endif

  /// Whether the inspector shows: the saved choice, or in a narrow iPad window, only once opened.
  private var inspectorPresented: Binding<Bool> {
    #if os(iOS)
      // Read here, in the body, rather than in the getter, so a change redraws the view.
      // Closed until the width is known: an inspector opened over the canvas in the first layout
      // pass stays open even when the binding turns false right after.
      let presented = room != nil && panels.showsInspector(inspectorPlace, saved: inspectorShown)
      return Binding(get: { presented }, set: { panels.showInspector($0, inspectorPlace, saved: &inspectorShown) })
    #else
      $inspectorShown
    #endif
  }

  /// Whether the moodboard column is open: the saved choice, or over a narrow iPad canvas, only once
  /// opened.
  private var moodboardOpen: Binding<Bool> {
    #if os(iOS)
      let open = panels.showsMoodboard(saved: moodboardShown)
      return Binding(get: { open }, set: { panels.showMoodboard($0, saved: &moodboardShown) })
    #else
      $moodboardShown
    #endif
  }

  private var showsMoodboard: Bool {
    model.usesReferences || !model.moodboard.items.isEmpty || model.videoModel?.takesAudio == true
  }

  var body: some View {
    @Bindable var model = model
    #if os(iOS)
      // Read here rather than in the overlay's closure, whose reads don't redraw it.
      let moodboardOpen = moodboardOpen, moodboard = showsMoodboard
    #endif
    HStack(spacing: 0) {
      if model.layout != nil {
        LayoutPanel()
        Divider()
      }
      CanvasView()
      #if os(macOS)
        .overlay(alignment: .topTrailing) {
          if showsMoodboard { MoodboardColumn(shown: moodboardOpen).padding(12) }
        }
      #else
        .overlayPreferenceValue(ToolBarHeight.self, alignment: .topTrailing) { toolBarHeight in
          if moodboard {
            MoodboardColumn(shown: moodboardOpen)
              .padding(12)
              .padding(.bottom, toolBarHeight)
          }
        }
      #endif
    }
    // A safe-area bar rather than a stacked view: the canvas runs underneath it and the system
    // draws the bar's edge, so the composer sits on the canvas like the toolbar does.
    .safeAreaBar(edge: .bottom, spacing: 0) {
      VStack(spacing: 0) {
        #if os(macOS)
          PromptSplitter()
          RecentStrip()
          StatusBar()
          PromptComposer()
        #else
          PromptSplitter(limits: promptLimits)
          if headroom?.short != true { RecentStrip() }
          StatusBar()
          PromptComposer(
            mostLines: headroom?.promptLines ?? PromptSplitter.lines.upperBound, isShort: headroom?.tight == true,
            lineLimits: $promptLimits)
        #endif
      }
    }
    #if os(macOS)
      .inspector(isPresented: inspectorPresented) {
        InspectorView()
          .inspectorColumnWidth(min: 300, ideal: 340, max: 460)
      }
    #else
      .onGeometryChange(for: Headroom.self) { Headroom(height: $0.size.height) } action: { headroom = $0 }
      .adaptiveInspector(
        "Inspector",
        isPresented: Binding(
          get: { inspectorPresented.wrappedValue },
          // Never the saved choice: the system's inspector sets this off and on by itself as the
          // window is resized.
          set: {
            if !$0, inspectorPlace != .beside { panels.showInspector(false, inspectorPlace, saved: &inspectorShown) }
          }),
        isUnder: room?.panel == .under || sizeClass == .compact,
        becameCompact: {
          panels.inspectorOverCanvas = false
          panels.inspectorOverLayout = false
        }
      ) {
        InspectorView()
          .inspectorColumnWidth(min: 300, ideal: 340, max: 460)
      }
    #endif
    #if DEBUG
      // The inspector a narrow iPad window starts without.
      .debugPresents("inspector", inspectorPresented)
      // The moodboard weight popover's layout check needs an image on the moodboard.
      .debugPresents("moodboardWeight", .constant(false)) {
        if model.moodboard.items.isEmpty,
          let image = HistoryStore.sampleImage(width: 512, height: 512, seed: 3)
        {
          model.moodboard.add(image)
        }
        #if os(iOS)
          moodboardOpen.wrappedValue = true
        #endif
      }
    #endif
    #if os(iOS)
      // In a window too narrow for the canvas beside the inspector, the inspector would cover the
      // canvas: it starts hidden there (the toolbar button still opens it), and the window's
      // saved choice applies again once it's wider.
      .onPanelRoomChange(windowWidth: $windowWidth) { width, newWindowWidth, windowResized in
        let new = Room(width: width, windowWidth: newWindowWidth)
        guard new != room else { return }
        let staysOpen = room != nil && !windowResized && panels.showsInspector(inspectorPlace, saved: inspectorShown)
        if (new.panel == .wide) != (room?.panel == .wide) {
          panels.inspectorOverCanvas = false
          panels.inspectorHeldBeside = false
        }
        if new.layoutCrowdsInspector != room?.layoutCrowdsInspector { panels.inspectorOverLayout = false }
        if staysOpen { panels.moveOpenInspector(to: inspectorPlace(in: new)) }
        panels.moodboardStartsClosed = new.moodboardStartsClosed
        room = new
      }
      // Each time the layout editor opens or closes, the inspector starts over: out of the
      // editor's way, then as it was before.
      .onChange(of: model.layout != nil) { panels.inspectorOverLayout = false }
      .focusedSceneValue(\.createInspectorShown, inspectorPresented)
      .focusedSceneValue(\.createMoodboardShown, moodboardOpen)
    #endif
      // A plain toolbar, not a customizable `.toolbar(id:)`: AppKit crashes ("NSToolbarItemViewer's
      // min/max size is nan") switching between a customizable toolbar and the other sections'
      // `.searchable` toolbars.
      .toolbar {
        // The same project menu as History: new images save to the project picked here.
        ToolbarItem(placement: .navigation) { ProjectMenu() }
        // Generate lives in the prompt composer only; the toolbar keeps presets and the inspector
        // toggle, each in its own glass capsule.
        ToolbarItem(placement: .primaryAction) {
          PresetMenu()
        }
        HelpToolbarItem(section: .create, placement: .primaryAction)
        ToolbarSpacer(.fixed, placement: .primaryAction)
        ToolbarItem(placement: .primaryAction) {
          Button("Inspector", systemImage: "sidebar.trailing") { inspectorPresented.wrappedValue.toggle() }
            .help(inspectorPresented.wrappedValue ? "Hide Inspector (⌥⌘I)" : "Show Inspector (⌥⌘I)")
        }
      }
  }
}

struct ModelPicker: View {
  @Environment(CreateModel.self) private var model

  var body: some View {
    @Bindable var model = model
    Picker("Model", selection: $model.selectedModel) {
      if model.pickableModels.isEmpty {
        Text(model.runTargetServerName.map { "No models on \($0)" } ?? "No downloaded models").tag(String?.none)
      }
      ForEach(model.pickableModels, id: \.file) { entry in
        Text(entry.name).tag(Optional(entry.file))
      }
    }
    .pickerStyle(.menu)
    .help(model.selectedModelInfo.map { "\($0.name) (\($0.version ?? "unknown family"))" } ?? "Model")
  }
}

/// Where new jobs run: this device, or a paired server, whose models and LoRAs the pickers then
/// offer. A server that doesn't answer stays listed, disabled.
struct RunOnPicker: View {
  @Environment(CreateModel.self) private var model

  var body: some View {
    @Bindable var model = model
    Picker("Run on", selection: $model.runTarget) {
      Text(CreateModel.thisDeviceName).tag(JobTarget.local)
      ForEach(model.remoteServers.servers) { server in
        let isOffline = model.remoteServers.status(of: server.id) == .offline
        Text(isOffline ? "\(server.name) (Offline)" : server.name)
          .tag(JobTarget.remote(serverID: server.id))
          .disabled(isOffline)
      }
    }
    .pickerStyle(.menu)
    .help(model.runTargetProblem ?? "Where new jobs run. Add servers in Settings ▸ Compute.")
    .onAppear {
      model.remoteServers.loadIfNeeded()
      if !model.remoteServers.servers.isEmpty { model.remoteServers.startBrowsing() }
    }
  }
}

/// The image canvas. Like Draw Things, the configured size stays put as an outlined frame fitted
/// to the view, and zooming and dragging move the image under it. Whatever falls outside the frame
/// shows dimmed and blurred: it won't be part of the next image. In Edit mode the frame's contents
/// are the image input (`CanvasState.render`).
struct CanvasView: View {
  @Environment(CreateModel.self) private var model
  @Environment(EditModel.self) private var edit
  @Environment(Navigation.self) private var navigation
  @Environment(HistoryStore.self) private var history
  /// The zoom and offset when the current pinch or drag began.
  @State private var gestureStart: (scale: Double, offset: CGSize)?
  @Environment(FileDialogs.self) private var fileDialogs
  @State private var saveError: String?
  @State private var isTargeted = false
  /// Why a dropped item couldn't be read.
  @State private var videoError: String?
  @State private var deleteError: String?
  @Environment(\.undoManager) private var undoManager
  /// The brush stroke being drawn, in image pixels, until it's added to the mask.
  @State private var liveStroke: CanvasMask.Stroke?
  /// The colour stroke being drawn (Brush or Eraser on the Color layer), in image pixels, until it's added to the paint layer.
  @State private var livePaint: CanvasPaint.Stroke?
  /// The red tint of the canvas mask, redrawn when the mask changes.
  @State private var maskTint: CGImage?
  /// The paint layer drawn for the canvas (`CanvasPaint.layer`), redrawn when the paint changes.
  @State private var paintLayer: CGImage?
  /// The image and paint `paintLayer` was drawn for.
  @State private var paintLayerSource: (image: CGImage, paint: CanvasPaint)?
  /// The Select tool's drag: where it began and is now, in image pixels.
  @State private var selectDrag: (start: CGPoint, end: CGPoint)?
  /// The Lasso being drawn, in image pixels.
  @State private var selectLasso: [CGPoint]?
  /// Whether a video run's preview plays (`AppSettings.playsVideoPreviewsKey`).
  @AppStorage(AppSettings.playsVideoPreviewsKey, store: RunDefaults.store) private var playsVideoPreviews = false
  /// The pointer is over the frame, so a playing preview shows its control (as a clip does).
  @State private var hoveringFrame = false
  /// The pointer over the canvas (or the stroke's end while painting), for the brush cursor: read
  /// only by `CanvasBrushCursor`, so moving the pointer doesn't redraw the canvas.
  @State private var brushPointer = BrushPointer()
  #if os(macOS)
    /// Space is held: a drag moves the image whatever the tool.
    @State private var spaceDown = false
    /// Option is held: a Select click marks what to leave out.
    @State private var optionDown = false
    @FocusState private var canvasFocused: Bool
    /// A Rectangle or Lasso drag was dropped (a pinch came in): the rest of the drag draws
    /// nothing, and its end commits nothing. Cleared by the next drag's start too, as a drag the
    /// system cancels never reaches `onEnded`.
    @State private var shapeCancelled = false
    /// Where the drag under way began, to tell a fresh drag's first change from the rest.
    @State private var dragStart: CGPoint?
  #else
    /// Where each finger's drag began, for moving with one finger.
    @State private var touchStart: CGPoint?
    /// Where the Pencil's Select drag began (view points).
    @State private var pencilStart: CGPoint?
    /// When the Pencil last marked a point or box, so the same touch's tap doesn't mark again.
    @State private var pencilMarkedAt: Date?
    /// The touches of a Rectangle or Lasso gesture: which draws and when it's done.
    @State private var shapeTracker = ShapeTouchTracker<SpatialEventCollection.Event.ID>()
    /// Two fingers' pinch with Rectangle or Lasso, which moves and zooms together: the touches and
    /// where they and the canvas were when it began.
    @State private var twoFinger: (ids: [SpatialEventCollection.Event.ID], center: CGPoint, distance: Double, scale: Double, offset: CGSize)?
  #endif

  private static let margin: Double = 24

  var body: some View {
    let canvas = model.canvas
    GeometryReader { geometry in
      let frame = frameSize
      // Points per frame pixel: the frame always fits the view.
      let points = max(
        min(
          (geometry.size.width - 2 * Self.margin) / frame.width,
          (geometry.size.height - 2 * Self.margin) / frame.height), 0.01)
      let frameRect = CGRect(
        x: (geometry.size.width - frame.width * points) / 2,
        y: (geometry.size.height - frame.height * points) / 2,
        width: frame.width * points, height: frame.height * points)
      let imageFit = model.canvasDisplayImage.map {
        min(frame.width / Double($0.width), frame.height / Double($0.height))
      } ?? 1
      let imageFill = model.canvasDisplayImage.map {
        max(frame.width / Double($0.width), frame.height / Double($0.height))
      } ?? 1
      let zoom = canvas.scale ?? imageFit
      let center = CGPoint(
        x: frameRect.midX + canvas.offset.width * points,
        y: frameRect.midY + canvas.offset.height * points)
      ZStack {
        if let clip = model.canvasClip {
          // A finished video plays in the frame.
          ClipPlayer(item: clip, onCanvas: true)
            .frame(width: frameRect.width, height: frameRect.height)
            .position(x: frameRect.midX, y: frameRect.midY)
        } else if let image = model.canvasDisplayImage {
          let size = CGSize(
            width: Double(image.width) * zoom * points, height: Double(image.height) * zoom * points)
          let frames = model.canvasPreviewFrames
          let picture = Group {
            // A video run's preview plays its frames, if it's been set to; otherwise its first
            // frame (the canvas image) is a still.
            if playsVideoPreviews, frames.count > 1 {
              FlipBook(frames: frames, framesPerSecond: model.videoModel?.framesPerSecond ?? 12)
            } else {
              Image(decorative: image, scale: 1)
                .resizable()
                .interpolation(zoom * points > 2 ? .none : .high)
                .overlay(alignment: .topLeading) {
                  // Zoomed in past the image's own pixels, its finer layers show their detail.
                  if zoom * points > 1 {
                    detailOverlay(model.canvasDisplayDetail, scale: zoom * points)
                  }
                }
                // The paint layer over the image (and its detail), as a run takes it.
                .overlay {
                  if model.canvasShowsImage, model.canvasDisplayImage === model.image {
                    paintOverlay(scale: zoom * points)
                  }
                }
                .accessibilityElement()
                .accessibilityLabel("Canvas image")
                .accessibilityAddTraits(.isImage)
            }
          }
          .frame(width: size.width, height: size.height)
          .position(center)
          picture
            .blur(radius: 6)
            .opacity(0.45)
          picture
            .mask { Rectangle().frame(width: frameRect.width, height: frameRect.height).position(x: frameRect.midX, y: frameRect.midY) }
          if frames.count > 1 {
            // Play/stop over the bottom of the frame, shown as a clip's transport is: while
            // stopped, while the pointer is over the frame, and always on iPad.
            Color.clear
              .frame(width: frameRect.width, height: frameRect.height)
              .overlay(alignment: .bottom) {
                if hoveringFrame || !playsVideoPreviews || ClipPlayer.alwaysShowsControls {
                  VideoPreviewTransport(isPlaying: $playsVideoPreviews)
                    .padding(8)
                }
              }
              .position(x: frameRect.midX, y: frameRect.midY)
          }
          if model.canvasShowsImage {
            maskOverlay(imageSize: CGSize(width: image.width, height: image.height), scale: zoom * points)
              .frame(width: size.width, height: size.height)
              .position(center)
              .allowsHitTesting(false)
            if model.canvasTool == .select {
              selectionOverlay(image: image, scale: zoom * points)
                .frame(width: size.width, height: size.height)
                .position(center)
                .allowsHitTesting(false)
            }
          }
        }
        // H3 Ref2VA in Edit takes the clip playing there as its reference video.
        let reference = model.referenceClip
        let referenceProblem = model.referenceVideoProblem
        // Its labels in the prompt: "Audio 1 · Video 1" when its sound goes in too.
        let referenceRole = model.ref2vaRoles?.canvas ?? "Video 1"
        let isInput = (model.effectiveCanvasMode == .edit && model.image != nil && model.canvasClip == nil) || reference != nil
        Rectangle()
          .strokeBorder(
            isInput || isTargeted ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary.opacity(0.6)),
            style: StrokeStyle(lineWidth: isInput || isTargeted ? 2 : 1, dash: isInput ? [] : [4, 3]))
          .frame(width: frameRect.width + 2, height: frameRect.height + 2)
          .position(x: frameRect.midX, y: frameRect.midY)
          .allowsHitTesting(false)
        if isInput {
          Color.clear
            .frame(width: frameRect.width, height: frameRect.height)
            .overlay(alignment: .topLeading) {
              Group {
                if reference != nil {
                  Label(referenceRole, systemImage: "film")
                } else {
                  Label("Input", systemImage: "square.and.pencil")
                }
              }
              .font(.caption.weight(.medium))
              .padding(.horizontal, 8)
              .padding(.vertical, 4)
              .glassEffect(.regular.tint(referenceProblem != nil ? .orange : .accentColor), in: .capsule)
              .padding(8)
              .help(
                reference != nil
                  ? referenceProblem
                  ?? "Edit mode: this clip is the reference video, \(referenceRole.split(separator: " · ").map { "<\($0)>" }.joined(separator: " and ")) in the prompt; the moodboard's references are numbered after it. It's read from its start at 24 fps, up to the new video's length, at its own shape on MiniMax's canvas (a 768-pixel short edge, smaller for very wide clips); a shorter clip is a shorter reference."
                  : "Edit mode: what's inside the frame is sent to the model. Empty areas are filled in; with a mask, only the painted area changes.")
            }
            .position(x: frameRect.midX, y: frameRect.midY)
            .allowsHitTesting(false)
        }
        if model.layout != nil {
          LayoutCanvas(size: frameRect.size)
            .position(x: frameRect.midX, y: frameRect.midY)
        } else if model.image == nil, !model.isLoadingCanvasImage {
          ContentUnavailableView {
            Label("No image yet", systemImage: "photo")
          } description: {
            Text("Write a prompt below and press Generate (⌘↩), drop an image here to edit it, or start a sketch to paint on.")
          } actions: {
            Button("New Sketch") { model.newSketch() }
          }
        }
        if model.isLoadingCanvasImage, model.canvasClip == nil {
          CanvasLoadingIndicator()
            .position(x: frameRect.midX, y: frameRect.midY)
            .allowsHitTesting(false)
        }
        // Brush and Eraser show their footprint at the pointer, in place of the Mac's arrow.
        CanvasBrushCursor(
          pointer: brushPointer, shows: showsBrushCursor,
          size: model.canvasLayer == .color ? model.paintBrushSize : model.brushSize, points: points,
          erases: brushErases)
      }
      .onContinuousHover { phase in
        if case .active(let location) = phase {
          hoveringFrame = frameRect.contains(location)
        } else {
          hoveringFrame = false
        }
      }
      .frame(width: geometry.size.width, height: geometry.size.height)
      .clipped()
      .contentShape(.rect)
      // Over the whole canvas, margins included; the tool bars (`toolBarOverlay`, outside this)
      // keep the arrow.
      .toolPointer(showsBrushCursor ? .hidden : drawsSelectShape ? .crosshair : .standard)
      // The brush cursor follows the pointer, on iPad too (a trackpad's pointer, a hovering
      // Pencil). Outside the pointer's modifier, so nothing it does to the pointer comes between.
      .onContinuousHover { phase in
        if case .active(let location) = phase {
          brushPointer.location = location
        } else {
          brushPointer.location = nil
        }
      }
      .gesture(
        dragGesture(canvas, points: points, center: center, zoom: zoom, frame: frameRect, bounds: geometry.size)
          .simultaneously(with: zoomGesture(canvas, frame: frameRect, points: points, in: geometry.size)))
      .onScrollWheelZoom { factor, location in
        guard gestureStart == nil else { return }
        canvas.zoom(
          to: canvas.effectiveScale * factor,
          around: CGPoint(x: (location.x - frameRect.midX) / points, y: (location.y - frameRect.midY) / points))
      }
      #if os(macOS)
        .focusable(model.canPaintMask || model.canPaintColor)
        .focusEffectDisabled()
        .focused($canvasFocused)
        .onKeyPress(.space, phases: .all) { press in
          spaceDown = press.phase != .up
          return .handled
        }
        // Esc clears the Select tool's points; otherwise it stops the run as before.
        .onKeyPress(.escape) {
          guard model.canvasTool == .select, model.autoMask.hasPrompt || model.autoMask.preview != nil else { return .ignored }
          model.autoMask.clearPoints(model: model, undoManager: undoManager)
          return .handled
        }
        .onModifierKeysChanged(mask: .option) { _, keys in optionDown = keys.contains(.option) }
        // A Space let go after focus moved elsewhere never arrives here.
        .onChange(of: canvasFocused) { if !canvasFocused { spaceDown = false } }
      #endif
        .onTapGesture(count: 2) {
          if canvas.scale == nil { canvas.zoom(to: 1) } else { canvas.zoomToFit() }
        }
      #if os(iOS)
        // A finger tap with Smart Select marks a point (the Pencil's taps and drags go through
        // `dragGesture`).
        .onTapGesture { location in
          // Rectangle and Lasso make no points.
          guard model.canvasTool == .select, model.autoMask.selectMode == .smart, model.canPaintMask,
                pencilMarkedAt.map({ Date().timeIntervalSince($0) > 0.5 }) ?? true,
                let size = imageSize,
                let point = selectPoint(location, frame: frameRect, points: points).flatMap({ SAMGeometry.clickPoint($0, imageSize: size) })
          else { return }
          model.autoMask.addPoint(point, positive: !model.autoMask.negative, model: model, undoManager: undoManager)
        }
      #endif
        // The margin around a video offers its menu too, not the image one.
        .contextMenu {
          if let clip = model.canvasClip {
            CanvasClipMenu(item: clip, playback: model.canvasPlayback)
          } else {
            contextMenu(canvas)
          }
        }
        .shareAnchor(ShareAnchor.canvas)
        .onDrop(of: CanvasDrop.types, isTargeted: $isTargeted) { providers in
          guard let provider = providers.first else { return false }
          open(dropped: provider)
          return true
        }
        .onChange(of: imageFit, initial: true) { canvas.fitScale = imageFit }
        .onChange(of: imageFill, initial: true) { canvas.fillScale = imageFill }
        // The Select tool's own controls, over the canvas while it's the tool: outside the
        // canvas's gestures, so a click on them doesn't mark the image.
        // At the bottom: the moodboard sits at the top right.
        // Hidden while a video run's preview is up: its play/stop control takes the same spot.
        .toolBarOverlay {
          if model.canvasClip == nil, model.canvasPreviewFrames.count > 1 {
            EmptyView()
          } else if model.canvasTool == .select {
            AutoMaskBar()
          } else if Self.layerBarShows(for: model.canvasTool) {
            if model.canvasLayer == .color {
              PaintBar()
            } else {
              MaskBar()
            }
          }
        }
    }
    .background(Color.underPageBackground.ignoresSafeArea())
    .onChange(of: model.canvasMask, initial: true) { updateMaskTint() }
    .onChange(of: model.canvasPaint, initial: true) { updatePaintLayer() }
    .onChange(of: ShownImage(id: model.image.map(ObjectIdentifier.init), isFinished: model.canvasShowsImage)) {
      updateMaskTint()
      updatePaintLayer()
      // A run's preview over the image doesn't end its selection: its steps still undo.
      model.autoMask.follow(model.canvasUndoImage ?? model.image)
      model.autoMask.resumeSelecting(model: model)
    }
    .alert(
      "Couldn't save the image",
      isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } }),
      actions: { Button("OK") { saveError = nil } },
      message: { Text(saveError ?? "") })
    .alert(
      "Couldn't open the video",
      isPresented: Binding(get: { videoError != nil }, set: { if !$0 { videoError = nil } }),
      actions: { Button("OK") { videoError = nil } },
      message: { Text(videoError ?? "") })
    // Delete in the strip's and the canvas's menus: History's confirmation, and its error.
    .historyDeleteConfirmation(Bindable(model).pendingHistoryDelete) { items in
      model.pendingHistoryDelete = nil
      Task {
        do {
          try await model.deleteHistoryItems(items)
        } catch {
          deleteError = error.localizedDescription
        }
      }
    }
    .alert(
      "Something went wrong",
      isPresented: Binding(get: { deleteError != nil }, set: { if !$0 { deleteError = nil } }),
      actions: { Button("OK") { deleteError = nil } },
      message: { Text(deleteError ?? "") })
    .sheet(isPresented: Bindable(model).upscalingCanvasImage) {
      ImageUpscaleSheet(width: model.image?.width ?? 0, height: model.image?.height ?? 0)
    }
    .sheet(item: Bindable(model).upscalingCanvasClip) { UpscaleSheet(item: $0) }
    .sheet(item: Bindable(model).colorMatchSheetItem) { item in
      ColorMatchSheet(item: item, mask: model.colorMatchSheetMask)
    }
    .sheet(item: Bindable(model).keepUnchangedSheetItem) { KeepUnchangedSheet(item: $0) }
    .sheet(item: Bindable(model).depthModelSheetItem) { item in
      DepthModelSheet(item: item, project: model.history.project.name)
    }
    // The canvas's image as it is now: a run that finishes while it's open shows its result here.
    .sheet(isPresented: Bindable(model).viewingCanvasImage) {
      CanvasImageViewer()
    }
  }

  /// Whether the picked layer's bar (`PaintBar` for Color, `MaskBar` for Mask) shows: on the Mac
  /// while Brush or Eraser draws there; on iPad with any tool but Select, as the Pencil paints the
  /// layer whatever the tool.
  private static func layerBarShows(for tool: CanvasTool) -> Bool {
    #if os(iOS)
      tool != .select
    #else
      tool.drawsOnLayer
    #endif
  }

  /// Whether the brush cursor stands in for the pointer: Brush or Eraser is the tool and can paint
  /// the picked layer now (as `dragGesture` decides), and on the Mac Space isn't held (Space
  /// pans, with the arrow).
  private var showsBrushCursor: Bool {
    guard model.canvasTool.drawsOnLayer, !panHeld else { return false }
    return model.canvasLayer == .color ? model.canPaintColor : model.canPaintMask
  }

  /// Whether the brush erases: the stroke under way's own flag (fixed when it began, whatever
  /// Option does since), else Eraser, or Brush with Option held on the Mac.
  private var brushErases: Bool {
    if let liveStroke { return liveStroke.erases }
    if let livePaint { return livePaint.kind == .erase }
    #if os(macOS)
      return model.canvasTool == .eraser || optionDown
    #else
      return model.canvasTool == .eraser
    #endif
  }

  /// Whether a drag draws a Rectangle or Lasso selection, for the Mac's crosshair pointer.
  private var drawsSelectShape: Bool {
    model.canvasTool == .select && model.autoMask.selectMode != .smart && model.canPaintMask && !panHeld
  }

  /// Space is held on the Mac: a drag pans. iPad has no such key.
  private var panHeld: Bool {
    #if os(macOS)
      spaceDown
    #else
      false
    #endif
  }

  /// The configured output size in pixels, else the image's.
  private var frameSize: CGSize {
    if let settings = model.settings, settings.width > 0, settings.height > 0 {
      return CGSize(width: settings.width, height: settings.height)
    }
    if let image = model.image { return CGSize(width: image.width, height: image.height) }
    return CGSize(width: 1024, height: 1024)
  }

  /// Moves the image by `translation` (view points) from where the drag began.
  private func pan(_ canvas: CanvasState, by translation: CGSize, points: Double) {
    let start = gestureStart ?? (canvas.effectiveScale, canvas.offset)
    gestureStart = start
    canvas.scale = start.scale
    canvas.offset = CGSize(
      width: start.offset.width + translation.width / points,
      height: start.offset.height + translation.height / points)
  }

  /// The image pixel under `location` (view points).
  private func imagePoint(_ location: CGPoint, center: CGPoint, zoom: Double, points: Double) -> CGPoint? {
    guard let image = model.image else { return nil }
    let perPixel = zoom * points
    return CGPoint(
      x: (location.x - center.x) / perPixel + Double(image.width) / 2,
      y: (location.y - center.y) / perPixel + Double(image.height) / 2)
  }

  /// Extends the stroke being painted (or starts one) at `location`.
  private func paint(at location: CGPoint, erases: Bool, center: CGPoint, zoom: Double, points: Double) {
    guard let point = imagePoint(location, center: center, zoom: zoom, points: points) else { return }
    if liveStroke == nil {
      // The brush is sized in frame pixels, so it covers the same part of the frame at any zoom.
      liveStroke = CanvasMask.Stroke(kind: .brush, radius: model.brushSize / 2 / zoom, erases: erases)
    }
    liveStroke?.points.append(point)
  }

  /// Extends the colour stroke (or starts one) at `location`, in the paint colour.
  private func paintColor(at location: CGPoint, erases: Bool, center: CGPoint, zoom: Double, points: Double) {
    guard let point = imagePoint(location, center: center, zoom: zoom, points: points) else { return }
    if livePaint == nil {
      // Sized in frame pixels too, so it covers the same part of the frame at any zoom.
      let radius = model.paintBrushSize / 2 / zoom
      livePaint = erases
        ? CanvasPaint.Stroke(kind: .erase, radius: radius)
        : CanvasPaint.Stroke(kind: .brush, radius: radius, color: model.paintColor)
    }
    livePaint?.points.append(point)
  }

  private func endStroke() {
    if let stroke = liveStroke {
      model.addMaskStrokes([stroke], actionName: stroke.erases ? "Erase" : "Brush Stroke", undoManager: undoManager)
    }
    liveStroke = nil
    if let stroke = livePaint {
      model.addPaintStrokes([stroke], actionName: stroke.kind == .erase ? "Erase Paint" : "Paint", undoManager: undoManager)
    }
    livePaint = nil
  }

  /// The image pixel under `location` (view points), through the frame's placement of the image
  /// (`CanvasPlacement`), for the Select tool.
  /// Not clamped: a drag may start or end past the image (`endSelection` decides).
  private func selectPoint(_ location: CGPoint, frame: CGRect, points: Double) -> CGPoint? {
    guard let placement = model.canvasPlacement else { return nil }
    return placement.sourcePoint(fromFrame: CGPoint(x: (location.x - frame.minX) / points, y: (location.y - frame.minY) / points))
  }

  private var imageSize: CGSize? {
    model.image.map { CGSize(width: $0.width, height: $0.height) }
  }

  /// Follows a Select drag (or tap) from `start` to `location` (view points).
  private func dragSelection(from start: CGPoint, to location: CGPoint, frame: CGRect, points: Double) {
    guard let from = selectPoint(start, frame: frame, points: points),
          let to = selectPoint(location, frame: frame, points: points)
    else { return }
    selectDrag = (from, to)
  }

  /// Ends a Select drag: a short one is a click (a point, `positive` or not), a longer one a box.
  private func endSelection(from start: CGPoint, to location: CGPoint, positive: Bool) {
    defer { selectDrag = nil }
    guard let drag = selectDrag, let size = imageSize else { return }
    if hypot(location.x - start.x, location.y - start.y) < 4 {
      // A click past the image's edges marks nothing.
      if let point = SAMGeometry.clickPoint(drag.start, imageSize: size) {
        model.autoMask.addPoint(point, positive: positive, model: model, undoManager: undoManager)
      }
    } else if let box = SAMGeometry.clampedBox(from: drag.start, to: drag.end, imageSize: size) {
      model.autoMask.setBox(box, model: model, undoManager: undoManager)
    }
  }

  /// Follows a Rectangle or Lasso drag from `start` to `location` (view points). A lasso's points
  /// are kept a couple of view points apart (`SelectionShape.appending`), whatever the zoom: the
  /// spacing is two view points mapped through the same placement as the points themselves, so a
  /// zoomed-in refine region spaces them by its own scale too.
  private func drawShape(from start: CGPoint, to location: CGPoint, frame: CGRect, points: Double) {
    guard model.autoMask.selectMode == .lasso else {
      return dragSelection(from: start, to: location, frame: frame, points: points)
    }
    guard let point = selectPoint(location, frame: frame, points: points),
          let beside = selectPoint(CGPoint(x: location.x + 2, y: location.y), frame: frame, points: points)
    else { return }
    let drawn = selectLasso ?? selectPoint(start, frame: frame, points: points).map { [$0] } ?? []
    selectLasso = SelectionShape.appending(point, to: drawn, minSpacing: hypot(beside.x - point.x, beside.y - point.y))
  }

  /// Ends a Rectangle or Lasso drag: the shape drawn becomes the selection (one undo step). A
  /// rectangle no longer than a click, or a lasso with no area, selects nothing.
  private func endShape(from start: CGPoint, to location: CGPoint) {
    defer {
      selectDrag = nil
      selectLasso = nil
    }
    guard let size = imageSize else { return }
    if let lasso = selectLasso {
      guard let shape = SelectionShape.lasso(lasso, imageSize: size) else { return }
      model.autoMask.setShape(shape, model: model, undoManager: undoManager)
    } else if let drag = selectDrag, hypot(location.x - start.x, location.y - start.y) >= 4,
              let shape = SelectionShape.rect(from: drag.start, to: drag.end, imageSize: size)
    {
      model.autoMask.setShape(shape, model: model, undoManager: undoManager)
    }
  }

  /// Drops a Rectangle or Lasso being drawn, for the rest of its gesture: a pinch took over. Never
  /// commits it, as a pinch's end would otherwise.
  private func cancelShape() {
    #if os(macOS)
      guard selectDrag != nil || selectLasso != nil else { return }
      shapeCancelled = true
    #else
      shapeTracker.cancel()
    #endif
    selectDrag = nil
    selectLasso = nil
  }

  #if os(macOS)
    /// A drag paints with Brush and erases with Eraser (or Option-drag with Brush), on the mask or
    /// the colours as Mask | Color says, selects with Select (a click marks a point, Option-click
    /// one to leave out, a drag a box, or with Rectangle and Lasso the shape dragged; modifiers
    /// don't change those), and moves the image with Move or while Space is held.
    ///
    /// `bounds` is the canvas's size: a stroke let go past it leaves no brush cursor behind, as no
    /// hover comes to clear it.
    private func dragGesture(_ canvas: CanvasState, points: Double, center: CGPoint, zoom: Double, frame: CGRect, bounds: CGSize) -> some Gesture {
      let colors = model.canvasTool.drawsOnLayer && model.canvasLayer == .color
      let paints = colors ? model.canPaintColor : model.canPaintMask && model.canvasTool != .move
      let selects = model.canvasTool == .select
      return DragGesture(minimumDistance: paints ? 0 : 2)
        .onChanged { value in
          // A fresh drag: one cancelled by the system never reached `onEnded` to clear this.
          if value.startLocation != dragStart {
            dragStart = value.startLocation
            shapeCancelled = false
          }
          // A pinch dropped the shape: the rest of the drag neither draws nor moves.
          if shapeCancelled { return }
          if paints, !spaceDown, gestureStart == nil {
            canvasFocused = true
            if selects, model.autoMask.selectMode != .smart {
              drawShape(from: value.startLocation, to: value.location, frame: frame, points: points)
            } else if selects {
              dragSelection(from: value.startLocation, to: value.location, frame: frame, points: points)
            } else if colors {
              paintColor(at: value.location, erases: model.canvasTool == .eraser || optionDown, center: center, zoom: zoom, points: points)
            } else {
              paint(at: value.location, erases: model.canvasTool == .eraser || optionDown, center: center, zoom: zoom, points: points)
            }
            // The Mac sends no hover while a button is down: the cursor follows the drag.
            if !selects { brushPointer.location = value.location }
          } else if liveStroke == nil, livePaint == nil, selectDrag == nil, selectLasso == nil {
            pan(canvas, by: value.translation, points: points)
          }
        }
        .onEnded { value in
          gestureStart = nil
          dragStart = nil
          if !selects {
            brushPointer.location = CGRect(origin: .zero, size: bounds).contains(value.location) ? value.location : nil
          }
          endStroke()
          if shapeCancelled {
            shapeCancelled = false
          } else if selects, model.autoMask.selectMode != .smart {
            endShape(from: value.startLocation, to: value.location)
          } else if selectDrag != nil {
            endSelection(from: value.startLocation, to: value.location, positive: !optionDown)
          }
          selectDrag = nil
          selectLasso = nil
        }
    }
  #else
    /// Apple Pencil paints (Eraser erases) on the layer Mask | Color picks, as a drag does on the
    /// Mac; one finger moves the image, and two zoom (`zoomGesture`). With Rectangle and Lasso
    /// Select one finger draws too, and two move and zoom (`shapeTouches`).
    ///
    /// `bounds` goes unused here: the brush cursor is cleared whenever the Pencil lifts, and hover
    /// brings it back over the canvas.
    private func dragGesture(_ canvas: CanvasState, points: Double, center: CGPoint, zoom: Double, frame: CGRect, bounds _: CGSize) -> some Gesture {
      SpatialEventGesture()
        .onChanged { events in
          let active = events.filter { $0.phase == .active }
          // Only while the mask can take a selection (the mode picker is disabled otherwise):
          // then fingers move the image as with any tool.
          if model.canvasTool == .select, model.autoMask.selectMode != .smart, model.canPaintMask {
            shapeTouches(events, canvas: canvas, frame: frame, points: points)
          } else if model.canvasTool == .select, let pencil = events.first(where: { $0.kind == .pencil }) {
            // With Select the Pencil marks: a tap a point, a drag a box.
            guard model.canPaintMask else { return }
            let start = pencilStart ?? pencil.location
            pencilStart = start
            dragSelection(from: start, to: pencil.location, frame: frame, points: points)
            if pencil.phase != .active {
              endSelection(from: start, to: pencil.location, positive: !model.autoMask.negative)
              pencilStart = nil
              pencilMarkedAt = Date()
            }
          } else if let pencil = active.first(where: { $0.kind == .pencil }) {
            // The cursor follows the Pencil's stroke (hover moves it before and after).
            brushPointer.location = pencil.location
            if model.canvasLayer == .color {
              guard model.canPaintColor else { return }
              paintColor(at: pencil.location, erases: model.canvasTool == .eraser, center: center, zoom: zoom, points: points)
            } else {
              guard model.canPaintMask else { return }
              paint(at: pencil.location, erases: model.canvasTool == .eraser, center: center, zoom: zoom, points: points)
            }
          } else if active.count == 1, let touch = active.first, liveStroke == nil, livePaint == nil {
            let start = touchStart ?? touch.location
            touchStart = start
            pan(canvas, by: CGSize(width: touch.location.x - start.x, height: touch.location.y - start.y), points: points)
          } else {
            touchStart = nil
          }
          if events.contains(where: { $0.kind == .pencil && $0.phase != .active }) {
            endStroke()
            // A Pencil that can't hover leaves no hover to clear it.
            brushPointer.location = nil
          }
        }
        .onEnded { events in
          gestureStart = nil
          touchStart = nil
          // A shape's touch lifted in the last events (or before them, unseen): it ends the shape,
          // unless it was cancelled.
          shapeActions(shapeTracker.end(Self.shapeTouches(events)), canvas: canvas, frame: frame, points: points)
          twoFinger = nil
          selectLasso = nil
          // A Pencil lifted in the gesture's last events, which `onChanged` doesn't see.
          if let start = pencilStart, let pencil = events.first(where: { $0.kind == .pencil }) {
            endSelection(from: start, to: pencil.location, positive: !model.autoMask.negative)
            pencilMarkedAt = Date()
          }
          pencilStart = nil
          selectDrag = nil
          if liveStroke != nil || livePaint != nil { brushPointer.location = nil }
          endStroke()
        }
    }

    /// Rectangle and Lasso on iPad: Apple Pencil, or one finger alone, draws the shape; two fingers
    /// move and zoom together (the rules, and why a lifted touch doesn't start a new shape, are
    /// `ShapeTouchTracker`'s).
    private func shapeTouches(_ events: SpatialEventCollection, canvas: CanvasState, frame: CGRect, points: Double) {
      shapeActions(shapeTracker.update(Self.shapeTouches(events)), canvas: canvas, frame: frame, points: points)
    }

    private static func shapeTouches(_ events: SpatialEventCollection) -> [ShapeTouchTracker<SpatialEventCollection.Event.ID>.Touch] {
      events.map { event in
        let phase: ShapeTouchTracker<SpatialEventCollection.Event.ID>.Phase = switch event.phase {
        case .active: .active
        case .ended: .ended
        default: .cancelled
        }
        return .init(id: event.id, isPencil: event.kind == .pencil, phase: phase, location: event.location)
      }
    }

    /// Carries out what the tracker decided.
    private func shapeActions(
      _ actions: [ShapeTouchTracker<SpatialEventCollection.Event.ID>.Action], canvas: CanvasState, frame: CGRect, points: Double
    ) {
      var pinched = false
      for action in actions {
        switch action {
        case .draw(let start, let location):
          drawShape(from: start, to: location, frame: frame, points: points)
        case .end(let start, let location, let pencil):
          endShape(from: start, to: location)
          if pencil { pencilMarkedAt = Date() }
        case .cancel:
          selectDrag = nil
          selectLasso = nil
        case .pinch(let ids, let a, let b):
          pinch(canvas, ids: ids, a, b, frame: frame, points: points)
          pinched = true
        }
      }
      if !pinched { twoFinger = nil }
    }

    /// Two fingers move and zoom the canvas together, keeping the image under them in place:
    /// with Rectangle and Lasso one finger draws, so there's no other way to move it.
    private func pinch(_ canvas: CanvasState, ids: [SpatialEventCollection.Event.ID], _ a: CGPoint, _ b: CGPoint, frame: CGRect, points: Double) {
      let center = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
      let distance = max(hypot(a.x - b.x, a.y - b.y), 1)
      let start = twoFinger.flatMap { $0.ids == ids ? $0 : nil }
        ?? (ids: ids, center: center, distance: distance, scale: canvas.effectiveScale, offset: canvas.offset)
      twoFinger = start
      canvas.scale = start.scale
      canvas.offset = start.offset
      canvas.zoom(
        to: start.scale * distance / start.distance,
        around: CGPoint(x: (start.center.x - frame.midX) / points, y: (start.center.y - frame.midY) / points))
      canvas.offset.width += (center.x - start.center.x) / points
      canvas.offset.height += (center.y - start.center.y) / points
    }

  #endif

  /// The canvas image's detail layers (`CreateModel.canvasDetail`) over it, each at its rectangle
  /// in image pixels times `scale` (points per image pixel).
  private func detailOverlay(_ layers: [Project.DetailLayer], scale: Double) -> some View {
    ZStack(alignment: .topLeading) {
      ForEach(layers.indices, id: \.self) { index in
        let layer = layers[index]
        Image(decorative: layer.image, scale: 1)
          .resizable()
          .interpolation(layer.rect.width * scale / Double(max(layer.image.width, 1)) > 2 ? .none : .high)
          .frame(width: layer.rect.width * scale, height: layer.rect.height * scale)
          .offset(x: layer.rect.minX * scale, y: layer.rect.minY * scale)
      }
    }
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }

  /// The mask in red over the image at Mask Opacity, with the stroke being painted.
  private func maskOverlay(imageSize _: CGSize, scale: Double) -> some View {
    ZStack {
      if let maskTint, !model.layersHidden {
        Image(decorative: maskTint, scale: 1)
          .resizable()
          .interpolation(.none)
          .opacity(model.maskOpacity)
      }
      if let liveStroke {
        Self.strokeCanvas(
          liveStroke.points, radius: liveStroke.radius, scale: scale,
          // Never quite invisible, even at Mask Opacity 0%, so you see what you're painting.
          color: liveStroke.erases ? .white.opacity(0.5) : .red.opacity(max(model.maskOpacity, 0.3)))
      }
    }
  }

  /// A stroke through `points` (image pixels) `radius` wide on each side, `scale` points per pixel.
  private static func strokeCanvas(_ points: [CGPoint], radius: Double, scale: Double, color: Color) -> some View {
    Canvas { context, _ in
      var path = Path()
      let points = points.map { CGPoint(x: $0.x * scale, y: $0.y * scale) }
      if points.count == 1, let point = points.first {
        let r = radius * scale
        path.addEllipse(in: CGRect(x: point.x - r, y: point.y - r, width: 2 * r, height: 2 * r))
        context.fill(path, with: .color(color))
      } else {
        path.addLines(points)
        context.stroke(
          path, with: .color(color), style: StrokeStyle(lineWidth: radius * 2 * scale, lineCap: .round, lineJoin: .round))
      }
    }
  }

  /// The paint layer over the image, with the colour stroke being drawn.
  private func paintOverlay(scale: Double) -> some View {
    ZStack {
      if let paintLayer, !model.layersHidden {
        Image(decorative: paintLayer, scale: 1)
          .resizable()
          .interpolation(.high)
      }
      if let livePaint {
        Self.strokeCanvas(
          livePaint.points, radius: livePaint.radius, scale: scale,
          color: livePaint.kind == .erase ? .white.opacity(0.5) : Color(cgColor: (livePaint.color ?? .black).cgColor))
      }
    }
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }

  /// The Select tool's preview tinted blue (apart from the mask's red), its points (green to
  /// include, red to leave out), its box or shape, and the rectangle or lasso being drawn, over
  /// the image.
  private func selectionOverlay(image: CGImage, scale: Double) -> some View {
    let session = model.autoMask
    let preview = session.preview.flatMap { $0.image === image ? $0.tint : nil }
    return ZStack {
      if let preview {
        Image(decorative: preview, scale: 1)
          .resizable()
          .interpolation(.none)
      }
      Canvas { context, _ in
        let box = selectDrag.map {
          CGRect(x: $0.start.x, y: $0.start.y, width: $0.end.x - $0.start.x, height: $0.end.y - $0.start.y).standardized
        } ?? session.box
        func outline(_ path: Path) {
          context.stroke(path, with: .color(.white), style: StrokeStyle(lineWidth: 2, dash: [5, 4]))
          context.stroke(path, with: .color(.black.opacity(0.6)), style: StrokeStyle(lineWidth: 1))
        }
        if let box {
          outline(Path(CGRect(x: box.minX * scale, y: box.minY * scale, width: box.width * scale, height: box.height * scale)))
        }
        if let lasso = selectLasso, lasso.count > 1 {
          // The outline drawn so far, and fainter, the straight line letting go will close it with.
          let scaled = lasso.map { CGPoint(x: $0.x * scale, y: $0.y * scale) }
          var path = Path()
          path.addLines(scaled)
          outline(path)
          if let first = scaled.first, let last = scaled.last {
            var closing = Path()
            closing.addLines([last, first])
            context.stroke(closing, with: .color(.white.opacity(0.5)), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
          }
        } else if selectDrag == nil, let shape = session.shape {
          // The shape the preview is of, as the box is drawn for Smart.
          switch shape {
          case .rect(let rect):
            outline(Path(CGRect(x: rect.minX * scale, y: rect.minY * scale, width: rect.width * scale, height: rect.height * scale)))
          case .polygon(let points):
            var path = Path()
            path.addLines(points.map { CGPoint(x: $0.x * scale, y: $0.y * scale) })
            path.closeSubpath()
            outline(path)
          }
        }
        for point in session.points {
          let center = CGPoint(x: point.location.x * scale, y: point.location.y * scale)
          let dot = Path(ellipseIn: CGRect(x: center.x - 6, y: center.y - 6, width: 12, height: 12))
          context.fill(dot, with: .color(point.positive ? .green : .red))
          context.stroke(dot, with: .color(.white), lineWidth: 2)
        }
      }
    }
  }

  /// The canvas image, and whether it's one of its own rather than a preview: a result shows as a
  /// preview until it's saved, and then is the canvas's image without another taking its place.
  private struct ShownImage: Equatable {
    var id: ObjectIdentifier?
    var isFinished: Bool
  }

  /// At full strength: Mask Opacity fades it as it's shown.
  private func updateMaskTint() {
    guard let image = model.image, let mask = model.canvasMask else { return maskTint = nil }
    maskTint = mask.tint(sourceSize: CGSize(width: image.width, height: image.height), alpha: 1)
  }

  /// The paint layer at the image's size, at most 2048 pixels on its long side. Left as it is while
  /// a run's preview covers the image (the paint is the image beneath's, and comes back with it);
  /// strokes added after the ones drawn go over the layer there is, so a stroke doesn't redraw
  /// (and decode) every fill before it.
  private func updatePaintLayer() {
    guard model.canvasShowsImage else { return }
    guard let image = model.image, let paint = model.canvasPaint else {
      paintLayer = nil
      paintLayerSource = nil
      return
    }
    let drawn = paintLayerSource.flatMap { $0.image === image ? $0.paint : nil }
    if drawn == paint { return }
    let scale = min(1, 2048 / Double(max(image.width, image.height)))
    let width = max(Int((Double(image.width) * scale).rounded()), 1), height = max(Int((Double(image.height) * scale).rounded()), 1)
    let pixels = (Double(width) / Double(image.width), Double(height) / Double(image.height))
    if let drawn, let base = paintLayer, paint.strokes.count > drawn.strokes.count,
       Array(paint.strokes.prefix(drawn.strokes.count)) == drawn.strokes
    {
      paintLayer = CanvasPaint(strokes: Array(paint.strokes.dropFirst(drawn.strokes.count)))
        .layer(width: width, height: height, scale: pixels, over: base)
    } else {
      paintLayer = paint.layer(width: width, height: height, scale: pixels)
    }
    paintLayerSource = (image, paint)
  }

  /// Pinch zoom, keeping the image point under the fingers in place.
  private func zoomGesture(_ canvas: CanvasState, frame: CGRect, points: Double, in size: CGSize)
    -> some Gesture
  {
    MagnifyGesture()
      .onChanged { value in
        // A pinch drops a Rectangle or Lasso being drawn (the drag running beside it would
        // otherwise commit it).
        let shapes = model.canvasTool == .select && model.autoMask.selectMode != .smart
        if shapes { cancelShape() }
        #if os(iOS)
          // There two fingers move and zoom together, in `shapeTouches` (only while the mask can
          // take a selection; otherwise fingers work as with any tool).
          if shapes, model.canPaintMask { return }
        #endif
        let start = gestureStart ?? (canvas.effectiveScale, canvas.offset)
        gestureStart = start
        let anchor = CGPoint(
          x: (value.startAnchor.x * size.width - frame.midX) / points,
          y: (value.startAnchor.y * size.height - frame.midY) / points)
        canvas.offset = start.offset
        canvas.scale = start.scale
        canvas.zoom(to: start.scale * value.magnification, around: anchor)
      }
      .onEnded { _ in gestureStart = nil }
  }

  @ViewBuilder private func contextMenu(_ canvas: CanvasState) -> some View {
    Button("Show Image Full Size") { model.viewingCanvasImage = true }
      .disabled(model.image == nil)
    Divider()
    Button("Copy Image") { if let image = model.canvasExportImage { HistoryStore.copy(image) } }
      .disabled(model.image == nil)
    // The files carry the image's settings, which a picture still being saved to the project takes
    // from its step.
    let exportable = model.canvasShowsUnsavedResult ? nil : model.image
    Button("Save Image…") { save() }
      .disabled(exportable == nil)
    Button("Save to Photos") { saveToPhotos() }
      .disabled(exportable == nil)
    ShareItem(
      exports: exportable.map { [model.canvasShare($0)] } ?? [],
      anchor: ShareAnchor.canvas)
    Divider()
    Button("Upscale…") { model.upscalingCanvasImage = true }
      .disabled(!model.canUpscaleCanvasImage)
    // With a mask on the canvas only the masked area changes, matched to the picture around it.
    Button(model.canvasColorMatchMask == nil ? "Match Colors to Original" : "Match Masked Colors to Surroundings") {
      model.matchCanvasColors()
    }
    .disabled(!model.canMatchCanvasColors)
    Button("Match Colors…") { model.openMatchColors() }
      .disabled(!model.canOpenMatchColors)
    Button("Keep Unchanged Pixels") { model.keepCanvasUnchanged() }
      .disabled(!model.canKeepCanvasUnchanged)
    Button("Keep Unchanged Pixels…") { model.openKeepUnchanged() }
      .disabled(!model.canOpenKeepUnchanged)
    Button("Extract Depth Map") { model.extractCanvasDepthMap() }
      .disabled(!model.canExtractCanvasDepthMap)
    Button("Open in Edit") {
      Task { await edit.openCanvasImage() }
      navigation.section = .edit
    }
    .disabled(!edit.canUseCanvasImage)
    Divider()
    MaskCopyItems(model: model, undoManager: undoManager)
    Button("Fill Mask with Color") { model.fillMask(undoManager: undoManager) }
      .disabled(!model.canFillMask)
    Button("Mask Colored Areas") { model.maskColoredAreas(undoManager: undoManager) }
      .disabled(!model.canMaskColoredAreas)
    Divider()
    CanvasContentItems(
      noun: "Image", addToMoodboardTitle: "Add to Moodboard",
      canLoadSettings: model.canvasImageSettings != nil,
      loadSettings: { model.loadCanvasImageSettings(undoManager: undoManager) },
      addToMoodboard: { model.addCanvasToMoodboard() })
    Divider()
    ZoomMenuItems(canvas: canvas)
    Divider()
    // The image's own History step; a video's frame isn't one (its clip's menu deletes the clip).
    let deletable = model.imageItem.flatMap { $0.isVideo ? nil : $0 }
    Button("Delete Image", role: .destructive) { model.pendingHistoryDelete = deletable.map { [$0] } }
      .disabled(deletable == nil)
  }

  /// Adds the image to Photos as a PNG carrying its settings, like Save Image.
  private func saveToPhotos() {
    guard let image = model.canvasExportImage else { return }
    let item = model.imageItem
    Task {
      do {
        let png: Data
        if let item {
          png = try await history.pngData(item)
        } else {
          guard let data = ImageTensor.png(image) else { throw ProjectError.badImage }
          png = data
        }
        try await PhotoLibrary.save([png])
      } catch {
        saveError = error.localizedDescription
      }
    }
  }

  /// Puts a dropped image on the canvas, or brings a dropped video into the project
  /// (`CreateModel.importVideo`), which Export Video… can then upscale.
  private func open(dropped provider: NSItemProvider) {
    Task {
      do {
        switch try await CanvasDrop.load(provider) {
        case .image(let image):
          model.setCanvasImage(image.image, metadata: image.metadata, filling: true)
        case .video(let url, let name):
          model.importVideo(url, name: name, moving: true)
        case nil: break
        }
      } catch {
        videoError = error.localizedDescription
      }
    }
  }

  /// Saves as PNG; a finished image carries its settings like History's Export.
  private func save() {
    guard let image = model.canvasExportImage else { return }
    let item = model.imageItem
    let history = history
    fileDialogs.save = FileDialogs.Save(
      file: ExportedFile(type: .png) {
        if let item { return try await history.pngData(item) }
        guard let png = ImageTensor.png(image) else { throw ProjectError.badImage }
        return png
      },
      name: (item.map(history.fileName(for:)) ?? history.project.name) + ".png"
    ) { result in
      if case .failure(let error) = result { saveError = error.localizedDescription }
    }
  }
}

/// Shown while an image is loading onto the canvas. It waits a moment first, so the usual quick
/// load doesn't flash it.
private struct CanvasLoadingIndicator: View {
  @State private var isVisible = false

  var body: some View {
    ProgressView()
      .controlSize(.large)
      .padding(16)
      .background(.regularMaterial, in: .rect(cornerRadius: 16))
      .accessibilityLabel("Loading image")
      .opacity(isVisible ? 1 : 0)
      .task {
        try? await Task.sleep(for: .milliseconds(250))
        isVisible = true
      }
  }
}

/// What goes on the canvas and comes from it, the same for an image and a video so the two menus
/// keep their order.
struct CanvasContentItems: View {
  let noun: String
  let addToMoodboardTitle: String
  let canLoadSettings: Bool
  let loadSettings: () -> Void
  let addToMoodboard: () -> Void
  /// False while a clip's frame on screen isn't known yet (its video hasn't loaded).
  var canAddToMoodboard = true
  @Environment(CreateModel.self) private var model
  @Environment(\.undoManager) private var undoManager

  var body: some View {
    Button("Open Image…") { model.imageImport = .canvas }
    Button("Open from Photos…") { model.photosImport = .canvas }
    Button("Open Video…") { model.videoOpen = true }
    Button("Open Video from Photos…") { model.videoPhotosOpen = true }
    Button("Paste Image") { model.pasteImage() }
    Button("New Sketch") { model.newSketch() }
    Button("Load Settings from \(noun)", action: loadSettings)
      .disabled(!canLoadSettings)
    Button(addToMoodboardTitle, action: addToMoodboard)
      .disabled(model.image == nil || !canAddToMoodboard)
    Button("Match Size to \(noun)") { model.matchSizeToImage(undoManager: undoManager) }
      .disabled(model.image == nil)
    Button("Clear Canvas") { model.clearCanvas() }
      .disabled(model.image == nil)
  }
}

/// Zoom In, Zoom Out, Zoom to Fit, Zoom to Fill and Actual Size, for the canvas menu and the View menu.
struct ZoomMenuItems: View {
  let canvas: CanvasState

  var body: some View {
    Button("Zoom In") { canvas.zoomIn() }
      .keyboardShortcut("=", modifiers: .command)
    Button("Zoom Out") { canvas.zoomOut() }
      .keyboardShortcut("-", modifiers: .command)
    Button("Zoom to Fit") { canvas.zoomToFit() }
      .keyboardShortcut("9", modifiers: .command)
    Button("Zoom to Fill") { canvas.zoomToFill() }
      .keyboardShortcut("f", modifiers: .command)
    Button("Actual Size") { canvas.zoom(to: 1) }
      .keyboardShortcut("0", modifiers: .command)
  }
}

/// − / zoom level / +, at the end of the status bar.
private struct ZoomControls: View {
  let canvas: CanvasState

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
      .help("Zoom level. Pinch or use ⌘+ and ⌘− to zoom, drag to move, double-click to fit.")
      Button { canvas.zoomIn() } label: { Label("Zoom In", systemImage: "plus").touchTarget() }
        .help("Zoom In (⌘+)")
    }
    .labelStyle(.iconOnly)
    .buttonStyle(.borderless)
  }
}

/// How the canvas is zoomed and moved. Owned by CreateModel so menu commands reach it.
@MainActor
@Observable
final class CanvasState {
  /// Frame pixels per image pixel (1 is actual size); nil fits the image to the frame.
  var scale: Double?
  /// The image's center relative to the frame's, in frame pixels.
  var offset: CGSize = .zero
  /// The scale that fits the image to the frame, kept current by the canvas.
  var fitScale: Double = 1
  /// The scale at which the image covers the frame, kept current by the canvas.
  var fillScale: Double = 1

  var effectiveScale: Double { scale ?? fitScale }

  private static let levels: [Double] = [
    0.1, 0.125, 0.25, 1 / 3, 0.5, 2 / 3, 0.75, 1, 1.5, 2, 3, 4, 6, 8, 12, 16,
  ]
  nonisolated static let range = 0.05...32.0

  func zoomIn() {
    zoom(to: Self.levels.first { $0 > effectiveScale * 1.01 } ?? Self.range.upperBound)
  }

  func zoomOut() {
    zoom(to: Self.levels.last { $0 < effectiveScale * 0.99 } ?? Self.range.lowerBound)
  }

  func zoomToFit() {
    scale = nil
    offset = .zero
  }

  /// Centers the image at the scale that covers the frame, so its longer side is cropped. An
  /// image of the frame's shape fills it fitted, and stays fitted.
  func zoomToFill() {
    offset = .zero
    scale = abs(fillScale - fitScale) < fitScale * 1e-6 ? nil : min(max(fillScale, Self.range.lowerBound), Self.range.upperBound)
  }

  /// Zooms keeping `anchor` (relative to the frame's center, in frame pixels) in place.
  func zoom(to newScale: Double, around anchor: CGPoint = .zero) {
    let old = effectiveScale
    let new = min(max(newScale, Self.range.lowerBound), Self.range.upperBound)
    let ratio = new / old
    offset = CGSize(
      width: anchor.x - (anchor.x - offset.width) * ratio,
      height: anchor.y - (anchor.y - offset.height) * ratio)
    scale = new
  }
}

/// Generation progress, or what happened last, above the prompt composer.
struct StatusBar: View {
  @Environment(CreateModel.self) private var model
  @Environment(Navigation.self) private var navigation
  @Environment(ModelLibrary.self) private var library

  var body: some View {
    #if os(macOS)
      HStack(spacing: 12) {
        if showsThumbnail { LiveThumbnail() }
        if let notice {
          label(notice).lineLimit(2)
        } else {
          activity
        }
        Spacer()
        downloads
        QueueStatus()
        CanvasToolControls()
        ZoomControls(canvas: model.canvas)
      }
      .font(.callout)
      .padding(.horizontal, 12)
      .frame(height: 32)
    #else
      VStack(alignment: .leading, spacing: 6) {
        if !library.presetDownloads.isEmpty {
          VStack(alignment: .leading, spacing: 4) { downloads }
        }
        // One row, else the status over the tools, else the tools on two rows as well. How they
        // break doesn't depend on a run's progress, so the canvas keeps its size through a run.
        ViewThatFits(in: .horizontal) {
          HStack(spacing: 12) {
            // A notice asks for more, so it gets the wider row the next layout has.
            status(idealWidth: notice == nil ? 200 : 480)
            QueueStatus().lineLimit(1).fixedSize()
            CanvasToolControls()
            ZoomControls(canvas: model.canvas)
          }
          VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
              status(idealWidth: 160)
              QueueStatus().lineLimit(1).fixedSize()
              ZoomControls(canvas: model.canvas)
            }
            HStack(spacing: 12) { CanvasToolControls() }
          }
          VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
              status(idealWidth: 60, minHeight: 20)
              QueueStatus().lineLimit(1).fixedSize()
            }
            HStack(spacing: 12) {
              CanvasToolControls(part: .layers)
              Spacer(minLength: 0)
              ZoomControls(canvas: model.canvas)
            }
            HStack(spacing: 12) { CanvasToolControls(part: .painting) }
          }
        }
      }
      .controlSize(.small)
      .font(.callout)
      .padding(.horizontal, 12)
      .padding(.vertical, 4)
    #endif
  }

  #if os(iOS)
    /// What's going on, at the width it's given: on one line when that fits, else stacked and
    /// smaller. `idealWidth` stands for its width in deciding how the bar's rows break.
    private func status(idealWidth: CGFloat, minHeight: CGFloat = 34) -> some View {
      HStack(spacing: 8) {
        if showsThumbnail { LiveThumbnail() }
        if let notice {
          label(notice).lineLimit(4)
        } else {
          ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { activity }
              .lineLimit(1)
            VStack(alignment: .leading, spacing: 2) { activity }
              .font(.caption)
              .lineLimit(1)
              .minimumScaleFactor(0.7)
          }
        }
      }
      .frame(minWidth: 0, idealWidth: idealWidth, maxWidth: .infinity, minHeight: minHeight, alignment: .leading)
    }
  #endif

  /// Something to read while nothing runs: an error, or why the next run won't take an input.
  private struct Notice {
    let text: String
    var isError = false
  }

  private var notice: Notice? {
    guard case .idle = model.phase, !model.isLoadingModel else { return nil }
    if let error = model.errorMessage { return Notice(text: error, isError: true) }
    let problem = model.runTargetMaskProblem ?? model.referenceVideoProblem ?? model.ideogram46Problem ?? model.paintProblem ?? model.statusNote
    return problem.map { Notice(text: $0) }
  }

  private func label(_ notice: Notice) -> some View {
    Label(notice.text, systemImage: notice.isError ? "exclamationmark.triangle" : "info.circle")
      .foregroundStyle(notice.isError ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
  }

  /// Only while the canvas shows something else: the way back to the running image. A
  /// detached job (an agent's edit_image) has no place on the canvas to go back to.
  private var showsThumbnail: Bool {
    guard case .running = model.phase else { return false }
    return !model.canvasFollowsRun && !model.foregroundRunIsOffCanvas
  }

  /// The run's progress, or how the last one ended.
  @ViewBuilder private var activity: some View {
    switch model.phase {
    case .idle where model.isLoadingModel:
      HStack(spacing: 12) {
        ProgressView().controlSize(.small)
        Text("Loading model…").foregroundStyle(.secondary)
      }
    case .idle:
      if model.lastSavedStep != nil {
        let took = model.imageItem.map { " in " + GenerationTime.text($0.sidecar.durationSeconds) } ?? ""
        Text("Saved to \(model.history.project.name)\(took)").foregroundStyle(.secondary)
        Button("Show in History") { navigation.section = .history }
          .linkButtonStyle()
      } else if let item = model.imageItem {
        Text("Generated in \(GenerationTime.text(item.sidecar.durationSeconds))")
          .foregroundStyle(.secondary)
      } else {
        Text("Ready").foregroundStyle(.secondary)
      }
    case .running(let message):
      Text(message).monospacedDigit()
      #if os(iOS)
        .layoutPriority(1)
      #endif
      if model.totalSteps > 0 {
        ProgressView(value: Double(model.step), total: Double(model.totalSteps))
          .frame(maxWidth: 320)
      }
      if let started = model.runStartedAt {
        TimelineView(.periodic(from: started, by: 1)) { context in
          let elapsed = GenerationTime.clock(context.date.timeIntervalSince(started))
          let left = model.estimatedRemaining(at: context.date).map {
            " · about \(GenerationTime.clock($0)) left"
          }
          Text(elapsed + (left ?? "")).monospacedDigit().foregroundStyle(.secondary)
        }
        #if os(iOS)
          .layoutPriority(1)
        #endif
      }
    case .cancelling:
      HStack(spacing: 12) {
        ProgressView().controlSize(.small)
        Text("Cancelling…")
      }
    }
  }

  /// A preset picked for a model that wasn't here: its download started from Create, so its
  /// progress and Cancel are here too.
  private var downloads: some View {
    ForEach(library.presetDownloads.values.map(\.model).sorted { $0.file < $1.file }, id: \.file) { download in
      #if os(macOS)
        Text("Downloading \(download.name)…").foregroundStyle(.secondary).lineLimit(1)
        ModelStatus(model: download, library: library).frame(maxWidth: 160)
      #else
        HStack(spacing: 12) {
          Text("Downloading \(download.name)…").foregroundStyle(.secondary).lineLimit(1)
          ModelStatus(model: download, library: library).frame(maxWidth: 160)
        }
      #endif
    }
  }
}

/// The running image's latest preview, in the status bar while the canvas shows something else.
/// Clicking it puts the canvas back on the run.
struct LiveThumbnail: View {
  @Environment(CreateModel.self) private var model

  var body: some View {
    Button {
      model.followRun()
    } label: {
      ZStack {
        Color.quaternaryLabel
        if let image = model.livePreview {
          Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fill)
        } else {
          // Before the first step's preview arrives.
          Image(systemName: "sparkles").font(.system(size: 11)).foregroundStyle(.secondary)
        }
      }
      .frame(width: 24, height: 24)
      .clipShape(.rect(cornerRadius: 3))
      .contentShape(.rect)
      .touchTarget()
    }
    .buttonStyle(.plain)
    .help("The image being generated. Click to show it on the canvas.")
    .accessibilityLabel("The image being generated")
    .accessibilityHint("Shows it on the canvas")
  }
}

/// The handle between the canvas and the composer: drag it to make the prompt box taller or shorter.
struct PromptSplitter: View {
  static let linesKey = "promptLines"
  nonisolated static let lines = 1...30
  /// The heights the prompt box can show here.
  var limits = lines
  @AppStorage(linesKey, store: RunDefaults.store) private var promptLines = 3
  @State private var startLines: Int?

  private var shownLines: Int { Self.clamped(promptLines, to: limits) }

  nonisolated static func clamped(_ lines: Int, to limits: ClosedRange<Int>) -> Int {
    min(max(lines, limits.lowerBound), limits.upperBound)
  }

  /// Keeps `lines` only when the box changes with it: the saved height may be one that only larger
  /// windows have room for.
  private func resize(to lines: Int) {
    let lines = Self.clamped(lines, to: limits)
    if lines != shownLines { promptLines = lines }
  }

  var body: some View {
    Capsule()
      .fill(.tertiary)
      .frame(width: 36, height: 4)
      .frame(maxWidth: .infinity)
      .frame(height: 10)
      .contentShape(.rect)
      .rowResizePointer()
      .gesture(
        DragGesture(minimumDistance: 1, coordinateSpace: .global)
          .onChanged { value in
            let start = startLines ?? shownLines
            startLines = start
            // About one body-text line per 16 pt dragged; up makes the box taller.
            resize(to: start + Int((-value.translation.height / 16).rounded()))
          }
          .onEnded { _ in startLines = nil }
      )
      .onTapGesture(count: 2) { resize(to: 3) }
      .help("Drag to resize the prompt box. Double-click for the default size.")
  }
}

/// The latest images in the project, newest first. Clicking one makes it the current step (the
/// next run follows it, branching when it isn't the newest) and uses its settings. Chronological
/// lists the newest images of every branch; Current Lineage lists the current step's line: its
/// ancestors, it, and the newest images beyond it.
struct RecentStrip: View {
  @Environment(CreateModel.self) private var model
  @Environment(HistoryStore.self) private var history
  @Environment(\.undoManager) private var undoManager
  @AppStorage("recentStripMode", store: RunDefaults.store) private var mode = Mode.chronological
  /// Shared with History's Show Inputs.
  @AppStorage(EntryBadge.showsEntriesKey, store: RunDefaults.store) private var showsEntries = true

  enum Mode: String {
    case chronological, lineage
  }

  var body: some View {
    if !history.items.isEmpty {
      let items = Self.items(history, lineage: mode == .lineage, showsEntries: showsEntries)
      let current = history.currentItem?.tensorId
      HStack(spacing: 8) {
        Picker("Recent Images", selection: $mode) {
          Label("Chronological", systemImage: "clock").tag(Mode.chronological)
          Label("Current Lineage", systemImage: "arrow.triangle.branch").tag(Mode.lineage)
        }
        .pickerStyle(.segmented)
        .labelStyle(.iconOnly)
        .labelsHidden()
        .compactPickerSize()
        .fixedSize()
        .help(mode == .lineage
          ? "Current lineage: the current image's ancestors and the newest images after it"
          : "Chronological: the newest images on every branch")
        .padding(.leading, 12)
        Toggle(isOn: $showsEntries) {
          Label("Show Inputs", systemImage: "square.and.arrow.down.on.square")
        }
        .toggleStyle(.button)
        .labelStyle(.iconOnly)
        .compactPickerSize()
        .help("Show the inputs runs went in with: images brought in, moodboard changes, cleared canvases and masks")
        ScrollViewReader { scroller in
          ScrollView(.horizontal) {
            LazyHStack(spacing: 6) {
              ForEach(items, id: \.tensorId) { item in
                thumbnail(item, isCurrent: current == item.tensorId)
                  .id(item.tensorId)
              }
            }
            .padding(.trailing, 12)
          }
          .scrollIndicators(.never)
          .onChange(of: current) { if let current { withAnimation { scroller.scrollTo(current) } } }
        }
      }
      .frame(height: 48)
    }
  }

  /// What the strip lists: the current lineage, or the newest 24, without input entries unless
  /// Show Inputs is on (`EntryBadge.isListed`).
  static func items(_ history: HistoryStore, lineage: Bool, showsEntries: Bool) -> [HistoryItem] {
    let listed = { (item: HistoryItem) in EntryBadge.isListed(item, showsEntries: showsEntries) }
    return lineage ? history.currentLineage.filter(listed) : Array(history.items.lazy.filter(listed).prefix(24))
  }

  private func pickUp(_ item: HistoryItem) {
    if item.isEntry {
      // Its canvas and moodboard come back; it has no settings of its own.
      model.restore(entry: item)
    } else if model.canUse(item) {
      model.use(item, restoreInput: false)
    } else {
      model.showWithPrompt(item, undoManager: undoManager)
    }
  }

  private func thumbnail(_ item: HistoryItem, isCurrent: Bool) -> some View {
    Thumbnail(item: item)
      .frame(width: 44, height: 44)
      .clipShape(.rect(cornerRadius: 4))
      .overlay(alignment: .topLeading) {
        if item.isEntry {
          EntryBadge(item: item)
            .modifier(StripBadge())
        } else if item.isImported {
          ImportedBadge()
            .modifier(StripBadge())
        } else if item.isVideo {
          Image(systemName: "film")
            .font(.system(size: 8, weight: .semibold))
            .padding(2)
            .background(.black.opacity(0.6), in: .rect(cornerRadius: 2))
            .foregroundStyle(.white)
            .padding(2)
            .help("Video")
        }
      }
      .overlay(alignment: .bottomTrailing) {
        let branches = history.children(of: item).count
        if branches > 1 {
          HStack(spacing: 1) {
            Image(systemName: "arrow.triangle.branch")
            Text("\(branches)")
          }
          .font(.system(size: 8, weight: .semibold))
          .padding(.horizontal, 3)
          .padding(.vertical, 1)
          .background(.black.opacity(0.6), in: .capsule)
          .foregroundStyle(.white)
          .padding(2)
          .help("\(branches) branches follow this image")
        }
      }
      .overlay { SelectionRing(shown: isCurrent, cornerRadius: 4, lineWidth: 2) }
      .contentShape(.rect)
      // Picks up from this image, itself on the canvas (not an Edit step's input). While a
      // run is going, or without its model, only the prompt and size come back.
      .onTapGesture { pickUp(item) }
      .accessibleButton(item.accessibilityDescription, isSelected: isCurrent) { pickUp(item) }
      .draggable(history.dragExport(item))
      .help(
        item.entryReason.map { "\($0.title) input. Click to put its canvas and moodboard back; the next image follows it." }
          ?? "\(item.sidecar.prompt)\n\(GenerationTime.text(item.sidecar.durationSeconds)). Click to use its settings; the next image follows it.")
      .contextMenu {
        Button("Use Settings") { model.use(item, loadImage: false) }
          .disabled(!model.canUse(item))
        Button("Use as Input") {
          model.show(item)
          model.canvasMode = .edit
        }
        .disabled(!item.hasImage)
        Button("Add to Moodboard") {
          Task { if let image = await history.image(for: item) { model.moodboard.add(image) } }
        }
        .disabled(!item.hasImage)
        Button("Copy Image") { Task { await history.copyImage(item) } }
          .disabled(!item.hasImage)
        MaskMenu(item: item, undoManager: undoManager)
        Divider()
        Button("Delete", role: .destructive) { model.pendingHistoryDelete = [item] }
      }
  }
}

/// History's text badge at the strip's size.
private struct StripBadge: ViewModifier {
  func body(content: Content) -> some View {
    content
    #if os(iOS)
      // On one line within the 44-point thumbnail once scaled.
      .lineLimit(1)
      .minimumScaleFactor(0.5)
      .frame(width: 52, alignment: .leading)
    #endif
      .scaleEffect(0.8, anchor: .topLeading)
      .padding(1)
  }
}

/// How generation times read in Create and History.
enum GenerationTime {
  /// "12.3s", "1m 4.2s".
  static func text(_ seconds: Double) -> String {
    Duration.seconds(seconds).formatted(.units(width: .narrow, fractionalPart: .show(length: 1)))
  }

  /// "0:12", for the running clock.
  static func clock(_ seconds: Double) -> String {
    Duration.seconds(seconds.rounded()).formatted(.time(pattern: .minuteSecond))
  }
}

/// The prompt box under the canvas: grows to about six lines, with the negative prompt tucked
/// under a disclosure and Generate beside it.
struct PromptComposer: View {
  #if os(iOS)
    /// The most lines of prompt the window has room for, with the controls beside it.
    var mostLines = PromptSplitter.lines.upperBound
    /// Little height for the canvas: the controls are smaller.
    var isShort = false
    /// Set to the heights the prompt box can show, for the splitter.
    @Binding var lineLimits: ClosedRange<Int>
  #endif
  @Environment(CreateModel.self) private var model
  /// For a Select selection Generate adds to the mask first (one undo step).
  @Environment(\.undoManager) private var undoManager
  @AppStorage("showNegativePrompt", store: RunDefaults.store) private var showNegative = false
  @AppStorage(PromptSplitter.linesKey, store: RunDefaults.store) private var promptLines = 3
  @FocusState private var promptFocused: Bool
  /// The focused box while a style shows one per tag.
  @FocusState private var focusedTag: String?
  #if os(iOS)
    @State private var fit = Fit.beside
    /// Too narrow for full-size controls on two rows.
    @State private var isTiny = false
    private var isTight: Bool { isShort || isTiny || fit == .besideSmall }

    /// Where the controls go for the composer's width.
    private nonisolated enum Fit {
      case beside
      /// Beside the prompt, with Layout as an icon.
      case besideTight
      /// Beside the prompt, smaller too: with the sidebar and the inspector open on an iPad mini
      /// in landscape, where the canvas has no height to spare for the controls.
      case besideSmall
      case under

      init(width: CGFloat, hasLayout: Bool) {
        self = switch width {
        case ..<(hasLayout ? 550 : 520): .under
        case ..<(hasLayout ? 660 : 590): .besideSmall
        case ..<760 where hasLayout: .besideTight
        default: .beside
        }
      }
    }
  #endif

  /// The prompt box's height in lines.
  private var shownLines: Int {
    #if os(macOS)
      promptLines
    #else
      PromptSplitter.clamped(promptLines, to: shownLimits)
    #endif
  }

  #if os(iOS)
    /// Beside the prompt, the controls' two rows are four lines tall (three when smaller); under
    /// it, they take the height of about seven more.
    private var shownLimits: ClosedRange<Int> {
      if fit == .under { return 1...max(mostLines - 7, 1) }
      let least = isTight ? 3 : 4
      return least...max(mostLines, least)
    }
  #endif

  var body: some View {
    @Bindable var model = model
    VStack(alignment: .leading, spacing: 6) {
      #if os(macOS)
        HStack(alignment: .bottom, spacing: 10) {
          promptArea
          // Beside the prompt, as wide as the buttons at the bottom: the style, Layout and the mode
          // above them.
          ComposerColumn(spacing: 8) {
            rating
            // Takes the column's width rather than setting it, so a long name is cut short.
            StyleControls()
              .layoutValue(key: ComposerColumn.FollowsWidth.self, value: true)
            HStack(spacing: 6) {
              layoutToggle
              modePicker
            }
            buttons
          }
        }
      #else
        ComposerLayout(isStacked: fit == .under) {
          promptArea
          rating.composerControl(row: 0)
          StyleControls().composerControl(row: 0, minWidth: isTight ? 150 : 180, idealWidth: 230)
          layoutToggle.composerControl(row: 1)
          modePicker.composerControl(row: 1, minWidth: 136, idealWidth: 160)
          buttons.composerControl(row: 1)
        }
        .environment(\.composerIsTight, isTight)
      #endif
      DisclosureGroup(isExpanded: $showNegative) {
        TextField("What to avoid", text: $model.negativePrompt, axis: .vertical)
          .lineLimit(1...4)
          .textFieldStyle(.roundedBorder)
      } label: {
        ClickableLabel("Negative Prompt", isExpanded: $showNegative)
      }
      .font(.callout)
    }
    .padding(.horizontal, 12)
    .padding(.vertical, verticalPadding)
    .onChange(of: model.focusPromptRequest) {
      if model.style != nil { focusedTag = Style.subject } else { promptFocused = true }
    }
    #if os(iOS)
      .onGeometryChange(for: Fit.self) { [hasLayout = model.layoutFormat != nil] in
        Fit(width: $0.size.width, hasLayout: hasLayout)
      } action: {
        fit = $0
      }
      .onGeometryChange(for: Bool.self) { $0.size.width < 380 } action: { isTiny = $0 }
      .onChange(of: shownLimits, initial: true) { lineLimits = shownLimits }
    #endif
  }

  private var verticalPadding: CGFloat {
    #if os(macOS)
      12
    #else
      isTight ? 6 : 12
    #endif
  }

  private var promptArea: some View {
    Group {
      if let style = model.style {
        tagFields(style)
      } else {
        promptField.focused($promptFocused)
      }
    }
    .promptBox(focused: promptFocused || focusedTag != nil)
    .help("Prompt. ⌘↩ generates. ⌘L focuses this field.")
  }

  /// The rating of the image on the canvas, as in History.
  @ViewBuilder private var rating: some View {
    let item = model.imageItem
    if model.canvasShowsRating {
      StarRating(stars: item.map(model.history.rating(of:)) ?? 0) { stars in
        if let item { model.history.setRating(stars, for: [item]) }
      }
      .imageScale(.large)
      // A picture still being saved has no step to rate yet.
      .disabled(item == nil)
    }
  }

  @ViewBuilder private var layoutToggle: some View {
    if model.layoutFormat != nil {
      let isInstructionCaption = model.layout == nil && LayoutPrompt.isInstructionCaption(model.prompt)
      Toggle(
        isOn: Binding(get: { model.layout != nil }, set: { $0 ? model.openLayout() : model.closeLayout() })
      ) {
        #if os(macOS)
          Label("Layout", systemImage: "rectangle.3.group")
        #else
          if fit == .beside {
            Label("Layout", systemImage: "rectangle.3.group")
          } else {
            Label("Layout", systemImage: "rectangle.3.group").labelStyle(.iconOnly)
          }
        #endif
      }
      .toggleStyle(.button)
      .composerControlSize()
      .fixedSize()
      .disabled(isInstructionCaption)
      .help(
        isInstructionCaption
          ? "The prompt is an edit's instruction caption, which isn't a layout."
          : "Draw boxes on the canvas and say what goes in each. The prompt is written in this model's layout format.")
    }
  }

  /// Generate starts from the prompt; Edit also sends the canvas.
  private var modePicker: some View {
    Picker(
      "Mode", selection: Binding(get: { model.effectiveCanvasMode }, set: { model.canvasMode = $0 })
    ) {
      Text("Generate").tag(CreateModel.CanvasMode.generate)
      Text("Edit").tag(CreateModel.CanvasMode.edit)
    }
    .pickerStyle(.segmented)
    .labelsHidden()
    .composerControlSize()
    .frame(maxWidth: .infinity)
    .disabled(!model.canEdit)
    .help(
      model.canEdit
        ? "Generate starts from the prompt alone. Edit also sends the canvas: what's inside the frame is the input, and empty areas are filled in."
        : "This model doesn't take image inputs, so it always generates from the prompt. Lower Strength below 100% in the inspector to edit from the canvas.")
  }

  /// Stop, the image count and Generate.
  private var buttons: some View {
    GlassEffectContainer(spacing: 8) {
      HStack(spacing: 8) {
        // Always shown so the row never shifts; disabled while idle.
        Button {
          model.cancel()
        } label: {
          Label("Stop", systemImage: "stop.fill")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.glass)
        .help("Stop this image; the queue goes on (Esc)")
        .keyboardShortcut(.escape, modifiers: [])
        .disabled(!model.isRunning || model.phase == .cancelling)
        CountControl()
        Button {
          model.generate(undoManager: undoManager)
        } label: {
          Label("Generate", systemImage: model.isRunning ? "text.badge.plus" : "sparkles")
        }
        .labelStyle(.iconOnly)
        .help(model.referenceVideoProblem ?? model.ideogram46Problem ?? (model.isRunning ? "Add to Queue (⌘↩)" : "Generate (⌘↩)"))
        .buttonStyle(.glassProminent)
        .keyboardShortcut(.return, modifiers: .command)
        .disabled(!model.canPressGenerate)
      }
      #if os(macOS)
        .controlSize(.large)
      #else
        .composerControlSize()
      #endif
    }
  }

  /// Follows the window's corners, never tighter than a text field's.
  /// On the Mac a vertical text field doesn't scroll with the trackpad or mouse wheel, only by
  /// moving the caret, so there the prompt is a text editor sized to the same number of lines.
  /// With a style, one box per tag of its template in place of the prompt box, in the space the
  /// prompt box takes; `SUBJECT` is the prompt.
  private func tagFields(_ style: Style) -> some View {
    StyleTagFields(
      tags: style.tags, lines: shownLines, focus: $focusedTag, text: tagBinding, prompt: tagPrompt,
      submit: { model.generate(undoManager: undoManager) })
  }

  private func tagBinding(_ tag: String) -> Binding<String> {
    if tag == Style.subject {
      return Binding(get: { model.prompt }, set: { model.prompt = $0 })
    }
    return Binding(get: { model.styleValues[tag] ?? "" }, set: { model.styleValues[tag] = $0 })
  }

  /// A box's placeholder: the style's default for the tag, which an empty box uses.
  private func tagPrompt(_ tag: String) -> String {
    if let fallback = model.style?.defaults[tag] { return fallback }
    return tag == Style.subject ? "Describe the subject…" : "Optional: left out when empty"
  }

  @ViewBuilder private var promptField: some View {
    @Bindable var model = model
    #if os(macOS)
      Text(verbatim: " ")
        .lineLimit(shownLines, reservesSpace: true)
        .font(.body)
        .frame(maxWidth: .infinity)
        .hidden()
        .overlay {
          TextEditor(text: $model.prompt)
            .font(.body)
            .scrollContentBackground(.hidden)
            // The editor's own inset: line it up with where the field's text sat.
            .padding(.horizontal, -5)
        }
        .overlay(alignment: .topLeading) {
          if model.prompt.isEmpty {
            Text("Describe the image…")
              .font(.body)
              .foregroundStyle(.placeholder)
              .allowsHitTesting(false)
          }
        }
    #else
      TextField("Describe the image…", text: $model.prompt, axis: .vertical)
        .lineLimit(shownLines, reservesSpace: true)
        .textFieldStyle(.plain)
        .font(.body)
        .onSubmit { model.generate(undoManager: undoManager) }
    #endif
  }

  /// Follows the window's corners, never tighter than a text field's.
  static let fieldShape = ConcentricRectangle(corners: .concentric(minimum: .fixed(8)), isUniform: true)
}

#if os(macOS)
/// The controls beside the prompt, stacked and trailing-aligned: as wide as the widest at its own
/// size (the buttons, or Layout beside the mode switch), each given that width. A view marked
/// `FollowsWidth` doesn't count toward it.
struct ComposerColumn: Layout {
  var spacing: CGFloat

  struct FollowsWidth: LayoutValueKey {
    static let defaultValue = false
  }

  private func width(_ subviews: Subviews) -> CGFloat {
    subviews.filter { !$0[FollowsWidth.self] }.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0
  }

  func sizeThatFits(proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
    let width = width(subviews)
    let heights = subviews.map { $0.sizeThatFits(ProposedViewSize(width: width, height: nil)).height }
    return CGSize(width: width, height: heights.reduce(0, +) + spacing * CGFloat(max(subviews.count - 1, 0)))
  }

  func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
    let width = width(subviews)
    var y = bounds.minY
    for subview in subviews {
      let size = subview.sizeThatFits(ProposedViewSize(width: width, height: nil))
      subview.place(
        at: CGPoint(x: bounds.maxX, y: y), anchor: .topTrailing, proposal: ProposedViewSize(width: width, height: size.height))
      y += size.height + spacing
    }
  }
}
#else
/// The prompt and its controls on iPad. The controls make two rows: beside the prompt, at its
/// bottom, or stacked under it at the full width. A row's flexible controls share its spare width,
/// and a row that still doesn't fit wraps. One layout for both, so the prompt keeps its focus when
/// a window changes size.
struct ComposerLayout: Layout {
  let isStacked: Bool
  private static let spacing: CGFloat = 8
  /// Between the prompt and the controls beside it.
  private static let gap: CGFloat = 10
  /// The prompt's width before the controls beside it take more than they need.
  private static let promptWidth: CGFloat = 250

  struct Control {
    var row = 0
    var minWidth: CGFloat?
    var idealWidth: CGFloat?
  }

  struct ControlKey: LayoutValueKey {
    static let defaultValue: Control? = nil
  }

  private struct Item {
    let subview: LayoutSubview
    let minWidth: CGFloat
    let idealWidth: CGFloat
    let flexible: Bool
  }

  private struct Placed {
    let subview: LayoutSubview
    /// Its place among the controls.
    let frame: CGRect
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
    let width = proposal.width ?? 600
    let layout = arrange(width: width, subviews: subviews)
    let height = isStacked ? layout.promptSize.height + Self.spacing + layout.controlsSize.height : max(layout.promptSize.height, layout.controlsSize.height)
    return CGSize(width: width, height: height)
  }

  func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
    guard let prompt = subviews.first else { return }
    let layout = arrange(width: bounds.width, subviews: subviews)
    prompt.place(
      at: isStacked ? bounds.origin : CGPoint(x: bounds.minX, y: bounds.maxY - layout.promptSize.height),
      proposal: ProposedViewSize(layout.promptSize))
    let origin = CGPoint(x: bounds.maxX - layout.controlsSize.width, y: bounds.maxY - layout.controlsSize.height)
    for control in layout.controls {
      control.subview.place(
        at: CGPoint(x: origin.x + control.frame.minX, y: origin.y + control.frame.minY), proposal: ProposedViewSize(control.frame.size))
    }
  }

  private func arrange(width: CGFloat, subviews: Subviews) -> (promptSize: CGSize, controlsSize: CGSize, controls: [Placed]) {
    guard let prompt = subviews.first else { return (.zero, .zero, []) }
    var rows: [[Item]] = [[], []]
    for subview in subviews.dropFirst() {
      let control = subview[ControlKey.self] ?? Control()
      let natural = subview.sizeThatFits(.unspecified).width
      rows[min(control.row, 1)].append(
        Item(
          subview: subview, minWidth: control.minWidth ?? natural, idealWidth: control.idealWidth ?? natural,
          flexible: control.minWidth != nil))
    }
    func widest(_ width: KeyPath<Item, CGFloat>) -> CGFloat {
      rows.map { $0.map { $0[keyPath: width] }.reduce(0, +) + Self.spacing * CGFloat(max($0.count - 1, 0)) }.max() ?? 0
    }
    let controlsWidth = isStacked ? width : min(max(width - Self.gap - Self.promptWidth, widest(\.minWidth)), widest(\.idealWidth))
    let promptWidth = isStacked ? width : max(width - Self.gap - controlsWidth, 0)

    var placed: [Placed] = []
    var y: CGFloat = 0
    for row in rows.flatMap({ wrap($0, width: controlsWidth) }) {
      let used = row.map(\.minWidth).reduce(0, +) + Self.spacing * CGFloat(row.count - 1)
      let flexible = row.count(where: \.flexible)
      let spare = max(controlsWidth - used, 0)
      var x = flexible == 0 ? spare : 0
      let sizes = row.map { item in
        let width = min(item.minWidth + (item.flexible ? spare / CGFloat(flexible) : 0), controlsWidth)
        return CGSize(width: width, height: item.subview.sizeThatFits(ProposedViewSize(width: width, height: nil)).height)
      }
      let height = sizes.map(\.height).max() ?? 0
      for (item, size) in zip(row, sizes) {
        placed.append(Placed(subview: item.subview, frame: CGRect(origin: CGPoint(x: x, y: y + (height - size.height) / 2), size: size)))
        x += size.width + Self.spacing
      }
      y += height + Self.spacing
    }
    let promptHeight = prompt.sizeThatFits(ProposedViewSize(width: promptWidth, height: nil)).height
    return (CGSize(width: promptWidth, height: promptHeight), CGSize(width: controlsWidth, height: max(y - Self.spacing, 0)), placed)
  }

  private func wrap(_ items: [Item], width: CGFloat) -> [[Item]] {
    var rows: [[Item]] = []
    var used: CGFloat = 0
    for item in items {
      if !rows.isEmpty, used + Self.spacing + item.minWidth <= width {
        rows[rows.count - 1].append(item)
        used += Self.spacing + item.minWidth
      } else {
        rows.append([item])
        used = item.minWidth
      }
    }
    return rows
  }
}

fileprivate extension View {
  /// Places a control in one of `ComposerLayout`'s two rows. With a `minWidth` it's flexible: as
  /// narrow as that where room is short, and wider as its row allows.
  func composerControl(row: Int, minWidth: CGFloat? = nil, idealWidth: CGFloat? = nil) -> some View {
    layoutValue(key: ComposerLayout.ControlKey.self, value: ComposerLayout.Control(row: row, minWidth: minWidth, idealWidth: idealWidth))
  }
}
#endif

#if os(iOS)
  fileprivate extension EnvironmentValues {
    /// The window leaves the composer little room, so its controls are smaller.
    @Entry var composerIsTight = false
  }

  private struct ComposerControlSize: ViewModifier {
    @Environment(\.composerIsTight) private var isTight

    func body(content: Content) -> some View { content.controlSize(isTight ? .regular : .large) }
  }
#endif

extension View {
  /// The size of a control beside the prompt: `compactPickerSize`, but smaller on an iPad where
  /// the window is short of room.
  func composerControlSize() -> some View {
    #if os(macOS)
      compactPickerSize()
    #else
      modifier(ComposerControlSize())
    #endif
  }
}

/// How many images Generate makes, beside the Generate button.
struct CountControl: View {
  @Environment(CreateModel.self) private var model

  var body: some View {
    @Bindable var model = model
    Menu("×\(model.count)") {
      Picker("Images", selection: $model.count) {
        ForEach([1, 2, 3, 4, 6, 8, 12, 16], id: \.self) { Text("\($0)").tag($0) }
      }
      .pickerStyle(.inline)
    }
    .menuIndicator(.hidden)
    .menuStyle(.button)
    .buttonStyle(.glass)
    .monospacedDigit()
    .fixedSize()
    .help(
      model.seedLocked
        ? "Images per Generate. With a set seed they count up from it."
        : "Images per Generate, each with its own random seed.")
  }
}

/// Waiting jobs, beside the zoom controls: a link to the Queue.
struct QueueStatus: View {
  @Environment(CreateModel.self) private var model
  @Environment(Navigation.self) private var navigation

  var body: some View {
    let queue = model.queue
    let waiting = queue.waiting.count
    if waiting > 0 || queue.isPaused {
      Button(queue.isPaused ? "Paused · \(waiting) waiting" : "\(waiting) waiting") {
        navigation.section = .queue
      }
      .linkButtonStyle()
      .monospacedDigit()
      .help("Show the Queue")
    }
  }
}

struct SeedControls: View {
  @Environment(CreateModel.self) private var model

  var body: some View {
    @Bindable var model = model
    InspectorRow {
      Text("Seed")
    } control: {
      HStack(spacing: 6) {
        TextField(
          "Seed",
          value: Binding(
            get: { model.seed },
            set: { model.seed = $0 }), format: .number.grouping(.never)
        )
        .labelsHidden()
        .multilineTextAlignment(.trailing)
        .frame(maxWidth: 120)
        // Always random rolls a new seed on every Generate, so the field only shows the last one.
        .disabled(!model.seedLocked)
        Button {
          model.rollSeed()
        } label: {
          Image(systemName: "dice")
        }
        .buttonStyle(.borderless)
        .disabled(!model.seedLocked)
        .help("New random seed (⌘R)")
        .accessibilityLabel("New random seed")
        Toggle("Random", isOn: Binding(get: { !model.seedLocked }, set: { model.seedLocked = !$0 }))
          .checkboxToggleStyle()
          .help(
            model.seedLocked
              ? "Every generation uses this seed. Check to roll a new one each time."
              : "Always random: every generation rolls a new seed. The field shows the last one.")
      }
    }
    .help("The random seed. Uncheck Random and set a seed to reproduce an image.")
  }
}

/// Settings ▸ Models: where models and LoRAs live.
struct ModelsSettingsView: View {
  @Environment(CreateModel.self) private var model
  @State private var directory = ""
  @State private var choosing = false
  @State private var importingDrawThings = false
  @State private var allowingDrawThings = false
  @FocusState private var directoryFocused: Bool

  var body: some View {
    #if os(macOS)
      macBody
    #else
      Form {
        Section {
          FolderSetting(
            title: "Models folder", path: model.modelsDirectory,
            defaultPath: AppSettings.defaultModelsDirectory,
            choose: { url in
              FolderBookmarks.remember(url)
              if model.modelsDirectory != AppSettings.defaultModelsDirectory {
                FolderBookmarks.forget(model.modelsDirectory)
              }
              model.setModelsDirectory(url.path)
            },
            useDefault: { model.useDefaultModelsDirectory() })
        } footer: {
          Text("Models you download are saved here. The default is in Atelier's folder in Files.")
        }
        AdditionalModelFoldersSection()
        drawThingsSection
        HuggingFaceTokenSection()
      }
      .settingsForm()
      .sheet(isPresented: $importingDrawThings) { DrawThingsImportSheet() }
    #endif
  }

  private var drawThingsSection: some View {
    let sync = DrawThingsSync.shared
    return Section {
      HStack {
        Button("Import from Draw Things…") { importingDrawThings = true }
        Button("Sync from Draw Things") {
          if DrawThingsLists.needsContainerAccess {
            allowingDrawThings = true
          } else {
            Task { await model.syncFromDrawThings() }
          }
        }
        .disabled(sync.sources.isEmpty || sync.isSyncing)
        .help(sync.sources.isEmpty ? "Import from Draw Things first to choose its folder" : "Reads Draw Things' model lists again now")
        // Choosing a folder in Draw Things' container is what makes macOS allow reading it.
        .fileImporter(isPresented: $allowingDrawThings, allowedContentTypes: [.folder]) { result in
          if case .success = result { Task { await model.syncFromDrawThings() } }
        }
        .fileDialogDefaultDirectory(DrawThingsApp.documents)
      }
      if let status = sync.status.text {
        Text(status).font(.caption).foregroundStyle(.secondary)
      }
    } header: {
      Text("Draw Things")
    } footer: {
      Text("Shares the folders that hold its models, keeps a read-only copy of its model lists in sync, and brings over saved configurations and projects. You choose what, and nothing changes until you confirm.")
    }
  }

  private var macBody: some View {
    Form {
      Section {
        LabeledContent("Models directory") {
          HStack {
            TextField("Path", text: $directory)
              .labelsHidden()
              .focused($directoryFocused)
              .settingsFieldWidth()
            Button("Choose…") { choosing = true }
          }
        }
        HStack {
          Spacer()
          Button("Apply") { model.setModelsDirectory(directory) }
            .disabled(directory == model.modelsDirectory)
        }
      }
      AdditionalModelFoldersSection()
      drawThingsSection
      HuggingFaceTokenSection()
    }
    .settingsForm()
    .sheet(isPresented: $importingDrawThings) { DrawThingsImportSheet() }
    .fileImporter(isPresented: $choosing, allowedContentTypes: [.folder]) { result in
      if case .success(let url) = result {
        FolderBookmarks.remember(url)
        directory = url.path
      }
    }
    .fileDialogDefaultDirectory(URL(fileURLWithPath: directory))
    .onAppear {
      directory = model.modelsDirectory
      // The window focuses the first field, which selects the whole path; start unfocused.
      Task { directoryFocused = false }
    }
  }
}

/// Settings ▸ Models: more folders models and LoRAs are read from. A file found in several
/// folders comes from the first (the models directory first, then this list in order).
private struct AdditionalModelFoldersSection: View {
  @Environment(CreateModel.self) private var model
  @State private var adding = false

  var body: some View {
    Section {
      ForEach(model.additionalModelsDirectories, id: \.self) { path in
        row(path)
      }
      Button("Add Folder…") { adding = true }
        .fileImporter(isPresented: $adding, allowedContentTypes: [.folder]) { result in
          guard case .success(let url) = result else { return }
          let path = url.path
          guard path != model.modelsDirectory, !model.additionalModelsDirectories.contains(path)
          else { return }
          FolderBookmarks.remember(url)
          model.setAdditionalModelsDirectories(model.additionalModelsDirectories + [path])
        }
    } header: {
      Text("Additional Model Folders")
    } footer: {
      Text(
        "Models and LoRAs in these folders can be picked in Create too. When a file is in more than one folder, the copy on an internal drive is used. New downloads go to the models folder. A folder on a disconnected drive is skipped until it's back."
      )
    }
  }

  private func row(_ path: String) -> some View {
    let available = model.availableModelsDirectories.contains(path)
    return HStack {
      Image(systemName: "folder")
        .foregroundStyle(.secondary)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 2) {
        Text(displayName(path))
          .lineLimit(1)
          .truncationMode(.middle)
          .help(path)
        if !available {
          Label("Not available", systemImage: "exclamationmark.triangle")
            .font(.caption)
            .foregroundStyle(.orange)
            .help("This folder can't be reached now. Its models are skipped until it's back.")
        }
      }
      Spacer()
      Button {
        FolderBookmarks.forget(path)
        model.setAdditionalModelsDirectories(model.additionalModelsDirectories.filter { $0 != path })
      } label: {
        Image(systemName: "minus.circle")
      }
      .buttonStyle(.borderless)
      .help("Stop reading models from this folder. Its files stay where they are.")
      .accessibilityLabel("Remove \(displayName(path))")
    }
  }

  private func displayName(_ path: String) -> String {
    #if os(iOS)
      FolderSetting.location(of: path)
    #else
      (path as NSString).abbreviatingWithTildeInPath
    #endif
  }
}

#if os(iOS)
  /// A folder setting on iPad, where a typed path means nothing outside the app's own folders:
  /// where it is, as Files shows it, Choose… for any folder Files can reach, and Use Default for
  /// the folder in Atelier's Documents. Both buttons are always there; Use Default is disabled
  /// while the default is in use.
  struct FolderSetting: View {
    let title: String
    let path: String
    let defaultPath: String
    let choose: (URL) -> Void
    let useDefault: () -> Void
    @State private var choosing = false

    private var isDefault: Bool { path == defaultPath }

    var body: some View {
      // One Form row: the location, then the buttons under it.
      VStack(alignment: .leading, spacing: 10) {
        LabeledContent(title) {
          VStack(alignment: .trailing, spacing: 2) {
            Text(Self.location(of: path) + (isDefault ? " (Default)" : ""))
              .lineLimit(2)
              .truncationMode(.middle)
              .multilineTextAlignment(.trailing)
            // The default is made when it's first used; a picked folder can go missing.
            if !isDefault, !FolderBookmarks.isReachable(path) {
              Label("Not available. Choose it again.", systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.orange)
            }
          }
        }
        ButtonRow {
          Button("Choose…") { choosing = true }
          Button("Use Default", action: useDefault)
            .disabled(isDefault)
        }
      }
      .fileImporter(isPresented: $choosing, allowedContentTypes: [.folder]) { result in
        if case .success(let url) = result { choose(url) }
      }
    }

    /// The folder as Files names it: "On My iPad ▸ Atelier ▸ …" inside the app's Documents, else
    /// the picked folder's last two names.
    static func location(of path: String) -> String {
      let documents = URL.documentsDirectory.standardizedFileURL.pathComponents
      let components = URL(fileURLWithPath: path).standardizedFileURL.pathComponents
      if components.starts(with: documents) {
        return (["On My iPad", "Atelier"] + components.dropFirst(documents.count)).joined(separator: " ▸ ")
      }
      let url = FolderBookmarks.open(path).url
      return url.pathComponents.suffix(2).map { FileManager.default.displayName(atPath: $0) }
        .joined(separator: " ▸ ")
    }
  }
#endif

/// The canvas image full size (Show Image Full Size, ⌘Y): at full detail when its step has layers
/// finer than the image (`HistoryStore.fullDetailImage`), read as the sheet opens, else the image.
private struct CanvasImageViewer: View {
  @Environment(CreateModel.self) private var model
  @State private var full: (tensorId: Int64, image: CGImage)?

  var body: some View {
    let tensorId = model.canvasShowsImage ? model.imageItem?.tensorId : nil
    let detailed = full.flatMap { $0.tensorId == tensorId ? $0.image : nil }
    ImageViewer(
      image: detailed ?? model.image, imageID: "\(tensorId ?? 0) \(detailed != nil)",
      accessibilityLabel: "Canvas image, full size", emptyTitle: "No Image")
      // A run that finishes while it's open shows its result here.
      .task(id: tensorId) {
        // Read even before the canvas's detail has loaded: it may not have yet.
        guard let tensorId,
              let image = await model.history.fullDetailImage(tensorId: tensorId)
        else { return }
        full = (tensorId, image)
      }
  }
}

/// Settings ▸ Images: what saved images carry, how videos are written, the output folder, and
/// notifications.
struct ImagesSettingsView: View {
  @AppStorage(AppSettings.embedsSettingsKey, store: RunDefaults.store) private var embedsSettings = true
  @AppStorage(AppSettings.exportsFullDetailKey, store: RunDefaults.store) private var exportsFullDetail = true
  @AppStorage(VideoCodec.key, store: RunDefaults.store) private var videoCodec = VideoCodec.h264
  @AppStorage(AppSettings.savesToOutputFolderKey, store: RunDefaults.store) private var savesToOutputFolder = false
  @AppStorage(AppSettings.outputFolderKey, store: RunDefaults.store) private var outputFolder = AppSettings.defaultOutputFolder
  @AppStorage(AppSettings.notifiesKey, store: RunDefaults.store) private var notifies = true
  #if os(macOS)
    @AppStorage(AppSettings.keepsAwakeKey, store: RunDefaults.store) private var keepsAwake = AppSettings.keepsAwakeDefault
  #endif
  @State private var choosingOutputFolder = false

  var body: some View {
    Form {
      Section {
        Toggle(isOn: $embedsSettings) {
          Text("Include Generation Settings in Saved Images")
          Text(
            "Exported, saved and dragged images carry their prompt, model, seed and settings, in the format Draw Things reads. Videos carry them too."
          )
        }
        Picker(selection: $exportsFullDetail) {
          Text("Full Detail").tag(true)
          Text("Image Size").tag(false)
        } label: {
          Text("Export Refined Images At")
          Text(
            "A region refined zoomed in keeps the detail it was made at. Full Detail exports, copies, drags and saves to the output folder at that detail, larger than the image; Image Size at the size the canvas and History show."
          )
        }
        Picker(selection: $videoCodec) {
          ForEach(VideoCodec.allCases) { Text($0.title).tag($0) }
        } label: {
          Text("Video Format")
          Text("Videos are saved as MP4. H.264 plays everywhere; HEVC makes smaller files.")
        }
      }
      Section {
        Toggle(isOn: $savesToOutputFolder) {
          Text("Save Generated Images to Output Folder")
          Text(
            "Each new image is also written to this folder as a PNG, and each video as an MP4, named like an export. A project can use its own folder, or turn saving on or off for itself, from the project menu."
          )
        }
        #if os(macOS)
          LabeledContent("Output folder") {
            HStack {
              TextField("Path", text: $outputFolder, prompt: Text(AppSettings.defaultOutputFolder))
                .labelsHidden()
                .settingsFieldWidth()
              Button("Choose…") { choosingOutputFolder = true }
            }
          }
        #else
          FolderSetting(
            title: "Output folder", path: outputFolder, defaultPath: AppSettings.defaultOutputFolder,
            choose: { url in
              FolderBookmarks.remember(url)
              if outputFolder != AppSettings.defaultOutputFolder { FolderBookmarks.forget(outputFolder) }
              outputFolder = url.path
            },
            useDefault: {
              FolderBookmarks.forget(outputFolder)
              // Unsaved rather than saved as the default's path, which can change on iPad.
              RunDefaults.store.removeObject(forKey: AppSettings.outputFolderKey)
            })
        #endif
      } header: {
        Text("Output Folder")
      }
      Section {
        Toggle(isOn: $notifies) {
          Text("Notify When Generations Finish")
          Text(
            "When an image or video finishes while Atelier is in the background, puts a count on the app's icon and posts a notification."
          )
        }
      } header: {
        Text("Notifications")
      }
      #if os(macOS)
        Section {
          Toggle(isOn: $keepsAwake) {
            Text("Keep Mac Awake While Generating")
            Text(
              "Stops your Mac from sleeping on its own while Atelier is making an image or video, running an upscale or export, or waiting on a paired server. The screen can still turn off."
            )
          }
        } header: {
          Text("Sleep")
        }
      #endif
    }
    #if os(macOS)
      // On the Form, not a Section, so adding Sections after the output folder's doesn't move it.
      .fileImporter(isPresented: $choosingOutputFolder, allowedContentTypes: [.folder]) { result in
        if case .success(let url) = result {
          FolderBookmarks.remember(url)
          outputFolder = url.path
        }
      }
    #endif
      .settingsForm()
  }
}

/// Settings ▸ Performance: Draw Things' Machine Settings.
struct PerformanceSettingsView: View {
  @AppStorage(PerformanceSetting.highResolutionPreviewKey, store: RunDefaults.store)
  private var highResolutionPreview = PerformanceSetting.highResolutionPreview

  #if os(macOS)
    private static let device = "this Mac"
  #else
    private static let device = "this iPad"
  #endif

  var body: some View {
    Form {
      Section {
        ForEach(PerformanceSetting.allCases) { PerformancePicker(setting: $0) }
        Toggle(isOn: $highResolutionPreview) {
          Text("Use High Resolution Preview When Possible")
          Text(
            "Decodes step previews with TAESD, on the Neural Engine when it can (typically 20–150 ms), so it rarely slows generation. Off shows the quicker low-resolution preview."
          )
        }
      } footer: {
        Text("Automatic picks what the engine chooses for \(Self.device). Changes apply from the next generation.")
          .foregroundStyle(.secondary)
      }
    }
    // Wider than the other tabs so the longest choice, Automatic (Yes, Prefer Quantized
    // Attention), isn't cut off.
    .settingsForm(width: 720)
  }
}

extension View {
  /// The grouped form, width and sizing every Settings tab shares.
  func settingsForm(width: CGFloat = 600) -> some View {
    #if os(macOS)
      formStyle(.grouped)
        .modifier(SettingsFormHeight(width: width))
    #else
      // A sheet on iPad: the form fills it.
      formStyle(.grouped)
    #endif
  }
}

#if os(macOS)
  /// Sizes a Settings tab to its content, up to `maxHeight`, past which the form scrolls. The
  /// Settings window takes its tab's height, so a tab sized to all of its content (as
  /// `fixedSize` did) could outgrow the screen. The form's own scroll view reports the content
  /// height; until it has, the tab keeps its content height as before.
  private struct SettingsFormHeight: ViewModifier {
    let width: CGFloat
    static let maxHeight: CGFloat = 700
    @State private var contentHeight: CGFloat?

    func body(content: Content) -> some View {
      content
        .onScrollGeometryChange(for: CGFloat.self) { $0.contentSize.height } action: { _, height in
          if height > 0 { contentHeight = height }
        }
        .frame(width: width)
        .frame(height: contentHeight.map { min($0, Self.maxHeight) })
        .fixedSize(horizontal: false, vertical: contentHeight == nil)
    }
  }
#endif

/// One Performance setting: Automatic (the engine's choice, named in the label) or an override.
private struct PerformancePicker: View {
  let setting: PerformanceSetting
  @AppStorage private var value: Int

  init(setting: PerformanceSetting) {
    self.setting = setting
    _value = AppStorage(wrappedValue: PerformanceSetting.automatic, setting.defaultsKey, store: RunDefaults.store)
  }

  var body: some View {
    Picker(selection: $value) {
      Text(setting.automaticLabel).tag(PerformanceSetting.automatic)
      Divider()
      ForEach(setting.options, id: \.value) { Text($0.label).tag($0.value) }
    } label: {
      Text(setting.title)
      Text(setting.detail)
    }
  }
}

/// Brush and Eraser's cursor on the canvas: the brush's footprint (`BrushOutline`) at the pointer.
/// The pointer's place is read here alone, so following it redraws only this.
private struct CanvasBrushCursor: View {
  let pointer: BrushPointer
  let shows: Bool
  /// The brush's size in frame pixels.
  let size: Double
  /// Points per frame pixel.
  let points: Double
  let erases: Bool

  var body: some View {
    BrushOutline(center: shows ? pointer.location : nil, frameBrushSize: size, pointsPerFramePixel: points, erases: erases)
  }
}
