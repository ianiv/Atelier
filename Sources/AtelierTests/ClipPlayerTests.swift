@testable import Atelier
import Testing

/// Which frames a clip's playback decodes around its playhead (`ClipPrefetch`).
@Suite(.tags(.smoke))
struct ClipPlayerTests {
  @Test func leadIsOneReadOfFramesWhilePlaying() {
    #expect(ClipPrefetch.lead(averageDecode: 0.145, framesPerSecond: 24, playing: true, lookahead: 24, count: 294) == 4)
    #expect(ClipPrefetch.lead(averageDecode: 0.145, framesPerSecond: 24, playing: false, lookahead: 24, count: 294) == 0)
    #expect(ClipPrefetch.lead(averageDecode: nil, framesPerSecond: 24, playing: true, lookahead: 24, count: 294) == 0)
    #expect(ClipPrefetch.lead(averageDecode: .nan, framesPerSecond: 24, playing: true, lookahead: 24, count: 294) == 0)
    #expect(ClipPrefetch.lead(averageDecode: 5, framesPerSecond: 24, playing: true, lookahead: 24, count: 294) == 24)
    #expect(ClipPrefetch.lead(averageDecode: 5, framesPerSecond: 24, playing: true, lookahead: 24, count: 10) == 9)
    #expect(ClipPrefetch.lead(averageDecode: 5, framesPerSecond: 24, playing: true, lookahead: 24, count: 1) == 0)
  }

  @Test func windowStartsAtTheLeadAndKeepsWhatsDue() {
    let paused = ClipPrefetch.window(playhead: 10, lead: 0, lookahead: 4, late: 0, count: 100)
    #expect(paused.wanted == [10, 11, 12, 13])
    #expect(paused.keep == [10, 11, 12, 13])

    let playing = ClipPrefetch.window(playhead: 10, lead: 3, lookahead: 4, late: 2, count: 100)
    #expect(playing.wanted == [13, 14, 15, 16])
    #expect(playing.keep == Set(8...16))
  }

  @Test func windowWrapsRoundTheLoop() {
    let window = ClipPrefetch.window(playhead: 1, lead: 2, lookahead: 4, late: 3, count: 6)
    #expect(window.wanted == [3, 4, 5, 0])
    #expect(window.keep == Set(0..<6))
    let end = ClipPrefetch.window(playhead: 98, lead: 3, lookahead: 3, late: 0, count: 100)
    #expect(end.wanted == [1, 2, 3])
    #expect(end.keep == [98, 99, 0, 1, 2, 3])
  }

  @Test func lateFrameIsNewestBehindAndNeverOlderThanShown() {
    let decoded: Set = [6, 8]
    // Nothing up yet: the newest decoded frame within reach.
    #expect(ClipPrefetch.lateFrame(playhead: 10, shown: nil, late: 3, count: 100, isDecoded: decoded.contains) == 8)
    // An older frame up: the newer late one replaces it.
    #expect(ClipPrefetch.lateFrame(playhead: 10, shown: 5, late: 6, count: 100, isDecoded: decoded.contains) == 8)
    // A newer frame up: no late frame replaces it.
    #expect(ClipPrefetch.lateFrame(playhead: 10, shown: 9, late: 6, count: 100, isDecoded: decoded.contains) == nil)
    #expect(ClipPrefetch.lateFrame(playhead: 10, shown: 8, late: 6, count: 100, isDecoded: decoded.contains) == nil)
    #expect(ClipPrefetch.lateFrame(playhead: 10, shown: 10, late: 6, count: 100, isDecoded: decoded.contains) == nil)
    // Too far behind to be worth showing.
    #expect(ClipPrefetch.lateFrame(playhead: 10, shown: nil, late: 1, count: 100, isDecoded: decoded.contains) == nil)
    // Across the loop: the clip's last frames are just behind its first.
    #expect(ClipPrefetch.lateFrame(playhead: 1, shown: 97, late: 3, count: 100, isDecoded: { $0 == 99 }) == 99)
    #expect(ClipPrefetch.lateFrame(playhead: 1, shown: 0, late: 3, count: 100, isDecoded: { $0 == 99 }) == nil)
  }
}
