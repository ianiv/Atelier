#if os(macOS)
  @preconcurrency import Diffusion
  import Foundation
  @preconcurrency import NNC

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
    ///   Atelier --kandinsky-video-check --reference DUMPS --weights WEIGHTS [--stage geometry] [--case E,F]
    ///           [--verbose] [--quit]
    ///
    /// `--stage geometry`: each case's padding, base, tile grid and output size against its
    /// manifest; the ×2.25 bilinear pre-upscale (exact bytes) and the padded pixels against the
    /// dumped ones; π-Flow's two calls (σ, timestep, substeps) against the dumped schedule.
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
        let check = KandinskyVSRReferenceCheck(
          files: KandinskyVSRFiles(root: root, weights: .full), directory: URL(fileURLWithPath: reference, isDirectory: true),
          stage: value("--stage") ?? "geometry", cases: value("--case")?.split(separator: ",").map(String.init),
          verbose: args.contains("--verbose"), log: log)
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
        var name: String
        var shape: [Int]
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

    final class Results {
      var failed = false
    }

    func run() throws {
      struct Index: Decodable { var cases: [String: Ignored] }
      struct Ignored: Decodable { init(from _: Decoder) throws {} }
      let index = try JSONDecoder().decode(Index.self, from: Data(contentsOf: directory.appending(path: "vsr_manifest.json")))
      let names = (cases ?? index.cases.keys.sorted()).filter { index.cases[$0] != nil }
      guard !names.isEmpty else {
        log("FAIL no cases in \(directory.path)")
        return
      }
      try KandinskyVSRConfig.verify(in: files.root)
      let results = Results()
      log("stage \(stage), cases \(names.joined(separator: ", ")), weights \(files.root.path)")
      switch stage {
      case "geometry":
        for name in names { try checkGeometry(case: name, results: results) }
      default:
        log("FAIL unknown --stage \(stage)")
        results.failed = true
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
      for (call, theirs) in zip(KandinskyPiFlow.calls, m.schedule) {
        expect(
          Double(call.sigma) == theirs.sigma_src && Double(call.timestep) == theirs.t,
          "\(name): call σ \(call.sigma) t \(call.timestep) (reference σ \(theirs.sigma_src) t \(theirs.t))", results)
      }
      log("\(results.failed ? "..." : "ok ") \(label): geometry, \(g.tileCount) tiles, \(frames) frames")
    }
  }
#endif
