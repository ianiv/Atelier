#if os(macOS)
import Foundation

/// The gallery API's pure rules (version 1), apart from the server so the tests can check them:
/// routes, the ids the iPhone app keeps, paging, caching headers and who gets in. `GalleryService`
/// answers the routes; `AgentServer` hands it `/gallery/v1/…` requests.
///
/// It reads, plays videos (`…/video`, encoded on request) and sets star ratings (`PUT …/rating`), and has a token of its own, which MCP never
/// accepts, so pairing a phone gives it the images and their ratings and nothing else. Other
/// devices reach it only through the embedded Tailscale node's HTTPS on 443
/// (`Binding.tailnetBridge`, `Request.viaBridge`); this Mac's own clients may use the plain
/// loopback port, for tests and scripts.
nonisolated enum GalleryAPI {
  static let basePath = "/gallery/v1"
  static let version = 1
  static let defaultLimit = 100
  static let limits = 1...500
  /// The most a request body may be: only a rating's `{"rating":N}` has one.
  static let maxRatingBody = 256
  /// What `/info` says this server does beyond version 1's reads, so the app offers only that.
  static let capabilities = ["rating", "video"]
  /// The deep link the iPhone app registers, which the pairing QR code holds.
  static let pairingScheme = "ateliergallery"

  // MARK: - Errors

  /// An error answer: `{"error":{"code":…,"message":…}}` with its HTTP status.
  nonisolated struct Failure: Error, Equatable {
    var status: Int
    var code: String
    var message: String
    /// Seconds, for `busy`.
    var retryAfter: Int?
    /// The methods the route takes, for 405.
    var allow: String?

    static func badRequest(_ message: String) -> Failure { Failure(status: 400, code: "bad_request", message: message) }
    static let unauthorized = Failure(status: 401, code: "unauthorized", message: "Send the gallery token as Authorization: Bearer.")
    static let forbidden = Failure(status: 403, code: "forbidden", message: "The gallery is only for this Mac and devices on its tailnet over HTTPS.")
    static let notFound = Failure(status: 404, code: "not_found", message: "Not found.")
    static let projectNotFound = Failure(status: 404, code: "project_not_found", message: "No such project; it may have been renamed or deleted.")
    static let imageNotFound = Failure(status: 404, code: "image_not_found", message: "No such image in this project.")
    static func methodNotAllowed(allow methods: [String]) -> Failure {
      let list = methods.count > 1 ? methods.dropLast().joined(separator: ", ") + " and " + methods[methods.count - 1] : methods.joined()
      return Failure(status: 405, code: "method_not_allowed", message: "Only \(list).", allow: methods.joined(separator: ", "))
    }
    static let payloadTooLarge = Failure(status: 413, code: "payload_too_large", message: "Only a rating's small JSON body is taken.")
    static let busy = Failure(status: 503, code: "busy", message: "Too many images are being prepared; try again shortly.", retryAfter: 2)
    static let loading = Failure(status: 503, code: "busy", message: "The project is still opening; try again shortly.", retryAfter: 1)
    static let internalError = Failure(status: 500, code: "internal", message: "The image couldn't be read.")
    static let notAVideo = Failure(status: 404, code: "not_a_video", message: "This image is a still, not a video.")
    static let videosBusy = Failure(status: 503, code: "busy", message: "Too many videos are being prepared; try again shortly.", retryAfter: 2)
    static func videoFailed(_ reason: String) -> Failure {
      Failure(status: 500, code: "internal", message: "The video couldn't be prepared: \(reason) Ask again to try once more.")
    }

    var body: Data {
      let object = ["error": ["code": code, "message": message]]
      return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
    }

    var headers: [String: String] {
      var headers = ["Cache-Control": "no-store"]
      if let retryAfter { headers["Retry-After"] = String(retryAfter) }
      if status == 401 { headers["WWW-Authenticate"] = "Bearer" }
      if let allow { headers["Allow"] = allow }
      return headers
    }
  }

  // MARK: - Access

  nonisolated enum Access: Equatable {
    case allowed, forbidden, unauthorized
  }

  /// Who may call: this Mac (a loopback peer) or the tailnet bridge (`viaBridge`: the node has
  /// already checked the caller's account), never a device reaching a plain or imported-certificate
  /// listener directly, nor a connection whose peer is unknown. Every caller sends the gallery
  /// token; the MCP token isn't it.
  static func access(peer: RemoteIP?, viaBridge: Bool, authorization: String?, galleryToken: String?) -> Access {
    guard viaBridge || AgentAuth.isLoopback(peer) else { return .forbidden }
    guard let galleryToken, !galleryToken.isEmpty, let given = AgentAuth.bearer(authorization),
          AgentAuth.constantTimeEquals(given, galleryToken)
    else { return .unauthorized }
    return .allowed
  }

  // MARK: - Routes

  nonisolated enum ThumbnailSize: String, CaseIterable, Sendable {
    case small, large
  }

  /// A route under `basePath`. Project and image ids are as the path gives them, percent-decoded;
  /// `GalleryService` resolves them.
  nonisolated enum Route: Equatable, Sendable {
    case info
    case projects
    case images(project: String)
    case image(project: String, image: String)
    case thumbnail(project: String, image: String)
    case original(project: String, image: String)
    case rating(project: String, image: String)
    case video(project: String, image: String)
  }

  /// Anything under /gallery, which the gallery answers (with 404 while it's off).
  static func isGalleryPath(_ path: String) -> Bool {
    path == "/gallery" || path.hasPrefix("/gallery/")
  }

  /// The route for a request path without its query; a trailing slash is allowed. Nil: not found.
  static func route(path: String) -> Route? {
    guard path == basePath || path.hasPrefix(basePath + "/") else { return nil }
    var parts = path.dropFirst(basePath.count).split(separator: "/", omittingEmptySubsequences: false).map(String.init)
    if parts.first == "" { parts.removeFirst() }
    if parts.last == "" { parts.removeLast() }
    let decoded = parts.compactMap(\.removingPercentEncoding)
    guard !parts.contains(""), decoded.count == parts.count else { return nil }
    switch decoded.count {
    case 1 where decoded[0] == "info": return .info
    case 1 where decoded[0] == "projects": return .projects
    case 3 where decoded[0] == "projects" && decoded[2] == "images": return .images(project: decoded[1])
    case 4 where decoded[0] == "projects" && decoded[2] == "images": return .image(project: decoded[1], image: decoded[3])
    case 5 where decoded[0] == "projects" && decoded[2] == "images" && decoded[4] == "thumbnail":
      return .thumbnail(project: decoded[1], image: decoded[3])
    case 5 where decoded[0] == "projects" && decoded[2] == "images" && decoded[4] == "original":
      return .original(project: decoded[1], image: decoded[3])
    case 5 where decoded[0] == "projects" && decoded[2] == "images" && decoded[4] == "rating":
      return .rating(project: decoded[1], image: decoded[3])
    case 5 where decoded[0] == "projects" && decoded[2] == "images" && decoded[4] == "video":
      return .video(project: decoded[1], image: decoded[3])
    default: return nil
    }
  }

  /// The methods a route takes: a rating is only set, everything else only read.
  static func methods(for route: Route) -> [String] {
    if case .rating = route { return ["PUT"] }
    return ["GET", "HEAD"]
  }

  /// Whether a request to `route` may carry a body of `count` bytes: only a rating has one.
  static func accepts(bodyOf count: Int, for route: Route) -> Bool {
    if count == 0 { return true }
    guard case .rating = route else { return false }
    return count <= maxRatingBody
  }

  /// A request target's path and query items (the last of a repeated name wins).
  static func split(target: String) -> (path: String, query: [String: String]) {
    let parts = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
    let path = parts.first.map(String.init) ?? ""
    guard parts.count == 2 else { return (path, [:]) }
    var components = URLComponents()
    components.percentEncodedQuery = String(parts[1])
    var query: [String: String] = [:]
    for item in components.queryItems ?? [] { query[item.name] = item.value ?? "" }
    return (path, query)
  }

  /// `limit`: absent is the default, out of range is clamped, anything but a whole number refused.
  static func limit(_ text: String?) throws(Failure) -> Int {
    guard let text else { return defaultLimit }
    guard let value = Int(text) else { throw .badRequest("limit must be a whole number from 1 to 500.") }
    return min(max(value, limits.lowerBound), limits.upperBound)
  }

  /// A rating's body, `{"rating":N}`: N a whole number from 0 (no rating) to 5.
  static func rating(body: Data) throws(Failure) -> Int {
    guard body.count <= maxRatingBody else { throw .payloadTooLarge }
    struct Body: Decodable { var rating: Int }
    guard let rating = try? JSONDecoder().decode(Body.self, from: body).rating, (0...5).contains(rating) else {
      throw .badRequest("Send {\"rating\":N}, N a whole number from 0 (no rating) to 5.")
    }
    return rating
  }

  static func thumbnailSize(_ text: String?) throws(Failure) -> ThumbnailSize {
    guard let text else { return .small }
    guard let size = ThumbnailSize(rawValue: text) else { throw .badRequest("size must be small or large.") }
    return size
  }

  // MARK: - IDs

  /// A project's id: its name (NFC) in base64url without padding. It changes with a rename, which
  /// the app takes as a reason to reload the projects.
  static func projectID(name: String) -> String {
    base64URL(Data(name.precomposedStringWithCanonicalMapping.utf8))
  }

  /// The project an id names, among `names` (the project files there are). Only a name in that
  /// list comes back, so an id can't reach outside the projects folder.
  static func projectName(id: String, in names: [String]) -> String? {
    guard let data = data(base64URL: id), let decoded = String(data: data, encoding: .utf8) else { return nil }
    let wanted = decoded.precomposedStringWithCanonicalMapping
    return names.first { $0.precomposedStringWithCanonicalMapping == wanted }
  }

  /// An image's id: its image tensor id, which forks and deletes don't renumber.
  static func imageID(_ tensorId: Int64) -> String { String(tensorId) }

  static func tensorId(imageID: String) -> Int64? {
    guard let value = Int64(imageID), value > 0, String(value) == imageID else { return nil }
    return value
  }

  static func base64URL(_ data: Data) -> String {
    data.base64EncodedString()
      .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }

  static func data(base64URL text: String) -> Data? {
    guard !text.isEmpty, text.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else { return nil }
    var base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
    return Data(base64Encoded: base64)
  }

  // MARK: - Paging

  /// Where an image falls in a listing: newest first by wall clock, then by tensor id.
  nonisolated struct Key: Hashable, Sendable {
    var wallClock: Int64
    var tensorId: Int64

    /// Whether `self` is listed before `other`.
    func precedes(_ other: Key) -> Bool {
      wallClock != other.wallClock ? wallClock > other.wallClock : tensorId > other.tensorId
    }
  }

  /// Microseconds since 1970, as projects record a step's wall clock.
  static func wallClock(_ date: Date) -> Int64 {
    Int64((date.timeIntervalSince1970 * 1_000_000).rounded())
  }

  /// Opaque to the app: the last key of a page, so the next starts after it even when images
  /// were added or deleted meanwhile.
  static func cursor(_ key: Key) -> String {
    base64URL(Data("v1:\(key.wallClock):\(key.tensorId)".utf8))
  }

  static func key(cursor: String) throws(Failure) -> Key {
    guard let data = data(base64URL: cursor), let text = String(data: data, encoding: .utf8) else {
      throw .badRequest("The cursor isn't one this server made.")
    }
    let parts = text.split(separator: ":", omittingEmptySubsequences: false)
    guard parts.count == 3, parts[0] == "v1", let wallClock = Int64(parts[1]), let tensorId = Int64(parts[2]) else {
      throw .badRequest("The cursor isn't one this server made.")
    }
    return Key(wallClock: wallClock, tensorId: tensorId)
  }

  /// Up to `limit` of `sorted` (listing order) after `cursor`, and the cursor for the rest (nil
  /// when there's none). The cursor's own image needn't still be there.
  static func page<T>(_ sorted: [T], key: (T) -> Key, after cursor: Key?, limit: Int) -> (items: ArraySlice<T>, next: Key?) {
    var start = sorted.startIndex
    if let cursor {
      var low = sorted.startIndex
      var high = sorted.endIndex
      while low < high {
        let middle = (low + high) / 2
        if cursor.precedes(key(sorted[middle])) { high = middle } else { low = middle + 1 }
      }
      start = low
    }
    let end = min(start + max(limit, 0), sorted.endIndex)
    let items = sorted[start..<end]
    return (items, end < sorted.endIndex ? items.last.map(key) : nil)
  }

  // MARK: - Caching

  /// Thumbnails and originals never change for an id (a project's rename gives it a new one), so
  /// the app may keep them for good.
  static let immutable = "private, max-age=31536000, immutable"

  static func thumbnailETag(project: String, image: String, size: ThumbnailSize) -> String {
    "\"t-\(project)-\(image)-\(size.rawValue)\""
  }

  /// The original also depends on Settings ▸ Images: whether PNGs carry settings, and at what detail.
  static func originalETag(project: String, image: String, embedsSettings: Bool, fullDetail: Bool) -> String {
    "\"o-\(project)-\(image)-\(embedsSettings ? 1 : 0)\(fullDetail ? 1 : 0)\""
  }

  /// A generated clip's video is always HEVC (whatever Settings ▸ Video chooses for the Mac) and
  /// carries its settings when Settings ▸ Images says PNGs do, as an original does; an imported
  /// video is its own file (`src`), whatever the settings. The URL holds the project, so the tag
  /// needn't.
  static func videoETag(image: String, imported: Bool, embedsSettings: Bool) -> String {
    imported ? "\"v1-\(image)-src\"" : "\"v1-\(image)-hevc\(embedsSettings ? 1 : 0)\""
  }

  /// Whether `If-None-Match` names `etag` (weakly, as GET compares), or is `*`.
  static func matches(ifNoneMatch header: String?, etag: String) -> Bool {
    guard let header else { return false }
    return header.split(separator: ",").contains { part in
      var tag = part.trimmingCharacters(in: .whitespaces)
      if tag == "*" { return true }
      if tag.hasPrefix("W/") { tag.removeFirst(2) }
      return tag == etag
    }
  }

  // MARK: - Originals

  /// "Project 12-1234567.png", the name exports use, as an attachment: a plain ASCII `filename`
  /// for old clients and the exact name in `filename*` (RFC 6266, RFC 8187).
  static func contentDisposition(fileName: String) -> String {
    let ascii = String(
      String.UnicodeScalarView(
        fileName.unicodeScalars.map { scalar in
          scalar.isASCII && scalar.value >= 0x20 && scalar.value != 0x7F && scalar != "\"" && scalar != "\\" ? scalar : "_"
        }))
    let encoded = fileName.utf8.map { byte -> String in
      let character = Character(Unicode.Scalar(byte))
      return byte < 0x80 && (character.isLetter || character.isNumber || "!#$&+-.^_`|~".contains(character))
        ? String(character) : String(format: "%%%02X", byte)
    }.joined()
    return "attachment; filename=\"\(ascii)\"; filename*=UTF-8''\(encoded)"
  }

  /// A video file's type, by its extension: imported videos stay `.mov` or MP4.
  static func videoContentType(fileExtension: String) -> String {
    fileExtension.lowercased() == "mov" ? "video/quicktime" : "video/mp4"
  }

  /// A video still being encoded: ask again after `Retry-After` (`retryAfter`).
  static let videoRetryAfter = 1

  /// What a project's thumbnail bytes are: Draw Things stores JPEG, but the header says what's there.
  static func imageContentType(_ data: Data) -> String {
    data.starts(with: [0x89, 0x50, 0x4E, 0x47]) ? "image/png" : "image/jpeg"
  }

  // MARK: - Pairing

  /// What the pairing QR code holds: `ateliergallery://connect?v=1&name=…&url=…&token=…`.
  static func pairingLink(name: String, url: String, token: String) -> String {
    var allowed = CharacterSet.urlQueryAllowed
    allowed.remove(charactersIn: "&=+?/:#")
    func encode(_ value: String) -> String { value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value }
    return "\(pairingScheme)://connect?v=\(version)&name=\(encode(name))&url=\(encode(url))&token=\(encode(token))"
  }

  // MARK: - JSON

  static func json(_ value: some Encodable) -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return (try? encoder.encode(value)) ?? Data("{}".utf8)
  }

  static func timestamp(_ date: Date, fractional: Bool) -> String {
    Date.ISO8601FormatStyle(includingFractionalSeconds: fractional).format(date)
  }

  nonisolated struct Info: Encodable, Equatable {
    var api = "atelier-gallery"
    var version = GalleryAPI.version
    var serverName: String
    var appVersion: String
    var thumbnailSizes = ThumbnailSize.allCases.map(\.rawValue)
    var capabilities = GalleryAPI.capabilities

    enum CodingKeys: String, CodingKey {
      case api, version
      case serverName = "server_name"
      case appVersion = "app_version"
      case thumbnailSizes = "thumbnail_sizes"
      case capabilities
    }
  }

  nonisolated struct ProjectSummary: Encodable, Equatable {
    var id: String
    var name: String
    var lastModified: Date
    var isCurrent: Bool
    /// Nil until the project's images have been listed (a large project's first listing reads
    /// every step), so the projects list never waits for them.
    var imageCount: Int?
    var coverImageID: String?

    enum CodingKeys: String, CodingKey {
      case id, name
      case lastModified = "last_modified"
      case isCurrent = "is_current"
      case imageCount = "image_count"
      case coverImageID = "cover_image_id"
    }

    func encode(to encoder: Encoder) throws {
      var container = encoder.container(keyedBy: CodingKeys.self)
      try container.encode(id, forKey: .id)
      try container.encode(name, forKey: .name)
      try container.encode(GalleryAPI.timestamp(lastModified, fractional: false), forKey: .lastModified)
      try container.encode(isCurrent, forKey: .isCurrent)
      try container.encode(imageCount, forKey: .imageCount)
      try container.encode(coverImageID, forKey: .coverImageID)
    }
  }

  nonisolated struct ProjectList: Encodable, Equatable {
    var projects: [ProjectSummary]
  }

  nonisolated struct Video: Encodable, Equatable {
    var durationSeconds: Double
    var frameCount: Int
    var fps: Double
    var imported: Bool

    enum CodingKeys: String, CodingKey {
      case durationSeconds = "duration_seconds"
      case frameCount = "frame_count"
      case fps, imported
    }
  }

  nonisolated struct Image: Encodable, Equatable {
    var id: String
    var kind: String
    var width: Int
    var height: Int
    var createdAt: Date
    var prompt: String
    var negativePrompt: String
    var model: String
    var seed: Int
    var rating: Int
    var isVideo: Bool
    var video: Video?
    var isDepthMap: Bool

    enum CodingKeys: String, CodingKey {
      case id, kind, width, height
      case createdAt = "created_at"
      case prompt
      case negativePrompt = "negative_prompt"
      case model, seed, rating
      case isVideo = "is_video"
      case video
      case isDepthMap = "is_depth_map"
    }

    /// `width` and `height` are the step's own size, for the aspect ratio; the original can be
    /// larger (Settings ▸ Images' full detail).
    init(item: HistoryItem, rating: Int) {
      id = GalleryAPI.imageID(item.tensorId)
      kind = item.isVideo ? "video" : "image"
      width = item.sidecar.width
      height = item.sidecar.height
      createdAt = item.sidecar.createdAt
      prompt = item.sidecar.prompt
      negativePrompt = item.sidecar.negativePrompt
      model = item.sidecar.model
      seed = Int(item.sidecar.seed)
      self.rating = min(max(rating, 0), 5)
      isVideo = item.isVideo
      video = item.clip.map {
        Video(durationSeconds: $0.duration, frameCount: $0.frameCount, fps: $0.framesPerSecond, imported: $0.media != nil)
      }
      isDepthMap = item.sidecar.depthMap != nil
    }

    func encode(to encoder: Encoder) throws {
      var container = encoder.container(keyedBy: CodingKeys.self)
      try container.encode(id, forKey: .id)
      try container.encode(kind, forKey: .kind)
      try container.encode(width, forKey: .width)
      try container.encode(height, forKey: .height)
      try container.encode(GalleryAPI.timestamp(createdAt, fractional: true), forKey: .createdAt)
      try container.encode(prompt, forKey: .prompt)
      try container.encode(negativePrompt, forKey: .negativePrompt)
      try container.encode(model, forKey: .model)
      try container.encode(seed, forKey: .seed)
      try container.encode(rating, forKey: .rating)
      try container.encode(isVideo, forKey: .isVideo)
      try container.encode(video, forKey: .video)
      try container.encode(isDepthMap, forKey: .isDepthMap)
    }
  }

  /// The answer to a video that isn't ready: `progress` is the encode's share done, nil when this
  /// server can't tell (it joined a write the Mac started).
  nonisolated struct Preparing: Encodable, Equatable {
    var status = "preparing"
    var progress: Double?

    func encode(to encoder: Encoder) throws {
      var container = encoder.container(keyedBy: CodingKeys.self)
      try container.encode(status, forKey: .status)
      try container.encode(progress.map { ($0 * 1000).rounded() / 1000 }, forKey: .progress)
    }

    enum CodingKeys: String, CodingKey { case status, progress }
  }

  nonisolated struct ImagePage: Encodable, Equatable {
    var images: [Image]
    var nextCursor: String?
    var total: Int

    enum CodingKeys: String, CodingKey {
      case images
      case nextCursor = "next_cursor"
      case total
    }

    func encode(to encoder: Encoder) throws {
      var container = encoder.container(keyedBy: CodingKeys.self)
      try container.encode(images, forKey: .images)
      try container.encode(nextCursor, forKey: .nextCursor)
      try container.encode(total, forKey: .total)
    }
  }
}
#endif
