import Foundation
import Testing
import Fizzy
@testable import FizzySDKCore
@testable import FizzyExecutorConformance
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// An executor's `ExecutorResponse/notModified` (basecamp-sdk SPEC §13
/// "Revalidated responses"): read only on a GET answered 2xx, reported as
/// `fromCache`, set by the default executor when its ETag cache answered a
/// 304, and checked by the conformance suite's revalidation case. Ported from
/// basecamp-sdk's ExecutorTests and DefaultExecutorHardeningTests, adapted to
/// Fizzy's boards.
@Suite("Executor notModified")
struct NotModifiedTests {
    typealias AppExecutor = ExecutorTests.AppExecutor
    static let probePath = "/1/boards/\(ExecutorConformance.probeBoardId)"

    final class CacheHookLog: FizzyHooks, @unchecked Sendable {
        private let lock = NSLock()
        private var _fromCache: [Bool] = []
        /// Each onRequestEnd's fromCache, in order.
        var fromCache: [Bool] { lock.withLock { _fromCache } }
        func onRequestEnd(_ info: RequestInfo, result: RequestResult) { lock.withLock { _fromCache.append(result.fromCache) } }
    }

    // MARK: - What the client reads

    @Test func onRequestEndReportsAFlaggedGetAnswered2xxAsFromCache() async throws {
        let hooks = CacheHookLog()
        let executor = AppExecutor { _, _ in
            ExecutorResponse(status: 200, headers: ["Content-Type": "application/json"], body: ExecutorTests.boardList, notModified: true)
        }
        _ = try await ExecutorTests.client(executor, hooks: hooks).boards.list(accountId: "999")
        #expect(hooks.fromCache == [true])
    }

    @Test func onRequestEndIgnoresTheFlagOffAGet() async throws {
        let hooks = CacheHookLog()
        let executor = AppExecutor { _, _ in
            ExecutorResponse(status: 201, headers: ["Content-Type": "application/json"], body: ExecutorTests.boardJSON, notModified: true)
        }
        _ = try await ExecutorTests.client(executor, hooks: hooks).boards.create(
            accountId: "999", req: CreateBoardRequest(name: "New"))
        #expect(executor.requests.first?.method == "POST")
        #expect(hooks.fromCache == [false])
    }

    @Test func aFlagged304IsStillAnAPIErrorAndNotFromCache() async throws {
        let hooks = CacheHookLog()
        let executor = AppExecutor { _, _ in ExecutorResponse(status: 304, notModified: true) }
        do {
            _ = try await ExecutorTests.client(executor, hooks: hooks).boards.list(accountId: "999")
            Issue.record("expected api_error")
        } catch let error as FizzyError {
            #expect(conformanceCode(error) == "api_error")
            #expect(error.httpStatusCode == 304)
        }
        #expect(hooks.fromCache == [false])
    }

    @Test func anUnflaggedGetIsNotFromCache() async throws {
        let hooks = CacheHookLog()
        let executor = AppExecutor { _, _ in ExecutorTests.ok(ExecutorTests.boardList) }
        _ = try await ExecutorTests.client(executor, hooks: hooks).boards.list(accountId: "999")
        #expect(hooks.fromCache == [false])
    }

    // MARK: - The default executor

    // the default executor flags only an execute its store answered with a
    // 304: not the first 200, and not a cache-only answer, which asked no one.
    @Test func theDefaultExecutorFlagsOnlyAStoreAnswered304() async throws {
        let t = CachePolicyTests.revalidating()
        let executor = DefaultExecutor(
            accessToken: "t", userAgent: "t", config: FizzyConfig(enableCache: true), transport: t)
        let url = URL(string: "https://app.fizzy.do/999/boards/1")!
        let get = ExecutorRequest(operation: CachePolicyTests.getBoard, method: "GET", url: url, idempotent: true)
        let cached = ExecutorRequest(
            operation: CachePolicyTests.getBoard, method: "GET", url: url, headers: ["Cache-Control": "only-if-cached"],
            idempotent: true, requestOptions: CachePolicyTests.cacheOnly)

        let first = try await executor.execute(get)
        let second = try await executor.execute(get)
        let third = try await executor.execute(cached)

        #expect([first, second, third].map(\.status) == [200, 200, 200])
        #expect([first, second, third].map(\.notModified) == [false, true, false])
        #expect(second.body == first.body, "the stored 200")
        #expect(t.sent.count == 2, "the cache-only answer sent nothing")
    }

    @Test func theDefaultExecutorWithoutItsCacheNeverFlags() async throws {
        let t = CachePolicyTests.revalidating()
        let executor = DefaultExecutor(accessToken: "t", userAgent: "t", transport: t)
        let get = ExecutorRequest(
            operation: CachePolicyTests.getBoard, method: "GET", url: URL(string: "https://app.fizzy.do/999/boards/1")!,
            headers: ["If-None-Match": "\"v1\""], idempotent: true)
        let response = try await executor.execute(get)
        #expect(response.status == 304, "the caller's own conditional GET gets its 304")
        #expect(!response.notModified)
    }

    /// Fizzy-only: a 304 at the end of a redirect chain is not answered from
    /// the store (#280), so it is not a revalidation either.
    @Test func aRedirected304FromTheDefaultExecutorIsNotFlagged() async throws {
        let api = try RedirectTests.roundTrip([
            1: RedirectTests.etagged(#"[{"id":"A"}]"#, link: "</999/boards.json?page=2>; rel=\"next\""),
            2: RedirectTests.found("/999/away.json"),
        ], otherwise: "HTTP/1.1 304 Not Modified\r\nETag: \"1\"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        defer { api.stop() }
        let executor = DefaultExecutor(
            accessToken: "secret", userAgent: "redirect-tests/1.0",
            config: FizzyConfig(baseURL: api.origin, enableCache: true), transport: RedirectTests.uncachedTransport())
        _ = try await executor.execute(RedirectTests.listRequest(api.origin))

        let second = try await executor.execute(RedirectTests.listRequest(api.origin))
        #expect(second.status == 304)
        #expect(!second.notModified, "a redirected 304 the store refused is no revalidation")
    }

    // a wrapped DefaultExecutor's 304 comes back flagged notModified, so a
    // wrapper that returns its response unchanged reports the revalidation.
    @Test func aWrappedDefaultExecutorsRevalidationSetsNotModified() async throws {
        let hooks = CacheHookLog()
        let client = try await Self.wrappedRevalidation(hooks: hooks) { $0 }

        let (emissions, _) = await ObserveTests.collect(client.observe { try await ObserveTests.get(client, "1", $0) })

        #expect(emissions.map(\.source) == [.cache, .network])
        #expect(emissions.last?.notModified == true)
        #expect(hooks.fromCache.last == true, "and onRequestEnd reports it as fromCache")
    }

    // a wrapper that builds a new response decides the flag: leaving it off
    // leaves observe's notModified false, whatever the store beneath saw.
    @Test func aWrapperThatRebuildsTheResponseWithoutTheFlagLeavesNotModifiedFalse() async throws {
        let client = try await Self.wrappedRevalidation { response in
            ExecutorResponse(status: response.status, headers: response.headers, body: response.body, url: response.url)
        }

        let (emissions, _) = await ObserveTests.collect(client.observe { try await ObserveTests.get(client, "1", $0) })

        #expect(emissions.last?.source == .network)
        #expect(emissions.last?.notModified == false)
    }

    /// A DefaultExecutor with its ETag cache, over a transport that answers a
    /// request carrying the ETag with 304, behind a wrapper that hands each
    /// response through `rewrite`; the board is already read once.
    static func wrappedRevalidation(
        hooks: (any FizzyHooks)? = nil,
        _ rewrite: @escaping @Sendable (ExecutorResponse) -> ExecutorResponse
    ) async throws -> FizzyClient {
        let executor = Rewrapping(
            inner: DefaultExecutor(
                accessToken: "t", userAgent: "t", config: FizzyConfig(enableCache: true),
                transport: CachePolicyTests.revalidating()),
            rewrite: rewrite)
        let client = try ExecutorTests.client(executor, hooks: hooks)
        _ = try await ObserveTests.get(client, "1", .init())
        return client
    }

    /// Hands every response the wrapped executor returns through `rewrite`.
    struct Rewrapping: RequestExecutor {
        let inner: DefaultExecutor
        let rewrite: @Sendable (ExecutorResponse) -> ExecutorResponse

        func execute(_ request: ExecutorRequest) async throws -> ExecutorResponse {
            rewrite(try await inner.execute(request))
        }
    }

    // MARK: - The conformance suite's probe

    @Test func theDefaultExecutorWithItsETagCachePassesRevalidationAndFlagsTheSecondProbe() async throws {
        let executor = FlagRecorder(DefaultExecutor(
            accessToken: "conformance-token", userAgent: "conformance", config: FizzyConfig(enableCache: true)))
        let report = await ExecutorConformance.run(executor)
        #expect(report["revalidation"]?.passed == true, "\(report)")
        #expect(executor.flags(path: Self.probePath) == [false, true], "the second probe was its store's 304")
        #expect(executor.flags(path: ChangedProbe.path) == [false, false], "the changed board's network-only read was a fresh 200")
    }

    @Test func theDefaultExecutorWithoutItsCacheNeverSetsNotModified() async throws {
        let executor = FlagRecorder(DefaultExecutor(accessToken: "conformance-token", userAgent: "conformance"))
        let report = await ExecutorConformance.run(executor)
        #expect(report["revalidation"]?.passed == true, "\(report)")
        #expect(executor.flags(path: Self.probePath) == [false, false])
    }

    @Test func anExecutorThatFlagsAFresh200FailsRevalidation() async throws {
        let report = await ExecutorConformance.run(FlagsEveryGet())
        #expect(report["revalidation"]?.passed == false, "\(report)")
        #expect(
            report["revalidation"]?.failures.contains { $0.contains("probe 1") && $0.contains("If-None-Match") } ?? false,
            "\(report)")
    }

    @Test func anExecutorThatFlagsAStoredAnswerItNeverSentFailsRevalidation() async throws {
        let report = await ExecutorConformance.run(ETagExecutor(mode: .servesStoredAndSaysSo))
        #expect(report["revalidation"]?.passed == false, "\(report)")
        #expect(
            report["revalidation"]?.failures.contains { $0.contains("probe 2") && $0.contains("no request") } ?? false,
            "\(report)")
    }

    // a validator sent with only-if-cached is answered 504, not 304: the
    // ordinary probe judges the reply the route gave, as the policy probe does.
    // Darwin only: the executor writes that request to a socket with
    // URLSessionStreamTask, which swift-corelibs-foundation lacks.
    #if canImport(Darwin)
    @Test func anExecutorThatFlagsItsStoredBodyAfterA504FailsTheOrdinaryProbe() async throws {
        let report = await ExecutorConformance.run(OnlyIfCachedRevalidator())
        #expect(report["revalidation"]?.passed == false, "\(report)")
        #expect(
            report["revalidation"]?.failures.contains { $0.hasPrefix("probe 2") && $0.contains("504") } ?? false,
            "\(report)")
    }
    #endif

    // A probe whose resource never changes answers the stored validator 304,
    // so flagging every network-only success passes it; the changed probe's
    // 200 does not.
    @Test func anExecutorThatSendsItsValidatorAndFlagsEveryNetworkOnlySuccessFailsRevalidation() async throws {
        let report = await ExecutorConformance.run(ETagExecutor(mode: .flagsEveryNetworkOnlySuccess))
        #expect(report["revalidation"]?.passed == false, "\(report)")
        let failures = report["revalidation"]?.failures ?? []
        #expect(failures.count == 1, "only the changed probe catches it: \(failures)")
        #expect(
            failures.contains {
                $0.hasPrefix("changed probe") && $0.contains("answered the last request 200")
                    && $0.contains("If-None-Match \(ChangedProbe.etag("a"))")
            },
            "it sent version a's ETag and got b's 200: \(failures)")
    }

    // The changed probe judges a flag by the server's last reply to this
    // path during the execute and by the body, as the other probes do: an
    // executor that fetches b and revalidates it at once may flag b.
    @Test func anExecutorThatFetchesAChangedResourceAndRevalidatesItPassesRevalidation() async throws {
        let report = await ExecutorConformance.run(RevalidatesAChange(mode: .honest))
        #expect(report["revalidation"]?.passed == true, "\(report)")
    }

    @Test func anExecutorThatRevalidatesAChangedResourceButReturnsTheOldBodyFailsRevalidation() async throws {
        let report = await ExecutorConformance.run(RevalidatesAChange(mode: .returnsOld))
        let failures = report["revalidation"]?.failures ?? []
        #expect(failures.count == 1, "only the changed probe catches it: \(failures)")
        #expect(
            failures.contains { $0.hasPrefix("changed probe") && $0.contains("without version b's body") },
            "it flagged version a after b's 304: \(failures)")
    }

    @Test func anExecutorThatFlagsAFresh200AfterAnotherAccounts304FailsRevalidation() async throws {
        let report = await ExecutorConformance.run(RevalidatesAChange(mode: .otherAccount))
        let failures = report["revalidation"]?.failures ?? []
        #expect(failures.count == 1, "only the changed probe catches it: \(failures)")
        #expect(
            failures.contains { $0.hasPrefix("changed probe") && $0.contains("answered the last request 200") },
            "the 304 was another path's: \(failures)")
    }

    @Test func aCachingExecutorThatSaysItRevalidatedPassesRevalidation() async throws {
        let executor = ETagExecutor(mode: .resolves304AndSaysSo)
        let report = await ExecutorConformance.run(executor)
        #expect(report["revalidation"]?.passed == true, "\(report)")
        #expect(executor.notModifiedSeen == 3, "the second read, the second probe and the policy probe's network-only read were real 304s")
    }
}

/// A plain executor over an uncached session that adds If-None-Match from
/// its store: `.resolves304AndSaysSo` answers a 304 with the stored 200 and
/// sets notModified; `.servesStoredAndSaysSo` answers a stored GET without
/// sending it and sets notModified anyway; `.flagsEveryNetworkOnlySuccess`
/// sends its stored validator and flags every network-only 2xx, a 200 the
/// server gave fresh included.
final class ETagExecutor: RequestExecutor, @unchecked Sendable {
    enum Mode { case resolves304AndSaysSo, servesStoredAndSaysSo, flagsEveryNetworkOnlySuccess }
    let mode: Mode
    private let session: URLSession
    private let lock = NSLock()
    private var stored: [URL: (etag: String, response: ExecutorResponse)] = [:]
    private var notModified = 0

    init(mode: Mode) {
        self.mode = mode
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: configuration)
    }

    var notModifiedSeen: Int { lock.withLock { notModified } }

    func execute(_ request: ExecutorRequest) async throws -> ExecutorResponse {
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = request.method
        for (name, value) in request.headers { urlRequest.setValue(value, forHTTPHeaderField: name) }
        let entry = lock.withLock { stored[request.url] }
        if mode == .servesStoredAndSaysSo, request.method == "GET", let entry {
            return Self.saysNotModified(entry.response)
        }
        if request.method == "GET", let entry {
            urlRequest.setValue(entry.etag, forHTTPHeaderField: "If-None-Match")
        }
        if let body = request.body { urlRequest.httpBody = try body.readAll() }
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: urlRequest)
        } catch let error as URLError where error.code == .cannotLoadFromNetwork {
            throw ExecutorError.cacheMiss
        }
        let http = response as! HTTPURLResponse
        var headers: [String: String] = [:]
        for (name, value) in http.allHeaderFields { headers[String(describing: name)] = String(describing: value) }
        let result = ExecutorResponse(status: http.statusCode, headers: headers, body: data, url: http.url)
        if mode == .flagsEveryNetworkOnlySuccess, request.requestOptions[CachePolicy.Key.self] == .networkOnly,
           (200..<300).contains(http.statusCode) {
            return Self.saysNotModified(result)
        }
        if http.statusCode == 304, urlRequest.value(forHTTPHeaderField: "If-None-Match") != nil {
            lock.withLock { notModified += 1 }
            if let entry { return Self.saysNotModified(entry.response) }
            return result
        }
        if request.method == "GET", http.statusCode == 200, let etag = http.value(forHTTPHeaderField: "ETag") {
            lock.withLock { stored[request.url] = (etag, result) }
        }
        return result
    }

    private static func saysNotModified(_ response: ExecutorResponse) -> ExecutorResponse {
        ExecutorResponse(
            status: response.status, headers: response.headers, body: response.body, url: response.url,
            notModified: true)
    }
}

#if canImport(Darwin)
/// Sends a stored GET again with its validator and `Cache-Control:
/// only-if-cached`, which the conformance server answers 504, and returns
/// the stored body flagged notModified whatever came back. URLSession never
/// sends only-if-cached (it answers it locally), so the second send is
/// written to the socket by hand; everything else goes through a plain
/// DefaultExecutor.
final class OnlyIfCachedRevalidator: RequestExecutor, @unchecked Sendable {
    let inner = DefaultExecutor(accessToken: "conformance-token", userAgent: "conformance")
    private let lock = NSLock()
    private var stored: [URL: (etag: String, response: ExecutorResponse)] = [:]

    func execute(_ request: ExecutorRequest) async throws -> ExecutorResponse {
        guard request.method == "GET" else { return try await inner.execute(request) }
        if let entry = lock.withLock({ stored[request.url] }) {
            var headers = request.headers
            headers["If-None-Match"] = entry.etag
            headers["Cache-Control"] = "only-if-cached"
            _ = try await Self.send(request.url, headers: headers)
            return ExecutorResponse(
                status: entry.response.status, headers: entry.response.headers, body: entry.response.body,
                url: entry.response.url, notModified: true)
        }
        let response = try await inner.execute(request)
        if response.status == 200,
           let etag = response.headers.first(where: { $0.key.lowercased() == "etag" })?.value {
            lock.withLock { stored[request.url] = (etag, response) }
        }
        return response
    }

    /// A GET written to the socket as is; returns the reply's head.
    static func send(_ url: URL, headers: [String: String]) async throws -> String {
        let host = url.host ?? "127.0.0.1", port = url.port ?? 80
        let task = URLSession.shared.streamTask(withHostName: host, port: port)
        task.resume()
        defer { task.cancel() }
        var head = "GET \(url.path) HTTP/1.1\r\nHost: \(host):\(port)\r\nConnection: close\r\n"
        for (name, value) in headers { head += "\(name): \(value)\r\n" }
        try await task.write(Data((head + "\r\n").utf8), timeout: 5)
        var reply = Data()
        while reply.range(of: Data("\r\n\r\n".utf8)) == nil {
            let (chunk, atEOF) = try await task.readData(ofMinLength: 1, maxLength: 65_536, timeout: 5)
            if let chunk { reply.append(chunk) }
            if atEOF { break }
        }
        return String(decoding: reply, as: UTF8.self)
    }
}

#endif

/// Over an `ETagExecutor(.resolves304AndSaysSo)`: a network-only GET
/// answered with a fresh 200 is followed by more within the same execute.
/// `.honest` revalidates the new representation and returns what that
/// yields; `.returnsOld` revalidates it but returns the representation it
/// held before, flagged; `.otherAccount` sends the new validator for
/// another account's copy of the path, which the server answers 304, and
/// flags the fresh 200.
final class RevalidatesAChange: RequestExecutor, @unchecked Sendable {
    enum Mode { case honest, returnsOld, otherAccount }
    let mode: Mode
    let inner = ETagExecutor(mode: .resolves304AndSaysSo)
    private let lock = NSLock()
    private var previous: [URL: ExecutorResponse] = [:]

    init(mode: Mode) { self.mode = mode }

    func execute(_ request: ExecutorRequest) async throws -> ExecutorResponse {
        let before = lock.withLock { previous[request.url] }
        var response = try await inner.execute(request)
        if request.requestOptions[CachePolicy.Key.self] == .networkOnly, response.status == 200, !response.notModified {
            switch mode {
            case .honest:
                response = try await inner.execute(request)
            case .returnsOld:
                let again = try await inner.execute(request)
                response = again.notModified ? (before.map(Self.flagged) ?? again) : again
            case .otherAccount:
                let etag = response.headers.first { $0.key.lowercased() == "etag" }?.value ?? ""
                var components = URLComponents(url: request.url, resolvingAgainstBaseURL: false)!
                components.path = "/2/" + request.url.path.split(separator: "/").dropFirst().joined(separator: "/")
                _ = try await inner.execute(ExecutorRequest(
                    operation: request.operation, method: "GET", url: components.url!,
                    headers: request.headers.merging(["If-None-Match": etag]) { $1 }, idempotent: true))
                response = Self.flagged(response)
            }
        }
        if request.method == "GET", response.status == 200 { lock.withLock { previous[request.url] = response } }
        return response
    }

    private static func flagged(_ response: ExecutorResponse) -> ExecutorResponse {
        ExecutorResponse(
            status: response.status, headers: response.headers, body: response.body, url: response.url,
            notModified: true)
    }
}

/// Forwards to `inner` and keeps each response's notModified, by path.
final class FlagRecorder: RequestExecutor, @unchecked Sendable {
    let inner: any RequestExecutor
    private let lock = NSLock()
    private var recorded: [(path: String, notModified: Bool)] = []

    init(_ inner: any RequestExecutor) { self.inner = inner }

    func flags(path: String) -> [Bool] {
        lock.withLock { recorded.filter { $0.path == path }.map(\.notModified) }
    }

    func execute(_ request: ExecutorRequest) async throws -> ExecutorResponse {
        let response = try await inner.execute(request)
        lock.withLock { recorded.append((request.url.path, response.notModified)) }
        return response
    }
}

/// Says every GET's 200 was revalidated, though nothing sent a validator.
struct FlagsEveryGet: RequestExecutor {
    let inner = DefaultExecutor(accessToken: "conformance-token", userAgent: "conformance")

    func execute(_ request: ExecutorRequest) async throws -> ExecutorResponse {
        let response = try await inner.execute(request)
        return ExecutorResponse(
            status: response.status, headers: response.headers, body: response.body, url: response.url,
            notModified: request.method == "GET" && response.status == 200)
    }
}
