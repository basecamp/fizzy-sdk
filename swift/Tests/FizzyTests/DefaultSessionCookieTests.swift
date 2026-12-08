import Foundation
import Testing
@testable import Fizzy
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// `URLSessionTransport()` sends over the SDK's own session, which has no
/// cookie store: a cookie an app (or a web view) left in
/// `HTTPCookieStorage.shared` for the API's host never rides beside the auth
/// strategy's credential, and a `Set-Cookie` the API answers is not replayed
/// on the next request. Asserted on the wire, against a loopback listener.
@Suite("The default transport keeps cookie stores out", .serialized)
struct DefaultSessionCookieTests {
    @Test("The SDK's session stores, sends and accepts no cookie, and has no credential storage or URLCache")
    func defaultSessionConfiguration() {
        let configuration = URLSessionTransport.defaultSession.configuration
        #expect(configuration.httpCookieStorage == nil)
        #expect(configuration.urlCredentialStorage == nil)
        #expect(configuration.httpShouldSetCookies == false)
        #expect(configuration.httpCookieAcceptPolicy == .never)
        #expect(configuration.urlCache == nil)
    }

    @Test("A shared-store cookie and a server's Set-Cookie never reach the wire")
    func noAmbientCookies() async throws {
        // Names of this test's own, so cleanup touches no other cookie on the
        // loopback host (cookies ignore the port).
        let ambientName = "ambient_\(UUID().uuidString.prefix(8))"
        let serverName = "set_by_server_\(UUID().uuidString.prefix(8))"
        let api = try RedirectTests.Listener { _ in
            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nSet-Cookie: \(serverName)=replayed; path=/\r\n"
                + "Content-Length: \(RedirectTests.board.utf8.count)\r\nConnection: close\r\n\r\n\(RedirectTests.board)"
        }
        defer { api.stop() }
        let origin = try #require(URL(string: api.origin))
        let ambient = try #require(HTTPCookie(properties: [
            .name: ambientName, .value: "from-the-shared-store", .domain: origin.host ?? "127.0.0.1", .path: "/",
        ]))
        HTTPCookieStorage.shared.setCookie(ambient)
        defer {
            HTTPCookieStorage.shared.deleteCookie(ambient)
            for cookie in HTTPCookieStorage.shared.cookies(for: origin) ?? [] where cookie.name == serverName {
                HTTPCookieStorage.shared.deleteCookie(cookie)
            }
        }
        let client = FizzyClient(
            auth: BearerAuth(tokenProvider: StaticTokenProvider("bearer-secret")),
            userAgent: "cookie-tests/1.0",
            config: FizzyConfig(baseURL: api.origin)
        )

        _ = try await client.boards.get(accountId: "999", boardId: "abc123")
        _ = try await client.boards.get(accountId: "999", boardId: "abc123")

        let heads = api.requests
        try #require(heads.count == 2)
        // Header presence only: a failure names no cookie or credential value.
        // Computed first: #expect would otherwise capture the head itself
        // into its failure diagnostics.
        for (index, head) in heads.enumerated() {
            let carriesCookie = head.lowercased().contains("\r\ncookie:")
            let carriesBearer = head.contains("Bearer bearer-secret")
            #expect(!carriesCookie, "request \(index + 1) carried a Cookie header")
            #expect(carriesBearer, "request \(index + 1) lacked the strategy's credential")
        }
        #expect(HTTPCookieStorage.shared.cookies(for: origin)?.contains { $0.name == serverName } != true,
                "the server's Set-Cookie reached the shared store")
    }
}
