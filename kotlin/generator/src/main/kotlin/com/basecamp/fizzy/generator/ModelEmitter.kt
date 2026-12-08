package com.basecamp.fizzy.generator

import kotlinx.serialization.json.*

/**
 * Generates @Serializable data classes from OpenAPI entity schemas.
 */
class ModelEmitter(private val api: OpenApiParser) {

    /**
     * Generate a Kotlin model file for a given entity schema.
     * Returns null if the schema can't be generated (e.g., not an object type).
     */
    fun generateModel(schemaName: String, typeName: String): String? {
        val schema = api.getSchema(schemaName) ?: return null
        val type = schema["type"]?.jsonPrimitive?.content

        // Skip non-object schemas
        if (type != "object") return null

        val properties = schema["properties"]?.jsonObject ?: return null
        if (properties.isEmpty()) return null

        val requiredFields = schema["required"]?.jsonArray
            ?.map { it.jsonPrimitive.content }
            ?.toSet()
            ?: emptySet()

        // Required fields first (no defaults), then optional fields (with defaults)
        val requiredProps = mutableListOf<Pair<String, JsonObject>>()
        val optionalProps = mutableListOf<Pair<String, JsonObject>>()
        for ((propName, propSchema) in properties) {
            if (propName in requiredFields) {
                requiredProps += propName to propSchema.jsonObject
            } else {
                optionalProps += propName to propSchema.jsonObject
            }
        }

        val propLines = mutableListOf<String>()
        var usesSerialName = false
        var usesJsonElement = false
        var usesJsonObject = false
        val resolvedTypes = mutableListOf<String>()
        for ((propName, propObj) in requiredProps + optionalProps) {
            val isRequired = propName in requiredFields
            val kotlinType = try {
                resolvePropertyType(propObj, isRequired)
            } catch (e: IllegalArgumentException) {
                throw IllegalArgumentException("$schemaName.$propName: ${e.message}", e)
            }
            resolvedTypes += kotlinType
            val camelName = propName.snakeToCamelCase()
            val needsSerialName = camelName != propName
            usesSerialName = usesSerialName || needsSerialName
            usesJsonElement = usesJsonElement || kotlinType.contains("JsonElement")
            usesJsonObject = usesJsonObject || kotlinType.contains("JsonObject")

            val propLine = buildString {
                if (needsSerialName) {
                    append("    @SerialName(\"$propName\") ")
                } else {
                    append("    ")
                }
                append("val $camelName: $kotlinType")
                if (!isRequired) {
                    append(" = ${defaultValue(kotlinType)}")
                }
            }
            propLines += propLine
        }

        val usesInstant = resolvedTypes.any { Regex("\\bInstant\\b").containsMatchIn(it) }

        val lines = mutableListOf<String>()
        if (usesInstant) {
            // Not the stdlib's own Instant serializer: it throws an
            // IllegalArgumentException on a malformed value, which the decode
            // seam (BaseService) does not map. WireInstantSerializer fails as a
            // SerializationException, which it does.
            lines += "@file:kotlinx.serialization.UseSerializers(com.basecamp.fizzy.serialization.WireInstantSerializer::class)"
            lines += ""
        }
        lines += "package com.basecamp.fizzy.generated.models"
        lines += ""
        if (usesSerialName) lines += "import kotlinx.serialization.SerialName"
        lines += "import kotlinx.serialization.Serializable"
        if (usesJsonElement) lines += "import kotlinx.serialization.json.JsonElement"
        if (usesJsonObject) lines += "import kotlinx.serialization.json.JsonObject"
        if (usesInstant) lines += "import kotlin.time.Instant"
        lines += ""
        lines += "/**"
        lines += if (typeName.endsWith("ResponseContent")) {
            " * The body of a ${typeName.removeSuffix("ResponseContent")} response."
        } else {
            " * $typeName entity from the Fizzy API."
        }
        lines += " *"
        lines += " * @generated from OpenAPI spec -- do not edit directly"
        lines += " */"
        lines += "@Serializable"
        lines += "data class $typeName("
        lines += propLines.joinToString(",\n")
        lines += ")"

        return lines.joinToString("\n") + "\n"
    }

    /**
     * Resolves a property schema to the appropriate Kotlin type.
     * Required fields are non-nullable; optional fields are nullable with defaults.
     */
    private fun resolvePropertyType(schema: JsonObject, isRequired: Boolean = false): String {
        val ref = schema["\$ref"]?.jsonPrimitive?.content
        if (ref != null) {
            val refName = api.resolveRef(ref)
            // An open enum: a class over the raw string (EnumEmitter).
            if (api.isOpenEnum(refName)) return if (isRequired) refName else "$refName?"
            val typeName = TYPE_ALIASES[refName] ?: run {
                val refSchema = api.getSchema(refName)
                val hasProperties = refSchema?.get("properties")?.jsonObject?.isNotEmpty() == true
                if (hasProperties) refName else return if (isRequired) "JsonObject" else "JsonObject?"
            }
            return if (isRequired) typeName else "$typeName?"
        }

        return when (schema["type"]?.jsonPrimitive?.content) {
            "integer" -> when (schema["format"]?.jsonPrimitive?.content) {
                "int64" -> "Long"
                else -> "Int"
            }
            "boolean" -> "Boolean"
            "number" -> "Double"
            "string" -> api.stringFormatType(schema).let { if (isRequired) it else "$it?" }
            "array" -> {
                val itemType = resolveArrayItemType(schema["items"]?.jsonObject)
                "List<$itemType>"
            }
            "object" -> if (isRequired) "JsonObject" else "JsonObject?"
            else -> if (isRequired) "JsonElement" else "JsonElement?"
        }
    }

    private fun resolveArrayItemType(items: JsonObject?): String {
        if (items == null) return "JsonElement"
        val ref = items["\$ref"]?.jsonPrimitive?.content
        if (ref != null) {
            val refName = api.resolveRef(ref)
            if (api.isOpenEnum(refName)) return refName
            return TYPE_ALIASES[refName] ?: run {
                val refSchema = api.getSchema(refName)
                val hasProperties = refSchema?.get("properties")?.jsonObject?.isNotEmpty() == true
                if (hasProperties) refName else "JsonObject"
            }
        }
        return when (items["type"]?.jsonPrimitive?.content) {
            "integer" -> when (items["format"]?.jsonPrimitive?.content) {
                "int64" -> "Long"
                else -> "Int"
            }
            "boolean" -> "Boolean"
            "string" -> api.stringFormatType(items)
            else -> "JsonElement"
        }
    }

    private fun defaultValue(type: String): String = when {
        type == "Boolean" -> "false"
        type == "Int" -> "0"
        type == "Long" -> "0L"
        type == "Double" -> "0.0"
        type.startsWith("List<") -> "emptyList()"
        type.endsWith("?") -> "null"
        else -> "null"
    }
}
