#if os(macOS)
import Foundation
import Network
import Synchronization

/// A minimal HTTP/1.1 server for the MCP endpoint, on the loopback interface or (Settings → Agents →
/// Access → Local network) every interface with a peer filter, in plain HTTP or, with an identity,
/// HTTPS. A GET, HEAD or PUT over HTTP/1.1 keeps its connection open for the next request (the
/// gallery app's thumbnails and ratings, each of which would otherwise need a new connection and
/// TLS handshake, over the tailnet bridge too, which only passes bytes on); anything else, an
/// event stream or an error ends with the connection closed.
final nonisolated class LoopbackHTTPServer: Sendable {
  struct Request {
    var method: String
    var path: String
    /// Header names lowercased.
    var headers: [String: String]
    var body: Data
    /// The client's address; nil if the connection didn't say or came through the tailnet bridge,
    /// where every peer looks like this Mac. Nil never counts as this Mac.
    var peer: RemoteIP?
    /// Came in on a `Binding.tailnetBridge` listener: another device on the tailnet, over HTTPS.
    var viaBridge = false
    /// HTTP/1.1 without `Connection: close`.
    var isPersistent = false

    /// Whether the connection may stay open after the answer: only requests whose answer is
    /// always one whole response, so nothing the client sends next is mistaken for a hang-up.
    var allowsKeepAlive: Bool { isPersistent && ["GET", "HEAD", "PUT"].contains(method) }
  }

  /// Where it listens.
  enum Binding: Sendable {
    /// 127.0.0.1 and ::1 only.
    case loopback
    /// Every interface, both IPv4 and IPv6, answering only peers `filter` allows.
    case all(RemoteAddressFilter)
    /// 127.0.0.1 on a free port (port 0), where `RemoteTailnet` hands over the tailnet's
    /// connections. Their peer is always 127.0.0.1 here, so none of them counts as this Mac's:
    /// each is treated as another device's (token and path rules), as is anything else on this
    /// Mac that finds the port.
    case tailnetBridge
  }

  /// Reports why listening failed (the port is taken, say); nil once it's listening.
  typealias StateHandler = @Sendable (_ failure: ListenFailure?) -> Void
  typealias Handler = @Sendable (Request, Responder) -> Void
  /// Looks at a request's peer, target (its path and query) and headers before its body is read:
  /// a status to refuse it with (the connection then closes without reading on), or nil.
  typealias HeadCheck = @Sendable (_ peer: RemoteIP?, _ target: String, _ headers: [String: String]) -> Int?

  let port: UInt16
  let binding: Binding
  /// The certificate HTTPS is served with; nil for plain HTTP. Fixed for the listener's life, so a
  /// new certificate means a new server.
  private let tls: AgentTLSIdentity?
  private let handler: Handler
  private let headCheck: HeadCheck?
  /// Open connections from other devices, closed when the server stops: what an old listener let
  /// in mustn't outlive it.
  private let remoteConnections = Mutex<[ObjectIdentifier: NWConnection]>([:])
  /// Connections from other devices open now.
  var remoteConnectionCount: Int { remoteConnections.withLock { $0.count } }
  private let queue = DispatchQueue(label: "Atelier.LoopbackHTTPServer")
  private let listeners = Mutex<[NWListener]>([])
  private let isStopped = Mutex(false)
  private let bound = Mutex<UInt16?>(nil)

  /// The port listened on once it's ready: `port`, or the one picked for port 0.
  var boundPort: UInt16? { bound.withLock { $0 } }

  /// Bodies past this are refused; images sent inline as base64 fit well under it.
  static let maxBodySize = 64 << 20
  /// How long a kept-alive connection may wait for its next request.
  let idleTimeout: TimeInterval
  /// How long a piece of a large body may wait to be taken before the connection is given up:
  /// a client that stops reading would otherwise hold its answer (and the file) for good.
  let sendTimeout: TimeInterval
  /// Requests one connection may make before it's closed, so none is held for good.
  static let maxRequestsPerConnection = 1000

  /// Kept-alive connections between requests, with how many requests each has made (which tells
  /// one wait from the next), closed when the server stops.
  private let idleConnections = Mutex<[ObjectIdentifier: (connection: NWConnection, served: Int)]>([:])

  init(
    port: UInt16, binding: Binding = .loopback, tls: AgentTLSIdentity? = nil, headCheck: HeadCheck? = nil,
    idleTimeout: TimeInterval = 30, sendTimeout: TimeInterval = 60, handler: @escaping Handler
  ) {
    self.port = port
    self.idleTimeout = idleTimeout
    self.sendTimeout = sendTimeout
    self.binding = binding
    self.tls = tls
    self.headCheck = headCheck
    self.handler = handler
  }

  /// Listens on 127.0.0.1 and ::1 (clients may resolve "localhost" to either), or on every
  /// interface.
  func start(stateHandler: @escaping StateHandler) {
    queue.async { [self] in
      guard let nwPort = NWEndpoint.Port(rawValue: port), port != 0 || isBridge else {
        stateHandler(ListenFailure(PortClaims.invalidMessage, isPortError: false))
        return
      }
      guard tls == nil || tls?.secIdentity != nil else {
        stateHandler(ListenFailure("The certificate can't be used for HTTPS.", isPortError: false))
        return
      }
      if case .all(let filter) = binding {
        startAll(port: nwPort, filter: filter, retries: 1, stateHandler: stateHandler)
        return
      }
      startLoopback(port: nwPort, retries: 1, stateHandler: stateHandler)
    }
  }

  /// 127.0.0.1 and ::1, or 127.0.0.1 alone for the bridge (`RemoteSocketBridge.connectLoopback`
  /// reaches it there). Switching from every interface back to this Mac (Access, or Encryption
  /// turning HTTPS on) can find the old wildcard listener still closing, so a busy port is tried
  /// again once, as `startAll` does.
  private func startLoopback(port nwPort: NWEndpoint.Port, retries: Int, stateHandler: @escaping StateHandler) {
    let hosts: [NWEndpoint.Host] = isBridge ? [.ipv4(.loopback)] : [.ipv4(.loopback), .ipv6(.loopback)]
    // Only the IPv4 listener's state is reported: IPv6 loopback can be missing.
    let started: [(listener: NWListener, isPrimary: Bool)] = hosts.enumerated().compactMap { index, host in
      let parameters = makeParameters()
      parameters.requiredLocalEndpoint = .hostPort(host: host, port: nwPort)
      parameters.allowLocalEndpointReuse = true
      return (try? NWListener(using: parameters)).map { ($0, index == 0) }
    }
    let group = started.map(\.listener)
    for (listener, isPrimary) in started {
      listener.stateUpdateHandler = { [weak self] state in
        guard isPrimary else { return }
        switch state {
        case .ready:
          self?.bound.withLock { $0 = listener.port?.rawValue }
          stateHandler(nil)
        case .failed(let error):
          if retries > 0, case .posix(let code) = error, code == .EADDRINUSE, let self {
            group.forEach { $0.cancel() }
            self.listeners.withLock { $0.removeAll { listener in group.contains { $0 === listener } } }
            self.queue.asyncAfter(deadline: .now() + 1) { [weak self] in
              guard let self, !self.isStopped.withLock({ $0 }) else { return }
              self.startLoopback(port: nwPort, retries: retries - 1, stateHandler: stateHandler)
            }
          } else {
            stateHandler(self?.describe(error) ?? ListenFailure(error.localizedDescription, isPortError: false))
          }
        default: break
        }
      }
      listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
    }
    listeners.withLock { $0.append(contentsOf: group) }
    group.forEach { $0.start(queue: queue) }
  }

  private var isBridge: Bool {
    if case .tailnetBridge = binding { return true }
    return false
  }

  /// TCP, or TLS over it with this server's certificate: TLS 1.2 at least, and HTTP/1.1 offered
  /// by ALPN, since that's all this server speaks.
  private func makeParameters() -> NWParameters {
    guard let identity = tls?.secIdentity else { return .tcp }
    let options = NWProtocolTLS.Options()
    let security = options.securityProtocolOptions
    sec_protocol_options_set_local_identity(security, identity)
    sec_protocol_options_set_min_tls_protocol_version(security, .TLSv12)
    sec_protocol_options_add_tls_application_protocol(security, "http/1.1")
    return NWParameters(tls: options, tcp: NWProtocolTCP.Options())
  }

  /// One dual-stack listener on every interface. Without endpoint reuse, which would let the
  /// wildcard bind succeed while another app holds 127.0.0.1 on the port, and that app would then
  /// get this Mac's own clients. The port can still be briefly busy right after a restart, so a
  /// busy port is tried again once.
  private func startAll(
    port nwPort: NWEndpoint.Port, filter: RemoteAddressFilter, retries: Int, stateHandler: @escaping StateHandler
  ) {
    guard let listener = try? NWListener(using: makeParameters(), on: nwPort) else {
      stateHandler(ListenFailure("Couldn't listen on port \(port).", isPortError: false))
      return
    }
    listener.stateUpdateHandler = { [weak self] state in
      switch state {
      case .ready:
        self?.bound.withLock { $0 = listener.port?.rawValue }
        stateHandler(nil)
      case .failed(let error):
        listener.cancel()
        if retries > 0, case .posix(let code) = error, code == .EADDRINUSE, let self {
          self.listeners.withLock { $0.removeAll { $0 === listener } }
          self.queue.asyncAfter(deadline: .now() + 1) { [weak self] in
            // Stopped meanwhile: nothing to start.
            guard let self, !self.isStopped.withLock({ $0 }) else { return }
            self.startAll(port: nwPort, filter: filter, retries: retries - 1, stateHandler: stateHandler)
          }
        } else {
          stateHandler(self?.describe(error) ?? ListenFailure(error.localizedDescription, isPortError: false))
        }
      default: break
      }
    }
    // As Compute's server does (`RemoteServer.start`): the address is checked before the
    // connection starts, so a peer outside the allowed networks gets nothing at all.
    listener.newConnectionHandler = { [weak self] connection in
      guard filter.allows(connection.endpoint) else { return connection.cancel() }
      self?.accept(connection)
    }
    listener.start(queue: queue)
    listeners.withLock { $0.append(listener) }
  }

  func stop() {
    isStopped.withLock { $0 = true }
    queue.async { [self] in
      listeners.withLock {
        $0.forEach { $0.cancel() }
        $0 = []
      }
      remoteConnections.withLock {
        $0.values.forEach { $0.cancel() }
        $0 = [:]
      }
      idleConnections.withLock {
        $0.values.forEach { $0.connection.cancel() }
        $0 = [:]
      }
    }
  }

  /// Runs on the listener's queue, off the main actor, where looking up a busy port's owner can
  /// take its time.
  private func describe(_ error: NWError) -> ListenFailure {
    ListenFailure.describe(error, port: Int(port))
  }

  private func accept(_ connection: NWConnection) {
    let peer = isBridge ? nil : Self.peer(of: connection)
    if !AgentAuth.isLoopback(peer) {
      let key = ObjectIdentifier(connection)
      remoteConnections.withLock { $0[key] = connection }
      connection.stateUpdateHandler = { [weak self] state in
        switch state {
        case .cancelled, .failed: self?.remoteConnections.withLock { $0[key] = nil }
        default: break
        }
      }
    }
    connection.start(queue: queue)
    receive(on: connection, peer: peer, buffer: Data(), headChecked: headCheck == nil, served: 0)
  }

  private static func peer(of connection: NWConnection) -> RemoteIP? {
    if case .hostPort(let host, _) = connection.endpoint { return RemoteIP(host) }
    return nil
  }

  private func receive(on connection: NWConnection, peer: RemoteIP?, buffer: Data, headChecked: Bool, served: Int) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) {
      [self] data, _, isComplete, error in
      var buffer = buffer
      if let data { buffer.append(data) }
      process(connection, peer: peer, buffer: buffer, headChecked: headChecked, served: served, ended: isComplete || error != nil)
    }
  }

  /// Answers the request in `buffer` once it's all there; `ended` is the client having stopped
  /// sending (or the read failing), after which nothing more will come.
  private func process(_ connection: NWConnection, peer: RemoteIP?, buffer: Data, headChecked: Bool, served: Int, ended: Bool) {
    var headChecked = headChecked
    if !headChecked, let headers = Self.headers(in: buffer) {
      headChecked = true
      if let status = headCheck?(peer, Self.target(in: buffer) ?? "", headers) {
        let extra = status == 401 ? ["WWW-Authenticate": "Bearer"] : [:]
        return Responder(connection: connection).send(status: status, headers: extra, body: Data())
      }
    }
    switch Self.parse(buffer) {
    case .request(var request, let length):
      request.peer = peer
      request.viaBridge = isBridge
      let rest = buffer.count > length ? Data(buffer.dropFirst(length)) : Data()
      var next: (@Sendable () -> Void)?
      if request.allowsKeepAlive, !ended, served + 1 < Self.maxRequestsPerConnection {
        next = { [weak self] in
          guard let self else { return connection.cancel() }
          self.awaitNext(on: connection, peer: peer, buffer: rest, served: served + 1)
        }
      }
      let responder = Responder(connection: connection, next: next, idleTimeout: idleTimeout, sendTimeout: sendTimeout)
      if next == nil { watchForClose(connection, responder: responder) }
      handler(request, responder)
    case .tooLarge:
      Responder(connection: connection).send(status: 413, body: Data())
    case .malformed:
      Responder(connection: connection).send(status: 400, body: Data())
    case .incomplete:
      if ended {
        connection.cancel()
      } else {
        receive(on: connection, peer: peer, buffer: buffer, headChecked: headChecked, served: served)
      }
    }
  }

  /// After a kept-alive answer: the next request, which may already be in `buffer` (sent before the
  /// answer), else whatever comes within `idleTimeout`. A stopped server takes no more.
  private func awaitNext(on connection: NWConnection, peer: RemoteIP?, buffer: Data, served: Int) {
    guard !isStopped.withLock({ $0 }) else { return connection.cancel() }
    let headChecked = headCheck == nil
    guard buffer.isEmpty else {
      return process(connection, peer: peer, buffer: buffer, headChecked: headChecked, served: served, ended: false)
    }
    let key = ObjectIdentifier(connection)
    idleConnections.withLock { $0[key] = (connection, served) }
    queue.asyncAfter(deadline: .now() + idleTimeout) { [weak self] in
      // Still in this wait: nothing came in time.
      if self?.idleConnections.withLock({ $0[key]?.served == served }) ?? true { connection.cancel() }
    }
    connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) {
      [self] data, _, isComplete, error in
      idleConnections.withLock { $0[key] = nil }
      guard let data, !data.isEmpty else { return connection.cancel() }
      process(connection, peer: peer, buffer: data, headChecked: headChecked, served: served, ended: isComplete || error != nil)
    }
  }

  /// The client sends nothing after its request, so a failed read means it hung up. A read that
  /// just ends (FIN) isn't one: a client may half-close once its request is sent and still wait
  /// for the answer, and the tailnet bridge passes half-closes on. A client gone that way is
  /// noticed when a write to it fails (`Responder.write`), as the keep-alives do every 15 s.
  private func watchForClose(_ connection: NWConnection, responder: Responder) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) {
      [self] _, _, isComplete, error in
      if error != nil {
        responder.clientDidClose()
      } else if !isComplete {
        watchForClose(connection, responder: responder)
      }
    }
  }

  private enum ParseResult {
    case incomplete, malformed, tooLarge
    /// The request and how many bytes of the buffer it took.
    case request(Request, length: Int)
  }

  /// The request's headers once they're all in (names lowercased), whatever of the body has
  /// come; nil before that.
  static func headers(in buffer: Data) -> [String: String]? {
    guard let headerEnd = buffer.firstRange(of: Data("\r\n\r\n".utf8)) else { return nil }
    var lines = String(decoding: buffer[..<headerEnd.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
    lines.removeFirst()
    var headers: [String: String] = [:]
    for line in lines {
      guard let colon = line.firstIndex(of: ":") else { continue }
      headers[line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()] =
        line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
    }
    return headers
  }

  /// The request line's target, once the line is in; nil before that.
  static func target(in buffer: Data) -> String? {
    guard let lineEnd = buffer.firstRange(of: Data("\r\n".utf8)) else { return nil }
    let parts = String(decoding: buffer[..<lineEnd.lowerBound], as: UTF8.self).split(separator: " ")
    return parts.count >= 2 ? String(parts[1]) : nil
  }

  private static func parse(_ buffer: Data) -> ParseResult {
    guard let headerEnd = buffer.firstRange(of: Data("\r\n\r\n".utf8)) else {
      return buffer.count > 64 << 10 ? .malformed : .incomplete
    }
    let head = String(decoding: buffer[..<headerEnd.lowerBound], as: UTF8.self)
    var lines = head.components(separatedBy: "\r\n")
    let requestLine = lines.removeFirst().split(separator: " ")
    guard requestLine.count >= 2 else { return .malformed }
    var headers: [String: String] = [:]
    for line in lines {
      guard let colon = line.firstIndex(of: ":") else { continue }
      headers[line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()] =
        line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
    }
    // Bodies are framed only by Content-Length: a body sent with any transfer coding would be
    // misread, its bytes taken for the next request on a kept-alive connection.
    if headers["transfer-encoding"] != nil { return .malformed }
    let length = Int(headers["content-length"] ?? "0") ?? -1
    guard length >= 0 else { return .malformed }
    guard length <= maxBodySize else { return .tooLarge }
    let bodyStart = headerEnd.upperBound
    guard buffer.count - bodyStart >= length else { return .incomplete }
    let persistent = requestLine.count >= 3 && requestLine[2] == "HTTP/1.1"
      && !(headers["connection"]?.lowercased().split(separator: ",").contains { $0.trimmingCharacters(in: .whitespaces) == "close" } ?? false)
    return .request(
      Request(
        method: String(requestLine[0]), path: String(requestLine[1]), headers: headers,
        body: Data(buffer[bodyStart..<bodyStart + length]), isPersistent: persistent),
      length: bodyStart + length - buffer.startIndex)
  }

  /// Answers one request: a whole response with `send`, or an event stream with `startEvents`,
  /// `sendEvent` and `finish`.
  final class Responder: Sendable {
    private struct State {
      var closeHandler: (@Sendable () -> Void)?
      var isClosed = false
      /// The client hung up, perhaps before a handler was registered.
      var clientClosed = false
      /// Reads the connection's next request once the answer is sent; nil closes it instead.
      var next: (@Sendable () -> Void)?
    }

    private let connection: NWConnection
    private let state: Mutex<State>
    private let idleTimeout: TimeInterval
    private let sendTimeout: TimeInterval

    fileprivate init(connection: NWConnection, next: (@Sendable () -> Void)? = nil, idleTimeout: TimeInterval = 0, sendTimeout: TimeInterval = 60) {
      self.connection = connection
      self.idleTimeout = idleTimeout
      self.sendTimeout = sendTimeout
      state = Mutex(State(next: next))
    }

    /// Called once if the client hangs up before the response is finished; at once if it
    /// already has, so a hang-up that comes before the handler isn't missed.
    func onClientClose(_ handler: @escaping @Sendable () -> Void) {
      let now = state.withLock { state -> Bool in
        if state.clientClosed { return !state.isClosed }
        state.closeHandler = handler
        return false
      }
      if now { handler() }
    }

    fileprivate func clientDidClose() {
      let handler = state.withLock {
        defer { $0.closeHandler = nil }
        $0.clientClosed = true
        return $0.isClosed ? nil : $0.closeHandler
      }
      handler?()
    }

    /// Bodies past this go out a piece at a time, each once the one before has been taken, so a
    /// large one (a memory-mapped video, a file) is never copied whole, and it's read on the
    /// connection's queue rather than the caller's (the main actor's, for the gallery).
    static let chunkSize = 1 << 20

    /// The whole response. `omitBody` answers a HEAD: the headers `body` would have, without it.
    func send(status: Int, contentType: String? = nil, headers: [String: String] = [:], body: Data, omitBody: Bool = false) {
      let head = makeHead(status: status, contentType: contentType, headers: headers, length: status == 304 ? nil : body.count)
      let payload = omitBody || status == 304 ? Data() : body
      guard payload.count > Self.chunkSize else { return write(head + payload, final: true) }
      sendLarge(head: head, length: payload.count) { range in
        payload[(payload.startIndex + range.lowerBound)..<(payload.startIndex + range.upperBound)]
      }
    }

    /// The whole response, its body the `length` bytes of `file` from where it stands, read a
    /// chunk at a time as they're sent (a video on a volume that can't be memory-mapped needn't
    /// fit in memory). A file shorter than that ends the connection.
    func send(status: Int, contentType: String? = nil, headers: [String: String] = [:], file: FileHandle, length: Int, omitBody: Bool = false) {
      let head = makeHead(status: status, contentType: contentType, headers: headers, length: length)
      guard !omitBody, length > 0 else { return write(head, final: true) }
      sendLarge(head: head, length: length) { range in try? file.read(upToCount: range.count) }
    }

    private func makeHead(status: Int, contentType: String?, headers: [String: String], length: Int?) -> Data {
      var all = headers
      if let contentType { all["Content-Type"] = contentType }
      // A 304 has no body, whatever its length would be.
      if let length { all["Content-Length"] = String(length) }
      let keepAlive = state.withLock { $0.next != nil }
      return Self.head(status: status, headers: all, keepAlive: keepAlive ? idleTimeout : nil)
    }

    /// `head`, then `length` bytes of body from `read`, which is asked for each chunk in order.
    private func sendLarge(head: Data, length: Int, read: @escaping @Sendable (Range<Int>) -> Data?) {
      let (proceed, next) = state.withLock { state -> (Bool, (@Sendable () -> Void)?) in
        guard !state.isClosed else { return (false, nil) }
        state.isClosed = true
        return (true, state.next)
      }
      guard proceed else { return }
      connection.send(content: head, completion: .contentProcessed { [self] error in
        if error != nil { return connection.cancel() }
        sendBody(length: length, from: 0, read: read, then: next)
      })
    }

    /// The body from `offset` on, a chunk at a time; then the connection's next request (`next`),
    /// or its end. A chunk not taken within `sendTimeout` ends the connection.
    private func sendBody(length: Int, from offset: Int, read: @escaping @Sendable (Range<Int>) -> Data?, then next: (@Sendable () -> Void)?) {
      let end = min(offset + Self.chunkSize, length)
      guard let chunk = read(offset..<end), chunk.count == end - offset else { return connection.cancel() }
      let isLast = end == length
      let taken = Mutex(false)
      DispatchQueue.global().asyncAfter(deadline: .now() + sendTimeout) { [connection] in
        if !taken.withLock({ $0 }) { connection.cancel() }
      }
      if isLast, next == nil {
        return connection.send(
          content: chunk, contentContext: .finalMessage, isComplete: true,
          completion: .contentProcessed { [connection] _ in
            taken.withLock { $0 = true }
            connection.cancel()
          })
      }
      connection.send(content: chunk, completion: .contentProcessed { [self] error in
        taken.withLock { $0 = true }
        if error != nil { return connection.cancel() }
        if isLast { next?() } else { sendBody(length: length, from: end, read: read, then: next) }
      })
    }

    /// An event stream has no length, so its end is the connection's.
    func startEvents(headers: [String: String] = [:]) {
      state.withLock { $0.next = nil }
      write(
        Self.head(
          status: 200, headers: headers.merging(["Content-Type": "text/event-stream", "Cache-Control": "no-cache"]) { _, fixed in fixed },
          keepAlive: nil),
        final: false)
    }

    func sendEvent(_ json: Data) {
      write(Data("event: message\ndata: ".utf8) + json + Data("\n\n".utf8), final: false)
    }

    /// An SSE comment, so proxies and clients see the stream is alive during long steps.
    func sendKeepAlive() {
      write(Data(": keep-alive\n\n".utf8), final: false)
    }

    func finish() {
      write(Data(), final: true)
    }

    private func write(_ data: Data, final: Bool) {
      let (proceed, next) = state.withLock { state -> (Bool, (@Sendable () -> Void)?) in
        guard !state.isClosed else { return (false, nil) }
        if final { state.isClosed = true }
        return (true, final ? state.next : nil)
      }
      guard proceed else { return }
      if let next {
        connection.send(content: data, completion: .contentProcessed { [connection] error in
          if error != nil { connection.cancel() } else { next() }
        })
      } else if final {
        connection.send(
          content: data, contentContext: .finalMessage, isComplete: true,
          completion: .contentProcessed { [connection] _ in connection.cancel() })
      } else {
        connection.send(content: data, completion: .contentProcessed { [weak self] error in if error != nil { self?.clientDidClose() } })
      }
    }

    static func reason(for status: Int) -> String {
      [
        200: "OK", 202: "Accepted", 304: "Not Modified", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden",
        404: "Not Found", 405: "Method Not Allowed", 413: "Payload Too Large", 415: "Unsupported Media Type",
        429: "Too Many Requests", 500: "Internal Server Error", 503: "Service Unavailable",
      ][status] ?? "Status"
    }

    /// `keepAlive` is the idle timeout of a connection kept open; nil closes it.
    private static func head(status: Int, headers: [String: String], keepAlive: TimeInterval?) -> Data {
      let connection = keepAlive.map { "keep-alive\r\nKeep-Alive: timeout=\(max(Int($0), 1))" } ?? "close"
      var text = "HTTP/1.1 \(status) \(reason(for: status))\r\nConnection: \(connection)\r\n"
      for (name, value) in headers.sorted(by: { $0.key < $1.key }) {
        text += "\(name): \(value)\r\n"
      }
      return Data((text + "\r\n").utf8)
    }
  }
}
#endif
