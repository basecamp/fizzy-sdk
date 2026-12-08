package com.basecamp.fizzy.generator

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.serialization.json.*

/**
 * Pins how the generator types a response, the rule Swift's generator follows
 * (ported from basecamp-sdk's ResponseTypingTest): a `$ref` types as its
 * target and an array as its items, whether or not the target is in
 * TYPE_ALIASES, and an inline object envelope as itself, named
 * `<Op>ResponseContent`. A response that resolves to no model is refused
 * rather than emitted as `JsonElement`.
 */
class ResponseTypingTest {

    private fun ref(name: String) = buildJsonObject { put("\$ref", "#/components/schemas/$name") }

    private fun objectSchema(vararg props: Pair<String, JsonElement>) = buildJsonObject {
        put("type", "object")
        putJsonObject("properties") { props.forEach { (k, v) -> put(k, v) } }
    }

    private val integer = buildJsonObject { put("type", "integer") }

    private fun arrayOf(item: String) = buildJsonObject {
        put("type", "array")
        put("items", ref(item))
    }

    private val api = OpenApiParser(
        buildJsonObject {
            putJsonObject("paths") {}
            putJsonObject("components") {
                putJsonObject("schemas") {
                    put("Widget", objectSchema("id" to integer, "gadget" to ref("Gadget")))
                    put("Gadget", objectSchema("id" to integer))
                    put("Sprocket", objectSchema("id" to integer))
                    // Gizmo is reachable only through Shelf's array items.
                    put("Shelf", objectSchema("gizmos" to arrayOf("Gizmo")))
                    put("Gizmo", objectSchema("id" to integer))
                    put(
                        "Holder",
                        objectSchema(
                            "sprocket" to buildJsonObject {
                                putJsonArray("anyOf") {
                                    add(ref("Sprocket"))
                                    addJsonObject { put("type", "null") }
                                }
                            },
                        ),
                    )
                    put("GetWidgetResponseContent", ref("Widget"))
                    put("ListWidgetsResponseContent", arrayOf("Widget"))
                    put(
                        "GetDashboardResponseContent",
                        objectSchema("widgets" to arrayOf("Widget"), "count" to integer),
                    )
                    put("GetBlobResponseContent", buildJsonObject { put("type", "object") })
                    put("ListBlobsResponseContent", arrayOf("GetBlobResponseContent"))
                    put("NotFoundErrorResponseContent", objectSchema("error" to buildJsonObject { put("type", "string") }))
                    put("GetMissingResponseContent", ref("NotFoundErrorResponseContent"))
                    // Aliased names: Board an object model, Webhook a map with no
                    // properties, Pin absent from the components.
                    put("Board", objectSchema("id" to integer))
                    put("Webhook", buildJsonObject { put("type", "object"); put("additionalProperties", integer) })
                    put("GetBoardResponseContent", ref("Board"))
                    put("GetWebhookResponseContent", ref("Webhook"))
                    put("GetPinResponseContent", ref("Pin"))
                }
            }
        }
    )

    private fun op(
        operationId: String,
        responseSchemaRef: String?,
        returnsArray: Boolean = false,
        hasPagination: Boolean = false,
        returnsVoid: Boolean = false,
    ) = ParsedOperation(
        operationId = operationId,
        methodName = operationId.replaceFirstChar { it.lowercase() },
        httpMethod = "GET",
        path = "/widgets.json",
        description = "Widgets",
        pathParams = emptyList(),
        queryParams = emptyList(),
        bodySchemaRef = null,
        bodyProperties = emptyList(),
        bodyRequired = false,
        bodyContentType = null,
        responseSchemaRef = responseSchemaRef,
        returnsArray = returnsArray,
        returnsVoid = returnsVoid,
        isMutation = false,
        resourceType = "widget",
        hasPagination = hasPagination,
        isAccountScoped = true,
    )

    private fun service(vararg ops: ParsedOperation) =
        ServiceDefinition("Widgets", "WidgetsService", ops.toMutableList(), mutableSetOf())

    private fun emit(op: ParsedOperation) = ServiceEmitter(api).generateService(service(op))

    @Test
    fun `a ref response types as its target, with no TYPE_ALIASES entry`() {
        assertTrue("Widget" !in TYPE_ALIASES)
        assertEquals("Widget", api.responseModelSchema("GetWidgetResponseContent"))
        val out = emit(op("GetWidget", "GetWidgetResponseContent"))
        assertTrue("): Widget {" in out, out)
        assertTrue("json.decodeFromString<Widget>(body)" in out, out)
    }

    @Test
    fun `an array response types as a list of its items`() {
        assertEquals("Widget", api.responseModelSchema("ListWidgetsResponseContent"))
        val out = emit(op("ListWidgets", "ListWidgetsResponseContent", returnsArray = true))
        assertTrue("): List<Widget> {" in out, out)
        assertTrue("json.decodeFromString<List<Widget>>(body)" in out, out)
    }

    @Test
    fun `a paginated walk and its page sibling type as their items`() {
        val out = emit(op("ListWidgets", "ListWidgetsResponseContent", returnsArray = true, hasPagination = true))
        assertTrue("): ListResult<Widget> {" in out, out)
        assertTrue("): Page<Widget> {" in out, out)
        assertTrue("JsonElement>" !in out, out)
    }

    @Test
    fun `an inline object envelope types as itself`() {
        assertEquals("GetDashboardResponseContent", api.responseModelSchema("GetDashboardResponseContent"))
        val out = emit(op("GetDashboard", "GetDashboardResponseContent"))
        assertTrue("): GetDashboardResponseContent {" in out, out)
    }

    @Test
    fun `an envelope model is documented as a response body`() {
        val out = ModelEmitter(api).generateModel("GetDashboardResponseContent", "GetDashboardResponseContent")!!
        assertTrue(" * The body of a GetDashboard response." in out, out)
    }

    @Test
    fun `an error body and a property-less object are not models`() {
        assertNull(api.modelTypeName("NotFoundErrorResponseContent"))
        assertNull(api.modelTypeName("GetBlobResponseContent"))
        assertNull(api.responseModelSchema("GetMissingResponseContent"))
        assertNull(api.responseModelSchema("ListBlobsResponseContent"))
    }

    @Test
    fun `an alias names a model only when its component is an object model`() {
        for (name in listOf("Board", "Webhook", "Pin")) assertTrue(name in TYPE_ALIASES, name)
        assertEquals("Board", api.modelTypeName("Board"))
        assertEquals("Board", api.responseModelSchema("GetBoardResponseContent"))
        assertNull(api.modelTypeName("Webhook"))
        assertNull(api.modelTypeName("Pin"))
        for (untyped in listOf(op("GetWebhook", "GetWebhookResponseContent"), op("GetPin", "GetPinResponseContent"))) {
            val failure = assertFailsWith<IllegalArgumentException> { ServiceEmitter(api).checkTypedResponse(untyped) }
            assertTrue(untyped.operationId in failure.message!!, failure.message)
        }
        ServiceEmitter(api).checkTypedResponse(op("GetBoard", "GetBoardResponseContent"))
    }

    @Test
    fun `a response with no model is refused by name`() {
        for (untyped in listOf(
            op("GetBlob", "GetBlobResponseContent"),
            op("GetMissing", "GetMissingResponseContent"),
            op("ListBlobs", "ListBlobsResponseContent", returnsArray = true),
            op("WalkBlobs", "ListBlobsResponseContent", returnsArray = true, hasPagination = true),
        )) {
            val failure = assertFailsWith<IllegalArgumentException> { ServiceEmitter(api).checkTypedResponse(untyped) }
            assertTrue(
                failure.message!!.startsWith("${untyped.operationId}: the response ${untyped.responseSchemaRef} resolves to no model"),
                failure.message,
            )
        }
        // Typed responses, and an operation with no body, pass.
        ServiceEmitter(api).checkTypedResponse(op("GetDashboard", "GetDashboardResponseContent"))
        ServiceEmitter(api).checkTypedResponse(op("WalkWidgets", "ListWidgetsResponseContent", returnsArray = true, hasPagination = true))
        ServiceEmitter(api).checkTypedResponse(op("DeleteWidget", null, returnsVoid = true))
    }

    @Test
    fun `supporting models follow refs, array items and anyOf unions`() {
        val found = findSupportingModels(api, listOf("Widget", "Holder", "Shelf")).keys
        assertEquals(setOf("Gadget", "Sprocket", "Gizmo"), found)
    }

    @Test
    fun `the emitted models are the response models and what they reach`() {
        val models = modelSchemas(
            api,
            listOf(
                op("GetWidget", "GetWidgetResponseContent"),
                op("GetDashboard", "GetDashboardResponseContent"),
                op("DeleteWidget", null, returnsVoid = true),
            ),
        )
        for (name in listOf("Widget", "Gadget", "GetDashboardResponseContent")) assertEquals(name, models[name], models.toString())
        for (name in listOf("GetWidgetResponseContent", "Sprocket", "Holder")) assertNull(models[name], models.toString())
        for ((schema, alias) in TYPE_ALIASES) assertEquals(alias, models[schema])
    }

    @Test
    fun `a model named like a services-package class is refused`() {
        for (clash in listOf("GetWidgetOptions", "GetWidgetBody", "GetWidgetPageOptions")) {
            val failure = assertFailsWith<IllegalArgumentException> {
                checkModelClassNames(listOf(service(op("GetWidget", "GetWidgetResponseContent"))), setOf(clash))
            }
            assertEquals("model $clash collides with a services-package class of GetWidget", failure.message)
        }
        checkModelClassNames(listOf(service(op("GetWidget", "GetWidgetResponseContent"))), setOf("Widget"))
    }
}
