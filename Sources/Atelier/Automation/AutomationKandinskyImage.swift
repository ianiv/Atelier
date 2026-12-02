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
    /// the patch embedding and every dumped block's stream (block 0's insides too) under 5e-3, x0
    /// under 1e-2, no inf or NaN. `--attention-workaround off` keeps MFA's Neural Accelerator path
    /// (`ReCaVSRConfig.withAttentionWorkaround`, on by default). On an M5 Max (2026-12-01) that path
    /// gave no zeros or NaN here, but about 3× the error (worst block 6.4e-3, v 9.3e-3, x0 2.5e-3
    /// against 3.0e-3, 3.2e-3 and 7.2e-4 with the workaround), past the 5e-3 per-block bound.
    ///
    /// `--stage all`: the whole upscaler (`KandinskyImageSRUpscaler`) on each case's input file,
    /// its finished image above 40 dB against the math reference's and 35 dB against the official
    /// bf16 run's, as floats and as the truncated bytes the reference saves.
    ///
    /// Upscales one image, printing seconds per tile (the first, cold, apart) and peak memory, and
    /// with `--out DIR` (a temporary folder) writes the result there as a PNG:
    ///
    ///   Atelier --kandinsky-image-check --input FILE --weights WEIGHTS [--scale 1|2|4] [--creativity 0…8]
    ///           [--out DIR] [--attention-workaround on|off] [--quit]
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
      if let input = value("--input") {
        guard let weights = value("--weights") else {
          log("FAIL --kandinsky-image-check --input: pass --weights DIR (the published files, only read)")
          return finish()
        }
        let files = KandinskyImageSRFiles(root: URL(fileURLWithPath: weights, isDirectory: true), weights: .full)
        guard KandinskyImageSRFiles.missing(.full, in: files.root) == nil else {
          log("FAIL \(weights) doesn't hold the published Kandinsky ImageSR files")
          return finish()
        }
        let out = value("--out")
        if let out { requireScratch([out], for: "--kandinsky-image-check --input --out") }
        return kandinskyImageRun(
          files: files, input: input, scale: value("--scale").flatMap(Int.init) ?? 2,
          creativity: value("--creativity").flatMap(Int.init) ?? KandinskyImageSRConfig.defaultCreativity, out: out,
          attentionWorkaround: value("--attention-workaround").map { $0 != "off" }
            ?? KandinskyImageSRUpscaler.attentionWorkaroundByDefault,
          log: log, finish: finish)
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
          attentionWorkaround: value("--attention-workaround").map { $0 != "off" }
            ?? KandinskyImageSRUpscaler.attentionWorkaroundByDefault, verbose: args.contains("--verbose"), log: log)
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

    /// `--input`: one real image through `KandinskyImageSRUpscaler`, timed, written to `out`.
    nonisolated static func kandinskyImageRun(
      files: KandinskyImageSRFiles, input: String, scale: Int, creativity: Int, out: String?, attentionWorkaround: Bool,
      log: @escaping @Sendable (String) -> Void, finish: @escaping @Sendable () -> Void
    ) {
      DispatchQueue.global(qos: .userInitiated).async {
        defer { finish() }
        do {
          guard let image = KandinskyImageSRReferenceCheck.image(at: URL(fileURLWithPath: input)) else {
            log("FAIL can't read \(input)")
            return
          }
          let tiles = KandinskyImageSRTiling.tiles(width: image.width, height: image.height, scale: scale).count
          log("\(image.width)x\(image.height) at \(scale)x, creativity \(creativity): \(tiles) tiles -> \(image.width * scale)x\(image.height * scale)")
          let loadStarted = Date()
          let models = try KandinskyImageSRUpscaler.load(files, attentionWorkaround: attentionWorkaround)
          let memory = footprint()
          log(
            String(
              format: "loaded in %.1fs, memory %.1f GB (peak %.1f GB)", Date().timeIntervalSince(loadStarted),
              Double(memory.now) / 1e9, Double(memory.peak) / 1e9))
          var upscaler = KandinskyImageSRUpscaler(files: files, scale: scale, creativity: creativity)
          upscaler.attentionWorkaround = attentionWorkaround
          var tileStarted = Date()
          var seconds: [Double] = []
          let started = Date()
          let output = try upscaler.run(
            image: image, models: models,
            progress: { phase, done, total in
              guard phase == .upscaling else { return }
              if done > 0 {
                seconds.append(Date().timeIntervalSince(tileStarted))
                let memory = footprint()
                log(
                  String(
                    format: "tile %d/%d in %.2fs, memory %.1f GB (peak %.1f GB)", done, total, seconds.last!,
                    Double(memory.now) / 1e9, Double(memory.peak) / 1e9))
              }
              tileStarted = Date()
            }, shouldContinue: { true })
          let total = Date().timeIntervalSince(started)
          let warm = Array(seconds.dropFirst()).sorted()
          let mean = warm.isEmpty ? 0 : warm.reduce(0, +) / Double(warm.count)
          let median = warm.isEmpty ? 0 : warm[warm.count / 2]
          log(
            String(
              format: "PASS %d tiles in %.1fs after loading: first (cold) %.2fs, then %.2fs a tile (warm mean; median %.2fs); peak memory %.1f GB",
              seconds.count, total, seconds.first ?? 0, mean, median, Double(peakFootprint()) / 1e9))
          guard let out else { return }
          guard let result = ImageTensor.cgImage(from: output) else {
            log("FAIL couldn't make the image")
            return
          }
          let url = URL(fileURLWithPath: out, isDirectory: true).appending(
            path: "kandinsky-\(scale)x-c\(creativity)-\(result.width)x\(result.height).png")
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
    var verbose: Bool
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

    /// Relative L2 each compared tensor must stay under, by name.
    static func threshold(_ name: String) -> Float {
      switch name {
      case "x0": 1e-2
      // Reported, not judged: x0 (from v) and the decoded tile's PSNR are.
      case "decoded_raw", "v": 1
      default: 5e-3
      }
    }

    /// Decoded tiles and final images against the math reference, in dB over 0…1.
    static let minimumPSNR = 40.0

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
      let bad = c.nonFinite > 0 || !(c.relative < Self.threshold(name))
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
          log(
            String(
              format: "VAE loaded in %.2fs (encoder %@, decoder %@)", Date().timeIntervalSince(loadStarted),
              encoderInFloat32 ? "float32" : "half", decoderInFloat32 ? "float32" : "half"))
          for name in names {
            try checkVAE(case: name, vae: vae, graph: graph, results: results)
          }
        case "dit":
          try ReCaVSRConfig.withAttentionWorkaround(attentionWorkaround) {
            let loadStarted = Date()
            let transformer = try KandinskyImageSRTransformer(
              graph: graph, source: ReCaVSRCheckpoint(files.transformer, label: "Kandinsky ImageSR"), inspect: true)
            log(
              String(
                format: "DiT loaded in %.1fs, memory %.1f GB, attention workaround %@", Date().timeIntervalSince(loadStarted),
                Double(Automation.footprint().now) / 1e9, attentionWorkaround ? "on" : "off"))
            try checkRoPE(graph: graph, results: results)
            for name in names {
              try checkDiT(case: name, transformer: transformer, graph: graph, results: results)
            }
          }
        case "all":
          let loadStarted = Date()
          let models = try KandinskyImageSRUpscaler.load(files, attentionWorkaround: attentionWorkaround)
          log(String(format: "loaded in %.1fs, attention workaround %@", Date().timeIntervalSince(loadStarted), attentionWorkaround ? "on" : "off"))
          for name in names {
            try checkAll(case: name, models: models, attentionWorkaround: attentionWorkaround, results: results)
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
    func checkVAE(case name: String, vae: KandinskyImageSRVAE, graph: DynamicGraph, results: Results) throws {
      let manifest = try manifest(name)
      for tile in manifest.tiles {
        let label = "\(name).t\(tile.tile)"
        let dump = try ReCaVSRCheckpoint(
          directory.appending(path: "\(name)/math/tile_\(tile.tile).safetensors"), label: "reference")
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
        let preparation = Self.compare(prepared, Self.floats(pixels))
        let badPreparation = !(preparation.maxAbs <= 1e-5)
        if badPreparation { results.failed = true }
        log(String(format: "%@ %@ bicubic tile max abs %.3g (needs <= 1e-5)", badPreparation ? "BAD" : "ok ", label, preparation.maxAbs))

        let started = Date()
        let input = 2 * Self.channelsLast(pixels, graph: graph) - 1
        let mean = vae.mean(input)
        record(
          "vae_mean", label: label, ours: Self.channelsFirst(mean), theirs: Self.floats(try dump.tensor("vae_mean")),
          into: results)
        record(
          "lq", label: label, ours: Self.channelsFirst(KandinskyImageSRConfig.vaeScale * mean),
          theirs: Self.floats(try dump.tensor("lq")), into: results)
        let encoded = Date()
        let raw = vae.decode(Self.channelsLast(try dump.tensor("x0"), graph: graph))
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
        let c = Self.compare(ours, Self.floats(try dump.tensor(name)))
        let bad = !(c.maxAbs <= 1e-5)
        if bad { results.failed = true }
        log(String(format: "%@ %@ max abs %.3g (needs <= 1e-5)", bad ? "BAD" : "ok ", name, c.maxAbs))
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
      let condDump = try ReCaVSRCheckpoint(directory.appending(path: "\(name)/math/cond.safetensors"), label: "reference")
      let (cond, head) = transformer.conditioning(index)
      let headValues = Self.floats(head.rawValue.toCPU())
      let D = KandinskyImageSRConfig.hidden
      record("cond", label: name, ours: Self.floats(cond.rawValue.toCPU()), theirs: Self.floats(try condDump.tensor("cond")), into: results)
      record("head_shift", label: name, ours: Array(headValues[0..<D]), theirs: Self.floats(try condDump.tensor("head_shift")), into: results)
      record("head_scale", label: name, ours: Array(headValues[D...]), theirs: Self.floats(try condDump.tensor("head_scale")), into: results)
      for tile in manifest.tiles {
        let label = "\(name).t\(tile.tile)"
        let dump = try ReCaVSRCheckpoint(
          directory.appending(path: "\(name)/math/tile_\(tile.tile).safetensors"), label: "reference")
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

    /// The whole upscaler on case `name`'s input file against both references' final images:
    /// above 40 dB against the math reference and 35 dB against the official bf16 run, as floats
    /// and as the truncated bytes the reference saves.
    func checkAll(
      case name: String, models: KandinskyImageSRUpscaler.Models, attentionWorkaround: Bool, results: Results
    ) throws {
      let manifest = try manifest(name)
      let input = directory.deletingLastPathComponent().appending(path: "inputs/\(manifest.input)")
      guard let image = Self.image(at: input) else {
        log("FAIL \(name): can't read \(input.path)")
        results.failed = true
        return
      }
      // The pixels as the upscaler reads them, against the reference's.
      let math = try ReCaVSRCheckpoint(directory.appending(path: "\(name)/math/image.safetensors"), label: "reference")
      if let rgb = FlashVSRImages.rgb(image) {
        let ours = (0..<3).flatMap { c in (0..<(rgb.width * rgb.height)).map { Float(rgb.pixels[$0 * 3 + c]) / 255 } }
        let c = Self.compare(ours, Self.floats(try math.tensor("source")))
        let bad = !(c.maxAbs <= 1e-6)
        if bad { results.failed = true }
        log(String(format: "%@ %@ source pixels max abs %.3g", bad ? "BAD" : "ok ", name, c.maxAbs))
      }
      guard KandinskyImageSRConfig.timestep(scale: manifest.scale, creativity: manifest.creativity) == manifest.timestep else {
        log("FAIL \(name): creativity \(manifest.creativity) at \(manifest.scale)x isn't timestep \(manifest.timestep)")
        results.failed = true
        return
      }
      var upscaler = KandinskyImageSRUpscaler(files: files, scale: manifest.scale, creativity: manifest.creativity)
      upscaler.attentionWorkaround = attentionWorkaround
      var finished: Tensor<Float>?
      let started = Date()
      _ = try upscaler.run(
        image: image, models: models, progress: { _, _, _ in }, shouldContinue: { true },
        inspect: { tap, tensor in if tap == "image" { finished = tensor } })
      log(String(format: "%@ %d tiles in %.1fs", name, manifest.tiles.count, Date().timeIntervalSince(started)))
      guard let finished else { throw CancellationError() }
      // Ours NHWC → the dumps' NCHW.
      let hw = manifest.out_hw[0] * manifest.out_hw[1]
      let values = Self.floats(finished)
      let ours = (0..<3).flatMap { c in (0..<hw).map { values[$0 * 3 + c] } }
      let bytes = KandinskyImageSRUpscaler.bytes(finished).map(Float.init)
      let official = try ReCaVSRCheckpoint(
        directory.appending(path: "\(name)/official/image.safetensors"), label: "reference")
      for (reference, dump, minimum) in [("math", math, Self.minimumPSNR), ("official", official, 35.0)] {
        record(
          psnr: Self.psnr(ours, Self.floats(try dump.tensor("image"))), kind: "image vs \(reference)", label: name,
          minimum: minimum, into: results)
        let theirs = try ReCaVSRReferenceCheck.bytes(
          directory.appending(path: "\(name)/\(reference)/image.safetensors"), name: "image_u8"
        ).map(Float.init)
        record(
          psnr: Self.psnr(bytes, theirs, peak: 255), kind: "u8 vs \(reference)", label: name, minimum: minimum,
          into: results)
      }
    }
  }
#endif
