@testable import Atelier
import CoreGraphics
@preconcurrency import DataModels
@preconcurrency import Diffusion
import Foundation
@preconcurrency import ModelZoo
@preconcurrency import NNC
import Testing

/// Keep Unchanged Pixels (`Snapback`) for every image model: when a run edits the canvas and it
/// applies, how the inspector shows it, its per-model default, how steps keep it, and how a job on
/// a server gets it.
@Suite(.tags(.smoke))
struct KeepUnchangedPixelsTests {
  static func model(_ version: ModelVersion, _ modifier: SamplerModifier = .none) -> String {
    let file = "check_only_snapback_\(version.rawValue)_\(UUID().uuidString).ckpt"
    RemoteModelTraits.remember(
      models: [
        file: RemoteModelTraits(version: version.rawValue, modifier: modifier.rawValue, framesPerSecond: 0, audioSampleRate: 0)
      ],
      loras: [:])
    return file
  }

  static func lora(_ modifier: SamplerModifier) -> String {
    let file = "check_only_snapback_lora_\(UUID().uuidString).ckpt"
    RemoteModelTraits.remember(models: [:], loras: [file: modifier.rawValue])
    return file
  }

  /// Image models that read the canvas as a reference, or start from it below Strength 1, edit it;
  /// video models, SeedVR2 and text to image don't.
  @Test func whichRunsEditTheCanvas() {
    let ideogram = Self.model(.ideogram4, .kontext)
    let klein = Self.model(.flux2_4b, .kontext)
    let qwenEdit = Self.model(.qwenImage, .qwenimageEdit2511)
    let qwen21 = Self.model(.qwenImage2_1)
    let sdxl = Self.model(.sdxlBase)
    let qwen = Self.model(.qwenImage)
    let h3Video = Self.model(.minimaxH3, .fl2va)
    let seedVR = Self.model(.seedvr2_3b)
    for file in [ideogram, klein, qwenEdit, qwen21] {
      #expect(Snapback.editsCanvas(model: file, loras: [], strength: 1), "\(file)")
    }
    #expect(!Snapback.editsCanvas(model: sdxl, loras: [], strength: 1))
    #expect(Snapback.editsCanvas(model: sdxl, loras: [], strength: 0.6))
    #expect(Snapback.editsCanvas(model: qwen, loras: [Self.lora(.qwenimageEditPlus)], strength: 1))
    #expect(!Snapback.editsCanvas(model: qwen, loras: [Self.lora(.none)], strength: 1))
    for file in [h3Video, seedVR] {
      #expect(!Snapback.editsCanvas(model: file, loras: [], strength: 0.5), "\(file)")
    }
  }

  /// No canvas sent, a mask or transparent areas, and an upscaler each skip it, in that order.
  @Test func skipReasons() {
    let klein = Self.model(.flux2_4b, .kontext)
    func skip(sends: Bool = true, masks: Bool = false, upscaler: String? = nil, strength: Float = 1, model: String? = nil) -> Snapback.Skip? {
      Snapback.skip(
        model: model ?? klein, loras: [], strength: strength, upscaler: upscaler, sendsCanvas: sends, masksCanvas: masks)
    }
    #expect(skip() == nil)
    #expect(skip(sends: false) == .notEditing)
    #expect(skip(sends: false, masks: true) == .notEditing)
    #expect(skip(masks: true) == .masked)
    #expect(skip(masks: true, upscaler: "realesrgan_x2plus_f16.ckpt") == .masked)
    #expect(skip(upscaler: "realesrgan_x2plus_f16.ckpt") == .upscaled)
    let sdxl = Self.model(.sdxlBase)
    #expect(skip(model: sdxl) == .notEditing)
    #expect(skip(strength: 0.5, model: sdxl) == nil)

    // The canvas is asked about only for runs that edit it.
    var asked = 0
    func masks() -> Bool {
      asked += 1
      return true
    }
    #expect(Snapback.skip(model: klein, loras: [], strength: 1, upscaler: nil, sendsCanvas: false, masksCanvas: masks()) == .notEditing)
    #expect(Snapback.skip(model: sdxl, loras: [], strength: 1, upscaler: nil, sendsCanvas: true, masksCanvas: masks()) == .notEditing)
    #expect(asked == 0)
    #expect(Snapback.skip(model: klein, loras: [], strength: 1, upscaler: nil, sendsCanvas: true, masksCanvas: masks()) == .masked)
    #expect(asked == 1)
  }

  /// A run's result keeps its unchanged pixels when the setting is on and the run edits an opaque
  /// canvas of the output's size with no mask; never otherwise.
  @Test func runsOnlyOnCanvasEdits() async throws {
    for file in [Self.model(.ideogram4, .kontext), Self.model(.flux2_4b, .kontext)] {
      var configuration = try await RemoteBackend.blankConfiguration(for: file)
      configuration.width = 64
      configuration.height = 64
      configuration.strength = 1
      configuration.keepUnchangedPixels = true
      var request = GenerationEngine.Request(model: file, prompt: "p", negativePrompt: "", seed: 1, configuration: configuration)
      let canvas = Ideogram46Tests.image(width: 64, height: 64)
      var output = Tensor<FloatType>(.CPU, .NHWC(1, 64, 64, 3))
      let reference = try #require(Snapback.rgb8(canvas)).rgb
      // The canvas, a little brighter: under the threshold everywhere, so it all comes back.
      for i in 0..<reference.count {
        output[0, i / 192, i / 3 % 64, i % 3] = FloatType(Float(min(Int(reference[i]) + 5, 255)) / 127.5 - 1)
      }
      #expect(Snapback.keepingUnchangedPixels(output, of: request) == nil)
      request.canvas = canvas
      #expect(Snapback.applies(request))
      let kept = try #require(Snapback.keepingUnchangedPixels(output, of: request))
      let back = (0..<reference.count).map {
        UInt8(clamping: Int(((Float(kept[0, $0 / 192, $0 / 3 % 64, $0 % 3]) + 1) * 127.5).rounded()))
      }
      #expect(back == reference)
      request.configuration.keepUnchangedPixels = false
      #expect(Snapback.keepingUnchangedPixels(output, of: request) == nil)
      request.configuration.keepUnchangedPixels = true
      request.mask = Data([0])
      #expect(Snapback.keepingUnchangedPixels(output, of: request) == nil)
      request.mask = nil
      request.configuration.upscaler = "realesrgan_x2plus_f16.ckpt"
      #expect(Snapback.keepingUnchangedPixels(output, of: request) == nil)
      request.configuration.upscaler = nil
      request.canvas = Ideogram46Tests.image(width: 64, height: 64, alpha: 128)
      #expect(Snapback.keepingUnchangedPixels(output, of: request) == nil)
      request.canvas = Ideogram46Tests.image(width: 128, height: 64)
      #expect(Snapback.keepingUnchangedPixels(output, of: request) == nil)
    }
  }

  /// The row shows for image models, not video. Its note comes from the screen
  /// (`CreateModel.keepUnchangedPixelsSkip`), which only the row reads: a run that doesn't edit the
  /// canvas leaves it enabled, so it can be set ahead; a mask or an upscaler disables it.
  @MainActor @Test func inspectorRow() throws {
    let setting = try #require(SettingsRegistry.byID["keepUnchangedPixels"])
    #expect(setting.section == .imageToImage)
    #expect(InspectorLayout.standard.isShown("keepUnchangedPixels"))
    for version in ["FLUX.2", "Stable Diffusion XL Base", "Ideogram 4", "MiniMax H3 Image", "Qwen Image"] {
      #expect(setting.applies(ModelTraits(version: version)), "\(version)")
      #expect(!setting.hasNoEffect(ModelTraits(version: version)), "\(version)")
    }
    for version in ["MiniMax H3", "LTX-2", "Wan v2.1 14B", "SeedVR2 3B"] {
      #expect(!setting.applies(ModelTraits(version: version)), "\(version)")
    }
    #expect(setting.screenNote != nil)
    #expect(SettingsRegistry.all.filter { $0.screenNote != nil }.map(\.id) == ["keepUnchangedPixels"])
    let notEditing = Snapback.rowNote(.notEditing)
    #expect(!notEditing.disables)
    #expect(notEditing.text.contains("edits the canvas") && notEditing.text.contains("Strength below 100%"))
    let masked = Snapback.rowNote(.masked)
    #expect(masked.disables && masked.text.contains("mask"))
    let upscaled = Snapback.rowNote(.upscaled)
    #expect(upscaled.disables && upscaled.text.contains("upscaler"))
  }

  /// On by default for Ideogram 4.6 dev only; the value travels in settings dumps.
  @MainActor @Test func defaults() async throws {
    let ideogram = Self.model(.ideogram4, .kontext)
    let klein = Self.model(.flux2_4b, .kontext)
    #expect(ModelDefaults.keepsUnchangedPixels(ideogram))
    #expect(!ModelDefaults.keepsUnchangedPixels(klein))
    #expect(!ModelDefaults.keepsUnchangedPixels(Self.model(.ideogram4)))
    let blank = try await RemoteBackend.blankConfiguration(for: klein)
    #expect(!blank.keepUnchangedPixels)
    #expect(ModelDefaults.recommended(for: ideogram, configuration: blank).keepUnchangedPixels)
    var on = blank
    on.keepUnchangedPixels = true
    #expect(!ModelDefaults.recommended(for: klein, configuration: on).keepUnchangedPixels)

    let setting = try #require(SettingsRegistry.byID["keepUnchangedPixels"])
    setting.set(&on, .bool(true))
    #expect(JSONValue.fields(of: on)["keepUnchangedPixels"] == .bool(true))
    var restored = blank
    SettingsRegistry.apply(dump: JSONValue.fields(of: on), to: &restored)
    #expect(restored.keepUnchangedPixels)
  }

  /// An image step with an input keeps it, on or off; one without the key ran with the model's
  /// old default (on for Ideogram 4.6 dev, off for the rest). Steps without an input, and video
  /// steps, say nothing about it.
  @Test func steps() {
    let ideogram = Self.model(.ideogram4, .kontext)
    let klein = Self.model(.flux2_4b, .kontext)
    let video = Self.model(.minimaxH3, .fl2va)
    func step(_ model: String, input: Bool) -> ProjectMapping.Step {
      var step = ProjectMapping.Step(
        lineage: 2, logicalTime: 3, model: model, prompt: "p", negativePrompt: "n", seed: 7, tensorId: 100, previewId: 200,
        wallClock: 300, generationTime: 1.5, reason: .generate)
      step.inputTensorId = input ? 50 : nil
      return step
    }
    for file in [ideogram, klein] {
      for value in [true, false] {
        let node = ProjectMapping.node(for: step(file, input: true), settings: ["keepUnchangedPixels": .bool(value)])
        #expect(ProjectMapping.Profile(node.profileData)?.keepUnchangedPixels == value)
        #expect(ProjectMapping.dump(of: node)["keepUnchangedPixels"] == .bool(value))
      }
      let unset = ProjectMapping.node(for: step(file, input: true), settings: [:])
      #expect(ProjectMapping.Profile(unset.profileData)?.keepUnchangedPixels == (file == ideogram))
      let noInput = ProjectMapping.node(for: step(file, input: false), settings: ["keepUnchangedPixels": .bool(true)])
      #expect(ProjectMapping.Profile(noInput.profileData)?.keepUnchangedPixels == nil)
      #expect(ProjectMapping.dump(of: noInput)["keepUnchangedPixels"] == nil)
    }
    let videoNode = ProjectMapping.node(for: step(video, input: true), settings: ["keepUnchangedPixels": .bool(true)])
    #expect(ProjectMapping.Profile(videoNode.profileData)?.keepUnchangedPixels == nil)
    #expect(ProjectMapping.dump(of: videoNode)["keepUnchangedPixels"] == nil)

    // A step saved before every model had it: no key in its profile.
    #expect(ProjectMapping.keepUnchangedPixels(recorded: nil, model: ideogram, hasInput: true) == true)
    #expect(ProjectMapping.keepUnchangedPixels(recorded: nil, model: klein, hasInput: true) == false)
    #expect(ProjectMapping.keepUnchangedPixels(recorded: true, model: klein, hasInput: true) == true)
    #expect(ProjectMapping.keepUnchangedPixels(recorded: nil, model: klein, hasInput: false) == nil)
    #expect(ProjectMapping.keepUnchangedPixels(recorded: nil, model: video, hasInput: true) == nil)
    #expect(ProjectMapping.keepUnchangedPixels(recorded: nil, model: nil, hasInput: true) == nil)
  }

  /// A model switch puts Scheduler and Keep Unchanged Pixels back to the new model's own; loading
  /// the same model again (its folders or Run on changed) keeps them.
  @Test func modelSwitch() async throws {
    let ideogram = Self.model(.ideogram4, .kontext)
    let blank = try await RemoteBackend.blankConfiguration(for: ideogram)
    let recommended = ModelDefaults.recommended(for: ideogram, configuration: blank)
    var current = recommended
    current.keepUnchangedPixels = false
    current.scheduler = .karras
    let switched = ModelDefaults.afterLoad(current, recommended: recommended, modelChanged: true)
    #expect(switched.keepUnchangedPixels && switched.scheduler == .samplerDefault)
    let reloaded = ModelDefaults.afterLoad(current, recommended: recommended, modelChanged: false)
    #expect(!reloaded.keepUnchangedPixels && reloaded.scheduler == .karras)
  }

  /// Records written while the setting ran for Ideogram 4.6 dev only (on for every model) leave it
  /// to the model's default, except for 4.6; off stays off. Records written now keep their value.
  @MainActor @Test func olderRecords() throws {
    let ideogram = Self.model(.ideogram4, .kontext)
    let klein = Self.model(.flux2_4b, .kontext)
    let on: [String: JSONValue] = ["keepUnchangedPixels": .bool(true), "steps": .number(4)]
    #expect(Snapback.legacySettings(on, model: klein) == ["steps": .number(4)])
    #expect(Snapback.legacySettings(on, model: nil) == ["steps": .number(4)])
    #expect(Snapback.legacySettings(on, model: ideogram) == on)
    let off: [String: JSONValue] = ["keepUnchangedPixels": .bool(false)]
    #expect(Snapback.legacySettings(off, model: klein) == off)

    // Sessions.
    let old = Data(#"{"model":"\#(klein)","prompt":"","negativePrompt":"","settings":{"keepUnchangedPixels":true,"steps":4}}"#.utf8)
    #expect(try JSONDecoder().decode(SessionState.self, from: old).migrated().settings == ["steps": .number(4)])
    let oldIdeogram = Data(#"{"model":"\#(ideogram)","prompt":"","negativePrompt":"","settings":{"keepUnchangedPixels":true}}"#.utf8)
    #expect(try JSONDecoder().decode(SessionState.self, from: oldIdeogram).migrated().settings?["keepUnchangedPixels"] == .bool(true))
    let session = SessionState(model: klein, settings: on)
    #expect(try JSONDecoder().decode(SessionState.self, from: JSONEncoder().encode(session)).migrated().settings == on)

    // Remote job records.
    var record = RemoteClientJob(
      jobID: UUID(), serverID: UUID(), project: "p", model: klein, prompt: "p", negativePrompt: "", seed: 1, settings: on)
    #expect(try JSONDecoder().decode(RemoteClientJob.self, from: JSONEncoder().encode(record)).currentSettings == on)
    record.keepUnchangedPixelsForAnyModel = nil
    let olderRecord = try JSONDecoder().decode(RemoteClientJob.self, from: JSONEncoder().encode(record))
    #expect(olderRecord.currentSettings == ["steps": .number(4)])

    // Style thumbnails.
    var thumbnail = ThumbnailSource(prompt: "p", negativePrompt: "", model: klein, seed: 1, settings: on)
    #expect(thumbnail.metadata.pasted.dump == on)
    thumbnail.keepUnchangedPixelsForAnyModel = nil
    let olderThumbnail = try JSONDecoder().decode(ThumbnailSource.self, from: JSONEncoder().encode(thumbnail))
    #expect(olderThumbnail.metadata.pasted.dump == ["steps": .number(4)])

    // Copied settings JSON (Copy Settings as JSON, an image's metadata).
    let copied = try #require(DrawThingsJSON.encode(on, model: klein, seed: 1, marked: true))
    #expect(DrawThingsJSON.decode(copied, readingOlderCopies: true)?.dump["keepUnchangedPixels"] == .bool(true))
    func olderCopy(_ model: String) -> Data {
      Data(#"{"model":"\#(model)","keepUnchangedPixels":true,"emptyPictureSteps":0,"usesSolAttention":false,"selfRefine":false,"steps":4}"#.utf8)
    }
    #expect(DrawThingsJSON.decode(olderCopy(klein), readingOlderCopies: true)?.dump["keepUnchangedPixels"] == nil)
    #expect(DrawThingsJSON.decode(olderCopy(ideogram), readingOlderCopies: true)?.dump["keepUnchangedPixels"] == .bool(true))
    #expect(DrawThingsJSON.decode(olderCopy(klein))?.dump["keepUnchangedPixels"] == .bool(true))
    // Hand-written settings aren't a copy, whatever they lack.
    let handWritten = Data(#"{"model":"\#(klein)","keepUnchangedPixels":true,"steps":4}"#.utf8)
    #expect(DrawThingsJSON.decode(handWritten, readingOlderCopies: true)?.dump["keepUnchangedPixels"] == .bool(true))
  }

  /// Agents' settings are taken as given for any model, and what Atelier gives them carries no
  /// marker; one echoed back is accepted without a note.
  @MainActor @Test func agentSettings() throws {
    for (tool, model) in [("get_settings", "flux_2_klein_4b_q8p.ckpt"), ("get_create_screen", "ideogram_4.6_dev_i8xh.ckpt")] {
      let (dump, ignored, _) = try AgentTools.settingsArgument(["model": model, "keepUnchangedPixels": true, "steps": 4], seeAlso: tool)
      #expect(dump["keepUnchangedPixels"] == .bool(true))
      #expect(ignored.isEmpty)
    }
    let echoed = try AgentTools.settingsArgument(["keepUnchangedPixels": true, Snapback.anyModelKey: true], seeAlso: "get_settings")
    #expect(echoed.dump["keepUnchangedPixels"] == .bool(true))
    #expect(echoed.ignored.isEmpty)
    let unknown = try AgentTools.settingsArgument(["keepUnchangedPixels": false, "nope": 1], seeAlso: "get_settings")
    #expect(unknown.ignored == ["nope"])
    let lone = try AgentTools.settingsArgument(["steps": 4, "width": 768], seeAlso: "get_settings")
    #expect(lone.ignored.isEmpty)
    #expect(lone.loneDimension == "width")
    #expect(lone.dump["width"] == nil)
    #expect(throws: AgentTools.ToolError.self) { try AgentTools.settingsArgument(["height": 512, "model": "m.ckpt"], seeAlso: "get_settings") }
    let both = try AgentTools.settingsArgument(["width": 768, "height": 512], seeAlso: "get_settings")
    #expect(both.loneDimension == nil)

    let output = try #require(DrawThingsJSON.encode(["keepUnchangedPixels": .bool(true)], model: nil, seed: nil))
    let fields = try JSONDecoder().decode([String: JSONValue].self, from: output)
    #expect(fields[Snapback.anyModelKey] == nil)
    #expect(fields["keepUnchangedPixels"] == .bool(true))
  }

  /// A server with the feature says on its result that it kept the pixels; for an older one the
  /// client keeps them itself, except for Ideogram 4.6 dev, which it ran already. The decision
  /// comes from the result's event, so a job resumed after a relaunch gets the same. A job from an
  /// older client, without the field, gets it for 4.6 only.
  @Test func servers() async throws {
    let ideogram = Self.model(.ideogram4, .kontext)
    let klein = Self.model(.flux2_4b, .kontext)
    #expect(RemoteProtocol.features.contains("keep-unchanged-pixels"))
    let newer = RemoteJobEvent(jobID: UUID(), state: .ready, keptUnchangedPixels: true)
    let older = RemoteJobEvent(jobID: UUID(), state: .ready)
    #expect(RemoteBackend.serverKeptUnchangedPixels(newer, model: klein))
    #expect(!RemoteBackend.serverKeptUnchangedPixels(older, model: klein))
    #expect(RemoteBackend.serverKeptUnchangedPixels(older, model: ideogram))
    let decodedOlder = try JSONDecoder().decode(RemoteJobEvent.self, from: JSONEncoder().encode(older))
    #expect(decodedOlder.keptUnchangedPixels == nil)

    var configuration = try await RemoteBackend.blankConfiguration(for: klein)
    configuration.width = 64
    configuration.height = 64
    configuration.strength = 1
    configuration.keepUnchangedPixels = true
    var request = GenerationEngine.Request(model: klein, prompt: "p", negativePrompt: "", seed: 1, configuration: configuration)
    let canvas = Ideogram46Tests.image(width: 64, height: 64)
    request.canvas = canvas
    let reference = try #require(Snapback.rgb8(canvas)).rgb
    var made = Tensor<FloatType>(.CPU, .NHWC(1, 64, 64, 3))
    for i in 0..<reference.count {
      made[0, i / 192, i / 3 % 64, i % 3] = FloatType(Float(min(Int(reference[i]) + 5, 255)) / 127.5 - 1)
    }
    let output = GenerationEngine.Output(frames: [made])
    func restored(_ output: GenerationEngine.Output) -> Bool {
      guard let frame = output.frames.first else { return false }
      return (0..<reference.count).allSatisfy {
        UInt8(clamping: Int(((Float(frame[0, $0 / 192, $0 / 3 % 64, $0 % 3]) + 1) * 127.5).rounded())) == reference[$0]
      }
    }
    #expect(restored(await RemoteBackend.keepingUnchangedPixels(output, of: request, ready: older)))
    #expect(!restored(await RemoteBackend.keepingUnchangedPixels(output, of: request, ready: newer)))
    request.configuration.keepUnchangedPixels = false
    #expect(!restored(await RemoteBackend.keepingUnchangedPixels(output, of: request, ready: older)))

    #expect(RemoteServer.keepsUnchangedPixels(requested: nil, settings: true, model: ideogram))
    #expect(!RemoteServer.keepsUnchangedPixels(requested: nil, settings: true, model: klein))
    #expect(!RemoteServer.keepsUnchangedPixels(requested: nil, settings: false, model: ideogram))
    #expect(RemoteServer.keepsUnchangedPixels(requested: true, settings: false, model: klein))
    #expect(!RemoteServer.keepsUnchangedPixels(requested: false, settings: true, model: ideogram))

    var job = RemoteJobRequest(model: klein, prompt: "p", negativePrompt: "", seed: 1, settings: [:])
    job.keepsUnchangedPixels = true
    #expect(try JSONDecoder().decode(RemoteJobRequest.self, from: JSONEncoder().encode(job)).keepsUnchangedPixels == true)
    job.keepsUnchangedPixels = nil
    var fields = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(job)) as? [String: Any])
    fields["keepsUnchangedPixels"] = nil
    let olderJob = try JSONSerialization.data(withJSONObject: fields)
    #expect(try JSONDecoder().decode(RemoteJobRequest.self, from: olderJob).keepsUnchangedPixels == nil)
  }
}
