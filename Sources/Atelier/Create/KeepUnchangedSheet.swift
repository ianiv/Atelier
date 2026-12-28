import SwiftUI

/// Keep Unchanged Pixels… on the canvas image: Keep Unchanged Pixels with its four settings
/// chosen, beside a preview of what they make; then queue it. The result is a new image in History
/// after the edit, as the one-click item's is. For an image the command made, the settings start
/// from that image's own and the run goes back to the edit it was made from (`Snapback.pair`);
/// otherwise they start from the ones last applied here.
///
/// The preview compares both images fit to `Snapback.Preview.side`, with the smoothing and blend
/// scaled as far as the images were, so it comes close to the full-size job without matching it
/// to the pixel; the sheet says so. Zoomed in, the part in view is compared from the full-size
/// images. Changes can be erased with a brush, so the original comes back there
/// (`KeepUnchangedModel`, `Snapback.Options.erased`). Laid out as Match Colors… is.
struct KeepUnchangedSheet: View {
  @Environment(CreateModel.self) private var create
  @Environment(\.dismiss) private var dismiss
  /// The step it was opened for, kept here: the canvas can change while the sheet is open.
  let item: HistoryItem
  @AppStorage("keepUnchangedCompareMode", store: RunDefaults.store) private var compareMode = ColorMatchSheet.CompareMode.sideBySide
  @AppStorage("keepUnchangedShowsChanges", store: RunDefaults.store) private var showsChanges = false
  @State private var threshold: Double
  @State private var blur: Double
  @State private var feather: Double
  @State private var shadeMatch: Bool
  /// The sliders' ranges: the sheet's, reaching as far as the step's own settings when it was made
  /// with larger ones (by an agent), so they start where those are.
  private let thresholdRange: ClosedRange<Int>
  private let blurRange: ClosedRange<Int>
  private let featherRange: ClosedRange<Int>
  @State private var preview: Result<Snapback.Preview, Snapback.Failure>?
  /// The zoom, the erased changes and the result as drawn.
  @State private var model: KeepUnchangedModel
  @AppStorage("keepUnchangedBrushSize", store: RunDefaults.store) private var brushSize = 32.0
  /// The height the controls take when all of them show, which is as tall as their scroll view
  /// may grow: the pictures get the rest.
  @State private var controlsHeight: CGFloat = 280

  /// The size the sheet opens at until it's been dragged to another, and the smallest it goes.
  static let defaultSize = ColorMatchSheet.defaultSize
  static let minSize = ColorMatchSheet.minSize
  /// What the size it was last dragged to is remembered under (`resizableSheetFrame`).
  static let sizeKey = "keepUnchangedSheet"
  /// Where the settings last applied here are remembered. The one-click item never reads them.
  static let thresholdKey = "keepUnchangedThreshold"
  static let blurKey = "keepUnchangedBlur"
  static let featherKey = "keepUnchangedFeather"
  static let shadeMatchKey = "keepUnchangedShadeMatch"

  init(item: HistoryItem) {
    self.item = item
    let start = (item.sidecar.snapback?.options ?? Self.remembered).snapped
    thresholdRange = Self.range(Snapback.Options.sheetThreshold, reaching: start.changeThreshold)
    blurRange = Self.range(Snapback.Options.sheetBlur, reaching: start.blur)
    featherRange = Self.range(Snapback.Options.sheetFeather, reaching: start.feather)
    _threshold = State(initialValue: Double(start.changeThreshold))
    _blur = State(initialValue: Double(start.blur))
    _feather = State(initialValue: Double(start.feather))
    _shadeMatch = State(initialValue: start.shadeMatch)
    _model = State(initialValue: KeepUnchangedModel(strokes: start.erased.strokes))
  }

  /// The settings last applied here, or the defaults.
  static var remembered: Snapback.Options {
    let store = RunDefaults.store
    let defaults = Snapback.Options()
    func number(_ key: String, _ range: ClosedRange<Int>, _ fallback: Int) -> Int {
      Snapback.Options.whole((store.object(forKey: key) as? NSNumber)?.doubleValue, in: range) ?? fallback
    }
    return Snapback.Options(
      changeThreshold: number(thresholdKey, Snapback.Options.sheetThreshold, defaults.changeThreshold),
      blur: number(blurKey, Snapback.Options.sheetBlur, defaults.blur),
      feather: number(featherKey, Snapback.Options.sheetFeather, defaults.feather),
      shadeMatch: store.object(forKey: shadeMatchKey) as? Bool ?? defaults.shadeMatch)
  }

  /// `range`, made longer to take `value` when that's past its end.
  static func range(_ range: ClosedRange<Int>, reaching value: Int) -> ClosedRange<Int> {
    range.lowerBound...max(range.upperBound, value)
  }

  /// Keeps `options` for the next time the sheet opens on an image without settings of its own:
  /// not the erased changes, which are where they are in this image.
  static func remember(_ options: Snapback.Options) {
    RunDefaults.set(options.changeThreshold, forKey: thresholdKey)
    RunDefaults.set(options.blur, forKey: blurKey)
    RunDefaults.set(options.feather, forKey: featherKey)
    RunDefaults.set(options.shadeMatch, forKey: shadeMatchKey)
  }

  private var options: Snapback.Options {
    Snapback.Options(
      changeThreshold: Int(threshold.rounded()), blur: Int(blur.rounded()), feather: Int(feather.rounded()), shadeMatch: shadeMatch,
      erased: CanvasMask(strokes: model.strokes)
    ).snapped
  }

  private var rendered: Snapback.Preview.Rendered? { model.shown?.fitted }

  /// The step whose image is compared: the edit a step this made was made from.
  private var source: HistoryItem? { create.keepUnchangedTarget(for: item)?.source }

  /// Why Apply can't be pressed, if it can't.
  private var problem: String? {
    guard let preview else { return "Reading the image and its original…" }
    if case .failure(let failure) = preview { return failure.localizedDescription }
    // Another project was opened under the sheet: the job would be queued for the wrong one.
    if create.history.item(tensorId: item.tensorId) == nil { return "That image isn't in the open project any more." }
    if let failure = create.keepUnchangedProblem(for: item, options: options) { return failure.localizedDescription }
    if create.pendingKeepUnchanged(for: item, options: options) != nil {
      return "Keep Unchanged Pixels with these settings is already waiting or running for this image."
    }
    return nil
  }

  /// What to look out for in the result; Apply can still be pressed.
  private var caution: String? { readyPreview?.mayDrift == true ? Snapback.driftNote : nil }

  /// What the preview makes, in a line, or nothing while it's drawn.
  private var outcomeNote: String {
    guard let rendered else { return " " }
    return "Preview: puts back \(Snapback.percent(rendered.restored)) exactly, \(Snapback.percent(rendered.changed)) changed."
  }

  /// What's worth knowing about the image before running: that it's run again from the edit, or
  /// that the edit was made with the setting on. Or that the last stroke wasn't kept.
  private var imageNote: String {
    if model.isFull { return "That's as much as can be erased in one image. A larger brush covers more with each stroke." }
    if item.sidecar.snapback != nil { return "Runs again on the image this one was made from." }
    if let source, Snapback.ranDuringGeneration(Snapback.facts(of: source)) { return Snapback.ranDuringGenerationNote }
    return " "
  }

  var body: some View {
    let problem = self.problem
    VStack(alignment: .leading, spacing: 14) {
      Text("Keep Unchanged Pixels").font(.headline)
      Picker("Comparison", selection: $compareMode) {
        ForEach(ColorMatchSheet.CompareMode.allCases, id: \.self) { Text($0.title).tag($0) }
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      .fixedSize()
      .frame(maxWidth: .infinity)
      pictures
        .frame(maxWidth: .infinity, minHeight: Self.minPicturesHeight, maxHeight: .infinity)
      KeepUnchangedControls(model: model, brushSize: $brushSize, isReady: readyPreview != nil)
      // As Match Colors… lays it out: ahead of the pictures for room, then scrolling.
      ScrollView {
        VStack(alignment: .leading, spacing: 12) {
          Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 2) {
            slider(
              "Threshold", $threshold, range: thresholdRange, value: "\(options.changeThreshold)",
              ends: true, hint: "Pixels within this of the original (out of 255) are put back.")
            slider(
              "Smoothing", $blur, range: blurRange, value: "\(options.blur) px", ends: false,
              hint: "Evens out grain and fine noise before comparing.")
            slider(
              "Blend", $feather, range: featherRange, value: "\(options.feather) px", ends: false,
              hint: "How far changed areas fade into what's put back.")
          }
          VStack(alignment: .leading, spacing: 4) {
            Toggle("Match shading around changes", isOn: $shadeMatch)
            Text("Moves the changed part's color to what's around it.")
              .font(.caption).foregroundStyle(.secondary)
          }
          Toggle("Show Changed Areas", isOn: $showsChanges)
          VStack(alignment: .leading, spacing: 4) {
            // Room for each line always, so nothing moves when one arrives or changes.
            Text(outcomeNote)
              .font(.caption).foregroundStyle(.secondary)
              .lineLimit(1, reservesSpace: true)
            Text(imageNote)
              .font(.caption).foregroundStyle(.secondary)
              .lineLimit(2, reservesSpace: true)
            Text(problem ?? caution ?? " ")
              .font(.caption).foregroundStyle(.secondary)
              .lineLimit(2, reservesSpace: true)
          }
        }
        .frame(maxWidth: Self.maxControlsWidth, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { controlsHeight = $0 }
        .frame(maxWidth: .infinity)
      }
      .scrollBounceBehavior(.basedOnSize)
      .frame(maxHeight: controlsHeight)
      .layoutPriority(1)
      HStack {
        Spacer()
        Button("Cancel", role: .cancel) { dismiss() }
          .keyboardShortcut(.cancelAction)
        Button("Apply") {
          // Return pressed part way through a stroke would leave that stroke out.
          guard !model.isMoving else { return }
          if create.keepUnchanged(item, options: options) { Self.remember(options) }
          dismiss()
        }
        .keyboardShortcut(.defaultAction)
        .disabled(problem != nil)
      }
    }
    .sheetPadding()
    .resizableSheetFrame(
      minWidth: Self.minSize.width, minHeight: Self.minSize.height, idealSize: Self.defaultSize, rememberedAs: Self.sizeKey)
    // Once: the images don't change under the sheet.
    .task { preview = await create.keepUnchangedPreview(for: item) }
    // Again whenever a setting, the erased changes or the part in view changes (or the preview
    // arrives), away from the main actor; a newer one cancels this one.
    .task(id: Rendering(options: options, window: model.window, ready: readyPreview != nil)) {
      if let readyPreview { await model.render(options, window: model.window, of: readyPreview) }
    }
    .task(id: Reading(window: model.window, ready: readyPreview != nil)) {
      if let readyPreview { await model.readEdit(model.window, of: readyPreview) }
    }
    // Erasing goes by what's marked as changed.
    .onChange(of: model.tool) { if model.tool == .erase { showsChanges = true } }
    // Cancel and Apply close it: a drag down on a picture must never swipe it away.
    .interactiveDismissDisabled()
    #if os(macOS)
    .onAppear { if Automation.isRequested { KeepUnchangedModel.current = model } }
    #endif
  }

  private var readyPreview: Snapback.Preview? {
    if case .success(let preview) = preview { return preview }
    return nil
  }

  /// One setting's rows: its name, its slider and its value, and what it does under the slider.
  /// `ends` names the slider's two ends (the edit and the original) when it goes between them.
  @ViewBuilder private func slider(
    _ title: String, _ amount: Binding<Double>, range: ClosedRange<Int>, value: String, ends: Bool, hint: String
  ) -> some View {
    GridRow(alignment: ColorMatchSheet.sliderRowAlignment) {
      Text(title).gridColumnAlignment(.trailing)
      // Every slider has the Threshold's end labels, hidden where they name nothing, so the tracks
      // line up.
      Slider(value: wholeSteps(amount), in: Double(range.lowerBound)...Double(range.upperBound)) {
        Text(title)
      } minimumValueLabel: {
        Self.label("Edit").opacity(ends ? 1 : 0).accessibilityHidden(!ends)
      } maximumValueLabel: {
        Self.label("Original").opacity(ends ? 1 : 0).accessibilityHidden(!ends)
      }
      .labelsHidden()
      .frame(maxWidth: .infinity)
      .accessibilityLabel(title)
      .accessibilityHint(hint)
      Text(value)
        .monospacedDigit()
        .frame(width: 56, alignment: .trailing)
    }
    .padding(.top, 6)
    GridRow {
      Text("").accessibilityHidden(true)
      Text(hint)
        .font(.caption).foregroundStyle(.secondary)
        .lineLimit(1, reservesSpace: true)
        .accessibilityHidden(true)
    }
  }

  /// `amount` set in whole numbers, without the tick marks a slider's own `step` draws.
  private func wholeSteps(_ amount: Binding<Double>) -> Binding<Double> {
    Binding(get: { amount.wrappedValue }, set: { amount.wrappedValue = $0.rounded() })
  }

  /// What the result is drawn from: a change to any of it draws it again.
  private struct Rendering: Hashable {
    var options: Snapback.Options
    var window: EditPipeline.Window?
    var ready: Bool
  }

  /// What the edit's part in view is read from.
  private struct Reading: Hashable {
    var window: EditPipeline.Window?
    var ready: Bool
  }

  private static let maxControlsWidth: CGFloat = 680
  private static let minPicturesHeight: CGFloat = 150

  /// What stands in for the result while there's none; nil when it's only being drawn.
  private var resultNote: String? {
    if rendered != nil { return nil }
    guard let preview else { return "Reading the image and its original…" }
    if case .failure(let failure) = preview { return failure.localizedDescription }
    return nil
  }

  /// The edit and the result, arranged as `compareMode` says.
  @ViewBuilder private var pictures: some View {
    switch compareMode {
    case .sideBySide:
      HStack(alignment: .top, spacing: 12) {
        VStack(spacing: 6) {
          pane(.edit)
          Compare.label("Edit")
        }
        VStack(spacing: 6) {
          pane(.result)
          Compare.label("Result")
        }
      }
    case .slider:
      VStack(spacing: 6) {
        pane(.split)
        HStack {
          Compare.label("Edit")
          Spacer()
          Compare.label("Result")
        }
      }
    }
  }

  private func pane(_ content: KeepUnchangedGeometry.Content) -> some View {
    KeepUnchangedPane(
      model: model, preview: readyPreview, content: content, note: resultNote, showsChanges: showsChanges, brushSize: brushSize)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private static func label(_ title: String) -> some View {
    Text(title).font(.caption).foregroundStyle(.secondary)
  }
}
