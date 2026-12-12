package com.basecamp.fizzy.generator

/**
 * Generates body request classes and options classes for each operation
 * that needs them.
 */
class TypeEmitter {

    /**
     * Generate all body and options classes for a set of services.
     * Returns the Kotlin source for a single file containing all types.
     */
    fun generateTypes(services: Map<String, ServiceDefinition>): String {
        PageSiblings.checkClassNames(services.values)

        val sb = StringBuilder()

        sb.appendLine("package com.basecamp.fizzy.generated.services")
        sb.appendLine()
        sb.appendLine("import com.basecamp.fizzy.PaginationOptions")
        sb.appendLine("import kotlinx.serialization.Serializable")
        sb.appendLine("import kotlinx.serialization.json.JsonObject")
        sb.appendLine()
        sb.appendLine("/**")
        sb.appendLine(" * Request body and options classes for generated service methods.")
        sb.appendLine(" *")
        sb.appendLine(" * @generated from OpenAPI spec -- do not edit directly")
        sb.appendLine(" */")
        sb.appendLine()

        val generatedBodies = mutableSetOf<String>()
        val generatedOptions = mutableSetOf<String>()

        for ((_, service) in services.entries.sortedBy { it.key }) {
            for (op in service.operations) {
                // Body class
                if (op.bodyContentType == "json" && op.bodyProperties.isNotEmpty()) {
                    val className = "${op.operationId}Body"
                    if (className !in generatedBodies) {
                        generatedBodies += className
                        sb.append(generateBodyClass(op, className))
                        sb.appendLine()
                    }
                    for (nested in nestedBodyClasses(op.bodyProperties)) {
                        if (nested.type !in generatedBodies) {
                            generatedBodies += nested.type
                            sb.append(generateClass("/** The `${nested.name}` member of a request body. */", nested.type, nested.nested!!))
                            sb.appendLine()
                        }
                    }
                }

                // Options class
                val hasOptionalQuery = op.queryParams.any { !it.required }
                val hasPagination = op.hasPagination && op.returnsArray
                if (hasOptionalQuery || hasPagination) {
                    val className = if (hasPagination && !hasOptionalQuery) {
                        // Just uses PaginationOptions directly
                        continue
                    } else {
                        "${op.operationId}Options"
                    }
                    if (className !in generatedOptions) {
                        generatedOptions += className
                        sb.append(generateOptionsClass(op, className, hasPagination))
                        sb.appendLine()
                    }
                }

                // The page sibling's options (README, "Single-page reads"): the
                // same optional query parameters with no item cap, because a
                // page read never trims the page whose continuation it hands
                // out. PageSiblings.checkClassNames has already refused a name
                // any other generated class takes.
                val pageClassName = if (PageSiblings.hasSibling(op)) PageSiblings.optionsClassName(op) else null
                if (pageClassName != null && pageClassName !in generatedOptions) {
                    generatedOptions += pageClassName
                    sb.append(generateOptionsClass(op, pageClassName, hasPagination = false, pageSibling = true))
                    sb.appendLine()
                }
            }
        }

        return sb.toString()
    }

    private fun generateBodyClass(op: ParsedOperation, className: String): String =
        generateClass("/** Request body for ${op.operationId}. */", className, op.bodyProperties)

    private fun generateClass(doc: String, className: String, props: List<BodyProperty>): String {
        val sb = StringBuilder()
        sb.appendLine(doc)
        sb.appendLine("data class $className(")

        val lines = mutableListOf<String>()
        for (p in props) {
            val camelName = p.name.snakeToCamelCase()
            val type = mapBodyPropertyType(p)
            val nullable = if (!p.required) "?" else ""
            val default = if (!p.required) " = null" else ""
            lines += "    val $camelName: $type$nullable$default"
        }

        sb.appendLine(lines.joinToString(",\n"))
        // basecamp-sdk SPEC.md §9 "Bearer Members Render Redacted": a body's
        // toString redacts what a model's does.
        val toString = redactedToString(className, props.map { RenderedMember(it.name.snakeToCamelCase(), it.redacted, nullable = !it.required) })
        if (toString == null) {
            sb.appendLine(")")
        } else {
            sb.appendLine(") {")
            sb.appendLine(toString)
            sb.appendLine("}")
        }
        return sb.toString()
    }

    private fun generateOptionsClass(
        op: ParsedOperation,
        className: String,
        hasPagination: Boolean,
        pageSibling: Boolean = false,
    ): String {
        val sb = StringBuilder()
        val optionalParams = op.queryParams.filter { !it.required }

        if (pageSibling) {
            sb.appendLine("/** Options for the page sibling of ${op.operationId}: its query parameters, with no item cap. */")
        } else {
            sb.appendLine("/** Options for ${op.operationId}. */")
        }
        sb.appendLine("data class $className(")

        val lines = mutableListOf<String>()
        for (q in optionalParams) {
            val camelName = q.name.snakeToCamelCase()
            lines += "    val $camelName: ${q.type}? = null"
        }
        if (hasPagination) {
            lines += "    val maxItems: Int? = null"
        }

        sb.appendLine(lines.joinToString(",\n"))
        sb.appendLine(") {")

        // Convert to PaginationOptions if needed
        if (hasPagination) {
            sb.appendLine("    fun toPaginationOptions(): PaginationOptions = PaginationOptions(maxItems = maxItems)")
        }

        sb.appendLine("}")
        return sb.toString()
    }

    private fun mapBodyPropertyType(p: BodyProperty): String = if (p.nested != null) p.type else when (p.type) {
        "Long" -> "Long"
        "Int" -> "Int"
        "Boolean" -> "Boolean"
        "Double" -> "Double"
        "String" -> "String"
        "JsonObject" -> "JsonObject"
        "List<Long>" -> "List<Long>"
        "List<Int>" -> "List<Int>"
        "List<String>" -> "List<String>"
        "List<JsonObject>" -> "List<JsonObject>"
        else -> {
            if (p.type.startsWith("List<")) p.type
            else "String"
        }
    }
}
