package com.basecamp.fizzy.generator

import kotlinx.serialization.json.*

/**
 * Generates Metadata.kt with per-operation retry configuration from behavior-model.json,
 * and the literal path segments of every route in openapi.json.
 */
class MetadataEmitter {

    data class RetryConfig(
        val max: Int,
        val baseDelayMs: Long,
        val backoff: String,
        val retryOn: List<Int>,
    )

    data class OperationConfig(
        val operationId: String,
        val idempotent: Boolean,
        val retry: RetryConfig?,
    )

    fun parse(behaviorModel: JsonObject): List<OperationConfig> {
        val operations = behaviorModel["operations"]?.jsonObject ?: return emptyList()

        return operations.entries.map { (opId, config) ->
            val obj = config.jsonObject
            val idempotent = obj["idempotent"]?.jsonPrimitive?.boolean ?: false
            val retry = obj["retry"]?.jsonObject?.let { r ->
                val max = r["max"]?.jsonPrimitive?.intOrNull ?: return@let null
                val retryOnElement = r["retry_on"]
                val retryOn = if (retryOnElement is kotlinx.serialization.json.JsonArray) {
                    retryOnElement.mapNotNull { it.jsonPrimitive.intOrNull }
                } else {
                    emptyList()
                }
                RetryConfig(
                    max = max,
                    baseDelayMs = r["base_delay_ms"]?.jsonPrimitive?.longOrNull ?: 1000L,
                    backoff = r["backoff"]?.jsonPrimitive?.contentOrNull ?: "none",
                    retryOn = retryOn,
                )
            }
            OperationConfig(opId, idempotent, retry)
        }.sortedBy { it.operationId }
    }

    /**
     * Every literal segment of every path in [openapi], `.json` removed: what a logger
     * may print of a request path. A `{param}` segment is a value, never a literal.
     */
    fun routeLiterals(openapi: JsonObject): List<String> =
        openapi["paths"]?.jsonObject?.keys.orEmpty()
            .flatMap { it.split('/') }
            .map { it.removeSuffix(".json") }
            .filter { it.isNotEmpty() && '{' !in it && '}' !in it }
            .distinct()
            .sorted()

    fun generate(configs: List<OperationConfig>, routeLiterals: List<String> = emptyList()): String {
        val sb = StringBuilder()

        sb.appendLine("package com.basecamp.fizzy.generated")
        sb.appendLine()
        sb.appendLine("/**")
        sb.appendLine(" * Per-operation metadata from behavior-model.json.")
        sb.appendLine(" *")
        sb.appendLine(" * @generated from behavior-model.json -- do not edit directly")
        sb.appendLine(" */")
        sb.appendLine("object Metadata {")
        sb.appendLine()
        sb.appendLine("    data class RetryConfig(")
        sb.appendLine("        val maxRetries: Int,")
        sb.appendLine("        val baseDelayMs: Long,")
        sb.appendLine("        val backoff: String,")
        sb.appendLine("        val retryOn: Set<Int>,")
        sb.appendLine("    )")
        sb.appendLine()
        sb.appendLine("    data class OperationConfig(")
        sb.appendLine("        val idempotent: Boolean,")
        sb.appendLine("        val retry: RetryConfig?,")
        sb.appendLine("    )")
        sb.appendLine()
        sb.appendLine("    val operations: Map<String, OperationConfig> = mapOf(")

        for (config in configs) {
            val retryStr = if (config.retry != null) {
                val r = config.retry
                "RetryConfig(${r.max}, ${r.baseDelayMs}L, \"${r.backoff}\", setOf(${r.retryOn.joinToString(", ")}))"
            } else {
                "null"
            }
            sb.appendLine("        \"${config.operationId}\" to OperationConfig(${config.idempotent}, $retryStr),")
        }

        sb.appendLine("    )")
        sb.appendLine()
        sb.appendLine("    /**")
        sb.appendLine("     * The literal segments of every route, `.json` removed. A shipped logger prints")
        sb.appendLine("     * a path segment only when it is one of these.")
        sb.appendLine("     */")
        sb.appendLine("    internal val routeLiterals: Set<String> = setOf(")
        for (literal in routeLiterals) {
            sb.appendLine("        \"$literal\",")
        }
        sb.appendLine("    )")
        sb.appendLine("}")

        return sb.toString()
    }
}
