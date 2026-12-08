package com.basecamp.fizzy.generator

/**
 * The trailing parameter every generated operation takes (basecamp-sdk SPEC §13
 * "Per-Call Request Options"): the caller's options, carried unread to every
 * request the call makes. Last, so positional calls written before it existed
 * keep compiling.
 */
internal const val REQUEST_OPTIONS_DEFAULT = " = RequestOptions.Default"
internal const val REQUEST_OPTIONS_PARAM = "requestOptions: RequestOptions$REQUEST_OPTIONS_DEFAULT"

/** An override may not restate a default the `<Name>Api` interface declares. */
private fun String.withoutDefaults(): String = replace(" = null", "").replace(REQUEST_OPTIONS_DEFAULT, "")

/** [params] (a comma-separated parameter list, possibly empty) with [REQUEST_OPTIONS_PARAM] appended. */
internal fun withRequestOptionsParam(params: String): String =
    if (params.isBlank()) REQUEST_OPTIONS_PARAM else "$params, $REQUEST_OPTIONS_PARAM"

/**
 * Generates Kotlin service classes from parsed operation data.
 */
class ServiceEmitter(private val api: OpenApiParser) {

    fun generateService(service: ServiceDefinition): String {
        PageSiblings.checkMethodNames(service)

        val sb = StringBuilder()

        // Header
        sb.appendLine("package com.basecamp.fizzy.generated.services")
        sb.appendLine()
        sb.appendLine("import com.basecamp.fizzy.*")
        sb.appendLine("import com.basecamp.fizzy.generated.models.*")
        sb.appendLine("import com.basecamp.fizzy.services.BaseService")
        sb.appendLine("import kotlinx.serialization.json.JsonElement")
        sb.appendLine()
        sb.append(generateInterface(service))
        sb.appendLine()
        sb.appendLine("/**")
        sb.appendLine(" * Service for ${service.name} operations.")
        sb.appendLine(" *")
        sb.appendLine(" * @generated from OpenAPI spec -- do not edit directly")
        sb.appendLine(" */")
        sb.appendLine("class ${service.className}(client: AccountClient) : BaseService(client), ${interfaceName(service)} {")

        for (op in service.operations) {
            sb.appendLine()
            sb.append(generateMethod(op, service.name))
            if (PageSiblings.hasSibling(op)) {
                sb.appendLine()
                sb.append(generatePageSibling(op, service.name))
            }
        }

        sb.appendLine("}")

        return sb.toString()
    }

    private fun interfaceName(service: ServiceDefinition): String = "${service.name}Api"

    /**
     * Emits `<Name>Api`, the service's surface as an interface, for injecting a
     * test double (basecamp-sdk SPEC §18 "Service Test Doubles"). The class
     * implements it, so `account.boards` satisfies a `BoardsApi` parameter.
     *
     * Every member has a body that throws [NotImplementedError], so a fake is
     * `object : BoardsApi { override suspend fun get(...) = board }`: it
     * overrides only what its test reaches, and needs nothing new for an
     * operation added to the spec later. Unlike Swift's marker-constrained
     * bodies, Kotlin cannot keep those bodies away from the generated class:
     * `override` makes a misspelled or drifted member a compile error, but a
     * member the class omitted would inherit the throwing body silently. The
     * class is emitted from the same operation list as the interface, and
     * ServiceApiCoverageTest holds every interface member to a class override.
     *
     * Default arguments live here, because an override may not redeclare them;
     * calls on the class see them unchanged.
     */
    private fun generateInterface(service: ServiceDefinition): String {
        val name = interfaceName(service)
        val sb = StringBuilder()
        sb.appendLine("/**")
        sb.appendLine(" * The ${service.name} surface as an interface, for injecting a test double.")
        sb.appendLine(" *")
        sb.appendLine(" * Depend on [$name] where code should be testable without HTTP; the")
        sb.appendLine(" * service on [AccountClient] implements it. Every member throws")
        sb.appendLine(" * [NotImplementedError] until a fake overrides it, so a fake overrides only")
        sb.appendLine(" * what its test calls.")
        sb.appendLine(" *")
        sb.appendLine(" * @generated from OpenAPI spec -- do not edit directly")
        sb.appendLine(" */")
        sb.appendLine("interface $name {")
        for ((i, op) in service.operations.withIndex()) {
            if (i > 0) sb.appendLine()
            sb.append(generateKDoc(op))
            sb.appendLine("    suspend fun ${op.methodName}(${withRequestOptionsParam(buildParams(op))}): ${buildReturnType(op)} =")
            sb.appendLine("        throw NotImplementedError(\"$name.${op.methodName} is not faked: override it in your fake\")")
            if (PageSiblings.hasSibling(op)) {
                // The page sibling is a member too, so a fake can answer a page read.
                val pageName = PageSiblings.methodName(op)
                sb.appendLine()
                sb.append(pageSiblingKDoc(op))
                sb.appendLine("    suspend fun $pageName(${pageSiblingParams(op).joinToString(", ")}): ${pageSiblingReturnType(op)} =")
                sb.appendLine("        throw NotImplementedError(\"$name.$pageName is not faked: override it in your fake\")")
            }
        }
        sb.appendLine("}")
        return sb.toString()
    }

    private fun generateKDoc(op: ParsedOperation): String {
        val sb = StringBuilder()
        val description = enrichDescription(op.description.lines().first())
        sb.appendLine("    /**")
        sb.appendLine("     * $description")
        op.noContentSuccessWhen?.let { condition ->
            val noun = (responseModelType(op) ?: "result").toHumanReadable()
            sb.appendLine("     *")
            sb.appendLine("     * Returns no $noun (null) when ${condition.trimEnd().removeSuffix(".")}.")
        }
        for (p in op.pathParams) {
            sb.appendLine("     * @param ${p.name.snakeToCamelCase()} ${p.description ?: "The ${p.name.toHumanReadable()}"}")
        }
        if (op.bodyProperties.isNotEmpty() && op.bodyContentType == "json") {
            sb.appendLine("     * @param body Request body")
        }
        if (op.bodyContentType == "octet-stream") {
            sb.appendLine("     * @param data Binary file data to upload")
            sb.appendLine("     * @param contentType MIME type of the file")
        }
        for (q in op.queryParams.filter { it.required }) {
            sb.appendLine("     * @param ${q.name.snakeToCamelCase()} ${q.description ?: q.name.toHumanReadable()}")
        }
        if (op.queryParams.any { !it.required } || (op.hasPagination && op.returnsArray)) {
            sb.appendLine("     * @param options Optional query parameters and pagination control")
        }
        sb.appendLine("     * @param requestOptions Per-call options carried to the transport on every request this call makes")
        sb.appendLine("     */")
        return sb.toString()
    }

    private fun generateMethod(op: ParsedOperation, serviceName: String): String {
        val sb = StringBuilder()

        val returnType = buildReturnType(op)
        // The interface declares the defaults; an override may not repeat them.
        val params = withRequestOptionsParam(buildParams(op)).withoutDefaults()

        sb.append(generateKDoc(op))

        // Method signature
        sb.appendLine("    override suspend fun ${op.methodName}($params): $returnType {")

        appendOperationInfo(sb, op, serviceName)

        // Build path with interpolated params
        val pathExpr = buildPathExpression(op)

        // Emit query string building if the operation has query params
        val hasQueryParams = op.queryParams.isNotEmpty()
        if (hasQueryParams) {
            sb.append(generateQueryBuilding(op))
        }
        val pathWithQuery = if (hasQueryParams) "$pathExpr + qs" else pathExpr

        val isPaginated = op.hasPagination && op.returnsArray

        if (isPaginated) {
            val entityType = responseModelType(op) ?: "JsonElement"

            // Convert custom options to PaginationOptions
            val hasOptionalQuery = op.queryParams.any { !it.required }
            val optionsArg = if (hasOptionalQuery) "options?.toPaginationOptions()" else "options"

            val paginatedSuffix = if (op.isAccountScoped) "" else "Root"
            sb.appendLine("        return requestPaginated(info, $optionsArg, requestOptions, {")
            sb.appendLine("            httpGet$paginatedSuffix($pathWithQuery, operationName = info.operation)")
            sb.appendLine("        }) { body ->")
            sb.appendLine("            json.decodeFromString<List<$entityType>>(body)")
            sb.appendLine("        }")
        } else if (op.returnsVoid) {
            sb.appendLine("        request(info, requestOptions, {")
            sb.append(generateHttpCall(op, pathWithQuery))
            sb.appendLine("        }) { Unit }")
        } else {
            // Main refuses an untyped response (checkTypedResponse) before any
            // output is touched; the JsonElement fallback serves only the
            // emitter's own unit tests, which build operations with no schema.
            val entityType = responseModelType(op) ?: "JsonElement"
            val decodeType = if (op.returnsArray) "List<$entityType>" else entityType

            // An operation with a second, bodiless success returns null on its 204.
            val requestFn = if (op.noContentSuccessWhen != null) "requestOrNoContent" else "request"
            sb.appendLine("        return $requestFn(info, requestOptions, {")
            sb.append(generateHttpCall(op, pathWithQuery))
            sb.appendLine("        }) { body ->")
            sb.appendLine("            json.decodeFromString<$decodeType>(body)")
            sb.appendLine("        }")
        }

        sb.appendLine("    }")

        return sb.toString()
    }

    private fun appendOperationInfo(sb: StringBuilder, op: ParsedOperation, serviceName: String) {
        val boardParam = op.pathParams.find { it.name == "boardId" }
        val resourceParam = op.pathParams.find { it.name != "boardId" && it.name.endsWith("Id") || it.name == "cardNumber" }
        val boardArg = if (boardParam != null) "boardId" else "null"
        val resourceArg = if (resourceParam != null) resourceParam.name.snakeToCamelCase() else "null"

        sb.appendLine("        val info = OperationInfo(")
        sb.appendLine("            service = \"$serviceName\",")
        sb.appendLine("            operation = \"${op.operationId}\",")
        sb.appendLine("            resourceType = \"${op.resourceType}\",")
        sb.appendLine("            isMutation = ${op.isMutation},")
        sb.appendLine("            boardId = $boardArg,")
        sb.appendLine("            resourceId = $resourceArg,")
        sb.appendLine("        )")
    }

    /**
     * Emits the page sibling of a link-paginated operation (README,
     * "Single-page reads"): the walking method's name with `Page` appended,
     * the walking method's path parameters, its required query parameters made
     * optional (a continuation stands in for them; without one, a missing one
     * is a usage error before any request), its optional query parameters in a
     * `<OperationId>PageOptions` that carries no item cap, and a trailing
     * `continuation`. It reads one page through `requestPage` with the same
     * first request the walk sends, the URL that request's path builds (for
     * the continuation's path check), and the same OperationInfo, so hooks
     * name the walking operation.
     */
    private fun generatePageSibling(op: ParsedOperation, serviceName: String): String {
        val sb = StringBuilder()
        val name = PageSiblings.methodName(op)
        val entityType = responseModelType(op) ?: "JsonElement"
        val requiredQuery = op.queryParams.filter { it.required }

        sb.append(pageSiblingKDoc(op))
        // The interface declares the defaults; an override may not repeat them.
        val params = pageSiblingParams(op).joinToString(", ").withoutDefaults()
        sb.appendLine("    override suspend fun $name($params): ${pageSiblingReturnType(op)} {")
        appendOperationInfo(sb, op, serviceName)

        val pathExpr = buildPathExpression(op)
        val hasQueryParams = op.queryParams.isNotEmpty()
        if (hasQueryParams) {
            sb.append(generateQueryBuilding(op))
        }
        val pathWithQuery = if (hasQueryParams) "$pathExpr + qs" else pathExpr
        val suffix = if (op.isAccountScoped) "" else "Root"

        val urlBuilder = if (op.isAccountScoped) "accountUrl" else "rootUrl"
        sb.appendLine("        return requestPage(info, continuation, $urlBuilder($pathExpr), requestOptions, {")
        for (q in requiredQuery) {
            val camelName = q.name.snakeToCamelCase()
            sb.appendLine("            if ($camelName == null) {")
            sb.appendLine("                throw FizzyException.Usage(\"$name requires $camelName unless a continuation is given\")")
            sb.appendLine("            }")
        }
        sb.appendLine("            httpGet$suffix($pathWithQuery, operationName = info.operation)")
        sb.appendLine("        }) { body ->")
        sb.appendLine("            json.decodeFromString<List<$entityType>>(body)")
        sb.appendLine("        }")
        sb.appendLine("    }")
        return sb.toString()
    }

    /** The page sibling's parameters, with the defaults the interface declares. */
    private fun pageSiblingParams(op: ParsedOperation): List<String> {
        val optionsClass = PageSiblings.optionsClassName(op)
        val parts = mutableListOf<String>()
        for (p in op.pathParams) parts += "${p.name.snakeToCamelCase()}: ${p.type}"
        for (q in op.queryParams.filter { it.required }) parts += "${q.name.snakeToCamelCase()}: ${q.type}? = null"
        if (optionsClass != null) parts += "options: $optionsClass? = null"
        parts += "continuation: String? = null"
        parts += REQUEST_OPTIONS_PARAM
        return parts
    }

    private fun pageSiblingReturnType(op: ParsedOperation): String = "Page<${responseModelType(op) ?: "JsonElement"}>"

    private fun pageSiblingKDoc(op: ParsedOperation): String {
        val sb = StringBuilder()
        val description = enrichDescription(op.description.lines().first())
        val optionsClass = PageSiblings.optionsClassName(op)
        val requiredQuery = op.queryParams.filter { it.required }

        sb.appendLine("    /**")
        sb.appendLine("     * $description -- one page.")
        sb.appendLine("     *")
        sb.appendLine("     * Sends exactly one request and returns that page's items with the")
        sb.appendLine("     * continuation for the next page; [${op.methodName}] walks every page instead.")
        for (p in op.pathParams) {
            sb.appendLine("     * @param ${p.name.snakeToCamelCase()} ${p.description ?: "The ${p.name.toHumanReadable()}"}")
        }
        for (q in requiredQuery) {
            sb.appendLine("     * @param ${q.name.snakeToCamelCase()} ${q.description ?: q.name.toHumanReadable()}; required for the first page")
            sb.appendLine("     *   (a usage error before any request without it), ignored when [continuation] is given")
        }
        if (optionsClass != null) {
            sb.appendLine("     * @param options Optional query parameters for the first page; ignored when [continuation] is given")
        }
        sb.appendLine("     * @param continuation The [Page.next] of a previous page of this operation, or null or")
        if (op.queryParams.isNotEmpty()) {
            sb.appendLine("     *   empty for the first page. When given, it is fetched verbatim and the query")
            sb.appendLine("     *   parameters above, required ones included, are ignored and need not be given:")
            sb.appendLine("     *   it already carries the query of the read it continues. Refused with")
            sb.appendLine("     *   [FizzyException.Usage] before any request unless it is")
        } else {
            sb.appendLine("     *   empty for the first page. When given, it is fetched verbatim. Refused with")
            sb.appendLine("     *   [FizzyException.Usage] before any request unless it is")
        }
        sb.appendLine("     *   an absolute URL on the configured base URL's origin whose path is the one")
        sb.appendLine("     *   this call's path parameters build: a continuation saved from another list,")
        sb.appendLine("     *   operation or account is refused, not read as this one.")
        sb.appendLine("     * @param requestOptions Per-call options carried to the transport on the request this call makes")
        sb.appendLine("     */")
        return sb.toString()
    }

    /**
     * Generates query string building code that calls BaseService.buildQueryString().
     */
    private fun generateQueryBuilding(op: ParsedOperation): String {
        val sb = StringBuilder()
        sb.appendLine("        val qs = buildQueryString(")
        for (q in op.queryParams) {
            val camelName = q.name.snakeToCamelCase()
            val accessor = if (q.required) camelName else "options?.$camelName"
            sb.appendLine("            \"${q.name}\" to $accessor,")
        }
        sb.appendLine("        )")
        return sb.toString()
    }

    private fun generateHttpCall(op: ParsedOperation, pathWithQuery: String): String {
        val sb = StringBuilder()
        val suffix = if (op.isAccountScoped) "" else "Root"

        when (op.httpMethod) {
            "GET" -> sb.appendLine("            httpGet$suffix($pathWithQuery, operationName = info.operation)")
            "POST" -> {
                if (op.bodyContentType == "octet-stream") {
                    sb.appendLine("            httpPostBinary($pathWithQuery, data, contentType)")
                } else if (op.bodyContentType == "json" && op.bodyProperties.isNotEmpty()) {
                    sb.appendLine("            httpPost$suffix($pathWithQuery, json.encodeToString(${buildBodySerializer(op)}), operationName = info.operation)")
                } else {
                    sb.appendLine("            httpPost$suffix($pathWithQuery, operationName = info.operation)")
                }
            }
            "PUT" -> {
                val bodyArg = if (op.bodyContentType == "json" && op.bodyProperties.isNotEmpty()) {
                    ", json.encodeToString(${buildBodySerializer(op)})"
                } else {
                    ""
                }
                sb.appendLine("            httpPut$suffix($pathWithQuery$bodyArg, operationName = info.operation)")
            }
            "DELETE" -> sb.appendLine("            httpDelete$suffix($pathWithQuery, operationName = info.operation)")
            "PATCH" -> {
                val bodyArg = if (op.bodyContentType == "json" && op.bodyProperties.isNotEmpty()) {
                    ", json.encodeToString(${buildBodySerializer(op)})"
                } else {
                    ""
                }
                sb.appendLine("            httpPatch$suffix($pathWithQuery$bodyArg, operationName = info.operation)")
            }
        }

        return sb.toString()
    }

    private fun buildPathExpression(op: ParsedOperation): String {
        // Replace path params like {projectId} with ${pathParam(projectId)}: each
        // argument escaped as exactly one path segment, and refused when it
        // cannot be one (BaseService.pathParam).
        var path = op.path
        for (p in op.pathParams) {
            path = path.replace("{${p.name}}", "\${pathParam(${p.name.snakeToCamelCase()})}")
        }
        return "\"$path\""
    }

    private fun buildBodySerializer(op: ParsedOperation): String {
        val props = op.bodyProperties
        if (props.isEmpty()) return "kotlinx.serialization.json.JsonObject(emptyMap())"

        return buildObjectExpression(props, "body", "            ")
    }

    /** A buildJsonObject over [props] read from [owner], nesting one level of indent per object member. */
    private fun buildObjectExpression(props: List<BodyProperty>, owner: String, indent: String): String {
        val sb = StringBuilder()
        sb.appendLine("kotlinx.serialization.json.buildJsonObject {")
        for (p in props) {
            val accessor = "$owner.${p.name.snakeToCamelCase()}"
            when {
                !p.required -> {
                    sb.appendLine("$indent    $accessor?.let { put(\"${p.name}\", ${putExpression(p, "it", "$indent    ")}) }")
                }
                else -> {
                    sb.appendLine("$indent    put(\"${p.name}\", ${putExpression(p, accessor, "$indent    ")})")
                }
            }
        }
        sb.append("$indent}")
        return sb.toString()
    }

    private fun putExpression(p: BodyProperty, accessor: String, indent: String): String =
        if (p.nested != null) buildObjectExpression(p.nested, accessor, indent) else jsonPutExpression(p.type, accessor)

    private fun jsonPutExpression(type: String, accessor: String): String = when (type) {
        "String" -> "kotlinx.serialization.json.JsonPrimitive($accessor)"
        "Int", "Long" -> "kotlinx.serialization.json.JsonPrimitive($accessor)"
        "Boolean" -> "kotlinx.serialization.json.JsonPrimitive($accessor)"
        "Double" -> "kotlinx.serialization.json.JsonPrimitive($accessor)"
        "JsonObject" -> "$accessor"
        else -> {
            if (type == "List<JsonObject>") {
                "kotlinx.serialization.json.JsonArray($accessor)"
            } else if (type.startsWith("List<")) {
                "kotlinx.serialization.json.JsonArray($accessor.map { kotlinx.serialization.json.JsonPrimitive(it) })"
            } else {
                "kotlinx.serialization.json.JsonPrimitive($accessor.toString())"
            }
        }
    }

    private fun buildReturnType(op: ParsedOperation): String {
        if (op.returnsVoid) return "Unit"

        val entityType = responseModelType(op)

        // A second success with no body (x-fizzy-no-content-success): the
        // model, or null on that 204. The parser admits it only on a single model.
        if (op.noContentSuccessWhen != null) return "${entityType ?: "JsonElement"}?"

        return when {
            entityType != null && op.returnsArray && op.hasPagination -> "ListResult<$entityType>"
            entityType != null && op.returnsArray -> "List<$entityType>"
            op.returnsArray && op.hasPagination -> "ListResult<JsonElement>"
            entityType != null -> entityType
            else -> "JsonElement"
        }
    }

    /**
     * The Kotlin type a response decodes into ([OpenApiParser.responseModelSchema]
     * under its model name), the item type for an array or a paged walk, or null
     * when the response has no model.
     */
    private fun responseModelType(op: ParsedOperation): String? =
        op.responseSchemaRef?.let { api.responseModelSchema(it) }?.let { api.modelTypeName(it) }

    /**
     * Refuses an operation with a body that would return untyped `JsonElement`:
     * a response the generator can find no model for. Swift types every such
     * response, and an untyped one enforces no contract at all, so a spec that
     * lies about its shape could not fail in Kotlin. Main runs this over every
     * operation before it cleans the output directories, so a refused run
     * leaves the previous output in place.
     */
    fun checkTypedResponse(op: ParsedOperation) {
        if (op.returnsVoid) return
        val returnType = buildReturnType(op)
        require(responseModelType(op) != null && "JsonElement" !in returnType) {
            "${op.operationId}: the response ${op.responseSchemaRef} resolves to no model (return type $returnType); " +
                "give it an object model or an array of one in the spec"
        }
    }

    private fun buildParams(op: ParsedOperation): String {
        val parts = mutableListOf<String>()

        // Path params
        for (p in op.pathParams) {
            parts += "${p.name.snakeToCamelCase()}: ${p.type}"
        }

        // Body param
        if (op.bodyContentType == "json" && op.bodyProperties.isNotEmpty()) {
            val bodyClassName = buildBodyClassName(op)
            parts += "body: $bodyClassName"
        }

        // Binary upload
        if (op.bodyContentType == "octet-stream") {
            parts += "data: ByteArray"
            parts += "contentType: String"
        }

        // Required query params
        for (q in op.queryParams.filter { it.required }) {
            parts += "${q.name.snakeToCamelCase()}: ${q.type}"
        }

        // Optional: query params + pagination
        val hasOptionalQuery = op.queryParams.any { !it.required }
        val hasPagination = op.hasPagination && op.returnsArray
        if (hasOptionalQuery || hasPagination) {
            val optionsClassName = buildOptionsClassName(op, hasPagination, hasOptionalQuery)
            parts += "options: $optionsClassName? = null"
        }

        return parts.joinToString(", ")
    }

    private fun buildBodyClassName(op: ParsedOperation): String =
        "${op.operationId}Body"

    private fun buildOptionsClassName(op: ParsedOperation, hasPagination: Boolean, hasOptionalQuery: Boolean): String =
        when {
            hasPagination && !hasOptionalQuery -> "PaginationOptions"
            else -> "${op.operationId}Options"
        }

    private fun enrichDescription(desc: String): String {
        var result = desc.replace(Regex("""\s*\(returns \d+ [^)]+\)"""), "")
        return result
    }
}

private fun String.toHumanReadable(): String {
    if (endsWith("Id")) {
        return removeSuffix("Id")
            .replace(Regex("([a-z])([A-Z])"), "$1 $2")
            .lowercase() + " ID"
    }
    if (this == "cardNumber") return "card number"
    return replace("_", " ")
        .replace(Regex("([a-z])([A-Z])"), "$1 $2")
        .lowercase()
}
