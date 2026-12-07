@testable import Atelier
@preconcurrency import DataModels
import Foundation
import ProjectFormat
import Testing

@Suite(.tags(.smoke))
struct ProjectMappingTests {
  func step(lineage: Int64 = 2, time: Int64 = 3) -> ProjectMapping.Step {
    ProjectMapping.Step(
      lineage: lineage, logicalTime: time, model: "model.ckpt", prompt: "p", negativePrompt: "n", seed: 7,
      tensorId: 100, previewId: 200, wallClock: 300, generationTime: 1.5, reason: .generate)
  }

  /// The settings written to a step come back when it's read, as "Use Settings" relies on.
  @Test func settingsRoundTrip() {
    let settings: [String: JSONValue] = [
      "width": .number(1024), "height": .number(768), "steps": .number(20),
      "guidanceScale": .number(4.5), "strength": .number(0.75), "batchSize": .number(2),
      "sampler": .string(String(describing: DataModels.SamplerType.eulerA)), "hiresFix": .bool(true), "hiresFixWidth": .number(512),
      "hiresFixHeight": .number(256), "hiresFixStrength": .number(0.5), "upscaler": .string("up.ckpt"),
      "refinerModel": .string("refiner.ckpt"), "numFrames": .number(33), "maskBlur": .number(2.5),
      "usesSolAttention": .bool(true), "solAttentionStart": .number(4), "solAttentionTau": .number(0.75),
    ]
    let dump = ProjectMapping.dump(of: ProjectMapping.node(for: step(), settings: settings))
    for (key, value) in settings {
      if dump[key] != value { Issue.record("\(key): wrote \(value), read \(String(describing: dump[key]))") }
    }
  }

  /// Sol Attention is app-only (MGK lacks it), so it travels in the dump and the registry reads it
  /// back onto the configuration the engine run uses.
  @MainActor @Test func solAttentionComesBackFromADump() {
    let node = ProjectMapping.node(
      for: step(), settings: ["usesSolAttention": .bool(true), "solAttentionStart": .number(3)])
    #expect(node.usesSolAttention && node.solAttentionStart == 3 && node.solAttentionTau == 0.5)
    let dump = ProjectMapping.dump(of: node)
    #expect(SettingsRegistry.byID["usesSolAttention"]?.read(dump) == .bool(true))
    #expect(SettingsRegistry.byID["solAttentionStart"]?.read(dump) == .number(3))
  }

  @Test func theStepsOwnFieldsGoOnTheNode() {
    let node = ProjectMapping.node(for: step(), settings: [:])
    #expect(node.lineage == 2 && node.logicalTime == 3)
    #expect(node.seed == 7 && node.model == "model.ckpt")
    #expect(node.previewId == 200 && node.wallClock == 300)
    #expect(node.generated)
  }

  @Test func sizesAreStoredIn64PixelUnits() {
    let node = ProjectMapping.node(
      for: step(), settings: ["width": .number(1280), "height": .number(1000)])
    #expect(node.startWidth == 20)
    // 1000 isn't a multiple: the format can't hold it, so it rounds down.
    #expect(node.startHeight == 15)
    #expect(ProjectMapping.dump(of: node)["height"] == .number(960))
  }

  /// A size off the 64-pixel grid (an upscale to 864×576) is kept exactly in the profile, so the
  /// step's sidecar, what later upscales and exports start from, has it; the node and the settings
  /// keep the grid's (Draw Things reads those).
  @Test func offGridSizesKeepTheirExactSize() {
    let node = ProjectMapping.node(for: step(), settings: ["width": .number(864), "height": .number(576)])
    #expect(node.startWidth == 13 && node.startHeight == 9)
    #expect(ProjectMapping.Profile(node.profileData)?.size == [864, 576])
    #expect(ProjectMapping.size(of: node) == (864, 576))
    #expect(Project.sidecar(for: node).width == 864 && Project.sidecar(for: node).height == 576)
    #expect(ProjectMapping.dump(of: node)["width"] == .number(832))
    // On the grid, nothing extra is written.
    let onGrid = ProjectMapping.node(for: step(), settings: ["width": .number(1536), "height": .number(1024)])
    #expect(ProjectMapping.Profile(onGrid.profileData)?.size == nil)
    #expect(ProjectMapping.size(of: onGrid) == (1536, 1024))
  }

  @Test func missingSettingsTakeTheDefaults() {
    let dump = ProjectMapping.dump(of: ProjectMapping.node(for: step(), settings: [:]))
    #expect(dump["width"] == .number(1024))
    #expect(dump["steps"] == .number(20))
    #expect(dump["guidanceScale"] == .number(4.5))
  }

  @Test func outOfRangeValuesClampInsteadOfTrapping() {
    let node = ProjectMapping.node(
      for: step(), settings: ["steps": .number(-5), "width": .number(100_000_000)])
    #expect(node.steps == 0)
    #expect(node.startWidth == UInt16.max)
  }

  @Test func anUnknownSamplerNameDoesNotBreakTheStep() {
    let dump = ProjectMapping.dump(
      of: ProjectMapping.node(for: step(), settings: ["sampler": .string("noSuchSampler")]))
    #expect(dump["sampler"] != .string("noSuchSampler"))
  }

  /// The ComfyUI samplers are SamplerType cases 100-103 in the project's own field, so they round
  /// trip like Draw Things' samplers (an older reader takes them as DPM++ 2M Karras).
  @Test func comfySamplersRoundTripThroughTheNode() {
    for sampler in [DataModels.SamplerType.DPMPP2MSDE, .resMultistep, .heun, .ERSDE] {
      let name = JSONValue.string(String(describing: sampler))
      let node = ProjectMapping.node(for: step(), settings: ["sampler": name])
      #expect(node.sampler.rawValue == sampler.rawValue && sampler.rawValue >= 100)
      #expect(ProjectMapping.dump(of: node)["sampler"] == name)
    }
  }

  @Test func profileRoundTrip() throws {
    let profile = ProjectMapping.Profile(
      duration: 2.5, inputTensorId: 11, parentTensorId: 12, inputAudioId: 13)
    let read = try #require(ProjectMapping.Profile(profile.bytes))
    #expect(read.duration == 2.5)
    #expect(read.inputTensorId == 11 && read.parentTensorId == 12 && read.inputAudioId == 13)
  }

  /// The scheduler lives in the profile (Draw Things' schema has no field), only when it isn't the
  /// sampler's own, so a default step's profile has the same fields as before; a step without one
  /// reads back as the sampler's own, so Use Settings resets it. Profiles are compared decoded:
  /// JSONEncoder doesn't keep its key order from one encode to the next.
  @Test func schedulerRoundTripsThroughTheProfile() {
    let karras = ProjectMapping.node(for: step(), settings: ["scheduler": .string("karras")])
    #expect(ProjectMapping.Profile(karras.profileData)?.scheduler == "karras")
    #expect(ProjectMapping.dump(of: karras)["scheduler"] == .string("karras"))
    let plain = ProjectMapping.node(for: step(), settings: [:])
    let defaulted = ProjectMapping.node(for: step(), settings: ["scheduler": .string("samplerDefault")])
    func fields(_ bytes: [UInt8]) -> NSDictionary? {
      try? JSONSerialization.jsonObject(with: Data(bytes)) as? NSDictionary
    }
    #expect(fields(plain.profileData) != nil && fields(plain.profileData) == fields(defaulted.profileData))
    #expect(!String(decoding: defaulted.profileData, as: UTF8.self).contains("scheduler"))
    #expect(ProjectMapping.dump(of: plain)["scheduler"] == .string("samplerDefault"))
  }

  /// The VAE lives in the profile (`autoencoder`) only when it isn't the model's own; the dump
  /// always names it, null for the model's own, so Use Settings on an older step sets Model
  /// Default. A path or empty name read from a project is no file.
  @Test func vaeRoundTripsThroughTheProfile() {
    let picked = ProjectMapping.node(for: step(), settings: ["autoencoder": .string("texture_fix_vae_f16.ckpt")])
    #expect(ProjectMapping.Profile(picked.profileData)?.autoencoder == "texture_fix_vae_f16.ckpt")
    #expect(ProjectMapping.dump(of: picked)["autoencoder"] == .string("texture_fix_vae_f16.ckpt"))
    let plain = ProjectMapping.node(for: step(), settings: ["autoencoder": .null])
    #expect(!String(decoding: plain.profileData, as: UTF8.self).contains("autoencoder"))
    #expect(ProjectMapping.dump(of: plain)["autoencoder"] == .null)
    for bad in ["", "../vae_f16.ckpt", "/tmp/vae_f16.ckpt"] {
      let node = ProjectMapping.node(for: step(), settings: ["autoencoder": .string(bad)])
      #expect(ProjectMapping.dump(of: node)["autoencoder"] == .null)
    }
    var profile = ProjectMapping.Profile(duration: 1, inputTensorId: nil, parentTensorId: 0)
    profile.autoencoder = "../../etc/vae.ckpt"
    #expect(ProjectMapping.Profile(profile.bytes)?.autoencoder == nil)
  }

  /// The agent job that saved a step is in its profile as `agent_job_id`; a step from before, or
  /// one whose value isn't a job id, has none.
  @Test func agentJobIDRoundTripsThroughTheProfile() {
    let id = "job-" + UUID().uuidString.lowercased()
    var stamped = step()
    stamped.agentJobID = id
    let node = ProjectMapping.node(for: stamped, settings: [:])
    #expect(String(decoding: node.profileData, as: UTF8.self).contains("\"agent_job_id\":\"\(id)\""))
    #expect(ProjectMapping.Profile(node.profileData)?.agentJobId == id)
    #expect(Project.sidecar(for: node).agentJobID == id)
    let plain = ProjectMapping.node(for: step(), settings: [:])
    #expect(!String(decoding: plain.profileData, as: UTF8.self).contains("agent_job_id"))
    #expect(ProjectMapping.Profile([UInt8](#"{"duration":2,"parent_tensor_id":9}"#.utf8))?.agentJobId == nil)
    for bad in ["", "job-", "job-not-a-uuid", UUID().uuidString, "task-\(UUID().uuidString)"] {
      #expect(ProjectMapping.Profile([UInt8](#"{"duration":2,"agent_job_id":"\#(bad)"}"#.utf8))?.agentJobId == nil, "\(bad)")
      var written = step()
      written.agentJobID = bad
      #expect(ProjectMapping.Profile(ProjectMapping.node(for: written, settings: [:]).profileData)?.agentJobId == nil, "\(bad)")
    }
    #expect(ProjectMapping.Profile([UInt8](#"{"duration":2,"agent_job_id":7}"#.utf8))?.duration == 2)
  }

  /// Self-Refine lives in the profile (`self_refine`) only when it was on; the dump gives all six
  /// keys back then, and only `selfRefine: false` otherwise, so Use Settings on an off step turns
  /// it off (its numbers then come from the model's recommended settings, as for any key a step
  /// doesn't keep).
  @MainActor @Test func selfRefineRoundTripsThroughTheProfile() throws {
    let on: [String: JSONValue] = [
      "selfRefine": .bool(true), "selfRefineStart": .number(1), "selfRefineEnd": .number(5),
      "selfRefineSubsteps": .number(2), "selfRefineThreshold": .number(0.045), "selfRefinePerturb": .number(0.6),
    ]
    let node = ProjectMapping.node(for: step(), settings: on)
    let record = try #require(ProjectMapping.Profile(node.profileData)?.selfRefine)
    #expect(record == ProjectMapping.SelfRefineRecord(start: 1, end: 5, substeps: 2, threshold: 0.045, perturb: 0.6))
    #expect(String(decoding: node.profileData, as: UTF8.self).contains("\"self_refine\":{"))
    let dump = ProjectMapping.dump(of: node)
    for (key, value) in on {
      #expect(dump[key] == value, "\(key)")
      #expect(SettingsRegistry.byID[key]?.read(dump) == value, "\(key)")
    }

    func fields(_ bytes: [UInt8]) -> NSDictionary? {
      try? JSONSerialization.jsonObject(with: Data(bytes)) as? NSDictionary
    }
    let plain = ProjectMapping.node(for: step(), settings: [:])
    var offSettings = on
    offSettings["selfRefine"] = .bool(false)
    let off = ProjectMapping.node(for: step(), settings: offSettings)
    #expect(fields(off.profileData) != nil && fields(off.profileData) == fields(plain.profileData))
    #expect(!String(decoding: off.profileData, as: UTF8.self).contains("self_refine"))
    let offDump = ProjectMapping.dump(of: off)
    #expect(offDump["selfRefine"] == .bool(false))
    #expect(["selfRefineStart", "selfRefineEnd", "selfRefineSubsteps", "selfRefineThreshold", "selfRefinePerturb"]
      .allSatisfy { offDump[$0] == nil })
  }

  /// A record from a project file is checked before use: ints clamp, a negative threshold or
  /// perturb drops it, and a broken one leaves the rest of the profile alone.
  /// A dump that says on without the numbers takes MGK's defaults (threshold 0.15).
  @Test func selfRefineFallsBackToTheDefaults() throws {
    let node = ProjectMapping.node(for: step(), settings: ["selfRefine": .bool(true)])
    let record = try #require(ProjectMapping.Profile(node.profileData)?.selfRefine)
    #expect(record == ProjectMapping.SelfRefineRecord(start: 2, end: 4, substeps: 3, threshold: 0.15, perturb: 1))
  }

  @Test func aHostileSelfRefineRecordIsCheckedOrDropped() throws {
    func read(_ record: String) -> ProjectMapping.Profile? {
      ProjectMapping.Profile([UInt8](#"{"duration":2,"parent_tensor_id":9,"self_refine":\#(record)}"#.utf8))
    }
    let clamped = try #require(read(#"{"start":-5,"end":9000,"substeps":99,"threshold":0.1,"perturb":3}"#)?.selfRefine)
    #expect(clamped == ProjectMapping.SelfRefineRecord(start: 0, end: 150, substeps: 32, threshold: 0.1, perturb: 1))
    #expect(read(#"{"start":0,"end":0,"substeps":0,"threshold":0.1,"perturb":1}"#)?.selfRefine?.substeps == 1)
    for broken in [
      #"{"start":2,"end":4,"substeps":3,"threshold":-1,"perturb":1}"#,
      #"{"start":2,"end":4,"substeps":3,"threshold":0.03,"perturb":-0.5}"#,
      #"{"start":2,"end":4,"substeps":3,"threshold":1e60,"perturb":1}"#,
      #"{"start":2,"end":4,"threshold":0.03,"perturb":1}"#,
      #"{"start":1e30,"end":4,"substeps":3,"threshold":0.03,"perturb":1}"#,
      #""yes""#,
    ] {
      let profile = try #require(read(broken), "\(broken)")
      #expect(profile.selfRefine == nil && profile.parentTensorId == 9, "\(broken)")
    }
  }

  /// An image's description and JSON say Self-Refine ran, only when it was on.
  @Test func imageMetadataNamesSelfRefine() throws {
    var dump: [String: JSONValue] = [
      "selfRefine": .bool(true), "selfRefineStart": .number(2), "selfRefineEnd": .number(4),
      "selfRefineSubsteps": .number(3), "selfRefineThreshold": .number(0.15), "selfRefinePerturb": .number(1),
    ]
    let refine = try #require(ImageMetadata.selfRefine(in: dump))
    #expect(refine.text == "Self-Refine: steps 2–4, 3 sub-steps, threshold 0.15, perturb 1")
    dump["selfRefine"] = .bool(false)
    #expect(ImageMetadata.selfRefine(in: dump) == nil)
    #expect(ImageMetadata.selfRefine(in: ["selfRefine": .bool(true)]) == nil)
  }

  /// Empty Picture is kept only for a MiniMax H3 Image text-to-image step that ran with it, and comes
  /// back as 0 from one that didn't (Use Settings turns it off); other steps leave it out.
  @Test func emptyPictureIsKeptOnlyWhereItRuns() {
    let h3Image = "check_only_h3_image_\(UUID().uuidString).ckpt"
    RemoteModelTraits.remember(
      models: [h3Image: RemoteModelTraits(version: "minimax_h3_image", modifier: "kontext", framesPerSecond: 1, audioSampleRate: 0)],
      loras: [:])
    var textToImage = step()
    textToImage.model = h3Image
    let on = ProjectMapping.node(for: textToImage, settings: ["emptyPictureSteps": .number(3)])
    #expect(ProjectMapping.Profile(on.profileData)?.emptyPictureSteps == 3)
    #expect(ProjectMapping.dump(of: on)["emptyPictureSteps"] == .number(3))
    let off = ProjectMapping.node(for: textToImage, settings: ["emptyPictureSteps": .number(0)])
    #expect(ProjectMapping.Profile(off.profileData)?.emptyPictureSteps == nil)
    #expect(ProjectMapping.dump(of: off)["emptyPictureSteps"] == .number(0))
    // An edit (canvas image or moodboard) and another model: no record, no key.
    var edit = textToImage
    edit.inputTensorId = 5
    var moodboard = textToImage
    moodboard.moodboardCount = 1
    for other in [edit, moodboard, step()] {
      let node = ProjectMapping.node(for: other, settings: ["emptyPictureSteps": .number(2)])
      #expect(ProjectMapping.Profile(node.profileData)?.emptyPictureSteps == nil)
      #expect(ProjectMapping.dump(of: node)["emptyPictureSteps"] == nil)
    }
    // A record read from a file is checked: nonsense counts are dropped.
    func read(_ json: String) -> Int? { ProjectMapping.Profile([UInt8](json.utf8))?.emptyPictureSteps }
    #expect(read(#"{"duration":1,"empty_picture_steps":2}"#) == 2)
    #expect(read(#"{"duration":1,"empty_picture_steps":-3}"#) == nil)
    #expect(read(#"{"duration":1,"empty_picture_steps":5000}"#) == nil)
    #expect(read(#"{"duration":1,"empty_picture_steps":"two"}"#) == nil)
  }

  /// Use Clip's Sound is kept for every MiniMax H3 Ref2VA step, on or off, and comes back from it;
  /// other steps, and Ref2VA steps made before it existed, leave the setting as it is.
  @Test func useClipSoundIsKeptForRef2VASteps() {
    let ref2va = "check_only_h3_ref2va_\(UUID().uuidString).ckpt"
    let fl2va = "check_only_h3_fl2va_\(UUID().uuidString).ckpt"
    RemoteModelTraits.remember(
      models: [
        ref2va: RemoteModelTraits(version: "minimax_h3", modifier: "ref2va", framesPerSecond: 24, audioSampleRate: 32_000),
        fl2va: RemoteModelTraits(version: "minimax_h3", modifier: "fl2va", framesPerSecond: 24, audioSampleRate: 32_000),
      ],
      loras: [:])
    var made = step()
    made.model = ref2va
    for value in [true, false] {
      let node = ProjectMapping.node(for: made, settings: ["useClipSound": .bool(value)])
      #expect(ProjectMapping.Profile(node.profileData)?.useClipSound == value)
      #expect(ProjectMapping.dump(of: node)["useClipSound"] == .bool(value))
    }
    // Not in the dump: on, the setting's default.
    #expect(ProjectMapping.Profile(ProjectMapping.node(for: made, settings: [:]).profileData)?.useClipSound == true)
    var other = made
    other.model = fl2va
    for step in [other, step()] {
      let node = ProjectMapping.node(for: step, settings: ["useClipSound": .bool(false)])
      #expect(ProjectMapping.Profile(node.profileData)?.useClipSound == nil)
      #expect(ProjectMapping.dump(of: node)["useClipSound"] == nil)
    }
    // A step from before it, or from Draw Things: no record, no key.
    #expect(ProjectMapping.Profile([UInt8](#"{"duration":1}"#.utf8))?.useClipSound == nil)
    #expect(ProjectMapping.Profile([UInt8](#"{"duration":1,"use_clip_sound":false}"#.utf8))?.useClipSound == false)
    #expect(ProjectMapping.Profile([UInt8](#"{"duration":1,"use_clip_sound":"no"}"#.utf8))?.useClipSound == nil)
  }

  /// Draw Things reads and writes the same field, as snake-case JSON.
  @Test func profileUsesDrawThingsKeys() throws {
    let text = String(decoding: ProjectMapping.Profile(duration: 1, inputTensorId: 5, parentTensorId: nil).bytes, as: UTF8.self)
    #expect(text.contains("\"input_tensor_id\":5"))
    let fromDrawThings = #"{"duration":3,"timings":[{"durations":[1],"name":"x"}],"something_new":true}"#
    let read = try #require(ProjectMapping.Profile([UInt8](fromDrawThings.utf8)))
    #expect(read.duration == 3 && read.timings.count == 1 && read.parentTensorId == nil)
  }

  @Test func anEmptyOrBrokenProfileIsNil() {
    #expect(ProjectMapping.Profile([]) == nil)
    #expect(ProjectMapping.Profile([UInt8]("not json".utf8)) == nil)
  }

  /// History's detail panel lists a step's LoRAs from the project row: named by the library when
  /// it lists the file, by file name otherwise (a server's LoRA), and marked when not downloaded.
  @Test func historyLoRAsComeFromTheProjectRow() {
    let lora = { (file: String, weight: Double) -> JSONValue in
      .object(["file": .string(file), "weight": .number(weight), "mode": .string("all")])
    }
    let settings: [String: JSONValue] = [
      "loras": .array([lora("here.safetensors", 0.6), lora("listed.safetensors", 1.25), lora("server.safetensors", -0.5)])
    ]
    let dump = ProjectMapping.dump(of: ProjectMapping.node(for: step(), settings: settings))
    let library = [
      ModelLibrary.LoRA(name: "Here", file: "here.safetensors", prefix: "", version: "flux1", size: 1, source: .atelier(URL(fileURLWithPath: "/"))),
      ModelLibrary.LoRA(name: "Listed", file: "listed.safetensors", prefix: "", version: "flux1", size: nil, source: .atelier(URL(fileURLWithPath: "/"))),
    ]
    #expect(HistoryLoRA.rows(of: dump, installed: library) == [
      HistoryLoRA(file: "here.safetensors", name: "Here", weight: 0.6, isInstalled: true),
      HistoryLoRA(file: "listed.safetensors", name: "Listed", weight: 1.25, isInstalled: false),
      HistoryLoRA(file: "server.safetensors", name: "server.safetensors", weight: -0.5, isInstalled: false),
    ])
    #expect(HistoryLoRA.rows(of: ProjectMapping.dump(of: ProjectMapping.node(for: step(), settings: [:])), installed: library).isEmpty)
  }

  /// An entry's `moodboard_media` round-trips, and a project file's values are checked before use:
  /// unknown kinds, ids outside their bands, bad places, rates and duplicates are dropped, one by
  /// one, the rest kept in board order.
  @Test func moodboardMediaIsValidated() throws {
    let clip = ProjectMapping.MoodboardMediaRecord.clip(tensorId: 123_456_789, index: 2)
    let audio = ProjectMapping.MoodboardMediaRecord.audio(id: 4_100_000_000, sampleRate: 48_000, name: "voice.wav", index: 0)
    let lost = ProjectMapping.MoodboardMediaRecord.leftOut(name: "long.wav", index: 1)
    let written = ProjectMapping.Profile(duration: 0, inputTensorId: nil, parentTensorId: 0, moodboardMedia: [clip, audio, lost])
    #expect(ProjectMapping.Profile(written.bytes)?.moodboardMedia == [audio, lost, clip])
    #expect(lost.audioTensorName == nil && !lost.isClip)
    #expect(String(decoding: written.bytes, as: UTF8.self).contains("\"moodboard_media\""))

    let hostile = """
    {"duration": 0, "moodboard_media": [
      {"kind": "clip", "index": 0, "tensor_id": -5},
      {"kind": "clip", "index": 1},
      {"kind": "audio", "index": 2, "audio_id": 1900000000, "sample_rate": 16000},
      {"kind": "audio", "index": 3, "audio_id": 4000000000, "sample_rate": 5},
      {"kind": "audio", "index": 4, "audio_id": 4000000000, "sample_rate": 16000, "name": "\(String(repeating: "n", count: 400))"},
      {"kind": "script", "index": 5, "tensor_id": 1},
      {"kind": "clip", "index": -1, "tensor_id": 1},
      {"kind": "clip", "index": 99999, "tensor_id": 1},
      {"kind": "clip", "index": 4, "tensor_id": 7},
      {"kind": "clip", "index": "x", "tensor_id": 1},
      {"kind": "clip", "index": 6, "tensor_id": 8}
    ]}
    """
    let profile = try #require(ProjectMapping.Profile(Array(hostile.utf8)))
    let kept = try #require(profile.moodboardMedia)
    // Index 4 once (the first), its name cut to 255; index 6's clip; nothing else.
    #expect(kept.map(\.index) == [4, 6])
    #expect(kept[0].audioId == 4_000_000_000 && kept[0].name?.count == 255)
    #expect(kept[1] == .clip(tensorId: 8, index: 6))
    // A profile whose records are all bad has none, and keeps the rest of the profile.
    let bad = ProjectMapping.Profile(Array(#"{"duration": 2, "input_tensor_id": 9, "moodboard_media": [{"kind": 1}]}"#.utf8))
    #expect(bad?.moodboardMedia == nil && bad?.inputTensorId == 9)
    // Far more than a board holds: only the first `maximumCount` are read.
    let many = (0..<500).map { ProjectMapping.MoodboardMediaRecord.clip(tensorId: Int64($0 + 1), index: $0) }
    #expect(ProjectMapping.MoodboardMediaRecord.validated(many)?.count == ProjectMapping.MoodboardMediaRecord.maximumCount)
  }

  /// A Ref2VA run's `ref2va_references` round-trips; read from a file, the list is checked whole:
  /// a bad record, a canvas past the front, an Audio box before the end or an over-long list
  /// leaves none, as its order is what the labels counted.
  @Test func ref2vaReferencesAreValidated() {
    typealias Record = ProjectMapping.Ref2VAReferenceRecord
    let records: [Record] = [
      .canvasClip(tensorId: 101, sound: true), .picture(0), .clip(tensorId: 102, sound: false),
      .audio(id: 4_200_000_000, sampleRate: 32_000, name: "voice.wav"), .leftOut(name: "long.wav"), .audioBox,
    ]
    let written = ProjectMapping.Profile(duration: 0, inputTensorId: nil, parentTensorId: 0, ref2vaReferences: records)
    #expect(ProjectMapping.Profile(written.bytes)?.ref2vaReferences == records)
    #expect(String(decoding: written.bytes, as: UTF8.self).contains("\"ref2va_references\""))

    func read(_ json: String) -> [Record]? {
      ProjectMapping.Profile(Array(#"{"duration": 1, "input_tensor_id": 4, "ref2va_references": \#(json)}"#.utf8))?.ref2vaReferences
    }
    #expect(read(#"[{"kind": "picture", "picture_index": 0}, {"kind": "audio_box"}]"#) == [.picture(0), .audioBox])
    #expect(read(#"[{"kind": "picture", "picture_index": 0}, {"kind": "rm -rf"}]"#) == nil, "an unknown kind")
    #expect(read(#"[{"kind": "clip", "tensor_id": -3}]"#) == nil)
    #expect(read(#"[{"kind": "clip"}]"#) == nil)
    #expect(read(#"[{"kind": "picture", "picture_index": 9999}]"#) == nil)
    #expect(read(#"[{"kind": "audio", "audio_id": 1900000000, "sample_rate": 16000}]"#) == nil, "an id outside the band")
    #expect(read(#"[{"kind": "audio", "audio_id": 4000000000, "sample_rate": 0}]"#) == nil)
    #expect(read(#"[{"kind": "picture", "picture_index": 0}, {"kind": "canvas_picture"}]"#) == nil, "a canvas past the front")
    #expect(read(#"[{"kind": "audio_box"}, {"kind": "picture", "picture_index": 0}]"#) == nil, "an Audio box before the end")
    #expect(read(#"[{"kind": "picture", "picture_index": "x"}]"#) == nil, "a record that doesn't decode")
    #expect(read(#"{"kind": "picture"}"#) == nil)
    let long = "[" + Array(repeating: #"{"kind": "canvas_picture"}"#, count: 40).joined(separator: ",") + "]"
    #expect(read(long) == nil)
    // A clip's name can't get past 255 characters, and a missing sound is no sound.
    let named = read(#"[{"kind": "left_out", "name": "\#(String(repeating: "x", count: 600))"}, {"kind": "clip", "tensor_id": 5}]"#)
    #expect(named?.first?.name?.count == 255 && named?.last?.sound == false)
    // The rest of the profile stays when the list is dropped.
    #expect(ProjectMapping.Profile(Array(#"{"duration": 1, "input_tensor_id": 4, "ref2va_references": 7}"#.utf8))?.inputTensorId == 4)
  }

  /// Use Settings on a run puts its moodboard back: its clips and audio files at their places
  /// among its pictures (the step's moodboard rows), the canvas and Audio box aside.
  @Test func aRunsBoardComesBackInPlace() {
    let records: [ProjectMapping.Ref2VAReferenceRecord] = [
      .canvasClip(tensorId: 101, sound: true), .picture(0), .clip(tensorId: 102, sound: true),
      .audio(id: 4_200_000_000, sampleRate: 32_000, name: "voice.wav"), .picture(1), .leftOut(name: "long.wav"), .audioBox,
    ]
    #expect(
      ProjectMapping.Ref2VAReferenceRecord.boardMedia(records) == [
        .clip(tensorId: 102, index: 1), .audio(id: 4_200_000_000, sampleRate: 32_000, name: "voice.wav", index: 2),
        .leftOut(name: "long.wav", index: 4),
      ])
  }
}
