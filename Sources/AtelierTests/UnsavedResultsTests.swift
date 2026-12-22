@testable import Atelier
import CoreGraphics
import Foundation
import Testing

/// What the canvas does with a finished picture while its run saves it and when the save ends
/// (`UnsavedResults`). The runs themselves are `--show-first-check`'s.
@Suite(.tags(.smoke))
struct UnsavedResultsTests {
  let job = UUID()

  func results(_ image: CGImage) -> UnsavedResults {
    var results = UnsavedResults()
    results.add(UnsavedResults.Result(image: image), job: job)
    return results
  }

  @Test func aShownResultLandsWhereItIs() {
    let image = smallImage()
    let results = results(image)
    #expect(results.job(showing: image) == job)
    #expect(
      results.ending(of: job, saved: true, offCanvas: false, follows: true, preview: image) == .land(places: false),
      "a zoom made since stays")
  }

  /// A server's run saves while one here has the foreground: the canvas still shows its picture,
  /// which would never get its step otherwise.
  @Test func aShownResultLandsWhicheverRunHasTheForeground() {
    let image = smallImage()
    #expect(results(image).ending(of: job, saved: true, offCanvas: false, follows: false, preview: image) == .land(places: false))
  }

  /// The run's project was switched away from and back, or the picture couldn't be made: the
  /// result goes on the canvas as it lands.
  @Test func aResultNotShownIsPlacedAsItLands() {
    let results = results(smallImage())
    #expect(results.ending(of: job, saved: true, offCanvas: false, follows: true, preview: nil) == .land(places: true))
    #expect(
      results.ending(of: job, saved: true, offCanvas: false, follows: true, preview: smallImage()) == .land(places: true),
      "an earlier preview")
    #expect(UnsavedResults().ending(of: job, saved: true, offCanvas: false, follows: true, preview: nil) == .land(places: true))
  }

  /// Something else was put on the canvas, or another run's preview covers it.
  @Test func aRunNeitherShownNorFollowedLeavesTheCanvas() {
    let results = results(smallImage())
    for preview in [nil, smallImage()] {
      #expect(results.ending(of: job, saved: true, offCanvas: false, follows: false, preview: preview) == .leave)
      #expect(results.ending(of: job, saved: false, offCanvas: false, follows: false, preview: preview) == .leave)
    }
  }

  /// Saved into a project that isn't open, or its project is being deleted: no step of the open
  /// one's, followed or not.
  @Test func aResultOfAnotherProjectNeverLands() {
    let image = smallImage()
    let results = results(image)
    #expect(results.ending(of: job, saved: true, offCanvas: true, follows: true, preview: nil) == .leave)
    #expect(results.ending(of: job, saved: true, offCanvas: true, follows: true, preview: image) == .takeOff)
    #expect(results.ending(of: job, saved: false, offCanvas: true, follows: true, preview: image) == .takeOff)
  }

  /// Followed or not: a picture that was never saved doesn't stay.
  @Test func aFailedSaveTakesItsPictureOff() {
    let image = smallImage()
    let results = results(image)
    #expect(results.ending(of: job, saved: false, offCanvas: false, follows: true, preview: image) == .takeOff)
    #expect(results.ending(of: job, saved: false, offCanvas: false, follows: false, preview: image) == .takeOff)
    #expect(results.ending(of: job, saved: false, offCanvas: false, follows: true, preview: smallImage()) == .leave, "only its own picture")
    #expect(
      UnsavedResults().ending(of: job, saved: false, offCanvas: false, follows: true, preview: image) == .leave,
      "a run stopped before its result")
  }

  /// A run here and one on a server can save at once.
  @Test func twoRunsKeepTheirOwn() {
    let first = smallImage(), second = smallImage(), other = UUID()
    var results = results(first)
    results.add(UnsavedResults.Result(image: second), job: other)
    #expect(results.job(showing: second) == other && results.job(showing: smallImage()) == nil && results.job(showing: nil) == nil)
    #expect(results.ending(of: other, saved: false, offCanvas: false, follows: true, preview: first) == .leave)
    #expect(results.ending(of: job, saved: true, offCanvas: false, follows: false, preview: first) == .land(places: false))
    #expect(results.ending(of: other, saved: true, offCanvas: false, follows: false, preview: first) == .leave)
    results.end(job: other)
    #expect(results.hasEnded(job: other) && !results.hasEnded(job: job) && results.result(showing: second) == nil)
    #expect(results.job(showing: first) == job, "the other's is as it was")
  }

  /// Between its save and the end of its run (the output folder, its server), a job's picture is
  /// unsaved no more, but what it reports is still late.
  @Test func aSaveEndsBeforeItsRun() {
    let image = smallImage()
    var results = results(image)
    #expect(results.isFinished(job: job) && !results.hasEnded(job: job))
    results.end(job: job)
    #expect(results.isFinished(job: job) && results.hasEnded(job: job))
    #expect(results.job(showing: image) == nil)
    #expect(results.ending(of: job, saved: false, offCanvas: false, follows: true, preview: image) == .leave)
    results.forget(job: job)
    #expect(!results.isFinished(job: job) && !results.hasEnded(job: job))
  }
}
