import Foundation

// MARK: - Type Aliases

/// Maps OpenAPI schema names to Swift type names for Fizzy entities.
let typeAliases: [String: (name: String, kind: String)] = [
    "Board": ("Board", "entity"),
    "Card": ("Card", "entity"),
    "Column": ("Column", "entity"),
    "Comment": ("Comment", "entity"),
    "Step": ("Step", "entity"),
    "Reaction": ("Reaction", "entity"),
    "Notification": ("Notification", "entity"),
    "NotificationTray": ("NotificationTray", "entity"),
    "Tag": ("Tag", "entity"),
    "User": ("User", "entity"),
    "Identity": ("Identity", "entity"),
    "Pin": ("Pin", "entity"),
    "DirectUpload": ("DirectUpload", "entity"),
    "Webhook": ("Webhook", "entity"),
    "Session": ("Session", "entity"),
    "Device": ("Device", "entity"),
]

// MARK: - Property Hints

/// Human-friendly descriptions for common body/query property names.
let propertyHints: [String: String] = [
    "title": "Title",
    "body": "Card body content (HTML)",
    "name": "Display name",
    "description": "Description text",
    "color": "Color value",
    "position": "Position for ordering (1-based)",
    "status": "Status filter",
    "email": "Email address",
    "url": "Webhook URL",
    "events": "Event types to subscribe to",
]

// MARK: - Schema -> Swift Type

/// Maps an OpenAPI schema to a Swift type string.
///
/// `typedDates` decides what a `format: date-time` string becomes. The entity
/// emitter passes `true`: on a response model an instant is a Foundation `Date`,
/// decoded and encoded by the model's own `init(from:)`/`encode(to:)`, never by
/// a coder's date strategy. Everywhere else (request bodies, query and path
/// parameters) it stays `String`, the caller's own spelling of the instant
/// (`created_at` on CreateCard, UpdateCard and CreateComment). The type is read
/// from `format`, never from a member name's suffix.
func schemaToSwiftType(_ schema: [String: Any], typedDates: Bool = false) -> String {
    if let ref = schema["$ref"] as? String {
        return swiftTypeName(resolveRef(ref))
    }
    let type = schema["type"] as? String ?? "String"
    switch type {
    case "integer":
        let format = schema["format"] as? String ?? ""
        return format == "int32" ? "Int32" : "Int"
    case "boolean":
        return "Bool"
    case "number":
        return "Double"
    case "array":
        if let items = schema["items"] as? [String: Any] {
            let itemType = schemaToSwiftType(items, typedDates: typedDates)
            return "[\(itemType)]"
        }
        return "[Any]"
    case "object":
        if let additionalProperties = schema["additionalProperties"] as? [String: Any] {
            let valueType = schemaToSwiftType(additionalProperties, typedDates: typedDates)
            return "[String: \(valueType)]"
        }
        return "[String: Any]"
    case "string":
        return typedDates && (schema["format"] as? String) == "date-time" ? "Date" : "String"
    default:
        return "String"
    }
}

// MARK: - Wire formats with no Swift mapping

/// Every place in the document that carries a wire date format this generator
/// has no Swift type for, as one refusal message each; empty when there is
/// none. `main.swift` stops on any, before a generated file is removed.
///
/// `format: date` (a calendar day) and `x-fizzy-date-or-date-time` (a day or an
/// instant) are the other two `fizzy.traits#wireFormat` values. Fizzy renders
/// no field in either today, so neither has a Swift type here. Emitting a
/// `String` for one would ship a type that has to break the day it is typed,
/// so the run stops instead. The whole document is walked — component schemas,
/// request bodies and inline parameter schemas alike — so no position escapes.
func wireFormatProblems(document: [String: Any]) -> [String] {
    var problems: [String] = []
    func visit(_ value: Any, at location: String) {
        if let list = value as? [Any] {
            for (i, item) in list.enumerated() { visit(item, at: "\(location)[\(i)]") }
            return
        }
        guard let object = value as? [String: Any] else { return }
        if (object["format"] as? String) == "date" {
            problems.append("\(location): format: date has no Swift mapping yet; port basecamp-sdk's CalendarDate when Fizzy renders one")
        }
        if object["x-fizzy-date-or-date-time"] != nil {
            problems.append("\(location): x-fizzy-date-or-date-time has no Swift mapping yet; port basecamp-sdk's FlexibleTime when Fizzy renders one")
        }
        for key in object.keys.sorted() { visit(object[key]!, at: location.isEmpty ? key : "\(location).\(key)") }
    }
    visit(document, at: "")
    return problems
}

/// Gets the entity type name for a response schema ref.
func getEntityTypeName(_ schemaRef: String, schemas: [String: Any]) -> String? {
    // Direct entity reference
    if typeAliases[schemaRef] != nil {
        return swiftTypeName(schemaRef)
    }

    // ResponseContent types -- resolve to underlying entity
    if let entitySchema = findUnderlyingEntitySchema(schemaRef, schemas: schemas) {
        return typeAliases[entitySchema] != nil ? swiftTypeName(entitySchema) : nil
    }

    return nil
}

/// Resolves ResponseContent wrapper schemas to their underlying entity schema name.
func findUnderlyingEntitySchema(_ responseSchemaRef: String, schemas: [String: Any]) -> String? {
    guard let schema = schemas[responseSchemaRef] as? [String: Any] else { return nil }

    // Direct $ref to known entity
    if let ref = schema["$ref"] as? String {
        let refName = resolveRef(ref)
        if typeAliases[refName] != nil { return refName }
    }

    // Array with items.$ref to known entity
    if (schema["type"] as? String) == "array",
       let items = schema["items"] as? [String: Any],
       let ref = items["$ref"] as? String {
        let refName = resolveRef(ref)
        if typeAliases[refName] != nil { return refName }
    }

    return nil
}