#if os(macOS)
  import AVFoundation
  @preconcurrency import Diffusion
  import Foundation
  @preconcurrency import NNC
  import SwiftUI

  /// H3's part of `--upscale-check` and `--timeline-export-check`:
  ///
  ///   --method h3 --h3-upscaler-folder DIR [--h3-model FILE | --h3-model-menu FILE] [--second-pass off|subtle]
  ///
  /// `--h3-upscaler-folder` is where the converted upscaler is read from and `--h3-download` puts it:
  /// a temporary folder, never the models folder. `--h3-model` is an H3 video model in the models
  /// folders (without it, the sheets' default); `--h3-model-menu` picks it as the sheets' H3 Model menu
  /// does, and uses what a sheet opened afterwards has chosen.
  ///
  ///   Atelier --upscale-check --h3-download --h3-upscaler-folder DIR --project NAME [--stop-once] [--quit]
  ///
  /// downloads and converts it there as the sheets' button does; `--stop-once` stops it partway first,
  /// then starts it again.
  ///
  /// `--scratch-timeline FILE` (with `--timeline-export-check`) makes the timeline to export from FILE,
  /// in a scratch project named `h3-upscale-…`, which is deleted at the end: 24 frames, a hard cut, a
  /// one-frame clip, a hard cut, 24 frames crossfading over 6 into 24 more, all with sound.
  /// `--source-size WxH` resizes them.
  extension Automation {
    /// Points H3's upscaler at `--h3-upscaler-folder`; false after logging why it can't.
    @MainActor static func prepareH3Upscaler(_ model: CreateModel, value: (String) -> String?, log: (String) -> Void) async -> Bool {
      guard let folder = value("--h3-upscaler-folder") else {
        log("FAIL --method h3 needs --h3-upscaler-folder DIR (a temporary folder)")
        return false
      }
      requireScratch([folder], for: "--h3-upscaler-folder")
      H3UpscalerFiles.folderForChecks = URL(fileURLWithPath: folder, isDirectory: true)
      await H3UpscalerDownload.shared.refresh()
      await H3UpscaleModelList.shared.refresh(model.modelFiles)
      return true
    }

    /// `--h3-model` and `--second-pass` as the sheets would settle them, and the model's size.
    @MainActor static func h3Settings(_ model: CreateModel, value: (String) -> String?) -> (settings: H3UpscaleSettings, bytes: Int64) {
      let models = H3UpscaleModelList.shared.models(in: model.modelFiles) ?? []
      if let picked = value("--h3-model-menu") {
        h3SheetControls(model).h3ModelChoice.wrappedValue = picked
        let settings = h3SheetControls(model).h3
        return (settings, models.first { $0.file == settings.model }?.bytes ?? 0)
      }
      let settings = UpscaleControls.h3(
        secondPass: value("--second-pass").flatMap(H3SecondPass.init(rawValue:)) ?? .subtle, model: value("--h3-model") ?? "",
        models: models)
      return (settings, models.first { $0.file == settings.model }?.bytes ?? 0)
    }

    /// The controls as a newly opened sheet has them, with the choices it remembers.
    @MainActor private static func h3SheetControls(_ model: CreateModel) -> UpscaleControls {
      UpscaleControls(
        width: 960, height: 544, method: .constant(.h3), scale: .constant(2), variant: .constant(.turbo), weights: .constant(.full),
        h3SecondPass: AppStorage(wrappedValue: .subtle, UpscaleControls.h3SecondPassKey, store: RunDefaults.store).projectedValue,
        h3Model: AppStorage(wrappedValue: "", UpscaleControls.h3ModelKey, store: RunDefaults.store).projectedValue,
        modelFiles: model.modelFiles, hasModelFiles: model.hasModelFiles)
    }

    /// Whether `name` is a scratch project a check may delete.
    static func isScratchProject(_ name: String) -> Bool {
      ["kis-", "kvsr-", "h3-upscale-"].contains { name.hasPrefix($0) }
    }

    /// Deletes the scratch project `name`, closed first, with its sidecars and media folder.
    @MainActor static func removeScratchProject(_ name: String, model: CreateModel, log: (String) -> Void) async {
      guard isScratchProject(name) else { return }
      if model.history.project.name == name { await model.history.project.close() }
      let file = HistoryStore.url(for: name)
      for suffix in ["", "-wal", "-shm", Media.suffix] { try? FileManager.default.removeItem(atPath: file.path + suffix) }
      log("removed the scratch project \(name)")
    }

    /// `--h3-download`.
    @MainActor static func h3DownloadCheck(stopsOnce: Bool, log: (String) -> Void) async {
      let download = H3UpscalerDownload.shared
      func contents() -> String {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: H3UpscalerFiles.folder.path)) ?? []
        return names.sorted().joined(separator: ", ")
      }
      let started = Date()
      log("needs \(download.remaining) bytes, missing: \(download.missing.map { "\($0)" } ?? "nothing")")
      if stopsOnce {
        download.start()
        while download.phase != nil, download.fraction < 0.2 { try? await Task.sleep(for: .milliseconds(20)) }
        let reached = download.fraction
        download.cancel()
        while download.phase != nil { try? await Task.sleep(for: .milliseconds(20)) }
        let ok = download.missing == .missing && download.failure == nil
        log("\(ok ? "PASS" : "FAIL") stopped at \(Int(reached * 100))%: \(contents())")
      }
      download.start()
      var phases: [H3UpscalerDownload.Phase] = []
      while let phase = download.phase {
        if phases.last != phase { phases.append(phase) }
        try? await Task.sleep(for: .milliseconds(20))
      }
      let whole = contents() == H3UpscalerFiles.convertedName && download.missing != .missing && download.failure == nil
      log("\(whole ? "PASS" : "FAIL") \(phases) in \(String(format: "%.1f", Date().timeIntervalSince(started)))s: \(contents()) \(download.failure ?? "")")
      let before = (try? FileManager.default.attributesOfItem(atPath: H3UpscalerFiles.upscaler.path)[.modificationDate] as? Date) ?? nil
      download.start()
      while download.phase != nil { try? await Task.sleep(for: .milliseconds(20)) }
      let after = (try? FileManager.default.attributesOfItem(atPath: H3UpscalerFiles.upscaler.path)[.modificationDate] as? Date) ?? nil
      log("\(before == after && before != nil ? "PASS" : "FAIL") a second download leaves it alone")
    }

    /// The project file with its write-ahead log.
    static func projectBytes(_ url: URL) -> Int64 {
      ["", "-wal"].reduce(0) { $0 + (H3UpscalerFiles.size(of: URL(fileURLWithPath: url.path + $1)) ?? 0) }
    }

    /// Two channels of a rising tone, `seconds` long, at `rate`.
    nonisolated static func tone(seconds: Double, rate: Int) -> Tensor<Float> {
      let count = Int(seconds * Double(rate))
      var samples = Tensor<Float>(.CPU, .WC(2, count))
      for i in 0..<count {
        let time = Double(i) / Double(rate)
        let value = Float(0.2 * sin(2 * .pi * (220 + 40 * time) * time))
        samples[0, i] = value
        samples[1, i] = -value
      }
      return samples
    }

    /// `--scratch-timeline`'s timeline and its composition.
    @MainActor static func scratchTimeline(_ input: String, model: CreateModel, size: [Int]?) async throws -> (Timeline, TimelineComposition) {
      let lengths = [(0, 24), (30, 1), (60, 30), (120, 30)]
      var clips: [HistoryItem] = []
      for (start, count) in lengths {
        clips.append(try await saveInputClip(input, model: model, start: start, count: count, size: size, withSound: true))
      }
      var timeline = Timeline(name: "Scratch")
      timeline.entries = zip(clips, lengths).map { Timeline.Entry(clip: $0.tensorId, start: 0, end: $1.1) }
      timeline.entries[2].crossfadeFrames = 6
      let layout = TimelineLayout(timeline) { id in clips.first { $0.tensorId == id } }
      var files: [URL] = []
      for segment in layout.segments { files.append(try await model.history.videoFile(for: segment.item)) }
      guard let composition = try await TimelineComposition.make(layout, files: files) else { throw ClipVideoError.noFrames }
      return (timeline, composition)
    }

    /// Checks an exported video: its size, every frame's time, and its sound's length.
    @MainActor static func checkExport(
      _ url: URL, of composition: TimelineComposition, size: (width: Int, height: Int), log: (String) -> Void
    ) async {
      do {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw ClipVideoError.noFrames }
        let natural = try await track.load(.naturalSize)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(
          track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)])
        let provider = reader.outputProvider(for: output)
        try reader.start()
        var times: [Double] = []
        while let sample = try await provider.next() {
          guard let frame = CMReadySampleBuffer<CVReadOnlyPixelBuffer>(sample) else { continue }
          times.append(frame.presentationTimeStamp.seconds)
        }
        let onTime = times.enumerated().allSatisfy { abs($1 - Double($0) / composition.framesPerSecond) < 0.002 }
        let right = Int(natural.width) == size.width && Int(natural.height) == size.height
          && times.count == composition.frameCount && onTime
        log("\(right ? "PASS" : "FAIL") the video is \(Int(natural.width))x\(Int(natural.height)) with \(times.count) frames of \(composition.frameCount), each at its time: \(onTime)")
        let expectsSound = try await !composition.composition.loadTracks(withMediaType: .audio).isEmpty
        let sound = try await asset.loadTracks(withMediaType: .audio).first?.load(.timeRange).duration.seconds
        let length = Double(composition.frameCount) / composition.framesPerSecond
        let soundRight = sound.map { abs($0 - length) < 0.1 && expectsSound } ?? !expectsSound
        log("\(soundRight ? "PASS" : "FAIL") its sound lasts \(sound.map { String(format: "%.3f", $0) } ?? "none")s of \(String(format: "%.3f", length))s")
      } catch {
        log("FAIL reading the export: \(error)")
      }
    }

    typealias Sound = (samples: Tensor<Float>, sampleRate: Int)

    /// Whether the two clips' soundtracks are the same samples.
    @MainActor static func sameSound(_ a: Sound?, _ b: Sound?) -> Bool {
      guard let first = a, let second = b else { return a == nil && b == nil }
      let bytes = (first.samples.withUnsafeBytes { Data($0) }, second.samples.withUnsafeBytes { Data($0) })
      return first.sampleRate == second.sampleRate && bytes.0 == bytes.1
    }

    /// "1.23 GB now, 4.56 GB peak".
    nonisolated static var memoryNote: String {
      let memory = footprint()
      return String(format: "%.2f GB now, %.2f GB peak", Double(memory.now) / 1e9, Double(memory.peak) / 1e9)
    }
  }
#endif
