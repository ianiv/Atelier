import SwiftUI

@main
struct AtelierApp: App {
  #if os(macOS)
    @NSApplicationDelegateAdaptor(MacAppDelegate.self) private var appDelegate
  #endif
  @FocusedValue(\.windowUndoManager) private var undoManager
  @FocusedValue(\.windowFileDialogs) private var windowFileDialogs
  @FocusedValue(\.showHistoryImageFullSize) private var showHistoryImageFullSize
  @State private var history: HistoryStore
  @State private var create: CreateModel
  @State private var navigation: Navigation
  @State private var layouts: LayoutStore
  @State private var presets: PresetStore
  @State private var styles: StyleStore
  @State private var library: ModelLibrary
  @State private var remoteServer: RemoteServer
  #if os(macOS)
    @State private var agents: AgentServer
    /// The skills agents get; in a scripted run, a temporary folder of the user's own.
    @State private var skills: SkillStore
    @State private var updater = Updater()
    @State private var sleepKeeper: SleepKeeper
  #endif
  #if os(macOS)
    @State private var fileDialogs = FileDialogs()
  #endif
  /// The Edit screen's state; it lives as long as the app so the image and look survive
  /// switching screens.
  @State private var edit: EditModel
  /// Create's panels as the active window shows them, which on iPad needn't be the saved choice;
  /// nil on the Mac, where it always is, and on the other screens.
  @FocusedValue(\.createInspectorShown) private var windowInspectorShown
  @FocusedValue(\.createMoodboardShown) private var windowMoodboardShown
  @AppStorage("inspectorShown", store: RunDefaults.store) private var inspectorShown = true
  @AppStorage("moodboardShown", store: RunDefaults.store) private var moodboardShown = true

  init() {
    #if os(iOS)
      // Made up front so Files shows them, ready for models copied in.
      for folder in [URL(fileURLWithPath: AppSettings.modelsDirectory), AppSettings.historyDirectory] {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      }
      // Models folders picked outside the app stay readable while Atelier runs.
      FolderBookmarks.keepOpen([AppSettings.modelsDirectory] + AppSettings.additionalModelsDirectories)
    #endif
    #if os(macOS)
      if Automation.failsFirstCatalogFetch { URLProtocol.registerClass(FailingCatalogProtocol.self) }
    #endif
    let history = HistoryStore()
    _history = State(initialValue: history)
    let create = CreateModel(history: history)
    _create = State(initialValue: create)
    // After `CreateModel`'s own quit handlers (observers run in the order they were added), so the
    // entries it records at quit go into the checkpoint too.
    AppLifecycle.onWillTerminate { history.checkpointBeforeQuit() }
    #if os(iOS)
      AppLifecycle.onEnterBackground { history.checkpointInBackground() }
    #endif
    let navigation = Navigation()
    _navigation = State(initialValue: navigation)
    let edit = EditModel()
    edit.create = create
    _edit = State(initialValue: edit)
    let layouts = LayoutStore()
    _layouts = State(initialValue: layouts)
    let presets = PresetStore()
    create.presets = presets
    let styles = StyleStore(persists: !Automation.isRequested)
    create.styles = styles
    _styles = State(initialValue: styles)
    _presets = State(initialValue: presets)
    let library = ModelLibrary(create: create)
    _library = State(initialValue: library)
    // A finished link download opens the import sheet of its kind, on that screen.
    library.onLinkDownloadReady = { kind in navigation.section = kind == .model ? .models : .loras }
    let remoteServer = RemoteServer(create: create, library: library)
    _remoteServer = State(initialValue: remoteServer)
    if SessionState.isEnabled {
      let current = history.project.name
      Task {
        await TemporaryFiles.cleanAtLaunch()
        await HistoryStore.pruneClipCache(keepingProject: current)
      }
      AppLifecycle.onWillTerminate { TemporaryFiles.cleanAtQuit() }
    }
    #if os(macOS)
      let skills = SkillStore.makeForApp()
      _skills = State(initialValue: skills)
      _agents = State(initialValue: AgentServer(create: create, presets: presets, grainProfiles: edit.profiles, skills: skills))
      AppLifecycle.workUnderway = { create.workUnderway }
      // App-owned so the hold outlives every window.
      _sleepKeeper = State(initialValue: SleepKeeper(anyRunning: { create.anyJobRunning }))
      AppLifecycle.unsavedEdits = { skills.unsavedEditsSentence }
      // The Skills screen checks for changes on disk whenever Atelier comes back to the front.
      AppLifecycle.onBecomeActive { skills.activations += 1 }
      Automation.skills = skills
      Automation.remoteServer = remoteServer
      Automation.editModel = edit
      // Started here rather than from a view's .task: SwiftUI doesn't put windows up while the
      // screen is locked, and scripted checks still need to run then.
      Task { @MainActor in
        Automation.runIfRequested(
          create, navigation: navigation, layouts: layouts, presets: presets, library: library)
      }
    #endif
  }

  var body: some Scene {
    // A fixed id keeps the window's saved frame under a stable name; without one SwiftUI names it
    // after the view's modifier types, so the frame is forgotten whenever a modifier changes.
    WindowGroup("Atelier", id: "main") {
      LayoutCheckFrame {
        ContentView()
          .remotePairingLinks()
          .environment(create)
          .environment(create.timelines)
          .environment(history)
          .environment(navigation)
          .environment(layouts)
          .environment(presets)
          .environment(styles)
          .environment(library)
          .environment(remoteServer)
          .environment(edit)
        #if os(macOS)
          .environment(fileDialogs)
          // The Skills screen's list and its server bar.
          .environment(skills)
          .environment(agents)
        #endif
      }
      #if os(macOS)
        .frame(minWidth: 960, minHeight: 640)
      #endif
    }
    .commands {
      HelpCommands()
      CommandGroup(after: .sidebar) {
        let inspector = windowInspectorShown ?? $inspectorShown
        let moodboard = windowMoodboardShown ?? $moodboardShown
        Button(inspector.wrappedValue ? "Hide Inspector" : "Show Inspector") { inspector.wrappedValue.toggle() }
          .keyboardShortcut("i", modifiers: [.command, .option])
        // Not ⌥⌘M, which the Window menu's Minimize All takes.
        Button(moodboard.wrappedValue ? "Hide Moodboard" : "Show Moodboard") { moodboard.wrappedValue.toggle() }
          .keyboardShortcut("b", modifiers: [.command, .option])
        Divider()
        if navigation.section == .videoEditor {
          TimelineZoomMenuItems(store: create.timelines, history: history)
        } else if navigation.section == .edit {
          ZoomMenuItems(canvas: edit.canvas)
            .disabled(!edit.hasSource || edit.compareMode == .slider)
        } else {
          // The full-size viewer and Keep Unchanged Pixels… take the same shortcuts for their own zoom.
          ZoomMenuItems(canvas: create.canvas)
            .disabled(navigation.section != .create || create.viewingCanvasImage || create.keepUnchangedSheetItem != nil)
        }
      }
      CommandMenu("Image") {
        Button("Focus Prompt") {
          navigation.section = .create
          create.focusPromptRequest += 1
        }
        .keyboardShortcut("l", modifiers: .command)
        Button("Roll Seed") { create.rollSeed() }
          .keyboardShortcut("r", modifiers: .command)
        Divider()
        Button("Previous Prompt") {
          navigation.section = .create
          create.previousPrompt()
        }
        .keyboardShortcut(.upArrow, modifiers: .command)
        .disabled(create.recentPrompts.isEmpty)
        Button("Next Prompt") {
          navigation.section = .create
          create.nextPrompt()
        }
        .keyboardShortcut(.downArrow, modifiers: .command)
        .disabled(create.recentPrompts.isEmpty)
        Button("Clear Prompt History…") { create.confirmClearRecentPrompts = true }
          .disabled(create.recentPrompts.isEmpty)
        Divider()
        Button("Open Image…") {
          navigation.section = .create
          if let windowFileDialogs { windowFileDialogs.openImages(into: .canvas, for: create) } else { create.imageImport = .canvas }
        }
        .keyboardShortcut("o", modifiers: .command)
        Button("Open from Photos…") {
          navigation.section = .create
          if let windowFileDialogs { windowFileDialogs.openPhotos(into: .canvas, for: create) } else { create.photosImport = .canvas }
        }
        .keyboardShortcut("o", modifiers: [.command, .shift])
        Button("Open Video…") {
          navigation.section = .create
          if let windowFileDialogs { windowFileDialogs.openVideo(for: create) } else { create.videoOpen = true }
        }
        .keyboardShortcut("o", modifiers: [.command, .option])
        Button("Open Video from Photos…") {
          navigation.section = .create
          if let windowFileDialogs { windowFileDialogs.openVideoFromPhotos(for: create) } else { create.videoPhotosOpen = true }
        }
        .keyboardShortcut("o", modifiers: [.command, .option, .shift])
        Button("Paste Image") {
          navigation.section = .create
          create.pasteImage()
        }
        .keyboardShortcut("v", modifiers: [.command, .shift])
        Button("New Sketch") {
          navigation.section = .create
          create.newSketch()
        }
        .keyboardShortcut("n", modifiers: [.command, .shift])
        Button(create.canvasClip == nil ? "Load Settings from Image" : "Load Settings from Video") {
          navigation.section = .create
          create.loadCanvasSettings(undoManager: undoManager)
        }
        .keyboardShortcut("l", modifiers: [.command, .option])
        .disabled(!create.canLoadCanvasSettings)
        Button("Show Image Full Size") {
          if navigation.section == .history { showHistoryImageFullSize?() } else { create.viewingCanvasImage = true }
        }
        .keyboardShortcut("y", modifiers: .command)
        .disabled(
          navigation.section == .history
            ? showHistoryImageFullSize == nil
            : navigation.section != .create || create.image == nil || create.canvasClip != nil)
        Button("Clear Canvas") { create.clearCanvas() }
          .keyboardShortcut(.delete, modifiers: [.command, .shift])
          .disabled(navigation.section != .create)
        Divider()
        MaskCopyItems(model: create, undoManager: undoManager, enabled: navigation.section == .create)
        Button("Fill Mask with Color") { create.fillMask(undoManager: undoManager) }
          .disabled(navigation.section != .create || !create.canFillMask)
        Button("Mask Colored Areas") { create.maskColoredAreas(undoManager: undoManager) }
          .disabled(navigation.section != .create || !create.canMaskColoredAreas)
        Divider()
        Picker("Mode", selection: Binding(get: { create.effectiveCanvasMode }, set: { create.canvasMode = $0 })) {
          Text("Generate").tag(CreateModel.CanvasMode.generate)
          Text("Edit").tag(CreateModel.CanvasMode.edit)
        }
        .pickerStyle(.inline)
        .disabled(!create.canEdit)
      }
      #if os(macOS)
        UpdateCommands(updater: updater)
      #endif
    }
    #if os(macOS)
    Settings {
      SettingsTabs(agents: agents)
        .environment(create)
        .environment(remoteServer)
        // For Import from Draw Things.
        .environment(presets)
        .environment(history)
        .environment(library)
        .environment(navigation)
    }
    #endif
  }
}

/// Settings' tabs: the Settings window on the Mac, a sheet on iPad (without Agents, which is Mac
/// only).
struct SettingsTabs: View {
  #if os(macOS)
    let agents: AgentServer
  #endif

  /// Which tab is up: `Navigation.settingsTab`, so a screen can open Settings on one.
  @Environment(Navigation.self) private var navigation

  var body: some View {
    @Bindable var navigation = navigation
    TabView(selection: $navigation.settingsTab) {
      Tab("Models", systemImage: "shippingbox", value: "Models") {
        ModelsSettingsView()
      }
      Tab("Images", systemImage: "photo.on.rectangle", value: "Images") {
        ImagesSettingsView()
      }
      Tab("Performance", systemImage: "gauge.with.dots.needle.67percent", value: "Performance") {
        PerformanceSettingsView()
      }
      Tab("Compute", systemImage: "cpu", value: "Compute") {
        RemoteSettingsView()
      }
      #if os(macOS)
        Tab("Agents", systemImage: "sparkles", value: "Agents") {
          AgentSettingsView()
            .environment(agents)
        }
      #endif
      Tab("About", systemImage: "info.circle", value: "About") {
        AboutSettingsView()
      }
    }
  }
}

/// Settings ▸ About: the version, Atelier's license and the open-source work it builds on (as in
/// NOTICE).
struct AboutSettingsView: View {
  private struct Credit: Identifiable {
    let name: String
    let detail: String
    let url: String
    var id: String { name }
  }

  private static var credits: [Credit] {
    var credits = [
      Credit(
        name: "draw-things-community", detail: "The generation engine. Draw Things, GPL-3.0.",
        url: "https://github.com/drawthingsai/draw-things-community"),
      Credit(
        name: "vpipe", detail: "FlashVSR+ upscaling follows its Metal port. T-Go LLC, Apache-2.0.",
        url: "https://github.com/tgo-app-dev/vpipe"),
      Credit(
        name: "FlashVSR and FlashVSR+", detail: "The Quality upscaler and its weights. OpenImagingLab, Apache-2.0.",
        url: "https://github.com/OpenImagingLab/FlashVSR"),
      Credit(
        name: "ReCaVSR", detail: "The ReCaVSR upscaler, its FlashDecoder and its weights. Xijun Wang et al. (USTC), Apache-2.0.",
        url: "https://github.com/kopperx/ReCaVSR"),
      Credit(
        name: "Kandinsky ImageSR 2.0", detail: "The Kandinsky ImageSR image upscaler and its weights. Kandinsky Lab, MIT.",
        url: "https://github.com/kandinskylab/kandinsky-image-sr"),
      Credit(
        name: "Kandinsky 6.0 VSR 2.0",
        detail: "The Kandinsky video upscaler, its KVAE video autoencoder, latent upscalers and weights. Kandinsky Lab, MIT.",
        url: "https://github.com/kandinskylab/kandinsky-video-sr"),
      Credit(
        name: "FLUX.1 autoencoder", detail: "Kandinsky ImageSR's image encoder and decoder. Black Forest Labs, Apache-2.0.",
        url: "https://huggingface.co/black-forest-labs/FLUX.1-schnell"),
      Credit(
        name: "Self-Refining Video Sampling", detail: "Self-Refine's predict-and-perturb sampling. arXiv 2601.18577, CC BY 4.0.",
        url: "https://arxiv.org/abs/2601.18577"),
      Credit(
        name: "ComfyUI-KJNodes", detail: "Self-Refine's sub-step loop follows its sample_selfrefinevideo; H3 Image's Empty Picture its \"text with empty image\". Kijai, GPL-3.0.",
        url: "https://github.com/kijai/ComfyUI-KJNodes"),
      Credit(
        name: "SAM 2.1 (Core ML)", detail: "Select's clicks and boxes. Apple's conversion of Meta's model, Apache-2.0.",
        url: "https://huggingface.co/apple/coreml-sam2.1-small"),
    ]
    #if canImport(TailscaleKit)
      credits.append(
        Credit(
          name: "Tailscale", detail: "Atelier's own connection to your tailnet, through libtailscale. Tailscale Inc & contributors, BSD-3-Clause.",
          url: "https://github.com/tailscale/libtailscale"))
    #endif
    #if os(macOS)
      credits.append(
        Credit(name: "Sparkle", detail: "Updates. MIT.", url: "https://github.com/sparkle-project/Sparkle"))
      credits.append(
        Credit(
          name: "swift-certificates and swift-asn1", detail: "Test certificates for the MCP server's HTTPS checks. Apple, Apache-2.0.",
          url: "https://github.com/apple/swift-certificates"))
    #endif
    return credits
  }

  private var version: String {
    let info = Bundle.main.infoDictionary
    let short = info?["CFBundleShortVersionString"] as? String ?? "?"
    let build = info?["CFBundleVersion"] as? String ?? "?"
    return "\(short) (\(build))"
  }

  var body: some View {
    Form {
      Section {
        LabeledContent("Version", value: version)
        LabeledContent("License") {
          Link("GNU GPL v3.0", destination: URL(string: "https://www.gnu.org/licenses/gpl-3.0.html")!)
        }
        Link("Source and documentation", destination: URL(string: "https://github.com/ianiv/Atelier")!)
      } header: {
        Text("Atelier")
      }
      Section {
        ForEach(Self.credits) { credit in
          VStack(alignment: .leading, spacing: 2) {
            Link(credit.name, destination: URL(string: credit.url)!)
            Text(credit.detail).foregroundStyle(.secondary)
          }
        }
      } header: {
        Text("Acknowledgements")
      } footer: {
        Text("Their licenses and notices are in the NOTICE file with Atelier's source. Models you use keep their own licenses.")
          .foregroundStyle(.secondary)
      }
    }
    .settingsForm()
  }
}
