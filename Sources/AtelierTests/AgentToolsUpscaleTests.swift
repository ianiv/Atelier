@testable import Atelier
import Foundation
import Testing

/// upscale's arguments (`UpscaleArguments`) and the upscale they choose (`UpscaleArguments.choice`):
/// the Upscale Image or Upscale Video sheet's job for the same choices, or the sheet's reason
/// not to, with what's installed given rather than read from disk.
@Suite(.tags(.smoke))
struct AgentToolsUpscaleTests {
  private static func arguments(_ json: String) throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
  }

  private static func parse(_ json: String) throws -> UpscaleArguments {
    try UpscaleArguments.parse(arguments(json))
  }

  /// The message `work` throws, nil when it doesn't.
  private static func refusal(_ work: () throws -> Any) -> String? {
    do {
      _ = try work()
      return nil
    } catch {
      return error.localizedDescription
    }
  }

  private static func refusal(_ json: String) throws -> String? {
    let arguments = try arguments(json)
    return refusal { try UpscaleArguments.parse(arguments) }
  }

  /// Everything installed, nothing missing, on this device.
  private static func upscalers(
    esrgan: [String] = ["realesrgan_x2plus_f16.ckpt", "4x_ultrasharp_f16.ckpt"],
    files: [String] = ["seedvr2_3b_q8p.ckpt", "seedvr2_3b_vae_f16.ckpt", "flux_2_klein_9b_kv_q8p.ckpt"],
    server: (name: String, upscalers: RemoteUpscalers)? = nil,
    kandinskyImage: KandinskyImageSRFiles.Failure? = nil, kandinskyVideo: KandinskyVSRFiles.Failure? = nil
  ) -> UpscaleArguments.Upscalers {
    UpscaleArguments.Upscalers(
      esrganModels: esrgan, modelFiles: files, server: server, flashVSRInstalled: { _ in true }, recaVSRMissing: { _ in false },
      kandinskyImageMissing: { _ in kandinskyImage }, kandinskyVideoMissing: { _ in kandinskyVideo })
  }

  private static let image = UpscaleArguments.Source(width: 512, height: 512)
  private static let clip = UpscaleArguments.Source(width: 480, height: 272, frames: 33)

  private static func choice(
    _ json: String, source: UpscaleArguments.Source = image, upscalers: UpscaleArguments.Upscalers = upscalers()
  ) throws -> UpscaleArguments.Choice {
    try parse(json).choice(for: source, with: upscalers)
  }

  private static func refusal(
    _ json: String, source: UpscaleArguments.Source, upscalers: UpscaleArguments.Upscalers = upscalers()
  ) throws -> String? {
    let parsed = try parse(json)
    return refusal { try parsed.choice(for: source, with: upscalers) }
  }

  // MARK: - Parsing

  @Test func readsEveryArgument() throws {
    let parsed = try Self.parse(
      #"{"history_step_id": 77, "method": "kandinsky", "scale": 2, "weights": "8bit", "creativity": 6, "background": true}"#)
    var expected = UpscaleArguments(step: .id(77), method: .kandinsky, scale: 2, weights: .eightBit, creativity: 6)
    expected.background = true
    #expect(parsed == expected)
    let flash = try Self.parse(#"{"history_step": 3, "method": "flashvsr", "scale": "MAX", "variant": "Base"}"#)
    #expect(flash == UpscaleArguments(step: .number(3), method: .flashvsr, scale: UpscaleArguments.maxFactor, variant: .base))
    #expect(try Self.parse(#"{"method": "kandinsky", "scale": 2.25}"#).scale == 2.25)
    #expect(try Self.parse(#"{"method": "seedvr2", "model": "seedvr2_3b_q8p.ckpt"}"#).model == "seedvr2_3b_q8p.ckpt")
    #expect(try Self.parse(#"{"method": "apple_super_resolution", "scale": null, "weights": null}"#) == UpscaleArguments(method: .apple))
    for spelling in ["8-bit", "eightBit", "8BIT"] {
      #expect(try Self.parse(#"{"method": "recavsr", "weights": "\#(spelling)"}"#).weights == .eightBit)
    }
  }

  @Test(arguments: [
    (#"{}"#, "`method`"), (#"{"method": "esrgan4x"}"#, "`method`"), (#"{"method": 2}"#, "`method`"),
    (#"{"method": "esrgan", "scale": 3}"#, "`scale`"), (#"{"method": "esrgan", "scale": true}"#, "`scale`"),
    (#"{"method": "esrgan", "scale": "2"}"#, "`scale`"), (#"{"method": "esrgan", "scale": 1e300}"#, "`scale`"),
    (#"{"method": "esrgan", "scale": -2}"#, "`scale`"), (#"{"method": "esrgan", "model": ""}"#, "`model`"),
    (#"{"method": "esrgan", "model": 4}"#, "`model`"), (#"{"method": "flashvsr", "variant": "fast"}"#, "`variant`"),
    (#"{"method": "kandinsky", "weights": "half"}"#, "`weights`"), (#"{"method": "kandinsky", "creativity": 9}"#, "`creativity`"),
    (#"{"method": "kandinsky", "creativity": 2.5}"#, "`creativity`"), (#"{"method": "kandinsky", "creativity": true}"#, "`creativity`"),
    (#"{"method": "kandinsky", "creativity": -1}"#, "`creativity`"), (#"{"method": "esrgan", "background": 1}"#, "`background`"),
    (#"{"method": "esrgan", "history_step": 1, "history_step_id": 2}"#, "not both"),
  ])
  func refusesBadArguments(json: String, names: String) throws {
    let message = try #require(try Self.refusal(json))
    #expect(message.contains(names))
  }

  @Test func refusesNonFiniteNumbers() {
    for value in [Double.nan, .infinity, -.infinity] {
      #expect(throws: AgentTools.ToolError.self) { try UpscaleArguments.parseScale(NSNumber(value: value)) }
      #expect(throws: AgentTools.ToolError.self) {
        try UpscaleArguments.parse(["method": "kandinsky", "creativity": NSNumber(value: value)])
      }
    }
  }

  // MARK: - Images

  @Test func esrganTakesTheFirstModelUnlessOneIsNamed() throws {
    #expect(try Self.choice(#"{"method": "esrgan"}"#) == .image(ImageUpscale(upscaler: .model("realesrgan_x2plus_f16.ckpt"), scale: 4)))
    #expect(
      try Self.choice(#"{"method": "esrgan", "model": "4x_ultrasharp_f16.ckpt", "scale": 2}"#)
        == .image(ImageUpscale(upscaler: .model("4x_ultrasharp_f16.ckpt"), scale: 2)))
    let unknown = try #require(try Self.refusal(#"{"method": "esrgan", "model": "nope.ckpt"}"#, source: Self.image))
    #expect(unknown.contains("realesrgan_x2plus_f16.ckpt") && unknown.contains("4x_ultrasharp_f16.ckpt"))
    let none = try #require(try Self.refusal(#"{"method": "esrgan"}"#, source: Self.image, upscalers: Self.upscalers(esrgan: [])))
    #expect(none.contains("no ESRGAN upscaler"))
    // The sheet has no 1× or Max for a model: 1× is Kandinsky's, and a model has no size limit.
    #expect(try Self.refusal(#"{"method": "esrgan", "scale": 1}"#, source: Self.image)?.contains("scales by 2, 4") == true)
    #expect(try Self.refusal(#"{"method": "esrgan", "scale": "max"}"#, source: Self.image)?.contains("Max") == true)
    #expect(try Self.refusal(#"{"method": "esrgan", "scale": 2.25}"#, source: Self.image)?.contains("2.25×") == true)
  }

  @Test func kandinskyImageSR() throws {
    // The creativity the sheet starts at, 4, is passed as it is, as the sheet passes it.
    #expect(
      try Self.choice(#"{"method": "kandinsky"}"#)
        == .image(ImageUpscale(upscaler: .kandinsky(.full), scale: 4, creativity: KandinskyImageSRConfig.defaultCreativity)))
    #expect(
      try Self.choice(#"{"method": "kandinsky", "scale": 1, "weights": "8bit", "creativity": 0}"#)
        == .image(ImageUpscale(upscaler: .kandinsky(.eightBit), scale: 1, creativity: 0)))
    #expect(try Self.refusal(#"{"method": "kandinsky", "scale": "max"}"#, source: Self.image)?.contains("scales by 1, 2, 4") == true)
    // Too large: the sheet's own reason.
    let large = UpscaleArguments.Source(width: 4096, height: 4096)
    #expect(try Self.refusal(#"{"method": "kandinsky", "scale": 4}"#, source: large)?.contains("pick a smaller scale") == true)
    // Its files missing: the sheet's reason, and that this tool doesn't fetch them.
    let missing = try #require(
      try Self.refusal(#"{"method": "kandinsky", "weights": "8bit"}"#, source: Self.image, upscalers: Self.upscalers(kandinskyImage: .missingEightBit)))
    #expect(missing.hasPrefix(KandinskyImageSRFiles.Failure.missingEightBit.localizedDescription))
    #expect(missing.hasSuffix(UpscaleArguments.setUpHint))
  }

  @Test func seedVR2Images() throws {
    // The VAE isn't a model to pick; Max is offered where it makes a size of its own.
    #expect(try Self.choice(#"{"method": "seedvr2", "scale": 2}"#) == .image(ImageUpscale(upscaler: .seedVR2("seedvr2_3b_q8p.ckpt"), scale: 2)))
    #expect(
      try Self.choice(#"{"method": "seedvr2", "scale": "max"}"#)
        == .image(ImageUpscale(upscaler: .seedVR2("seedvr2_3b_q8p.ckpt"), scale: ImageUpscale.maxScale)))
    let vae = try #require(try Self.refusal(#"{"method": "seedvr2", "model": "seedvr2_3b_vae_f16.ckpt"}"#, source: Self.image))
    #expect(vae.contains("isn't one of the SeedVR2 models in the models folders: seedvr2_3b_q8p.ckpt"))
    #expect(try Self.refusal(#"{"method": "seedvr2"}"#, source: Self.image, upscalers: Self.upscalers(files: []))?.contains("no SeedVR2 model") == true)
    // 4× of 2048² is past SeedVR2's limit: the sheet says so.
    let large = UpscaleArguments.Source(width: 2048, height: 2048)
    #expect(try Self.refusal(#"{"method": "seedvr2", "scale": 4}"#, source: large)?.contains("SeedVR2 goes up to 4096 × 4096") == true)
  }

  @Test func appleAndFlashVSRImages() throws {
    // Apple's scales are the device's.
    if let scale = SystemSuperResolution.scaleFactors(width: 512, height: 512, input: .image).first {
      #expect(try Self.choice(#"{"method": "apple_super_resolution", "scale": \#(scale)}"#) == .image(ImageUpscale(upscaler: .video(.system, nil), scale: scale)))
    } else {
      #expect(try Self.refusal(#"{"method": "apple_super_resolution"}"#, source: Self.image)?.contains("Apple Super Resolution") == true)
    }
    // FlashVSR+'s files are read from the models folder: queued as the sheet would, or its reason.
    let flash = try Self.parse(#"{"method": "flashvsr", "variant": "base", "scale": 2}"#)
    if FlashVSRFiles.installed(.base) != nil {
      #expect(try flash.choice(for: Self.image, with: Self.upscalers()) == .image(ImageUpscale(upscaler: .video(.flashVSR, .base), scale: 2)))
    } else {
      var upscalers = Self.upscalers()
      upscalers.flashVSRInstalled = { _ in false }
      let message = try #require(Self.refusal { try flash.choice(for: Self.image, with: upscalers) })
      #expect(message == "FlashVSR+ Base isn't downloaded yet." + UpscaleArguments.setUpHint)
    }
  }

  @Test(arguments: [
    (#"{"method": "recavsr"}"#, "ReCaVSR upscales videos"), (#"{"method": "apple_super_resolution", "variant": "base"}"#, "`variant`"),
    (#"{"method": "esrgan", "weights": "full"}"#, "`weights`"), (#"{"method": "flashvsr", "creativity": 3}"#, "`creativity`"),
    (#"{"method": "apple_super_resolution", "model": "x.ckpt"}"#, "`model`"), (#"{"method": "flashvsr", "weights": "8bit"}"#, "`weights`"),
  ])
  func refusesWhatTheImageSheetDoesnt(json: String, names: String) throws {
    let message = try #require(try Self.refusal(json, source: Self.image))
    #expect(message.contains(names))
  }

  // MARK: - Videos

  @Test func kandinskyVSR() throws {
    #expect(
      try Self.choice(#"{"method": "kandinsky", "scale": 2.25}"#, source: Self.clip)
        == .clip(.init(method: .kandinskyVSR, scale: 2.25)))
    #expect(
      try Self.choice(#"{"method": "kandinsky", "weights": "8bit"}"#, source: Self.clip)
        == .clip(.init(method: .kandinskyVSR, scale: 2, weights: .eightBit)))
    #expect(try Self.refusal(#"{"method": "kandinsky", "scale": "max"}"#, source: Self.clip)?.contains("no Max") == true)
    #expect(try Self.refusal(#"{"method": "kandinsky", "scale": 1}"#, source: Self.clip)?.contains("1×") == true)
    #expect(try Self.refusal(#"{"method": "kandinsky", "creativity": 4}"#, source: Self.clip)?.contains("`creativity`") == true)
    let missing = try #require(try Self.refusal(#"{"method": "kandinsky"}"#, source: Self.clip, upscalers: Self.upscalers(kandinskyVideo: .missing)))
    #expect(missing == KandinskyVSRFiles.Failure.missing.localizedDescription + UpscaleArguments.setUpHint)
  }

  @Test func appleVideo() throws {
    let offered = SystemSuperResolution.scaleFactors(width: 480, height: 272)
    guard let first = offered.first else {
      #expect(try Self.refusal(#"{"method": "apple_super_resolution"}"#, source: Self.clip)?.contains("Apple Super Resolution") == true)
      return
    }
    // The sheet's 2×, or its first scale when Apple's model hasn't 2× on this device.
    let scale = offered.contains(2) ? 2 : Double(first)
    #expect(try Self.choice(#"{"method": "apple_super_resolution"}"#, source: Self.clip) == .clip(.init(method: .system, scale: scale)))
    #expect(try Self.refusal(#"{"method": "apple_super_resolution", "scale": 2.25}"#, source: Self.clip)?.contains("Only Kandinsky VSR") == true)
    #expect(try Self.refusal(#"{"method": "apple_super_resolution", "scale": "max"}"#, source: Self.clip)?.contains("no Max") == true)
  }

  @Test func seedVR2Video() throws {
    #expect(
      try Self.choice(#"{"method": "seedvr2"}"#, source: Self.clip)
        == .clip(.init(method: .seedVR2, scale: 2, seedVR2Model: "seedvr2_3b_q8p.ckpt")))
    // None in the models folder: the sheet's own reason.
    #expect(
      try Self.refusal(#"{"method": "seedvr2"}"#, source: Self.clip, upscalers: Self.upscalers(files: []))
        == "Add a SeedVR2 model to the models folder to use SeedVR2.")
  }

  @Test func refusesEsrganForVideos() throws {
    #expect(try Self.refusal(#"{"method": "esrgan"}"#, source: Self.clip)?.contains("not videos") == true)
  }

  /// On a server, what it has decides, as the Upscale Video sheet's controls say with Run on set.
  @Test func onAServer() throws {
    var mac = RemoteUpscalers()
    mac.flashVSR = [.turbo]
    mac.recaVSR = [.full]
    mac.kandinskyVSR = [.eightBit]
    mac.seedVR2 = ["seedvr2_7b_q8p.ckpt"]
    let server = Self.upscalers(files: [], server: ("Studio", mac), kandinskyVideo: .notOnThisDevice)
    func choice(_ json: String) throws -> UpscaleArguments.Choice { try Self.choice(json, source: Self.clip, upscalers: server) }
    func refusal(_ json: String) throws -> String? { try Self.refusal(json, source: Self.clip, upscalers: server) }
    #expect(try choice(#"{"method": "flashvsr", "variant": "turbo"}"#) == .clip(.init(method: .flashVSR, scale: 2)))
    #expect(try refusal(#"{"method": "flashvsr", "variant": "base"}"#) == "Studio doesn't have FlashVSR+ Base. Download it there.")
    #expect(try choice(#"{"method": "recavsr"}"#) == .clip(.init(method: .recaVSR, scale: 2)))
    #expect(try refusal(#"{"method": "recavsr", "weights": "8bit"}"#) == "Studio doesn't have ReCaVSR 8-bit. Set it up there.")
    #expect(try choice(#"{"method": "kandinsky", "weights": "8bit", "scale": 2.25}"#) == .clip(.init(method: .kandinskyVSR, scale: 2.25, weights: .eightBit)))
    #expect(try refusal(#"{"method": "kandinsky"}"#) == "Studio doesn't have Kandinsky VSR Full. Set it up there.")
    // The server's SeedVR2 models, not this device's.
    #expect(try choice(#"{"method": "seedvr2"}"#) == .clip(.init(method: .seedVR2, scale: 2, seedVR2Model: "seedvr2_7b_q8p.ckpt")))
    #expect(try refusal(#"{"method": "seedvr2", "model": "seedvr2_3b_q8p.ckpt"}"#)?.contains("on Studio") == true)
    #expect(try refusal(#"{"method": "apple_super_resolution"}"#) == "Studio doesn't support Apple Super Resolution.")
    #expect(try refusal(#"{"method": "flashvsr", "scale": 2.25}"#) == "Only Kandinsky VSR scales by 2.25×; choose 2× or 4×.")
  }

  /// Without a scale an image takes the sheet's 4×, or the first scale the upscaler takes there.
  @Test func imageDefaultScaleIsOneTheUpscalerTakes() throws {
    let takes = SystemSuperResolution.scaleFactors(width: 512, height: 512, input: .image)
    guard let first = takes.first else { return }
    #expect(
      try Self.choice(#"{"method": "apple_super_resolution"}"#)
        == .image(ImageUpscale(upscaler: .video(.system, nil), scale: takes.contains(4) ? 4 : first)))
  }

  /// With Run on a server, Apple's scales are the ones the picker shows: this device's.
  @Test func serverAppleScalesAreThePickersOwn() throws {
    var mac = RemoteUpscalers()
    mac.superResolution = true
    let server = Self.upscalers(server: ("Studio", mac))
    let offered = ClipUpscale.offeredScales(width: 480, height: 272, method: .system, server: mac)
    for scale in [2, 4] {
      let json = #"{"method": "apple_super_resolution", "scale": \#(scale)}"#
      if offered.contains(Double(scale)) {
        #expect(try Self.choice(json, source: Self.clip, upscalers: server) == .clip(.init(method: .system, scale: Double(scale))))
      } else {
        #expect(try Self.refusal(json, source: Self.clip, upscalers: server)?.contains("video scales by") == true)
      }
    }
  }

  // MARK: - The sheets' shared rules

  @Test func imageScaleSegments() {
    #expect(ImageUpscale(upscaler: .kandinsky(.full), scale: 4).segments(width: 512, height: 512) == [1, 2, 4])
    #expect(ImageUpscale(upscaler: .model("x.ckpt"), scale: 4).segments(width: 512, height: 512) == [2, 4])
    #expect(ImageUpscale(upscaler: .seedVR2("seedvr2_3b_q8p.ckpt"), scale: 4).segments(width: 512, height: 512) == [2, 4, ImageUpscale.maxScale])
  }

  @Test func serverScalesFollowItsLimit() {
    var mac = RemoteUpscalers()
    mac.kandinskyVSRPixelLimit = 1920 * 1088
    // 4× of 480 × 272 is 1920 × 1088: within its limit; 4× of 960 × 544 isn't.
    #expect(ClipUpscale.offeredScales(width: 480, height: 272, method: .kandinskyVSR, server: mac).contains(4))
    #expect(!ClipUpscale.offeredScales(width: 960, height: 544, method: .kandinskyVSR, server: mac).contains(4))
    #expect(ClipUpscale.seedVR2Models(modelFiles: ["seedvr2_3b_q8p.ckpt"], server: mac).isEmpty)
  }

  @MainActor @Test func isListedAsAJobTool() {
    let names = AgentTools.definitions.compactMap { $0["name"] as? String }
    #expect(names.contains("upscale"))
    #expect(Set(names).count == names.count)
    #expect(AgentTools.jobTools.contains("upscale"))
  }
}
