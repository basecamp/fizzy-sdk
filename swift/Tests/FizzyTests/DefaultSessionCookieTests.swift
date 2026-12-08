import Foundation
import Testing
import Fizzy
@testable import FizzySDKCore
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
        let seen = try await sendTwice(transport: nil)

        for index in 0..<2 {
            #expect(!seen.cookieSent[index], "request \(index + 1) carried a Cookie header")
            #expect(seen.bearerSent[index], "request \(index + 1) lacked the strategy's credential")
        }
        #expect(!seen.serverCookieStored, "the server's Set-Cookie reached the shared store")
    }

    @Test("Control: the same fixture over URLSession.shared does send the shared-store cookie")
    func sharedSessionSendsTheAmbientCookie() async throws {
        let seen = try await sendTwice(transport: URLSessionTransport(session: .shared))

        #expect(seen.ambientSent[0], "the fixture's cookie is not eligible for the listener, so the test above proves nothing")
    }

    /// Two board reads over `transport` (the default when nil) against a
    /// loopback listener whose answer sets a cookie, with a cookie of the
    /// test's own planted in `HTTPCookieStorage.shared` for its host. Reports
    /// header presence only, computed here: `#expect` would otherwise capture
    /// a request head, values and all, into its failure diagnostics.
    private func sendTwice(transport: (any Transport)?) async throws
        -> (cookieSent: [Bool], ambientSent: [Bool], bearerSent: [Bool], serverCookieStored: Bool)
    {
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
            config: FizzyConfig(baseURL: api.origin),
            transport: transport
        )

        _ = try await client.boards.get(accountId: "999", boardId: "abc123")
        _ = try await client.boards.get(accountId: "999", boardId: "abc123")

        let heads = api.requests
        try #require(heads.count == 2)
        let stored = HTTPCookieStorage.shared.cookies(for: origin)?.contains { $0.name == serverName } == true
        return (
            heads.map { $0.lowercased().contains("\r\ncookie:") },
            heads.map { $0.contains("\(ambientName)=") },
            heads.map { $0.contains("Bearer bearer-secret") },
            stored
        )
    }
}
