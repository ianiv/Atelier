@testable import Atelier
import Foundation
import Testing

/// `CatalogFetcher`, behind `CommunityCatalog`: at most one fetch per interval, counted from the
/// last attempt whether it worked or not; Refresh (`force`) fetches at once; callers share a fetch
/// under way; the last good response outlasts a relaunch.
@Suite(.tags(.smoke))
@MainActor
struct CommunityCatalogTests {
  final class Clock {
    var now = Date(timeIntervalSinceReferenceDate: 800_000_000)
  }

  /// Answers each download with the next response, nil for a failure.
  final class Server {
    var responses: [Data?]
    var calls = 0
    var gate: Gate?

    init(_ responses: [String?]) {
      self.responses = responses.map { $0.map { Data($0.utf8) } }
    }

    func download() async -> Data? {
      calls += 1
      await gate?.wait()
      return responses.isEmpty ? nil : responses.removeFirst()
    }
  }

  /// Holds a download until it's opened.
  final class Gate {
    private var opened = false
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
      guard !opened else { return }
      await withCheckedContinuation { continuation = $0 }
    }

    func open() {
      opened = true
      continuation?.resume()
      continuation = nil
    }
  }

  private let interval: TimeInterval = 12 * 60 * 60

  private func makeFetcher(
    _ server: Server, clock: Clock, store: MemoryCatalogStore = MemoryCatalogStore(), allowsFetching: Bool = true
  ) -> CatalogFetcher<String> {
    CatalogFetcher(
      interval: interval, allowsFetching: allowsFetching, store: store, now: { clock.now },
      download: { await server.download() },
      decode: { data in String(data: data, encoding: .utf8).flatMap { $0.isEmpty ? nil : $0 } })
  }

  @Test func fetchesAtMostOncePerInterval() async {
    let clock = Clock()
    let server = Server(["a", "b"])
    let fetcher = makeFetcher(server, clock: clock)
    #expect(await fetcher.current() == "a")
    clock.now += interval - 1
    #expect(await fetcher.current() == "a")
    #expect(server.calls == 1)
    clock.now += 1
    #expect(await fetcher.current() == "b")
    #expect(server.calls == 2)
  }

  @Test func aFailedAttemptAlsoWaitsTheInterval() async {
    let clock = Clock()
    let server = Server([nil, "a"])
    let fetcher = makeFetcher(server, clock: clock)
    #expect(await fetcher.current() == nil)
    clock.now += 60
    #expect(await fetcher.current() == nil)
    #expect(server.calls == 1)
    clock.now += interval
    #expect(await fetcher.current() == "a")
    #expect(server.calls == 2)
  }

  @Test func aFailureKeepsTheLastGoodValue() async {
    let clock = Clock()
    let server = Server(["a", nil, ""])
    let fetcher = makeFetcher(server, clock: clock)
    #expect(await fetcher.current() == "a")
    #expect(await fetcher.current(force: true) == "a")
    // A response that doesn't decode is no better than a failure.
    #expect(await fetcher.current(force: true) == "a")
    #expect(server.calls == 3)
    #expect(fetcher.version == 1)
  }

  @Test func forceFetchesAtOnce() async {
    let clock = Clock()
    let server = Server([nil, "a"])
    let fetcher = makeFetcher(server, clock: clock)
    #expect(await fetcher.current() == nil)
    #expect(await fetcher.current(force: true) == "a")
    #expect(server.calls == 2)
    // And restarts the interval.
    clock.now += interval - 1
    #expect(await fetcher.current() == "a")
    #expect(server.calls == 2)
  }

  @Test func theSameResponseKeepsTheVersion() async {
    let clock = Clock()
    let server = Server(["a", "a", "b"])
    let fetcher = makeFetcher(server, clock: clock)
    _ = await fetcher.current()
    #expect(fetcher.version == 1)
    _ = await fetcher.current(force: true)
    #expect(fetcher.version == 1)
    _ = await fetcher.current(force: true)
    #expect(fetcher.version == 2)
  }

  @Test func theSavedCopyAndAttemptOutlastARelaunch() async {
    let clock = Clock()
    let store = MemoryCatalogStore()
    let first = Server(["a"])
    #expect(await makeFetcher(first, clock: clock, store: store).current() == "a")
    #expect(store.data == Data("a".utf8))
    clock.now += 60
    let second = Server(["b"])
    let relaunched = makeFetcher(second, clock: clock, store: store)
    #expect(await relaunched.current() == "a")
    #expect(relaunched.version == 1)
    #expect(second.calls == 0)
    clock.now += interval
    #expect(await relaunched.current() == "b")
    #expect(store.data == Data("b".utf8))
  }

  @Test func aFailedAttemptOutlastsARelaunch() async {
    let clock = Clock()
    let store = MemoryCatalogStore()
    _ = await makeFetcher(Server([nil]), clock: clock, store: store).current()
    let second = Server(["a"])
    #expect(await makeFetcher(second, clock: clock, store: store).current() == nil)
    #expect(second.calls == 0)
  }

  @Test func anAttemptInTheFutureIsDue() async {
    let clock = Clock()
    let store = MemoryCatalogStore()
    store.lastAttempt = clock.now + 3600
    let server = Server(["a"])
    #expect(await makeFetcher(server, clock: clock, store: store).current() == "a")
    #expect(server.calls == 1)
  }

  @Test func callersShareAFetchUnderWay() async {
    let clock = Clock()
    let server = Server(["a", "b"])
    let gate = Gate()
    server.gate = gate
    let fetcher = makeFetcher(server, clock: clock)
    let first = Task { await fetcher.current() }
    while server.calls == 0 { await Task.yield() }
    let second = Task { await fetcher.current(force: true) }
    for _ in 0..<20 { await Task.yield() }
    #expect(server.calls == 1)
    gate.open()
    #expect(await first.value == "a")
    #expect(await second.value == "a")
    #expect(server.calls == 1)
    // The next forced call starts a fetch of its own.
    #expect(await fetcher.current(force: true) == "b")
    #expect(server.calls == 2)
  }

  @Test func withoutFetchingItServesOnlyTheSavedCopy() async {
    let clock = Clock()
    let store = MemoryCatalogStore()
    store.data = Data("saved".utf8)
    let server = Server(["a"])
    let fetcher = makeFetcher(server, clock: clock, store: store, allowsFetching: false)
    #expect(await fetcher.current() == "saved")
    #expect(await fetcher.current(force: true) == "saved")
    #expect(server.calls == 0)
    #expect(store.lastAttempt == nil)
  }
}
