import SwiftUI
import UniformTypeIdentifiers

/// Upscale… on a clip in History: pick FlashVSR+ (Quality), ReCaVSR, Kandinsky VSR, a SeedVR2 model
/// or Apple Super Resolution (Fast) and a scale, then queue it. The result is a new clip after the source.
struct UpscaleSheet: View {
  @Environment(CreateModel.self) private var create
  @Environment(\.dismiss) private var dismiss
  var item: HistoryItem
  @AppStorage("upscaleMethod", store: RunDefaults.store) private var method = ClipUpscale.Method.flashVSR
  /// A factor: ×2.25 is Kandinsky VSR's. Saved by builds before it as a whole number, which reads
  /// back the same.
  @AppStorage("upscaleScale", store: RunDefaults.store) private var scale = 2.0
  @AppStorage("upscaleFlashVSRVariant", store: RunDefaults.store) private var variant = FlashVSRFiles.Variant.turbo
  @AppStorage("upscaleReCaVSRWeights", store: RunDefaults.store) private var weights = ReCaVSRFiles.Weights.full
  @AppStorage("upscaleSeedVR2Model", store: RunDefaults.store) private var seedVR2Model = ""

  var body: some View {
    // The frames' size: an imported video's own, a generated one's exact size (`ProjectMapping.size`).
    let size = CreateModel.clipSize(of: item)
    let controls = UpscaleControls(
      width: size.width, height: size.height,
      method: Binding(get: { method }, set: { if let new = $0 { method = new } }), scale: $scale,
      variant: $variant, weights: $weights, seedVR2Model: $seedVR2Model, modelFiles: create.modelFiles,
      heldFrames: item.clip?.frameCount, server: create.runTargetUpscalers)
    VStack(alignment: .leading, spacing: 12) {
      Text("Upscale Video").font(.headline)
      controls
      HStack {
        Spacer()
        Button("Cancel", role: .cancel) { dismiss() }
          .keyboardShortcut(.cancelAction)
        Button("Upscale") {
          let item = item, method = method, scale = scale, variant = variant, weights = weights, model = seedVR2Model
          Task {
            await create.upscale(item, method: method, scale: scale, variant: variant, weights: weights, seedVR2Model: model)
          }
          dismiss()
        }
        .keyboardShortcut(.defaultAction)
        .disabled(controls.problem != nil)
      }
    }
    .sheetPadding()
    .sheetFrame(width: 500, height: 470)
  }
}

/// Upscale… on the canvas image: any upscaler, named for its model, and a scale, then queue it.
/// The result is a new image in History. A FlashVSR+ version or Kandinsky ImageSR that isn't
/// here yet is still offered, and the main button downloads it (or makes Kandinsky's 8-bit copy)
/// first.
struct ImageUpscaleSheet: View {
  @Environment(CreateModel.self) private var create
  @Environment(\.dismiss) private var dismiss
  let width: Int
  let height: Int
  /// An option's tag.
  @AppStorage("imageUpscaler", store: RunDefaults.store) private var chosen = ""
  @AppStorage("imageUpscaleScale", store: RunDefaults.store) private var scale = 4
  /// Kandinsky ImageSR's creativity, kept per scale: each starts at the official default.
  @AppStorage("imageUpscaleCreativity1", store: RunDefaults.store) private var creativity1 = KandinskyImageSRConfig.defaultCreativity
  @AppStorage("imageUpscaleCreativity2", store: RunDefaults.store) private var creativity2 = KandinskyImageSRConfig.defaultCreativity
  @AppStorage("imageUpscaleCreativity4", store: RunDefaults.store) private var creativity4 = KandinskyImageSRConfig.defaultCreativity
  private let models = ImageUpscale.installed
  private var download = FlashVSRDownload.shared
  private var kandinsky = KandinskyImageSRDownload.shared

  /// The scale the sheet starts at, and what a 1× falls back to when an upscaler other than
  /// Kandinsky ImageSR is chosen.
  static let defaultScale = 4

  init(width: Int, height: Int) {
    self.width = width
    self.height = height
  }

  private var seedVR2: [(file: String, name: String)] { ImageUpscale.seedVR2Models(in: create.modelFiles) }

  private var tags: [String] {
    models.map { "model:\($0.file)" }
      + FlashVSRFiles.Variant.allCases.map { "flashVSR:\($0.rawValue)" } + ["system"]
      + UpscaleWeights.allCases.map { "kandinsky:\($0.rawValue)" }
      + seedVR2.map { "seedVR2:\($0.file)" }
  }

  /// The one last picked while it's there, else the first.
  private var selection: String { tags.contains(chosen) ? chosen : tags[0] }

  private var upscaler: ImageUpscale.Upscaler {
    if selection == "system" { return .video(.system, nil) }
    if selection.hasPrefix("flashVSR:") { return .video(.flashVSR, variant ?? .turbo) }
    if selection.hasPrefix("seedVR2:") { return .seedVR2(String(selection.dropFirst("seedVR2:".count))) }
    if let weights = kandinskyWeights { return .kandinsky(weights) }
    return .model(String(selection.dropFirst("model:".count)))
  }

  /// The FlashVSR+ version selected.
  private var variant: FlashVSRFiles.Variant? {
    guard selection.hasPrefix("flashVSR:") else { return nil }
    return FlashVSRFiles.Variant(rawValue: String(selection.dropFirst("flashVSR:".count)))
  }

  /// Kandinsky ImageSR's weights, when it's selected.
  private var kandinskyWeights: UpscaleWeights? {
    guard selection.hasPrefix("kandinsky:") else { return nil }
    return UpscaleWeights(rawValue: String(selection.dropFirst("kandinsky:".count)))
  }

  /// The scale to use: 1× is Kandinsky ImageSR's alone, and Kandinsky has no Max, so either
  /// starts at the default instead.
  private var chosenScale: Int {
    if kandinskyWeights == nil { return scale == 1 ? Self.defaultScale : scale }
    return scale == ImageUpscale.maxScale ? Self.defaultScale : scale
  }

  /// The creativity stored for `scale` (Kandinsky's scales; another shows 4×'s).
  private var creativity: Binding<Int> {
    switch chosenScale {
    case 1: $creativity1
    case 2: $creativity2
    default: $creativity4
    }
  }

  private var upscale: ImageUpscale {
    ImageUpscale(
      upscaler: upscaler, scale: chosenScale, creativity: kandinskyWeights == nil ? nil : creativity.wrappedValue
    ).resolved(width: width, height: height)
  }

  private var caption: String {
    switch upscaler {
    case .model: "Sharpens the image, without a diffusion model."
    case .video(.flashVSR, _): "Restores detail with a video model. It uses a lot of memory at large sizes."
    case .video(.system, _): "Runs on the Neural Engine in seconds. macOS downloads its model the first time."
    case .video(.recaVSR, _): "ReCaVSR upscales videos, not images."
    case .video(.kandinskyVSR, _): "Kandinsky VSR upscales videos; for images choose Kandinsky ImageSR."
    case .video(.seedVR2, _): "Choose a SeedVR2 model to upscale an image with it."
    case .seedVR2: "Restores detail with a diffusion model in one step, and can invent texture."
    case .kandinsky:
      "Restores and invents detail in one diffusion step; 1× enhances without enlarging. On iPad, use 8-bit."
    }
  }

  /// What the main button does for Kandinsky ImageSR when its files for `weights` aren't all here.
  enum KandinskyAction: Equatable {
    case download(Int64), makeCopy
  }

  /// From what the downloader last looked at (`KandinskyImageSRDownload.refresh`), not the disk.
  /// 8-bit makes its copy when the weights to make it from (the ConvRot file or the published
  /// transformer) and the companions are here; otherwise Download fetches what's missing (the
  /// ConvRot file rather than the transformer) and makes the copy after.
  static func kandinskyAction(_ weights: UpscaleWeights, _ kandinsky: KandinskyImageSRDownload) -> KandinskyAction? {
    switch kandinsky.missing[weights] {
    case nil: return nil
    case .missingEightBit where kandinsky.canMakeCopy: return .makeCopy
    default: return .download(kandinsky.remaining[weights] ?? 0)
    }
  }

  /// The main button's title for Kandinsky ImageSR's `action`.
  static func kandinskyTitle(_ action: KandinskyAction?, _ kandinsky: KandinskyImageSRDownload) -> String {
    switch action {
    case .download(let count): return "Download \(Self.bytes(count))"
    case .makeCopy:
      let left = KandinskyImageSRDownload.eightBitBytes - (kandinsky.partialCopy ?? 0)
      return "Make 8-bit Copy (\(Self.bytes(max(left, 0))))"
    case nil: return "Upscale"
    }
  }

  /// The picker's name for `weights`, saying what isn't here: the 8-bit entry is "not downloaded"
  /// until there's something to make its copy from.
  static func kandinskyLabel(_ weights: UpscaleWeights, _ kandinsky: KandinskyImageSRDownload) -> String {
    switch weights {
    case .full: "Kandinsky ImageSR 2.0" + (kandinsky.isDownloaded ? "" : " (not downloaded)")
    case .eightBit:
      "Kandinsky ImageSR 2.0 8-bit"
        + (kandinsky.hasEightBitCopy ? "" : kandinsky.hasCopySource ? " (no 8-bit copy)" : " (not downloaded)")
    }
  }

  var body: some View {
    let upscale = self.upscale
    let size = upscale.outputSize(width: width, height: height)
    let offered = upscale.scales(width: width, height: height)
    let missing = variant.flatMap { FlashVSRFiles.installed($0) == nil ? $0 : nil }
    let downloading = download.variant
    let kandinskyAction = kandinskyWeights.flatMap { Self.kandinskyAction($0, kandinsky) }
    let kandinskyBusy = kandinsky.downloading || kandinsky.copying != nil
    let problem = upscale.problem(width: width, height: height) { kandinsky.missing[$0] }
    let sizeText = "\(width) × \(height) → " + (problem != nil ? "—" : "\(size.width) × \(size.height)")
    let segments: [Int] =
      ImageUpscale.pickerScales.filter { $0 != 1 || kandinskyWeights != nil }
        + (upscale.offersMax(width: width, height: height) ? [ImageUpscale.maxScale] : [])
    let kandinskyNote: String? =
      kandinsky.downloading
        ? "Downloading Kandinsky ImageSR… \(Int(kandinsky.fraction * 100))%"
        : kandinsky.copying.map { "Making Kandinsky ImageSR's 8-bit copy… \(Int($0 * 100))%" }
    // A stopped copy keeps what it wrote; say so rather than "make the copy".
    let resumes =
      kandinskyAction.map { if case .makeCopy = $0 { true } else { false } } == true
        && kandinsky.partialCopy != nil
    let note: String? =
      downloading.map { "Downloading FlashVSR+ \($0.title)… \(Int(download.fraction * 100))%" }
        ?? kandinskyNote ?? download.failure ?? (kandinskyWeights != nil ? kandinsky.failure : nil)
        ?? (resumes ? "The 8-bit copy stopped partway; Make 8-bit Copy picks up where it left off." : nil) ?? problem
        ?? upscale.timestep.map { "Timestep \($0.formatted(.number.precision(.fractionLength(0...4))))" }
    VStack(alignment: .leading, spacing: 14) {
      Text("Upscale Image").font(.headline)
      Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 10) {
        GridRow {
          Text("Upscaler").gridColumnAlignment(.trailing)
          VStack(alignment: .leading, spacing: 6) {
            picker
            // Room for two lines always, so the sheet doesn't move between upscalers.
            Text(caption).font(.caption).foregroundStyle(.secondary)
              .lineLimit(2, reservesSpace: true)
          }
        }
        GridRow {
          Text("Scale")
          // SwiftUI can't grey one segment, so a scale this upscaler can't do stays choosable and
          // the note says why. Max only comes when it makes a size of its own; 1× only while
          // Kandinsky ImageSR is chosen, the one upscaler that enhances at the same size.
          Picker("Scale", selection: Binding(get: { upscale.scale }, set: { scale = $0 })) {
            ForEach(segments, id: \.self) {
              Text($0 == ImageUpscale.maxScale ? "Max" : "\($0)×").tag($0)
            }
          }
          .labelsHidden()
          .pickerStyle(.segmented)
          .disabled(offered.isEmpty)
        }
        GridRow {
          Text("Creativity")
          creativityControl
        }
        GridRow {
          Text("Size")
          VStack(alignment: .leading, spacing: 6) {
            Text(sizeText).monospacedDigit()
            Text(note ?? " ").font(.caption).foregroundStyle(.secondary)
              .lineLimit(2, reservesSpace: true)
          }
        }
      }
      Spacer(minLength: 0)
      HStack {
        Spacer()
        Button("Cancel", role: .cancel) {
          if downloading != nil {
            download.cancel()
          } else if kandinsky.downloading {
            kandinsky.cancel()
          } else if kandinsky.copying != nil {
            kandinsky.cancelEightBitCopy()
          } else {
            dismiss()
          }
        }
        .keyboardShortcut(.cancelAction)
        Button(mainTitle(missing: missing, kandinsky: kandinskyAction)) {
          if let missing {
            download.start(missing)
          } else if let kandinskyAction, let weights = kandinskyWeights {
            switch kandinskyAction {
            case .download: kandinsky.start(for: weights)
            case .makeCopy: kandinsky.makeEightBitCopy()
            }
          } else {
            create.upscaleCanvasImage(upscale)
            dismiss()
          }
        }
        .keyboardShortcut(.defaultAction)
        .disabled(
          downloading != nil || kandinskyBusy || (missing == nil && kandinskyAction == nil && problem != nil))
      }
    }
    .sheetPadding()
    .sheetFrame(width: 460, height: 310)
    .onChange(of: selection) {
      // 1× is Kandinsky ImageSR's, Max the others': the one that lacks it starts at the sheet's
      // default scale.
      if scale != chosenScale { scale = chosenScale }
    }
    .onAppear { kandinsky.refresh() }
  }

  /// Kandinsky ImageSR's creativity for the chosen scale: always there, usable only while it's
  /// the upscaler.
  private var creativityControl: some View {
    let level = creativity
    let range = KandinskyImageSRConfig.creativityLevels
    return HStack(spacing: 8) {
      Slider(
        value: Binding(get: { Double(level.wrappedValue) }, set: { level.wrappedValue = Int($0.rounded()) }),
        in: Double(range.lowerBound)...Double(range.upperBound), step: 1)
      Text("\(level.wrappedValue)").monospacedDigit()
        .frame(minWidth: 14, alignment: .trailing)
    }
    .disabled(kandinskyWeights == nil)
    .help(
      "How much new detail Kandinsky ImageSR invents: 0 stays closest to the image, 8 invents the most. 4 is Kandinsky's default at every scale.")
  }

  private func mainTitle(missing: FlashVSRFiles.Variant?, kandinsky action: KandinskyAction?) -> String {
    if let missing { return "Download \(Self.bytes(FlashVSRDownload.remainingBytes(missing)))" }
    return Self.kandinskyTitle(action, kandinsky)
  }

  private var picker: some View {
    Picker("Upscaler", selection: Binding(get: { selection }, set: { chosen = $0 })) {
      ForEach(models, id: \.file) { Text($0.name).tag("model:\($0.file)") }
      if !models.isEmpty { Divider() }
      ForEach(FlashVSRFiles.Variant.allCases, id: \.self) { variant in
        Text(
          "FlashVSR+ \(variant.title)" + (FlashVSRFiles.installed(variant) == nil ? " (not downloaded)" : "")
        ).tag("flashVSR:\(variant.rawValue)")
      }
      Text("Apple Super Resolution").tag("system")
      Text(Self.kandinskyLabel(.full, kandinsky)).tag("kandinsky:full")
      Text(Self.kandinskyLabel(.eightBit, kandinsky)).tag("kandinsky:eightBit")
      if !seedVR2.isEmpty { Divider() }
      ForEach(seedVR2, id: \.file) { Text($0.name).tag("seedVR2:\($0.file)") }
    }
    .labelsHidden()
  }

  private static func bytes(_ count: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
  }
}

/// Export Video… for a timeline or a video in History: as it is, or upscaled (Fast or Quality,
/// at a scale), with the size it makes and, when upscaling, about how long it takes. As it is
/// exports right away; upscaled, it's a Queue job.
struct VideoExportSheet: View {
  @Environment(\.dismiss) private var dismiss
  let width: Int
  let height: Int
  let frameCount: Int
  /// A video from outside the project, which is only here to be upscaled: there's no None, and
  /// the sheet names it.
  var name: String?
  /// Called with how to upscale, or nil to export as it is.
  let export: (TimelineUpscale?) -> Void
  @Environment(CreateModel.self) private var create
  /// "none" or a `ClipUpscale.Method`.
  @AppStorage("exportUpscale", store: RunDefaults.store) private var upscaleChoice = "none"
  /// A factor, as the Upscale Video sheet's.
  @AppStorage("exportUpscaleScale", store: RunDefaults.store) private var scale = 2.0
  @AppStorage("upscaleFlashVSRVariant", store: RunDefaults.store) private var variant = FlashVSRFiles.Variant.turbo
  @AppStorage("upscaleReCaVSRWeights", store: RunDefaults.store) private var weights = ReCaVSRFiles.Weights.full
  @AppStorage("upscaleSeedVR2Model", store: RunDefaults.store) private var seedVR2Model = ""

  private var method: ClipUpscale.Method? {
    // Without None, a saved None falls to the method that needs no download.
    ClipUpscale.Method(rawValue: upscaleChoice) ?? (name == nil ? nil : .system)
  }

  var body: some View {
    let controls = UpscaleControls(
      width: width, height: height,
      method: Binding(get: { method }, set: { upscaleChoice = $0?.rawValue ?? "none" }),
      scale: $scale, variant: $variant, weights: $weights, seedVR2Model: $seedVR2Model, modelFiles: create.modelFiles,
      offersNone: name == nil, server: create.runTargetUpscalers)
    let split = ClipUpscale.split(scale)
    let upscale = method.map {
      TimelineUpscale(
        method: $0, scale: split.scale, variant: variant, weights: weights, fractionalScale: split.fractionalScale,
        seedVR2Model: seedVR2Model)
    }
    let problem = controls.problem
    VStack(alignment: .leading, spacing: 12) {
      Text(name.map { "Upscale “\($0)”" } ?? "Export Video").font(.headline)
        .lineLimit(1).truncationMode(.middle)
      controls
      LabeledContent(
        "Takes about",
        value: upscale.map { problem == nil ? Self.duration($0.estimatedSeconds(frames: frameCount, width: width, height: height)) : "—" }
          ?? "Seconds")
      Text(
        upscale == nil
          ? "Exports right away."
          : "Upscaled exports run in the Queue, after what's queued; you choose where the file goes first."
      )
      .font(.caption).foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
      HStack {
        Spacer()
        Button("Cancel", role: .cancel) { dismiss() }
          .keyboardShortcut(.cancelAction)
        Button("Export…") {
          dismiss()
          export(upscale)
        }
        .keyboardShortcut(.defaultAction)
        .disabled(problem != nil)
      }
    }
    .sheetPadding()
    .sheetFrame(width: 500, height: 550)
  }

  private static func duration(_ seconds: Double) -> String {
    Duration.seconds(max(seconds, 60).rounded(.up))
      .formatted(.units(allowed: [.hours, .minutes], width: .wide, maximumUnitCount: 2))
  }
}

/// Method, FlashVSR+ variant, ReCaVSR's or Kandinsky VSR's weights, SeedVR2's model and scale for upscaling a
/// `width`×`height` video, with the size it makes, a Download button for the chosen model when it
/// isn't there yet, Make 8-bit Copy (ReCaVSR's or Kandinsky VSR's) and ReCaVSR's Import 8-bit
/// Copy…, and why it can't, if it can't. Every control stays; ones that don't apply are disabled.
struct UpscaleControls: View {
  let width: Int
  let height: Int
  /// nil: not upscaling (only when `offersNone`).
  @Binding var method: ClipUpscale.Method?
  /// A factor: 2, 4, or Kandinsky VSR's 2.25.
  @Binding var scale: Double
  @Binding var variant: FlashVSRFiles.Variant
  @Binding var weights: ReCaVSRFiles.Weights
  /// SeedVR2's model file; kept to one that's offered.
  @Binding var seedVR2Model: String
  /// The files in this device's models folders, for its SeedVR2 models.
  let modelFiles: [String]
  /// A None choice before Quality and Fast, for exporting as it is.
  let offersNone: Bool
  /// The clip's frames, for an upscale into History, which holds them all (Kandinsky VSR's
  /// memory grows with them); nil for an export, which streams.
  let heldFrames: Int?
  /// Where it would run, when that's a server: what it has decides, not what's on this device.
  let server: (name: String, upscalers: RemoteUpscalers)?
  private var download = FlashVSRDownload.shared
  private var recaVSR = ReCaVSRDownload.shared
  /// Kandinsky VSR's files as its downloader last looked, never the disk on a redraw.
  private var kandinsky = KandinskyVSRDownload.shared
  /// The file picker for Import 8-bit Copy….
  @State private var choosingEightBit = false

  init(
    width: Int, height: Int, method: Binding<ClipUpscale.Method?>, scale: Binding<Double>,
    variant: Binding<FlashVSRFiles.Variant>, weights: Binding<ReCaVSRFiles.Weights>,
    seedVR2Model: Binding<String> = .constant(""), modelFiles: [String] = [], offersNone: Bool = false,
    heldFrames: Int? = nil, server: (name: String, upscalers: RemoteUpscalers)? = nil
  ) {
    _seedVR2Model = seedVR2Model
    self.modelFiles = modelFiles
    self.heldFrames = heldFrames
    self.server = server
    self.width = width
    self.height = height
    _method = method
    _scale = scale
    _variant = variant
    _weights = weights
    self.offersNone = offersNone
  }

  /// The scales the chosen method can do at this size.
  private var scales: [Double] {
    // What Apple's model offers depends on the device and the size. A server's isn't asked; this
    // device's is the best guess, and a server that differs fails the job saying so.
    if server != nil, method == .system {
      let here = ClipUpscale.offeredScales(width: width, height: height, method: .system)
      return here.isEmpty ? ClipUpscale.scales.map(Double.init) : here
    }
    // Kandinsky VSR's limit is the memory of the Mac that runs it: a server's own, or none when
    // it doesn't say (it checks when the job arrives).
    if let server, method == .kandinskyVSR {
      return ClipUpscale.offeredScales(
        width: width, height: height, method: .kandinskyVSR, kandinskyLimit: server.upscalers.kandinskyVSRPixelLimit ?? .max)
    }
    return method.map { ClipUpscale.offeredScales(width: width, height: height, method: $0) } ?? []
  }

  /// The Scale picker's segments: the method's scales, and always ×2.25, which only Kandinsky VSR
  /// can choose, and Max, which Kandinsky VSR and Fast can't.
  nonisolated static func segments(offered: [Double]) -> [Double] {
    let factors = offered.filter { $0 != ClipUpscale.maxFactor }
    let shown = factors.isEmpty ? ClipUpscale.scales.map(Double.init) : factors
    return Array(Set(shown + [ClipUpscale.twoAndAQuarter])).sorted() + [ClipUpscale.maxFactor]
  }

  /// The SeedVR2 models where it would run: this device's, or the server's.
  private var seedVR2Models: [(file: String, name: String)] {
    ImageUpscale.seedVR2Models(in: server.map { $0.upscalers.seedVR2 ?? [] } ?? modelFiles)
  }

  /// An iPad doesn't run ReCaVSR or Kandinsky VSR; it can send them to a paired Mac that has them.
  private var recaVSROffered: Bool { ReCaVSRFiles.runsHere || !(server?.upscalers.recaVSR ?? []).isEmpty }
  private var kandinskyOffered: Bool { KandinskyVSRFiles.runsHere || !(server?.upscalers.kandinskyVSR ?? []).isEmpty }

  /// Why it can't upscale with these choices; nil when it can (or isn't upscaling).
  var problem: String? {
    guard let method else { return nil }
    if let server {
      if method != .kandinskyVSR, scale == ClipUpscale.twoAndAQuarter {
        return "Only Kandinsky VSR scales by 2.25×; choose 2× or 4×."
      }
      if !ClipUpscale.maxMethods.contains(method), scale == ClipUpscale.maxFactor {
        return "Kandinsky VSR and Fast have no Max; choose a scale."
      }
      switch method {
      case .flashVSR:
        guard server.upscalers.flashVSR.contains(variant) else {
          return "\(server.name) doesn't have FlashVSR+ \(variant.title). Download it there."
        }
        return scales.contains(scale) ? nil : "That's too large for FlashVSR+."
      case .system:
        return server.upscalers.superResolution ? nil : "\(server.name) doesn't support Apple Super Resolution."
      case .recaVSR:
        guard (server.upscalers.recaVSR ?? []).contains(weights) else {
          return "\(server.name) doesn't have ReCaVSR \(weights.title). Set it up there."
        }
        return scales.contains(scale) ? nil : "That's too large for ReCaVSR."
      case .kandinskyVSR:
        guard (server.upscalers.kandinskyVSR ?? []).contains(weights) else {
          return "\(server.name) doesn't have Kandinsky VSR \(weights.title). Set it up there."
        }
        return scales.contains(scale) ? nil : "That's too large for Kandinsky VSR on \(server.name)."
      case .seedVR2:
        guard (server.upscalers.seedVR2 ?? []).contains(seedVR2Model) else {
          return "\(server.name) doesn't have a SeedVR2 model. Add one to its models folder."
        }
        return scales.contains(scale) ? nil : "That's too large for SeedVR2."
      }
    }
    let kandinsky = kandinsky
    return ClipUpscale.problem(
      width: width, height: height, scale: scale, method: method, variant: variant, weights: weights,
      seedVR2Model: seedVR2Models.contains { $0.file == seedVR2Model } ? seedVR2Model : "", frames: heldFrames,
      kandinskyMissing: { kandinsky.missing[$0] })
  }

  /// The caption under the method picker.
  static func caption(_ method: ClipUpscale.Method?) -> String {
    switch method {
    case .flashVSR: "FlashVSR+ restores detail as one stream, steady from frame to frame. It takes a few seconds a frame."
    case .recaVSR:
      "ReCaVSR restores detail with a large video model, reusing what it made for the frames before. About a second a frame at 1080p."
    case .kandinskyVSR:
      "Kandinsky 6.0 VSR restores detail tile by tile with a video diffusion model in two steps. Slow: several seconds a frame."
    case .seedVR2:
      "SeedVR2 restores detail with a diffusion model in one step, many frames at once so they stay steady. Pick a SeedVR2 model from your models folder."
    case .system: "Apple Super Resolution runs on the Neural Engine in seconds. macOS downloads its model the first time."
    case nil: "At its own size."
    }
  }

  /// What Make 8-bit Copy says for Kandinsky VSR: the copy's size, less what a stopped copy wrote.
  static func kandinskyCopyTitle(_ kandinsky: KandinskyVSRDownload) -> String {
    "Make 8-bit Copy (\(bytes(max(KandinskyVSRDownload.eightBitBytes - (kandinsky.partialCopy ?? 0), 0))))"
  }

  /// What Download says for Kandinsky VSR's `weights`: what it would fetch.
  static func kandinskyDownloadTitle(_ weights: UpscaleWeights, _ kandinsky: KandinskyVSRDownload) -> String {
    "Download Kandinsky VSR (\(bytes(kandinsky.remaining[weights] ?? 0)))"
  }

  var body: some View {
    let size =
      method.map { ClipUpscale.outputSize(width: width, height: height, scale: scale, method: $0) }
        ?? (width: width, height: height)
    // Read while they change, so the controls follow the downloads and the copy.
    let downloading = download.variant
    let missing = FlashVSRFiles.installed(variant) == nil
    let recaVSRDownloaded = !recaVSR.downloading && recaVSR.isDownloaded
    let hasEightBit = recaVSR.hasEightBitCopy
    let recaVSROffered = recaVSROffered
    let kandinskyOffered = kandinskyOffered
    let kandinskyHere = server == nil && KandinskyVSRFiles.runsHere
    let unoffered = [recaVSROffered ? nil : "ReCaVSR", kandinskyOffered ? nil : "Kandinsky VSR"].compactMap(\.self)
    let offered = scales
    let seedVR2Models = seedVR2Models
    Group {
      Picker(offersNone ? "Upscale" : "Method", selection: $method) {
        if offersNone { Text("None").tag(ClipUpscale.Method?.none) }
        Text("Quality").tag(ClipUpscale.Method?.some(.flashVSR))
        Text("ReCaVSR").tag(ClipUpscale.Method?.some(.recaVSR)).selectionDisabled(!recaVSROffered)
        Text("Kandinsky").tag(ClipUpscale.Method?.some(.kandinskyVSR)).selectionDisabled(!kandinskyOffered)
        Text("SeedVR2").tag(ClipUpscale.Method?.some(.seedVR2)).selectionDisabled(seedVR2Models.isEmpty)
        Text("Fast").tag(ClipUpscale.Method?.some(.system))
      }
      .pickerStyle(.menu)
      .fixedSize()
      Text(Self.caption(method))
        .font(.caption).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      if !unoffered.isEmpty {
        Text(
          unoffered.count == 1
            ? "\(unoffered[0]) runs on a paired Mac that has it: choose one in Run on."
            : "ReCaVSR and Kandinsky VSR run on a paired Mac that has them: choose one in Run on."
        )
        .font(.caption).foregroundStyle(.secondary)
      }
      Picker("Version", selection: $variant) {
        ForEach(FlashVSRFiles.Variant.allCases, id: \.self) { Text($0.title).tag($0) }
      }
      .pickerStyle(.segmented)
      .disabled(method != .flashVSR)
      .help("Turbo is fast; Base searches wider for a little more detail")
      Picker("Weights", selection: $weights) {
        ForEach(ReCaVSRFiles.Weights.allCases, id: \.self) { Text($0.title).tag($0) }
      }
      .pickerStyle(.segmented)
      .disabled(!(method == .recaVSR && recaVSROffered || method == .kandinskyVSR && kandinskyOffered))
      .help("8-bit uses less memory and looks nearly the same; it needs the 8-bit copy")
      Picker("SeedVR2 Model", selection: $seedVR2Model) {
        if seedVR2Models.isEmpty { Text("None in the models folder").tag(seedVR2Model) }
        ForEach(seedVR2Models, id: \.file) { Text($0.name).tag($0.file) }
      }
      .pickerStyle(.menu)
      .fixedSize()
      .disabled(method != .seedVR2 || seedVR2Models.isEmpty)
      HStack {
        if method == .recaVSR {
          if recaVSR.downloading {
            ProgressView(value: recaVSR.fraction) { Text("Downloading ReCaVSR…").font(.caption) }
            Button("Cancel") { recaVSR.cancel() }
          } else {
            Button("Download ReCaVSR (\(Self.bytes(ReCaVSRDownload.remainingBytes)))") { recaVSR.start() }
              .disabled(recaVSRDownloaded || recaVSR.importing != nil || server != nil || !ReCaVSRFiles.runsHere)
              .help("Downloads it into \(ReCaVSRFiles.folderName) in the models folder, from Hugging Face")
          }
        } else if method == .kandinskyVSR {
          if kandinsky.downloading {
            ProgressView(value: kandinsky.fraction) { Text("Downloading Kandinsky VSR…").font(.caption) }
            Button("Cancel") { kandinsky.cancel() }
          } else {
            Button(Self.kandinskyDownloadTitle(weights, kandinsky)) { kandinsky.start(for: weights) }
              .disabled((kandinsky.remaining[weights] ?? 0) == 0 || kandinsky.copying != nil || !kandinskyHere)
              .help("Downloads it into \(KandinskyVSRFiles.folderName) in the models folder, from Hugging Face")
          }
        } else if let downloading, downloading == variant {
          ProgressView(value: download.fraction) {
            Text("Downloading FlashVSR+ \(variant.title)…").font(.caption)
          }
          Button("Cancel") { download.cancel() }
        } else {
          Button(
            "Download FlashVSR+ \(variant.title) (\(Self.bytes(FlashVSRDownload.remainingBytes(variant))))"
          ) {
            download.start(variant)
          }
          .disabled(method != .flashVSR || !missing || downloading != nil || server != nil)
          .help("Downloads it into \(FlashVSRFiles.folderName) in the models folder, from Hugging Face")
        }
      }
      HStack {
        if method == .kandinskyVSR, let copying = kandinsky.copying {
          ProgressView(value: copying) { Text("Making Kandinsky VSR's 8-bit copy…").font(.caption) }
          Button("Stop") { kandinsky.cancelEightBitCopy() }
        } else if let copying = recaVSR.copying {
          ProgressView(value: copying) { Text("Making ReCaVSR's 8-bit copy…").font(.caption) }
          Button("Stop") { recaVSR.cancelEightBitCopy() }
        } else if let importing = recaVSR.importing {
          ProgressView(value: importing) { Text("Importing ReCaVSR's 8-bit copy…").font(.caption) }
          Button("Cancel") { recaVSR.cancelImport() }
        } else {
          if method == .kandinskyVSR {
            Button(Self.kandinskyCopyTitle(kandinsky)) { kandinsky.makeEightBitCopy() }
              .disabled(!kandinsky.canMakeCopy || kandinsky.downloading || !kandinskyHere)
              .help("Writes an 8-bit copy of Kandinsky VSR beside it in the models folder, for the 8-bit weights")
          } else {
            Button("Make 8-bit Copy (\(Self.bytes(ReCaVSRDownload.eightBitBytes)))") { recaVSR.makeEightBitCopy() }
              .disabled(
                method != .recaVSR || !recaVSRDownloaded || hasEightBit || server != nil || !ReCaVSRFiles.runsHere)
              .help("Writes an 8-bit copy of ReCaVSR beside it in the models folder, for the 8-bit weights")
          }
          Button("Import 8-bit Copy…") { choosingEightBit = true }
            .disabled(
              method != .recaVSR || hasEightBit || recaVSR.downloading || server != nil || !ReCaVSRFiles.runsHere)
            .help("Copies an 8-bit copy of ReCaVSR you already have into the models folder, and downloads the two small files it needs if they're missing")
            // Any file: a copy may have been renamed, and the import checks what it is.
            .fileImporter(isPresented: $choosingEightBit, allowedContentTypes: [.data]) { result in
              guard case .success(let url) = result else { return }
              recaVSR.importEightBit(url)
            }
            .fileDialogDefaultDirectory(FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first)
        }
      }
      if let failure = recaVSR.failure, method == .recaVSR {
        Text(failure).font(.caption).foregroundStyle(.red)
      }
      if let failure = kandinsky.failure, method == .kandinskyVSR {
        Text(failure).font(.caption).foregroundStyle(.red)
      }
      if let failure = download.failure {
        Text(failure).font(.caption).foregroundStyle(.red)
      }
      Picker("Scale", selection: $scale) {
        ForEach(Self.segments(offered: offered), id: \.self) { factor in
          Text(ClipUpscale.label(factor)).tag(factor)
            // ×2.25 is Kandinsky VSR's alone; Max isn't Kandinsky VSR's or Fast's.
            .selectionDisabled(
              (factor == ClipUpscale.twoAndAQuarter || factor == ClipUpscale.maxFactor) && !offered.contains(factor))
        }
      }
      .pickerStyle(.segmented)
      .disabled(method == nil || offered.isEmpty)
      LabeledContent("Size", value: "\(width) × \(height) → \(size.width) × \(size.height)")
      if let problem {
        Text(problem).font(.caption).foregroundStyle(.secondary)
      }
    }
    // On each control, which is harmless: the first sets things right.
    .onAppear {
      offerScale()
      offerModel()
      recaVSR.refresh()
      kandinsky.refresh()
    }
    .onChange(of: method) { offerScale() }
    // Another server (or this device) offers other scales: Kandinsky VSR's limit is the server's.
    .onChange(of: server?.upscalers) {
      offerScale()
      offerModel()
    }
    .onChange(of: modelFiles) { offerModel() }
  }

  /// Keeps SeedVR2's model to one that's offered, when there is one.
  private func offerModel() {
    let files = seedVR2Models.map(\.file)
    if let first = files.first, !files.contains(seedVR2Model) { seedVR2Model = first }
  }

  /// Keeps the scale to one the method offers at this size.
  private func offerScale() {
    if let first = scales.first, !scales.contains(scale) { scale = first }
  }

  private static func bytes(_ count: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
  }
}
