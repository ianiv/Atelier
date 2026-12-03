#if os(macOS)
  import AVFoundation
  import CoreGraphics
  @preconcurrency import Diffusion
  import Foundation
  import ImageIO
  @preconcurrency import NNC
  import VideoToolbox

  extension Automation {
    /// Checks Kandinsky 6.0 VSR 2.0.
    ///
    /// Downloads only the configs (4.6 KB, not the 17.5 GB of networks) from the pinned commit into
    /// DIR, a temporary folder (anything else is refused, nothing changed; without `--into` it makes
    /// its own), then checks their sizes, that they're the bundle Atelier's constants describe
    /// (`KandinskyVSRConfig.verify`) and what the folder then counts as installed:
    ///
    ///   Atelier --kandinsky-video-check [--download-companions [--into DIR]] [--quit]
    ///
    /// Compares the port with the reference harness's dumps (DUMPS: its `dumps` folder, with
    /// `vsr_manifest.json` and a folder per case E–H), against the float32 `math` reference.
    /// WEIGHTS is a folder laid out as the model page publishes it, only read:
    ///
    ///   Atelier --kandinsky-video-check --reference DUMPS --weights WEIGHTS [--stage geometry|upscaler|dit|kvae-encode|kvae-decode|all]
    ///           [--case E,F] [--attention-workaround on|off] [--kvae-precision encoder16|encoder32,decoder16|decoder32]
    ///           [--eight-bit COPY] [--verbose] [--quit]
    ///
    /// `--eight-bit COPY` (a folder `--make-8bit` wrote): `--stage dit` reads the DiT from the 8-bit
    /// copy (x0 then under 1.5e-2, as accepted for ImageSR's); `--stage all` runs Full and then the
    /// copy, judging the copy above 40 dB against the official run and reporting it against Full.
    ///
    /// `--stage geometry`: each case's padding, base, tile grid and output size against its
    /// manifest; the ×2.25 bilinear pre-upscale (exact bytes) and the padded pixels against the
    /// dumped ones; π-Flow's two calls (σ, timestep, substeps) against the dumped schedule.
    ///
    /// `--stage upscaler`: the latent upscaler (×2 or ×4 by the case) on each tile's dumped source
    /// latent: every dumped stage (stem, blocks, upsamples) and the output under 1e-2 relative L2.
    ///
    /// `--stage kvae-encode`: the streaming encoder (one frame, then 4 at a time) on each case's
    /// dumped padded pixels: every dumped level (cut to the harness's crop) and the latent's mean
    /// under 1e-2 relative L2.
    ///
    /// `--stage kvae-decode`: the streaming decoder (one latent at a time) on each tile's dumped x0:
    /// every dumped level, the raw output under 1e-2, the decoded tile above 40 dB as floats and as
    /// the reference's truncated bytes.
    ///
    /// `--stage all`: the whole upscaler (`KandinskyVSRUpscaler`) on each case's source clip, fed the
    /// dumped noise: its frames (the reference's bytes: decoded tiles and the stitched frame both
    /// truncated) above 38 dB against the math reference's and the official run's.
    ///
    /// `--stage dit`: the RoPE table and both calls' conditioning (time embedding, block and head
    /// modulation), then per tile the start latent from the dumped upscaled latent and ε, both
    /// DiT calls chained with π-Flow's closed form between them: each call's velocity grids, x after
    /// it and x0 under 1e-2 relative L2, no inf, NaN or all-zero output; the dumped blocks (0, 1,
    /// 15, 31) and block 0's insides are reported. Call 1 runs again on the dumped input, so its
    /// velocity is judged without call 0's error too. `--attention-workaround on` turns MFA's Neural
    /// Accelerator path off (`ReCaVSRConfig.withAttentionWorkaround`; off, the fast path, by default
    /// as `KandinskyVSRTransformer.attentionWorkaroundByDefault`).
    ///
    /// Upscales a real clip (FRAMES frames from START, optionally shrunk to WxH first), printing
    /// seconds per stage and per window, peak memory and the frame-to-frame change around each
    /// window crossfade next to the source's (a seam would show as a jump there), and with `--out
    /// DIR` (a temporary folder) writes the result as an H.264 file and PNGs of the crossfade's
    /// first and last frames:
    ///
    ///   Atelier --kandinsky-video-check --input FILE --weights WEIGHTS [--frames 145] [--start 0] [--scale 2|4|2.25]
    ///           [--source-size WxH] [--encoder-segment 4…120] [--seed N] [--break-first-decode] [--eight-bit COPY]
    ///           [--out DIR] [--quit]
    ///
    /// `--break-first-decode` treats the first decoded tile as broken, so the decoder's float32
    /// fallback runs (the run then continues in float32).
    ///
    /// Times the decoder alone on a tile of FRAMES frames (random latents):
    ///
    ///   Atelier --kandinsky-video-check --bench --network decoder --weights WEIGHTS [--frames 121] [--latent 32x48]
    ///
    /// Times both DiT calls on one tile of FRAMES frames (default 121: 31 latents) of H × W
    /// latents (default 32×48, a 512×768 base), on random input, REPEATS times (the first, cold,
    /// apart), printing seconds per call and peak memory. Take timings on a Release build:
    ///
    ///   Atelier --kandinsky-video-check --bench --weights WEIGHTS [--frames 121] [--latent 32x48] [--repeats 3]
    ///           [--attention-workaround on|off] [--eight-bit COPY] [--quit]
    ///
    /// Makes the 8-bit copy (`KandinskyVSRQuantizer`) of WEIGHTS (only read) in DIR, a temporary
    /// folder, with the configs copied beside it, then checks what it holds (every tensor the
    /// networks run, exactly the DiT's block matrices 8-bit SH, nothing else) and that WEIGHTS is
    /// untouched; `--stop-after N` stops after N tensors (run again to resume):
    ///
    ///   Atelier --kandinsky-video-check --make-8bit --weights WEIGHTS --into DIR [--stop-after N] [--quit]
    ///
    /// Never touches the models folder.
    static func kandinskyVideoCheck() {
      let args = CommandLine.arguments
      let value: @Sendable (String) -> String? = { name in
        guard let index = args.firstIndex(of: name), index + 1 < args.count else { return nil }
        return args[index + 1]
      }
      let started = Date()
      let log: @Sendable (String) -> Void = { message in
        print(String(format: "[%7.2fs] ", Date().timeIntervalSince(started)) + message)
        fflush(stdout)
      }
      let finish: @Sendable () -> Void = {
        if args.contains("--quit") { Task { @MainActor in AppLifecycle.quit() } }
      }
      let attentionWorkaround = value("--attention-workaround").map { $0 != "off" }
        ?? KandinskyVSRTransformer.attentionWorkaroundByDefault
      // `--eight-bit DIR`: the 8-bit copy in DIR (a folder `--make-8bit` wrote).
      let eightBit = value("--eight-bit").map { URL(fileURLWithPath: $0, isDirectory: true) }
      if args.contains("--make-8bit") {
        guard let weights = value("--weights"), let into = value("--into") else {
          log("FAIL --kandinsky-video-check --make-8bit: pass --weights DIR (only read) and --into DIR (a temporary folder)")
          return finish()
        }
        requireScratch([into], for: "--kandinsky-video-check --make-8bit")
        return makeVideoEightBit(
          from: URL(fileURLWithPath: weights, isDirectory: true), into: URL(fileURLWithPath: into, isDirectory: true),
          stopAfter: value("--stop-after").flatMap(Int.init), log: log, finish: finish)
      }
      if args.contains("--bench") {
        guard let weights = value("--weights") else {
          log("FAIL --kandinsky-video-check --bench: pass --weights DIR (the published files, only read)")
          return finish()
        }
        let root = URL(fileURLWithPath: weights, isDirectory: true)
        guard KandinskyVSRFiles.missing(.full, in: root) == nil else {
          log("FAIL \(weights) doesn't hold the published Kandinsky VSR files")
          return finish()
        }
        let latent = (value("--latent") ?? "32x48").split(separator: "x").compactMap { Int($0) }
        guard latent.count == 2 else {
          log("FAIL --latent takes HxW in latents, e.g. 32x48")
          return finish()
        }
        let frames = value("--frames").flatMap(Int.init) ?? KandinskyVSRConfig.windowFrames
        let repeats = max(1, value("--repeats").flatMap(Int.init) ?? 3)
        if value("--network") == "encoder" {
          DispatchQueue.global(qos: .userInitiated).async {
            do {
              try KandinskyVSRReferenceCheck.benchEncoder(
                files: KandinskyVSRFiles(root: root, weights: .full), height: latent[0] * 16, width: latent[1] * 16,
                segment: value("--encoder-segment").flatMap(Int.init) ?? 4, repeats: repeats, log: log)
            } catch {
              log("FAIL \(error.localizedDescription)")
            }
            finish()
          }
          return
        }
        if value("--network") == "decoder" {
          DispatchQueue.global(qos: .userInitiated).async {
            do {
              try KandinskyVSRReferenceCheck.benchDecoder(
                files: KandinskyVSRFiles(root: root, weights: .full), frames: frames, height: latent[0], width: latent[1],
                repeats: repeats, half: !(value("--kvae-precision") ?? "").contains("decoder32"), flush: value("--flush") ?? "", log: log)
            } catch {
              log("FAIL \(error.localizedDescription)")
            }
            finish()
          }
          return
        }
        DispatchQueue.global(qos: .userInitiated).async {
          do {
            try KandinskyVSRReferenceCheck.bench(
              files: eightBit.map { KandinskyVSRFiles(root: $0, weights: .eightBit) } ?? KandinskyVSRFiles(root: root, weights: .full),
              frames: frames, height: latent[0], width: latent[1],
              repeats: repeats, attentionWorkaround: attentionWorkaround, log: log)
          } catch {
            log("FAIL \(error.localizedDescription)")
          }
          finish()
        }
        return
      }
      if let input = value("--input") {
        guard let weights = value("--weights") else {
          log("FAIL --kandinsky-video-check --input: pass --weights DIR (the published files, only read)")
          return finish()
        }
        let root = URL(fileURLWithPath: weights, isDirectory: true)
        guard KandinskyVSRFiles.missing(.full, in: root) == nil else {
          log("FAIL \(weights) doesn't hold the published Kandinsky VSR files")
          return finish()
        }
        let out = value("--out")
        if let out { requireScratch([out], for: "--kandinsky-video-check --input --out") }
        let scale: KandinskyVSRSchedule.Scale =
          switch value("--scale") {
          case "4": .four
          case "2.25": .twoAndAQuarter
          default: .two
          }
        return kandinskyVideoRun(
          files: eightBit.map { KandinskyVSRFiles(root: $0, weights: .eightBit) } ?? KandinskyVSRFiles(root: root, weights: .full), input: input, frames: value("--frames").flatMap(Int.init) ?? 145,
          start: value("--start").flatMap(Int.init) ?? 0, scale: scale,
          sourceSize: value("--source-size")?.split(separator: "x").compactMap { Int($0) },
          encoderSegment: value("--encoder-segment").flatMap(Int.init), seed: value("--seed").flatMap(UInt64.init) ?? 0,
          breaksFirstDecode: args.contains("--break-first-decode"), out: out, log: log, finish: finish)
      }
      if let reference = value("--reference") {
        guard let weights = value("--weights") else {
          log("FAIL --kandinsky-video-check --reference: pass --weights DIR (the published files, only read)")
          return finish()
        }
        let root = URL(fileURLWithPath: weights, isDirectory: true)
        guard KandinskyVSRFiles.missing(.full, in: root) == nil else {
          log("FAIL \(weights) doesn't hold the published Kandinsky VSR files")
          return finish()
        }
        var check = KandinskyVSRReferenceCheck(
          files: KandinskyVSRFiles(root: root, weights: .full), directory: URL(fileURLWithPath: reference, isDirectory: true),
          stage: value("--stage") ?? "geometry", cases: value("--case")?.split(separator: ",").map(String.init),
          attentionWorkaround: attentionWorkaround, eightBit: eightBit, verbose: args.contains("--verbose"), log: log)
        let precision = value("--kvae-precision") ?? ""
        if precision.contains("encoder16") { check.encoderInHalf = true }
        if precision.contains("encoder32") { check.encoderInHalf = false }
        if precision.contains("decoder16") { check.decoderInHalf = true }
        if precision.contains("decoder32") { check.decoderInHalf = false }
        DispatchQueue.global(qos: .userInitiated).async {
          do {
            try check.run()
          } catch {
            log("FAIL \(error.localizedDescription)")
          }
          finish()
        }
        return
      }
      let into: String
      if let folder = value("--into") {
        requireScratch([folder], for: "--kandinsky-video-check --download-companions")
        into = folder
      } else {
        do {
          into = try ScratchFolders.make("--kandinsky-video-check").path
        } catch {
          log("FAIL --kandinsky-video-check: couldn't make a temporary folder: \(error.localizedDescription)")
          return finish()
        }
      }
      downloadVideoCompanions(into: URL(fileURLWithPath: into, isDirectory: true), log: log, finish: finish)
    }

    /// `--make-8bit`: the 8-bit copy of the published networks in `weights` (only read) into `root`, a
    /// temporary folder, with the configs copied beside it so the folder counts as installed 8-bit.
    /// `--stop-after N` stops after N tensors (run again to resume).
    nonisolated static func makeVideoEightBit(
      from weights: URL, into root: URL, stopAfter: Int?, log: @escaping @Sendable (String) -> Void,
      finish: @escaping @Sendable () -> Void
    ) {
      DispatchQueue.global(qos: .userInitiated).async {
        defer { finish() }
        var failed = false
        func check(_ ok: Bool, _ message: String) {
          if !ok { failed = true }
          log((ok ? "PASS " : "FAIL ") + message)
        }
        do {
          guard KandinskyVSRFiles.missing(.full, in: weights) == nil else {
            log("FAIL \(weights.path) doesn't hold the published Kandinsky VSR files")
            return
          }
          let manager = FileManager.default
          for file in KandinskyVSRFiles.companions {
            let link = root.appending(path: file.path)
            try manager.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !manager.fileExists(atPath: link.path) { try manager.copyItem(at: weights.appending(path: file.path), to: link) }
          }
          let sourceBytes = KandinskyVSRQuantizer.sourceBytes(weights)
          let destination = root.appending(path: KandinskyVSRFiles.eightBitName)
          let part = destination.path + ".part"
          var already = 0
          if manager.fileExists(atPath: part) {
            DynamicGraph().openStore(part, flags: .readOnly) { already = $0.keys.count }
          }
          log("making the 8-bit copy in \(root.path)" + (already > 0 ? ", resuming a .part with \(already) entries" : ""))
          let started = Date()
          var asked = 0
          var reported = -1
          let done = try KandinskyVSRQuantizer.quantize(
            from: weights, into: destination,
            progress: { fraction in
              let percent = Int(fraction * 100)
              if percent / 10 > reported / 10 {
                reported = percent
                log("copy \(percent)%")
              }
            },
            shouldContinue: {
              asked += 1
              return stopAfter.map { asked <= $0 } ?? true
            })
          let seconds = Date().timeIntervalSince(started)
          guard done else {
            check(manager.fileExists(atPath: part), String(format: "stopped after %d tensors in %.1fs, the .part kept", stopAfter ?? 0, seconds))
            check(!manager.fileExists(atPath: destination.path), "no finished copy yet")
            return
          }
          let bytes = ((try? manager.attributesOfItem(atPath: destination.path)[.size] as? Int64) ?? nil) ?? 0
          log(String(format: "copy written in %.1fs: %lld bytes (the published networks: %lld)", seconds, bytes, sourceBytes))
          check(!manager.fileExists(atPath: part), "the .part was renamed into place")
          let names = try KandinskyVSRQuantizer.open(weights).map(\.name)
          var missing: [String] = []
          var wrongKind: [String] = []
          var notRotated: [String] = []
          var extra: [String] = []
          DynamicGraph().openStore(destination.path, flags: .readOnly) { store in
            let keys = Set(store.keys)
            for name in names {
              guard keys.contains(name) else {
                missing.append(name)
                continue
              }
              guard let codec = store.codec(for: name) else { continue }
              let eightBit = codec.contains(.i8x)
              if eightBit != KandinskyVSRQuantizer.isEightBit(name) { wrongKind.append(name) }
              guard eightBit else { continue }
              autoreleasepool {
                if KandinskyImageSRQuantizer.storedInt8(name, in: store)?.rotated != true { notRotated.append(name) }
              }
            }
            extra = keys.subtracting(names).subtracting([KandinskyVSRQuantizer.sourceKey]).sorted()
          }
          let eightBitCount = names.filter(KandinskyVSRQuantizer.isEightBit).count
          check(missing.isEmpty, "every tensor the networks run is in the copy (\(names.count)); missing \(missing.prefix(3))")
          check(eightBitCount == 6 * KandinskyVSRConfig.layers && wrongKind.isEmpty, "exactly the DiT's \(eightBitCount) block matrices are 8-bit; wrong: \(wrongKind.prefix(3))")
          check(notRotated.isEmpty, "the 8-bit matrices are 8-bit SH (rotated by H256); not: \(notRotated.prefix(3))")
          check(extra.isEmpty, "nothing else is in the copy; extra: \(extra.prefix(3))")
          check(
            !names.contains { $0.hasPrefix("_models.0.input_proj.") || $0.contains("mid_output_head") },
            "the upscaler's unused ×4 trunk copy and training heads are left out")
          check(KandinskyVSRQuantizer.sourceBytes(weights) == sourceBytes, "the published networks are untouched (\(sourceBytes) bytes)")
          check(KandinskyVSRFiles.missing(.eightBit, in: root) == nil, "\(root.path) counts as installed 8-bit")
          log(failed ? "FAIL --kandinsky-video-check --make-8bit" : "PASS --kandinsky-video-check --make-8bit")
        } catch {
          log("FAIL \(error.localizedDescription)")
        }
      }
    }

    /// Up to `limit` frames of the video at `input` from frame `start`, shrunk (or stretched) to
    /// `size` (`[width, height]`) when given, with the file's frame rate.
    nonisolated static func readVideoFrames(_ input: String, start: Int, limit: Int, size: [Int]?) throws -> (
      images: [CGImage], framesPerSecond: Double
    ) {
      let asset = AVURLAsset(url: URL(fileURLWithPath: input))
      let reader = try AVAssetReader(asset: asset)
      let semaphore = DispatchSemaphore(value: 0)
      nonisolated(unsafe) var track: AVAssetTrack?
      nonisolated(unsafe) var fps: Double = 24
      Task {
        track = try? await asset.loadTracks(withMediaType: .video).first
        if let track, let rate = try? await track.load(.nominalFrameRate) { fps = Double(rate) }
        semaphore.signal()
      }
      semaphore.wait()
      guard let track else { throw ClipVideoError.noFrames }
      let output = AVAssetReaderTrackOutput(
        track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)])
      reader.add(output)
      reader.startReading()
      var images: [CGImage] = []
      var skipped = 0
      while images.count < limit, let sample = output.copyNextSampleBuffer(), let buffer = sample.imageBuffer {
        if skipped < start {
          skipped += 1
          continue
        }
        var image: CGImage?
        VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &image)
        guard var image else { continue }
        if let size, size.count == 2,
          let context = CGContext(
            data: nil, width: size[0], height: size[1], bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        {
          context.interpolationQuality = .high
          context.draw(image, in: CGRect(x: 0, y: 0, width: size[0], height: size[1]))
          if let small = context.makeImage() { image = small }
        }
        images.append(image)
      }
      reader.cancelReading()
      return (images, fps)
    }

    /// `--input`: a real clip through `KandinskyVSRUpscaler`, timed, with the crossfades' seam check.
    nonisolated static func kandinskyVideoRun(
      files: KandinskyVSRFiles, input: String, frames limit: Int, start: Int, scale: KandinskyVSRSchedule.Scale,
      sourceSize: [Int]?, encoderSegment: Int? = nil, seed: UInt64 = 0, breaksFirstDecode: Bool = false, out: String?,
      log: @escaping @Sendable (String) -> Void,
      finish: @escaping @Sendable () -> Void
    ) {
      DispatchQueue.global(qos: .userInitiated).async {
        defer { if out == nil { finish() } }
        do {
          let (read, fps) = try readVideoFrames(input, start: start, limit: limit, size: sourceSize)
          let sources = read.compactMap(FlashVSRImages.rgb)
          guard let first = sources.first else { throw ClipVideoError.noFrames }
          let size = KandinskyVSRUpscaler.outputSize(width: first.width, height: first.height, scale: scale)
          let windows = KandinskyVSRSchedule.windows(frames: sources.count)
          let geometry = KandinskyVSRSchedule.geometry(width: first.width, height: first.height, scale: scale)
          log(
            "\(sources.count) frames from \(start) at \(first.width)x\(first.height) (\(String(format: "%.2f", fps)) fps) -> \(size.width)x\(size.height), "
              + "\(windows.count) windows (starts \(windows.map(\.start))), \(geometry.tileCount) tiles of \(geometry.tile.width)x\(geometry.tile.height)")
          var upscaler = KandinskyVSRUpscaler(files: files, width: first.width, height: first.height, scale: scale, seed: seed)
          upscaler.breaksFirstDecode = breaksFirstDecode
          if let limit = encoderSegment { upscaler.encoderSegmentLimit = limit }
          var timings: [String: Double] = [:]
          var images: [CGImage] = []
          var outputDiffs: [Double] = []
          // Memory at rest after each window (`w<N> end`).
          var rests: [Double] = []
          var previous: [Float]?
          let started = Date()
          var upscaleStarted = Date()
          var tileStarted = Date()
          try upscaler.run(
            count: sources.count, frame: { sources[$0] },
            progress: { phase, done, total in
              let memory = footprint()
              if phase == .upscaling, done == 0 {
                upscaleStarted = Date()
                log(
                  String(
                    format: "loaded in %.1fs, memory %.1f GB (peak %.1f GB)", Date().timeIntervalSince(started),
                    Double(memory.now) / 1e9, Double(memory.peak) / 1e9))
              } else if phase == .upscaling {
                log(
                  String(
                    format: "tile %d/%d in %.1fs, memory %.1f GB (peak %.1f GB)", done, total, Date().timeIntervalSince(tileStarted),
                    Double(memory.now) / 1e9, Double(memory.peak) / 1e9))
              }
              tileStarted = Date()
            }, shouldContinue: { true }, timing: { timings[$0, default: 0] += $1 },
            passFinished: { pass in
              let memory = footprint()
              if pass.hasSuffix(" end") { rests.append(Double(memory.now) / 1e9) }
              log(String(format: "%@ pass done: memory %.1f GB, peak so far %.1f GB", pass, Double(memory.now) / 1e9, Double(memory.peak) / 1e9))
            }
          ) { tensor in
            let values = tensor.withUnsafeBytes { Array($0.bindMemory(to: FloatType.self)).map(Float.init) }
            if let previous {
              var sum = 0.0
              for i in 0..<values.count { sum += Double(abs(values[i] - previous[i])) }
              outputDiffs.append(sum / Double(values.count) / 2)
            } else {
              outputDiffs.append(0)
            }
            previous = values
            if out != nil, let image = ImageTensor.cgImage(from: tensor) { images.append(image) }
          }
          let seconds = Date().timeIntervalSince(upscaleStarted)
          // Nothing may pile up from window to window: at rest after every window but the last
          // (which keeps no overlap), within 0.5 GB of after the first. Kept output frames (`--out`)
          // would count, so this is judged only without it.
          if rests.count >= 3 {
            let growth = rests.dropLast().map { $0 - rests[0] }.max() ?? 0
            log(
              String(
                format: "%@ memory at rest after windows %@ GB: grows %.2f GB (needs <= 0.5)%@",
                out == nil ? (growth <= 0.5 ? "PASS" : "FAIL") : "(not judged with --out)",
                rests.map { String(format: "%.2f", $0) }.joined(separator: ", "), growth, ""))
          }
          log(
            String(
              format: "PASS %d frames in %.1fs after loading (%.2fs a frame; %@), peak memory %.1f GB", outputDiffs.count, seconds,
              seconds / Double(max(outputDiffs.count, 1)),
              timings.sorted { $0.key < $1.key }.map { String(format: "%@ %.1fs", $0.key, $0.value) }.joined(separator: ", "),
              Double(peakFootprint()) / 1e9))
          // The seam check: frame-to-frame change (mean absolute, 0…1) of the output and the source
          // around each crossfade's first and last frame, against the clip's median.
          var sourceDiffs: [Double] = [0]
          for i in 1..<sources.count {
            var sum = 0.0
            for j in 0..<sources[i].pixels.count { sum += Double(abs(Int(sources[i].pixels[j]) - Int(sources[i - 1].pixels[j]))) }
            sourceDiffs.append(sum / Double(sources[i].pixels.count) / 255)
          }
          let changes = outputDiffs.dropFirst().sorted()
          let median = changes.isEmpty ? 0 : changes[(changes.count - 1) / 2]
          for (a, b) in zip(windows, windows.dropFirst()) {
            for edge in [b.start, a.end] {
              let frames = max(1, edge - 2)...min(sources.count - 1, edge + 1)
              log(
                "crossfade [\(b.start), \(a.end)) edge \(edge): output change "
                  + frames.map { String(format: "%d:%.4f", $0, outputDiffs[$0]) }.joined(separator: " ")
                  + " | source " + frames.map { String(format: "%.4f", sourceDiffs[$0]) }.joined(separator: " ")
                  + String(format: " | clip median output change %.4f", median))
            }
          }
          guard let out else { return }
          let directory = URL(fileURLWithPath: out, isDirectory: true)
          try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
          for edge in zip(windows, windows.dropFirst()).flatMap({ [$1.start - 1, $1.start, $0.end - 1, $0.end] }) where edge >= 0 && edge < images.count {
            let url = directory.appending(path: String(format: "frame-%04d.png", edge))
            if let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) {
              CGImageDestinationAddImage(destination, images[edge], nil)
              CGImageDestinationFinalize(destination)
            }
          }
          let url = directory.appending(path: "kandinsky-vsr-\(size.width)x\(size.height)-\(images.count)f.mp4")
          let written = images
          Task {
            do {
              try await ClipVideo.write(
                to: url, count: written.count, frame: { written[$0] }, framesPerSecond: fps, audio: nil, audioSampleRate: 0,
                codec: .h264, metadata: nil)
              log("exported \(url.path)")
            } catch {
              log("FAIL export \(error)")
            }
            finish()
          }
        } catch {
          log("FAIL \(error.localizedDescription)")
          if out != nil { finish() }
        }
      }
    }

    /// `--download-companions`: the configs into `root`, a temporary folder.
    private static func downloadVideoCompanions(
      into root: URL, log: @escaping @Sendable (String) -> Void, finish: @escaping @Sendable () -> Void
    ) {
      Task { @MainActor in
        var failed = false
        @MainActor func check(_ ok: Bool, _ message: String) {
          if !ok { failed = true }
          log((ok ? "PASS " : "FAIL ") + message)
        }
        let files = KandinskyVSRFiles.companions
        log("downloading \(files.count) files (\(KandinskyVSRFiles.companionBytes) bytes) at \(KandinskyVSRFiles.revision) into \(root.path)")
        do {
          try await KandinskyVSRDownload.download(files, into: root) { _ in }
          for file in files {
            check(KandinskyVSRFiles.present(file, in: root), "\(file.path) is \(file.bytes) bytes")
          }
          check(!KandinskyVSRFiles.networksDownloaded(in: root), "no network was downloaded")
          do {
            try KandinskyVSRConfig.verify(in: root)
            check(true, "configs match Atelier's constants (1792 wide, 32 blocks, 28 heads, 10 grids, π-Flow 2 calls, KVAE scale 0.910344)")
          } catch {
            check(false, error.localizedDescription)
          }
          check(KandinskyVSRFiles.missing(.full, in: root) == .missing, "Full still needs the networks")
          check(KandinskyVSRFiles.missing(.eightBit, in: root) == .missingEightBit, "8-bit still needs the 8-bit copy")
          check(
            Set(KandinskyVSRFiles.downloads(for: .full, in: root).suffix(3).map(\.path)) == KandinskyVSRFiles.networkNames,
            "Download fetches the networks last")
          check(KandinskyVSRFiles.runsHere, "runs on this Mac")
          log(failed ? "FAIL --kandinsky-video-check --download-companions" : "PASS --kandinsky-video-check --download-companions")
        } catch {
          log("FAIL couldn't download: \(error.localizedDescription)")
        }
        finish()
      }
    }
  }

  /// The comparison `--kandinsky-video-check --reference` runs, against the harness's float32
  /// `math` dumps (per-layer tolerances; the `official` run is only compared end to end).
  nonisolated struct KandinskyVSRReferenceCheck {
    var files: KandinskyVSRFiles
    var directory: URL
    var stage: String
    var cases: [String]?
    /// MFA attention's Neural Accelerator path off (`ReCaVSRConfig.withAttentionWorkaround`).
    var attentionWorkaround: Bool
    /// The 8-bit copy's folder: `--stage dit` reads the DiT from it, `--stage all` runs it too.
    var eightBit: URL?
    /// Whether the KVAE's encoder and decoder convolutions run in half precision.
    var encoderInHalf = KandinskyVSRKVAE.encoderInHalfByDefault
    var decoderInHalf = KandinskyVSRKVAE.decoderInHalfByDefault
    var verbose: Bool
    var log: @Sendable (String) -> Void

    struct Manifest: Decodable {
      struct Call: Decodable {
        var sigma_src: Double
        var t: Double
      }

      var clip: String
      var frames: Int
      var scale: Double
      var source_hw: [Int]
      var padded_hw: [Int]
      var pad_mode: String?
      var base_hw: [Int]
      var lr_tile_hw: [Int]
      var tops: [Int]
      var lefts: [Int]
      var pre_upscale: Double
      var out_hw: [Int]
      var schedule: [Call]
      var tensors: [Entry]

      struct Entry: Decodable {
        var file: String
        var name: String
        var shape: [Int]
        /// "frames 0-4, rows 0-127, cols 0-127" when the harness kept only that much.
        var crop: String?
        var reference: String
      }

      var scaleChoice: KandinskyVSRSchedule.Scale? {
        switch scale {
        case 2: .two
        case 4: .four
        case 2.25: .twoAndAQuarter
        default: nil
        }
      }
    }

    /// Worst relative L2 per tensor name, and whether anything failed.
    final class Results {
      var worst: [String: (Float, String)] = [:]
      var failed = false
    }

    func run() throws {
      struct Index: Decodable { var cases: [String: Ignored] }
      struct Ignored: Decodable { init(from _: Decoder) throws {} }
      let index = try JSONDecoder().decode(Index.self, from: Data(contentsOf: directory.appending(path: "vsr_manifest.json")))
      let names = cases ?? index.cases.keys.sorted()
      let unknown = names.filter { index.cases[$0] == nil }
      guard unknown.isEmpty, !names.isEmpty else {
        log("FAIL --kandinsky-video-check: no case \(unknown.joined(separator: ", ")) in \(directory.path)")
        return
      }
      try KandinskyVSRConfig.verify(in: files.root)
      let results = Results()
      log("stage \(stage), cases \(names.joined(separator: ", ")), weights \(files.root.path)")
      switch stage {
      case "geometry":
        for name in names { try checkGeometry(case: name, results: results) }
      case "dit":
        try checkDiT(names: names, results: results)
      case "upscaler":
        try checkUpscaler(names: names, results: results)
      case "kvae-encode":
        try checkEncoder(names: names, results: results)
      case "kvae-decode":
        try checkDecoder(names: names, results: results)
      case "all":
        try checkAll(names: names, results: results)
      default:
        log("FAIL unknown --stage \(stage)")
        results.failed = true
      }
      for (name, value) in results.worst.sorted(by: { $0.key < $1.key }) {
        log(String(format: "worst %@ relL2 %.3e (%@)", name, value.0, value.1))
      }
      log(String(format: "peak memory %.2f GB", Double(Automation.peakFootprint()) / 1e9))
      log(results.failed ? "FAIL --kandinsky-video-check --stage \(stage)" : "PASS --kandinsky-video-check --stage \(stage)")
    }

    func manifest(_ name: String) throws -> Manifest {
      try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: directory.appending(path: "\(name)/manifest.json")))
    }

    func expect(_ ok: Bool, _ message: String, _ results: Results) {
      if !ok { results.failed = true }
      if verbose || !ok { log("\(ok ? "ok " : "BAD") \(message)") }
    }

    /// Case `name`'s geometry, pre-upscale, padding and schedule against its manifest and dumps.
    func checkGeometry(case name: String, results: Results) throws {
      let m = try manifest(name)
      guard let scale = m.scaleChoice else {
        log("FAIL \(name): scale \(m.scale) isn't one Atelier runs")
        results.failed = true
        return
      }
      let clip = directory.appending(path: "\(name)/math/clip.safetensors")
      let source = try ReCaVSRReferenceCheck.bytes(clip, name: "source_u8")
      let frames = m.frames
      let frameBytes = source.count / frames
      // The clip's own size (source_hw is after the pre-upscale): source_u8 is [T, H, W, 3].
      guard let shape = m.tensors.first(where: { $0.name == "source_u8" })?.shape, shape.count == 4 else {
        log("FAIL \(name): the manifest has no source_u8")
        results.failed = true
        return
      }
      let (sourceHeight, sourceWidth) = (shape[1], shape[2])
      let g = KandinskyVSRSchedule.geometry(width: sourceWidth, height: sourceHeight, scale: scale)
      let label = "\(name) \(sourceWidth)x\(sourceHeight) at \(scale.factor)x"
      expect(g.enlarged.height == m.source_hw[0] && g.enlarged.width == m.source_hw[1], "\(label): enlarged \(g.enlarged)", results)
      expect(g.padded.height == m.padded_hw[0] && g.padded.width == m.padded_hw[1], "\(label): padded \(g.padded)", results)
      let mode = g.padMode.map { $0 == .reflect ? "reflect" : "replicate" }
      expect(mode == m.pad_mode, "\(label): pad mode \(mode ?? "none") (reference \(m.pad_mode ?? "none"))", results)
      expect(g.base.height == m.base_hw[0] && g.base.width == m.base_hw[1], "\(label): base \(g.base)", results)
      expect(g.tile.height == m.lr_tile_hw[0] && g.tile.width == m.lr_tile_hw[1], "\(label): tile \(g.tile)", results)
      expect(g.tops == m.tops && g.lefts == m.lefts, "\(label): tops \(g.tops) lefts \(g.lefts)", results)
      expect(g.output.height == m.out_hw[0] && g.output.width == m.out_hw[1], "\(label): output \(g.output)", results)

      // The pre-upscale, exact bytes, frame by frame (the dump is TCHW).
      var enlarged = source
      if scale == .twoAndAQuarter {
        let theirs = try ReCaVSRReferenceCheck.bytes(clip, name: "pre_upscaled_u8")
        let plane = g.enlarged.width * g.enlarged.height
        guard theirs.count == frames * 3 * plane, source.count == frames * sourceWidth * sourceHeight * 3 else {
          log("FAIL \(name): pre_upscaled_u8 holds \(theirs.count) bytes, not \(frames)×3×\(g.enlarged.height)×\(g.enlarged.width)")
          results.failed = true
          return
        }
        var differing = 0
        enlarged = []
        for frame in 0..<frames {
          let ours = KandinskyVSRSchedule.bilinear(
            Array(source[(frame * frameBytes)..<((frame + 1) * frameBytes)]), width: sourceWidth, height: sourceHeight,
            outputWidth: g.enlarged.width, outputHeight: g.enlarged.height)
          enlarged += ours
          for p in 0..<plane {
            for c in 0..<3 where ours[p * 3 + c] != theirs[(frame * 3 + c) * plane + p] { differing += 1 }
          }
        }
        expect(differing == 0, "\(name): bilinear pre-upscale, \(differing) of \(frames * plane * 3) bytes differ", results)
      }

      // The padded pixels (TCHW, 0…255 floats).
      let padded = try ReCaVSRCheckpoint(clip, label: "reference").tensor("padded")
      let values = padded.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
      let W = g.padded.width, H = g.padded.height
      let w = g.enlarged.width, h = g.enlarged.height
      let mode2 = g.padMode ?? .replicate
      guard values.count == frames * 3 * H * W, enlarged.count == frames * h * w * 3 else {
        log("FAIL \(name): padded holds \(values.count) values, not \(frames)×3×\(H)×\(W)")
        results.failed = true
        return
      }
      var worst: Float = 0
      for frame in 0..<frames {
        for c in 0..<3 {
          for y in 0..<H {
            let sy = KandinskyVSRSchedule.sourceIndex(y, length: h, mode: mode2)
            for x in 0..<W {
              let sx = KandinskyVSRSchedule.sourceIndex(x, length: w, mode: mode2)
              let ours = Float(enlarged[((frame * h + sy) * w + sx) * 3 + c])
              worst = max(worst, abs(ours - values[((frame * 3 + c) * H + y) * W + x]))
            }
          }
        }
      }
      expect(worst == 0, "\(name): padded pixels max diff \(worst)", results)

      // π-Flow's calls.
      expect(m.schedule.count == KandinskyPiFlow.calls.count, "\(name): \(m.schedule.count) calls in the schedule (Atelier has \(KandinskyPiFlow.calls.count))", results)
      for (call, theirs) in zip(KandinskyPiFlow.calls, m.schedule) {
        expect(
          Double(call.sigma) == theirs.sigma_src && Double(call.timestep) == theirs.t,
          "\(name): call σ \(call.sigma) t \(call.timestep) (reference σ \(theirs.sigma_src) t \(theirs.t))", results)
      }
      log("\(results.failed ? "..." : "ok ") \(label): geometry, \(g.tileCount) tiles, \(frames) frames")
    }

    /// Relative L2 each judged tensor must stay under; the rest are reported.
    static func threshold(_ name: String) -> Float? {
      switch name {
      case "latent", "decoded_raw", "enc_conv_in", "enc_down0", "enc_down1", "enc_down2", "enc_down3", "enc_level4", "enc_mid",
        "enc_conv_out", "dec_conv_in", "dec_mid", "dec_up4", "dec_up3", "dec_up2", "dec_up1", "dec_level0", "dec_conv_out":
        1e-2
      case "lu_stem", "lu_pre", "lu_adapter", "lu_finisher", "lu_up1", "lu_mid", "lu_up", "lu_up2", "lu_post", "lu_out":
        1e-2
      case "start", "call0_v", "call1_v", "call1_v_on_dump", "call0_x_after", "call1_x_after", "x0", "time_embed", "block_mod",
        "head_mod":
        1e-2
      default: nil
      }
    }

    struct Comparison {
      var maxAbs: Float
      var relative: Float
      var nonFinite: Int
    }

    static func compare(_ ours: [Float], _ theirs: [Float]) -> Comparison {
      var maxAbs: Float = 0, diff = 0.0, norm = 0.0
      var nonFinite = 0
      for i in 0..<min(ours.count, theirs.count) {
        let a = ours[i], b = theirs[i]
        if !a.isFinite { nonFinite += 1 }
        let d = abs(a - b)
        maxAbs = max(maxAbs, d)
        diff += Double(d) * Double(d)
        norm += Double(b) * Double(b)
      }
      return Comparison(maxAbs: maxAbs, relative: Float((diff / max(norm, 1e-30)).squareRoot()), nonFinite: nonFinite)
    }

    /// Logs and records one comparison; judged ones fail above their threshold, any one with inf or NaN fails.
    func record(_ name: String, label: String, ours: [Float], theirs: [Float], into results: Results) {
      guard ours.count == theirs.count else {
        log("FAIL \(label).\(name): \(ours.count) values, reference \(theirs.count)")
        results.failed = true
        return
      }
      let c = Self.compare(ours, theirs)
      let key = name.hasPrefix("call0_block") || name.hasPrefix("call1_block") ? String(name.dropFirst(6)) : name
      if c.relative > (results.worst[key]?.0 ?? -1) { results.worst[key] = (c.relative, "\(label).\(name)") }
      // 8-bit SH's DiT: 1.5e-2 (as accepted for ImageSR's).
      let judged = Self.threshold(name).map { eightBit != nil && $0 < 1.5e-2 ? 1.5e-2 : $0 }
      let bad = c.nonFinite > 0 || (judged.map { !(c.relative < $0) } ?? false)
      if bad { results.failed = true }
      if verbose || bad || judged != nil {
        log(
          String(
            format: "%@ %@.%@ maxabs %.4g relL2 %.3e%@%@", bad ? "BAD" : "ok ", label, name, c.maxAbs, c.relative,
            judged == nil ? " (reported)" : "", c.nonFinite > 0 ? " NONFINITE \(c.nonFinite)" : ""))
      }
    }

    static func floats(_ tensor: Tensor<Float>) -> [Float] {
      tensor.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }

    /// The tensor on the CPU as floats.
    static func floats(_ tensor: DynamicGraph.Tensor<Float>) -> [Float] { floats(tensor.rawValue.toCPU()) }

    /// Our velocity `[tokens, 640]` (token (t, y, x), channel grid·64 + c) in the dump's
    /// `[T, 10, H, W, 64]`.
    static func gridMajor(_ v: [Float], frames: Int, height: Int, width: Int) -> [Float] {
      let C = KandinskyVSRConfig.latentChannels, G = KandinskyVSRConfig.grids
      var out = [Float](repeating: 0, count: v.count)
      let plane = height * width
      for t in 0..<frames {
        for p in 0..<plane {
          let token = t * plane + p
          for g in 0..<G {
            for c in 0..<C { out[((t * G + g) * plane + p) * C + c] = v[token * (G * C) + g * C + c] }
          }
        }
      }
      return out
    }

    /// The RoPE table against the harness's angles (`vsr_common.safetensors` `rope_{t,h,w}_angles`).
    func checkRoPE(results: Results) throws {
      let common = try ReCaVSRCheckpoint(directory.appending(path: "vsr_common.safetensors"), label: "reference")
      let frames = 31, height = 32, width = 48
      let table = Self.floats(KandinskyVSRTransformer.ropeTable(frames: frames, height: height, width: width))
      let t = Self.floats(try common.tensor("rope_t_angles"))
      let h = Self.floats(try common.tensor("rope_h_angles"))
      let w = Self.floats(try common.tensor("rope_w_angles"))
      guard t.count >= frames * 8, h.count >= height * 12, w.count >= width * 12 else {
        log("FAIL RoPE dumps hold \(t.count)/\(h.count)/\(w.count) angles, fewer than a 31×32×48 tile needs")
        results.failed = true
        return
      }
      var worst: Float = 0
      for ft in 0..<frames {
        for y in 0..<height {
          for x in 0..<width {
            let token = (ft * height + y) * width + x
            let angles = (0..<8).map { t[ft * 8 + $0] } + (0..<12).map { h[y * 12 + $0] } + (0..<12).map { w[x * 12 + $0] }
            for (pair, angle) in angles.enumerated() {
              worst = max(worst, abs(table[token * 64 + pair * 2] - Foundation.cos(angle)))
              worst = max(worst, abs(table[token * 64 + pair * 2 + 1] - Foundation.sin(angle)))
            }
          }
        }
      }
      expect(worst <= 1e-5, String(format: "RoPE table (31×32×48) max abs %.3g (needs <= 1e-5)", worst), results)
      log(String(format: "ok  RoPE table max abs %.3g", worst))
    }

    /// The conditioning against the harness's (`call{0,1}_{time_embed,block_mod,head_mod}`).
    func checkConditioning(_ transformer: KandinskyVSRTransformer, results: Results) throws {
      let common = try ReCaVSRCheckpoint(directory.appending(path: "vsr_common.safetensors"), label: "reference")
      for call in 0..<2 {
        record("time_embed", label: "call\(call)", ours: transformer.timeEmbeddings[call], theirs: Self.floats(try common.tensor("call\(call)_time_embed")), into: results)
        record("block_mod", label: "call\(call)", ours: transformer.blockModulations[call], theirs: Self.floats(try common.tensor("call\(call)_block_mod")), into: results)
        record("head_mod", label: "call\(call)", ours: transformer.headModulations[call], theirs: Self.floats(try common.tensor("call\(call)_head_mod")), into: results)
      }
    }

    /// The DiT stage: every case's tiles, grouped by token shape (one model per shape).
    func checkDiT(names: [String], results: Results) throws {
      try checkRoPE(results: results)
      var shapes: [[Int]: [(String, Int)]] = [:]
      for name in names {
        let m = try manifest(name)
        let lu = m.tensors.first { $0.name == "lu_out" }?.shape ?? []
        guard lu.count == 4 else { throw ReCaVSRDenoiser.Failure.badCheckpoint("\(name) has no lu_out") }
        let count = m.tops.count * m.lefts.count
        shapes[Array(lu[0..<3]), default: []] += (0..<count).map { (name, $0) }
      }
      let graph = DynamicGraph()
      var checkedConditioning = false
      try graph.withNoGrad {
        for (shape, tiles) in shapes.sorted(by: { $0.key.reduce(1, *) < $1.key.reduce(1, *) }) {
          try ReCaVSRConfig.withAttentionWorkaround(attentionWorkaround) {
            let loadStarted = Date()
            let transformer = try Self.withDiTWeights(files: files, eightBit: eightBit, graph: graph) { source in
              try KandinskyVSRTransformer(
                graph: graph, source: source, frames: shape[0], height: shape[1], width: shape[2], inspect: true)
            }
            log(
              String(
                format: "DiT %d×%d×%d (%d tokens) loaded in %.1fs, memory %.1f GB, attention workaround %@", shape[0], shape[1],
                shape[2], transformer.tokens, Date().timeIntervalSince(loadStarted), Double(Automation.footprint().now) / 1e9,
                attentionWorkaround ? "on" : "off"))
            if !checkedConditioning {
              try checkConditioning(transformer, results: results)
              checkedConditioning = true
            }
            for (name, tile) in tiles {
              try checkTile(case: name, tile: tile, transformer: transformer, graph: graph, results: results)
            }
          }
          graph.garbageCollect()
        }
      }
    }

    /// One tile: the start latent from the dumped upscaled latent and ε, both calls chained (every
    /// dumped block, block 0's insides, v, x after each call, x0), and call 1 again on the dumped
    /// input, so its velocity is judged without call 0's error.
    func checkTile(
      case name: String, tile: Int, transformer: KandinskyVSRTransformer, graph: DynamicGraph, results: Results
    ) throws {
      let label = "\(name).t\(tile)"
      let dump = try ReCaVSRCheckpoint(directory.appending(path: "\(name)/math/tile_\(tile).safetensors"), label: "reference")
      let N = transformer.tokens
      func latent(_ values: [Float]) -> DynamicGraph.Tensor<Float> {
        graph.variable(KandinskyVSRTransformer.tensor(values, [N, KandinskyVSRConfig.latentChannels]).toGPU(0))
      }
      let lu = Self.floats(try dump.tensor("lu_out"))
      let eps = Self.floats(try dump.tensor("eps"))
      guard lu.count == N * KandinskyVSRConfig.latentChannels, eps.count == lu.count else {
        log("FAIL \(label): lu_out/eps hold \(lu.count)/\(eps.count) values, not \(N)×64")
        results.failed = true
        return
      }
      let start = zip(lu, eps).map { KandinskyPiFlow.degrade($0, noise: $1) }
      record("start", label: label, ours: start, theirs: Self.floats(try dump.tensor("start")), into: results)
      let started = Date()
      var x = latent(start)
      var nonFinite = false
      for call in 0..<2 {
        let v = transformer.velocity(x, call: call) { tap, tensor in
          let dumpName = "call\(call)_" + (tap == "block0_v_proj" ? "block0_v" : tap)
          guard dump.contains(dumpName), let theirs = try? dump.tensor(dumpName) else { return }
          let ours = Self.floats(tensor)
          if ours.contains(where: { !$0.isFinite }) { nonFinite = true }
          record(dumpName, label: label, ours: ours, theirs: Self.floats(theirs), into: results)
        }
        let values = Self.floats(v)
        if KandinskyVSRTransformer.looksBroken(v) { nonFinite = true }
        record(
          "call\(call)_v", label: label,
          ours: Self.gridMajor(values, frames: transformer.frames, height: transformer.height, width: transformer.width),
          theirs: Self.floats(try dump.tensor("call\(call)_v")), into: results)
        x = transformer.policy(x, velocity: v, call: call)
        record("call\(call)_x_after", label: label, ours: Self.floats(x), theirs: Self.floats(try dump.tensor("call\(call)_x_after")), into: results)
      }
      record("x0", label: label, ours: Self.floats(x), theirs: Self.floats(try dump.tensor("x0")), into: results)
      let chained = Date().timeIntervalSince(started)
      // Call 1 on the dumped input.
      let v1 = transformer.velocity(latent(Self.floats(try dump.tensor("call1_x_in"))), call: 1)
      record(
        "call1_v_on_dump", label: label,
        ours: Self.gridMajor(Self.floats(v1), frames: transformer.frames, height: transformer.height, width: transformer.width),
        theirs: Self.floats(try dump.tensor("call1_v")), into: results)
      if nonFinite {
        results.failed = true
        log("BAD \(label): inf, NaN or all zeros in the DiT")
      }
      log(String(format: "%@ both calls %.2fs (with taps)", label, chained))
      graph.garbageCollect()
    }

    /// `--bench`: both calls on one real-size tile, timed (the first, cold, apart), with peak memory.
    static func bench(
      files: KandinskyVSRFiles, frames: Int, height: Int, width: Int, repeats: Int, attentionWorkaround: Bool,
      log: @escaping @Sendable (String) -> Void
    ) throws {
      let graph = DynamicGraph()
      let latentFrames = KandinskyVSRSchedule.latentFrames(KandinskyVSRSchedule.paddedFrameCount(frames))
      try graph.withNoGrad {
        try ReCaVSRConfig.withAttentionWorkaround(attentionWorkaround) {
          let loadStarted = Date()
          let transformer = try withDiTWeights(
            files: files, eightBit: files.weights == .eightBit ? files.root : nil, graph: graph
          ) { source in
            try KandinskyVSRTransformer(graph: graph, source: source, frames: latentFrames, height: height, width: width)
          }
          let memory = Automation.footprint()
          log(
            String(
              format: "%d frames → %d latents × %d × %d = %d tokens; loaded in %.1fs, memory %.1f GB (peak %.1f GB), attention workaround %@",
              frames, latentFrames, height, width, transformer.tokens, Date().timeIntervalSince(loadStarted),
              Double(memory.now) / 1e9, Double(memory.peak) / 1e9, attentionWorkaround ? "on" : "off"))
          var generator = SystemRandomNumberGenerator()
          let values = (0..<(transformer.tokens * KandinskyVSRConfig.latentChannels)).map { _ in Float.random(in: -1...1, using: &generator) }
          let start = graph.variable(KandinskyVSRTransformer.tensor(values, [transformer.tokens, KandinskyVSRConfig.latentChannels]).toGPU(0))
          var perCall: [[Double]] = [[], []]
          var broken = false
          for run in 0..<repeats {
            var x = start
            for call in 0..<2 {
              let started = Date()
              let v = transformer.velocity(x, call: call)
              x = transformer.policy(x, velocity: v, call: call)
              let brokenCall = KandinskyVSRTransformer.looksBroken(v)  // waits for the GPU
              broken = broken || brokenCall
              let seconds = Date().timeIntervalSince(started)
              perCall[call].append(seconds)
              let memory = Automation.footprint()
              log(
                String(
                  format: "run %d call %d: %.2fs, memory %.1f GB (peak %.1f GB)%@", run, call, seconds, Double(memory.now) / 1e9,
                  Double(memory.peak) / 1e9, brokenCall ? " BROKEN (inf, NaN or over 1% zeros)" : ""))
            }
            graph.garbageCollect()
          }
          let warm = perCall.map { Array($0.dropFirst()) }
          let mean = warm.map { $0.isEmpty ? 0 : $0.reduce(0, +) / Double($0.count) }
          log(
            String(
              format: "%@ bench %d tokens: call 0 %.2fs, call 1 %.2fs warm (cold %.2f/%.2f); tile %.2fs; peak memory %.1f GB",
              broken ? "FAIL" : "PASS", transformer.tokens, mean[0], mean[1], perCall[0].first ?? 0, perCall[1].first ?? 0, mean[0] + mean[1],
              Double(Automation.peakFootprint()) / 1e9))
        }
      }
    }

    /// A dumped `[C, T, H, W]` tensor's values against ours `[T, H, W, C]`, both as `[C, T, H, W]`,
    /// cut to the harness's crop (the first 5 frames, rows and columns 0–127) when it kept only that.
    static func channelsFirst(_ ours: [Float], frames: Int, height: Int, width: Int, channels: Int, cropped: Bool) -> [Float] {
      let T = cropped ? min(frames, 5) : frames
      let H = cropped ? min(height, 128) : height
      let W = cropped ? min(width, 128) : width
      var out = [Float](repeating: 0, count: channels * T * H * W)
      for c in 0..<channels {
        for t in 0..<T {
          for y in 0..<H {
            for x in 0..<W { out[((c * T + t) * H + y) * W + x] = ours[((t * height + y) * width + x) * channels + c] }
          }
        }
      }
      return out
    }

    /// A dumped `[T, C, H, W]` latent as `[T, H, W, C]`.
    static func framesChannelsLast(_ values: [Float], frames: Int, channels: Int, height: Int, width: Int) -> [Float] {
      var out = [Float](repeating: 0, count: values.count)
      for t in 0..<frames {
        for c in 0..<channels {
          for p in 0..<(height * width) { out[(t * height * width + p) * channels + c] = values[(t * channels + c) * height * width + p] }
        }
      }
      return out
    }

    /// The latent upscaler stage: every case's tiles, one model per (scale, shape).
    func checkUpscaler(names: [String], results: Results) throws {
      var groups: [[Int]: [(String, Int)]] = [:]
      for name in names {
        let m = try manifest(name)
        guard let scale = m.scaleChoice?.tiling, let lr = m.tensors.first(where: { $0.name == "lr_tile" })?.shape,
              lr.count == 4
        else { throw ReCaVSRDenoiser.Failure.badCheckpoint("\(name) has no lr_tile") }
        groups[[scale, lr[0], lr[2], lr[3]], default: []] += (0..<(m.tops.count * m.lefts.count)).map { (name, $0) }
      }
      let graph = DynamicGraph()
      try graph.withNoGrad {
        for (key, tiles) in groups.sorted(by: { $0.key.lexicographicallyPrecedes($1.key) }) {
          let (scale, T, h, w) = (key[0], key[1], key[2], key[3])
          let loadStarted = Date()
          let upscaler = try KandinskyVSRLatentUpscaler(
            graph: graph, source: ReCaVSRCheckpoint(files.latentUpscaler, label: "Kandinsky VSR latent upscaler"), scale: scale,
            frames: T, height: h, width: w, inspect: true)
          log(
            String(
              format: "latent upscaler ×%d %d×%d×%d loaded in %.1fs, memory %.1f GB", scale, T, h, w,
              Date().timeIntervalSince(loadStarted), Double(Automation.footprint().now) / 1e9))
          for (name, tile) in tiles {
            let m = try manifest(name)
            let label = "\(name).t\(tile)"
            let dump = try ReCaVSRCheckpoint(directory.appending(path: "\(name)/math/tile_\(tile).safetensors"), label: "reference")
            let C = KandinskyVSRConfig.latentChannels
            let lr = Self.floats(try dump.tensor("lr_tile"))
            guard lr.count == T * C * h * w else {
              log("FAIL \(label): lr_tile holds \(lr.count) values, not \(T)×64×\(h)×\(w)")
              results.failed = true
              continue
            }
            let input = graph.variable(
              KandinskyVSRTransformer.tensor(Self.framesChannelsLast(lr, frames: T, channels: C, height: h, width: w), [T, h, w, C]).toGPU(0))
            let started = Date()
            var nonFinite = false
            let out = upscaler(input) { tap, tensor in
              guard let entry = m.tensors.first(where: { $0.name == tap && $0.reference == "math_fp32" && $0.file.hasSuffix("tile_\(tile).safetensors") }),
                    let theirs = try? dump.tensor(tap)
              else { return }
              let shape = tensor.shape
              let ours = Self.floats(tensor)
              if ours.contains(where: { !$0.isFinite }) { nonFinite = true }
              self.record(
                tap, label: label,
                ours: Self.channelsFirst(ours, frames: shape[0], height: shape[1], width: shape[2], channels: shape[3], cropped: entry.crop != nil),
                theirs: Self.floats(theirs), into: results)
            }
            let ours = Self.floats(out)
            if ours.contains(where: { !$0.isFinite }) { nonFinite = true }
            record("lu_out", label: label, ours: ours, theirs: Self.floats(try dump.tensor("lu_out")), into: results)
            if nonFinite {
              results.failed = true
              log("BAD \(label): inf or NaN in the latent upscaler")
            }
            log(String(format: "%@ latent upscaler %.2fs (with taps)", label, Date().timeIntervalSince(started)))
            graph.garbageCollect()
          }
        }
      }
    }

    /// Per-segment taps `[T, H, W, C]` gathered along time, up to `limit` frames.
    final class Gathered {
      var values: [String: [Float]] = [:]
      var shapes: [String: [Int]] = [:]

      func add(_ name: String, _ tensor: DynamicGraph.Tensor<Float>, limit: Int = .max) {
        add(name, KandinskyVSRReferenceCheck.floats(tensor), shape: Array(tensor.shape), limit: limit)
      }

      func add(_ name: String, _ floats: [Float], shape: [Int], limit: Int = .max) {
        let have = shapes[name]?[0] ?? 0
        guard have < limit else { return }
        let take = min(shape[0], limit - have)
        let frame = shape[1] * shape[2] * shape[3]
        values[name, default: []] += floats.prefix(take * frame)
        shapes[name] = [have + take, shape[1], shape[2], shape[3]]
      }
    }

    /// Compares every gathered tap that case `name`'s manifest lists in `file`, cut to its crop.
    func compareTaps(_ gathered: Gathered, manifest m: Manifest, file: String, dump: ReCaVSRCheckpoint, label: String, results: Results) throws {
      for (tap, shape) in gathered.shapes.sorted(by: { $0.key < $1.key }) {
        guard let entry = m.tensors.first(where: { $0.name == tap && $0.reference == "math_fp32" && $0.file.hasSuffix(file) }) else { continue }
        let theirs = Self.floats(try dump.tensor(tap))
        let ours = Self.channelsFirst(
          gathered.values[tap] ?? [], frames: shape[0], height: shape[1], width: shape[2], channels: shape[3], cropped: entry.crop != nil)
        guard ours.count == theirs.count else {
          log("BAD \(label).\(tap): \(ours.count) values (\(shape)), reference \(theirs.count) (\(entry.shape)\(entry.crop.map { ", \($0)" } ?? ""))")
          results.failed = true
          continue
        }
        record(tap, label: label, ours: ours, theirs: theirs, into: results)
      }
    }

    /// The KVAE encoder stage: each case's dumped padded pixels through the streaming encoder.
    func checkEncoder(names: [String], results: Results) throws {
      let graph = DynamicGraph()
      try graph.withNoGrad {
        for name in names {
          let m = try manifest(name)
          let clip = try ReCaVSRCheckpoint(directory.appending(path: "\(name)/math/clip.safetensors"), label: "reference")
          let H = m.padded_hw[0], W = m.padded_hw[1], T = m.frames
          let pixels = Self.floats(try clip.tensor("pixel_in"))
          guard pixels.count == 3 * T * H * W else {
            log("FAIL \(name): pixel_in holds \(pixels.count) values, not 3×\(T)×\(H)×\(W)")
            results.failed = true
            continue
          }
          let loadStarted = Date()
          let encoder = try KandinskyVSRKVAE.encoder(
            graph: graph, source: ReCaVSRCheckpoint(files.vae, label: "Kandinsky VSR KVAE"), height: H, width: W,
            half: encoderInHalf, inspect: true)
          log(
            String(
              format: "%@: encoder %dx%d loaded in %.1fs (%@), memory %.1f GB", name, W, H, Date().timeIntervalSince(loadStarted),
              encoderInHalf ? "half" : "float32", Double(Automation.footprint().now) / 1e9))
          let started = Date()
          let gathered = Gathered()
          let plane = H * W
          for segment in KandinskyVSRKVAE.encoderSegments(frames: T) {
            var frames = [Float](repeating: 0, count: segment.count * plane * 3)
            for (i, t) in segment.enumerated() {
              for p in 0..<plane {
                for c in 0..<3 { frames[(i * plane + p) * 3 + c] = pixels[(c * T + t) * plane + p] }
              }
            }
            let input = graph.variable(KandinskyVSRTransformer.tensor(frames, [segment.count, H, W, 3]).toGPU(0))
            let (mean, taps) = encoder(input)
            gathered.add("latent", mean)
            for (tap, tensor) in taps { gathered.add(tap, tensor) }
          }
          let seconds = Date().timeIntervalSince(started)
          // latent is dumped [T', 64, h, w]; ours [T', h, w, 64].
          let shape = gathered.shapes["latent"] ?? [0, 0, 0, 0]
          let latent = Self.framesChannelsLast(
            Self.floats(try clip.tensor("latent")), frames: shape[0], channels: 64, height: shape[1], width: shape[2])
          record("latent", label: name, ours: gathered.values["latent"] ?? [], theirs: latent, into: results)
          gathered.shapes["latent"] = nil
          try compareTaps(gathered, manifest: m, file: "math/clip.safetensors", dump: clip, label: name, results: results)
          log(String(format: "%@: encoded %d frames in %.2fs (with taps)", name, T, seconds))
          graph.garbageCollect()
        }
      }
    }

    /// The KVAE decoder stage: each tile's dumped x0 through the streaming decoder.
    func checkDecoder(names: [String], results: Results) throws {
      let graph = DynamicGraph()
      try graph.withNoGrad {
        var decoders: [[Int]: KandinskyVSRKVAE.Decoder] = [:]
        for name in names {
          let m = try manifest(name)
          for tile in 0..<(m.tops.count * m.lefts.count) {
            let label = "\(name).t\(tile)"
            let dump = try ReCaVSRCheckpoint(directory.appending(path: "\(name)/math/tile_\(tile).safetensors"), label: "reference")
            guard let shape = m.tensors.first(where: { $0.name == "x0" })?.shape, shape.count == 4 else {
              log("FAIL \(label): no x0")
              results.failed = true
              continue
            }
            let (T, h, w) = (shape[0], shape[1], shape[2])
            let key = [h, w]
            if decoders[key] == nil {
              decoders = [:]
              graph.garbageCollect()
              let loadStarted = Date()
              decoders[key] = try KandinskyVSRKVAE.decoder(
                graph: graph, source: ReCaVSRCheckpoint(files.vae, label: "Kandinsky VSR KVAE"), height: h, width: w,
                half: decoderInHalf, inspect: true)
              log(
                String(
                  format: "decoder %dx%d loaded in %.1fs (%@), memory %.1f GB", w, h, Date().timeIntervalSince(loadStarted),
                  decoderInHalf ? "half" : "float32", Double(Automation.footprint().now) / 1e9))
            }
            let decoder = decoders[key]!
            decoder.reset()
            let x0 = Self.floats(try dump.tensor("x0"))
            let C = KandinskyVSRConfig.latentChannels
            guard x0.count == T * h * w * C else {
              log("FAIL \(label): x0 holds \(x0.count) values")
              results.failed = true
              continue
            }
            let started = Date()
            let gathered = Gathered()
            let latentSize = h * w * C
            for t in 0..<T {
              let latent = x0[(t * latentSize)..<((t + 1) * latentSize)].map { $0 / KandinskyVSRConfig.vaeScale }
              let (pixels, frames, taps) = decoder(graph.variable(KandinskyVSRTransformer.tensor(Array(latent), [1, h, w, C]).toGPU(0)))
              gathered.add("decoded_raw", pixels, shape: [frames, 16 * h, 16 * w, 3])
              for (tap, tensor) in taps {
                // All frames, or the first 5 where the harness kept only a crop.
                let cropped = m.tensors.contains { $0.name == tap && $0.file.hasSuffix("tile_\(tile).safetensors") && $0.crop != nil }
                gathered.add(tap, tensor, limit: cropped ? 5 : .max)
              }
            }
            let seconds = Date().timeIntervalSince(started)
            let rawShape = gathered.shapes["decoded_raw"] ?? [0, 0, 0, 0]
            let raw = Self.channelsFirst(
              gathered.values["decoded_raw"] ?? [], frames: rawShape[0], height: rawShape[1], width: rawShape[2], channels: 3,
              cropped: false)
            record("decoded_raw", label: label, ours: raw, theirs: Self.floats(try dump.tensor("decoded_raw")), into: results)
            let decoded = raw.map { min(max(($0 + 1) * 128 / 255, 0), 1) }
            record(
              psnr: KandinskyImageSRReferenceCheck.psnr(decoded, Self.floats(try dump.tensor("decoded"))), kind: "decoded tile",
              label: label, minimum: 40, into: results)
            gathered.shapes["decoded_raw"] = nil
            try compareTaps(gathered, manifest: m, file: "tile_\(tile).safetensors", dump: dump, label: label, results: results)
            if raw.contains(where: { !$0.isFinite }) {
              results.failed = true
              log("BAD \(label): inf or NaN in the decoder")
            }
            log(String(format: "%@: decoded %d latents (%d frames) in %.2fs (with taps)", label, T, rawShape[0], seconds))
            graph.garbageCollect()
          }
        }
      }
    }

    /// Logs and records a PSNR of `kind` that must stay above `minimum`.
    func record(psnr: Double, kind: String, label: String, minimum: Double, into results: Results) {
      let bad = !(psnr > minimum)
      if bad { results.failed = true }
      log(String(format: "%@ %@ %@ PSNR %.2f dB (needs > %.0f)", bad ? "BAD" : "ok ", label, kind, psnr, minimum))
    }

    /// `--bench --network decoder`: the streaming decoder on one tile of random latents.
    static func benchDecoder(
      files: KandinskyVSRFiles, frames: Int, height: Int, width: Int, repeats: Int, half: Bool, flush: String,
      log: @escaping @Sendable (String) -> Void
    ) throws {
      let graph = DynamicGraph()
      let latentFrames = KandinskyVSRSchedule.latentFrames(KandinskyVSRSchedule.paddedFrameCount(frames))
      try graph.withNoGrad {
        let loadStarted = Date()
        let decoder = try KandinskyVSRKVAE.decoder(
          graph: graph, source: ReCaVSRCheckpoint(files.vae, label: "Kandinsky VSR KVAE"), height: height, width: width, half: half)
        var memory = Automation.footprint()
        log(
          String(
            format: "decoder %dx%d latents (%@) loaded in %.1fs, memory %.1f GB (peak %.1f GB)", width, height,
            half ? "half" : "float32", Date().timeIntervalSince(loadStarted), Double(memory.now) / 1e9, Double(memory.peak) / 1e9))
        var generator = SystemRandomNumberGenerator()
        let C = KandinskyVSRConfig.latentChannels
        let latent = graph.variable(
          KandinskyVSRTransformer.tensor((0..<(height * width * C)).map { _ in Float.random(in: -1...1, using: &generator) }, [1, height, width, C]).toGPU(0))
        var seconds: [Double] = []
        for run in 0..<repeats {
          decoder.reset()
          let started = Date()
          var finite = true
          for _ in 0..<latentFrames {
            let (pixels, _, _) = decoder(latent)
            finite = finite && pixels.allSatisfy(\.isFinite)
            // `--flush segment`: the graph's freed buffers back after every segment.
            if flush.contains("segment") { graph.garbageCollect() }
          }
          if flush.contains("tile") { graph.garbageCollect() }
          // `--flush vacuum`: MPSGraph's compiled executables (and their buffers) dropped too.
          if flush.contains("vacuum") { DynamicGraph.vacuum() }
          seconds.append(Date().timeIntervalSince(started))
          log(String(format: "later-segment scratch memory %.2f GB", Double(decoder.memorySize) / 1e9))
          memory = Automation.footprint()
          log(
            String(
              format: "run %d: %d latents (%d frames, %dx%d) in %.2fs, memory %.1f GB (peak %.1f GB)%@", run, latentFrames,
              1 + 4 * (latentFrames - 1), width * 16, height * 16, seconds.last!, Double(memory.now) / 1e9, Double(memory.peak) / 1e9,
              finite ? "" : " NONFINITE"))
          graph.garbageCollect()
        }
        let warm = seconds.dropFirst()
        log(
          String(
            format: "PASS decoder bench: %.2fs a tile warm (cold %.2fs), peak memory %.1f GB",
            warm.isEmpty ? seconds[0] : warm.reduce(0, +) / Double(warm.count), seconds[0], Double(Automation.peakFootprint()) / 1e9))
      }
    }

    /// `--stage all`: the whole upscaler on each case's source clip with the dumped noise.
    func checkAll(names: [String], results: Results) throws {
      for name in names {
        let m = try manifest(name)
        guard let scale = m.scaleChoice, let shape = m.tensors.first(where: { $0.name == "source_u8" })?.shape, shape.count == 4 else {
          log("FAIL \(name): no source_u8")
          results.failed = true
          continue
        }
        let (T, H, W) = (shape[0], shape[1], shape[2])
        let clip = directory.appending(path: "\(name)/math/clip.safetensors")
        let source = try ReCaVSRReferenceCheck.bytes(clip, name: "source_u8")
        guard source.count == T * H * W * 3 else {
          log("FAIL \(name): source_u8 holds \(source.count) bytes")
          results.failed = true
          continue
        }
        var eps: [Int: [Float]] = [:]
        for tile in 0..<(m.tops.count * m.lefts.count) {
          eps[tile] = Self.floats(
            try ReCaVSRCheckpoint(directory.appending(path: "\(name)/math/tile_\(tile).safetensors"), label: "reference").tensor("eps"))
        }
        let frame = H * W * 3
        func upscale(_ files: KandinskyVSRFiles) throws -> [UInt8] {
          // The checks feed the dumped noise, so the seed doesn't matter here.
          var upscaler = KandinskyVSRUpscaler(files: files, width: W, height: H, scale: scale, seed: 0)
          upscaler.attentionWorkaround = attentionWorkaround
          var ours: [UInt8] = []
          var timings: [String: Double] = [:]
          let started = Date()
          try upscaler.run(
            count: T, frame: { i in (Array(source[(i * frame)..<((i + 1) * frame)]), W, H) }, progress: { _, _, _ in },
            shouldContinue: { true }, noise: { _, tile in eps[tile] }, inspect: { _, bytes, _ in ours += bytes },
            timing: { timings[$0, default: 0] += $1 }, output: { _ in })
          log(
            String(
              format: "%@ (%@): %d frames %dx%d at %.2fx in %.1fs (%@)", name, files.weights.rawValue, T, W, H, scale.factor,
              Date().timeIntervalSince(started),
              timings.sorted { $0.key < $1.key }.map { String(format: "%@ %.1fs", $0.key, $0.value) }.joined(separator: ", ")))
          return ours
        }
        let full = try upscale(files)
        let eightBitBytes = try eightBit.map { try upscale(KandinskyVSRFiles(root: $0, weights: .eightBit)) }
        for reference in ["math", "official"] {
          let theirs = try ReCaVSRReferenceCheck.bytes(directory.appending(path: "\(name)/\(reference)/video.safetensors"), name: "video_u8")
          for (label, ours, minimum) in [("", full, 38.0)] + (eightBitBytes.map { [("8-bit ", $0, reference == "official" ? 40.0 : 38.0)] } ?? []) {
            guard theirs.count == ours.count else {
              log("FAIL \(name): \(ours.count) bytes, \(reference) video_u8 \(theirs.count)")
              results.failed = true
              continue
            }
            record(
              psnr: KandinskyImageSRReferenceCheck.psnr(ours.map(Float.init), theirs.map(Float.init), peak: 255),
              kind: "\(label)video vs \(reference)", label: name, minimum: minimum, into: results)
          }
        }
        if let eightBitBytes, eightBitBytes.count == full.count {
          record(
            psnr: KandinskyImageSRReferenceCheck.psnr(eightBitBytes.map(Float.init), full.map(Float.init), peak: 255),
            kind: "8-bit video vs Full", label: name, minimum: 32, into: results)
        }
      }
    }

    /// `--bench --network encoder`: the encoder's later-segment model cut after each stage in turn,
    /// timed on random frames, so each stage's time is the difference from the one before.
    static func benchEncoder(
      files: KandinskyVSRFiles, height: Int, width: Int, segment: Int, repeats: Int, log: @escaping @Sendable (String) -> Void
    ) throws {
      let stops = [
        "enc_conv_in", "enc_level0_blocks", "enc_down0", "enc_level1_blocks", "enc_down1", "enc_level2_blocks", "enc_down2",
        "enc_level3_blocks", "enc_down3", "enc_level4_blocks", "enc_mid", "full",
      ]
      var previous = 0.0
      for stop in stops {
        let graph = DynamicGraph()
        try graph.withNoGrad {
          let (segmentModel, slots) = KandinskyVSRKVAE.encoderSegment(
            first: false, frames: segment, height: height, width: width, half: KandinskyVSRKVAE.encoderInHalfByDefault,
            inspect: false, stop: stop == "full" ? nil : stop)
          var generator = SystemRandomNumberGenerator()
          let input = graph.variable(
            KandinskyVSRTransformer.tensor(
              (0..<(segment * height * width * 3)).map { _ in Float.random(in: -1...1, using: &generator) }, [segment, height, width, 3]
            ).toGPU(0))
          let caches: [DynamicGraph_Any] = segmentModel.cacheShapes.map { shape in
            let t = graph.variable(.GPU(0), format: .NHWC, shape: shape, of: FloatType.self)
            t.full(0)
            return t
          }
          segmentModel.model.compile(inputs: [input] + caches)
          try KandinskyVSRLayers.SlicedSource(ReCaVSRCheckpoint(files.vae, label: "Kandinsky VSR KVAE")).load(segmentModel.model, slots: slots.slots)
          var times: [Double] = []
          for _ in 0..<(repeats + 1) {
            let started = Date()
            let outputs = segmentModel.model(inputs: input, caches)
            _ = outputs[0].as(of: Float.self).rawValue.toCPU()
            times.append(Date().timeIntervalSince(started))
          }
          let warm = times.dropFirst().reduce(0, +) / Double(repeats)
          log(String(format: "encoder to %@: %.3fs a %d-frame segment (stage %.3fs)", stop, warm, segment, warm - previous))
          previous = warm
        }
      }
    }

    /// The DiT's weights: the published checkpoint in `files`, or the 8-bit copy in `eightBit`.
    static func withDiTWeights<R>(
      files: KandinskyVSRFiles, eightBit: URL?, graph: DynamicGraph, _ body: (KandinskyWeightSource) throws -> R
    ) throws -> R {
      guard let eightBit else { return try body(ReCaVSRCheckpoint(files.transformer, label: "Kandinsky VSR")) }
      var result: Result<R, Error> = .failure(KandinskyVSRFiles.Failure.missingEightBit)
      graph.openStore(eightBit.appending(path: KandinskyVSRFiles.eightBitName).path, flags: .readOnly) { store in
        result = Result { try body(KandinskyVSRQuantizedSource(store: store)) }
      }
      return try result.get()
    }
  }
#endif
