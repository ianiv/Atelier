import SwiftUI

#if DEBUG
  import CoreGraphics
  import Diffusion
  import Foundation
  import NNC

  /// Sample images for checking layouts (Scripts/ipad-layout-shots.sh), in Debug builds only.
  /// Launched with `--project NAME -AtelierSampleData YES`, an empty project NAME gets a dozen
  /// generated pictures with prompts, sizes and a branch, so History has something to lay out.
  /// `--project` keeps them out of the user's own projects.
  extension HistoryStore {
    func addSampleImagesIfAsked() async {
      guard UserDefaults.standard.bool(forKey: "AtelierSampleData"), items.isEmpty,
        CommandLine.arguments.contains("--project")
      else { return }
      let prompts = [
        "a lighthouse at dusk, watercolor", "a red fox in fresh snow, telephoto",
        "isometric cozy reading nook with plants", "neon city street in the rain at night",
        "portrait of an old fisherman, dramatic light", "a bowl of ramen, top-down food photo",
        "misty pine forest at sunrise", "retro poster of a rocket launch",
        "a glass terrarium with tiny mushrooms", "desert canyon under the milky way",
        "a cat wearing a knitted scarf", "art deco hotel lobby, symmetrical",
      ]
      let sizes = [(512, 512), (768, 512), (512, 768), (640, 640)]
      var previous: Int64?
      for (index, prompt) in prompts.enumerated() {
        let (width, height) = sizes[index % sizes.count]
        guard let image = Self.sampleImage(width: width, height: height, seed: index),
          let tensor = ImageTensor.tensor(from: image)
        else { continue }
        // The last three branch off the fourth image.
        let parent = index >= 9 ? items.dropFirst(index - 4).first?.tensorId : previous
        let item = try? await project.append(
          tensor: tensor, model: "sd_xl_base_1.0_f16.ckpt", prompt: prompt,
          negativePrompt: index.isMultiple(of: 3) ? "blurry, low quality" : "",
          seed: UInt32(1000 + index * 7919),
          settings: [
            "width": .number(Double(width)), "height": .number(Double(height)),
            "steps": .number(20), "guidanceScale": .number(5), "shift": .number(1),
          ],
          createdAt: Date(timeIntervalSinceNow: Double(index - prompts.count) * 600),
          duration: Double(12 + index), after: parent)
        previous = item?.tensorId
        await reload()
      }
    }

    /// A soft two-colour gradient with a few circles, different for each seed.
    nonisolated static func sampleImage(width: Int, height: Int, seed: Int) -> CGImage? {
      guard
        let context = CGContext(
          data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
          space: CGColorSpace(name: CGColorSpace.sRGB)!,
          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
      else { return nil }
      func hue(_ h: Double, _ s: Double, _ b: Double) -> CGColor {
        let h6 = (h.truncatingRemainder(dividingBy: 1)) * 6
        let c = b * s, x = c * (1 - abs(h6.truncatingRemainder(dividingBy: 2) - 1)), m = b - c
        let (r, g, bl): (Double, Double, Double) =
          switch Int(h6) {
          case 0: (c, x, 0)
          case 1: (x, c, 0)
          case 2: (0, c, x)
          case 3: (0, x, c)
          case 4: (x, 0, c)
          default: (c, 0, x)
          }
        return CGColor(srgbRed: r + m, green: g + m, blue: bl + m, alpha: 1)
      }
      let base = Double(seed) * 0.137
      let gradient = CGGradient(
        colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
        colors: [hue(base, 0.55, 0.95), hue(base + 0.3, 0.7, 0.45)] as CFArray, locations: [0, 1])!
      context.drawLinearGradient(
        gradient, start: .zero, end: CGPoint(x: width, y: height), options: [])
      for circle in 0..<5 {
        let t = Double(seed * 5 + circle)
        let radius = Double(min(width, height)) * (0.08 + 0.05 * Double(circle % 3))
        let center = CGPoint(
          x: Double(width) * (0.5 + 0.4 * sin(t * 1.7)), y: Double(height) * (0.5 + 0.4 * cos(t * 1.3)))
        context.setFillColor(hue(base + 0.5 + Double(circle) * 0.08, 0.6, 1).copy(alpha: 0.75)!)
        context.fillEllipse(
          in: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
      }
      return context.makeImage()
    }
  }

  /// Opens a sheet or popover at launch for layout checks: `-AtelierShow NAME` presents the one
  /// registered under NAME, once the screen has settled.
  struct DebugPresent: ViewModifier {
    let name: String
    @Binding var isPresented: Bool
    var prepare: () -> Void = {}

    func body(content: Content) -> some View {
      content.task {
        guard UserDefaults.standard.string(forKey: "AtelierShow") == name else { return }
        prepare()
        try? await Task.sleep(for: .seconds(1.5))
        isPresented = true
      }
    }
  }

  /// Puts content on the screens at launch for layout checks: `-AtelierStage a,b,…` runs the steps
  /// named, in order, once the sample project has loaded (Scripts/ipad-layout-shots.sh passes them).
  /// Steps that need a model use the one `model=FILE` picked, which must be in the models folder.
  struct LayoutStage: ViewModifier {
    @Environment(CreateModel.self) private var create
    @Environment(HistoryStore.self) private var history
    @Environment(EditModel.self) private var edit
    @Environment(StyleStore.self) private var styles
    @Environment(ModelLibrary.self) private var library
    @Environment(TimelineStore.self) private var timelines

    func body(content: Content) -> some View {
      content.task {
        guard CommandLine.arguments.contains("--project"),
              let names = UserDefaults.standard.string(forKey: "AtelierStage")
        else { return }
        await waitUntil { [history] in history.items.count(where: { !$0.isEntry }) >= 12 }
        await waitUntil { [create] in create.settings != nil || create.models.isEmpty }
        // The last launch's style and settings; its project and moodboard, the script removes.
        create.styleID = nil
        create.resetToModelDefaults(undoManager: nil)
        for name in names.split(separator: ",") {
          let parts = name.split(separator: "=", maxSplits: 1).map(String.init)
          await run(parts[0], argument: parts.count > 1 ? parts[1] : "")
        }
      }
    }

    private var picture: HistoryItem? {
      history.items.first { !$0.isVideo && !$0.isEntry && !$0.isImported }
    }

    private func run(_ step: String, argument: String) async {
      switch step {
      case "model":
        create.selectedModel = argument
        try? await Task.sleep(for: .milliseconds(300))
        await waitUntil { [create] in !create.isLoadingModel && create.settings != nil }
        create.resetToModelDefaults(undoManager: nil)
      case "prompt":
        create.prompt = "a lighthouse keeper's cottage on a rocky headland at dusk, storm clouds breaking over the sea, warm light in the windows, watercolor on rough paper, wide view"
      case "focus":
        create.focusPromptRequest += 1
      case "image":
        if let picture { _ = await create.placeOnCanvas(picture, restoresMask: false) }
      case "loras":
        guard let descriptor = SettingsRegistry.byID["loras"] else { return }
        let items = library.loras.filter(\.isDownloaded).map { LoRAEditor.Item(file: $0.file, weight: 0.8, mode: .string("all")) }
        create.set(descriptor, to: LoRAEditor.json(items), undoManager: nil)
      case "tool":
        create.canvasTool = CanvasTool(rawValue: argument) ?? .move
      case "layer":
        create.canvasLayer = CanvasLayer(rawValue: argument) ?? .mask
      case "mask":
        create.addMaskStrokes([.ellipse(in: Self.region(create.image))], undoManager: nil)
      case "paint":
        for (index, hex) in ["#D04030", "#30A060", "#3060D0"].enumerated() {
          guard let color = CanvasPaint.Color(hex: hex) else { continue }
          let start = CGPoint(x: 80, y: 120 + index * 70)
          create.addPaintStrokes(
            [CanvasPaint.Stroke(kind: .brush, points: [start, CGPoint(x: 300, y: start.y + 40)], radius: 16, color: color)],
            undoManager: nil)
        }
      case "selection":
        create.canvasTool = .select
        create.autoMask.selectMode = .rectangle
        create.autoMask.setShape(.rect(Self.region(create.image)), model: create)
      case "layout":
        create.openLayout()
        create.addLayoutItem()
        create.addLayoutItem()
      case "moodboard":
        for seed in 0..<(Int(argument) ?? 3) {
          if let image = HistoryStore.sampleImage(width: 512, height: 512, seed: seed + 20) { create.moodboard.add(image) }
        }
      case "video":
        if let clip = await sampleClip() { create.show(clip) }
      case "timeline":
        guard let clip = await sampleClip() else { return }
        timelines.load()
        if timelines.selected?.entries.isEmpty != false { timelines.append([clip, clip, clip], undoManager: nil) }
      case "queue":
        create.queue.isPaused = true
        for _ in 0..<4 { create.generate() }
      case "running":
        create.queue.isPaused = false
        if let job = create.queue.startNext() {
          create.beginRun(job, message: "Sampling 11 of 28…", totalSteps: 28, startedAt: Date(timeIntervalSinceNow: -75))
          create.stageStep(11)
        }
        create.queue.isPaused = true
      case "error":
        create.errorMessage = "The model couldn't be loaded: a file it needs (umt5_xxl_encoder_q8p.ckpt) isn't in the models folder. Download it in Models."
      case "styles":
        guard styles.styles.count < 6 else { return }
        for (index, name) in ["Watercolor", "Vintage Kodachrome Travel Photograph", "Ink", "Isometric Miniature Diorama", "Film Noir", "Risograph Poster"].enumerated() {
          let style = Style(
            name: name, category: index.isMultiple(of: 2) ? "Painting" : "Photography", subcategory: "Sample",
            template: "\(name) of {{SUBJECT}} in {{SETTING:a park on a sunny summer day}}, {{LIGHTING:soft light}}", negative: "blurry", notes: "")
          styles.save(style)
          if !index.isMultiple(of: 3) { styles.setThumbnail(HistoryStore.sampleImage(width: 512, height: 512, seed: index + 40), for: style.id) }
        }
      case "useStyle":
        create.styleID = styles.styles.first { $0.name.hasPrefix("Vintage") }?.id
      case "selectStyle":
        if let id = styles.styles.first?.id { styles.screenSelection = [id] }
      case "viewStyle":
        styles.viewingThumbnail = styles.styles.first { styles.thumbnails[$0.id] != nil }?.id ?? styles.styles.first?.id
      case "selectModels":
        await waitUntil { [library] in library.downloadedCount > 0 }
        library.modelScreen.selection = Set(library.catalog.filter(\.isDownloaded).prefix(Int(argument) ?? 1).map(\.file))
      case "selectLoRAs":
        library.loraScreen.selection = Set(library.loras.prefix(Int(argument) ?? 1).map(\.file))
      case "edit":
        if let picture { await edit.open(picture) }
        edit.tool = EditTool(rawValue: argument) ?? .move
      case "compare":
        edit.compareMode = argument == "slider" ? .slider : .sideBySide
      case "sheet":
        await present(argument)
      default:
        NSLog("AtelierStage: no step named %@", step)
      }
    }

    private func present(_ sheet: String) async {
      let picture = picture
      switch sheet {
      case "matchColors": create.colorMatchSheetItem = picture
      case "keepUnchanged": create.keepUnchangedSheetItem = picture
      case "depthModel": create.depthModelSheetItem = picture
      case "upscaleImage": create.upscalingCanvasImage = true
      case "upscaleVideo": create.upscalingCanvasClip = await sampleClip()
      case "viewer": create.viewingCanvasImage = true
      default: NSLog("AtelierStage: no sheet named %@", sheet)
      }
    }

    private static func region(_ image: CGImage?) -> CGRect {
      let width = Double(image?.width ?? 512), height = Double(image?.height ?? 512)
      return CGRect(x: width * 0.3, y: height * 0.3, width: width * 0.4, height: height * 0.4)
    }

    private nonisolated static func sampleFrames() -> sending [Tensor<FloatType>] {
      (0..<17).compactMap { frame in
        HistoryStore.sampleImage(width: 832, height: 480, seed: 60 + frame / 6).flatMap(ImageTensor.tensor(from:))
      }
    }

    /// The sample project's short clip, made when it has none.
    private func sampleClip() async -> HistoryItem? {
      if let clip = history.items.first(where: \.isVideo) { return clip }
      let item = try? await history.project.appendClip(
        frames: Self.sampleFrames(), clip: Project.ClipContent(framesPerSecond: 24), model: "minimax_h3_ref2va_q8p.ckpt",
        prompt: "slow push in on a paper boat drifting down a rainy gutter", negativePrompt: "", seed: 7,
        settings: ["width": .number(832), "height": .number(480), "numFrames": .number(17), "steps": .number(8)],
        createdAt: Date(), duration: 48)
      await history.reload()
      return item.flatMap { made in history.items.first { $0.tensorId == made.tensorId } }
    }
  }
#endif

extension View {
  /// In Debug builds, `-AtelierShow NAME` opens this sheet or popover at launch (SampleData.swift);
  /// `prepare` sets up what it shows first.
  func debugPresents(_ name: String, _ isPresented: Binding<Bool>, prepare: @escaping () -> Void = {})
    -> some View
  {
    #if DEBUG
      modifier(DebugPresent(name: name, isPresented: isPresented, prepare: prepare))
    #else
      self
    #endif
  }

  /// In Debug builds, runs the steps `-AtelierStage` names (`LayoutStage`).
  func layoutStage() -> some View {
    #if DEBUG
      modifier(LayoutStage())
    #else
      self
    #endif
  }
}
