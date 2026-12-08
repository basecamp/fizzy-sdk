package com.basecamp.fizzy.generator

import kotlinx.serialization.json.*

/** The marker a date-or-date-time member would carry (basecamp-sdk's FlexibleTime). */
internal const val DATE_OR_DATE_TIME = "x-fizzy-date-or-date-time"

/**
 * Every place in the document that carries a wire format with no Kotlin mapping
 * (`format: date`, or the date-or-instant marker), as one "location: problem"
 * line each; empty when there is none. The whole document is walked (component
 * schemas, request bodies and inline parameter schemas alike), so a query
 * parameter can't slip through as a String where only response models are
 * checked. Main stops on any before it parses or cleans anything.
 */
internal fun wireFormatProblems(element: JsonElement, location: String = ""): List<String> = when (element) {
    is JsonArray -> element.flatMapIndexed { i, item -> wireFormatProblems(item, "$location[$i]") }
    is JsonObject -> buildList {
        if ((element["format"] as? JsonPrimitive)?.takeIf { it.isString }?.content == "date") {
            add("$location: format: date has no Kotlin mapping yet; port basecamp-sdk's CalendarDate when Fizzy renders one")
        }
        if (element.containsKey(DATE_OR_DATE_TIME)) {
            add("$location: $DATE_OR_DATE_TIME has no Kotlin mapping yet; port basecamp-sdk's FlexibleTime when Fizzy renders one")
        }
        for (key in element.keys.sorted()) {
            addAll(wireFormatProblems(element.getValue(key), if (location.isEmpty()) key else "$location.$key"))
        }
    }
    else -> emptyList()
}

/**
 * Parses the OpenAPI spec JSON into structured data.
 */
class OpenApiParser(private val root: JsonObject) {
    private val schemas: JsonObject = root["components"]!!
        .jsonObject["schemas"]!!
        .jsonObject

    val paths: JsonObject = root["paths"]!!.jsonObject

    fun resolveRef(ref: String): String = ref.substringAfterLast("/")

    fun getSchema(name: String): JsonObject? = schemas[name]?.jsonObject

    /** Whether a component is an object model: `type: object` with properties. */
    fun isObjectModel(schema: JsonObject?): Boolean =
        schema != null &&
            (schema["type"] as? JsonPrimitive)?.contentOrNull == "object" &&
            (schema["properties"] as? JsonObject)?.isNotEmpty() == true

    /**
     * The Kotlin model name of a component, or null when it has none: for an
     * object model, its [TYPE_ALIASES] name, else its own name, the name Swift
     * gives it too. An alias whose component is absent or not an object model
     * names no model, since none would be emitted. An error body is never a model.
     */
    fun modelTypeName(schemaName: String): String? =
        schemaName
            .takeIf { !it.endsWith("ErrorResponseContent") && isObjectModel(getSchema(it)) }
            ?.let { TYPE_ALIASES[it] ?: it }

    /**
     * The component a response decodes into: the entity
     * [findUnderlyingEntitySchema] finds, else, for an inline object envelope,
     * the response schema itself (`<Op>ResponseContent`), the model Swift
     * returns for it. Null only for a response with no model.
     */
    fun responseModelSchema(schemaRef: String): String? =
        findUnderlyingEntitySchema(schemaRef)
            ?: schemaRef.takeIf { modelTypeName(it) != null }

    /**
     * Find the underlying entity schema for a ResponseContent type: the target
     * of a `$ref`, or an array's items, when that target is a model
     * ([modelTypeName]).
     * E.g., "GetCardResponseContent" -> "Card" (via $ref)
     * E.g., "ListCardsResponseContent" -> "Card" (via array items $ref)
     */
    fun findUnderlyingEntitySchema(schemaRef: String): String? {
        val schema = getSchema(schemaRef) ?: return null

        // Direct $ref to a model
        val directRef = schema["\$ref"]?.jsonPrimitive?.content
        if (directRef != null) {
            val refName = resolveRef(directRef)
            if (modelTypeName(refName) != null) return refName
        }

        // Array of models
        if (schema["type"]?.jsonPrimitive?.content == "array") {
            val itemsRef = schema["items"]?.jsonObject?.get("\$ref")?.jsonPrimitive?.content
            if (itemsRef != null) {
                val refName = resolveRef(itemsRef)
                if (modelTypeName(refName) != null) return refName
            }
        }

        return null
    }

    /**
     * Whether a component is an open enum: a string `enum` list carrying
     * `x-fizzy-open-enum: true` (basecamp-sdk SPEC.md §10, Open Enums). An enum
     * component WITHOUT the marker is refused by [openEnumSchemas] rather than
     * read here as closed: the mapper stamps every enum shape, so a missing
     * marker means the spec pipeline changed under this generator.
     */
    fun isOpenEnum(name: String): Boolean {
        val schema = getSchema(name) ?: return false
        return schema["enum"] is JsonArray &&
            (schema[OPEN_ENUM] as? JsonPrimitive)?.takeUnless { it.isString }?.booleanOrNull == true
    }

    /**
     * Every open-enum component as name -> its known values, in spec order,
     * sorted by name. Refuses an enum component that is not marked open, or
     * whose values are not all strings.
     */
    fun openEnumSchemas(): List<Pair<String, List<String>>> =
        schemas.entries.mapNotNull { (name, value) ->
            val schema = value as? JsonObject ?: return@mapNotNull null
            val values = schema["enum"] as? JsonArray ?: return@mapNotNull null
            require(isOpenEnum(name)) {
                "enum component $name lacks $OPEN_ENUM: true; every enum is open"
            }
            name to values.map { v ->
                require(v is JsonPrimitive && v.isString) { "enum component $name has a non-string value $v" }
                v.content
            }
        }.sortedBy { it.first }

    /**
     * The Kotlin type for a string schema in a response model, keyed on
     * `format` alone: `date-time` is the stdlib's [kotlin.time.Instant];
     * anything without a format stays a String.
     *
     * `format: date` and the date-or-instant marker are refused rather than
     * read as a String: Fizzy renders no such member today, and a silent String
     * would ship a typed-looking field untyped. When one appears, port
     * basecamp-sdk's CalendarDate (or FlexibleTime) along with it.
     */
    fun stringFormatType(schema: JsonObject): String {
        require((schema[DATE_OR_DATE_TIME] as? JsonPrimitive)?.takeUnless { it.isString }?.booleanOrNull != true) {
            "$DATE_OR_DATE_TIME has no Kotlin mapping yet; port basecamp-sdk's FlexibleTime when Fizzy renders one"
        }
        return when ((schema["format"] as? JsonPrimitive)?.contentOrNull) {
            "date-time" -> "Instant"
            "date" -> throw IllegalArgumentException(
                "format: date has no Kotlin mapping yet; port basecamp-sdk's CalendarDate when Fizzy renders one"
            )
            else -> "String"
        }
    }

    /**
     * Resolves a schema property type to a Kotlin type string.
     */
    fun schemaToKotlinType(schema: JsonObject): String {
        val ref = schema["\$ref"]?.jsonPrimitive?.content
        if (ref != null) return "JsonObject"

        return when (schema["type"]?.jsonPrimitive?.content) {
            "integer" -> when (schema["format"]?.jsonPrimitive?.content) {
                "int64" -> "Long"
                else -> "Int"
            }
            "boolean" -> "Boolean"
            "number" -> "Double"
            "array" -> {
                val itemType = schema["items"]?.jsonObject?.let { schemaToKotlinType(it) } ?: "JsonElement"
                "List<$itemType>"
            }
            "object" -> "JsonObject"
            else -> "String"
        }
    }

    /**
     * Gets the Fizzy type hint from x-fizzy-type, if present.
     */
    fun getFizzyType(schema: JsonObject): String? =
        schema["x-fizzy-type"]?.jsonPrimitive?.content
}
