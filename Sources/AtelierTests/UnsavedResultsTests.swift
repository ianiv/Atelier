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
    #expect(results.ending(of: job, saved: true, follows: true, preview: image) == .land(places: false), "a zoom made since stays")
  }

  /// The run's project was switched away from and back, or the picture couldn't be made: the
  /// result goes on the canvas as it lands.
  @Test func aResultNotShownIsPlacedAsItLands() {
    let results = results(smallImage())
    #expect(results.ending(of: job, saved: true, follows: true, preview: nil) == .land(places: true))
    #expect(results.ending(of: job, saved: true, follows: true, preview: smallImage()) == .land(places: true), "an earlier preview")
    #expect(UnsavedResults().ending(of: job, saved: true, follows: true, preview: nil) == .land(places: true))
  }

  /// Something else was put on the canvas, another run took the foreground, or the job is another
  /// project's: its save changes nothing there.
  @Test func aRunNotFollowedLeavesTheCanvas() {
    let image = smallImage()
    let results = results(image)
    #expect(results.ending(of: job, saved: true, follows: false, preview: nil) == .leave)
    #expect(results.ending(of: job, saved: true, follows: false, preview: image) == .leave)
    #expect(results.ending(of: job, saved: false, follows: false, preview: nil) == .leave)
  }

  /// Followed or not: a picture that was never saved doesn't stay.
  @Test func aFailedSaveTakesItsPictureOff() {
    let image = smallImage()
    let results = results(image)
    #expect(results.ending(of: job, saved: false, follows: true, preview: image) == .takeOff)
    #expect(results.ending(of: job, saved: false, follows: false, preview: image) == .takeOff)
    #expect(results.ending(of: job, saved: false, follows: true, preview: smallImage()) == .leave, "only its own picture")
    #expect(UnsavedResults().ending(of: job, saved: false, follows: true, preview: image) == .leave, "a run stopped before its result")
  }

  /// A run here and one on a server can save at once.
  @Test func twoRunsKeepTheirOwn() {
    let first = smallImage(), second = smallImage(), other = UUID()
    var results = results(first)
    results.add(UnsavedResults.Result(image: second), job: other)
    #expect(results.job(showing: second) == other && results.job(showing: smallImage()) == nil && results.job(showing: nil) == nil)
    #expect(results.ending(of: other, saved: false, follows: true, preview: first) == .leave)
    results.remove(job: other)
    #expect(!results.contains(job: other) && results.contains(job: job) && results.result(showing: second) == nil)
  }
}
