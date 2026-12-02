#if os(macOS)
  import CoreGraphics
  @preconcurrency import Diffusion
  import Foundation
  import ImageIO
  @preconcurrency import NNC

  extension Automation {
    /// Checks Kandinsky ImageSR 2.0. Three modes, and a benchmark:
    ///
    /// Downloads only the small files every run reads (the configs and the 168 MB VAE, not the
    /// 7.9 GB transformer) from the pinned commit into DIR, a temporary folder (anything else is
    /// refused, nothing changed; without `--into`, or without any mode flag, it makes its own),
    /// then checks their sizes, that the configs are the bundle Atelier's constants describe
    /// (`KandinskyImageSRConfig.verify`) and what the folder then counts as installed:
    ///
    ///   Atelier --kandinsky-image-check [--download-companions [--into DIR]] [--quit]
    ///
    /// `--download-8bit --into DIR` does what the Upscale Image sheet's 8-bit Download does, with
    /// DIR (a temporary folder) as Kandinsky's folder: the companions and the 4.0 GB INT8 ConvRot
    /// file, then the 8-bit copy made from it on its own, then the ConvRot file deleted, checking
    /// each step (`--stop-after-bytes N` cancels the download partway instead):
    ///
    ///   Atelier --kandinsky-image-check --download-8bit --into DIR [--stop-after-bytes N] [--quit]
    ///
    /// Compares the port with the reference harness's dumps (DUMPS: its `dumps` folder, with a
    /// `manifest.json` and a folder per case), stage by stage against the float32 `math` reference,
    /// printing max abs, relative L2 and cosine per tensor and PASS or FAIL against the thresholds.
    /// WEIGHTS is a folder laid out as the model page publishes it, only read:
    ///
    ///   Atelier --kandinsky-image-check --reference DUMPS --weights WEIGHTS [--stage vae|dit|all] [--case A,B]
    ///           [--vae-precision encoder16|encoder32,decoder16|decoder32] [--attention-workaround on|off]
    ///           [--verbose] [--quit]
    ///
    /// `--stage vae`: the tile preparation (PyTorch's bicubic on the dumped crop), the encoder's
    /// mean on the dumped tile pixels (relative L2 < 5e-3) and the decoder on the dumped x0
    /// (> 40 dB).
    ///
    /// `--stage dit`: the RoPE table, the baked conditioning, then the DiT on the dumped latents:
    /// the patch embedding and every dumped block's stream (block 0's insides too) under 5e-3 with
    /// `--attention-workaround on` (MFA's Neural Accelerator path off,
    /// `ReCaVSRConfig.withAttentionWorkaround`), under 1e-2 on the app's default fast path, which
    /// on an M5 Max (2026-12-01) gave about 3× the error (worst block 6.4e-3, v 9.3e-3, x0 2.5e-3
    /// against 3.0e-3, 3.2e-3 and 7.2e-4); x0 under 1e-2 either way, no inf or NaN.
    ///
    /// `--stage all`: the whole upscaler (`KandinskyImageSRUpscaler`) on each case's input file,
    /// its finished image above 45 dB against the math reference's and 35 dB against the official
    /// bf16 run's, as floats and as the truncated bytes the reference saves. With `--eight-bit DIR`
    /// (a folder `--make-8bit` wrote), each case again with the 8-bit copy, above 32 dB against
    /// the full-precision result and 35 dB against the official run. `--inject-nonfinite N,…`
    /// takes those tiles' velocities as broken on their first try, so the fallback to the
    /// Neural Accelerators off has to happen and the results must still pass.
    ///
    /// Upscales one image, printing seconds per tile for each pass (the first, cold, apart) and
    /// peak memory, and with `--out DIR` (a temporary folder) writes the result there as a PNG.
    /// `--eight-bit DIR` runs the 8-bit copy in DIR (a folder `--make-8bit` wrote):
    ///
    ///   Atelier --kandinsky-image-check --input FILE --weights WEIGHTS [--eight-bit DIR] [--scale 1|2|4]
    ///           [--creativity 0…8] [--out DIR] [--attention-workaround on|off] [--inject-nonfinite N,…] [--quit]
    ///
    /// Makes the 8-bit copy (8-bit SH) of WEIGHTS' transformer, or with `--convrot FILE` of
    /// Kandinsky's INT8 ConvRot file, in DIR, a temporary folder (anything else is refused, nothing
    /// changed), with links to WEIGHTS' configs and VAE (when given) so DIR is an installed 8-bit
    /// folder; WEIGHTS and FILE are only read. `--stop-after N` stops after N tensors, leaving the
    /// `.part`; run again without it to see it resume (it reports how many tensors were already
    /// written). Checks the copy's size, its tensors, that its matrices are 8-bit SH, from FILE
    /// that their int8 values are FILE's, and that DIR then counts as installed 8-bit:
    ///
    ///   Atelier --kandinsky-image-check --make-8bit (--weights WEIGHTS | --convrot FILE [--weights WEIGHTS]) --into DIR
    ///           [--stop-after N] [--quit]
    ///
    /// `--reference DUMPS --stage dit --eight-bit DIR` runs the DiT stage with the 8-bit copy in
    /// DIR instead of WEIGHTS' transformer, and `--math NAME` compares against `<case>/NAME/`
    /// instead of `<case>/math/` (the harness's `math-convrot`: the float32 reference with the
    /// ConvRot file's matrices, what an 8-bit SH copy of it should match closely). Only x0 is
    /// judged then (under 1e-2, or 1.5e-2 on the app's default path). On an M5 Max (2026-12-01) the ConvRot-derived 8-bit SH copy gave
    /// x0 1.3e-3 against math-convrot with `--attention-workaround on` (the Neural Accelerators
    /// off, for the int8 matrix multiplies too) and 1.2e-2 on the app's default path; the plain
    /// 8-bit copies made before gave 2.7e-2 there.
    ///
    /// Never touches the models folder.
    static func kandinskyImageCheck() {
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
        ?? KandinskyImageSRUpscaler.attentionWorkaroundByDefault
      let inject = Set((value("--inject-nonfinite") ?? "").split(separator: ",").compactMap { Int($0) })
      let eightBit = value("--eight-bit").map { URL(fileURLWithPath: $0, isDirectory: true) }
      if args.contains("--make-8bit") {
        let weights = value("--weights").map { URL(fileURLWithPath: $0, isDirectory: true) }
        let convRot = value("--convrot").map { URL(fileURLWithPath: $0) }
        guard weights != nil || convRot != nil, let into = value("--into") else {
          log(
            "FAIL --kandinsky-image-check --make-8bit: pass --weights DIR or --convrot FILE (only read) and --into DIR (a temporary folder)")
          return finish()
        }
        requireScratch([into], for: "--kandinsky-image-check --make-8bit")
        let source: KandinskyImageSRFiles.CopySource =
          convRot.map { .convRot($0) } ?? .published(weights!.appending(path: KandinskyImageSRFiles.transformerName))
        return makeEightBit(
          from: source, companions: weights, into: URL(fileURLWithPath: into, isDirectory: true),
          stopAfter: value("--stop-after").flatMap(Int.init), log: log, finish: finish)
      }
      if let input = value("--input") {
        guard let weights = value("--weights") else {
          log("FAIL --kandinsky-image-check --input: pass --weights DIR (the published files, only read)")
          return finish()
        }
        let files =
          eightBit.map { KandinskyImageSRFiles(root: $0, weights: .eightBit) }
            ?? KandinskyImageSRFiles(root: URL(fileURLWithPath: weights, isDirectory: true), weights: .full)
        if let failure = KandinskyImageSRFiles.missing(files.weights, in: files.root) {
          log("FAIL \(files.root.path): \(failure.localizedDescription)")
          return finish()
        }
        let out = value("--out")
        if let out { requireScratch([out], for: "--kandinsky-image-check --input --out") }
        return kandinskyImageRun(
          files: files, input: input, scale: value("--scale").flatMap(Int.init) ?? 2,
          creativity: value("--creativity").flatMap(Int.init) ?? KandinskyImageSRConfig.defaultCreativity, out: out,
          attentionWorkaround: attentionWorkaround, inject: inject, log: log, finish: finish)
      }
      if let reference = value("--reference") {
        guard let weights = value("--weights") else {
          log("FAIL --kandinsky-image-check --reference: pass --weights DIR (the published files, only read)")
          return finish()
        }
        let files = KandinskyImageSRFiles(root: URL(fileURLWithPath: weights, isDirectory: true), weights: .full)
        guard KandinskyImageSRFiles.missing(.full, in: files.root) == nil else {
          log("FAIL \(weights) doesn't hold the published Kandinsky ImageSR files")
          return finish()
        }
        let precision = value("--vae-precision") ?? ""
        let check = KandinskyImageSRReferenceCheck(
          files: files, directory: URL(fileURLWithPath: reference, isDirectory: true),
          stage: value("--stage") ?? "vae", cases: value("--case")?.split(separator: ",").map(String.init),
          encoderInFloat32: precision.contains("encoder16") ? false
            : precision.contains("encoder32") ? true : KandinskyImageSRVAE.defaultEncoderInFloat32,
          decoderInFloat32: precision.contains("decoder16") ? false
            : precision.contains("decoder32") ? true : KandinskyImageSRVAE.defaultDecoderInFloat32,
          attentionWorkaround: attentionWorkaround, eightBit: eightBit, inject: inject, verbose: args.contains("--verbose"),
          math: value("--math") ?? "math", log: log)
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
      if args.contains("--download-8bit") {
        guard let folder = value("--into") else {
          log("FAIL --kandinsky-image-check --download-8bit: pass --into DIR (a temporary folder)")
          return finish()
        }
        requireScratch([folder], for: "--kandinsky-image-check --download-8bit")
        return downloadEightBit(
          into: URL(fileURLWithPath: folder, isDirectory: true), stopAfterBytes: value("--stop-after-bytes").flatMap(Int64.init),
          log: log, finish: finish)
      }
      let into: String
      if let folder = value("--into") {
        requireScratch([folder], for: "--kandinsky-image-check --download-companions")
        into = folder
      } else {
        do {
          into = try ScratchFolders.make("--kandinsky-image-check").path
        } catch {
          log("FAIL --kandinsky-image-check: couldn't make a temporary folder: \(error.localizedDescription)")
          return finish()
        }
      }
      downloadCompanions(into: URL(fileURLWithPath: into, isDirectory: true), log: log, finish: finish)
    }

    /// `--input`: one real image through `KandinskyImageSRUpscaler` as the app runs it (each
    /// network loaded for its pass), timed per pass, written to `out`.
    nonisolated static func kandinskyImageRun(
      files: KandinskyImageSRFiles, input: String, scale: Int, creativity: Int, out: String?, attentionWorkaround: Bool,
      inject: Set<Int>, log: @escaping @Sendable (String) -> Void, finish: @escaping @Sendable () -> Void
    ) {
      DispatchQueue.global(qos: .userInitiated).async {
        defer { finish() }
        do {
          guard let image = KandinskyImageSRReferenceCheck.image(at: URL(fileURLWithPath: input)) else {
            log("FAIL can't read \(input)")
            return
          }
          let tiles = KandinskyImageSRTiling.tiles(width: image.width, height: image.height, scale: scale).count
          log(
            "\(image.width)x\(image.height) at \(scale)x, creativity \(creativity), \(files.weights.rawValue), attention workaround \(attentionWorkaround ? "on" : "off"): \(tiles) tiles -> \(image.width * scale)x\(image.height * scale)")
          var upscaler = KandinskyImageSRUpscaler(files: files, scale: scale, creativity: creativity)
          upscaler.attentionWorkaround = attentionWorkaround
          upscaler.injectNonFinite = inject
          var passStarted = Date()
          var tileStarted = Date()
          var seconds: [KandinskyImageSRUpscaler.Phase: [Double]] = [:]
          var phase = KandinskyImageSRUpscaler.Phase.loading
          var fallbacks: [String] = []
          let started = Date()
          func memory() -> String {
            let memory = footprint()
            return String(format: "memory %.1f GB (peak %.1f GB)", Double(memory.now) / 1e9, Double(memory.peak) / 1e9)
          }
          let output = try upscaler.run(
            image: image,
            progress: { now, done, total in
              if now != phase {
                log(String(format: "%@ took %.1fs, %@", "\(phase)", Date().timeIntervalSince(passStarted), memory()))
                phase = now
                passStarted = Date()
              } else if done > 0 {
                seconds[now, default: []].append(Date().timeIntervalSince(tileStarted))
                if now == .upscaling || done == total {
                  log(String(format: "%@ tile %d/%d in %.2fs, %@", "\(now)", done, total, seconds[now]!.last!, memory()))
                }
              }
              tileStarted = Date()
            }, shouldContinue: { true },
            fallback: { tile, what in
              fallbacks.append("tile \(tile) \(what)")
              log("fallback: tile \(tile)'s \(what) was broken; attention workaround on from here")
            })
          log(String(format: "%@ took %.1fs, %@", "\(phase)", Date().timeIntervalSince(passStarted), memory()))
          let total = Date().timeIntervalSince(started)
          func summary(_ phase: KandinskyImageSRUpscaler.Phase) -> String {
            let all = seconds[phase] ?? []
            let warm = Array(all.dropFirst()).sorted()
            let mean = warm.isEmpty ? (all.first ?? 0) : warm.reduce(0, +) / Double(warm.count)
            return String(format: "%@ %.2fs a tile (first %.2fs)", "\(phase)", mean, all.first ?? 0)
          }
          let finite = KandinskyImageSRUpscaler.isFinite(Tensor<Float>(from: output))
          let injected = inject.isEmpty || !fallbacks.isEmpty
          log(
            String(
              format: "%@ %d tiles in %.1fs including loading: %@, %@, %@; %.2fs a tile in all; fallbacks %d; peak memory %.2f GB",
              finite && injected ? "PASS" : "FAIL", tiles, total, summary(.encoding), summary(.upscaling),
              summary(.decoding), total / Double(max(tiles, 1)), fallbacks.count, Double(peakFootprint()) / 1e9))
          if !finite { log("FAIL the result isn't finite") }
          if !injected { log("FAIL --inject-nonfinite didn't make the run fall back") }
          guard let out else { return }
          guard let result = ImageTensor.cgImage(from: output) else {
            log("FAIL couldn't make the image")
            return
          }
          let url = URL(fileURLWithPath: out, isDirectory: true).appending(
            path: "kandinsky-\(files.weights.rawValue)-\(scale)x-c\(creativity)-\(result.width)x\(result.height).png")
          try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
          guard let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
            log("FAIL couldn't write \(url.path)")
            return
          }
          CGImageDestinationAddImage(destination, result, nil)
          log(CGImageDestinationFinalize(destination) ? "wrote \(url.path)" : "FAIL couldn't write \(url.path)")
        } catch {
          log("FAIL \(error.localizedDescription)")
        }
      }
    }

    /// `--make-8bit`: the 8-bit copy of `source` written into `root`, a temporary folder, with
    /// links to `companions`' configs and VAE (a published folder) so `root` is an installed 8-bit
    /// folder.
    nonisolated static func makeEightBit(
      from source: KandinskyImageSRFiles.CopySource, companions: URL?, into root: URL, stopAfter: Int?,
      log: @escaping @Sendable (String) -> Void, finish: @escaping @Sendable () -> Void
    ) {
      DispatchQueue.global(qos: .userInitiated).async {
        defer { finish() }
        var failed = false
        func check(_ ok: Bool, _ message: String) {
          if !ok { failed = true }
          log((ok ? "PASS " : "FAIL ") + message)
        }
        do {
          if let companions {
            guard KandinskyImageSRFiles.companionsDownloaded(in: companions) else {
              log("FAIL \(companions.path) doesn't hold Kandinsky ImageSR's configs and VAE")
              return
            }
          }
          if case .published = source, !FileManager.default.fileExists(atPath: source.url.path) {
            log("FAIL \(source.url.path) isn't there")
            return
          }
          let manager = FileManager.default
          for file in companions == nil ? [] : KandinskyImageSRFiles.companions {
            let link = root.appending(path: file.path)
            try manager.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            if (try? manager.destinationOfSymbolicLink(atPath: link.path)) == nil {
              try manager.createSymbolicLink(at: link, withDestinationURL: companions!.appending(path: file.path))
            }
          }
          let sourceBytes = (try? manager.attributesOfItem(atPath: source.url.path)[.size] as? Int64) ?? nil
          let destination = root.appending(path: KandinskyImageSRFiles.eightBitName)
          let part = destination.path + ".part"
          var already = 0
          if manager.fileExists(atPath: part) {
            DynamicGraph().openStore(part, flags: .readOnly) { already = $0.keys.count }
          }
          log(
            "making the 8-bit copy of \(source.url.lastPathComponent) in \(root.path)"
              + (already > 0 ? ", resuming a .part with \(already) entries" : ""))
          let started = Date()
          var asked = 0
          var reported = -1
          let done = try KandinskyImageSRQuantizer.quantize(
            from: source, into: destination,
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
          log(String(format: "copy written in %.1fs: %lld bytes", seconds, bytes))
          check(abs(bytes - KandinskyImageSRQuantizer.expectedBytes) < 150_000_000, "the copy is about 4.0 GB (\(bytes) bytes)")
          check(!manager.fileExists(atPath: part), "the .part was renamed into place")
          let names = try KandinskyImageSRQuantizer.open(source).names
          let convRot: KandinskyImageSRConvRotSource? = if case .convRot(let url) = source { try KandinskyImageSRConvRotSource(url) } else { nil }
          var missing: [String] = []
          var wrongKind: [String] = []
          var notRotated: [String] = []
          var differs: [String] = []
          var compared = 0
          let comparing = Date()
          DynamicGraph().openStore(destination.path, flags: .readOnly) { store in
            let keys = Set(store.keys)
            for name in names {
              guard keys.contains(name) else {
                missing.append(name)
                continue
              }
              guard let codec = store.codec(for: name) else { continue }
              let eightBit = codec.contains(.i8x)
              if eightBit != KandinskyImageSRQuantizer.isEightBit(name) { wrongKind.append(name) }
              guard eightBit else { continue }
              autoreleasepool {
                guard let stored = KandinskyImageSRQuantizer.storedInt8(name, in: store), stored.rotated else {
                  notRotated.append(name)
                  return
                }
                // From the ConvRot file the int8 values are the file's, value for value.
                guard let convRot, let entry = convRot.reader.entries[name] else { return }
                compared += 1
                let same = convRot.reader.data.withUnsafeBytes { raw in
                  stored.values.withUnsafeBytes { ours in
                    ours.count == entry.range.count && memcmp(ours.baseAddress!, raw.baseAddress! + entry.range.lowerBound, ours.count) == 0
                  }
                }
                if !same { differs.append(name) }
              }
            }
          }
          check(missing.isEmpty, "every source tensor is in the copy (\(names.count)); missing \(missing.prefix(3))")
          check(wrongKind.isEmpty, "exactly the 300 block matrices are 8-bit; wrong: \(wrongKind.prefix(3))")
          check(notRotated.isEmpty, "the 8-bit matrices are 8-bit SH (rotated by H256); not: \(notRotated.prefix(3))")
          if convRot != nil {
            check(
              compared == 300 && differs.isEmpty,
              String(
                format: "the int8 values of all %d matrices are the ConvRot file's (%.1fs); differ: %@", compared,
                Date().timeIntervalSince(comparing), "\(differs.prefix(3))"))
          }
          check(
            ((try? manager.attributesOfItem(atPath: source.url.path)[.size] as? Int64) ?? nil) == sourceBytes,
            "the source is untouched (\(sourceBytes ?? 0) bytes)")
          if companions != nil {
            check(KandinskyImageSRFiles.missing(.eightBit, in: root) == nil, "\(root.path) counts as installed 8-bit")
          }
          log(failed ? "FAIL --kandinsky-image-check --make-8bit" : "PASS --kandinsky-image-check --make-8bit")
        } catch {
          log("FAIL \(error.localizedDescription)")
        }
      }
    }

    /// `--download-8bit`: what the Upscale Image sheet's 8-bit Download does, into `root` (a
    /// temporary folder, standing in for the models folder's "Kandinsky-ImageSR-2.0"): the
    /// companions and the ConvRot file, then the 8-bit copy, then the ConvRot file deleted. With
    /// `--stop-after-bytes N`, cancels the download once N bytes of it are done instead, to check
    /// that nothing is copied or deleted then (run again without it to finish).
    private static func downloadEightBit(
      into root: URL, stopAfterBytes: Int64?, log: @escaping @Sendable (String) -> Void,
      finish: @escaping @Sendable () -> Void
    ) {
      Task { @MainActor in
        var failed = false
        @MainActor func check(_ ok: Bool, _ message: String) {
          if !ok { failed = true }
          log((ok ? "PASS " : "FAIL ") + message)
        }
        typealias Files = KandinskyImageSRFiles
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let saved = Files.folderForChecks
        Files.folderForChecks = root
        defer {
          Files.folderForChecks = saved
          KandinskyImageSRDownload.shared.refresh()
        }
        let download = KandinskyImageSRDownload.shared
        download.refresh()
        let action = ImageUpscaleSheet.kandinskyAction(.eightBit, download)
        log(
          "8-bit in \(root.path): \"\(ImageUpscaleSheet.kandinskyLabel(.eightBit, download))\" -> \"\(ImageUpscaleSheet.kandinskyTitle(action, download))\"")
        let planned = Files.downloads(for: .eightBit, in: root)
        log("Download fetches \(planned.map(\.path).joined(separator: ", "))")
        let started = Date()
        download.start(for: .eightBit)
        var reported = -1
        var stopped = false
        while download.downloading {
          let percent = Int(download.fraction * 100)
          if percent / 10 > reported / 10 {
            reported = percent
            log("download \(percent)%")
          }
          if let stopAfterBytes, !stopped, Double(stopAfterBytes) <= download.fraction * Double(planned.reduce(0) { $0 + $1.bytes }) {
            stopped = true
            log("stopping the download")
            download.cancel()
          }
          try? await Task.sleep(for: .milliseconds(200))
        }
        let downloaded = Date()
        log(String(format: "download ended after %.0fs%@", downloaded.timeIntervalSince(started), download.failure.map { ": \($0)" } ?? ""))
        if stopped {
          check(download.copying == nil, "no copy was started after a cancelled download")
          check(!Files.hasEightBitCopy(in: root), "no 8-bit copy")
          log(failed ? "FAIL --kandinsky-image-check --download-8bit (stopped)" : "PASS --kandinsky-image-check --download-8bit (stopped)")
          return finish()
        }
        check(download.failure == nil, "the download finished")
        check(Files.companionsDownloaded(in: root), "the configs and VAE are there")
        // The copy starts by itself.
        check(download.copying != nil || Files.hasEightBitCopy(in: root), "the 8-bit copy started on its own")
        reported = -1
        while download.copying != nil {
          let percent = Int((download.copying ?? 0) * 100)
          if percent / 10 > reported / 10 {
            reported = percent
            log("copy \(percent)%")
          }
          try? await Task.sleep(for: .milliseconds(200))
        }
        log(String(format: "copy ended after %.0fs%@", Date().timeIntervalSince(downloaded), download.failure.map { ": \($0)" } ?? ""))
        check(download.failure == nil, "the copy finished")
        check(Files.hasEightBitCopy(in: root), "the 8-bit copy is there")
        check(!FileManager.default.fileExists(atPath: root.appending(path: Files.convRotName).path), "the ConvRot file was deleted")
        check(!FileManager.default.fileExists(atPath: root.appending(path: Files.eightBitName + ".part").path), "no .part left")
        check(!Files.fullDownloaded(in: root), "the 7.9 GB transformer wasn't downloaded")
        check(Files.missing(.eightBit, in: root) == nil, "8-bit counts as installed")
        let bytes = ((try? FileManager.default.attributesOfItem(atPath: root.appending(path: Files.eightBitName).path)[.size] as? Int64) ?? nil) ?? 0
        log("the copy is \(bytes) bytes")
        download.refresh()
        let after = ImageUpscaleSheet.kandinskyTitle(ImageUpscaleSheet.kandinskyAction(.eightBit, download), download)
        check(after == "Upscale" && ImageUpscaleSheet.kandinskyLabel(.eightBit, download) == "Kandinsky ImageSR 2.0 8-bit", "the sheet now offers Upscale for 8-bit")
        log(failed ? "FAIL --kandinsky-image-check --download-8bit" : "PASS --kandinsky-image-check --download-8bit")
        finish()
      }
    }

    /// `--download-companions`: the configs and the VAE into `root`, a temporary folder.
    private static func downloadCompanions(
      into root: URL, log: @escaping @Sendable (String) -> Void, finish: @escaping @Sendable () -> Void
    ) {
      Task { @MainActor in
        var failed = false
        @MainActor func check(_ ok: Bool, _ message: String) {
          if !ok { failed = true }
          log((ok ? "PASS " : "FAIL ") + message)
        }
        let files = KandinskyImageSRFiles.companions
        log("downloading \(files.count) files (\(KandinskyImageSRFiles.companionBytes) bytes) at \(KandinskyImageSRFiles.revision) into \(root.path)")
        do {
          var reported = -1
          try await KandinskyImageSRDownload.download(files, into: root) { fraction in
            let percent = Int(fraction * 100)
            if percent / 25 > reported / 25 {
              reported = percent
              log("download \(percent)%")
            }
          }
          for file in files {
            check(KandinskyImageSRFiles.present(file, in: root), "\(file.path) is \(file.bytes) bytes")
          }
          check(!KandinskyImageSRFiles.fullDownloaded(in: root), "the transformer wasn't downloaded")
          do {
            try KandinskyImageSRConfig.verify(in: root)
            check(true, "configs match Atelier's constants (26 baked timesteps, 1024 tile, defaults 0.05/0.15/0.244, VAE scale 0.3611)")
          } catch {
            check(false, error.localizedDescription)
          }
          check(KandinskyImageSRFiles.missing(.full, in: root) == .missing, "Full still needs the transformer")
          check(KandinskyImageSRFiles.missing(.eightBit, in: root) == .missingEightBit, "8-bit still needs the 8-bit copy")
          check(
            KandinskyImageSRFiles.downloads(for: .full, in: root).map(\.path).last == KandinskyImageSRFiles.transformerName,
            "Download fetches the transformer last")
          log(failed ? "FAIL --kandinsky-image-check --download-companions" : "PASS --kandinsky-image-check --download-companions")
        } catch {
          log("FAIL couldn't download: \(error.localizedDescription)")
        }
        finish()
      }
    }
  }

  /// The comparison `--kandinsky-image-check --reference` runs, against the harness's float32
  /// `math` dumps (per-layer tolerances; the bf16 `official` run is only compared end to end).
  nonisolated struct KandinskyImageSRReferenceCheck {
    var files: KandinskyImageSRFiles
    var directory: URL
    var stage: String
    var cases: [String]?
    var encoderInFloat32: Bool
    var decoderInFloat32: Bool
    /// MFA attention's Neural Accelerator path off (`ReCaVSRConfig.withAttentionWorkaround`).
    var attentionWorkaround: Bool
    /// A folder with an 8-bit copy (`--make-8bit`), which `--stage all` runs too.
    var eightBit: URL?
    /// Tiles whose velocity `--stage all` takes as broken on the first try.
    var inject: Set<Int>
    var verbose: Bool
    /// The float32 reference's folder in each case: `math`, or the harness's `math-convrot`.
    var math = "math"
    var log: @Sendable (String) -> Void

    struct Manifest: Decodable {
      struct Tile: Decodable {
        var tile: Int
        var row: Int
        var col: Int
        var top: Int
        var left: Int
      }

      var input: String
      var source_hw: [Int]
      var padded_hw: [Int]
      var out_hw: [Int]
      var lq_tile: Int
      var scale: Int
      var creativity: Int
      var timestep: Double
      var timestep_index: Int
      var tops: [Int]
      var lefts: [Int]
      var tiles: [Tile]
    }

    /// Relative L2 each compared tensor must stay under, by name: 5e-3 for the DiT's insides with
    /// the Neural Accelerator path off, 1e-2 on it (the app's fast path; see `kandinskyImageCheck`).
    func threshold(_ name: String) -> Float {
      switch name {
      // 8-bit SH on the default path: the NA int8 matmul adds the extra (1.3e-3 with NA off); user accepted 2026-12-01.
      case "x0" where stage == "dit" && eightBit != nil && !attentionWorkaround: 1.5e-2
      case "x0": 1e-2
      // The DiT stage with an 8-bit copy: only x0 is judged (8-bit weights put every block's
      // stream further off than float32's tolerances); the rest is reported.
      case _ where stage == "dit" && eightBit != nil: 1
      // Reported, not judged: x0 (from v) and the decoded tile's PSNR are.
      case "decoded_raw", "v": 1
      case "vae_mean", "lq": 5e-3
      default: attentionWorkaround ? 5e-3 : 1e-2
      }
    }

    /// Decoded tiles against the math reference, in dB over 0…1.
    static let minimumPSNR = 40.0
    /// Finished images against the math reference, the official bf16 run, and (8-bit) the
    /// full-precision result.
    static let minimumImagePSNR = 45.0
    static let minimumOfficialPSNR = 35.0
    static let minimumEightBitPSNR = 32.0

    /// Worst relative L2 per tensor name, lowest PSNR per kind, and whether anything failed.
    final class Results {
      var worst: [String: (Float, String)] = [:]
      var lowestPSNR: [String: (Double, String)] = [:]
      var failed = false
    }

    struct Comparison {
      var maxAbs: Float
      var relative: Float
      var cosine: Double
      var nonFinite: Int
    }

    static func compare(_ ours: [Float], _ theirs: [Float]) -> Comparison {
      var maxAbs: Float = 0, diff = 0.0, norm = 0.0, dot = 0.0, ourNorm = 0.0
      var nonFinite = 0
      for i in 0..<min(ours.count, theirs.count) {
        let a = ours[i], b = theirs[i]
        if !a.isFinite { nonFinite += 1 }
        let d = abs(a - b)
        maxAbs = max(maxAbs, d)
        diff += Double(d) * Double(d)
        norm += Double(b) * Double(b)
        ourNorm += Double(a) * Double(a)
        dot += Double(a) * Double(b)
      }
      return Comparison(
        maxAbs: maxAbs, relative: Float((diff / max(norm, 1e-30)).squareRoot()),
        cosine: dot / max((norm * ourNorm).squareRoot(), 1e-30), nonFinite: nonFinite)
    }

    /// PSNR of `ours` against `theirs`, both over 0…`peak`.
    static func psnr(_ ours: [Float], _ theirs: [Float], peak: Double = 1) -> Double {
      guard ours.count == theirs.count, !ours.isEmpty else { return -.infinity }
      var sum = 0.0
      for i in 0..<ours.count {
        let d = Double(ours[i]) - Double(theirs[i])
        sum += d * d
      }
      return 10 * log10(peak * peak / max(sum / Double(ours.count), 1e-20))
    }

    /// Logs and records one comparison of `name` (the tensor's dump name) for `label`.
    func record(_ name: String, label: String, ours: [Float], theirs: [Float], into results: Results) {
      guard ours.count == theirs.count else {
        log("FAIL \(label).\(name): \(ours.count) values, reference \(theirs.count)")
        results.failed = true
        return
      }
      let c = Self.compare(ours, theirs)
      if c.relative > (results.worst[name]?.0 ?? -1) { results.worst[name] = (c.relative, label) }
      let bad = c.nonFinite > 0 || !(c.relative < threshold(name))
      if bad { results.failed = true }
      if verbose || bad {
        log(
          String(
            format: "%@ %@.%@ maxabs %.4g relL2 %.3e cos %.6f%@", bad ? "BAD" : "ok ", label, name, c.maxAbs,
            c.relative, c.cosine, c.nonFinite > 0 ? " NONFINITE \(c.nonFinite)" : ""))
      }
    }

    /// Logs and records a PSNR of `kind` that must stay above `minimum`.
    func record(psnr: Double, kind: String, label: String, minimum: Double, into results: Results) {
      if psnr < (results.lowestPSNR[kind]?.0 ?? .infinity) { results.lowestPSNR[kind] = (psnr, label) }
      let bad = !(psnr > minimum)
      if bad { results.failed = true }
      log(String(format: "%@ %@ %@ PSNR %.2f dB (needs > %.0f)", bad ? "BAD" : "ok ", label, kind, psnr, minimum))
    }

    /// Logs and records that `ours` is within `maxAbs` of `theirs` everywhere, value for value.
    func record(maxAbs limit: Float, _ what: String, ours: [Float], theirs: [Float], into results: Results) {
      guard ours.count == theirs.count else {
        log("FAIL \(what): \(ours.count) values, reference \(theirs.count)")
        results.failed = true
        return
      }
      let c = Self.compare(ours, theirs)
      let bad = c.nonFinite > 0 || !(c.maxAbs <= limit)
      if bad { results.failed = true }
      log(String(format: "%@ %@ max abs %.3g (needs <= %.0e)", bad ? "BAD" : "ok ", what, c.maxAbs, limit))
    }

    static func floats(_ tensor: Tensor<Float>) -> [Float] {
      tensor.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }

    /// `tensor` (`[1, H, W, C]` on the GPU) as the dumps hold it, NCHW, on the CPU.
    static func channelsFirst(_ tensor: DynamicGraph.Tensor<Float>) -> [Float] {
      let s = tensor.shape
      return floats(
        tensor.reshaped(format: .NHWC, shape: [s[1] * s[2], s[3]]).transposed(0, 1).copied().rawValue.toCPU())
    }

    /// A dumped NCHW `[1, C, H, W]` as `[1, H, W, C]` on the GPU.
    static func channelsLast(_ tensor: Tensor<Float>, graph: DynamicGraph) -> DynamicGraph.Tensor<Float> {
      let s = tensor.shape
      return graph.variable(tensor.toGPU(0)).reshaped(format: .NCHW, shape: [s[1], s[2] * s[3]])
        .transposed(0, 1).copied().reshaped(.NHWC(1, s[2], s[3], s[1]))
    }

    func run() throws {
      struct Index: Decodable { var cases: [String: Ignored] }
      struct Ignored: Decodable { init(from _: Decoder) throws {} }
      let index = try JSONDecoder().decode(Index.self, from: Data(contentsOf: directory.appending(path: "manifest.json")))
      let names = (cases ?? index.cases.keys.sorted()).filter { index.cases[$0] != nil }
      guard !names.isEmpty else {
        log("FAIL no cases in \(directory.path)")
        return
      }
      try KandinskyImageSRConfig.verify(in: files.root)
      let results = Results()
      let graph = DynamicGraph()
      log("stage \(stage), cases \(names.joined(separator: ", ")), weights \(files.root.path)")
      try graph.withNoGrad {
        switch stage {
        case "vae":
          let loadStarted = Date()
          let vae = try KandinskyImageSRVAE(
            graph: graph, vae: files.vae, encoderInFloat32: encoderInFloat32, decoderInFloat32: decoderInFloat32)
          let encoder = try vae.encoder()
          let decoder = try vae.decoder()
          log(
            String(
              format: "VAE loaded in %.2fs (encoder %@, decoder %@)", Date().timeIntervalSince(loadStarted),
              encoderInFloat32 ? "float32" : "half", decoderInFloat32 ? "float32" : "half"))
          for name in names {
            try checkVAE(case: name, encoder: encoder, decoder: decoder, graph: graph, results: results)
          }
        case "dit":
          try ReCaVSRConfig.withAttentionWorkaround(attentionWorkaround) {
            let loadStarted = Date()
            let transformer: KandinskyImageSRTransformer
            if let eightBit {
              // The 8-bit copy, loaded as the app loads it (matrices kept 8-bit), with taps.
              var result: Result<KandinskyImageSRTransformer, Error> = .failure(KandinskyImageSRFiles.Failure.missingEightBit)
              graph.openStore(eightBit.appending(path: KandinskyImageSRFiles.eightBitName).path, flags: .readOnly) { store in
                result = Result {
                  try KandinskyImageSRTransformer(graph: graph, source: KandinskyImageSRQuantizedSource(store: store), inspect: true)
                }
              }
              transformer = try result.get()
            } else {
              transformer = try KandinskyImageSRTransformer(
                graph: graph, source: ReCaVSRCheckpoint(files.transformer, label: "Kandinsky ImageSR"), inspect: true)
            }
            log(
              String(
                format: "DiT loaded in %.1fs from %@, memory %.1f GB, attention workaround %@, against %@",
                Date().timeIntervalSince(loadStarted), eightBit.map { "the 8-bit copy in \($0.path)" } ?? "the published file",
                Double(Automation.footprint().now) / 1e9, attentionWorkaround ? "on" : "off", math))
            try checkRoPE(graph: graph, results: results)
            for name in names {
              try checkDiT(case: name, transformer: transformer, graph: graph, results: results)
            }
          }
        case "all":
          var full: [String: [Float]] = [:]
          do {
            let loadStarted = Date()
            let models = try KandinskyImageSRUpscaler.load(files)
            log(String(format: "loaded in %.1fs, attention workaround %@", Date().timeIntervalSince(loadStarted), attentionWorkaround ? "on" : "off"))
            for name in names {
              full[name] = try checkAll(case: name, files: files, models: models, results: results)
            }
          }
          if let eightBit {
            let eightBitFiles = KandinskyImageSRFiles(root: eightBit, weights: .eightBit)
            let loadStarted = Date()
            let models = try KandinskyImageSRUpscaler.load(eightBitFiles)
            log(String(format: "8-bit loaded in %.1fs from %@", Date().timeIntervalSince(loadStarted), eightBit.path))
            for name in names {
              try checkAll(case: name, files: eightBitFiles, models: models, fullPrecision: full[name], results: results)
            }
          }
        default:
          log("FAIL unknown --stage \(stage)")
          results.failed = true
        }
      }
      for (name, value) in results.worst.sorted(by: { $0.key < $1.key }) {
        log(String(format: "worst %@ relL2 %.3e (%@)", name, value.0, value.1))
      }
      for (kind, value) in results.lowestPSNR.sorted(by: { $0.key < $1.key }) {
        log(String(format: "lowest %@ PSNR %.2f dB (%@)", kind, value.0, value.1))
      }
      log(String(format: "peak memory %.2f GB", Double(Automation.peakFootprint()) / 1e9))
      log(results.failed ? "FAIL --kandinsky-image-check --stage \(stage)" : "PASS --kandinsky-image-check --stage \(stage)")
    }

    func manifest(_ name: String) throws -> Manifest {
      try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: directory.appending(path: "\(name)/manifest.json")))
    }

    /// The tile preparation, the encoder and the decoder against case `name`'s math dumps.
    func checkVAE(
      case name: String, encoder: KandinskyImageSRVAE.Encoding, decoder: KandinskyImageSRVAE.Decoding,
      graph: DynamicGraph, results: Results
    ) throws {
      let manifest = try manifest(name)
      for tile in manifest.tiles {
        let label = "\(name).t\(tile.tile)"
        let dump = try ReCaVSRCheckpoint(
          directory.appending(path: "\(name)/\(math)/tile_\(tile.tile).safetensors"), label: "reference")
        // PyTorch's bicubic on the dumped crop, clamped, against the dumped tile pixels.
        let crop = try dump.tensor("lq_crop")
        let side = manifest.lq_tile
        let size = KandinskyImageSRConfig.tileSize
        var prepared =
          manifest.scale == 1
          ? Self.floats(crop)
          : KandinskyImageSRTiling.bicubicTorch(
            Self.floats(crop), channels: 3, width: side, height: side, outputWidth: size, outputHeight: size)
        for i in prepared.indices { prepared[i] = min(max(prepared[i], 0), 1) }
        let pixels = try dump.tensor("tile_pixels")
        record(maxAbs: 1e-5, "\(label) bicubic tile", ours: prepared, theirs: Self.floats(pixels), into: results)

        let started = Date()
        let input = 2 * Self.channelsLast(pixels, graph: graph) - 1
        let mean = encoder.mean(input)
        record(
          "vae_mean", label: label, ours: Self.channelsFirst(mean), theirs: Self.floats(try dump.tensor("vae_mean")),
          into: results)
        record(
          "lq", label: label, ours: Self.channelsFirst(KandinskyImageSRConfig.vaeScale * mean),
          theirs: Self.floats(try dump.tensor("lq")), into: results)
        let encoded = Date()
        let raw = decoder.decode(Self.channelsLast(try dump.tensor("x0"), graph: graph))
        let ours = Self.channelsFirst(raw)
        record("decoded_raw", label: label, ours: ours, theirs: Self.floats(try dump.tensor("decoded_raw")), into: results)
        let decoded = ours.map { (min(max($0, -1), 1) + 1) / 2 }
        record(
          psnr: Self.psnr(decoded, Self.floats(try dump.tensor("decoded"))), kind: "decoded tile", label: label,
          minimum: Self.minimumPSNR, into: results)
        log(
          String(
            format: "%@ encode %.2fs, decode %.2fs", label, encoded.timeIntervalSince(started),
            Date().timeIntervalSince(encoded)))
        graph.garbageCollect()
      }
    }
    /// The RoPE table against the harness's (`common.safetensors`, `[4096, 64]` cos and sin).
    func checkRoPE(graph _: DynamicGraph, results: Results) throws {
      let dump = try ReCaVSRCheckpoint(directory.appending(path: "common.safetensors"), label: "reference")
      let grid = KandinskyImageSRConfig.latentSize / KandinskyImageSRConfig.patch
      let table = Self.floats(
        KandinskyDiT.ropeTable(
          axes: KandinskyImageSRConfig.ropeAxes, positions: (0..<(grid * grid)).map { (0, $0 / grid, $0 % grid) },
          base: Float(KandinskyImageSRConfig.ropeBase)))
      let cosines = stride(from: 0, to: table.count, by: 2).map { table[$0] }
      let sines = stride(from: 1, to: table.count, by: 2).map { table[$0] }
      for (name, ours) in [("rope_cos", cosines), ("rope_sin", sines)] {
        record(maxAbs: 1e-5, name, ours: ours, theirs: Self.floats(try dump.tensor(name)), into: results)
      }
    }

    /// The DiT on case `name`'s dumped latents: the conditioning, the patch embedding, every
    /// dumped block (block 0's insides on the first tile), v and x0 = lq − t·v.
    func checkDiT(
      case name: String, transformer: KandinskyImageSRTransformer, graph: DynamicGraph, results: Results
    ) throws {
      let manifest = try manifest(name)
      guard let index = KandinskyImageSRConfig.timestepIndex(manifest.timestep), index == manifest.timestep_index else {
        log("FAIL \(name): timestep \(manifest.timestep) isn't baked row \(manifest.timestep_index)")
        results.failed = true
        return
      }
      let condDump = try ReCaVSRCheckpoint(directory.appending(path: "\(name)/\(math)/cond.safetensors"), label: "reference")
      let (cond, head) = transformer.conditioning(index)
      let headValues = Self.floats(head.rawValue.toCPU())
      let D = KandinskyImageSRConfig.hidden
      record("cond", label: name, ours: Self.floats(cond.rawValue.toCPU()), theirs: Self.floats(try condDump.tensor("cond")), into: results)
      record("head_shift", label: name, ours: Array(headValues[0..<D]), theirs: Self.floats(try condDump.tensor("head_shift")), into: results)
      record("head_scale", label: name, ours: Array(headValues[D...]), theirs: Self.floats(try condDump.tensor("head_scale")), into: results)
      for tile in manifest.tiles {
        let label = "\(name).t\(tile.tile)"
        let dump = try ReCaVSRCheckpoint(
          directory.appending(path: "\(name)/\(math)/tile_\(tile.tile).safetensors"), label: "reference")
        let lq = Self.channelsLast(try dump.tensor("lq"), graph: graph)
        let started = Date()
        var nonFinite = false
        let v = try transformer.velocity(lq, timestepIndex: index) { tap, tensor in
          guard dump.contains(tap), let theirs = try? dump.tensor(tap) else { return }
          let ours = Self.floats(tensor.rawValue.toCPU())
          if ours.contains(where: { !$0.isFinite }) { nonFinite = true }
          record(tap, label: label, ours: ours, theirs: Self.floats(theirs), into: results)
        }
        let x0 = lq - Float(manifest.timestep) * v
        record("v", label: label, ours: Self.channelsFirst(v), theirs: Self.floats(try dump.tensor("v")), into: results)
        record("x0", label: label, ours: Self.channelsFirst(x0), theirs: Self.floats(try dump.tensor("x0")), into: results)
        if nonFinite {
          results.failed = true
          log("BAD \(label): a block's stream has inf or NaN")
        }
        log(String(format: "%@ DiT %.2fs (with taps)", label, Date().timeIntervalSince(started)))
        graph.garbageCollect()
      }
    }
    /// A PNG or other image file as a `CGImage`.
    static func image(at url: URL) -> CGImage? {
      guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
      return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    /// The whole upscaler on case `name`'s input file (with `files`' weights) against both
    /// references' final images: above 45 dB against the math reference and 35 dB against the
    /// official bf16 run, as floats and as the truncated bytes the reference saves; with
    /// `fullPrecision` (the full-precision result, for an 8-bit run) above 32 dB against that too.
    /// Returns the finished image, channels first.
    @discardableResult
    func checkAll(
      case name: String, files: KandinskyImageSRFiles, models: KandinskyImageSRUpscaler.Models,
      fullPrecision: [Float]? = nil, results: Results
    ) throws -> [Float]? {
      let manifest = try manifest(name)
      let label = files.weights == .eightBit ? "\(name) 8-bit" : name
      let input = directory.deletingLastPathComponent().appending(path: "inputs/\(manifest.input)")
      guard let image = Self.image(at: input) else {
        log("FAIL \(name): can't read \(input.path)")
        results.failed = true
        return nil
      }
      // The pixels as the upscaler reads them, against the reference's.
      let mathDump = try ReCaVSRCheckpoint(directory.appending(path: "\(name)/\(math)/image.safetensors"), label: "reference")
      if let rgb = FlashVSRImages.rgb(image) {
        let ours = (0..<3).flatMap { c in (0..<(rgb.width * rgb.height)).map { Float(rgb.pixels[$0 * 3 + c]) / 255 } }
        record(maxAbs: 1e-6, "\(name) source pixels", ours: ours, theirs: Self.floats(try mathDump.tensor("source")), into: results)
      }
      guard KandinskyImageSRConfig.timestep(scale: manifest.scale, creativity: manifest.creativity) == manifest.timestep else {
        log("FAIL \(name): creativity \(manifest.creativity) at \(manifest.scale)x isn't timestep \(manifest.timestep)")
        results.failed = true
        return nil
      }
      var upscaler = KandinskyImageSRUpscaler(files: files, scale: manifest.scale, creativity: manifest.creativity)
      upscaler.attentionWorkaround = attentionWorkaround
      upscaler.injectNonFinite = inject
      var finished: Tensor<Float>?
      var fallbacks = 0
      let started = Date()
      _ = try upscaler.run(
        image: image, models: models, progress: { _, _, _ in }, shouldContinue: { true },
        fallback: { tile, what in
          fallbacks += 1
          log("\(label): fallback at tile \(tile)'s \(what)")
        },
        inspect: { tap, tensor in if tap == "image" { finished = tensor } })
      log(String(format: "%@ %d tiles in %.1fs", label, manifest.tiles.count, Date().timeIntervalSince(started)))
      if inject.contains(where: { $0 < manifest.tiles.count }), fallbacks == 0 {
        log("FAIL \(label): --inject-nonfinite didn't make the run fall back")
        results.failed = true
      }
      guard let finished else {
        log("FAIL \(label): the upscaler didn't hand out its finished image")
        results.failed = true
        return nil
      }
      // Ours NHWC → the dumps' NCHW.
      let hw = manifest.out_hw[0] * manifest.out_hw[1]
      let values = Self.floats(finished)
      let ours = (0..<3).flatMap { c in (0..<hw).map { values[$0 * 3 + c] } }
      let bytes = KandinskyImageSRUpscaler.bytes(finished).map(Float.init)
      let official = try ReCaVSRCheckpoint(
        directory.appending(path: "\(name)/official/image.safetensors"), label: "reference")
      var references = [("official", official, Self.minimumOfficialPSNR)]
      if fullPrecision == nil { references.insert((math, mathDump, Self.minimumImagePSNR), at: 0) }
      for (reference, dump, minimum) in references {
        record(
          psnr: Self.psnr(ours, Self.floats(try dump.tensor("image"))), kind: "image vs \(reference)", label: label,
          minimum: minimum, into: results)
        let theirs = try ReCaVSRReferenceCheck.bytes(
          directory.appending(path: "\(name)/\(reference)/image.safetensors"), name: "image_u8"
        ).map(Float.init)
        record(
          psnr: Self.psnr(bytes, theirs, peak: 255), kind: "u8 vs \(reference)", label: label, minimum: minimum,
          into: results)
      }
      if let fullPrecision {
        record(
          psnr: Self.psnr(ours, fullPrecision), kind: "8-bit vs full", label: label, minimum: Self.minimumEightBitPSNR,
          into: results)
        // Reported, not judged: how far 8-bit is from the float32 reference.
        log(String(format: "    %@ image vs %@ PSNR %.2f dB", label, math, Self.psnr(ours, Self.floats(try mathDump.tensor("image")))))
      }
      return ours
    }
  }
#endif
