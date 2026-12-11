import Foundation
@preconcurrency import NNC

/// The job protocol between Atelier clients and a device with Compute turned on. A client keeps
/// the project and sends jobs; the server runs them on its own engine and holds each result until
/// the client has it.
nonisolated enum RemoteProtocol {
  /// Sent in hello; a server refuses a client on another version.
  static let version = 1
  static let serviceType = "_atelier._tcp"
  static let defaultPort: UInt16 = 7863
  /// The TLS identity of a connection that's pairing rather than a paired device's.
  static let pairIdentity = "pair"
  static let chunkSize = 1 << 20
  /// Larger uploads are refused.
  static let maxBlobSize = 1 << 30
  /// How long results nobody collected, and uploads nothing used, stay on the server.
  static let retention: TimeInterval = 7 * 24 * 60 * 60
  static let maxDeviceNameLength = 64
  /// What this copy can do beyond version 1, listed in its catalog so a client can tell an older
  /// server (which lists none) apart without refusing it outright.
  static let features = [
    maskFeature, schedulerFeature, comfySamplersFeature, referenceVideoFeature, selfRefineFeature,
    emptyPictureFeature, referenceVideoAudioFeature, ref2vaReferencesFeature, imageSolAttentionFeature,
    vaeFeature, keepUnchangedPixelsFeature,
  ]
  /// Runs a job's inpainting mask (`RemoteJobRequest.mask`). A server without it would ignore the
  /// mask and regenerate the whole frame.
  static let maskFeature = "mask"
  /// Runs a job's Scheduler (the settings' `scheduler`). A server without it would run the
  /// sampler's own schedule.
  static let schedulerFeature = "scheduler"
  /// Runs the ComfyUI samplers (DPM++ 2M SDE, Res Multistep, Heun, ER-SDE). A server without them
  /// reads their raw values as DPM++ 2M Karras and would run that instead.
  static let comfySamplersFeature = "comfy-samplers"
  /// Runs H3 Ref2VA with a reference video (`RemoteJobRequest.referenceVideo`). A server without
  /// it would ignore the frames and make a video without its reference.
  static let referenceVideoFeature = "reference-video"
  /// Runs a job's Self-Refine (the settings' `selfRefine…`). A server without it would run the job
  /// without refining.
  static let selfRefineFeature = "self-refine"
  /// Runs a job's Empty Picture (the settings' `emptyPictureSteps`, MiniMax H3 Image text to
  /// image). A server without it would run the job without it.
  static let emptyPictureFeature = "empty-picture"
  /// Runs H3 Ref2VA with a reference video and an audio file together (`<Video 1>` and
  /// `<Audio 1>`). A server without it refuses the pair (`ReferenceVideo.problem` used to), so the
  /// client says the server is too old before uploading anything.
  static let referenceVideoAudioFeature = "reference-video-audio"
  /// Runs H3 Ref2VA's references in request order: a reference clip's sound
  /// (`RemoteJobRequest.referenceSoundtrack`) and the moodboard's clips and audio files
  /// (`RemoteJobRequest.references`). A server without it would leave them out, so a client
  /// refuses such a job up front (`RemoteBackend.submit`).
  static let ref2vaReferencesFeature = "ref2va-references"
  /// Runs Sol attention for MiniMax H3 Image (the settings' `usesSolAttention…`). A server without
  /// it would run full attention and make another image.
  static let imageSolAttentionFeature = "image-sol-attention"
  /// Runs a job with another VAE (the settings' `autoencoder`) and lists what each model can use
  /// (the catalog's `vaes`). A server without it would decode with the model's own VAE, so a
  /// client refuses such a job up front (`RemoteBackend.submit`).
  static let vaeFeature = "vae"
  /// Runs Keep Unchanged Pixels (the settings' `keepUnchangedPixels`, `Snapback`) for any model
  /// when the job says so (`RemoteJobRequest.keepsUnchangedPixels`), and says it did on the result
  /// (`RemoteJobEvent.keptUnchangedPixels`). A server without it runs it for Ideogram 4.6 dev only,
  /// so the client applies it to the result for other models (`RemoteBackend.keepingUnchangedPixels`).
  static let keepUnchangedPixelsFeature = "keep-unchanged-pixels"
}

/// The VAE files some of a server's models can use (`VAEChoices.offer`), worked out there: models
/// whose VAEs are of one architecture and have the same own file share one.
nonisolated struct RemoteVAEOffer: Codable, Hashable, Sendable {
  /// The models it's for, by file.
  var models: [String]
  /// Their own VAE file; nil for models with none (HiDream O1).
  var modelDefault: String?
  var options: [Option]
  /// Why nothing can be picked (the models' own VAE is in none of the server's folders); nil
  /// from servers that predate it.
  var unavailableReason: String?

  struct Option: Codable, Hashable, Sendable {
    var file: String
    var name: String
    var decoderOnly: Bool
  }
}

nonisolated struct RemoteModelInfo: Codable, Hashable, Sendable {
  var file: String
  var name: String
  var version: String?
  /// What a client without the file needs to know about it.
  var traits: RemoteModelTraits?
}

/// What a server can upscale with.
nonisolated struct RemoteUpscalers: Codable, Hashable, Sendable {
  /// The FlashVSR+ variants it has, by raw value.
  var flashVSR: [FlashVSRFiles.Variant] = []
  var superResolution = false
  /// The ReCaVSR weights it has. Optional: older servers don't send it.
  var recaVSR: [ReCaVSRFiles.Weights]?
  /// The Kandinsky VSR weights it has. Optional: older servers don't send it.
  var kandinskyVSR: [UpscaleWeights]?
  /// The most output pixels a frame Kandinsky VSR makes there, from its memory
  /// (`ClipUpscale.kandinskyVSRPixelLimit`). Optional: older servers don't send it, and a client
  /// then sets no limit (the server checks its own when the job arrives).
  var kandinskyVSRPixelLimit: Int?
  /// The SeedVR2 models it has, by file. Optional: older servers don't send it, and don't take
  /// SeedVR2 video upscales.
  var seedVR2: [String]?
}

nonisolated struct RemoteLoRAInfo: Codable, Hashable, Sendable {
  var file: String
  var name: String
  var version: String
  var prefix: String
  var modifier: String
  /// Its entry's weight and range; absent from servers before they were sent.
  var weight: ModelLibrary.Weight?
  /// The other `ModelVersion` raw values it's listed for (`LoRAVersions`); absent from older
  /// servers, and when there are none.
  var alsoVersions: [String]?
  /// The Ideogram 4 version it was trained for (`LoRAVersions.trainedForKey`); absent from older
  /// servers, whose LoRAs then fit both, and when it fits both.
  var trainedFor: String?
}

/// A `GenerationEngine.Request` as it travels: images and audio by SHA-256 of what was uploaded.
/// What only the client's project means (parent and canvas steps, timeline placement) stays there.
nonisolated struct RemoteJobRequest: Codable, Hashable, Sendable {
  struct Reference: Codable, Hashable, Sendable {
    var hash: String
    var weight: Float
  }

  struct Audio: Codable, Hashable, Sendable {
    var hash: String
    var fileExtension: String
  }

  var model: String
  var prompt: String
  var negativePrompt: String
  var seed: UInt32
  /// Every setting, in the history sidecar's dump format.
  var settings: [String: JSONValue]
  /// The canvas as a PNG.
  var canvas: String?
  var canvasIsImported = false
  /// The canvas mask's codes as a PNG (`GenerationEngine.Request.mask`). Merging the result back
  /// into its image happens on the client, whose project holds it.
  var mask: String?
  /// Moodboard images as PNGs.
  var moodboard: [Reference] = []
  var audio: Audio?
  /// An upscale job: how, and its frames, as PNGs, or a clip of this device's the server still has.
  var upscale: ClipUpscale?
  var frames: [String] = []
  var sourceClip: UUID?
  /// H3 Ref2VA's reference video (`GenerationEngine.Request.referenceVideo`): one PNG per output
  /// frame, prepared at the output size; a frame held past the clip's end is the same upload.
  /// Absent from older clients.
  var referenceVideo: [String]?
  /// The reference video's sound, when it goes in with it (`ReferenceVideo.soundtrack`). Needs
  /// `RemoteProtocol.ref2vaReferencesFeature`.
  var referenceSoundtrack: Sound?
  /// H3 Ref2VA's moodboard references in board order (`GenerationEngine.Request.references`), when
  /// it holds clips or audio files: a picture is the next of `moodboard`. Needs
  /// `RemoteProtocol.ref2vaReferencesFeature`.
  var references: [BoardReference]?
  /// Keep Unchanged Pixels for this job, any model. Absent from older clients, whose settings have
  /// it on for every model though they run it for Ideogram 4.6 dev only: a server then keeps it for
  /// 4.6 only.
  var keepsUnchangedPixels: Bool?

  /// Sound as the engine takes it (PCM in [channels, samples] order at `sampleRate`), uploaded as
  /// its Float32 samples, little-endian, channel after channel (`RemoteSound`).
  struct Sound: Codable, Hashable, Sendable {
    var hash: String
    var channels: Int
    var samples: Int
    var sampleRate: Int
  }

  /// One of the moodboard's references: "picture", "clip" (its frames as `referenceVideo`'s are,
  /// and its sound when it goes in) or "audio" (a file, as `audio`).
  struct BoardReference: Codable, Hashable, Sendable {
    var kind: String
    var frames: [String]?
    var sound: Sound?
    var audio: Audio?
  }
}

/// A soundtrack as it travels (`RemoteJobRequest.Sound`): its samples as bytes, and back, checked.
nonisolated enum RemoteSound {
  /// The most seconds of a reference clip's sound a job may send: a reference clip's longest
  /// (`ReferenceVideo.maximumFrames` at 24 fps) and the second a client reads past it.
  static let maximumSeconds = Double(ReferenceVideo.maximumFrames) / 24 + 2

  /// `tensor`'s samples as bytes, with its channels and length; nil for a shape that isn't sound.
  static func encode(_ tensor: Tensor<Float>) -> (data: Data, channels: Int, samples: Int)? {
    guard tensor.shape.count == 2, (1...2).contains(tensor.shape[0]), tensor.shape[1] > 0 else { return nil }
    let data = tensor.withUnsafeBytes { Data($0.prefix(tensor.shape[0] * tensor.shape[1] * MemoryLayout<Float>.size)) }
    return (data, tensor.shape[0], tensor.shape[1])
  }

  /// The sound `data` holds as `sound` says, at `sampleRate` (the model's: anything else would
  /// reach it at the wrong speed), or nil when it doesn't hold up: one or two channels, at most
  /// `maximumSeconds`, exactly that many finite samples. It's from another device, so every
  /// number is checked before anything is made of it.
  static func decode(_ data: Data, as sound: RemoteJobRequest.Sound, sampleRate: Int) -> Tensor<Float>? {
    guard sound.sampleRate == sampleRate, sampleRate > 0, (1...2).contains(sound.channels), sound.samples > 0,
          Double(sound.samples) <= Double(sampleRate) * maximumSeconds,
          data.count == sound.channels * sound.samples * MemoryLayout<Float>.size
    else { return nil }
    var tensor = Tensor<Float>(.CPU, .WC(sound.channels, sound.samples))
    var finite = true
    tensor.withUnsafeMutableBytes { raw in
      let floats = raw.bindMemory(to: Float.self)
      data.withUnsafeBytes { source in
        for index in 0..<(sound.channels * sound.samples) {
          let bits = source.loadUnaligned(fromByteOffset: index * MemoryLayout<Float>.size, as: UInt32.self)
          let value = Float(bitPattern: UInt32(littleEndian: bits))
          if !value.isFinite { finite = false }
          floats[index] = value
        }
      }
    }
    return finite ? tensor : nil
  }
}

nonisolated enum RemoteJobState: String, Codable, Sendable {
  case queued, preparing, encodingText, encodingInputs, generating, decoding, postprocessing, cancelling
  /// Generated; being written out for download.
  case packing
  /// Waiting for the client to download it.
  case ready
  case failed, cancelled

  var isFinal: Bool { self == .ready || self == .failed || self == .cancelled }
}

nonisolated struct RemoteJobEvent: Codable, Hashable, Sendable {
  var jobID: UUID
  var state: RemoteJobState
  var step: Int?
  var totalSteps: Int?
  /// JPEGs: one for an image, one per latent frame for a video.
  var previews: [Data]?
  /// `ready`: the result's size and SHA-256, and whether it's a clip, kept a while after it's
  /// collected in case it's upscaled next.
  var resultSize: Int?
  var resultHash: String?
  var resultIsClip: Bool?
  /// `failed`: why.
  var message: String?
  /// `ready`, from servers with `RemoteProtocol.keepUnchangedPixelsFeature`: the result has Keep
  /// Unchanged Pixels as the job asked for it. Older servers apply it for Ideogram 4.6 dev only, and
  /// leave this out.
  var keptUnchangedPixels: Bool?
}

nonisolated enum RemoteMessage: Codable, Sendable {
  // Opening a connection. `proof` shows the sender holds the key for the identity it claims: TLS
  // only shows it holds some key on the server's list (`RemotePairing.proof`).
  case hello(version: Int, deviceID: UUID, deviceName: String, proof: Data)
  case welcome(version: Int, serverID: UUID, serverName: String)
  case pairRequest(version: Int, deviceID: UUID, deviceName: String, proof: Data, publicKey: Data)
  case pairGranted(serverID: UUID, serverName: String, publicKey: Data, sealedKey: Data)
  case refused(String)

  // What the server has.
  case catalogRequest
  /// `files`: every file name in the server's models folders, which offer refiners and upscalers.
  /// `features`: `RemoteProtocol.features`; nil from servers older than the list.
  /// `vaes`: what each model can use for VAE; nil from servers older than `RemoteProtocol.vaeFeature`.
  case catalog(
    models: [RemoteModelInfo], loras: [RemoteLoRAInfo], files: [String], upscalers: RemoteUpscalers,
    features: [String]? = nil, vaes: [RemoteVAEOffer]? = nil)
  case modelDefaultsRequest(model: String)
  case modelDefaults(settings: [String: JSONValue])
  case stylesRequest
  case styles([RemoteStyle])
  /// A style's thumbnail, as JPEG; nil for none.
  case styleThumbnailRequest(styleID: UUID)
  case styleThumbnail(Data?)
  /// What Open in Create needs: how the thumbnail was made, and its full-size image as PNG.
  case styleSourceRequest(styleID: UUID)
  case styleSource(ThumbnailSource?, image: Data?)

  // Uploads, by SHA-256. `partial` is how much of an interrupted upload the server has.
  case blobCheck(hashes: [String])
  case blobStatus(complete: [String], partial: [String: Int])
  case blobAck(hash: String, offset: Int)
  /// Whether the server still has a clip it made for this device.
  case clipCheck(jobID: UUID)
  case clipStatus(Bool)

  // Jobs. Only the device that submitted a job can see it.
  case submitJob(jobID: UUID, request: RemoteJobRequest)
  case jobAccepted(jobID: UUID)
  case jobEvent(RemoteJobEvent)
  /// Asks for the job's latest state again after reconnecting.
  case subscribe(jobID: UUID)
  case listJobs
  case jobs([RemoteJobEvent])
  case cancel(jobID: UUID)

  // The result, in chunks from any offset, so a dropped download picks up where it stopped.
  case resultRequest(jobID: UUID, offset: Int, length: Int)
  /// Client has the result; the server can delete it.
  case ackResult(jobID: UUID)

  case ok
  case failure(String)
}

/// A message, and the request it belongs to: a reply carries its request's id, and events none.
nonisolated struct RemoteEnvelope: Codable, Sendable {
  var requestID: UUID?
  var message: RemoteMessage
}

nonisolated struct RemoteChunkHeader: Codable, Hashable, Sendable {
  enum Kind: String, Codable, Sendable { case upload, result }

  var requestID: UUID
  var kind: Kind
  /// The blob's hash, or the job's id.
  var id: String
  var offset: Int
  var total: Int
}

/// One frame on the connection.
nonisolated enum RemoteFrame: Sendable {
  case message(RemoteEnvelope)
  case chunk(RemoteChunkHeader, Data)

  enum CodingError: Error { case malformed }

  func encoded() throws -> (kind: RemoteFrameKind, payload: Data) {
    switch self {
    case .message(let envelope):
      return (.message, try JSONEncoder().encode(envelope))
    case .chunk(let header, let bytes):
      let json = try JSONEncoder().encode(header)
      guard json.count <= Int(UInt16.max) else { throw CodingError.malformed }
      var payload = Data([UInt8(json.count >> 8), UInt8(json.count & 0xFF)])
      payload.append(json)
      payload.append(bytes)
      return (.chunk, payload)
    }
  }

  init(kind: RemoteFrameKind, payload: Data) throws {
    switch kind {
    case .message:
      self = .message(try JSONDecoder().decode(RemoteEnvelope.self, from: payload))
    case .chunk:
      let start = payload.startIndex
      guard payload.count >= 2 else { throw CodingError.malformed }
      let length = Int(payload[start]) << 8 | Int(payload[start + 1])
      guard payload.count >= 2 + length else { throw CodingError.malformed }
      let header = try JSONDecoder().decode(RemoteChunkHeader.self, from: payload[(start + 2)..<(start + 2 + length)])
      self = .chunk(header, Data(payload[(start + 2 + length)...]))
    }
  }
}

nonisolated enum RemoteError: LocalizedError, Equatable {
  /// The server turned this device's key down: it was removed there.
  case notPaired(server: String)
  case unreachable(server: String)
  case connectionLost
  case versionMismatch
  case wrongServer
  case unknownServer
  case wrongCode
  case pairingClosed
  case invalidPairingLink
  /// The server's answer.
  case server(String)
  case corruptResult
  /// Upscaling on a server comes with video jobs.
  case unsupported(String)

  var errorDescription: String? {
    switch self {
    case .notPaired(let server): "This device isn't paired with \(server) anymore. Pair it again in Settings ▸ Compute."
    case .unreachable(let server): "Couldn't reach \(server)."
    case .connectionLost: "The connection to the server was lost."
    case .versionMismatch: "This server runs a different version of Atelier. Update both to the same version."
    case .wrongServer: "A different server answered at this address."
    case .unknownServer: "That server isn't paired with this device."
    case .wrongCode: "The pairing code wasn't accepted. Check it, or make a new one on the server."
    case .pairingClosed: "The server isn't pairing right now. Choose Pair a Device… there and try again."
    case .invalidPairingLink: "That isn't an Atelier pairing link."
    case .server(let message): message
    case .corruptResult: "The result didn't arrive intact."
    case .unsupported(let what): "\(what) can't run on a server yet."
    }
  }
}
