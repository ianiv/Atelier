import SwiftUI

/// What a drag on Keep Unchanged Pixels…'s pictures does.
nonisolated enum KeepUnchangedTool: String, ScreenTool {
  case move, erase

  var id: Self { self }

  var title: String {
    switch self {
    case .move: "Move"
    case .erase: "Erase Changes"
    }
  }

  var systemImage: String {
    switch self {
    case .move: "hand.raised"
    case .erase: "eraser"
    }
  }

  #if os(macOS)
  static let help = "Move drags the picture. Erase Changes brings the original back where you paint over a changed area; hold Space to drag the picture meanwhile."
  #else
  static let help = "Move drags the picture. Erase Changes brings the original back where you paint over a changed area; two fingers drag the picture meanwhile."
  #endif
}

/// Where things are in a pane, and what a drag that starts there does: worked out from numbers
/// alone, apart from the view.
nonisolated enum KeepUnchangedGeometry {
  /// What a pane shows: the edit, the result, or both either side of the divider.
  enum Content: Sendable {
    case edit, result, split
  }

  enum DragRole: Sendable {
    case pan, erase, divider
  }

  static let handleSize: CGFloat = 28
  static let lineWidth: CGFloat = 2
  /// The square around the handle that takes hold of the divider: a finger's width.
  static let handleTarget: CGFloat = 44
  /// The strip along the line that does: narrow, so Erase Changes can paint close to it.
  static let lineTarget: CGFloat = 12

  /// `leading`, moved as little as keeps something `width` wide inside 0...`total`.
  static func inset(_ leading: CGFloat, width: CGFloat, in total: CGFloat) -> CGFloat {
    min(max(0, total - width), max(0, leading))
  }

  /// Whether `point` takes hold of the divider at `divider` (a fraction of the pane's width), by
  /// its handle, where it's drawn (inside the pane even with the divider at an edge), or its line.
  static func isOnDivider(_ point: CGPoint, divider: Double, size: CGSize) -> Bool {
    let x = size.width * divider
    let line = inset(x - lineWidth / 2, width: lineWidth, in: size.width) + lineWidth / 2
    let handle = inset(x - handleSize / 2, width: handleSize, in: size.width) + handleSize / 2
    if abs(point.x - line) <= lineTarget / 2 { return true }
    return abs(point.x - handle) <= handleTarget / 2 && abs(point.y - size.height / 2) <= handleTarget / 2
  }

  /// What a drag from `start` does: moves the divider from its handle or line whatever the tool,
  /// else erases on a pane with the result when `erases`, else pans.
  static func role(at start: CGPoint, content: Content, divider: Double, size: CGSize, erases: Bool) -> DragRole {
    if content == .split, isOnDivider(start, divider: divider, size: size) { return .divider }
    return erases && content != .edit ? .erase : .pan
  }

  /// The divider moved by `translation` points from where it was at `start`, kept in the pane.
  static func divider(from start: Double, translation: CGFloat, width: CGFloat) -> Double {
    guard width > 0 else { return start }
    return min(1, max(0, start + translation / width))
  }

  /// The brush's radius in image pixels: it's `points` across on the screen at any zoom, so zooming
  /// in makes it finer.
  static func brushRadius(points: Double, pointsPerPixel: Double) -> Double {
    max(points, 1) / 2 / max(pointsPerPixel, 1e-6)
  }

  /// Whether a stroke can reach the image at all.
  static func reaches(points: [CGPoint], radius: Double, width: Int, height: Int) -> Bool {
    let xs = points.map(\.x), ys = points.map(\.y)
    guard let left = xs.min(), let right = xs.max(), let top = ys.min(), let bottom = ys.max() else { return false }
    return right + radius > 0 && bottom + radius > 0 && left - radius < Double(width) && top - radius < Double(height)
  }
}

/// Keep Unchanged Pixels…'s pictures: how they're zoomed, the changes erased from the result, and
/// what's drawn of it. One for the sheet, so both panes of Side by Side move together and
/// switching to Slider keeps it all.
@MainActor
@Observable
final class KeepUnchangedModel {
  let canvas = CanvasState()
  var tool = KeepUnchangedTool.move
  /// Slider's divider, as a fraction of the pane's width: it stays where it is on screen while
  /// the picture moves under it.
  var divider = 0.5
  /// The erased changes, as `Snapback.Options.cleaned` keeps them.
  private(set) var strokes: [CanvasMask.Stroke]
  /// The strokes before each change to them, for Undo.
  private var earlier: [[CanvasMask.Stroke]] = []
  /// The last stroke didn't fit in what a step keeps.
  private(set) var isFull = false
  /// A drag or pinch is under way in a pane: the part in view is rendered once it ends.
  var isMoving = false
  /// The part of the image in view when zoomed in, on `EditViewport`'s grid.
  private(set) var window: EditPipeline.Window?
  /// The edit's own pixels there.
  private(set) var editPart: (window: EditPipeline.Window, image: CGImage)?
  private(set) var shown: Shown?

  /// The result as drawn, fitted and (zoomed in) the part in view, both of the same settings.
  struct Shown {
    var options: Snapback.Options
    var fitted: Snapback.Preview.Rendered
    var part: Snapback.Preview.RenderedWindow?
  }

  #if os(macOS)
  /// The open sheet's, for `--keep-unchanged-check`, which zooms and paints through it.
  weak static var current: KeepUnchangedModel?
  #endif

  init(strokes: [CanvasMask.Stroke] = []) {
    self.strokes = strokes
  }

  var canUndo: Bool { !earlier.isEmpty }

  /// Strokes the result on screen doesn't have yet, drawn as bands until it does.
  var unapplied: ArraySlice<CanvasMask.Stroke> {
    guard let shown, strokes.starts(with: shown.options.erased.strokes) else { return [] }
    return strokes.dropFirst(shown.options.erased.strokes.count)
  }

  /// Erases what a stroke through `points` covers, in an image of this size; nothing when it
  /// misses the image.
  func erase(_ points: [CGPoint], radius: Double, width: Int, height: Int) {
    guard KeepUnchangedGeometry.reaches(points: points, radius: radius, width: width, height: height) else { return }
    let cleaned = Snapback.Options.cleaned(CanvasMask(strokes: strokes + [.init(kind: .brush, points: points, radius: radius)])).strokes
    isFull = cleaned.count <= strokes.count
    guard !isFull else { return }
    earlier.append(strokes)
    strokes = cleaned
  }

  /// Takes back the last stroke, or a Clear.
  func undo() {
    guard let last = earlier.popLast() else { return }
    strokes = last
    isFull = false
  }

  func clear() {
    guard !strokes.isEmpty else { return }
    earlier.append(strokes)
    strokes = []
    isFull = false
  }

  /// The part in view, from the pane with the result; while a gesture goes on what's drawn is
  /// moved and scaled as it is.
  func settle(on window: EditPipeline.Window?) {
    guard !isMoving, self.window != window else { return }
    self.window = window
  }

  /// Draws the result of `options`, and of `window` the part in view. Both go up at once, so the
  /// picture doesn't soften between them while painting zoomed in. Nothing goes up once the task
  /// is cancelled, which a newer picture does; one that only moved keeps the fitted result.
  func render(_ options: Snapback.Options, window: EditPipeline.Window?, of preview: Snapback.Preview) async {
    var fitted = shown.flatMap { $0.options == options ? $0.fitted : nil }
    if fitted == nil { fitted = try? await preview.rendering(options) }
    guard let fitted, !Task.isCancelled else { return }
    if shown == nil { shown = Shown(options: options, fitted: fitted) }
    var part = shown.flatMap { $0.options == options ? $0.part : nil }
    if let window, preview.rendersWindows, part?.window != window {
      guard let made = try? await preview.renderingWindow(window, options: options, shift: fitted.shift), !Task.isCancelled else { return }
      part = made
    }
    shown = Shown(options: options, fitted: fitted, part: part)
  }

  /// Reads the edit's pixels in `window`.
  func readEdit(_ window: EditPipeline.Window?, of preview: Snapback.Preview) async {
    guard let window, preview.rendersWindows, editPart?.window != window,
          let image = try? await EditOriginal.window(preview.fullEdited, window), !Task.isCancelled
    else { return }
    editPart = (window, image)
  }
}

/// One of Keep Unchanged Pixels…'s pictures: the edit, the result, or (Slider) both either side of
/// a divider, zoomed and moved with the sheet's `CanvasState` as the Edit screen's panes are, by
/// the same gestures. Each is the fitted preview with, zoomed in, the part in view over it from
/// the full-size images.
///
/// A stroke under way is read only by the overlay (`HealDrag`, as Heal's is), so painting draws the
/// overlay again and neither the pane nor the result.
struct KeepUnchangedPane: View {
  typealias Geometry = KeepUnchangedGeometry

  @Environment(\.displayScale) private var displayScale
  let model: KeepUnchangedModel
  /// The images, once they're read.
  let preview: Snapback.Preview?
  let content: Geometry.Content
  /// What stands in for the result while there's none.
  let note: String?
  let showsChanges: Bool
  /// The brush's width on screen, in points.
  let brushSize: Double

  @State private var drag = HealDrag()
  /// What the drag under way does, decided where it began.
  @State private var role: Geometry.DragRole?
  /// The radius of the stroke under way, in image pixels: as wide as the brush was where it began,
  /// whatever the zoom or the size menu does before it ends. Nil with none.
  @State private var strokeRadius: Double?
  @State private var dividerStart = 0.5
  @State private var viewStart: (scale: Double, offset: CGSize)?
  @State private var isOverDivider = false
  @GestureState private var moving = false
  #if os(macOS)
  /// Space is held: a drag moves the picture whatever the tool, as on the Create canvas.
  @State private var spaceDown = false
  @FocusState private var focused: Bool
  #endif

  /// Whether a drag now erases (away from the divider).
  private var erases: Bool {
    #if os(macOS)
    model.tool == .erase && content != .edit && !spaceDown
    #else
    model.tool == .erase && content != .edit
    #endif
  }

  var body: some View {
    GeometryReader { geometry in
      let size = geometry.size
      let viewport = EditViewport(
        imageWidth: preview?.fullWidth ?? 0, imageHeight: preview?.fullHeight ?? 0, viewSize: size, displayScale: displayScale,
        scale: model.canvas.scale, offset: model.canvas.offset)
      ZStack(alignment: .topLeading) {
        Rectangle().fill(.quaternary)
        if content != .edit { result(viewport, size: size) }
        if content != .result { edit(viewport, size: size) }
        if content != .edit {
          KeepUnchangedOverlay(
            model: model, drag: drag, viewport: viewport, radius: strokeRadius ?? brushRadius(viewport), showsOutline: erases && !isOverDivider && preview != nil)
        }
        if content == .split { KeepUnchangedDivider(model: model, size: size) }
      }
      .frame(width: size.width, height: size.height, alignment: .topLeading)
      .clipShape(.rect(cornerRadius: 6))
      .contentShape(.rect)
      .gesture(
        // From the first point with the brush, so a click erases a spot. By the tool, not `erases`:
        // Space pressed during a stroke mustn't make another gesture of it.
        DragGesture(minimumDistance: model.tool == .erase && content != .edit ? 0 : 1)
          .onChanged { dragged($0, viewport: viewport, size: size) }
          .onEnded { _ in dragEnded(viewport) }
          .simultaneously(
            with: MagnifyGesture()
              .onChanged { pinched($0, size: size) }
              .onEnded { _ in
                drag.pinchEnded()
                if !drag.dragActive { viewStart = nil }
              })
          .updating($moving) { _, moving, _ in moving = true },
        isEnabled: preview != nil)
      .onScrollWheelZoom { factor, location in
        guard preview != nil, !model.isMoving else { return }
        model.canvas.zoom(to: model.canvas.effectiveScale * factor, around: CGPoint(x: location.x - size.width / 2, y: location.y - size.height / 2))
      }
      #if os(macOS)
      .focusable(model.tool == .erase && content != .edit)
      .focusEffectDisabled()
      .focused($focused)
      .onKeyPress(.space, phases: .all) { press in
        spaceDown = press.phase != .up
        return .handled
      }
      // A Space let go after focus moved elsewhere never arrives here.
      .onChange(of: focused) { if !focused { spaceDown = false } }
      .onChange(of: model.tool) { if model.tool == .erase, content != .edit { focused = true } }
      // Switching views with the brush makes a new pane, which Space must reach too.
      .onAppear { if model.tool == .erase, content != .edit { focused = true } }
      #endif
      .toolPointer(isOverDivider ? .columnResize : erases && preview != nil ? .hidden : .standard)
      .onContinuousHover { phase in
        switch phase {
        case .active(let location):
          drag.hover = location
          let over = content == .split && Geometry.isOnDivider(location, divider: model.divider, size: size)
          if over != isOverDivider { isOverDivider = over }
        case .ended:
          drag.hover = nil
          if isOverDivider { isOverDivider = false }
        }
      }
      .onTapGesture(count: 2) { location in
        // With the brush each click is a spot erased: a double-click is two, not a zoom. On the
        // divider it's meant for that, and a finger has no hover to say so.
        guard preview != nil, !erases, content != .split || !Geometry.isOnDivider(location, divider: model.divider, size: size) else { return }
        if model.canvas.scale == nil { model.canvas.zoom(to: 1) } else { model.canvas.zoomToFit() }
      }
      .onChange(of: viewport.fitScale, initial: true) { if preview != nil, content != .edit { model.canvas.fitScale = viewport.fitScale } }
      .onChange(of: viewport.fillScale, initial: true) { if preview != nil, content != .edit { model.canvas.fillScale = viewport.fillScale } }
      .onChange(of: viewport.window, initial: true) { _, window in if content != .edit { model.settle(on: window) } }
      .onChange(of: model.isMoving) { _, moving in if !moving, content != .edit { model.settle(on: viewport.window) } }
      .onChange(of: moving) { _, moving in
        model.isMoving = moving
        // Ended or cancelled (no `onEnded` for a cancelled gesture): nothing stays set. On the next
        // turn, so a gesture that did end keeps its stroke in `onEnded` first.
        if !moving {
          Task { @MainActor in
            guard !model.isMoving else { return }
            letGo()
          }
        }
      }
      .onDisappear {
        if moving { model.isMoving = false }
        letGo()
      }
    }
  }

  // MARK: Pictures

  /// The result, with the changed areas marked when asked; its note, in the half it will show in,
  /// until there is one.
  private func result(_ viewport: EditViewport, size: CGSize) -> some View {
    ZStack(alignment: .topLeading) {
      if let shown = model.shown {
        picture(showsChanges ? shown.fitted.marked : shown.fitted.image, in: viewport.imageFrame, viewport)
        if viewport.isZoomedIn, let part = shown.part {
          picture(showsChanges ? part.marked : part.image, in: viewport.viewRect(part.rect), viewport)
        }
      } else {
        let width = content == .split ? size.width * (1 - model.divider) : size.width
        Text(note ?? "").font(.caption).foregroundStyle(.secondary)
          .multilineTextAlignment(.center).padding(8)
          .frame(width: width, height: size.height)
          .offset(x: size.width - width)
      }
    }
    .frame(width: size.width, height: size.height, alignment: .topLeading)
    .accessibilityElement()
    .accessibilityLabel("Result")
    .accessibilityAddTraits(.isImage)
  }

  /// The edit, only left of the divider in Slider.
  private func edit(_ viewport: EditViewport, size: CGSize) -> some View {
    ZStack(alignment: .topLeading) {
      if let preview {
        picture(preview.editedImage, in: viewport.imageFrame, viewport)
        if viewport.isZoomedIn, let part = model.editPart {
          picture(part.image, in: viewport.frame(of: part.window), viewport)
        }
      } else if content == .edit {
        Text(note ?? "").font(.caption).foregroundStyle(.secondary)
          .multilineTextAlignment(.center).padding(8)
          .frame(width: size.width, height: size.height)
      }
    }
    .frame(width: size.width, height: size.height, alignment: .topLeading)
    .mask(alignment: .leading) { Rectangle().frame(width: content == .split ? size.width * model.divider : size.width) }
    .accessibilityElement()
    .accessibilityLabel("Edit")
    .accessibilityAddTraits(.isImage)
  }

  private func picture(_ image: CGImage, in rect: CGRect, _ viewport: EditViewport) -> some View {
    Image(decorative: image, scale: 1)
      .resizable()
      .interpolation(viewport.pointsPerPixel > 2 ? .none : .high)
      .frame(width: rect.width, height: rect.height)
      .offset(x: rect.minX, y: rect.minY)
  }

  // MARK: Gestures

  private func dragged(_ value: DragGesture.Value, viewport: EditViewport, size: CGSize) {
    // A pinch's drag (two fingers on iPad) pans with the zoom, never the brush or the divider.
    guard drag.dragChanged(translation: value.translation) else { return applyPinch() }
    #if os(macOS)
    if model.tool == .erase, content != .edit { focused = true }
    #endif
    let began = role == nil
    let role = role ?? Geometry.role(at: value.startLocation, content: content, divider: model.divider, size: size, erases: erases)
    self.role = role
    switch role {
    case .divider:
      if began { dividerStart = model.divider }
      model.divider = Geometry.divider(from: dividerStart, translation: value.translation.width, width: size.width)
    case .erase:
      let radius = strokeRadius ?? brushRadius(viewport)
      if began {
        strokeRadius = radius
        drag.begin(.paint)
      }
      drag.move(to: viewport.imagePoint(value.location), spacing: radius / 8)
    case .pan:
      let start = viewStart ?? (model.canvas.effectiveScale, model.canvas.offset)
      viewStart = start
      model.canvas.scale = start.scale
      model.canvas.offset = CGSize(width: start.offset.width + value.translation.width, height: start.offset.height + value.translation.height)
    }
    // A finger has no hover to follow.
    if drag.hover != nil { drag.hover = value.location }
  }

  private func dragEnded(_ viewport: EditViewport) {
    if let done = drag.dragEnded() {
      model.erase(
        done.points, radius: strokeRadius ?? brushRadius(viewport), width: viewport.imageWidth, height: viewport.imageHeight)
    }
    role = nil
    strokeRadius = nil
    // A pinch still going keeps the view it started from.
    if !drag.pinchActive { viewStart = nil }
  }

  private func pinched(_ value: MagnifyGesture.Value, size: CGSize) {
    // From the view as a pan left it, not as it was before.
    if !drag.pinched { viewStart = (model.canvas.effectiveScale, model.canvas.offset) }
    drag.pinchChanged()
    drag.pinchZoom = (value.magnification, CGPoint(x: value.startLocation.x - size.width / 2, y: value.startLocation.y - size.height / 2))
    applyPinch()
  }

  /// The view zoomed about where the pinch began, and moved as far as the fingers' centre has.
  private func applyPinch() {
    let canvas = model.canvas
    let start = viewStart ?? (canvas.effectiveScale, canvas.offset)
    viewStart = start
    canvas.offset = start.offset
    canvas.scale = start.scale
    if let zoom = drag.pinchZoom { canvas.zoom(to: start.scale * zoom.magnification, around: zoom.anchor) }
    canvas.offset = CGSize(width: canvas.offset.width + drag.pinchPan.width, height: canvas.offset.height + drag.pinchPan.height)
  }

  /// The brush's radius now, in image pixels.
  private func brushRadius(_ viewport: EditViewport) -> Double {
    Geometry.brushRadius(points: brushSize, pointsPerPixel: viewport.pointsPerPixel)
  }

  private func letGo() {
    drag.reset()
    role = nil
    strokeRadius = nil
    viewStart = nil
  }
}

/// The brush over a pane: the strokes the result doesn't have yet and the one under way, as light
/// bands, and the brush's outline at the pointer. It takes no hits.
private struct KeepUnchangedOverlay: View {
  let model: KeepUnchangedModel
  let drag: HealDrag
  let viewport: EditViewport
  /// The brush's radius, in image pixels.
  let radius: Double
  let showsOutline: Bool

  var body: some View {
    let painting = drag.points
    ZStack(alignment: .topLeading) {
      ForEach(Array(model.unapplied.enumerated()), id: \.offset) { _, stroke in
        band(stroke.points, width: stroke.radius * 2 * viewport.pointsPerPixel)
      }
      band(painting, width: radius * 2 * viewport.pointsPerPixel)
      BrushOutline(
        center: painting.last.map(viewport.viewPoint) ?? (showsOutline ? drag.hover : nil),
        radius: radius, pointsPerPixel: viewport.pointsPerPixel, erases: true)
    }
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }

  private func band(_ points: [CGPoint], width: Double) -> some View {
    Path { path in
      guard let first = points.first.map(viewport.viewPoint) else { return }
      path.move(to: first)
      // A dot: a round cap on a line of almost no length.
      if points.count == 1 { path.addLine(to: CGPoint(x: first.x + 0.01, y: first.y)) }
      for point in points.dropFirst() { path.addLine(to: viewport.viewPoint(point)) }
    }
    .stroke(.white.opacity(0.45), style: StrokeStyle(lineWidth: max(width, 1), lineCap: .round, lineJoin: .round))
  }
}

/// Slider's divider: a line and its handle, light with a dark edge so they show on any picture. The
/// pane's drag moves it (`KeepUnchangedGeometry.role`); for accessibility it's adjusted.
private struct KeepUnchangedDivider: View {
  typealias Geometry = KeepUnchangedGeometry

  let model: KeepUnchangedModel
  let size: CGSize

  var body: some View {
    let x = size.width * model.divider
    ZStack(alignment: .topLeading) {
      Rectangle().fill(.white).frame(width: Geometry.lineWidth, height: size.height)
        .shadow(color: .black.opacity(0.6), radius: 1)
        .offset(x: Geometry.inset(x - Geometry.lineWidth / 2, width: Geometry.lineWidth, in: size.width))
        .accessibilityHidden(true)
      Circle().fill(.white)
        .shadow(color: .black.opacity(0.5), radius: 2)
        .overlay {
          Image(systemName: "chevron.left.chevron.right")
            .font(.system(size: 11, weight: .bold)).foregroundStyle(.black.opacity(0.7))
        }
        .frame(width: Geometry.handleSize, height: Geometry.handleSize)
        .frame(width: Geometry.handleSize, height: size.height)
        .accessibilityElement()
        .accessibilityLabel("Comparison position")
        .accessibilityValue("\(Int((model.divider * 100).rounded())) percent")
        .accessibilityAdjustableAction { direction in
          switch direction {
          case .increment: model.divider = min(1, model.divider + 0.05)
          case .decrement: model.divider = max(0, model.divider - 0.05)
          @unknown default: break
          }
        }
        .offset(x: Geometry.inset(x - Geometry.handleSize / 2, width: Geometry.handleSize, in: size.width))
    }
  }
}

/// The row under the pictures: the tool, the brush, Undo and Clear, and the zoom. Always there,
/// each disabled when it can't act.
struct KeepUnchangedControls: View {
  @Bindable var model: KeepUnchangedModel
  @Binding var brushSize: Double
  /// The images are read, so there's something to zoom and erase.
  let isReady: Bool

  private static let zoomHelp = "Zoom level. Pinch or use ⌘+ and ⌘− to zoom. With Move, drag to move the picture, and double-click for actual size or to fit."

  var body: some View {
    FlowLayout(spacing: 12, lineSpacing: 6) {
      ToolPicker("Tool", selection: $model.tool, help: KeepUnchangedTool.help)
        .disabled(!isReady)
      BrushSizeMenu(
        "Brush Size", size: $brushSize, help: "The brush's width on screen, the same at any zoom: zoom in to erase more finely")
        .disabled(!isReady || model.tool != .erase)
      Button("Undo") { model.undo() }
        .disabled(!isReady || !model.canUndo)
        .help("Take back the last erased change, or Clear (⌘Z)")
      Button("Clear") { model.clear() }
        .disabled(!isReady || model.strokes.isEmpty)
        .help("Bring back every change you erased")
      EditZoomControls(canvas: model.canvas, levelHelp: Self.zoomHelp)
        .disabled(!isReady)
        .flowTrailing()
    }
    .background {
      // The shortcuts, always taken here: a disabled Undo or a menu's zoom would let them through
      // to the Create canvas behind the sheet.
      Group {
        Button("Undo") { model.undo() }.keyboardShortcut("z", modifiers: .command)
        ZoomMenuItems(canvas: model.canvas)
      }
      .focusable(false)
      .opacity(0)
      .allowsHitTesting(false)
      .accessibilityHidden(true)
    }
  }
}
