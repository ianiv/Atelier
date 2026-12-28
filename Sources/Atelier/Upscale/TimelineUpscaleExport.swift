import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
@preconcurrency import DataModels
@preconcurrency import Diffusion
import Foundation
@preconcurrency import NNC

/// How Export Upscaled… makes a timeline larger.
nonisolated struct TimelineUpscale: Sendable, Hashable {
  var method: ClipUpscale.Method
  var scale: Int
  /// FlashVSR+'s variant, for Quality.
  var variant: FlashVSRFiles.Variant
  /// ReCaVSR's or Kandinsky VSR's weights.
  var weights: ReCaVSRFiles.Weights = .full
  /// Kandinsky VSR's ×2.25, with `scale` 2 (as `ClipUpscale.fractionalScale`).
  var fractionalScale: Double?
  /// SeedVR2's model file.
  var seedVR2Model = ""
  /// H3's second pass and model, and that model's size on disk, which its loading time follows.
  var h3 = H3UpscaleSettings()
  var h3ModelBytes: Int64 = 0

  /// What it scales by: `fractionalScale`, else `scale`.
  var factor: Double { fractionalScale ?? Double(scale) }

  /// The export's size for a `width`×`height` timeline.
  func outputSize(width: Int, height: Int) -> (width: Int, height: Int) {
    ClipUpscale.outputSize(width: width, height: height, scale: factor, method: method)
  }

  /// A rough time for `frames` frames of `width`×`height`, in seconds, from an M5 Max: FlashVSR+
  /// Turbo grows faster than the size (1.7 s a frame at 1664×1024, 4.2 s at 1920×1152, after
  /// half a minute loading; Base about twice that), Apple Super Resolution with encoding about
  /// 0.04 s a megapixel, ReCaVSR about 0.65 s a frame per megapixel (0.6 s at 1280×720, 1.3 s at
  /// 1920×1080, either weights) after about 15 s loading and its slower first block, SeedVR2
  /// (7B, 8-bit) about 2.6 s a frame per output megapixel (5.4 s at 1920×1088) after about 10 s
  /// loading, Kandinsky VSR and H3 as `KandinskyVSRUpscaler.estimatedSeconds` and the engine's
  /// `MiniMaxH3VideoUpscale.estimatedSeconds` measure them.
  func estimatedSeconds(frames: Int, width: Int, height: Int) -> Double {
    let size = outputSize(width: width, height: height)
    let megapixels = Double(size.width * size.height) / 1_000_000
    switch method {
    case .flashVSR:
      return Double(frames) * 0.5 * pow(megapixels, 2.6) * (variant == .turbo ? 1 : 2) + 30
    case .system: return Double(frames) * (0.02 + megapixels * 0.04)
    case .recaVSR: return Double(frames) * 0.65 * megapixels + 15
    case .seedVR2: return Double(frames) * 2.6 * megapixels + 10
    case .kandinskyVSR:
      guard let scale = ClipUpscale.kandinskyScale(factor) else { return 0 }
      return KandinskyVSRUpscaler.estimatedSeconds(width: width, height: height, scale: scale, frames: frames)
    case .h3:
      return H3VideoUpscaler.estimatedSeconds(
        width: width, height: height, size: size, frames: frames, settings: h3, modelBytes: h3ModelBytes)
    }
  }
}

/// An upscaler that restores a clip as one stream, frames read in order and handed out as they're
/// restored: FlashVSR+, ReCaVSR, SeedVR2 and Kandinsky VSR, for upscaled exports. `progress` gets the
/// fraction done from those that say (`reportsProgress`); for the others the frames written say.
nonisolated protocol StreamingVideoUpscaler {
  var reportsProgress: Bool { get }
  func stream(
    count: Int, frame: (Int) -> CGImage?, shouldContinue: () -> Bool, progress: (Double) -> Void,
    output: (Tensor<FloatType>) throws -> Void
  ) throws
}

extension FlashVSRUpscaler: StreamingVideoUpscaler {
  var reportsProgress: Bool { false }

  func stream(
    count: Int, frame: (Int) -> CGImage?, shouldContinue: () -> Bool, progress _: (Double) -> Void,
    output: (Tensor<FloatType>) throws -> Void
  ) throws {
    try run(count: count, frame: frame, progress: { _, _, _ in }, shouldContinue: shouldContinue, output: output)
  }
}

extension ReCaVSRUpscaler: StreamingVideoUpscaler {
  var reportsProgress: Bool { false }

  func stream(
    count: Int, frame: (Int) -> CGImage?, shouldContinue: () -> Bool, progress _: (Double) -> Void,
    output: (Tensor<FloatType>) throws -> Void
  ) throws {
    try run(count: count, frame: frame, progress: { _, _, _ in }, shouldContinue: shouldContinue, output: output)
  }
}

/// SeedVR2 encodes and restores the whole clip before it decodes a frame, so the frames written
/// would sit still for most of the run: it says how far it is in its own work units.
extension SeedVR2VideoUpscaler: StreamingVideoUpscaler {
  var reportsProgress: Bool { true }

  func stream(
    count: Int, frame: (Int) -> CGImage?, shouldContinue: () -> Bool, progress: (Double) -> Void,
    output: (Tensor<FloatType>) throws -> Void
  ) throws {
    try run(
      count: count, frame: frame,
      progress: { _, done, total in progress(Double(done) / Double(max(total, 1))) },
      shouldContinue: shouldContinue, output: output)
  }
}

/// Kandinsky VSR hands out a window's frames only once all its passes are done, so the frames
/// written would sit still for minutes: it says how far it is in its own work units.
extension KandinskyVSRUpscaler: StreamingVideoUpscaler {
  var reportsProgress: Bool { true }

  func stream(
    count: Int, frame: (Int) -> CGImage?, shouldContinue: () -> Bool, progress: (Double) -> Void,
    output: (Tensor<FloatType>) throws -> Void
  ) throws {
    try run(
      count: count, frame: { frame($0).flatMap(FlashVSRImages.rgb) },
      progress: { _, done, total in progress(Double(done) / Double(max(total, 1))) },
      shouldContinue: shouldContinue, output: output)
  }
}

/// An upscaled timeline export waiting in the Queue: what to export, how, and the file the save
/// panel allowed it to write (for this session).
nonisolated struct TimelineExportJob: Sendable {
  let composition: TimelineComposition
  let upscale: TimelineUpscale
  /// The timeline's name.
  let title: String
  let destination: URL

  var outputSize: (width: Int, height: Int) {
    upscale.outputSize(width: composition.width, height: composition.height)
  }

  var estimatedSeconds: Double {
    upscale.estimatedSeconds(
      frames: composition.frameCount, width: composition.width, height: composition.height)
  }

  /// Exports to a temporary file, then puts it at `destination`.
  @concurrent func run(backend: any GenerationBackend, progress: @escaping @Sendable (Double) -> Void) async throws {
    let temporary = TemporaryFiles.newFile(in: .exports, extension: "mp4")
    defer { try? FileManager.default.removeItem(at: temporary) }
    try await composition.exportUpscaled(
      to: temporary, codec: .current, title: title, upscale: upscale, backend: backend,
      progress: progress)
    let access = destination.startAccessingSecurityScopedResource()
    defer { if access { destination.stopAccessingSecurityScopedResource() } }
    try? FileManager.default.removeItem(at: destination)
    try FileManager.default.moveItem(at: temporary, to: destination)
  }

  /// Takes away the empty file the save panel left, after a failed or cancelled export.
  func discardPlaceholder() {
    let access = destination.startAccessingSecurityScopedResource()
    defer { if access { destination.stopAccessingSecurityScopedResource() } }
    let size = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? Int) ?? nil
    if size == 0 { try? FileManager.default.removeItem(at: destination) }
  }
}

nonisolated extension TimelineComposition {
  /// A History video as a composition of its own (the whole clip, its sound), so it exports
  /// the way a timeline does; an imported video's from its file (`make(file:)`).
  @MainActor
  static func make(clip item: HistoryItem, history: HistoryStore) async throws -> TimelineComposition {
    guard let clip = item.clip else { throw ClipVideoError.noFrames }
    if clip.media != nil { return try await make(file: try await history.videoFile(for: item)) }
    var timeline = Timeline(name: history.fileName(for: item))
    timeline.entries = [Timeline.Entry(clip: item.tensorId, start: 0, end: clip.frames.count)]
    let layout = TimelineLayout(timeline) { $0 == item.tensorId ? item : nil }
    guard let composition = try await make(layout, files: [try await history.videoFile(for: item)])
    else { throw ClipVideoError.noFrames }
    return composition
  }

  /// Writes it as Export does, but upscaled: the composed frames (after trims and crossfades)
  /// go through Apple Super Resolution one by one, or FlashVSR+ as one stream, straight into the
  /// MP4, so no more than a chunk of upscaled frames is held at once. The
  /// soundtrack is mixed as Export mixes it and put in unchanged. Cancelling the task stops it.
  @concurrent func exportUpscaled(
    to url: URL, codec: VideoCodec, title: String, upscale: TimelineUpscale,
    backend: any GenerationBackend, progress: @escaping @Sendable (Double) -> Void
  ) async throws {
    let folder = TemporaryFiles.newFolder(in: .exports)
    defer { try? FileManager.default.removeItem(at: folder) }
    let video = folder.appending(path: "video.mp4")
    // Frames are most of the work; the sound and putting the two together, the rest.
    try await backend.writeUpscaledVideo(of: self, to: video, codec: codec, upscale: upscale) { progress(0.95 * $0) }
    try Task.checkCancellation()
    let sound = folder.appending(path: "sound.m4a")
    let hasSound = try await writeSound(to: sound)
    try await combine(video: video, sound: hasSound ? sound : nil, to: url, title: title)
    progress(1)
  }

  // MARK: - Frames

  /// Apple Super Resolution, frame by frame in order, each with the one before.
  func writeWithSystemSuperResolution(
    to url: URL, codec: VideoCodec, scale: Int, written: (Int) -> Void
  ) async throws {
    let scaler = try await SystemSuperResolution.Scaler(width: width, height: height, scale: scale)
    let reader = try ComposedFrames(self)
    let writer = try UpscaledVideoWriter(
      url: url, codec: codec, width: scaler.outputWidth, height: scaler.outputHeight)
    var count = 0
    do {
      while let (frame, time) = try await reader.next() {
        try Task.checkCancellation()
        let result = try await scaler.next(frame)
        let buffer = try writer.makeBuffer()
        try buffer.withUnsafeBuffer { try scaler.copy(result, into: $0) }
        try await writer.append(CVReadOnlyPixelBuffer(buffer), at: time)
        count += 1
        written(count)
      }
      try reader.finish()
      try await writer.finish()
    } catch {
      writer.cancel()
      throw error
    }
  }

  /// A streaming upscaler (FlashVSR+, ReCaVSR, SeedVR2 or Kandinsky VSR), the whole timeline as one stream,
  /// each restored frame written as it's decoded, with the fraction done. Runs on the engine's
  /// queue.
  func writeStreamed(
    to url: URL, codec: VideoCodec, upscale: TimelineUpscale, shouldContinue: @escaping () -> Bool,
    progress: (Double) -> Void
  ) throws {
    let size = upscale.outputSize(width: width, height: height)
    let upscaler: any StreamingVideoUpscaler
    switch upscale.method {
    case .flashVSR:
      guard let files = FlashVSRFiles.installed(upscale.variant) else { throw FlashVSRFiles.Failure.missing }
      upscaler = FlashVSRUpscaler(files: files, width: size.width, height: size.height)
    case .recaVSR:
      let files = try ReCaVSRFiles.forJob(upscale.weights)
      upscaler = ReCaVSRUpscaler(files: files, width: size.width, height: size.height)
    case .seedVR2:
      // An export has no seed of its own: the same export makes the same frames.
      upscaler = SeedVR2VideoUpscaler(model: upscale.seedVR2Model, width: size.width, height: size.height, seed: 0)
    case .kandinskyVSR:
      guard let scale = ClipUpscale.kandinskyScale(upscale.factor) else { throw ClipVideoError.cantWrite }
      if let problem = ClipUpscale.problem(
        width: width, height: height, scale: upscale.factor, method: .kandinskyVSR, weights: upscale.weights)
      {
        throw KandinskyVSRUpscaler.Failure.cantRun(problem)
      }
      // An export has no seed of its own: the same export makes the same frames.
      upscaler = KandinskyVSRUpscaler(
        files: try KandinskyVSRFiles.forJob(upscale.weights), width: width, height: height, scale: scale, seed: 0)
    case .system, .h3:
      preconditionFailure("\(upscale.method.rawValue) isn't a streaming upscaler")
    }
    let reader = try ComposedFrames(self)
    let writer = try UpscaledVideoWriter(url: url, codec: codec, width: size.width, height: size.height)
    // The frame last read; past the end, the last frame repeats.
    var last: (index: Int, image: CGImage)?
    func frame(_ index: Int) -> CGImage? {
      while (last?.index ?? -1) < index, let (buffer, _) = try? EngineQueueWait.value({ try await reader.next() }) {
        guard let image = buffer.withUnsafeBuffer({ Self.image($0) }) else { return nil }
        last = ((last?.index ?? -1) + 1, image)
      }
      return last?.image
    }
    var count = 0
    let total = Double(max(frameCount, 1))
    do {
      try upscaler.stream(
        count: frameCount, frame: frame, shouldContinue: shouldContinue,
        progress: { if upscaler.reportsProgress { progress($0) } }
      ) { tensor in
        let buffer = try writer.makeBuffer()
        buffer.withUnsafeBuffer { Self.fill($0, with: tensor) }
        let ready = CVReadOnlyPixelBuffer(buffer)
        let time = Self.frameTime(count, framesPerSecond)
        try EngineQueueWait.value { try await writer.append(ready, at: time) }
        count += 1
        if !upscaler.reportsProgress { progress(Double(count) / total) }
      }
      try reader.finish()
      try EngineQueueWait.value { try await writer.finish() }
    } catch {
      writer.cancel()
      throw error
    }
  }

  /// The timeline upscaled on a server: its composed frames go up, its upscaled frames come back in
  /// order and are encoded here. The frames all exist at the server at once, as a clip's do when
  /// it's upscaled, so a long timeline takes memory there.
  func writeUpscaledRemotely(
    to url: URL, codec: VideoCodec, upscale: TimelineUpscale, on backend: RemoteBackend,
    progress: @escaping @Sendable (Double) -> Void
  ) async throws {
    if upscale.method == .h3 { throw H3UpscalerFiles.Failure.notOnServers }
    let total = Double(max(frameCount, 1))
    var hashes: [String] = []
    let reader = try ComposedFrames(self)
    while let (buffer, _) = try await reader.next() {
      try Task.checkCancellation()
      guard let image = buffer.withUnsafeBuffer({ Self.image($0) }), let png = ImageTensor.png(image) else {
        throw ClipVideoError.cantWrite
      }
      let blob = RemoteBlob(png)
      try await backend.uploadFrame(blob)
      hashes.append(blob.hash)
      progress(0.2 * Double(hashes.count) / total)
    }
    try reader.finish()
    let size = upscale.outputSize(width: width, height: height)
    let job = UUID()
    let result = try await backend.upscaledResult(
      frames: hashes, upscale: upscale, width: size.width, height: size.height, job: job
    ) { fraction in progress(0.2 + 0.6 * fraction) }
    let frames = try RemoteResultFile.Reader(url: result)
    let writer = try UpscaledVideoWriter(url: url, codec: codec, width: size.width, height: size.height)
    do {
      for index in 0..<frames.frameCount {
        try Task.checkCancellation()
        let tensor = try frames.frame(index)
        let pixels = try writer.makeBuffer()
        pixels.withUnsafeBuffer { Self.fill($0, with: tensor) }
        try await writer.append(CVReadOnlyPixelBuffer(pixels), at: Self.frameTime(index, framesPerSecond))
        progress(0.8 + 0.2 * Double(index + 1) / Double(frames.frameCount))
      }
      try await writer.finish()
    } catch {
      writer.cancel()
      throw error
    }
    await backend.acknowledge(job: job)
  }

  /// H3: `run` gets the composed frames twice over and gives the restored ones, on the engine's queue
  /// (`GenerationEngine.upscaleWithH3`), and each goes straight into the MP4.
  func writeWithH3(
    to url: URL, codec: VideoCodec, size: (width: Int, height: Int), run: (H3FrameStream) async throws -> Void
  ) async throws {
    let writer = try UpscaledVideoWriter(url: url, codec: codec, width: size.width, height: size.height)
    do {
      let frames = try H3ExportFrames(self, writer: writer)
      try await run(frames)
      try frames.finish()
      try await writer.finish()
    } catch {
      writer.cancel()
      throw error
    }
  }

  /// The timeline's shots: its hard cuts (`runs`), and those inside its clips. Goes through every
  /// composed frame once.
  @concurrent func shots() async throws -> [Range<Int>] {
    let reader = try ComposedFrames(self)
    var cuts = ShotCuts()
    var count = 0
    while count < frameCount, let (buffer, _) = try await reader.next() {
      try Task.checkCancellation()
      cuts.add(buffer.withUnsafeBuffer { Self.thumbnail($0) })
      count += 1
    }
    try reader.finish()
    return ShotCuts.shots(runs, cuts: cuts.cuts)
  }

  private static func thumbnail(_ buffer: CVPixelBuffer) -> [Float] {
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { return [] }
    let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
    return ShotCuts.thumbnail(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer)) { x, y in
      let pixel = base + y * bytesPerRow + x * 4
      return (0.114 * Float(pixel[0]) + 0.587 * Float(pixel[1]) + 0.299 * Float(pixel[2])) / 255
    }
  }

  /// A composed frame as a `[1, height, width, 3]` tensor in [-1, 1].
  fileprivate static func tensor(_ buffer: CVPixelBuffer) -> Tensor<FloatType>? {
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { return nil }
    let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
    let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
    let levels = (0..<256).map { FloatType(Float($0) / 127.5 - 1) }
    var tensor = Tensor<FloatType>(.CPU, .NHWC(1, height, width, 3))
    tensor.withUnsafeMutableBytes { raw in
      let values = raw.bindMemory(to: FloatType.self)
      for y in 0..<height {
        let row = base + y * bytesPerRow
        for x in 0..<width {
          let target = (y * width + x) * 3
          values[target] = levels[Int(row[x * 4 + 2])]
          values[target + 1] = levels[Int(row[x * 4 + 1])]
          values[target + 2] = levels[Int(row[x * 4])]
        }
      }
    }
    return tensor
  }

  /// A composed frame as an image of its own (the reader reuses its buffers).
  private static func image(_ buffer: CVPixelBuffer) -> CGImage? {
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    let height = CVPixelBufferGetHeight(buffer)
    let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
    guard let base = CVPixelBufferGetBaseAddress(buffer),
          let provider = CGDataProvider(data: Data(bytes: base, count: bytesPerRow * height) as CFData)
    else { return nil }
    return CGImage(
      width: CVPixelBufferGetWidth(buffer), height: height, bitsPerComponent: 8, bitsPerPixel: 32,
      bytesPerRow: bytesPerRow, space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGBitmapInfo(
        rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
      provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
  }

  /// Writes a `[1, height, width, 3]` tensor in [-1, 1] into a BGRA buffer of its size.
  fileprivate static func fill(_ buffer: CVPixelBuffer, with tensor: Tensor<FloatType>) {
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
    let width = min(CVPixelBufferGetWidth(buffer), tensor.shape[2])
    let height = min(CVPixelBufferGetHeight(buffer), tensor.shape[1])
    let tensorWidth = tensor.shape[2]
    let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
    func byte(_ value: FloatType) -> UInt8 {
      let scaled: Float = (Float(value) + 1) * 127.5
      return UInt8(max(0, min(255, scaled.rounded())))
    }
    tensor.withUnsafeBytes { raw in
      let values = raw.bindMemory(to: FloatType.self)
      for y in 0..<height {
        let row = (base + y * bytesPerRow).assumingMemoryBound(to: UInt8.self)
        for x in 0..<width {
          let source = (y * tensorWidth + x) * 3
          row[x * 4] = byte(values[source + 2])
          row[x * 4 + 1] = byte(values[source + 1])
          row[x * 4 + 2] = byte(values[source])
          row[x * 4 + 3] = 255
        }
      }
    }
  }

  // MARK: - Sound and putting it together

  /// The soundtrack, mixed as Export mixes it; false when there's none.
  private func writeSound(to url: URL) async throws -> Bool {
    guard try await !composition.loadTracks(withMediaType: .audio).isEmpty,
          let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetAppleM4A)
    else { return false }
    session.audioMix = audioMix
    try await session.export(to: url, as: .m4a)
    return true
  }

  /// The upscaled video with the soundtrack, without encoding either again.
  private func combine(video: URL, sound: URL?, to url: URL, title: String) async throws {
    let combined = AVMutableComposition()
    let videoAsset = AVURLAsset(url: video)
    guard let videoTrack = try await videoAsset.loadTracks(withMediaType: .video).first,
          let track = combined.addMutableTrack(
            withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
    else { throw ClipVideoError.noFrames }
    let videoRange = try await videoTrack.load(.timeRange)
    try track.insertTimeRange(videoRange, of: videoTrack, at: .zero)
    if let sound {
      let soundAsset = AVURLAsset(url: sound)
      if let soundTrack = try await soundAsset.loadTracks(withMediaType: .audio).first,
         let track = combined.addMutableTrack(
           withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
      {
        let range = try await soundTrack.load(.timeRange).intersection(videoRange)
        try track.insertTimeRange(range, of: soundTrack, at: .zero)
      }
    }
    guard
      let session = AVAssetExportSession(asset: combined, presetName: AVAssetExportPresetPassthrough)
    else { throw ClipVideoError.cantWrite }
    let name = AVMutableMetadataItem()
    name.identifier = .iTunesMetadataSongName
    name.value = title as NSString
    session.metadata = [name]
    try? FileManager.default.removeItem(at: url)
    try await session.export(to: url, as: .mp4)
  }
}

/// The timeline's frames as it plays them, in order, as BGRA at its size.
///
/// `@unchecked` because AVFoundation's objects aren't Sendable; one export uses it, a call at a time.
private final nonisolated class ComposedFrames: @unchecked Sendable {
  private typealias Provider = AVAssetReaderOutput.Provider<CMReadySampleBuffer<CMSampleBuffer.DynamicContent>>

  private let reader: AVAssetReader
  private let provider: Provider

  init(_ timeline: TimelineComposition) throws {
    reader = try AVAssetReader(asset: timeline.composition)
    let tracks = timeline.composition.tracks(withMediaType: .video)
    let output = AVAssetReaderVideoCompositionOutput(
      videoTracks: tracks,
      videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)])
    output.videoComposition = timeline.videoComposition
    guard reader.canAdd(output) else { throw ClipVideoError.cantWrite }
    provider = reader.outputProvider(for: output)
    try reader.start()
  }

  /// The next frame and when it plays; nil at the end.
  func next() async throws -> (CVReadOnlyPixelBuffer, CMTime)? {
    guard let sample = try await provider.next(),
          let frame = CMReadySampleBuffer<CVReadOnlyPixelBuffer>(sample)
    else { return nil }
    return (frame.content, frame.presentationTimeStamp)
  }

  func finish() throws {
    if reader.status == .failed { throw reader.error ?? ClipVideoError.cantWrite }
  }
}

/// A timeline's frames for H3, through two readers, since it reads them at two places, and its
/// result, encoded as it comes. The engine's queue uses it, a call at a time.
private final nonisolated class H3ExportFrames: H3FrameStream, @unchecked Sendable {
  /// One pass over the composed frames; past the end, the last frame repeats.
  private final class Pass: @unchecked Sendable {
    let reader: ComposedFrames
    var last: (index: Int, frame: Tensor<FloatType>)?

    init(_ timeline: TimelineComposition) throws { reader = try ComposedFrames(timeline) }

    func frame(_ index: Int) throws -> Tensor<FloatType> {
      let reader = reader
      while (last?.index ?? -1) < index, let (buffer, _) = try EngineQueueWait.value({ try await reader.next() }) {
        var tensor: Tensor<FloatType>?
        buffer.withUnsafeBuffer { tensor = TimelineComposition.tensor($0) }
        guard let tensor else { throw ClipVideoError.noFrames }
        last = ((last?.index ?? -1) + 1, tensor)
      }
      guard let last else { throw ClipVideoError.noFrames }
      return last.frame
    }
  }

  private let framesPerSecond: Double
  private let writer: UpscaledVideoWriter
  private let ahead: Pass
  private let behind: Pass

  init(_ timeline: TimelineComposition, writer: UpscaledVideoWriter) throws {
    framesPerSecond = timeline.framesPerSecond
    self.writer = writer
    ahead = try Pass(timeline)
    behind = try Pass(timeline)
  }

  func frame(_ index: Int) throws -> Tensor<FloatType> { try ahead.frame(index) }
  func sourceFrame(_ index: Int) throws -> Tensor<FloatType> { try behind.frame(index) }

  func write(_ index: Int, _ frame: Tensor<FloatType>) throws {
    let buffer = try writer.makeBuffer()
    buffer.withUnsafeBuffer { TimelineComposition.fill($0, with: frame) }
    let ready = CVReadOnlyPixelBuffer(buffer)
    let time = TimelineComposition.frameTime(index, framesPerSecond)
    let writer = writer
    try EngineQueueWait.value { try await writer.append(ready, at: time) }
  }

  func finish() throws {
    try ahead.reader.finish()
    try behind.reader.finish()
  }
}

/// A silent MP4 at the upscaled size, written a frame at a time.
///
/// `@unchecked` because AVFoundation's objects aren't Sendable; one export uses it, a call at a time.
private final nonisolated class UpscaledVideoWriter: @unchecked Sendable {
  private let writer: AVAssetWriter
  private let receiver: AVAssetWriterInput.PixelBufferReceiver

  init(url: URL, codec: VideoCodec, width: Int, height: Int) throws {
    writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
    let input = AVAssetWriterInput(
      mediaType: .video,
      outputSettings: ClipVideo.videoSettings(codec, width: width, height: height))
    guard writer.canAdd(input) else { throw ClipVideoError.cantWrite }
    var attributes = CVPixelBufferCreationAttributes(
      pixelFormatType: CVPixelFormatType(rawValue: kCVPixelFormatType_32BGRA),
      size: CVImageSize(width: width, height: height))
    attributes.backing = .ioSurface
    receiver = writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: attributes)
    try writer.start()
    writer.startSession(atSourceTime: .zero)
  }

  /// A BGRA buffer to fill with the next frame.
  func makeBuffer() throws -> CVMutablePixelBuffer {
    guard let pool = receiver.pixelBufferPool else { throw writer.error ?? ClipVideoError.cantWrite }
    return try pool.makeMutablePixelBuffer()
  }

  /// Appends a frame, suspending until the encoder takes it.
  func append(_ buffer: CVReadOnlyPixelBuffer, at time: CMTime) async throws {
    try await receiver.append(buffer, with: time)
  }

  func finish() async throws {
    receiver.finish()
    await writer.finishWriting()
    if writer.status != .completed { throw writer.error ?? ClipVideoError.cantWrite }
  }

  func cancel() {
    writer.cancelWriting()
  }
}
