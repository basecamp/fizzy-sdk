import Foundation
import Testing
@testable import FizzyGenerator

// The generator's half of typed values: the open-enum collapse against the
// shared contract, the wire-format mapping and its refusals, open-enum emission,
// and the explicit instant coding. The refusals are fatalError / exit(1) in the
// generator run, so these pin the functions that decide them.

private let repoRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()

private func canonical(_ value: Any) throws -> String {
    String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]), as: UTF8.self)
}

nonisolated(unsafe) private let instant: [String: Any] = ["type": "string", "format": "date-time"]

@Suite("Open enum collapse (conformance/open-enum-collapse.json)")
struct OpenEnumCollapseTests {
    private func contract() throws -> [String: Any] {
        let data = try Data(contentsOf: repoRoot.appendingPathComponent("conformance/open-enum-collapse.json"))
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test func readsTheAnyOfWrapperBackAsOneEnum() throws {
        let c = try contract()
        let out = try collapseOpenEnums(try #require(c["wrapped"] as? [String: Any]))
        #expect(try canonical(out) == canonical(try #require(c["collapsed"])))
    }

    @Test func leavesTheCollapsedFormAsItIs() throws {
        let collapsed = try #require(try contract()["collapsed"] as? [String: Any])
        #expect(try canonical(try collapseOpenEnums(collapsed)) == canonical(collapsed))
    }

    @Test func refusesEveryMalformedWrapper() throws {
        let refused = try #require(try contract()["refused"] as? [[String: Any]])
        #expect(refused.count == 8)
        for entry in refused {
            let why = entry["why"] as? String ?? ""
            #expect(throws: OpenEnumCollapseError.self, "\(why)") { try collapseOpenEnum(name: "Bad", entry["schema"]!) }
            // And through the whole-document entry point main.swift calls.
            let doc: [String: Any] = ["components": ["schemas": ["Bad": entry["schema"]!]]]
            do {
                _ = try collapseOpenEnums(doc)
                Issue.record("not refused: \(why)")
            } catch {
                #expect("\(error)".contains("Bad"), "\(why)")
            }
        }
    }

    /// openapi.json itself: every marked schema collapses, and no anyOf wrapper
    /// is left behind for the emitter to misread.
    @Test func theRealDocumentCollapsesCleanly() throws {
        let data = try Data(contentsOf: repoRoot.appendingPathComponent("openapi.json"))
        let spec = try collapseOpenEnums(try #require(JSONSerialization.jsonObject(with: data) as? [String: Any]))
        let schemas = try #require((spec["components"] as? [String: Any])?["schemas"] as? [String: Any])
        let open = schemas.filter { ($0.value as? [String: Any])?["x-fizzy-open-enum"] != nil }
        #expect(open.count == 7)
        for (name, value) in open {
            let schema = try #require(value as? [String: Any])
            #expect(schema["anyOf"] == nil, "\(name)")
            #expect(schema["type"] as? String == "string", "\(name)")
            #expect((schema["enum"] as? [String])?.isEmpty == false, "\(name)")
        }
        #expect(strictlyOpenEnumComponents(openapiData: data) == Set(open.keys))
    }
}

@Suite("Wire formats")
struct WireFormatGeneratorTests {
    @Test func dateTimeIsADateOnlyOnResponseModels() {
        #expect(schemaToSwiftType(instant, typedDates: true) == "Date")
        #expect(schemaToSwiftType(instant) == "String")
        #expect(schemaToSwiftType(["type": "array", "items": instant], typedDates: true) == "[Date]")
    }

    /// The type is read from `format`, never from a member name: an `_at` member
    /// without a format is a string, a format on any name is an instant.
    @Test func keyedOnFormatNotOnNameSuffix() {
        let schemas: [String: Any] = [
            "Thing": ["type": "object", "required": ["created_at"], "properties": [
                "created_at": ["type": "string"],
                "when": instant,
            ]],
        ]
        let code = emitEntityModel(schemaName: "Thing", schemas: schemas)
        #expect(code.contains("public let createdAt: String"))
        #expect(code.contains("public var when: Date?"))
    }

    /// The real document has no format this generator cannot map.
    @Test func theRealDocumentHasNoUnmappedFormat() throws {
        let data = try Data(contentsOf: repoRoot.appendingPathComponent("openapi.json"))
        let spec = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(wireFormatProblems(document: try collapseOpenEnums(spec)) == [])
    }

    /// `format: date` and `x-fizzy-date-or-date-time` are refused wherever they
    /// sit — a component member, an array item, a request body, an inline query
    /// parameter — with the message that says what to port.
    @Test func dateAndDateOrDateTimeAreRefusedEverywhere() {
        let document: [String: Any] = [
            "paths": ["/x": ["get": ["parameters": [
                ["name": "since", "in": "query", "schema": ["type": "string", "format": "date"]],
            ]]]],
            "components": ["schemas": [
                "Card": ["type": "object", "properties": [
                    "due_on": ["type": "string", "format": "date"],
                    "days": ["type": "array", "items": ["type": "string", "format": "date"]],
                    "starts_at": ["type": "string", "x-fizzy-date-or-date-time": true],
                    "created_at": instant,
                ]],
                "UpdateCardRequestContent": ["type": "object", "properties": [
                    "due_on": ["type": "string", "format": "date"],
                ]],
            ]],
        ]
        let problems = wireFormatProblems(document: document)
        #expect(problems.count == 5, "\(problems)")
        let dates = problems.filter { $0.contains("format: date has no Swift mapping yet; port basecamp-sdk's CalendarDate when Fizzy renders one") }
        #expect(dates.count == 4)
        #expect(dates.contains { $0.hasPrefix("components.schemas.Card.properties.due_on:") })
        #expect(dates.contains { $0.hasPrefix("components.schemas.Card.properties.days.items:") })
        #expect(dates.contains { $0.hasPrefix("components.schemas.UpdateCardRequestContent.properties.due_on:") })
        #expect(dates.contains { $0.hasPrefix("paths./x.get.parameters[0].schema:") })
        #expect(problems.contains { $0.hasPrefix("components.schemas.Card.properties.starts_at:") && $0.contains("x-fizzy-date-or-date-time has no Swift mapping yet") })
    }

    /// A model with an instant codes it itself; a model without one keeps
    /// synthesized Codable. Both get a public memberwise init.
    @Test func instantMembersGetExplicitCoding() {
        let schemas: [String: Any] = [
            "Stamped": ["type": "object", "required": ["created_at", "id"], "properties": [
                "id": ["type": "string"], "created_at": instant, "read_at": instant,
            ]],
            "Plain": ["type": "object", "properties": ["id": ["type": "string"]]],
        ]
        let stamped = emitEntityModel(schemaName: "Stamped", schemas: schemas)
        #expect(stamped.contains("public let createdAt: Date"))
        #expect(stamped.contains("public var readAt: Date?"))
        #expect(stamped.contains("let container = try decoder.container(keyedBy: WireKey.self)"))
        #expect(stamped.contains(#"self.createdAt = try container.decodeWireInstant(forKey: "createdAt")"#))
        #expect(stamped.contains(#"self.readAt = try container.decodeWireInstantIfPresent(forKey: "readAt")"#))
        #expect(stamped.contains(#"self.id = try container.decode(String.self, forKey: "id")"#))
        #expect(stamped.contains(#"try container.encodeWireInstant(self.createdAt, forKey: "createdAt")"#))
        #expect(stamped.contains(#"try container.encodeWireInstantIfPresent(self.readAt, forKey: "readAt")"#))
        let plain = emitEntityModel(schemaName: "Plain", schemas: schemas)
        #expect(!plain.contains("init(from"))
        #expect(plain.contains("public init(id: String? = nil)"))
    }

    /// A request body keeps its instants as strings.
    @Test func requestModelsKeepInstantsAsStrings() {
        let schemas: [String: Any] = [
            "CreateThingRequestContent": ["type": "object", "properties": ["created_at": instant]],
        ]
        let code = emitRequestModel(schemaName: "CreateThingRequestContent", schemas: schemas)
        #expect(code.contains("public var createdAt: String?"))
    }

    // MARK: - Nested instants

    @Test func aNestedInstantAfterADirectOneIsRefused() {
        let schemas: [String: Any] = [
            "Event": ["type": "object", "properties": [
                "at": instant,
                "zz_history": ["type": "array", "items": instant],
            ]],
        ]
        let refusals = nestedInstantRefusals(schemaName: "Event", schemas: schemas)
        #expect(refusals.count == 1, "\(refusals)")
        #expect(refusals.first?.hasPrefix("Event.zz_history: [Date]") == true, "\(refusals)")
    }

    @Test func everyNestedPlacementIsRefused() {
        let schemas: [String: Any] = [
            "Event": ["type": "object", "properties": [
                "a": ["type": "array", "items": instant],
                "b": ["type": "object", "additionalProperties": instant],
                "c": instant,
            ]],
            "Stamps": ["type": "object", "additionalProperties": instant],
            "Either": ["oneOf": [["properties": ["at": instant]]]],
        ]
        #expect(nestedInstantRefusals(schemaName: "Event", schemas: schemas).map { $0.prefix(while: { $0 != ":" }) } == ["Event.a", "Event.b"])
        #expect(nestedInstantRefusals(schemaName: "Stamps", schemas: schemas).count == 1)
        #expect(nestedInstantRefusals(schemaName: "Either", schemas: schemas).count == 1)
    }
}

@Suite("Open enum emission")
struct OpenEnumGeneratorTests {
    @Test func onlyTheJsonBooleanTrueMarksAnEnumOpen() {
        let data = Data("""
            {"components": {"schemas": {
              "Yes": {"type": "string", "enum": ["a"], "x-fizzy-open-enum": true},
              "One": {"type": "string", "enum": ["a"], "x-fizzy-open-enum": 1},
              "Text": {"type": "string", "enum": ["a"], "x-fizzy-open-enum": "true"},
              "False": {"type": "string", "enum": ["a"], "x-fizzy-open-enum": false},
              "Missing": {"type": "string", "enum": ["a"]}
            }}}
            """.utf8)
        let strict = strictlyOpenEnumComponents(openapiData: data)
        #expect(strict == ["Yes"])
        let one: [String: Any] = ["type": "string", "enum": ["a"], "x-fizzy-open-enum": NSNumber(value: 1)]
        #expect(openEnumRefusal(schemaName: "One", schema: one, strictOpenEnums: strict) != nil)
        let yes: [String: Any] = ["type": "string", "enum": ["a"], "x-fizzy-open-enum": true]
        #expect(openEnumRefusal(schemaName: "Yes", schema: yes, strictOpenEnums: strict) == nil)
        let missing: [String: Any] = ["type": "string", "enum": ["a"]]
        #expect(openEnumRefusal(schemaName: "Missing", schema: missing, strictOpenEnums: nil)?.contains("x-fizzy-open-enum") == true)
    }

    @Test func anEmptyEnumIsRefused() {
        let empty: [String: Any] = ["type": "string", "enum": [String](), "x-fizzy-open-enum": true]
        let problem = openEnumRefusal(schemaName: "Empty", schema: empty, strictOpenEnums: ["Empty"])
        #expect(problem?.contains("no values") == true, "\(String(describing: problem))")
    }

    /// The emitted type: a RawRepresentable struct over the raw string, one
    /// `static let` per value in spec order, a never-failing `init(rawValue:)`,
    /// no string-literal conformance, and the schema's description as its doc.
    @Test func emitsAnOpenStructCarryingTheDescription() {
        let schema: [String: Any] = [
            "type": "string", "enum": ["pending", "in_progress", "completed"], "x-fizzy-open-enum": true,
            "description": "A delivery's state.\nSecond line.\n\nAfter a blank.",
        ]
        let code = emitEntityModel(schemaName: "DeliveryState", schemas: ["DeliveryState": schema], strictOpenEnums: ["DeliveryState"])
        let header = code.components(separatedBy: "public struct DeliveryState")[0]
        #expect(header.contains("""
            /// A delivery's state.
            /// Second line.
            ///
            /// After a blank.
            ///
            /// An open enum: Fizzy may send a value
            """), "\(header)")
        for line in header.split(separator: "\n") where !line.hasPrefix("//") && !line.hasPrefix("import") {
            Issue.record("non-comment line before the type: \(line)")
        }
        #expect(code.contains("public struct DeliveryState: RawRepresentable, Codable, Sendable, Hashable, CustomStringConvertible {"))
        #expect(code.contains("    public init(rawValue: String) {"))
        #expect(!code.contains("init?(rawValue"))
        #expect(!code.contains("ExpressibleByStringLiteral"))
        #expect(code.contains(#"public static let inProgress = DeliveryState(rawValue: "in_progress")"#))
        #expect(code.contains("        .pending,\n        .inProgress,\n        .completed,\n"))
        #expect(code.contains(#"case "pending", "in_progress", "completed": return true"#))
    }

    /// A model member that refers to an open enum is typed as it, and the enum
    /// schema is collected for emission.
    @Test func aReferencingMemberIsTypedAndTheEnumCollected() {
        let schemas: [String: Any] = [
            "Card": ["type": "object", "required": ["status"], "properties": [
                "status": ["$ref": "#/components/schemas/CardStatus"],
            ]],
            "CardStatus": ["type": "string", "enum": ["drafted", "published"], "x-fizzy-open-enum": true],
            "GetCardResponseContent": ["$ref": "#/components/schemas/Card"],
        ]
        let op = ParsedOperation(
            operationId: "GetCard", methodName: "get", httpMethod: "GET", path: "/{accountId}/cards/{n}",
            description: "", tag: "Cards", pathParams: [], queryParams: [], bodySchemaRef: nil,
            bodyProperties: [], bodyRequired: false, bodyContentType: nil,
            responseSchemaRef: "GetCardResponseContent", returnsArray: false, returnsVoid: false,
            isMutation: false, resourceType: "card", hasPagination: false)
        let collected = collectModelSchemas(operations: [op], schemas: schemas)
        #expect(collected.entities.contains("CardStatus"))
        #expect(emitEntityModel(schemaName: "Card", schemas: schemas).contains("public let status: CardStatus"))
    }

    @Test func caseIdentifiers() {
        #expect(enumCaseIdentifier("in_progress") == "inProgress")
        #expect(enumCaseIdentifier("every_few_hours") == "everyFewHours")
        #expect(enumCaseIdentifier("access_only") == "accessOnly")
        #expect(enumCaseIdentifier("Kanban::Card") == "kanbanCard")
        #expect(enumCaseIdentifier("3d-view") == "_3dView")
        #expect(swiftCaseName(enumCaseIdentifier("default")) == "`default`")
        #expect(swiftCaseName(enumCaseIdentifier("none")) == "`none`")
    }

    /// Every enum in openapi.json names distinct, non-reserved cases.
    @Test func everyRealEnumsIdentifiersAreDistinct() throws {
        let data = try Data(contentsOf: repoRoot.appendingPathComponent("openapi.json"))
        let spec = try collapseOpenEnums(try #require(JSONSerialization.jsonObject(with: data) as? [String: Any]))
        let schemas = try #require((spec["components"] as? [String: Any])?["schemas"] as? [String: Any])
        var checked = 0
        for (name, value) in schemas {
            guard let values = (value as? [String: Any])?["enum"] as? [String] else { continue }
            let ids = openEnumCaseIdentifiers(typeName: name, values: values).map(\.identifier)
            #expect(Set(ids).count == ids.count, "\(name)")
            checked += 1
        }
        #expect(checked == 7)
    }
}
