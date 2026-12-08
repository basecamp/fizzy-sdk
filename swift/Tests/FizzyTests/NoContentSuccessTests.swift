import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
import Fizzy
@testable import FizzySDKCore
@testable import FizzyGenerator

// x-fizzy-no-content-success (spec/fizzy-traits.smithy): an operation that may
// also succeed with 204 No Content and no body returns an optional result,
// present on a 200 and nil on a 204. UpdateBoard is the one today: Fizzy
// answers 204 when the update removes the caller's own access to the board.

private final class StatusTransport: Transport, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var requests: [URLRequest] = []
    let status: Int
    let body: Data

    init(status: Int, body: Data) {
        self.status = status
        self.body = body
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        lock.withLock { requests.append(request) }
        let headers = body.isEmpty ? [:] : ["Content-Type": "application/json"]
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!
        return (body, response)
    }
}

private func client(_ transport: StatusTransport) -> FizzyClient {
    FizzyClient(
        tokenProvider: StaticTokenProvider("token"),
        userAgent: "test/1.0",
        config: FizzyConfig(baseURL: "https://fizzy.do", enableRetry: false),
        transport: transport
    )
}

private let boardJSON = Data(#"{"id": "42", "name": "Renamed", "all_access": false, "created_at": "2026-01-01T00:00:00Z", "url": "https://fizzy.do/999/boards/42"}"#.utf8)

@Suite("UpdateBoard no-content success")
struct UpdateBoardNoContentTests {
    @Test("UpdateBoard answering 200 returns the decoded board")
    func okReturnsBoard() async throws {
        let transport = StatusTransport(status: 200, body: boardJSON)

        let board = try await client(transport).boards.update(
            accountId: "999", boardId: "42", req: UpdateBoardRequest(name: "Renamed"))

        let decoded = try #require(board)
        #expect(decoded.id == "42")
        #expect(decoded.name == "Renamed")
        #expect(decoded.allAccess == false)
        #expect(transport.requests.count == 1)
        #expect(transport.requests.first?.httpMethod == "PATCH")
    }

    @Test("UpdateBoard answering 204 with an empty body returns nil and no error")
    func noContentReturnsNil() async throws {
        let transport = StatusTransport(status: 204, body: Data())

        let board = try await client(transport).boards.update(
            accountId: "999", boardId: "42", req: UpdateBoardRequest(allAccess: false, userIds: ["7"]))

        #expect(board == nil)
        #expect(transport.requests.count == 1)
        let sent = try #require(transport.requests.first?.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: sent) as? [String: Any])
        #expect(body["all_access"] as? Bool == false)
        #expect(body["user_ids"] as? [String] == ["7"])
    }

    @Test("UpdateBoard answering 200 with an empty body is a decoding error, not nil")
    func emptyOkStillFails() async throws {
        let transport = StatusTransport(status: 200, body: Data())

        await #expect(throws: (any Error).self) {
            _ = try await client(transport).boards.update(
                accountId: "999", boardId: "42", req: UpdateBoardRequest(name: "Renamed"))
        }
    }

    @Test("A fake can answer UpdateBoard with no board")
    func fakeAnswersNil() async throws {
        struct Fake: BoardsServiceProtocol, FizzyFake {
            func update(
                accountId: String, boardId: String, req: UpdateBoardRequest, requestOptions: RequestOptions
            ) async throws -> Board? { nil }
        }
        let boards: any BoardsServiceProtocol = Fake()
        #expect(try await boards.update(accountId: "999", boardId: "42", req: UpdateBoardRequest(allAccess: false)) == nil)
    }
}

// MARK: - Generator

private func thingOp(
    _ operationId: String, method: String, httpMethod: String = "PATCH", noContentWhen: String? = nil,
    returnsArray: Bool = false, returnsVoid: Bool = false, paginated: Bool = false
) -> ParsedOperation {
    ParsedOperation(
        operationId: operationId, methodName: method, httpMethod: httpMethod,
        path: "/{accountId}/widgets/{widgetId}", description: "", tag: "Widgets",
        pathParams: [
            PathParam(name: "accountId", swiftType: "String", description: nil),
            PathParam(name: "widgetId", swiftType: "String", description: nil),
        ],
        queryParams: [], bodySchemaRef: nil, bodyProperties: [], bodyRequired: false,
        bodyContentType: nil, responseSchemaRef: returnsVoid ? nil : "Widget", returnsArray: returnsArray,
        returnsVoid: returnsVoid, isMutation: httpMethod != "GET", resourceType: "widget",
        hasPagination: paginated, noContentWhen: noContentWhen)
}

nonisolated(unsafe) private let widgetSchemas: [String: Any] = [
    "Widget": ["type": "object", "properties": ["id": ["type": "string"]]],
]

@Suite("No-content success generator")
struct NoContentSuccessGeneratorTests {
    @Test("The parser reads x-fizzy-no-content-success's when, and leaves it nil without the extension")
    func parsesExtension() {
        let responses: [String: Any] = [
            "200": ["content": ["application/json": ["schema": ["$ref": "#/components/schemas/Widget"]]]],
        ]
        let marked = parseOperation(
            path: "/{accountId}/widgets/{widgetId}", method: "patch",
            operation: [
                "operationId": "UpdateWidget", "responses": responses,
                "x-fizzy-no-content-success": ["when": "the widget leaves the caller's reach"],
            ],
            schemas: widgetSchemas)
        #expect(marked.noContentWhen == "the widget leaves the caller's reach")

        let plain = parseOperation(
            path: "/{accountId}/widgets/{widgetId}", method: "patch",
            operation: ["operationId": "UpdateWidget", "responses": responses],
            schemas: widgetSchemas)
        #expect(plain.noContentWhen == nil)

        let whenless = parseOperation(
            path: "/{accountId}/widgets/{widgetId}", method: "patch",
            operation: ["operationId": "UpdateWidget", "responses": responses, "x-fizzy-no-content-success": [:]],
            schemas: widgetSchemas)
        #expect(whenless.noContentWhen == "")
    }

    @Test("An operation marked no-content-success returns an optional through requestOptional, documented")
    func emitsOptionalResult() throws {
        let marked = thingOp("UpdateWidget", method: "update", noContentWhen: "the widget leaves the caller's reach")
        let plain = thingOp("GetWidget", method: "get", httpMethod: "GET")
        let service = ServiceDefinition(name: "Widgets", operations: [marked, plain])
        #expect(noContentSuccessProblems(service.operations).isEmpty)

        let code = emitService(service, schemas: widgetSchemas)
        #expect(code.contains(
            "public func update(accountId: String, widgetId: String, requestOptions: RequestOptions = .init()) async throws -> Widget? {"))
        #expect(code.contains("return try await requestOptional("))
        #expect(code.contains(
            "    func update(accountId: String, widgetId: String, requestOptions: RequestOptions) async throws -> Widget?\n"))
        #expect(code.contains(
            "public func update(accountId: String, widgetId: String) async throws -> Widget? {"))
        let doc = "    /// Returns no widget (`nil`) when the widget leaves the caller's reach.\n"
            + "    /// Fizzy answers that success with 204 No Content and no body.\n"
        // On the class method and on the protocol requirement.
        #expect(code.components(separatedBy: doc).count - 1 == 2)

        // The unmarked operation is untouched: non-optional, through request, undocumented.
        #expect(code.contains(
            "public func get(accountId: String, widgetId: String, requestOptions: RequestOptions = .init()) async throws -> Widget {"))
        #expect(code.components(separatedBy: "requestOptional(").count - 1 == 1)
        #expect(code.components(separatedBy: "Returns no").count - 1 == 2)
    }

    @Test("The extension is refused, by operation, where the result cannot be optional")
    func refusals() {
        let problems = noContentSuccessProblems([
            thingOp("DeleteWidget", method: "delete", noContentWhen: "always", returnsVoid: true),
            thingOp("ListWidgets", method: "list", httpMethod: "GET", noContentWhen: "empty", returnsArray: true, paginated: true),
            thingOp("UpdateWidget", method: "update", noContentWhen: ""),
            thingOp("GetWidget", method: "get", httpMethod: "GET", noContentWhen: "fine"),
            thingOp("TouchWidget", method: "touch"),
        ])
        #expect(problems.count == 3)
        #expect(problems.contains { $0.hasPrefix("DeleteWidget:") && $0.contains("no response body") })
        #expect(problems.contains { $0.hasPrefix("ListWidgets:") && $0.contains("list or paginated") })
        #expect(problems.contains { $0.hasPrefix("UpdateWidget:") && $0.contains("non-empty string") })
    }
}
