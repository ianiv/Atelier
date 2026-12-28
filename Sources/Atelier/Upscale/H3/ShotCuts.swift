import CoreGraphics
@preconcurrency import Diffusion
import Foundation
@preconcurrency import NNC

/// Finds the hard cuts in a video, so H3 restores each shot on its own instead of carrying one
/// scene's motion into the next. A cut is one step between frames that's large and stands out from
/// the steps around it: fast motion, crossfades and flashes change over several.
nonisolated struct ShotCuts {
  /// A frame small enough to compare cheaply and to blur small motion away, as gray 0…1.
  static let width = 32
  static let height = 18
  /// The least mean change between two frames that can be a cut.
  static let minimumChange: Float = 0.08
  /// How much larger it is than the steps up to `reach` frames either side.
  static let prominence: Float = 3
  static let reach = 2

  private(set) var changes: [Float] = []
  private var last: [Float]?

  /// Adds the next frame, as `thumbnail(of:)` makes it.
  mutating func add(_ frame: [Float]) {
    if let last {
      let sum = zip(frame, last).reduce(Float(0)) { $0 + abs($1.0 - $1.1) }
      changes.append(sum / Float(max(frame.count, 1)))
    }
    last = frame
  }

  /// The frames that start a new shot.
  var cuts: [Int] {
    changes.indices.filter { index in
      let change = changes[index]
      guard change >= Self.minimumChange else { return false }
      let around = (max(index - Self.reach, 0)...min(index + Self.reach, changes.count - 1)).filter { $0 != index }
      return around.allSatisfy { change >= Self.prominence * changes[$0] }
    }.map { $0 + 1 }
  }

  /// `known` ranges (a timeline's, which touch and cover the video) split at `cuts`, too.
  static func shots(_ known: [Range<Int>], cuts: [Int]) -> [Range<Int>] {
    guard let end = known.last?.upperBound, let start = known.first?.lowerBound else { return [] }
    let starts = Set(known.map(\.lowerBound) + cuts.filter { $0 > start && $0 < end }).sorted()
    return zip(starts, starts.dropFirst() + [end]).map { $0..<$1 }.filter { !$0.isEmpty }
  }

  /// Each cell's mean gray, from every few pixels.
  static func thumbnail(of frame: Tensor<FloatType>) -> [Float] {
    let height = frame.shape[1], width = frame.shape[2]
    return frame.withUnsafeBytes { raw in
      let values = raw.bindMemory(to: FloatType.self)
      return thumbnail(width: width, height: height) { x, y in
        let pixel = (y * width + x) * 3
        let red = Float(values[pixel]), green = Float(values[pixel + 1]), blue = Float(values[pixel + 2])
        return (0.299 * red + 0.587 * green + 0.114 * blue + 1) / 2
      }
    }
  }

  static func thumbnail(width: Int, height: Int, gray: (_ x: Int, _ y: Int) -> Float) -> [Float] {
    let samples = 4
    return (0..<(Self.width * Self.height)).map { cell in
      let column = cell % Self.width, row = cell / Self.width
      var sum: Float = 0
      for i in 0..<samples {
        for j in 0..<samples {
          let x = ((column * samples + i) * 2 + 1) * width / (2 * samples * Self.width)
          let y = ((row * samples + j) * 2 + 1) * height / (2 * samples * Self.height)
          sum += gray(min(x, width - 1), min(y, height - 1))
        }
      }
      return sum / Float(samples * samples)
    }
  }
}
