import Foundation
import Testing
import Fizzy
@testable import FizzySDKCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The ETag cache answers each identity from its own entries: an entry is
/// keyed by the URL and every credential the SDK sees on the request when
/// it builds it (Authorization, Cookie and any other header the client's auth
/// strategy set), as Go's cache keys by URL and
/// credential hash. One
/// cache-enabled client or default executor reused across two credentials
/// never sends one identity's validator for the other, and never answers one
/// identity's 304 with the other's body.
@Suite("ETag cache identity")
struct CacheIdentityTests {
    typealias Recorder = RequestOptionsTests.Recorder

    /// A token provider the test switches between identities.
    final class Switchable: TokenProvider, @unchecked Sendable {
        private let lock = NSLock()
        private var token: String
        init(_ token: String) { self.token = token }
        func set(_ token: String) { lock.withLock { self.token = token } }
        func accessToken() async throws -> String { lock.withLock { token } }
    }

    static func board(named name: String) -> Data {
        Data(#"{"id": "1", "name": "\#(name)", "all_access": true, "created_at": "2026-01-01T00:00:00Z", "url": "https://fizzy.do/999/boards/1"}"#.utf8)
    }

    /// One ETag for every identity's body, as the review's case has it: the
    /// server answers that validator with 304 whoever sends it, so only the
    /// SDK's keying keeps one identity's body from the other.
    static func server(onRequest: @escaping @Sendable (Int) -> Void = { _ in }, failFirst: Bool = false) -> Recorder {
        Recorder { n, request in
            onRequest(n)
            if failFirst, n == 2 { return RequestOptionsTests.ok(Data(), status: 503) }
            if request.value(forHTTPHeaderField: "If-None-Match") == "\"same\"" {
                return RequestOptionsTests.ok(Data(), status: 304, headers: ["ETag": "\"same\""])
            }
            let name = request.value(forHTTPHeaderField: "Authorization") == "Bearer token-a" ? "A" : "B"
            return RequestOptionsTests.ok(board(named: name), headers: ["ETag": "\"same\""])
        }
    }

    static func boards(_ token: Switchable, _ t: Recorder, viaDefaultExecutor: Bool) throws -> BoardsService {
        let config = FizzyConfig(enableRetry: true, enableCache: true)
        if viaDefaultExecutor {
            let inner = DefaultExecutor(tokenProvider: token, userAgent: "test-suite", config: config, transport: t)
            return try FizzyClient(executor: inner, userAgent: "test-suite").boards
        }
        return FizzyClient(tokenProvider: token, userAgent: "test-suite", config: config, transport: t).boards
    }

    static func get(_ boards: BoardsService) async throws -> Board {
        try await boards.request(
            OperationInfo(service: "Boards", operation: "GetBoard", resourceType: "board", isMutation: false),
            method: "GET", path: "/999/boards/1", retryConfig: RequestOptionsTests.fastRetry)
    }

    @Test("Each identity revalidates only its own entry", arguments: [false, true])
    func eachIdentityRevalidatesOnlyItsOwnEntry(viaDefaultExecutor: Bool) async throws {
        let token = Switchable("token-a")
        let t = Self.server()
        let boards = try Self.boards(token, t, viaDefaultExecutor: viaDefaultExecutor)

        #expect(try await Self.get(boards).name == "A")
        token.set("token-b")
        let asB = try await Self.get(boards)
        #expect(t.sent[1].request.value(forHTTPHeaderField: "If-None-Match") == nil,
                "the second identity sends no validator from the first's entry")
        #expect(asB.name == "B", "the second identity gets its own body")

        // Keyed, not merely switched off: each identity still revalidates its own.
        token.set("token-a")
        #expect(try await Self.get(boards).name == "A")
        #expect(t.sent[2].request.value(forHTTPHeaderField: "If-None-Match") == "\"same\"")
        token.set("token-b")
        #expect(try await Self.get(boards).name == "B")
        #expect(t.sent[3].request.value(forHTTPHeaderField: "If-None-Match") == "\"same\"")
        #expect(t.sent.count == 4)
    }

    @Test("A retry re-authenticated as another identity carries no validator from the first", arguments: [false, true])
    func aRetryAsAnotherIdentityCarriesNoValidator(viaDefaultExecutor: Bool) async throws {
        let token = Switchable("token-a")
        // Request 2 (identity A's revalidation) answers 503; the retry
        // re-authenticates after the token has moved to B.
        let t = Self.server(onRequest: { n in if n == 2 { token.set("token-b") } }, failFirst: true)
        let boards = try Self.boards(token, t, viaDefaultExecutor: viaDefaultExecutor)

        #expect(try await Self.get(boards).name == "A")
        let retried = try await Self.get(boards)
        #expect(t.sent.count == 3)
        #expect(t.sent[1].request.value(forHTTPHeaderField: "If-None-Match") == "\"same\"", "A revalidates its own entry")
        #expect(t.sent[2].request.value(forHTTPHeaderField: "Authorization") == "Bearer token-b")
        #expect(t.sent[2].request.value(forHTTPHeaderField: "If-None-Match") == nil,
                "the retry as B sends no validator from A's entry")
        #expect(retried.name == "B")
    }

    @Test("A cookie session keys the cache by its Cookie")
    func aCookieSessionKeysTheCacheByItsCookie() async throws {
        struct SessionCookie: AuthStrategy {
            let token: Switchable
            func authenticate(_ request: inout URLRequest) async throws {
                request.setValue("session_token=\(try await token.accessToken())", forHTTPHeaderField: "Cookie")
            }
        }
        let token = Switchable("a")
        let t = Recorder { _, request in
            if request.value(forHTTPHeaderField: "If-None-Match") == "\"same\"" {
                return RequestOptionsTests.ok(Data(), status: 304, headers: ["ETag": "\"same\""])
            }
            let name = request.value(forHTTPHeaderField: "Cookie") == "session_token=a" ? "A" : "B"
            return RequestOptionsTests.ok(Self.board(named: name), headers: ["ETag": "\"same\""])
        }
        let boards = RequestOptionsTests.client(t, auth: SessionCookie(token: token), enableCache: true).boards
        #expect(try await Self.get(boards).name == "A")
        token.set("b")
        #expect(try await Self.get(boards).name == "B")
        #expect(t.sent[1].request.value(forHTTPHeaderField: "If-None-Match") == nil)
    }
}
