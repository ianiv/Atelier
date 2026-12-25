import SwiftUI

/// The Select tool's controls, over the bottom of the canvas while Select is the tool: Smart |
/// Rectangle | Lasso (what a drag makes), Select Subject (Vision, nothing to download), SAM 2.1's
/// size and download, then Shrink and Grow to move the preview's edge, Add / Subtract / Replace to
/// put it into the mask, Fill to paint it with the paint color, and Clear Points. Every control
/// stays; ones that can't act are disabled.
struct AutoMaskBar: View {
  @Environment(CreateModel.self) private var model
  @Environment(\.undoManager) private var undoManager
  private var download = SAMDownload.shared
  /// The Smart | Rectangle | Lasso segment under the pointer, for that segment's tooltip.
  @State private var hoveredMode: SelectMode?
  @State private var modePickerWidth: Double = 0

  var body: some View {
    // One row when the canvas is wide enough, else two (an iPad in portrait, a narrow window).
    ToolBarPanel(help: model.autoMask.selectMode.gestureHelp) {
      selecting
    } second: {
      committing
    } footer: {
      if let failure = model.autoMask.failure ?? download.failure {
        Text(failure).font(.caption).foregroundStyle(.red).lineLimit(2)
      } else if let pixels = model.autoMask.shrunkAwayBy {
        Text("Shrinking by \(pixels) px leaves nothing.").font(.caption).foregroundStyle(.secondary)
      }
    }
    .onAppear { download.refresh() }
  }

  /// Smart | Rectangle | Lasso, Select Subject, SAM's size and download, the iPad's
  /// include/exclude choice.
  @ViewBuilder private var selecting: some View {
    @Bindable var session = model.autoMask
    let paints = model.canPaintMask
    let installed = download.isInstalled(session.size)
    let downloading = download.size
    // Icons, each mode's name its accessibility label and tooltip. SwiftUI ignores `.help` on a
    // segmented picker's items (the segments are one platform control), so the picker's own
    // tooltip follows the segment under the pointer instead; the segments are equal widths.
    // Hover tracking takes no clicks: the picker keeps its own look, keyboard and VoiceOver.
    Picker("Select", selection: $session.selectMode) {
      ForEach(SelectMode.allCases, id: \.self) { mode in
        Label(mode.title, systemImage: mode.systemImage).tag(mode)
      }
    }
    .pickerStyle(.segmented)
    .labelsHidden()
    .labelStyle(.iconOnly)
    .fixedSize()
    .onGeometryChange(for: Double.self) { $0.size.width } action: { modePickerWidth = $0 }
    .onContinuousHover { phase in
      guard case .active(let location) = phase, modePickerWidth > 0 else { return hoveredMode = nil }
      let modes = SelectMode.allCases
      let index = Int(location.x / (modePickerWidth / Double(modes.count)))
      hoveredMode = modes.indices.contains(index) ? modes[index] : nil
    }
    .help(hoveredMode?.help ?? "What a drag selects: Smart, Rectangle or Lasso")
    .disabled(!paints)
    Divider().frame(height: 18)
    Button("Select Subject", systemImage: "person.crop.rectangle") {
      model.autoMask.selectSubject(model: model, undoManager: undoManager)
    }
    .help("Selects the image's main subjects, with Apple's subject detection. Nothing to download.")
    .disabled(!paints || session.isBusy)
    Divider().frame(height: 18)
    Menu {
      Picker(
        "SAM 2.1 Size",
        selection: Binding(get: { session.size }, set: { model.autoMask.setSize($0, model: model, undoManager: undoManager) })
      ) {
        ForEach(SAMFiles.Size.allCases, id: \.self) { size in
          Text("\(size.title) (\(Self.bytes(size.bytes)))").tag(size)
        }
      }
      .pickerStyle(.inline)
    } label: {
      Text("SAM \(session.size.title)").touchTarget()
    }
    .menuIndicator(.visible)
    .fixedSize()
    .help("Which SAM 2.1 model clicks and boxes use: Small is the default; Tiny is faster, Large more exact.")
    .disabled(downloading != nil)
    if let downloading {
      ProgressView(value: download.fraction) {
        Text("Downloading SAM \(downloading.title)…").font(.caption)
      }
      .frame(width: 140)
      Button("Cancel") { download.cancel() }
    } else {
      Button(installed ? "Downloaded" : "Download (\(Self.bytes(download.remainingBytes(session.size))))") {
        download.start(session.size)
      }
      .disabled(installed || download.destination == nil)
      .help(Self.downloadHelp(session.size, into: download.destination))
    }
    #if os(iOS)
      // No Option key: this decides what a tap marks.
      Picker("Point", selection: $session.negative) {
        Label("Include", systemImage: "plus.circle").tag(false)
        Label("Exclude", systemImage: "minus.circle").tag(true)
      }
      .pickerStyle(.segmented)
      .labelStyle(.iconOnly)
      .fixedSize()
      .help("What a tap marks: something to include, or to leave out")
      // Rectangle and Lasso make no points.
      .disabled(!paints || !installed || session.selectMode != .smart)
    #endif
  }

  /// Shrink and Grow, Add / Subtract / Replace, Fill and Clear Points.
  @ViewBuilder private var committing: some View {
    @Bindable var session = model.autoMask
    let paints = model.canPaintMask, edits = model.canEditMask
    let hasPreview = session.preview != nil
    // Nothing to commit when nothing is selected, or shrinking left nothing.
    let hasSelection = session.preview?.stroke != nil
    ProgressView().controlSize(.small).opacity(session.isBusy ? 1 : 0)
    Button("Shrink") {
      session.adjust(by: -session.growStep, model: model, undoManager: undoManager)
    }
    .disabled(!edits || !session.canAdjust(by: -session.growStep))
    .help("Move the selection's edge in by \(session.growStep) px. \(Self.growState(session.grow))")
    BrushSizeMenu(
      "Grow and Shrink Amount",
      size: Binding(get: { Double(session.growStep) }, set: { session.growStep = Int($0) }),
      sizes: AutoMaskSession.growSteps.map(Double.init),
      help: "How far Shrink and Grow move the selection's edge, in image pixels"
    )
    .disabled(!edits)
    Button("Grow") {
      session.adjust(by: session.growStep, model: model, undoManager: undoManager)
    }
    .disabled(!edits || !session.canAdjust(by: session.growStep))
    .help("Move the selection's edge out by \(session.growStep) px. \(Self.growState(session.grow))")
    Divider().frame(height: 18)
    ForEach(AutoMaskMode.allCases, id: \.self) { mode in
      Button(mode.title) {
        model.commitAutoMaskPreview(mode: mode, undoManager: undoManager)
      }
      .disabled(!hasSelection || session.isBusy || (mode == .subtract ? model.canvasMask == nil : !paints))
      .help(Self.help(mode))
    }
    // Into the paint layer instead of the mask.
    Button("Fill") {
      model.fillAutoMaskPreview(undoManager: undoManager)
    }
    .disabled(!hasSelection || session.isBusy || !model.canPaintColor)
    .help("Fill the selection with the paint color (the Color layer's), leaving the mask as it is")
    Button("Clear Points", systemImage: "xmark.circle") {
      model.autoMask.clearPoints(model: model, undoManager: undoManager)
    }
    .labelStyle(.iconOnly)
    .help("Clear Points (Esc)")
    .disabled(!session.hasPrompt && !hasPreview)
  }

  /// What Grow and Shrink come to so far, for their tooltips.
  static func growState(_ pixels: Int) -> String {
    if pixels == 0 { return "Now as it was selected." }
    return "Now \(abs(pixels)) px \(pixels > 0 ? "out from" : "in from") where it was selected."
  }

  private static func help(_ mode: AutoMaskMode) -> String {
    switch mode {
    case .add: "Add the selection to the mask"
    case .subtract: "Take the selection out of the mask"
    case .replace: "Make the selection the whole mask"
    }
  }

  /// Where the Download button puts SAM, named so it's no surprise.
  private static func downloadHelp(_ size: SAMFiles.Size, into folder: URL?) -> String {
    guard let folder else {
      return "No models folder can take SAM 2.1 now: connect the models folder's drive, or add a folder in Settings ▸ Models."
    }
    return "Downloads SAM 2.1 \(size.title) from Hugging Face into \(SAMFiles.folderName) in \(folder.path). Clicking and dragging a box to select need it."
  }

  private static func bytes(_ count: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
  }
}
