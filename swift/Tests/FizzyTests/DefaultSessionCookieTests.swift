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
    @Test("The SDK's session stores, sends and accepts no cookie, and has no URLCache")
    func defaultSessionConfiguration() {
        let configuration = URLSessionTransport.defaultSession.configuration
        #expect(configuration.httpCookieStorage == nil)
        #expect(configuration.httpShouldSetCookies == false)
        #expect(configuration.httpCookieAcceptPolicy == .never)
        #expect(configuration.urlCache == nil)
    }

    @Test("A shared-store cookie and a server's Set-Cookie never reach the wire")
    func noAmbientCookies() async throws {
        let api = try RedirectTests.Listener { _ in
            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nSet-Cookie: set_by_server=replayed; path=/\r\n"
                + "Content-Length: \(RedirectTests.board.utf8.count)\r\nConnection: close\r\n\r\n\(RedirectTests.board)"
        }
        defer { api.stop() }
        let origin = try #require(URL(string: api.origin))
        let ambient = try #require(HTTPCookie(properties: [
            .name: "ambient_session", .value: "from-the-shared-store", .domain: origin.host ?? "127.0.0.1", .path: "/",
        ]))
        HTTPCookieStorage.shared.setCookie(ambient)
        defer {
            HTTPCookieStorage.shared.deleteCookie(ambient)
            for cookie in HTTPCookieStorage.shared.cookies(for: origin) ?? [] where cookie.name == "set_by_server" {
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
        for head in heads {
            #expect(!head.lowercased().contains("\r\ncookie:"), "no Cookie header: \(head)")
            #expect(head.contains("Bearer bearer-secret"), "the strategy's credential: \(head)")
        }
    }
}
