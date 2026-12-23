@testable import Atelier
import Foundation
import Synchronization
import Testing

/// How the MCP endpoint notices a client that's gone (`LoopbackHTTPServer.watchForClose`): a
/// half-close (FIN after the request) isn't a hang-up, so a slow call still gets its answer; a
/// client that closed the socket is noticed when a keep-alive write to it fails, which is what
/// cancels a 2026-07-28 call's wait (`AgentServer.callTool`'s `onClientClose`).
struct LoopbackHTTPServerTests {
  /// A server on a free loopback port (the bridge binding takes port 0) running `handler`.
  private static func start(
    idleTimeout: TimeInterval = 30, sendTimeout: TimeInterval = 60, headCheck: LoopbackHTTPServer.HeadCheck? = nil,
    _ handler: @escaping LoopbackHTTPServer.Handler
  ) async throws -> (LoopbackHTTPServer, UInt16) {
    let server = LoopbackHTTPServer(
      port: 0, binding: .tailnetBridge, headCheck: headCheck, idleTimeout: idleTimeout, sendTimeout: sendTimeout, handler: handler)
    let failure = await withCheckedContinuation { continuation in
      let once = Mutex(false)
      server.start { failure in
        if once.withLock({ done in defer { done = true }; return !done }) { continuation.resume(returning: failure) }
      }
    }
    #expect(failure == nil)
    return (server, try #require(server.boundPort))
  }

  /// A socket connected to the server that has sent one POST.
  private static func connectAndPost(port: UInt16) -> Int32 {
    let fd = connect(port: port)
    send(fd, "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 2\r\n\r\n{}")
    return fd
  }

  private static func send(_ fd: Int32, _ text: String) {
    let request = Array(text.utf8)
    _ = request.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
  }

  /// Reads one response whose body is `Content-Length` long (none for a HEAD or a 304), a byte at
  /// a time: answers to pipelined requests can arrive together, and the next one's bytes must be
  /// left for its own read.
  private static func readResponse(_ fd: Int32, bodyless: Bool = false) -> String? {
    var reply = Data()
    var buffer = [UInt8](repeating: 0, count: 1)
    while true {
      if let end = reply.firstRange(of: Data("\r\n\r\n".utf8)) {
        let head = String(decoding: reply[..<end.lowerBound], as: UTF8.self)
        let length = bodyless ? 0 : head.split(separator: "\r\n").compactMap { line -> Int? in
          let parts = line.split(separator: ":", maxSplits: 1)
          return parts.count == 2 && parts[0].lowercased() == "content-length" ? Int(parts[1].trimmingCharacters(in: .whitespaces)) : nil
        }.first ?? 0
        if reply.count - end.upperBound >= length { return String(decoding: reply, as: UTF8.self) }
      }
      let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
      guard count > 0 else { return reply.isEmpty ? nil : String(decoding: reply, as: UTF8.self) }
      reply.append(contentsOf: buffer[0..<count])
    }
  }

  /// Whether the server has closed `fd`: a read that ends rather than times out.
  private static func isClosed(_ fd: Int32) -> Bool {
    var byte: UInt8 = 0
    return Darwin.read(fd, &byte, 1) == 0
  }

  private static func connect(port: UInt16) -> Int32 {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    var timeout = timeval(tv_sec: 10, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    var noSigPipe: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    address.sin_port = port.bigEndian
    _ = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    return fd
  }

  /// Reads until the server closes (or `until` appears), as text.
  private static func read(_ fd: Int32, until marker: String? = nil) -> String {
    var reply = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while true {
      let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
      guard count > 0 else { break }
      reply.append(contentsOf: buffer[0..<count])
      if let marker, String(decoding: reply, as: UTF8.self).contains(marker) { break }
    }
    return String(decoding: reply, as: UTF8.self)
  }

  /// Blocking socket calls, on a thread of their own rather than the shared task threads.
  private static func onThread<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
      Thread.detachNewThread { continuation.resume(returning: work()) }
    }
  }

  @Test func failedKeepAliveWriteReportsTheClientGone() async throws {
    let closed = Mutex(false)
    let (server, port) = try await Self.start { _, responder in
      responder.onClientClose { closed.withLock { $0 = true } }
      responder.startEvents()
      // A call that runs long, sending keep-alives as `callTool` does (every 15 s there). On a
      // thread of its own, as the socket work below is: with every suite running at once the
      // shared task threads can be busy for a long while.
      Thread.detachNewThread {
        for _ in 0..<400 where !closed.withLock({ $0 }) {
          Thread.sleep(forTimeInterval: 0.025)
          responder.sendKeepAlive()
        }
      }
    }
    defer { server.stop() }
    let head = await Self.onThread {
      let fd = Self.connectAndPost(port: port)
      let head = Self.read(fd, until: "\r\n\r\n")
      // An ordinary close: a FIN, which alone isn't taken as hanging up; the writes after it fail.
      Darwin.close(fd)
      return head
    }
    #expect(head.contains("200 OK") && head.contains("text/event-stream"))
    let deadline = ContinuousClock.now + .seconds(10)
    while !closed.withLock({ $0 }), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
    #expect(closed.withLock { $0 }, "a keep-alive write to a closed socket fails and reports the client gone")
  }

  @Test func halfCloseIsNotHangingUp() async throws {
    let closed = Mutex(false)
    let (server, port) = try await Self.start { _, responder in
      responder.onClientClose { closed.withLock { $0 = true } }
      Thread.detachNewThread {
        // Slow enough that the FIN has long arrived before the answer.
        Thread.sleep(forTimeInterval: 0.8)
        responder.send(status: 200, contentType: "application/json", body: Data(#"{"answer":true}"#.utf8))
      }
    }
    defer { server.stop() }
    let reply = await Self.onThread {
      let fd = Self.connectAndPost(port: port)
      defer { Darwin.close(fd) }
      shutdown(fd, SHUT_WR)
      return Self.read(fd)
    }
    #expect(reply.contains("200 OK") && reply.contains(#"{"answer":true}"#), "the whole answer after a half-close")
    #expect(!closed.withLock { $0 }, "a FIN after the request isn't a hang-up")
  }

  /// Answers every request with its own path, so a test can tell the answers apart.
  private static func echo(_ request: LoopbackHTTPServer.Request, _ responder: LoopbackHTTPServer.Responder) {
    responder.send(status: 200, contentType: "text/plain", body: Data(request.path.utf8), omitBody: request.method == "HEAD")
  }

  /// A GET keeps its connection for the next request (the gallery app's thumbnails, through the
  /// tailnet bridge, which only passes bytes on), pipelined ones included; a POST closes it.
  @Test func getKeepsTheConnectionOpen() async throws {
    let (server, port) = try await Self.start(Self.echo)
    defer { server.stop() }
    let replies = await Self.onThread {
      let fd = Self.connect(port: port)
      defer { Darwin.close(fd) }
      Self.send(fd, "GET /one HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
      let first = Self.readResponse(fd)
      Self.send(fd, "HEAD /two HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
      let second = Self.readResponse(fd, bodyless: true)
      // Two at once, before either answer.
      Self.send(fd, "GET /three HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\nGET /four HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
      let third = Self.readResponse(fd)
      let fourth = Self.readResponse(fd)
      Self.send(fd, "POST /five HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 0\r\n\r\n")
      let fifth = Self.readResponse(fd)
      return [first, second, third, fourth, fifth, Self.isClosed(fd) ? "closed" : "open"]
    }
    #expect(replies[0]?.contains("Connection: keep-alive") == true && replies[0]?.hasSuffix("/one") == true)
    #expect(replies[1]?.contains("Content-Length: 4") == true && replies[1]?.hasSuffix("\r\n\r\n") == true, "a HEAD has the length but no body")
    #expect(replies[2]?.hasPrefix("HTTP/1.1 200") == true && replies[2]?.hasSuffix("/three") == true)
    #expect(replies[3]?.hasPrefix("HTTP/1.1 200") == true && replies[3]?.hasSuffix("/four") == true)
    #expect(replies[4]?.contains("Connection: close") == true && replies[4]?.hasSuffix("/five") == true)
    #expect(replies[5] == "closed", "a POST's answer ends the connection")
  }

  /// A PUT (the gallery app's ratings) keeps its connection too, and its body isn't read as the
  /// next request.
  @Test func putKeepsTheConnectionOpen() async throws {
    let bodies = Mutex<[String]>([])
    let (server, port) = try await Self.start { request, responder in
      bodies.withLock { $0.append(String(decoding: request.body, as: UTF8.self)) }
      Self.echo(request, responder)
    }
    defer { server.stop() }
    let replies = await Self.onThread {
      let fd = Self.connect(port: port)
      defer { Darwin.close(fd) }
      Self.send(fd, "PUT /rating HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nContent-Length: 12\r\n\r\n{\"rating\":4}")
      let put = Self.readResponse(fd)
      Self.send(fd, "GET /image HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
      return [put, Self.readResponse(fd)]
    }
    #expect(replies[0]?.contains("Connection: keep-alive") == true && replies[0]?.hasSuffix("/rating") == true)
    #expect(replies[1]?.contains("Connection: keep-alive") == true && replies[1]?.hasSuffix("/image") == true)
    #expect(bodies.withLock { $0 } == [#"{"rating":4}"#, ""])
  }

  /// The bridge's requests say they came through it, with no peer; the head check sees each
  /// request's target before its body.
  @Test func bridgeRequestsAreMarkedAndHeadChecksSeeTheTarget() async throws {
    let (server, port) = try await Self.start(headCheck: { _, target, _ in target.hasPrefix("/refused") ? 401 : nil }) { request, responder in
      responder.send(status: 200, contentType: "text/plain", body: Data("\(request.viaBridge) \(request.peer == nil)".utf8))
    }
    defer { server.stop() }
    let replies = await Self.onThread {
      let fd = Self.connect(port: port)
      defer { Darwin.close(fd) }
      Self.send(fd, "GET /gallery/v1/info HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
      let first = Self.readResponse(fd)
      Self.send(fd, "POST /refused?x=1 HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 100000000\r\n\r\n")
      let second = Self.readResponse(fd)
      return [first, second]
    }
    #expect(replies[0]?.hasSuffix("true true") == true)
    #expect(replies[1]?.hasPrefix("HTTP/1.1 401") == true)
  }

  /// A body is framed only by Content-Length, so any Transfer-Encoding is a bad request, never
  /// handled: chunked or not, with or without a length.
  @Test func transferEncodingIsRefused() async throws {
    let handled = Mutex(0)
    let (server, port) = try await Self.start { request, responder in
      handled.withLock { $0 += 1 }
      Self.echo(request, responder)
    }
    defer { server.stop() }
    let replies = await Self.onThread {
      [
        "Transfer-Encoding: chunked\r\n\r\n2\r\n{}\r\n0\r\n\r\n",
        "Transfer-Encoding: gzip\r\nContent-Length: 2\r\n\r\n{}",
        "Transfer-Encoding: identity\r\n\r\n",
      ].map { rest -> String? in
        let fd = Self.connect(port: port)
        defer { Darwin.close(fd) }
        Self.send(fd, "PUT /rating HTTP/1.1\r\nHost: 127.0.0.1\r\n" + rest)
        return Self.readResponse(fd)
      }
    }
    for reply in replies { #expect(reply?.hasPrefix("HTTP/1.1 400") == true) }
    #expect(handled.withLock { $0 } == 0)
  }

  @Test func idleOrClosingConnectionsEnd() async throws {
    let (server, port) = try await Self.start(idleTimeout: 0.3, Self.echo)
    defer { server.stop() }
    let replies = await Self.onThread {
      let idle = Self.connect(port: port)
      defer { Darwin.close(idle) }
      Self.send(idle, "GET /idle HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
      let first = Self.readResponse(idle)
      // Nothing more within the idle timeout: the server closes it.
      let idleClosed = Self.isClosed(idle)

      let asked = Self.connect(port: port)
      defer { Darwin.close(asked) }
      Self.send(asked, "GET /bye HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n")
      let bye = Self.readResponse(asked)
      let askedClosed = Self.isClosed(asked)

      let old = Self.connect(port: port)
      defer { Darwin.close(old) }
      Self.send(old, "GET /old HTTP/1.0\r\nHost: 127.0.0.1\r\n\r\n")
      let oldReply = Self.readResponse(old)
      let oldClosed = Self.isClosed(old)
      return (first, idleClosed, bye, askedClosed, oldReply, oldClosed)
    }
    #expect(replies.0?.contains("keep-alive") == true && replies.1, "an idle connection is closed after the timeout")
    #expect(replies.2?.contains("Connection: close") == true && replies.3, "Connection: close is honored")
    #expect(replies.4?.contains("Connection: close") == true && replies.5, "HTTP/1.0 isn't kept alive")
  }

  @Test func stoppingClosesIdleConnections() async throws {
    let (server, port) = try await Self.start(Self.echo)
    let fd = await Self.onThread {
      let fd = Self.connect(port: port)
      Self.send(fd, "GET /a HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
      _ = Self.readResponse(fd)
      return fd
    }
    server.stop()
    let closed = await Self.onThread { Self.isClosed(fd) }
    Darwin.close(fd)
    #expect(closed, "a kept-alive connection doesn't outlive its server")
  }

  /// A body past `Responder.chunkSize` (a memory-mapped video) goes out in pieces, all of it in
  /// order, and the connection stays for the next request; a HEAD of it has its length and no body.
  @Test func largeBodiesKeepTheConnectionOpen() async throws {
    let size = LoopbackHTTPServer.Responder.chunkSize * 3 + 12345
    let file = FileManager.default.temporaryDirectory.appending(path: "LoopbackHTTPServerTests-\(UUID().uuidString)")
    try Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ $0 >> 11) }).write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    let body = try Data(contentsOf: file, options: .mappedIfSafe)
    let (server, port) = try await Self.start { request, responder in
      if request.path == "/big" {
        responder.send(status: 200, contentType: "video/mp4", body: body, omitBody: request.method == "HEAD")
      } else {
        Self.echo(request, responder)
      }
    }
    defer { server.stop() }
    let replies = await Self.onThread {
      let fd = Self.connect(port: port)
      defer { Darwin.close(fd) }
      Self.send(fd, "GET /big HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
      let big = Self.readLargeResponse(fd, bodyLength: size)
      Self.send(fd, "HEAD /big HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
      let head = Self.readResponse(fd, bodyless: true)
      Self.send(fd, "GET /next HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
      let next = Self.readResponse(fd)
      Self.send(fd, "GET /big HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n")
      let last = Self.readLargeResponse(fd, bodyLength: size)
      return (big, head, next, last, Self.isClosed(fd))
    }
    #expect(replies.0.head.contains("Content-Length: \(size)") && replies.0.head.contains("Connection: keep-alive"))
    #expect(replies.0.body == body, "every byte, in order")
    #expect(replies.1?.contains("Content-Length: \(size)") == true && replies.1?.hasSuffix("\r\n\r\n") == true, "a HEAD has the length but no body")
    #expect(replies.2?.hasSuffix("/next") == true, "the connection is kept after a large answer")
    #expect(replies.3.head.contains("Connection: close") && replies.3.body == body)
    #expect(replies.4, "closed after a large answer that asked to")
  }

  /// A body read from a file as it's sent (an imported video), whole and in order, then a HEAD of
  /// it and the next request on the same connection; a file shorter than its stated length ends
  /// the connection rather than send a short body.
  @Test func fileBodiesAreReadAsTheyreSent() async throws {
    let size = LoopbackHTTPServer.Responder.chunkSize * 2 + 777
    let file = FileManager.default.temporaryDirectory.appending(path: "LoopbackHTTPServerTests-\(UUID().uuidString)")
    let bytes = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 13) })
    try bytes.write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    let (server, port) = try await Self.start { request, responder in
      guard let handle = try? FileHandle(forReadingFrom: file) else { return responder.send(status: 500, body: Data()) }
      let length = request.path == "/short" ? size + 10 : size
      responder.send(status: 200, contentType: "video/quicktime", file: handle, length: length, omitBody: request.method == "HEAD")
    }
    defer { server.stop() }
    let replies = await Self.onThread {
      let fd = Self.connect(port: port)
      defer { Darwin.close(fd) }
      Self.send(fd, "GET /file HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
      let whole = Self.readLargeResponse(fd, bodyLength: size)
      Self.send(fd, "HEAD /file HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
      let head = Self.readResponse(fd, bodyless: true)
      Self.send(fd, "GET /short HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
      let short = Self.readLargeResponse(fd, bodyLength: size + 10)
      return (whole, head, short, Self.isClosed(fd))
    }
    #expect(replies.0.head.contains("Content-Length: \(size)") && replies.0.head.contains("Content-Type: video/quicktime"))
    #expect(replies.0.body == bytes)
    #expect(replies.1?.contains("Content-Length: \(size)") == true && replies.1?.hasSuffix("\r\n\r\n") == true, "a HEAD has the length but no body")
    #expect(replies.2.body.count < size + 10 && replies.3, "a short file ends the connection")
  }

  /// A client that stops reading part way through a large body is given up after `sendTimeout`,
  /// rather than holding its answer for good. (The bridge's connections count as another
  /// device's, so the server keeps track of them.)
  @Test func aStalledClientIsGivenUp() async throws {
    let body = Data(count: 64 << 20)
    let (server, port) = try await Self.start(sendTimeout: 0.3) { _, responder in
      responder.send(status: 200, contentType: "video/mp4", body: body)
    }
    defer { server.stop() }
    // Never reads: the server's writes back up until a chunk waits past the timeout.
    let fd = await Self.onThread {
      let fd = Self.connect(port: port)
      Self.send(fd, "GET /big HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
      return fd
    }
    defer { Darwin.close(fd) }
    let deadline = ContinuousClock.now + .seconds(60)
    while server.remoteConnectionCount == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
    let opened = server.remoteConnectionCount > 0
    while server.remoteConnectionCount > 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
    #expect(opened, "the connection was seen open")
    #expect(server.remoteConnectionCount == 0, "the stalled connection was ended")
  }

  /// One response's head, read a byte at a time, then its `bodyLength`-byte body in bulk.
  private static func readLargeResponse(_ fd: Int32, bodyLength: Int) -> (head: String, body: Data) {
    var head = Data()
    var byte: UInt8 = 0
    while head.firstRange(of: Data("\r\n\r\n".utf8)) == nil, Darwin.read(fd, &byte, 1) == 1 { head.append(byte) }
    var body = Data()
    var buffer = [UInt8](repeating: 0, count: 1 << 16)
    while body.count < bodyLength {
      let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, min($0.count, bodyLength - body.count)) }
      guard count > 0 else { break }
      body.append(contentsOf: buffer[0..<count])
    }
    return (String(decoding: head, as: UTF8.self), body)
  }

  @Test func reasonPhrases() {
    #expect(LoopbackHTTPServer.Responder.reason(for: 202) == "Accepted")
    #expect(LoopbackHTTPServer.Responder.reason(for: 304) == "Not Modified")
    #expect(LoopbackHTTPServer.Responder.reason(for: 429) == "Too Many Requests")
    #expect(LoopbackHTTPServer.Responder.reason(for: 500) == "Internal Server Error")
    #expect(LoopbackHTTPServer.Responder.reason(for: 503) == "Service Unavailable")
  }

  /// A 304 has no body and no length, and the connection stays for the next request.
  @Test func notModifiedHasNoBody() async throws {
    let (server, port) = try await Self.start { request, responder in
      if request.path == "/cached" {
        responder.send(status: 304, headers: ["ETag": "\"x\""], body: Data("ignored".utf8))
      } else {
        Self.echo(request, responder)
      }
    }
    defer { server.stop() }
    let replies = await Self.onThread {
      let fd = Self.connect(port: port)
      defer { Darwin.close(fd) }
      Self.send(fd, "GET /cached HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
      let cached = Self.readResponse(fd, bodyless: true)
      Self.send(fd, "GET /next HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
      return (cached, Self.readResponse(fd))
    }
    #expect(replies.0?.hasPrefix("HTTP/1.1 304 Not Modified") == true)
    #expect(replies.0?.contains("Content-Length") == false && replies.0?.hasSuffix("\r\n\r\n") == true)
    #expect(replies.1?.hasSuffix("/next") == true, "the body wasn't sent, so the next answer reads cleanly")
  }
}
