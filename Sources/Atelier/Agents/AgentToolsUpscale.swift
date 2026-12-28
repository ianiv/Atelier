#if os(macOS)
import CoreGraphics
import Foundation

/// upscale's arguments, checked before any step is looked up.
nonisolated struct UpscaleArguments: Equatable {
  /// The upscalers as agents name them. Images take all but `recavsr`, videos all but `esrgan`.
  enum Method: String, CaseIterable, Sendable {
    case esrgan, flashvsr
    case apple = "apple_super_resolution"
    case recavsr, kandinsky, seedvr2

    /// What answers and messages call it.
    var title: String {
      switch self {
      case .esrgan: "ESRGAN"
      case .flashvsr: "FlashVSR+"
      case .apple: "Apple Super Resolution"
      case .recavsr: "ReCaVSR"
      case .kandinsky: "Kandinsky"
      case .seedvr2: "SeedVR2"
      }
    }
  }

  var step: AgentStepName?
  var method: Method
  /// A factor (1, 2, 2.25 or 4), `maxFactor` for Max, nil for the dialog's default.
  var scale: Double?
  var model: String?
  var variant: FlashVSRFiles.Variant?
  var weights: UpscaleWeights?
  var creativity: Int?
  var background = false

  /// Max, as `ClipUpscale.maxFactor` and `ImageUpscale.maxScale` both have it.
  static let maxFactor = ClipUpscale.maxFactor

  /// The factors any Scale picker shows, Max aside.
  static let factors: [Double] = [1, 2, ClipUpscale.twoAndAQuarter, 4]

  static func parse(_ arguments: [String: Any]) throws -> UpscaleArguments {
    func given(_ key: String) -> Any? { arguments[key].flatMap { $0 is NSNull ? nil : $0 } }
    let names = Method.allCases.map(\.rawValue).joined(separator: ", ")
    guard let raw = given("method") else { throw AgentTools.ToolError("Pass `method`: one of \(names).") }
    guard let text = raw as? String, let method = Method(rawValue: text) else {
      throw AgentTools.ToolError("`method` is one of \(names).")
    }
    var parsed = UpscaleArguments(step: try AgentStepName.parse(arguments, "history_step"), method: method)
    if let value = given("scale") { parsed.scale = try parseScale(value) }
    if let value = given("model") {
      guard let file = value as? String, !file.trimmingCharacters(in: .whitespaces).isEmpty else {
        throw AgentTools.ToolError("`model` is an upscaler's file name.")
      }
      parsed.model = file
    }
    if let value = given("variant") {
      guard let text = value as? String, let variant = FlashVSRFiles.Variant(rawValue: text.lowercased()) else {
        throw AgentTools.ToolError("`variant` is turbo or base.")
      }
      parsed.variant = variant
    }
    if let value = given("weights") {
      guard let text = value as? String, let weights = parseWeights(text) else {
        throw AgentTools.ToolError("`weights` is full or 8bit.")
      }
      parsed.weights = weights
    }
    if let value = given("creativity") {
      let range = KandinskyImageSRConfig.creativityLevels
      let message = "`creativity` is a whole number from \(range.lowerBound) to \(range.upperBound)."
      guard !AgentTools.isBoolean(value), let number = value as? NSNumber else { throw AgentTools.ToolError(message) }
      let level = number.doubleValue
      guard level.isFinite, level == level.rounded(), level >= Double(range.lowerBound), level <= Double(range.upperBound) else {
        throw AgentTools.ToolError(message)
      }
      parsed.creativity = Int(level)
    }
    if let value = given("background") {
      guard AgentTools.isBoolean(value), let flag = value as? Bool else { throw AgentTools.ToolError("`background` must be true or false.") }
      parsed.background = flag
    }
    return parsed
  }

  /// 1, 2, 2.25 or 4, or "max".
  static func parseScale(_ value: Any) throws -> Double {
    let message = "`scale` is 1, 2, 2.25, 4 or \"max\"."
    if let text = value as? String {
      guard text.lowercased() == "max" else { throw AgentTools.ToolError(message) }
      return maxFactor
    }
    guard !AgentTools.isBoolean(value), let number = value as? NSNumber, number.doubleValue.isFinite,
          factors.contains(number.doubleValue)
    else { throw AgentTools.ToolError(message) }
    return number.doubleValue
  }

  static func parseWeights(_ text: String) -> UpscaleWeights? {
    switch text.lowercased() {
    case "full": .full
    case "8bit", "8-bit", "eightbit": .eightBit
    default: nil
    }
  }

  /// "2", "2.25", "max", as the arguments take them.
  static func label(_ factor: Double) -> String {
    factor == maxFactor ? "max" : factor.formatted(.number.precision(.fractionLength(0...2)))
  }

  /// What the source is: an image's size, or a clip's frame size and length.
  struct Source {
    var width: Int
    var height: Int
    /// A clip's frames; nil for an image.
    var frames: Int?
  }

  /// What the upscalers have where they'd run: an image always upscales on this device, a clip
  /// where Run on says (`server`, by what it has).
  struct Upscalers {
    /// This device's ESRGAN models, by file (`ImageUpscale.installed`).
    var esrganModels: [String]
    /// This device's models folders' files, for its SeedVR2 models.
    var modelFiles: [String]
    var server: (name: String, upscalers: RemoteUpscalers)?
    var flashVSRInstalled: (FlashVSRFiles.Variant) -> Bool
    var recaVSRMissing: (UpscaleWeights) -> Bool
    var kandinskyImageMissing: (UpscaleWeights) -> KandinskyImageSRFiles.Failure?
    var kandinskyVideoMissing: (UpscaleWeights) -> KandinskyVSRFiles.Failure?
  }

  /// A clip upscale as `CreateModel.upscale(_:method:scale:…)` takes it; the options that aren't
  /// the method's keep the dialog's defaults, and the request leaves them out.
  struct ClipChoice: Equatable {
    var method: ClipUpscale.Method
    var scale: Double
    var variant: FlashVSRFiles.Variant = .turbo
    var weights: UpscaleWeights = .full
    var seedVR2Model = ""
  }

  enum Choice: Equatable {
    case image(ImageUpscale)
    case clip(ClipChoice)
  }

  /// Said with a refusal for weights that aren't there.
  static let setUpHint =
    " The upscale tool doesn't download upscalers or make their 8-bit copies: ask the user to set it up in Atelier's Upscale… dialog, then call upscale again."

  /// The upscale the Upscale Image sheet (an image) or the Upscale Video sheet (a clip) would
  /// queue for these choices, or the reason the sheet wouldn't: its own problem
  /// (`ImageUpscale.problem`, `ClipUpscale.problem`), a scale its picker doesn't show, or an
  /// option for another upscaler, which its controls only take while that one is chosen.
  func choice(for source: Source, with upscalers: Upscalers) throws -> Choice {
    let isVideo = source.frames != nil
    if model != nil, method != .esrgan, method != .seedvr2 {
      throw AgentTools.ToolError("`model` is for esrgan and seedvr2; \(method.rawValue) takes none.")
    }
    if variant != nil, method != .flashvsr { throw AgentTools.ToolError("`variant` is for flashvsr only.") }
    if weights != nil, method != .kandinsky, method != .recavsr {
      throw AgentTools.ToolError("`weights` is for kandinsky and recavsr only.")
    }
    if creativity != nil, method != .kandinsky || isVideo {
      throw AgentTools.ToolError("`creativity` is Kandinsky ImageSR's: method kandinsky on an image.")
    }
    return isVideo ? .clip(try clipChoice(for: source, with: upscalers)) : .image(try imageUpscale(for: source, with: upscalers))
  }

  private func imageUpscale(for source: Source, with upscalers: Upscalers) throws -> ImageUpscale {
    let upscaler: ImageUpscale.Upscaler
    var missingWeights = false
    switch method {
    case .esrgan:
      upscaler = .model(try file(among: upscalers.esrganModels, kind: "ESRGAN upscaler"))
    case .flashvsr:
      let variant = variant ?? .turbo
      upscaler = .video(.flashVSR, variant)
      missingWeights = !upscalers.flashVSRInstalled(variant)
    case .apple:
      upscaler = .video(.system, nil)
    case .kandinsky:
      let weights = weights ?? .full
      upscaler = .kandinsky(weights)
      missingWeights = upscalers.kandinskyImageMissing(weights) != nil
    case .seedvr2:
      upscaler = .seedVR2(try file(among: ImageUpscale.seedVR2Models(in: upscalers.modelFiles).map(\.file), kind: "SeedVR2 model"))
    case .recavsr:
      throw AgentTools.ToolError("ReCaVSR upscales videos, not images; for an image choose esrgan, flashvsr, apple_super_resolution, kandinsky or seedvr2.")
    }
    var factor = scale ?? Double(ImageUpscaleSheet.defaultScale)
    // Without a scale: the sheet's 4×, else the first scale the upscaler takes at this size.
    if scale == nil {
      let takes = ImageUpscale(upscaler: upscaler, scale: Int(factor)).scales(width: source.width, height: source.height)
        .filter { $0 != ImageUpscale.maxScale }
      if let first = takes.first, !takes.contains(Int(factor)) { factor = Double(first) }
    }
    guard factor != ClipUpscale.twoAndAQuarter else {
      throw AgentTools.ToolError("2.25× is Kandinsky VSR's, for videos; an image scales by 2 or 4 (1 with kandinsky), or max.")
    }
    let isKandinsky = method == .kandinsky
    let upscale = ImageUpscale(
      upscaler: upscaler, scale: Int(factor), creativity: isKandinsky ? creativity ?? KandinskyImageSRConfig.defaultCreativity : nil)
    let segments = upscale.segments(width: source.width, height: source.height)
    guard segments.contains(upscale.scale) else {
      let offered = segments.map { Self.label(Double($0)) }.joined(separator: ", ")
      throw AgentTools.ToolError(
        "\(method.title) on this \(source.width) × \(source.height) image scales by \(offered)"
          + (upscale.scale == ImageUpscale.maxScale ? " (Max would make nothing larger than those)." : "."))
    }
    if let problem = upscale.problem(width: source.width, height: source.height, kandinskyMissing: upscalers.kandinskyImageMissing) {
      throw AgentTools.ToolError(problem + (missingWeights ? Self.setUpHint : ""))
    }
    return upscale
  }

  private func clipChoice(for source: Source, with upscalers: Upscalers) throws -> ClipChoice {
    let server = upscalers.server
    var choice: ClipChoice
    var missingWeights = false
    let factor = scale ?? 2
    guard factor != 1 else { throw AgentTools.ToolError("1× is Kandinsky ImageSR's, for images; a video scales by 2, 4 or max (2.25 with kandinsky).") }
    switch method {
    case .esrgan:
      throw AgentTools.ToolError("ESRGAN models upscale images, not videos; for a video choose flashvsr, apple_super_resolution, recavsr, kandinsky or seedvr2.")
    case .flashvsr:
      choice = ClipChoice(method: .flashVSR, scale: factor, variant: variant ?? .turbo)
      missingWeights = server == nil && !upscalers.flashVSRInstalled(choice.variant)
    case .apple:
      choice = ClipChoice(method: .system, scale: factor)
    case .recavsr:
      choice = ClipChoice(method: .recaVSR, scale: factor, weights: weights ?? .full)
      missingWeights = server == nil && upscalers.recaVSRMissing(choice.weights)
    case .kandinsky:
      choice = ClipChoice(method: .kandinskyVSR, scale: factor, weights: weights ?? .full)
      let missing = upscalers.kandinskyVideoMissing(choice.weights)
      missingWeights = server == nil && missing != nil && missing != .notOnThisDevice
    case .seedvr2:
      // The picker keeps to a model that's there, the first unless one's chosen.
      let offered = ClipUpscale.seedVR2Models(modelFiles: upscalers.modelFiles, server: server?.upscalers).map(\.file)
      choice = ClipChoice(method: .seedVR2, scale: factor, seedVR2Model: offered.isEmpty && model == nil ? "" : try file(among: offered, kind: "SeedVR2 model", on: server?.name))
    }
    let offered = ClipUpscale.offeredScales(width: source.width, height: source.height, method: choice.method, server: server?.upscalers)
    if scale == nil {
      // The sheet starts at 2×, and moves to the method's first scale when that isn't one it
      // offers (`UpscaleControls.offerScale`).
      if let first = offered.first, !offered.contains(factor) { choice.scale = first }
    } else if factor == 2 || factor == 4, !UpscaleControls.segments(offered: offered).contains(factor) {
      // The Scale picker shows only the whole scales the method offers here (on a server, Apple's
      // model's as this device has it).
      let shown = offered.map(Self.label).joined(separator: ", ")
      throw AgentTools.ToolError("\(method.title) on this \(source.width) × \(source.height) video scales by \(shown.isEmpty ? "none of 2, 4" : shown).")
    }
    if let problem = ClipUpscale.problem(
      width: source.width, height: source.height, scale: choice.scale, method: choice.method, variant: choice.variant,
      weights: choice.weights, seedVR2Model: choice.seedVR2Model, modelFiles: upscalers.modelFiles, frames: source.frames,
      server: server, kandinskyMissing: upscalers.kandinskyVideoMissing)
    {
      throw AgentTools.ToolError(problem + (missingWeights ? Self.setUpHint : ""))
    }
    return choice
  }

  /// `model`, or the first of `files` (the picker's default), checked against them.
  private func file(among files: [String], kind: String, on server: String? = nil) throws -> String {
    let place = server.map { "on \($0)" } ?? "in the models folders"
    guard let first = files.first else {
      throw AgentTools.ToolError("There's no \(kind) \(place); choose another method.")
    }
    guard let model else { return first }
    guard files.contains(model) else {
      throw AgentTools.ToolError("`model` \(model) isn't one of the \(kind)s \(place): \(files.joined(separator: ", ")).")
    }
    return model
  }
}

extension AgentTools {
  static let upscaleDefinition: [String: Any] = [
    "name": "upscale",
    "title": "Upscale",
    "description":
      "Upscales an image or a video like Upscale… in Atelier (the canvas menu, or History's for a video) and saves the result as a new history step after its source; the same choices queue the same job the dialog would. The source is history_step (or history_step_id), or with neither the canvas: the video playing there, else its image (a sketch with its strokes; an image from outside the project, or a frame of a video, takes the Create screen's settings and goes after the current step). For images, `method`: esrgan (an ESRGAN model, `model`; sharpens without a diffusion model), flashvsr (FlashVSR+, `variant` turbo or base; up to 1920 × 1920), apple_super_resolution (Apple's model on the Neural Engine; the scales it takes depend on the size), kandinsky (Kandinsky ImageSR 2.0, `weights` full or 8bit, `creativity` 0–8 (default 4), scale 1, 2 or 4; 1 enhances at the same size) or seedvr2 (a SeedVR2 model, `model`; up to 4096 × 4096). For videos: flashvsr (`variant`), apple_super_resolution, recavsr (ReCaVSR, `weights`), kandinsky (Kandinsky 6.0 VSR 2.0, `weights`, scale 2, 2.25 or 4) or seedvr2 (`model`). `model` defaults to the first one there; a wrong one is refused listing those there. `scale`: 2 or 4 (default 4 for an image and 2 for a video, or the method's first scale there when it hasn't that one), or \"max\", the largest the method makes at the source's shape, offered when it's larger than 4× would be (flashvsr and seedvr2 images; flashvsr, recavsr and seedvr2 videos). Whatever the dialog wouldn't allow is refused with its reason: a scale it doesn't offer for this size, an option that isn't the method's, an imported video (Export Video… upscales those, to a file), and an upscaler whose weights aren't there: this tool never downloads them or makes 8-bit copies, so ask the user to set it up in the Upscale… dialog. An image upscales on this Mac; a video runs where Run on says, by what that server has. Runs as a job in Atelier's Queue, after what's queued there: by default it waits and returns the new history_step and step_id, source_step and source_step_id, the method and options used, the result's width and height (and a video's frames) and job_id. With background: true it returns a job_id at once for get_job, list_jobs and cancel_job: use it for videos, which take seconds a frame with every method but apple_super_resolution.",
    "inputSchema": [
      "type": "object",
      "required": ["method"],
      "properties": [
        "history_step": ["type": "integer", "description": "An image or video step from list_history or generate. Omit for what the canvas shows."],
        "history_step_id": AgentStepName.idSchema("history_step"),
        "method": [
          "type": "string", "enum": UpscaleArguments.Method.allCases.map(\.rawValue),
          "description": "The upscaler. Images: esrgan, flashvsr, apple_super_resolution, kandinsky, seedvr2. Videos: flashvsr, apple_super_resolution, recavsr, kandinsky, seedvr2.",
        ],
        "scale": [
          "type": ["number", "string"],
          "description": "2 or 4 (default 4 for an image and 2 for a video, or the method's first scale there when it hasn't that one); 1 for kandinsky on an image, 2.25 for kandinsky on a video; or \"max\" where the dialog offers it.",
        ],
        "model": ["type": "string", "description": "esrgan or seedvr2: the model file. Default: the first one there."],
        "variant": ["type": "string", "enum": ["turbo", "base"], "description": "flashvsr only: turbo (default) is fast; base searches wider for a little more detail."],
        "weights": ["type": "string", "enum": ["full", "8bit"], "description": "kandinsky and recavsr only: full (default) or the 8-bit copy, which uses about half the memory."],
        "creativity": [
          "type": "integer", "minimum": KandinskyImageSRConfig.creativityLevels.lowerBound, "maximum": KandinskyImageSRConfig.creativityLevels.upperBound,
          "description": "kandinsky on an image only: how much new detail it invents, 0 (closest to the image) to 8. Default 4, Kandinsky's own.",
        ],
        "background": ["type": "boolean", "description": "Return a job_id at once instead of waiting. Default false."],
      ],
    ],
  ]

  /// What upscale takes: an image with its step when it's a saved one, or a clip.
  private enum UpscaleSource {
    case image(CGImage, item: HistoryItem?, step: HistoryItem?)
    case clip(HistoryItem)
  }

  /// upscale: the request the Upscale Image sheet (`CreateModel.imageUpscaleRequest`) or the
  /// Upscale Video sheet (`CreateModel.clipUpscaleRequest`) queues for the same choices, checked
  /// as the sheet checks them (`UpscaleArguments.choice`), run as a job like generate's.
  func upscale(_ arguments: [String: Any], progress: @escaping (Progress) -> Void) async throws -> [String: Any] {
    let parsed = try UpscaleArguments.parse(arguments)
    let projectName = create.history.project.name
    let source = try await upscaleSource(parsed.step)
    let upscalers = UpscaleArguments.Upscalers(
      esrganModels: ImageUpscale.installed.map(\.file), modelFiles: create.modelFiles,
      server: create.runTargetUpscalers,
      flashVSRInstalled: { FlashVSRFiles.installed($0) != nil },
      recaVSRMissing: { ReCaVSRFiles.missing($0, in: ReCaVSRFiles.folder) != nil },
      kandinskyImageMissing: { KandinskyImageSRFiles.missing($0, in: KandinskyImageSRFiles.folder) },
      kandinskyVideoMissing: { KandinskyVSRFiles.runsHere ? KandinskyVSRFiles.missing($0, in: KandinskyVSRFiles.folder) : .notOnThisDevice })
    let request: GenerationEngine.Request
    let target: JobTarget
    let step: HistoryItem?
    let sourceSize: (width: Int, height: Int)
    let factor: Double
    var used: [String: Any] = ["method": parsed.method.rawValue]
    switch source {
    case .image(let image, let item, let named):
      sourceSize = (image.width, image.height)
      guard case .image(let upscale) = try parsed.choice(for: .init(width: image.width, height: image.height), with: upscalers) else {
        throw ToolError("\(parsed.method.title) can't upscale this image.")
      }
      guard let built = create.imageUpscaleRequest(image: image, item: item, as: upscale) else {
        throw ToolError("Atelier has no model or settings to start from yet: an image from outside the project takes the Create screen's. Try again once a model is selected.")
      }
      request = built
      target = .local
      step = named
      factor = Double(upscale.scale)
      switch upscale.upscaler {
      case .model(let file), .seedVR2(let file): used["model"] = file
      case .video(_, let variant): if let variant { used["variant"] = variant.rawValue }
      case .kandinsky(let weights):
        used["weights"] = weights == .full ? "full" : "8bit"
        used["creativity"] = upscale.creativity
      }
    case .clip(let item):
      let size = CreateModel.clipSize(of: item)
      sourceSize = size
      let facts = UpscaleArguments.Source(width: size.width, height: size.height, frames: item.clip?.frameCount ?? 0)
      guard case .clip(let choice) = try parsed.choice(for: facts, with: upscalers) else {
        throw ToolError("\(parsed.method.title) can't upscale this video.")
      }
      target = create.runTarget
      guard let built = await create.clipUpscaleRequest(
        item, method: choice.method, scale: choice.scale, variant: choice.variant, weights: choice.weights,
        seedVR2Model: choice.seedVR2Model, target: target)
      else {
        throw ToolError("Atelier has no settings to start from yet. Try again once a model is selected.")
      }
      request = built
      step = item
      factor = choice.scale
      switch choice.method {
      case .flashVSR: used["variant"] = choice.variant.rawValue
      case .recaVSR, .kandinskyVSR: used["weights"] = choice.weights == .full ? "full" : "8bit"
      case .seedVR2: used["model"] = choice.seedVR2Model
      case .system, .h3: break
      }
      if let server = create.runTargetServerName { used["runs_on"] = server }
    }
    used["scale"] = factor == UpscaleArguments.maxFactor ? "max" : factor
    let what = step.map { "step \($0.id.logicalTime)" } ?? "the canvas image"
    let label =
      "Upscale \(what) with \(parsed.method.title) "
      + (factor == UpscaleArguments.maxFactor ? "to Max" : "\(UpscaleArguments.label(factor))×")
    return try await startJob(tool: "upscale", label: label, background: parsed.background, progress: progress) { [weak self] update in
      guard let self else { throw CancellationError() }
      let (saved, project) = try await self.run(request, target: target, project: projectName, summary: label, progress: update)
      let made = saved.isVideo ? CreateModel.clipSize(of: saved) : (saved.sidecar.width, saved.sidecar.height)
      var result: [String: Any] = [
        "project": project.name, "history_step": saved.id.logicalTime, "step_id": saved.tensorId,
        "width": made.0, "height": made.1, "source_width": sourceSize.width, "source_height": sourceSize.height,
      ]
      result.merge(used) { _, new in new }
      if let step {
        result["source_step"] = step.id.logicalTime
        result["source_step_id"] = step.tensorId
      }
      if let clip = saved.clip { result["frames"] = clip.frameCount }
      if project.name != self.create.history.project.name {
        result["note"] = "Saved into “\(project.name)”, the project the source is in; another project is open now."
      }
      self.noteResult("\(label) in \(project.name)")
      var answer = try Self.textResult(json: result)
      answer["structuredContent"] = result
      return answer
    }
  }

  /// The image or clip upscale takes: the step `name` names, else what the canvas shows, as
  /// Upscale… there takes it (`CreateModel.canvasUpscaleSource`, `canvasClip`).
  private func upscaleSource(_ name: AgentStepName?) async throws -> UpscaleSource {
    guard let name else {
      if let clip = create.canvasClip { return try upscalable(clip) }
      guard let canvas = create.canvasUpscaleSource else {
        throw ToolError("The canvas shows no image or video Upscale… can take (it's empty, or a run's preview). Pass history_step (see list_history).")
      }
      // A video's frame is no step of its own.
      return .image(canvas.image, item: canvas.item, step: canvas.item.flatMap { $0.isVideo ? nil : $0 } ?? create.canvasImageStep)
    }
    let item = try resolveStep(name)
    if item.isVideo { return try upscalable(item) }
    guard item.hasImage else {
      throw ToolError("History step \(item.id.logicalTime) has no image (an input entry with an empty canvas).")
    }
    // On the canvas, as Upscale… there has it.
    if create.canvasImageStep?.tensorId == item.tensorId, let canvas = create.canvasUpscaleSource {
      return .image(canvas.image, item: canvas.item, step: item)
    }
    guard let image = await create.history.image(for: item) else {
      throw ToolError("History step \(item.id.logicalTime)'s image couldn't be read.")
    }
    // An entry has no settings of its own: its image goes in as one from outside.
    return .image(image, item: item.isEntry ? nil : item, step: item)
  }

  private func upscalable(_ clip: HistoryItem) throws -> UpscaleSource {
    guard !clip.isImported else {
      throw ToolError("History step \(clip.id.logicalTime) is an imported video. \(HistoryItem.notUpscaled)")
    }
    return .clip(clip)
  }
}
#endif
