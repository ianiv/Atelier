@preconcurrency import _MediaGenerationKit
@preconcurrency import ModelZoo
import SwiftUI

/// Which model the Merge LoRAs sheet opens on.
struct ModelMergeRequest: Identifiable {
  let base: String
  var id: String { base }
}

/// Merge LoRAs into a Model: a base model, LoRAs at their weights, and where the new model goes.
/// What each LoRA does to the base, and the merged file's size, are read again whenever the base or
/// the LoRAs change (`ModelLibrary.preflightMerge`). The merge keeps running when the sheet closes;
/// the base model's details show its progress.
struct ModelMergeSheet: View {
  @Environment(ModelLibrary.self) private var library
  @Environment(\.dismiss) private var dismiss
  @State private var base: String
  @State private var loras: [ModelLibrary.MergeLoRA] = []
  @State private var name = ""
  /// The name was typed, so it no longer follows the base and LoRAs.
  @State private var nameEdited = false
  @State private var folder: URL?
  @State private var preflight: ModelMerge.Preflight?
  @State private var preflightError: String?
  @State private var picking = false
  @State private var replacing: Int?
  /// The output of the merge this sheet started, to close on when it's listed.
  @State private var started: String?

  init(base: String) {
    _base = State(initialValue: base)
  }

  private var model: MediaGenerationResolvedModel? { library.catalog.first { $0.file == base } }
  private var running: ModelLibrary.MergeRun? { library.merging }
  private var isRunningHere: Bool { running != nil && running?.output == started }

  /// Downloaded models a LoRA can be merged into.
  private var bases: [MediaGenerationResolvedModel] {
    library.catalog.filter { $0.isDownloaded && !library.mergeableLoRAs(for: $0).isEmpty }
      .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }

  private var compatible: Set<String> { ModelLibrary.loraFamilies(forModel: model?.version, file: model?.file) }

  /// What the preflight depends on: the base and each LoRA's file, not its weight.
  private var preflightKey: [String] { [base] + loras.map(\.file) }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      VStack(alignment: .leading, spacing: 6) {
        Text("Merge LoRAs into a Model").font(.headline)
        Text("Writes a new model with the LoRAs merged into its weights, so it runs without them. The model and the LoRAs stay as they are.")
          .font(.callout).foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      .sheetPadding()
      Form {
        modelSection
        loRASection
        outputSection
      }
      .formStyle(.grouped)
      .disabled(isRunningHere)
      footer.sheetFooterPadding()
    }
    .sheetFrame(width: 560, height: 640)
    .onAppear {
      library.mergeSheetIsOpen = true
      library.mergeError = nil
      if folder == nil { folder = library.addFolder }
      updateName()
    }
    .onDisappear { library.mergeSheetIsOpen = false }
    .task(id: preflightKey) { await readPreflight() }
    .task { await library.readMergeBasePrecisions(bases) }
    .onChange(of: library.merging) { old, new in
      guard let started, old?.output == started, new == nil else { return }
      if library.mergeError == nil, library.lastMergedFile == started {
        library.modelScreen.selection = [started]
        dismiss()
      }
    }
  }

  // MARK: - Sections

  private var modelSection: some View {
    Section("Model") {
      // Quantized models stay listed, turned off: the reason shows when one is the model.
      Picker("Model", selection: $base) {
        ForEach(bases, id: \.file) { base in
          Text(base.name).tag(base.file)
            .disabled(library.mergeBasePrecisions[base.file]?.isQuantized == true && base.file != self.base)
        }
      }
      .onChange(of: base) {
        let mergeable = model.map { Set(library.mergeableLoRAs(for: $0).map(\.file)) } ?? []
        loras = loras.filter { mergeable.contains($0.file) }
        updateName()
      }
      if let model {
        LabeledContent("Family", value: model.version ?? "Unknown")
      }
      if let preflight, preflight.isFullPrecision {
        LabeledContent("Stored as", value: preflight.precision.title)
        Text(precisionNote(preflight))
          .font(.caption).foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  private var loRASection: some View {
    Section("LoRAs") {
      if loras.isEmpty {
        Text("Add the LoRAs to merge.").foregroundStyle(.secondary)
      }
      ForEach(Array(loras.enumerated()), id: \.offset) { index, lora in
        loRARow(index, lora)
      }
      Button("Add LoRA…", systemImage: "plus") { picking = true }
        .disabled(offered(excluding: nil).isEmpty)
        .popover(isPresented: $picking, arrowEdge: .trailing) {
          LoRAPicker(catalog: offered(excluding: nil), compatible: compatible, modelFamily: model?.version) { lora in
            loras.append(ModelLibrary.MergeLoRA(file: lora.file, weight: lora.defaultWeight))
            picking = false
            updateName()
          }
        }
      Text("Only the model's own weights are merged: a LoRA's text-encoder parts are left out.")
        .font(.caption).foregroundStyle(.secondary)
    }
  }

  private func loRARow(_ index: Int, _ item: ModelLibrary.MergeLoRA) -> some View {
    let lora = library.loras.first { $0.file == item.file }
    let report = preflight?.reports.indices.contains(index) == true && preflightKey == currentPreflightKey
      ? preflight?.reports[index] : nil
    let range = weightRange(lora, item.weight)
    return VStack(alignment: .leading, spacing: 4) {
      HStack {
        Button {
          replacing = index
        } label: {
          HStack(spacing: 4) {
            Text(lora?.name ?? item.file).lineLimit(1).truncationMode(.middle)
            Image(systemName: "chevron.up.chevron.down").font(.caption2).foregroundStyle(.secondary)
              .accessibilityHidden(true)
          }
          .contentShape(.rect)
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.primary)
        .help("Change LoRA (\(item.file))")
        .popover(
          isPresented: Binding(get: { replacing == index }, set: { if !$0, replacing == index { replacing = nil } }),
          arrowEdge: .trailing
        ) {
          LoRAPicker(
            catalog: offered(excluding: index), compatible: compatible, modelFamily: model?.version, current: item.file,
            allUsed: offered(excluding: index).isEmpty
          ) { picked in
            if loras.indices.contains(index) {
              loras[index] = ModelLibrary.MergeLoRA(file: picked.file, weight: picked.defaultWeight)
            }
            replacing = nil
            updateName()
          }
        }
        Text(report?.kind.title ?? "").font(.caption).foregroundStyle(.secondary)
        Spacer()
        Button {
          loras.remove(at: index)
          updateName()
        } label: {
          Image(systemName: "minus.circle")
        }
        .buttonStyle(.borderless)
        .help("Remove this LoRA")
        .accessibilityLabel("Remove this LoRA")
      }
      HStack(spacing: 6) {
        Slider(value: weight(index, rounded: true), in: range)
        TextField("", value: weight(index, rounded: false), format: .number.precision(.fractionLength(0...2)))
          .labelsHidden()
          .multilineTextAlignment(.trailing)
          .frame(width: 52)
      }
      Text(report?.caption ?? " ")
        .font(.caption)
        .foregroundStyle(report?.fits == false ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
    }
  }

  private var outputSection: some View {
    Section("New Model") {
      TextField("Name", text: Binding(get: { name }, set: { name = $0; nameEdited = true }))
      if preflight != nil, let model {
        LabeledContent("File", value: library.mergeFileName(base: model.file, loras: loras.map(\.file)))
      }
      Picker("Folder", selection: $folder) {
        ForEach(library.directories, id: \.self) { Text(library.folderName($0)).tag(URL?.some($0)) }
      }
      .disabled(library.directories.count < 2)
      if let sizeNote { Text(sizeNote).font(.caption).foregroundStyle(.secondary) }
    }
  }

  private var footer: some View {
    VStack(alignment: .leading, spacing: 8) {
      if let running, isRunningHere {
        HStack(spacing: 8) {
          VStack(alignment: .leading) {
            ProgressView(value: running.progress?.fraction ?? 0)
            Text(running.stageText).font(.caption).foregroundStyle(.secondary)
          }
          Button("Cancel Merge") { library.cancelMerge() }
        }
        Text("You can close this; the merge keeps running.").font(.caption).foregroundStyle(.secondary)
      } else if let error = library.mergeError ?? preflightError {
        Label(error, systemImage: "exclamationmark.triangle")
          .font(.callout)
          .fixedSize(horizontal: false, vertical: true)
      } else if let reason = mergeDisabledReason {
        Text(reason).font(.callout).foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      HStack {
        Spacer()
        Button(isRunningHere ? "Close" : "Cancel", role: isRunningHere ? nil : .cancel) { dismiss() }
          .keyboardShortcut(.cancelAction)
        Button("Merge") { startMerge() }
          .keyboardShortcut(.defaultAction)
          .disabled(mergeDisabledReason != nil || isRunningHere)
      }
    }
  }

  // MARK: - State

  /// The preflight read for the LoRAs as they are now.
  @State private var currentPreflightKey: [String] = []

  private func readPreflight() async {
    let key = preflightKey
    guard let model, !loras.isEmpty else {
      preflight = nil
      preflightError = nil
      currentPreflightKey = key
      return
    }
    let result = await library.preflightMerge(model, loras: loras)
    guard key == preflightKey else { return }
    currentPreflightKey = key
    switch result {
    case .success(let value):
      preflight = value
      preflightError = nil
    case .failure(let error):
      preflight = nil
      preflightError = error.localizedDescription
    }
  }

  private var mergeDisabledReason: String? {
    guard let model else { return "Choose a model." }
    if let reason = library.mergeUnavailableReason(model) { return reason }
    if loras.isEmpty { return "Add a LoRA to merge." }
    guard let preflight, currentPreflightKey == preflightKey else { return "Reading the LoRAs…" }
    if preflight.isTrailerStore { return "This model's file is stored in a format that can't be merged into." }
    if !preflight.isFullPrecision { return ModelMerge.quantizedReason(preflight.precision.title) }
    if let index = preflight.reports.firstIndex(where: { !$0.fits }) {
      let name = library.loras.first { $0.file == loras[index].file }?.name ?? loras[index].file
      return "\(name) doesn't fit this model. Remove it to merge the rest."
    }
    if !preflight.touchesAnything {
      return loras.allSatisfy { $0.weight == 0 } ? "Every LoRA is at weight 0." : "None of the LoRAs change this model's weights."
    }
    if name.trimmingCharacters(in: .whitespaces).isEmpty { return "Name the new model." }
    if let folder, let free = ModelLibrary.freeBytes(in: folder),
       free < preflight.neededBytes(cloning: library.mergeCanClone(model, into: folder))
    {
      return "There isn't enough free space in \(library.folderName(folder))."
    }
    return nil
  }

  private func startMerge() {
    guard let model, let preflight, let folder else { return }
    library.startMerge(model, loras: loras, name: name, folder: folder, preflight: preflight)
    started = library.merging?.output
  }

  /// Downloaded LoRAs for the model not already in the list, but the one at `index`.
  private func offered(excluding index: Int?) -> [ModelLibrary.LoRA] {
    let used = Set(loras.enumerated().filter { $0.offset != index }.map(\.element.file))
    return model.map { library.mergeableLoRAs(for: $0) }?.filter { !used.contains($0.file) } ?? []
  }

  /// The weight of the LoRA at `index`; a row being removed may still set it.
  private func weight(_ index: Int, rounded: Bool) -> Binding<Double> {
    Binding(
      get: { loras.indices.contains(index) ? loras[index].weight : 0 },
      set: { value in
        guard loras.indices.contains(index) else { return }
        loras[index].weight = rounded ? (value * 100).rounded() / 100 : value
      })
  }

  private func weightRange(_ lora: ModelLibrary.LoRA?, _ weight: Double) -> ClosedRange<Double> {
    let range = lora?.weightRange ?? ModelLibrary.Weight.defaultRange
    guard weight.isFinite else { return range }
    return min(range.lowerBound, weight)...max(range.upperBound, weight)
  }

  private func updateName() {
    guard !nameEdited, let model else { return }
    name = ModelMerge.defaultName(
      base: model.name, loras: loras.map { lora in library.loras.first { $0.file == lora.file }?.name ?? lora.file },
      family: ModelZoo.specificationForModel(model.file).map { ModelZoo.humanReadableNameForVersion($0.version) })
  }

  private func precisionNote(_ preflight: ModelMerge.Preflight) -> String {
    let note = "The merged model is the same kind of file, about \(ModelsView.bytes(preflight.outputBytes))."
    let version = model.flatMap { ModelZoo.specificationForModel($0.file)?.version }
    guard let format = ModelLibrary.offeredEightBitFormats(version, merged: true).last else { return note }
    return note + " Make an \(format.title) copy of it afterwards in Models for a smaller one."
  }

  private var sizeNote: String? {
    guard let preflight, let folder else { return nil }
    var note = "About \(ModelsView.bytes(preflight.outputBytes))"
    if let free = ModelLibrary.freeBytes(in: folder) { note += "; \(ModelsView.bytes(free)) free" }
    if let model, !preflight.sharesLittle, library.mergeCanClone(model, into: folder) {
      note += ". The unchanged weights are shared with the model's file on this drive, so it takes about \(ModelsView.bytes(preflight.neededBytes(cloning: true) - (1 << 30)))."
    } else {
      note += "."
    }
    return note
  }
}
