@testable import Atelier
import CryptoKit
@preconcurrency import DataModels
@preconcurrency import Diffusion
import Foundation
@preconcurrency import LocalImageGenerator
@preconcurrency import ModelZoo
import Network
@preconcurrency import NNC
import Testing

struct RemoteFramingTests {
  @Test func headersRoundTrip() {
    let header = RemoteFrameHeader(kind: .chunk, length: 0x0102_0304)
    #expect(Array(header.encoded) == [2, 1, 2, 3, 4])
    #expect(RemoteFrameHeader(Array(header.encoded)) == header)
    #expect(RemoteFrameHeader(Array(RemoteFrameHeader(kind: .chunk, length: 0x0400_0001).encoded)) == nil, "over the size limit")
    let small = RemoteFrameHeader(kind: .message, length: 70000)
    #expect(RemoteFrameHeader(Array(small.encoded)) == small)
    #expect(RemoteFrameHeader([9, 0, 0, 0, 1]) == nil, "unknown kind")
    #expect(RemoteFrameHeader([1, 0, 0]) == nil, "too short")
  }

  @Test func messagesRoundTrip() throws {
    let id = UUID()
    let (kind, payload) = try RemoteFrame.message(RemoteEnvelope(requestID: id, message: .cancel(jobID: id))).encoded()
    #expect(kind == .message)
    guard case .message(let envelope) = try RemoteFrame(kind: kind, payload: payload),
          case .cancel(let job) = envelope.message
    else { Issue.record("wrong frame"); return }
    #expect(envelope.requestID == id && job == id)
  }

  @Test func chunksRoundTrip() throws {
    let header = RemoteChunkHeader(requestID: UUID(), kind: .upload, id: "abc", offset: 5, total: 10)
    let (kind, payload) = try RemoteFrame.chunk(header, Data([1, 2, 3])).encoded()
    #expect(kind == .chunk)
    guard case .chunk(let decoded, let bytes) = try RemoteFrame(kind: kind, payload: payload) else {
      Issue.record("wrong frame")
      return
    }
    #expect(decoded == header && bytes == Data([1, 2, 3]))
    #expect(throws: (any Error).self) { try RemoteFrame(kind: .chunk, payload: Data([0xFF])) }
    #expect(throws: (any Error).self) { try RemoteFrame(kind: .chunk, payload: Data([0xFF, 0xFF, 1])) }
  }

  /// Through a real connection (no TLS, which `--remote-check` covers): frames in both kinds, sent
  /// back to back, come out whole and in order.
  @Test func framesCrossAConnection() async throws {
    func parameters() -> NWParameters {
      let parameters = NWParameters.tcp
      parameters.defaultProtocolStack.applicationProtocols.insert(
        NWProtocolFramer.Options(definition: RemoteFramer.definition), at: 0)
      return parameters
    }
    let listener = try NWListener(using: parameters(), on: .any)
    let received = AsyncStream<RemoteConnection>.makeStream()
    listener.newConnectionHandler = { connection in
      let remote = RemoteConnection(connection)
      remote.startAccepted()
      received.continuation.yield(remote)
    }
    let ready = AsyncStream<UInt16>.makeStream()
    listener.stateUpdateHandler = { state in
      if case .ready = state, let port = listener.port { ready.continuation.yield(port.rawValue) }
    }
    listener.start(queue: .global())
    defer { listener.cancel() }
    var ports = ready.stream.makeAsyncIterator()
    let port = try #require(await ports.next())
    let client = RemoteConnection(NWConnection(host: "127.0.0.1", port: try #require(NWEndpoint.Port(rawValue: port)), using: parameters()))
    defer { client.cancel() }
    try await client.start()
    var connections = received.stream.makeAsyncIterator()
    let server = try #require(await connections.next())

    let job = UUID()
    let big = Data((0..<(3 << 20)).map { UInt8($0 & 0xFF) })
    let header = RemoteChunkHeader(requestID: job, kind: .result, id: "x", offset: 0, total: big.count)
    client.sendNow(.message(RemoteEnvelope(message: .ackResult(jobID: job))))
    client.sendNow(.chunk(header, big))
    client.sendNow(.message(RemoteEnvelope(message: .ok)))

    guard case .message(let first) = try await server.receive(), case .ackResult(let id) = first.message else {
      Issue.record("wrong first frame")
      return
    }
    #expect(id == job)
    guard case .chunk(let second, let bytes) = try await server.receive() else {
      Issue.record("wrong second frame")
      return
    }
    #expect(second == header && bytes == big)
    guard case .message(let third) = try await server.receive(), case .ok = third.message else {
      Issue.record("wrong third frame")
      return
    }
  }
}

struct RemotePairingTests {
  @Test func codesUseCrockfordAlphabet() {
    let codes = (0..<200).map { _ in RemotePairing.newCode() }
    for code in codes {
      #expect(code.count == 10)
      #expect(code.allSatisfy { RemotePairing.alphabet.contains($0) })
      #expect(!code.contains { "ILOU".contains($0) })
      #expect(RemotePairing.normalizedCode(code) == code)
    }
    #expect(Set(codes).count == codes.count)
  }

  @Test func typedCodesAreForgiving() {
    #expect(RemotePairing.normalizedCode("abcde-fghjk") == "ABCDEFGHJK")
    #expect(RemotePairing.normalizedCode(" o1il0 23456 ") == "01110" + "23456")
    #expect(RemotePairing.normalizedCode("ABCDE") == nil, "too short")
    #expect(RemotePairing.normalizedCode("ABCDEFGHJKM") == nil, "too long")
    #expect(RemotePairing.normalizedCode("ABCDEFGHJU") == nil, "U isn't in the alphabet")
  }

  @Test func linksReadBack() {
    let id = UUID()
    let link = RemotePairingLink(
      addresses: [
        RemoteAddress(host: "vimes.tail1234.ts.net", port: 7863), RemoteAddress(host: "100.100.1.2", port: 7863),
        RemoteAddress(host: "fd7a:115c:a1e0::1", port: 7863),
      ],
      serverID: id, secret: "ABCDE12345")
    #expect(link.text.hasPrefix("atelier-pair://vimes.tail1234.ts.net:7863?id=\(id.uuidString)&s=ABCDE12345&a="))
    #expect(RemotePairingLink(link.text) == link)
  }

  @Test func ipv6HostsAndDefaultPortsParse() throws {
    let id = UUID()
    let v6 = try #require(RemotePairingLink("atelier-pair://[fd7a:115c:a1e0::1]:9000?id=\(id)&s=ABCDE12345"))
    #expect(v6.addresses == [RemoteAddress(host: "fd7a:115c:a1e0::1", port: 9000)])
    #expect(v6.text.contains("[fd7a:115c:a1e0::1]:9000"))
    let bare = try #require(RemotePairingLink("atelier-pair://mac.local?id=\(id)&s=abcde-12345&a=10.0.0.2,10.0.0.3:99"))
    #expect(bare.addresses.map(\.port) == [7863, 7863, 99])
    #expect(bare.secret == "ABCDE12345")
  }

  @Test func badLinksAreRefused() {
    let id = UUID()
    #expect(RemotePairingLink("https://mac.local:1?id=\(id)&s=ABCDE12345") == nil, "scheme")
    #expect(RemotePairingLink("atelier-pair://mac.local?s=ABCDE12345") == nil, "no id")
    #expect(RemotePairingLink("atelier-pair://mac.local?id=nope&s=ABCDE12345") == nil, "bad id")
    #expect(RemotePairingLink("atelier-pair://mac.local?id=\(id)") == nil, "no secret")
    #expect(RemotePairingLink("atelier-pair://mac.local?id=\(id)&s=short") == nil, "bad secret")
    #expect(RemotePairingLink("") == nil)
  }

  @Test func addressesParse() {
    #expect(RemoteAddress("mac.local") == RemoteAddress(host: "mac.local", port: 7863))
    #expect(RemoteAddress("mac.local:99") == RemoteAddress(host: "mac.local", port: 99))
    #expect(RemoteAddress("[::1]:99") == RemoteAddress(host: "::1", port: 99))
    #expect(RemoteAddress("fd7a::1") == RemoteAddress(host: "fd7a::1", port: 7863))
    #expect(RemoteAddress("mac.local:0") == nil)
    #expect(RemoteAddress("mac.local:port") == nil)
    #expect(RemoteAddress("  ") == nil)
    #expect(RemoteAddress("has space") == nil)
  }

  @Test func routesPreferTheLocalNetwork() {
    let addresses = ["100.100.1.2", "vimes.tail1234.ts.net", "192.168.1.5", "vimes.local", "example.com"]
    let ranks = addresses.compactMap { RemoteAddress($0)?.routeRank }
    #expect(ranks == [2, 1, 0, 0, 3])
  }

  @Test func theDeviceKeyCrossesSealed() throws {
    let deviceKey = RemotePairing.newDeviceKey()
    #expect(deviceKey.count == 32)
    let client = Curve25519.KeyAgreement.PrivateKey()
    let sealed = try RemotePairing.seal(deviceKey: deviceKey, clientKey: client.publicKey.rawRepresentation, code: "ABCDE12345")
    #expect(!sealed.sealed.isEmpty && sealed.sealed.range(of: deviceKey) == nil)
    #expect(try RemotePairing.open(sealed: sealed.sealed, serverKey: sealed.publicKey, privateKey: client, code: "ABCDE12345") == deviceKey)
    // The code alone doesn't open it: someone without the client's private key can't.
    let eavesdropper = Curve25519.KeyAgreement.PrivateKey()
    #expect(throws: (any Error).self) {
      try RemotePairing.open(sealed: sealed.sealed, serverKey: sealed.publicKey, privateKey: eavesdropper, code: "ABCDE12345")
    }
  }

  @Test func proofsBindKeyAndDevice() {
    let key = RemotePairing.newDeviceKey()
    let device = UUID()
    let proof = RemotePairing.proof(key: key, deviceID: device, purpose: "hello")
    #expect(RemotePairing.isValidProof(proof, key: key, deviceID: device, purpose: "hello"))
    #expect(!RemotePairing.isValidProof(proof, key: key, deviceID: UUID(), purpose: "hello"))
    #expect(!RemotePairing.isValidProof(proof, key: RemotePairing.newDeviceKey(), deviceID: device, purpose: "hello"))
    #expect(!RemotePairing.isValidProof(proof, key: key, deviceID: device, purpose: "pair"))
  }
}

struct RemoteFilterTests {
  func allowed(_ filter: RemoteAddressFilter, _ address: String) -> Bool { filter.allows(RemoteIP(address)) }

  @Test(arguments: [
    "100.64.0.0", "100.100.100.100", "100.127.255.255", "fd7a:115c:a1e0::1", "fd7a:115c:a1e0:ffff::1", "::ffff:100.64.0.1",
  ])
  func tailscaleAddresses(_ address: String) {
    #expect(allowed(.tailscale, address))
    #expect(allowed(.tailscaleAndLocal, address))
    #expect(allowed(.any, address))
  }

  @Test(arguments: ["10.0.0.1", "172.16.0.1", "172.31.255.255", "192.168.1.1", "169.254.1.1", "127.0.0.1", "::1", "fe80::1", "fe80::1%en0", "fc00::1", "fd00::1", "fd7a:115c:a1e1::1", "::ffff:192.168.1.1"])
  func localAddresses(_ address: String) {
    #expect(!allowed(.tailscale, address))
    #expect(allowed(.tailscaleAndLocal, address))
    #expect(allowed(.any, address))
  }

  @Test(arguments: ["100.63.255.255", "100.128.0.0", "8.8.8.8", "172.15.0.1", "172.32.0.1", "192.167.1.1", "2001:4860:4860::8888", "::ffff:8.8.8.8"])
  func publicAddresses(_ address: String) {
    #expect(!allowed(.tailscale, address))
    #expect(!allowed(.tailscaleAndLocal, address))
    #expect(allowed(.any, address))
  }

  @Test func onlyAnyAllowsWhatIsNotAnAddress() {
    #expect(RemoteIP("mac.local") == nil)
    #expect(!RemoteAddressFilter.tailscale.allows(nil))
    #expect(!RemoteAddressFilter.tailscaleAndLocal.allows(nil))
    #expect(RemoteAddressFilter.any.allows(nil))
  }
}

struct RemoteStoreTests {
  /// The real Keychain, under a service of its own that's removed again.
  @Test func theKeychainKeepsLists() {
    let store = KeychainSecretStore(service: "Atelier Compute Tests \(UUID())")
    let account = RemoteAccounts.servers
    defer { store.save(nil, account: account) }
    #expect(store.load(account) == nil)
    let server = RemoteServerRecord(id: UUID(), name: "Vimes", addresses: [RemoteAddress(host: "100.100.1.2", port: 7863)], key: RemotePairing.newDeviceKey())
    store.saveList([server], account: account)
    #expect(store.loadList(account) == [server])
    var renamed = server
    renamed.name = "Crowley"
    store.saveList([renamed, server], account: account)
    #expect(store.loadList(account) == [renamed, server], "saving again replaces it")
    store.save(nil, account: account)
    #expect(store.load(account) == nil)
  }

  @Test func resultsSurviveTheirFile() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "atelier-tests-\(UUID())", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: folder) }
    var frame = Tensor<FloatType>(.CPU, .NHWC(1, 2, 2, 3))
    for y in 0..<2 {
      for x in 0..<2 {
        for c in 0..<3 { frame[0, y, x, c] = FloatType(Float(y + x + c) / 8) }
      }
    }
    var audio = Tensor<Float>(.CPU, .NC(2, 4))
    for c in 0..<2 {
      for i in 0..<4 { audio[c, i] = Float(c + i) / 10 }
    }
    let output = GenerationEngine.Output(frames: [frame, frame], audio: audio, audioSampleRate: 44100, framesPerSecond: 24, audioInput: nil)
    let url = folder.appending(path: "job.result")
    let written = try await RemoteResultFile.write(output, to: url)
    let data = try Data(contentsOf: url)
    #expect(written.size == data.count)
    #expect(written.hash == SHA256.hash(data: data).hexString)
    let read = try await RemoteResultFile.read(url)
    #expect(read.frames.count == 2)
    #expect(try read.frames.frame(1)[0, 1, 1, 2] == frame[0, 1, 1, 2])
    #expect(read.audio?[1, 3] == audio[1, 3])
    #expect(read.audioSampleRate == 44100 && read.framesPerSecond == 24 && read.audioInput == nil)
    try Data("not a result".utf8).write(to: url)
    await #expect(throws: RemoteError.corruptResult) { try await RemoteResultFile.read(url) }
  }

  @Test func uploadsResumeAndAreChecked() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "atelier-tests-\(UUID())", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = RemoteJobStore(root: folder)
    let device = UUID()
    let blob = RemoteBlob(Data(repeating: 7, count: 10))
    let first = blob.data.prefix(4)
    #expect(try await store.appendBlob(device: device, hash: blob.hash, offset: 0, total: 10, bytes: Data(first)) == 4)
    let status = await store.blobStatus(device: device, hashes: [blob.hash])
    #expect(status.partial[blob.hash] == 4 && status.complete.isEmpty)
    // A chunk at the wrong offset isn't written, and the answer says where to go on.
    #expect(try await store.appendBlob(device: device, hash: blob.hash, offset: 8, total: 10, bytes: Data([7, 7])) == 4)
    #expect(try await store.appendBlob(device: device, hash: blob.hash, offset: 4, total: 10, bytes: Data(blob.data.dropFirst(4))) == 10)
    #expect(await store.blobStatus(device: device, hashes: [blob.hash]).complete == [blob.hash])
    #expect(await store.blobURL(device: device, hash: blob.hash) != nil)
    // Another device can't tell this one uploaded it.
    #expect(await store.blobStatus(device: UUID(), hashes: [blob.hash]).complete.isEmpty)
    // Damaged uploads, oversized ones, and names that aren't hashes are refused.
    let other = RemoteBlob(Data([1, 2, 3]))
    await #expect(throws: RemoteError.self) {
      try await store.appendBlob(device: device, hash: other.hash, offset: 0, total: 3, bytes: Data([9, 9, 9]))
    }
    #expect(await store.blobStatus(device: device, hashes: [other.hash]).partial.isEmpty)
    await #expect(throws: RemoteError.self) {
      try await store.appendBlob(device: device, hash: other.hash, offset: 0, total: RemoteProtocol.maxBlobSize + 1, bytes: Data([1]))
    }
    await #expect(throws: RemoteError.self) {
      try await store.appendBlob(device: device, hash: "../../evil", offset: 0, total: 1, bytes: Data([1]))
    }
  }

  @Test func jobsBelongToTheirDevice() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "atelier-tests-\(UUID())", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = RemoteJobStore(root: folder)
    let (mine, theirs, job) = (UUID(), UUID(), UUID())
    #expect(try await store.registerJob(job, device: mine))
    #expect(try await !store.registerJob(job, device: mine), "sending it again leaves the one taken")
    await #expect(throws: RemoteError.self) { try await store.registerJob(job, device: theirs) }
    #expect(await store.latestEvent(of: job, device: mine)?.state == .queued)
    #expect(await store.latestEvent(of: job, device: theirs) == nil)
    #expect(await store.events(device: theirs).isEmpty)
    await store.acknowledge(job: job, device: theirs)
    #expect(await store.events(device: mine).count == 1, "another device's ack does nothing")
    // Previews aren't kept, and a job that ended stays ended.
    await store.post(RemoteJobEvent(jobID: job, state: .generating, step: 1, totalSteps: 2, previews: [Data([1])]))
    #expect(await store.latestEvent(of: job, device: mine)?.previews == nil)
    await store.post(RemoteJobEvent(jobID: job, state: .cancelled))
    await store.post(RemoteJobEvent(jobID: job, state: .generating, step: 2, totalSteps: 2))
    #expect(await store.latestEvent(of: job, device: mine)?.state == .cancelled)
  }

  @Test func oldJobsArePurgedAndUnfinishedOnesFail() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "atelier-tests-\(UUID())", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: folder) }
    let device = UUID()
    let (old, recent, running) = (UUID(), UUID(), UUID())
    do {
      let store = RemoteJobStore(root: folder)
      for job in [old, recent] {
        _ = try await store.registerJob(job, device: device)
        await store.post(RemoteJobEvent(jobID: job, state: .cancelled))
      }
      _ = try await store.registerJob(running, device: device)
    }
    // Reopened, as after a relaunch: the job that was running can't finish now.
    let store = RemoteJobStore(root: folder)
    #expect(await store.latestEvent(of: running, device: device)?.state == .failed)
    await store.purge(now: Date().addingTimeInterval(RemoteProtocol.retention + 60))
    #expect(await store.events(device: device).isEmpty)
    #expect(RemoteProtocol.retention == 7 * 24 * 60 * 60)
  }
}

struct RemoteClientJobsTests {
  @Test func keptJobsComeBackUntilRemoved() throws {
    try withTestFolder { folder in
      let jobs = RemoteClientJobs(folder: folder)
      #expect(jobs.all().isEmpty)
      let record = RemoteClientJob(
        jobID: UUID(), serverID: UUID(), project: "P", model: "m.ckpt", prompt: "p", negativePrompt: "n", seed: 3,
        settings: ["steps": .number(4)], parentTensorId: 9, hasCanvas: true, canvasTensorId: 8,
        moodboardWeights: [0.5], placement: nil)
      try JSONEncoder().encode(record).write(to: folder.appending(path: "\(record.jobID.uuidString).json"))
      try #require(ImageTensor.png(smallImage())).write(to: folder.appending(path: "\(record.jobID.uuidString)-canvas.png"))
      try #require(ImageTensor.png(smallImage())).write(to: folder.appending(path: "\(record.jobID.uuidString)-moodboard-0.png"))
      #expect(jobs.all() == [record])
      #expect(jobs.canvas(of: record)?.width == 4)
      #expect(jobs.moodboard(of: record).map(\.weight) == [0.5])
      let other = RemoteClientJob(jobID: UUID(), serverID: UUID(), project: "P", model: "m", prompt: "", negativePrompt: "", seed: 0, settings: [:])
      #expect(jobs.canvas(of: other) == nil, "no canvas was sent")
      jobs.remove(record.jobID)
      #expect(jobs.all().isEmpty)
      #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty, "its images go too")
    }
  }

  func record(_ project: String) -> RemoteClientJob {
    RemoteClientJob(jobID: UUID(), serverID: UUID(), project: project, model: "m", prompt: "", negativePrompt: "", seed: 0, settings: [:])
  }

  /// A rename relabels the project's sent jobs and the clips they made; others stay.
  @Test func aRenameRelabelsJobsAndClips() throws {
    try withTestFolder { folder in
      let jobs = RemoteClientJobs(folder: folder.appending(path: "ClientJobs", directoryHint: .isDirectory))
      try FileManager.default.createDirectory(at: jobs.folder, withIntermediateDirectories: true)
      let a = record("A"), b = record("B")
      for job in [a, b] { try JSONEncoder().encode(job).write(to: jobs.folder.appending(path: "\(job.jobID.uuidString).json")) }
      let server = UUID()
      jobs.rememberClip(tensorId: 5, project: "A", server: server, job: a.jobID)
      jobs.rememberClip(tensorId: 6, project: "B", server: server, job: b.jobID)
      jobs.renameProject(from: "A", to: "A2")
      #expect(Set(jobs.all().map(\.project)) == ["A2", "B"])
      #expect(jobs.clip(tensorId: 5, project: "A2", server: server) == a.jobID && jobs.clip(tensorId: 5, project: "A", server: server) == nil)
      #expect(jobs.clip(tensorId: 6, project: "B", server: server) == b.jobID)
    }
  }

  /// Deleting a project forgets its sent jobs and clips; others stay.
  @Test func removingAProjectForgetsOnlyItsJobsAndClips() throws {
    try withTestFolder { folder in
      let jobs = RemoteClientJobs(folder: folder.appending(path: "ClientJobs", directoryHint: .isDirectory))
      try FileManager.default.createDirectory(at: jobs.folder, withIntermediateDirectories: true)
      let a = record("A"), b = record("B")
      for job in [a, b] { try JSONEncoder().encode(job).write(to: jobs.folder.appending(path: "\(job.jobID.uuidString).json")) }
      let server = UUID()
      jobs.rememberClip(tensorId: 5, project: "A", server: server, job: a.jobID)
      jobs.rememberClip(tensorId: 6, project: "B", server: server, job: b.jobID)
      jobs.remove(project: "A")
      #expect(jobs.all() == [b])
      #expect(jobs.clip(tensorId: 5, project: "A", server: server) == nil && jobs.clip(tensorId: 6, project: "B", server: server) == b.jobID)
    }
  }
}

/// A job's reference video as it travels (`RemoteJobRequest.referenceVideo`) and as a sent job
/// keeps it (`RemoteClientJob.referenceTensorId`).
@Suite(.tags(.smoke))
struct RemoteReferenceVideoTests {
  @Test func aRequestFromAnOlderClientHasNoReferenceVideo() throws {
    let old = #"{"model":"m.ckpt","prompt":"p","negativePrompt":"","seed":1,"settings":{},"canvasIsImported":false,"moodboard":[],"frames":[]}"#
    let request = try JSONDecoder().decode(RemoteJobRequest.self, from: Data(old.utf8))
    #expect(request.referenceVideo == nil)
  }

  @Test func aReferenceVideoRoundTrips() throws {
    var request = RemoteJobRequest(model: "m.ckpt", prompt: "p", negativePrompt: "", seed: 1, settings: [:])
    request.referenceVideo = ["a", "b", "b"]
    let decoded = try JSONDecoder().decode(RemoteJobRequest.self, from: JSONEncoder().encode(request))
    #expect(decoded == request)
    #expect(decoded.referenceVideo == ["a", "b", "b"])
  }

  @Test func aKeptJobKeepsItsReferenceClip() throws {
    var record = RemoteClientJob(jobID: UUID(), serverID: UUID(), project: "P", model: "m", prompt: "", negativePrompt: "", seed: 0, settings: [:])
    let older = try JSONDecoder().decode(RemoteClientJob.self, from: JSONEncoder().encode(record))
    #expect(older.referenceTensorId == nil)
    record.referenceTensorId = 7
    #expect(try JSONDecoder().decode(RemoteClientJob.self, from: JSONEncoder().encode(record)).referenceTensorId == 7)
  }

  @Test func serversSayTheyTakeReferenceVideos() {
    #expect(RemoteProtocol.features.contains(RemoteProtocol.referenceVideoFeature))
    #expect(RemoteProtocol.features.contains(RemoteProtocol.ref2vaReferencesFeature))
    #expect(RemoteProtocol.features.contains(RemoteProtocol.referenceVideoAudioFeature))
    #expect(RemoteProtocol.referenceVideoAudioFeature == "reference-video-audio")
  }

  /// A server lists what each model can use for VAE; one that predates it sends none, and its
  /// models then offer nothing, with the reason.
  @Test func serversListTheirVAEs() throws {
    #expect(RemoteProtocol.features.contains(RemoteProtocol.vaeFeature))
    let offer = RemoteVAEOffer(
      models: ["krea.ckpt", "qwen.ckpt"], modelDefault: "qwen_image_vae_f16.ckpt",
      options: [.init(file: "texture_vae_f16.ckpt", name: "texture_vae_f16", decoderOnly: true)])
    let upscalers = RemoteUpscalers()
    let missing = RemoteVAEOffer(
      models: ["gone.ckpt"], modelDefault: "gone_vae_f16.ckpt", options: [],
      unavailableReason: "Gone's own VAE, gone_vae_f16, isn't in any models folder, so it can't run, with that VAE or another.")
    for vaes in [[offer, RemoteVAEOffer(models: ["o1.ckpt"], modelDefault: nil, options: []), missing], nil] {
      let message = RemoteMessage.catalog(models: [], loras: [], files: [], upscalers: upscalers, features: ["vae"], vaes: vaes)
      let decoded = try JSONDecoder().decode(RemoteMessage.self, from: JSONEncoder().encode(message))
      guard case .catalog(_, _, _, _, _, let back) = decoded else {
        Issue.record("not a catalog")
        continue
      }
      #expect(back == vaes)
    }
    let krea = VAEChoices.offer(for: "krea.ckpt", serverOffers: [offer], serverName: "Studio")
    #expect(krea.modelDefault == "qwen_image_vae_f16.ckpt")
    #expect(krea.options == [VAEChoices.Option(file: "texture_vae_f16.ckpt", name: "texture_vae_f16", decoderOnly: true)])
    #expect(krea.unavailableReason == nil)
    #expect(VAEChoices.offer(for: "o1.ckpt", serverOffers: [offer, RemoteVAEOffer(models: ["o1.ckpt"], modelDefault: nil, options: [])], serverName: "Studio") == .none)
    // A model the catalog doesn't cover yet isn't one without a VAE.
    #expect(VAEChoices.offer(for: "new.ckpt", serverOffers: [offer], serverName: "Studio").unavailableReason?.hasPrefix("Studio hasn't listed") == true)
    #expect(try VAEChoices.offer(for: "gone.ckpt", serverOffers: [offer, missing], serverName: "Studio").unavailableReason == "On Studio: " + #require(missing.unavailableReason))
    // Catalogs from servers that predate the reason still decode.
    let older = try JSONDecoder().decode(RemoteVAEOffer.self, from: Data(#"{"models":["krea.ckpt"],"modelDefault":"qwen_image_vae_f16.ckpt","options":[]}"#.utf8))
    #expect(older.unavailableReason == nil)
    let old = VAEChoices.offer(for: "krea.ckpt", serverOffers: nil, serverName: "Studio")
    #expect(old.options.isEmpty)
    #expect(old.unavailableReason?.hasPrefix("Studio's Atelier is too old") == true)
  }

  /// A reference clip's sound, and the moodboard's clips and audio files, need a server that takes
  /// H3 Ref2VA's references in request order: servers list it now, and a client asks for it only
  /// for a job that sends them (an older server's job is refused up front, `RemoteBackend.submit`).
  @MainActor @Test func ref2vaReferencesNeedTheFeature() async throws {
    #expect(RemoteProtocol.ref2vaReferencesFeature == "ref2va-references")
    #expect(RemoteProtocol.features.contains(RemoteProtocol.ref2vaReferencesFeature))
    let configuration = try await RemoteBackend.blankConfiguration(for: "remote-ref2va-tests.ckpt")
    var request = GenerationEngine.Request(model: "m.ckpt", prompt: "p", negativePrompt: "", seed: 1, configuration: configuration)
    #expect(!RemoteBackend.sendsRef2VAReferences(request))
    // A clip without its sound goes as before, to any server with reference videos.
    request.referenceVideo = ReferenceVideo(sourceTensorId: 3, project: "P")
    #expect(!RemoteBackend.sendsRef2VAReferences(request))
    request.referenceVideo?.soundtrack = Tensor<Float>(Array(repeating: 0, count: 4), .CPU, .NC(1, 4))
    #expect(RemoteBackend.sendsRef2VAReferences(request))
    request.referenceVideo = nil
    request.references = [.picture, .audio(URL(fileURLWithPath: "/tmp/a.wav"), name: "a.wav")]
    #expect(RemoteBackend.sendsRef2VAReferences(request))
  }

  /// The references as they travel: a request with them round-trips, and one from an older
  /// client, without them, reads as none.
  @Test func referencesRoundTrip() throws {
    var request = RemoteJobRequest(model: "m.ckpt", prompt: "p", negativePrompt: "", seed: 1, settings: [:])
    request.referenceVideo = Array(repeating: "f", count: 22)
    request.referenceSoundtrack = RemoteJobRequest.Sound(hash: "s", channels: 2, samples: 100, sampleRate: 32_000)
    request.references = [
      .init(kind: "picture"), .init(kind: "clip", frames: ["a", "b"], sound: request.referenceSoundtrack),
      .init(kind: "audio", audio: .init(hash: "x", fileExtension: "wav")),
    ]
    let decoded = try JSONDecoder().decode(RemoteJobRequest.self, from: JSONEncoder().encode(request))
    #expect(decoded == request)
    let old = #"{"model":"m.ckpt","prompt":"p","negativePrompt":"","seed":1,"settings":{},"canvasIsImported":false,"moodboard":[],"frames":[]}"#
    let older = try JSONDecoder().decode(RemoteJobRequest.self, from: Data(old.utf8))
    #expect(older.references == nil && older.referenceSoundtrack == nil)
  }

  /// A clip's sound as it travels: its samples and back; from another device, anything that
  /// isn't sound at the model's rate, within bounds, is refused.
  @Test func soundsAreCheckedAsTheyArrive() throws {
    var samples = Tensor<Float>(.CPU, .WC(2, 50))
    for channel in 0..<2 { for index in 0..<50 { samples[channel, index] = Float(channel * 100 + index) / 7 } }
    let encoded = try #require(RemoteSound.encode(samples))
    let sound = RemoteJobRequest.Sound(hash: "h", channels: encoded.channels, samples: encoded.samples, sampleRate: 32_000)
    let decoded = try #require(RemoteSound.decode(encoded.data, as: sound, sampleRate: 32_000))
    #expect(decoded.shape == [2, 50] && decoded[1, 49] == samples[1, 49] && decoded[0, 3] == samples[0, 3])
    var other = sound
    #expect(RemoteSound.decode(encoded.data, as: sound, sampleRate: 48_000) == nil, "another rate")
    other.channels = 3
    #expect(RemoteSound.decode(encoded.data, as: other, sampleRate: 32_000) == nil)
    other = sound
    other.samples = 51
    #expect(RemoteSound.decode(encoded.data, as: other, sampleRate: 32_000) == nil, "a size that doesn't match")
    other.samples = Int.max / 8
    #expect(RemoteSound.decode(encoded.data, as: other, sampleRate: 32_000) == nil, "past the longest")
    other.samples = -1
    #expect(RemoteSound.decode(encoded.data, as: other, sampleRate: 32_000) == nil)
    var nan = encoded.data
    nan.replaceSubrange(0..<4, with: withUnsafeBytes(of: Float.nan.bitPattern.littleEndian) { Data($0) })
    #expect(RemoteSound.decode(nan, as: sound, sampleRate: 32_000) == nil, "not a number")
    #expect(RemoteSound.encode(Tensor<Float>(.CPU, .WC(3, 4))) == nil)
  }

  /// A device's references are bounded before anything is decoded (`RemoteServer.referencesProblem`):
  /// Ref2VA's counts, whole clips no longer than the video, known kinds with what they need, and
  /// as many pictures as moodboard images.
  @Test func aServerBoundsADevicesReferences() throws {
    let ref2va = "check_only_h3_ref2va_\(UUID().uuidString).ckpt"
    let fl2va = "check_only_h3_fl2va_\(UUID().uuidString).ckpt"
    RemoteModelTraits.remember(
      models: [
        ref2va: RemoteModelTraits(version: "minimax_h3", modifier: "ref2va", framesPerSecond: 24, audioSampleRate: 32_000),
        fl2va: RemoteModelTraits(version: "minimax_h3", modifier: "fl2va", framesPerSecond: 24, audioSampleRate: 32_000),
      ],
      loras: [:])
    let video = try #require(VideoModel(model: ref2va))
    try #require(video.takesReferences)
    func problem(_ build: (inout RemoteJobRequest) -> Void, video: VideoModel? = video) -> String? {
      var request = RemoteJobRequest(model: "minimax_h3_ref2va_i8x.ckpt", prompt: "p", negativePrompt: "", seed: 1, settings: [:])
      build(&request)
      return RemoteServer.referencesProblem(request, video: video, numFrames: 73)
    }
    let clip = RemoteJobRequest.BoardReference(kind: "clip", frames: Array(repeating: "f", count: 22))
    let audio = RemoteJobRequest.BoardReference(kind: "audio", audio: .init(hash: "a", fileExtension: "wav"))
    let sound = RemoteJobRequest.Sound(hash: "s", channels: 1, samples: 10, sampleRate: 32_000)
    #expect(problem { _ in } == nil)
    #expect(problem { $0.references = [clip, clip, audio] } == nil)
    #expect(problem { $0.references = [clip, clip, audio]; $0.referenceVideo = Array(repeating: "f", count: 22) } == nil)
    #expect(problem { $0.references = [clip, clip, clip]; $0.referenceVideo = Array(repeating: "f", count: 22) } != nil, "four clips")
    #expect(problem { $0.references = [audio, audio, audio]; $0.audio = .init(hash: "b", fileExtension: "wav") } != nil, "four audio files")
    #expect(problem { $0.references = [.init(kind: "clip", frames: Array(repeating: "f", count: 23))] } != nil, "not 17 n + 5")
    #expect(problem { $0.references = [.init(kind: "clip", frames: Array(repeating: "f", count: 90))] } != nil, "longer than the video")
    #expect(problem { $0.references = [.init(kind: "clip")] } != nil, "a clip without frames")
    #expect(problem { $0.references = [.init(kind: "audio")] } != nil, "an audio file that didn't come")
    #expect(problem { $0.references = [.init(kind: "macro")] } != nil, "an unknown kind")
    #expect(problem { $0.references = [.init(kind: "picture"), audio] } != nil, "a picture without a moodboard image")
    #expect(problem { $0.references = Array(repeating: .init(kind: "picture"), count: 13) } != nil, "more than 12 files")
    #expect(problem { $0.referenceSoundtrack = sound } != nil, "a sound without its clip")
    #expect(problem({ $0.references = [audio] }, video: VideoModel(model: fl2va)) != nil, "another model")
  }

  @Test func serversSayTheyRunEmptyPicture() {
    #expect(RemoteProtocol.features.contains(RemoteProtocol.emptyPictureFeature))
    #expect(RemoteProtocol.emptyPictureFeature == "empty-picture")
  }

  /// Servers list Self-Refine; a client asks for it only when the job would refine something.
  @Test func selfRefineNeedsTheFeatureOnlyWhenItRefines() throws {
    #expect(RemoteProtocol.features.contains(RemoteProtocol.selfRefineFeature))
    #expect(RemoteProtocol.selfRefineFeature == "self-refine")
    let on = try #require(SelfRefine.Configuration(start: 2, end: 4, substeps: 3, threshold: 0.03, perturb: 1))
    func refines(
      _ selfRefine: SelfRefine.Configuration? = on, steps: Int = 6, sampler: DataModels.SamplerType = .dDIMTrailing,
      version: ModelVersion = .minimaxH3Image, teaCache: Bool = false
    ) -> Bool {
      RemoteBackend.refines(selfRefine, steps: steps, sampler: sampler, version: version, teaCache: teaCache)
    }
    #expect(refines())
    #expect(refines(sampler: .heun, version: .zImage))
    #expect(refines(version: .cosmos2_5_2b))
    #expect(refines(version: .flux1))
    // Nothing the engine would ignore asks for the feature: off, past the steps, a sampler without
    // sub-steps, a video model, SeedVR2, Stable Cascade, TeaCache on a model that has it.
    #expect(!refines(nil))
    #expect(!refines(steps: 2))
    #expect(!refines(sampler: .uniPCTrailing))
    for video in [ModelVersion.minimaxH3, .wan21_14b, .ltx2, .hunyuanVideo, .svdI2v, .longcatVideoAvatar1_5] {
      #expect(!refines(version: video), "\(video)")
    }
    #expect(!refines(version: .seedvr2_3b))
    #expect(!refines(version: .wurstchenStageC))
    #expect(!refines(version: .flux1, teaCache: true))
    #expect(refines(teaCache: true))
  }
}

struct RemoteTraitsTests {
  /// A community model this device's ModelZoo has never heard of, as a server describes it.
  @Test func aClientLearnsAModelsTraitsFromItsServer() throws {
    let file = "check_only_custom_h3_\(UUID().uuidString).ckpt"
    #expect(VideoModel(model: file) == nil, "unknown here, it looks like an image model")
    RemoteModelTraits.remember(
      models: [file: RemoteModelTraits(version: "minimax_h3", modifier: "ref2va", framesPerSecond: 24, audioSampleRate: 48000)],
      loras: [:])
    let video = try #require(VideoModel(model: file))
    #expect(video.framesPerSecond == 24 && video.audioSampleRate == 48000)
    #expect(video.makesAudio && video.takesAudio && video.takesReferences)
  }

  @Test func theZooStillAnswersForModelsItKnows() throws {
    let known = try #require(ModelZoo.availableSpecifications.first?.file)
    let real = RemoteModelTraits.version(of: known)
    RemoteModelTraits.remember(
      models: [known: RemoteModelTraits(version: "minimax_h3", modifier: "ref2va", framesPerSecond: 1, audioSampleRate: 1)],
      loras: [:])
    #expect(RemoteModelTraits.version(of: known) == real)
  }

  @Test func aLoRAsModifierCountsWhenTheModelHasNone() {
    let lora = "check_only_lora_\(UUID().uuidString).ckpt"
    RemoteModelTraits.remember(models: [:], loras: [lora: "kontext"])
    #expect(RemoteModelTraits.modifier(ofLoRA: lora) == .kontext)
    #expect(RemoteModelTraits.modifier(of: "check_only_nothing.ckpt", loras: [lora]) == .kontext)
  }
}

struct RemoteClipTests {
  @Test func aCollectedClipStaysForUpscalingButOtherResultsGo() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "atelier-tests-\(UUID())", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = RemoteJobStore(root: folder)
    let (device, other, clip, image) = (UUID(), UUID(), UUID(), UUID())
    for (job, isClip) in [(clip, true), (image, false)] {
      _ = try await store.registerJob(job, device: device)
      let url = try #require(await store.resultDestination(job))
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data([1, 2, 3]).write(to: url)
      await store.post(RemoteJobEvent(jobID: job, state: .ready, resultSize: 3, resultHash: "x", resultIsClip: isClip))
      await store.acknowledge(job: job, device: device)
    }
    #expect(await store.clip(device: device, job: clip) != nil)
    #expect(await store.clip(device: device, job: image) == nil)
    #expect(await store.clip(device: other, job: clip) == nil, "only for the device it was made for")
    #expect(await store.events(device: device).isEmpty)
    // Kept while used, gone after its time.
    await store.purge(now: Date().addingTimeInterval(RemoteProtocol.retention - 60))
    #expect(await store.clip(device: device, job: clip) != nil)
    await store.purge(now: Date().addingTimeInterval(RemoteProtocol.retention + 60))
    #expect(await store.clip(device: device, job: clip) == nil)
  }

  @Test func clipsAreRememberedByServer() throws {
    try withTestFolder { folder in
      let jobs = RemoteClientJobs(folder: folder.appending(path: "ClientJobs", directoryHint: .isDirectory))
      let (server, job) = (UUID(), UUID())
      #expect(jobs.clip(tensorId: 5, project: "P", server: server) == nil)
      jobs.rememberClip(tensorId: 5, project: "P", server: server, job: job)
      #expect(jobs.clip(tensorId: 5, project: "P", server: server) == job)
      #expect(jobs.clip(tensorId: 5, project: "Q", server: server) == nil)
      #expect(jobs.clip(tensorId: 5, project: "P", server: UUID()) == nil)
    }
  }
}

struct RemoteTailnetTests {
  @Test func bridgesCarryBothWaysAndEnd() {
    // Client ↔ [a b] ↔ server, the way a tailnet socket meets a loopback one.
    var left: [Int32] = [0, 0]
    var right: [Int32] = [0, 0]
    #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &left) == 0)
    #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &right) == 0)
    RemoteSocketBridge.pump(left[1], right[0])
    let big = [UInt8]((0..<(1 << 20)).map { UInt8($0 & 0xFF) })
    func send(_ bytes: [UInt8], to fd: Int32) {
      Thread.detachNewThread {
        var sent = 0
        while sent < bytes.count {
          let count = bytes.withUnsafeBytes { write(fd, $0.baseAddress! + sent, bytes.count - sent) }
          guard count > 0 else { return }
          sent += count
        }
      }
    }
    func receive(_ count: Int, from fd: Int32) -> [UInt8] {
      var all: [UInt8] = []
      var buffer = [UInt8](repeating: 0, count: 65536)
      while all.count < count {
        let got = read(fd, &buffer, min(buffer.count, count - all.count))
        guard got > 0 else { break }
        all += buffer[0..<got]
      }
      return all
    }
    send(big, to: left[0])
    #expect(receive(big.count, from: right[1]) == big)
    send(Array(big.prefix(1000)), to: right[1])
    #expect(receive(1000, from: left[0]) == Array(big.prefix(1000)))
    // One side closing reaches the other.
    close(left[0])
    var byte: UInt8 = 0
    #expect(read(right[1], &byte, 1) == 0)
    close(right[1])
  }

  @Test func loopbackHelpersConnect() throws {
    let listening = try #require(RemoteSocketBridge.listenLoopback())
    #expect(listening.port != 0)
    let client = try #require(RemoteSocketBridge.connectLoopback(port: listening.port))
    defer { close(client) }
    let accepted = try #require(RemoteSocketBridge.acceptOne(listening.fd, timeout: 2000))
    close(accepted)
    let quiet = try #require(RemoteSocketBridge.listenLoopback())
    #expect(RemoteSocketBridge.acceptOne(quiet.fd, timeout: 10) == nil)
  }

  private let statusJSON = Data("""
  {"BackendState":"Running","AuthURL":"","TailscaleIPs":["100.100.1.1"],
   "Self":{"DNSName":"vimes-atelier.tail1234.ts.net.","UserID":1,"TailscaleIPs":["100.100.1.1","fd7a:115c:a1e0::1"]},
   "CurrentTailnet":{"MagicDNSSuffix":"tail1234.ts.net"},
   "Peer":{"a":{"TailscaleIPs":["100.100.1.2","fd7a:115c:a1e0::2"],"UserID":1},"b":{"TailscaleIPs":["100.100.1.3"],"UserID":2}},
   "User":{"1":{"LoginName":"ianiv@github"},"2":{"LoginName":"someone@else"}}}
  """.utf8)

  @Test func statusReadsTheNode() throws {
    let status = try #require(RemoteTailnetStatus(json: statusJSON))
    #expect(status.backendState == "Running" && status.authURL == nil)
    #expect(status.dnsName == "vimes-atelier.tail1234.ts.net")
    #expect(status.login == "ianiv@github")
    #expect(status.peerLogins["100.100.1.3"] == "someone@else")
    let login = try #require(RemoteTailnetStatus(json: Data(#"{"BackendState":"NeedsLogin","AuthURL":"https://login.tailscale.com/a/x"}"#.utf8)))
    #expect(login.authURL == "https://login.tailscale.com/a/x")
    #expect(RemoteTailnetStatus(json: Data("nope".utf8)) == nil)
  }

  @Test func theAccountLimitChecksTheCaller() throws {
    let status = try #require(RemoteTailnetStatus(json: statusJSON))
    #expect(status.admits(caller: "100.100.1.2:5000", limitToAccount: true))
    #expect(status.admits(caller: "[fd7a:115c:a1e0::2]:5000", limitToAccount: true))
    #expect(!status.admits(caller: "100.100.1.3:5000", limitToAccount: true), "another account")
    #expect(!status.admits(caller: "100.100.9.9:5000", limitToAccount: true), "nobody it knows")
    #expect(!status.admits(caller: "", limitToAccount: true))
    #expect(status.admits(caller: "100.100.1.3:5000", limitToAccount: false))
    #expect(!RemoteTailnetStatus().admits(caller: "100.100.1.2:5000", limitToAccount: true), "before it knows who it is")
  }

  @Test func tailnetHostsGoThroughTheNode() throws {
    let status = try #require(RemoteTailnetStatus(json: statusJSON))
    #expect(status.isTailnetHost("vimes.tail1234.ts.net"))
    #expect(status.isTailnetHost("100.100.1.2"))
    #expect(status.isTailnetHost("fd7a:115c:a1e0::2"))
    #expect(!status.isTailnetHost("192.168.1.5"))
    #expect(!status.isTailnetHost("vimes.local"))
    var headscale = RemoteTailnetStatus()
    headscale.magicDNSSuffix = "tail.example.com"
    #expect(headscale.isTailnetHost("vimes.tail.example.com"))
    #expect(!headscale.isTailnetHost("tail.example.com.evil.net"))
  }

  @Test(arguments: [
    ("Ianiv’s MacBook Pro", "ianivs-macbook-pro-atelier"), ("Crowley", "crowley-atelier"), ("iPad (2)", "ipad-2-atelier"),
    ("---", "atelier"), ("Café Mac", "caf-mac-atelier"),
  ])
  func hostnamesComeFromTheDeviceName(_ device: String, _ expected: String) {
    #expect(RemoteTailnet.defaultHostname(for: device) == expected)
  }

  @MainActor @Test func settingsDefaults() {
    var options = RemoteTailnet.Options()
    options.persists = false
    options.folder = FileManager.default.temporaryDirectory.appending(path: "atelier-tests-\(UUID())", directoryHint: .isDirectory)
    let tailnet = RemoteTailnet(options: options)
    #expect(tailnet.serves && tailnet.limitsToAccount)
    #expect(tailnet.controlURL.isEmpty && tailnet.hostname.hasSuffix("-atelier"))
    #expect(!tailnet.isSignedIn && tailnet.addresses.isEmpty)
    #expect(tailnet.bridge(to: RemoteAddress(host: "100.100.1.2", port: 7863)) == nil, "not signed in")
  }
}

@MainActor
struct RemoteStyleLibraryTests {
  private func remote(_ name: String, hash: String? = nil, model: String? = nil) -> RemoteStyle {
    RemoteStyle(style: Style(name: name, template: "{{SUBJECT}}, \(name)"), thumbnailHash: hash, thumbnailModel: model)
  }

  @Test func stylesStayAcrossLaunchesPerServer() throws {
    try withTestFolder { folder in
      let (one, two) = (UUID(), UUID())
      let library = RemoteStyleLibrary(folder: folder)
      let first = remote("first")
      library.update([first], server: one)
      library.update([remote("second")], server: two)
      let reopened = RemoteStyleLibrary(folder: folder)
      #expect(reopened.styles(of: one) == [first])
      #expect(reopened.style(id: first.id)?.name == "first")
      #expect(reopened.server(ofStyle: first.id) == one)
      #expect(reopened.all.count == 2)
      #expect(reopened.style(id: UUID()) == nil && reopened.style(id: nil) == nil)
      reopened.remove(server: one)
      #expect(RemoteStyleLibrary(folder: folder).styles(of: one).isEmpty, "removing a server forgets them")
      #expect(RemoteStyleLibrary(folder: folder).styles(of: two).count == 1)
    }
  }

  @Test func aServersStylesGroupByLibraryInItsOrder() {
    let (film, art) = (UUID(), UUID())
    func style(_ name: String, _ category: String, _ library: UUID, _ libraryName: String) -> RemoteStyle {
      RemoteStyle(style: Style(name: name, category: category, template: "t"), libraryID: library, libraryName: libraryName)
    }
    let groups = RemoteStyleGroup.groups([
      style("a", "Zoom", film, "Film"), style("b", "Alpha", film, "Film"), style("c", "Ink", art, "Art"), style("d", "Zoom", film, "Film")
    ])
    #expect(groups.map(\.name) == ["Film", "Art"])
    #expect(groups[0].styles.map(\.style.name) == ["a", "b", "d"])
    #expect(groups[0].categories == ["Zoom", "Alpha"], "categories stay in the server's order")
  }

  @Test func stylesFromAnOlderServerAreOneGroup() throws {
    // Written before styles said which library they're in, as a list kept on disk may have been.
    let old = RemoteStyle(style: Style(name: "x", template: "t"))
    var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as? [String: Any])
    object["libraryID"] = nil
    object["libraryName"] = nil
    let decoded = try JSONDecoder().decode(RemoteStyle.self, from: JSONSerialization.data(withJSONObject: object))
    let groups = RemoteStyleGroup.groups([decoded, remote("y")])
    #expect(groups.count == 1 && groups[0].id == "" && groups[0].name == nil && groups[0].styles.count == 2)
  }

  @Test func thumbnailsNothingUsesGo() throws {
    try withTestFolder { folder in
      let server = UUID()
      let library = RemoteStyleLibrary(folder: folder)
      let keep = remote("keep", hash: "aaaa")
      library.update([keep, remote("old", hash: "bbbb")], server: server)
      let directory = folder.appending(path: server.uuidString, directoryHint: .isDirectory)
      for name in ["aaaa", "bbbb"] { touch(directory.appending(path: "\(name).jpg")) }
      library.update([keep], server: server)
      let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
      #expect(files.contains("aaaa.jpg") && !files.contains("bbbb.jpg") && files.contains("styles.json"))
    }
  }

  @Test func aStyleFromAServerRoundTrips() throws {
    let original = remote("x", hash: "h", model: "m.ckpt")
    let data = try JSONEncoder().encode(RemoteEnvelope(requestID: nil, message: .styles([original])))
    guard case .styles(let decoded) = try JSONDecoder().decode(RemoteEnvelope.self, from: data).message else {
      Issue.record("wrong message")
      return
    }
    #expect(decoded == [original])
  }
}
