import Foundation
import Testing
import Fizzy
@testable import FizzySDKCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Two pages of boards. Page 1 always carries an ETag (so the SDK store keeps
/// it); page 2 only when `page2Stored`. `failing` answers 500. With
/// `revalidates`, a request carrying a page's ETag as If-None-Match is
/// answered 304.
final class TwoPages: Transport, @unchecked Sendable {
    static let listURL = "https://app.fizzy.do/999/boards.json"
    private let lock = NSLock()
    private var _requests: [String] = []
    private var _sent: [RequestOptions?] = []
    private var _failing = false
    let page2Stored: Bool
    let revalidates: Bool

    init(page2Stored: Bool, revalidates: Bool = false) {
        self.page2Stored = page2Stored
        self.revalidates = revalidates
    }

    var requests: [String] { lock.withLock { _requests } }
    var policies: [CachePolicy?] { lock.withLock { _sent.map { $0?[CachePolicy.Key.self] } } }
    var failing: Bool {
        get { lock.withLock { _failing } }
        set { lock.withLock { _failing = newValue } }
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try handle(request, nil)
    }

    func data(for request: URLRequest, requestOptions: RequestOptions) async throws -> (Data, URLResponse) {
        try handle(request, requestOptions)
    }

    private func handle(_ request: URLRequest, _ options: RequestOptions?) throws -> (Data, URLResponse) {
        let page = (request.url?.query ?? "").contains("page=2") ? 2 : 1
        let failing = lock.withLock { () -> Bool in
            _requests.append("page\(page)")
            _sent.append(options)
            return _failing
        }
        if failing {
            return (Data("{}".utf8), HTTPURLResponse(
                url: request.url!, statusCode: 500, httpVersion: "HTTP/1.1", headerFields: [:])!)
        }
        if revalidates, request.value(forHTTPHeaderField: "If-None-Match") == "\"page\(page)\"" {
            return (Data(), HTTPURLResponse(
                url: request.url!, statusCode: 304, httpVersion: "HTTP/1.1", headerFields: ["ETag": "\"page\(page)\""])!)
        }
        var headers = ["Content-Type": "application/json"]
        if page == 1 || page2Stored { headers["ETag"] = "\"page\(page)\"" }
        if page == 1 { headers["Link"] = "<\(Self.listURL)?page=2>; rel=\"next\"" }
        return (CachePolicyTests.list(page == 1 ? ["1", "2"] : ["3"]), HTTPURLResponse(
            url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!)
    }
}

/// Cached-then-fresh walks (basecamp-sdk SPEC §13 "Reactive reads",
/// observePages): the cached prefix of a walk, then the network walk. Ported
/// from basecamp-sdk's ObservePagesTests, adapted to Fizzy's boards.
@Suite("Observe pages")
struct ObservePagesTests {
    typealias AsyncExecutor = ObserveTests.AsyncExecutor

    static func collect<T>(
        _ stream: AsyncThrowingStream<ObservedPages<T>, any Error>
    ) async -> ([ObservedPages<T>], (any Error)?) {
        var emissions: [ObservedPages<T>] = []
        do {
            for try await emission in stream { emissions.append(emission) }
            return (emissions, nil)
        } catch {
            return (emissions, error)
        }
    }

    static func observe(_ client: FizzyClient, _ options: RequestOptions = .init()) -> AsyncThrowingStream<ObservedPages<Board>, any Error> {
        client.observePages(requestOptions: options) { continuation, options in
            try await client.boards.listPage(accountId: "999", continuation: continuation, requestOptions: options)
        }
    }

    static func client(_ server: TwoPages, enableCache: Bool = false, maxPages: Int = 10_000) -> FizzyClient {
        FizzyClient(
            tokenProvider: StaticTokenProvider("test-token"), userAgent: "test-suite",
            config: FizzyConfig(enableCache: enableCache, maxPages: maxPages), transport: server)
    }

    @Test func aCachedPrefixThenAMissEmitsThePrefixIncompleteThenTheNetworkWalk() async throws {
        let server = TwoPages(page2Stored: false)
        let client = Self.client(server, enableCache: true)
        _ = try await client.boards.listPage(accountId: "999")  // stores page 1

        let (emissions, error) = await Self.collect(Self.observe(client))

        #expect(error == nil)
        #expect(emissions.map(\.source) == [.cache, .network])
        #expect(emissions.map(\.pages.count) == [1, 2])
        #expect(emissions.map(\.complete) == [false, true])
        #expect(emissions.last?.pages.flatMap(\.items).map(\.id) == ["1", "2", "3"])
        #expect(server.requests == ["page1", "page1", "page2"], "the cache pass sent nothing")
    }

    @Test func aWhollyCachedWalkIsACompleteCacheEmission() async throws {
        let server = TwoPages(page2Stored: true)
        let client = Self.client(server, enableCache: true)
        _ = try await client.boards.list(accountId: "999")  // stores both pages

        let (emissions, error) = await Self.collect(Self.observe(client))

        #expect(error == nil)
        #expect(emissions.map(\.source) == [.cache, .network])
        #expect(emissions.map(\.pages.count) == [2, 2])
        #expect(emissions.map(\.complete) == [true, true])
    }

    @Test func nothingCachedEmitsTheNetworkWalkAlone() async throws {
        let server = TwoPages(page2Stored: true)
        let client = Self.client(server, enableCache: true)

        let (emissions, error) = await Self.collect(Self.observe(client))

        #expect(error == nil)
        #expect(emissions.map(\.source) == [.network])
        #expect(server.requests == ["page1", "page2"])
    }

    @Test func withNoStoreAndNoExecutorOnlyTheNetworkPassRuns() async throws {
        let server = TwoPages(page2Stored: true)
        let client = Self.client(server)

        let (emissions, error) = await Self.collect(Self.observe(client))

        #expect(error == nil)
        #expect(emissions.map(\.source) == [.network])
        #expect(emissions.map(\.complete) == [true])
        #expect(emissions.first?.pages.flatMap(\.items).map(\.id) == ["1", "2", "3"])
        #expect(server.requests == ["page1", "page2"], "no cache pass went to the origin")
        #expect(server.policies == [.networkOnly, .networkOnly])
    }

    /// A network walk stopped by maxPages with a next link left is not
    /// complete: a reader that reconciles deletions on complete must not drop
    /// what it never read.
    @Test func aNetworkWalkCutShortByMaxPagesIsIncomplete() async throws {
        let server = TwoPages(page2Stored: true)

        let (emissions, error) = await Self.collect(Self.observe(Self.client(server, maxPages: 1)))

        #expect(error == nil)
        #expect(emissions.map(\.source) == [.network])
        #expect(emissions.map(\.complete) == [false])
        #expect(emissions.last?.pages.last?.next != nil)
        #expect(server.requests == ["page1"])
    }

    @Test(arguments: [2, 3])
    func aNetworkWalkThatEndsUnderTheCapIsComplete(cap: Int) async throws {
        let server = TwoPages(page2Stored: true)

        let (emissions, error) = await Self.collect(Self.observe(Self.client(server, maxPages: cap)))

        #expect(error == nil)
        #expect(emissions.map(\.complete) == [true])
        #expect(emissions.last?.pages.last?.next == nil)
        #expect(server.requests == ["page1", "page2"])
    }

    /// The cache pass is capped too: an executor that holds both pages, on a
    /// client capped at one, yields one cached page, not complete.
    @Test func theCachePassStopsAtMaxPages() async throws {
        let executor = AsyncExecutor { Self.pagedResponse($0) }
        let client = try FizzyClient(executor: executor, userAgent: "test-suite", config: FizzyConfig(maxPages: 1))

        let (emissions, error) = await Self.collect(Self.observe(client))

        #expect(error == nil)
        #expect(emissions.map(\.source) == [.cache, .network])
        #expect(emissions.map(\.pages.count) == [1, 1])
        #expect(emissions.map(\.complete) == [false, false])
        #expect(executor.seen.map { $0.requestOptions[CachePolicy.Key.self] } == [.cacheOnly, .networkOnly])
    }

    @Test func aNetworkErrorAfterTheCacheEmissionEndsTheStreamWithIt() async throws {
        let server = TwoPages(page2Stored: true)
        let client = Self.client(server, enableCache: true)
        _ = try await client.boards.list(accountId: "999")
        server.failing = true

        let (emissions, error) = await Self.collect(Self.observe(client))

        #expect(emissions.map(\.source) == [.cache], "the cached emission stands")
        #expect(emissions.first?.pages.count == 2)
        guard case .api? = error as? FizzyError else {
            Issue.record("expected the 500 as api_error, got \(String(describing: error))")
            return
        }
    }

    static func pagedResponse(_ request: ExecutorRequest, notModified: Bool = false) -> ExecutorResponse {
        let page = request.url.query == nil ? 1 : 2
        let headers = page == 1
            ? ["Content-Type": "application/json", "Link": "<\(TwoPages.listURL)?page=2>; rel=\"next\""]
            : ["Content-Type": "application/json"]
        return ExecutorResponse(
            status: 200, headers: headers, body: CachePolicyTests.list(page == 1 ? ["1", "2"] : ["3"]),
            notModified: notModified)
    }

    @Test func underAnAppExecutorTheCachePassIsOneExecutePerPageWithTheCallersOptions() async throws {
        let executor = AsyncExecutor { request in
            if request.requestOptions[CachePolicy.Key.self] == .cacheOnly, request.url.query != nil {
                throw ExecutorError.cacheMiss
            }
            return Self.pagedResponse(request)
        }
        let client = try ExecutorTests.client(executor)

        let (emissions, error) = await Self.collect(Self.observe(client, RequestOptions(headers: ["X-Tag": "t"])))

        #expect(error == nil)
        #expect(emissions.map(\.source) == [.cache, .network])
        #expect(emissions.map(\.complete) == [false, true])
        #expect(executor.seen.map { $0.requestOptions[CachePolicy.Key.self] } == [.cacheOnly, .cacheOnly, .networkOnly, .networkOnly])
        #expect(executor.seen.allSatisfy { $0.header("X-Tag") == "t" })
    }

    @Test func cancellingTheConsumerCancelsTheReadInFlight() async throws {
        let started = ObserveTests.Flag(), cancelled = ObserveTests.Flag()
        let executor = AsyncExecutor { request in
            if request.requestOptions[CachePolicy.Key.self] == .cacheOnly { throw ExecutorError.cacheMiss }
            started.set()
            do {
                try await Task.sleep(nanoseconds: 30_000_000_000)
            } catch {
                cancelled.set()
                throw error
            }
            return Self.pagedResponse(request)
        }
        let client = try ExecutorTests.client(executor)
        let consumer = Task { @Sendable () async -> Int in
            await Self.collect(Self.observe(client)).0.count
        }
        for _ in 0..<500 where !started.value { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(started.value)
        consumer.cancel()
        _ = await consumer.value

        for _ in 0..<500 where !cancelled.value { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(cancelled.value, "the in-flight read saw the cancellation")
    }

    /// Opens once; a wait on it ignores cancellation, as a page callback
    /// that finishes its read anyway does.
    final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var opened = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
                let go = lock.withLock { () -> Bool in
                    if opened { return true }
                    waiters.append(waiter)
                    return false
                }
                if go { waiter.resume() }
            }
        }

        func open() {
            let woken = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                opened = true
                defer { waiters = [] }
                return waiters
            }
            woken.forEach { $0.resume() }
        }
    }

    final class Continuations: @unchecked Sendable {
        private let lock = NSLock()
        private var _seen: [String?] = []
        var seen: [String?] { lock.withLock { _seen } }
        func append(_ continuation: String?) { lock.withLock { _seen.append(continuation) } }
    }

    /// A page callback that returns a page with a next link after the stream
    /// was cancelled is the last one called, in the cache pass (with the ETag
    /// cache) and in the network pass (without it).
    @Test(arguments: [true, false])
    func noPageIsReadAfterCancellation(enableCache: Bool) async throws {
        let client = Self.client(TwoPages(page2Stored: true), enableCache: enableCache)
        let entered = ObserveTests.Flag(), returned = ObserveTests.Flag()
        let gate = Gate(), calls = Continuations()
        let stream = client.observePages { continuation, _ -> Page<Board> in
            calls.append(continuation)
            if continuation == nil {
                entered.set()
                await gate.wait()
                returned.set()
            }
            return Page([], next: continuation == nil ? "\(TwoPages.listURL)?page=2" : nil, totalCount: nil)
        }
        let consumer = Task { @Sendable () async -> Int in await Self.collect(stream).0.count }
        for _ in 0..<500 where !entered.value { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(entered.value)
        consumer.cancel()
        _ = await consumer.value
        gate.open()
        for _ in 0..<500 where !returned.value { try await Task.sleep(nanoseconds: 10_000_000) }
        try await Task.sleep(nanoseconds: 200_000_000)

        #expect(calls.seen == [nil], "page 1 returned after cancellation, and page 2 was never read")
    }

    // MARK: - notModified (SPEC §13 "Reactive reads", observePages)

    @Test func aWalkTheStoreAnsweredWith304sIsNotModified() async throws {
        let server = TwoPages(page2Stored: true, revalidates: true)
        let client = Self.client(server, enableCache: true)

        let (first, firstError) = await Self.collect(Self.observe(client))
        let (second, secondError) = await Self.collect(Self.observe(client))

        #expect(firstError == nil)
        #expect(secondError == nil)
        #expect(first.map(\.notModified) == [false], "two 200s")
        #expect(second.map(\.source) == [.cache, .network])
        #expect(second.map(\.notModified) == [false, true])
        #expect(second.last?.pages.flatMap(\.items).map(\.id) == ["1", "2", "3"])
    }

    @Test func oneFreshPageMakesTheWalkNotNotModified() async throws {
        let server = TwoPages(page2Stored: false, revalidates: true)
        let client = Self.client(server, enableCache: true)
        _ = try await client.boards.list(accountId: "999")  // stores page 1 only

        let (emissions, error) = await Self.collect(Self.observe(client))

        #expect(error == nil)
        #expect(emissions.map(\.source) == [.cache, .network])
        #expect(emissions.map(\.notModified) == [false, false], "page 1 was a 304, page 2 a fresh 200")
    }

    /// Pages from an app executor; a network page is flagged notModified when
    /// its number is in `revalidated`, and a cache-only one always is.
    static func flaggingExecutor(_ revalidated: Set<Int>) -> AsyncExecutor {
        AsyncExecutor { request in
            let page = request.url.query == nil ? 1 : 2
            let cacheOnly = request.requestOptions[CachePolicy.Key.self] == .cacheOnly
            return pagedResponse(request, notModified: cacheOnly || revalidated.contains(page))
        }
    }

    @Test(arguments: [(Set([1, 2]), true), (Set([1]), false)])
    func underAnAppExecutorAWalkIsNotModifiedOnlyWhenEveryPageIsFlagged(revalidated: Set<Int>, expected: Bool) async throws {
        let client = try ExecutorTests.client(Self.flaggingExecutor(revalidated))

        let (emissions, error) = await Self.collect(Self.observe(client))

        #expect(error == nil)
        #expect(emissions.map(\.source) == [.cache, .network])
        #expect(emissions.map(\.notModified) == [false, expected], "a cache emission is never notModified")
    }

    @Test func observedPagesDefaultsNotModifiedToFalse() {
        #expect(!ObservedPages<Board>(pages: [], source: .network, complete: true).notModified)
    }
}
