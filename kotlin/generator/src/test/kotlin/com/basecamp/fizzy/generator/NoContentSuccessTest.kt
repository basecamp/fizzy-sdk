package com.basecamp.fizzy.generator

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.serialization.json.*

/**
 * Pins how the generator reads `x-fizzy-no-content-success`, the operation
 * extension naming a second success Smithy cannot: a 204 with no body beside
 * the modeled 200. Any operation carrying it returns its model as nullable,
 * null on that 204, and says when in its KDoc; an operation without it is
 * emitted exactly as before.
 */
class NoContentSuccessTest {

    private fun ref(name: String) = buildJsonObject { put("\$ref", "#/components/schemas/$name") }

    private fun jsonResponse(schema: JsonObject) = buildJsonObject {
        putJsonObject("content") { putJsonObject("application/json") { put("schema", schema) } }
    }

    private fun operation(id: String, extension: JsonElement? = null, response: JsonObject = ref("GetGadgetResponseContent")) = buildJsonObject {
        put("operationId", id)
        put("description", "Updates a gadget.")
        putJsonArray("parameters") {
            addJsonObject { put("name", "gadgetId"); put("in", "path"); putJsonObject("schema") { put("type", "string") } }
        }
        putJsonObject("responses") { put("200", jsonResponse(response)) }
        if (extension != null) put(NO_CONTENT_SUCCESS, extension)
    }

    private val api = OpenApiParser(
        buildJsonObject {
            putJsonObject("paths") {}
            putJsonObject("components") {
                putJsonObject("schemas") {
                    put("Gadget", buildJsonObject {
                        put("type", "object")
                        putJsonObject("properties") { putJsonObject("id") { put("type", "integer") } }
                    })
                    put("GetGadgetResponseContent", ref("Gadget"))
                    put("ListGadgetsResponseContent", buildJsonObject { put("type", "array"); put("items", ref("Gadget")) })
                }
            }
        }
    )

    private val parser = OperationParser(api)

    private fun parse(op: JsonObject) = parser.parseOperation("/{accountId}/gadgets/{gadgetId}", "patch", op)

    private fun emit(vararg ops: ParsedOperation) =
        ServiceEmitter(api).generateService(ServiceDefinition("Gadgets", "GadgetsService", ops.toMutableList(), mutableSetOf()))

    private val condition = buildJsonObject { put("when", "the update hides the gadget from the caller") }

    @Test
    fun `the extension makes the model nullable, null on the 204`() {
        val op = parse(operation("UpdateGadget", condition))
        assertEquals("the update hides the gadget from the caller", op.noContentSuccessWhen)
        val out = emit(op)
        // The interface and the class both return the nullable model.
        assertTrue("requestOptions: RequestOptions = RequestOptions.Default): Gadget? =" in out, out)
        assertTrue("(gadgetId: String, requestOptions: RequestOptions): Gadget? {" in out, out)
        assertTrue("return requestOrNoContent(info, requestOptions, {" in out, out)
        assertTrue("json.decodeFromString<Gadget>(body)" in out, out)
        assertEquals(2, Regex("""Returns no gadget \(null\) when the update hides the gadget from the caller\.""").findAll(out).count(), out)
    }

    @Test
    fun `an operation without the extension is emitted as before`() {
        val op = parse(operation("UpdateGadget"))
        assertNull(op.noContentSuccessWhen)
        val out = emit(op)
        assertTrue("): Gadget {" in out, out)
        assertTrue("): Gadget? " !in out, out)
        assertTrue("return request(info, requestOptions, {" in out, out)
        assertTrue("requestOrNoContent" !in out, out)
        assertTrue("Returns no" !in out, out)
    }

    @Test
    fun `the extension is refused without a when, or on anything but a single model`() {
        for (bad in listOf(JsonObject(emptyMap()), buildJsonObject { put("when", "") }, buildJsonObject { put("when", 3) }, JsonPrimitive(true))) {
            val failure = assertFailsWith<IllegalArgumentException> { parse(operation("UpdateGadget", bad)) }
            assertTrue(failure.message!!.startsWith("UpdateGadget: $NO_CONTENT_SUCCESS needs"), failure.message)
        }
        val list = assertFailsWith<IllegalArgumentException> {
            parse(operation("ListGadgets", condition, ref("ListGadgetsResponseContent")))
        }
        assertTrue("only on an operation returning a single model" in list.message!!, list.message)
    }
}
