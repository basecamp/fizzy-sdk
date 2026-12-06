package com.basecamp.fizzy

import com.basecamp.fizzy.generated.models.AccessTokenPermission
import com.basecamp.fizzy.generated.models.BoardInvolvement
import com.basecamp.fizzy.generated.models.BundleEmailFrequency
import com.basecamp.fizzy.generated.models.CardStatus
import com.basecamp.fizzy.generated.models.ExportStatus
import com.basecamp.fizzy.generated.models.UserRole
import com.basecamp.fizzy.generated.models.WebhookDeliveryState
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.io.File
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertSame
import kotlin.test.assertTrue

/**
 * The open enums against openapi.json itself, so a value the generator dropped
 * or mis-mapped fails here rather than passing a loop over the generated list.
 */
class OpenEnumSpecCoverageTest {

    private fun repoRoot(): File {
        var dir: File? = File(".").absoluteFile
        while (dir != null && !File(dir, "openapi.json").isFile) dir = dir.parentFile
        return requireNotNull(dir) { "could not locate repo root from " + File(".").absolutePath }
    }

    /** Per enum: its entries as generated, and the decode of a raw value through [of]. */
    private val generated: Map<String, Pair<List<Any>, (String) -> Any>> = mapOf(
        "AccessTokenPermission" to (AccessTokenPermission.entries to { v: String -> AccessTokenPermission.of(v) }),
        "BoardInvolvement" to (BoardInvolvement.entries to { v: String -> BoardInvolvement.of(v) }),
        "BundleEmailFrequency" to (BundleEmailFrequency.entries to { v: String -> BundleEmailFrequency.of(v) }),
        "CardStatus" to (CardStatus.entries to { v: String -> CardStatus.of(v) }),
        "ExportStatus" to (ExportStatus.entries to { v: String -> ExportStatus.of(v) }),
        "UserRole" to (UserRole.entries to { v: String -> UserRole.of(v) }),
        "WebhookDeliveryState" to (WebhookDeliveryState.entries to { v: String -> WebhookDeliveryState.of(v) }),
    )

    @Test
    fun everySpecEnumValueIsAKnownConstant() {
        val schemas = Json.parseToJsonElement(File(repoRoot(), "openapi.json").readText())
            .jsonObject["components"]!!.jsonObject["schemas"]!!.jsonObject
        // openapi.json writes each open enum as anyOf [{type, enum: known}, {type}];
        // the known values are the first branch's.
        val specEnums = schemas.filterValues { (it as? JsonObject)?.containsKey("x-fizzy-open-enum") == true }
            .mapValues { (name, s) ->
                assertTrue(s.jsonObject["x-fizzy-open-enum"]!!.jsonPrimitive.boolean, "$name is not marked open")
                val anyOf = s.jsonObject["anyOf"]!!.jsonArray
                assertEquals(2, anyOf.size, "$name: open-enum wrapper is not two branches")
                assertEquals(JsonObject(mapOf("type" to JsonPrimitive("string"))), anyOf[1], "$name: second branch must admit any string")
                anyOf[0].jsonObject.getValue("enum").jsonArray.map { (it as JsonPrimitive).content }
            }

        assertEquals(specEnums.keys.sorted(), generated.keys.sorted(), "open enums in the spec vs. in this test")
        var total = 0
        for ((name, specValues) in specEnums) {
            val (entries, of) = generated.getValue(name)
            assertEquals(specValues, entries.map { it.toString() }, "$name: generated constants differ from the spec's enum list")
            for ((i, v) in specValues.withIndex()) {
                // The decode of the spec's string is the very constant entries lists.
                assertSame(entries[i], of(v), "$name: \"$v\" does not decode as its constant")
                total++
            }
        }
        assertTrue(total >= 20, "only $total enum values checked")
    }
}
