import Foundation
import Testing
@testable import FizzyGenerator

// The generator half of "Single-page reads" in the README: every
// link-paginated bare-array operation gets a `Page` sibling, and a sibling
// whose name would collide with an existing method or type is refused by name.

private func op(
    _ operationId: String, method: String, paginated: Bool = false,
    returnsArray: Bool = false, response: String? = nil, query: [QueryParam] = []
) -> ParsedOperation {
    ParsedOperation(
        operationId: operationId, methodName: method, httpMethod: "GET",
        path: "/{accountId}/things.json", description: "", tag: "Things",
        pathParams: [PathParam(name: "accountId", swiftType: "String", description: nil)],
        queryParams: query, bodySchemaRef: nil, bodyProperties: [], bodyRequired: false,
        bodyContentType: nil, responseSchemaRef: response, returnsArray: returnsArray,
        returnsVoid: false, isMutation: false, resourceType: "thing", hasPagination: paginated)
}

nonisolated(unsafe) private let schemas: [String: Any] = [
    "Thing": ["type": "object", "properties": ["id": ["type": "string"]]],
    "ListThingsResponseContent": [
        "type": "array", "items": ["$ref": "#/components/schemas/Thing"],
    ],
]

private let statusParam = QueryParam(name: "status", swiftType: "String", required: false, description: nil)

private func listThings(query: [QueryParam] = []) -> ParsedOperation {
    op("ListThings", method: "list", paginated: true, returnsArray: true,
       response: "ListThingsResponseContent", query: query)
}

@Suite("Page sibling generator")
struct PageSiblingGeneratorTests {
    @Test("A link-paginated operation gets a page sibling")
    func emitsSibling() {
        let service = ServiceDefinition(name: "Things", operations: [listThings(query: [statusParam])])
        #expect(pageSiblingProblems([service], schemas: schemas).isEmpty)

        let code = emitService(service, schemas: schemas)
        #expect(code.contains(
            "public func list(accountId: String, options: ListThingOptions? = nil, requestOptions: RequestOptions = .init()) async throws -> ListResult<Thing> {"))
        #expect(code.contains(
            "public func listPage(accountId: String, options: ListPageThingOptions? = nil, continuation: String? = nil, requestOptions: RequestOptions = .init()) async throws -> Page<Thing> {"))
        #expect(code.contains("return try await requestPage("))
        #expect(code.contains("continuation: continuation,"))
        #expect(code.contains("filters (query parameters) passed here are ignored"))
        #expect(code.contains("nil or an empty string reads"))
        #expect(code.contains("a continuation whose path is not"))
        #expect(code.contains("the one these path parameters build"))
        #expect(!code.contains("needed only"), "no required query parameters to mention")
        // Same OperationInfo and retry policy as the walk: hooks see the walking operation.
        #expect(code.components(separatedBy: "operation: \"ListThings\"").count - 1 == 2)
        #expect(code.components(separatedBy: "Metadata.retryConfig(for: \"ListThings\")").count - 1 == 2)
    }

    /// The page sibling is part of the service protocol (basecamp-sdk SPEC §18
    /// "Service Test Doubles"), so a test double can answer a page read: a
    /// requirement, a `FizzyFake` body, and a convenience for each way the
    /// class lets a caller leave defaults out.
    @Test("The page sibling is a protocol requirement a fake can answer")
    func siblingIsAProtocolRequirement() throws {
        let service = ServiceDefinition(name: "Things", operations: [listThings(query: [statusParam])])
        let code = emitService(service, schemas: schemas)
        let protoParts = code.components(separatedBy: "public protocol ThingsServiceProtocol: Sendable {")
        try #require(protoParts.count == 2)
        let proto = protoParts[1].components(separatedBy: "\n}\n")[0]
        #expect(proto.contains(
            "    func listPage(accountId: String, options: ListPageThingOptions?, continuation: String?, requestOptions: RequestOptions) async throws -> Page<Thing>"))
        #expect(proto.contains(
            "    func list(accountId: String, options: ListThingOptions?, requestOptions: RequestOptions) async throws -> ListResult<Thing>"))

        let fakeParts = code.components(separatedBy: "extension ThingsServiceProtocol where Self: FizzyFake {")
        try #require(fakeParts.count == 2)
        let fakes = fakeParts[1].components(separatedBy: "\n}\n")[0]
        #expect(fakes.contains("""
                public func listPage(accountId: String, options: ListPageThingOptions?, continuation: String?, requestOptions: RequestOptions) async throws -> Page<Thing> {
                    throw NotFakedError(service: "ThingsService", method: "listPage", requirement: "listPage(accountId:options:continuation:requestOptions:)")
            """))

        let convParts = code.components(separatedBy: "extension ThingsServiceProtocol {")
        try #require(convParts.count == 2)
        let conveniences = convParts[1].components(separatedBy: "\n}\n")[0]
        for (decl, forwarded) in [
            ("listPage(accountId: String)", "listPage(accountId: accountId, options: nil, continuation: nil, requestOptions: .init())"),
            ("listPage(accountId: String, options: ListPageThingOptions?)", "listPage(accountId: accountId, options: options, continuation: nil, requestOptions: .init())"),
            ("listPage(accountId: String, continuation: String?)", "listPage(accountId: accountId, options: nil, continuation: continuation, requestOptions: .init())"),
            ("listPage(accountId: String, requestOptions: RequestOptions)", "listPage(accountId: accountId, options: nil, continuation: nil, requestOptions: requestOptions)"),
        ] {
            #expect(conveniences.contains("""
                    public func \(decl) async throws -> Page<Thing> {
                        return try await \(forwarded)
                """), "\(decl)")
        }
        // Seven proper subsets of three defaulted parameters for the sibling,
        // three of two for the walk.
        #expect(conveniences.components(separatedBy: "public func listPage(").count - 1 == 7)
        #expect(conveniences.components(separatedBy: "public func list(").count - 1 == 3)
        // No convenience restates a default: two that did would make
        // `listPage(accountId:)` ambiguous on the protocol type.
        #expect(!conveniences.contains("= nil"))
        #expect(!conveniences.contains("= .init()"))
        // The class conforms in a declaration of its own.
        #expect(code.contains("extension ThingsService: ThingsServiceProtocol {}"))
    }

    @Test("The sibling's options take the filters but no item cap")
    func noItemCap() throws {
        let service = ServiceDefinition(name: "Things", operations: [listThings(query: [statusParam])])
        let code = emitService(service, schemas: schemas)
        let parts = code.components(separatedBy: "public struct ListPageThingOptions")
        try #require(parts.count == 2)
        let pageOptions = parts[1].components(separatedBy: "\n}\n")[0]
        #expect(pageOptions.contains("public var status: String?"))
        #expect(!pageOptions.contains("maxItems"))
    }

    @Test("A walk's required query parameters are optional in the sibling only")
    func requiredQueryOptionalInSibling() throws {
        let required = [
            QueryParam(name: "q", swiftType: "String", required: true, description: nil),
            QueryParam(name: "limit", swiftType: "Int", required: true, description: nil),
            QueryParam(name: "tag_ids[]", swiftType: "[String]", required: true, description: nil),
        ]
        let service = ServiceDefinition(name: "Things", operations: [listThings(query: required + [statusParam])])
        #expect(pageSiblingProblems([service], schemas: schemas).isEmpty)
        let code = emitService(service, schemas: schemas)

        // The walk's signature is unchanged.
        #expect(code.contains(
            "public func list(accountId: String, q: String, limit: Int, tagIds: [String], options: ListThingOptions? = nil, requestOptions: RequestOptions = .init()) async throws -> ListResult<Thing> {"))
        #expect(code.contains(
            "public func listPage(accountId: String, q: String? = nil, limit: Int? = nil, tagIds: [String]? = nil, options: ListPageThingOptions? = nil, continuation: String? = nil, requestOptions: RequestOptions = .init()) async throws -> Page<Thing> {"))

        let sibling = try #require(code.components(separatedBy: "public func listPage(").last)
        #expect(sibling.contains("if let q {"))
        #expect(sibling.contains("if let limit {"))
        #expect(sibling.contains("if let tagIds {"))
        // requestPage refuses a first-page read missing one, by wire name.
        #expect(sibling.contains("requiredQueryParams: [\"q\", \"limit\", \"tag_ids[]\"],"))
        #expect(code.contains("`q`, `limit`, `tagIds`, required by `list`, are needed only"))
        // And the walk passes none.
        let walk = try #require(code.components(separatedBy: "public func listPage(").first)
        #expect(!walk.contains("requiredQueryParams"))
    }

    @Test("A cap-only walk gets an optionless sibling")
    func capOnly() {
        let service = ServiceDefinition(name: "Things", operations: [listThings()])
        let code = emitService(service, schemas: schemas)
        #expect(code.contains(
            "public func listPage(accountId: String, continuation: String? = nil, requestOptions: RequestOptions = .init()) async throws -> Page<Thing> {"))
        #expect(!code.contains("ListPageThingOptions"))
    }

    @Test("An unpaginated operation gets no sibling")
    func unpaginated() {
        let service = ServiceDefinition(
            name: "Things",
            operations: [op("ListThingsUnpaged", method: "list", returnsArray: true, response: "ListThingsResponseContent")])
        #expect(!emitService(service, schemas: schemas).contains("Page"))
        #expect(pageSiblingProblems([service], schemas: schemas).isEmpty)
    }

    @Test("A sibling colliding with an existing method is refused, whichever sorts first")
    func methodCollision() {
        // "AListThingsPaged" sorts before "ListThings" and "ZListThingsPaged"
        // after it: the refusal must not depend on emit order.
        for clashId in ["AListThingsPaged", "ZListThingsPaged"] {
            let service = ServiceDefinition(
                name: "Things",
                operations: [listThings(), op(clashId, method: "listPage", response: "Thing")])
            let problems = pageSiblingProblems([service], schemas: schemas)
            #expect(problems.count == 1, "\(problems)")
            #expect(problems.first?.contains("ListThings: page sibling ThingsService.listPage collides") == true, "\(problems)")
        }
    }

    @Test("A sibling options type colliding with an existing type is refused")
    func typeCollision() {
        // A method named `listPage` both takes the sibling's name and already
        // declares `ListPageThingOptions`; each collision is reported.
        let service = ServiceDefinition(
            name: "Things",
            operations: [
                listThings(query: [statusParam]),
                op("Clash", method: "listPage", query: [statusParam]),
            ])
        let problems = pageSiblingProblems([service], schemas: schemas)
        #expect(problems.contains { $0.contains("ThingsService.listPage") }, "\(problems)")
        #expect(problems.contains { $0.contains("ListPageThingOptions") && $0.contains("Clash") }, "\(problems)")
    }

    @Test("A paginated operation that is not a bare array is refused")
    func notAnArray() {
        let service = ServiceDefinition(
            name: "Things", operations: [op("ListThingsWrapped", method: "list", paginated: true, response: "Thing")])
        let problems = pageSiblingProblems([service], schemas: schemas)
        #expect(problems.count == 1)
        #expect(problems.first?.contains("ListThingsWrapped") == true)
    }

    @Test("The committed spec has fourteen siblings and no collisions")
    func committedSpec() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("openapi.json"))
        let spec = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let (operations, specSchemas) = parseAllOperations(spec: spec)
        let services = groupOperations(operations, schemas: specSchemas)

        #expect(pageSiblingProblems(Array(services.values), schemas: specSchemas).isEmpty)
        let siblings = Set(operations.filter(hasPageSibling).map(\.operationId))
        #expect(siblings == [
            "ListActivities", "ListBoards", "ListCards", "ListClosedCards", "ListColumnCards",
            "ListComments", "ListNotifications", "ListPostponedCards", "ListStreamCards", "ListTags",
            "ListUsers", "ListWebhookDeliveries", "ListWebhooks", "SearchCards",
        ])
    }
}
