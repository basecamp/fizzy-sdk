import Foundation

// MARK: - Service Emitter

/// Emits a complete service class file for a ServiceDefinition.
func emitService(_ service: ServiceDefinition, schemas: [String: Any]) -> String {
    var lines: [String] = []

    lines.append("// @generated from OpenAPI spec \u{2014} do not edit directly")
    lines.append("import Foundation")
    lines.append("")

    // Options structs for operations with optional query params or pagination
    let optionsStructs = emitOptionsStructs(service)
    if !optionsStructs.isEmpty {
        lines.append(contentsOf: optionsStructs)
        lines.append("")
    }

    // Service class
    lines.append("public final class \(service.className): BaseService, @unchecked Sendable {")

    let sortedOps = service.operations.sorted { $0.operationId < $1.operationId }
    for (i, op) in sortedOps.enumerated() {
        if i > 0 { lines.append("") }
        lines.append(contentsOf: emitMethod(op, serviceName: service.name, schemas: schemas))
        if hasPageSibling(op) {
            lines.append("")
            lines.append(contentsOf: emitMethod(op, serviceName: service.name, schemas: schemas, pageSibling: true))
        }
    }

    lines.append("}")
    lines.append("")
    return lines.joined(separator: "\n")
}

// MARK: - Options Structs

private func emitOptionsStructs(_ service: ServiceDefinition) -> [String] {
    var lines: [String] = []
    var generated = Set<String>()

    let sortedOps = service.operations.sorted { $0.operationId < $1.operationId }
    for op in sortedOps {
        let optionalQueryParams = op.queryParams.filter { !$0.required }
        let needsOptions = !optionalQueryParams.isEmpty || (op.hasPagination && op.returnsArray)
        guard needsOptions else { continue }

        let structName = optionsStructName(op.methodName, serviceName: service.name)
        guard !generated.contains(structName) else { continue }
        generated.insert(structName)

        lines += emitOptionsStruct(
            structName, optionalQueryParams: optionalQueryParams,
            includeMaxItems: op.hasPagination && op.returnsArray)

        // The page sibling takes the walk's filters minus the item cap (a page
        // read takes no cap), so it gets its own struct, and none at all when
        // the cap was the walk's only option.
        if hasPageSibling(op), !optionalQueryParams.isEmpty {
            let pageStructName = optionsStructName(pageSiblingName(op), serviceName: service.name)
            if !generated.contains(pageStructName) {
                generated.insert(pageStructName)
                lines += emitOptionsStruct(pageStructName, optionalQueryParams: optionalQueryParams, includeMaxItems: false)
            }
        }
    }

    return lines
}

/// The options struct name for a method of a service: `ListCardOptions`,
/// `ListPageCardOptions`.
func optionsStructName(_ methodName: String, serviceName: String) -> String {
    "\(capitalize(methodName))\(capitalize(singularize(serviceName)))Options"
}

private func emitOptionsStruct(
    _ structName: String, optionalQueryParams: [QueryParam], includeMaxItems: Bool
) -> [String] {
    var lines: [String] = []
    lines.append("public struct \(structName): Sendable {")

    for param in optionalQueryParams {
        let camelName = toCamelCase(param.name)
        lines.append("    public var \(camelName): \(param.swiftType)?")
    }

    // Add maxItems for paginated operations
    if includeMaxItems {
        lines.append("    public var maxItems: Int?")
    }

    // Memberwise init
    var initParams: [String] = []
    for param in optionalQueryParams {
        let camelName = toCamelCase(param.name)
        initParams.append("\(camelName): \(param.swiftType)? = nil")
    }
    if includeMaxItems {
        initParams.append("maxItems: Int? = nil")
    }

    lines.append("")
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

    for param in optionalQueryParams {
        let camelName = toCamelCase(param.name)
        lines.append("        self.\(camelName) = \(camelName)")
    }
    if includeMaxItems {
        lines.append("        self.maxItems = maxItems")
    }
    lines.append("    }")
    lines.append("}")
    lines.append("")

    return lines
}

// MARK: - Method Emission

private func emitMethod(
    _ op: ParsedOperation, serviceName: String, schemas: [String: Any], pageSibling: Bool = false
) -> [String] {
    var lines: [String] = []
    let resourceName = singularize(serviceName)

    // Build method signature
    let (paramString, hasOptions, hasRequest, _) = buildSignature(
        op, resourceName: resourceName, serviceName: serviceName, pageSibling: pageSibling)
    let returnType = pageSibling
        ? buildPageReturnType(op, serviceName: serviceName, schemas: schemas)
        : buildReturnType(op, serviceName: serviceName, schemas: schemas)
    let methodName = pageSibling ? pageSiblingName(op) : op.methodName

    if pageSibling {
        lines.append("    /// Reads one page of `\(op.methodName)` in exactly one request (see")
        lines.append("    /// \"Single-page reads\" in the README). Pass a returned `next` as")
        lines.append("    /// `continuation` to read the page after it; nil or an empty string reads")
        lines.append("    /// the first page. When `continuation` is set it is fetched verbatim and the")
        lines.append("    /// filters (query parameters) passed here are ignored: the continuation")
        lines.append("    /// carries the query of the read it continues.")
        let required = op.queryParams.filter { $0.required }.map { "`\(toCamelCase($0.name))`" }
        if !required.isEmpty {
            lines.append("    /// \(required.joined(separator: ", ")), required by `\(op.methodName)`, \(required.count == 1 ? "is" : "are") needed only")
            lines.append("    /// without a continuation: leaving \(required.count == 1 ? "it" : "them") out of a first-page read fails")
            lines.append("    /// with `FizzyError.usage` before any request is sent.")
        }
        lines.append("    /// The path parameters are never ignored: a continuation whose path is not")
        lines.append("    /// the one these path parameters build, or that is not an absolute URL on")
        lines.append("    /// the configured base URL's origin, fails with `FizzyError.usage` before")
        lines.append("    /// any request is sent.")
    }

    // Method signature
    if returnType == "Void" {
        lines.append("    public func \(methodName)(\(paramString)) async throws {")
    } else {
        lines.append("    public func \(methodName)(\(paramString)) async throws -> \(returnType) {")
    }

    let isPaginated = op.hasPagination && op.returnsArray

    // Build query items for ops with query params
    let optionalQueryParams = op.queryParams.filter { !$0.required }
    let requiredQueryParams = op.queryParams.filter { $0.required }
    let hasQueryItems = !op.queryParams.isEmpty

    if hasQueryItems && !isPaginated {
        lines.append("        var queryItems: [URLQueryItem] = []")
        for q in requiredQueryParams {
            let camelName = toCamelCase(q.name)
            if q.swiftType.hasPrefix("[") {
                lines.append("        for value in \(camelName) {")
                lines.append("            queryItems.append(URLQueryItem(name: \"\(q.name)\", value: String(value)))")
                lines.append("        }")
            } else if q.swiftType != "String" {
                lines.append("        queryItems.append(URLQueryItem(name: \"\(q.name)\", value: String(\(camelName))))")
            } else {
                lines.append("        queryItems.append(URLQueryItem(name: \"\(q.name)\", value: \(camelName)))")
            }
        }
        for q in optionalQueryParams {
            let camelName = toCamelCase(q.name)
            lines.append("        if let \(camelName) = options?.\(camelName) {")
            if q.swiftType.hasPrefix("[") {
                lines.append("            for value in \(camelName) {")
                lines.append("                queryItems.append(URLQueryItem(name: \"\(q.name)\", value: String(value)))")
                lines.append("            }")
            } else if q.swiftType != "String" {
                lines.append("            queryItems.append(URLQueryItem(name: \"\(q.name)\", value: String(\(camelName))))")
            } else {
                lines.append("            queryItems.append(URLQueryItem(name: \"\(q.name)\", value: \(camelName)))")
            }
            lines.append("        }")
        }
    }

    if isPaginated && hasQueryItems {
        lines.append("        var queryItems: [URLQueryItem] = []")
        // A page sibling takes its walk's required query parameters as
        // optionals (a continuation stands in for them); requestPage refuses
        // a first-page read that leaves one out.
        let pad = pageSibling ? "    " : ""
        for q in requiredQueryParams {
            let camelName = toCamelCase(q.name)
            if pageSibling {
                lines.append("        if let \(camelName) {")
            }
            if q.swiftType.hasPrefix("[") {
                lines.append(pad + "        for value in \(camelName) {")
                lines.append(pad + "            queryItems.append(URLQueryItem(name: \"\(q.name)\", value: String(value)))")
                lines.append(pad + "        }")
            } else if q.swiftType != "String" {
                lines.append(pad + "        queryItems.append(URLQueryItem(name: \"\(q.name)\", value: String(\(camelName))))")
            } else {
                lines.append(pad + "        queryItems.append(URLQueryItem(name: \"\(q.name)\", value: \(camelName)))")
            }
            if pageSibling {
                lines.append("        }")
            }
        }
        for q in optionalQueryParams {
            let camelName = toCamelCase(q.name)
            lines.append("        if let \(camelName) = options?.\(camelName) {")
            if q.swiftType.hasPrefix("[") {
                lines.append("            for value in \(camelName) {")
                lines.append("                queryItems.append(URLQueryItem(name: \"\(q.name)\", value: String(value)))")
                lines.append("            }")
            } else if q.swiftType != "String" {
                lines.append("            queryItems.append(URLQueryItem(name: \"\(q.name)\", value: String(\(camelName))))")
            } else {
                lines.append("            queryItems.append(URLQueryItem(name: \"\(q.name)\", value: \(camelName)))")
            }
            lines.append("        }")
        }
    }

    // Build OperationInfo
    let swiftPath = pathToSwiftInterpolation(op.path)
    let boardParam = op.pathParams.first { $0.name == "boardId" && $0.swiftType == "Int" }
    let resourceParam = op.pathParams.last { $0.name != "boardId" && $0.name.hasSuffix("Id") && $0.swiftType == "Int" }

    var opInfoParts: [String] = []
    opInfoParts.append("service: \"\(serviceName)\"")
    opInfoParts.append("operation: \"\(op.operationId)\"")
    opInfoParts.append("resourceType: \"\(op.resourceType)\"")
    opInfoParts.append("isMutation: \(op.isMutation)")
    if boardParam != nil {
        opInfoParts.append("boardId: boardId")
    }
    if let rp = resourceParam {
        opInfoParts.append("resourceId: \(rp.name)")
    }

    let opInfoStr = opInfoParts.joined(separator: ", ")

    if pageSibling {
        // requestPage call: the walk's first request, one page, no cap. The
        // OperationInfo is the walk's, so hooks name the walking operation.
        lines.append("        return try await requestPage(")
        lines.append("            OperationInfo(\(opInfoStr)),")
        lines.append("            path: \"\(swiftPath)\",")
        if hasQueryItems {
            lines.append("            queryItems: queryItems.isEmpty ? nil : queryItems,")
        }
        if !requiredQueryParams.isEmpty {
            let names = requiredQueryParams.map { "\"\($0.name)\"" }.joined(separator: ", ")
            lines.append("            requiredQueryParams: [\(names)],")
        }
        lines.append("            continuation: continuation,")
        lines.append("            retryConfig: Metadata.retryConfig(for: \"\(op.operationId)\"),")
        lines.append("            requestOptions: requestOptions")
        lines.append("        )")
    } else if isPaginated {
        lines.append("        return try await requestPaginated(")
        lines.append("            OperationInfo(\(opInfoStr)),")
        lines.append("            path: \"\(swiftPath)\",")
        if hasQueryItems {
            lines.append("            queryItems: queryItems.isEmpty ? nil : queryItems,")
        }
        if hasOptions {
            lines.append("            paginationOpts: options.flatMap { PaginationOptions(maxItems: $0.maxItems) },")
        }
        lines.append("            retryConfig: Metadata.retryConfig(for: \"\(op.operationId)\"),")
        lines.append("            requestOptions: requestOptions")
        lines.append("        )")
    } else if op.returnsVoid {
        lines.append("        try await requestVoid(")
        lines.append("            OperationInfo(\(opInfoStr)),")
        lines.append("            method: \"\(op.httpMethod)\",")
        if hasQueryItems {
            lines.append("            path: \"\(swiftPath)\" + queryString(queryItems),")
        } else {
            lines.append("            path: \"\(swiftPath)\",")
        }
        if hasRequest {
            lines.append("            body: req,")
        }
        if op.bodyContentType == .octetStream {
            lines.append("            body: data,")
            lines.append("            contentType: contentType,")
        }
        lines.append("            retryConfig: Metadata.retryConfig(for: \"\(op.operationId)\"),")
        lines.append("            requestOptions: requestOptions")
        lines.append("        )")
    } else {
        lines.append("        return try await request(")
        lines.append("            OperationInfo(\(opInfoStr)),")
        lines.append("            method: \"\(op.httpMethod)\",")
        if hasQueryItems {
            lines.append("            path: \"\(swiftPath)\" + queryString(queryItems),")
        } else {
            lines.append("            path: \"\(swiftPath)\",")
        }
        if hasRequest {
            lines.append("            body: req,")
        }
        if op.bodyContentType == .octetStream {
            lines.append("            body: data,")
            lines.append("            contentType: contentType,")
        }
        lines.append("            retryConfig: Metadata.retryConfig(for: \"\(op.operationId)\"),")
        lines.append("            requestOptions: requestOptions")
        lines.append("        )")
    }

    lines.append("    }")
    return lines
}

// MARK: - Signature Building

private func buildSignature(
    _ op: ParsedOperation, resourceName: String, serviceName: String, pageSibling: Bool = false
) -> (paramString: String, hasOptions: Bool, hasRequest: Bool, optionsName: String) {
    var params: [String] = []
    var hasOptions = false
    var hasRequest = false

    let optionsName = optionsStructName(
        pageSibling ? pageSiblingName(op) : op.methodName, serviceName: serviceName)
    let requestTypeName = requestTypeNameForSchema(op.bodySchemaRef)

    // Path params
    for p in op.pathParams {
        params.append("\(p.name): \(p.swiftType)")
    }

    // Body params (JSON)
    if op.bodySchemaRef != nil && !op.bodyProperties.isEmpty && op.bodyContentType == .json {
        params.append("req: \(requestTypeName)")
        hasRequest = true
    }

    // Binary upload
    if op.bodyContentType == .octetStream {
        params.append("data: Data")
        params.append("contentType: String")
    }

    // Required query params
    // A page sibling's are optional: needed for the first page only, since a
    // continuation carries the query of the read it continues.
    let requiredQueryParams = op.queryParams.filter { $0.required }
    for q in requiredQueryParams {
        let camelName = toCamelCase(q.name)
        params.append(pageSibling ? "\(camelName): \(q.swiftType)? = nil" : "\(camelName): \(q.swiftType)")
    }

    // Optional query params / pagination -> options struct
    let optionalQueryParams = op.queryParams.filter { !$0.required }
    if pageSibling {
        // The walk's filters without its item cap, then the continuation.
        if !optionalQueryParams.isEmpty {
            params.append("options: \(optionsName)? = nil")
            hasOptions = true
        }
        params.append("continuation: String? = nil")
    } else if !optionalQueryParams.isEmpty || (op.hasPagination && op.returnsArray) {
        params.append("options: \(optionsName)? = nil")
        hasOptions = true
    }

    // Every operation takes the call's per-call request options last,
    // defaulting to empty (README, Request options).
    params.append("requestOptions: RequestOptions = .init()")

    return (params.joined(separator: ", "), hasOptions, hasRequest, optionsName)
}

/// Derives a clean request type name from a schema ref.
func requestTypeNameForSchema(_ schemaRef: String?) -> String {
    guard let ref = schemaRef else { return "Void" }
    var name = ref
    if name.hasSuffix("Content") {
        name = String(name.dropLast("Content".count))
    }
    if !name.hasSuffix("Request") && !name.hasSuffix("Payload") {
        name += "Request"
    }
    return name
}

private func buildReturnType(_ op: ParsedOperation, serviceName: String, schemas: [String: Any]) -> String {
    if op.returnsVoid { return "Void" }

    if let responseRef = op.responseSchemaRef {
        let entityName = getEntityTypeName(responseRef, schemas: schemas)
        if let name = entityName {
            if op.returnsArray && op.hasPagination { return "ListResult<\(name)>" }
            return op.returnsArray ? "[\(name)]" : name
        }

        // Fallback: resolve through the response content schema
        if let schema = schemas[responseRef] as? [String: Any] {
            if let ref = schema["$ref"] as? String {
                let refName = resolveRef(ref)
                if op.returnsArray && op.hasPagination { return "ListResult<\(refName)>" }
                return op.returnsArray ? "[\(refName)]" : refName
            }
            if (schema["type"] as? String) == "array",
               let items = schema["items"] as? [String: Any],
               let ref = items["$ref"] as? String {
                let refName = resolveRef(ref)
                if op.hasPagination { return "ListResult<\(refName)>" }
                return "[\(refName)]"
            }
        }

        // Last fallback: use schema name directly
        return responseRef
    }

    return "Void"
}

// MARK: - Page Siblings

/// Whether an operation gets a single-page sibling ("Single-page reads" in the
/// README): every link-paginated operation whose walk this generator emits,
/// which in Fizzy is always a bare array.
func hasPageSibling(_ op: ParsedOperation) -> Bool {
    op.hasPagination && op.returnsArray
}

/// The page sibling's name: the walking method's name with `Page` appended
/// (`list` -> `listPage`, `listClosedCards` -> `listClosedCardsPage`).
func pageSiblingName(_ op: ParsedOperation) -> String {
    op.methodName + "Page"
}

private func buildPageReturnType(_ op: ParsedOperation, serviceName: String, schemas: [String: Any]) -> String {
    let walk = buildReturnType(op, serviceName: serviceName, schemas: schemas)
    let prefix = "ListResult<"
    guard walk.hasPrefix(prefix) else {
        // pageSiblingProblems refuses this before anything is rendered; this
        // is the backstop for a caller that skipped it.
        fatalError("\(op.operationId): page sibling of a walk returning \(walk), not a ListResult")
    }
    return "Page<" + walk.dropFirst(prefix.count)
}

/// Every reason the page siblings of these services cannot be emitted, as
/// messages naming the operation. Empty means every sibling has a name and
/// types of its own.
///
/// A sibling is named after its walking method, so a service that already has
/// a method called `listPage` (or a module that already has the sibling's
/// options type) would otherwise get an overload or a redeclaration: the first
/// silently changes what `listPage(...)` calls, the second fails far from the
/// cause. Every existing name is collected before any sibling is checked, so
/// the refusal holds whichever of the two would be emitted first. The
/// generator runs this before it removes or renders anything, so a refusal
/// leaves the committed tree untouched.
func pageSiblingProblems(_ services: [ServiceDefinition], schemas: [String: Any]) -> [String] {
    var problems: [String] = []
    let sortedServices = services.sorted { $0.name < $1.name }

    // Module-level type names the ordinary methods already claim.
    var typeOwners: [String: String] = [:]
    for service in sortedServices {
        for op in service.operations {
            let hasOptionalQuery = op.queryParams.contains { !$0.required }
            if hasOptionalQuery || (op.hasPagination && op.returnsArray) {
                typeOwners[optionsStructName(op.methodName, serviceName: service.name)] = op.operationId
            }
        }
    }

    for service in sortedServices {
        let methodNames = Set(service.operations.map(\.methodName))
        var siblingNames: [String: String] = [:]
        for op in service.operations.sorted(by: { $0.operationId < $1.operationId }) where op.hasPagination {
            guard hasPageSibling(op) else {
                problems.append(
                    "\(op.operationId): paginated but not a bare array, so there is no walk to give a page sibling")
                continue
            }
            let name = pageSiblingName(op)
            if methodNames.contains(name) {
                problems.append(
                    "\(op.operationId): page sibling \(service.className).\(name) collides with an existing method of the same name")
            }
            if let other = siblingNames[name] {
                problems.append(
                    "\(op.operationId): page sibling \(service.className).\(name) collides with the page sibling of \(other)")
            }
            siblingNames[name] = op.operationId

            let walk = buildReturnType(op, serviceName: service.name, schemas: schemas)
            if !walk.hasPrefix("ListResult<") {
                problems.append("\(op.operationId): page sibling needs a walk returning ListResult, got \(walk)")
            }

            if op.queryParams.contains(where: { !$0.required }) {
                let typeName = optionsStructName(name, serviceName: service.name)
                if let owner = typeOwners[typeName] {
                    problems.append(
                        "\(op.operationId): page sibling type \(typeName) collides with the one \(owner) already declares")
                } else {
                    typeOwners[typeName] = op.operationId
                }
            }
        }
    }
    return problems
}
