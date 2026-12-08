import Foundation
import Testing
import Fizzy
@testable import FizzySDKCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The default executor handed a request a wrapper built: it authenticates
/// only the API origin, keeps its ETag cache out of a request that carries
/// someone else's credential or validator, keeps the given headers on every
/// attempt, and ends each attempt it starts exactly once.
@Suite("DefaultExecutor hardening")
struct DefaultExecutorHardeningTests {
    typealias Recorder = RequestOptionsTests.Recorder

    static let getBoard = OperationInfo(service: "Boards", operation: "GetBoard", resourceType: "board", isMutation: false)
    static let listBoards = OperationInfo(service: "Boards", operation: "ListBoards", resourceType: "board", isMutation: false)

    static func request(
        _ url: String, operation: OperationInfo = getBoard, headers: [String: String] = [:],
        retryPolicy: RetryConfig = RetryConfig(maxAttempts: 1, baseDelayMs: 1, backoff: .constant, retryOn: [])
    ) -> ExecutorRequest {
        ExecutorRequest(
            operation: operation, method: "GET", url: URL(string: url)!,
            headers: ["User-Agent": "test-suite", "Accept": "application/json"].merging(headers) { $1 },
            idempotent: true, retryPolicy: retryPolicy)
    }

    final class CountingTokens: TokenProvider, @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        var calls: Int { lock.withLock { n } }
        func accessToken() async throws -> String { lock.withLock { n += 1 }; return "secret" }
    }

    // MARK: - Credentials go only to the API origin

    @Test(arguments: [
        "https://evil.example/999/boards/1",
        "https://app.fizzy.do:8443/999/boards/1",
        "https://sub.fizzy.do/999/boards/1",
        "https://evil.example/999/boards/1?signature=s3cr3t",
    ])
    func theDefaultExecutorRefusesARequestOffTheAPIOrigin(url: String) async {
        let tokens = CountingTokens()
        let t = Recorder { _, _ in RequestOptionsTests.ok() }
        let inner = DefaultExecutor(tokenProvider: tokens, userAgent: "test-suite", transport: t)
        do {
            _ = try await inner.execute(Self.request(url))
            Issue.record("expected usage for \(url)")
        } catch FizzyError.usage(let message, _) {
            #expect(!message.contains("s3cr3t"), "the refusal names the origin, never the query")
            #expect(!message.contains("/999/boards"), "the refusal names the origin, never the path")
        } catch {
            Issue.record("expected usage for \(url), got \(error)")
        }
        #expect(tokens.calls == 0, "no credential fetched for \(url)")
        #expect(t.sent.isEmpty, "nothing sent for \(url)")
    }

    @Test func theDefaultExecutorRefusesAnOffOriginPageRead() async {
        let tokens = CountingTokens()
        let t = Recorder { _, _ in RequestOptionsTests.ok() }
        let inner = DefaultExecutor(tokenProvider: tokens, userAgent: "test-suite", transport: t)
        await RequestOptionsTests.expectUsage("off-origin page") {
            _ = try await inner.httpClient.perform(ExecutorRequest(
                operation: Self.listBoards, method: "GET", url: URL(string: "https://evil.example/999/boards.json?page=2")!,
                headers: [:], body: nil, idempotent: true, requestOptions: .init(), kind: .page))
        }
        #expect(tokens.calls == 0)
        #expect(t.sent.isEmpty)
    }

    /// Loopback is the one exception, as in the Go, TypeScript, Ruby and Rust
    /// default executors: the shipped conformance suite serves from 127.0.0.1
    /// and runs against an executor configured for the real API.
    @Test(arguments: ["http://127.0.0.1:4321/999/boards/1", "http://localhost:9/999/boards/1", "http://[::1]:80/999/boards/1"])
    func theDefaultExecutorSendsToLoopbackWhateverItsBaseURL(url: String) async throws {
        let tokens = CountingTokens()
        let t = Recorder { _, _ in RequestOptionsTests.ok() }
        let inner = DefaultExecutor(tokenProvider: tokens, userAgent: "test-suite", transport: t)
        let response = try await inner.execute(Self.request(url))
        #expect(response.status == 200)
        #expect(tokens.calls == 1)
        #expect(t.sent.first?.request.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
    }

    @Test func theDefaultExecutorSendsToItsOwnOrigin() async throws {
        let tokens = CountingTokens()
        let t = Recorder { _, _ in RequestOptionsTests.ok() }
        let inner = DefaultExecutor(
            tokenProvider: tokens, userAgent: "test-suite",
            config: FizzyConfig(baseURL: "https://fizzy.example:8443"), transport: t)
        _ = try await inner.execute(Self.request("https://FIZZY.example:8443/999/boards/1"))
        #expect(t.sent.count == 1)
        await RequestOptionsTests.expectUsage("default port off a non-default base") {
            _ = try await inner.execute(Self.request("https://fizzy.example/999/boards/1"))
        }
        #expect(t.sent.count == 1)
    }

    // MARK: - The ETag cache steps aside for a credential or validator it did not set

    static let listURL = "https://app.fizzy.do/999/boards.json"
    static let aBody = Data(#"[{"id": "A"}]"#.utf8)
    static let aHeaders = ["ETag": "\"a\"", "Link": "<https://app.fizzy.do/999/boards.json?page=2>; rel=\"next\"", "X-Total-Count": "41"]

    /// Each trigger alone, some spelled in lower case as a wrapper might.
    static let identityOrValidator: [[String: String]] = [
        ["cookie": "session_token=B"],
        ["Authorization": "Bearer B"],
        ["if-none-match": "\"b\""],
        ["If-Modified-Since": "Mon, 07 Dec 2026 00:00:00 GMT"],
        ["Cookie": "session_token=B", "If-None-Match": "\"b\""],
    ]

    @Test(arguments: identityOrValidator)
    func aCachedBodyNeverAnswersARequestCarryingAnotherCredentialOrValidator(headers: [String: String]) async throws {
        // A's read is cached; the same URL is then sent with a credential or
        // validator the SDK did not set, and the server rightly answers 304
        // for that one. A's body, Link and count must not surface.
        let t = Recorder { n, _ in
            n == 1 ? RequestOptionsTests.ok(Self.aBody, headers: Self.aHeaders)
                   : RequestOptionsTests.ok(Data(), status: 304, headers: ["ETag": "\"b\""])
        }
        let inner = DefaultExecutor(
            accessToken: "secret", userAgent: "test-suite", config: FizzyConfig(enableCache: true), transport: t)
        let first = try await inner.execute(Self.request(Self.listURL, operation: Self.listBoards))
        #expect(first.body == Self.aBody)

        let second = try await inner.execute(Self.request(Self.listURL, operation: Self.listBoards, headers: headers))
        #expect(t.sent.count == 2)
        #expect(second.status == 304, "the server's 304 is the answer, not A's cached 200")
        #expect(second.body != Self.aBody)
        #expect(second.headers["Link"] == nil && second.headers["X-Total-Count"] == nil)
        let sentValidator = t.sent[1].request.value(forHTTPHeaderField: "If-None-Match")
        #expect(sentValidator != "\"a\"", "the cache's validator is not added")
    }

    @Test(arguments: identityOrValidator)
    func aResponseToAnotherCredentialOrValidatorIsNeverStored(headers: [String: String]) async throws {
        let bBody = Data(#"[{"id": "B"}]"#.utf8)
        let t = Recorder { n, request in
            switch n {
            case 1: RequestOptionsTests.ok(bBody, headers: ["ETag": "\"b\""])
            default: request.value(forHTTPHeaderField: "If-None-Match") == "\"b\""
                ? RequestOptionsTests.ok(Data(), status: 304)
                : RequestOptionsTests.ok(Self.aBody, headers: ["ETag": "\"a\""])
            }
        }
        let inner = DefaultExecutor(
            accessToken: "secret", userAgent: "test-suite", config: FizzyConfig(enableCache: true), transport: t)
        _ = try await inner.execute(Self.request(Self.listURL, operation: Self.listBoards, headers: headers))
        let plain = try await inner.execute(Self.request(Self.listURL, operation: Self.listBoards))
        #expect(t.sent[1].request.value(forHTTPHeaderField: "If-None-Match") == nil, "B's ETag was not stored")
        #expect(plain.body == Self.aBody)
    }

    // MARK: - The given headers hold on every attempt

    @Test func aHeaderTheRequestCarriesHoldsOverReauthenticationOnARetry() async throws {
        // Only in the executor request's headers, not among the request
        // options' (a wrapper set it): the re-authentication before the retry
        // must not put the strategy's value back.
        let t = Recorder { n, _ in n == 1 ? RequestOptionsTests.ok(Data(), status: 503) : RequestOptionsTests.ok() }
        let runs = RequestOptionsTests.Counter()
        let inner = DefaultExecutor(auth: RequestOptionsTests.APIKeyAuth(runs: runs), userAgent: "test-suite", transport: t)
        _ = try await inner.execute(Self.request(
            "https://app.fizzy.do/999/boards/1", headers: ["X-API-Key": "wrapper-key"],
            retryPolicy: RequestOptionsTests.fastRetry))
        #expect(t.sent.count == 2)
        #expect(t.sent.map { $0.request.value(forHTTPHeaderField: "X-API-Key") } == ["wrapper-key", "wrapper-key"])
    }

    // MARK: - One end per start, nothing after cancellation

    final class Lifecycle: FizzyHooks, @unchecked Sendable {
        private let lock = NSLock()
        private var _events: [String] = []
        var events: [String] { lock.withLock { _events } }
        func onRequestStart(_ info: RequestInfo) { lock.withLock { _events.append("start \(info.attempt)") } }
        func onRequestEnd(_ info: RequestInfo, result: RequestResult) { lock.withLock { _events.append("end \(info.attempt)") } }
        func onRetry(_ info: RequestInfo, attempt: Int, error: any Error, delaySeconds: TimeInterval) {
            lock.withLock { _events.append("retry \(attempt)") }
        }
    }

    @Test func cancellationDuringRetryBackoffEndsTheAttemptOnceAndStartsNoOther() async throws {
        let hooks = Lifecycle()
        let t = Recorder { _, _ in RequestOptionsTests.ok(Data(), status: 503) }
        let inner = DefaultExecutor(accessToken: "secret", userAgent: "test-suite", hooks: hooks, transport: t)
        let request = Self.request(
            "https://app.fizzy.do/999/boards/1",
            retryPolicy: RetryConfig(maxAttempts: 3, baseDelayMs: 60_000, backoff: .constant, retryOn: [503]))
        let task = Task { try await inner.execute(request) }
        let deadline = Date().addingTimeInterval(10)
        while !hooks.events.contains("retry 1"), Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
        #expect(hooks.events.contains("retry 1"), "the first attempt reached its backoff")
        task.cancel()
        let result = await task.result
        #expect(throws: CancellationError.self) { try result.get() }
        // Give a stray second attempt the chance to show itself.
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(hooks.events == ["start 1", "end 1", "retry 1"])
        #expect(t.sent.count == 1)
    }

    /// Swallows cancellation on its second run (a token refresh that ignores
    /// it) until the test opens the gate.
    final class StubbornReauth: AuthStrategy, @unchecked Sendable {
        private let lock = NSLock()
        private var runs = 0, open = false
        var entered: Bool { lock.withLock { runs >= 2 } }
        func release() { lock.withLock { open = true } }
        func authenticate(_ request: inout URLRequest) async throws {
            let run = lock.withLock { runs += 1; return runs }
            request.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
            guard run >= 2 else { return }
            while !lock.withLock({ open }) {
                try? await Task.sleep(nanoseconds: 1_000_000)
                await Task.yield()
            }
        }
    }

    @Test func cancellationDuringReauthenticationBeforeARetryStartsNoOtherAttempt() async throws {
        let hooks = Lifecycle()
        let auth = StubbornReauth()
        let t = Recorder { n, _ in n == 1 ? RequestOptionsTests.ok(Data(), status: 503) : RequestOptionsTests.ok() }
        let inner = DefaultExecutor(auth: auth, userAgent: "test-suite", hooks: hooks, transport: t)
        let request = Self.request(
            "https://app.fizzy.do/999/boards/1",
            retryPolicy: RetryConfig(maxAttempts: 3, baseDelayMs: 1, backoff: .constant, retryOn: [503]))
        let task = Task { try await inner.execute(request) }
        let deadline = Date().addingTimeInterval(10)
        while !auth.entered, Date() < deadline { try await Task.sleep(nanoseconds: 2_000_000) }
        #expect(auth.entered, "the retry's re-authentication began")
        task.cancel()
        auth.release()
        let result = await task.result
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(hooks.events == ["start 1", "end 1", "retry 1"])
        #expect(t.sent.count == 1)
    }

    // MARK: - A wrapper's retry policy never resends a non-idempotent request

    /// Sets one retry policy on every request it forwards, as an app might
    /// to apply a house policy across calls.
    struct HousePolicy: RequestExecutor {
        let inner: DefaultExecutor
        func execute(_ request: ExecutorRequest) async throws -> ExecutorResponse {
            var request = request
            request.retryPolicy = RetryConfig(maxAttempts: 3, baseDelayMs: 1, backoff: .constant, retryOn: [503])
            return try await inner.execute(request)
        }
    }

    @Test func aWrappersRetryPolicyNeverResendsANonIdempotentCreate() async throws {
        let t = Recorder { _, _ in RequestOptionsTests.ok(Data(), status: 503) }
        let inner = DefaultExecutor(accessToken: "secret", userAgent: "test-suite", transport: t)
        let client = try FizzyClient(executor: HousePolicy(inner: inner), userAgent: "test-suite")
        await #expect(throws: FizzyError.self) {
            _ = try await client.boards.create(accountId: "999", req: CreateBoardRequest(name: "New"))
        }
        #expect(t.sent.count == 1, "a create is sent once, whatever policy the wrapper set")
        #expect(t.sent.first?.request.httpMethod == "POST")
    }

    @Test func aWrappersRetryPolicyStillRetriesAnIdempotentRead() async throws {
        let t = Recorder { _, _ in RequestOptionsTests.ok(Data(), status: 503) }
        let inner = DefaultExecutor(accessToken: "secret", userAgent: "test-suite", transport: t)
        let client = try FizzyClient(executor: HousePolicy(inner: inner), userAgent: "test-suite")
        await #expect(throws: FizzyError.self) {
            _ = try await client.boards.get(accountId: "999", boardId: "1")
        }
        #expect(t.sent.count == 3, "a read follows the wrapper's three-attempt policy")
    }

    // MARK: - A URL carrying userinfo is refused before auth and the wire

    @Test(arguments: [
        "https://synthetic-user:synthetic-pass@fizzy.do/999/boards/1?marker=q-marker",
        "https://:synthetic-pass@fizzy.do/999/boards/1?marker=q-marker",
        "https://synthetic-user@fizzy.do/999/boards/1?marker=q-marker",
        "http://synthetic-user:synthetic-pass@127.0.0.1:4321/999/boards/1?marker=q-marker",
    ])
    func theDefaultExecutorRefusesAURLCarryingUserinfo(url: String) async {
        let tokens = CountingTokens()
        let hooks = Lifecycle()
        let t = Recorder { _, _ in RequestOptionsTests.ok() }
        let inner = DefaultExecutor(tokenProvider: tokens, userAgent: "test-suite", hooks: hooks, transport: t)
        do {
            _ = try await inner.execute(Self.request(url))
            Issue.record("expected usage for \(url)")
        } catch {
            guard case FizzyError.usage = error else {
                Issue.record("expected usage for \(url), got \(error)")
                return
            }
            let rendered = String(describing: error) + String(reflecting: error) + error.localizedDescription
            for marker in ["synthetic-user", "synthetic-pass", "q-marker"] {
                #expect(!rendered.contains(marker), "the refusal never names \(marker)")
            }
        }
        #expect(tokens.calls == 0, "no credential fetched for \(url)")
        #expect(t.sent.isEmpty, "nothing sent for \(url)")
        #expect(hooks.events.isEmpty, "no attempt started for \(url)")
    }

    // MARK: - The ETag cache answers and stores only for the URL requested

    /// Answers from a handler given the call number, with the response URL
    /// the handler names: a custom transport that followed a redirect.
    final class Following: Transport, @unchecked Sendable {
        private let lock = NSLock()
        private var _sent: [URLRequest] = []
        let handler: @Sendable (Int) -> (status: Int, url: String, headers: [String: String], body: Data)
        init(_ handler: @escaping @Sendable (Int) -> (status: Int, url: String, headers: [String: String], body: Data)) {
            self.handler = handler
        }
        var sent: [URLRequest] { lock.withLock { _sent } }
        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            let n = lock.withLock { _sent.append(request); return _sent.count }
            let answer = handler(n)
            return (answer.body, HTTPURLResponse(
                url: URL(string: answer.url)!, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: answer.headers)!)
        }
    }

    @Test func a304FromARedirectsTargetIsNotAnsweredFromTheFirstURLsEntry() async throws {
        let t = Following { n in
            n == 1 ? (200, Self.listURL, Self.aHeaders, Self.aBody)
                   : (304, "https://app.fizzy.do/999/moved.json", ["ETag": "\"a\""], Data())
        }
        let inner = DefaultExecutor(
            accessToken: "secret", userAgent: "test-suite", config: FizzyConfig(enableCache: true), transport: t)
        _ = try await inner.execute(Self.request(Self.listURL, operation: Self.listBoards))
        let second = try await inner.execute(Self.request(Self.listURL, operation: Self.listBoards))
        #expect(second.status == 304, "the target's 304 is not the first URL's cached 200")
        #expect(second.body != Self.aBody)
        #expect(second.headers["Link"] == nil && second.headers["X-Total-Count"] == nil)
    }

    @Test func aRedirectsTargetsAnswerIsNotStoredForTheFirstURL() async throws {
        let t = Following { n in
            n == 1 ? (200, "https://app.fizzy.do/999/moved.json", ["ETag": "\"b\""], Data(#"[{"id": "B"}]"#.utf8))
                   : (200, Self.listURL, Self.aHeaders, Self.aBody)
        }
        let inner = DefaultExecutor(
            accessToken: "secret", userAgent: "test-suite", config: FizzyConfig(enableCache: true), transport: t)
        _ = try await inner.execute(Self.request(Self.listURL, operation: Self.listBoards))
        _ = try await inner.execute(Self.request(Self.listURL, operation: Self.listBoards))
        #expect(t.sent[1].value(forHTTPHeaderField: "If-None-Match") == nil, "the target's ETag was not stored for the first URL")
    }
}
