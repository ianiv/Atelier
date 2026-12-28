import SwiftUI

/// Match Colors… on the canvas image: Match Colors to Original with how far the colors and the
/// light move chosen, and whether to measure only what the edit left alone, beside a preview of
/// what they make; then queue it. The result is a new image in History after the edited one, as
/// the one-click item's is. With a mask on the canvas when it opened (`mask`), only the masked
/// area changes, matched to the picture around it, and the pictures compare it with the image
/// before the match rather than with the original.
///
/// The preview is the edited image at a reduced size, matched with the statistics of the full
/// images (`ColorMatch.Preview`), so it shows what the job will make. The pictures take all the
/// room the controls leave, and the sheet opens large: a color cast is hard to judge small.
struct ColorMatchSheet: View {
  /// How the original and the match are laid out to compare them.
  enum CompareMode: String, CaseIterable {
    /// Next to each other.
    case sideBySide = "side"
    /// One picture, the original to the left of a divider that's dragged across it.
    case slider

    var title: String {
      switch self {
      case .sideBySide: "Side by Side"
      case .slider: "Slider"
      }
    }
  }

  @Environment(CreateModel.self) private var create
  @Environment(\.dismiss) private var dismiss
  /// The step it was opened for, kept here: the canvas can change while the sheet is open.
  let item: HistoryItem
  /// The canvas mask when it opened (`CreateModel.canvasColorMatchMask`), in the step's pixels:
  /// the match keeps to it. Nil for the whole image.
  var mask: CanvasMask?
  /// Last used, the amounts as fractions from 0 to 1. The one-click menu item doesn't read them.
  @AppStorage("colorMatchTint", store: RunDefaults.store) private var tint = 1.0
  @AppStorage("colorMatchSaturation", store: RunDefaults.store) private var saturation = 1.0
  @AppStorage("colorMatchBrightness", store: RunDefaults.store) private var brightness = 0.0
  @AppStorage("colorMatchContrast", store: RunDefaults.store) private var contrast = 0.0
  /// On here, though off for the one-click item: the sheet is where an edit that added or
  /// removed something gets matched, which is what it's for.
  @AppStorage("colorMatchUnchangedOnly", store: RunDefaults.store) private var unchangedOnly = true
  @AppStorage("colorMatchCompareMode", store: RunDefaults.store) private var compareMode = CompareMode.sideBySide
  /// With a mask: match the masked area to all the rest of the picture rather than to its edge
  /// (`ColorMatch.Options.maskWhole`).
  @AppStorage("colorMatchMaskWhole", store: RunDefaults.store) private var maskWhole = false
  /// The size the sheet opens at until it's been dragged to another, and the smallest it goes.
  static let defaultSize = CGSize(width: 1000, height: 800)
  static let minSize = CGSize(width: 640, height: 560)
  /// What the size it was last dragged to is remembered under (`resizableSheetFrame`).
  static let sizeKey = "colorMatchSheet"
  /// The height the controls take when all of them show, which is as tall as their scroll view
  /// may grow: the pictures get the rest.
  @State private var controlsHeight: CGFloat = 280
  @State private var preview: ColorMatch.Preview?
  /// The original as read, shown while the two images are still being measured: only the
  /// Matched side has to wait for that.
  @State private var original: CGImage?
  /// The preview has been asked for and came back, with or without one.
  @State private var loaded = false
  @State private var matched: CGImage?

  private var options: ColorMatch.Options {
    ColorMatch.Options(
      tint: tint, saturation: saturation, brightness: brightness, contrast: contrast, unchangedOnly: unchangedOnly,
      maskWhole: mask != nil && maskWhole
    ).snapped
  }

  /// What Match queues: `options`, but measuring the whole image when that's what a match from
  /// the unchanged areas would come to anyway (`measurements` fell back, which the preview
  /// already knows). The two make the same image, so they're the same job, and one of each
  /// can't wait side by side. The toggle itself stays as it was set.
  private var queuedOptions: ColorMatch.Options {
    var options = self.options
    if let measurements = preview?.measurements, measurements.unchanged == nil { options.unchangedOnly = false }
    return options
  }

  /// Why Match can't be pressed, if it can't.
  private var problem: String? {
    if !loaded { return "Reading the image and its original…" }
    if preview == nil { return "The image or its original couldn't be read." }
    // Another project was opened under the sheet: the match would be queued for the wrong one.
    if create.history.item(tensorId: item.tensorId) == nil { return "That image isn't in the open project any more." }
    if create.pendingColorMatch(for: item, options: queuedOptions, mask: mask) != nil {
      return "A match with these settings is already waiting or running for this image."
    }
    return nil
  }

  /// The original has another shape, so there are no unchanged areas to find: the toggle can't
  /// do anything.
  private var shapesDiffer: Bool { preview?.measurements.reason == .shape }

  /// What the masked area is matched to, as measured: with a mask that has enough on both sides
  /// of its edge (`ColorMatch.Measurements.masked`), its surroundings or the rest of the picture;
  /// else the original. Until it's measured, as if it has.
  private var reference: Reference {
    guard mask != nil, preview.map({ $0.measurements.masked != nil }) ?? true else { return .original }
    return maskWhole ? .rest : .surroundings
  }

  /// What the sliders' far end and hints call what's matched to.
  private var referenceName: String { reference.name }

  /// What a match is made toward, as the sheet names it.
  enum Reference: Sendable {
    case original, surroundings, rest

    /// In a sentence ("the original").
    var name: String {
      switch self {
      case .original: "original"
      case .surroundings: "surroundings"
      case .rest: "rest of the picture"
      }
    }

    /// At a slider's far end.
    var label: String {
      switch self {
      case .original: "Original"
      case .surroundings: "Surroundings"
      case .rest: "Rest"
      }
    }

    /// What a hint says when there's nothing to match.
    var same: String { "Same as the \(name)." }
  }

  /// What the two pictures are compared from, under the toggle: how much of the picture, or why
  /// all of it.
  private var measuredNote: String {
    guard let measurements = preview?.measurements else { return " " }
    func percent(_ fraction: Double) -> Int { Int((fraction * 100).rounded()) }
    if mask != nil {
      guard measurements.masked != nil else {
        return "Too little lies on one side of the mask's edge, so the masked area is compared with the original."
      }
      return maskWhole
        ? "Only the masked area changes, compared with all of the picture outside it."
        : "Only the masked area changes, compared with the picture just around it."
    }
    switch measurements.reason {
    case .shape:
      return "The original has a different shape, so the whole picture is compared."
    case .tooLittleUnchanged where unchangedOnly:
      // Most of it was edited, or the whole picture shifted: the one line reads for both.
      return "Too little of the picture was left alone, so the whole picture is compared."
    default:
      if unchangedOnly, let counted = measurements.unchanged?.counted {
        return "Compares only the parts the edit left alone (\(percent(counted))% of the picture)."
      }
      return "Compares the whole picture."
    }
  }

  /// How the original differs from the edit, as measured the way the toggle says (so the hints
  /// change with it, as the preview does); nil until the two are measured.
  private var comparison: ColorMatch.Comparison? {
    preview?.measurements.measurement(unchangedOnly: unchangedOnly, maskWhole: options.maskWhole).comparison
  }

  /// What a slider's hint says when there's nothing for it to match.
  static let sameHint = "Same as the original."

  /// "The original is slightly darker.": what a slider's far end holds, in plain words, since
  /// the sliders only go toward the original and never past the edit. With a mask, what's
  /// matched to instead (“The surroundings are…”, “The rest of the picture is…”).
  private static func hint(_ lead: String, _ size: ColorMatch.Comparison.Size, _ word: String, reference: Reference) -> String {
    let verb = reference == .surroundings ? (lead == "is" ? "are" : "have") : lead
    return "The \(reference.name) \(verb) \(size == .slight ? "slightly " : "")\(word)."
  }

  static func tintHint(_ difference: ColorMatch.Comparison.Difference<ColorMatch.Comparison.Cast>?, reference: Reference = .original) -> String {
    guard let difference else { return reference == .original ? sameHint : reference.same }
    let word = switch difference.direction {
    case .warmer: "warmer"
    case .cooler: "cooler"
    case .pinker: "pinker"
    case .greener: "greener"
    }
    return hint("is", difference.size, word, reference: reference)
  }

  static func saturationHint(_ difference: ColorMatch.Comparison.Difference<ColorMatch.Comparison.Spread>?, reference: Reference = .original) -> String {
    guard let difference else { return reference == .original ? sameHint : reference.same }
    return hint("is", difference.size, difference.direction == .more ? "more vivid" : "more muted", reference: reference)
  }

  static func brightnessHint(_ difference: ColorMatch.Comparison.Difference<ColorMatch.Comparison.Light>?, reference: Reference = .original) -> String {
    guard let difference else { return reference == .original ? sameHint : reference.same }
    return hint("is", difference.size, difference.direction == .darker ? "darker" : "brighter", reference: reference)
  }

  static func contrastHint(_ difference: ColorMatch.Comparison.Difference<ColorMatch.Comparison.Spread>?, reference: Reference = .original) -> String {
    guard let difference else { return reference == .original ? sameHint : reference.same }
    return hint("has", difference.size, difference.direction == .more ? "more contrast" : "less contrast", reference: reference)
  }

  var body: some View {
    let options = self.options
    let problem = self.problem
    let comparison = self.comparison
    let reference = self.reference
    VStack(alignment: .leading, spacing: 14) {
      Text("Match Colors").font(.headline)
      Picker("Comparison", selection: $compareMode) {
        ForEach(CompareMode.allCases, id: \.self) { Text($0.title).tag($0) }
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      .fixedSize()
      .frame(maxWidth: .infinity)
      pictures
        .frame(maxWidth: .infinity, minHeight: Self.minPicturesHeight, maxHeight: .infinity)
      // No taller than what's in it, and ahead of the pictures for room, so they shrink (to
      // `minPicturesHeight`) before it does; then it scrolls (a short iPad window), with the
      // pictures and the buttons staying put.
      ScrollView {
        VStack(alignment: .leading, spacing: 12) {
          // One heading over all four: with each slider's ends named, the heading and a row's
          // name read together ("Match the original's Brightness").
          Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 2) {
            heading(reference == .surroundings ? "Match the surroundings'" : "Match the \(referenceName)'s")
            slider(
              "Tint", $tint, shown: options.tint,
              same: comparison.map { $0.tint == nil }, hint: comparison.map { Self.tintHint($0.tint, reference: reference) })
            slider(
              "Saturation", $saturation, shown: options.saturation,
              same: comparison.map { $0.saturation == nil },
              hint: comparison.map { Self.saturationHint($0.saturation, reference: reference) })
            slider(
              "Brightness", $brightness, shown: options.brightness,
              same: comparison.map { $0.brightness == nil },
              hint: comparison.map { Self.brightnessHint($0.brightness, reference: reference) })
            slider(
              "Contrast", $contrast, shown: options.contrast,
              same: comparison.map { $0.contrast == nil },
              hint: comparison.map { Self.contrastHint($0.contrast, reference: reference) })
          }
          // Always here, so nothing moves; only a mask has anything for it to choose.
          Picker("Masked area", selection: $maskWhole) {
            Text("Match to Its Edge").tag(false)
            Text("Match to Rest of Picture").tag(true)
          }
          .pickerStyle(.segmented)
          .fixedSize()
          .disabled(mask == nil)
          VStack(alignment: .leading, spacing: 4) {
            // A mask decides what's compared, so there are no edited areas to leave out.
            Toggle("Ignore edited areas", isOn: $unchangedOnly)
              .disabled(shapesDiffer || mask != nil)
            // Room for it always, so nothing moves when it arrives or changes.
            Text(measuredNote)
              .font(.caption).foregroundStyle(.secondary)
              .lineLimit(1, reservesSpace: true)
          }
          // Room for a line always, so the sheet doesn't move when a problem comes or goes; the
          // sliders' hints say what each does, so there's nothing else to put here.
          Text(problem ?? " ")
            .font(.caption).foregroundStyle(.secondary)
            .lineLimit(1...2)
            .fixedSize(horizontal: false, vertical: true)
        }
        // Capped, and centred under the pictures: sliders as wide as a large sheet are no
        // finer to set, only further to drag. A narrower sheet's fill it.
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
        Button("Match") {
          create.matchColors(item, options: queuedOptions, mask: mask)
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
    .task {
      preview = await create.colorMatchPreview(for: item, mask: mask) { original = $0 }
      loaded = true
    }
    // Again whenever a setting changes (or the preview arrives), away from the main actor; a
    // newer one cancels this one.
    .task(id: Rendering(options: options, ready: preview != nil)) {
      guard let preview, let image = try? await preview.rendering(options), !Task.isCancelled else { return }
      matched = image
    }
  }

  /// The name of the sliders, across the grid.
  private func heading(_ title: String) -> some View {
    Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
      .accessibilityAddTraits(.isHeader)
  }

  /// One amount's rows: its name, its slider and its value, and under the slider what the
  /// original is like beside the edit (`hint`; nil while that's being measured, with its room
  /// kept). The slider's ends are named for the two pictures, so it reads as a blend between
  /// them and not as an adjustment that could go either way. `same` is that there's nothing to
  /// match: the slider would do nothing, so it's disabled, with its amount left as it was.
  @ViewBuilder private func slider(_ title: String, _ amount: Binding<Double>, shown: Double, same: Bool?, hint: String?) -> some View {
    GridRow(alignment: Self.sliderRowAlignment) {
      Text(title).gridColumnAlignment(.trailing)
      Slider(value: percentSteps(amount), in: 0...1) {
        Text(title)
      } minimumValueLabel: {
        Self.label("Edit")
      } maximumValueLabel: {
        Self.label(reference.label)
      }
      .labelsHidden()
      // All the width the row has: with its ends labelled a slider keeps to its own size, and
      // the hint under it would be cut to that.
      .frame(maxWidth: .infinity)
      .disabled(same == true)
      .accessibilityLabel(title)
      .accessibilityHint(hint.map { "From the edit to the \(referenceName). \($0)" } ?? "From the edit to the \(referenceName).")
      percent(shown)
    }
    .padding(.top, 6)
    GridRow {
      // Nothing under the name. Not a clear color: that makes a column of its own share the
      // width, and the sliders come out short.
      Text("").accessibilityHidden(true)
      // Read with the slider, as its hint.
      Text(hint ?? " ")
        .font(.caption).foregroundStyle(.secondary)
        .lineLimit(1, reservesSpace: true)
        .accessibilityHidden(true)
    }
  }

  /// What the matched picture is drawn from: a change to either draws it again.
  private struct Rendering: Hashable {
    var options: ColorMatch.Options
    var ready: Bool
  }

  /// How a grid row with a slider in it lines up: on iPad centered, since a slider there has no
  /// text baseline to share with the row's label and value; on the Mac as the grid does.
  static let sliderRowAlignment: VerticalAlignment? = {
    #if os(macOS)
      nil
    #else
      .center
    #endif
  }()

  /// Room for "100%".
  private static let percentWidth: CGFloat = {
    #if os(macOS)
      44
    #else
      56
    #endif
  }()

  /// The most width the controls (the sliders, the toggle and the notes) take, however wide the
  /// sheet is.
  private static let maxControlsWidth: CGFloat = 680

  /// The least height the pictures (with their labels) keep when the sheet is short.
  private static let minPicturesHeight: CGFloat = 150

  /// The original as shown: at the preview's size once that's made, as read until then. With a
  /// mask, the image before the match instead (once the preview has it): the masked area is
  /// compared within it, not with the original.
  private var shownOriginal: CGImage? {
    mask != nil ? preview?.before : preview?.original ?? original
  }

  /// What the left-hand picture is called.
  private var originalTitle: String { mask != nil ? "Before" : "Original" }

  /// What stands in for the matched picture while there's none; nil when it's only being drawn.
  private var matchedNote: String? {
    if matched != nil { return nil }
    if !loaded { return "Reading the image and its original…" }
    return preview == nil ? "The image or its original couldn't be read." : nil
  }

  /// The two pictures, arranged as `compareMode` says, each arrangement with a row of labels
  /// under it so the pictures are the same height in both.
  @ViewBuilder private var pictures: some View {
    switch compareMode {
    case .sideBySide:
      HStack(alignment: .top, spacing: 12) {
        picture(shownOriginal, note: nil, title: originalTitle)
        picture(matched, note: matchedNote, title: "Matched")
      }
    case .slider:
      SliderComparison(
        matched: matched, original: shownOriginal, matchedNote: matchedNote,
        shape: preview.map { CGSize(width: $0.width, height: $0.height) }, originalTitle: originalTitle)
    }
  }

  /// Static, as `note` is, so the Slider mode's view can use them too.
  private static func label(_ title: String) -> some View {
    Text(title).font(.caption).foregroundStyle(.secondary)
  }

  /// The text in a picture's place while it isn't there.
  private static func note(_ text: String?) -> some View {
    Text(text ?? "").font(.caption).foregroundStyle(.secondary)
      .multilineTextAlignment(.center).padding(8)
  }

  /// One of the two pictures in a box that takes the room it's given, which is there before the
  /// picture is, so nothing moves when it arrives.
  private func picture(_ image: CGImage?, note text: String?, title: String) -> some View {
    VStack(spacing: 6) {
      ZStack {
        RoundedRectangle(cornerRadius: 6).fill(.quaternary)
        if let image {
          Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fit)
            .clipShape(.rect(cornerRadius: 6))
        } else {
          Self.note(text)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .accessibilityElement()
      .accessibilityLabel(title)
      Self.label(title)
    }
  }

  /// `amount` set in whole percents. The slider's own `step` would do it, but draws a tick mark
  /// for each of the hundred.
  private func percentSteps(_ amount: Binding<Double>) -> Binding<Double> {
    Binding(get: { amount.wrappedValue }, set: { amount.wrappedValue = ColorMatch.snapped($0) })
  }

  /// "100%", in a column wide enough for it, so the sliders don't change length.
  private func percent(_ amount: Double) -> some View {
    Text("\(Int((amount * 100).rounded()))%")
      .monospacedDigit()
      .frame(width: Self.percentWidth, alignment: .trailing)
  }
}
