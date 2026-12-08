package com.basecamp.fizzy.generator

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertTrue
import kotlinx.serialization.json.*

/**
 * Pins the page sibling every link-paginated operation gets (README,
 * "Single-page reads"), and the generator's refusal of a sibling whose method
 * or options class name is already taken.
 */
class PageSiblingTest {

    private val api = OpenApiParser(
        buildJsonObject {
            putJsonObject("components") { putJsonObject("schemas") {} }
            putJsonObject("paths") {}
        }
    )

    private fun op(
        operationId: String,
        methodName: String,
        pagination: Boolean = true,
        queryParams: List<QueryParam> = emptyList(),
        pathParams: List<PathParam> = emptyList(),
        path: String = "/widgets.json",
    ) = ParsedOperation(
        operationId = operationId,
        methodName = methodName,
        httpMethod = "GET",
        path = path,
        description = "List widgets",
        pathParams = pathParams,
        queryParams = queryParams,
        bodySchemaRef = null,
        bodyProperties = emptyList(),
        bodyRequired = false,
        bodyContentType = null,
        responseSchemaRef = null,
        returnsArray = true,
        returnsVoid = false,
        isMutation = false,
        resourceType = "widget",
        hasPagination = pagination,
        isAccountScoped = true,
    )

    private fun service(name: String, vararg ops: ParsedOperation) =
        ServiceDefinition(name, "${name}Service", ops.toMutableList(), mutableSetOf())

    private val status = QueryParam("status", "String", required = false, description = null)
    private val q = QueryParam("q", "String", required = true, description = null)

    @Test
    fun `a link-paginated operation gets a page sibling beside its walk`() {
        val out = ServiceEmitter(api).generateService(service("Widgets", op("ListWidgets", "list", queryParams = listOf(status))))

        assertTrue("suspend fun list(options: ListWidgetsOptions? = null, requestOptions: RequestOptions = RequestOptions.Default): ListResult<JsonElement>" in out, out)
        assertTrue(
            "suspend fun listPage(options: ListWidgetsPageOptions? = null, continuation: String? = null, requestOptions: RequestOptions = RequestOptions.Default): Page<JsonElement>" in out,
            out,
        )
        // The class's override, past the Api interface member, which has no body.
        val sibling = out.substringAfter("override suspend fun listPage(")
        // The first request's URL, without its query, goes along for the continuation's path check (step 2c).
        assertTrue("return requestPage(info, continuation, accountUrl(\"/widgets.json\"), requestOptions, {" in sibling, out)
        assertTrue("operation = \"ListWidgets\"" in sibling, "hooks name the walking operation")
        assertTrue("\"status\" to options?.status" in sibling, out)
    }

    @Test
    fun `a sibling keeps path parameters required, makes required query parameters optional, and takes no item cap`() {
        val out = ServiceEmitter(api).generateService(
            service(
                "Widgets",
                op(
                    "SearchWidgets", "search",
                    queryParams = listOf(q),
                    pathParams = listOf(PathParam("boardId", "String", null)),
                    path = "/boards/{boardId}/widgets.json",
                ),
            )
        )

        assertTrue("suspend fun searchPage(boardId: String, q: String? = null, continuation: String? = null, requestOptions: RequestOptions = RequestOptions.Default): Page<JsonElement>" in out, out)
        // The walk's own signature is unchanged.
        assertTrue("suspend fun search(boardId: String, q: String, options: PaginationOptions? = null, requestOptions: RequestOptions = RequestOptions.Default)" in out, out)
        val sibling = out.substringAfter("override suspend fun searchPage(")
        assertFalse("maxItems" in sibling, out)
        // The continuation's path check compares with the path the path parameter builds.
        assertTrue("return requestPage(info, continuation, accountUrl(\"/boards/\${pathParam(boardId)}/widgets.json\"), requestOptions, {" in sibling, out)
        // The missing-q refusal sits inside the first-request lambda, which requestPage runs only
        // without a continuation, and comes before the request.
        val firstRequest = sibling.substringAfter("return requestPage(").substringBefore("}) { body ->")
        val check = firstRequest.indexOf("if (q == null) {")
        assertTrue(check >= 0, out)
        assertTrue("throw FizzyException.Usage(" in firstRequest, out)
        assertTrue(check < firstRequest.indexOf("httpGet("), out)
        // The first-page request interpolates the path parameter, as the walk's does.
        assertTrue("httpGet(\"/boards/\${pathParam(boardId)}/widgets.json\" + qs, operationName = info.operation)" in sibling, out)
        assertFalse("/boards/{boardId}" in sibling, out)
    }

    @Test
    fun `an unpaginated operation gets no sibling`() {
        val out = ServiceEmitter(api).generateService(service("Widgets", op("GetWidgets", "get", pagination = false)))

        assertFalse("Page<" in out, out)
        assertFalse("requestPage" in out, out)
    }

    @Test
    fun `a sibling name taken by a later method is refused`() {
        val failure = assertFailsWith<IllegalArgumentException> {
            ServiceEmitter(api).generateService(
                service("Widgets", op("ListWidgets", "list"), op("ListWidgetPages", "listPage", pagination = false))
            )
        }
        assertEquals("Widgets: page sibling listPage() of ListWidgets collides with the method of ListWidgetPages", failure.message)
    }

    @Test
    fun `a sibling name taken by an earlier method is refused`() {
        val failure = assertFailsWith<IllegalArgumentException> {
            ServiceEmitter(api).generateService(
                service("Widgets", op("ListWidgetPages", "listPage", pagination = false), op("ListWidgets", "list"))
            )
        }
        assertEquals("Widgets: page sibling listPage() of ListWidgets collides with the method of ListWidgetPages", failure.message)
    }

    @Test
    fun `the page options class carries the query parameters and no item cap`() {
        val types = TypeEmitter().generateTypes(mapOf("Widgets" to service("Widgets", op("ListWidgets", "list", queryParams = listOf(status)))))
        val pageOptions = types.substringAfter("data class ListWidgetsPageOptions(").substringBefore("}")

        assertTrue("val status: String? = null" in pageOptions, pageOptions)
        assertFalse("maxItems" in pageOptions, pageOptions)
        assertFalse("toPaginationOptions" in pageOptions, pageOptions)
    }

    @Test
    fun `a page options class taken by another service's options class is refused in either order`() {
        // ListWidgetsPage's ordinary options class is ListWidgetsPageOptions,
        // the name ListWidgets' page sibling would take.
        val walking = service("Widgets", op("ListWidgets", "list", queryParams = listOf(status)))
        val clashing = service("Gadgets", op("ListWidgetsPage", "listWidgetsPage", pagination = false, queryParams = listOf(status)))

        for (services in listOf(mapOf("A" to walking, "B" to clashing), mapOf("A" to clashing, "B" to walking))) {
            val failure = assertFailsWith<IllegalArgumentException> { TypeEmitter().generateTypes(services) }
            assertEquals(
                "ListWidgets: page options class ListWidgetsPageOptions collides with a generated class of ListWidgetsPage",
                failure.message,
            )
        }
    }

    @Test
    fun `a model named Page is refused`() {
        assertFailsWith<IllegalArgumentException> {
            PageSiblings.checkClassNames(listOf(service("Widgets", op("ListWidgets", "list"))), listOf("Board", "Page"))
        }
    }

    @Test
    fun `the page sibling is a member of the Api interface and an override on the class`() {
        val out = ServiceEmitter(api).generateService(service("Widgets", op("ListWidgets", "list", queryParams = listOf(status))))
        val iface = out.substringAfter("interface WidgetsApi {").substringBefore("\n}\n")
        val cls = out.substringAfter("class WidgetsService(")

        assertTrue("class WidgetsService(client: AccountClient) : BaseService(client), WidgetsApi {" in out, out)
        // A fake can answer a page read: the member has a throwing body and the defaults.
        assertTrue(
            "    suspend fun listPage(options: ListWidgetsPageOptions? = null, continuation: String? = null, requestOptions: RequestOptions = RequestOptions.Default): Page<JsonElement> =\n" +
                "        throw NotImplementedError(\"WidgetsApi.listPage is not faked: override it in your fake\")" in iface,
            iface,
        )
        assertTrue(
            "    suspend fun list(options: ListWidgetsOptions? = null, requestOptions: RequestOptions = RequestOptions.Default): ListResult<JsonElement> =\n" +
                "        throw NotImplementedError(\"WidgetsApi.list is not faked: override it in your fake\")" in iface,
            iface,
        )
        // The class overrides both without restating the defaults.
        assertTrue(
            "\n    override suspend fun listPage(options: ListWidgetsPageOptions?, continuation: String?, requestOptions: RequestOptions): Page<JsonElement> {" in cls,
            cls,
        )
        assertTrue("\n    override suspend fun list(options: ListWidgetsOptions?, requestOptions: RequestOptions): ListResult<JsonElement> {" in cls, cls)
        assertFalse("= null" in cls.substringBefore("{"), cls)
    }

    @Test
    fun `a walk-required query parameter stays nullable and defaulted on the interface member only`() {
        val out = ServiceEmitter(api).generateService(service("Widgets", op("SearchWidgets", "search", queryParams = listOf(q))))
        val iface = out.substringAfter("interface WidgetsApi {").substringBefore("\n}\n")

        assertTrue("    suspend fun searchPage(q: String? = null, continuation: String? = null, requestOptions: RequestOptions = RequestOptions.Default): Page<JsonElement> =" in iface, iface)
        assertTrue("\n    override suspend fun searchPage(q: String?, continuation: String?, requestOptions: RequestOptions): Page<JsonElement> {" in out, out)
    }
}
