import Foundation
import Testing
import Fizzy
@testable import FizzySDKCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Cached-then-fresh reads (basecamp-sdk SPEC §13 "Cache Policy and Reactive
/// Reads"): observe over an app executor that caches, over the default stack
/// with the ETag cache as its store, and with neither. Ported from
/// basecamp-sdk's ObserveTests, ETagStoreTests, ETagCachePolicyTests and
/// ExecutorErrorPassThroughTests, adapted to Fizzy's boards.
@Suite("Observe")
struct ObserveTests {
    typealias Recorder = RequestOptionsTests.Recorder
    static let json = ["Content-Type": "application/json"]

    static func board(_ name: String, id: String = "1") -> Data {
        Data(CachePolicyTests.board(id, name: name).utf8)
    }

    /// An executor whose handler may suspend (ExecutorTests.AppExecutor's
    /// can't), recording each request.
    final class AsyncExecutor: RequestExecutor, @unchecked Sendable {
        private let lock = NSLock()
        private var _seen: [ExecutorRequest] = []
        private let handler: @Sendable (ExecutorRequest) async throws -> ExecutorResponse

        init(_ handler: @escaping @Sendable (ExecutorRequest) async throws -> ExecutorResponse) {
            self.handler = handler
        }

        var seen: [ExecutorRequest] { lock.withLock { _seen } }

        func execute(_ request: ExecutorRequest) async throws -> ExecutorResponse {
            lock.withLock { _seen.append(request) }
            return try await handler(request)
        }
    }

    /// An executor with its own store: an only-if-cached request is answered
    /// from it or misses; anything else goes to `network` and is stored.
    final class CachingExecutor: RequestExecutor, @unchecked Sendable {
        private let lock = NSLock()
        private var store: [URL: Data] = [:]
        private var _seen: [ExecutorRequest] = []
        let network: @Sendable (ExecutorRequest) async throws -> Data

        init(network: @escaping @Sendable (ExecutorRequest) async throws -> Data) { self.network = network }

        var seen: [ExecutorRequest] { lock.withLock { _seen } }
        func seed(_ url: URL, _ body: Data) { lock.withLock { store[url] = body } }

        func execute(_ request: ExecutorRequest) async throws -> ExecutorResponse {
            lock.withLock { _seen.append(request) }
            if request.header("Cache-Control") == "only-if-cached" {
                #expect(request.requestOptions[CachePolicy.Key.self] == .cacheOnly)
                guard let body = lock.withLock({ store[request.url] }) else { throw ExecutorError.cacheMiss }
                return ExecutorResponse(status: 200, headers: ObserveTests.json, body: body)
            }
            let body = try await network(request)
            lock.withLock { store[request.url] = body }
            return ExecutorResponse(status: 200, headers: ObserveTests.json, body: body)
        }
    }

    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var _value = false
        var value: Bool { lock.withLock { _value } }
        func set() { lock.withLock { _value = true } }
    }

    static let boardURL = URL(string: "https://app.fizzy.do/999/boards/1")!

    static func collect<T>(_ stream: AsyncThrowingStream<Observed<T>, any Error>) async -> ([Observed<T>], (any Error)?) {
        var emissions: [Observed<T>] = []
        do {
            for try await emission in stream { emissions.append(emission) }
            return (emissions, nil)
        } catch {
            return (emissions, error)
        }
    }

    static func client(_ executor: any RequestExecutor) throws -> FizzyClient {
        try ExecutorTests.client(executor)
    }

    static func get(_ client: FizzyClient, _ id: String = "1", _ options: RequestOptions) async throws -> Board {
        try await client.boards.get(accountId: "999", boardId: id, requestOptions: options)
    }

    // MARK: - Under an app executor

    @Test func observeEmitsCacheThenNetworkWhenStored() async throws {
        let executor = CachingExecutor { _ in Self.board("new") }
        executor.seed(Self.boardURL, Self.board("old"))
        let client = try Self.client(executor)

        let (emissions, error) = await Self.collect(client.observe { try await Self.get(client, "1", $0) })

        #expect(error == nil)
        #expect(emissions.map(\.source) == [.cache, .network])
        #expect(emissions.map(\.value.name) == ["old", "new"])
        #expect(emissions.map(\.notModified) == [false, false])
        #expect(executor.seen.count == 2, "one execute per pass")
        #expect(executor.seen.last?.requestOptions[CachePolicy.Key.self] == .networkOnly)
        #expect(executor.seen.last?.header("Cache-Control") == "no-cache")
    }

    /// Stores only what a networkOnly read brings back; answers cacheOnly from
    /// storage and anything else from the origin without storing it.
    final class NetworkOnlyStoringExecutor: RequestExecutor, @unchecked Sendable {
        private let lock = NSLock()
        private var store: [URL: Data] = [:]

        func execute(_ request: ExecutorRequest) async throws -> ExecutorResponse {
            switch request.requestOptions[CachePolicy.Key.self] {
            case .cacheOnly?:
                guard let body = lock.withLock({ store[request.url] }) else { throw ExecutorError.cacheMiss }
                return ExecutorResponse(status: 200, headers: ObserveTests.json, body: body)
            case .networkOnly?:
                let body = ObserveTests.board("origin")
                lock.withLock { store[request.url] = body }
                return ExecutorResponse(status: 200, headers: ObserveTests.json, body: body)
            default:
                return ExecutorResponse(status: 200, headers: ObserveTests.json, body: ObserveTests.board("origin"))
            }
        }
    }

    @Test func observesNetworkPassStoresSoTheNextObserveStartsFromTheCache() async throws {
        let client = try Self.client(NetworkOnlyStoringExecutor())
        let read: @Sendable (RequestOptions) async throws -> Board = { try await Self.get(client, "1", $0) }

        let (first, firstError) = await Self.collect(client.observe(read))
        let (second, secondError) = await Self.collect(client.observe(read))

        #expect(firstError == nil)
        #expect(secondError == nil)
        #expect(first.map(\.source) == [.network])
        #expect(second.map(\.source) == [.cache, .network])
    }

    @Test func observeEmitsOnceWhenNothingStored() async throws {
        let executor = CachingExecutor { _ in Self.board("fresh") }
        let client = try Self.client(executor)

        let (emissions, error) = await Self.collect(client.observe { try await Self.get(client, "1", $0) })

        #expect(error == nil)
        #expect(emissions.map(\.source) == [.network])
        #expect(emissions.map(\.value.name) == ["fresh"])
        #expect(executor.seen.count == 2, "the miss cost an execute, not a network request")
    }

    @Test func aNetworkErrorAfterTheCacheEmissionEndsTheStreamWithIt() async throws {
        let executor = CachingExecutor { _ in throw URLError(.notConnectedToInternet) }
        executor.seed(Self.boardURL, Self.board("old"))
        let client = try Self.client(executor)

        let (emissions, error) = await Self.collect(client.observe { try await Self.get(client, "1", $0) })

        #expect(emissions.map(\.source) == [.cache], "the cached emission stands")
        #expect(emissions.first?.value.name == "old")
        #expect((error as? URLError)?.code == .notConnectedToInternet, "the executor's own error, as thrown")
    }

    @Test func anExecutorsOwnErrorSurfacesFromObserveAndObservePagesAsThrown() async throws {
        let thrown = ExecutorTests.AppError()
        let client = try Self.client(AsyncExecutor { request in
            if request.requestOptions[CachePolicy.Key.self] == .cacheOnly { throw ExecutorError.cacheMiss }
            throw thrown
        })

        let (_, observed) = await Self.collect(client.observe { try await Self.get(client, "1", $0) })
        #expect((observed as? ExecutorTests.AppError) === thrown, "observe: got \(String(describing: observed))")

        var observedPages: (any Error)?
        do {
            for try await _ in client.observePages({ continuation, options in
                try await client.boards.listPage(accountId: "999", continuation: continuation, requestOptions: options)
            }) {}
        } catch { observedPages = error }
        #expect((observedPages as? ExecutorTests.AppError) === thrown, "observePages: got \(String(describing: observedPages))")
    }

    @Test func observePolicyOverridesTheCallersAndKeepsTheirHeaders() async throws {
        let executor = CachingExecutor { _ in Self.board("p") }
        let client = try Self.client(executor)
        let options = RequestOptions(headers: ["X-Tag": "t"]).with(CachePolicy.Key.self, .networkOnly)

        _ = await Self.collect(client.observe(requestOptions: options) { try await Self.get(client, "1", $0) })

        #expect(executor.seen.map { $0.requestOptions[CachePolicy.Key.self] } == [.cacheOnly, .networkOnly])
        #expect(executor.seen.map { $0.header("X-Tag") } == ["t", "t"])
    }

    @Test func cancellingObserveCancelsTheRequestInFlight() async throws {
        let started = Flag(), cancelled = Flag()
        let executor = CachingExecutor { _ in
            started.set()
            do {
                try await Task.sleep(nanoseconds: 30_000_000_000)
            } catch {
                cancelled.set()
                throw error
            }
            return Self.board("late")
        }
        executor.seed(Self.boardURL, Self.board("old"))
        let client = try Self.client(executor)
        let consumer = Task { @Sendable () async -> Int in
            await Self.collect(client.observe { try await Self.get(client, "1", $0) }).0.count
        }
        for _ in 0..<500 where !started.value { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(started.value)
        let begin = Date()
        consumer.cancel()
        let emissionCount = await consumer.value
        for _ in 0..<500 where !cancelled.value { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(cancelled.value, "the in-flight request saw the cancellation")
        #expect(Date().timeIntervalSince(begin) < 5, "the 30 s request was cancelled, not awaited")
        #expect(emissionCount == 1, "only the cached emission")
    }

    // MARK: - With no store and no executor

    @Test func observeWithoutAStoreOrExecutorEmitsOnceFromANetworkOnlyRead() async throws {
        let t = Recorder { _, _ in RequestOptionsTests.ok(Self.board("fresh")) }
        let client = RequestOptionsTests.client(t)

        let (emissions, _) = await Self.collect(client.observe { try await Self.get(client, "1", $0) })

        #expect(emissions.map(\.source) == [.network])
        #expect(emissions.map(\.notModified) == [false])
        #expect(t.sent.count == 1, "no cache-only pass reaches the transport")
        #expect(t.sent.first?.request.value(forHTTPHeaderField: "Cache-Control") == "no-cache")
    }

    // MARK: - The ETag cache as the store

    @Test func observeRunsItsCachePassOverTheETagCache() async throws {
        let t = Recorder { _, _ in RequestOptionsTests.ok(headers: ["ETag": "\"v1\""]) }
        let client = RequestOptionsTests.client(t, enableCache: true)
        let read: @Sendable (RequestOptions) async throws -> Board = { try await Self.get(client, "1", $0) }

        let (first, _) = await Self.collect(client.observe(read))
        let (second, _) = await Self.collect(client.observe(read))

        #expect(first.map(\.source) == [.network])
        #expect(second.map(\.source) == [.cache, .network])
        #expect(t.sent.count == 2, "each observe made one network request; the cache passes sent nothing")
    }

    @Test func observeReportsNotModifiedWhenTheStoreAnsweredA304() async throws {
        let t = CachePolicyTests.revalidating()
        let client = RequestOptionsTests.client(t, enableCache: true)
        let read: @Sendable (RequestOptions) async throws -> Board = { try await Self.get(client, "1", $0) }

        let (first, _) = await Self.collect(client.observe(read))
        let (second, error) = await Self.collect(client.observe(read))

        #expect(error == nil)
        #expect(first.map(\.notModified) == [false], "a 200 is not notModified")
        #expect(second.map(\.source) == [.cache, .network])
        #expect(second.map(\.notModified) == [false, true])
    }

    @Test func observesCachePassWithACallerHeaderNeverReachesTheOrigin() async throws {
        let t = CachePolicyTests.revalidating()
        let client = RequestOptionsTests.client(t, enableCache: true)
        _ = try await Self.get(client, "1", .init())
        let before = t.sent.count

        let (emissions, _) = await Self.collect(client.observe(requestOptions: RequestOptions(headers: ["X-Trace": "1"])) {
            try await Self.get(client, "1", $0)
        })

        #expect(emissions.map(\.source) == [.network])
        #expect(t.sent.count == before + 1, "only the network pass was sent")
        #expect(t.sent.last?.request.value(forHTTPHeaderField: "Cache-Control") != "only-if-cached")
    }

    @Test func aPassMixingAStore304WithARequestTheStoreDidNotHandleIsNotNotModified() async throws {
        let t = CachePolicyTests.revalidating()
        let client = RequestOptionsTests.client(t, enableCache: true)
        _ = try await Self.get(client, "1", .init())

        let (emissions, _) = await Self.collect(client.observe { options in
            var traced = options
            traced.headers["X-Trace"] = "1"
            _ = try await Self.get(client, "2", traced)
            return try await Self.get(client, "1", options)
        })

        #expect(emissions.filter { $0.source == .network }.map(\.notModified) == [false],
                "one request in the pass was answered fresh")
    }

    /// Fizzy-only: the store never answers a redirected 304 (a redirect's
    /// target is another resource), so it is not a revalidation. A read that
    /// swallows that read's error and makes a real revalidation besides is
    /// still not notModified.
    @Test func aRedirected304IsNotARevalidation() async throws {
        let t = RedirectedNotModified()
        let client = RequestOptionsTests.client(t, enableCache: true)
        _ = try await Self.get(client, "1", .init())
        _ = try await Self.get(client, "2", .init())

        let (emissions, error) = await Self.collect(client.observe { options in
            let moved = try? await Self.get(client, "2", options)
            let board = try await Self.get(client, "1", options)
            return [board.name, moved?.name ?? "fallback"]
        })

        #expect(error == nil)
        #expect(emissions.map(\.source) == [.cache, .network])
        #expect(emissions.last?.value == ["B", "fallback"], "board 2's redirected 304 was not answered from the store")
        #expect(emissions.last?.notModified == false)

        let (control, _) = await Self.collect(client.observe { try await Self.get(client, "1", $0).name })
        #expect(control.last?.notModified == true, "control: board 1 alone is a revalidation")
    }

    // MARK: - An app executor's notModified (SPEC §13 "Revalidated responses")

    /// Answers a cache-only read from "storage" and a network read from the
    /// origin, flagging the network answer for the ids in `revalidated`.
    static func flagging(_ revalidated: Set<String>) -> AsyncExecutor {
        AsyncExecutor { request in
            let id = request.url.lastPathComponent
            if request.requestOptions[CachePolicy.Key.self] == .cacheOnly {
                return ExecutorResponse(status: 200, headers: json, body: board("same", id: id), notModified: true)
            }
            return ExecutorResponse(
                status: 200, headers: json, body: board("same", id: id), notModified: revalidated.contains(id))
        }
    }

    @Test func aFlaggedNetworkAnswerUnderAnAppExecutorIsNotModified() async throws {
        let client = try Self.client(Self.flagging(["1"]))

        let (emissions, error) = await Self.collect(client.observe { try await Self.get(client, "1", $0) })

        #expect(error == nil)
        #expect(emissions.map(\.source) == [.cache, .network])
        #expect(emissions.map(\.notModified) == [false, true], "a cache emission is never notModified, flag or not")
    }

    @Test(arguments: [(Set(["1"]), false), (Set(["1", "2"]), true)])
    func everyGetMustBeFlaggedForTheNetworkEmissionToBeNotModified(revalidated: Set<String>, expected: Bool) async throws {
        let client = try Self.client(Self.flagging(revalidated))

        let (emissions, error) = await Self.collect(client.observe { options in
            let one = try await Self.get(client, "1", options)
            let two = try await Self.get(client, "2", options)
            return [one.name, two.name]
        })

        #expect(error == nil)
        #expect(emissions.map(\.notModified) == [false, expected])
    }

    @Test func aFailedGetTheReadCatchesMakesTheNetworkEmissionNotNotModified() async throws {
        let client = try Self.client(AsyncExecutor { request in
            let id = request.url.lastPathComponent
            let cacheOnly = request.requestOptions[CachePolicy.Key.self] == .cacheOnly
            if id == "2" && !cacheOnly { throw URLError(.notConnectedToInternet) }
            return ExecutorResponse(status: 200, headers: Self.json, body: Self.board("same", id: id), notModified: true)
        })

        let (emissions, error) = await Self.collect(client.observe { options in
            let one = try await Self.get(client, "1", options)
            let two = try? await Self.get(client, "2", options)
            return [one.name, two?.name ?? "fallback"]
        })

        #expect(error == nil)
        #expect(emissions.map(\.value) == [["same", "same"], ["same", "fallback"]])
        #expect(emissions.map(\.notModified) == [false, false], "the fallback is not the cached value")
    }

    @Test func aReadThatSendsNothingIsNotNotModified() async throws {
        let client = try Self.client(Self.flagging(["1"]))

        let (emissions, error) = await Self.collect(client.observe { _ in 1 })

        #expect(error == nil)
        #expect(emissions.map(\.notModified) == [false, false])
    }

    /// A nested client's requests inside an app executor's execute are the
    /// executor's business: its store's 304 does not count toward the outer
    /// pass, only the response the executor returns.
    @Test func aNestedClientsRevalidationInsideExecuteDoesNotCount() async throws {
        let inner = RequestOptionsTests.client(CachePolicyTests.revalidating(), enableCache: true)
        _ = try await Self.get(inner, "1", .init())
        let outer = try Self.client(AsyncExecutor { request in
            if request.requestOptions[CachePolicy.Key.self] == .cacheOnly {
                return ExecutorResponse(status: 200, headers: Self.json, body: Self.board("B"))
            }
            _ = try await Self.get(inner, "1", .init())  // the inner store's 304
            return ExecutorResponse(status: 200, headers: Self.json, body: Self.board("B"))
        })

        let (emissions, _) = await Self.collect(outer.observe { try await Self.get(outer, "1", $0) })

        #expect(emissions.map(\.source) == [.cache, .network])
        #expect(emissions.last?.notModified == false, "the outer response carried no flag")
    }
}

/// Board 1 answers 200 with ETag "v1", or 304 to a request carrying it. Board
/// 2 answers 200 with ETag "v2"; once stored, a request carrying it gets a
/// 304 whose final URL is another resource, as a redirect's would be.
final class RedirectedNotModified: Transport, @unchecked Sendable {
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = request.url!
        let id = url.lastPathComponent
        let etag = "\"v\(id)\""
        if request.value(forHTTPHeaderField: "If-None-Match") == etag {
            let final = id == "2" ? URL(string: "https://app.fizzy.do/999/boards/moved")! : url
            return (Data(), HTTPURLResponse(url: final, statusCode: 304, httpVersion: "HTTP/1.1", headerFields: ["ETag": etag])!)
        }
        return (Data(CachePolicyTests.board(id).utf8), HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json", "ETag": etag])!)
    }
}
