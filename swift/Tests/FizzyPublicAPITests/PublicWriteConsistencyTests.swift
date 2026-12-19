import Foundation
import Testing
import Fizzy  // deliberately not @testable: this target sees only the public surface
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// Write consistency as an app writes it (README "Read-your-writes tokens",
// "Idempotency keys"; the port of basecamp-sdk's PublicAPIConsumer
// confirmedRead and keyedCreate): the freshness mode under its own key, the
// jar handle, and the two errors that sit outside the closed FizzyError,
// caught by their own types. Only a module outside Fizzy proves these public.

private final class Answers: Transport, @unchecked Sendable {
    private let lock = NSLock()
    private var _sent: [URLRequest] = []
    let status: Int
    let headers: [String: String]
    let body: String
    init(status: Int, headers: [String: String] = [:], body: String) {
        self.status = status
        self.headers = headers
        self.body = body
    }
    var sent: [URLRequest] { lock.withLock { _sent } }
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        lock.withLock { _sent.append(request) }
        let fields = ["Content-Type": "application/json"].merging(headers) { $1 }
        return (Data(body.utf8), HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: fields)!)
    }
}

private func client(_ transport: Answers) -> FizzyClient {
    FizzyClient(tokenProvider: StaticTokenProvider("token"), userAgent: "public-api-tests", transport: transport)
}

private let board = #"{"id": "1", "name": "B", "all_access": true, "created_at": "2026-01-01T00:00:00Z", "url": "https://app.fizzy.do/999/boards/1"}"#

@Suite("Write consistency, from outside the module")
struct PublicWriteConsistencyTests {
    @Test("A confirmed read: require, the jar handle, NotConfirmedError by its own type")
    func confirmedRead() async throws {
        let wire = Answers(status: 200, headers: ["Freshness": "stale"], body: board)
        let client = client(wire)
        try client.freshAfter.absorb("v1.carried")
        #expect(client.freshAfter.tokens() == ["v1.carried"])
        do {
            _ = try await client.boards.get(
                accountId: "999", boardId: "1", requestOptions: .init().with(FreshnessMode.Key.self, .require))
            Issue.record("a stale read passed require")
        } catch let error as NotConfirmedError {
            let freshness: NotConfirmedError.Freshness = error.freshness
            switch freshness {
            case .stale, .invalid, .unknown: break
            }
            #expect(freshness == .stale)
            #expect(error.httpStatus == 200)
            #expect(!error.isRetryable)
            #expect(error.exitCode == 7)
            #expect(!error.localizedDescription.isEmpty)
        }
        #expect(wire.sent.first?.value(forHTTPHeaderField: "Fresh-After") == "v1.carried")
        client.freshAfter.clear()
        #expect(client.freshAfter.tokens().isEmpty)
        let modes: [FreshnessMode] = [.automatic, .require, .omit]
        #expect(modes.count == 3)
        #expect(NotConfirmedError(freshness: .unknown, httpStatus: 200).freshness.rawValue == "unknown")
    }

    @Test("A keyed create: the app's key as given, OutcomeUnknownError by its own type")
    func keyedCreate() async throws {
        let wire = Answers(
            status: 410, headers: ["Idempotency-Key-Honored": "?1"],
            body: #"{"error": "Expired", "code": "idempotency_key_expired"}"#)
        let key = "\"0190f3c2-7b1e-7000-8000-000000000001\""
        do {
            _ = try await client(wire).cards.create(
                accountId: "999", req: CreateCardRequest(boardId: "1", title: "x"),
                requestOptions: RequestOptions(headers: ["Idempotency-Key": key]))
            Issue.record("the refusal succeeded")
        } catch let error as OutcomeUnknownError {
            #expect(error.idempotencyKey == key)
            #expect(error.httpStatus == 410)
            #expect(!error.isRetryable)
            #expect(error.exitCode == 7)
            #expect(error.code == "outcome_unknown")
            #expect(!error.hint.isEmpty)
            #expect(error.requestId == nil)
        }
        #expect(wire.sent.first?.value(forHTTPHeaderField: "Idempotency-Key") == key)
        _ = OutcomeUnknownError(idempotencyKey: key, httpStatus: 410)
    }
}
