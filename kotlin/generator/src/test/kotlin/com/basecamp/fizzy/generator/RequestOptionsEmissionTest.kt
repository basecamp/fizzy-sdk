package com.basecamp.fizzy.generator

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue
import kotlinx.serialization.json.*

/**
 * Pins the trailing `requestOptions` parameter on every method shape the
 * generator emits (basecamp-sdk SPEC §13 "Per-Call Request Options": every
 * generated operation takes them) and that each shape hands it to its
 * BaseService entry point, so no emitted call silently drops the caller's options.
 */
class RequestOptionsEmissionTest {

    private val api = OpenApiParser(
        buildJsonObject {
            putJsonObject("components") { putJsonObject("schemas") {} }
            putJsonObject("paths") {}
        }
    )

    private fun op(
        operationId: String,
        methodName: String,
        httpMethod: String = "GET",
        pagination: Boolean = false,
        returnsArray: Boolean = false,
        returnsVoid: Boolean = false,
        accountScoped: Boolean = true,
        pathParams: List<PathParam> = emptyList(),
        queryParams: List<QueryParam> = emptyList(),
        bodyContentType: String? = null,
    ) = ParsedOperation(
        operationId = operationId,
        methodName = methodName,
        httpMethod = httpMethod,
        path = "/widgets.json",
        description = "Widgets",
        pathParams = pathParams,
        queryParams = queryParams,
        bodySchemaRef = null,
        bodyProperties = emptyList(),
        bodyRequired = false,
        bodyContentType = bodyContentType,
        responseSchemaRef = null,
        returnsArray = returnsArray,
        returnsVoid = returnsVoid,
        isMutation = httpMethod != "GET",
        resourceType = "widget",
        hasPagination = pagination,
        isAccountScoped = accountScoped,
    )

    private fun emit(vararg ops: ParsedOperation): String =
        ServiceEmitter(api).generateService(ServiceDefinition("Widgets", "WidgetsService", ops.toMutableList(), mutableSetOf()))

    // The Api interface member declares the default; the class's override
    // restates none (basecamp-sdk SPEC §18 "Service Test Doubles").
    private val memberSignatures = Regex("""(?m)^    suspend fun \w+\(([^)]*)\)""")
    private val overrideSignatures = Regex("""(?m)^    override suspend fun \w+\(([^)]*)\)""")

    @Test
    fun `every emitted method ends with the defaulted requestOptions parameter`() {
        val out = emit(
            op("ListWidgets", "list", pagination = true, returnsArray = true),
            op("GetWidget", "get"),
            op("GetMe", "me", accountScoped = false),
            op("DeleteWidget", "delete", httpMethod = "DELETE", returnsVoid = true),
            op("CreateWidget", "create", httpMethod = "POST"),
            op("UploadWidget", "upload", httpMethod = "POST", bodyContentType = "octet-stream"),
        )
        val params = memberSignatures.findAll(out).map { it.groupValues[1] }.toList()
        // Six operations plus the list's page sibling, on the interface.
        assertEquals(7, params.size, out)
        for (p in params) {
            assertTrue(p.endsWith("requestOptions: RequestOptions = RequestOptions.Default"), "missing or not last: $p")
        }
        val overrides = overrideSignatures.findAll(out).map { it.groupValues[1] }.toList()
        // And each overridden on the class, the default left to the interface.
        assertEquals(7, overrides.size, out)
        for (p in overrides) {
            assertTrue(p.endsWith("requestOptions: RequestOptions"), "missing or not last: $p")
        }
        assertTrue(out.contains("suspend fun me(requestOptions: RequestOptions = RequestOptions.Default)"), "no leading comma when there are no other params")
        assertTrue(out.contains("override suspend fun me(requestOptions: RequestOptions)"), "no leading comma when there are no other params")
    }

    @Test
    fun `every entry point call carries requestOptions`() {
        val out = emit(
            op("ListWidgets", "list", pagination = true, returnsArray = true),
            op("GetWidget", "get"),
            op("DeleteWidget", "delete", httpMethod = "DELETE", returnsVoid = true),
        )
        assertTrue(out.contains("requestPaginated(info, options, requestOptions, {"), out)
        assertTrue(out.contains("requestPage(info, continuation, accountUrl(\"/widgets.json\"), requestOptions, {"), out)
        assertTrue(out.contains("return request(info, requestOptions, {"), out)
        assertTrue(out.contains("        request(info, requestOptions, {"), out)
        assertFalse(Regex("""request(Paginated|Page)?\(info, \{""").containsMatchIn(out), "an entry point call without options")
        // Each method's KDoc, on the interface member and on the class's override.
        assertEquals(8, Regex("""@param requestOptions""").findAll(out).count())
    }
}
