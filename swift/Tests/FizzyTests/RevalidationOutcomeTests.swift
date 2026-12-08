import Foundation
import Testing
import Fizzy
@testable import FizzySDKCore
@testable import FizzyExecutorConformance
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Whether a request was a revalidation is its own outcome (basecamp-sdk SPEC
/// §13 "Revalidated responses", "Reactive reads"): every GET of an observe
/// pass counts, however it ended, and nothing another client does while it
/// runs — inside an auth strategy, say — can stand in for it.
@Suite("Revalidation outcomes")
struct RevalidationOutcomeTests {
    typealias Recorder = RequestOptionsTests.Recorder
    static let json = ["Content-Type": "application/json"]
    static let listURL = CachePolicyTests.listURL

    /// GetBoard with a fast retry policy, so a terminal failure ends quickly.
    static func get(_ client: FizzyClient, _ id: String, _ options: RequestOptions) async throws -> Board {
        try await client.boards.request(
            CachePolicyTests.getBoard, method: "GET", path: "/999/boards/\(id)",
            retryConfig: RequestOptionsTests.fastRetry, requestOptions: options)
    }

    /// Each board answers 200 with ETag "v<id>", or 304 to a request carrying
    /// it; the boards in `unreachable` throw a transport error instead.
    static func boards(unreachable: Set<String> = []) -> Recorder {
        Recorder { _, request in
            let id = request.url!.lastPathComponent
            if unreachable.contains(id) { throw URLError(.notConnectedToInternet) }
            return board(request)
        }
    }

    static func board(_ request: URLRequest) -> (Data, Int, [String: String]) {
        let id = request.url!.lastPathComponent
        let etag = "\"v\(id)\""
        if request.value(forHTTPHeaderField: "If-None-Match") == etag {
            return RequestOptionsTests.ok(Data(), status: 304, headers: ["ETag": etag])
        }
        return RequestOptionsTests.ok(Data(CachePolicyTests.board(id).utf8), headers: ["ETag": etag])
    }

    /// Page 1 of a two-page list (200 with ETag "p1", linking to page 2, or
    /// 304 to a request carrying it); page 2 is unreachable.
    static func pageOneOnly(_ request: URLRequest) throws -> (Data, Int, [String: String]) {
        if request.url?.query?.contains("page=2") == true { throw URLError(.notConnectedToInternet) }
        if request.value(forHTTPHeaderField: "If-None-Match") == "\"p1\"" {
            return RequestOptionsTests.ok(Data(), status: 304, headers: ["ETag": "\"p1\""])
        }
        return RequestOptionsTests.ok(CachePolicyTests.list(["1"]), headers: [
            "ETag": "\"p1\"", "Link": "<\(listURL)?page=2>; rel=\"next\"",
        ])
    }

    // MARK: - Every GET of the pass counts, however it ended

    @Test func aGetThatFailedTerminallyBesideAStore304IsNotNotModified() async throws {
        let client = RequestOptionsTests.client(Self.boards(unreachable: ["2"]), enableCache: true)
        _ = try await Self.get(client, "1", .init())

        let (emissions, error) = await ObserveTests.collect(client.observe { options in
            let one = try await Self.get(client, "1", options)
            let two = try? await Self.get(client, "2", options)
            return [one.name, two?.name ?? "fallback"]
        })

        #expect(error == nil)
        #expect(emissions.last?.source == .network)
        #expect(emissions.last?.value == ["B", "fallback"])
        #expect(emissions.last?.notModified == false, "board 2's read failed: the fallback is not a revalidation")
    }

    @Test func aCacheOnlyHitInsideTheNetworkPassIsNotNotModified() async throws {
        let t = Self.boards()
        let client = RequestOptionsTests.client(t, enableCache: true)
        _ = try await Self.get(client, "1", .init())
        _ = try await Self.get(client, "2", .init())

        let (emissions, error) = await ObserveTests.collect(client.observe { options in
            let one = try await Self.get(client, "1", options)
            let two = try await Self.get(client, "2", options.with(CachePolicy.Key.self, .cacheOnly))
            return [one.name, two.name]
        })

        #expect(error == nil)
        #expect(emissions.map(\.source) == [.cache, .network])
        #expect(emissions.last?.notModified == false, "board 2 was answered from the store without asking the origin")
        #expect(t.sent.count == 3, "only the network pass's board 1 was sent")
    }

    @Test func aCacheOnlyContinuationPageInsideTheNetworkPassIsNotNotModified() async throws {
        let client = RequestOptionsTests.client(CachePolicyTests.twoPageList(), enableCache: true)
        let first = try await client.boards.listPage(accountId: "999")
        _ = try await client.boards.listPage(accountId: "999", continuation: first.next)

        let (emissions, error) = await ObserveTests.collect(client.observe { options in
            let one = try await client.boards.listPage(accountId: "999", requestOptions: options)
            let two = try await client.boards.listPage(
                accountId: "999", continuation: one.next, requestOptions: options.with(CachePolicy.Key.self, .cacheOnly))
            return (one.items + two.items).map(\.id)
        })

        #expect(error == nil)
        #expect(emissions.last?.value == ["1", "2"])
        #expect(emissions.last?.notModified == false, "page 2 was answered from the store without asking the origin")
    }

    @Test func aContinuationPageThatFailedBesideAStore304IsNotNotModified() async throws {
        let t = Recorder { _, request in try Self.pageOneOnly(request) }
        let client = RequestOptionsTests.client(t, enableCache: true)
        _ = try await client.boards.listPage(accountId: "999")

        let (emissions, error) = await ObserveTests.collect(client.observe { options in
            let one = try await client.boards.listPage(accountId: "999", requestOptions: options)
            let two = try? await client.boards.listPage(accountId: "999", continuation: one.next, requestOptions: options)
            return (one.items + (two?.items ?? [])).map(\.id)
        })

        #expect(error == nil)
        #expect(emissions.last?.source == .network)
        #expect(emissions.last?.value == ["1"])
        #expect(emissions.last?.notModified == false, "page 2's read failed")
    }

    @Test func aRetryThatEndsInTheStores304IsNotModified() async throws {
        let failNext = CachePolicyTests.Box(0)
        let t = Recorder { _, request in
            if failNext.value == 1 {
                failNext.value = 0
                return RequestOptionsTests.ok(Data("{}".utf8), status: 503)
            }
            return Self.board(request)
        }
        let client = RequestOptionsTests.client(t, enableCache: true)
        _ = try await Self.get(client, "1", .init())
        failNext.value = 1

        let (emissions, error) = await ObserveTests.collect(client.observe { try await Self.get(client, "1", $0) })

        #expect(error == nil)
        #expect(t.sent.count == 3, "the warm read, the 503 and the retry")
        #expect(emissions.last?.notModified == true, "the call ended in the store's 304")
    }

    // MARK: - Another client's GET never stands in

    /// Reads board 1 on `inner` before every authentication.
    struct NestedReadAuth: AuthStrategy {
        let inner: FizzyClient

        func authenticate(_ request: inout URLRequest) async throws {
            _ = try await RevalidationOutcomeTests.get(inner, "1", .init())
            request.setValue("Bearer outer", forHTTPHeaderField: "Authorization")
        }
    }

    static let boardURL = URL(string: "https://app.fizzy.do/999/boards/1")!
    static let plainGet = ExecutorRequest(
        operation: CachePolicyTests.getBoard, method: "GET", url: boardURL, idempotent: true)
    static let cacheOnlyGet = ExecutorRequest(
        operation: CachePolicyTests.getBoard, method: "GET", url: boardURL,
        headers: ["Cache-Control": "only-if-cached"], idempotent: true, requestOptions: CachePolicyTests.cacheOnly)

    @Test func theDefaultExecutorsCacheOnlyHitIsNotFlaggedByARevalidationInItsAuthStrategy() async throws {
        let innerT = Self.boards()
        let inner = RequestOptionsTests.client(innerT, enableCache: true)
        _ = try await Self.get(inner, "1", .init())
        let outerT = Self.boards()
        let executor = DefaultExecutor(
            auth: NestedReadAuth(inner: inner), userAgent: "t", config: FizzyConfig(enableCache: true), transport: outerT)
        _ = try await executor.execute(Self.plainGet)
        let (innerBefore, outerBefore) = (innerT.sent.count, outerT.sent.count)

        let hit = try await executor.execute(Self.cacheOnlyGet)

        #expect(hit.status == 200)
        #expect(innerT.sent.count == innerBefore + 1, "the auth strategy's read went out (and was its store's 304)")
        #expect(innerT.sent.last?.request.value(forHTTPHeaderField: "If-None-Match") == "\"v1\"")
        #expect(outerT.sent.count == outerBefore, "the cache-only answer sent nothing")
        #expect(!hit.notModified, "the inner client's 304 is not this execute's")
    }

    @Test func theDefaultExecutorsStore304IsFlaggedWhateverItsAuthStrategyRead() async throws {
        let inner = RequestOptionsTests.client(Recorder { _, _ in RequestOptionsTests.ok() }, enableCache: true)
        let outerT = Self.boards()
        let executor = DefaultExecutor(
            auth: NestedReadAuth(inner: inner), userAgent: "t", config: FizzyConfig(enableCache: true), transport: outerT)
        _ = try await executor.execute(Self.plainGet)

        let second = try await executor.execute(Self.plainGet)

        #expect(outerT.sent.last?.request.value(forHTTPHeaderField: "If-None-Match") == "\"v1\"")
        #expect(second.notModified, "its own store answered the origin's 304; the inner fresh 200 is not its")
    }

    @Test func anAuthStrategysFreshReadDoesNotCountTowardTheClientsObservePass() async throws {
        let inner = RequestOptionsTests.client(Recorder { _, _ in RequestOptionsTests.ok() }, enableCache: true)
        let client = RequestOptionsTests.client(Self.boards(), auth: NestedReadAuth(inner: inner), enableCache: true)
        _ = try await Self.get(client, "1", .init())

        let (emissions, error) = await ObserveTests.collect(client.observe { try await Self.get(client, "1", $0) })

        #expect(error == nil)
        #expect(emissions.map(\.source) == [.cache, .network])
        #expect(emissions.last?.notModified == true, "the read was the store's 304; the auth strategy's read is not the pass's")
    }

    // MARK: - The conformance probe under a cache policy

    @Test func anExecutorThatFlagsAWarmCacheOnlyHitFailsRevalidation() async throws {
        let report = await ExecutorConformance.run(FlagsCacheOnlyHits())
        #expect(report["revalidation"]?.passed == false, "\(report)")
        #expect(
            report["revalidation"]?.failures.contains {
                $0.contains("the cache-only read") && $0.contains("no request")
            } ?? false,
            "\(report)")
    }

    @Test func anExecutorThatFlagsAnAnswerTheServerGaveFreshFailsRevalidation() async throws {
        let report = await ExecutorConformance.run(FlagsAnAnswerTheServerGaveFresh())
        #expect(report["revalidation"]?.passed == false, "\(report)")
        #expect(
            report["revalidation"]?.failures.contains {
                $0.contains("the network-only read") && $0.contains("answered the last request 200")
            } ?? false,
            "\(report)")
    }

    @Test func theDefaultExecutorWithItsCachePassesTheProbeUnderEachPolicy() async throws {
        let executor = FlagRecorder(DefaultExecutor(
            accessToken: "conformance-token", userAgent: "conformance", config: FizzyConfig(enableCache: true)))
        let report = await ExecutorConformance.run(executor)
        #expect(report["revalidation"]?.passed == true, "\(report)")
        #expect(
            executor.flags(path: "/1/boards/\(ExecutorConformance.policyProbeBoardId)") == [false, false, true],
            "plain 200, cache-only hit, network-only 304")
    }

    // MARK: - What the flag says

    /// The README's rendering pattern: a flagged network emission is skipped
    /// only once a cache emission was rendered, and only by an app that is
    /// the store's sole reader meanwhile.
    static func rendered<T>(
        _ stream: AsyncThrowingStream<Observed<T>, any Error>, soleReader: Bool = true
    ) async throws -> [T] {
        var renders: [T] = []
        var renderedCache = false
        for try await update in stream {
            if update.source == .network, update.notModified, renderedCache, soleReader { continue }
            renders.append(update.value)
            renderedCache = update.source == .cache
        }
        return renders
    }

    @Test func aFlaggedNetworkEmissionAfterACacheMissStillRenders() async throws {
        let client = try ObserveTests.client(ObserveTests.AsyncExecutor { request in
            if request.requestOptions[CachePolicy.Key.self] == .cacheOnly { throw ExecutorError.cacheMiss }
            return ExecutorResponse(status: 200, headers: Self.json, body: ObserveTests.board("fresh"), notModified: true)
        })

        let renders = try await Self.rendered(client.observe { try await ObserveTests.get(client, "1", $0) }).map(\.name)

        #expect(renders == ["fresh"], "no cache value was rendered, so the network one is")
    }

    /// A flagged network emission's bodies are what the store held when its
    /// GETs went out, not necessarily the cache emission's: another read can
    /// refresh the store between the passes, and the 304 then confirms the
    /// newer entry. The README's pattern renders it unless the app says it is
    /// the store's sole reader.
    @Test func aStoreRefreshedBetweenThePassesIsRevalidatedAndRendered() async throws {
        final class Version: @unchecked Sendable {
            private let lock = NSLock()
            private var _name = "A"
            var name: String {
                get { lock.withLock { _name } }
                set { lock.withLock { _name = newValue } }
            }
        }
        let version = Version()
        let t = Recorder { _, request in
            let current = version.name
            let etag = "\"\(current)\""
            if request.value(forHTTPHeaderField: "If-None-Match") == etag {
                return RequestOptionsTests.ok(Data(), status: 304, headers: ["ETag": etag])
            }
            return RequestOptionsTests.ok(ObserveTests.board(current), headers: ["ETag": etag])
        }
        let client = RequestOptionsTests.client(t, enableCache: true)
        _ = try await Self.get(client, "1", .init())  // stores A

        let waiting = ObserveTests.Flag(), release = ObserveTests.Flag()
        let stream = client.observe { options in
            if options[CachePolicy.Key.self] == .networkOnly {
                waiting.set()
                while !release.value { try await Task.sleep(nanoseconds: 5_000_000) }
            }
            return try await Self.get(client, "1", options)
        }
        let collecting = Task { await ObserveTests.collect(stream) }
        for _ in 0..<500 where !waiting.value { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(waiting.value, "the network pass is held after the cache pass")
        version.name = "B"
        _ = try await Self.get(client, "1", .init())  // another read refreshes the store to B
        release.set()
        let (emissions, error) = await collecting.value

        #expect(error == nil)
        #expect(emissions.map(\.source) == [.cache, .network])
        #expect(emissions.map(\.value.name) == ["A", "B"])
        #expect(emissions.last?.notModified == true, "the network GET was the store's 304, for the newer entry")
        let replay = { AsyncThrowingStream<Observed<Board>, any Error> { c in
            emissions.forEach { c.yield($0) }
            c.finish()
        } }
        #expect(try await Self.rendered(replay(), soleReader: false).map(\.name) == ["A", "B"],
                "the refreshed value reaches the screen")
        #expect(try await Self.rendered(replay(), soleReader: true).map(\.name) == ["A"],
                "skipping on the flag alone would leave the stale cache render up")
    }

    @Test func aNotModifiedWalkTakesTheContinuationThe304Carried() async throws {
        let t = Recorder { _, request in
            let query = request.url?.query ?? ""
            let page = query.contains("page=3") ? 3 : query.contains("page=2") ? 2 : 1
            let etag = "\"p\(page)\""
            if request.value(forHTTPHeaderField: "If-None-Match") == etag {
                // Page 1's body is unchanged, but its continuation and count moved.
                let moved = page == 1
                    ? ["Link": "<\(Self.listURL)?page=3>; rel=\"next\"", "X-Total-Count": "3"] : [:]
                return RequestOptionsTests.ok(Data(), status: 304, headers: moved.merging(["ETag": etag]) { $1 })
            }
            let headers = page == 1
                ? ["ETag": etag, "X-Total-Count": "2", "Link": "<\(Self.listURL)?page=2>; rel=\"next\""] : ["ETag": etag]
            return RequestOptionsTests.ok(CachePolicyTests.list(["\(page)"]), headers: headers)
        }
        let client = RequestOptionsTests.client(t, enableCache: true)
        let first = try await client.boards.listPage(accountId: "999")
        _ = try await client.boards.listPage(accountId: "999", continuation: first.next)
        _ = try await client.boards.listPage(accountId: "999", continuation: "\(Self.listURL)?page=3")

        let (emissions, error) = await ObservePagesTests.collect(client.observePages { continuation, options in
            try await client.boards.listPage(accountId: "999", continuation: continuation, requestOptions: options)
        })

        #expect(error == nil)
        #expect(emissions.map(\.source) == [.cache, .network])
        #expect(emissions.first?.pages.map { $0.items.map(\.id) } == [["1"], ["2"]])
        let network = try #require(emissions.last)
        #expect(network.notModified, "every page was the store's 304")
        #expect(network.pages.map { $0.items.map(\.id) } == [["1"], ["3"]], "the walk followed the 304's Link")
        #expect(network.pages.first?.totalCount == 3)
    }
}

/// Over a DefaultExecutor with its ETag cache: flags a cache-only GET's
/// answer, which its cache gave without asking the origin.
struct FlagsCacheOnlyHits: RequestExecutor {
    let inner = DefaultExecutor(
        accessToken: "conformance-token", userAgent: "conformance", config: FizzyConfig(enableCache: true))

    func execute(_ request: ExecutorRequest) async throws -> ExecutorResponse {
        let response = try await inner.execute(request)
        guard request.requestOptions[CachePolicy.Key.self] == .cacheOnly, response.status == 200 else { return response }
        return ExecutorResponse(
            status: response.status, headers: response.headers, body: response.body, url: response.url,
            notModified: true)
    }
}

/// Over an uncached session: a network-only GET goes out with a validator
/// the server never issued, so the server answers 200, and comes back flagged
/// as revalidated anyway. (A validator sent beside only-if-cached, which the
/// server answers 504, is the same lie, but URLSession on Darwin refuses an
/// only-if-cached request itself, so it cannot be sent from here.)
final class FlagsAnAnswerTheServerGaveFresh: RequestExecutor, @unchecked Sendable {
    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration)
    }()
    let inner = DefaultExecutor(accessToken: "conformance-token", userAgent: "conformance")

    func execute(_ request: ExecutorRequest) async throws -> ExecutorResponse {
        guard request.method == "GET", request.requestOptions[CachePolicy.Key.self] == .networkOnly else {
            return try await inner.execute(request)
        }
        var conditional = URLRequest(url: request.url)
        for (name, value) in request.headers { conditional.setValue(value, forHTTPHeaderField: name) }
        conditional.setValue(#""stale""#, forHTTPHeaderField: "If-None-Match")
        let (data, response) = try await session.data(for: conditional)
        let http = response as! HTTPURLResponse
        var headers: [String: String] = [:]
        for (name, value) in http.allHeaderFields { headers[String(describing: name)] = String(describing: value) }
        return ExecutorResponse(status: http.statusCode, headers: headers, body: data, url: http.url, notModified: true)
    }
}
