#if canImport(Network)
import Foundation
import Network
import Testing
@testable import Fizzy

/// A redirect off the Fizzy origin is refused before anything is sent there, so no
/// credential the auth strategy set — Authorization, Cookie, or a header of the
/// caller's own — can follow it. Two real listeners on 127.0.0.1 and the shipped
/// `URLSessionTransport`, so the redirect is the one URLSession would follow.
@Suite("Redirects")
struct RedirectTests {
    /// A one-shot HTTP/1.1 listener that records each request head it is sent and
    /// answers it with `respond`.
    final class Listener: @unchecked Sendable {
        private let listener: NWListener
        private let queue = DispatchQueue(label: "redirect-tests.listener")
        private let lock = NSLock()
        private var heads: [String] = []
        private let respond: @Sendable (String) -> String

        private var started = false

        var requests: [String] { lock.withLock { heads } }

        /// True once: the first state update to resume the start continuation.
        private func claimStart() -> Bool {
            lock.withLock {
                if started { return false }
                started = true
                return true
            }
        }

        init(respond: @escaping @Sendable (String) -> String) throws {
            listener = try NWListener(using: .tcp, on: .any)
            self.respond = respond
        }

        func start() async throws -> String {
            let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
                listener.stateUpdateHandler = { [weak self, listener] state in
                    guard let self, self.claimStart() else { return }
                    switch state {
                    case .ready:
                        continuation.resume(returning: listener.port!.rawValue)
                    case .failed(let error):
                        continuation.resume(throwing: error)
                    default:
                        self.lock.withLock { self.started = false }
                    }
                }
                listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
                listener.start(queue: queue)
            }
            return "http://127.0.0.1:\(port)"
        }

        func stop() { listener.cancel() }

        private func serve(_ connection: NWConnection, buffer: Data = Data()) {
            if buffer.isEmpty { connection.start(queue: queue) }
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
                guard let self else { return }
                var received = buffer
                if let data { received.append(data) }
                if let head = String(data: received, encoding: .utf8), head.contains("\r\n\r\n") {
                    self.lock.withLock { self.heads.append(head) }
                    let reply = self.respond(head)
                    connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in connection.cancel() })
                } else if isComplete || error != nil {
                    connection.cancel()
                } else {
                    self.serve(connection, buffer: received)
                }
            }
        }
    }

    struct HeaderAuth: AuthStrategy {
        func authenticate(_ request: inout URLRequest) async throws {
            request.setValue("custom-secret", forHTTPHeaderField: "X-Api-Key")
        }
    }

    static let board = #"{"id":"abc123","name":"Board","all_access":true,"created_at":"2026-01-01T00:00:00Z","url":"https://fizzy.do/999/boards/abc123"}"#

    static func ok(_ body: String) -> String {
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
    }

    static func found(_ location: String) -> String {
        "HTTP/1.1 302 Found\r\nLocation: \(location)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
    }

    static let strategies: [(String, any AuthStrategy)] = [
        ("bearer", BearerAuth(tokenProvider: StaticTokenProvider("bearer-secret"))),
        ("cookie", CookieAuth(sessionToken: "session-secret")),
        ("custom", HeaderAuth()),
    ]

    @Test("A redirect off the origin is refused with nothing sent there", arguments: 0..<3)
    func refusesARedirectOffTheOrigin(strategy index: Int) async throws {
        let (name, auth) = Self.strategies[index]
        let foreign = try Listener { _ in Self.ok(Self.board) }
        let foreignOrigin = try await foreign.start()
        defer { foreign.stop() }
        let api = try Listener { _ in Self.found("\(foreignOrigin)/collect?sig=1") }
        let apiOrigin = try await api.start()
        defer { api.stop() }

        let client = FizzyClient(auth: auth, userAgent: "redirect-tests/1.0", config: FizzyConfig(baseURL: apiOrigin))

        var thrown: (any Error)?
        do {
            _ = try await client.boards.get(accountId: "999", boardId: "abc123")
        } catch {
            thrown = error
        }

        #expect(foreign.requests.isEmpty, "\(name): the foreign origin received \(foreign.requests)")
        #expect(api.requests.count == 1, "\(name): a refused redirect is not retried")
        guard case .usage(let message, _)? = thrown as? FizzyError else {
            Issue.record("\(name): expected a usage error, got \(String(describing: thrown))")
            return
        }
        #expect(message.contains(foreignOrigin), "\(name): \(message)")
        #expect(!message.contains("/collect"), "\(name): \(message)")
    }

    @Test("A redirect on the same origin is followed with credentials")
    func followsARedirectOnTheSameOrigin() async throws {
        let api = try Listener { head in
            head.hasPrefix("GET /999/boards/abc123 ") ? Self.found("/999/boards/moved") : Self.ok(Self.board)
        }
        let apiOrigin = try await api.start()
        defer { api.stop() }

        let client = FizzyClient(
            auth: CookieAuth(sessionToken: "session-secret"),
            userAgent: "redirect-tests/1.0",
            config: FizzyConfig(baseURL: apiOrigin)
        )
        let board = try await client.boards.get(accountId: "999", boardId: "abc123")

        #expect(board.id == "abc123")
        let requests = api.requests
        #expect(requests.count == 2)
        #expect(requests.last?.hasPrefix("GET /999/boards/moved ") == true)
        #expect(requests.last?.lowercased().contains("cookie: session_token=session-secret") == true)
    }
}
#endif
