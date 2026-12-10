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

  /// The row shows for image models, not video; it's disabled, saying why, unless the run would
  /// keep the pixels.
  @MainActor @Test func inspectorRow() throws {
    let setting = try #require(SettingsRegistry.byID["keepUnchangedPixels"])
    #expect(setting.section == .imageToImage)
    #expect(InspectorLayout.standard.isShown("keepUnchangedPixels"))
    for version in ["FLUX.2", "Stable Diffusion XL Base", "Ideogram 4", "MiniMax H3 Image", "Qwen Image"] {
      #expect(setting.applies(ModelTraits(version: version)), "\(version)")
    }
    for version in ["MiniMax H3", "LTX-2", "Wan v2.1 14B", "SeedVR2 3B"] {
      #expect(!setting.applies(ModelTraits(version: version)), "\(version)")
    }
    var traits = ModelTraits(version: "FLUX.2")
    #expect(setting.hasNoEffect(traits))
    #expect(setting.noEffectNote(traits, modelName: "Klein").contains("editing the canvas"))
    traits.keepUnchangedPixelsSkip = .masked
    #expect(setting.hasNoEffect(traits))
    #expect(setting.noEffectNote(traits, modelName: "Klein").contains("mask"))
    traits.keepUnchangedPixelsSkip = .upscaled
    #expect(setting.noEffectNote(traits, modelName: "Klein").contains("upscaler"))
    traits.keepUnchangedPixelsSkip = nil
    #expect(!setting.hasNoEffect(traits))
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

  /// A session saved while the setting ran for Ideogram 4.6 dev only, on for every model, leaves
  /// it to the model's default; off stays off, and a newer session keeps its value.
  @Test func olderSessions() throws {
    let old = Data(#"{"model":"a.ckpt","prompt":"","negativePrompt":"","settings":{"keepUnchangedPixels":true,"steps":4}}"#.utf8)
    let migrated = try JSONDecoder().decode(SessionState.self, from: old).migrated()
    #expect(migrated.settings?["keepUnchangedPixels"] == nil)
    #expect(migrated.settings?["steps"] == .number(4))
    let off = Data(#"{"model":"a.ckpt","prompt":"","negativePrompt":"","settings":{"keepUnchangedPixels":false}}"#.utf8)
    #expect(try JSONDecoder().decode(SessionState.self, from: off).migrated().settings?["keepUnchangedPixels"] == .bool(false))
    let current = SessionState(model: "a.ckpt", settings: ["keepUnchangedPixels": .bool(true)])
    let decoded = try JSONDecoder().decode(SessionState.self, from: JSONEncoder().encode(current)).migrated()
    #expect(decoded.settings?["keepUnchangedPixels"] == .bool(true))
  }

  /// A server with the feature keeps any model's pixels itself; an older one only Ideogram 4.6
  /// dev's, so the client does it for the rest. A job from an older client, without the field,
  /// decodes as nil.
  @Test func servers() throws {
    let ideogram = Self.model(.ideogram4, .kontext)
    let klein = Self.model(.flux2_4b, .kontext)
    let current = Set(RemoteProtocol.features)
    #expect(current.contains("keep-unchanged-pixels"))
    #expect(RemoteBackend.keepsUnchangedPixels(features: current, model: klein))
    #expect(RemoteBackend.keepsUnchangedPixels(features: current, model: ideogram))
    #expect(!RemoteBackend.keepsUnchangedPixels(features: [RemoteProtocol.vaeFeature], model: klein))
    #expect(RemoteBackend.keepsUnchangedPixels(features: [], model: ideogram))

    var request = RemoteJobRequest(model: klein, prompt: "p", negativePrompt: "", seed: 1, settings: [:])
    request.keepsUnchangedPixels = true
    let decoded = try JSONDecoder().decode(RemoteJobRequest.self, from: JSONEncoder().encode(request))
    #expect(decoded.keepsUnchangedPixels == true)
    request.keepsUnchangedPixels = nil
    var fields = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
    fields["keepsUnchangedPixels"] = nil
    let older = try JSONSerialization.data(withJSONObject: fields)
    #expect(try JSONDecoder().decode(RemoteJobRequest.self, from: older).keepsUnchangedPixels == nil)
  }
}
