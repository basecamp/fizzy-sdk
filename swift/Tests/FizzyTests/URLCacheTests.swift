import Foundation
import Testing
import Fizzy
@testable import FizzySDKCore
@testable import FizzyExecutorConformance
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The SDK's ETag cache must see the origin's 304 (basecamp-sdk SPEC §13
/// "Revalidated responses"; basecamp-sdk #1168).
///
/// A URLCache under the transport keeps the first 200 itself and answers the
/// origin's 304 to the store's `If-None-Match` with that stored 200, so the
/// store never sees a 304 and `observe` never says `notModified`. The
/// default transport's session has none (DefaultSessionCookieTests); a request
/// the store takes part in skips the URLCache of a session an app passes.
@Suite("URLCache and the ETag store", .serialized)
struct URLCacheTests {
    static let etag = "\"v1\""
    static let body = CachePolicyTests.board("1", name: "cached")

    /// Answers 304 to its own ETag and 200 otherwise, with the caching headers
    /// Rails sends on an API GET (cacheable, so a URLCache keeps it).
    static func origin() throws -> RedirectTests.Listener {
        try RedirectTests.Listener { head in
            if RedirectTests.header("If-None-Match", in: head) == etag {
                return "HTTP/1.1 304 Not Modified\r\nETag: \(etag)\r\n"
                    + "Cache-Control: max-age=0, private, must-revalidate\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            }
            return "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nETag: \(etag)\r\n"
                + "Cache-Control: max-age=0, private, must-revalidate\r\nContent-Length: \(body.utf8.count)\r\n"
                + "Connection: close\r\n\r\n\(body)"
        }
    }

    /// A session with a URLCache of its own, as an app's might have.
    static func cachingSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        // diskPath: FoundationNetworking has no initializer without it.
        configuration.urlCache = URLCache(memoryCapacity: 1 << 20, diskCapacity: 0, diskPath: nil)
        configuration.requestCachePolicy = .useProtocolCachePolicy
        return URLSession(configuration: configuration)
    }

    static func client(_ api: RedirectTests.Listener, transport: (any Transport)? = nil) -> FizzyClient {
        FizzyClient(
            tokenProvider: StaticTokenProvider("token"), userAgent: "urlcache-test",
            config: FizzyConfig(baseURL: api.origin, enableRetry: false, enableCache: true), transport: transport)
    }

    /// Two reads through `observe` (the first read only fills the store);
    /// returns the second's emissions.
    static func observeTwice(_ client: FizzyClient) async throws -> [Observed<Board>] {
        _ = try await client.boards.get(accountId: "999", boardId: "1")
        var emissions: [Observed<Board>] = []
        for try await emission in client.observe({ options in
            try await client.boards.get(accountId: "999", boardId: "1", requestOptions: options)
        }) { emissions.append(emission) }
        return emissions
    }

    // MARK: - The default transport

    @Test func theDefaultTransportsSessionIgnoresLocalCacheData() {
        #expect(URLSessionTransport.defaultSession.configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)
    }

    @Test func theDefaultTransportHandsBackTheOrigins304() async throws {
        let api = try Self.origin()
        defer { api.stop() }
        let transport = URLSessionTransport()
        let first = URLRequest(url: URL(string: "\(api.origin)/999/boards/1")!)
        var second = first
        second.setValue(Self.etag, forHTTPHeaderField: "If-None-Match")

        let (_, a) = try await transport.data(for: first)
        let (_, b) = try await transport.data(for: second)
        #expect((a as? HTTPURLResponse)?.statusCode == 200)
        #expect((b as? HTTPURLResponse)?.statusCode == 304, "the origin's 304, not a URLCache's stored 200")
        #expect(api.requests.count == 2)
    }

    @Test func observeOverTheDefaultTransportSaysNotModifiedWhenTheOriginAnswers304() async throws {
        let api = try Self.origin()
        defer { api.stop() }
        let emissions = try await Self.observeTwice(Self.client(api))

        #expect(emissions.map(\.source) == [.cache, .network])
        #expect(emissions.map(\.notModified) == [false, true], "the network pass was the origin's 304")
        #expect(emissions.last?.value.name == "cached")
        #expect(api.requests.count == 2, "the cache pass sent nothing")
        #expect(RedirectTests.header("If-None-Match", in: api.requests.last ?? "") == Self.etag)
    }

    // MARK: - An app's session with a URLCache

    @Test func theStoreSeesThe304OverASessionWithAURLCache() async throws {
        let api = try Self.origin()
        defer { api.stop() }
        let emissions = try await Self.observeTwice(
            Self.client(api, transport: URLSessionTransport(session: Self.cachingSession())))

        #expect(emissions.map(\.notModified) == [false, true], "the store's request skipped the session's URLCache")
        #expect(RedirectTests.header("If-None-Match", in: api.requests.last ?? "") == Self.etag)
    }

    @Test func onlyARequestTheStoreTakesPartInSkipsTheURLCache() async throws {
        let t = RequestOptionsTests.Recorder { _, request in
            let url = request.url!
            let isList = url.path.hasSuffix("/boards.json") || url.path.hasSuffix("/boards")
            let secondPage = url.query?.contains("page=2") ?? false
            var headers = ["ETag": Self.etag]
            if isList, !secondPage { headers["Link"] = "<\(url.absoluteString)?page=2>; rel=\"next\"" }
            return RequestOptionsTests.ok(Data((isList ? "[\(Self.body)]" : Self.body).utf8), headers: headers)
        }
        let cached = RequestOptionsTests.client(t, enableCache: true)

        _ = try await cached.boards.get(accountId: "999", boardId: "1")
        _ = try await cached.boards.list(accountId: "999")
        _ = try await cached.boards.get(
            accountId: "999", boardId: "1", requestOptions: .init(headers: ["If-None-Match": "\"caller\""]))
        _ = try await RequestOptionsTests.client(t).boards.get(accountId: "999", boardId: "1")

        let skips = URLRequest.CachePolicy.reloadIgnoringLocalCacheData.rawValue
        let uses = URLRequest.CachePolicy.useProtocolCachePolicy.rawValue
        #expect(t.sent.map(\.request.cachePolicy.rawValue) == [
            skips,  // the store's
            skips,  // a walk's first page
            skips,  // and its next
            uses,   // the caller's own conditional GET
            uses,   // no store: a URLCache may answer, as SPEC §13 "No SDK store" says
        ])
    }

    #if canImport(Darwin)
    // MARK: - An app executor over a URLCache (the README's sketch)

    /// Sends over a session with a URLCache and reads the task's metrics to
    /// tell a revalidation from a fresh 200 or a cache-only answer.
    final class URLCacheExecutor: RequestExecutor, @unchecked Sendable {
        let session = URLCacheTests.cachingSession()
        private let lock = NSLock()
        private var recorded: [(path: String, notModified: Bool)] = []

        func flags(path: String) -> [Bool] { lock.withLock { recorded.filter { $0.path == path }.map(\.notModified) } }

        func execute(_ request: ExecutorRequest) async throws -> ExecutorResponse {
            var urlRequest = URLRequest(url: request.url)
            urlRequest.httpMethod = request.method
            for (name, value) in request.headers { urlRequest.setValue(value, forHTTPHeaderField: name) }
            if let body = request.body { urlRequest.httpBody = try body.readAll() }
            if request.header("Cache-Control") == "only-if-cached" {
                urlRequest.cachePolicy = .returnCacheDataDontLoad
            }
            let probe = RevalidationProbe()
            let data: Data, response: URLResponse
            do {
                (data, response) = try await session.data(for: urlRequest, delegate: probe)
            } catch let error as URLError where error.code == .cannotLoadFromNetwork || error.code == .resourceUnavailable {
                throw ExecutorError.cacheMiss
            }
            let http = response as! HTTPURLResponse
            let result = ExecutorResponse(
                status: http.statusCode, headers: http.allHeaderFields as? [String: String] ?? [:],
                body: data, url: http.url, notModified: http.statusCode == 200 && probe.revalidated)
            lock.withLock { recorded.append((request.url.path, result.notModified)) }
            return result
        }
    }

    @Test func aURLCacheExecutorThatReadsItsMetricsPassesRevalidationAndFlagsTheSecondProbe() async throws {
        let executor = URLCacheExecutor()
        let report = await ExecutorConformance.run(executor)
        #expect(report["revalidation"]?.passed == true, "\(report)")
        #expect(
            executor.flags(path: "/1/boards/\(ExecutorConformance.probeBoardId)") == [false, true],
            "URLCache revalidated the second probe, and the metrics said so")
    }

    @Test func theMetricsSayNothingForAFresh200OrAnAnswerFromTheCacheAlone() async throws {
        let api = try Self.origin()
        defer { api.stop() }
        let session = Self.cachingSession()
        let request = URLRequest(url: URL(string: "\(api.origin)/999/boards/1")!)

        let fresh = RevalidationProbe()
        _ = try await session.data(for: request, delegate: fresh)
        var cacheOnly = request
        cacheOnly.cachePolicy = .returnCacheDataDontLoad
        let local = RevalidationProbe()
        _ = try await session.data(for: cacheOnly, delegate: local)
        let revalidation = RevalidationProbe()
        _ = try await session.data(for: request, delegate: revalidation)

        #expect([fresh.revalidated, local.revalidated, revalidation.revalidated] == [false, false, true])
        #expect(api.requests.map { RedirectTests.header("If-None-Match", in: $0) ?? "none" } == ["none", Self.etag])
    }
    #endif
}

#if canImport(Darwin)
/// The README's revalidation check: URLCache revalidated the load when the
/// last transaction went to the network and the origin answered it 304.
final class RevalidationProbe: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var _revalidated = false
    var revalidated: Bool { lock.withLock { _revalidated } }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        let last = metrics.transactionMetrics.last
        let revalidated = last?.resourceFetchType == .networkLoad
            && (last?.response as? HTTPURLResponse)?.statusCode == 304
        lock.withLock { _revalidated = revalidated }
    }
}
#endif
