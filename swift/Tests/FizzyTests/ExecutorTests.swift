import Foundation
import Testing
@testable import Fizzy
import FizzyExecutorConformance
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The request executor seam (README, Request executor; ported from
/// basecamp-sdk's ExecutorTests, ExecutorErrorPassThroughTests and
/// DefaultExecutorHardeningTests).
@Suite("Request executor")
struct ExecutorTests {
    typealias Recorder = RequestOptionsTests.Recorder
    static let base = "https://fizzy.do"
    static let boardJSON = RequestOptionsTests.board
    static let boardList = RequestOptionsTests.boardList

    /// An app executor that records each request and answers from a handler.
    final class AppExecutor: RequestExecutor, @unchecked Sendable {
        private let lock = NSLock()
        private var _requests: [ExecutorRequest] = []
        private let handler: @Sendable (Int, ExecutorRequest) throws -> ExecutorResponse

        init(_ handler: @escaping @Sendable (Int, ExecutorRequest) throws -> ExecutorResponse) {
            self.handler = handler
        }

        var requests: [ExecutorRequest] { lock.withLock { _requests } }

        func execute(_ request: ExecutorRequest) async throws -> ExecutorResponse {
            let n = lock.withLock { _requests.append(request); return _requests.count }
            return try handler(n, request)
        }
    }

    final class HookLog: FizzyHooks, @unchecked Sendable {
        private let lock = NSLock()
        private var _starts: [RequestInfo] = []
        private var _ends = 0
        private var _retries = 0
        var starts: [RequestInfo] { lock.withLock { _starts } }
        var ends: Int { lock.withLock { _ends } }
        var retries: Int { lock.withLock { _retries } }
        func onRequestStart(_ info: RequestInfo) { lock.withLock { _starts.append(info) } }
        func onRequestEnd(_ info: RequestInfo, result: RequestResult) { lock.withLock { _ends += 1 } }
        func onRetry(_ info: RequestInfo, attempt: Int, error: any Error, delaySeconds: TimeInterval) {
            lock.withLock { _retries += 1 }
        }
    }

    final class AppError: Error, @unchecked Sendable {}

    static func ok(_ body: Data = boardJSON, status: Int = 200, headers: [String: String] = [:]) -> ExecutorResponse {
        ExecutorResponse(status: status, headers: ["Content-Type": "application/json"].merging(headers) { $1 }, body: body)
    }

    static func client(_ executor: any RequestExecutor, hooks: (any FizzyHooks)? = nil, enableRetry: Bool = true) throws -> FizzyClient {
        try FizzyClient(executor: executor, userAgent: "test-suite", config: FizzyConfig(enableRetry: enableRetry), hooks: hooks)
    }

    static func expectUsage(_ body: () async throws -> Void) async {
        await RequestOptionsTests.expectUsage("executor", body)
    }

    // MARK: - The shipped suite against the default executor

    @Test(arguments: [false, true])
    func theDefaultExecutorPassesTheConformanceSuite(enableCache: Bool) async {
        let executor = DefaultExecutor(
            accessToken: "token", userAgent: "fizzy-executor-conformance/1",
            config: FizzyConfig(enableCache: enableCache))
        let report = await ExecutorConformance.run(executor)
        #expect(report.cases.map(\.name) == ExecutorConformance.caseNames)
        #expect(report.passed, "\(report)")
    }

    /// The suite is not vacuous: an executor that retries a non-idempotent
    /// request, or wraps its errors, fails it.
    @Test func aRetryingExecutorFailsTheSuite() async {
        struct Resending: RequestExecutor {
            let inner = DefaultExecutor(accessToken: "token", userAgent: "fizzy-executor-conformance/1")
            func execute(_ request: ExecutorRequest) async throws -> ExecutorResponse {
                _ = try? await inner.execute(request)
                return try await inner.execute(request)
            }
        }
        let report = await ExecutorConformance.run(Resending())
        #expect(report["non-idempotent-once"]?.passed == false)
        #expect(report["sends-as-given"]?.passed == false)
    }

    /// An executor that sends the successful POST twice and returns one valid
    /// response fails sends-as-given on the wire count, and only that case.
    @Test func anExecutorThatSendsASuccessfulPostTwiceFailsSendsAsGiven() async throws {
        struct DoubleSender: RequestExecutor {
            let inner = DefaultExecutor(accessToken: "token", userAgent: "fizzy-executor-conformance/1")
            func execute(_ request: ExecutorRequest) async throws -> ExecutorResponse {
                if request.method == "POST", request.url.path == "/echo/path" {
                    _ = try await inner.execute(request)
                }
                return try await inner.execute(request)
            }
        }
        let report = await ExecutorConformance.run(DoubleSender())
        let sends = try #require(report["sends-as-given"])
        #expect(!sends.passed)
        #expect(sends.failures == ["wire count: the server saw the POST 2 times, not once"])
        #expect(report.cases.filter { !$0.passed }.map(\.name) == ["sends-as-given"], "\(report)")
    }

    // MARK: - Construction

    @Test func aClientOnAnExecutorRefusesTheETagCache() {
        #expect(throws: FizzyError.self) {
            _ = try FizzyClient(executor: AppExecutor { _, _ in Self.ok() }, userAgent: "t", config: FizzyConfig(enableCache: true))
        }
    }

    @Test func aClientOnAnExecutorRefusesAnInsecureBaseURL() {
        #expect(throws: FizzyError.self) {
            _ = try FizzyClient(
                executor: AppExecutor { _, _ in Self.ok() }, userAgent: "t", config: FizzyConfig(baseURL: "http://fizzy.example"))
        }
    }

    // MARK: - What the executor is handed

    @Test func theExecutorGetsTheRequestAsBuiltWithoutAuthorization() async throws {
        enum Key: RequestOptionKey { typealias Value = String }
        let app = AppExecutor { _, _ in Self.ok() }
        let options = RequestOptions(headers: ["X-Request-Tag": "tag"]).with(Key.self, "v")
        _ = try await Self.client(app).boards.get(accountId: "999", boardId: "1", requestOptions: options)
        let request = try #require(app.requests.first)
        #expect(app.requests.count == 1)
        #expect(request.method == "GET")
        #expect(request.url.absoluteString == "https://fizzy.do/999/boards/1")
        #expect(request.operation.operation == "GetBoard")
        #expect(request.header("user-agent") == "test-suite")
        #expect(request.header("Accept") == "application/json")
        #expect(request.header("X-Request-Tag") == "tag")
        #expect(request.header("Authorization") == nil)
        #expect(request.header("Cookie") == nil)
        #expect(request.header("Content-Type") == nil)
        #expect(request.body == nil)
        #expect(request.requestOptions[Key.self] == "v")
        #expect(request.idempotent)
        #expect(request.retryPolicy.maxAttempts == 3)
    }

    @Test func aMutationCarriesItsBodyAndContentType() async throws {
        let app = AppExecutor { _, _ in Self.ok(status: 201) }
        _ = try await Self.client(app).boards.create(accountId: "999", req: CreateBoardRequest(name: "New"))
        let request = try #require(app.requests.first)
        #expect(request.method == "POST")
        #expect(request.header("Content-Type") == "application/json")
        #expect(request.body?.contentType == "application/json")
        let sent = try #require(try request.body?.readAll())
        #expect(String(decoding: sent, as: UTF8.self).contains("\"New\""))
        #expect(!request.idempotent)
        #expect(request.retryPolicy.maxAttempts == 1)
    }

    @Test func theRetryPolicyFollowsIdempotencyAndTheClientsRetrySwitch() throws {
        let client = try Self.client(AppExecutor { _, _ in Self.ok() })
        let http = client.httpClient
        let put = try http.makeRequest(
            OperationInfo(service: "Boards", operation: "UpdateBoard", resourceType: "board", isMutation: true),
            method: "PUT", url: "https://fizzy.do/1/boards/1", idempotent: false, requestOptions: .init(),
            kind: .operation(retryConfig: Metadata.retryConfig(for: "UpdateBoard")))
        #expect(put.idempotent && put.retryPolicy.maxAttempts == 3)
        // POST, but the behavior model marks CloseCard idempotent.
        let close = try http.makeRequest(
            OperationInfo(service: "Cards", operation: "CloseCard", resourceType: "card", isMutation: true),
            method: "POST", url: "https://fizzy.do/1/cards/1/closure", idempotent: Metadata.isIdempotent(for: "CloseCard"),
            requestOptions: .init(), kind: .operation(retryConfig: Metadata.retryConfig(for: "CloseCard")))
        #expect(close.idempotent && close.retryPolicy.maxAttempts == 3)
        // A POST with no policy of its own gets the default, capped at one.
        let post = try http.makeRequest(
            OperationInfo(service: "X", operation: "Unknown", resourceType: "x", isMutation: true),
            method: "POST", url: "https://fizzy.do/1/x", idempotent: false, requestOptions: .init(),
            kind: .operation(retryConfig: nil))
        #expect(!post.idempotent && post.retryPolicy.maxAttempts == 1)
        let page = try http.makeRequest(
            OperationInfo(service: "Boards", operation: "ListBoards", resourceType: "board", isMutation: false),
            method: "GET", url: "https://fizzy.do/1/boards.json?page=2", idempotent: true, requestOptions: .init(), kind: .page)
        #expect(page.retryPolicy.maxAttempts == 1)

        let off = try Self.client(AppExecutor { _, _ in Self.ok() }, enableRetry: false).httpClient.makeRequest(
            OperationInfo(service: "Boards", operation: "GetBoard", resourceType: "board", isMutation: false),
            method: "GET", url: "https://fizzy.do/1/boards/1", idempotent: false, requestOptions: .init(),
            kind: .operation(retryConfig: Metadata.retryConfig(for: "GetBoard")))
        #expect(off.retryPolicy.maxAttempts == 1)
    }

    @Test func aPublicRequestWithNoPolicyTakesTheOperationsOwn() {
        let get = ExecutorRequest(
            operation: OperationInfo(service: "Boards", operation: "GetBoard", resourceType: "board", isMutation: false),
            method: "GET", url: URL(string: "https://fizzy.do/1/boards/1")!, idempotent: true)
        #expect(get.retryPolicy.retryOn == [429, 500, 503])
        let create = ExecutorRequest(
            operation: OperationInfo(service: "Boards", operation: "CreateBoard", resourceType: "board", isMutation: true),
            method: "POST", url: URL(string: "https://fizzy.do/1/boards.json")!, idempotent: false,
            retryPolicy: RetryConfig(maxAttempts: 5, baseDelayMs: 1, backoff: .constant, retryOn: [503]))
        #expect(create.retryPolicy.maxAttempts == 1, "not idempotent: one attempt, whatever the policy given")
    }

    // MARK: - One execute, no SDK retry, hooks once

    @Test func a503IsOneExecuteAndOneHookPair() async throws {
        let app = AppExecutor { _, _ in Self.ok(Data(#"{"error":"busy"}"#.utf8), status: 503, headers: ["Retry-After": "1"]) }
        let hooks = HookLog()
        do {
            _ = try await Self.client(app, hooks: hooks).boards.get(accountId: "999", boardId: "1")
            Issue.record("expected api_error")
        } catch let FizzyError.api(_, status, _, _) {
            #expect(status == 503)
        }
        #expect(app.requests.count == 1)
        #expect(hooks.starts.map(\.attempt) == [1])
        #expect(hooks.ends == 1)
        #expect(hooks.retries == 0)
    }

    @Test func eachPageOfAWalkIsOneExecuteCarryingTheOptions() async throws {
        let app = AppExecutor { n, request in
            n == 1
                ? Self.ok(Self.boardList, headers: ["Link": "<https://fizzy.do/999/boards.json?page=2>; rel=\"next\""])
                : Self.ok(Self.boardList)
        }
        let boards = try await Self.client(app).boards.list(
            accountId: "999", requestOptions: RequestOptions(headers: ["X-Request-Tag": "tag"]))
        #expect(boards.count == 2)
        #expect(app.requests.count == 2)
        #expect(app.requests[1].url.query == "page=2")
        #expect(app.requests[1].retryPolicy.maxAttempts == 1)
        #expect(app.requests.allSatisfy { $0.header("X-Request-Tag") == "tag" && $0.operation.operation == "ListBoards" })
    }

    /// The whole operation record an app executor sees, every field.
    static func record(_ request: ExecutorRequest) -> String { String(describing: request.operation) }

    @Test func continuationAndWalkPagesNameTheFirstPagesOperation() async throws {
        let next: @Sendable (Int) -> [String: String] = { page in ["Link": "<https://fizzy.do/999/boards.json?page=\(page)>; rel=\"next\""] }
        let app = AppExecutor { n, _ in
            switch n {
            case 1: Self.ok(Self.boardList, headers: next(2))
            case 3: Self.ok(Self.boardList, headers: next(2))
            case 4: Self.ok(Self.boardList, headers: next(3))
            default: Self.ok(Self.boardList)
            }
        }
        let boards = try Self.client(app).boards
        let first = try await boards.listPage(accountId: "999")
        _ = try await boards.listPage(accountId: "999", continuation: first.next)
        let walked = try await boards.list(accountId: "999")
        #expect(walked.count == 3)
        #expect(app.requests.map { $0.url.query } == [nil, "page=2", nil, "page=2", "page=3"])
        let page1 = Self.record(app.requests[0])
        #expect(app.requests[0].operation.service == "Boards")
        #expect(app.requests[0].operation.operation == "ListBoards")
        #expect(app.requests.map(Self.record) == Array(repeating: page1, count: 5))
    }

    @Test func aWalksNextLinkOffTheOriginIsStillRefused() async throws {
        let app = AppExecutor { _, _ in
            Self.ok(Self.boardList, headers: ["Link": "<https://evil.example/999/boards.json?page=2>; rel=\"next\""])
        }
        await #expect(throws: FizzyError.self) {
            _ = try await Self.client(app).boards.list(accountId: "999")
        }
        #expect(app.requests.count == 1)
    }

    // MARK: - Refusals

    @Test func configureIsRefusedUnderAnAppExecutorBeforeAnyExecute() async {
        let app = AppExecutor { _, _ in Self.ok() }
        await Self.expectUsage {
            _ = try await Self.client(app).boards.get(
                accountId: "999", boardId: "1", requestOptions: RequestOptions { _ in })
        }
        #expect(app.requests.isEmpty)
    }

    @Test func ownedHeadersAreRefusedUnderAnAppExecutorToo() async {
        let app = AppExecutor { _, _ in Self.ok() }
        await Self.expectUsage {
            _ = try await Self.client(app).boards.get(
                accountId: "999", boardId: "1", requestOptions: RequestOptions(headers: ["Authorization": "Bearer x"]))
        }
        #expect(app.requests.isEmpty)
    }

    @Test(arguments: [100, 101, 199, 600, 0, -1])
    func aStatusOutside200To599IsRefused(_ status: Int) async {
        let app = AppExecutor { _, _ in ExecutorResponse(status: status) }
        await Self.expectUsage {
            _ = try await Self.client(app).boards.get(accountId: "999", boardId: "1")
        }
    }

    // MARK: - Outcomes

    @Test func cacheMissIsCacheMissWithNoStatus() async {
        let app = AppExecutor { _, _ in throw ExecutorError.cacheMiss }
        do {
            _ = try await Self.client(app).boards.get(accountId: "999", boardId: "1")
            Issue.record("expected cache_miss")
        } catch let FizzyError.cacheMiss(_, status) {
            #expect(status == nil)
        } catch {
            Issue.record("expected cache_miss, got \(error)")
        }
        #expect(app.requests.count == 1)
    }

    @Test func a504ToOnlyIfCachedFromAnExecutorIsCacheMiss() async {
        let app = AppExecutor { _, _ in Self.ok(Data(), status: 504) }
        do {
            _ = try await Self.client(app).boards.list(
                accountId: "999", requestOptions: RequestOptions(headers: ["Cache-Control": "only-if-cached"]))
            Issue.record("expected cache_miss")
        } catch let error as FizzyError {
            guard case .cacheMiss(_, let status) = error else {
                Issue.record("expected cache_miss, got \(error)")
                return
            }
            #expect(status == 504)
            #expect(!error.isRetryable)
        } catch {
            Issue.record("expected cache_miss, got \(error)")
        }
    }

    @Test func a504WithoutOnlyIfCachedIsAnAPIError() async {
        let app = AppExecutor { _, _ in Self.ok(Data(), status: 504) }
        do {
            _ = try await Self.client(app).boards.list(accountId: "999")
            Issue.record("expected api_error")
        } catch FizzyError.api(_, let status, _, _) {
            #expect(status == 504)
        } catch {
            Issue.record("expected api_error, got \(error)")
        }
    }

    @Test func timedOutIsARetryableNetworkError() async {
        let app = AppExecutor { _, _ in throw ExecutorError.timedOut }
        do {
            _ = try await Self.client(app).boards.get(accountId: "999", boardId: "1")
            Issue.record("expected network")
        } catch let error as FizzyError {
            guard case .network(_, let cause) = error else {
                Issue.record("expected network, got \(error)")
                return
            }
            #expect(error.isRetryable)
            #expect(cause as? ExecutorError == .timedOut)
        } catch {
            Issue.record("expected network, got \(error)")
        }
        #expect(app.requests.count == 1, "the SDK never resends under an app executor")
    }

    @Test(arguments: [URLError(.cancelled) as any Error, CancellationError() as any Error,
                      FizzyError.network(message: "n", cause: URLError(.cancelled)) as any Error])
    func cancellationPropagatesAsCancellationError(_ thrown: any Error) async {
        let app = AppExecutor { _, _ in throw thrown }
        await #expect(throws: CancellationError.self) {
            _ = try await Self.client(app).boards.get(accountId: "999", boardId: "1")
        }
    }

    @Test func theExecutorsOwnErrorReachesTheCallerAsTheSameInstance() async {
        let thrown = AppError()
        let app = AppExecutor { _, _ in throw thrown }
        do {
            _ = try await Self.client(app).boards.list(accountId: "999")
            Issue.record("expected the executor's error")
        } catch let error as AppError {
            #expect(error === thrown)
        } catch {
            Issue.record("expected the executor's own error, got \(error)")
        }
    }

    @Test func aTransportShapedErrorIsNotWrappedEither() async {
        let app = AppExecutor { _, _ in throw URLError(.notConnectedToInternet) }
        do {
            _ = try await Self.client(app).boards.get(accountId: "999", boardId: "1")
            Issue.record("expected the URLError")
        } catch let error as URLError {
            #expect(error.code == .notConnectedToInternet)
        } catch {
            Issue.record("expected the executor's URLError unwrapped, got \(error)")
        }
    }

    @Test func aFizzyErrorFromTheExecutorSurfacesAsItIs() async {
        let app = AppExecutor { _, _ in throw FizzyError.forbidden(message: "app said no", hint: nil, requestId: "r1") }
        do {
            _ = try await Self.client(app).boards.get(accountId: "999", boardId: "1")
            Issue.record("expected forbidden")
        } catch FizzyError.forbidden(let message, _, let requestId) {
            #expect(message == "app said no" && requestId == "r1")
        } catch {
            Issue.record("expected forbidden, got \(error)")
        }
    }

    // MARK: - DefaultExecutor

    @Test func aWrappedDefaultExecutorAuthenticatesAndRetriesAsTheDefaultStack() async throws {
        let t = Recorder { n, _ in n == 1 ? RequestOptionsTests.ok(Data(), status: 503) : RequestOptionsTests.ok() }
        let inner = DefaultExecutor(accessToken: "secret", userAgent: "test-suite", transport: t)
        let request = ExecutorRequest(
            operation: OperationInfo(service: "Boards", operation: "GetBoard", resourceType: "board", isMutation: false),
            method: "GET", url: URL(string: "https://fizzy.do/999/boards/1")!,
            headers: ["User-Agent": "test-suite", "Accept": "application/json", "X-Tag": "t"], idempotent: true,
            retryPolicy: RetryConfig(maxAttempts: 2, baseDelayMs: 1, backoff: .constant, retryOn: [503]))
        let response = try await inner.execute(request)
        #expect(response.status == 200)
        #expect(t.sent.count == 2)
        for sent in t.sent {
            #expect(sent.request.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
            #expect(sent.request.value(forHTTPHeaderField: "X-Tag") == "t")
        }
    }

    /// What a wrapping app executor does to the caller's X-API-Key before
    /// handing the request to the default executor, and the value every
    /// attempt must then carry.
    enum Wrapping: String, CaseIterable, Sendable {
        case passesThrough, rewrites, removes
        func edit(_ headers: inout [String: String]) {
            switch self {
            case .passesThrough: break
            case .rewrites: headers["X-API-Key"] = "wrapper-key"
            case .removes: headers["X-API-Key"] = nil
            }
        }
        var expected: String {
            switch self {
            case .passesThrough: "caller-key"
            case .rewrites: "wrapper-key"
            case .removes: "strategy-key"
            }
        }
    }

    @Test(arguments: Wrapping.allCases)
    func theCallersHeaderWinsOverTheAuthStrategysOnEveryAttemptUnderAWrappedDefaultExecutor(
        wrapping: Wrapping
    ) async throws {
        // The default stack re-authenticates before its retry, setting the
        // strategy's X-API-Key again; the caller's header, as the executor
        // request carries it when it reaches the default executor, must win
        // on that attempt as on the first. A wrapper's change to it holds on
        // every attempt, and a header it removed is not brought back.
        struct Wrapper: RequestExecutor {
            let inner: DefaultExecutor
            let wrapping: Wrapping
            func execute(_ request: ExecutorRequest) async throws -> ExecutorResponse {
                // As an app would: a new request, rebuilt through the
                // public initializer with the edited headers.
                var headers = request.headers
                wrapping.edit(&headers)
                return try await inner.execute(ExecutorRequest(
                    operation: request.operation, method: request.method, url: request.url,
                    headers: headers, body: request.body, idempotent: request.idempotent,
                    requestOptions: request.requestOptions, retryPolicy: request.retryPolicy))
            }
        }
        let t = Recorder { n, _ in n == 1 ? RequestOptionsTests.ok(Data(), status: 503) : RequestOptionsTests.ok() }
        let runs = RequestOptionsTests.Counter()
        let inner = DefaultExecutor(
            auth: RequestOptionsTests.APIKeyAuth(runs: runs), userAgent: "test-suite", transport: t)
        let _: Board = try await Self.client(Wrapper(inner: inner, wrapping: wrapping)).boards.request(
            OperationInfo(service: "Boards", operation: "GetBoard", resourceType: "board", isMutation: false),
            method: "GET", path: "/999/boards/1", retryConfig: RequestOptionsTests.fastRetry,
            requestOptions: RequestOptions(headers: ["X-API-Key": "caller-key"]))
        #expect(runs.next() == 3, "authenticated once per attempt")
        #expect(t.sent.count == 2)
        #expect(t.sent.map { $0.request.value(forHTTPHeaderField: "X-API-Key") } == [wrapping.expected, wrapping.expected])
    }

    @Test func theDefaultExecutorReturnsA504ToOnlyIfCachedAsTheResponse() async throws {
        let t = Recorder { _, _ in RequestOptionsTests.ok(Data(), status: 504) }
        let inner = DefaultExecutor(accessToken: "secret", userAgent: "test-suite", transport: t)
        let response = try await inner.execute(ExecutorRequest(
            operation: OperationInfo(service: "Boards", operation: "ListBoards", resourceType: "board", isMutation: false),
            method: "GET", url: URL(string: "https://fizzy.do/999/boards.json")!,
            headers: ["Cache-Control": "only-if-cached"], idempotent: true,
            retryPolicy: RetryConfig(maxAttempts: 3, baseDelayMs: 1, backoff: .constant, retryOn: [504])))
        #expect(response.status == 504)
        #expect(t.sent.count == 1)
    }

    @Test func theDefaultExecutorTurnsATimeoutIntoTimedOut() async {
        let t = Recorder { _, _ in throw URLError(.timedOut) }
        let inner = DefaultExecutor(accessToken: "secret", userAgent: "test-suite", transport: t)
        await #expect(throws: ExecutorError.timedOut) {
            _ = try await inner.execute(ExecutorRequest(
                operation: OperationInfo(service: "Boards", operation: "GetBoard", resourceType: "board", isMutation: false),
                method: "GET", url: URL(string: "https://fizzy.do/999/boards/1")!, idempotent: true,
                retryPolicy: RetryConfig(maxAttempts: 1, baseDelayMs: 1, backoff: .constant, retryOn: [])))
        }
    }

    @Test func anAppAuthStrategysErrorLeavesTheDefaultExecutorUnchanged() async {
        struct FailingAuth: AuthStrategy {
            let error: AppError
            func authenticate(_ request: inout URLRequest) async throws { throw error }
        }
        let thrown = AppError()
        let inner = DefaultExecutor(auth: FailingAuth(error: thrown), userAgent: "t", transport: Recorder { _, _ in RequestOptionsTests.ok() })
        do {
            _ = try await Self.client(inner).boards.get(accountId: "999", boardId: "1")
            Issue.record("expected the auth strategy's error")
        } catch let error as AppError {
            #expect(error === thrown)
        } catch {
            Issue.record("expected the auth strategy's own error, got \(error)")
        }
    }

    @Test func aClientOnAWrappedDefaultExecutorBehavesAsTheDefaultClient() async throws {
        let t = Recorder { _, _ in RequestOptionsTests.ok() }
        let client = try Self.client(DefaultExecutor(accessToken: "secret", userAgent: "test-suite", transport: t))
        let board = try await client.boards.get(accountId: "999", boardId: "1")
        #expect(board.name == "B")
        let sent = try #require(t.sent.first?.request)
        #expect(sent.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
        #expect(sent.value(forHTTPHeaderField: "User-Agent") == "test-suite")
    }

    @Test func aWrappedDefaultExecutorWithTheCacheRevalidatesThroughTheSeam() async throws {
        let t = Recorder { _, request in
            request.value(forHTTPHeaderField: "If-None-Match") == "\"e1\""
                ? RequestOptionsTests.ok(Data(), status: 304, headers: ["ETag": "\"e1\""])
                : RequestOptionsTests.ok(headers: ["ETag": "\"e1\""])
        }
        let inner = DefaultExecutor(
            accessToken: "secret", userAgent: "test-suite", config: FizzyConfig(enableCache: true), transport: t)
        let client = try Self.client(inner)
        let first = try await client.boards.get(accountId: "999", boardId: "1")
        let second = try await client.boards.get(accountId: "999", boardId: "1")
        #expect(t.sent.count == 2)
        #expect(t.sent[0].request.value(forHTTPHeaderField: "If-None-Match") == nil)
        #expect(t.sent[1].request.value(forHTTPHeaderField: "If-None-Match") == "\"e1\"")
        #expect(first.name == "B" && second.name == "B", "the 304 is answered from the stored body")
    }

    // MARK: - MagicLinkFlow on an executor

    @Test func magicLinkFlowGoesThroughTheExecutorWithItsCookie() async throws {
        let app = AppExecutor { n, _ in
            n == 1
                ? Self.ok(Data(#"{"pending_authentication_token": "p;1"}"#.utf8), status: 201)
                : Self.ok(Data(#"{"session_token": "s", "requires_signup_completion": false}"#.utf8))
        }
        let flow = MagicLinkFlow(userAgent: "test-suite", executor: app)
        try await flow.start(emailAddress: "a@example.com")
        let session = try await flow.redeem(code: "123456")
        #expect(session.sessionToken == "s")
        #expect(app.requests.count == 2)
        #expect(app.requests[0].header("Cookie") == nil)
        #expect(app.requests[1].header("Cookie") == "pending_authentication_token=p%3B1")
        #expect(app.requests.allSatisfy { $0.header("Authorization") == nil })
        #expect(app.requests.map(\.skipAuth) == [true, true], "the app executor is told to send no credential of its own")
        #expect(app.requests.map(\.operation.operation) == ["CreateSession", "RedeemMagicLink"])

        try await flow.completeSignup(fullName: "Jane Doe", sessionToken: "s;2")
        #expect(app.requests.count == 3)
        #expect(app.requests[2].operation.operation == "CompleteSignup")
        #expect(app.requests[2].header("Cookie") == "session_token=s%3B2")
        #expect(app.requests[2].skipAuth)
    }

    // MARK: - The default stack, unchanged

    @Test func aNonIdempotentPostWithNoPolicyIsSentOnceByTheDefaultStack() async {
        let t = Recorder { _, _ in RequestOptionsTests.ok(Data(), status: 503) }
        await #expect(throws: FizzyError.self) {
            let _: Board = try await RequestOptionsTests.client(t).boards.request(
                OperationInfo(service: "Boards", operation: "Unmodelled", resourceType: "board", isMutation: true),
                method: "POST", path: "/999/boards.json")
        }
        #expect(t.sent.count == 1)
    }
}
