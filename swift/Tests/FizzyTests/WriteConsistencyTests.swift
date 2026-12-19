import Foundation
import Testing
import Fizzy
@testable import FizzySDKCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Write consistency (README "Read-your-writes tokens", "Idempotency keys"):
/// the client's token jar and freshness modes, and the keyed create with its
/// per-origin support, probe and refusals. Ported from basecamp-sdk's
/// WriteConsistencyTests (1bfa81f2c), on Fizzy's boards and cards.
@Suite("Write consistency")
struct WriteConsistencyTests {
    // MARK: Fixtures

    /// A clock the test moves by hand, in nanoseconds.
    final class ManualClock: @unchecked Sendable {
        private let lock = NSLock()
        private var now: UInt64 = 1_000_000_000_000
        var read: @Sendable () -> UInt64 { { [self] in lock.withLock { now } } }
        func advance(seconds: Double) { lock.withLock { now += UInt64(seconds * 1_000_000_000) } }
    }

    /// One scripted answer: a status, headers and body, or a transport failure.
    enum Reply: Sendable {
        case answer(Int, [String: String], String)
        case fail(URLError.Code)
        case cancel
    }

    /// Records every request and answers from a handler given the 1-based
    /// call number; async, so a test can hold one answer back.
    final class Wire: Transport, @unchecked Sendable {
        private let lock = NSLock()
        private var _sent: [URLRequest] = []
        private let handler: @Sendable (Int, URLRequest) async throws -> Reply
        /// The URL responses claim to come from; nil for the request's own.
        let answeredFrom: URL?

        init(answeredFrom: URL? = nil, _ handler: @escaping @Sendable (Int, URLRequest) async throws -> Reply) {
            self.answeredFrom = answeredFrom
            self.handler = handler
        }

        /// Answers in order; the last repeats.
        convenience init(answeredFrom: URL? = nil, _ replies: [Reply]) {
            self.init(answeredFrom: answeredFrom) { n, _ in replies[min(n, replies.count) - 1] }
        }

        var sent: [URLRequest] { lock.withLock { _sent } }
        var methods: [String] { sent.map { $0.httpMethod ?? "" } }
        func header(_ index: Int, _ name: String) -> String? { sent[index].value(forHTTPHeaderField: name) }

        func data(for request: URLRequest) async throws -> (Data, URLResponse) { try await answer(request) }
        func data(for request: URLRequest, requestOptions: RequestOptions) async throws -> (Data, URLResponse) {
            try await answer(request)
        }

        private func answer(_ request: URLRequest) async throws -> (Data, URLResponse) {
            let n = lock.withLock { _sent.append(request); return _sent.count }
            switch try await handler(n, request) {
            case .fail(let code): throw URLError(code)
            case .cancel: throw CancellationError()
            case .answer(let status, let headers, let body):
                let fields = ["Content-Type": "application/json"].merging(headers) { $1 }
                return (Data(body.utf8), HTTPURLResponse(
                    url: answeredFrom ?? request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: fields)!)
            }
        }
    }

    static let account = "999"
    static let fast = RetryConfig(maxAttempts: 3, baseDelayMs: 1, backoff: .constant, retryOn: [503])
    static let createCard = OperationInfo(service: "Cards", operation: "CreateCard", resourceType: "card", isMutation: true)
    static let getBoard = OperationInfo(service: "Boards", operation: "GetBoard", resourceType: "board", isMutation: false)
    static let require = RequestOptions().with(FreshnessMode.Key.self, .require)
    static let cacheOnly = RequestOptions().with(CachePolicy.Key.self, .cacheOnly)

    static func board(_ id: String = "1", name: String = "B") -> String {
        #"{"id": "\#(id)", "name": "\#(name)", "all_access": true, "created_at": "2026-01-01T00:00:00Z", "url": "https://app.fizzy.do/999/boards/\#(id)"}"#
    }

    static func ok(_ body: String = board(), _ headers: [String: String] = [:], status: Int = 200) -> Reply {
        .answer(status, headers, body)
    }

    static func refusal(_ code: String) -> String { #"{"error": "Idempotency refusal", "code": "\#(code)"}"# }

    static func client(_ wire: Wire, enableRetry: Bool = true, enableCache: Bool = false) -> FizzyClient {
        FizzyClient(
            auth: BearerAuth(tokenProvider: StaticTokenProvider("test-token")), userAgent: "test-suite",
            config: FizzyConfig(enableRetry: enableRetry, enableCache: enableCache), hooks: nil, transport: wire)
    }

    /// GetBoard 1, under a fast retry policy.
    static func get(_ client: FizzyClient, _ options: RequestOptions = .init()) async throws -> Board {
        try await client.boards.request(
            getBoard, method: "GET", path: "/999/boards/1", retryConfig: fast, requestOptions: options)
    }

    /// CreateCard, under a fast three-attempt policy (its declared block, with
    /// a 1 ms delay).
    static func create(
        _ client: FizzyClient, _ options: RequestOptions = .init(), retry: RetryConfig = fast
    ) async throws {
        try await client.cards.requestVoid(
            createCard, method: "POST", path: "/999/cards", body: ["title": "a", "board_id": "1"],
            retryConfig: retry, requestOptions: options)
    }

    static func update(_ client: FizzyClient, name: String = "x", board id: String = "1") async throws {
        _ = try await client.boards.update(accountId: account, boardId: id, req: UpdateBoardRequest(name: name))
    }

    static func isMinted(_ key: String?) -> Bool {
        guard let key else { return false }
        return key.range(
            of: #"^"[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}"$"#,
            options: .regularExpression) != nil
    }

    static func support(_ client: FizzyClient) -> IdempotencySupport.State {
        client.httpClient.idempotencySupport.state
    }
}

// MARK: - The jar

@Suite("Fresh-After jar")
struct FreshAfterJarTests {
    typealias T = WriteConsistencyTests

    @Test("A token expires 15 seconds after it arrives")
    func tokensExpireAfterFifteenSeconds() {
        let clock = T.ManualClock()
        let jar = FreshAfterJar(clock: clock.read)
        jar.capture("v1.a")
        clock.advance(seconds: 14.9)
        #expect(jar.tokens() == ["v1.a"])
        #expect(jar.requestHeader() == "v1.a")
        clock.advance(seconds: 0.1)
        #expect(jar.tokens() == [])
        #expect(jar.requestHeader() == nil)
    }

    @Test("Serial writes keep both tokens: a newer token never replaces an older one")
    func serialWritesKeepBoth() {
        let jar = FreshAfterJar()
        jar.capture("v1.a")
        jar.capture("v1.b")
        #expect(jar.tokens() == ["v1.a", "v1.b"])
        #expect(jar.requestHeader() == "v1.a, v1.b")
    }

    @Test("Overlapping writes answered in reverse order keep both tokens")
    func overlappingWritesKeepBoth() {
        let jar = FreshAfterJar()
        jar.capture("v1.second")
        jar.capture("v1.first")
        #expect(jar.tokens() == ["v1.second", "v1.first"])
        #expect(jar.requestHeader() == "v1.second, v1.first")
    }

    @Test("A repeated token moves to the newest place and its life restarts")
    func aRepeatedTokenIsRenewed() {
        let clock = T.ManualClock()
        let jar = FreshAfterJar(clock: clock.read)
        jar.capture("v1.a")
        jar.capture("v1.b")
        clock.advance(seconds: 10)
        jar.capture("v1.a")
        #expect(jar.tokens() == ["v1.b", "v1.a"])
        clock.advance(seconds: 5)
        #expect(jar.tokens() == ["v1.a"], "b expired at 15 s; a was received again at 10 s")
    }

    @Test("The jar keeps the newest four tokens")
    func keepsTheNewestFour() {
        let jar = FreshAfterJar()
        for i in 1...6 { jar.capture("v1.t\(i)") }
        #expect(jar.tokens() == ["v1.t3", "v1.t4", "v1.t5", "v1.t6"])
    }

    @Test("The header drops the oldest token until it fits in 2,048 bytes")
    func headerFitsTheCap() {
        let jar = FreshAfterJar()
        let big = (1...4).map { String(repeating: Character(String($0)), count: 512) }
        for token in big { jar.capture(token) }
        let header = jar.requestHeader()
        #expect(header == big.dropFirst().joined(separator: ", "))
        #expect((header?.utf8.count ?? .max) <= 2048)
        #expect(jar.tokens().count == 4, "the cap trims what is sent, not what is held")
    }

    @Test("Capture ignores a value outside the token grammar")
    func captureIgnoresNonTokens() {
        let jar = FreshAfterJar()
        for value in ["", "a b", "v1.a, v1.b", String(repeating: "a", count: 513), "tök"] {
            jar.capture(value)
        }
        jar.capture(nil)
        #expect(jar.tokens() == [])
    }

    @Test("absorb, tokens and clear")
    func absorbTokensAndClear() throws {
        let jar = FreshAfterJar()
        jar.capture("v1.a")
        try jar.absorb("v1.b")
        try jar.absorb("v1.a")
        #expect(jar.tokens() == ["v1.b", "v1.a"], "absorb dedupes, moving the token to the newest place")
        jar.clear()
        #expect(jar.tokens() == [])
    }

    @Test("absorb refuses a non-token as usage")
    func absorbRefusesNonTokens() {
        let jar = FreshAfterJar()
        for bad in ["", "two words", "v1.a,v1.b", String(repeating: "x", count: 513)] {
            do {
                try jar.absorb(bad)
                Issue.record("\(bad) was absorbed")
            } catch let error as FizzyError {
                guard case .usage = error else { Issue.record("\(error) is not usage"); continue }
            } catch {
                Issue.record("\(error) is not FizzyError.usage")
            }
        }
        #expect(jar.tokens() == [])
    }

    @Test("Concurrent captures and reads from many tasks stay consistent")
    func concurrentUse() async {
        let jar = FreshAfterJar()
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<200 {
                group.addTask {
                    jar.capture("v1.t\(i)")
                    _ = jar.requestHeader()
                    if i.isMultiple(of: 50) { try? jar.absorb("v1.a\(i)") }
                }
            }
        }
        let tokens = jar.tokens()
        #expect(tokens.count == 4, "204 distinct tokens leave the cap full")
        #expect(Set(tokens).count == tokens.count, "no token held twice")
    }
}

// MARK: - Read-your-writes through the client

@Suite("Read your writes")
struct ReadYourWritesTests {
    typealias T = WriteConsistencyTests

    @Test("A write's token rides on the next read with no-cache")
    func aWritesTokenRidesOnTheNextRead() async throws {
        let wire = T.Wire([T.ok(T.board(), ["Fresh-After": "v1.w"]), T.ok()])
        let client = T.client(wire)
        try await T.update(client)
        #expect(client.freshAfter.tokens() == ["v1.w"])
        _ = try await T.get(client)
        #expect(wire.header(0, "Fresh-After") == nil, "a write never carries tokens")
        #expect(wire.header(1, "Fresh-After") == "v1.w")
        #expect(wire.header(1, "Cache-Control") == "no-cache")
    }

    @Test("A caller's Cache-Control replaces the SDK's")
    func aCallerHeaderReplacesTheSDKs() async throws {
        let wire = T.Wire([T.ok()])
        let client = T.client(wire)
        try client.freshAfter.absorb("v1.w")
        _ = try await T.get(client, RequestOptions(headers: ["Cache-Control": "max-age=0"]))
        #expect(wire.header(0, "Cache-Control") == "max-age=0")
        #expect(wire.header(0, "Fresh-After") == "v1.w")
    }

    @Test("omit sends no token but still captures")
    func omitSendsNoToken() async throws {
        let wire = T.Wire([T.ok(T.board(), ["Fresh-After": "v1.new"])])
        let client = T.client(wire)
        try client.freshAfter.absorb("v1.w")
        _ = try await T.get(client, RequestOptions().with(FreshnessMode.Key.self, .omit))
        #expect(wire.header(0, "Fresh-After") == nil)
        #expect(wire.header(0, "Cache-Control") == nil)
        #expect(client.freshAfter.tokens() == ["v1.w", "v1.new"], "the read's token joins, replacing none")
    }

    @Test("No token goes off the API origin")
    func noTokenOffTheAPIOrigin() throws {
        let client = T.client(T.Wire([T.ok()]))
        try client.freshAfter.absorb("v1.w")
        let request = try client.httpClient.makeRequest(
            T.getBoard, method: "GET", url: "https://elsewhere.example/x.json", body: nil, idempotent: true,
            requestOptions: RequestOptions(), kind: .page)
        #expect(request.header("Fresh-After") == nil)
    }

    @Test("Freshness: invalid drops nothing: the tokens ride on the next read until they expire")
    func invalidDropsNothing() async throws {
        let wire = T.Wire([T.ok(T.board(), ["Freshness": "invalid"]), T.ok()])
        let client = T.client(wire)
        try client.freshAfter.absorb("v1.a")
        try client.freshAfter.absorb("v1.b")
        _ = try await T.get(client)
        #expect(wire.header(0, "Fresh-After") == "v1.a, v1.b")
        #expect(client.freshAfter.tokens() == ["v1.a", "v1.b"])
        _ = try await T.get(client)
        #expect(wire.header(1, "Fresh-After") == "v1.a, v1.b")
    }

    @Test("Overlapping writes through the client keep both tokens")
    func overlappingWritesThroughTheClient() async throws {
        let wire = T.Wire { _, request in
            // The first write's answer arrives second.
            let first = request.url!.path.hasSuffix("/boards/1")
            if first { try await Task.sleep(nanoseconds: 200_000_000) }
            return .answer(200, ["Fresh-After": first ? "v1.first" : "v1.second"], T.board(first ? "1" : "2"))
        }
        let client = T.client(wire)
        async let one: Void = T.update(client, name: "a", board: "1")
        try await Task.sleep(nanoseconds: 50_000_000)
        async let two: Void = T.update(client, name: "b", board: "2")
        _ = try await (one, two)
        #expect(client.freshAfter.tokens() == ["v1.second", "v1.first"])
    }

    @Test("A cache-only read's token is never captured")
    func aCacheOnlyReadCapturesNothing() async throws {
        let wire = T.Wire([T.ok(T.board(), ["ETag": "\"e1\"", "Fresh-After": "v1.stored"])])
        let client = T.client(wire, enableCache: true)
        _ = try await T.get(client)
        client.freshAfter.clear()
        _ = try await T.get(client, T.cacheOnly)
        #expect(wire.sent.count == 1)
        #expect(client.freshAfter.tokens() == [], "a stored answer's token is not a new write")
    }

    @Test("require fails a read the server did not mark fresh")
    func requireFailsUnconfirmedReads() async throws {
        for (freshness, expected) in [
            ("stale", NotConfirmedError.Freshness.stale), ("invalid", .unknown), ("bogus", .unknown),
            (nil, .unknown),
        ] as [(String?, NotConfirmedError.Freshness)] {
            let headers = freshness.map { ["Freshness": $0] } ?? [:]
            let client = T.client(T.Wire([T.ok(T.board(), headers)]))
            do {
                _ = try await T.get(client, T.require)
                Issue.record("a \(freshness ?? "no") Freshness read passed require")
            } catch let error as NotConfirmedError {
                #expect(error == NotConfirmedError(freshness: expected, httpStatus: 200))
                #expect(!error.isRetryable)
                #expect(error.exitCode == 7)
            }
        }
        let fresh = T.client(T.Wire([T.ok(T.board(), ["Freshness": "fresh"])]))
        _ = try await T.get(fresh, T.require)
    }

    @Test("require fails a cache-only read")
    func requireFailsACacheOnlyRead() async throws {
        let client = T.client(T.Wire([T.ok(T.board(), ["ETag": "\"e1\""])]), enableCache: true)
        _ = try await T.get(client)
        do {
            _ = try await T.get(client, T.require.with(CachePolicy.Key.self, .cacheOnly))
            Issue.record("a cache-only read passed require")
        } catch let error as NotConfirmedError {
            #expect(error.freshness == .unknown)
        }
    }

    @Test("require on a walk fails at the first page not fresh")
    func requireOnAWalk() async throws {
        let list = "https://app.fizzy.do/999/boards.json"
        let wire = T.Wire([
            T.ok("[\(T.board("1"))]", ["Freshness": "fresh", "Link": "<\(list)?page=2>; rel=\"next\""]),
            T.ok("[\(T.board("2"))]", ["Freshness": "stale", "Link": "<\(list)?page=3>; rel=\"next\""]),
            T.ok("[\(T.board("3"))]", ["Freshness": "fresh"]),
        ])
        let client = T.client(wire)
        do {
            _ = try await client.boards.list(accountId: T.account, options: nil, requestOptions: T.require)
            Issue.record("a walk with a stale page passed require")
        } catch let error as NotConfirmedError {
            #expect(error.freshness == .stale)
        }
        #expect(wire.sent.count == 2, "the walk stops at the first page not fresh")
    }

    @Test("A stale answer is returned but not stored")
    func aStaleAnswerIsNotStored() async throws {
        let wire = T.Wire([
            T.ok(T.board(name: "Old"), ["ETag": "\"e1\""]),
            T.ok(T.board(name: "Stale"), ["ETag": "\"e2\"", "Freshness": "stale"]),
        ])
        let client = T.client(wire, enableCache: true)
        _ = try await T.get(client)
        let stale = try await T.get(client)
        #expect(stale.name == "Stale")
        let cached = try await T.get(client, T.cacheOnly)
        #expect(cached.name == "Old", "the entry held before the stale answer stays")
    }

    @Test("A stale 304 answers from the entry and stores nothing back")
    func aStale304StoresNothing() async throws {
        let wire = T.Wire([
            T.ok(T.board(name: "Stored"), ["ETag": "\"e1\"", "X-Total-Count": "1"]),
            T.ok("", ["ETag": "\"e1\"", "Freshness": "stale", "X-Total-Count": "2"], status: 304),
        ])
        let client = T.client(wire, enableCache: true)
        _ = try await T.get(client)
        let answered = try await T.get(client)
        #expect(answered.name == "Stored")
        let (_, stored) = try await client.httpClient.performRequest(
            method: "GET", url: "https://app.fizzy.do/999/boards/1", requestOptions: T.cacheOnly)
        #expect(stored.value(forHTTPHeaderField: "X-Total-Count") == "1", "the stale 304 was stored back")
        #expect(wire.sent.count == 2)
    }

    @Test("A fresh 304 is stored back (the control)")
    func aFresh304IsStoredBack() async throws {
        let wire = T.Wire([
            T.ok(T.board(name: "Stored"), ["ETag": "\"e1\"", "X-Total-Count": "1"]),
            T.ok("", ["ETag": "\"e1\"", "X-Total-Count": "2"], status: 304),
        ])
        let client = T.client(wire, enableCache: true)
        _ = try await T.get(client)
        _ = try await T.get(client)
        let (_, stored) = try await client.httpClient.performRequest(
            method: "GET", url: "https://app.fizzy.do/999/boards/1", requestOptions: T.cacheOnly)
        #expect(stored.value(forHTTPHeaderField: "X-Total-Count") == "2")
    }

    @Test("The SDK's own headers do not make the store step aside")
    func tokensKeepTheStore() async throws {
        let wire = T.Wire([T.ok(T.board(), ["ETag": "\"e1\""]), T.ok("", ["ETag": "\"e1\""], status: 304)])
        let client = T.client(wire, enableCache: true)
        _ = try await T.get(client)
        try client.freshAfter.absorb("v1.w")
        _ = try await T.get(client)
        #expect(wire.header(1, "If-None-Match") == "\"e1\"", "the tokened read still revalidates")
        #expect(wire.header(1, "Fresh-After") == "v1.w")
    }

    @Test("A foreign origin's answer is neither captured, judged nor read for support")
    func foreignAnswers() async throws {
        let elsewhere = URL(string: "https://storage.example.com/elsewhere.json")!
        let client = T.client(T.Wire(answeredFrom: elsewhere, [
            T.ok(T.board(), ["Fresh-After": "v1.foreign", "Freshness": "fresh", "Idempotency-Key-Honored": "?1"]),
        ]))
        try client.freshAfter.absorb("v1.mine")
        do {
            _ = try await T.get(client, T.require)
            Issue.record("another origin's Freshness: fresh passed require")
        } catch let error as NotConfirmedError {
            #expect(error.freshness == .unknown)
        } catch {
            // The default stack may refuse the off-origin answer outright;
            // either way nothing below may have counted.
        }
        #expect(client.freshAfter.tokens() == ["v1.mine"])
        #expect(T.support(client) == .unknown)
    }
}

// MARK: - Idempotency keys

@Suite("Idempotency keys")
struct IdempotencyKeyTests {
    typealias T = WriteConsistencyTests

    @Test("A minted key is a UUIDv7 carrying its mint time")
    func aMintedKeyIsAUUIDv7() {
        let ms: UInt64 = 0x0190_C0DE_1234
        let now = Date(timeIntervalSince1970: Double(ms) / 1000)
        #expect(IdempotencyKey.mint(now: now) { for i in $0.indices { $0[i] = 0xFF } }
            == "\"0190c0de-1234-7fff-bfff-ffffffffffff\"")
        #expect(IdempotencyKey.mint(now: now) { for i in $0.indices { $0[i] = 0x00 } }
            == "\"0190c0de-1234-7000-8000-000000000000\"")
        #expect(T.isMinted(IdempotencyKey.mint()))

        let before = UInt64(Date().timeIntervalSince1970 * 1000)
        let fresh = IdempotencyKey.mint()
        let after = UInt64(Date().timeIntervalSince1970 * 1000)
        let hex = fresh.dropFirst().prefix(13).replacingOccurrences(of: "-", with: "")
        let minted = UInt64(hex, radix: 16)!
        #expect((before...after).contains(minted), "\(minted) outside \(before)...\(after)")
    }

    @Test("A non-idempotent POST carries a minted key; an idempotent POST, PATCH and GET do not")
    func whichRequestsAreKeyed() async throws {
        let wire = T.Wire([T.ok(T.board(), status: 201)])
        let client = T.client(wire)
        try await T.create(client)
        try await T.create(client)
        try await T.update(client)
        _ = try await T.get(client)
        try await client.cards.close(accountId: T.account, cardNumber: 1)
        let keys = (0..<wire.sent.count).map { wire.header($0, "Idempotency-Key") }
        #expect(T.isMinted(keys[0]), "\(keys[0] ?? "nil") is not a quoted lowercase UUIDv7")
        #expect(T.isMinted(keys[1]))
        #expect(keys[0] != keys[1], "each call mints its own")
        #expect(keys[2] == nil, "a PATCH is not keyed")
        #expect(keys[3] == nil)
        #expect(keys[4] == nil, "CloseCard is an idempotent POST")
    }

    @Test("A caller's key is sent as given, quoted or bare")
    func aCallersKeyIsSentAsGiven() async throws {
        for key in ["\"persisted-1\"", "8c1f2a4e-1b2c-4d5e-8f90-123456789abc"] {
            let wire = T.Wire([T.ok(T.board(), status: 201)])
            try await T.create(T.client(wire), RequestOptions(headers: ["Idempotency-Key": key]))
            #expect(wire.header(0, "Idempotency-Key") == key, "neither quoted nor unquoted")
        }
    }

    @Test("A key no header can carry is refused before sending")
    func badKeysAreRefused() async throws {
        let wire = T.Wire([T.ok()])
        let client = T.client(wire)
        for bad in ["", String(repeating: "a", count: 258), "tab\there", "del\u{7F}", "caf\u{E9}"] {
            await RequestOptionsTests.expectUsage(bad) {
                _ = try await T.get(client, RequestOptions(headers: ["idempotency-key": bad]))
            }
        }
        #expect(wire.sent.isEmpty)
        #expect(IdempotencyKey.isValid(String(repeating: "a", count: 257)))
        #expect(IdempotencyKey.isValid(" !\"\\~"))
        #expect(IdempotencyKey.isValid("x"))
    }

    // MARK: Inertness

    @Test("Against a server that knows nothing of either, only the key is new")
    func inertAgainstTodaysServer() async throws {
        // Today's server: no Fresh-After, no Freshness, no Honored header.
        let wire = T.Wire([T.ok(T.board(), status: 201), T.ok(), T.ok(), T.ok("", status: 503)])
        let client = T.client(wire)
        try await T.create(client)
        try await T.update(client)
        _ = try await T.get(client)
        await #expect(throws: FizzyError.self) { try await T.create(client) }
        #expect(wire.methods == ["POST", "PATCH", "GET", "POST"], "no probe, no retry of a create's 503")
        for i in wire.sent.indices {
            #expect(wire.header(i, "Fresh-After") == nil)
            #expect(wire.header(i, "Cache-Control") == nil)
        }
        #expect(wire.header(1, "Idempotency-Key") == nil && wire.header(2, "Idempotency-Key") == nil)
        #expect(client.freshAfter.tokens() == [])
        #expect(T.support(client) == .notHonoured, "the 2xx without the header said so")
    }

    // MARK: Support, per origin

    @Test("A create is sent once while support is unknown: a 503 is no ambiguity")
    func sentOnceWhileUnknown() async throws {
        let wire = T.Wire([T.ok("{}", status: 503), T.ok(T.board(), status: 201)])
        let client = T.client(wire)
        await #expect(throws: FizzyError.self) { try await T.create(client) }
        #expect(wire.sent.count == 1, "no retry and no probe")
        #expect(T.support(client) == .unknown, "an error without the header says nothing")
    }

    @Test("Any response advertising sets support, shared by every account; one key rides every retry")
    func advertisingSetsSupport() async throws {
        let wire = T.Wire([
            T.ok(#"{"error": "gone"}"#, ["Idempotency-Key-Honored": "?1"], status: 404),
            T.ok("{}", ["Retry-After": "0"], status: 503),
            T.ok("{}", status: 503),
            T.ok(T.board(), status: 201),
        ])
        let client = T.client(wire)
        _ = try? await T.get(client)
        #expect(T.support(client) == .honoured)
        try await T.create(client)
        #expect(wire.sent.count == 4, "the honoured create's 503s were retried")
        let keys = (1...3).map { wire.header($0, "Idempotency-Key") }
        #expect(T.isMinted(keys[0]))
        #expect(keys[0] == keys[1] && keys[1] == keys[2], "one key across the retries: minted once per call")
    }

    @Test("A 2xx without the header withdraws support")
    func a2xxWithdraws() async throws {
        let wire = T.Wire([T.ok(T.board(), ["Idempotency-Key-Honored": "?1"]), T.ok(), T.ok("{}", status: 503)])
        let client = T.client(wire)
        _ = try await T.get(client)
        #expect(T.support(client) == .honoured)
        _ = try await T.get(client)
        #expect(T.support(client) == .notHonoured)
        await #expect(throws: FizzyError.self) { try await T.create(client) }
        #expect(wire.sent.count == 3, "no retry, and no probe once support is known")
    }

    @Test("A revalidated 304 neither withdraws nor fails to set")
    func a304WithdrawsNothing() async throws {
        let wire = T.Wire([
            T.ok(T.board(), ["ETag": "\"e1\"", "Idempotency-Key-Honored": "?1"]),
            T.ok("", ["ETag": "\"e1\""], status: 304),
            T.ok("", ["ETag": "\"e1\"", "Idempotency-Key-Honored": "?1"], status: 304),
        ])
        let client = T.client(wire, enableCache: true)
        _ = try await T.get(client)
        _ = try await T.get(client)
        #expect(T.support(client) == .honoured, "a 304 replays an old response's headers: it withdraws nothing")
        client.httpClient.idempotencySupport.observe(status: 200, honoredHeader: nil)
        #expect(T.support(client) == .notHonoured)
        _ = try await T.get(client)
        #expect(T.support(client) == .honoured, "a 304 that advertises sets it")
    }

    // MARK: The probe

    @Test("A lost response sends one probe with no Fresh-After, key or caller header, then the create's error")
    func oneProbeThenTheCreatesError() async throws {
        let wire = T.Wire { _, request in
            request.httpMethod == "POST"
                ? .fail(.networkConnectionLost)
                : .answer(200, ["Fresh-After": "v1.probe"], #"{"accounts": []}"#)
        }
        let client = T.client(wire)
        try client.freshAfter.absorb("v1.mine")
        do {
            try await T.create(client, RequestOptions(headers: ["X-Trace": "t"]))
            Issue.record("the lost create succeeded")
        } catch let error as FizzyError {
            guard case .network = error else { Issue.record("\(error) is not network"); return }
        }
        #expect(wire.methods == ["POST", "GET"])
        let probe = wire.sent[1]
        #expect(probe.url?.path == "/my/identity.json")
        #expect(probe.value(forHTTPHeaderField: "Fresh-After") == nil, "the probe sends no Fresh-After")
        #expect(probe.value(forHTTPHeaderField: "Idempotency-Key") == nil)
        #expect(probe.value(forHTTPHeaderField: "X-Trace") == nil, "none of the call's options")
        #expect(client.freshAfter.tokens() == ["v1.mine"], "the probe captures nothing but support")
        #expect(T.support(client) == .notHonoured)
    }

    @Test("A lost response probed honoured is resent under the same key")
    func probedHonouredIsResent() async throws {
        let wire = T.Wire([.fail(.timedOut), T.ok("{}", ["Idempotency-Key-Honored": "?1"]), T.ok(T.board(), status: 201)])
        let client = T.client(wire)
        try await T.create(client)
        #expect(wire.methods == ["POST", "GET", "POST"])
        #expect(wire.header(0, "Idempotency-Key") == wire.header(2, "Idempotency-Key"))
        #expect(T.isMinted(wire.header(2, "Idempotency-Key")))
    }

    @Test("A 5xx sends no probe")
    func a5xxSendsNoProbe() async throws {
        let wire = T.Wire([T.ok(#"{"error": "boom"}"#, status: 500), T.ok("{}", status: 502), T.ok("{}", status: 504)])
        let client = T.client(wire)
        for _ in 0..<3 {
            do {
                try await T.create(client)
                Issue.record("the 5xx succeeded")
            } catch let error as FizzyError {
                #expect(error.httpStatusCode != nil, "the create's own failure, unchanged")
            }
        }
        #expect(wire.methods == ["POST", "POST", "POST"])
        #expect(T.support(client) == .unknown)
    }

    @Test("A failure to connect sends no probe")
    func aConnectFailureSendsNoProbe() async throws {
        for code in [URLError.Code.cannotConnectToHost, .cannotFindHost, .notConnectedToInternet, .dnsLookupFailed] {
            let wire = T.Wire([.fail(code)])
            _ = try? await T.create(T.client(wire))
            #expect(wire.sent.count == 1, "\(code): nothing was sent")
        }
    }

    @Test("No probe when the call could not resend")
    func noProbeWhenNoResend() async throws {
        let noRetry = T.Wire([.fail(.networkConnectionLost)])
        _ = try? await T.create(T.client(noRetry, enableRetry: false))
        #expect(noRetry.sent.count == 1, "retries off: no probe")

        let oneShot = T.Wire([.fail(.networkConnectionLost)])
        _ = try? await T.create(
            T.client(oneShot), retry: RetryConfig(maxAttempts: 1, baseDelayMs: 1, backoff: .constant, retryOn: [503]))
        #expect(oneShot.sent.count == 1, "one attempt: no probe")

        let cancelled = T.Wire([.cancel])
        _ = try? await T.create(T.client(cancelled))
        #expect(cancelled.sent.count == 1, "cancelled: no probe")

        let lostInTask = T.Wire([.fail(.networkConnectionLost)])
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try? await T.create(T.client(lostInTask))
        }
        await task.value
        #expect(!lostInTask.methods.contains("GET"), "a cancelled call's lost create sends no probe")

        let timedOut = T.Wire([.fail(.timedOut)])
        _ = try? await T.create(T.client(timedOut))
        #expect(timedOut.methods == ["POST", "GET"], "a timed-out attempt leaves the call its time: it probes")
    }

    @Test("A session operation, declared once, never probes")
    func sessionOperationsNeverProbe() async throws {
        let wire = T.Wire([.fail(.networkConnectionLost)])
        let client = T.client(wire)
        _ = try? await client.cards.requestVoid(
            OperationInfo(service: "Sessions", operation: "CreateSession", resourceType: "session", isMutation: true),
            method: "POST", path: "/session", body: ["email_address": "a@example.com"],
            retryConfig: Metadata.retryConfig(for: "CreateSession"))
        #expect(wire.methods == ["POST"])
    }

    @Test("An app executor is never probed for, and sees support as of build time")
    func appExecutorNeverProbes() async throws {
        let lost = ExecutorTests.AppExecutor { _, _ in throw URLError(.networkConnectionLost) }
        let client = try FizzyClient(executor: lost, userAgent: "t", config: FizzyConfig(enableRetry: true))
        _ = try? await T.create(client)
        #expect(lost.requests.count == 1, "no probe under an app executor")

        let advertising = ExecutorTests.AppExecutor { _, request in
            ExecutorResponse(
                status: 201, headers: ["Content-Type": "application/json", "Idempotency-Key-Honored": "?1"],
                body: Data(T.board().utf8), url: request.url)
        }
        let honoured = try FizzyClient(executor: advertising, userAgent: "t", config: FizzyConfig(enableRetry: true))
        try await T.create(honoured)
        try await T.create(honoured)
        let requests = advertising.requests
        #expect(!requests[0].idempotent)
        #expect(requests[0].retryPolicy.maxAttempts == 1)
        #expect(requests[1].idempotent, "built after an answer advertised")
        #expect(requests[1].retryPolicy.maxAttempts > 1)
        #expect(requests.allSatisfy { !$0.keyedCreate }, "the executor's copy is no keyed create")
    }

    @Test("A wrapped DefaultExecutor never probes")
    func wrappedDefaultExecutorNeverProbes() async throws {
        let wire = T.Wire([.fail(.networkConnectionLost)])
        let inner = DefaultExecutor(
            accessToken: "t", userAgent: "t", config: FizzyConfig(enableRetry: true), transport: wire)
        let client = try FizzyClient(executor: inner, userAgent: "t", config: FizzyConfig(enableRetry: true))
        _ = try? await T.create(client)
        #expect(wire.sent.count == 1)
    }

    @Test("A wrapped DefaultExecutor retries an honoured create's 409 in progress, as an unwrapped client does")
    func wrappedDefaultExecutorRetriesInProgress() async throws {
        let wire = T.Wire([
            T.ok(T.board(), ["Idempotency-Key-Honored": "?1"]),
            T.ok(T.refusal("idempotency_in_progress"), ["Idempotency-Key-Honored": "?1", "Retry-After": "1"], status: 409),
            T.ok(T.board(), ["Idempotency-Key-Honored": "?1"], status: 201),
        ])
        let inner = DefaultExecutor(
            accessToken: "t", userAgent: "t", config: FizzyConfig(enableRetry: true), transport: wire)
        let client = try FizzyClient(executor: inner, userAgent: "t", config: FizzyConfig(enableRetry: true))
        _ = try await T.get(client)
        try await T.create(client)
        #expect(wire.methods == ["GET", "POST", "POST"])
        #expect(wire.header(1, "Idempotency-Key") == wire.header(2, "Idempotency-Key"))
    }

    @Test("An honoured create's 503 waits its Retry-After")
    func a503WaitsItsRetryAfter() async throws {
        let wire = T.Wire([
            T.ok(T.board(), ["Idempotency-Key-Honored": "?1"]),
            T.ok(T.refusal("idempotency_unavailable"), ["Idempotency-Key-Honored": "?1", "Retry-After": "1"], status: 503),
            T.ok(T.board(), ["Idempotency-Key-Honored": "?1"], status: 201),
        ])
        let client = T.client(wire)
        _ = try await T.get(client)
        let start = Date()
        try await T.create(client)
        #expect(Date().timeIntervalSince(start) >= 0.9, "Retry-After was honoured, not the 1 ms backoff")
        #expect(wire.sent.count == 3)
    }

    @Test("A caller's only-if-cached read is cache-only: no capture, no support read, and require fails it")
    func aCallersOnlyIfCachedIsCacheOnly() async throws {
        let wire = T.Wire([T.ok(T.board(), [
            "Fresh-After": "v1.stored", "Freshness": "fresh", "Idempotency-Key-Honored": "?1",
        ])])
        let client = T.client(wire)
        var options = T.require
        options.headers["Cache-Control"] = "only-if-cached"
        do {
            _ = try await T.get(client, options)
            Issue.record("a caller's only-if-cached read passed require")
        } catch let error as NotConfirmedError {
            #expect(error.freshness == .unknown)
        }
        #expect(client.freshAfter.tokens() == [], "a cache's answer is not a new write")
        #expect(T.support(client) == .unknown, "a cache's answer says nothing of the origin")
    }

    // MARK: Refusals

    @Test("idempotency_in_progress is retried after Retry-After; a plain 409 is final")
    func inProgressIsRetried() async throws {
        let wire = T.Wire([
            T.ok(T.board(), ["Idempotency-Key-Honored": "?1"]),
            T.ok(T.refusal("idempotency_in_progress"), ["Idempotency-Key-Honored": "?1", "Retry-After": "1"], status: 409),
            T.ok(T.board(), status: 201),
            T.ok(#"{"error": "Conflict"}"#, ["Idempotency-Key-Honored": "?1"], status: 409),
        ])
        let client = T.client(wire)
        _ = try await T.get(client)
        let start = Date()
        try await T.create(client)
        #expect(Date().timeIntervalSince(start) >= 0.9, "Retry-After was honoured")
        #expect(wire.sent.count == 3)
        #expect(wire.header(1, "Idempotency-Key") == wire.header(2, "Idempotency-Key"))
        do {
            try await T.create(client)
            Issue.record("the 409 succeeded")
        } catch let error as FizzyError {
            #expect(error.httpStatusCode == 409)
        }
        #expect(wire.sent.count == 4)
    }

    @Test("The outcome-unknown refusals carry the key the request sent")
    func outcomeUnknownCarriesTheKey() async throws {
        for (status, code) in [(409, "idempotency_outcome_unknown"), (409, "idempotency_unreplayable"), (410, "idempotency_key_expired")] {
            let wire = T.Wire([T.ok(T.refusal(code), ["Idempotency-Key-Honored": "?1", "X-Request-Id": "r1"], status: status)])
            do {
                try await T.create(T.client(wire))
                Issue.record("\(code) succeeded")
            } catch let error as OutcomeUnknownError {
                #expect(error.idempotencyKey == wire.header(0, "Idempotency-Key"))
                #expect(T.isMinted(error.idempotencyKey))
                #expect(error.httpStatus == status)
                #expect(error.code == "outcome_unknown")
                #expect(error.message == "Idempotency refusal")
                #expect(!error.isRetryable)
                #expect(error.exitCode == 7)
                #expect(error.requestId == "r1")
            }
            #expect(wire.sent.count == 1, "\(code) is never retried")
        }
        // The same status and code to a request with no key is any 409.
        let wire = T.Wire([T.ok(T.refusal("idempotency_outcome_unknown"), status: 409)])
        do {
            try await T.update(T.client(wire))
            Issue.record("the 409 succeeded")
        } catch let error as FizzyError {
            #expect(error.httpStatusCode == 409)
        }
    }

    @Test("A refused minted key is resent once without one, never again")
    func aRefusedMintedKeyIsResentKeyless() async throws {
        let wire = T.Wire([
            T.ok(T.refusal("idempotency_unsupported"), ["Idempotency-Key-Honored": "?1"], status: 400),
            T.ok(T.refusal("idempotency_unsupported"), ["Idempotency-Key-Honored": "?1"], status: 400),
            T.ok(T.board(), status: 201),
        ])
        do {
            try await T.create(T.client(wire))
            Issue.record("the second 400 succeeded")
        } catch let error as FizzyError {
            #expect(error.httpStatusCode == 400, "the resend is never resent itself")
        }
        #expect(wire.sent.count == 2)
        #expect(T.isMinted(wire.header(0, "Idempotency-Key")))
        #expect(wire.header(1, "Idempotency-Key") == nil)
    }

    @Test("A refused caller's key is not resent")
    func aRefusedCallersKeyIsNotResent() async throws {
        let wire = T.Wire([T.ok(T.refusal("idempotency_unsupported"), status: 400), T.ok(T.board(), status: 201)])
        await #expect(throws: FizzyError.self) {
            try await T.create(T.client(wire), RequestOptions(headers: ["Idempotency-Key": "k"]))
        }
        #expect(wire.sent.count == 1)
    }

    @Test("An app executor gets the keyless resend too")
    func appExecutorGetsTheKeylessResend() async throws {
        let refusing = ExecutorTests.AppExecutor { _, request in
            request.header("Idempotency-Key") != nil
                ? ExecutorResponse(
                    status: 400, headers: ["Content-Type": "application/json"],
                    body: Data(T.refusal("idempotency_unsupported").utf8), url: request.url)
                : ExecutorResponse(
                    status: 201, headers: ["Content-Type": "application/json"], body: Data(T.board().utf8), url: request.url)
        }
        let client = try FizzyClient(executor: refusing, userAgent: "t", config: FizzyConfig())
        try await T.create(client)
        let seen = refusing.requests
        #expect(seen.count == 2)
        #expect(seen[0].header("Idempotency-Key") != nil)
        #expect(seen[1].header("Idempotency-Key") == nil)
        #expect(!seen[1].idempotent)
        #expect(seen[1].retryPolicy.maxAttempts == 1)
    }
}

// MARK: - 304s through the store

/// A 304 the ETag store answers reaches the caller as the stored 200 under
/// the 304's own headers: its Freshness and Fresh-After are judged and
/// captured as the server sent them, and nothing the entry kept from the
/// first 200 is read as new.
@Suite("Not-modified consistency")
struct NotModifiedConsistencyTests {
    typealias T = WriteConsistencyTests

    static let first = T.ok(T.board(), ["ETag": "\"e1\"", "Fresh-After": "v1.old", "Freshness": "fresh"])

    static func client(_ notModified: [String: String]) -> (FizzyClient, T.Wire) {
        let wire = T.Wire([first, T.ok("", notModified.merging(["ETag": "\"e1\""]) { $1 }, status: 304)])
        return (T.client(wire, enableCache: true), wire)
    }

    @Test("A require read answered a fresh 304 succeeds")
    func fresh304() async throws {
        let (client, wire) = Self.client(["Freshness": "fresh"])
        _ = try await T.get(client)
        _ = try await T.get(client, T.require)
        #expect(wire.header(1, "If-None-Match") == "\"e1\"")
    }

    @Test("A require read answered a stale 304 fails stale")
    func stale304() async throws {
        let (client, _) = Self.client(["Freshness": "stale"])
        _ = try await T.get(client)
        do {
            _ = try await T.get(client, T.require)
            Issue.record("a stale 304 passed require")
        } catch let error as NotConfirmedError {
            #expect(error == NotConfirmedError(freshness: .stale, httpStatus: 200))
        }
    }

    @Test("A 304 without Freshness is unknown, not the entry's fresh")
    func unknown304() async throws {
        let (client, _) = Self.client([:])
        _ = try await T.get(client)
        do {
            _ = try await T.get(client, T.require)
            Issue.record("the stored 200's Freshness answered for the 304")
        } catch let error as NotConfirmedError {
            #expect(error.freshness == .unknown)
        }
    }

    @Test("An invalid 304 drops nothing, and fails require as unknown")
    func invalid304() async throws {
        let (client, wire) = Self.client(["Freshness": "invalid"])
        _ = try await T.get(client)
        #expect(client.freshAfter.tokens() == ["v1.old"])
        do {
            _ = try await T.get(client, T.require)
            Issue.record("an invalid 304 passed require")
        } catch let error as NotConfirmedError {
            #expect(error.freshness == .unknown)
        }
        #expect(wire.header(1, "Fresh-After") == "v1.old")
        #expect(client.freshAfter.tokens() == ["v1.old"])
    }

    @Test("A 304's token is captured")
    func token304() async throws {
        let (client, _) = Self.client(["Fresh-After": "v1.new"])
        _ = try await T.get(client)
        _ = try await T.get(client)
        #expect(client.freshAfter.tokens() == ["v1.old", "v1.new"])
    }

    @Test("Through a DefaultExecutor with its store")
    func throughADefaultExecutor() async throws {
        let wire = T.Wire([Self.first, T.ok("", ["ETag": "\"e1\"", "Freshness": "stale", "Fresh-After": "v1.new"], status: 304)])
        let executor = DefaultExecutor(
            accessToken: "t", userAgent: "t", config: FizzyConfig(enableCache: true), transport: wire)
        let client = try FizzyClient(executor: executor, userAgent: "t", config: FizzyConfig())
        _ = try await T.get(client)
        do {
            _ = try await T.get(client, T.require)
            Issue.record("a stale 304 passed require through the executor")
        } catch let error as NotConfirmedError {
            #expect(error.freshness == .stale)
        }
        #expect(wire.header(1, "If-None-Match") == "\"e1\"")
        #expect(wire.header(1, "Fresh-After") == "v1.old")
        #expect(client.freshAfter.tokens() == ["v1.old", "v1.new"])
    }

    @Test("observe under require emits only the confirmed network read")
    func observeUnderRequire() async throws {
        let (client, _) = Self.client(["Freshness": "fresh"])
        _ = try await T.get(client)
        var sources: [Observed<Board>.Source] = []
        for try await emission in client.observe(requestOptions: T.require, { options in
            try await T.get(client, options)
        }) { sources.append(emission.source) }
        #expect(sources == [.network])
    }
}
