import FizzyBoards
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The executor conformance suite: run it against your own `RequestExecutor`
/// to check it keeps the contract a `FizzyClient` relies on.
///
/// It needs no test framework and nothing from this repository: it starts a
/// loopback HTTP/1.1 server on 127.0.0.1, sends requests through the executor
/// (and through a client built on it, for the mapping cases), and returns a
/// report of each case.
///
/// ```swift
/// let report = await ExecutorConformance.run(MyExecutor())
/// #expect(report.passed, "\(report)")
/// ```
///
/// The executor must send requests to `http://127.0.0.1:<port>` as given (the
/// suite's URLs are on that origin) and may authenticate them however it
/// likes. Cases that answer 429 or 503 carry `Retry-After: 1`, so an executor
/// that retries those for idempotent requests takes a few seconds.
///
/// No case has a time limit but cancellation's own bound (basecamp-sdk SPEC §13
/// "Each case's time budget": Swift's suite bounds no case). An executor may
/// resend an idempotent read's 5xx under its own policy (SPEC §13 "Request
/// Executor" rule 2), and that backoff only makes a case slower: the server
/// answers every attempt at those reads with the case's status and counts none
/// of them, so retries never change a verdict.
public enum ExecutorConformance {
    /// The cases, in the order they run.
    public static let caseNames = [
        "sends-as-given",
        "statuses-pass-through",
        "non-idempotent-once",
        "write-redirect-not-followed",
        "cache-miss",
        "revalidation",
        "error-keeps-stored",
        "redirected-read-whole",
        "streaming-body",
        "cancellation",
        "read-your-writes",
        "errors-pass-through",
    ]

    /// Runs every case against `executor` and reports each.
    public static func run(_ executor: any RequestExecutor) async -> ExecutorConformanceReport {
        let changed = ChangedProbe()
        let stored = StoredBoard()
        let server: LoopbackServer
        do {
            server = try LoopbackServer { request in changed.reply(request) ?? stored.reply(request) ?? route(request) }
        } catch {
            return ExecutorConformanceReport(cases: [
                .init(name: "setup", failures: ["could not start the loopback server: \(error)"])
            ])
        }
        defer { server.stop() }
        let suite = Suite(server: server, executor: executor, changed: changed, stored: stored)
        var cases: [ExecutorConformanceReport.Case] = []
        cases.append(.init(name: "sends-as-given", failures: await suite.sendsAsGiven()))
        cases.append(.init(name: "statuses-pass-through", failures: await suite.statusesPassThrough()))
        cases.append(.init(name: "non-idempotent-once", failures: await suite.nonIdempotentOnce()))
        cases.append(.init(name: "write-redirect-not-followed", failures: await suite.writeRedirectNotFollowed()))
        cases.append(.init(name: "cache-miss", failures: await suite.cacheMiss()))
        cases.append(.init(name: "revalidation", failures: await suite.revalidation() + suite.revalidationFlag()
            + suite.revalidationFlagUnderPolicy() + suite.revalidationFlagWhenChanged()))
        cases.append(.init(name: "error-keeps-stored", failures: await suite.errorKeepsStored()))
        cases.append(.init(name: "redirected-read-whole", failures: await suite.redirectedReadWhole()))
        cases.append(.init(name: "streaming-body", failures: await suite.streamingBody()))
        cases.append(.init(name: "cancellation", failures: await suite.cancellation()))
        cases.append(.init(name: "read-your-writes", failures: await suite.readYourWrites()))
        cases.append(.init(name: "errors-pass-through", failures: await suite.errorsPassThrough()))
        return ExecutorConformanceReport(cases: cases)
    }

    // MARK: - Server behaviour

    static let passThroughStatuses = [304, 401, 403, 404, 422, 429, 500, 503]
    static let streamLength = 1 << 20
    /// Far past `cancellationBound`, so an executor that ignores
    /// cancellation is still waiting when the bound expires; `stop()` ends
    /// the hold early.
    static let holdSeconds = 30.0

    /// How long a cancelled call may take to end.
    static let cancellationBound: Double = 2

    /// The stream body's bytes: position-dependent, so a reordered or
    /// dropped chunk does not compare equal.
    static func streamByte(_ index: Int) -> UInt8 {
        UInt8(truncatingIfNeeded: index &* 31 &+ (index >> 8) &+ (index >> 16))
    }

    static let streamPayload: Data = Data((0..<streamLength).map(streamByte))

    @Sendable static func route(_ request: LoopbackServer.Request) -> LoopbackServer.Reply {
        // RFC 9111 §5.2.1.7: nothing is stored here, so only-if-cached is a 504.
        if let cacheControl = request.combined("Cache-Control"),
           cacheControl.lowercased().contains("only-if-cached") {
            return .respond(status: 504, headers: [], body: Data())
        }
        let segments = request.path.split(separator: "/").map(String.init)
        // write-redirect-not-followed: every write here is answered with a
        // same-origin redirect to /write-redirect/landed, which answers
        // anything (so a followed hop succeeds, and is counted there).
        if request.path == "/write-redirect/put" || writeRedirectBoardPaths.contains(request.path) {
            return .respond(status: 302, headers: [("Location", writeRedirectLanded), ("X-Request-Id", "req-302")], body: Data())
        }
        if request.path == "/write-redirect/post" {
            return .respond(status: 307, headers: [("Location", writeRedirectLanded), ("X-Request-Id", "req-307")], body: Data())
        }
        if request.path == writeRedirectLanded {
            return .respond(status: 200, headers: [("Content-Type", "application/json")], body: Data(revalidationBody.utf8))
        }
        // redirected-read-whole: a board read answered with a long-lived 302
        // and no body, to a same-origin URL with a signed-style query, served
        // only with that query.
        if redirectedReadPaths.contains(request.path) {
            return .respond(
                status: 302,
                headers: [("Location", redirectedTarget), ("Cache-Control", "max-age=3600")],
                body: Data())
        }
        if request.target == redirectedTarget {
            return .respond(
                status: 200,
                headers: [("Content-Type", "application/json"), ("Cache-Control", "max-age=3600"), ("ETag", #""vtarget""#)],
                body: Data(redirectedTargetBody.utf8))
        }
        if segments.first == "echo" {
            return .respond(
                status: 201,
                headers: [("X-Echo-Header", "echoed"), ("Content-Type", "application/octet-stream")],
                body: Data([0, 1, 2, 0x7F, 0x80, 0xFE, 0xFF]))
        }
        if segments.first == "status", segments.count == 2, let status = Int(segments[1]) {
            return statusReply(status)
        }
        if segments.first == "once" {
            return .respond(status: 503, headers: [("Retry-After", "1")], body: Data(#"{"error":"unavailable"}"#.utf8))
        }
        if segments.first == "upload" {
            let ok = request.body == streamPayload
            return .respond(
                status: 200, headers: [("Content-Type", "text/plain")],
                body: Data("\(ok ? "whole" : "corrupt") \(request.body.count)".utf8))
        }
        if segments.first == "hold" || segments.first == "7777" {
            return .hold(seconds: holdSeconds)
        }
        // read-your-writes: the update earns a token; the read is answered
        // stale, and must not be stored.
        if segments.count == 3, segments[1] == "boards",
           ["\(freshAfterBoardId)", "\(freshAfterBoardId).json"].contains(segments[2]) {
            if request.method == "PATCH" || request.method == "PUT" {
                return .respond(
                    status: 200,
                    headers: [("Content-Type", "application/json"), ("Fresh-After", freshAfterToken)],
                    body: Data(freshAfterBody.utf8))
            }
            return .respond(
                status: 200,
                headers: [
                    ("Content-Type", "application/json"), ("ETag", freshAfterETag),
                    ("Freshness", "stale"), ("Cache-Control", "private, no-store"),
                ],
                body: Data(freshAfterBody.utf8))
        }
        // The revalidation read: 200 with an ETag, or 304 to a request
        // carrying that ETag as If-None-Match.
        if segments.count == 3, segments[1] == "boards",
           ["\(revalidationBoardId)", "\(revalidationBoardId).json"].contains(segments[2]) {
            if request.header("If-None-Match") == revalidationETag {
                return .respond(status: 304, headers: [("ETag", revalidationETag)], body: Data())
            }
            return .respond(
                status: 200, headers: [("Content-Type", "application/json"), ("ETag", revalidationETag)],
                body: Data(revalidationBody.utf8))
        }
        if let reply = probeReply(request, segments: segments) { return reply }
        if let reply = policyProbeReply(request, segments: segments) { return reply }
        // A client call: /{account}/boards.json, the account naming the status.
        if segments.count == 2, segments[1] == "boards.json", let account = Int(segments[0]) {
            if passThroughStatuses.contains(account) { return statusReply(account) }
            return .respond(status: 200, headers: [("Content-Type", "application/json")], body: Data("[]".utf8))
        }
        return .respond(status: 404, headers: [], body: Data())
    }

    /// The board read-your-writes updates then reads: no other case reads
    /// it, so nothing is stored for it before the case runs. Ported from
    /// basecamp-sdk's executor conformance (1bfa81f2c), a board for its
    /// project.
    static let freshAfterBoardId = 13
    static let freshAfterToken = "v1.conformance-ryw"
    static let freshAfterETag = #""v13""#
    static let freshAfterName = "Read your writes"
    static let freshAfterBody = """
        {"id": "13", "name": "Read your writes", "all_access": true, \
        "created_at": "2026-01-01T00:00:00Z", "url": "https://app.fizzy.do/999/boards/13"}
        """

    static let revalidationBoardId = 7
    static let revalidationETag = #""v1""#
    static let revalidationName = "Revalidated"
    static let revalidationBody = """
        {"id": "7", "name": "Revalidated", "all_access": true, \
        "created_at": "2025-01-01T00:00:00Z", "url": "https://fizzy.do/1/boards/7"}
        """

    static func statusReply(_ status: Int) -> LoopbackServer.Reply {
        var headers: [(String, String)] = [("X-Request-Id", "req-\(status)")]
        if status == 429 || status == 503 { headers.append(("Retry-After", "1")) }
        if status == 304 { return .respond(status: 304, headers: headers, body: Data()) }
        headers.append(("Content-Type", "application/json"))
        return .respond(status: status, headers: headers, body: Data(#"{"error":"status \#(status)"}"#.utf8))
    }
}

/// The outcome of `ExecutorConformance/run(_:)`.
public struct ExecutorConformanceReport: Sendable, CustomStringConvertible {
    /// One case's outcome.
    public struct Case: Sendable {
        /// The case's name (`ExecutorConformance/caseNames`).
        public let name: String
        /// Why it failed; empty when it passed.
        public let failures: [String]
        /// True when the case passed.
        public var passed: Bool { failures.isEmpty }

        public init(name: String, failures: [String]) {
            self.name = name
            self.failures = failures
        }
    }

    /// Every case, in the order it ran.
    public let cases: [Case]

    /// True when every case passed.
    public var passed: Bool { !cases.isEmpty && cases.allSatisfy(\.passed) }

    /// The named case, if it ran.
    public subscript(name: String) -> Case? { cases.first { $0.name == name } }

    public init(cases: [Case]) {
        self.cases = cases
    }

    public var description: String {
        cases.map { c in
            c.passed ? "PASS \(c.name)" : "FAIL \(c.name)\n" + c.failures.map { "  - \($0)" }.joined(separator: "\n")
        }.joined(separator: "\n")
    }
}

// MARK: - Cases

/// Counts `execute` calls on the way to the executor under test.
private final class CountingExecutor: RequestExecutor, @unchecked Sendable {
    let inner: any RequestExecutor
    private let lock = NSLock()
    private var calls = 0

    init(_ inner: any RequestExecutor) { self.inner = inner }

    var count: Int { lock.withLock { calls } }

    func execute(_ request: ExecutorRequest) async throws -> ExecutorResponse {
        lock.withLock { calls += 1 }
        return try await inner.execute(request)
    }
}

private final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var reports: [(Int64, Int64?)] = []
    func record(_ sent: Int64, _ total: Int64?) { lock.withLock { reports.append((sent, total)) } }
    var all: [(Int64, Int64?)] { lock.withLock { reports } }
}

private struct Suite {
    let server: LoopbackServer
    let executor: any RequestExecutor
    let changed: ChangedProbe
    let stored: StoredBoard

    static let userAgent = "fizzy-executor-conformance/1"
    static let onlyIfCached = ["Cache-Control": "only-if-cached"]

    func operation(_ name: String, mutation: Bool = false) -> OperationInfo {
        OperationInfo(service: "Conformance", operation: name, resourceType: "conformance", isMutation: mutation)
    }

    func client(_ executor: any RequestExecutor) throws -> FizzyClient {
        try FizzyClient(
            executor: executor, userAgent: Self.userAgent,
            config: FizzyConfig(baseURL: server.baseURL, enableRetry: true))
    }

    func header(_ response: ExecutorResponse, _ name: String) -> String? {
        response.headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    // sends-as-given

    func sendsAsGiven() async -> [String] {
        var failures: [String] = []
        let target = "/echo/path?alpha=1&beta=two%20words"
        let body = Data(#"{"name":"conformance","n":1}"#.utf8)
        let headers = [
            "User-Agent": Self.userAgent,
            "Accept": "application/json",
            "Content-Type": "application/json",
            "X-Conformance-Caller": "caller-value-1",
        ]
        let request = ExecutorRequest(
            operation: operation("SendsAsGiven", mutation: true), method: "POST", url: server.url(target),
            headers: headers, body: .data(body, contentType: "application/json"), idempotent: false)
        let response: ExecutorResponse
        do {
            response = try await executor.execute(request)
        } catch {
            return ["execute threw \(error)"]
        }
        // Sent once: an executor that resends a successful non-idempotent
        // POST (non-idempotent-once only catches a resend after a 503) must
        // fail here.
        let arrivals = server.requests.filter { $0.path == "/echo/path" }
        guard let seen = arrivals.first else {
            return ["the server never received the request"]
        }
        if arrivals.count != 1 {
            failures.append("wire count: the server saw the POST \(arrivals.count) times, not once")
        }
        if seen.method != "POST" { failures.append("method: sent POST, server saw \(seen.method)") }
        if seen.target != target { failures.append("URL: sent \(target), server saw \(seen.target)") }
        // User-Agent is the one header the executor may replace with the
        // app's own; every other one arrives as sent.
        for (name, value) in headers where name != "User-Agent" && seen.header(name) != value {
            failures.append("header \(name): sent \(value), server saw \(seen.header(name) ?? "nothing")")
        }
        // The request's headers are the complete set: the executor sets each
        // one, never appends to what its own stack adds. URLSession joins an
        // appended value into one comma-separated line, so a comma outside a
        // comment counts as a second value: User-Agent's grammar has none.
        for name in ["User-Agent", "Accept", "Content-Type"] {
            let lines = seen.headers.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }
            if lines.count != 1 {
                failures.append("header \(name) arrived \(lines.count) times, not once")
            } else if name == "User-Agent", Self.isJoinedList(lines[0].value) {
                failures.append("header User-Agent arrived as a joined list (\(lines[0].value)): appended, not set")
            }
        }
        if seen.body != body { failures.append("body: sent \(body.count) bytes, server saw \(seen.body.count) different bytes") }
        if response.status != 201 { failures.append("status: server answered 201, executor returned \(response.status)") }
        if header(response, "X-Echo-Header") != "echoed" {
            failures.append("response header X-Echo-Header missing or changed: \(header(response, "X-Echo-Header") ?? "nothing")")
        }
        if response.body != Data([0, 1, 2, 0x7F, 0x80, 0xFE, 0xFF]) {
            failures.append("response body changed: \(Array(response.body))")
        }
        return failures
    }

    // statuses-pass-through

    func statusesPassThrough() async -> [String] {
        var failures: [String] = []
        for status in ExecutorConformance.passThroughStatuses {
            let request = ExecutorRequest(
                operation: operation("Status\(status)"), method: "GET", url: server.url("/status/\(status)"),
                headers: ["User-Agent": Self.userAgent, "Accept": "application/json"], idempotent: true)
            do {
                let response = try await executor.execute(request)
                if response.status != status {
                    failures.append("\(status): executor returned \(response.status)")
                }
                if status == 429, header(response, "Retry-After") != "1" {
                    failures.append("429: Retry-After did not come back")
                }
            } catch {
                failures.append("\(status): executor threw \(error) instead of returning the response")
            }
        }
        let client: FizzyClient
        do { client = try self.client(executor) } catch { return failures + ["client construction threw \(error)"] }
        let expected: [Int: String] = [
            304: "api_error", 401: "auth_required", 403: "forbidden", 404: "not_found",
            422: "validation", 429: "rate_limit", 500: "api_error", 503: "api_error",
        ]
        for status in ExecutorConformance.passThroughStatuses {
            do {
                _ = try await client.boards.list(accountId: String(status))
                failures.append("client \(status): the call succeeded")
            } catch let error as FizzyError {
                let code = conformanceCode(error)
                if code != expected[status] { failures.append("client \(status): mapped to \(code), not \(expected[status]!)") }
                if error.httpStatusCode != status {
                    failures.append("client \(status): httpStatus \(error.httpStatusCode.map(String.init) ?? "nil")")
                }
                if status == 429 {
                    let retryAfter: Int? = if case .rateLimit(_, let seconds, _, _) = error { seconds } else { nil }
                    if retryAfter != 1 {
                        failures.append("client 429: retryAfter \(retryAfter.map(String.init) ?? "nil"), not 1")
                    }
                }
                if status != 304, error.requestId != "req-\(status)" {
                    failures.append("client \(status): requestId \(error.requestId ?? "nil")")
                }
            } catch {
                failures.append("client \(status): threw \(error), not a FizzyError")
            }
        }
        return failures
    }

    // revalidation

    /// Two reads of one board. The server answers 200 with an ETag, and 304
    /// to a request carrying it. An executor that sends no validators gets two
    /// 200s; one that sends them must resolve the 304 from its own cache. A
    /// raw 304 handed back is `api_error` (statuses-pass-through) and fails.
    func revalidation() async -> [String] {
        var failures: [String] = []
        let client: FizzyClient
        do { client = try self.client(executor) } catch { return ["client construction threw \(error)"] }
        for read in 1...2 {
            do {
                let board = try await client.boards.get(
                    accountId: "1", boardId: String(ExecutorConformance.revalidationBoardId))
                if board.name != ExecutorConformance.revalidationName {
                    failures.append("read \(read): body came back as \(board.name)")
                }
            } catch let error as FizzyError {
                failures.append("read \(read): \(conformanceCode(error)) (HTTP \(error.httpStatusCode.map(String.init) ?? "none")); an executor that sends If-None-Match must answer the 304 from its stored 200")
            } catch {
                failures.append("read \(read): threw \(error)")
            }
        }
        return failures
    }

    // non-idempotent-once

    func nonIdempotentOnce() async -> [String] {
        var failures: [String] = []
        let request = ExecutorRequest(
            operation: operation("CreateOnce", mutation: true), method: "POST", url: server.url("/once"),
            headers: ["User-Agent": Self.userAgent, "Accept": "application/json", "Content-Type": "application/json"],
            body: .data(Data("{}".utf8), contentType: "application/json"), idempotent: false)
        do {
            let response = try await executor.execute(request)
            if response.status != 503 { failures.append("executor returned \(response.status), not the 503") }
        } catch {
            failures.append("executor threw \(error) instead of returning the 503")
        }
        let hits = server.count(path: "/once")
        if hits != 1 { failures.append("a non-idempotent request answered 503 reached the server \(hits) times, not once") }

        let counting = CountingExecutor(executor)
        do {
            let client = try self.client(counting)
            do {
                _ = try await client.boards.list(accountId: "503")
                failures.append("a client's idempotent call answered 503 succeeded")
            } catch let error as FizzyError {
                if conformanceCode(error) != "api_error" || error.httpStatusCode != 503 {
                    failures.append("a client's idempotent call answered 503 surfaced as \(conformanceCode(error)) (HTTP \(error.httpStatusCode.map(String.init) ?? "nil")), not api_error 503")
                }
            } catch {
                failures.append("a client's idempotent call answered 503 threw \(error), not api_error 503")
            }
            if counting.count != 1 {
                failures.append("a client made \(counting.count) executes for one idempotent call answered 503, not 1")
            }
        } catch {
            failures.append("client construction threw \(error)")
        }
        return failures
    }

    // cache-miss

    /// A cache-only read of a URL nothing has fetched, direct and through a
    /// client. An executor may answer it from its own store and send nothing;
    /// whatever does reach the server must carry only-if-cached, or the miss
    /// it reports answers some other request (one that dropped the directive
    /// and went to the origin for real).
    func cacheMiss() async -> [String] {
        var failures: [String] = []
        let request = ExecutorRequest(
            operation: operation("CacheOnly"), method: "GET", url: server.url("/cache/never-fetched"),
            headers: ["User-Agent": Self.userAgent, "Accept": "application/json"].merging(Self.onlyIfCached) { $1 },
            idempotent: true)
        do {
            let response = try await executor.execute(request)
            if response.status != 504 { failures.append("a cache-only read of an unfetched URL returned \(response.status), not CacheMiss or 504") }
        } catch ExecutorError.cacheMiss {
            // The typed miss: the only error that means "nothing stored",
            // whoever wrote the executor.
        } catch {
            failures.append("cache-only read threw \(error), not CacheMiss")
        }
        // A miss may cost at most the one request an executor makes to its
        // own cache layer; a second means it went to the origin for it.
        let direct = server.count(path: "/cache/never-fetched")
        if direct > 1 { failures.append("the cache-only read reached the server \(direct) times (at most 1)") }
        failures += arrivedWithoutOnlyIfCached(path: "/cache/never-fetched")
        do {
            let client = try self.client(executor)
            defer {
                let hits = server.count(path: "/200/boards.json")
                if hits > 1 { failures.append("client: the cache-only read reached the server \(hits) times (at most 1)") }
                failures += arrivedWithoutOnlyIfCached(path: "/200/boards.json").map { "client: \($0)" }
            }
            _ = try await client.boards.list(accountId: "200", requestOptions: RequestOptions(headers: Self.onlyIfCached))
            failures.append("client: the cache-only read succeeded")
        } catch let error as FizzyError {
            if conformanceCode(error) != "cache_miss" { failures.append("client: surfaced \(conformanceCode(error)), not cache_miss") }
            if error.isRetryable { failures.append("client: cache_miss is retryable") }
        } catch {
            failures.append("client: threw \(error), not cache_miss")
        }
        return failures
    }

    // read-your-writes

    /// README "Read-your-writes tokens", through a client: the update's
    /// `Fresh-After` reaches the client through the executor, the read
    /// carries it once as sent, and the stale answer is returned but never
    /// stored, so a cache-only read after it misses.
    func readYourWrites() async -> [String] {
        let id = ExecutorConformance.freshAfterBoardId
        let token = ExecutorConformance.freshAfterToken
        let client: FizzyClient
        do { client = try self.client(executor) } catch { return ["client construction threw \(error)"] }
        let path = "/999/boards/\(id)"
        var failures: [String] = []
        do {
            _ = try await client.boards.update(
                accountId: "999", boardId: "\(id)", req: UpdateBoardRequest(name: ExecutorConformance.freshAfterName))
        } catch {
            return ["the update threw \(error)"]
        }
        let before = server.requests.count
        do {
            let board = try await client.boards.get(accountId: "999", boardId: "\(id)")
            if board.name != ExecutorConformance.freshAfterName {
                failures.append("the stale read returned \"\(board.name)\", not the body the server sent")
            }
        } catch {
            return failures + ["the read threw \(error)"]
        }
        let reads = server.requests.dropFirst(before).filter {
            $0.method == "GET" && ($0.path == path || $0.path == path + ".json")
        }
        if reads.count != 1 {
            failures.append("the read reached the server \(reads.count) times, not once")
        }
        if let read = reads.first {
            let sent = read.headers.filter { $0.name.caseInsensitiveCompare("Fresh-After") == .orderedSame }
            if sent.count != 1 || sent.first?.value != token {
                failures.append("the read carried Fresh-After \(sent.map { "\"\($0.value)\"" }), not \"\(token)\" exactly once: the executor dropped the update's header or did not send the read's as given")
            }
        }
        do {
            let cached = try await client.boards.get(
                accountId: "999", boardId: "\(id)",
                requestOptions: RequestOptions().with(CachePolicy.Key.self, .cacheOnly))
            failures.append("a cache-only read after the stale answer hit (\"\(cached.name)\"): the stale answer was stored")
        } catch let error as FizzyError where conformanceCode(error) == "cache_miss" {
        } catch let error as FizzyError {
            failures.append("the cache-only read surfaced \(conformanceCode(error)), not a miss")
        } catch {
            failures.append("the cache-only read threw \(error), not a miss")
        }
        return failures
    }

    /// One failure for each arrival at `path` whose Cache-Control lacks the
    /// only-if-cached directive (comma-separated, case-insensitive).
    func arrivedWithoutOnlyIfCached(path: String) -> [String] {
        server.requests.filter { $0.path == path }.compactMap { seen in
            let directives = (seen.combined("Cache-Control") ?? "").split(separator: ",")
            let carried = directives.contains {
                $0.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare("only-if-cached") == .orderedSame
            }
            return carried ? nil : "\(path) reached the server without only-if-cached"
        }
    }

    /// Whether a User-Agent value holds a comma outside a parenthesized
    /// comment, i.e. is two values joined.
    static func isJoinedList(_ value: String) -> Bool {
        var depth = 0
        for character in value {
            switch character {
            case "(": depth += 1
            case ")": depth = max(0, depth - 1)
            case "," where depth == 0: return true
            default: break
            }
        }
        return false
    }

    // streaming-body

    func streamingBody() async -> [String] {
        var failures: [String] = []
        let payload = ExecutorConformance.streamPayload
        let log = ProgressLog()
        let body = RequestBody.stream(
            contentType: "application/octet-stream", length: Int64(payload.count),
            onProgress: { sent, total in log.record(sent, total) },
            open: { InputStream(data: payload) })
        let request = ExecutorRequest(
            operation: operation("Upload", mutation: true), method: "POST", url: server.url("/upload"),
            headers: ["User-Agent": Self.userAgent, "Accept": "application/json", "Content-Type": "application/octet-stream"],
            body: body, idempotent: false)
        do {
            let response = try await executor.execute(request)
            let answer = String(decoding: response.body, as: UTF8.self)
            if response.status != 200 || answer != "whole \(payload.count)" {
                failures.append("the server got: \(response.status) \(answer) (expected whole \(payload.count))")
            }
        } catch {
            return ["execute threw \(error)"]
        }
        let uploads = server.count(path: "/upload")
        if uploads != 1 { failures.append("the body was sent \(uploads) times, not once") }
        // Progress is a declared capability: checked only when the executor
        // says it reports.
        guard executor.supportsUploadProgress else { return failures }
        let reports = log.all
        if let last = reports.last {
            if last.0 != Int64(payload.count) { failures.append("last progress report: sent \(last.0) of \(payload.count)") }
        } else {
            failures.append("supportsUploadProgress is true but onProgress was never called")
        }
        return failures
    }

    // cancellation

    /// A call cancelled while the server holds its answer back, direct and
    /// through a client, must end promptly as cancellation and must abandon
    /// the exchange: the server sees the connection close while it still
    /// holds the reply, for every exchange the call sent. An executor that
    /// only stops waiting, leaving a send running, would keep a connection
    /// (and, for a mutation, its effect) alive behind a call the app believes
    /// is over.
    func cancellation() async -> [String] {
        var failures: [String] = []
        let request = ExecutorRequest(
            operation: operation("Hold"), method: "GET", url: server.url("/hold"),
            headers: ["User-Agent": Self.userAgent, "Accept": "application/json"], idempotent: true)
        let executor = self.executor
        let task = Task { try await executor.execute(request) }
        // Cancelling only means something once the request is on the wire: an
        // executor that never sent it could pass by throwing on cancel alone.
        guard await waitForRequest(path: "/hold", count: 1) else {
            task.cancel()
            _ = await bounded(task)
            server.release(path: "/hold")
            return ["the request never reached the server, so cancelling it tested nothing"]
        }
        task.cancel()
        switch await bounded(task) {
        case nil:
            failures.append("a cancelled execute did not end within \(Int(ExecutorConformance.cancellationBound)) seconds")
        case .success(let response)?:
            failures.append("a cancelled execute returned \(response.status)")
        case .failure(let error)?:
            if !isCancellation(error) { failures.append("a cancelled execute threw \(error), not cancellation") }
        }
        if await !waitForClose(path: "/hold") {
            failures.append("cancelling the execute left the request open at the server")
        }
        // Only after the verdict: lets a send the executor left running end.
        server.release(path: "/hold")

        do {
            let client = try self.client(executor)
            let call = Task { try await client.boards.list(accountId: "7777") }
            guard await waitForRequest(path: "/7777/boards.json", count: 1) else {
                call.cancel()
                _ = await bounded(call)
                server.release(path: "/7777/boards.json")
                failures.append("client: the request never reached the server, so cancelling it tested nothing")
                return failures
            }
            call.cancel()
            switch await bounded(call) {
            case nil:
                failures.append("client: a cancelled call did not end within \(Int(ExecutorConformance.cancellationBound)) seconds")
            case .success?:
                failures.append("client: a cancelled call succeeded")
            case .failure(let error)?:
                if !isCancellation(error) { failures.append("client: a cancelled call threw \(error), not cancellation") }
            }
            if await !waitForClose(path: "/7777/boards.json") {
                failures.append("client: cancelling the call left the request open at the server")
            }
            server.release(path: "/7777/boards.json")
        } catch {
            failures.append("client construction threw \(error)")
        }
        return failures
    }

    /// The task's result, or nil when it has not ended `cancellationBound`
    /// seconds after this is called: an executor that ignores cancellation
    /// fails the case rather than hanging the suite. The task itself is left
    /// to end on its own.
    func bounded<T: Sendable>(_ task: Task<T, any Error>) async -> Result<T, any Error>? {
        let once = ResumeOnce()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Result<T, any Error>?, Never>) in
            Task {
                let result = await task.result
                if once.claim() { continuation.resume(returning: result) }
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(ExecutorConformance.cancellationBound * 1_000_000_000))
                if once.claim() { continuation.resume(returning: nil) }
            }
        }
    }

    // errors-pass-through

    /// The SDK side of the seam, the version the app links: a client on an
    /// executor that throws an error of a type only this suite knows surfaces
    /// that same instance, unwrapped. The suite supplies the throwing
    /// executor, so the app's executor is not called.
    func errorsPassThrough() async -> [String] {
        let thrown = SuiteError()
        let client: FizzyClient
        do { client = try self.client(Throwing(error: thrown)) } catch { return ["client construction threw \(error)"] }
        do {
            _ = try await client.boards.list(accountId: "200")
            return ["the call succeeded on an executor that throws"]
        } catch let error as SuiteError {
            return error === thrown ? [] : ["surfaced a different instance of the executor's error: a copy, not the error it threw"]
        } catch {
            return ["surfaced \(error), not the executor's own error"]
        }
    }

    /// Whether the server saw `count` requests for `path` within 3 seconds.
    func waitForRequest(path: String, count: Int) async -> Bool {
        let deadline = Date().addingTimeInterval(3)
        while server.count(path: path) < count, Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return server.count(path: path) >= count
    }

    /// Whether the server saw every held exchange that arrived for `path`
    /// closed by the client within `cancellationBound` seconds: one closed
    /// while another (a hedge, a resend) runs on is still a request left open.
    func waitForClose(path: String) async -> Bool {
        let deadline = Date().addingTimeInterval(ExecutorConformance.cancellationBound)
        while server.closedEarly(path: path) < server.count(path: path), Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return server.closedEarly(path: path) >= server.count(path: path)
    }

    func isCancellation(_ error: any Error) -> Bool {
        if error is CancellationError { return true }
        if (error as? URLError)?.code == .cancelled { return true }
        return false
    }
}

/// The conformance code for a `FizzyError`.
func conformanceCode(_ error: FizzyError) -> String {
    switch error {
    case .auth: "auth_required"
    case .forbidden: "forbidden"
    case .notFound: "not_found"
    case .rateLimit: "rate_limit"
    case .validation: "validation"
    case .api: "api_error"
    case .network: "network"
    case .usage: "usage"
    case .ambiguous: "ambiguous"
    case .cacheMiss: "cache_miss"
    }
}

/// The suite's own error type: no app or SDK code can name it, so only the
/// instance the executor threw can match.
private final class SuiteError: Error, @unchecked Sendable {}

/// Throws `error` on every execute, sending nothing.
private struct Throwing: RequestExecutor {
    let error: SuiteError
    func execute(_ request: ExecutorRequest) async throws -> ExecutorResponse { throw error }
}

/// Lets exactly one of two racers resume a continuation.
private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.withLock {
            if claimed { return false }
            claimed = true
            return true
        }
    }
}

// MARK: - revalidation: the notModified probe

extension ExecutorConformance {
    /// The second resource, which the revalidation case executes directly
    /// to check a response's `ExecutorResponse/notModified` (basecamp-sdk SPEC
    /// §13 "Revalidated responses").
    static let probeBoardId = 8
    static let probeETag = #""v8""#
    static let probeBody = """
        {"id": "8", "name": "Probed", "all_access": true, \
        "created_at": "2025-01-01T00:00:00Z", "url": "https://fizzy.do/1/boards/8"}
        """

    /// The probe board: 200 with its ETag, or 304 to a request carrying it
    /// as If-None-Match.
    static func probeReply(_ request: LoopbackServer.Request, segments: [String]) -> LoopbackServer.Reply? {
        guard segments.count == 3, segments[1] == "boards",
              ["\(probeBoardId)", "\(probeBoardId).json"].contains(segments[2]) else { return nil }
        if request.header("If-None-Match") == probeETag {
            return .respond(status: 304, headers: [("ETag", probeETag)], body: Data())
        }
        return .respond(
            status: 200, headers: [("Content-Type", "application/json"), ("ETag", probeETag)],
            body: Data(probeBody.utf8))
    }
}

extension Suite {
    /// Part of the revalidation case: two executes of the probe board,
    /// directly. A response carrying `notModified` fails unless the server
    /// received a request during that execute, the server's actual reply to
    /// the last of them was a 304 (judged from the reply the route gave, as
    /// the policy probe does, so a validator sent with only-if-cached, which
    /// the server answers 504, does not pass), and the response is the 200
    /// with the stored body. The flag is never required.
    func revalidationFlag() async -> [String] {
        var failures: [String] = []
        let path = "/1/boards/\(ExecutorConformance.probeBoardId)"
        let request = ExecutorRequest(
            operation: operation("GetBoard"), method: "GET", url: server.url(path),
            headers: ["User-Agent": Self.userAgent, "Accept": "application/json"], idempotent: true)
        for probe in 1...2 {
            let before = server.count(path: path)
            let response: ExecutorResponse
            do {
                response = try await executor.execute(request)
            } catch {
                failures.append("probe \(probe): execute threw \(error)")
                continue
            }
            guard response.notModified else { continue }
            let sent = server.requests.filter { $0.path == path }.dropFirst(before)
            if sent.isEmpty {
                failures.append("probe \(probe): notModified set, but the server received no request during that execute; a response the cache served without asking the origin is not a revalidation")
            } else if let last = sent.last, case .respond(let status, _, _) = ExecutorConformance.route(last), status != 304 {
                failures.append("probe \(probe): notModified set, but the server answered the last request \(status), not 304 (it carried If-None-Match \(last.header("If-None-Match") ?? "none") and Cache-Control \(last.combined("Cache-Control") ?? "none"))")
            }
            if response.status != 200 || response.body != Data(ExecutorConformance.probeBody.utf8) {
                failures.append("probe \(probe): notModified set on HTTP \(response.status) without the stored body; a revalidation returns the stored 200")
            }
        }
        return failures
    }
}

// MARK: - revalidation: the notModified probe under a cache policy

extension ExecutorConformance {
    /// The third resource, read under each cache policy by the revalidation
    /// case to check `ExecutorResponse/notModified` where an executor's
    /// own cache answers (basecamp-sdk SPEC §13 "Revalidated responses").
    static let policyProbeBoardId = 9
    static let policyProbeETag = #""v9""#
    static let policyProbeBody = """
        {"id": "9", "name": "Policy probed", "all_access": true, \
        "created_at": "2025-01-01T00:00:00Z", "url": "https://fizzy.do/1/boards/9"}
        """

    /// The policy probe board: 200 with its ETag, or 304 to a request
    /// carrying it as If-None-Match. Like every route, an only-if-cached
    /// request is answered 504 before it gets here, validator or not.
    static func policyProbeReply(_ request: LoopbackServer.Request, segments: [String]) -> LoopbackServer.Reply? {
        guard segments.count == 3, segments[1] == "boards",
              ["\(policyProbeBoardId)", "\(policyProbeBoardId).json"].contains(segments[2]) else { return nil }
        if request.header("If-None-Match") == policyProbeETag {
            return .respond(status: 304, headers: [("ETag", policyProbeETag)], body: Data())
        }
        return .respond(
            status: 200, headers: [("Content-Type", "application/json"), ("ETag", policyProbeETag)],
            body: Data(policyProbeBody.utf8))
    }
}

extension Suite {
    /// Part of the revalidation case: the policy probe board read once
    /// plainly, then under `CachePolicy.cacheOnly` (as a client sends it:
    /// the key and `Cache-Control: only-if-cached`), then under
    /// `.networkOnly` (`no-cache`). A cache-only read is answered from the
    /// executor's cache or misses, so it is never a revalidation, flag or
    /// not. On any read, a flag fails unless the server's actual reply to the
    /// last request it received during that execute was a 304 (judged from the
    /// reply the route gave, so a validator sent with only-if-cached, which
    /// the server answers 504, does not pass), and the response is the stored
    /// 200. A throw, a 504 or an unflagged answer passes: the flag is never
    /// required.
    func revalidationFlagUnderPolicy() async -> [String] {
        var failures: [String] = []
        let path = "/1/boards/\(ExecutorConformance.policyProbeBoardId)"
        let base = ["User-Agent": Self.userAgent, "Accept": "application/json"]
        let reads: [(label: String, headers: [String: String], options: RequestOptions)] = [
            ("the plain read", base, .init()),
            ("the cache-only read",
             base.merging(["Cache-Control": "only-if-cached"]) { $1 },
             RequestOptions().with(CachePolicy.Key.self, .cacheOnly)),
            ("the network-only read",
             base.merging(["Cache-Control": "no-cache"]) { $1 },
             RequestOptions().with(CachePolicy.Key.self, .networkOnly)),
        ]
        for read in reads {
            let request = ExecutorRequest(
                operation: operation("GetBoard"), method: "GET", url: server.url(path),
                headers: read.headers, idempotent: true, requestOptions: read.options)
            let before = server.count(path: path)
            let response: ExecutorResponse
            do {
                response = try await executor.execute(request)
            } catch {
                // Only the flag is judged here; what an executor throws is
                // the other cases' to check.
                continue
            }
            guard response.notModified else { continue }
            let sent = server.requests.filter { $0.path == path }.dropFirst(before)
            guard let last = sent.last else {
                failures.append("policy probe, \(read.label): notModified set, but the server received no request during that execute; an answer from the executor's own cache is not a revalidation")
                continue
            }
            if case .respond(let status, _, _) = ExecutorConformance.route(last), status != 304 {
                failures.append("policy probe, \(read.label): notModified set, but the server answered the last request \(status), not 304 (it carried If-None-Match \(last.header("If-None-Match") ?? "none") and Cache-Control \(last.combined("Cache-Control") ?? "none"))")
            }
            if response.status != 200 || response.body != Data(ExecutorConformance.policyProbeBody.utf8) {
                failures.append("policy probe, \(read.label): notModified set on HTTP \(response.status) without the stored body; a revalidation returns the stored 200")
            }
        }
        return failures
    }
}

// MARK: - revalidation: the notModified probe after the resource changed

/// The fourth resource, whose representation the revalidation case changes
/// between two reads, to check that `ExecutorResponse/notModified` is not
/// set on a fresh 200 answering a stale validator (basecamp-sdk SPEC §13
/// "Revalidated responses"). One per run, so concurrent runs don't share it.
final class ChangedProbe: @unchecked Sendable {
    static let boardId = 10
    static var path: String { "/1/boards/\(boardId)" }

    private let lock = NSLock()
    // Guarded by lock.
    private var version = "a"
    private var answered: [Answer] = []

    /// One request this resource answered: its path, the validator it
    /// carried, its Cache-Control, and the status it was answered with.
    struct Answer {
        let path: String
        let ifNoneMatch: String?
        let cacheControl: String?
        let status: Int
    }

    /// Moves the representation from version a to version b.
    func change() { lock.withLock { version = "b" } }

    static func etag(_ version: String) -> String { "\"v10\(version)\"" }

    static func body(_ version: String) -> String {
        """
        {"id": "10", "name": "Changed \(version)", "all_access": true, \
        "created_at": "2025-01-01T00:00:00Z", "url": "https://fizzy.do/1/boards/10"}
        """
    }

    /// The requests for `path` this resource has answered, in order. Every
    /// account's board 10 lands here, so a probe reads only its own path's.
    func answers(path: String) -> [Answer] { lock.withLock { answered.filter { $0.path == path } } }

    /// The current version: 200 with its ETag, or 304 to a request carrying
    /// that ETag as If-None-Match. An only-if-cached request is a 504, as on
    /// every route.
    func reply(_ request: LoopbackServer.Request) -> LoopbackServer.Reply? {
        let segments = request.path.split(separator: "/").map(String.init)
        guard segments.count == 3, segments[1] == "boards",
              ["\(Self.boardId)", "\(Self.boardId).json"].contains(segments[2]) else { return nil }
        return lock.withLock {
            let etag = Self.etag(version)
            let reply: LoopbackServer.Reply
            if let cacheControl = request.combined("Cache-Control"),
               cacheControl.lowercased().contains("only-if-cached") {
                reply = .respond(status: 504, headers: [], body: Data())
            } else if request.header("If-None-Match") == etag {
                reply = .respond(status: 304, headers: [("ETag", etag)], body: Data())
            } else {
                reply = .respond(
                    status: 200, headers: [("Content-Type", "application/json"), ("ETag", etag)],
                    body: Data(Self.body(version).utf8))
            }
            if case .respond(let status, _, _) = reply {
                answered.append(Answer(
                    path: request.path, ifNoneMatch: request.header("If-None-Match"),
                    cacheControl: request.combined("Cache-Control"), status: status))
            }
            return reply
        }
    }
}

extension Suite {
    /// Part of the revalidation case: the changed probe board read plainly
    /// (version a, which an executor may store with its ETag), then changed to
    /// version b, then read under `.networkOnly` (`no-cache`). The server
    /// answers a read carrying a's ETag as If-None-Match 200 with b, so a flag
    /// on it fails unless the server's last reply to this path during that
    /// execute was a 304 and the response is b's 200 with b's body (an
    /// executor that fetches b and revalidates it within the execute passes).
    /// An executor that sends its stored
    /// validator and flags every network-only success passes the policy
    /// probe, whose resource never changes; it fails here. A throw or an
    /// unflagged answer passes: the flag is never required.
    func revalidationFlagWhenChanged() async -> [String] {
        var failures: [String] = []
        let url = server.url(ChangedProbe.path)
        let base = ["User-Agent": Self.userAgent, "Accept": "application/json"]
        let prime = ExecutorRequest(operation: operation("GetBoard"), method: "GET", url: url, headers: base, idempotent: true)
        do {
            _ = try await executor.execute(prime)
        } catch {
            return ["changed probe, the first read: execute threw \(error)"]
        }
        changed.change()
        let request = ExecutorRequest(
            operation: operation("GetBoard"), method: "GET", url: url,
            headers: base.merging(["Cache-Control": "no-cache"]) { $1 }, idempotent: true,
            requestOptions: RequestOptions().with(CachePolicy.Key.self, .networkOnly))
        let before = changed.answers(path: ChangedProbe.path).count
        let response: ExecutorResponse
        do {
            response = try await executor.execute(request)
        } catch {
            // Only the flag is judged here; what an executor throws is the
            // other cases' to check.
            return failures
        }
        guard response.notModified else { return failures }
        guard let last = changed.answers(path: ChangedProbe.path).dropFirst(before).last else {
            failures.append("changed probe, the network-only read: notModified set, but the server received no request for \(ChangedProbe.path) during that execute; an answer from the executor's own cache is not a revalidation")
            return failures
        }
        if last.status != 304 {
            failures.append("changed probe, the network-only read: notModified set, but the representation had changed and the server answered the last request \(last.status), not 304 (it carried If-None-Match \(last.ifNoneMatch ?? "none") and Cache-Control \(last.cacheControl ?? "none"))")
        }
        if response.status != 200 || response.body != Data(ChangedProbe.body("b").utf8) {
            failures.append("changed probe, the network-only read: notModified set on HTTP \(response.status) without version b's body; a revalidation returns the stored 200 of the representation the server confirmed")
        }
        return failures
    }
}

// MARK: - write-redirect-not-followed

extension ExecutorConformance {
    /// The account and board of write-redirect-not-followed's client call, a
    /// board update answered 302.
    static let writeRedirectAccount = 302
    static var writeRedirectBoardPaths: [String] {
        ["/\(writeRedirectAccount)/boards/\(writeRedirectAccount)", "/\(writeRedirectAccount)/boards/\(writeRedirectAccount).json"]
    }
    /// Where every write redirect points; it answers anything 200.
    static let writeRedirectLanded = "/write-redirect/landed"
}

extension Suite {
    /// A write answered by a same-origin redirect, direct (a PUT answered 302,
    /// a POST answered 307) and through a client (a board update answered
    /// 302). The executor returns the 3xx (or throws the SDK's own `api_error`
    /// carrying it, a wrapped default executor's verdict) and sends nothing to
    /// its Location (basecamp-sdk SPEC §13 "Request Executor" rule 4, "Redirect
    /// Handling"): a followed write is a different write, or a bodiless GET
    /// whose 200 reads as the write's success. Any request at the Location
    /// counts, whatever its method.
    func writeRedirectNotFollowed() async -> [String] {
        var failures: [String] = []
        let landed = ExecutorConformance.writeRedirectLanded
        for (method, path, status) in [("PUT", "/write-redirect/put", 302), ("POST", "/write-redirect/post", 307)] {
            let before = server.count(path: landed)
            let request = ExecutorRequest(
                operation: operation("Redirected\(method)", mutation: true), method: method, url: server.url(path),
                headers: ["User-Agent": Self.userAgent, "Accept": "application/json", "Content-Type": "application/json"],
                body: .data(Data(#"{"name":"redirected"}"#.utf8), contentType: "application/json"),
                idempotent: method == "PUT")
            do {
                let response = try await executor.execute(request)
                if response.status != status {
                    failures.append("\(method) answered \(status): executor returned \(response.status), not the \(status)")
                } else if let id = header(response, "X-Request-Id"), id == "req-\(status)" {
                    // The 3xx as the server sent it, its request id included.
                } else {
                    failures.append("\(method) answered \(status): the \(status) came back without its X-Request-Id req-\(status) (got \(header(response, "X-Request-Id") ?? "none"))")
                }
            } catch let error as FizzyError where conformanceCode(error) == "api_error" && error.httpStatusCode == status {
                // The SDK's own verdict on an unfollowed write redirect,
                // which a client surfaces as it is, carrying the server's
                // request id.
                if error.requestId != "req-\(status)" {
                    failures.append("\(method) answered \(status): the api_error carries request id \(error.requestId ?? "nil"), not req-\(status)")
                }
            } catch {
                failures.append("\(method) answered \(status): executor threw \(error) instead of returning the \(status)")
            }
            let sent = server.count(path: path)
            if sent != 1 { failures.append("\(method) answered \(status) reached the server \(sent) times, not once") }
            let followed = server.count(path: landed) - before
            if followed != 0 {
                failures.append("\(method) answered \(status) was followed: \(followed) request(s) reached its Location; a write's redirect is returned, never followed")
            }
        }

        let counting = CountingExecutor(executor)
        do {
            let client = try self.client(counting)
            let account = String(ExecutorConformance.writeRedirectAccount)
            let before = server.count(path: landed)
            let sentBefore = ExecutorConformance.writeRedirectBoardPaths.map(server.count(path:)).reduce(0, +)
            do {
                _ = try await client.boards.update(
                    accountId: account, boardId: account, req: UpdateBoardRequest(name: "redirected"))
                failures.append("client: a board update answered 302 succeeded")
            } catch let error as FizzyError {
                if conformanceCode(error) != "api_error" || error.httpStatusCode != 302 {
                    failures.append("client: a board update answered 302 surfaced as \(conformanceCode(error)) (HTTP \(error.httpStatusCode.map(String.init) ?? "nil")), not api_error 302")
                } else if error.requestId != "req-302" {
                    failures.append("client: a board update answered 302 surfaced request id \(error.requestId ?? "nil"), not req-302")
                }
            } catch {
                failures.append("client: a board update answered 302 threw \(error), not api_error 302")
            }
            if counting.count != 1 { failures.append("client: \(counting.count) executes for one update, not 1") }
            let sent = ExecutorConformance.writeRedirectBoardPaths.map(server.count(path:)).reduce(0, +) - sentBefore
            if sent != 1 { failures.append("client: the update reached the server \(sent) times, not once") }
            let followed = server.count(path: landed) - before
            if followed != 0 {
                failures.append("client: the update's 302 was followed: \(followed) request(s) reached its Location")
            }
        } catch {
            failures.append("client construction threw \(error)")
        }
        return failures
    }
}

// MARK: - error-keeps-stored

/// The board error-keeps-stored reads: 200 with an ETag and an hour's
/// freshness, or 304 to a request carrying that ETag, until the case turns its
/// failure on; then every read of it that reaches the server is that 5xx,
/// conditional or not. One per run, so concurrent runs don't share it.
final class StoredBoard: @unchecked Sendable {
    static let boardId = 11
    static var path: String { "/1/boards/\(boardId)" }
    static let etag = #""v11""#
    static let name = "Stored"
    static let body = """
        {"id": "11", "name": "Stored", "all_access": true, \
        "created_at": "2025-01-01T00:00:00Z", "url": "https://fizzy.do/1/boards/11"}
        """
    /// The 5xx statuses error-keeps-stored answers the read with, in order.
    static let failingStatuses = [503, 500]

    private let lock = NSLock()
    // Guarded by lock.
    private var failing: Int?

    /// The status every read of the board is answered with, or nil while it
    /// answers 200.
    var failingStatus: Int? {
        get { lock.withLock { failing } }
        set { lock.withLock { failing = newValue } }
    }

    /// Every account's board 11 lands here. An only-if-cached request is a
    /// 504, as on every route: nothing is stored on this server.
    func reply(_ request: LoopbackServer.Request) -> LoopbackServer.Reply? {
        let segments = request.path.split(separator: "/").map(String.init)
        guard segments.count == 3, segments[1] == "boards",
              ["\(Self.boardId)", "\(Self.boardId).json"].contains(segments[2]) else { return nil }
        if let cacheControl = request.combined("Cache-Control"),
           cacheControl.lowercased().contains("only-if-cached") {
            return .respond(status: 504, headers: [], body: Data())
        }
        if let status = failingStatus { return ExecutorConformance.statusReply(status) }
        if request.header("If-None-Match") == Self.etag {
            return .respond(status: 304, headers: [("ETag", Self.etag)], body: Data())
        }
        // Fresh for an hour, so a cache that serves only-if-cached from fresh
        // entries alone holds it through the 5xx.
        return .respond(
            status: 200,
            headers: [("Content-Type", "application/json"), ("ETag", Self.etag), ("Cache-Control", "max-age=3600")],
            body: Data(Self.body.utf8))
    }
}

/// Keeps the body of the last response the executor it wraps returned, so
/// error-keeps-stored compares a cache-only hit with the stored body byte for
/// byte, not only by the name it decodes to.
final class BodyRecorder: RequestExecutor, @unchecked Sendable {
    let inner: any RequestExecutor
    private let lock = NSLock()
    // Guarded by lock.
    private var body: Data?

    init(_ inner: any RequestExecutor) { self.inner = inner }

    var last: Data? { lock.withLock { body } }
    func reset() { lock.withLock { body = nil } }

    func execute(_ request: ExecutorRequest) async throws -> ExecutorResponse {
        let response = try await inner.execute(request)
        lock.withLock { body = response.body }
        return response
    }
}

extension Suite {
    /// What a cache-only read through a client came back with: on a hit, the
    /// decoded name and the body bytes the executor returned for it.
    enum CachedRead {
        case hit(name: String, body: Data?)
        case miss
        case other(String)
    }

    func cachedRead(_ client: FizzyClient, _ bodies: BodyRecorder) async -> CachedRead {
        bodies.reset()
        do {
            let board = try await client.boards.get(
                accountId: "1", boardId: String(StoredBoard.boardId),
                requestOptions: RequestOptions().with(CachePolicy.Key.self, .cacheOnly))
            return .hit(name: board.name, body: bodies.last)
        } catch let error as FizzyError where conformanceCode(error) == "cache_miss" {
            return .miss
        } catch let error as FizzyError {
            return .other("surfaced \(conformanceCode(error)) (HTTP \(error.httpStatusCode.map(String.init) ?? "none"))")
        } catch {
            return .other("threw \(error)")
        }
    }

    /// A read stored, then the same read answered 503 (then 500), through a
    /// client, as `observe` reads: `.networkOnly` to fetch, `.cacheOnly` to
    /// read what is stored. The 5xx surfaces as `api_error` and leaves the
    /// stored copy alone (basecamp-sdk SPEC §13 "Request Executor" rule 3): an
    /// executor that answered the cache-only read before the 5xx answers it the
    /// same after, not with the error and not with a miss, and with the body
    /// the server sent, byte for byte. One that stores nothing (a cache-only
    /// miss after the first read) must still miss after the 5xx, not serve the
    /// error it stored.
    func errorKeepsStored() async -> [String] {
        var failures: [String] = []
        let client: FizzyClient
        let bodies = BodyRecorder(executor)
        do { client = try self.client(bodies) } catch { return ["client construction threw \(error)"] }
        let id = String(StoredBoard.boardId)
        let storedBody = Data(StoredBoard.body.utf8)
        let networkOnly = RequestOptions().with(CachePolicy.Key.self, .networkOnly)
        defer { stored.failingStatus = nil }
        do {
            let board = try await client.boards.get(accountId: "1", boardId: id, requestOptions: networkOnly)
            if board.name != StoredBoard.name { failures.append("the first read came back as \(board.name)") }
        } catch {
            return ["the first read failed: \(error)"]
        }
        let stores: Bool
        switch await cachedRead(client, bodies) {
        case .hit(let name, let body):
            stores = true
            if name != StoredBoard.name {
                failures.append("the cache-only read after the first read came back as \(name)")
            } else if body != storedBody {
                failures.append("the cache-only read after the first read came back with \(body?.count ?? 0) bytes that are not the stored body")
            }
        case .miss:
            stores = false
        case .other(let what):
            return failures + ["the cache-only read after the first read \(what), not the stored copy or cache_miss"]
        }
        for status in StoredBoard.failingStatuses {
            stored.failingStatus = status
            do {
                _ = try await client.boards.get(accountId: "1", boardId: id, requestOptions: networkOnly)
                failures.append("\(status): the read answered \(status) succeeded")
            } catch let error as FizzyError {
                if conformanceCode(error) != "api_error" || error.httpStatusCode != status {
                    failures.append("\(status): the read surfaced \(conformanceCode(error)) (HTTP \(error.httpStatusCode.map(String.init) ?? "none")), not api_error \(status)")
                }
            } catch {
                failures.append("\(status): the read threw \(error), not api_error \(status)")
            }
            switch (await cachedRead(client, bodies), stores) {
            case (.hit(let name, let body), true) where name == StoredBoard.name && body == storedBody:
                break
            case (.hit(let name, let body), true) where name == StoredBoard.name:
                failures.append("\(status): the cache-only read after it came back with \(body?.count ?? 0) bytes that are not the stored body")
            case (.hit(let name, _), _):
                failures.append("\(status): the cache-only read after it came back as \(name), not the stored copy")
            case (.miss, true):
                failures.append("\(status): the cache-only read after it missed: the \(status) removed the stored copy, which a 5xx leaves alone")
            case (.miss, false):
                break
            case (.other(let what), _):
                failures.append("\(status): the cache-only read after it \(what): the \(status) replaced the stored copy")
            }
        }
        return failures
    }
}

// MARK: - redirected-read-whole

extension ExecutorConformance {
    /// The board read redirected-read-whole executes, as the SDK sends
    /// `GetBoard`: answered with a long-lived 302 and no body.
    static let redirectedReadBoardId = 12
    static var redirectedReadPath: String { "/1/boards/\(redirectedReadBoardId)" }
    static var redirectedReadPaths: [String] { [redirectedReadPath, redirectedReadPath + ".json"] }
    /// Where the 302 points: a same-origin URL carrying a query, as a signed
    /// URL does, served only with it, so a redirect stored without its query
    /// leads nowhere.
    static let redirectedTarget = "/redirected/board?sig=conformance"
    /// The target's body: never empty, so an empty body is never the target's.
    static let redirectedTargetBody = """
        {"id": "12", "name": "Redirected", "all_access": true, \
        "created_at": "2025-01-01T00:00:00Z", "url": "https://fizzy.do/1/boards/12"}
        """
}

extension Suite {
    /// A board read as the SDK sends a generated read (a GET carrying
    /// User-Agent and Accept, default policy), answered with a long-lived
    /// same-origin 302 and no body, executed three times, so an executor that
    /// stores the first answer serves the later ones from its store. Each
    /// answer is the redirect itself (its Location resolving to the target with
    /// its query; the SDK reads it) or the target's 200 with exactly the
    /// target's body (the executor followed it). A 2xx with any other body is
    /// what the SDK decodes as the read's answer: an executor that keeps the
    /// redirect's empty body under the read's URL as a 2xx answers it with
    /// nothing (basecamp-sdk SPEC §13 "Request Executor" rule 3).
    func redirectedReadWhole() async -> [String] {
        var failures: [String] = []
        let target = Data(ExecutorConformance.redirectedTargetBody.utf8)
        let request = ExecutorRequest(
            operation: OperationInfo(service: "Boards", operation: "GetBoard", resourceType: "board", isMutation: false),
            method: "GET", url: server.url(ExecutorConformance.redirectedReadPath),
            headers: ["User-Agent": Self.userAgent, "Accept": "application/json"], idempotent: true)
        for read in 1...3 {
            let label = "read \(read)"
            let response: ExecutorResponse
            do {
                response = try await executor.execute(request)
            } catch {
                failures.append("\(label): execute threw \(error)")
                continue
            }
            switch response.status {
            case 300...399:
                let location = header(response, "Location") ?? ""
                let resolved = URL(string: location, relativeTo: request.url)?.absoluteURL
                if response.status != 302 || resolved != server.url(ExecutorConformance.redirectedTarget) {
                    failures.append("\(label): returned \(response.status) with Location \(location.isEmpty ? "missing" : location), not the redirect the server sent")
                }
            case 200...299:
                if response.body != target {
                    failures.append("\(label): returned \(response.status) with \(response.body.count) bytes that are not the target's; a redirect's empty body kept as a \(response.status) is decoded as the read's answer")
                }
            default:
                failures.append("\(label): returned \(response.status), not the redirect or its target")
            }
        }
        return failures
    }
}
