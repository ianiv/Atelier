import CoreGraphics
import SwiftUI

/// What a drag on the canvas does. On iPad the Pencil always paints (or erases, with Eraser) and
/// fingers always move and zoom, as in Draw Things; on the Mac a drag paints with Brush or Eraser
/// and Space-drag moves. Select picks what to mask by clicking and dragging a box
/// (`AutoMaskSession`).
/// `nonisolated`: the default MainActor isolation would otherwise block its Hashable/CaseIterable
/// conformances to `ScreenTool`.
nonisolated enum CanvasTool: String, ScreenTool {
  /// Brush and Eraser work on the layer the Mask | Color switch picks (`CanvasLayer`).
  case move, brush, eraser, select

  var id: Self { self }

  var title: String {
    switch self {
    case .move: "Move"
    case .brush: "Brush"
    case .eraser: "Eraser"
    case .select: "Select"
    }
  }

  var systemImage: String {
    switch self {
    case .move: "hand.raised"
    case .brush: "paintbrush.pointed"
    case .eraser: "eraser"
    case .select: "wand.and.sparkles"
    }
  }

  /// Brush or Eraser: the tools that draw on a layer.
  var drawsOnLayer: Bool { self == .brush || self == .eraser }
}

/// What Brush and Eraser draw on: the mask (the area a run regenerates) or the colours painted on
/// the image (`CanvasPaint`). Picked with the Mask | Color switch, and remembered.
enum CanvasLayer: String, CaseIterable, Identifiable {
  case mask, color

  var id: Self { self }

  var title: String {
    switch self {
    case .mask: "Mask"
    case .color: "Color"
    }
  }
}

// MARK: - Refining from the Create screen

/// Everything that changes the canvas mask, the frame's region and Merge into Image, for the
/// canvas's own tools and for callers without the view (agents, scripted checks). Each mask
/// change is one undo step on the window's undo manager, as a brush stroke is.
extension CreateModel {
  /// The undo action name for mask changes an agent makes.
  static let agentMaskActionName = "Agent Mask"

  /// The mask tools apply: an image (not a clip or a run's preview) is on the canvas as the input
  /// of an Edit run, for an image model, with no layout editor over it. Strength needn't be below
  /// 100%: painting is what makes Edit mean something then (`canEdit`).
  var canPaintMask: Bool {
    canEditMask && runTargetTakesMasks
  }

  /// A mask on the canvas can be changed without painting more (Invert, Clear), whatever the run
  /// target takes: a mask an older server can't use can still be cleared.
  var canEditMask: Bool {
    canvasShowsImage && canvasImageIsCurrent && canvasMode == .edit && videoModel == nil && layout == nil
  }

  /// Whether the next Edit run from the screen would send a mask, wherever it runs: something
  /// painted inside the frame where the canvas isn't empty (`CanvasMask.frameMask`). Rasterized
  /// once per mask and placement.
  var screenFrameHasPaint: Bool {
    guard let input = screenFramePaintInput else { return false }
    if let cached = frameMaskCache, cached.key == input.key { return cached.hasPaint }
    let hasPaint = input.hasPaint()
    frameMaskCache = (input.key, hasPaint)
    return hasPaint
  }

  /// What `screenFrameHasPaint` reads, under the key it caches its answer by; nil when nothing
  /// painted can be in the frame.
  var screenFramePaintInput: FramePaintInput? {
    guard effectiveCanvasMode == .edit, videoModel == nil, let mask = activeMask, mask.mayHavePaint,
          let image, let placement = canvasPlacement
    else { return nil }
    return FramePaintInput(
      key: "\(mask.hashValue) \(ObjectIdentifier(image)) \(placement.imageRect) \(placement.frameSize)", mask: mask,
      image: image, placement: placement, detail: canvasDetail)
  }

  /// A mask, and the canvas frame it's read against, for `screenFrameHasPaint`.
  nonisolated struct FramePaintInput: @unchecked Sendable {
    var key: String
    var mask: CanvasMask
    var image: CGImage
    var placement: CanvasPlacement
    var detail: [Project.DetailLayer]

    /// Whether anything painted is inside the frame where the canvas isn't empty
    /// (`CanvasMask.frameMask`).
    func hasPaint() -> Bool {
      let rendered = CanvasState.render(image, placement: placement, detail: detail)
      return mask.frameMask(placement, canvas: rendered) != nil
    }
  }

  /// Where runs go can inpaint with a mask: this device, or a server new enough to list it
  /// (`RemoteProtocol.maskFeature`). An older one would regenerate the whole frame, so jobs with a
  /// mask are refused there (`RemoteBackend.submit`).
  var runTargetTakesMasks: Bool {
    runTarget == .local || serverCatalog?.features.contains(RemoteProtocol.maskFeature) == true
  }

  /// The output size: the frame on the canvas.
  var frameSize: CGSize? {
    guard let settings, settings.width > 0, settings.height > 0 else { return nil }
    return CGSize(width: settings.width, height: settings.height)
  }

  /// Where the canvas image lies in the frame now.
  var canvasPlacement: CanvasPlacement? {
    guard canvasShowsImage, let image, let frameSize else { return nil }
    return CanvasPlacement(
      sourceSize: CGSize(width: image.width, height: image.height), frameSize: frameSize, scale: canvas.scale,
      offset: canvas.offset)
  }

  /// Whether Merge into Image would do anything for the next run: Edit on an image model with the
  /// frame showing part of the image, reaching past it, or with a mask painted.
  var canMergeIntoImage: Bool {
    guard effectiveCanvasMode == .edit, videoModel == nil, let canvasPlacement else { return false }
    // As `setRefineInputs` decides for the request Generate would queue. The placement alone
    // settles it while panning or zooming, without rasterizing the mask for each new frame.
    if RefineMerge.applies(placement: canvasPlacement, scale: canvas.scale, offset: canvas.offset, hasMask: false) {
      return true
    }
    return runTargetTakesMasks && screenFrameHasPaint
  }

  // MARK: Mask

  /// Adds strokes or shapes (in the canvas image's pixels, from its top left), each painting or
  /// erasing as it says. False when there's no image to paint on.
  @discardableResult
  func addMaskStrokes(_ strokes: [CanvasMask.Stroke], actionName: String = "Brush Stroke", undoManager: UndoManager?) -> Bool {
    // Inverting an existing mask paints nothing new, so it's allowed where painting isn't.
    let invertsOnly = canvasMask != nil && strokes.allSatisfy { $0.kind == .invert }
    guard invertsOnly ? canEditMask : canPaintMask, !strokes.isEmpty else { return false }
    var mask = canvasMask ?? CanvasMask()
    mask.strokes += strokes
    setMask(mask, actionName: actionName, undoManager: undoManager)
    return true
  }

  /// Adds (or with `erases`, subtracts) a mask image the size of the canvas image: painted where
  /// it's light.
  @discardableResult
  func addMaskImage(_ image: CGImage, erases: Bool = false, actionName: String = "Add Mask Image", undoManager: UndoManager?)
    -> Bool
  {
    guard let stroke = CanvasMask.Stroke.bitmap(image, erases: erases) else { return false }
    return addMaskStrokes([stroke], actionName: actionName, undoManager: undoManager)
  }

  /// Flips what's painted, over the whole image.
  @discardableResult
  func invertMask(actionName: String = "Invert Mask", undoManager: UndoManager?) -> Bool {
    addMaskStrokes([.invert], actionName: actionName, undoManager: undoManager)
  }

  func clearMask(actionName: String = "Clear Mask", undoManager: UndoManager?) {
    guard canvasMask != nil, canEditMask else { return }
    setMask(nil, actionName: actionName, undoManager: undoManager)
  }

  /// Replaces the mask as one undo step. It belongs to the image on the canvas: once another
  /// image is there the step leaves the history (`retireCanvasUndo`), and it never changes
  /// another image's mask. Changing a hidden mask shows it (`layersHidden`), in the same step.
  func setMask(_ mask: CanvasMask?, actionName: String, undoManager: UndoManager?, hidden: Bool = false) {
    let previous = canvasMask, previousHidden = layersHidden
    canvasMask = mask
    layersHidden = hidden
    guard let undoManager, let image = canvasUndoImage else { return }
    registerCanvasUndo(on: image, undoManager: undoManager, actionName: actionName) { [weak self] in
      self?.setMask(previous, actionName: actionName, undoManager: undoManager, hidden: previousHidden)
    }
  }

  /// Show/Hide Mask and Paint: there's a mask or paint to show or hide.
  var canToggleLayers: Bool {
    canvasShowsImage && canvasImageIsCurrent && (canvasMask != nil || canvasPaint != nil)
  }

  /// Hides or shows the mask and the paint together, as one undo step: hidden, they're kept but
  /// not drawn, and runs go as if there were neither (`activeMask`, `activePaint`).
  func setLayersHidden(_ hidden: Bool, undoManager: UndoManager?) {
    guard canToggleLayers, hidden != layersHidden else { return }
    layersHidden = hidden
    guard let undoManager, let image = canvasUndoImage else { return }
    registerCanvasUndo(on: image, undoManager: undoManager, actionName: hidden ? "Hide Mask and Paint" : "Show Mask and Paint") {
      [weak self] in self?.setLayersHidden(!hidden, undoManager: undoManager)
    }
  }

  /// Mask Colored Areas: there are colours to mask, and a mask can be painted.
  var canMaskColoredAreas: Bool {
    canPaintMask && canvasPaint?.mayHaveColor == true
  }

  /// Mask Colored Areas: adds wherever the paint shows (`CanvasPaint.maskStroke`) to the mask, as
  /// one undo step, showing a hidden mask.
  @discardableResult
  func maskColoredAreas(undoManager: UndoManager?) -> Bool {
    guard canMaskColoredAreas, let image, let paint = canvasPaint,
          let stroke = paint.maskStroke(width: image.width, height: image.height)
    else { return false }
    return addMaskStrokes([stroke], actionName: "Mask Colored Areas", undoManager: undoManager)
  }

  // MARK: Paint

  /// The undo action name for paint changes an agent makes.
  static let agentPaintActionName = "Agent Paint"

  /// Colours can be painted on the canvas image: wherever the mask can change. Unlike a mask,
  /// paint needs nothing of the run target: it goes in as part of the image.
  var canPaintColor: Bool {
    canEditMask
  }

  /// Fill Mask with Color: there's a mask to fill.
  var canFillMask: Bool {
    canPaintColor && canvasMask?.mayHavePaint == true
  }

  /// Why paint on the canvas would come to nothing in the next run, for the status bar: at
  /// Strength 100% with no mask the whole frame is generated afresh.
  var paintProblem: String? {
    guard canvasShowsImage, canvasPaint?.mayHaveColor == true, videoModel == nil, canvasMode == .edit,
          (settings?.strength ?? 1) >= 1, activeMask?.mayHavePaint != true, !layersHidden
    else { return nil }
    return "At Strength 100% the painted colors will be replaced: lower Strength, or mask what to regenerate."
  }

  /// Adds paint strokes (in the canvas image's pixels, from its top left) as one undo step. The
  /// colours used go to the front of the recent ones. False when there's nothing to paint on.
  @discardableResult
  func addPaintStrokes(_ strokes: [CanvasPaint.Stroke], actionName: String = "Paint", undoManager: UndoManager?) -> Bool {
    guard canPaintColor, !strokes.isEmpty else { return false }
    var paint = canvasPaint ?? CanvasPaint()
    paint.strokes += strokes
    setPaint(paint, actionName: actionName, undoManager: undoManager)
    for color in strokes.compactMap(\.color).reversed() { noteRecentPaintColor(color) }
    return true
  }

  /// Puts `color` first among the recent colours (at most eight); one already there (the same at
  /// 8 bits, `CanvasPaint.Color.matches`) moves to the front instead of coming in twice.
  func noteRecentPaintColor(_ color: CanvasPaint.Color) {
    var recent = recentPaintColors.filter { !$0.matches(color) }
    recent.insert(color, at: 0)
    recentPaintColors = Array(recent.prefix(8))
  }

  /// Clear Paint: there's paint on the canvas image, whatever the model or editor (a video model
  /// still takes the paint into its first frame), as Clear Mask works on any mask there is.
  var canClearPaint: Bool {
    canvasShowsImage && canvasImageIsCurrent && canvasPaint != nil
  }

  func clearPaint(actionName: String = "Clear Paint", undoManager: UndoManager?) {
    guard canClearPaint else { return }
    setPaint(nil, actionName: actionName, undoManager: undoManager)
  }

  /// Fill Mask with Color: what the mask covers, filled with `color` (the paint colour by default),
  /// as one undo step. The mask stays as it is.
  @discardableResult
  func fillMask(with color: CanvasPaint.Color? = nil, actionName: String = "Fill Mask", undoManager: UndoManager?) -> Bool {
    guard canFillMask, let mask = canvasMask, let image,
          let flat = mask.flattenedStroke(width: image.width, height: image.height),
          let fill = CanvasPaint.Stroke.fill(flat, color: color ?? paintColor)
    else { return false }
    return addPaintStrokes([fill], actionName: actionName, undoManager: undoManager)
  }

  /// Select's Fill: the preview filled with the paint colour and the points cleared, as one undo
  /// step, “Fill Selection”, which puts both back (as Add does for the mask,
  /// `commitAutoMaskPreview`). False while the selection is being worked out, as for Add.
  @discardableResult
  func fillAutoMaskPreview(undoManager: UndoManager?) -> Bool {
    guard canPaintColor, !autoMask.isBusy, let preview = autoMask.preview, let image, image === preview.image, let stroke = preview.stroke,
          let fill = CanvasPaint.Stroke.fill(stroke, color: paintColor)
    else { return false }
    undoManager?.beginUndoGrouping()
    defer { undoManager?.endUndoGrouping() }
    guard addPaintStrokes([fill], actionName: "Fill Selection", undoManager: undoManager) else { return false }
    autoMask.change(to: AutoMaskPrompt(), actionName: "Fill Selection", model: self, undoManager: undoManager)
    return true
  }

  /// Replaces the paint layer as one undo step, on the canvas image's own undo target as a mask
  /// change is (`setMask`): it never reaches another image.
  /// Changing hidden paint shows it and the mask (`layersHidden`), in the same step.
  func setPaint(_ paint: CanvasPaint?, actionName: String, undoManager: UndoManager?, hidden: Bool = false) {
    let previous = canvasPaint, previousHidden = layersHidden
    canvasPaint = paint?.strokes.isEmpty == true ? nil : paint
    layersHidden = hidden
    // A sketch keeps every change (`sketchPaintDidChange`).
    sketchPaintDidChange()
    guard let undoManager, let image = canvasUndoImage else { return }
    registerCanvasUndo(on: image, undoManager: undoManager, actionName: actionName) { [weak self] in
      self?.setPaint(previous, actionName: actionName, undoManager: undoManager, hidden: previousHidden)
    }
  }

  /// New Sketch: an opaque white image the size of the frame on the canvas, brought in as any
  /// image is (an Imported entry, Edit mode), with Brush on the Color layer picked to draw on it.
  func newSketch() {
    let size = frameSize ?? CGSize(width: 1024, height: 1024)
    guard let blank = Self.blankImage(width: Int(size.width), height: Int(size.height)) else { return }
    setCanvasImage(blank, sketch: true)
    canvasTool = .brush
    canvasLayer = .color
  }

  /// An opaque white image.
  nonisolated static func blankImage(width: Int, height: Int) -> CGImage? {
    guard width > 0, height > 0,
          let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return context.makeImage()
  }

  // MARK: Undo on the canvas image

  /// Registers `undo` as a step named `actionName` on `image`'s own undo target, so it runs only
  /// while that same image (by identity) is on the canvas, and leaves the history once another
  /// image takes its place. `undo` registers its own redo, as `registerUndo` handlers do.
  func registerCanvasUndo(on image: CGImage, undoManager: UndoManager, actionName: String, _ undo: @escaping @MainActor () -> Void) {
    let target = canvasUndoTarget(for: image, undoManager: undoManager)
    undoManager.registerUndo(withTarget: target) { [weak self] target in
      MainActor.assumeIsolated {
        // The same image, or the one beneath a run's preview: never another.
        guard let self, self.canvasUndoImage === target.image else { return }
        undo()
      }
    }
    undoManager.setActionName(actionName)
  }

  private func canvasUndoTarget(for image: CGImage, undoManager: UndoManager) -> CanvasUndoTarget {
    let target = canvasUndoTargets.first { $0.image === image } ?? {
      let target = CanvasUndoTarget(image: image)
      canvasUndoTargets.append(target)
      return target
    }()
    target.undoManagers.add(undoManager)
    return target
  }

  /// Takes the mask and Select steps made so far out of the undo history, as the canvas moves to
  /// another image (`imageStep` changing): undoing them would change nothing, and they mustn't
  /// reach the new image. Switching images isn't itself undoable, so neither are steps made
  /// before it; setting changes and the rest stay.
  func retireCanvasUndo() {
    for target in canvasUndoTargets {
      for undoManager in target.undoManagers.allObjects { undoManager.removeAllActions(withTarget: target) }
    }
    canvasUndoTargets = []
  }

  // MARK: Frame

  /// Zooms and moves the canvas so the frame shows `region` of the canvas image (its pixels, from
  /// the top left), fitted and centered. Returns the region the frame actually shows, which is
  /// larger or smaller when the zoom needed is beyond the canvas's range (`CanvasState.range`),
  /// and differs in shape when the frame's does; nil without an image.
  @discardableResult
  func showRegion(_ region: CGRect) -> CGRect? {
    guard canvasShowsImage, let image, let frameSize, region.width > 0, region.height > 0 else { return nil }
    let sourceSize = CGSize(width: image.width, height: image.height)
    let placement = FrameSelection.placement(showing: region, sourceSize: sourceSize, frameSize: frameSize)
    canvas.scale = placement.scale
    canvas.offset = placement.offset
    return canvasPlacement?.cropRect
  }

  // MARK: Placing an image

  /// Puts an image on the canvas as the input of the next Edit run, with no mask.
  func placeOnCanvas(_ image: CGImage) {
    setCanvasImage(image)
  }

  // MARK: Looking at the mask

  /// The canvas image with the mask tinted red, the frame outlined and what's outside the image
  /// hatched (`CanvasMask.overlay`).
  func canvasMaskOverlay(maxSide: Int = 2048) -> CGImage? {
    guard canvasShowsImage, let image else { return nil }
    return CanvasMask.overlay(source: image, mask: canvasMask, placement: canvasPlacement, maxSide: maxSide)
  }

  /// How much is painted, where, and how much of what the frame shows.
  var canvasMaskStats: CanvasMask.Stats? {
    guard canvasShowsImage, let image else { return nil }
    return (canvasMask ?? CanvasMask()).stats(sourceSize: CGSize(width: image.width, height: image.height), placement: canvasPlacement)
  }

  /// Lands a merged result: the frame keeps showing the region it refined (the image may have
  /// grown, moving it).
  func keepRefinePlacement(merge: RefineMerge, sourceOrigin: CGPoint, resultSize: CGSize) {
    let placement = merge.placement
    let zoom = placement.zoom
    let crop = placement.cropRect
    let center = CGPoint(x: crop.midX + sourceOrigin.x, y: crop.midY + sourceOrigin.y)
    let scale = (zoom.x + zoom.y) / 2
    canvas.scale = scale
    canvas.offset = CGSize(
      width: (resultSize.width / 2 - center.x) * scale, height: (resultSize.height / 2 - center.y) * scale)
  }
}

/// The undo target of one canvas image's mask and Select steps (`registerCanvasUndo`), holding
/// the image so its identity can't pass to another, and the undo managers it has steps on.
final class CanvasUndoTarget {
  let image: CGImage
  let undoManagers = NSHashTable<UndoManager>.weakObjects()

  init(image: CGImage) {
    self.image = image
  }
}

// MARK: - Menus

/// A History image's Mask submenu (History and the recent strip): its remembered mask onto the
/// canvas image, stretched to fill it, as one ⌘Z step. Always there; disabled for an image with no
/// mask, or when the canvas can't be painted.
struct MaskMenu: View {
  let item: HistoryItem
  let undoManager: UndoManager?
  @Environment(CreateModel.self) private var model

  var body: some View {
    Menu("Mask") {
      Button("Replace Canvas Mask") { apply(.replace) }
      Button("Add to Canvas Mask") { apply(.add) }
    }
    .disabled(!model.canApplyMask(from: item))
  }

  private func apply(_ how: CreateModel.MaskApplication) {
    Task { await model.applyMask(from: item, how: how, undoManager: undoManager) }
  }
}

/// Copy Mask and Paste Mask, for the Image menu and the canvas menu (iPad's way in): the mask goes
/// between images inside Atelier, stretched to fill the one it's pasted on.
struct MaskCopyItems: View {
  let model: CreateModel
  let undoManager: UndoManager?
  var enabled = true

  var body: some View {
    Button("Copy Mask") { model.copyMask() }
      .keyboardShortcut("c", modifiers: [.command, .option])
      .disabled(!enabled || !model.canCopyMask)
    Button("Paste Mask") { model.pasteMask(undoManager: undoManager) }
      .keyboardShortcut("v", modifiers: [.command, .option])
      .disabled(!enabled || !model.canPasteMask)
  }
}

// MARK: - Overlay and statistics

extension CanvasMask {
  struct Stats: Sendable {
    /// Painted pixels, and their share of the image.
    var paintedPixels: Int
    var paintedFraction: Double
    /// The painted pixels' bounding box, image pixels from the top left; nil when none are.
    var bounds: CGRect?
    /// The share of the image pixels the frame shows that are painted; nil without a frame.
    var frameFraction: Double?
  }

  func stats(sourceSize: CGSize, placement: CanvasPlacement?) -> Stats {
    let width = Int(sourceSize.width), height = Int(sourceSize.height)
    let coverage = coverage(width: width, height: height)
    var count = 0
    var minX = width, minY = height, maxX = -1, maxY = -1
    var inFrame = 0, frameTotal = 0
    let crop = placement?.cropRect.intersection(CGRect(origin: .zero, size: sourceSize))
    for y in 0..<height {
      for x in 0..<width {
        let painted = coverage[y * width + x] != 0
        if painted {
          count += 1
          minX = min(minX, x)
          minY = min(minY, y)
          maxX = max(maxX, x)
          maxY = max(maxY, y)
        }
        if let crop, !crop.isNull, crop.contains(CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5)) {
          frameTotal += 1
          if painted { inFrame += 1 }
        }
      }
    }
    return Stats(
      paintedPixels: count, paintedFraction: width * height > 0 ? Double(count) / Double(width * height) : 0,
      bounds: count > 0 ? CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1) : nil,
      frameFraction: placement == nil ? nil : frameTotal > 0 ? Double(inFrame) / Double(frameTotal) : 0)
  }

  /// The mask as an opaque image the size of the canvas image, white where painted and black
  /// elsewhere: the form agents pass to `set_canvas_mask`, so one read back can be sent again.
  func image(sourceSize: CGSize) -> CGImage? {
    let width = Int(sourceSize.width), height = Int(sourceSize.height)
    guard width > 0, height > 0,
          let provider = CGDataProvider(data: Data(coverage(width: width, height: height)) as CFData)
    else { return nil }
    return CGImage(
      width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width,
      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
      provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
  }

  /// The mask as a red tint for the canvas, `alpha` where painted, at most `maxSide` pixels on its
  /// long side (it's drawn over the image at the image's size).
  func tint(sourceSize: CGSize, maxSide: Int = 1024, alpha: Double = 0.45) -> CGImage? {
    let scale = min(1, Double(maxSide) / max(sourceSize.width, sourceSize.height))
    let width = max(Int((sourceSize.width * scale).rounded()), 1)
    let height = max(Int((sourceSize.height * scale).rounded()), 1)
    let coverage = coverage(width: width, height: height, scale: (Double(width) / sourceSize.width, Double(height) / sourceSize.height))
    guard coverage.contains(255) else { return nil }
    let a = UInt8(alpha * 255)
    var rgba = [UInt8](repeating: 0, count: width * height * 4)
    for index in coverage.indices where coverage[index] != 0 {
      // Premultiplied red.
      rgba[index * 4] = a
      rgba[index * 4 + 3] = a
    }
    guard let provider = CGDataProvider(data: Data(rgba) as CFData) else { return nil }
    return CGImage(
      width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
      space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
      provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
  }

  /// A picture of a refine run's inputs: `source` with what `mask` paints tinted red at about
  /// half strength, the frame (`placement`) outlined, and wherever the frame reaches past the
  /// image hatched. Scaled down to `maxSide` pixels on its long side.
  static func overlay(source: CGImage, mask: CanvasMask?, placement: CanvasPlacement?, maxSide: Int = 2048) -> CGImage? {
    let sourceRect = CGRect(x: 0, y: 0, width: source.width, height: source.height)
    let crop = placement?.cropRect
    let bounds = (crop.map { sourceRect.union($0) } ?? sourceRect).integral
    let scale = min(1, Double(maxSide) / max(bounds.width, bounds.height))
    let width = max(Int((bounds.width * scale).rounded()), 1), height = max(Int((bounds.height * scale).rounded()), 1)
    guard let context = CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    // Image pixels counting down from the bounds' top left.
    context.translateBy(x: 0, y: CGFloat(height))
    context.scaleBy(x: scale, y: -scale)
    context.translateBy(x: -bounds.minX, y: -bounds.minY)
    func drawUpright(_ image: CGImage, in rect: CGRect) {
      context.saveGState()
      context.translateBy(x: rect.minX, y: rect.maxY)
      context.scaleBy(x: 1, y: -1)
      context.draw(image, in: CGRect(origin: .zero, size: rect.size))
      context.restoreGState()
    }
    // Outside the image: gray hatching.
    context.setFillColor(gray: 0.5, alpha: 1)
    context.fill(bounds)
    context.setStrokeColor(gray: 0.75, alpha: 1)
    context.setLineWidth(max(2 / scale, 1))
    let step = max(16 / scale, 8)
    var x = bounds.minX - bounds.height
    while x < bounds.maxX {
      context.move(to: CGPoint(x: x, y: bounds.maxY))
      context.addLine(to: CGPoint(x: x + bounds.height, y: bounds.minY))
      x += step
    }
    context.strokePath()
    context.interpolationQuality = .high
    drawUpright(source, in: sourceRect)
    if let mask, let tint = mask.tint(sourceSize: sourceRect.size, maxSide: max(width, height), alpha: 0.5) {
      context.interpolationQuality = .none
      drawUpright(tint, in: sourceRect)
    }
    if let crop {
      context.setStrokeColor(red: 1, green: 0.85, blue: 0, alpha: 1)
      context.setLineWidth(max(3 / scale, 1))
      context.stroke(crop.insetBy(dx: 1.5 / scale, dy: 1.5 / scale))
    }
    return context.makeImage()
  }
}

// MARK: - Controls

/// Move / Brush / Eraser / Select, the Mask | Color switch (what Brush and Eraser draw on), the
/// brush size of that layer, Mask Opacity and Show/Hide Mask and Paint, in the status bar beside the zoom
/// controls. Always there; disabled when there's nothing to paint on. Invert and Clear Mask are in
/// the mask's own bar (`MaskBar`).
struct CanvasToolControls: View {
  /// Which of them to show: a narrow iPad window has them on two rows.
  enum Part {
    case all
    /// The tools, the layer and the brush size.
    case painting
    /// Mask Opacity, Show/Hide and Merge into Image.
    case layers
  }

  var part = Part.all
  @Environment(CreateModel.self) private var model
  @Environment(\.undoManager) private var undoManager

  private static let opacities: [Double] = [0, 0.25, 0.5, 0.75, 1]

  var body: some View {
    HStack(spacing: 2) {
      if part != .layers { painting }
      if part != .painting { layers }
    }
    .labelStyle(.iconOnly)
    .buttonStyle(.borderless)
    if part != .painting { MergeIntoImageToggle() }
  }

  @ViewBuilder private var painting: some View {
    @Bindable var model = model
    // Painting needs a target that takes masks; changing a mask that's there doesn't.
    let paints = model.canPaintMask
    let edits = model.canEditMask
    ToolPicker("Canvas Tool", selection: $model.canvasTool, help: Self.toolHelp)
      // Color needs only an image to paint on; the mask tools check the target themselves.
      .disabled(!edits)
    Picker("Layer", selection: $model.canvasLayer) {
      ForEach(CanvasLayer.allCases) { layer in
        Text(layer.title).tag(layer)
      }
    }
    .pickerStyle(.segmented)
    .labelsHidden()
    .fixedSize()
    .help("What Brush and Eraser draw on: the mask (the area to regenerate) or colors on the image")
    .disabled(!edits)
    // One size, the current layer's: each layer keeps its own.
    let colors = model.canvasLayer == .color
    BrushSizeMenu(
      colors ? "Color Brush Size" : "Mask Brush Size",
      size: colors ? $model.paintBrushSize : $model.brushSize,
      help: colors ? "Color Brush Size, in frame pixels" : "Mask Brush Size, in frame pixels"
    )
    .disabled(colors ? !model.canPaintColor : !paints)
  }

  @ViewBuilder private var layers: some View {
    @Bindable var model = model
    Menu {
      Picker("Mask Opacity", selection: $model.maskOpacity) {
        ForEach(Self.opacities, id: \.self) { opacity in
          Text(opacity.formatted(.percent)).tag(opacity)
        }
      }
      .pickerStyle(.inline)
    } label: {
      Label("Mask Opacity", systemImage: "circle.dotted.circle").touchTarget()
    }
    .menuIndicator(.hidden)
    .fixedSize()
    .help("Mask Opacity: how strongly the mask shows over the image. What a run regenerates stays the same.")
    .disabled(model.image == nil || (model.layersHidden && model.canToggleLayers))
    // Hidden, the mask is kept but not drawn and runs go without it.
    Toggle(
      isOn: Binding(get: { !model.layersHidden }, set: { model.setLayersHidden(!$0, undoManager: undoManager) })
    ) {
      Label(model.layersHidden ? "Show Mask and Paint" : "Hide Mask and Paint", systemImage: model.layersHidden ? "eye.slash" : "eye")
        .touchTarget()
    }
    .toggleStyle(.button)
    .help(
      model.layersHidden
        ? "Show Mask and Paint: draw them again, and runs take them"
        : "Hide Mask and Paint: keep them, but don't draw them or send them with runs")
    .disabled(!model.canToggleLayers)
  }

  private static var toolHelp: String {
    #if os(iOS)
      "Paint with Apple Pencil: Brush paints, Eraser erases, on the mask (the area to regenerate) or the colors, as Mask | Color says. Fingers move and zoom."
    #else
      "Move drags the image; Brush and Eraser paint and erase the mask (the area to regenerate) or the colors, as Mask | Color says. Option-drag with Brush erases. Hold Space to drag the image while painting."
    #endif
  }
}

/// Merge into Image, in the status bar with the canvas tools: always there, enabled when it would
/// do something (`canMergeIntoImage`).
struct MergeIntoImageToggle: View {
  @Environment(CreateModel.self) private var model

  var body: some View {
    @Bindable var model = model
    Toggle(isOn: $model.mergeIntoImage) {
      Label("Merge into Image", systemImage: "square.on.square.dashed").touchTarget()
    }
    .toggleStyle(.button)
    .labelStyle(.iconOnly)
    .buttonStyle(.borderless)
    .disabled(!model.canMergeIntoImage)
    .help(
      "Put the result back into the whole image, through the mask when one is painted. The image grows when the frame reaches past it. Off saves just what's in the frame.")
  }
}
