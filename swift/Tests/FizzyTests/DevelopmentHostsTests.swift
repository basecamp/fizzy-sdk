import Foundation
import Testing
import Fizzy
@testable import FizzySDKCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// \`FizzyConfig.developmentHTTPHosts\`: named hosts may use plain HTTP the way
/// localhost may, matched exactly, on any port. It is an HTTPS exemption only:
/// every same-origin check still holds, so a request, Link or redirect to a
/// different listed host is refused, and an https base never steps down to one.
@Suite("Development HTTP hosts")
struct DevelopmentHostsTests {
    typealias Recorder = RequestOptionsTests.Recorder
    typealias AppExecutor = ExecutorTests.AppExecutor

    static let devHost = "fizzy.10.0.1.1.nip.io"
    static let devBase = "http://fizzy.10.0.1.1.nip.io:3006"
    static let storageHost = "storage.fizzy.10.0.1.1.nip.io"
    static let listBoards = DefaultExecutorHardeningTests.listBoards

    static func client(
        base: String, hosts: Set<String>, transport: Recorder, tokens: (any TokenProvider)? = nil
    ) -> FizzyClient {
        FizzyClient(
            tokenProvider: tokens ?? StaticTokenProvider("secret"), userAgent: "test-suite",
            config: FizzyConfig(baseURL: base, enableRetry: false, developmentHTTPHosts: hosts),
            transport: transport)
    }

    static func ok(_ headers: [String: String] = [:]) -> (Data, Int, [String: String]) {
        RequestOptionsTests.ok(RequestOptionsTests.boardList, headers: headers)
    }

    static func sent(_ t: Recorder) -> [String] { t.sent.compactMap { $0.request.url?.absoluteString } }

    /// Runs \`body\`, expecting \`FizzyError.usage\`; answers its message.
    static func usage(_ label: String, _ body: () async throws -> Void) async -> String {
        do {
            try await body()
            Issue.record("expected usage for \(label)")
        } catch FizzyError.usage(let message, _) {
            return message
        } catch {
            Issue.record("expected usage for \(label), got \(error)")
        }
        return ""
    }

    // MARK: - Base URL

    @Test("A listed http base constructs and sends, with its credential, to that origin")
    func listedHTTPBaseSends() async throws {
        let t = Recorder { _, _ in Self.ok() }
        _ = try await Self.client(base: Self.devBase, hosts: [Self.devHost], transport: t).boards.list(accountId: "999")
        #expect(Self.sent(t) == ["\(Self.devBase)/999/boards.json"])
        #expect(t.sent.first?.request.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
    }

    /// The check every initializer and every request runs. The trapping
    /// initializers can't be observed in-process; the conformance runner's
    /// crash probe covers them.
    @Test("The HTTPS check honors the list exactly: any port, any case, no subdomain, no parent")
    func secureTransportHonorsTheListExactly() {
        func refused(_ url: String, _ hosts: Set<String>) -> Bool {
            let config = FizzyConfig(developmentHTTPHosts: hosts)
            return (try? HTTPClient.requireSecureTransport(
                URL(string: url)!, developmentHosts: config.developmentHTTPHosts)) == nil
        }
        // Listed: any port, any case on either side.
        #expect(!refused(Self.devBase, [Self.devHost]))
        #expect(!refused("http://fizzy.10.0.1.1.nip.io", [Self.devHost]))
        #expect(!refused("http://Fizzy.10.0.1.1.NIP.io:9999", [Self.devHost]))
        #expect(!refused(Self.devBase, ["FIZZY.10.0.1.1.NIP.IO"]))
        #expect(!refused("http://192.168.1.5:3006", ["192.168.1.5"]))
        // Unlisted, another host, a subdomain or a parent of a listed host.
        #expect(refused(Self.devBase, []))
        #expect(refused("http://evil.example.com", [Self.devHost]))
        #expect(refused("http://\(Self.storageHost):3006", [Self.devHost]))
        #expect(refused("http://10.0.1.1.nip.io:3006", [Self.devHost]))
        // The host the dialing parser reads: userinfo naming the listed host does not match.
        #expect(refused("http://\(Self.devHost)@evil.example.com/", [Self.devHost]))
        // HTTP(S) only.
        #expect(refused("ws://\(Self.devHost):3006", [Self.devHost]))
        // Localhost and allowInsecure unchanged.
        #expect(!refused("http://localhost:3000", []))
        #expect((try? HTTPClient.requireSecureTransport(URL(string: "http://evil.example.com")!, allowInsecure: true)) != nil)
    }

    @Test("The executor initializer throws usage for an unlisted http base")
    func executorInitRefusesUnlistedHTTPBase() async {
        let app = AppExecutor { _, _ in ExecutorTests.ok(RequestOptionsTests.boardList) }
        for (base, hosts) in [("http://evil.example.com", [Self.devHost]), (Self.devBase, []),
                              ("http://\(Self.storageHost):3006", [Self.devHost])] {
            let message = await Self.usage(base) {
                _ = try FizzyClient(
                    executor: app, userAgent: "test-suite",
                    config: FizzyConfig(baseURL: base, developmentHTTPHosts: Set(hosts)))
            }
            #expect(message.contains("requires HTTPS"), "\(base): \(message)")
        }
    }

    @Test("An executor client on a listed http base sends through a DefaultExecutor listing it too")
    func executorClientOnListedBaseSends() async throws {
        let t = Recorder { _, _ in Self.ok() }
        let config = FizzyConfig(baseURL: Self.devBase, enableRetry: false, developmentHTTPHosts: [Self.devHost])
        let inner = DefaultExecutor(accessToken: "secret", userAgent: "test-suite", config: config, transport: t)
        let client = try FizzyClient(executor: inner, userAgent: "test-suite", config: config)
        _ = try await client.boards.list(accountId: "999")
        #expect(Self.sent(t) == ["\(Self.devBase)/999/boards.json"])
        #expect(t.sent.first?.request.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
    }

    /// The default executor's guard reads its own configuration: one built
    /// without the host sends no credential over plain HTTP to it, even under a
    /// client that lists it.
    @Test("A DefaultExecutor not listing the host refuses plain HTTP to it")
    func defaultExecutorWithoutTheHostRefuses() async throws {
        let t = Recorder { _, _ in Self.ok() }
        let tokens = DefaultExecutorHardeningTests.CountingTokens()
        let inner = DefaultExecutor(
            tokenProvider: tokens, userAgent: "test-suite",
            config: FizzyConfig(baseURL: Self.devBase, enableRetry: false), transport: t)
        let client = try FizzyClient(
            executor: inner, userAgent: "test-suite",
            config: FizzyConfig(baseURL: Self.devBase, developmentHTTPHosts: [Self.devHost]))
        let message = await Self.usage("unlisted executor") { _ = try await client.boards.list(accountId: "999") }
        #expect(message.contains("requires HTTPS"), "\(message)")
        #expect(t.sent.isEmpty)
        #expect(tokens.calls == 0)
    }

    // MARK: - Entries

    @Test("Malformed entries are refused", arguments: [
        "", "*", "*.nip.io", "http://fizzy.10.0.1.1.nip.io", "fizzy.10.0.1.1.nip.io:3006",
        "fizzy.10.0.1.1.nip.io/path", "user@fizzy.10.0.1.1.nip.io", "fizzy.10.0.1.1.nip.io?q",
        "fizzy.10.0.1.1.nip.io#f", "[::1]", "::1", "a b", "fizzy.10.0.1.1.nip.io\\x", "fizzy.test\u{7F}",
    ])
    func malformedEntriesAreRefused(entry: String) {
        #expect(FizzyConfig.developmentHostRefusal(entry) != nil, "accepted \"\(entry)\"")
    }

    @Test("Bare hosts are accepted", arguments: [devHost, "FIZZY.10.0.1.1.NIP.IO", "192.168.1.5", "dev.test"])
    func bareHostsAreAccepted(entry: String) {
        #expect(FizzyConfig.developmentHostRefusal(entry) == nil, "refused \"\(entry)\"")
    }

    @Test("Entries are stored lowercased and survive withUserAgent; the default is empty")
    func entriesAreStoredLowercased() {
        let config = FizzyConfig(developmentHTTPHosts: ["Dev.Test"])
        #expect(config.developmentHTTPHosts == ["dev.test"])
        #expect(config.withUserAgent("x").developmentHTTPHosts == ["dev.test"])
        #expect(FizzyConfig().developmentHTTPHosts.isEmpty)
    }

    // MARK: - Same-origin still applies

    @Test("A request to another listed host is refused before a credential is fetched")
    func requestToAnotherListedHostIsRefused() async {
        let t = Recorder { _, _ in Self.ok() }
        let tokens = DefaultExecutorHardeningTests.CountingTokens()
        let inner = DefaultExecutor(
            tokenProvider: tokens, userAgent: "test-suite",
            config: FizzyConfig(baseURL: Self.devBase, developmentHTTPHosts: [Self.devHost, Self.storageHost]),
            transport: t)
        let message = await Self.usage("another listed host") {
            _ = try await inner.execute(DefaultExecutorHardeningTests.request("http://\(Self.storageHost):3006/999/boards/1"))
        }
        #expect(message.contains("not the configured base URL's origin"), "\(message)")
        #expect(t.sent.isEmpty)
        #expect(tokens.calls == 0)
    }

    @Test("A request on the listed base origin is sent; the same host on another port is not")
    func requestOnTheListedBaseOrigin() async throws {
        let t = Recorder { _, _ in Self.ok() }
        let inner = DefaultExecutor(
            accessToken: "secret", userAgent: "test-suite",
            config: FizzyConfig(baseURL: Self.devBase, developmentHTTPHosts: [Self.devHost]), transport: t)
        _ = try await inner.execute(DefaultExecutorHardeningTests.request("\(Self.devBase)/999/boards/1"))
        #expect(Self.sent(t) == ["\(Self.devBase)/999/boards/1"])
        let message = await Self.usage("another port") {
            _ = try await inner.execute(DefaultExecutorHardeningTests.request("http://\(Self.devHost):3007/999/boards/1"))
        }
        #expect(message.contains("not the configured base URL's origin"), "\(message)")
        #expect(t.sent.count == 1)
    }

    /// An https client listing a host gains nothing toward it: plain HTTP to a
    /// listed host is not its origin.
    @Test("An https base refuses a request down to a listed http host")
    func httpsBaseRefusesHTTPToListedHost() async {
        let t = Recorder { _, _ in Self.ok() }
        let inner = DefaultExecutor(
            accessToken: "secret", userAgent: "test-suite",
            config: FizzyConfig(developmentHTTPHosts: [Self.devHost]), transport: t)
        let message = await Self.usage("downgrade") {
            _ = try await inner.execute(DefaultExecutorHardeningTests.request("\(Self.devBase)/999/boards/1"))
        }
        #expect(message.contains("not the configured base URL's origin"), "\(message)")
        #expect(t.sent.isEmpty)
    }

    // MARK: - Pagination

    @Test("A same-origin http Link on a listed base is followed")
    func sameOriginLinkIsFollowed() async throws {
        let t = Recorder { n, _ in
            Self.ok(n == 1 ? ["Link": "<\(Self.devBase)/999/boards.json?page=2>; rel=\"next\""] : [:])
        }
        let boards = try await Self.client(base: Self.devBase, hosts: [Self.devHost], transport: t)
            .boards.list(accountId: "999")
        #expect(boards.count == 2)
        #expect(Self.sent(t) == ["\(Self.devBase)/999/boards.json", "\(Self.devBase)/999/boards.json?page=2"])
    }

    @Test("A Link to another listed host is not followed")
    func linkToAnotherListedHostIsNotFollowed() async {
        let t = Recorder { _, _ in
            Self.ok(["Link": "<http://\(Self.storageHost):3006/999/boards.json?page=2>; rel=\"next\""])
        }
        let client = Self.client(base: Self.devBase, hosts: [Self.devHost, Self.storageHost], transport: t)
        do {
            let boards = try await client.boards.list(accountId: "999")
            Issue.record("a Link to another listed host must be refused, got \(boards.count) boards")
        } catch FizzyError.api(let message, _, _, _, _) {
            #expect(message.contains("different origin"), "\(message)")
        } catch {
            Issue.record("expected the cross-origin refusal, got \(error)")
        }
        #expect(Self.sent(t) == ["\(Self.devBase)/999/boards.json"])
    }

    @Test("A continuation on another listed host is refused before anything is sent")
    func continuationOnAnotherListedHostIsRefused() async {
        let t = Recorder { _, _ in Self.ok() }
        let client = Self.client(base: Self.devBase, hosts: [Self.devHost, Self.storageHost], transport: t)
        let message = await Self.usage("continuation") {
            _ = try await client.boards.listPage(
                accountId: "999", continuation: "http://\(Self.storageHost):3006/999/boards.json?page=2")
        }
        #expect(message.contains("different origin"), "\(message)")
        #expect(t.sent.isEmpty)
    }

    @Test("An https base never follows a Link down to a listed http host")
    func httpsLinkDownToListedHostIsNotFollowed() async {
        let t = Recorder { _, _ in Self.ok(["Link": "<\(Self.devBase)/999/boards.json?page=2>; rel=\"next\""]) }
        let client = Self.client(base: FizzyConfig.defaultBaseURL, hosts: [Self.devHost], transport: t)
        do {
            _ = try await client.boards.list(accountId: "999")
            Issue.record("a Link down to http must be refused")
        } catch FizzyError.api(let message, _, _, _, _) {
            #expect(message.contains("different origin"), "\(message)")
        } catch {
            Issue.record("expected the cross-origin refusal, got \(error)")
        }
        #expect(Self.sent(t) == ["https://app.fizzy.do/999/boards.json"])
    }

    // MARK: - Redirects

    @Test("A redirect to another listed host, or down from https to a listed host, is refused", arguments: [
        (devBase, "http://storage.fizzy.10.0.1.1.nip.io:3006/999/boards.json"),
        ("https://app.fizzy.do", "http://fizzy.10.0.1.1.nip.io:3006/999/boards.json"),
    ])
    func redirectToListedHostIsRefused(base: String, location: String) async {
        let t = Recorder { _, _ in (Data(), 302, ["Location": location]) }
        let client = Self.client(base: base, hosts: [Self.devHost, Self.storageHost], transport: t)
        let message = await Self.usage(location) { _ = try await client.boards.get(accountId: "999", boardId: "1") }
        #expect(message.contains("Redirect off the Fizzy origin"), "\(message)")
        #expect(t.sent.count == 1)
    }

    // MARK: - Magic link sign-in

    @Test("A magic-link flow on a listed http base signs in there")
    func magicLinkFlowOnListedBase() async throws {
        let transport = ScriptedMagicLinkTransport(.init(status: 201, body: #"{"pending_authentication_token":"p"}"#))
        let flow = MagicLinkFlow(
            baseURL: Self.devBase, userAgent: "test/1.0", developmentHTTPHosts: [Self.devHost], transport: transport)
        try await flow.start(emailAddress: "jane@example.com")
        #expect(transport.request(0).url?.absoluteString == "\(Self.devBase)/session.json")
        #expect(flow.pendingToken == "p")
    }

    @Test("A resumed magic-link flow keeps its development hosts")
    func resumedMagicLinkFlowKeepsTheHosts() async throws {
        let transport = ScriptedMagicLinkTransport(
            .init(status: 200, body: #"{"session_token":"s","requires_signup_completion":false}"#))
        let flow = MagicLinkFlow.resume(
            pendingToken: "p", baseURL: Self.devBase, userAgent: "test/1.0",
            developmentHTTPHosts: [Self.devHost], transport: transport)
        let session = try await flow.redeem(code: "123456")
        #expect(session.sessionToken == "s")
        #expect(transport.request(0).url?.absoluteString == "\(Self.devBase)/session/magic_link.json")
    }

    @Test("A magic-link flow on an executor sends to a listed http base, and refuses an unlisted one")
    func magicLinkFlowOnExecutor() async throws {
        let app = AppExecutor { _, _ in
            ExecutorTests.ok(Data(#"{"pending_authentication_token":"p"}"#.utf8), status: 201)
        }
        try await MagicLinkFlow(
            baseURL: Self.devBase, userAgent: "test/1.0", developmentHTTPHosts: [Self.devHost], executor: app
        ).start(emailAddress: "jane@example.com")
        #expect(app.requests.map(\.url.absoluteString) == ["\(Self.devBase)/session.json"])

        for (base, hosts) in [(Self.devBase, Set<String>()), ("http://\(Self.storageHost):3006", [Self.devHost])] {
            let message = await Self.usage(base) {
                try await MagicLinkFlow(baseURL: base, userAgent: "test/1.0", developmentHTTPHosts: hosts, executor: app)
                    .start(emailAddress: "jane@example.com")
            }
            #expect(message.contains("requires HTTPS"), "\(base): \(message)")
        }
        #expect(app.requests.count == 1)
    }
}
