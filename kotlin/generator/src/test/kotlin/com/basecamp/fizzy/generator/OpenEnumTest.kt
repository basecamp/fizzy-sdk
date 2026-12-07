package com.basecamp.fizzy.generator

import java.io.File
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertTrue
import kotlinx.serialization.json.*

/**
 * Open enums and typed dates in the generator: the identifier mapping, the
 * collision refusal, the refusal of an enum the spec did not mark open, the
 * format mapping (date-time to Instant, keyed on format alone), and the
 * refusal of the date formats Fizzy has no Kotlin type for yet.
 */
class OpenEnumTest {

    private fun api(vararg schemas: Pair<String, JsonObject>) = OpenApiParser(
        buildJsonObject {
            putJsonObject("components") {
                putJsonObject("schemas") { schemas.forEach { (n, s) -> put(n, s) } }
            }
            putJsonObject("paths") {}
        }
    )

    private fun enumSchema(vararg values: String, open: Boolean = true) = buildJsonObject {
        put("type", "string")
        putJsonArray("enum") { values.forEach { add(it) } }
        if (open) put("x-fizzy-open-enum", true)
    }

    private fun model(vararg props: Pair<String, JsonObject>, required: List<String> = emptyList()) = buildJsonObject {
        put("type", "object")
        putJsonArray("required") { required.forEach { add(it) } }
        putJsonObject("properties") { props.forEach { (n, s) -> put(n, s) } }
    }

    private fun str(vararg extra: Pair<String, JsonElement>) = buildJsonObject {
        put("type", "string")
        extra.forEach { (k, v) -> put(k, v) }
    }

    @Test
    fun constantNames() {
        assertEquals("ACTIVE", enumConstantName("active"))
        assertEquals("ADMIN", enumConstantName("admin"))
        assertEquals("ACCESS_ONLY", enumConstantName("access_only"))
        assertEquals("EVERY_FEW_HOURS", enumConstantName("every_few_hours"))
        assertEquals("CHAT_LINES_TEXT", enumConstantName("Chat::Lines::Text"))
        assertEquals("AUTOLINKED_IMAGE", enumConstantName("AutolinkedImage"))
        assertEquals("_2FA", enumConstantName("2fa"))
    }

    @Test
    fun collidingIdentifiersAreRefused() {
        val a = api("Clash" to enumSchema("in_progress", "In::Progress"))
        val (name, values) = a.openEnumSchemas().single()
        val e = assertFailsWith<IllegalArgumentException> { EnumEmitter(a).generateEnum(name, values) }
        assertTrue("IN_PROGRESS" in e.message!!)
    }

    @Test
    fun anEnumNotMarkedOpenIsRefused() {
        val a = api("Closed" to enumSchema("a", "b", open = false))
        val e = assertFailsWith<IllegalArgumentException> { a.openEnumSchemas() }
        assertTrue("x-fizzy-open-enum" in e.message!!)
    }

    @Test
    fun emitsAFinalClassWithEveryValueAndRawStringLiterals() {
        val a = api("CardStatus" to enumSchema("drafted", "published", "Price\$"))
        val src = EnumEmitter(a).generateEnum("CardStatus", a.openEnumSchemas().single().second)
        assertTrue("package com.basecamp.fizzy.generated.models" in src, src)
        assertTrue("class CardStatus private constructor(val value: String)" in src, src)
        // Not a value class: those mangle every JVM signature that touches them.
        assertTrue("value class" !in src && "@JvmInline" !in src && "sealed" !in src, src)
        assertTrue("@Serializable(with = CardStatus.Serializer::class)" in src, src)
        assertTrue("@JvmStatic\n        fun of(value: String): CardStatus" in src, src)
        assertTrue("@JvmField\n        val PUBLISHED: CardStatus = CardStatus(\"published\")" in src, src)
        assertTrue("override fun equals(other: Any?): Boolean = other is CardStatus && other.value == value" in src, src)
        assertTrue("override fun hashCode(): Int = value.hashCode()" in src, src)
        // A '$' in a value is escaped, not read as a Kotlin template.
        assertTrue("CardStatus(\"Price\\\$\")" in src, src)
        assertTrue(Regex("entries: List<CardStatus> = listOf\\(\\s*DRAFTED,\\s*PUBLISHED,\\s*PRICE\\s*\\)").containsMatchIn(src), src)
    }

    @Test
    fun dateTimeIsAnInstantKeyedOnFormatAlone() {
        val a = api()
        assertEquals("Instant", a.stringFormatType(str("format" to JsonPrimitive("date-time"))))
        assertEquals("String", a.stringFormatType(str()))
        assertEquals("String", a.stringFormatType(str("format" to JsonPrimitive("uri"))))
    }

    @Test
    fun aModelWithAnInstantUsesTheWireSerializerAndNoSuffixGuess() {
        val a = api(
            "UserRole" to enumSchema("owner", "admin"),
            "Dated" to model(
                "created_at" to str("format" to JsonPrimitive("date-time")),
                "read_at" to str("format" to JsonPrimitive("date-time")),
                // Named like an instant, but no format: it stays a String.
                "updated_at" to str(),
                "role" to buildJsonObject { put("\$ref", "#/components/schemas/UserRole") },
                "roles" to buildJsonObject {
                    put("type", "array")
                    putJsonObject("items") { put("\$ref", "#/components/schemas/UserRole") }
                },
                required = listOf("created_at", "role"),
            ),
        )
        val src = ModelEmitter(a).generateModel("Dated", "Dated")!!
        assertTrue(src.startsWith("@file:kotlinx.serialization.UseSerializers(com.basecamp.fizzy.serialization.WireInstantSerializer::class)\n"), src)
        assertTrue("import kotlin.time.Instant" in src, src)
        assertTrue("@SerialName(\"created_at\") val createdAt: Instant," in src, src)
        assertTrue("@SerialName(\"read_at\") val readAt: Instant? = null" in src, src)
        assertTrue("@SerialName(\"updated_at\") val updatedAt: String? = null" in src, src)
        assertTrue("val role: UserRole," in src, src)
        assertTrue("val roles: List<UserRole> = emptyList()" in src, src)
        // No date library beyond the stdlib.
        assertTrue("kotlinx.datetime" !in src, src)
    }

    @Test
    fun aModelWithoutAnInstantHasNoFileSerializer() {
        val a = api("Plain" to model("name" to str()))
        val src = ModelEmitter(a).generateModel("Plain", "Plain")!!
        assertTrue("UseSerializers" !in src && "Instant" !in src, src)
    }

    @Test
    fun formatDateIsRefused() {
        val a = api("Dated" to model("due_on" to str("format" to JsonPrimitive("date"))))
        val e = assertFailsWith<IllegalArgumentException> { ModelEmitter(a).generateModel("Dated", "Dated") }
        assertTrue("Dated.due_on" in e.message!!, e.message)
        assertTrue("format: date has no Kotlin mapping yet; port basecamp-sdk's CalendarDate when Fizzy renders one" in e.message!!, e.message)
    }

    @Test
    fun formatDateInAnArrayIsRefused() {
        val a = api("Dated" to model("days" to buildJsonObject {
            put("type", "array")
            put("items", str("format" to JsonPrimitive("date")))
        }))
        assertFailsWith<IllegalArgumentException> { ModelEmitter(a).generateModel("Dated", "Dated") }
    }

    @Test
    fun dateOrDateTimeIsRefused() {
        val a = api("Dated" to model("starts" to str("x-fizzy-date-or-date-time" to JsonPrimitive(true))))
        val e = assertFailsWith<IllegalArgumentException> { ModelEmitter(a).generateModel("Dated", "Dated") }
        assertTrue("x-fizzy-date-or-date-time has no Kotlin mapping yet" in e.message!!, e.message)
    }

    /** The repo's own openapi.json: seven open enums, every instant member typed, nothing refused. */
    @Test
    fun theRealSpecCollapsesAndMaps() {
        var dir: File? = File("").absoluteFile
        while (dir != null && !File(dir, "openapi.json").isFile) dir = dir.parentFile
        requireNotNull(dir) { "openapi.json not found above the working directory" }
        val document = Json.parseToJsonElement(File(dir, "openapi.json").readText()).jsonObject
        assertEquals(emptyList(), wireFormatProblems(document))
        val spec = collapseOpenEnums(document)
        val a = OpenApiParser(spec)
        val enums = a.openEnumSchemas().map { it.first }
        assertEquals(
            listOf(
                "AccessTokenPermission", "BoardInvolvement", "BundleEmailFrequency", "CardStatus",
                "ExportStatus", "UserRole", "WebhookDeliveryState",
            ),
            enums,
        )
        val card = ModelEmitter(a).generateModel("Card", "Card")!!
        assertTrue("val status: CardStatus," in card, card)
        assertTrue("@SerialName(\"created_at\") val createdAt: Instant," in card, card)
        assertTrue("@SerialName(\"last_active_at\") val lastActiveAt: Instant? = null" in card, card)
        val notification = ModelEmitter(a).generateModel("Notification", "Notification")!!
        assertTrue("@SerialName(\"read_at\") val readAt: Instant? = null" in notification, notification)
    }

    @Test
    fun aDateFormatAnywhereInTheDocumentIsFound() {
        val doc = buildJsonObject {
            putJsonObject("paths") {
                putJsonObject("/cards.json") {
                    putJsonObject("get") {
                        putJsonArray("parameters") {
                            addJsonObject {
                                put("name", "since")
                                put("in", "query")
                                putJsonObject("schema") { put("type", "string"); put("format", "date") }
                            }
                        }
                    }
                }
            }
            putJsonObject("components") {
                putJsonObject("schemas") {
                    putJsonObject("CreateThingRequestContent") {
                        putJsonObject("properties") {
                            putJsonObject("due") { put("type", "string"); put(DATE_OR_DATE_TIME, true) }
                            putJsonObject("at") { put("type", "string"); put("format", "date-time") }
                        }
                    }
                }
            }
        }
        val problems = wireFormatProblems(doc)
        assertEquals(2, problems.size, problems.toString())
        assertTrue(problems[0].startsWith("components.schemas.CreateThingRequestContent.properties.due: $DATE_OR_DATE_TIME"), problems[0])
        assertTrue(problems[1].startsWith("paths./cards.json.get.parameters[0].schema: format: date has no Kotlin mapping"), problems[1])
    }

}
