@testable import Atelier
import CoreGraphics
import Foundation
@preconcurrency import NNC
import Testing

/// The moodboard's files, written off the main actor (`MoodboardWriter`): in order, the index
/// naming only images on disk, an image already written kept rather than written again, and the
/// images the board let go removed.
@Suite(.tags(.smoke))
struct MoodboardWriterTests {
  private struct Entry: Decodable {
    var id: UUID
    var weight: Float
  }

  private static func index(in folder: URL) throws -> [Entry] {
    try JSONDecoder().decode([Entry].self, from: Data(contentsOf: folder.appending(path: "index.json")))
  }

  private static func pngs(in folder: URL) -> Set<UUID> {
    let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
    return Set(files.filter { $0.pathExtension == "png" }.compactMap { UUID(uuidString: $0.deletingPathExtension().lastPathComponent) })
  }

  @Test func writesInOrderAndKeepsTheIndexConsistent() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "MoodboardWriterTests-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    let writer = MoodboardWriter(folder: folder)
    let a = MoodboardItem(image: try CanvasRefineTests.pattern(width: 64, height: 64), weight: 1)
    let b = MoodboardItem(image: try CanvasRefineTests.pattern(width: 48, height: 48), weight: 0)
    let c = MoodboardItem(image: try CanvasRefineTests.pattern(width: 32, height: 32), weight: 0.5)

    writer.save([a])
    #expect(writer.flush(timeout: 10))
    #expect(try Self.index(in: folder).map(\.id) == [a.id])
    #expect(Self.pngs(in: folder) == [a.id])

    // A burst of saves: the last one is what's on disk, whatever order they ran in.
    var b2 = b
    for weight in stride(from: Float(0), through: 1, by: 0.1) {
      b2.weight = weight
      writer.save([a, b2])
    }
    writer.save([b2, c])
    #expect(writer.flush(timeout: 10))
    let index = try Self.index(in: folder)
    #expect(index.map(\.id) == [b.id, c.id] && index.map(\.weight) == [b2.weight, 0.5])
    #expect(Self.pngs(in: folder) == [b.id, c.id], "the image the board let go is removed")

    // An image already on disk isn't written again.
    writer.save([b2, c, a])
    #expect(writer.flush(timeout: 10))
    writer.save([b2, c])
    writer.save([b2])
    #expect(writer.flush(timeout: 10))
    let bFile = folder.appending(path: "\(b.id).png")
    let bDate = try FileManager.default.attributesOfItem(atPath: bFile.path)[.modificationDate] as? Date
    writer.save([b2, c])
    writer.save([b2])
    #expect(writer.flush(timeout: 10))
    #expect(try FileManager.default.attributesOfItem(atPath: bFile.path)[.modificationDate] as? Date == bDate)
    #expect(try Self.index(in: folder).map(\.id) == [b.id])
    #expect(Self.pngs(in: folder) == [b.id])
  }

  /// Index files written before clips and audio decode as images; an index with every kind reads
  /// back as the board it was (`MoodboardIndexEntry`, `Moodboard.item(for:in:)`).
  @Test func indexKindsRoundTrip() throws {
    let id = UUID()
    let old = try JSONDecoder().decode([MoodboardIndexEntry].self, from: Data(#"[{"id":"\#(id.uuidString)","weight":0.5}]"#.utf8))
    #expect(old.first?.decoded == .image && old.first?.weight == 0.5)

    try withTestFolder { folder in
      let image = MoodboardItem(image: try CanvasRefineTests.pattern(width: 40, height: 40), weight: 0.25)
      let clip = MoodboardItem(image: try CanvasRefineTests.pattern(width: 32, height: 24), kind: .clip(project: "Videos", tensorId: 123_456_789))
      let audioId = UUID()
      let file = folder.appending(path: "\(audioId.uuidString).wav")
      var samples = Tensor<Float>(.CPU, .WC(1, 1_600))
      for index in 0..<1_600 { samples[0, index] = Float(index % 50) / 50 }
      try AudioClip.writeWAV(samples, sampleRate: 16_000, to: file)
      let audio = try #require(Moodboard.audioItem(id: audioId, file: file, name: "voice.wav"))
      let writer = MoodboardWriter(folder: folder)
      writer.save([image, clip, audio])
      #expect(writer.flush(timeout: 10))
      let entries = try JSONDecoder().decode([MoodboardIndexEntry].self, from: Data(contentsOf: folder.appending(path: "index.json")))
      #expect(entries.map(\.decoded) == [.image, .clip(project: "Videos", tensorId: 123_456_789), .audio(file: file.lastPathComponent, name: "voice.wav")])
      let read = entries.compactMap { Moodboard.item(for: $0, in: folder) }
      #expect(read.map(\.id) == [image.id, clip.id, audioId])
      #expect(read[0].weight == 0.25 && read[1].kind == clip.kind)
      guard case .audio(let back) = read[2].kind else { Issue.record("not audio"); return }
      #expect(back.name == "voice.wav" && abs(back.duration - 0.1) < 0.001 && back.file == file)
      // An audio entry whose file is gone isn't brought back.
      try FileManager.default.removeItem(at: file)
      #expect(Moodboard.item(for: entries[2], in: folder) == nil)
    }
  }

  /// An index is read from disk: an entry that names a file outside its own (`<id>.<extension>`),
  /// an unknown kind, or a project or tensor that can't be one doesn't decode.
  @Test func hostileIndexEntriesAreRejected() throws {
    let id = UUID()
    func entry(_ json: String) throws -> MoodboardIndexEntry {
      try JSONDecoder().decode(MoodboardIndexEntry.self, from: Data(#"{"id":"\#(id.uuidString)","weight":1,\#(json)}"#.utf8))
    }
    #expect(try entry(#""kind":"audio","file":"../../etc/passwd""#).decoded == nil)
    #expect(try entry(#""kind":"audio","file":"\#(UUID().uuidString).wav""#).decoded == nil, "another entry's file")
    #expect(try entry(#""kind":"audio","file":"\#(id.uuidString).w/v""#).decoded == nil)
    #expect(try entry(#""kind":"audio","file":"\#(id.uuidString)""#).decoded == nil)
    #expect(try entry(#""kind":"audio","file":"\#(id.uuidString).wav""#).decoded == .audio(file: "\(id.uuidString).wav", name: "Audio"))
    #expect(try entry(#""kind":"clip","project":"../x","tensorId":5"#).decoded == nil)
    #expect(try entry(#""kind":"clip","project":"P","tensorId":-1"#).decoded == nil)
    #expect(try entry(#""kind":"clip","project":"P","tensorId":5"#).decoded == .clip(project: "P", tensorId: 5))
    #expect(try entry(#""kind":"executable""#).decoded == nil)
  }
}
