import Foundation
import Testing
import Fizzy
import FizzyExecutorConformance
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The shipped executor conformance suite's write-redirect-not-followed,
/// error-keeps-stored and redirected-read-whole cases, run against executors
/// built to pass and to fail each (ported from basecamp-sdk's ExecutorTests).
@Suite("Executor conformance: redirects and stored reads")
struct ExecutorConformanceCasesTests {
    /// The board error-keeps-stored stores, then answers 503 and 500.
    static let storedPath = "/1/boards/11"
    /// The board read redirected-read-whole executes, answered 302.
    static let redirectedPath = "/1/boards/12"

    static func defaultExecutor(enableCache: Bool = false) -> DefaultExecutor {
        DefaultExecutor(accessToken: "conformance-token", userAgent: "conformance", config: FizzyConfig(enableCache: enableCache))
    }

    // MARK: - write-redirect-not-followed

    @Test("An executor that follows a write's redirect fails write-redirect-not-followed")
    func followingAWritesRedirectFails() async {
        let report = await ExecutorConformance.run(FollowsRedirects(Self.defaultExecutor()))
        let failures = report["write-redirect-not-followed"]?.failures ?? []
        #expect(failures.contains { $0.hasPrefix("PUT answered 302") && $0.contains("was followed") }, "\(report)")
        #expect(failures.contains { $0.hasPrefix("POST answered 307") && $0.contains("was followed") }, "\(report)")
        #expect(failures.contains { $0.hasPrefix("client:") && $0.contains("was followed") }, "\(report)")
    }

    @Test("An executor that drops a write redirect's X-Request-Id fails write-redirect-not-followed on every probe")
    func droppingTheRequestIdFails() async {
        let report = await ExecutorConformance.run(StripsRequestId(Self.defaultExecutor()))
        #expect(report["write-redirect-not-followed"]?.failures == [
            "PUT answered 302: the 302 came back without its X-Request-Id req-302 (got none)",
            "POST answered 307: the 307 came back without its X-Request-Id req-307 (got none)",
            "client: a board update answered 302 surfaced request id nil, not req-302",
        ], "\(report)")
    }

    @Test("An executor that throws the SDK's api_error without the request id fails write-redirect-not-followed")
    func throwingWithoutTheRequestIdFails() async {
        let report = await ExecutorConformance.run(ThrowsOnWriteRedirect(Self.defaultExecutor(), keepsRequestId: false))
        #expect(report["write-redirect-not-followed"]?.failures == [
            "PUT answered 302: the api_error carries request id nil, not req-302",
            "POST answered 307: the api_error carries request id nil, not req-307",
            "client: a board update answered 302 surfaced request id nil, not req-302",
        ], "\(report)")
    }

    @Test("An executor that throws the SDK's api_error for a write's redirect passes write-redirect-not-followed")
    func throwingTheSDKsApiErrorPasses() async {
        let report = await ExecutorConformance.run(ThrowsOnWriteRedirect(Self.defaultExecutor()))
        #expect(report["write-redirect-not-followed"]?.passed == true, "\(report)")
    }

    // MARK: - error-keeps-stored and redirected-read-whole

    @Test("The default executor with its store answers from it through a 5xx")
    func theDefaultExecutorAnswersFromItsStore() async {
        let executor = CacheOnlyRecorder(Self.defaultExecutor(enableCache: true))
        let report = await ExecutorConformance.run(executor)
        #expect(report["error-keeps-stored"]?.passed == true, "\(report)")
        #expect(report["redirected-read-whole"]?.passed == true, "\(report)")
        // With a store to keep it in, the stale answer must still not be stored.
        #expect(report["read-your-writes"]?.passed == true, "\(report)")
        #expect(
            executor.statuses(path: Self.storedPath) == [200, 200, 200],
            "the cache-only reads before and after each 5xx were answered from the store")
    }

    @Test("A storing executor passes from its store")
    func aStoringExecutorPassesFromItsStore() async {
        let executor = StoringExecutor(.keepsWhatTheOriginSent)
        let report = await ExecutorConformance.run(executor)
        #expect(report["write-redirect-not-followed"]?.passed == true, "\(report)")
        #expect(report["error-keeps-stored"]?.passed == true, "\(report)")
        #expect(report["redirected-read-whole"]?.passed == true, "\(report)")
        #expect(executor.storeAnswers(path: Self.storedPath) == 3, "the cache-only reads came from the store")
        #expect(executor.storeAnswers(path: Self.redirectedPath) == 2, "reads 2 and 3 were the stored 302")
    }

    @Test(
        "An executor that answers the read with another redirect fails redirected-read-whole",
        arguments: [
            (302, "/elsewhere/board?sig=conformance"), (302, "/redirected/board"), (307, "/redirected/board?sig=conformance"),
        ])
    func anotherRedirectFails(status: Int, location: String) async {
        let report = await ExecutorConformance.run(Answers { request in
            request.url.path == Self.redirectedPath
                ? ExecutorResponse(status: status, headers: ["Location": location], body: Data())
                : ExecutorResponse(status: 200, headers: [:], body: Data())
        })
        let failures = report["redirected-read-whole"]?.failures ?? []
        #expect(failures.count == 3, "\(status) \(location): \(report)")
        #expect(failures.allSatisfy { $0.contains("not the redirect the server sent") }, "\(report)")
    }

    @Test("An executor that stores a Freshness: stale answer fails read-your-writes")
    func anExecutorStoringStaleFailsReadYourWrites() async {
        // StoringExecutor keeps every 2xx, the stale one and its no-store
        // included: the cache-only read after it then hits.
        let report = await ExecutorConformance.run(StoringExecutor(.keepsWhatTheOriginSent))
        let failures = report["read-your-writes"]?.failures ?? []
        #expect(failures.contains { $0.contains("the stale answer was stored") }, "\(report)")
    }

    @Test("An executor that drops a response header fails read-your-writes")
    func anExecutorDroppingHeadersFailsReadYourWrites() async {
        struct DropsFreshAfter: RequestExecutor {
            let inner = DefaultExecutor(accessToken: "token", userAgent: "fizzy-executor-conformance/1")
            func execute(_ request: ExecutorRequest) async throws -> ExecutorResponse {
                let response = try await inner.execute(request)
                return ExecutorResponse(
                    status: response.status,
                    headers: response.headers.filter { $0.key.caseInsensitiveCompare("Fresh-After") != .orderedSame },
                    body: response.body, url: response.url, notModified: response.notModified)
            }
        }
        let report = await ExecutorConformance.run(DropsFreshAfter())
        #expect(report["read-your-writes"]?.passed == false, "\(report)")
    }

    @Test("An executor that stores a 5xx fails error-keeps-stored")
    func storingA5xxFails() async {
        let report = await ExecutorConformance.run(StoringExecutor(.storesEveryStatus))
        #expect(report["error-keeps-stored"]?.failures == [
            "503: the cache-only read after it surfaced api_error (HTTP 503): the 503 replaced the stored copy",
            "500: the cache-only read after it surfaced api_error (HTTP 500): the 500 replaced the stored copy",
        ], "\(report)")
    }

    @Test("An executor that drops its entry on a 5xx fails error-keeps-stored")
    func droppingOnA5xxFails() async {
        let report = await ExecutorConformance.run(StoringExecutor(.dropsOnError))
        #expect(report["error-keeps-stored"]?.failures == [
            "503: the cache-only read after it missed: the 503 removed the stored copy, which a 5xx leaves alone",
            "500: the cache-only read after it missed: the 500 removed the stored copy, which a 5xx leaves alone",
        ], "\(report)")
    }

    // A read-retry policy like an app's (Ktor's default resends a read's 5xx
    // three times, waiting 1, 2 and 4 s) is allowed by basecamp-sdk SPEC §13
    // rule 2 and must not change a verdict: this suite bounds no case, so the
    // waits only slow it. The double waits 100, 200 and 400 ms so the run
    // stays short.

    @Test("A slow-retrying storing executor passes what the bare one passes")
    func aSlowRetryingStoringExecutorPassesWhatTheBareOnePasses() async {
        let bare = await ExecutorConformance.run(StoringExecutor(.keepsWhatTheOriginSent))
        let inner = StoringExecutor(.keepsWhatTheOriginSent)
        let executor = SlowRetrying(inner)
        let report = await ExecutorConformance.run(executor)
        #expect(report["error-keeps-stored"]?.passed == true, "\(report)")
        #expect(
            report.cases.filter { !$0.passed }.map(\.name) == bare.cases.filter { !$0.passed }.map(\.name),
            "the waits change no verdict: \(report)")
        for name in ["statuses-pass-through", "non-idempotent-once"] {
            #expect(report[name]?.failures == bare[name]?.failures, "\(name), whose client reads of a 5xx are retried too")
        }
        #expect(inner.storeAnswers(path: Self.storedPath) == 3, "the cache-only reads came from the store")
        #expect(
            executor.attempts(path: Self.storedPath, statuses: 200...599) >= 9,
            "the first read, then four sends for each 5xx")
        #expect(
            executor.attempts(path: Self.storedPath, statuses: 500...599) == 8,
            "each 5xx read was resent three times")
    }

    @Test(
        "A slow-retrying wrong storing executor still fails error-keeps-stored",
        arguments: [StoringExecutor.Mode.storesEveryStatus, .dropsOnError])
    func aSlowRetryingWrongStoringExecutorStillFails(mode: StoringExecutor.Mode) async {
        let bare = await ExecutorConformance.run(StoringExecutor(mode))
        let executor = SlowRetrying(StoringExecutor(mode))
        let report = await ExecutorConformance.run(executor)
        #expect(!(bare["error-keeps-stored"]?.failures.isEmpty ?? true), "\(bare)")
        #expect(report["error-keeps-stored"]?.failures == bare["error-keeps-stored"]?.failures, "\(mode): \(report)")
        #expect(executor.attempts(path: Self.storedPath, statuses: 500...599) >= 8, "\(mode) was retried")
    }

    @Test("An executor that answers from its store with another body fails error-keeps-stored")
    func anotherStoredBodyFails() async {
        let report = await ExecutorConformance.run(RewritesStoredBodies(StoringExecutor(.keepsWhatTheOriginSent)))
        let count = Self.rewrittenStoredBody.count
        #expect(report["error-keeps-stored"]?.failures == [
            "the cache-only read after the first read came back with \(count) bytes that are not the stored body",
            "503: the cache-only read after it came back with \(count) bytes that are not the stored body",
            "500: the cache-only read after it came back with \(count) bytes that are not the stored body",
        ], "\(report)")
    }

    /// Decodes to the stored board's name, but is not the bytes the server sent.
    static let rewrittenStoredBody = Data(
        #"{"id":"11","name":"Stored","all_access":true,"created_at":"2025-01-01T00:00:00Z","url":"https://fizzy.do/1/boards/11"}"#.utf8)

    @Test("An executor that keeps a redirect as an empty 200 fails redirected-read-whole")
    func keepingARedirectAsAnEmpty200Fails() async {
        let report = await ExecutorConformance.run(StoringExecutor(.keepsRedirectsAs200))
        #expect(report["redirected-read-whole"]?.failures == [
            "read 2: returned 200 with 0 bytes that are not the target's; a redirect's empty body kept as a 200 is decoded as the read's answer",
            "read 3: returned 200 with 0 bytes that are not the target's; a redirect's empty body kept as a 200 is decoded as the read's answer",
        ], "\(report)")
    }
}

// MARK: - Executors

/// Answers every request from a handler, sending nothing.
private struct Answers: RequestExecutor {
    let handler: @Sendable (ExecutorRequest) -> ExecutorResponse
    init(_ handler: @escaping @Sendable (ExecutorRequest) -> ExecutorResponse) { self.handler = handler }
    func execute(_ request: ExecutorRequest) async throws -> ExecutorResponse { handler(request) }
}

/// Follows every redirect its inner executor returns, writes included, with
/// the same method, headers and body: what a URLSession delegate that hands
/// back every hop does to a PATCH.
private struct FollowsRedirects: RequestExecutor {
    let inner: any RequestExecutor
    init(_ inner: any RequestExecutor) { self.inner = inner }
    func execute(_ request: ExecutorRequest) async throws -> ExecutorResponse {
        var current = request
        var response = try await inner.execute(current)
        var hops = 0
        while (300...399).contains(response.status), hops < 5,
              let location = response.headers.first(where: { $0.key.lowercased() == "location" })?.value,
              let next = URL(string: location, relativeTo: current.url)?.absoluteURL {
            hops += 1
            current = ExecutorRequest(
                operation: current.operation, method: current.method, url: next, headers: current.headers,
                body: current.body, idempotent: current.idempotent, requestOptions: current.requestOptions)
            response = try await inner.execute(current)
        }
        return response
    }
}

/// Throws the SDK's own api_error, carrying the status, for a 3xx answering
/// a write, as TypeScript's default executor rejects one.
private struct ThrowsOnWriteRedirect: RequestExecutor {
    let inner: any RequestExecutor
    /// Whether the thrown error carries the 3xx's X-Request-Id, as it must.
    let keepsRequestId: Bool
    init(_ inner: any RequestExecutor, keepsRequestId: Bool = true) {
        self.inner = inner
        self.keepsRequestId = keepsRequestId
    }
    func execute(_ request: ExecutorRequest) async throws -> ExecutorResponse {
        let response = try await inner.execute(request)
        if (300...399).contains(response.status), request.method != "GET", request.method != "HEAD" {
            let requestId = response.headers.first { $0.key.caseInsensitiveCompare("X-Request-Id") == .orderedSame }?.value
            throw FizzyError.api(
                message: "redirect not followed", httpStatus: response.status, hint: nil,
                requestId: keepsRequestId ? requestId : nil)
        }
        return response
    }
}

/// Returns every response without its X-Request-Id, as an executor that
/// rebuilds headers from a fixed list would.
private struct StripsRequestId: RequestExecutor {
    let inner: any RequestExecutor
    init(_ inner: any RequestExecutor) { self.inner = inner }
    func execute(_ request: ExecutorRequest) async throws -> ExecutorResponse {
        let response = try await inner.execute(request)
        return ExecutorResponse(
            status: response.status,
            headers: response.headers.filter { $0.key.caseInsensitiveCompare("X-Request-Id") != .orderedSame },
            body: response.body, url: response.url, notModified: response.notModified)
    }
}

/// Records the status of every cacheOnly GET its inner executor answers.
private final class CacheOnlyRecorder: RequestExecutor, @unchecked Sendable {
    let inner: any RequestExecutor
    private let lock = NSLock()
    private var seen: [(String, Int)] = []
    init(_ inner: any RequestExecutor) { self.inner = inner }

    func statuses(path: String) -> [Int] { lock.withLock { seen.filter { $0.0 == path }.map(\.1) } }

    func execute(_ request: ExecutorRequest) async throws -> ExecutorResponse {
        let response = try await inner.execute(request)
        if request.requestOptions[CachePolicy.Key.self] == .cacheOnly {
            lock.withLock { seen.append((request.url.path, response.status)) }
        }
        return response
    }
}

/// An app executor with a store of its own, over a URLSession that follows
/// no redirect. A GET under cacheOnly is answered from the store or misses;
/// under networkOnly it goes to the origin; under default the store answers
/// when it holds the URL. What it stores is its mode's.
final class StoringExecutor: NSObject, RequestExecutor, URLSessionTaskDelegate, @unchecked Sendable {
    enum Mode: Sendable {
        /// Keeps a 2xx or 3xx as the origin sent it; a 5xx leaves the entry.
        case keepsWhatTheOriginSent
        /// Wrong: keeps whatever came back, a 5xx included.
        case storesEveryStatus
        /// Wrong: removes the entry on any status but a 2xx or 3xx.
        case dropsOnError
        /// Wrong: keeps a 3xx as a 200 with the 3xx's (empty) body.
        case keepsRedirectsAs200
    }

    let mode: Mode
    private let lock = NSLock()
    private var store: [URL: ExecutorResponse] = [:]
    private var answered: [String] = []
    private lazy var session = URLSession(configuration: {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        return configuration
    }(), delegate: self, delegateQueue: nil)

    init(_ mode: Mode) { self.mode = mode }

    func storeAnswers(path: String) -> Int { lock.withLock { answered.filter { $0 == path }.count } }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func execute(_ request: ExecutorRequest) async throws -> ExecutorResponse {
        let policy = request.requestOptions[CachePolicy.Key.self] ?? .default
        if request.method == "GET", policy != .networkOnly, let hit = lock.withLock({ store[request.url] }) {
            lock.withLock { answered.append(request.url.path) }
            return hit
        }
        if request.method == "GET", policy == .cacheOnly { throw ExecutorError.cacheMiss }
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = request.method
        urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
        for (name, value) in request.headers { urlRequest.setValue(value, forHTTPHeaderField: name) }
        if let body = request.body { urlRequest.httpBody = try body.readAll() }
        let (data, raw) = try await session.data(for: urlRequest)
        let http = raw as! HTTPURLResponse
        var headers: [String: String] = [:]
        for (name, value) in http.allHeaderFields { headers["\(name)"] = "\(value)" }
        let response = ExecutorResponse(status: http.statusCode, headers: headers, body: data, url: http.url)
        guard request.method == "GET" else { return response }
        lock.withLock {
            let kept = (200...399).contains(http.statusCode)
            switch mode {
            case .keepsWhatTheOriginSent:
                if kept { store[request.url] = response }
            case .storesEveryStatus:
                store[request.url] = response
            case .dropsOnError:
                store[request.url] = kept ? response : nil
            case .keepsRedirectsAs200:
                if (200...299).contains(http.statusCode) {
                    store[request.url] = response
                } else if (300...399).contains(http.statusCode) {
                    store[request.url] = ExecutorResponse(status: 200, headers: headers, body: data, url: http.url)
                }
            }
        }
        return response
    }
}

/// An app's read-retry policy over another executor: an idempotent request
/// answered 5xx is sent up to three more times, after real waits of 100,
/// 200 and 400 ms. Counts the status of every send by path.
private final class SlowRetrying: RequestExecutor, @unchecked Sendable {
    let inner: any RequestExecutor
    private let lock = NSLock()
    private var sent: [(path: String, status: Int)] = []
    init(_ inner: any RequestExecutor) { self.inner = inner }

    func attempts(path: String, statuses: ClosedRange<Int>) -> Int {
        lock.withLock { sent.filter { $0.path == path && statuses.contains($0.status) }.count }
    }

    func execute(_ request: ExecutorRequest) async throws -> ExecutorResponse {
        var response = try await send(request)
        for wait in [100, 200, 400] where request.idempotent && (500...599).contains(response.status) {
            try await Task.sleep(nanoseconds: UInt64(wait) * 1_000_000)
            response = try await send(request)
        }
        return response
    }

    private func send(_ request: ExecutorRequest) async throws -> ExecutorResponse {
        let response = try await inner.execute(request)
        lock.withLock { sent.append((request.url.path, response.status)) }
        return response
    }
}

/// Answers a cache-only read with a body that decodes to the same name but is
/// not the bytes the origin sent, as a store that re-encodes what it keeps.
private struct RewritesStoredBodies: RequestExecutor {
    let inner: any RequestExecutor
    init(_ inner: any RequestExecutor) { self.inner = inner }
    func execute(_ request: ExecutorRequest) async throws -> ExecutorResponse {
        let response = try await inner.execute(request)
        guard request.requestOptions[CachePolicy.Key.self] == .cacheOnly, response.status == 200 else { return response }
        return ExecutorResponse(
            status: 200, headers: response.headers, body: ExecutorConformanceCasesTests.rewrittenStoredBody, url: response.url)
    }
}
