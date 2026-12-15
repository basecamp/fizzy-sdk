import Foundation
import Testing
import Fizzy
@testable import FizzySDKCore
@testable import FizzySessions
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The seams a caller supplies: a custom `Transport` that follows redirects
/// itself, the credential holders an app prints or dumps, and the header values
/// an auth strategy writes.
@Suite("Caller seams")
struct CallerSeamTests {
    static let secret = "canary-5d1e-credential"
    static let base = "https://app.fizzy.do"

    /// A transport that follows a redirect itself, as `URLSession.shared.data(for:)`
    /// does, and hands back the final answer from another origin. Counts what it
    /// is sent.
    final class SelfFollowing: Transport, @unchecked Sendable {
        let final: String
        private let lock = NSLock()
        private var _sent = 0
        var sent: Int { lock.withLock { _sent } }
        let status: Int
        init(_ final: String = "https://elsewhere.example/path-marker/boards.json?query-marker=1", status: Int = 200) {
            self.final = final
            self.status = status
        }

        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            lock.withLock { _sent += 1 }
            let body = request.url!.path.hasSuffix("/session.json")
                ? #"{"pending_authentication_token":"p"}"# : "[]"
            return (Data(body.utf8), HTTPURLResponse(
                url: URL(string: final)!, statusCode: status, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"])!)
        }
    }

    static func refusedNamingOnlyTheOrigin(_ error: any Error) -> Bool {
        let rendered = "\(error) \(String(reflecting: error))"
        guard case .usage(let message, _) = error as? FizzyError else { return false }
        return message.contains("https://elsewhere.example")
            && !rendered.contains("path-marker") && !rendered.contains("query-marker")
    }

    @Test("A custom transport's answer from another origin is refused, naming only the origin, not retried")
    func customTransportAnswerFromAnotherOriginIsRefused() async throws {
        // A 503 a read would retry: the refusal comes first, so one send.
        let transport = SelfFollowing(status: 503)
        let client = FizzyClient(
            tokenProvider: StaticTokenProvider(Self.secret), userAgent: "test/1.0",
            config: FizzyConfig(baseURL: Self.base, enableRetry: true), transport: transport)
        await #expect { _ = try await client.boards.list(accountId: "1") } throws: { Self.refusedNamingOnlyTheOrigin($0) }
        #expect(transport.sent == 1)
    }

    @Test("A default executor over a self-following transport refuses another origin's answer")
    func defaultExecutorRefusesAnotherOriginsAnswer() async throws {
        let transport = SelfFollowing()
        let client = try FizzyClient(
            executor: DefaultExecutor(tokenProvider: StaticTokenProvider(Self.secret), userAgent: "test/1.0", transport: transport),
            userAgent: "test/1.0", config: FizzyConfig(baseURL: Self.base))
        await #expect { _ = try await client.boards.list(accountId: "1") } throws: { Self.refusedNamingOnlyTheOrigin($0) }
        #expect(transport.sent == 1)
    }

    @Test("A magic-link flow over a self-following transport refuses another origin's answer")
    func magicLinkFlowRefusesAnotherOriginsAnswer() async throws {
        let transport = SelfFollowing()
        let flow = MagicLinkFlow(baseURL: Self.base, userAgent: "test/1.0", transport: transport)
        await #expect { _ = try await flow.start(emailAddress: "a@example.com") } throws: { Self.refusedNamingOnlyTheOrigin($0) }
        #expect(flow.pendingToken == nil)
    }

    @Test("An answer from the request's own origin, spelled differently, is taken")
    func sameOriginAnswerIsTaken() async throws {
        let client = FizzyClient(
            tokenProvider: StaticTokenProvider(Self.secret), userAgent: "test/1.0",
            config: FizzyConfig(baseURL: Self.base), transport: SelfFollowing("https://APP.fizzy.do:443/1/moved.json"))
        _ = try await client.boards.list(accountId: "1")
    }

    // MARK: - Rendering

    struct OpaqueProvider: TokenProvider {
        func accessToken() async throws -> String { CallerSeamTests.secret }
    }

    static func renderings<T>(_ value: T) -> [String] {
        var dumped = ""
        dump(value, to: &dumped)
        var nested = ""
        dump([value], to: &nested)
        return ["\(value)", String(describing: value), String(reflecting: value), dumped, nested, "\([value])"]
    }

    @Test("Credential holders render [REDACTED] in place of the secret")
    func credentialHoldersRenderRedacted() throws {
        let holders: [(String, Any)] = [
            ("StaticTokenProvider", StaticTokenProvider(Self.secret)),
            ("BearerAuth", BearerAuth(tokenProvider: StaticTokenProvider(Self.secret))),
            ("BearerAuth over a custom provider", BearerAuth(tokenProvider: OpaqueProvider())),
            ("CookieAuth", CookieAuth(sessionToken: Self.secret)),
            ("CookieAuth over a provider", CookieAuth(tokenProvider: StaticTokenProvider(Self.secret))),
            ("MagicLinkFlow", MagicLinkFlow.resume(pendingToken: Self.secret, userAgent: "test/1.0")),
            ("the flow's cookie strategy", CookieHeaderAuth(cookie: (MagicLinkFlow.pendingCookie, Self.secret))),
        ]
        for (name, holder) in holders {
            for rendering in Self.renderings(holder) {
                #expect(!rendering.contains(Self.secret), "\(name) rendered its secret: \(rendering)")
                #expect(rendering.contains("[REDACTED]"), "\(name) rendered no [REDACTED]: \(rendering)")
            }
        }
        // Where an app holds the client, the strategy inside it is redacted too.
        let client = FizzyClient(tokenProvider: StaticTokenProvider(Self.secret), userAgent: "test/1.0")
        for rendering in Self.renderings(client) {
            #expect(!rendering.contains(Self.secret), "FizzyClient rendered its secret: \(rendering)")
        }
    }

    @Test("Redacted holders still hand out their credential")
    func redactedHoldersKeepTheirValues() async throws {
        #expect(try await StaticTokenProvider(Self.secret).accessToken() == Self.secret)
        #expect(MagicLinkFlow.resume(pendingToken: Self.secret, userAgent: "test/1.0").pendingToken == Self.secret)
        var request = URLRequest(url: URL(string: Self.base)!)
        try await CookieAuth(sessionToken: Self.secret).authenticate(&request)
        #expect(request.value(forHTTPHeaderField: "Cookie") == "session_token=\(Self.secret)")
        // An empty pending token says nothing secret, and renders as itself.
        #expect(!Self.renderings(MagicLinkFlow(userAgent: "test/1.0")).contains { $0.contains("[REDACTED]") })
    }

    // MARK: - Unsendable credential

    struct HeaderAuth: AuthStrategy {
        let value: String
        func authenticate(_ request: inout URLRequest) async throws {
            request.setValue(value, forHTTPHeaderField: "X-Api-Key")
        }
    }

    final class Counting: Transport, @unchecked Sendable {
        private let lock = NSLock()
        private var _sent = 0
        var sent: Int { lock.withLock { _sent } }
        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            lock.withLock { _sent += 1 }
            return (Data("[]".utf8), HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"])!)
        }
    }

    @Test("A credential header value with CR, LF or NUL is refused before sending, without its value")
    func unsendableCredentialIsRefused() async throws {
        let strategies: [(String, any AuthStrategy)] = [
            ("bearer", BearerAuth(tokenProvider: StaticTokenProvider("\(Self.secret)\r\nX-Injected: 1"))),
            ("cookie", CookieAuth(sessionToken: "\(Self.secret)\nX-Injected: 1")),
            ("custom", HeaderAuth(value: "\(Self.secret)\0")),
        ]
        for (name, auth) in strategies {
            for viaExecutor in [false, true] {
                let transport = Counting()
                let client = viaExecutor
                    ? try FizzyClient(
                        executor: DefaultExecutor(auth: auth, userAgent: "test/1.0", transport: transport),
                        userAgent: "test/1.0", config: FizzyConfig(baseURL: Self.base))
                    : FizzyClient(auth: auth, userAgent: "test/1.0", config: FizzyConfig(baseURL: Self.base), transport: transport)
                await #expect("\(name), executor: \(viaExecutor)") {
                    _ = try await client.boards.list(accountId: "1")
                } throws: { error in
                    guard case .auth(let message, let hint, let requestId) = error as? FizzyError else { return false }
                    return message == "Auth strategy set a header that is not a valid header value"
                        && hint == nil && requestId == nil
                        && !"\(error) \(String(reflecting: error))".contains(Self.secret)
                }
                #expect(transport.sent == 0, "\(name), executor: \(viaExecutor): sent")
            }
        }
    }
}
