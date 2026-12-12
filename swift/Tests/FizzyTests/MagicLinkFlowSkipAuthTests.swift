import Foundation
import Testing
import Fizzy
@testable import FizzySDKCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// MagicLinkFlow is pre-authentication bootstrap: run through an executor that
/// wraps a `DefaultExecutor` configured with the app's credential, its requests
/// still carry none of that credential. The only credential on the wire is the
/// flow's own cookie: none on start, exactly `pending_authentication_token` on
/// redeem (a resumed flow's too, across a redirect hop). An ordinary generated
/// call through the same executor still carries the strategy's credential.
/// A real listener on 127.0.0.1 and the shipped `URLSessionTransport`, so what
/// is asserted is what reached the socket.
@Suite("MagicLinkFlow skips the client's auth")
struct MagicLinkFlowSkipAuthTests {
    static let sessionSecret = "SESSION-SECRET"
    static let bearerSecret = "BEARER-SECRET"

    /// An auth strategy that counts its calls before delegating.
    final class CountingAuth: AuthStrategy, @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        let inner: any AuthStrategy
        init(_ inner: any AuthStrategy) { self.inner = inner }
        var calls: Int { lock.withLock { n } }
        func authenticate(_ request: inout URLRequest) async throws {
            lock.withLock { n += 1 }
            try await inner.authenticate(&request)
        }
    }

    /// An app executor that hands every request to the default executor it wraps.
    struct AppWrapper: RequestExecutor {
        let inner: DefaultExecutor
        func execute(_ request: ExecutorRequest) async throws -> ExecutorResponse {
            try await inner.execute(request)
        }
    }

    static let strategies: [String] = ["cookie", "bearer"]

    static func strategy(_ name: String) -> any AuthStrategy {
        name == "cookie"
            ? CookieAuth(sessionToken: sessionSecret)
            : BearerAuth(tokenProvider: StaticTokenProvider(bearerSecret))
    }

    /// Every value of a header in a raw request head, its name compared case-insensitively.
    static func values(_ name: String, in head: String) -> [String] {
        let prefix = name.lowercased() + ":"
        return head.components(separatedBy: "\r\n")
            .filter { $0.lowercased().hasPrefix(prefix) }
            .map { $0.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces) }
    }

    static func reply(_ status: Int, _ body: String, extra: String = "") -> String {
        "HTTP/1.1 \(status) OK\r\nContent-Type: application/json\r\n\(extra)Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
    }

    /// Fizzy's answers: start sets the pending cookie (and another, which a
    /// cookie store would replay) with Set-Cookie, as the real app does; the
    /// first redeem at `?hop` absent is answered with a same-origin 307 when
    /// `redirectRedeem` is set, which a write's redirect never follows.
    static func listener(redirectRedeem: Bool = false) throws -> RedirectTests.Listener {
        try RedirectTests.Listener { head in
            let requestLine = head.components(separatedBy: "\r\n").first ?? ""
            if requestLine.hasPrefix("POST /session.json") {
                return reply(
                    201, #"{"pending_authentication_token":"p;1"}"#,
                    extra: "Set-Cookie: pending_authentication_token=p%3B1; path=/\r\nSet-Cookie: stored_by_server=leak; path=/\r\n")
            }
            if requestLine.hasPrefix("POST /session/magic_link.json ") && redirectRedeem {
                return RedirectTests.redirect(307, "/session/magic_link.json?hop=1")
            }
            if requestLine.hasPrefix("POST /session/magic_link.json") {
                return reply(200, #"{"session_token":"new-session","requires_signup_completion":false}"#)
            }
            if requestLine.hasPrefix("GET /999/boards/abc123") {
                return RedirectTests.ok(RedirectTests.board)
            }
            return reply(404, "{}")
        }
    }

    /// A transport whose session keeps and replays cookies, the default
    /// `URLSessionConfiguration` behaviour, so a request that leaves cookie
    /// handling on would send the store's cookies too.
    static func cookieStoringTransport() -> URLSessionTransport {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        // An ephemeral session has its own in-memory cookie store.
        configuration.httpShouldSetCookies = true
        configuration.httpCookieAcceptPolicy = .always
        return URLSessionTransport(session: URLSession(configuration: configuration))
    }

    static func executor(_ origin: String, auth: CountingAuth) -> AppWrapper {
        AppWrapper(inner: DefaultExecutor(
            auth: auth, userAgent: "default-executor/1.0", config: FizzyConfig(baseURL: origin),
            transport: cookieStoringTransport()))
    }

    static func expectNoAmbientCredential(_ head: String) {
        #expect(values("Authorization", in: head).isEmpty, "no Authorization on a flow request: \(head)")
        #expect(!head.contains(sessionSecret), "the session cookie never appears: \(head)")
        #expect(!head.contains(bearerSecret), "the bearer token never appears: \(head)")
        #expect(!head.contains("stored_by_server"), "no cookie-store replay: \(head)")
    }

    @Test("A fresh flow's start and redeem carry only the flow's cookie", arguments: strategies)
    func freshFlow(strategy: String) async throws {
        let api = try Self.listener()
        defer { api.stop() }
        let auth = CountingAuth(Self.strategy(strategy))
        let flow = MagicLinkFlow(baseURL: api.origin, userAgent: "app/1.0", executor: Self.executor(api.origin, auth: auth))

        try await flow.start(emailAddress: "jane@example.com")
        let session = try await flow.redeem(code: "123456")

        #expect(session.sessionToken == "new-session")
        let heads = api.requests
        try #require(heads.count == 2)
        #expect(heads[0].hasPrefix("POST /session.json "))
        #expect(Self.values("Cookie", in: heads[0]).isEmpty, "start carries no Cookie: \(heads[0])")
        #expect(heads[1].hasPrefix("POST /session/magic_link.json "))
        #expect(Self.values("Cookie", in: heads[1]) == ["pending_authentication_token=p%3B1"], "redeem: \(heads[1])")
        heads.forEach(Self.expectNoAmbientCredential)
        #expect(auth.calls == 0, "the auth strategy never runs for a flow request")
    }

    /// The first start's Set-Cookie went into the session's cookie store; a
    /// second sign-in on the same executor starts with nothing, not with what
    /// the store kept.
    @Test("A later flow's start on the same executor sends no stored cookie", arguments: strategies)
    func secondStartSendsNoStoredCookie(strategy: String) async throws {
        let api = try Self.listener()
        defer { api.stop() }
        let auth = CountingAuth(Self.strategy(strategy))
        let executor = Self.executor(api.origin, auth: auth)
        try await MagicLinkFlow(baseURL: api.origin, userAgent: "app/1.0", executor: executor)
            .start(emailAddress: "jane@example.com")
        try await MagicLinkFlow(baseURL: api.origin, userAgent: "app/1.0", executor: executor)
            .start(emailAddress: "joe@example.com")

        let heads = api.requests
        try #require(heads.count == 2)
        for head in heads {
            #expect(Self.values("Cookie", in: head).isEmpty, "start carries no Cookie: \(head)")
            Self.expectNoAmbientCredential(head)
        }
        #expect(auth.calls == 0)
    }

    /// The redeem is a POST, so its same-origin 307 is not followed (basecamp-sdk
    /// SPEC §13 "Redirect Handling"): the 307 is the answer, an `api` error,
    /// and the one request sent carried only the pending cookie.
    @Test("A resumed flow's redeem carries only the pending cookie, and its redirect is not followed", arguments: strategies)
    func resumedFlow(strategy: String) async throws {
        let api = try Self.listener(redirectRedeem: true)
        defer { api.stop() }
        let auth = CountingAuth(Self.strategy(strategy))
        let flow = MagicLinkFlow.resume(
            pendingToken: "p;1", baseURL: api.origin, userAgent: "app/1.0", executor: Self.executor(api.origin, auth: auth))

        do {
            _ = try await flow.redeem(code: "123456")
            Issue.record("a redeem answered 307 succeeded")
        } catch let error as FizzyError {
            #expect(error.httpStatusCode == 307, "\(error)")
        }

        let heads = api.requests
        try #require(heads.count == 1, "the redeem's 307 was followed: \(heads)")
        #expect(heads[0].hasPrefix("POST /session/magic_link.json "))
        for head in heads {
            #expect(Self.values("Cookie", in: head) == ["pending_authentication_token=p%3B1"], "redeem: \(head)")
            Self.expectNoAmbientCredential(head)
        }
        #expect(auth.calls == 0, "the auth strategy never runs for a flow request")
    }

    // MARK: - The default stack under skipAuth

    static let read = OperationInfo(service: "Boards", operation: "GetBoard", resourceType: "board", isMutation: false)

    /// A retry re-authenticates before its next attempt; a skipAuth request is
    /// sent unauthenticated on every attempt, and the strategy is never asked.
    @Test("Every attempt of a retried skipAuth request goes without auth", arguments: strategies)
    func retriedAttemptsSkipAuth(strategy: String) async throws {
        let t = RequestOptionsTests.Recorder { n, _ in
            n == 1 ? RequestOptionsTests.ok(Data(), status: 503) : RequestOptionsTests.ok()
        }
        let auth = CountingAuth(Self.strategy(strategy))
        let executor = DefaultExecutor(auth: auth, userAgent: "test-suite", transport: t)
        let request = ExecutorRequest(
            operation: Self.read, method: "GET", url: URL(string: "https://app.fizzy.do/999/boards/1")!,
            headers: ["Cookie": "flow=1"], idempotent: true,
            retryPolicy: RetryConfig(maxAttempts: 2, baseDelayMs: 1, backoff: .constant, retryOn: [503]),
            skipAuth: true)

        let response = try await executor.execute(request)

        #expect(response.status == 200)
        #expect(t.sent.count == 2)
        for sent in t.sent {
            #expect(sent.request.value(forHTTPHeaderField: "Authorization") == nil)
            #expect(sent.request.value(forHTTPHeaderField: "Cookie") == "flow=1")
            #expect(sent.request.httpShouldHandleCookies == false)
        }
        #expect(auth.calls == 0)
    }

    @Test("A walk's follow-up page marked skipAuth goes without auth")
    func pageSkipsAuth() async throws {
        let t = RequestOptionsTests.Recorder { _, _ in RequestOptionsTests.ok(RequestOptionsTests.boardList) }
        let auth = CountingAuth(Self.strategy("bearer"))
        let executor = DefaultExecutor(auth: auth, userAgent: "test-suite", transport: t)
        let page = ExecutorRequest(
            operation: Self.read, method: "GET", url: URL(string: "https://app.fizzy.do/999/boards.json?page=2")!,
            headers: ["User-Agent": "test-suite"], body: nil, idempotent: true, requestOptions: .init(),
            kind: .page, skipAuth: true)

        _ = try await executor.execute(page)

        #expect(t.sent.count == 1)
        #expect(t.sent[0].request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(auth.calls == 0)
    }

    /// An entry stored for an unauthenticated read would be keyed by no
    /// credential at all; the cache neither answers nor stores one.
    @Test("The ETag cache steps aside for a skipAuth read")
    func cacheStepsAside() async throws {
        let t = RequestOptionsTests.Recorder { _, _ in RequestOptionsTests.ok(headers: ["ETag": "\"e1\""]) }
        let executor = DefaultExecutor(
            accessToken: "secret", userAgent: "test-suite", config: FizzyConfig(enableCache: true), transport: t)
        let request = ExecutorRequest(
            operation: Self.read, method: "GET", url: URL(string: "https://app.fizzy.do/999/boards/1")!,
            idempotent: true, skipAuth: true)

        _ = try await executor.execute(request)
        _ = try await executor.execute(request)

        #expect(t.sent.count == 2)
        #expect(t.sent.allSatisfy { $0.request.value(forHTTPHeaderField: "If-None-Match") == nil })
    }

    @Test("The flag rides header edits, and a generated call is not marked")
    func flagDefaults() async throws {
        let request = ExecutorRequest(
            operation: Self.read, method: "GET", url: URL(string: "https://app.fizzy.do/999/boards/1")!, idempotent: true)
        #expect(request.skipAuth == false)
        #expect(request.skippingAuth().settingHeader("Cookie", "a=1").skipAuth)

        let app = ExecutorTests.AppExecutor { _, _ in ExecutorTests.ok() }
        _ = try await ExecutorTests.client(app).boards.get(accountId: "999", boardId: "1")
        #expect(app.requests.map(\.skipAuth) == [false])
    }

    @Test("An ordinary generated call through the same executor still carries the strategy's credential", arguments: strategies)
    func ordinaryCallIsAuthenticated(strategy: String) async throws {
        let api = try Self.listener()
        defer { api.stop() }
        let auth = CountingAuth(Self.strategy(strategy))
        let executor = Self.executor(api.origin, auth: auth)
        let flow = MagicLinkFlow(baseURL: api.origin, userAgent: "app/1.0", executor: executor)
        try await flow.start(emailAddress: "jane@example.com")
        let client = try FizzyClient(executor: executor, userAgent: "app/1.0", config: FizzyConfig(baseURL: api.origin))

        _ = try await client.boards.get(accountId: "999", boardId: "abc123")

        let heads = api.requests
        try #require(heads.count == 2)
        Self.expectNoAmbientCredential(heads[0])
        let read = heads[1]
        if strategy == "cookie" {
            #expect(Self.values("Cookie", in: read) == ["session_token=\(Self.sessionSecret)"], "\(read)")
            #expect(Self.values("Authorization", in: read).isEmpty)
        } else {
            #expect(Self.values("Authorization", in: read) == ["Bearer \(Self.bearerSecret)"], "\(read)")
        }
        #expect(auth.calls == 1)
    }
}
