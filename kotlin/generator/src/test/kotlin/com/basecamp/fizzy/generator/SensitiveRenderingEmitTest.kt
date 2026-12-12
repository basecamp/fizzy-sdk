package com.basecamp.fizzy.generator

import java.io.File
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertTrue
import kotlinx.serialization.json.*

/**
 * basecamp-sdk SPEC.md §9 "Bearer Members Render Redacted" (ported from
 * basecamp-sdk#1234): every model in openapi.json with a member whose
 * x-fizzy-sensitive says bearer gets a toString that renders each such member
 * as [REDACTED]. Read from the real spec, so a member marked tomorrow is held
 * to it too.
 */
class SensitiveRenderingEmitTest {

    private val document: JsonObject = run {
        var dir: File? = File("").absoluteFile
        while (dir != null && !File(dir, "openapi.json").isFile) dir = dir.parentFile
        requireNotNull(dir) { "openapi.json not found above the working directory" }
        Json.parseToJsonElement(File(dir, "openapi.json").readText()).jsonObject
    }
    private val api = OpenApiParser(collapseOpenEnums(document))

    @Test
    fun everyModelWithARedactedMemberRendersItRedacted() {
        val schemas = document["components"]!!.jsonObject["schemas"]!!.jsonObject
        val redacted = schemas.mapValues { (_, schema) ->
            schema.jsonObject["properties"]?.jsonObject.orEmpty()
                // Read the flag here, not through the generator's isRedactedMember,
                // so a regression in that reader cannot remove its own expectation.
                .filterValues { it.jsonObject["x-fizzy-sensitive"]?.jsonObject?.get("bearer")?.toString() == "true" }.keys
        }.filterValues { it.isNotEmpty() }
        assertTrue("SessionAuthorization" in redacted, "openapi.json marks no SessionAuthorization member bearer; the reader is broken")

        var models = 0
        for ((name, members) in redacted) {
            if (name.endsWith("RequestContent")) continue // a request body; TypeEmitter, held by SensitiveRenderingTest
            val src = ModelEmitter(api).generateModel(name, name) ?: error("$name: no model emitted")
            assertTrue("override fun toString()" in src, "$name: no redacting toString")
            for (member in members) {
                val camel = member.snakeToCamelCase()
                assertTrue(
                    Regex("""\b$camel=\$\{if \($camel\.is(NullOr)?Empty\(\)\) $camel else "\[REDACTED]"}""").containsMatchIn(src),
                    "$name.$member does not render redacted:\n$src",
                )
            }
            models++
        }
        // AccessToken, PendingAuthentication, SessionAuthorization, Webhook.
        assertTrue(models >= 4, "only $models models checked")
    }

    @Test
    fun aModelWithOnlyNonBearerSensitiveMembersKeepsTheDataClassToString() {
        // A user's email address is sensitive pii with redact, not bearer.
        val src = ModelEmitter(api).generateModel("User", "User")!!
        assertTrue("x-fizzy-sensitive" in document.toString())
        assertTrue("toString" !in src, src)
    }

    private fun single(name: String, member: JsonObject, required: Boolean = true) = OpenApiParser(
        buildJsonObject {
            putJsonObject("components") {
                putJsonObject("schemas") {
                    putJsonObject(name) {
                        put("type", "object")
                        putJsonObject("properties") { put("secret", member); put("label", buildJsonObject { put("type", "string") }) }
                        if (required) putJsonArray("required") { add("secret"); add("label") }
                    }
                }
            }
            putJsonObject("paths") {}
        },
    )

    private fun str(sensitive: JsonObject?, type: String = "string") = buildJsonObject {
        put("type", type)
        if (sensitive != null) put("x-fizzy-sensitive", sensitive)
    }

    @Test
    fun aRequiredBearerChecksEmptyAndAnOptionalOneNullOrEmpty() {
        val bearer = buildJsonObject { put("category", "credential"); put("redact", true); put("bearer", true) }
        val required = ModelEmitter(single("Held", str(bearer))).generateModel("Held", "Held")!!
        assertTrue(
            """"Held(secret=${'$'}{if (secret.isEmpty()) secret else "[REDACTED]"}, label=${'$'}{label})"""" in required,
            required,
        )
        val optional = ModelEmitter(single("Held", str(bearer), required = false)).generateModel("Held", "Held")!!
        assertTrue("secret.isNullOrEmpty()" in optional, optional)
    }

    @Test
    fun onlyAJsonTrueBearerCounts() {
        for (flag in listOf(JsonPrimitive("true"), JsonPrimitive(false), JsonNull)) {
            val sensitive = buildJsonObject { put("category", "credential"); put("redact", true); put("bearer", flag) }
            val src = ModelEmitter(single("Held", str(sensitive))).generateModel("Held", "Held")!!
            assertTrue("toString" !in src, "bearer = $flag:\n$src")
        }
        val redactOnly = buildJsonObject { put("category", "credential"); put("redact", true) }
        assertTrue("toString" !in ModelEmitter(single("Held", str(redactOnly))).generateModel("Held", "Held")!!)
    }

    @Test
    fun aBearerThatIsNotAStringIsRefused() {
        val bearer = buildJsonObject { put("category", "credential"); put("bearer", true) }
        val e = assertFailsWith<IllegalArgumentException> {
            ModelEmitter(single("Held", str(bearer, "integer"))).generateModel("Held", "Held")
        }
        assertEquals("Held.secret is a bearer member of type Int; only a String renders redacted", e.message)
    }
}
