@testable import Atelier
import CoreGraphics
import Foundation
import Testing

/// Keep Unchanged Pixels…'s pictures, apart from the view: what a drag does from where it starts,
/// the divider and the brush at any zoom (`KeepUnchangedGeometry`), and the strokes, Undo and what's
/// drawn (`KeepUnchangedModel`).
@Suite(.tags(.smoke))
@MainActor
struct KeepUnchangedPaneTests {
  typealias Geometry = KeepUnchangedGeometry

  /// The divider is taken by its line anywhere down it and by its handle, a finger wide, in the
  /// middle; just off them it isn't.
  @Test func dividerHitArea() {
    let size = CGSize(width: 400, height: 300)
    #expect(Geometry.isOnDivider(CGPoint(x: 200, y: 5), divider: 0.5, size: size))
    #expect(Geometry.isOnDivider(CGPoint(x: 206, y: 5), divider: 0.5, size: size))
    #expect(!Geometry.isOnDivider(CGPoint(x: 210, y: 5), divider: 0.5, size: size))
    #expect(Geometry.isOnDivider(CGPoint(x: 220, y: 165), divider: 0.5, size: size), "the handle is wider")
    #expect(!Geometry.isOnDivider(CGPoint(x: 230, y: 150), divider: 0.5, size: size))
    // At an edge the handle is drawn inside the pane, and taken there.
    #expect(Geometry.isOnDivider(CGPoint(x: 370, y: 150), divider: 1, size: size))
    #expect(Geometry.isOnDivider(CGPoint(x: 30, y: 150), divider: 0, size: size))
  }

  /// The divider moves with either tool; the brush erases either side of it, and on the result
  /// alone in Side by Side; everything else pans.
  @Test func whatADragDoes() {
    let size = CGSize(width: 400, height: 300)
    func role(_ x: CGFloat, _ content: Geometry.Content, erases: Bool) -> Geometry.DragRole {
      Geometry.role(at: CGPoint(x: x, y: 40), content: content, divider: 0.5, size: size, erases: erases)
    }
    #expect(role(200, .split, erases: false) == .divider && role(200, .split, erases: true) == .divider)
    #expect(role(50, .split, erases: true) == .erase && role(350, .split, erases: true) == .erase)
    #expect(role(50, .split, erases: false) == .pan)
    #expect(role(200, .result, erases: true) == .erase && role(200, .result, erases: false) == .pan)
    #expect(role(200, .edit, erases: true) == .pan)
  }

  @Test func dividerStaysInThePane() {
    #expect(Geometry.divider(from: 0.5, translation: 100, width: 400) == 0.75)
    #expect(Geometry.divider(from: 0.5, translation: 900, width: 400) == 1)
    #expect(Geometry.divider(from: 0.5, translation: -900, width: 400) == 0)
    #expect(Geometry.divider(from: 0.3, translation: 10, width: 0) == 0.3)
  }

  /// The brush keeps its width on screen, and a click lands on the pixel under it, zoomed and moved.
  @Test func brushAtAnyZoom() {
    let viewport = EditViewport(
      imageWidth: 6000, imageHeight: 4000, viewSize: CGSize(width: 600, height: 400), displayScale: 2, scale: 0.5,
      offset: CGSize(width: 30, height: -20))
    #expect(viewport.pointsPerPixel == 0.25)
    #expect(Geometry.brushRadius(points: 32, pointsPerPixel: viewport.pointsPerPixel) == 64)
    #expect(Geometry.brushRadius(points: 32, pointsPerPixel: 1) == 16)
    let point = viewport.imagePoint(CGPoint(x: 330, y: 180))
    #expect(point == CGPoint(x: 3000, y: 2000))
    #expect(viewport.viewPoint(point) == CGPoint(x: 330, y: 180))
  }

  @Test func strokesOffTheImage() {
    func reaches(_ points: [CGPoint]) -> Bool { Geometry.reaches(points: points, radius: 10, width: 100, height: 80) }
    #expect(reaches([CGPoint(x: -5, y: 40)]) && reaches([CGPoint(x: 109, y: 89)]))
    #expect(!reaches([CGPoint(x: -11, y: 40), CGPoint(x: -30, y: 60)]) && !reaches([CGPoint(x: 50, y: 95)]) && !reaches([]))
    #expect(reaches([CGPoint(x: -50, y: 40), CGPoint(x: 150, y: 40)]), "one across the image between two points")
  }

  /// What's compared for a part in view reaches as far as the settings do, inside the image, and a
  /// little further for a scaled one.
  @Test func comparedAroundTheWindow() {
    let options = Snapback.Options()
    #expect(options.reach == 4 * 8 + 60 + 12)
    func compared(_ window: EditPipeline.Window) -> EditPipeline.Window {
      Snapback.Preview.compared(for: window, reach: options.reach, imageWidth: 2000, imageHeight: 1000)
    }
    #expect(compared(.init(x: 640, y: 64, width: 640, height: 640)) == .init(x: 536, y: 0, width: 848, height: 808))
    #expect(compared(.init(x: 1280, y: 512, width: 720, height: 488, scale: 0.5)) == .init(x: 1172, y: 404, width: 828, height: 596, scale: 0.5))
  }

  /// Undo takes back a stroke and a Clear; a stroke that misses the image isn't one.
  @Test func undoAndClear() {
    let opened = [CanvasMask.Stroke(kind: .brush, points: [CGPoint(x: 5, y: 5)], radius: 4)]
    let model = KeepUnchangedModel(strokes: opened)
    #expect(!model.canUndo)
    model.erase([CGPoint(x: 20, y: 20), CGPoint(x: 40, y: 20)], radius: 8, width: 100, height: 100)
    #expect(model.strokes.count == 2 && model.canUndo)
    model.erase([CGPoint(x: 500, y: 20)], radius: 8, width: 100, height: 100)
    #expect(model.strokes.count == 2)
    model.clear()
    #expect(model.strokes.isEmpty)
    model.clear()
    model.undo()
    #expect(model.strokes.count == 2)
    model.undo()
    #expect(model.strokes == opened && !model.canUndo)
    model.undo()
    #expect(model.strokes == opened)
  }

  /// Past what a step keeps, a stroke is refused and says so; Undo makes room again.
  @Test func fullOfStrokes() {
    let dot = CanvasMask.Stroke(kind: .brush, points: [CGPoint(x: 5, y: 5)], radius: 4)
    let model = KeepUnchangedModel(strokes: Array(repeating: dot, count: Snapback.Options.maxStrokes - 1))
    model.erase([CGPoint(x: 9, y: 9)], radius: 4, width: 100, height: 100)
    #expect(!model.isFull && model.strokes.count == Snapback.Options.maxStrokes)
    model.erase([CGPoint(x: 12, y: 9)], radius: 4, width: 100, height: 100)
    #expect(model.isFull && model.strokes.count == Snapback.Options.maxStrokes)
    model.undo()
    #expect(!model.isFull && model.strokes.count == Snapback.Options.maxStrokes - 1)
  }

  /// The part in view waits for a gesture to end; the result goes up with it, for the same settings,
  /// and a stroke stays drawn as a band until the result has it.
  @Test func drawsTheResultAndThePartInView() async throws {
    let width = 1400, height = 160
    let original = SnapbackPair.gradient(width: width, height: height)
    let edited = SnapbackPair.edited(original, width: width, height: height, blocks: [CGRect(x: 700, y: 50, width: 80, height: 60)])
    let preview = try await Snapback.Preview.make(
      edited: #require(Snapback.cgImage(rgb: edited, width: width, height: height)),
      original: #require(Snapback.cgImage(rgb: original, width: width, height: height)))
    #expect(preview.rendersWindows && preview.width == 1280)

    let model = KeepUnchangedModel()
    let window = EditPipeline.Window(x: 640, y: 0, width: 256, height: 160)
    model.isMoving = true
    model.settle(on: window)
    #expect(model.window == nil)
    model.isMoving = false
    model.settle(on: window)
    #expect(model.window == window)

    var options = Snapback.Options(changeThreshold: 15, blur: 2, feather: 12, shadeMatch: true)
    await model.render(options, window: nil, of: preview)
    #expect(model.shown?.options == options && model.shown?.part == nil)
    await model.render(options, window: window, of: preview)
    #expect(model.shown?.part?.window == window)

    model.erase([CGPoint(x: 740, y: 80)], radius: 60, width: width, height: height)
    #expect(model.unapplied.count == 1)
    options.erased = CanvasMask(strokes: model.strokes)
    let cancelled = Task { [options] in
      withUnsafeCurrentTask { $0?.cancel() }
      await model.render(options, window: window, of: preview)
    }
    await cancelled.value
    #expect(model.unapplied.count == 1, "a cancelled render puts nothing up")
    await model.render(options, window: window, of: preview)
    #expect(model.unapplied.isEmpty && model.shown?.options == options && model.shown?.part?.window == window)
    #expect(model.shown?.fitted.changed == 0)

    await model.readEdit(window, of: preview)
    let part = try #require(model.editPart)
    #expect(part.window == window && part.image.width == 256)
  }
}
