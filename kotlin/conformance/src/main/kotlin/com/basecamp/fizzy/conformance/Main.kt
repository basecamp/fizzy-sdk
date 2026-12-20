package com.basecamp.fizzy.conformance

import com.basecamp.fizzy.*
import com.basecamp.fizzy.auth.CookieAuth
import com.basecamp.fizzy.generated.*
import com.basecamp.fizzy.generated.services.*
import io.ktor.client.engine.mock.*
import io.ktor.http.*
import com.basecamp.fizzy.testing.StorageStallTestingApi
import com.basecamp.fizzy.testing.setStorageStallTimeoutForConformance
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlin.time.Duration.Companion.milliseconds
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.*
import java.io.File

// ---------------------------------------------------------------------------
// Data model
// ---------------------------------------------------------------------------

@Serializable
data class TestCase(
    val name: String,
    val description: String? = null,
    val operation: String,
    val method: String? = null,
    val path: String? = null,
    val pathParams: Map<String, JsonElement> = emptyMap(),
    val queryParams: Map<String, JsonElement> = emptyMap(),
    val requestBody: JsonObject? = null,
    val configOverrides: ConfigOverrides? = null,
    val mockResponses: List<MockResponse> = emptyList(),
    val assertions: List<Assertion> = emptyList(),
    val tags: List<String> = emptyList(),
    /**
     * Page reads (README, "Single-page reads"): the continuation passed to the
     * first call, verbatim except that `{origin}` stands for the mock server's
     * origin (see [firstContinuation]).
     */
    val continuation: String? = null,
    /**
     * Page reads: how many times to call the page sibling again with the
     * previous page's `next`, stopping early when it is null. Assertions read
     * the last page; requestCount counts every request across the chain.
     */
    val followNext: Int = 0,
    /**
     * Per-call request options for this case's call (README, Request options):
     * the headers go on as caller headers, and the probe value under
     * [PROBE_KEY], for [ProbePlugin] to read at the transport.
     */
    val requestOptions: RequestOptionsFixture? = null,
    /**
     * Calls made first, in order, on the same client: what one call leaves on
     * the client for the next (the read-your-writes jar, an origin confirmed
     * to honour Idempotency-Key). Their requests are recorded first, so
     * assertion indexes and requestCount count them.
     */
    val priorCalls: List<PriorCall> = emptyList(),
)

@Serializable
data class PriorCall(
    val operation: String,
    val method: String? = null,
    val path: String? = null,
    val pathParams: Map<String, JsonElement> = emptyMap(),
    val queryParams: Map<String, JsonElement> = emptyMap(),
    val requestBody: JsonObject? = null,
    val requestOptions: RequestOptionsFixture? = null,
) {
    /** This call as a case of its own, for the case's dispatch arms. */
    fun asCase(of: TestCase): TestCase = TestCase(
        name = "${of.name} (prior $operation)",
        operation = operation,
        method = method,
        path = path,
        pathParams = pathParams,
        queryParams = queryParams,
        requestBody = requestBody,
        requestOptions = requestOptions,
    )
}

@Serializable
data class RequestOptionsFixture(
    val headers: Map<String, String> = emptyMap(),
    val probe: String? = null,
    /**
     * The SDK-owned cache policy (basecamp-sdk SPEC §13 "Cache Policy and
     * Reactive Reads"): "default", "cache-only" or "network-only", set under
     * [CachePolicy.Key].
     */
    val cachePolicy: String? = null,
    /** The call's freshness mode (README, "Read-your-writes tokens"): automatic, require or omit. */
    val freshness: String? = null,
)

/**
 * The runner's own key for a fixture's `requestOptions.probe` value. The SDK
 * never reads it; the probe plugin below — standing in for an app's — does.
 */
private val PROBE_KEY = io.ktor.util.AttributeKey<String>("com.basecamp.fizzy.conformance.Probe")

/**
 * The probe transport: a Ktor plugin installed on the case's injected
 * HttpClient the way an app installs its own. It reads [PROBE_KEY] from each
 * request's attributes and reflects it into `X-Conformance-Probe`, which is
 * how a `headerInjected` assertion sees that the value reached the transport
 * on that request.
 */
private val ProbePlugin = io.ktor.client.plugins.api.createClientPlugin("ConformanceProbe") {
    onRequest { request, _ ->
        request.attributes.getOrNull(PROBE_KEY)?.let { request.headers["X-Conformance-Probe"] = it }
    }
}

/**
 * Set by [requestOptionsOf] while a case runs, so a case that declares
 * `requestOptions` but whose dispatch arm never forwarded them fails, rather
 * than passing on assertions that never saw them.
 */
private var requestOptionsForwarded = false

/** The case's request options, recording that its dispatch arm forwarded them. */
private fun requestOptionsOf(tc: TestCase): RequestOptions {
    requestOptionsForwarded = true
    val fixture = tc.requestOptions ?: return RequestOptions.Default
    val options = RequestOptions(headers = fixture.headers).let { options ->
        when (val policy = fixture.cachePolicy) {
            null -> options
            "default" -> options.with(CachePolicy.Key, CachePolicy.Default)
            "cache-only" -> options.with(CachePolicy.Key, CachePolicy.CacheOnly)
            "network-only" -> options.with(CachePolicy.Key, CachePolicy.NetworkOnly)
            else -> throw FixtureError("unknown requestOptions.cachePolicy \"$policy\"")
        }
    }.let { options ->
        when (val mode = fixture.freshness) {
            null -> options
            "automatic" -> options.with(FreshnessMode.Key, FreshnessMode.Automatic)
            "require" -> options.with(FreshnessMode.Key, FreshnessMode.Require)
            "omit" -> options.with(FreshnessMode.Key, FreshnessMode.Omit)
            else -> throw FixtureError("unknown requestOptions.freshness \"$mode\"")
        }
    }
    return fixture.probe?.let { options.with(PROBE_KEY, it) } ?: options
}

@Serializable
data class ConfigOverrides(
    val baseUrl: String? = null,
    val maxPages: Int? = null,
    val maxItems: Int? = null,
    /** Overrides the client-wide retry cap as a TOTAL attempt count. */
    val maxRetries: Int? = null,
    /** "bearer" (the default) or "cookie": the auth strategy over the token test-token. */
    val auth: String? = null,
    /** Hosts the client lets use plain http, passed through the SDK's own developmentHttpHosts. */
    val developmentHttpHosts: List<String>? = null,
    /**
     * Shortens the upload storage hop's stall bound (two minutes by default)
     * through the SDK's test-only seam, setStorageStallTimeoutForConformance
     * in com.basecamp.fizzy.testing, which requires opting in to
     * @StorageStallTestingApi: the bound is a constant, not configuration.
     */
    val storageStallTimeoutMs: Long? = null,
    /** Turns on the SDK's ETag store (FizzyConfig.enableCache). */
    val cacheEnabled: Boolean? = null,
)

@Serializable
data class MockResponse(
    val status: Int = 200,
    val headers: Map<String, String> = emptyMap(),
    val body: JsonElement? = null,
    val delay: Int? = null,
    /**
     * The request is taken and recorded, then fails at the transport as a
     * plain IOException: a response lost once the request may have been sent.
     */
    val networkError: Boolean = false,
)

@Serializable
data class Assertion(
    val type: String,
    val expected: JsonElement? = null,
    val path: String? = null,
    val min: Int? = null,
    val max: JsonElement? = null,
    /** requestPath and requestQueryParam: which recorded request to read, zero-based; absent means the first. */
    val index: Int? = null,
    /**
     * requestBodyField: the JSON value the named field must hold. [ABSENT] when
     * the fixture gives none (presence only); a JSON null in the fixture decodes
     * to JsonNull, not to [ABSENT], so it asserts a null value.
     */
    val value: JsonElement = ABSENT,
    /** requestHeaderSame: the second request to compare, indexed as [index] is. */
    val otherIndex: Int? = null,
) {
    companion object {
        /** Compared by identity: no decoded value is this instance. */
        val ABSENT: JsonElement = JsonPrimitive("<runner: no value given>")
    }
}

// ---------------------------------------------------------------------------
// Execution result
// ---------------------------------------------------------------------------

data class ExecResult(
    val value: Any? = null,
    val error: Throwable? = null,
    val lastMockStatus: Int = 0,
    /** The client's configured base URL origin, which page-read fixtures write as `{origin}`. */
    val clientOrigin: String = "",
)

data class RequestRecord(
    val timeMs: Long,
    val method: String,
    val url: String,
    val body: String?,
    val headers: Headers,
    val responseStatus: Int = 0,
    /** Ktor carries Content-Type on the outgoing body, not in [headers]. */
    val contentType: String? = null,
    /** Likewise Content-Length, when the body declares one. */
    val contentLength: Long? = null,
)

// ---------------------------------------------------------------------------
// Main entry point
// ---------------------------------------------------------------------------

private val json = Json {
    ignoreUnknownKeys = true
    isLenient = true
}

fun main() {
    val testsDir = if (System.getenv("CONFORMANCE_TESTS_DIR") != null) {
        System.getenv("CONFORMANCE_TESTS_DIR")
    } else {
        "../conformance/tests"
    }

    val dir = File(testsDir)
    if (!dir.isDirectory) {
        System.err.println("Tests directory not found: $testsDir")
        System.exit(1)
    }

    val files = dir.listFiles { f -> f.extension == "json" }?.sorted() ?: emptyList()
    if (files.isEmpty()) {
        System.err.println("No test files found in $testsDir")
        System.exit(1)
    }

    var passed = 0
    var failed = 0
    var skipped = 0

    for (file in files) {
        val cases: List<TestCase> = json.decodeFromString(file.readText())
        println("\n=== ${file.name} (${cases.size} tests) ===")

        for (tc in cases) {
            val (result, records, foreignRecords) = try {
                runTest(tc)
            } catch (e: FixtureError) {
                println("    FIXTURE ERROR: ${e.message}")
                println("  FAIL  ${tc.name}")
                failed++
                continue
            }
            when (checkAssertions(tc, result, records, foreignRecords)) {
                AssertResult.PASS -> {
                    println("  PASS  ${tc.name}")
                    passed++
                }
                AssertResult.SKIP -> {
                    println("  SKIP  ${tc.name}")
                    skipped++
                }
                AssertResult.FAIL -> {
                    println("  FAIL  ${tc.name}")
                    failed++
                }
            }
        }
    }

    println("\n$passed passed, $failed failed, $skipped skipped")
    if (failed > 0) System.exit(1)
}

// ---------------------------------------------------------------------------
// Test runner
// ---------------------------------------------------------------------------

/**
 * Rewrite Link header URLs so same-origin links point to the client's base URL
 * while cross-origin links are left alone.
 */
private fun rewriteLinkHeaders(
    headers: Map<String, String>,
    fixtureOrigin: String,
    clientOrigin: String,
): Map<String, String> {
    val linkVal = headers["Link"] ?: return headers
    if (fixtureOrigin == clientOrigin) return headers

    val newLink = linkVal.replace(fixtureOrigin, clientOrigin)
    return headers + ("Link" to newLink)
}

/** A fixture the runner cannot run as written: the case fails, it is never passed. */
class FixtureError(message: String) : Exception(message)

/**
 * The runner's second mock origin. The MockEngine answers it from the same
 * mockResponses queue as the API origin and records its requests apart, for
 * foreignRequestCount; every other assertion reads the API origin's alone.
 */
private const val FOREIGN_ORIGIN = "http://foreign.localhost:9877"
private const val FOREIGN_ORIGIN_TOKEN = "{{foreignOrigin}}"

/**
 * Replaces {{foreignOrigin}} anywhere in a header value. Any other "{{" left
 * behind is a fixture error: a typo'd token served literally resolves as a
 * same-origin path, and a case counting foreign requests would then pass having
 * never named the foreign origin.
 */
private fun resolveHeaders(headers: Map<String, String>): Map<String, String> =
    headers.mapValues { (name, value) ->
        val resolved = value.replace(FOREIGN_ORIGIN_TOKEN, FOREIGN_ORIGIN)
        if ("{{" in resolved) {
            throw FixtureError("unrecognised header token in $name: \"$value\" (only {{foreignOrigin}} is defined)")
        }
        resolved
    }

private const val ORIGIN_TOKEN = "{{origin}}"

/**
 * Replaces {{origin}} (the client's base URL origin) and {{foreignOrigin}} in
 * every string of a mock body. Any other "{{" left behind is a fixture error,
 * as in headers.
 */
private fun resolveBody(body: JsonElement?, origin: String): JsonElement? = when (body) {
    null, JsonNull -> body
    is JsonPrimitive -> if (body.isString) {
        val resolved = body.content.replace(ORIGIN_TOKEN, origin).replace(FOREIGN_ORIGIN_TOKEN, FOREIGN_ORIGIN)
        if ("{{" in resolved) {
            throw FixtureError("unrecognised body token in \"${body.content}\" (only {{origin}} and {{foreignOrigin}} are defined)")
        }
        JsonPrimitive(resolved)
    } else body
    is JsonArray -> JsonArray(body.map { resolveBody(it, origin)!! })
    is JsonObject -> JsonObject(body.mapValues { (_, v) -> resolveBody(v, origin)!! })
}

private fun isForeign(url: Url): Boolean {
    val foreign = Url(FOREIGN_ORIGIN)
    return url.protocol.name.equals(foreign.protocol.name, ignoreCase = true) &&
        url.host.equals(foreign.host, ignoreCase = true) &&
        url.port == foreign.port
}

private fun extractOrigin(url: String): String {
    val schemeEnd = url.indexOf("://")
    if (schemeEnd < 0) return url
    val afterScheme = schemeEnd + 3
    val pathStart = url.indexOf('/', afterScheme)
    return if (pathStart < 0) url else url.substring(0, pathStart)
}

fun runTest(tc: TestCase): Triple<ExecResult, List<RequestRecord>, List<RequestRecord>> {
    val records = mutableListOf<RequestRecord>()
    val foreignRecords = mutableListOf<RequestRecord>()
    var mockIdx = 0
    var lastResponseStatus = 0

    // Fixture Link headers assume this origin; client uses clientBaseUrl.
    val fixtureBaseUrl = tc.configOverrides?.baseUrl ?: "https://fizzy.do"
    val clientBaseUrl = tc.configOverrides?.baseUrl ?: "http://localhost:9876"
    val fixtureOrigin = extractOrigin(fixtureBaseUrl)
    val clientOrigin = extractOrigin(clientBaseUrl)
    if (isForeign(Url(clientBaseUrl))) throw FixtureError("baseUrl $clientBaseUrl is the runner's foreign origin")
    when (tc.configOverrides?.auth) {
        null, "bearer", "cookie" -> {}
        else -> throw FixtureError("unknown configOverrides.auth \"${tc.configOverrides.auth}\"")
    }
    // Resolved up front, so a fixture error fails the case before anything is sent.
    val mockHeaders = tc.mockResponses.map { resolveHeaders(it.headers) }
    val mockBodies = tc.mockResponses.map { resolveBody(it.body, clientOrigin) }

    // MockEngine answers every host, so a development host that does not
    // resolve (nip.io) is served like any other, and a request to ANOTHER
    // listed development host shares the queue and is recorded with the API
    // origin's, so a Link the SDK wrongly followed there counts as a second
    // request. The API host itself is answered on its own origin only: a
    // request to it on another scheme or port is recorded (so it still counts)
    // but gets no answer, so a case that passes pins the origin the SDK dialed.
    val clientUrl = Url(clientBaseUrl)
    val mockEngine = MockEngine { request ->
        if (!isForeign(request.url) &&
            request.url.host.equals(clientUrl.host, ignoreCase = true) &&
            (!request.url.protocol.name.equals(clientUrl.protocol.name, ignoreCase = true) || request.url.port != clientUrl.port)
        ) {
            records.add(
                RequestRecord(
                    timeMs = System.currentTimeMillis(),
                    method = request.method.value,
                    url = request.url.toString(),
                    body = request.body.toByteArray().decodeToString(),
                    headers = request.headers,
                    contentType = request.body.contentType?.toString(),
                )
            )
            throw IllegalStateException("runner: no route for ${request.url.protocol.name}://${request.url.hostWithPort}: the API host is answered on ${clientOrigin} only")
        }
        val bodyBytes = request.body.toByteArray()
        val bodyText = bodyBytes.decodeToString()
        // One queue, answered by whichever origin is asked next; the foreign
        // origin's requests are recorded apart.
        val log = if (isForeign(request.url)) foreignRecords else records

        // The slot is taken, and the request recorded, as it arrives: a delayed
        // answer the SDK gives up on (a storage stall) still counts, and a
        // resend arriving while it is held takes the next slot. Two requests
        // can be in flight at once, so both are guarded.
        val slot = synchronized(records) { if (mockIdx < tc.mockResponses.size) mockIdx++ else -1 }
        if (slot >= 0) {
            val headers = mockHeaders[slot]
            val mockBody = mockBodies[slot]
            val mock = tc.mockResponses[slot]
            synchronized(records) {
                lastResponseStatus = if (mock.networkError) 0 else mock.status
                log.add(
                    RequestRecord(
                        timeMs = System.currentTimeMillis(),
                        method = request.method.value,
                        url = request.url.toString(),
                        body = bodyText,
                        headers = request.headers,
                        responseStatus = if (mock.networkError) 0 else mock.status,
                        contentType = request.body.contentType?.toString(),
                        contentLength = request.body.contentLength,
                    )
                )
            }
            if (mock.networkError) {
                throw java.io.IOException("runner: networkError (the response was lost)")
            }
            // A suspending delay, cancelled with the call: an answer the SDK
            // abandoned ends here rather than holding a thread past the case.
            if (mock.delay != null && mock.delay > 0) {
                delay(mock.delay.toLong())
            }
            val content = when {
                mockBody == null || mockBody is JsonNull -> ""
                else -> Json.encodeToString(JsonElement.serializer(), mockBody)
            }
            val rewrittenHeaders = rewriteLinkHeaders(headers, fixtureOrigin, clientOrigin)
            val mockHeaders = headersOf(
                *rewrittenHeaders.map { (k, v) -> k to listOf(v) }.toTypedArray()
            )
            respond(
                content = content,
                status = HttpStatusCode.fromValue(mock.status),
                headers = mockHeaders,
            )
        } else {
            val hasLink = tc.mockResponses.any { "Link" in it.headers }
            val overflowStatus = if (hasLink) 200 else 500
            synchronized(records) {
                lastResponseStatus = overflowStatus
                log.add(
                    RequestRecord(
                        timeMs = System.currentTimeMillis(),
                        method = request.method.value,
                        url = request.url.toString(),
                        body = bodyText,
                        headers = request.headers,
                        responseStatus = overflowStatus,
                        contentType = request.body.contentType?.toString(),
                        contentLength = request.body.contentLength,
                    )
                )
            }
            if (hasLink) {
                respond(
                    content = "[]",
                    status = HttpStatusCode.OK,
                    headers = headersOf("Content-Type", "application/json"),
                )
            } else {
                respond(content = "", status = HttpStatusCode.InternalServerError)
            }
        }
    }

    requestOptionsForwarded = false
    val result = safeExecute(tc, mockEngine).copy(clientOrigin = clientOrigin)
    if (tc.requestOptions != null && !requestOptionsForwarded) {
        throw FixtureError("case declares requestOptions but the ${tc.operation} dispatch arm does not forward them")
    }
    // If no error, propagate the last success status
    val finalResult = if (result.error == null) {
        result.copy(lastMockStatus = lastResponseStatus)
    } else {
        result
    }
    return Triple(finalResult, records, foreignRecords)
}

fun safeExecute(tc: TestCase, engine: MockEngine): ExecResult {
    return try {
        executeOperation(tc, engine)
    } catch (e: FixtureError) {
        throw e
    } catch (e: IllegalArgumentException) {
        // HTTPS enforcement throws IllegalArgumentException
        ExecResult(
            error = FizzyException.Usage(e.message ?: "Usage error"),
            lastMockStatus = 0,
        )
    } catch (e: FizzyException) {
        ExecResult(error = e, lastMockStatus = e.httpStatus ?: 0)
    } catch (e: Exception) {
        ExecResult(error = e, lastMockStatus = 0)
    }
}

fun executeOperation(tc: TestCase, engine: MockEngine): ExecResult {
    val baseUrl = tc.configOverrides?.baseUrl ?: "http://localhost:9876"

    // A case with request options runs on an app-style HttpClient carrying the
    // probe plugin, so the value is read where an app would read it.
    val probeClient = tc.requestOptions?.let {
        io.ktor.client.HttpClient(engine) { install(ProbePlugin) }
    }
    val client = FizzyClient {
        if (tc.configOverrides?.auth == "cookie") auth(CookieAuth("test-token")) else accessToken("test-token")
        this.baseUrl = baseUrl
        tc.configOverrides?.developmentHttpHosts?.let { developmentHttpHosts = it.toSet() }
        if (probeClient != null) httpClient = probeClient else this.engine = engine
        // The upload's storage PUT runs on a client of the SDK's own unless an
        // engine is opted in: the mock serves both origins.
        storageEngine = engine
        enableRetry = true
        // The transport floors the cap at one attempt, so a 0 here is "no
        // retries, exactly one attempt" rather than "no request". enableRetry
        // stays true: the cap is what the fixture is pinning, and routing 0
        // through the on/off knob would test a different mechanism than the
        // one named.
        tc.configOverrides?.maxRetries?.let { maxRetries = it }
        tc.configOverrides?.cacheEnabled?.let { enableCache = it }
    }
    // The SDK's test-only seam (see ConfigOverrides.storageStallTimeoutMs):
    // per client, so it shortens this case's PUTs and no other's.
    tc.configOverrides?.storageStallTimeoutMs?.let {
        @OptIn(StorageStallTestingApi::class)
        setStorageStallTimeoutForConformance(client, it.milliseconds)
    }

    val accountId = tc.pathParams["accountId"]?.let { jsonElementToString(it) } ?: "999"
    val account = client.forAccount(accountId)

    return runBlocking {
        try {
            // Prior calls: same client, in order, before the case's own call.
            // One that fails, or drops the requestOptions it declares, is a
            // fixture error, not the case's verdict.
            for (prior in tc.priorCalls) {
                requestOptionsForwarded = false
                try {
                    dispatchOperation(prior.asCase(tc), account)
                } catch (e: FixtureError) {
                    throw e
                } catch (e: Exception) {
                    throw FixtureError("prior ${prior.operation} failed: ${e::class.simpleName}: ${e.message}")
                }
                if (prior.requestOptions != null && !requestOptionsForwarded) {
                    throw FixtureError("prior ${prior.operation} declares requestOptions but its dispatch arm does not forward them")
                }
            }
            requestOptionsForwarded = false
            val value = dispatchOperation(tc, account)
            ExecResult(value = value)
        } catch (e: FixtureError) {
            throw e
        } catch (e: NotConfirmedException) {
            ExecResult(error = e, lastMockStatus = e.httpStatus)
        } catch (e: OutcomeUnknownException) {
            ExecResult(error = e, lastMockStatus = e.httpStatus)
        } catch (e: FizzyException) {
            ExecResult(error = e, lastMockStatus = e.httpStatus ?: 0)
        } catch (e: Exception) {
            ExecResult(error = e)
        } finally {
            client.close()
            // FizzyClient leaves a caller's HttpClient open; the runner owns this one.
            probeClient?.close()
        }
    }
}

// ---------------------------------------------------------------------------
// Operation dispatch
// ---------------------------------------------------------------------------

/**
 * Determine whether the test expects actual multi-page pagination.
 * Mirrors the Go runner's hasPagination heuristic: multiple mock responses
 * with Link headers, or urlOrigin assertions testing cross-origin rejection.
 */
private fun hasPagination(tc: TestCase): Boolean {
    if (tc.mockResponses.size > 1 && tc.mockResponses.any { "Link" in it.headers }) return true
    if (tc.assertions.any { it.type == "urlOrigin" }) return true
    return false
}

/**
 * For list tests that don't expect multi-page pagination, limit to the first
 * page's item count so the SDK doesn't follow the Link header.
 */
private fun singlePageOptions(tc: TestCase): PaginationOptions? {
    if (hasPagination(tc)) return null
    val firstBody = tc.mockResponses.firstOrNull()?.body
    val count = (firstBody as? JsonArray)?.size ?: return null
    return if (count > 0) PaginationOptions(maxItems = count) else null
}

suspend fun dispatchOperation(tc: TestCase, account: AccountClient): Any? {
    val pp = tc.pathParams
    val body = tc.requestBody
    val qp = tc.queryParams
    val pageOpts = singlePageOptions(tc)

    return when (tc.operation) {
        // Page siblings (README, "Single-page reads"). The first call takes the
        // case's continuation verbatim; each follow passes the previous page's
        // next through its string form, as a caller persisting it would.
        "ListBoardsPage" -> {
            val ro = requestOptionsOf(tc)
            followPages(tc) { continuation -> account.boards.listPage(continuation, ro) }
        }
        "ListColumnCardsPage" -> followPages(tc) { continuation ->
            account.cards.listColumnCardsPage(pp.string("boardId"), pp.string("columnId"), continuation)
        }
        // The search sibling takes q only when the case gives one: the
        // continuation stands in for it, and without either it is a usage error.
        "SearchCardsPage" -> followPages(tc) { continuation ->
            account.cards.searchPage(q = qp.strOrNull("q"), continuation = continuation)
        }

        // Boards
        "ListBoards" -> account.boards.list(pageOpts, requestOptionsOf(tc))
        "CreateBoard" -> account.boards.create(
            CreateBoardBody(
                name = body?.str("name") ?: "",
                allAccess = body?.boolOrNull("all_access"),
            ),
            requestOptionsOf(tc),
        )
        "GetBoard" -> account.boards.get(pp.string("boardId"), requestOptionsOf(tc))
        "ListBoardAccesses" -> account.boards.listBoardAccesses(
            pp.string("boardId"),
            ListBoardAccessesOptions(page = qp.longOrNull("page"))
        )
        "UpdateBoard" -> account.boards.update(
            pp.string("boardId"),
            UpdateBoardBody(
                name = body?.strOrNull("name"),
                allAccess = body?.boolOrNull("all_access"),
                publicDescription = body?.strOrNull("public_description"),
                userIds = body?.stringListOrNull("user_ids"),
            ),
        )
        "DeleteBoard" -> account.boards.delete(pp.string("boardId"), requestOptionsOf(tc))
        "PublishBoard" -> account.boards.publishBoard(pp.string("boardId"))
        "UnpublishBoard" -> account.boards.unpublishBoard(pp.string("boardId"))

        // Cards
        "ListCards" -> account.cards.list(ListCardsOptions(
            boardIds = qp.stringListOrSingleton("board_ids[]"),
            tagIds = qp.stringListOrSingleton("tag_ids[]"),
            assigneeIds = qp.stringListOrSingleton("assignee_ids[]"),
            creatorIds = qp.stringListOrSingleton("creator_ids[]"),
            closerIds = qp.stringListOrSingleton("closer_ids[]"),
            cardIds = qp.stringListOrSingleton("card_ids[]"),
            columnIds = qp.stringListOrSingleton("column_ids[]"),
            indexedBy = qp.strOrNull("indexed_by"),
            sortedBy = qp.strOrNull("sorted_by"),
            assignmentStatus = qp.strOrNull("assignment_status"),
            creation = qp.strOrNull("creation"),
            closure = qp.strOrNull("closure"),
            terms = qp.stringListOrSingleton("terms[]"),
        ))
        "CreateCard" -> account.cards.create(
            CreateCardBody(title = body?.str("title") ?: "", boardId = body?.str("board_id") ?: ""),
            requestOptionsOf(tc),
        )
        "GetCard" -> account.cards.get(pp.long("cardNumber"))
        "UpdateCard" -> account.cards.update(
            pp.long("cardNumber"),
            UpdateCardBody(
                title = body?.strOrNull("title"),
                description = body?.strOrNull("description"),
            ),
        )
        "DeleteCard" -> account.cards.delete(pp.long("cardNumber"))
        "AssignCard" -> account.cards.assign(
            pp.long("cardNumber"),
            AssignCardBody(assigneeId = body?.str("assignee_id") ?: ""),
        )
        "MoveCard" -> account.cards.move(
            pp.long("cardNumber"),
            MoveCardBody(
                boardId = body?.str("board_id") ?: "",
            ),
        )
        "CloseCard" -> account.cards.close(pp.long("cardNumber"), requestOptionsOf(tc))
        "ReopenCard" -> account.cards.reopen(pp.long("cardNumber"))
        "GoldCard" -> account.cards.gold(pp.long("cardNumber"))
        "UngoldCard" -> account.cards.ungold(pp.long("cardNumber"))
        "DeleteCardImage" -> account.cards.deleteImage(pp.long("cardNumber"))
        "PostponeCard" -> account.cards.postpone(pp.long("cardNumber"))
        "PinCard" -> account.cards.pin(pp.long("cardNumber"))
        "UnpinCard" -> account.cards.unpin(pp.long("cardNumber"))
        "SelfAssignCard" -> account.cards.selfAssign(pp.long("cardNumber"))
        "TagCard" -> account.cards.tag(
            pp.long("cardNumber"),
            TagCardBody(tagTitle = body?.str("tag_title") ?: ""),
        )
        "TriageCard" -> account.cards.triage(pp.long("cardNumber"), TriageCardBody(columnId = body?.str("column_id") ?: ""))
        "UnTriageCard" -> account.cards.untriage(pp.long("cardNumber"))
        "WatchCard" -> account.cards.watch(pp.long("cardNumber"))
        "UnwatchCard" -> account.cards.unwatch(pp.long("cardNumber"))
        "ListStreamCards" -> account.cards.listStreamCards(pp.string("boardId"))
        "ListPostponedCards" -> account.cards.listPostponedCards(pp.string("boardId"))
        "ListClosedCards" -> account.cards.listClosedCards(pp.string("boardId"))
        "PublishCard" -> account.cards.publishCard(pp.long("cardNumber"))
        "SearchCards" -> account.cards.search(qp.strOrNull("q") ?: "")
        "ListActivities" -> account.cards.listActivities(ListActivitiesOptions(
            creatorIds = qp.stringListOrSingleton("creator_ids[]"),
            boardIds = qp.stringListOrSingleton("board_ids[]"),
        ))
        "ListColumnCards" -> account.cards.listColumnCards(pp.string("boardId"), pp.string("columnId"))

        // Columns
        "ListColumns" -> account.columns.list(pp.string("boardId"))
        "CreateColumn" -> account.columns.create(
            pp.string("boardId"),
            CreateColumnBody(
                name = body?.str("name") ?: "",
                color = body?.strOrNull("color"),
            ),
        )
        "GetColumn" -> account.columns.get(pp.string("boardId"), pp.string("columnId"))
        "UpdateColumn" -> account.columns.update(
            pp.string("boardId"),
            pp.string("columnId"),
            UpdateColumnBody(
                name = body?.strOrNull("name"),
                color = body?.strOrNull("color"),
            ),
        )
        "DeleteColumn" -> account.columns.delete(pp.string("boardId"), pp.string("columnId"))

        // Comments
        "ListComments" -> account.comments.list(pp.long("cardNumber"))
        "CreateComment" -> account.comments.create(
            pp.long("cardNumber"),
            CreateCommentBody(body = body?.str("body") ?: ""),
        )
        "GetComment" -> account.comments.get(pp.long("cardNumber"), pp.string("commentId"))
        "UpdateComment" -> account.comments.update(
            pp.long("cardNumber"),
            pp.string("commentId"),
            UpdateCommentBody(body = body?.str("body") ?: ""),
        )
        "DeleteComment" -> account.comments.delete(pp.long("cardNumber"), pp.string("commentId"))

        // Devices
        "RegisterDevice" -> account.devices.register(
            RegisterDeviceBody(
                token = body?.str("token") ?: "",
                platform = body?.str("platform") ?: "",
                name = body?.strOrNull("name"),
            )
        )
        "UnregisterDevice" -> account.devices.unregister(pp.string("deviceToken"))

        // Identity
        "GetMyIdentity" -> account.identity.me(requestOptionsOf(tc))
        "UpdateMyTimezone" -> account.identity.updateTimezone(
            UpdateMyTimezoneBody(timezoneName = body?.str("timezone_name") ?: error("timezone_name is required"))
        )

        // Notifications
        "ListNotifications" -> account.notifications.list()
        "BulkReadNotifications" -> account.notifications.bulkRead(
            BulkReadNotificationsBody(
                notificationIds = body?.stringListOrNull("notification_ids"),
            )
        )
        "GetNotificationTray" -> account.notifications.tray(GetNotificationTrayOptions(
            includeRead = qp.boolOrNull("include_read"),
        ))
        "ReadNotification" -> account.notifications.read(pp.string("notificationId"))
        "UnreadNotification" -> account.notifications.unread(pp.string("notificationId"))

        // Pins
        "ListPins" -> account.pins.list()

        // Reactions
        "ListCommentReactions" -> account.reactions.listForComment(
            pp.long("cardNumber"), pp.string("commentId"),
        )
        "CreateCommentReaction" -> account.reactions.createForComment(
            pp.long("cardNumber"),
            pp.string("commentId"),
            CreateCommentReactionBody(content = body?.str("content") ?: ""),
        )
        "DeleteCommentReaction" -> account.reactions.deleteForComment(
            pp.long("cardNumber"), pp.string("commentId"), pp.string("reactionId"),
        )
        "ListCardReactions" -> account.reactions.listForCard(pp.long("cardNumber"))
        "CreateCardReaction" -> account.reactions.createForCard(
            pp.long("cardNumber"),
            CreateCardReactionBody(content = body?.str("content") ?: ""),
        )
        "DeleteCardReaction" -> account.reactions.deleteForCard(
            pp.long("cardNumber"), pp.string("reactionId"),
        )

        // Sessions
        "CreateSession" -> account.sessions.create(
            CreateSessionBody(emailAddress = body?.str("email_address") ?: ""),
        )
        "DestroySession" -> account.sessions.destroy()
        "RedeemMagicLink" -> account.sessions.redeemMagicLink(
            RedeemMagicLinkBody(code = body?.str("code") ?: ""),
        )
        "CompleteSignup" -> account.sessions.completeSignup(
            CompleteSignupBody(fullName = body?.str("full_name") ?: ""),
        )
        "CompleteJoin" -> account.sessions.completeJoin(
            CompleteJoinBody(name = body?.str("name") ?: ""),
        )

        // Steps
        "ListSteps" -> account.steps.list(pp.long("cardNumber"))
        "CreateStep" -> account.steps.create(
            pp.long("cardNumber"),
            CreateStepBody(content = body?.str("content") ?: "", completed = body?.boolOrNull("completed")),
        )
        "GetStep" -> account.steps.get(pp.long("cardNumber"), pp.string("stepId"))
        "UpdateStep" -> account.steps.update(
            pp.long("cardNumber"),
            pp.string("stepId"),
            UpdateStepBody(
                content = body?.strOrNull("content"),
                completed = body?.boolOrNull("completed"),
            ),
        )
        "DeleteStep" -> account.steps.delete(pp.long("cardNumber"), pp.string("stepId"))

        // Tags
        "ListTags" -> account.tags.list()

        // Uploads
        // The one-call upload composite: requestBody is its input ({filename,
        // contentType, data}, data the file's bytes as UTF-8), its result the
        // UploadedFile, serialized snake_case.
        "UploadsUpload" -> {
            val input = body ?: throw FixtureError("UploadsUpload needs a requestBody")
            val data = input.str("data") ?: throw FixtureError("UploadsUpload's requestBody needs data")
            account.uploads.upload(
                data.encodeToByteArray(),
                filename = input.str("filename") ?: "",
                contentType = input.str("contentType"),
                requestOptions = requestOptionsOf(tc),
            )
        }
        "CreateDirectUpload" -> account.uploads.createDirect(
            CreateDirectUploadBody(
                blob = body?.get("blob")?.jsonObject.let { blob ->
                    DirectUploadBlob(
                        filename = blob?.str("filename") ?: "",
                        contentType = blob?.str("content_type") ?: "",
                        byteSize = blob?.long("byte_size") ?: 0,
                        checksum = blob?.str("checksum") ?: "",
                    )
                },
            )
        )

        // Users
        "ListUsers" -> account.users.list()
        "GetUser" -> account.users.get(pp.string("userId"))
        "UpdateUser" -> account.users.update(
            pp.string("userId"),
            UpdateUserBody(name = body?.str("name"), avatar = body?.str("avatar")),
        )
        "DeactivateUser" -> account.users.deactivate(pp.string("userId"))
        "RequestEmailAddressChange" -> account.users.requestEmailAddressChange(
            pp.string("userId"),
            RequestEmailAddressChangeBody(emailAddress = body?.str("email_address") ?: ""),
        )
        "ConfirmEmailAddressChange" -> account.users.confirmEmailAddressChange(
            pp.string("userId"),
            pp.string("emailAddressToken"),
        )
        "CreateUserDataExport" -> account.users.createUserDataExport(pp.string("userId"))
        "GetUserDataExport" -> account.users.userDataExport(pp.string("userId"), pp.string("exportId"))

        // Webhooks
        "ListWebhooks" -> account.webhooks.list(pp.string("boardId"))
        "CreateWebhook" -> account.webhooks.create(
            pp.string("boardId"),
            CreateWebhookBody(
                name = body?.str("name") ?: "",
                url = body?.str("url") ?: "",
                subscribedActions = body?.stringListOrNull("subscribed_actions"),
            ),
        )
        "GetWebhook" -> account.webhooks.get(pp.string("boardId"), pp.string("webhookId"))
        "UpdateWebhook" -> account.webhooks.update(
            pp.string("boardId"),
            pp.string("webhookId"),
            UpdateWebhookBody(
                name = body?.strOrNull("name"),
                subscribedActions = body?.stringListOrNull("subscribed_actions"),
            ),
        )
        "DeleteWebhook" -> account.webhooks.delete(pp.string("boardId"), pp.string("webhookId"))
        "ActivateWebhook" -> account.webhooks.activate(pp.string("boardId"), pp.string("webhookId"))
        "ListWebhookDeliveries" -> account.webhooks.listWebhookDeliveries(pp.string("boardId"), pp.string("webhookId"))

        // Miscellaneous — Access Tokens
        "ListAccessTokens" -> account.miscellaneous.listAccessTokens()
        "CreateAccessToken" -> account.miscellaneous.createAccessToken(
            CreateAccessTokenBody(
                description = body?.str("description") ?: "",
                permission = body?.str("permission") ?: "",
            )
        )
        "DeleteAccessToken" -> account.miscellaneous.deleteAccessToken(pp.string("accessTokenId"))

        // Miscellaneous — Account
        "UpdateAccountEntropy" -> account.miscellaneous.updateAccountEntropy(
            UpdateAccountEntropyBody(
                autoPostponePeriodInDays = body?.longOrNull("auto_postpone_period_in_days")?.toInt() ?: 0,
            )
        )
        "CreateAccountExport" -> account.miscellaneous.createAccountExport()
        "GetAccountExport" -> account.miscellaneous.accountExport(pp.string("exportId"))
        "GetJoinCode" -> account.miscellaneous.joinCode()
        "UpdateJoinCode" -> account.miscellaneous.updateJoinCode(
            UpdateJoinCodeBody(
                usageLimit = body?.longOrNull("usage_limit") ?: 0L,
            )
        )
        "ResetJoinCode" -> account.miscellaneous.resetJoinCode()
        "GetAccountSettings" -> account.miscellaneous.accountSettings()
        "UpdateAccountSettings" -> account.miscellaneous.updateAccountSettings(
            UpdateAccountSettingsBody(
                name = body?.str("name") ?: "",
            )
        )

        // Miscellaneous — Board extras
        "UpdateBoardEntropy" -> account.miscellaneous.updateBoardEntropy(
            pp.string("boardId"),
            UpdateBoardEntropyBody(
                autoPostponePeriodInDays = body?.longOrNull("auto_postpone_period_in_days")?.toInt() ?: 0,
            ),
        )
        "UpdateBoardInvolvement" -> account.miscellaneous.updateBoardInvolvement(
            pp.string("boardId"),
            UpdateBoardInvolvementBody(
                involvement = body?.str("involvement") ?: "",
            ),
        )

        // Miscellaneous — Card read/unread
        "MarkCardRead" -> account.miscellaneous.markCardRead(pp.long("cardNumber"))
        "MarkCardUnread" -> account.miscellaneous.markCardUnread(pp.long("cardNumber"))

        // Miscellaneous — Column movement
        "MoveColumnLeft" -> account.miscellaneous.moveColumnLeft(pp.string("columnId"))
        "MoveColumnRight" -> account.miscellaneous.moveColumnRight(pp.string("columnId"))

        // Miscellaneous — Notification settings
        "GetNotificationSettings" -> account.miscellaneous.notificationSettings()
        "UpdateNotificationSettings" -> account.miscellaneous.updateNotificationSettings(
            UpdateNotificationSettingsBody(
                bundleEmailFrequency = body?.str("bundle_email_frequency") ?: "",
            )
        )

        // Miscellaneous — User extras
        "DeleteUserAvatar" -> account.miscellaneous.deleteUserAvatar(pp.string("userId"))
        "CreatePushSubscription" -> account.miscellaneous.createPushSubscription(
            pp.string("userId"),
            CreatePushSubscriptionBody(
                endpoint = body?.str("endpoint") ?: "",
                p256dhKey = body?.str("p256dh_key") ?: "",
                authKey = body?.str("auth_key") ?: "",
            ),
        )
        "DeletePushSubscription" -> account.miscellaneous.deletePushSubscription(
            pp.string("userId"), pp.string("pushSubscriptionId"),
        )
        "UpdateUserRole" -> account.miscellaneous.updateUserRole(
            pp.string("userId"),
            UpdateUserRoleBody(role = body?.str("role") ?: ""),
        )

        else -> throw FizzyException.Usage("Unknown operation: ${tc.operation}")
    }
}

/**
 * The case's continuation with `{origin}` written as the mock server's origin:
 * the client's configured base URL origin, the same one [runTest] rewrites
 * fixture Link headers to and `responseMeta` `next` is compared under.
 */
private fun firstContinuation(tc: TestCase): String? =
    tc.continuation?.replace("{origin}", extractOrigin(tc.configOverrides?.baseUrl ?: "http://localhost:9876"))

/**
 * Calls a page sibling with the case's continuation, then again with each
 * page's next, up to [TestCase.followNext] times or until a page has none.
 * Returns the last page.
 */
private suspend fun followPages(tc: TestCase, read: suspend (String?) -> Page<*>): Page<*> {
    var page = read(firstContinuation(tc))
    for (i in 0 until tc.followNext) {
        val next = page.next ?: break
        page = read(next.toString())
    }
    return page
}

// ---------------------------------------------------------------------------
// Assertion checking
// ---------------------------------------------------------------------------

enum class AssertResult { PASS, FAIL, SKIP }

fun checkAssertions(
    tc: TestCase,
    result: ExecResult,
    records: List<RequestRecord>,
    foreignRecords: List<RequestRecord>,
): AssertResult {
    var anyFailed = false
    var anyEvaluated = false
    for (a in tc.assertions) {
        when (checkAssertion(tc, a, result, records, foreignRecords)) {
            AssertResult.FAIL -> { anyFailed = true; anyEvaluated = true }
            AssertResult.PASS -> { anyEvaluated = true }
            AssertResult.SKIP -> {}
        }
    }
    return when {
        anyFailed -> AssertResult.FAIL
        !anyEvaluated -> AssertResult.SKIP
        else -> AssertResult.PASS
    }
}

fun checkAssertion(
    tc: TestCase,
    a: Assertion,
    result: ExecResult,
    records: List<RequestRecord>,
    foreignRecords: List<RequestRecord>,
): AssertResult {
    when (a.type) {
        "foreignRequestCount" -> {
            // An exact "expected", or a "max" upper bound; anything but an integer
            // is a fixture error.
            val exact = a.expected != null
            val bound = (if (exact) a.expected else a.max)
                ?.let { it as? JsonPrimitive }
                ?.takeUnless { it.isString }
                ?.intOrNull
            if (bound == null) {
                println("    ASSERT FAIL [foreignRequestCount]: fixture error: needs an integer \"expected\" or \"max\", got ${a.expected ?: a.max}")
                return AssertResult.FAIL
            }
            val actual = foreignRecords.size
            if (if (exact) actual != bound else actual > bound) {
                println("    ASSERT FAIL [foreignRequestCount]: expected ${if (exact) "" else "at most "}$bound, got $actual")
                return AssertResult.FAIL
            }
            return AssertResult.PASS
        }

        "requestCount" -> {
            val expected = a.expected.asInt()
            val actual = records.size
            if (actual != expected) {
                println("    ASSERT FAIL [requestCount]: expected $expected, got $actual")
                return AssertResult.FAIL
            }
            return AssertResult.PASS
        }

        "delayBetweenRequests" -> {
            val minMs = a.min ?: a.expected.asInt()
            if (records.size < 2) {
                println("    ASSERT FAIL [delayBetweenRequests]: need at least 2 requests, got ${records.size}")
                return AssertResult.FAIL
            }
            for (i in 1 until records.size) {
                val delay = records[i].timeMs - records[i - 1].timeMs
                if (delay < minMs) {
                    println("    ASSERT FAIL [delayBetweenRequests]: delay between request ${i} and ${i + 1} was ${delay}ms, expected >= ${minMs}ms")
                    return AssertResult.FAIL
                }
            }
            return AssertResult.PASS
        }

        "statusCode" -> {
            val expected = a.expected.asInt()
            val actual = when {
                result.error is FizzyException -> (result.error).httpStatus ?: 0
                result.error is NotConfirmedException -> (result.error).httpStatus
                result.error is OutcomeUnknownException -> (result.error).httpStatus
                result.lastMockStatus > 0 -> result.lastMockStatus
                records.isNotEmpty() -> records.last().responseStatus
                else -> 200
            }
            if (actual != expected) {
                println("    ASSERT FAIL [statusCode]: expected $expected, got $actual")
                return AssertResult.FAIL
            }
            return AssertResult.PASS
        }

        "noError" -> {
            if (result.error != null) {
                println("    ASSERT FAIL [noError]: got error: ${result.error.message}")
                return AssertResult.FAIL
            }
            return AssertResult.PASS
        }

        "errorCode" -> {
            val expected = a.expected.asString()
            if (result.error == null) {
                println("    ASSERT FAIL [errorCode]: expected error with code \"$expected\", got no error")
                return AssertResult.FAIL
            }
            // NotConfirmedException and OutcomeUnknownException sit outside
            // the sealed FizzyException, each with a code of its own.
            val code = when (val err = result.error) {
                is FizzyException -> err.code
                is NotConfirmedException -> err.code
                is OutcomeUnknownException -> err.code
                else -> {
                    println("    ASSERT FAIL [errorCode]: error is not FizzyException: ${err::class.simpleName}: ${err.message}")
                    return AssertResult.FAIL
                }
            }
            if (code != expected) {
                println("    ASSERT FAIL [errorCode]: expected \"$expected\", got \"$code\"")
                return AssertResult.FAIL
            }
            return AssertResult.PASS
        }

        "errorField" -> {
            if (result.error == null) {
                println("    ASSERT FAIL [errorField]: expected error, got null")
                return AssertResult.FAIL
            }
            val expected = a.expected.asString()
            val outcomeUnknown = result.error as? OutcomeUnknownException
            if (outcomeUnknown != null) {
                val actual: Any? = when (a.path) {
                    "idempotencyKey" -> outcomeUnknown.idempotencyKey
                    "httpStatus" -> outcomeUnknown.httpStatus
                    "retryable" -> outcomeUnknown.retryable
                    "message" -> outcomeUnknown.message
                    "requestId" -> outcomeUnknown.requestId
                    "hint" -> outcomeUnknown.hint
                    else -> {
                        println("    ASSERT FAIL [errorField]: unknown field path \"${a.path}\" on the outcome-unknown error")
                        return AssertResult.FAIL
                    }
                }
                if (actual?.toString() != expected) {
                    println("    ASSERT FAIL [errorField.${a.path}]: expected $expected, got $actual")
                    return AssertResult.FAIL
                }
                return AssertResult.PASS
            }
            val err = result.error
            if (err !is FizzyException) {
                println("    ASSERT FAIL [errorField]: error is not FizzyException")
                return AssertResult.FAIL
            }
            when (a.path) {
                // The key the failed create sent, as its header carried it.
                "idempotencyKey" -> {
                    if (err.idempotencyKey != expected) {
                        println("    ASSERT FAIL [errorField.idempotencyKey]: expected $expected, got ${err.idempotencyKey}")
                        return AssertResult.FAIL
                    }
                }
                "requestId" -> {
                    if (err.requestId != expected) {
                        println("    ASSERT FAIL [errorField.requestId]: expected \"$expected\", got \"${err.requestId}\"")
                        return AssertResult.FAIL
                    }
                }
                // Typed fields, compared as the fixture's JSON literal reads (504, false).
                "httpStatus" -> {
                    if (err.httpStatus?.toString() != expected) {
                        println("    ASSERT FAIL [errorField.httpStatus]: expected $expected, got ${err.httpStatus}")
                        return AssertResult.FAIL
                    }
                }
                "retryable" -> {
                    if (err.retryable.toString() != expected) {
                        println("    ASSERT FAIL [errorField.retryable]: expected $expected, got ${err.retryable}")
                        return AssertResult.FAIL
                    }
                }
                // The error's own message, exactly: errorMessage only checks containment.
                "message" -> {
                    if (err.message != expected) {
                        println("    ASSERT FAIL [errorField.message]: expected \"$expected\", got \"${err.message}\"")
                        return AssertResult.FAIL
                    }
                }
                else -> {
                    println("    ASSERT FAIL [errorField]: unknown field path \"${a.path}\"")
                    return AssertResult.FAIL
                }
            }
            return AssertResult.PASS
        }

        "requestHeaderSame" -> {
            val name = a.path
            val expected = (a.expected as? JsonPrimitive)?.takeIf { !it.isString }?.booleanOrNull
            val index = a.index
            val otherIndex = a.otherIndex
            if (name.isNullOrEmpty() || expected == null || index == null || otherIndex == null) {
                println("    ASSERT FAIL [requestHeaderSame]: fixture error: needs path, a JSON boolean expected, index and otherIndex")
                return AssertResult.FAIL
            }
            checkRequestHeaderSame(records.map { it.headers.getAll(name).orEmpty() }, name, index, otherIndex, expected)
                ?.let {
                    println("    ASSERT FAIL [requestHeaderSame]: $it")
                    return AssertResult.FAIL
                }
            return AssertResult.PASS
        }

        "headerPresent" -> {
            val headerName = a.path ?: return AssertResult.PASS
            if (records.isEmpty()) {
                println("    ASSERT FAIL [headerPresent]: no requests recorded")
                return AssertResult.FAIL
            }
            val index = a.index ?: records.lastIndex
            val last = records.getOrNull(index)
            if (last == null) {
                println("    ASSERT FAIL [headerPresent]: no request at index $index (${records.size} recorded)")
                return AssertResult.FAIL
            }
            if (last.headers[headerName] == null) {
                println("    ASSERT FAIL [headerPresent]: header \"$headerName\" not present on request $index")
                return AssertResult.FAIL
            }
            return AssertResult.PASS
        }

        "headerInjected" -> {
            val headerName = a.path
            if (headerName.isNullOrEmpty()) {
                println("    ASSERT FAIL [headerInjected]: no header named in path")
                return AssertResult.FAIL
            }
            val expected = a.expected.asString()
            val requestIndex = a.index ?: 0
            val record = records.getOrNull(requestIndex)
            if (record == null) {
                println("    ASSERT FAIL [headerInjected]: no request recorded at index $requestIndex (${records.size} requests)")
                return AssertResult.FAIL
            }
            val isContentType = headerName.equals(HttpHeaders.ContentType, ignoreCase = true)
            val actual = record.headers[headerName] ?: if (isContentType) record.contentType else null
            // Ktor renders Content-Type with its parameters (charset), so a media type matches its prefix.
            val matches = if (isContentType) {
                actual != null && actual.substringBefore(';').trim().equals(expected, ignoreCase = true)
            } else {
                actual == expected
            }
            if (!matches) {
                println("    ASSERT FAIL [headerInjected]: request $requestIndex header \"$headerName\" expected \"$expected\", got \"$actual\"")
                return AssertResult.FAIL
            }
            return AssertResult.PASS
        }

        "headerAbsent" -> {
            // Trimmed, so "Cache-Control " cannot pass by naming no header the request carries.
            val headerName = a.path?.trim()
            if (headerName.isNullOrEmpty()) {
                println("    ASSERT FAIL [headerAbsent]: no header named in path")
                return AssertResult.FAIL
            }
            val requestIndex = a.index ?: 0
            val record = records.getOrNull(requestIndex)
            if (record == null) {
                println("    ASSERT FAIL [headerAbsent]: no request recorded at index $requestIndex (${records.size} requests)")
                return AssertResult.FAIL
            }
            // Ktor's Headers match names case-insensitively; Content-Type rides the body.
            val isContentType = headerName.equals(HttpHeaders.ContentType, ignoreCase = true)
            val actual = record.headers[headerName] ?: if (isContentType) record.contentType else null
            if (actual != null) {
                println("    ASSERT FAIL [headerAbsent]: request $requestIndex carried header \"$headerName\": \"$actual\"")
                return AssertResult.FAIL
            }
            return AssertResult.PASS
        }

        "headerValue" -> {
            val headerName = a.path ?: ""
            val expected = a.expected.asString()
            if (records.isEmpty()) {
                println("    ASSERT FAIL [headerValue]: no requests recorded")
                return AssertResult.FAIL
            }
            val index = a.index ?: records.lastIndex
            val record = records.getOrNull(index)
            if (record == null) {
                println("    ASSERT FAIL [headerValue]: no request at index $index (${records.size} recorded)")
                return AssertResult.FAIL
            }
            // Ktor carries Content-Type and Content-Length on the body, not in the headers.
            val actual = record.headers[headerName] ?: when {
                headerName.equals("Content-Type", ignoreCase = true) -> record.contentType
                headerName.equals("Content-Length", ignoreCase = true) -> record.contentLength?.toString()
                else -> null
            }
            if (actual != expected) {
                println("    ASSERT FAIL [headerValue]: header \"$headerName\" on request $index expected \"$expected\", got \"$actual\"")
                return AssertResult.FAIL
            }
            return AssertResult.PASS
        }

        "requestPath" -> {
            val expected = a.expected.asString()
            if (records.isEmpty()) {
                println("    ASSERT FAIL [requestPath]: no requests recorded")
                return AssertResult.FAIL
            }
            val index = a.index ?: 0
            val record = records.getOrNull(index)
            if (record == null) {
                println("    ASSERT FAIL [requestPath]: no request at index $index (${records.size} recorded)")
                return AssertResult.FAIL
            }
            val actualPath = Url(record.url).encodedPath
            if (actualPath != expected) {
                println("    ASSERT FAIL [requestPath]: expected \"$expected\", got \"$actualPath\"")
                return AssertResult.FAIL
            }
            return AssertResult.PASS
        }

        "urlOrigin" -> {
            val expected = a.expected.asString()
            if (expected == "rejected" && tc.operation.endsWith("Page")) {
                // A page read must fail, not hand out the cross-origin next
                // link: a silent stop after one request is exactly that bug.
                if (result.error == null || records.size > 1) {
                    println("    ASSERT FAIL [urlOrigin]: expected the page read to raise an error after <= 1 request, got ${result.error?.message ?: "no error"} after ${records.size} requests")
                    return AssertResult.FAIL
                }
            } else if (expected == "rejected") {
                // Cross-origin/protocol-downgrade Link rejected: either error or silent stop
                if (result.error == null && records.size > 1) {
                    println("    ASSERT FAIL [urlOrigin]: expected cross-origin Link to not be followed, got ${records.size} requests")
                    return AssertResult.FAIL
                }
            }
            return AssertResult.PASS
        }

        "responseMeta" -> {
            // Page reads only: the last page's itemCount, hasNext, next and
            // totalCount. `next` is compared with the client's origin written
            // as the literal `{origin}`; a JSON null expects null.
            val page = result.value as? Page<*>
            if (page == null) {
                println("    ASSERT FAIL [responseMeta]: no page read result (error: ${result.error?.message})")
                return AssertResult.FAIL
            }
            val actual: Any? = when (a.path) {
                "itemCount" -> page.items.size.toLong()
                "hasNext" -> page.hasNext
                "totalCount" -> page.totalCount
                "next" -> page.next?.let { next ->
                    if (result.clientOrigin.isNotEmpty() && next.startsWith(result.clientOrigin + "/")) {
                        "{origin}" + next.removePrefix(result.clientOrigin)
                    } else {
                        next
                    }
                }
                else -> {
                    println("    ASSERT FAIL [responseMeta]: unknown page-read meta field \"${a.path}\"")
                    return AssertResult.FAIL
                }
            }
            val expected: Any? = when (val e = a.expected) {
                null, is JsonNull -> null
                is JsonPrimitive -> if (e.isString) e.content else e.booleanOrNull ?: e.longOrNull ?: e.content
                else -> e.toString()
            }
            val matches = when {
                expected is String && actual !is String -> false
                else -> expected == actual
            }
            if (!matches) {
                println("    ASSERT FAIL [responseMeta.${a.path}]: expected $expected, got $actual")
                return AssertResult.FAIL
            }
            return AssertResult.PASS
        }

        "responseBody" -> {
            // The SDK's decoded result, re-serialized to JSON through its own
            // serializers, read at the dot-separated path and compared with
            // expected. A decoder that drops or rewrites a value fails here.
            if (result.error != null) {
                println("    ASSERT FAIL [responseBody]: got error: ${result.error.message}")
                return AssertResult.FAIL
            }
            // No path: the whole result. Expected null passes only when the SDK
            // returned no value at all (Kotlin null). Unit, an empty model or a
            // model of defaults is a value, so it fails, as does any value
            // against a non-null expected that it does not equal.
            if (a.path.isNullOrEmpty()) {
                val expected = a.expected ?: JsonNull
                if (expected is JsonNull) {
                    if (result.value != null) {
                        println("    ASSERT FAIL [responseBody]: expected no value, got ${result.value::class.simpleName}: ${result.value}")
                        return AssertResult.FAIL
                    }
                    return AssertResult.PASS
                }
                if (result.value == null || result.value is Unit) {
                    println("    ASSERT FAIL [responseBody]: expected $expected, got no value")
                    return AssertResult.FAIL
                }
            }
            val body = try {
                encodeResult(result.value)
            } catch (e: Exception) {
                println("    ASSERT FAIL [responseBody]: cannot re-encode ${result.value?.let { it::class.simpleName }}: ${e.message}")
                return AssertResult.FAIL
            }
            val actual = readPath(body, a.path)
            if (actual == null) {
                println("    ASSERT FAIL [responseBody]: no value at \"${a.path}\" in $body")
                return AssertResult.FAIL
            }
            val expected = a.expected ?: JsonNull
            if (!responseValueMatches(expected, actual)) {
                println("    ASSERT FAIL [responseBody${a.path?.let { ".$it" } ?: ""}]: expected $expected, got $actual")
                return AssertResult.FAIL
            }
            return AssertResult.PASS
        }

        "requestBodyField" -> {
            val expected = a.expected.asString()
            if (records.isEmpty()) {
                println("    ASSERT FAIL [requestBodyField]: no requests recorded")
                return AssertResult.FAIL
            }
            // Un-indexed: the last request whose raw body is non-empty
            // (conformance/schema.json); an explicit index reads exactly that request.
            val index = a.index ?: records.indexOfLast { !it.body.isNullOrEmpty() }
            if (index < 0) {
                println("    ASSERT FAIL [requestBodyField]: no recorded request has a body")
                return AssertResult.FAIL
            }
            val last = records.getOrNull(index)
            if (last == null) {
                println("    ASSERT FAIL [requestBodyField]: no request at index $index (${records.size} recorded)")
                return AssertResult.FAIL
            }
            if (last.body.isNullOrBlank()) {
                println("    ASSERT FAIL [requestBodyField]: request $index body is empty")
                return AssertResult.FAIL
            }
            val bodyObj = json.parseToJsonElement(last.body).jsonObject
            if (expected !in bodyObj) {
                println("    ASSERT FAIL [requestBodyField]: field \"$expected\" not found in request body (keys: ${bodyObj.keys})")
                return AssertResult.FAIL
            }
            // With a value, the field's JSON must equal it as JSON: false is
            // false, not true, null or a string. Without one, presence alone.
            if (a.value !== Assertion.ABSENT && bodyObj[expected] != a.value) {
                println("    ASSERT FAIL [requestBodyField]: field \"$expected\" expected ${a.value}, got ${bodyObj[expected]}")
                return AssertResult.FAIL
            }
            return AssertResult.PASS
        }

        "requestQueryParam" -> {
            val paramName = a.path ?: ""
            if (records.isEmpty()) {
                println("    ASSERT FAIL [requestQueryParam]: no requests recorded")
                return AssertResult.FAIL
            }
            val index = a.index ?: 0
            val record = records.getOrNull(index)
            if (record == null) {
                println("    ASSERT FAIL [requestQueryParam]: no request at index $index (${records.size} recorded)")
                return AssertResult.FAIL
            }
            val parsedUrl = Url(record.url)
            val expectedEl = a.expected
            if (expectedEl is JsonArray) {
                val expected = expectedEl.map { it.jsonPrimitive.content }
                val actual = parsedUrl.parameters.getAll(paramName) ?: emptyList()
                if (actual != expected) {
                    println("    ASSERT FAIL [requestQueryParam]: param \"$paramName\" expected $expected, got $actual")
                    return AssertResult.FAIL
                }
            } else {
                val expected = expectedEl.asString()
                val actual = parsedUrl.parameters[paramName]
                if (actual != expected) {
                    println("    ASSERT FAIL [requestQueryParam]: param \"$paramName\" expected \"$expected\", got \"$actual\"")
                    return AssertResult.FAIL
                }
            }
            return AssertResult.PASS
        }

        "requestMethod" -> {
            val expected = a.expected.asString()
            val index = a.index ?: 0
            val record = records.getOrNull(index)
            if (record == null) {
                println("    ASSERT FAIL [requestMethod]: no request at index $index (${records.size} recorded)")
                return AssertResult.FAIL
            }
            if (!record.method.equals(expected, ignoreCase = true)) {
                println("    ASSERT FAIL [requestMethod]: request $index expected $expected, got ${record.method}")
                return AssertResult.FAIL
            }
            return AssertResult.PASS
        }

        "errorMessage" -> {
            val expected = a.expected.asString()
            val err = result.error
            if (err == null) {
                println("    ASSERT FAIL [errorMessage]: expected an error containing \"$expected\", got no error")
                return AssertResult.FAIL
            }
            if (expected !in (err.message ?: "")) {
                println("    ASSERT FAIL [errorMessage]: expected the message to contain \"$expected\", got \"${err.message}\"")
                return AssertResult.FAIL
            }
            return AssertResult.PASS
        }

        "errorMessageAbsent" -> {
            val forbidden = a.expected.asString()
            val err = result.error
            if (err == null) {
                println("    ASSERT FAIL [errorMessageAbsent]: expected an error, got none")
                return AssertResult.FAIL
            }
            if (renderings(err).any { forbidden in it }) {
                println("    ASSERT FAIL [errorMessageAbsent]: the error's rendering contains \"$forbidden\"")
                return AssertResult.FAIL
            }
            return AssertResult.PASS
        }

        else -> {
            println("    ASSERT SKIP [${ a.type }]: unsupported assertion type")
            return AssertResult.SKIP
        }
    }
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

/** Every way an error renders: message, toString, hint and stack trace, down its cause chain. */
private fun renderings(err: Throwable): List<String> = generateSequence(err) { it.cause }.take(16).flatMap { e ->
    sequenceOf(e.message.orEmpty(), e.toString(), (e as? FizzyException)?.hint.orEmpty(), e.stackTraceToString())
}.toList()

/** Every member written, defaults included, so a path to one is never missing for that reason. */
private val resultJson = Json { encodeDefaults = true }

/**
 * An operation's result as JSON, through the SDK's own serializers: a model by
 * its generated serializer (open enums as their raw string, instants by
 * WireInstantSerializer), a list or page item by item, raw JSON as it is.
 */
internal fun encodeResult(value: Any?): JsonElement = when (value) {
    null, is Unit -> JsonNull
    is JsonElement -> value
    is Page<*> -> JsonArray(value.items.map { encodeResult(it) })
    is List<*> -> JsonArray(value.map { encodeResult(it) })
    is String -> JsonPrimitive(value)
    is Number -> JsonPrimitive(value)
    is Boolean -> JsonPrimitive(value)
    else -> resultJson.encodeToJsonElement(kotlinx.serialization.serializer(value.javaClass), value)
}

/** The element at a dot-separated path (a number indexes an array); the whole body for no path; null when absent. */
internal fun readPath(body: JsonElement, path: String?): JsonElement? {
    if (path.isNullOrEmpty()) return body
    var cur: JsonElement = body
    for (key in path.split('.')) {
        cur = when (cur) {
            is JsonObject -> cur[key] ?: return null
            is JsonArray -> key.toIntOrNull()?.let { cur.jsonArray.getOrNull(it) } ?: return null
            else -> return null
        }
    }
    return cur
}

/**
 * expected against the re-encoded value. This SDK has a native instant type
 * (kotlin.time.Instant), so an RFC 3339 expected string is compared with the
 * value as the moment it names (conformance/schema.json, path): a re-render in
 * an equal spelling (Z for +00:00, .000 dropped) passes, a shifted moment
 * fails. Everything else is compared as JSON.
 */
internal fun responseValueMatches(expected: JsonElement, actual: JsonElement): Boolean {
    val expectedInstant = (expected as? JsonPrimitive)?.takeIf { it.isString }?.let { kotlin.time.Instant.parseOrNull(it.content) }
    if (expectedInstant != null) {
        val actualInstant = (actual as? JsonPrimitive)?.takeIf { it.isString }?.let { kotlin.time.Instant.parseOrNull(it.content) }
        return actualInstant == expectedInstant
    }
    return expected == actual
}

private fun jsonElementToString(el: JsonElement): String = when (el) {
    is JsonPrimitive -> el.content
    else -> el.toString()
}

private fun Map<String, JsonElement>.long(key: String): Long {
    val el = this[key] ?: throw IllegalArgumentException("Missing path param: $key")
    return when (el) {
        is JsonPrimitive -> el.long
        else -> el.toString().toLong()
    }
}

private fun Map<String, JsonElement>.longOrNull(key: String): Long? =
    (this[key] as? JsonPrimitive)?.longOrNull

private fun Map<String, JsonElement>.strOrNull(key: String): String? =
    (this[key] as? JsonPrimitive)?.contentOrNull

private fun Map<String, JsonElement>.stringListOrSingleton(key: String): List<String>? = when (val el = this[key]) {
    is JsonArray -> el.map { it.jsonPrimitive.content }
    is JsonPrimitive -> el.contentOrNull?.let { listOf(it) }
    else -> null
}

private fun Map<String, JsonElement>.boolOrNull(key: String): Boolean? {
    val el = (this[key] as? JsonPrimitive) ?: return null
    // Query params may be string "true"/"false" rather than JSON boolean
    return el.booleanOrNull ?: (el.contentOrNull == "true")
}

private fun Map<String, JsonElement>.string(key: String): String {
    val el = this[key] ?: throw IllegalArgumentException("Missing path param: $key")
    return jsonElementToString(el)
}

private fun JsonObject.str(key: String): String? = this[key]?.jsonPrimitive?.content
private fun JsonObject.strOrNull(key: String): String? = this[key]?.jsonPrimitive?.contentOrNull
private fun JsonObject.long(key: String): Long? = this[key]?.jsonPrimitive?.long
private fun JsonObject.longOrNull(key: String): Long? = this[key]?.jsonPrimitive?.longOrNull
private fun JsonObject.boolOrNull(key: String): Boolean? = this[key]?.jsonPrimitive?.booleanOrNull

private fun JsonObject.longListOrNull(key: String): List<Long>? =
    (this[key] as? JsonArray)?.map { it.jsonPrimitive.long }

private fun JsonObject.stringListOrNull(key: String): List<String>? =
    (this[key] as? JsonArray)?.map { it.jsonPrimitive.content }

private fun JsonElement?.asInt(): Int = when (this) {
    is JsonPrimitive -> if (isString) content.toInt() else int
    else -> 0
}

private fun JsonElement?.asString(): String = when (this) {
    is JsonPrimitive -> content
    else -> this?.toString() ?: ""
}
