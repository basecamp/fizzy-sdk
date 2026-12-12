import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
import Fizzy
@testable import FizzySDKCore

/// The request's own Accept, User-Agent and Content-Type go out over whatever the
/// auth strategy wrote, on every send, a retry and a 303 hop included, through the
/// default executor and on the ordinary client alike. Only the credentials
/// (Authorization, Cookie) are the strategy's, and the GET a 303 turns a POST into
/// carries no Content-Type. A real listener on 127.0.0.1 and the shipped transport.
@Suite("Auth strategy headers")
struct AuthStrategyHeaderTests {
    /// Writes the credentials and also the descriptive headers the request carries.
    struct DescribingAuth: AuthStrategy {
        func authenticate(_ request: inout URLRequest) async throws {
            request.setValue("Bearer token", forHTTPHeaderField: "Authorization")
            request.setValue("session_token=auth", forHTTPHeaderField: "Cookie")
            request.setValue("application/xml", forHTTPHeaderField: "Accept")
            request.setValue("strategy/1.0", forHTTPHeaderField: "User-Agent")
            request.setValue("text/plain", forHTTPHeaderField: "Content-Type")
        }
    }

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func next() -> Int { lock.withLock { value += 1; return value } }
    }

    struct Send: Equatable, CustomStringConvertible {
        let line: String
        let headers: [String: [String]]
        var description: String { "\(line) \(headers)" }
    }

    static let names = ["accept", "user-agent", "content-type", "authorization", "cookie"]

    static func send(_ head: String) -> Send {
        let lines = head.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ")
        var headers: [String: [String]] = Dictionary(uniqueKeysWithValues: names.map { ($0, [String]()) })
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].lowercased()
            if names.contains(name) {
                headers[name]!.append(line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
            }
        }
        return Send(line: parts.prefix(2).joined(separator: " "), headers: headers)
    }

    static func sent(_ line: String, contentType: [String]) -> Send {
        Send(line: line, headers: [
            "accept": ["application/json"], "user-agent": ["app/1.0"], "content-type": contentType,
            "authorization": ["Bearer token"], "cookie": ["session_token=auth"],
        ])
    }

    static func client(_ origin: String, throughExecutor: Bool) throws -> FizzyClient {
        let config = FizzyConfig(baseURL: origin)
        if throughExecutor {
            let executor = DefaultExecutor(
                auth: DescribingAuth(), userAgent: "default-executor/1.0", config: config,
                transport: RedirectTests.uncachedTransport())
            return try FizzyClient(executor: executor, userAgent: "app/1.0", config: config)
        }
        return FizzyClient(
            auth: DescribingAuth(), userAgent: "app/1.0", config: config, transport: RedirectTests.uncachedTransport())
    }

    /// A write's redirect is never followed (basecamp-sdk SPEC §13 "Redirect
    /// Handling"): the POST goes once, with the strategy's headers, and its
    /// 303 surfaces as `api`; no GET follows.
    @Test("On a POST answered 303, which is not followed", arguments: [true, false])
    func onAPostAnswered303(throughExecutor: Bool) async throws {
        let api = try RedirectTests.Listener { head in
            head.hasPrefix("POST ") ? RedirectTests.redirect(303, "/999/boards/abc123") : RedirectTests.ok(RedirectTests.board)
        }
        defer { api.stop() }
        await #expect {
            _ = try await Self.client(api.origin, throughExecutor: throughExecutor).boards.create(
                accountId: "999", req: CreateBoardRequest(name: "New"))
        } throws: { error in
            (error as? FizzyError)?.httpStatusCode == 303
        }
        #expect(api.requests.map(Self.send) == [
            Self.sent("POST /999/boards.json", contentType: ["application/json"]),
        ])
    }

    @Test("On an idempotent PATCH answered 503 and its retry", arguments: [true, false])
    func onAPatchAnswered503(throughExecutor: Bool) async throws {
        let count = Counter()
        let api = try RedirectTests.Listener { _ in
            count.next() == 1
                ? "HTTP/1.1 503 Service Unavailable\r\nRetry-After: 0\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                : RedirectTests.ok(RedirectTests.board)
        }
        defer { api.stop() }
        _ = try await Self.client(api.origin, throughExecutor: throughExecutor).boards.update(
            accountId: "999", boardId: "abc123", req: UpdateBoardRequest(name: "Renamed"))
        #expect(api.requests.map(Self.send) == [
            Self.sent("PATCH /999/boards/abc123", contentType: ["application/json"]),
            Self.sent("PATCH /999/boards/abc123", contentType: ["application/json"]),
        ])
    }
}
