import Foundation

// MARK: - Model Emitter

/// Collects all schemas that need to be emitted as Swift structs.
func collectModelSchemas(operations: [ParsedOperation], schemas: [String: Any]) -> (entities: [String], requests: [String]) {
    var entityNames = Set<String>()
    var requestNames = Set<String>()

    for op in operations {
        // Collect response entity schemas
        if let responseRef = op.responseSchemaRef {
            collectEntitySchemas(from: responseRef, schemas: schemas, into: &entityNames)
        }

        // Collect request body schemas
        if let bodyRef = op.bodySchemaRef {
            requestNames.insert(bodyRef)
            // Also walk request schema properties for nested $ref types
            collectEntitySchemas(fromProperties: bodyRef, schemas: schemas, into: &entityNames)
        }
    }

    return (
        entities: entityNames.sorted(),
        requests: requestNames.sorted()
    )
}

/// Recursively collects entity schemas that need to be generated.
private func collectEntitySchemas(from schemaRef: String, schemas: [String: Any], into collected: inout Set<String>) {
    guard let schema = schemas[schemaRef] as? [String: Any] else { return }

    // If it's a $ref wrapper, follow it
    if let ref = schema["$ref"] as? String {
        let refName = resolveRef(ref)
        collectEntitySchemas(from: refName, schemas: schemas, into: &collected)
        return
    }

    // If it's an array, follow items
    if (schema["type"] as? String) == "array",
       let items = schema["items"] as? [String: Any],
       let ref = items["$ref"] as? String {
        let refName = resolveRef(ref)
        collectEntitySchemas(from: refName, schemas: schemas, into: &collected)
        return
    }

    // Handle oneOf schemas (union types)
    if let oneOf = schema["oneOf"] as? [[String: Any]] {
        collected.insert(schemaRef)
        for variant in oneOf {
            if let props = variant["properties"] as? [String: Any] {
                for (_, propValue) in props {
                    guard let propSchema = propValue as? [String: Any] else { continue }
                    if let ref = propSchema["$ref"] as? String {
                        let refName = resolveRef(ref)
                        if !collected.contains(refName) {
                            collectEntitySchemas(from: refName, schemas: schemas, into: &collected)
                        }
                    }
                }
            }
        }
        return
    }

    // Handle additionalProperties-only schemas (maps)
    if schema["additionalProperties"] != nil && schema["properties"] == nil {
        collected.insert(schemaRef)
        return
    }

    // A string enum (an open enum, read back from its anyOf by collapseOpenEnums)
    if (schema["type"] as? String) == "string" && schema["enum"] != nil {
        collected.insert(schemaRef)
        return
    }

    // It's an object schema -- add it and walk its properties
    guard (schema["type"] as? String) == "object" || schema["properties"] != nil else { return }

    // Skip error response schemas
    if schemaRef.hasSuffix("ErrorResponseContent") { return }

    collected.insert(schemaRef)

    // Walk properties for nested $ref types
    if let properties = schema["properties"] as? [String: Any] {
        for (_, propValue) in properties {
            guard let propSchema = propValue as? [String: Any] else { continue }
            if let ref = propSchema["$ref"] as? String {
                let refName = resolveRef(ref)
                if !collected.contains(refName) {
                    collectEntitySchemas(from: refName, schemas: schemas, into: &collected)
                }
            } else if (propSchema["type"] as? String) == "array",
                      let items = propSchema["items"] as? [String: Any],
                      let ref = items["$ref"] as? String {
                let refName = resolveRef(ref)
                if !collected.contains(refName) {
                    collectEntitySchemas(from: refName, schemas: schemas, into: &collected)
                }
            }
        }
    }
}

/// Walks a schema's properties for nested $ref types without adding the schema itself.
private func collectEntitySchemas(fromProperties schemaRef: String, schemas: [String: Any], into collected: inout Set<String>) {
    guard let schema = schemas[schemaRef] as? [String: Any],
          let properties = schema["properties"] as? [String: Any] else { return }

    for (_, propValue) in properties {
        guard let propSchema = propValue as? [String: Any] else { continue }
        if let ref = propSchema["$ref"] as? String {
            let refName = resolveRef(ref)
            if !collected.contains(refName) {
                collectEntitySchemas(from: refName, schemas: schemas, into: &collected)
            }
        } else if (propSchema["type"] as? String) == "array",
                  let items = propSchema["items"] as? [String: Any],
                  let ref = items["$ref"] as? String {
            let refName = resolveRef(ref)
            if !collected.contains(refName) {
                collectEntitySchemas(from: refName, schemas: schemas, into: &collected)
            }
        }
    }
}

/// Emits a Swift Codable struct for an entity or supporting schema.
///
/// `strictOpenEnums` is `strictlyOpenEnumComponents(openapiData:)`, which
/// `main.swift` always passes. Nil reads `x-fizzy-open-enum` from the
/// `JSONSerialization` tree, where a JSON `1` passes too; only unit tests of
/// other shapes leave it out.
func emitEntityModel(schemaName: String, schemas: [String: Any], strictOpenEnums: Set<String>? = nil) -> String {
    guard let schema = schemas[schemaName] as? [String: Any] else { return "" }

    let typeName = swiftTypeName(schemaName)

    // String enum schemas are open: an unknown value decodes and round-trips.
    if (schema["type"] as? String) == "string", schema["enum"] != nil {
        if let problem = openEnumRefusal(schemaName: schemaName, schema: schema, strictOpenEnums: strictOpenEnums) {
            fatalError(problem)
        }
        guard let values = schema["enum"] as? [String] else {
            fatalError("\(schemaName): an open enum's values must all be strings")
        }
        return emitOpenEnum(typeName: typeName, values: values, schema: schema)
    }

    if let problem = nestedInstantRefusals(schemaName: schemaName, schemas: schemas).first {
        fatalError(problem)
    }

    // Handle additionalProperties-only schemas as typealiases
    if schema["additionalProperties"] != nil && schema["properties"] == nil {
        let valueSchema = schema["additionalProperties"] as? [String: Any] ?? ["type": "String"]
        let valueType = schemaToSwiftType(valueSchema, typedDates: true)
        var lines: [String] = []
        lines.append("// @generated from OpenAPI spec \u{2014} do not edit directly")
        lines.append("import Foundation")
        lines.append("")
        lines.append("public typealias \(typeName) = [String: \(valueType)]")
        lines.append("")
        return lines.joined(separator: "\n")
    }

    // Handle oneOf schemas (union types)
    if let oneOf = schema["oneOf"] as? [[String: Any]] {
        var lines: [String] = []
        lines.append("// @generated from OpenAPI spec \u{2014} do not edit directly")
        lines.append("import Foundation")
        lines.append("")
        lines.append("public struct \(typeName): Codable, Sendable {")
        for variant in oneOf {
            if let props = variant["properties"] as? [String: Any] {
                for propName in props.keys.sorted() {
                    guard let propSchema = props[propName] as? [String: Any] else { continue }
                    let swiftType = schemaToSwiftType(propSchema, typedDates: true)
                    let camelName = toCamelCase(propName)
                    lines.append("    public var \(camelName): \(swiftType)?")
                }
            }
        }
        lines.append("}")
        lines.append("")
        return lines.joined(separator: "\n")
    }

    guard let properties = schema["properties"] as? [String: Any] else { return "" }

    let requiredFields = Set(schema["required"] as? [String] ?? [])

    // Partition: required properties first (sorted), then optional (sorted)
    let requiredProps = properties.keys.filter { requiredFields.contains($0) }.sorted()
    let optionalProps = properties.keys.filter { !requiredFields.contains($0) }.sorted()
    let orderedProps = requiredProps + optionalProps

    var lines: [String] = []
    lines.append("// @generated from OpenAPI spec \u{2014} do not edit directly")
    lines.append("import Foundation")
    lines.append("")
    lines.append("public struct \(typeName): Codable, Sendable {")

    for propName in orderedProps {
        guard let propSchema = properties[propName] as? [String: Any] else { continue }
        let swiftType = schemaToSwiftType(propSchema, typedDates: true)
        let camelName = toCamelCase(propName)
        let isRequired = requiredFields.contains(propName)

        if isRequired {
            lines.append("    public let \(camelName): \(swiftType)")
        } else {
            lines.append("    public var \(camelName): \(swiftType)?")
        }
    }

    // Emitted unconditionally: Swift's implicit memberwise initializer is
    // `internal`, and a struct that declares its own `init(from:)` (below, for
    // an instant member) has none at all, so an all-optional model would be
    // unconstructible outside the module without this one.
    lines.append("")
    var initParams: [String] = []
    for propName in orderedProps {
        guard let propSchema = properties[propName] as? [String: Any] else { continue }
        let swiftType = schemaToSwiftType(propSchema, typedDates: true)
        let camelName = toCamelCase(propName)
        let isRequired = requiredFields.contains(propName)
        if isRequired {
            initParams.append("\(camelName): \(swiftType)")
        } else {
            initParams.append("\(camelName): \(swiftType)? = nil")
        }
    }

    if initParams.count <= 3 {
        lines.append("    public init(\(initParams.joined(separator: ", "))) {")
    } else {
        lines.append("    public init(")
        for (i, param) in initParams.enumerated() {
            let comma = i < initParams.count - 1 ? "," : ""
            lines.append("        \(param)\(comma)")
        }
        lines.append("    ) {")
    }

    for propName in orderedProps {
        guard properties[propName] is [String: Any] else { continue }
        let camelName = toCamelCase(propName)
        lines.append("        self.\(camelName) = \(camelName)")
    }
    lines.append("    }")

    // A model with an instant member codes it itself (WireInstant.swift), so a
    // coder's date strategy is never consulted. The rest keep synthesized Codable.
    let hasInstant = orderedProps.contains { name in
        (properties[name] as? [String: Any]).map { schemaToSwiftType($0, typedDates: true) == "Date" } ?? false
    }
    if hasInstant {
        lines.append(contentsOf: emitExplicitCoding(orderedProps: orderedProps, properties: properties, requiredFields: requiredFields))
    }

    lines.append("}")

    // basecamp-sdk SPEC.md §9 "Bearer Members Render Redacted": the same
    // stored properties the struct declares, in its order.
    let renderedMembers: [(name: String, type: String, redacted: Bool)] = orderedProps.compactMap { propName in
        guard let propSchema = properties[propName] as? [String: Any] else { return nil }
        let swiftType = schemaToSwiftType(propSchema, typedDates: true)
        return (toCamelCase(propName), swiftType + (requiredFields.contains(propName) ? "" : "?"), isRedactedMember(propSchema))
    }
    lines.append(contentsOf: emitRedactedRendering(typeName: typeName, members: renderedMembers))
    lines.append("")
    return lines.joined(separator: "\n")
}

/// Explicit `init(from:)` + `encode(to:)`, keyed by the shared `WireKey` (the
/// camelCase member name, which the SDK's snake_case key strategies map to the
/// wire key exactly as they do for a synthesized `CodingKeys` case). What
/// synthesis would write for every member but an instant: `decode`/`encode`
/// for a required member, `decodeIfPresent`/`encodeIfPresent` for an optional
/// one. An instant goes through the wire-instant helpers, so it reads and
/// writes an RFC 3339 string whatever date strategy the coder carries.
private func emitExplicitCoding(orderedProps: [String], properties: [String: Any], requiredFields: Set<String>) -> [String] {
    var lines: [String] = []
    lines.append("")
    lines.append("    public init(from decoder: any Decoder) throws {")
    lines.append("        let container = try decoder.container(keyedBy: WireKey.self)")
    for propName in orderedProps {
        guard let propSchema = properties[propName] as? [String: Any] else { continue }
        let swiftType = schemaToSwiftType(propSchema, typedDates: true)
        let camelName = toCamelCase(propName)
        let required = requiredFields.contains(propName)
        if swiftType == "Date" {
            let helper = required ? "decodeWireInstant" : "decodeWireInstantIfPresent"
            lines.append("        self.\(camelName) = try container.\(helper)(forKey: \"\(camelName)\")")
        } else if required {
            lines.append("        self.\(camelName) = try container.decode(\(swiftType).self, forKey: \"\(camelName)\")")
        } else {
            lines.append("        self.\(camelName) = try container.decodeIfPresent(\(swiftType).self, forKey: \"\(camelName)\")")
        }
    }
    lines.append("    }")
    lines.append("")
    lines.append("    public func encode(to encoder: any Encoder) throws {")
    lines.append("        var container = encoder.container(keyedBy: WireKey.self)")
    for propName in orderedProps {
        guard let propSchema = properties[propName] as? [String: Any] else { continue }
        let swiftType = schemaToSwiftType(propSchema, typedDates: true)
        let camelName = toCamelCase(propName)
        let required = requiredFields.contains(propName)
        if swiftType == "Date" {
            lines.append("        try container.\(required ? "encodeWireInstant" : "encodeWireInstantIfPresent")(self.\(camelName), forKey: \"\(camelName)\")")
        } else {
            lines.append("        try container.\(required ? "encode" : "encodeIfPresent")(self.\(camelName), forKey: \"\(camelName)\")")
        }
    }
    lines.append("    }")
    return lines
}

/// Every place in one schema's emitted type where an instant would sit
/// anywhere but directly in a model member (an array element `[Date]`, a map
/// value `[String: Date]`, the value of a map typealias, a oneOf variant's
/// member), as one refusal message each; empty when there is none. Those are
/// coded by synthesized `Codable`, which hands a `Date` to the coder's date
/// strategy. None exists today; one needs a wrapper or helper before it can be
/// emitted.
func nestedInstantRefusals(schemaName: String, schemas: [String: Any]) -> [String] {
    guard let schema = schemas[schemaName] as? [String: Any] else { return [] }
    func refusal(_ swiftType: String, at location: String) -> String {
        "\(location): \(swiftType) nests a date-time where only a direct model member can code it"
    }
    if schema["additionalProperties"] != nil && schema["properties"] == nil {
        let valueSchema = schema["additionalProperties"] as? [String: Any] ?? ["type": "String"]
        let mapType = "[String: \(schemaToSwiftType(valueSchema, typedDates: true))]"
        return swiftTypeNamesDate(mapType) ? [refusal(mapType, at: schemaName)] : []
    }
    var out: [String] = []
    for variant in schema["oneOf"] as? [[String: Any]] ?? [] {
        let props = variant["properties"] as? [String: Any] ?? [:]
        for propName in props.keys.sorted() {
            guard let ps = props[propName] as? [String: Any] else { continue }
            let swiftType = schemaToSwiftType(ps, typedDates: true)
            if swiftTypeNamesDate(swiftType) { out.append(refusal(swiftType, at: "\(schemaName).oneOf.\(propName)")) }
        }
    }
    let properties = schema["properties"] as? [String: Any] ?? [:]
    for propName in properties.keys.sorted() {
        guard let ps = properties[propName] as? [String: Any] else { continue }
        let swiftType = schemaToSwiftType(ps, typedDates: true)
        if swiftType != "Date", swiftTypeNamesDate(swiftType) { out.append(refusal(swiftType, at: "\(schemaName).\(propName)")) }
    }
    return out
}

/// Whether a Swift type spelling mentions `Date` as a whole identifier.
private func swiftTypeNamesDate(_ swiftType: String) -> Bool {
    swiftType.range(of: #"(?<![A-Za-z0-9_])Date(?![A-Za-z0-9_])"#, options: .regularExpression) != nil
}

/// Emits a Swift Codable struct for a request body.
func emitRequestModel(schemaName: String, schemas: [String: Any]) -> String {
    guard let schema = schemas[schemaName] as? [String: Any],
          let properties = schema["properties"] as? [String: Any] else {
        return ""
    }

    let requiredFields = Set(schema["required"] as? [String] ?? [])

    var typeName = schemaName
    if typeName.hasSuffix("Content") {
        typeName = String(typeName.dropLast("Content".count))
    }
    if !typeName.hasSuffix("Request") && !typeName.hasSuffix("Payload") {
        typeName += "Request"
    }

    var lines: [String] = []
    lines.append("// @generated from OpenAPI spec \u{2014} do not edit directly")
    lines.append("import Foundation")
    lines.append("")
    lines.append("public struct \(typeName): Codable, Sendable {")

    let sortedProps = properties.keys.sorted()
    for propName in sortedProps {
        guard let propSchema = properties[propName] as? [String: Any] else { continue }
        let swiftType = schemaToSwiftType(propSchema)
        let camelName = toCamelCase(propName)
        let isRequired = requiredFields.contains(propName)

        if isRequired {
            lines.append("    public let \(camelName): \(swiftType)")
        } else {
            lines.append("    public var \(camelName): \(swiftType)?")
        }
    }

    // Memberwise init
    lines.append("")
    var initParams: [String] = []
    for propName in sortedProps {
        guard let propSchema = properties[propName] as? [String: Any] else { continue }
        let swiftType = schemaToSwiftType(propSchema)
        let camelName = toCamelCase(propName)
        let isRequired = requiredFields.contains(propName)
        if isRequired {
            initParams.append("\(camelName): \(swiftType)")
        } else {
            initParams.append("\(camelName): \(swiftType)? = nil")
        }
    }

    if initParams.count <= 3 {
        lines.append("    public init(\(initParams.joined(separator: ", "))) {")
    } else {
        lines.append("    public init(")
        for (i, param) in initParams.enumerated() {
            let comma = i < initParams.count - 1 ? "," : ""
            lines.append("        \(param)\(comma)")
        }
        lines.append("    ) {")
    }

    for propName in sortedProps {
        let camelName = toCamelCase(propName)
        lines.append("        self.\(camelName) = \(camelName)")
    }
    lines.append("    }")

    lines.append("}")

    // basecamp-sdk SPEC.md §9 "Bearer Members Render Redacted".
    let renderedMembers: [(name: String, type: String, redacted: Bool)] = sortedProps.compactMap { propName in
        guard let propSchema = properties[propName] as? [String: Any] else { return nil }
        let swiftType = schemaToSwiftType(propSchema)
        return (toCamelCase(propName), swiftType + (requiredFields.contains(propName) ? "" : "?"), isRedactedMember(propSchema))
    }
    lines.append(contentsOf: emitRedactedRendering(typeName: typeName, members: renderedMembers))
    lines.append("")
    return lines.joined(separator: "\n")
}

// MARK: - Open enums

/// Member names an open enum declares besides its constants; a constant spelled
/// like one would not compile, or would shadow it. `unknown` is not here: the
/// struct declares no such member, so a wire value `"unknown"` would be the
/// constant `.unknown`, whose `isUnknown` is false.
private let openEnumReservedMembers: Set<String> = [
    "allKnown", "rawValue", "description", "isKnown", "isUnknown", "hashValue", "init", "self", "Type", "Protocol",
]

/// Swift keywords a case name must be escaped with backticks to use.
private let swiftKeywords: Set<String> = [
    "associatedtype", "class", "deinit", "enum", "extension", "fileprivate", "func", "import", "init",
    "inout", "internal", "let", "open", "operator", "private", "precedencegroup", "protocol", "public",
    "rethrows", "static", "struct", "subscript", "typealias", "var", "break", "case", "catch", "continue",
    "default", "defer", "do", "else", "fallthrough", "for", "guard", "if", "in", "repeat", "return",
    "throw", "switch", "where", "while", "as", "Any", "false", "is", "nil", "super", "true", "try",
    "await", "async", "some", "any", "none",
]

/// The Swift case identifier for an enum's wire value: the value split on every
/// character that is not an ASCII letter or digit, then lower camel case —
/// `Chat::Lines::Text` -> `chatLinesText`, `company_hq` -> `companyHq`,
/// `not_found` -> `notFound`, `Kanban::Card` -> `kanbanCard`. Existing
/// capitals inside a segment are kept (`AutolinkedImage` -> `autolinkedImage`).
/// A leading digit gets a `_` prefix. Returns the bare identifier; callers that
/// write it into source escape a keyword with `swiftCaseName`.
func enumCaseIdentifier(_ value: String) -> String {
    let parts = value.split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }.map(String.init)
    guard let first = parts.first else {
        fatalError("enum value \"\(value)\" has no letters or digits to name a Swift case after")
    }
    let id = lowercaseFirst(first) + parts.dropFirst().map(capitalize).joined()
    return id.first!.isNumber ? "_" + id : id
}

/// `enumCaseIdentifier` as it is written in a declaration or a reference:
/// backticked when it is a Swift keyword.
func swiftCaseName(_ identifier: String) -> String {
    swiftKeywords.contains(identifier) ? "`\(identifier)`" : identifier
}

/// The identifier for every value of one enum, in spec order, refusing a set
/// whose identifiers collide with each other or with a member the open enum
/// declares itself. Renaming one to dodge a collision would make the case name
/// depend on what else is in the list, so the run stops instead.
func openEnumCaseIdentifiers(typeName: String, values: [String]) -> [(value: String, identifier: String)] {
    var seen: [String: String] = [:]
    var out: [(value: String, identifier: String)] = []
    for value in values {
        let id = enumCaseIdentifier(value)
        if openEnumReservedMembers.contains(id) {
            fatalError("\(typeName): value \"\(value)\" names the case \(id), which the open enum declares itself")
        }
        if let other = seen[id] {
            fatalError("\(typeName): values \"\(other)\" and \"\(value)\" both name the case \(id)")
        }
        seen[id] = value
        out.append((value, id))
    }
    return out
}

/// Emits an open enum as a value type over the raw
/// string, like Kotlin's `@JvmInline value class`: one `static let` per known
/// value, never a Swift `enum`. A value a later release names becomes one more
/// constant, which breaks nobody's `switch` — an `enum` case would, since an
/// exhaustive switch over the cases it was compiled with stops compiling. A
/// `switch` matches the constants (`case .active:`, Equatable pattern
/// matching) and needs a `default`.
///
/// Decoding never fails on a string and encoding writes `rawValue`, so an
/// unknown value round-trips unchanged. Equality and hashing are the raw
/// string's: a caller-built `X(rawValue: "active")` is `.active`.
///
/// Not `ExpressibleByStringLiteral`: a literal would be a second, unchecked way
/// in beside `init(rawValue:)` (`status == "actve"` compiles and is always
/// false), and conforming later is compatible where withdrawing it is not.
func emitOpenEnum(typeName: String, values: [String], schema: [String: Any]) -> String {
    let cases = openEnumCaseIdentifiers(typeName: typeName, values: values)
    func lit(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
    var l: [String] = []
    l.append("// @generated from OpenAPI spec \u{2014} do not edit directly")
    l.append("import Foundation")
    l.append("")
    if let description = schema["description"] as? String, !description.isEmpty {
        l += description.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.isEmpty ? "///" : "/// \($0)" }
        l.append("///")
    }
    l.append("/// An open enum: Fizzy may send a value this SDK does not know yet. It decodes")
    l.append("/// with its raw string, never as an error, and encodes back unchanged. A")
    l.append("/// `switch` over it matches the constants and needs a `default`; `allKnown`")
    l.append("/// lists the values this SDK was generated with.")
    l.append("public struct \(typeName): RawRepresentable, Codable, Sendable, Hashable, CustomStringConvertible {")
    l.append("    /// The wire string.")
    l.append("    public let rawValue: String")
    l.append("")
    l.append("    /// Never fails: any string is a value, known or not.")
    l.append("    public init(rawValue: String) {")
    l.append("        self.rawValue = rawValue")
    l.append("    }")
    l.append("")
    for c in cases {
        l.append("    /// `\(c.value)`")
        l.append("    public static let \(swiftCaseName(c.identifier)) = \(typeName)(rawValue: \(lit(c.value)))")
    }
    l.append("")
    l.append("    /// Every known value, in the order the spec lists them.")
    l.append("    public static let allKnown: [\(typeName)] = [")
    for c in cases { l.append("        .\(swiftCaseName(c.identifier)),") }
    l.append("    ]")
    l.append("")
    l.append("    /// True for a value in `allKnown`.")
    l.append("    public var isKnown: Bool {")
    l.append("        switch rawValue {")
    l.append("        case " + cases.map { lit($0.value) }.joined(separator: ", ") + ": return true")
    l.append("        default: return false")
    l.append("        }")
    l.append("    }")
    l.append("")
    l.append("    /// True for a value outside `allKnown`.")
    l.append("    public var isUnknown: Bool { !isKnown }")
    l.append("")
    l.append("    public var description: String { rawValue }")
    l.append("")
    l.append("    public init(from decoder: any Decoder) throws {")
    l.append("        self.init(rawValue: try decoder.singleValueContainer().decode(String.self))")
    l.append("    }")
    l.append("")
    l.append("    public func encode(to encoder: any Encoder) throws {")
    l.append("        var container = encoder.singleValueContainer()")
    l.append("        try container.encode(rawValue)")
    l.append("    }")
    l.append("}")
    l.append("")
    return l.joined(separator: "\n")
}

/// Why an enum schema cannot be emitted as an open enum, or nil when it can:
/// it must carry `x-fizzy-open-enum` as the JSON boolean `true` (every enum
/// is open; this generator emits no closed enum) and name
/// at least one value (an empty list would emit an `isKnown` switch with an
/// empty `case`).
func openEnumRefusal(schemaName: String, schema: [String: Any], strictOpenEnums: Set<String>?) -> String? {
    let open = strictOpenEnums.map { $0.contains(schemaName) } ?? (schema["x-fizzy-open-enum"] as? Bool == true)
    guard open else {
        return "\(schemaName): enum schema without x-fizzy-open-enum: true (a JSON boolean) — every enum is open; this generator emits no closed enum"
    }
    guard let values = schema["enum"] as? [Any], !values.isEmpty else {
        return "\(schemaName): enum schema with no values — an open enum needs at least one known value"
    }
    return nil
}

/// The components whose `x-fizzy-open-enum` is the JSON boolean `true`,
/// read with `JSONDecoder`, because
/// in the `JSONSerialization` tree a JSON `1` bridges to `true`.
func strictlyOpenEnumComponents(openapiData: Data) -> Set<String> {
    struct Flag: Decodable {
        let isTrue: Bool
        enum Key: String, CodingKey { case open = "x-fizzy-open-enum" }
        init(from decoder: Decoder) throws {
            let container = try? decoder.container(keyedBy: Key.self)
            isTrue = (try? container?.decode(Bool.self, forKey: .open)) == true
        }
    }
    struct Components: Decodable { let schemas: [String: Flag]? }
    struct Document: Decodable { let components: Components? }
    guard let document = try? JSONDecoder().decode(Document.self, from: openapiData) else { return [] }
    return Set((document.components?.schemas ?? [:]).filter { $0.value.isTrue }.keys)
}

// MARK: - Bearer members

/// Whether a property is a bearer member: its `x-fizzy-sensitive` has
/// `bearer` true. Every SDK renders exactly that set as [REDACTED]
/// (basecamp-sdk SPEC.md §9 "Bearer Members Render Redacted").
func isRedactedMember(_ propSchema: [String: Any]) -> Bool {
    (propSchema["x-fizzy-sensitive"] as? [String: Any])?["bearer"] as? Bool == true
}

/// The rendering extension for a struct with a redacted member (basecamp-sdk
/// SPEC.md §9 "Bearer Members Render Redacted"), or none. `members` are the
/// stored properties in declaration order: (Swift name, Swift type, redacted).
///
/// `customMirror` is what `dump` and a parent's default rendering walk;
/// `description` and `debugDescription` are what `print`, interpolation and
/// `String(reflecting:)` read. All three show a redacted member as
/// `[REDACTED]`. A redacted member that is not a string is refused: the
/// stand-in is written for strings, and a silent miss is the failure this
/// exists to prevent.
func emitRedactedRendering(typeName: String, members: [(name: String, type: String, redacted: Bool)]) -> [String] {
    guard members.contains(where: { $0.redacted }) else { return [] }
    for member in members where member.redacted && member.type != "String" && member.type != "String?" {
        fatalError("\(typeName).\(member.name): x-fizzy-sensitive bearer on a \(member.type) member; SensitiveRendering renders strings only")
    }
    // A model with a member named `description` cannot also declare
    // CustomStringConvertible's; print and String(describing:) fall back to
    // debugDescription when a type is not CustomStringConvertible.
    let ownsDescription = members.contains { $0.name == "description" }
    var lines: [String] = []
    lines.append("")
    lines.append("extension \(typeName): \(ownsDescription ? "" : "CustomStringConvertible, ")CustomDebugStringConvertible, CustomReflectable {")
    lines.append("    /// Every redacted member as [REDACTED] (basecamp-sdk SPEC.md §9).")
    lines.append("    public var customMirror: Mirror {")
    lines.append("        Mirror(self, children: [")
    for member in members {
        let value = member.redacted ? "SensitiveRendering.child(\(member.name))" : "\(member.name) as Any"
        lines.append("            \"\(member.name)\": \(value),")
    }
    lines.append("        ], displayStyle: .struct)")
    lines.append("    }")
    lines.append("")
    if ownsDescription {
        lines.append("    public var debugDescription: String { SensitiveRendering.describe(\"\(typeName)\", customMirror) }")
    } else {
        lines.append("    public var description: String { SensitiveRendering.describe(\"\(typeName)\", customMirror) }")
        lines.append("")
        lines.append("    public var debugDescription: String { description }")
    }
    lines.append("}")
    return lines
}
