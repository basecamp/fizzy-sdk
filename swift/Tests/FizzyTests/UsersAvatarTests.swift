import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import Fizzy

// UpdateUser carries the avatar as the signed id of an upload, and a body with
// only one of name and avatar sends only that key: a blank name is a 422.
// Mirrors go/pkg/fizzy/users_avatar_test.go.

@Suite("Users: UpdateUser sends only the fields given")
struct UpdateUserBodyTests {
    final class Recorder: Transport, @unchecked Sendable {
        private let lock = NSLock()
        private var _sent: [URLRequest] = []
        var sent: [URLRequest] { lock.withLock { _sent } }

        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            lock.withLock { _sent.append(request) }
            let body = #"{"id":"u1","name":"Kevin","role":"member","active":true,"email_address":"k@example.com","created_at":"2026-01-01T00:00:00Z","url":"https://fizzy.do/999/users/u1","avatar_url":"https://fizzy.do/999/users/u1/avatar"}"#
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (Data(body.utf8), response)
        }
    }

    @Test(arguments: [
        ("avatar alone", UpdateUserRequest(avatar: "signed-123"), ["avatar": "signed-123"]),
        ("name alone", UpdateUserRequest(name: "Kevin"), ["name": "Kevin"]),
        ("both", UpdateUserRequest(avatar: "signed-123", name: "Kevin"), ["avatar": "signed-123", "name": "Kevin"]),
    ])
    func sendsOnlyTheFieldsGiven(_ name: String, _ req: UpdateUserRequest, _ want: [String: String]) async throws {
        let recorder = Recorder()
        let client = FizzyClient(tokenProvider: StaticTokenProvider("t"), userAgent: "users-test/1.0", transport: recorder)
        let user = try await client.users.update(accountId: "999", userId: "u1", req: req)
        #expect(user.id == "u1")
        let sent = try #require(recorder.sent.first)
        #expect(sent.httpMethod == "PATCH")
        #expect(sent.url?.path == "/999/users/u1")
        let body = try #require(sent.httpBody)
        let object = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(Set(object.keys) == Set(want.keys), "\(name): \(String(decoding: body, as: UTF8.self))")
        for (key, value) in want { #expect(object[key] as? String == value, "\(name): \(key)") }
    }
}
