@testable import Atelier
@preconcurrency import Diffusion
import Foundation
@preconcurrency import NNC
import Testing

/// The gallery API's rules (`GalleryAPI`): ids the iPhone app keeps, paging that holds up while
/// images come and go, routes, who gets in with which token, caching and download headers, and
/// the JSON the app decodes, and ratings' bodies. Then a real project's listing, thumbnails and
/// ratings.
@Suite(.tags(.smoke))
struct GalleryAPITests {
  // MARK: - IDs

  @Test func projectIDsRoundTrip() {
    let names = ["Untitled", "My Project 2", "Café ☕️ 🎨", "a/b", "日本語"]
    for name in names {
      let id = GalleryAPI.projectID(name: name)
      #expect(!id.contains("=") && !id.contains("+") && !id.contains("/"), "base64url without padding: \(id)")
      #expect(GalleryAPI.projectName(id: id, in: names) == name)
    }
    #expect(GalleryAPI.projectID(name: "Untitled") == "VW50aXRsZWQ")
  }

  @Test func projectIDsAreNFC() {
    let decomposed = "Cafe\u{301}"
    let composed = "Caf\u{E9}"
    #expect(GalleryAPI.projectID(name: decomposed) == GalleryAPI.projectID(name: composed))
    // A file named in NFD (as an older file system may give it) is found by the NFC id, and the
    // name that comes back is the file's own.
    let found = GalleryAPI.projectName(id: GalleryAPI.projectID(name: composed), in: [decomposed])
    #expect(found.map { Array($0.unicodeScalars) } == Array(decomposed.unicodeScalars))
  }

  @Test func projectIDsOnlyNameListedProjects() {
    let names = ["A", "B"]
    #expect(GalleryAPI.projectName(id: GalleryAPI.projectID(name: "../A"), in: names) == nil)
    #expect(GalleryAPI.projectName(id: GalleryAPI.projectID(name: "C"), in: names) == nil)
    #expect(GalleryAPI.projectName(id: "", in: names) == nil)
    #expect(GalleryAPI.projectName(id: "QQ==", in: names) == nil, "padding isn't base64url")
    #expect(GalleryAPI.projectName(id: "Q!", in: names) == nil)
    #expect(GalleryAPI.projectName(id: GalleryAPI.base64URL(Data([0xFF, 0xFE])), in: names) == nil, "not UTF-8")
  }

  @Test func imageIDs() {
    #expect(GalleryAPI.imageID(1234) == "1234")
    #expect(GalleryAPI.tensorId(imageID: "1234") == 1234)
    for bad in ["", "0", "-3", "12a", "+12", "0012", "99999999999999999999"] {
      #expect(GalleryAPI.tensorId(imageID: bad) == nil, "\(bad)")
    }
  }

  // MARK: - Paging

  private struct Item: Equatable {
    var key: GalleryAPI.Key
  }

  private func sorted(_ keys: [(Int64, Int64)]) -> [Item] {
    keys.map { Item(key: GalleryAPI.Key(wallClock: $0.0, tensorId: $0.1)) }.sorted { $0.key.precedes($1.key) }
  }

  @Test func cursorsRoundTrip() throws {
    let key = GalleryAPI.Key(wallClock: 1_765_000_000_123_456, tensorId: 98765)
    let cursor = GalleryAPI.cursor(key)
    #expect(try GalleryAPI.key(cursor: cursor) == key)
    #expect(String(data: try #require(GalleryAPI.data(base64URL: cursor)), encoding: .utf8) == "v1:1765000000123456:98765")
    for bad in ["", "nope", GalleryAPI.base64URL(Data("v2:1:2".utf8)), GalleryAPI.base64URL(Data("v1:x:2".utf8)), GalleryAPI.base64URL(Data("v1:1".utf8))] {
      #expect(throws: GalleryAPI.Failure.self) { try GalleryAPI.key(cursor: bad) }
    }
    do {
      _ = try GalleryAPI.key(cursor: "nope")
    } catch {
      #expect(error.status == 400 && error.code == "bad_request")
    }
  }

  @Test func wallClockTiesOrderByTensorID() {
    let items = sorted([(5, 1), (5, 3), (7, 2), (5, 2)])
    #expect(items.map(\.key.tensorId) == [2, 3, 2, 1])
    #expect(items.map(\.key.wallClock) == [7, 5, 5, 5])
  }

  @Test func pagesCoverEverythingOnce() {
    let items = sorted((0..<23).map { (Int64($0 / 3), Int64($0)) })
    var seen: [Item] = []
    var cursor: GalleryAPI.Key?
    var pages = 0
    repeat {
      let page = GalleryAPI.page(items, key: \.key, after: cursor, limit: 5)
      seen += page.items
      cursor = page.next
      pages += 1
    } while cursor != nil && pages < 10
    #expect(seen == items)
    #expect(pages == 5)
    #expect(GalleryAPI.page(items, key: \.key, after: nil, limit: 23).next == nil, "an exact last page has no cursor")
    #expect(GalleryAPI.page([Item](), key: \.key, after: nil, limit: 5).items.isEmpty)
  }

  @Test func pagesHoldUpWhileImagesComeAndGo() {
    var items = sorted((1...10).map { (Int64($0 * 10), Int64($0)) })
    let first = GalleryAPI.page(items, key: \.key, after: nil, limit: 4)
    #expect(first.items.map(\.key.tensorId) == [10, 9, 8, 7])
    // A new image (newer than everything) and the cursor's own image deleted meanwhile.
    items.insert(Item(key: GalleryAPI.Key(wallClock: 500, tensorId: 11)), at: 0)
    items.removeAll { $0.key.tensorId == 7 }
    let second = GalleryAPI.page(items, key: \.key, after: first.next, limit: 4)
    #expect(second.items.map(\.key.tensorId) == [6, 5, 4, 3])
    let third = GalleryAPI.page(items, key: \.key, after: second.next, limit: 4)
    #expect(third.items.map(\.key.tensorId) == [2, 1])
    #expect(third.next == nil)
  }

  @Test func limits() throws {
    #expect(try GalleryAPI.limit(nil) == 100)
    #expect(try GalleryAPI.limit("1") == 1)
    #expect(try GalleryAPI.limit("0") == 1)
    #expect(try GalleryAPI.limit("-5") == 1)
    #expect(try GalleryAPI.limit("500") == 500)
    #expect(try GalleryAPI.limit("9000") == 500)
    #expect(throws: GalleryAPI.Failure.self) { try GalleryAPI.limit("ten") }
    #expect(throws: GalleryAPI.Failure.self) { try GalleryAPI.limit("") }
    #expect(try GalleryAPI.thumbnailSize(nil) == .small)
    #expect(try GalleryAPI.thumbnailSize("large") == .large)
    #expect(throws: GalleryAPI.Failure.self) { try GalleryAPI.thumbnailSize("huge") }
  }

  // MARK: - Routes

  @Test func routes() {
    let pid = GalleryAPI.projectID(name: "My Project")
    #expect(GalleryAPI.route(path: "/gallery/v1/info") == .info)
    #expect(GalleryAPI.route(path: "/gallery/v1/info/") == .info)
    #expect(GalleryAPI.route(path: "/gallery/v1/projects") == .projects)
    #expect(GalleryAPI.route(path: "/gallery/v1/projects/") == .projects)
    #expect(GalleryAPI.route(path: "/gallery/v1/projects/\(pid)/images") == .images(project: pid))
    #expect(GalleryAPI.route(path: "/gallery/v1/projects/\(pid)/images/42") == .image(project: pid, image: "42"))
    #expect(GalleryAPI.route(path: "/gallery/v1/projects/\(pid)/images/42/thumbnail") == .thumbnail(project: pid, image: "42"))
    #expect(GalleryAPI.route(path: "/gallery/v1/projects/\(pid)/images/42/original/") == .original(project: pid, image: "42"))
    #expect(GalleryAPI.route(path: "/gallery/v1/projects/\(pid)/images/42/rating") == .rating(project: pid, image: "42"))
    #expect(GalleryAPI.route(path: "/gallery/v1/projects/a%2Db/images") == .images(project: "a-b"), "percent-encoding is decoded")
    for missing in [
      "/gallery", "/gallery/v1", "/gallery/v1/", "/gallery/v2/info", "/gallery/v1/nope", "/gallery/v1/projects//images",
      "/gallery/v1/projects/\(pid)", "/gallery/v1/projects/\(pid)/images/42/full", "/gallery/v1//projects",
      "/gallery/v1/projects/\(pid)/images/42/thumbnail/x", "/gallery/v1/projects/\(pid)/images/42/rating/x", "/gallery/v1/projects/\(pid)/rating",
      "/gallery/v1info", "/mcp",
    ] {
      #expect(GalleryAPI.route(path: missing) == nil, "\(missing)")
    }
    #expect(GalleryAPI.isGalleryPath("/gallery"))
    #expect(GalleryAPI.isGalleryPath("/gallery/v9/x"))
    #expect(!GalleryAPI.isGalleryPath("/galleryx"))
    #expect(!GalleryAPI.isGalleryPath("/mcp"))
  }

  @Test func methods() {
    #expect(GalleryAPI.methods(for: .rating(project: "P", image: "1")) == ["PUT"])
    for route: GalleryAPI.Route in [
      .info, .projects, .images(project: "P"), .image(project: "P", image: "1"), .thumbnail(project: "P", image: "1"), .original(project: "P", image: "1"),
    ] {
      #expect(GalleryAPI.methods(for: route) == ["GET", "HEAD"], "\(route)")
    }
    let readOnly = GalleryAPI.Failure.methodNotAllowed(allow: ["GET", "HEAD"])
    #expect(readOnly.status == 405 && readOnly.code == "method_not_allowed" && readOnly.headers["Allow"] == "GET, HEAD")
    #expect(readOnly.message == "Only GET and HEAD.")
    let rating = GalleryAPI.Failure.methodNotAllowed(allow: ["PUT"])
    #expect(rating.headers["Allow"] == "PUT" && rating.message == "Only PUT.")
    #expect(GalleryAPI.Failure.notFound.headers["Allow"] == nil)
  }

  /// Only a rating has a body, and a small one; every other route takes none, whatever its size.
  @Test func onlyARatingTakesABody() {
    let rating = GalleryAPI.Route.rating(project: "P", image: "1")
    #expect(GalleryAPI.accepts(bodyOf: 0, for: rating))
    #expect(GalleryAPI.accepts(bodyOf: 12, for: rating))
    #expect(GalleryAPI.accepts(bodyOf: GalleryAPI.maxRatingBody, for: rating))
    #expect(!GalleryAPI.accepts(bodyOf: GalleryAPI.maxRatingBody + 1, for: rating))
    for route: GalleryAPI.Route in [
      .info, .projects, .images(project: "P"), .image(project: "P", image: "1"), .thumbnail(project: "P", image: "1"), .original(project: "P", image: "1"),
    ] {
      #expect(GalleryAPI.accepts(bodyOf: 0, for: route), "\(route)")
      #expect(!GalleryAPI.accepts(bodyOf: 1, for: route), "\(route)")
      #expect(!GalleryAPI.accepts(bodyOf: GalleryAPI.maxRatingBody, for: route), "\(route)")
    }
  }

  // MARK: - Ratings

  @Test func ratingBodies() throws {
    for stars in 0...5 {
      #expect(try GalleryAPI.rating(body: Data(#"{"rating":\#(stars)}"#.utf8)) == stars)
    }
    #expect(try GalleryAPI.rating(body: Data(#" { "rating" : 3, "other": "x" } "#.utf8)) == 3, "whitespace and other keys")
    for refused in [
      #"{"rating":6}"#, #"{"rating":-1}"#, #"{"rating":2.5}"#, #"{"rating":"3"}"#, #"{"rating":true}"#, #"{"rating":null}"#, #"{"stars":3}"#, "{}",
      "[3]", "3", "rating=3", "",
    ] {
      #expect(throws: GalleryAPI.Failure.badRequest("Send {\"rating\":N}, N a whole number from 0 (no rating) to 5.")) {
        try GalleryAPI.rating(body: Data(refused.utf8))
      }
    }
    let padded = Data((#"{"rating":3}"# + String(repeating: " ", count: GalleryAPI.maxRatingBody - 12)).utf8)
    #expect(padded.count == GalleryAPI.maxRatingBody)
    #expect(try GalleryAPI.rating(body: padded) == 3)
    #expect(throws: GalleryAPI.Failure.payloadTooLarge) { try GalleryAPI.rating(body: padded + Data(" ".utf8)) }
    #expect(GalleryAPI.Failure.payloadTooLarge.status == 413 && GalleryAPI.Failure.payloadTooLarge.code == "payload_too_large")
  }

  @Test func targetsSplitIntoPathAndQuery() {
    let split = GalleryAPI.split(target: "/gallery/v1/projects/x/images?limit=5&cursor=abc_-&size=small")
    #expect(split.path == "/gallery/v1/projects/x/images")
    #expect(split.query == ["limit": "5", "cursor": "abc_-", "size": "small"])
    #expect(GalleryAPI.split(target: "/gallery/v1/info").query.isEmpty)
    #expect(GalleryAPI.split(target: "/x?a=%20b").query["a"] == " b")
  }

  // MARK: - Access

  @Test func onlyThisMacAndTheTailnetBridgeGetIn() {
    let gallery = "gallery-token"
    let ok = "Bearer \(gallery)"
    #expect(GalleryAPI.access(peer: nil, viaBridge: true, authorization: ok, galleryToken: gallery) == .allowed, "the tailnet bridge")
    #expect(GalleryAPI.access(peer: RemoteIP("127.0.0.1"), viaBridge: false, authorization: ok, galleryToken: gallery) == .allowed)
    #expect(GalleryAPI.access(peer: RemoteIP("::1"), viaBridge: false, authorization: ok, galleryToken: gallery) == .allowed)
    #expect(GalleryAPI.access(peer: RemoteIP("192.168.1.5"), viaBridge: false, authorization: ok, galleryToken: gallery) == .forbidden, "plain HTTP on the LAN")
    #expect(GalleryAPI.access(peer: RemoteIP("100.101.1.2"), viaBridge: false, authorization: ok, galleryToken: gallery) == .forbidden, "the tailnet without HTTPS")
    #expect(GalleryAPI.access(peer: nil, viaBridge: false, authorization: ok, galleryToken: gallery) == .forbidden, "an unknown peer isn't the bridge")
  }

  @Test func onlyTheGalleryTokenOpensTheGallery() {
    let gallery = "gallery-token"
    #expect(GalleryAPI.access(peer: nil, viaBridge: true, authorization: nil, galleryToken: gallery) == .unauthorized)
    #expect(GalleryAPI.access(peer: nil, viaBridge: true, authorization: "Bearer mcp-token", galleryToken: gallery) == .unauthorized, "MCP's token isn't the gallery's")
    #expect(GalleryAPI.access(peer: nil, viaBridge: true, authorization: "Bearer gallery-toke", galleryToken: gallery) == .unauthorized)
    #expect(GalleryAPI.access(peer: RemoteIP("127.0.0.1"), viaBridge: false, authorization: nil, galleryToken: gallery) == .unauthorized, "this Mac sends it too")
    #expect(GalleryAPI.access(peer: nil, viaBridge: true, authorization: "Bearer ", galleryToken: "") == .unauthorized)
    #expect(GalleryAPI.access(peer: nil, viaBridge: true, authorization: "Bearer x", galleryToken: nil) == .unauthorized)
  }

  @Test func theGalleryTokenGetsPastTheHeadersButNotIntoMCP() {
    let gate = AgentAuth.Gate(networkOpen: true, requireToken: true, token: "mcp", galleryToken: "gallery")
    #expect(AgentAuth.earlyRefusal(peer: nil, target: "/gallery/v1/projects", headers: ["authorization": "Bearer gallery"], gate: gate) == nil)
    #expect(AgentAuth.earlyRefusal(peer: nil, target: "/gallery/v1/projects", headers: ["authorization": "Bearer mcp"], gate: gate) == nil)
    #expect(AgentAuth.earlyRefusal(peer: nil, target: "/gallery/v1/projects", headers: ["authorization": "Bearer other"], gate: gate) == 401)
    var off = gate
    off.galleryToken = nil
    #expect(AgentAuth.earlyRefusal(peer: nil, target: "/gallery/v1/projects", headers: ["authorization": "Bearer gallery"], gate: off) == 401, "a gallery that's off takes nothing")
    // Only the gallery's paths, and nothing to read but a rating's small body.
    let galleryToken = ["authorization": "Bearer gallery"]
    #expect(AgentAuth.earlyRefusal(peer: nil, target: "/gallery/v1/info?x=1", headers: galleryToken, gate: gate) == nil)
    #expect(AgentAuth.earlyRefusal(peer: nil, target: "/mcp", headers: galleryToken, gate: gate) == 401)
    #expect(AgentAuth.earlyRefusal(peer: nil, target: "/galleryx", headers: galleryToken, gate: gate) == 401)
    #expect(AgentAuth.earlyRefusal(peer: nil, target: "/mcp", headers: galleryToken.merging(["content-length": "67108864"]) { $1 }, gate: gate) == 401)
    #expect(AgentAuth.earlyRefusal(peer: nil, target: "/gallery/v1/projects", headers: galleryToken.merging(["content-length": "67108864"]) { $1 }, gate: gate) == 413)
    #expect(AgentAuth.earlyRefusal(peer: nil, target: "/gallery/v1/projects", headers: galleryToken.merging(["content-length": "0"]) { $1 }, gate: gate) == nil)
    #expect(AgentAuth.earlyRefusal(peer: nil, target: "/mcp", headers: ["authorization": "Bearer mcp", "content-length": "5000"], gate: gate) == nil, "MCP's token takes a body")
    #expect(LoopbackHTTPServer.target(in: Data("GET /gallery/v1/info HTTP/1.1\r\nHost: x\r\n".utf8)) == "/gallery/v1/info")
    #expect(LoopbackHTTPServer.target(in: Data("GET /gallery/v1/in".utf8)) == nil)
    // MCP's own check never takes the gallery's token, whatever Require Token says.
    #expect(AgentAuth.carries("Bearer gallery", token: "gallery"))
    #expect(!AgentAuth.carries("Bearer gallery", token: nil))
    #expect(!AgentAuth.carries(nil, token: "gallery"))
    #expect(!AgentAuth.isAuthorized(peerIsLoopback: false, requireToken: true, authorization: "Bearer gallery", token: "mcp"))
  }

  @Test func galleryTokenIsKeptApartFromMCPs() {
    let secrets = MemorySecretStore()
    let mcp = AgentTokenStore(secrets: secrets)
    let gallery = AgentTokenStore(secrets: secrets, account: AgentTokenStore.galleryAccount)
    let mcpToken = mcp.ensure()
    let galleryToken = gallery.ensure()
    #expect(mcpToken != galleryToken)
    #expect(mcp.load() == mcpToken && gallery.load() == galleryToken)
    let regenerated = gallery.regenerate()
    #expect(regenerated != galleryToken && gallery.load() == regenerated)
    #expect(mcp.load() == mcpToken, "regenerating the gallery's leaves MCP's")
  }

  // MARK: - Headers

  @Test func etags() {
    let etag = GalleryAPI.thumbnailETag(project: "UA", image: "12", size: .small)
    #expect(etag == "\"t-UA-12-small\"")
    #expect(GalleryAPI.originalETag(project: "UA", image: "12", embedsSettings: true, fullDetail: false) == "\"o-UA-12-10\"")
    #expect(GalleryAPI.matches(ifNoneMatch: etag, etag: etag))
    #expect(GalleryAPI.matches(ifNoneMatch: "W/\(etag)", etag: etag))
    #expect(GalleryAPI.matches(ifNoneMatch: "\"x\", \(etag)", etag: etag))
    #expect(GalleryAPI.matches(ifNoneMatch: "*", etag: etag))
    #expect(!GalleryAPI.matches(ifNoneMatch: "\"t-UA-12-large\"", etag: etag))
    #expect(!GalleryAPI.matches(ifNoneMatch: nil, etag: etag))
  }

  @Test func contentDisposition() {
    #expect(GalleryAPI.contentDisposition(fileName: "Project 12-345.png") == "attachment; filename=\"Project 12-345.png\"; filename*=UTF-8''Project%2012-345.png")
    #expect(
      GalleryAPI.contentDisposition(fileName: "Café \"x\" 1-2.png")
        == "attachment; filename=\"Caf_ _x_ 1-2.png\"; filename*=UTF-8''Caf%C3%A9%20%22x%22%201-2.png")
    #expect(GalleryAPI.contentDisposition(fileName: "a\\b;c.png").hasPrefix("attachment; filename=\"a_b;c.png\"; filename*=UTF-8''a%5Cb%3Bc.png"))
    #expect(GalleryAPI.contentDisposition(fileName: "🎨.png").hasSuffix("filename*=UTF-8''%F0%9F%8E%A8.png"))
  }

  @Test func thumbnailTypesFollowTheBytes() {
    #expect(GalleryAPI.imageContentType(Data([0xFF, 0xD8, 0xFF, 0xE0])) == "image/jpeg")
    #expect(GalleryAPI.imageContentType(Data([0x89, 0x50, 0x4E, 0x47, 0x0D])) == "image/png")
  }

  @Test func errorBodies() throws {
    let body = try #require(try JSONSerialization.jsonObject(with: GalleryAPI.Failure.imageNotFound.body) as? [String: [String: String]])
    #expect(body["error"]?["code"] == "image_not_found")
    #expect(GalleryAPI.Failure.busy.headers["Retry-After"] == "2")
    #expect(GalleryAPI.Failure.loading.status == 503 && GalleryAPI.Failure.loading.code == "busy")
    #expect(GalleryAPI.Failure.loading.headers["Retry-After"] == "1")
    #expect(GalleryAPI.Failure.unauthorized.headers["WWW-Authenticate"] == "Bearer")
  }

  @Test func pairingLink() throws {
    let link = GalleryAPI.pairingLink(name: "Ian's Mac & Co", url: "https://mac.tail1234.ts.net/gallery/v1", token: "abc-_123")
    #expect(link.hasPrefix("ateliergallery://connect?v=1&"))
    let items = try #require(URLComponents(string: link)?.queryItems)
    let values = Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
    #expect(values == ["v": "1", "name": "Ian's Mac & Co", "url": "https://mac.tail1234.ts.net/gallery/v1", "token": "abc-_123"])
  }

  // MARK: - JSON

  @Test func imageJSON() throws {
    let created = Date(timeIntervalSince1970: 1_765_000_000.25)
    let still = galleryItem(tensorId: 7, createdAt: created)
    let json = try #require(try JSONSerialization.jsonObject(with: GalleryAPI.json(GalleryAPI.Image(item: still, rating: 4))) as? [String: Any])
    #expect(json["id"] as? String == "7")
    #expect(json["kind"] as? String == "image")
    #expect(json["width"] as? Int == 768 && json["height"] as? Int == 512)
    #expect(json["created_at"] as? String == "2025-12-06T05:46:40.250Z")
    #expect(json["prompt"] as? String == "a cat" && json["negative_prompt"] as? String == "")
    #expect(json["model"] as? String == "model.ckpt" && json["seed"] as? Int == 42)
    #expect(json["rating"] as? Int == 4)
    #expect(json["is_video"] as? Bool == false && json["is_depth_map"] as? Bool == false)
    #expect(json.keys.contains("video") && json["video"] is NSNull, "video is null, not left out")

    var clip = galleryItem(tensorId: 9, createdAt: created)
    clip.clip = ClipInfo(clipId: 3, frames: [9, 10, 11, 12], framesPerSecond: 8)
    let video = try #require(try JSONSerialization.jsonObject(with: GalleryAPI.json(GalleryAPI.Image(item: clip, rating: 0))) as? [String: Any])
    #expect(video["kind"] as? String == "video" && video["is_video"] as? Bool == true)
    let info = try #require(video["video"] as? [String: Any])
    #expect(info["frame_count"] as? Int == 4 && info["fps"] as? Double == 8 && info["duration_seconds"] as? Double == 0.5)
    #expect(info["imported"] as? Bool == false)
  }

  @Test func pageAndProjectJSON() throws {
    let page = GalleryAPI.ImagePage(images: [], nextCursor: nil, total: 0)
    let json = try #require(try JSONSerialization.jsonObject(with: GalleryAPI.json(page)) as? [String: Any])
    #expect(json["next_cursor"] is NSNull && json["total"] as? Int == 0)
    let summary = GalleryAPI.ProjectSummary(id: "QQ", name: "A", lastModified: Date(timeIntervalSince1970: 0), isCurrent: true)
    let project = try #require(try JSONSerialization.jsonObject(with: GalleryAPI.json(summary)) as? [String: Any])
    #expect(project["last_modified"] as? String == "1970-01-01T00:00:00Z")
    #expect(project["is_current"] as? Bool == true)
    #expect(project["image_count"] is NSNull && project["cover_image_id"] is NSNull)
    let info = try #require(try JSONSerialization.jsonObject(with: GalleryAPI.json(GalleryAPI.Info(serverName: "Mac", appVersion: "1.2"))) as? [String: Any])
    #expect(info["api"] as? String == "atelier-gallery" && info["version"] as? Int == 1)
    #expect(info["thumbnail_sizes"] as? [String] == ["small", "large"])
    #expect(info["capabilities"] as? [String] == ["rating", "video"], "the version stays 1; what's added is a capability")
  }

  private func galleryItem(tensorId: Int64, createdAt: Date) -> HistoryItem {
    HistoryItem(
      id: StepID(lineage: 0, logicalTime: tensorId), tensorId: tensorId, previewId: tensorId,
      sidecar: HistoryStore.Sidecar(
        createdAt: createdAt, durationSeconds: 1, prompt: "a cat", negativePrompt: "", model: "model.ckpt", seed: 42, width: 768,
        height: 512, steps: 2, guidanceScale: 1, shift: 1, sampler: "eulerA", resolutionDependentShift: false, hiresFix: false,
        configuration: [:]))
  }

  // MARK: - A real project

  /// What `GalleryService` lists from a project file: generated steps newest first, input entries
  /// left out, and the stored preview bytes for each.
  @Test func projectListingAndThumbnails() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "GalleryAPITests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let project = Project(url: folder.appending(path: "Gallery.sqlite3"))
    func append(_ seed: Int, after parent: Int64?, generated: Bool = true, at date: Date) async throws -> HistoryItem {
      let tensor = try #require(ImageTensor.tensor(from: CanvasRefineTests.pattern(width: 16 + seed, height: 16)))
      return try await project.append(
        tensor: tensor, model: "m", prompt: "p\(seed)", negativePrompt: "", seed: UInt32(seed), settings: [:], createdAt: date, duration: 1,
        reason: generated ? .generate : .imported, generated: generated, after: parent)
    }
    let start = Date(timeIntervalSince1970: 1_765_000_000)
    let first = try await append(1, after: nil, at: start)
    let imported = try await append(2, after: first.tensorId, generated: false, at: start.addingTimeInterval(1))
    let second = try await append(3, after: imported.tensorId, at: start.addingTimeInterval(2))
    // Same wall clock as `second`: the greater tensor id is listed first.
    let third = try await append(4, after: second.tensorId, at: start.addingTimeInterval(2))

    let index = await project.read { GalleryService.Index(items: $0.items(), ratings: [second.tensorId: 3]) }
    let expected = [second, third].sorted { $0.tensorId > $1.tensorId }.map(\.tensorId) + [first.tensorId]
    #expect(index.entries.map(\.item.tensorId) == expected)
    #expect(index.item(tensorId: imported.tensorId) == nil, "input entries aren't listed")
    #expect(index.item(tensorId: second.tensorId)?.sidecar.prompt == "p3")
    #expect(index.ratings[second.tensorId] == 3)

    let previewId = try #require(index.item(tensorId: first.tensorId)).previewId
    let small = await project.read { $0.thumbnailData(previewId: previewId, half: true) }
    let large = await project.read { $0.thumbnailData(previewId: previewId, half: false) }
    #expect(small.map(GalleryAPI.imageContentType) == "image/jpeg")
    #expect(large.map(GalleryAPI.imageContentType) == "image/jpeg")
    #expect(await project.read { $0.thumbnailData(previewId: 987_654, half: true) } == nil)

    // The original: the same rule as exports, then a PNG.
    let item = try #require(index.item(tensorId: first.tensorId))
    let metadata = await HistoryStore.pngMetadata(for: item.sidecar)
    let png = await project.read { project in
      HistoryStore.exportImage(for: item, in: project, fullDetail: true).flatMap { try? HistoryStore.pngData($0, sidecar: item.sidecar, metadata: metadata) }
    }
    #expect(png.map(GalleryAPI.imageContentType) == "image/png")
  }

  /// Reading a project leaves an empty -wal dated now, which mustn't count as a write.
  @Test func anEmptyLogIsNoWrite() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "GalleryAPITests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appending(path: "P.sqlite3")
    let log = folder.appending(path: "P.sqlite3-wal")
    let written = Date(timeIntervalSince1970: 1_765_000_000)
    let later = written.addingTimeInterval(3600)
    try Data([1]).write(to: file)
    try FileManager.default.setAttributes([.modificationDate: written], ofItemAtPath: file.path)
    #expect(HistoryStore.lastWrite(ofProjectAt: file) == written, "no log")

    try Data().write(to: log)
    try FileManager.default.setAttributes([.modificationDate: later], ofItemAtPath: log.path)
    #expect(HistoryStore.lastWrite(ofProjectAt: file) == written, "an empty log")

    try Data([1, 2, 3]).write(to: log)
    try FileManager.default.setAttributes([.modificationDate: later], ofItemAtPath: log.path)
    #expect(HistoryStore.lastWrite(ofProjectAt: file) == later, "a log with writes in it")
  }

  /// Each rating write starts from what's stored and changes only its own images; 0 clears a
  /// rating, other values are clamped to 0...5, and what's flushed is there when the file is
  /// opened again.
  @MainActor @Test func ratingWritesStartFromWhatsStored() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "GalleryAPITests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(path: "Ratings.sqlite3")
    let project = Project(url: url)
    #expect(HistoryStore.writeRating(4, for: [11], in: project) == [11: 4])
    #expect(HistoryStore.writeRating(2, for: [12, 13], in: project) == [11: 4, 12: 2, 13: 2])
    #expect(HistoryStore.writeRating(0, for: [12], in: project) == [11: 4, 13: 2])
    #expect(HistoryStore.writeRating(9, for: [13], in: project) == [11: 4, 13: 5], "clamped to 5")
    #expect(project.ratings == [11: 4, 13: 5])
    await project.read { $0.flushDictionary() }
    await project.close()

    let reopened = Project(url: url)
    #expect(await reopened.read { $0.ratings } == [11: 4, 13: 5])
    await reopened.close()
  }

  private static func append(_ project: Project, after parent: Int64? = nil) async throws -> HistoryItem {
    let image = try CanvasRefineTests.pattern(width: 64, height: 64)
    return try await project.append(
      tensor: try #require(ImageTensor.tensor(from: image)), model: "m", prompt: "", negativePrompt: "", seed: 1,
      settings: [:], createdAt: Date(), duration: 0, reason: .generate, generated: true, inputTensorId: nil, after: parent,
      refined: nil)
  }

  /// A list of a project that isn't current keeps up with the gallery's own rating write without
  /// being read again, but not past a step saved while the rating was being written, nor when it
  /// was already behind the file.
  @MainActor @Test func aRatingWriteKeepsAListOnlyWhenNothingElseWrote() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "GalleryAPITests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let project = Project(url: folder.appending(path: "Listed.sqlite3"))
    let first = try await Self.append(project)
    let tree = await project.read { $0.tree() }
    #expect(await project.read { $0.newestStep() } == tree.newest)

    // How `GalleryService.rate` writes: dated before, flushed, then dated and read again.
    func rate(_ stars: Int, alongside other: (() async throws -> Void)? = nil) async throws -> (listed: Date, written: Date, newest: StepID?) {
      let listed = HistoryStore.lastWrite(ofProjectAt: project.url)
      _ = HistoryStore.writeRating(stars, for: [first.tensorId], in: project)
      try await other?()
      let (written, newest) = await project.read { project in
        project.flushDictionary()
        return (HistoryStore.lastWrite(ofProjectAt: project.url), project.newestStep())
      }
      return (listed, written, newest)
    }

    let list = (stamp: HistoryStore.lastWrite(ofProjectAt: project.url), newest: tree.newest)
    let alone = try await rate(3)
    #expect(GalleryService.stamp(afterRating: list, listed: alone.listed, written: alone.written, newest: alone.newest) == alone.written)

    let next = (stamp: alone.written, newest: tree.newest)
    var saved: HistoryItem?
    let alongside = try await rate(4) { saved = try await Self.append(project, after: first.tensorId) }
    #expect(saved != nil && alongside.newest != tree.newest)
    #expect(alongside.listed == next.stamp)
    #expect(GalleryService.stamp(afterRating: next, listed: alongside.listed, written: alongside.written, newest: alongside.newest) == nil)

    let behind = (stamp: Date.distantPast, newest: alongside.newest)
    let later = try await rate(5)
    #expect(GalleryService.stamp(afterRating: behind, listed: later.listed, written: later.written, newest: later.newest) == nil)
    await project.close()
  }

  /// A rating the gallery gives an image of the current project is written to its file and shown
  /// by History and the gallery's own reads; 0 clears it.
  @MainActor @Test func ratingTheCurrentProjectWritesIt() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "GalleryAPITests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(path: "Current.sqlite3")
    let project = Project(url: url)
    let item = try await Self.append(project)
    let history = HistoryStore(project: project)
    await history.reload()
    let service = GalleryService(history: history)
    let projectID = GalleryAPI.projectID(name: project.name)
    let imageID = GalleryAPI.imageID(item.tensorId)

    func rate(_ stars: Int) async -> GalleryService.Response {
      await service.respond(to: .rating(project: projectID, image: imageID), query: [:], ifNoneMatch: nil, body: Data(#"{"rating":\#(stars)}"#.utf8))
    }
    func listed() async throws -> (image: Int?, page: Int?) {
      let image = await service.respond(to: .image(project: projectID, image: imageID), query: [:], ifNoneMatch: nil)
      let page = await service.respond(to: .images(project: projectID), query: [:], ifNoneMatch: nil)
      let one = try JSONSerialization.jsonObject(with: image.body) as? [String: Any]
      let all = try JSONSerialization.jsonObject(with: page.body) as? [String: Any]
      let first = (all?["images"] as? [[String: Any]])?.first
      return (one?["rating"] as? Int, first?["rating"] as? Int)
    }

    #expect(await rate(4).status == 200)
    #expect(project.ratings == [item.tensorId: 4])
    #expect(history.ratings == [item.tensorId: 4])
    let rated = try await listed()
    #expect(rated.image == 4 && rated.page == 4)
    await project.read { $0.flushDictionary() }
    let reopened = Project(url: url)
    #expect(await reopened.read { $0.ratings } == [item.tensorId: 4])
    await reopened.close()

    #expect(await rate(0).status == 200)
    #expect(project.ratings.isEmpty && history.ratings.isEmpty)
    let cleared = try await listed()
    #expect(cleared.image == 0 && cleared.page == 0)
    await project.close()
  }

  /// Deleting an image clears its rating in the project it was in, from what's stored there; one
  /// with nothing to clear writes nothing.
  @MainActor @Test func deletedImagesLoseTheirRatings() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "GalleryAPITests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let project = Project(url: folder.appending(path: "Pruned.sqlite3"))
    let first = try await Self.append(project)
    let second = try await Self.append(project, after: first.tensorId)
    _ = HistoryStore.writeRating(2, for: [first.tensorId], in: project)
    _ = HistoryStore.writeRating(5, for: [second.tensorId], in: project)
    #expect(await HistoryStore.pruneRatings(in: project) == nil)
    _ = try await project.delete(tensorId: second.tensorId)
    #expect(await HistoryStore.pruneRatings(in: project) == [first.tensorId: 2])
    #expect(project.ratings == [first.tensorId: 2])
    await project.close()
  }

  // MARK: - Renders

  @Test func rendersAreLimitedAndShared() async throws {
    let limiter = GalleryRenderLimiter(maxRunning: 1, maxWaiting: 1)
    let started = Counter()
    let gate = AsyncGate()
    let work: @Sendable () async -> Data? = {
      await started.increment()
      await gate.wait()
      return Data([1])
    }
    async let a = limiter.render(key: "a", work)
    async let shared = limiter.render(key: "a", work)
    async let b = limiter.render(key: "b", work)
    // One runs, one shares it and one waits; then a fourth is refused.
    while await limiter.load != (2, 1) { await Task.yield() }
    await #expect(throws: GalleryRenderLimiter.Busy.self) { try await limiter.render(key: "c", work) }
    await gate.open()
    let results = try await [a, shared, b]
    #expect(results == [Data([1]), Data([1]), Data([1])])
    #expect(await started.value == 2, "the shared request didn't render again")
  }
}

private actor Counter {
  private(set) var value = 0
  func increment() { value += 1 }
}

private actor AsyncGate {
  private var isOpen = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  func wait() async {
    if isOpen { return }
    await withCheckedContinuation { waiters.append($0) }
  }

  func open() {
    isOpen = true
    waiters.forEach { $0.resume() }
    waiters = []
  }
}
