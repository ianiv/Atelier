#if os(macOS)
  import Foundation

  extension Automation {
    /// Checks Kandinsky ImageSR 2.0's files. For now one mode, which downloads only the small
    /// files every run reads (the configs and the 168 MB VAE, not the 7.9 GB transformer) from the
    /// pinned commit into DIR, a temporary folder (anything else is refused, nothing changed),
    /// then checks their sizes, that the configs are the bundle Atelier's constants describe
    /// (`KandinskyImageSRConfig.verify`) and what the folder then counts as installed:
    ///
    ///   Atelier --kandinsky-image-check --download-companions --into DIR [--quit]
    ///
    /// Never touches the models folder.
    static func kandinskyImageCheck() {
      let args = CommandLine.arguments
      let value: (String) -> String? = { name in
        guard let index = args.firstIndex(of: name), index + 1 < args.count else { return nil }
        return args[index + 1]
      }
      let started = Date()
      let log: @Sendable (String) -> Void = { message in
        print(String(format: "[%7.2fs] ", Date().timeIntervalSince(started)) + message)
        fflush(stdout)
      }
      func finish() { if args.contains("--quit") { AppLifecycle.quit() } }
      guard args.contains("--download-companions") else {
        log("FAIL --kandinsky-image-check: pass --download-companions --into DIR")
        finish()
        return
      }
      guard let into = value("--into") else {
        log("FAIL --kandinsky-image-check --download-companions: pass --into DIR (a temporary folder)")
        finish()
        return
      }
      requireScratch([into], for: "--kandinsky-image-check --download-companions")
      let root = URL(fileURLWithPath: into, isDirectory: true)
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
#endif
