import Foundation
import Testing
import Fizzy
@testable import FizzySDKCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Per-call request options (README, Request options; ported from
/// basecamp-sdk's RequestOptionsTests): the options reach the transport on
/// every request a call makes, caller headers are validated once up front,
/// and the empty default changes nothing.
@Suite("Request options")
struct RequestOptionsTests {
    enum PolicyKey: RequestOptionKey { typealias Value = String }
    enum TraceKey: RequestOptionKey { typealias Value = Int }

    static let boardJSON = """
    {"id": "1", "name": "B", "all_access": true, "created_at": "2026-01-01T00:00:00Z", \
    "url": "https://app.fizzy.do/999/boards/1"}
    """
    static let board = Data(boardJSON.utf8)
    static let boardList = Data("[\(boardJSON)]".utf8)
    static let options = RequestOptions(headers: ["X-Request-Tag": "tag"]).with(PolicyKey.self, "cache-only")
    static let fastRetry = RetryConfig(maxAttempts: 2, baseDelayMs: 1, backoff: .constant, retryOn: [503])

    /// Records each request with the options it arrived with, and answers
    /// from a handler given the 1-based call number.
    final class Recorder: Transport, @unchecked Sendable {
        struct Sent {
            let request: URLRequest
            let options: RequestOptions?
        }
        private let lock = NSLock()
        private var _sent: [Sent] = []
        private let handler: @Sendable (Int, URLRequest) throws -> (Data, Int, [String: String])

        init(_ handler: @escaping @Sendable (Int, URLRequest) throws -> (Data, Int, [String: String])) {
            self.handler = handler
        }

        var sent: [Sent] { lock.withLock { _sent } }

        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            try answer(request, nil)
        }

        func data(for request: URLRequest, requestOptions: RequestOptions) async throws -> (Data, URLResponse) {
            try answer(request, requestOptions)
        }

        private func answer(_ request: URLRequest, _ options: RequestOptions?) throws -> (Data, URLResponse) {
            let n = lock.withLock { _sent.append(Sent(request: request, options: options)); return _sent.count }
            let (body, status, headers) = try handler(n, request)
            return (body, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!)
        }
    }

    final class StartEnd: FizzyHooks, @unchecked Sendable {
        private let lock = NSLock()
        private var s = 0, e = 0
        var counts: (Int, Int) { lock.withLock { (s, e) } }
        func onRequestStart(_ info: RequestInfo) { lock.withLock { s += 1 } }
        func onRequestEnd(_ info: RequestInfo, result: RequestResult) { lock.withLock { e += 1 } }
    }

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func next() -> Int { lock.withLock { n += 1; return n } }
    }

    static func client(
        _ transport: any Transport, auth: (any AuthStrategy)? = nil, enableCache: Bool = false,
        hooks: (any FizzyHooks)? = nil
    ) -> FizzyClient {
        FizzyClient(
            auth: auth ?? BearerAuth(tokenProvider: StaticTokenProvider("test-token")),
            userAgent: "test-suite",
            config: FizzyConfig(enableRetry: true, enableCache: enableCache),
            hooks: hooks, transport: transport)
    }

    static func ok(_ data: Data = board, status: Int = 200, headers: [String: String] = [:]) -> (Data, Int, [String: String]) {
        (data, status, ["Content-Type": "application/json"].merging(headers) { $1 })
    }

    static func expectUsage(_ label: String, _ body: () async throws -> Void) async {
        do {
            try await body()
            Issue.record("expected a usage error for \(label)")
        } catch let error as FizzyError {
            guard case .usage = error else {
                Issue.record("expected usage for \(label), got \(error)")
                return
            }
        } catch {
            Issue.record("expected FizzyError.usage for \(label), got \(error)")
        }
    }

    // MARK: - The value type

    @Test func typedValuesRoundTrip() {
        var options = RequestOptions().with(PolicyKey.self, "network")
        options[TraceKey.self] = 42
        #expect(options[PolicyKey.self] == "network")
        #expect(options.value(for: TraceKey.self) == 42)
        #expect(!options.isEmpty)
        #expect(RequestOptions().isEmpty)
        #expect(RequestOptions()[PolicyKey.self] == nil)
    }

    // MARK: - Propagation

    @Test func optionsAndCallerHeaderReachEveryRetryAttempt() async throws {
        let t = Recorder { n, _ in n == 1 ? Self.ok(Data(), status: 503) : Self.ok() }
        let boards = Self.client(t).boards
        let _: Board = try await boards.request(
            OperationInfo(service: "Boards", operation: "GetBoard", resourceType: "board", isMutation: false),
            method: "GET", path: "/999/boards/1", retryConfig: Self.fastRetry, requestOptions: Self.options)
        #expect(t.sent.count == 2)
        for sent in t.sent {
            #expect(sent.request.value(forHTTPHeaderField: "X-Request-Tag") == "tag")
            #expect(sent.options?[PolicyKey.self] == "cache-only")
        }
    }

    @Test func optionsReachNetworkErrorRetry() async throws {
        let t = Recorder { n, _ in
            if n == 1 { throw URLError(.networkConnectionLost) }
            return Self.ok()
        }
        let _: Board = try await Self.client(t).boards.request(
            OperationInfo(service: "Boards", operation: "GetBoard", resourceType: "board", isMutation: false),
            method: "GET", path: "/999/boards/1", retryConfig: Self.fastRetry, requestOptions: Self.options)
        #expect(t.sent.count == 2)
        for sent in t.sent {
            #expect(sent.request.value(forHTTPHeaderField: "X-Request-Tag") == "tag")
            #expect(sent.options?[PolicyKey.self] == "cache-only")
        }
    }

    @Test func optionsReachEveryPageOfAWalk() async throws {
        let t = Recorder { _, request in
            request.url?.query?.contains("page=2") == true
                ? Self.ok(Self.boardList)
                : Self.ok(Self.boardList, headers: ["Link": "<https://app.fizzy.do/999/boards.json?page=2>; rel=\"next\""])
        }
        let result = try await Self.client(t).boards.list(accountId: "999", requestOptions: Self.options)
        #expect(result.count == 2)
        #expect(t.sent.count == 2)
        for sent in t.sent {
            #expect(sent.request.value(forHTTPHeaderField: "X-Request-Tag") == "tag")
            #expect(sent.options?[PolicyKey.self] == "cache-only")
        }
    }

    @Test func aPageSiblingAndItsContinuationCarryOptions() async throws {
        let t = Recorder { n, _ in
            n == 1
                ? Self.ok(Self.boardList, headers: ["Link": "</999/boards.json?page=2>; rel=\"next\""])
                : Self.ok(Self.boardList)
        }
        let boards = Self.client(t).boards
        let first = try await boards.listPage(accountId: "999", requestOptions: Self.options)
        _ = try await boards.listPage(accountId: "999", continuation: first.next, requestOptions: Self.options)
        #expect(t.sent.count == 2)
        #expect(t.sent[1].request.url?.query == "page=2")
        for sent in t.sent {
            #expect(sent.request.value(forHTTPHeaderField: "X-Request-Tag") == "tag")
            #expect(sent.options?[PolicyKey.self] == "cache-only")
        }
    }

    @Test func aClientScopedOperationCarriesOptions() async throws {
        let identity = Data(#"{"accounts": []}"#.utf8)
        let t = Recorder { _, _ in Self.ok(identity) }
        _ = try? await Self.client(t).identity.me(requestOptions: Self.options)
        #expect(t.sent.count == 1)
        #expect(t.sent.first?.request.value(forHTTPHeaderField: "X-Request-Tag") == "tag")
        #expect(t.sent.first?.options?[PolicyKey.self] == "cache-only")
    }

    /// An auth strategy that sets a header the SDK does not own, counting
    /// its runs.
    struct APIKeyAuth: AuthStrategy {
        let runs: Counter
        func authenticate(_ request: inout URLRequest) async throws {
            _ = runs.next()
            request.setValue("strategy-key", forHTTPHeaderField: "X-API-Key")
        }
    }

    final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var _values: [String?] = []
        var values: [String?] { lock.withLock { _values } }
        func append(_ value: String?) { lock.withLock { _values.append(value) } }
    }

    @Test func callerHeaderWinsOverTheAuthStrategysOnEveryAttempt() async throws {
        // The re-authentication before a retry sets the strategy's X-API-Key
        // again; the caller's value must still win on that attempt, as on
        // the first, at the transport and inside configure.
        let t = Recorder { n, _ in n == 1 ? Self.ok(Data(), status: 503) : Self.ok() }
        let runs = Counter()
        let seen = Seen()
        let options = RequestOptions(headers: ["X-API-Key": "caller-key"]) { request in
            seen.append(request.value(forHTTPHeaderField: "X-API-Key"))
        }
        let _: Board = try await Self.client(t, auth: APIKeyAuth(runs: runs)).boards.request(
            OperationInfo(service: "Boards", operation: "GetBoard", resourceType: "board", isMutation: false),
            method: "GET", path: "/999/boards/1", retryConfig: Self.fastRetry, requestOptions: options)
        #expect(runs.next() == 3, "authenticated once per attempt")
        #expect(t.sent.count == 2)
        #expect(t.sent.first?.request.value(forHTTPHeaderField: "X-API-Key") == "caller-key")
        #expect(t.sent.last?.request.value(forHTTPHeaderField: "X-API-Key") == "caller-key")
        #expect(seen.values.count == 2)
        #expect(seen.values.first == "caller-key")
        #expect(seen.values.last == "caller-key")
    }

    @Test func configureRunsOnEveryAttemptAfterTheSDKsHeaders() async throws {
        let t = Recorder { n, _ in n == 1 ? Self.ok(Data(), status: 503) : Self.ok(Data(), status: 204) }
        let options = RequestOptions(headers: ["X-Request-Tag": "tag"]) { request in
            // configure sees the SDK's last word, and starts from the SDK's
            // copy each attempt (no accumulation).
            let previous = request.value(forHTTPHeaderField: "X-Attempt") ?? ""
            request.setValue(previous + "x", forHTTPHeaderField: "X-Attempt")
            request.setValue("caller-ua", forHTTPHeaderField: "User-Agent")
            request.setValue("\(request.value(forHTTPHeaderField: "Authorization") ?? "none")|\(request.value(forHTTPHeaderField: "X-Request-Tag") ?? "none")", forHTTPHeaderField: "X-Seen")
        }
        try await Self.client(t).boards.requestVoid(
            OperationInfo(service: "Boards", operation: "DeleteBoard", resourceType: "board", isMutation: true),
            method: "DELETE", path: "/999/boards/1", retryConfig: Self.fastRetry, requestOptions: options)
        #expect(t.sent.count == 2)
        for sent in t.sent {
            #expect(sent.request.value(forHTTPHeaderField: "X-Attempt") == "x")
            #expect(sent.request.value(forHTTPHeaderField: "User-Agent") == "caller-ua")
            #expect(sent.request.value(forHTTPHeaderField: "X-Seen") == "Bearer test-token|tag")
        }
    }

    @Test func aMutationKeepsContentTypeAndCarriesOptions() async throws {
        let t = Recorder { _, _ in Self.ok(status: 201) }
        _ = try await Self.client(t).boards.create(
            accountId: "999", req: CreateBoardRequest(name: "New"),
            requestOptions: RequestOptions(headers: ["Idempotency-Key": "k"]))
        let request = try #require(t.sent.last?.request)
        #expect(request.value(forHTTPHeaderField: "Idempotency-Key") == "k")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
    }

    @Test func optionsDoNotPersistPastTheCall() async throws {
        let t = Recorder { _, _ in Self.ok() }
        let boards = Self.client(t).boards
        _ = try await boards.get(accountId: "999", boardId: "1", requestOptions: Self.options)
        _ = try await boards.get(accountId: "999", boardId: "1")
        let second = try #require(t.sent.last)
        #expect(second.request.value(forHTTPHeaderField: "X-Request-Tag") == nil)
        #expect(second.options?.isEmpty == true)
    }

    @Test func magicLinkFlowForwardsOptionsToEachCall() async throws {
        let t = Recorder { n, _ in
            n == 1
                ? Self.ok(Data(#"{"pending_authentication_token": "p"}"#.utf8), status: 201)
                : Self.ok(Data(#"{"session_token": "s"}"#.utf8))
        }
        let flow = MagicLinkFlow(userAgent: "test-suite", transport: t)
        try await flow.start(emailAddress: "a@example.com", requestOptions: Self.options)
        _ = try? await flow.redeem(code: "123456", requestOptions: Self.options)
        #expect(t.sent.count == 2)
        for sent in t.sent {
            #expect(sent.request.value(forHTTPHeaderField: "X-Request-Tag") == "tag")
            #expect(sent.options?[PolicyKey.self] == "cache-only")
        }
    }

    // MARK: - Empty default and the wire

    @Test func emptyOptionsChangeNothing() async throws {
        let t = Recorder { _, _ in Self.ok() }
        let boards = Self.client(t).boards
        _ = try await boards.get(accountId: "999", boardId: "1")
        _ = try await boards.get(accountId: "999", boardId: "1", requestOptions: RequestOptions())
        let requests = t.sent.map(\.request)
        #expect(requests.count == 2)
        #expect(requests[0] == requests[1])
        #expect(Set((requests[0].allHTTPHeaderFields ?? [:]).keys.map { $0.lowercased() })
            == ["authorization", "user-agent", "accept"])
    }

    @Test func valuesNeverReachTheWire() async throws {
        let t = Recorder { _, _ in Self.ok() }
        let marker = "opaque-marker-value-7f3a"
        _ = try await Self.client(t).boards.get(
            accountId: "999", boardId: "1", requestOptions: RequestOptions().with(PolicyKey.self, marker))
        let request = try #require(t.sent.last?.request)
        let wire = (request.allHTTPHeaderFields ?? [:]).map { "\($0.key): \($0.value)" }.joined(separator: "\n")
            + (request.url?.absoluteString ?? "")
            + String(decoding: request.httpBody ?? Data(), as: UTF8.self)
        #expect(!wire.contains(marker))
        #expect(t.sent.last?.options?[PolicyKey.self] == marker)
    }

    // MARK: - Refusals: zero requests

    @Test func ownedHeadersRefusedCaseInsensitivelyBeforeAnyRequest() async {
        for name in ["Authorization", "authorization", "Cookie", "COOKIE", "USER-AGENT", "Accept", "content-type"] {
            let t = Recorder { _, _ in Self.ok() }
            await Self.expectUsage(name) {
                _ = try await Self.client(t).boards.get(
                    accountId: "999", boardId: "1", requestOptions: RequestOptions(headers: [name: "x"]))
            }
            #expect(t.sent.isEmpty, "\(name)")
        }
    }

    @Test func aCallerCookieIsRefusedUnderCookieAuthToo() async {
        let t = Recorder { _, _ in Self.ok(Self.boardList) }
        await Self.expectUsage("Cookie under CookieAuth") {
            _ = try await Self.client(t, auth: CookieAuth(sessionToken: "s")).boards.list(
                accountId: "999", requestOptions: RequestOptions(headers: ["cookie": "session_token=other"]))
        }
        #expect(t.sent.isEmpty)
    }

    @Test func transportHeadersRefusedBeforeAnyRequest() async {
        for name in ["Host", "content-length", "Transfer-Encoding", "connection", "Keep-Alive", "upgrade", "Expect", "te", "Trailer"] {
            let t = Recorder { _, _ in Self.ok() }
            await Self.expectUsage(name) {
                _ = try await Self.client(t).boards.get(
                    accountId: "999", boardId: "1", requestOptions: RequestOptions(headers: [name: "x"]))
            }
            #expect(t.sent.isEmpty, "\(name)")
        }
    }

    @Test func unsafeHeadersRefusedBeforeAnyRequest() async {
        let cases: [(String, String)] = [
            ("X-Tag", "a\r\nX-Injected: 1"), ("X-Tag", "a\nb"), ("X-Tag", "a\rb"), ("X-Tag", "a\u{0}b"),
            ("Bad Name", "v"), ("Bad:Name", "v"), ("", "v"),
        ]
        for (name, value) in cases {
            let t = Recorder { _, _ in Self.ok(Self.boardList) }
            await Self.expectUsage("\(name.debugDescription)=\(value.debugDescription)") {
                _ = try await Self.client(t).boards.list(accountId: "999", requestOptions: RequestOptions(headers: [name: value]))
            }
            #expect(t.sent.isEmpty)
        }
    }

    @Test func headerNamesDifferingOnlyByCaseRefusedBeforeAnyRequest() async {
        let t = Recorder { _, _ in Self.ok() }
        await Self.expectUsage("X-Trace/x-trace") {
            _ = try await Self.client(t).boards.get(
                accountId: "999", boardId: "1", requestOptions: RequestOptions(headers: ["X-Trace": "a", "x-trace": "b"]))
        }
        #expect(t.sent.isEmpty)
    }

    @Test func aRefusedPageSiblingSendsNothing() async {
        let t = Recorder { _, _ in Self.ok(Self.boardList) }
        await Self.expectUsage("page sibling") {
            _ = try await Self.client(t).boards.listPage(
                accountId: "999", requestOptions: RequestOptions(headers: ["Authorization": "Bearer x"]))
        }
        #expect(t.sent.isEmpty)
    }

    // MARK: - configure may not move the origin or the method

    @Test func configureChangingTheOriginIsRefusedBeforeSending() async {
        let moves: [(String, @Sendable (inout URLRequest) -> Void)] = [
            ("host", { $0.url = URL(string: "https://evil.example/999/boards/1") }),
            ("scheme", { $0.url = URL(string: "http://app.fizzy.do/999/boards/1") }),
            ("port", { $0.url = URL(string: "https://app.fizzy.do:8443/999/boards/1") }),
            ("nil url", { $0.url = nil }),
        ]
        for (label, move) in moves {
            let t = Recorder { _, _ in Self.ok() }
            await Self.expectUsage(label) {
                _ = try await Self.client(t).boards.get(accountId: "999", boardId: "1", requestOptions: RequestOptions(configure: move))
            }
            #expect(t.sent.isEmpty, "\(label)")
        }
    }

    @Test func configureChangingTheMethodIsRefusedBeforeSending() async {
        let t = Recorder { _, _ in Self.ok() }
        await Self.expectUsage("method") {
            _ = try await Self.client(t).boards.get(
                accountId: "999", boardId: "1", requestOptions: RequestOptions(configure: { $0.httpMethod = "DELETE" }))
        }
        #expect(t.sent.isEmpty)
    }

    @Test func configureMayChangeEverythingButTheOrigin() async throws {
        let t = Recorder { _, _ in Self.ok() }
        _ = try await Self.client(t).boards.get(accountId: "999", boardId: "1", requestOptions: RequestOptions { request in
            request.url = URL(string: "https://App.Fizzy.DO:443/999/boards/1?x=1")
        })
        #expect(t.sent.last?.request.url?.query == "x=1")
    }

    @Test func configureMovingTheOriginOnARetryIsRefusedBeforeThatAttempt() async {
        let t = Recorder { _, _ in Self.ok(Data(), status: 503) }
        let hooks = StartEnd()
        let runs = Counter()
        let options = RequestOptions { request in
            if runs.next() == 2 { request.url = URL(string: "https://evil.example/") }
        }
        await Self.expectUsage("retry") {
            let _: Board = try await Self.client(t, hooks: hooks).boards.request(
                OperationInfo(service: "Boards", operation: "GetBoard", resourceType: "board", isMutation: false),
                method: "GET", path: "/999/boards/1", retryConfig: Self.fastRetry, requestOptions: options)
        }
        #expect(t.sent.count == 1, "the first attempt went out; the moved one did not")
        // The refused attempt never started: no unpaired request-start event.
        #expect(hooks.counts == (1, 1))
    }

    @Test func configureMovingTheOriginOnAPageIsRefusedBeforeThatPage() async {
        let t = Recorder { _, _ in
            Self.ok(Self.boardList, headers: ["Link": "<https://app.fizzy.do/999/boards.json?page=2>; rel=\"next\""])
        }
        let options = RequestOptions { request in
            if request.url?.query?.contains("page=2") == true {
                request.url = URL(string: "https://evil.example/999/boards.json?page=2")
            }
        }
        await Self.expectUsage("page") {
            _ = try await Self.client(t).boards.list(accountId: "999", requestOptions: options)
        }
        #expect(t.sent.count == 1, "page 1 went out; the moved page 2 did not")
    }

    // MARK: - The ETag cache steps aside

    @Test func aCallerIfNoneMatchBypassesTheETagCache() async throws {
        let t = Recorder { n, _ in n == 1 ? Self.ok(headers: ["ETag": "\"sdk\""]) : Self.ok(Data(), status: 304) }
        let boards = Self.client(t, enableCache: true).boards
        _ = try await boards.get(accountId: "999", boardId: "1")   // primes the cache
        await #expect(throws: (any Error).self, "a 304 to the caller's own conditional GET is not answered from the store") {
            _ = try await boards.get(
                accountId: "999", boardId: "1", requestOptions: RequestOptions(headers: ["If-None-Match": "\"mine\""]))
        }
        #expect(t.sent.last?.request.value(forHTTPHeaderField: "If-None-Match") == "\"mine\"")
    }

    @Test func aPlainCallStillUsesTheETagCache() async throws {
        let t = Recorder { n, _ in n == 1 ? Self.ok(headers: ["ETag": "\"sdk\""]) : Self.ok(Data(), status: 304) }
        let boards = Self.client(t, enableCache: true).boards
        _ = try await boards.get(accountId: "999", boardId: "1")
        let again = try await boards.get(accountId: "999", boardId: "1", requestOptions: RequestOptions().with(PolicyKey.self, "v"))
        #expect(again.name == "B")
        #expect(t.sent.last?.request.value(forHTTPHeaderField: "If-None-Match") == "\"sdk\"")
    }

    // MARK: - Transport default

    final class LegacyTransport: Transport, @unchecked Sendable {
        private let lock = NSLock()
        private var _headers: [String: String]?
        var headers: [String: String]? { lock.withLock { _headers } }
        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            lock.withLock { _headers = request.allHTTPHeaderFields }
            return (RequestOptionsTests.board, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!)
        }
    }

    @Test func transportDefaultForwardsToDataForRequest() async throws {
        let t = LegacyTransport()
        _ = try await Self.client(t).boards.get(accountId: "999", boardId: "1", requestOptions: Self.options)
        #expect(t.headers?["X-Request-Tag"] == "tag")
    }
}
