package com.basecamp.fizzy.generator

import java.io.File
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertTrue
import kotlinx.serialization.json.*

/** The generator's open-enum collapse meets the shared contract, conformance/open-enum-collapse.json. */
class OpenEnumCollapseTest {

    private val contract: JsonObject = run {
        var dir: File? = File("").absoluteFile
        while (dir != null && !File(dir, "conformance/open-enum-collapse.json").exists()) dir = dir.parentFile
        requireNotNull(dir) { "conformance/open-enum-collapse.json not found above the working directory" }
        Json.parseToJsonElement(File(dir, "conformance/open-enum-collapse.json").readText()).jsonObject
    }

    @Test
    fun readsTheAnyOfWrapperBackAsOneEnumKeyOrderIncluded() {
        val out = collapseOpenEnums(contract.getValue("wrapped").jsonObject)
        assertEquals(contract.getValue("collapsed").toString(), out.toString())
    }

    @Test
    fun leavesTheCollapsedFormAsItIs() {
        val collapsed = contract.getValue("collapsed").jsonObject
        assertEquals(collapsed.toString(), collapseOpenEnums(collapsed).toString())
    }

    @Test
    fun refusesEveryMalformedWrapper() {
        val refused = contract.getValue("refused").jsonArray
        assertEquals(8, refused.size, "the contract's refused list changed; read it before updating this count")
        for (entry in refused) {
            val why = entry.jsonObject.getValue("why").jsonPrimitive.content
            val e = assertFailsWith<IllegalArgumentException>(why) {
                collapseOpenEnum("Bad", entry.jsonObject.getValue("schema"))
            }
            assertTrue(e.message!!.contains("Bad"), why)
        }
    }

    @Test
    fun refusesThroughTheWholeDocumentToo() {
        val bad = contract.getValue("refused").jsonArray.first().jsonObject.getValue("schema")
        val doc = buildJsonObject {
            putJsonObject("components") { putJsonObject("schemas") { put("Bad", bad) } }
        }
        assertFailsWith<IllegalArgumentException> { collapseOpenEnums(doc) }
    }
}
