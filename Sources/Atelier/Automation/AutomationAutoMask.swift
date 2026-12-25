#if os(macOS)
import SwiftUI

extension Automation {
  /// Auto masking through `CreateModel`'s entry points, on an image placed on the canvas (use a
  /// scratch `--project`; nothing is generated or saved):
  ///   Vision (`--subject`, or without `--sam`): a selection made straight after the image is
  ///     placed keeps its preview and “Select Subject” undo step once the Imported entry lands;
  ///     the subject under the first point (else the
  ///     image's center) and every subject: the mask isn't empty and holds the click; Fill paints
  ///     exactly the selection in the paint colour, leaving the mask alone, and one undo takes it
  ///     away and brings the selection back.
  ///   SAM 2.1 (`--sam`, downloading `--size` through the app's own download when it's missing):
  ///     the mask holds the positive point; the same prompt again skips the encoder; a negative
  ///     point inside the selection (a second `--point`, else pixels deep inside it, far from
  ///     the first in each of eight directions, until one does) takes at least a fifth of it away; Subtract after Add gives back the mask before;
  ///     Replace is one undo step; `--box` selects inside the box; and the Select tool's own
  ///     history: commit a selection, change a setting, add two points, then undo ×3 and redo ×3
  ///     through them in order (each undo of a point selecting again, its preview the same as a
  ///     fresh selection of those points), and undoing the commit brings back both the mask and
  ///     its points. Prints encoder and decoder timing.
  ///   Rectangle and Lasso (always; no model): the mode picked is remembered; a rectangle
  ///     previews exactly its pixels without touching the mask, as one “Select Rectangle” step,
  ///     and is a pending selection Generate would add; Add paints it and clears it (“Add
  ///     Selection”), undo brings the shape back and redo adds it again; a lasso triangle
  ///     (“Select Lasso”) previews about half the rectangle and Subtract takes exactly that away;
  ///     Replace makes a rectangle the whole mask; Fill paints exactly a lasso's pixels, leaving
  ///     the mask alone (“Fill Selection”); Generate's auto-add commits a shape preview; with SAM
  ///     installed a click afterwards drops the shape.
  ///   Grow and Shrink (always; no model): the step picked is remembered; Shrink takes exactly 8 px
  ///     off each side of a rectangle (“Shrink Selection”) and Grow gives back exactly the
  ///     rectangle (“Grow Selection”); undo and redo go one click at a time; clicks made faster than
  ///     they're worked out end at their total; Add and Fill take the grown selection and undoing
  ///     either brings it back grown; shrunk to nothing it can't be added, and Grow brings it back;
  ///     Generate waits for a grow and adds the result; a new shape starts unadjusted. With SAM
  ///     installed another point keeps the amount, and its undo too. Prints how long a grow of a
  ///     6000×4000 selection takes.
  /// Points and box are in the input's pixels. `--snapshot-dir` saves the mask over the image
  /// after each part. Prints PASS/FAIL lines.
  ///
  /// `--model` picks an image model first when the selected one is a video model (masks are for
  /// image models).
  ///
  ///   Atelier --automask-check --project NAME --input FILE [--point x,y]… [--box x,y,w,h]
  ///           [--subject] [--sam] [--size tiny|small|large] [--model M] [--snapshot-dir DIR] [--quit]
  static func autoMaskCheck(_ model: CreateModel, navigation: Navigation, layouts: LayoutStore, presets: PresetStore) {
    // Select's Fill changes the paint colour and recent colours; the user's come back at the end.
    let restoreSettings = keepCanvasSettings(model)
    let args = CommandLine.arguments
    func value(_ name: String) -> String? {
      guard let index = args.firstIndex(of: name), index + 1 < args.count else { return nil }
      return args[index + 1]
    }
    func numbers(_ text: String) -> [Double] { text.split(separator: ",").compactMap { Double($0) } }
    let points = args.indices.filter { args[$0] == "--point" && $0 + 1 < args.count }
      .map { numbers(args[$0 + 1]) }.filter { $0.count == 2 }.map { CGPoint(x: $0[0], y: $0[1]) }
    let box = value("--box").map(numbers).flatMap { $0.count == 4 ? CGRect(x: $0[0], y: $0[1], width: $0[2], height: $0[3]) : nil }
    let usesSAM = args.contains("--sam")
    let usesSubject = args.contains("--subject") || !usesSAM
    let size = value("--size").flatMap(SAMFiles.Size.init(rawValue:)) ?? .small
    let snapshots = value("--snapshot-dir").map { URL(fileURLWithPath: $0) }
    Task { @MainActor in
      var failures = 0
      func check(_ ok: Bool, _ message: String) {
        if !ok { failures += 1 }
        print("\(ok ? "PASS" : "FAIL") \(message)")
        fflush(stdout)
      }
      func note(_ message: String) {
        print(message)
        fflush(stdout)
      }
      @MainActor func finish() {
        restoreSettings()
        print(failures == 0 ? "automask check: all passed" : "automask check: \(failures) failed")
        fflush(stdout)
        if args.contains("--quit") { AppLifecycle.quit() }
      }
      func ms(_ duration: Duration?) -> String {
        guard let duration else { return "skipped" }
        let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        return String(format: "%.0f ms", seconds * 1000)
      }
      @MainActor func painted(at point: CGPoint) -> Bool {
        guard let image = model.image, let mask = model.canvasMask else { return false }
        let x = Int(point.x), y = Int(point.y)
        guard (0..<image.width).contains(x), (0..<image.height).contains(y) else { return false }
        // One row is enough: the coverage is drawn for the whole image, then read at the point.
        return mask.coverage(width: image.width, height: image.height)[y * image.width + x] != 0
      }
      @MainActor func paintedPixels() -> Int { model.canvasMaskStats?.paintedPixels ?? 0 }
      @MainActor func snapshot(_ name: String) {
        guard let snapshots, let overlay = model.canvasMaskOverlay(), let png = ImageTensor.png(overlay) else { return }
        try? FileManager.default.createDirectory(at: snapshots, withIntermediateDirectories: true)
        try? png.write(to: snapshots.appending(path: "automask-\(name).png"))
      }

      while !model.history.isLoaded || model.models.isEmpty || model.settings == nil || model.isBusy {
        try? await Task.sleep(for: .milliseconds(100))
      }
      guard let path = value("--input"), let input = ImageLoader.image(at: URL(fileURLWithPath: path)) else {
        check(false, "--input FILE is required and must be readable")
        return finish()
      }
      if let file = value("--model") {
        model.selectedModel = file
        try? await Task.sleep(for: .milliseconds(200))
        while model.isBusy { try? await Task.sleep(for: .milliseconds(100)) }
      }
      model.layout = nil
      let stepBeforeImport = model.history.currentTensorId
      model.placeOnCanvas(input)
      model.canvasTool = .select
      guard model.canPaintMask else {
        check(false, "the mask can be painted (Edit mode, an image model on this device; model \(model.selectedModel ?? "none"))")
        return finish()
      }
      let center = CGPoint(x: Double(input.width) / 2, y: Double(input.height) / 2)
      let click = points.first ?? center
      note("input \(input.width)×\(input.height), click \(Int(click.x)),\(Int(click.y))")

      if usesSubject {
        // The image's Imported entry lands seconds later in a big project, giving the canvas its
        // step (`adoptImport`): a selection made before that stays, with its undo step. Selected
        // straight after the drop, then waited out, so the rest doesn't depend on project size.
        do {
          let history = UndoManager()
          history.groupsByEvent = false
          history.beginUndoGrouping()
          model.autoMask.selectSubject(at: click, model: model, undoManager: history)
          history.endUndoGrouping()
          while model.autoMask.isBusy { try? await Task.sleep(for: .milliseconds(50)) }
          let landedBefore = model.history.currentTensorId != stepBeforeImport
          let prompt = model.autoMask.prompt
          await model.flushEntries()
          let landed = model.history.currentItem?.entryReason == .imported
          let previewKept = model.autoMask.preview != nil, samePrompt = model.autoMask.prompt == prompt
          let nextUndo = history.canUndo ? history.undoActionName : "nothing"
          let detail = "(entry landed \(landed), preview \(previewKept), points \(samePrompt), next to undo “\(nextUndo)”)"
          if landedBefore {
            // Nothing to hold the write back with: a quick write leaves the race untested.
            note("SKIP import: the Imported entry landed before the selection finished, so the race wasn't exercised \(detail)")
          } else {
            check(
              landed && previewKept && samePrompt && nextUndo == "Select Subject",
              "import: a selection made before the Imported entry lands survives it \(detail)")
          }
          model.autoMask.clearPoints(model: model, undoManager: nil)
        }
        model.clearMask(undoManager: nil)
        do {
          let outcome = try await model.autoMaskSubject(at: click, mode: .replace, undoManager: nil)
          check(outcome.selectedPixels > 0 && paintedPixels() > 0, "subject: the mask isn't empty (\(paintedPixels()) px) in \(ms(outcome.decodeTime))")
          check(painted(at: click), "subject: the mask holds the click")
          snapshot("subject")
        } catch {
          check(false, "subject under the click: \(error.localizedDescription)")
        }
        do {
          model.clearMask(undoManager: nil)
          let outcome = try await model.autoMaskSubject(mode: .add, undoManager: nil)
          check(outcome.selectedPixels > 0, "subject: every subject selects something (\(outcome.selectedPixels) px)")
        } catch {
          check(false, "every subject: \(error.localizedDescription)")
        }
        // Select's Fill: the selection painted with the paint colour, one step that puts the
        // points back.
        do {
          model.clearMask(undoManager: nil)
          model.clearPaint(undoManager: nil)
          model.autoMask.clearPoints(model: model, undoManager: nil)
          let history = UndoManager()
          history.groupsByEvent = false
          model.paintColor = CanvasPaint.Color(red: 0, green: 0.5, blue: 1)
          history.beginUndoGrouping()
          model.autoMask.selectSubject(at: click, model: model, undoManager: history)
          history.endUndoGrouping()
          while model.autoMask.isBusy { try? await Task.sleep(for: .milliseconds(50)) }
          let prompt = model.autoMask.prompt
          guard let preview = model.autoMask.preview else {
            check(false, "fill: the subject is selected (\(model.autoMask.failure ?? "no preview"))")
            throw CancellationError()
          }
          history.beginUndoGrouping()
          let filled = model.fillAutoMaskPreview(undoManager: history)
          history.endUndoGrouping()
          let layer = model.canvasPaint?.layer(width: input.width, height: input.height)
          let alpha = layer.flatMap { CanvasMask.alpha(of: $0, width: input.width, height: input.height) }
          let covered = alpha.map { $0.map { $0 != 0 ? UInt8(255) : 0 } }
          let selected = preview.coverage.map { $0 != 0 ? UInt8(255) : 0 }
          check(
            filled && covered == selected && model.canvasMask == nil && model.autoMask.points.isEmpty
              && model.autoMask.preview == nil && history.undoActionName == "Fill Selection",
            "fill: Fill paints exactly the selection (\(selected.count(where: { $0 != 0 })) px), leaves the mask alone and clears the selection, one “Fill Selection” step")
          history.undo()
          while model.autoMask.isBusy { try? await Task.sleep(for: .milliseconds(50)) }
          // What's left to undo is the Select Subject step the selection was made with.
          let noPaint = model.canvasPaint == nil, samePrompt = model.autoMask.prompt == prompt
          let previewBack = model.autoMask.preview != nil, nextUndo = history.canUndo ? history.undoActionName : "nothing"
          check(
            noPaint && samePrompt && previewBack && nextUndo == "Select Subject",
            "fill: one ⌘Z takes the paint away and brings back the selection (paint gone \(noPaint), selection back \(samePrompt), preview \(previewBack), next to undo “\(nextUndo)”)")
          model.autoMask.clearPoints(model: model, undoManager: nil)
        } catch {}
      }

      if usesSAM {
        if SAMFiles.installed(size) == nil {
          guard let folder = SAMFiles.downloadFolder else {
            check(false, "SAM 2.1 \(size.title) isn't installed and no models folder can take a download")
            return finish()
          }
          note("downloading SAM 2.1 \(size.title) into \(SAMFiles.folder(size, in: folder).path)…")
          let progress = Task { @MainActor in
            var last = -1
            while !Task.isCancelled {
              let percent = Int(SAMDownload.shared.fraction * 100)
              if percent / 10 != last / 10 {
                note("  \(percent)%")
                last = percent
              }
              try? await Task.sleep(for: .milliseconds(500))
            }
          }
          do {
            try await SAMDownload.shared.download(size)
          } catch {
            progress.cancel()
            check(false, "SAM 2.1 \(size.title) downloads: \(error.localizedDescription)")
            return finish()
          }
          progress.cancel()
        }
        check(SAMFiles.installed(size) != nil, "SAM 2.1 \(size.title) is installed")
        model.autoMask.size = size
        model.clearMask(undoManager: nil)
        let positive = SAMSegmenter.Point(location: click, positive: true)
        do {
          let first = try await model.autoMask(points: [positive], mode: .replace, undoManager: nil)
          let whole = paintedPixels()
          check(whole > 0 && painted(at: click), "sam: the mask holds the positive point (\(whole) px, score \(String(format: "%.2f", first.score ?? 0)))")
          note("sam timing, first click: encoder \(ms(first.encodeTime)), decoder \(ms(first.decodeTime)) (first runs warm up the GPU; loading not counted)")
          snapshot("sam-point")
          let again = try await model.autoMask(points: [positive], mode: .replace, undoManager: nil)
          check(again.encodeTime == nil && paintedPixels() == whole, "sam: the same image again skips the encoder (decoder \(ms(again.decodeTime)))")

          // A negative point inside the selection takes a clear part of it away. With a second
          // --point: both points selected, then the second marked to leave out instead (SAM keeps
          // a box's whole content however it's marked inside, so the box isn't used here).
          // Without: the click's selection, then left out a pixel deep inside it (a third of the
          // deepest's distance from the edge or more), as far from the click as it goes: the
          // farthest in each of eight directions, tried nearest-last until one carves a part away.
          // A pixel farthest from the click alone lands on a thin tip (a teapot's spout), and one
          // in the middle of a single part takes nothing away, so neither proves anything.
          var base = [positive]
          let second = points.dropFirst().first
          if let second { base.append(SAMSegmenter.Point(location: second, positive: true)) }
          _ = try await model.autoMask(points: base, mode: .replace, undoManager: nil)
          if second != nil { base.removeLast() }
          let selected = paintedPixels()
          var candidates = second.map { [$0] } ?? []
          if second == nil, let selection = model.canvasMask?.coverage(width: input.width, height: input.height) {
            let edge = Self.edgeDistance(selection, width: input.width, height: input.height)
            let depth = (edge.max() ?? 0) / 3
            var farthest = [(distance: Double, point: CGPoint)?](repeating: nil, count: 8)
            for y in stride(from: 0, to: input.height, by: 2) {
              for x in stride(from: 0, to: input.width, by: 2) where depth > 0 && edge[y * input.width + x] >= depth {
                let dx = Double(x) - click.x, dy = Double(y) - click.y
                let distance = hypot(dx, dy)
                let sector = (Int(((atan2(dy, dx) + .pi) / (2 * .pi) * 8).rounded(.down)) % 8 + 8) % 8
                if distance > farthest[sector]?.distance ?? 0 { farthest[sector] = (distance, CGPoint(x: x, y: y)) }
              }
            }
            candidates = farthest.compactMap(\.self).sorted { $0.distance > $1.distance }.map(\.point)
          }
          var report = "no point deep inside the selection"
          var carved = false
          for (index, negative) in candidates.enumerated() {
            let wasSelected = painted(at: negative)
            let shrunk = try await model.autoMask(
              points: base + [SAMSegmenter.Point(location: negative, positive: false)], mode: .replace, undoManager: nil)
            let after = paintedPixels()
            carved = wasSelected && !painted(at: negative) && Double(after) < Double(selected) * 0.8
            report =
              "at \(Int(negative.x)),\(Int(negative.y)) (try \(index + 1) of \(candidates.count)): \(selected) → \(after) px, \(Int((1 - Double(after) / Double(max(selected, 1))) * 100))% less, decoder \(ms(shrunk.decodeTime))"
            if carved { break }
          }
          check(carved, "sam: a negative point inside the selection takes at least a fifth of it away (\(report))")
          snapshot("sam-negative")

          // Subtract after Add gives back what was there: a rectangle away from the selection.
          model.clearMask(undoManager: nil)
          _ = try await model.autoMask(points: [positive], mode: .replace, undoManager: nil)
          let selectionBounds = model.canvasMaskStats?.bounds ?? .zero
          let side = Double(min(input.width, input.height)) / 8
          let corners = [
            CGRect(x: 0, y: 0, width: side, height: side),
            CGRect(x: Double(input.width) - side, y: 0, width: side, height: side),
            CGRect(x: 0, y: Double(input.height) - side, width: side, height: side),
            CGRect(x: Double(input.width) - side, y: Double(input.height) - side, width: side, height: side),
          ]
          if let corner = corners.first(where: { !$0.intersects(selectionBounds) }) {
            model.clearMask(undoManager: nil)
            model.addMaskStrokes([.rect(corner)], undoManager: nil)
            let before = model.canvasMask?.coverage(width: input.width, height: input.height)
            _ = try await model.autoMask(points: [positive], mode: .add, undoManager: nil)
            let added = paintedPixels()
            _ = try await model.autoMask(points: [positive], mode: .subtract, undoManager: nil)
            let after = model.canvasMask?.coverage(width: input.width, height: input.height)
            check(after == before && added > paintedPixels(), "sam: Subtract after Add gives back the mask before (\(added) → \(paintedPixels()) px)")
          } else {
            note("sam: the selection reaches every corner; Subtract after Add not checked")
          }

          // Replace is one undo step.
          let undo = UndoManager()
          undo.groupsByEvent = false
          model.clearMask(undoManager: nil)
          model.addMaskStrokes([.rect(corners[0])], undoManager: nil)
          let previous = model.canvasMask
          undo.beginUndoGrouping()
          _ = try await model.autoMask(points: [positive], mode: .replace, undoManager: undo)
          undo.endUndoGrouping()
          let replaced = model.canvasMask
          undo.undo()
          check(replaced != previous && model.canvasMask == previous, "sam: Replace undoes in one step")

          // The Select tool's steps in the one history, among a setting's.
          do {
            model.clearMask(undoManager: nil)
            model.autoMask.clearPoints(model: model, undoManager: nil)
            let history = UndoManager()
            history.groupsByEvent = false
            /// One user action: its own undo group, as an event gives it.
            @MainActor func act(_ body: () -> Void) async {
              history.beginUndoGrouping()
              body()
              history.endUndoGrouping()
              try? await Task.sleep(for: .milliseconds(20))
              while model.autoMask.isBusy { try? await Task.sleep(for: .milliseconds(50)) }
            }
            @MainActor func step(_ body: () -> Void) async {
              body()
              try? await Task.sleep(for: .milliseconds(20))
              while model.autoMask.isBusy { try? await Task.sleep(for: .milliseconds(50)) }
            }
            /// The preview is SAM's selection of the points shown (no older run's).
            @MainActor func previewMatches() async -> Bool {
              let session = model.autoMask
              guard !session.points.isEmpty else { return session.preview == nil }
              guard let preview = session.preview,
                    let fresh = try? await model.samSelection(SAMSegmenter.Prompt(points: session.points, box: session.box), size: size)
              else { return false }
              return preview.coverage == fresh.selection.coverage
            }
            let p2 = SAMSegmenter.Point(location: CGPoint(x: click.x + 6, y: click.y + 6), positive: true)
            let p3 = SAMSegmenter.Point(location: CGPoint(x: click.x - 6, y: click.y - 6), positive: false)
            await act { model.autoMask.addPoint(click, positive: true, model: model, undoManager: history) }
            check(history.undoActionName == "Add Point" && model.autoMask.preview != nil, "history: a click is an “Add Point” step (\(history.undoActionName))")
            await act { model.commitAutoMaskPreview(mode: .add, undoManager: history) }
            let committed = model.canvasMask
            check(
              committed != nil && model.autoMask.points.isEmpty && history.undoActionName == "Add Selection",
              "history: Add commits the selection and clears the points, one “Add Selection” step")
            let stepsBefore = model.settings?.steps ?? 0
            await act {
              if let steps = SettingsRegistry.byID["steps"] { model.set(steps, to: .number(Double(stepsBefore + 3)), undoManager: history) }
            }
            check(model.settings?.steps == stepsBefore + 3, "history: a setting changes (\(history.undoActionName))")
            await act { model.autoMask.addPoint(p2.location, positive: true, model: model, undoManager: history) }
            // The second point right after the first, before its preview comes: the newer run wins.
            history.beginUndoGrouping()
            model.autoMask.addPoint(p3.location, positive: false, model: model, undoManager: history)
            history.endUndoGrouping()
            await step {}
            var matches = await previewMatches()
            check(
              model.autoMask.points == [p2, p3] && history.undoActionName == "Exclude Point" && matches,
              "history: two more points, the second an “Exclude Point” step; the preview is theirs")
            await step { history.undo() }
            matches = await previewMatches()
            check(model.autoMask.points == [p2] && matches, "history: undo 1 takes the second point away and selects again")
            await step { history.undo() }
            check(model.autoMask.points.isEmpty && model.autoMask.preview == nil && model.canvasMask == committed, "history: undo 2 takes the first point away")
            await step { history.undo() }
            check(model.settings?.steps == stepsBefore && model.canvasMask == committed, "history: undo 3 puts the setting back, the mask unchanged")
            await step { history.redo() }
            check(model.settings?.steps == stepsBefore + 3, "history: redo 1 changes the setting again")
            await step { history.redo() }
            matches = await previewMatches()
            check(model.autoMask.points == [p2] && matches, "history: redo 2 adds the first point again")
            await step { history.redo() }
            matches = await previewMatches()
            check(model.autoMask.points == [p2, p3] && matches && !history.canRedo, "history: redo 3 adds the second, and that's the end")
            // Back past the setting to the commit: undoing it brings back the mask and its points.
            for _ in 0..<3 { await step { history.undo() } }
            check(history.undoActionName == "Add Selection", "history: next to undo is the commit (\(history.undoActionName))")
            await step { history.undo() }
            matches = await previewMatches()
            check(
              model.canvasMask == nil && model.autoMask.points == [SAMSegmenter.Point(location: click, positive: true)] && matches,
              "history: undoing the commit takes the selection out of the mask and puts its point back")
            await step { history.redo() }
            check(model.canvasMask == committed && model.autoMask.points.isEmpty, "history: redoing it commits it again")
            // Another SAM size starts the selection over, as one step that puts both back.
            let otherSize: SAMFiles.Size = size == .tiny ? .small : .tiny
            await act { model.autoMask.addPoint(click, positive: true, model: model, undoManager: history) }
            await act { model.autoMask.setSize(otherSize, model: model, undoManager: history) }
            check(
              model.autoMask.size == otherSize && model.autoMask.points.isEmpty && history.undoActionName == "Change SAM Size",
              "history: a size change clears the points, one “Change SAM Size” step")
            await step { history.undo() }
            matches = await previewMatches()
            check(model.autoMask.size == size && model.autoMask.points.count == 1 && matches, "history: undoing it brings back the size and the point, selected again")
            await step { history.redo() }
            check(model.autoMask.size == otherSize && model.autoMask.points.isEmpty, "history: redoing it changes the size again")
            await step { history.undo() }
            check(model.autoMask.size == size && model.autoMask.points.count == 1, "history: and undoing again puts it back")
            // Generate with a selection not yet in the mask adds it first, as Add does. Then,
            // under that run's preview, undoing the add brings the points back and the selection
            // waits for the image (no error), rather than failing.
            if var settings = model.settings {
              settings.steps = 2
              settings.width = 512
              settings.height = 512
              model.settings = settings
              model.canvasMode = .edit
              @MainActor func runningMask() -> Bool { model.queue.running?.request?.mask != nil }
              // A selection still being worked out is waited for.
              model.clearMask(undoManager: nil)
              model.autoMask.clearPoints(model: model, undoManager: nil)
              history.beginUndoGrouping()
              model.autoMask.addPoint(click, positive: true, model: model, undoManager: history)
              history.endUndoGrouping()
              let decoding = model.autoMask.isBusy
              model.generate(undoManager: history)
              let addedAtOnce = model.canvasMask != nil
              for _ in 0..<1500 where model.canvasMask == nil || !model.isBusy {
                try? await Task.sleep(for: .milliseconds(20))
              }
              check(
                decoding && !addedAtOnce && model.canvasMask != nil && runningMask() && history.undoActionName == "Add Selection"
                  && model.autoMask.points.isEmpty,
                "generate: a selection still decoding is awaited, then added to the mask (“\(history.undoActionName)”), and the run carries it")
              while model.isBusy { try? await Task.sleep(for: .milliseconds(100)) }
              check(model.canEditMask && model.canvasUndoImage === model.image, "generate: once the result lands, it's the image mask steps go on")

              // A selection ready: added at once, the run carries the mask.
              let second = SAMSegmenter.Point(location: CGPoint(x: click.x + 6, y: click.y + 6), positive: true)
              model.clearMask(undoManager: nil)
              model.autoMask.clearPoints(model: model, undoManager: nil)
              await act { model.autoMask.addPoint(click, positive: true, model: model, undoManager: history) }
              await act { model.autoMask.addPoint(second.location, positive: true, model: model, undoManager: history) }
              let request = model.screenRequest()
              check(request?.mask == nil, "generate: before it, the selection isn't in the mask a run would take")
              model.generate(undoManager: history)
              check(
                model.canvasMask != nil && history.undoActionName == "Add Selection" && model.autoMask.points.isEmpty
                  && (runningMask() || model.queue.waiting.last?.request?.mask != nil),
                "generate: a ready selection is added first, one “Add Selection” step, and the queued run carries the mask")
              var covered = false
              for _ in 0..<3000 where model.isBusy {
                if !model.canvasShowsImage, model.canvasUndoImage != nil {
                  covered = true
                  break
                }
                try? await Task.sleep(for: .milliseconds(5))
              }
              if covered, !model.canvasShowsImage, model.isBusy {
                history.undo()
                let session = model.autoMask
                check(
                  session.points == [SAMSegmenter.Point(location: click, positive: true), second] && session.selectionWaits
                    && session.failure == nil && session.preview == nil && model.canvasMask == nil,
                  "history: undoing the add under the run's preview takes it out and brings the points back, selecting once the image shows (points \(session.points.count), waits \(session.selectionWaits), failure \(session.failure ?? "none"))")
              } else {
                print("SKIP history: no run preview covered the canvas to undo under")
              }
              while model.isBusy { try? await Task.sleep(for: .milliseconds(100)) }
            }
            // Generate while a selection is still being worked out: held, once.
            do {
              @MainActor func jobs() -> Int { (model.queue.running == nil ? 0 : 1) + model.queue.waiting.count }
              @MainActor func idle() async { while model.isBusy || model.waitsForSelection { try? await Task.sleep(for: .milliseconds(50)) } }
              await idle()
              model.clearMask(undoManager: nil)
              model.autoMask.clearPoints(model: model, undoManager: nil)
              history.beginUndoGrouping()
              model.autoMask.addPoint(click, positive: true, model: model, undoManager: history)
              history.endUndoGrouping()
              model.generate(undoManager: history)
              let held = model.waitsForSelection && !model.canPressGenerate && model.statusNote == "Adding the selection…"
              model.generate(undoManager: history)
              while model.waitsForSelection { try? await Task.sleep(for: .milliseconds(10)) }
              check(held && jobs() == 1 && model.canvasMask != nil, "generate: pressed twice while the selection is worked out, it's held (“Adding the selection…”) and queues one run (\(jobs()))")
              await idle()

              // The canvas changing during the wait drops the run.
              model.clearMask(undoManager: nil)
              model.autoMask.clearPoints(model: model, undoManager: nil)
              history.beginUndoGrouping()
              model.autoMask.addPoint(click, positive: true, model: model, undoManager: history)
              history.endUndoGrouping()
              model.generate(undoManager: history)
              let waited = model.waitsForSelection
              if let current = model.image, let copy = current.copy() { model.placeOnCanvas(copy) }
              while model.waitsForSelection { try? await Task.sleep(for: .milliseconds(10)) }
              check(
                waited && jobs() == 0 && model.canvasMask == nil && (model.statusNote ?? "").contains("canvas changed"),
                "generate: another image during the wait drops the run, saying so (“\(model.statusNote ?? "")”)")

              // A selection that failed: the run goes without it, saying so. Vision finds no subject
              // in a plain gray image.
              if let gray = Self.gray(width: 512, height: 512) {
                model.placeOnCanvas(gray)
                model.autoMask.follow(model.image)
                history.beginUndoGrouping()
                model.autoMask.selectSubject(model: model, undoManager: history)
                history.endUndoGrouping()
                while model.autoMask.isBusy { try? await Task.sleep(for: .milliseconds(20)) }
                let failed = model.autoMask.failure != nil && model.hasPendingSelection
                model.generate(undoManager: history)
                let note = model.statusNote ?? ""
                check(
                  failed && note.contains("wasn't added") && jobs() == 1 && model.canvasMask == nil,
                  "generate: a failed selection is left out and the run goes, saying so (“\(note)”)")
                await idle()
              }

              // An agent's call cancelled while it waits: it stops at once and adds nothing.
              if let current = model.image, let copy = input.copy() ?? current.copy() {
                model.placeOnCanvas(copy)
                model.autoMask.follow(model.image)
                model.clearMask(undoManager: nil)
                model.autoMask.addPoint(click, positive: true, model: model, undoManager: nil)
                let tools = AgentTools(create: model, presets: presets)
                let started = Task { @MainActor () -> Bool in
                  do {
                    _ = try await tools.call("generate", arguments: ["use_app_settings": true, "use_canvas": true]) { _ in }
                    return true
                  } catch {
                    return false
                  }
                }
                try? await Task.sleep(for: .milliseconds(30))
                let stillDecoding = model.autoMask.isBusy
                // The call hasn't answered yet, so its job's id comes from list_jobs: this
                // AgentTools has run nothing else.
                let listed = (try? await tools.call("list_jobs", arguments: [:]) { _ in })
                  .flatMap { ($0["content"] as? [[String: Any]])?.first?["text"] as? String }
                  .flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) } as? [[String: Any]]
                let jobID = listed?.first?["job_id"] as? String ?? ""
                _ = try? await tools.call("cancel_job", arguments: ["job_id": jobID]) { _ in }
                let cancelledAt = ContinuousClock.now
                // The main actor stays free: a short sleep comes back about on time.
                try? await Task.sleep(for: .milliseconds(50))
                let lag = ContinuousClock.now - cancelledAt
                let failedCall = await started.value == false
                while model.autoMask.isBusy { try? await Task.sleep(for: .milliseconds(20)) }
                check(
                  stillDecoding && lag < .seconds(1) && failedCall && model.canvasMask == nil && jobs() == 0
                    && model.autoMask.preview != nil,
                  "agents: a use_canvas call cancelled while the selection is worked out returns at once and adds nothing (main actor back in \(lag))")
                model.autoMask.clearPoints(model: model, undoManager: nil)
              }
            }
            // A step on an image that's gone leaves the history and never reaches another image.
            await act { model.autoMask.addPoint(click, positive: true, model: model, undoManager: history) }
            await act { model.addMaskStrokes([.rect(corners[0])], actionName: "Brush Stroke", undoManager: history) }
            let other = CanvasMask(rects: [corners[3]])
            // Another image (a copy: placing the very same image object again would be the same
            // image to the Select tool).
            if let copy = input.copy() { model.placeOnCanvas(copy) }
            // The Select tool follows the canvas image as the view updates.
            model.autoMask.follow(model.image)
            model.setMask(other, actionName: "Brush Stroke", undoManager: nil)
            let undoable = history.canUndo
            await step { if history.canUndo { history.undo() } }
            check(
              !undoable && model.canvasMask == other && model.autoMask.points.isEmpty,
              "history: after another image goes on the canvas, the old image's steps are gone, so ⌘Z can't reach the new one (undoable \(undoable), mask \(model.canvasMask == other ? "kept" : "changed"), points \(model.autoMask.points.count))")
            model.clearMask(undoManager: nil)
          }

          if let box {
            model.clearMask(undoManager: nil)
            let boxed = try await model.autoMask(points: [], box: box, mode: .replace, undoManager: nil)
            let bounds = model.canvasMaskStats?.bounds
            check(
              boxed.selectedPixels > 0 && bounds.map { box.insetBy(dx: -16, dy: -16).contains($0) } == true,
              "sam: a box selects inside it (bounds \(bounds.map { "\($0)" } ?? "none"), decoder \(ms(boxed.decodeTime)))")
            snapshot("sam-box")
          }
        } catch {
          check(false, "sam: \(error.localizedDescription)")
        }
      }
      await shapesCheck(model, input: input, check: check, painted: painted, paintedPixels: paintedPixels, snapshot: snapshot)
      await growCheck(model, input: input, check: check, note: note, paintedPixels: paintedPixels, snapshot: snapshot)
      model.clearMask(undoManager: nil)
      // The Select tool as it looks with a preview, for the eye.
      if let snapshots {
        navigation.section = .create
        ensureWindow(model, navigation: navigation, layouts: layouts, presets: presets)
        if usesSAM {
          model.autoMask.addPoint(click, positive: true, model: model)
        } else {
          model.autoMask.selectSubject(at: click, model: model)
        }
        while model.autoMask.isBusy { try? await Task.sleep(for: .milliseconds(100)) }
        try? await Task.sleep(for: .milliseconds(500))
        Automation.snapshot(to: snapshots.appending(path: "automask-window.png"))
        note("window snapshot: \(FileManager.default.fileExists(atPath: snapshots.appending(path: "automask-window.png").path) ? "saved" : "no window (window \(AutomationWindows.mainWindowNumber))")")
        model.autoMask.clearPoints(model: model, undoManager: nil)
      }
      finish()
    }
  }

  /// The Rectangle and Lasso part of `autoMaskCheck` (see there).
  private static func shapesCheck(
    _ model: CreateModel, input: CGImage, check: (Bool, String) -> Void, painted: (CGPoint) -> Bool, paintedPixels: () -> Int,
    snapshot: (String) -> Void
  ) async {
    model.clearMask(undoManager: nil)
    model.clearPaint(undoManager: nil)
    model.autoMask.clearPoints(model: model, undoManager: nil)
    model.autoMask.selectMode = .lasso
    check(
      UserDefaults.standard.string(forKey: AutoMaskSession.selectModeKey) == SelectMode.lasso.rawValue,
      "shapes: the Select mode picked is remembered")
    let history = UndoManager()
    history.groupsByEvent = false
    func settle() async {
      while model.autoMask.isBusy { try? await Task.sleep(for: .milliseconds(20)) }
    }
    func select(_ shape: SelectionShape) async {
      history.beginUndoGrouping()
      model.autoMask.setShape(shape, model: model, undoManager: history)
      history.endUndoGrouping()
      await settle()
    }
    func nextUndo() -> String { history.canUndo ? history.undoActionName : "nothing" }
    let width = Double(input.width), height = Double(input.height)
    let imageSize = CGSize(width: width, height: height)
    let rect = CGRect(x: (width / 4).rounded(), y: (height / 4).rounded(), width: (width / 2).rounded(), height: (height / 4).rounded())
    let rectArea = Int(rect.width * rect.height)
    let inside = CGPoint(x: rect.midX, y: rect.midY)

    await select(.rect(rect))
    let preview = model.autoMask.preview
    check(
      preview?.selectedPixels == rectArea && preview?.stroke != nil && model.canvasMask == nil && nextUndo() == "Select Rectangle",
      "shapes: a rectangle previews exactly its \(rectArea) px (\(preview?.selectedPixels ?? 0)) and leaves the mask alone, one “Select Rectangle” step (next to undo “\(nextUndo())”, \(model.autoMask.failure ?? "no failure"))")
    check(model.hasPendingSelection, "shapes: the rectangle is a pending selection Generate would add")

    history.beginUndoGrouping()
    let added = model.commitAutoMaskPreview(mode: .add, undoManager: history)
    history.endUndoGrouping()
    check(
      added && paintedPixels() == rectArea && painted(inside) && model.autoMask.shape == nil && model.autoMask.preview == nil
        && nextUndo() == "Add Selection",
      "shapes: Add paints the rectangle (\(paintedPixels()) px) and clears the selection, one “Add Selection” step (next to undo “\(nextUndo())”)")
    snapshot("shape-rect")
    history.undo()
    await settle()
    check(
      model.canvasMask == nil && model.autoMask.shape == .rect(rect) && model.autoMask.preview?.selectedPixels == rectArea,
      "shapes: undoing Add takes the mask away and brings back the rectangle and its preview")
    history.redo()
    await settle()
    check(paintedPixels() == rectArea && model.autoMask.shape == nil, "shapes: redo adds it again (\(paintedPixels()) px)")

    // A right triangle on the rectangle's corners: about half of it, all inside it.
    let triangle = [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY), CGPoint(x: rect.minX, y: rect.maxY)]
    guard let lasso = SelectionShape.lasso(triangle, imageSize: imageSize) else {
      return check(false, "shapes: the triangle makes a lasso")
    }
    await select(lasso)
    let lassoPixels = model.autoMask.preview?.selectedPixels ?? 0
    let half = rectArea / 2, slack = Int(rect.width + rect.height)
    check(
      abs(lassoPixels - half) <= slack && nextUndo() == "Select Lasso",
      "shapes: a lasso triangle previews about half the rectangle (\(lassoPixels) px, half \(half)), one “Select Lasso” step (next to undo “\(nextUndo())”)")
    history.beginUndoGrouping()
    let subtracted = model.commitAutoMaskPreview(mode: .subtract, undoManager: history)
    history.endUndoGrouping()
    check(
      subtracted && paintedPixels() == rectArea - lassoPixels && nextUndo() == "Subtract Selection",
      "shapes: Subtract takes exactly the lasso away (\(paintedPixels()) px of \(rectArea - lassoPixels)), one “Subtract Selection” step")
    snapshot("shape-lasso-subtract")

    let small = CGRect(x: rect.minX, y: rect.maxY + 8, width: 32, height: 16)
    if let shape = SelectionShape.rect(from: small.origin, to: CGPoint(x: small.maxX, y: small.maxY), imageSize: imageSize) {
      await select(shape)
      history.beginUndoGrouping()
      let replaced = model.commitAutoMaskPreview(mode: .replace, undoManager: history)
      history.endUndoGrouping()
      check(
        replaced && paintedPixels() == 32 * 16 && !painted(inside) && nextUndo() == "Replace Mask",
        "shapes: Replace makes a rectangle the whole mask (\(paintedPixels()) px), one “Replace Mask” step")
    } else {
      check(false, "shapes: the small rectangle is on the image")
    }

    // Fill: the lasso's pixels painted in the paint colour, the mask left as it is.
    let maskBefore = model.canvasMask
    model.paintColor = CanvasPaint.Color(red: 1, green: 0.5, blue: 0)
    await select(lasso)
    let selected = model.autoMask.preview?.coverage.map { $0 != 0 ? UInt8(255) : 0 }
    history.beginUndoGrouping()
    let filled = model.fillAutoMaskPreview(undoManager: history)
    history.endUndoGrouping()
    let layer = model.canvasPaint?.layer(width: input.width, height: input.height)
    let covered = layer.flatMap { CanvasMask.alpha(of: $0, width: input.width, height: input.height) }?.map { $0 != 0 ? UInt8(255) : 0 }
    check(
      filled && selected != nil && covered == selected && model.canvasMask == maskBefore && model.autoMask.shape == nil
        && nextUndo() == "Fill Selection",
      "shapes: Fill paints exactly the lasso (\(lassoPixels) px) and leaves the mask alone, one “Fill Selection” step (next to undo “\(nextUndo())”)")
    model.clearPaint(undoManager: nil)

    // Generate adds a shape preview first.
    model.clearMask(undoManager: nil)
    await select(.rect(rect))
    let note = model.addPendingSelection(undoManager: history)
    check(
      note == nil && paintedPixels() == rectArea && model.autoMask.shape == nil && !model.hasPendingSelection,
      "shapes: Generate's auto-add commits the rectangle (\(paintedPixels()) px\(note.map { ", \($0)" } ?? ""))")

    if SAMDownload.shared.isInstalled(model.autoMask.size) {
      await select(.rect(rect))
      // In a group of its own: with groupsByEvent off, registering outside one raises.
      history.beginUndoGrouping()
      model.autoMask.addPoint(inside, positive: true, model: model, undoManager: history)
      history.endUndoGrouping()
      check(
        model.autoMask.shape == nil && model.autoMask.points.count == 1,
        "shapes: a Smart click after a shape drops the shape (points \(model.autoMask.points.count))")
      await settle()
    }
    model.autoMask.clearPoints(model: model, undoManager: nil)
    model.clearMask(undoManager: nil)
    model.clearPaint(undoManager: nil)
  }

  /// The Grow and Shrink part of `autoMaskCheck` (see there).
  private static func growCheck(
    _ model: CreateModel, input: CGImage, check: (Bool, String) -> Void, note: (String) -> Void, paintedPixels: () -> Int,
    snapshot: (String) -> Void
  ) async {
    let session = model.autoMask
    model.clearMask(undoManager: nil)
    model.clearPaint(undoManager: nil)
    session.clearPoints(model: model, undoManager: nil)
    session.growStep = 16
    check(
      UserDefaults.standard.object(forKey: AutoMaskSession.growStepKey) as? Int == 16, "grow: the amount picked is remembered")
    let history = UndoManager()
    history.groupsByEvent = false
    func settle() async {
      while session.isBusy { try? await Task.sleep(for: .milliseconds(10)) }
    }
    /// One user action: its own undo group, as an event gives it.
    func act(_ body: () -> Void) {
      history.beginUndoGrouping()
      body()
      history.endUndoGrouping()
    }
    func adjust(_ pixels: Int) {
      act { session.adjust(by: pixels, model: model, undoManager: history) }
    }
    func nextUndo() -> String { history.canUndo ? history.undoActionName : "nothing" }
    let width = input.width, height = input.height
    let rect = CGRect(x: width / 4, y: height / 4, width: width / 2, height: height / 4)
    guard rect.width >= 128, rect.height >= 128 else {
      return check(false, "grow: the input must be at least 512 pixels a side")
    }
    act { session.setShape(.rect(rect), model: model, undoManager: history) }
    await settle()
    guard let original = session.preview?.coverage else { return check(false, "grow: the rectangle is selected (\(session.failure ?? "no preview"))") }
    func moved(_ pixels: Int) -> [UInt8] { MaskMorphology.grown(original, width: width, height: height, by: pixels) }

    adjust(-8)
    await settle()
    let shrunkArea = Int((rect.width - 16) * (rect.height - 16))
    check(
      session.preview?.selectedPixels == shrunkArea && session.preview?.stroke != nil && nextUndo() == "Shrink Selection" && model.canvasMask == nil,
      "grow: Shrink takes 8 px off each side (\(session.preview?.selectedPixels ?? 0) px of \(shrunkArea)), one “Shrink Selection” step (next to undo “\(nextUndo())”)")
    adjust(8)
    await settle()
    check(session.preview?.coverage == original && nextUndo() == "Grow Selection", "grow: Grow by as much gives back exactly the rectangle, one “Grow Selection” step")
    history.undo()
    await settle()
    let undone = session.grow == -8 && session.preview?.coverage == moved(-8)
    history.undo()
    await settle()
    let undoneTwice = session.grow == 0 && session.preview?.coverage == original && nextUndo() == "Select Rectangle"
    history.redo()
    await settle()
    check(
      undone && undoneTwice && session.grow == -8 && session.preview?.coverage == moved(-8),
      "grow: ⌘Z takes back one click at a time, and redo makes it again")

    // Faster than they can be worked out: -8 already there, then 40 px of clicks.
    for pixels in [16, 16, -8, 32, -16] { adjust(pixels) }
    let wasBusy = session.isBusy, committed = model.commitAutoMaskPreview(mode: .add, undoManager: nil)
    await settle()
    check(
      wasBusy && !committed && session.grow == 32 && session.preview?.grow == 32 && session.preview?.coverage == moved(32),
      "grow: quick clicks end at their total (32 px, now \(session.grow)), and nothing can be added until it's worked out")

    let grownPixels = session.preview?.selectedPixels ?? 0
    act { _ = model.commitAutoMaskPreview(mode: .add, undoManager: history) }
    let addedPixels = paintedPixels()
    snapshot("grow-added")
    history.undo()
    await settle()
    check(
      addedPixels == grownPixels && model.canvasMask == nil && session.grow == 32 && session.preview?.coverage == moved(32),
      "grow: Add puts the grown selection into the mask (\(addedPixels) px), and undo brings it back grown")
    act { _ = model.fillAutoMaskPreview(undoManager: history) }
    let layer = model.canvasPaint?.layer(width: width, height: height)
    let covered = layer.flatMap { CanvasMask.alpha(of: $0, width: width, height: height) }?.map { $0 != 0 ? UInt8(255) : 0 }
    history.undo()
    await settle()
    check(
      covered == moved(32) && model.canvasPaint == nil && session.grow == 32 && session.preview?.coverage == moved(32),
      "grow: Fill paints exactly the grown selection, and undo brings it back grown")

    // Generate's own way in: waits for the grow, then adds it.
    adjust(8)
    let settled = await model.settlePendingSelection()
    let pendingNote = model.addPendingSelection(undoManager: history)
    check(
      settled && pendingNote == nil && paintedPixels() == moved(40).count(where: { $0 != 0 }) && session.preview == nil,
      "grow: Generate waits for a grow and adds it (\(paintedPixels()) px\(pendingNote.map { ", \($0)" } ?? ""))")
    model.clearMask(undoManager: nil)

    let small = CGRect(x: rect.minX, y: rect.minY, width: 40, height: 24)
    act { session.setShape(.rect(small), model: model, undoManager: history) }
    await settle()
    check(session.grow == 0 && session.preview?.selectedPixels == 40 * 24, "grow: a new shape starts unadjusted")
    adjust(-16)
    await settle()
    check(
      session.shrunkAwayBy == 16 && !session.canAdjust(by: -1) && session.canAdjust(by: 1)
        && !model.commitAutoMaskPreview(mode: .add, undoManager: history) && model.canvasMask == nil && session.shape == .rect(small),
      "grow: shrunk to nothing, the selection is kept but can't be shrunk more or added")
    adjust(8)
    await settle()
    check(session.preview?.selectedPixels == 24 * 8 && session.shrunkAwayBy == nil, "grow: Grow brings it back (\(session.preview?.selectedPixels ?? 0) px)")

    if SAMDownload.shared.isInstalled(session.size) {
      let center = CGPoint(x: Double(width) / 2, y: Double(height) / 2)
      act { session.addPoint(center, positive: true, model: model, undoManager: history) }
      await settle()
      let started = session.grow == 0
      adjust(8)
      await settle()
      act { session.addPoint(CGPoint(x: center.x + 6, y: center.y + 6), positive: true, model: model, undoManager: history) }
      await settle()
      let kept = session.grow == 8 && session.preview?.grow == 8 && session.preview?.coverage == session.unadjusted.map {
        MaskMorphology.grown($0.coverage, width: width, height: height, by: 8)
      }
      history.undo()
      await settle()
      check(
        started && kept && session.grow == 8 && session.points.count == 1 && session.preview?.grow == 8,
        "grow: a first Smart point starts unadjusted, and another keeps the 8 px, as does undoing it")
    }

    if let large = Self.gray(width: 6000, height: 4000) {
      model.placeOnCanvas(large)
      session.follow(model.image)
      session.setShape(.rect(CGRect(x: 500, y: 300, width: 5000, height: 3400)), model: model)
      await settle()
      for pixels in [8, 56, -128] {
        let start = ContinuousClock.now
        session.adjust(by: pixels, model: model)
        while session.isBusy, session.preview?.grow != session.grow { try? await Task.sleep(for: .milliseconds(5)) }
        let shown = ContinuousClock.now - start
        await settle()
        note("grow timing, 24 megapixels, to \(session.grow) px: shown in \(shown), ready to add in \(ContinuousClock.now - start)")
      }
      if let copy = input.copy() { model.placeOnCanvas(copy) }
      session.follow(model.image)
    }
    session.clearPoints(model: model, undoManager: nil)
    model.clearMask(undoManager: nil)
    model.clearPaint(undoManager: nil)
  }

  /// Each pixel's distance in pixels to the nearest unselected one (or the image's edge), by a
  /// two-pass chamfer transform (3-4 weights, divided by 3): 0 outside the selection.
  static func edgeDistance(_ selection: [UInt8], width: Int, height: Int) -> [Double] {
    let far = Int.max / 4
    var d = selection.map { $0 != 0 ? far : 0 }
    func at(_ x: Int, _ y: Int) -> Int { x < 0 || y < 0 || x >= width || y >= height ? 0 : d[y * width + x] }
    for y in 0..<height {
      for x in 0..<width where d[y * width + x] != 0 {
        d[y * width + x] = min(d[y * width + x], at(x - 1, y) + 3, at(x, y - 1) + 3, at(x - 1, y - 1) + 4, at(x + 1, y - 1) + 4)
      }
    }
    for y in stride(from: height - 1, through: 0, by: -1) {
      for x in stride(from: width - 1, through: 0, by: -1) where d[y * width + x] != 0 {
        d[y * width + x] = min(d[y * width + x], at(x + 1, y) + 3, at(x, y + 1) + 3, at(x + 1, y + 1) + 4, at(x - 1, y + 1) + 4)
      }
    }
    return d.map { Double($0) / 3 }
  }

  /// A plain gray image, with no subject for Vision to find.
  static func gray(width: Int, height: Int) -> CGImage? {
    guard let context = CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { return nil }
    context.setFillColor(gray: 0.5, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return context.makeImage()
  }
}
#endif
