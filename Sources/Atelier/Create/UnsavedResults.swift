import CoreGraphics
import Foundation

/// The finished pictures of image runs whose steps aren't in their projects yet: at 16 MP a save
/// takes over a second, and the canvas shows the picture meanwhile. It shows it the way it shows a
/// run's previews (`CreateModel.coverCanvas`), with what the canvas held kept beneath, so
/// everything that needs a finished image's step (its rating, Upscale…, Edit, delete, its mask)
/// stays off until the step is there, and a save that fails can put the canvas back.
nonisolated struct UnsavedResults {
  struct Result {
    var image: CGImage
    /// A merged refine's result keeps the frame on the region it refined
    /// (`CreateModel.keepRefinePlacement`); nil for any other, which is fitted.
    var refined: (merge: RefineMerge, origin: CGPoint)?
  }

  /// What the canvas does as a save ends.
  enum Ending: Equatable {
    /// It shows the result as its own image now, with its step. `places`: fitted or framed too,
    /// which it was already if it has been showing the picture: any zoom or move since is the
    /// user's.
    case land(places: Bool)
    /// The picture has no step and never will: what was beneath it comes back.
    case takeOff
    /// The canvas shows something else, and the run isn't followed there.
    case leave
  }

  private var results: [UUID: Result] = [:]
  /// The jobs whose save has ended and whose run hasn't: it may be writing to the output folder, or
  /// telling its server it has the result.
  private var ended: Set<UUID> = []

  mutating func add(_ result: Result, job: UUID) { results[job] = result }

  /// `job`'s save has ended, one way or the other: its picture is a step's now, or nothing's.
  mutating func end(job: UUID) {
    results[job] = nil
    ended.insert(job)
  }

  /// `job`'s run has ended.
  mutating func forget(job: UUID) {
    results[job] = nil
    ended.remove(job)
  }

  /// Whether `job`'s save has ended: its run has nothing more for the canvas.
  func hasEnded(job: UUID) -> Bool { ended.contains(job) }

  /// Whether `job`'s run has its finished picture, being saved or since. What it reports from then
  /// on is late: a step preview would cover that picture.
  func isFinished(job: UUID) -> Bool { results[job] != nil || ended.contains(job) }

  /// The job whose picture `image` is (the same object).
  func job(showing image: CGImage?) -> UUID? {
    guard let image else { return nil }
    return results.first { $0.value.image === image }?.key
  }

  /// The result whose picture `image` is.
  func result(showing image: CGImage?) -> Result? {
    job(showing: image).flatMap { results[$0] }
  }

  /// What the canvas does once `job`'s save ended. A picture the canvas shows gets its step there
  /// whichever run has the foreground by then: left as a preview, it would never have one.
  /// `offCanvas`: the result is no step of the open project's, or never shows
  /// (`CreateModel.isOffCanvas`). `follows`: the canvas follows the run, which has the foreground.
  /// `preview`: what the canvas shows as a preview, nil when it shows an image of its own.
  func ending(of job: UUID, saved: Bool, offCanvas: Bool, follows: Bool, preview: CGImage?) -> Ending {
    let shows = results[job].map { $0.image === preview } ?? false
    guard saved, !offCanvas else { return shows ? .takeOff : .leave }
    if shows { return .land(places: false) }
    return follows ? .land(places: true) : .leave
  }
}
