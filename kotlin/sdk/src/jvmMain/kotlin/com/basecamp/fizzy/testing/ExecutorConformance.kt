package com.basecamp.fizzy.testing

import com.basecamp.fizzy.CachePolicy
import com.basecamp.fizzy.ExecutorException
import com.basecamp.fizzy.ExecutorRequest
import com.basecamp.fizzy.ExecutorResponse
import com.basecamp.fizzy.FizzyClient
import com.basecamp.fizzy.FizzyException
import com.basecamp.fizzy.OperationInfo
import com.basecamp.fizzy.RequestBody
import com.basecamp.fizzy.RequestExecutor
import com.basecamp.fizzy.RequestOptions
import com.basecamp.fizzy.RetryPolicy
import com.basecamp.fizzy.generated.boards
import com.sun.net.httpserver.HttpExchange
import com.sun.net.httpserver.HttpServer
import io.ktor.http.Headers
import io.ktor.http.HttpMethod
import io.ktor.utils.io.ByteReadChannel
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.withTimeoutOrNull
import java.io.IOException
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.SocketTimeoutException
import java.util.Collections
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference

/**
 * A conformance suite for a [RequestExecutor] (basecamp-sdk SPEC.md §13
 * "Request Executor"), run against a loopback server the suite starts and stops.
 *
 * An app that brings its own executor runs it from its own tests:
 *
 * ```kotlin
 * val report = ExecutorConformance.check { baseUrl -> MyExecutor(okHttp) }
 * assertTrue(report.passed, report.toString())
 * ```
 *
 * The status, once-only and cache-miss cases also build a [FizzyClient] on
 * the executor and check the client's mapping of what it returns.
 *
 * The factory is handed the loopback server's base URL, for an executor that
 * needs one (the SDK's own [com.basecamp.fizzy.DefaultExecutor] refuses a URL
 * outside its configured origin); an executor that sends wherever it is told
 * can ignore it. No test framework is needed: the result is a [Report].
 *
 * The cases:
 * - **sends-as-given**: the method, URL (query included), headers and body
 *   reach the server as the request names them, User-Agent, Accept and
 *   Content-Type each exactly once; Accept and Content-Type unchanged, while
 *   User-Agent may be the executor's own (append the SDK's token to it);
 *   the response's status, headers and body come back as the server sent them.
 * - **statuses-pass-through**: 304, 401, 403, 404, 422, 429 (with
 *   Retry-After), 500 and 503 come back as responses, with their status,
 *   headers and body, never as thrown errors; a client on the executor maps
 *   each (a 304 to api_error, a 429 with its Retry-After of 1).
 * - **non-idempotent-once**: a non-idempotent POST answered 503 is sent once.
 * - **cache-miss**: an `only-if-cached` read with nothing cached either throws
 *   [ExecutorException.CacheMiss] or returns the 504, and is not retried; an
 *   executor may answer it from its own store without sending, but whatever
 *   it does send carries `only-if-cached`, so the origin can say "nothing
 *   stored" instead of serving (and the executor discarding) a full read.
 * - **streaming-body**: a 1 MiB streamed body arrives whole and in order, and
 *   reaches the server exactly once (a POST sent twice is two uploads); when
 *   the executor declares [RequestExecutor.supportsUploadProgress], the last
 *   progress report's sent count equals its length.
 * - **cancellation**: cancelling the caller while the server stalls ends
 *   [RequestExecutor.execute] with cancellation, promptly: execute itself
 *   ends by throwing it, never by returning or swallowing it, and the request
 *   it abandoned ends at the server too: every connection it opened for the
 *   held request closes while the server still holds the reply, none left
 *   running detached from the caller.
 * - **errors-pass-through**: a client on an executor the suite supplies, which
 *   throws an exception of a suite-private type, surfaces that same instance,
 *   unwrapped ("The executor's own errors are the app's"). It checks
 *   the SDK side of the seam, the version the app links: [executorFor]'s
 *   executor is not called.
 * - **revalidation**: a resource answered 200 with an ETag and 304 to that
 *   validator reads twice through a client on the executor, both with the
 *   body: an executor that sends validators resolves the 304 itself, and one
 *   that hands the raw 304 back fails.
 * - **not-modified**: a second such resource is executed twice directly: a
 *   response carrying [ExecutorResponse.notModified] fails unless the server
 *   saw a request during that execute, the last one carried the ETag as
 *   If-None-Match, the server answered it 304, and the response is the 200
 *   with the stored body. The flag is never required.
 * - **not-modified-cache-only**: a third such resource, read once to warm a
 *   cache, is executed under [CachePolicy.CacheOnly] (`only-if-cached`) and
 *   [CachePolicy.NetworkOnly] (`no-cache`): a cache-only answer, hit or miss,
 *   never carries the flag, and a network-only one carries it only as above.
 *   Then a fourth resource, read once with one ETag, changes to a new body
 *   and ETag and is executed network-only: a flagged response there is
 *   judged as above, against the new ETag and body, so flagging the 200 that
 *   answers the old validator fails.
 */
object ExecutorConformance {

    /** One case's outcome. [detail] says what was wrong, or what was seen. */
    class CaseResult(val name: String, val passed: Boolean, val detail: String) {
        override fun toString(): String = (if (passed) "PASS " else "FAIL ") + "$name: $detail"
    }

    /** Every case's outcome; [passed] when all of them passed. */
    class Report(val results: List<CaseResult>) {
        val passed: Boolean get() = results.all { it.passed }
        val failures: List<CaseResult> get() = results.filterNot { it.passed }
        override fun toString(): String = results.joinToString("\n")
    }

    /** The names of the cases, in the order they run. */
    val cases: List<String> = listOf(
        "sends-as-given",
        "statuses-pass-through",
        "non-idempotent-once",
        "cache-miss",
        "streaming-body",
        "cancellation",
        "errors-pass-through",
        "revalidation",
        "not-modified",
        "not-modified-cache-only",
    )

    private const val CASE_TIMEOUT_MILLIS = 15_000L
    private const val STREAM_BYTES = 1024 * 1024
    private const val ANSWER_HEADER = "X-Conformance-Answer"
    private const val SENDS_REPLY = """{"received":"as-given"}"""
    private val REVALIDATED_PATH = Regex("/1/boards/7(\\.json)?")
    private const val REVALIDATED_ETAG = "\"v1\""
    private const val REVALIDATED_BOARD = """{"id":"7","name":"Revalidated","all_access":true,""" +
        """"created_at":"2026-01-01T00:00:00Z","url":"https://fizzy.do/1/boards/7"}"""
    private const val CACHE_ONLY = "only-if-cached"
    private const val PROBED_PATH = "/1/boards/8.json"
    private const val PROBED_ETAG = "\"v8\""
    private const val PROBED_BOARD = """{"id":"8","name":"Probed","all_access":true,""" +
        """"created_at":"2026-01-01T00:00:00Z","url":"https://fizzy.do/1/boards/8"}"""
    private const val POLICY_PATH = "/1/boards/9.json"
    private const val POLICY_ETAG = "\"v9\""
    private const val POLICY_BOARD = """{"id":"9","name":"Policies","all_access":true,""" +
        """"created_at":"2026-01-01T00:00:00Z","url":"https://fizzy.do/1/boards/9"}"""
    private const val CHANGED_PATH = "/1/boards/10.json"
    private const val CHANGED_ETAG_BEFORE = "\"v10a\""
    private const val CHANGED_ETAG_AFTER = "\"v10b\""
    private const val CHANGED_BOARD_BEFORE = """{"id":"10","name":"Before","all_access":true,""" +
        """"created_at":"2026-01-01T00:00:00Z","url":"https://fizzy.do/1/boards/10"}"""
    private const val CHANGED_BOARD_AFTER = """{"id":"10","name":"After","all_access":true,""" +
        """"created_at":"2026-01-01T00:00:00Z","url":"https://fizzy.do/1/boards/10"}"""

    /** How long the case waits, once cancelled, for the server to see the held connection close. */
    private const val PROBE_MILLIS = 3_000L

    /**
     * A client built on [executor], for the cases that prove the mapping a
     * client makes of what the executor returns. Its executes are counted.
     */
    private class Counted(val executor: RequestExecutor) : RequestExecutor {
        val executes = AtomicInteger()
        override suspend fun execute(request: ExecutorRequest): ExecutorResponse {
            executes.incrementAndGet()
            return executor.execute(request)
        }
    }

    private fun clientOn(executor: RequestExecutor, server: Loopback): FizzyClient = FizzyClient {
        baseUrl = server.baseUrl
        this.executor = executor
    }

    /** One generated read through a client on the executor, answered with [status]; what it threw. */
    private suspend fun readThroughClient(
        executor: RequestExecutor,
        server: Loopback,
        options: RequestOptions,
    ): Pair<Throwable?, Int> {
        val counted = Counted(executor)
        val client = clientOn(counted, server)
        try {
            val thrown = try {
                client.forAccount("1").boards.list(requestOptions = options)
                null
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                e
            }
            return thrown to counted.executes.get()
        } finally {
            client.close()
        }
    }

    /** Runs every case, blocking the calling thread; see [run]. */
    @JvmStatic
    fun check(executorFor: (baseUrl: String) -> RequestExecutor): Report = runBlocking { run(executorFor) }

    /**
     * Runs every case. [executorFor] is called twice: once for the suite's
     * server, and once for the cancellation case's stall listener, an origin
     * of its own (127.0.0.1 on another port).
     */
    suspend fun run(executorFor: (baseUrl: String) -> RequestExecutor): Report {
        val server = Loopback()
        try {
            val executor = executorFor(server.baseUrl)
            val steps = listOf<Pair<String, suspend () -> String>>(
                "sends-as-given" to { sendsAsGiven(executor, server) },
                "statuses-pass-through" to { statusesPassThrough(executor, server) },
                "non-idempotent-once" to { nonIdempotentOnce(executor, server) },
                "cache-miss" to { cacheMiss(executor, server) },
                "streaming-body" to { streamingBody(executor, server) },
                // Its stall is served on an origin of its own (see Loopback),
                // so it gets an executor built for that origin.
                "cancellation" to { cancellation(executorFor(server.stallUrl), server) },
                "errors-pass-through" to { errorsPassThrough(server) },
                "revalidation" to { revalidation(executor, server) },
                "not-modified" to { notModified(executor, server) },
                "not-modified-cache-only" to { notModifiedUnderPolicies(executor, server) },
            )
            return Report(steps.map { (name, case) -> runCase(name, case) })
        } finally {
            server.stop()
        }
    }

    /** The path a client's boards.list reads (with or without the .json suffix). */
    private fun isBoardsList(path: String): Boolean = path.removeSuffix(".json") == "/1/boards"

    private class Failure(message: String) : Exception(message)

    private fun describe(thrown: Throwable?): String = when (thrown) {
        null -> "success"
        is FizzyException -> thrown.code
        else -> thrown::class.simpleName ?: "an exception"
    }

    private fun expect(condition: Boolean, message: () -> String) {
        if (!condition) throw Failure(message())
    }

    private suspend fun runCase(name: String, case: suspend () -> String): CaseResult =
        try {
            CaseResult(name, true, withTimeout(CASE_TIMEOUT_MILLIS) { case() })
        } catch (e: Failure) {
            CaseResult(name, false, e.message ?: "failed")
        } catch (e: TimeoutCancellationException) {
            CaseResult(name, false, "did not finish within ${CASE_TIMEOUT_MILLIS / 1000}s")
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            CaseResult(name, false, "threw ${e::class.simpleName}: ${e.message}")
        }

    private fun request(
        server: Loopback,
        method: HttpMethod,
        path: String,
        headers: Headers = Headers.Empty,
        body: RequestBody? = null,
        idempotent: Boolean = method == HttpMethod.Get,
        options: RequestOptions = RequestOptions.Default,
    ) = ExecutorRequest(
        operation = OperationInfo("Conformance", "Conformance", "conformance", !idempotent),
        method = method,
        url = (if (path == "/stall") server.stallUrl else server.baseUrl) + path,
        headers = headers,
        body = body,
        idempotent = idempotent,
        requestOptions = options,
        // As the SDK builds one: a request that is not idempotent is sent
        // once, so an executor honouring the policy as given sends it once.
        retryPolicy = if (idempotent) RetryPolicy.OPERATION_DEFAULT else RetryPolicy.NONE,
    )

    private suspend fun sendsAsGiven(executor: RequestExecutor, server: Loopback): String {
        val payload = """{"name":"conformance"}""".encodeToByteArray()
        val response = executor.execute(
            request(
                server,
                HttpMethod.Post,
                "/sends?a=1&b=two%20words",
                Headers.build {
                    append("User-Agent", "fizzy-sdk-executor-conformance")
                    append("Accept", "application/json")
                    append("Content-Type", "application/json")
                    append("X-Conformance", "as-given")
                },
                RequestBody.bytes(payload, "application/json"),
            ),
        )
        val seen = server.last("/sends") ?: throw Failure("the server saw no request")
        expect(response.status == 200) { "expected 200, got ${response.status}" }
        expect(seen.method == "POST") { "method: expected POST, got ${seen.method}" }
        expect(seen.query == "a=1&b=two%20words") { "query: expected a=1&b=two%20words, got ${seen.query}" }
        expect(seen.header("X-Conformance") == "as-given") { "X-Conformance: got ${seen.header("X-Conformance")}" }
        expect(seen.header("Accept") == "application/json") { "Accept: got ${seen.header("Accept")}" }
        expect(seen.header("Content-Type") == "application/json") {
            "Content-Type: got ${seen.header("Content-Type")}"
        }
        // The executor may replace User-Agent with the app's own (ideally with
        // the SDK's token appended), but never add a second: a product list
        // carries no comma outside a comment, so one is a joined second value.
        val ua = seen.header("User-Agent")
        expect(ua != null && ',' !in ua.replace(Regex("\\([^)]*\\)"), "")) {
            "User-Agent: got $ua; set it (the SDK's or your own), never append a second"
        }
        // Once each: a second value fails whether it arrives on its own line
        // or joined onto the first (most client stacks join repeated values
        // with a comma, which the value checks above catch).
        for (name in listOf("User-Agent", "Accept", "Content-Type")) {
            val count = seen.count(name)
            expect(count == 1) { "$name arrived $count times; the request's headers are the complete set, set not appended" }
        }
        expect(response.body.decodeToString() == SENDS_REPLY) {
            "the response body did not come back as the server sent it: got ${response.body.size} bytes"
        }
        expect(response.headers["X-Conformance-Reply"] == "as-given") {
            "the response headers did not come back as the server sent them"
        }
        expect(seen.body.contentEquals(payload)) { "body: expected ${payload.size} bytes as given, got ${seen.body.size}" }
        expect(server.count("/sends") == 1) { "sent ${server.count("/sends")} times" }
        return "POST with query, headers and body arrived as given"
    }

    private suspend fun statusesPassThrough(executor: RequestExecutor, server: Loopback): String {
        // Sent as not idempotent, so a retrying stack hands back the first answer.
        for (code in listOf(304, 401, 403, 404, 422, 429, 500, 503)) {
            val response = try {
                executor.execute(request(server, HttpMethod.Get, "/status/$code", idempotent = false))
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                throw Failure("a $code was thrown as ${e::class.simpleName} instead of returned")
            }
            expect(response.status == code) { "expected $code, got ${response.status}" }
            if (code != 304) {
                expect(response.body.decodeToString() == "status $code") { "the $code's body did not pass through" }
            }
            expect(response.headers["X-Conformance-Status"] == "$code") { "the $code's headers did not pass through" }
            if (code == 429) {
                expect(response.headers["Retry-After"] == "1") { "the 429's Retry-After did not pass through" }
            }
        }
        val mapped = listOf(
            304 to FizzyException.CODE_API,
            401 to FizzyException.CODE_AUTH,
            403 to FizzyException.CODE_FORBIDDEN,
            404 to FizzyException.CODE_NOT_FOUND,
            422 to FizzyException.CODE_VALIDATION,
            429 to FizzyException.CODE_RATE_LIMIT,
            500 to FizzyException.CODE_API,
        )
        for ((code, expected) in mapped) {
            val (thrown, _) = readThroughClient(executor, server, RequestOptions.Default.withHeader(ANSWER_HEADER, "$code"))
            expect(thrown is FizzyException && thrown.code == expected) {
                "a client on the executor mapped a $code to ${describe(thrown)}, not $expected"
            }
            if (code == 429) {
                val after = (thrown as? FizzyException.RateLimit)?.retryAfterSeconds
                expect(after == 1) { "a client on the executor read the 429's Retry-After as $after, not 1" }
            }
        }
        return "304, 401, 403, 404, 422, 429, 500 and 503 returned with status, headers and body, and mapped by a client"
    }

    private suspend fun nonIdempotentOnce(executor: RequestExecutor, server: Loopback): String {
        val response = try {
            executor.execute(
                request(
                    server,
                    HttpMethod.Post,
                    "/unavailable",
                    Headers.build { append("Content-Type", "application/json") },
                    RequestBody.bytes("{}".encodeToByteArray(), "application/json"),
                ),
            )
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            null
        }
        val sent = server.count("/unavailable")
        expect(sent == 1) { "a non-idempotent POST answered 503 was sent $sent times" }
        // The server answered, so the executor returns the answer: a 503 is a
        // response, never a thrown failure (SPEC §13 outcomes).
        expect(response != null && response.status == 503) {
            if (response == null) "a POST answered 503 threw instead of returning the 503" else "expected the 503, got ${response.status}"
        }
        val (thrown, executes) = readThroughClient(executor, server, RequestOptions.Default.withHeader(ANSWER_HEADER, "503"))
        expect(executes == 1) { "a client on the executor executed an idempotent 503 read $executes times" }
        expect(thrown is FizzyException && thrown.code == FizzyException.CODE_API) {
            "a client on the executor mapped a 503 to ${describe(thrown)}"
        }
        return "sent once; a client on the executor executes once"
    }

    private suspend fun cacheMiss(executor: RequestExecutor, server: Loopback): String {
        val cachedBefore = server.arrivals()
        val outcome = try {
            val response = executor.execute(
                request(
                    server,
                    HttpMethod.Get,
                    "/cached",
                    Headers.build {
                        append("Accept", "application/json")
                        append("Cache-Control", "only-if-cached")
                    },
                ),
            )
            expect(response.status == 504) { "an only-if-cached miss returned ${response.status}, not 504" }
            "returned the 504"
        } catch (e: ExecutorException.CacheMiss) {
            "threw ExecutorException.CacheMiss"
        } catch (e: Failure) {
            throw e
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            throw Failure("an only-if-cached miss threw ${e::class.simpleName}, not ExecutorException.CacheMiss")
        }
        val sent = server.count("/cached")
        expect(sent <= 1) { "an only-if-cached miss was sent $sent times" }
        // Sending is allowed, sending it as a plain read is not: the origin
        // would serve the whole resource for the executor to throw away.
        expect(server.arrivalsSince(cachedBefore).filter { it.first == "/cached" }.all { it.second.cacheOnly() }) {
            "/cached reached the server without only-if-cached"
        }
        val readsBefore = server.countWhere(::isBoardsList)
        val arrivedBefore = server.arrivals()
        val (thrown, executes) = readThroughClient(
            executor,
            server,
            RequestOptions.Default.withHeader("Cache-Control", CACHE_ONLY),
        )
        expect(thrown is FizzyException && thrown.code == FizzyException.CODE_CACHE_MISS) {
            "a client on the executor surfaced a cache-only miss as ${describe(thrown)}, not cache_miss"
        }
        expect(executes == 1) { "a client on the executor executed a cache-only miss $executes times" }
        val reads = server.countWhere(::isBoardsList) - readsBefore
        expect(reads <= 1) { "a client on the executor's cache-only miss reached the server $reads times" }
        val plain = server.arrivalsSince(arrivedBefore).firstOrNull { isBoardsList(it.first) && !it.second.cacheOnly() }
        expect(plain == null) { "${plain?.first} reached the server without only-if-cached" }
        return "$outcome; a client on the executor surfaces cache_miss"
    }

    /**
     * A resource answered 200 with an ETag, and 304 to a GET carrying that
     * validator, read twice through a client on the executor: both reads
     * succeed with the body. An executor that sends validators resolves the
     * 304 from its own store; one that hands back the raw 304 fails, since the
     * client maps it to api_error.
     */
    private suspend fun revalidation(executor: RequestExecutor, server: Loopback): String {
        val client = clientOn(Counted(executor), server)
        try {
            for (read in 1..2) {
                val board = try {
                    client.forAccount("1").boards.get("7")
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    throw Failure("read $read failed: ${e::class.simpleName}: ${e.message}")
                }
                expect(board.name == "Revalidated") { "read $read: got ${board.name}" }
            }
        } finally {
            client.close()
        }
        val validated = server.lastWhere { REVALIDATED_PATH.matches(it) }?.header("If-None-Match") != null
        return "both reads returned the body" + if (validated) " (the executor revalidated)" else ""
    }

    /**
     * A resource answered 200 with an ETag and 304 to that validator, executed
     * twice directly (basecamp-sdk SPEC §13 "Revalidated responses"): a
     * response carrying [ExecutorResponse.notModified] must be the stored 200
     * the origin confirmed with a 304 during that very execute. The flag is
     * never required; set on a fresh or cache-only answer, it would hide a
     * change from [FizzyClient.observe].
     */
    private suspend fun notModified(executor: RequestExecutor, server: Loopback): String {
        var flagged = 0
        for (execute in 1..2) {
            val before = server.count(PROBED_PATH)
            val response = executor.execute(
                request(server, HttpMethod.Get, PROBED_PATH, Headers.build { append("Accept", "application/json") }),
            )
            if (!response.notModified) continue
            expectRevalidated("probe $execute", response, server, before, PROBED_PATH, PROBED_ETAG, PROBED_BOARD)
            flagged++
        }
        return if (flagged > 0) {
            "$flagged direct probe(s) flagged notModified, each a 304-confirmed 200"
        } else {
            "no response flagged notModified (the flag is never required)"
        }
    }

    /**
     * What a response carrying [ExecutorResponse.notModified] must be: the
     * stored 200, after a request to [path] during that execute whose last one
     * carried [etag] as If-None-Match and was answered 304 (the loopback
     * answers an `only-if-cached` one 504, whatever its validator).
     */
    private fun expectRevalidated(
        probe: String,
        response: ExecutorResponse,
        server: Loopback,
        before: Int,
        path: String,
        etag: String,
        body: String,
    ) {
        val sent = server.count(path) - before
        expect(sent >= 1) { "$probe: notModified was set, but the server saw no request during that execute" }
        val last = server.last(path)
        val validator = last?.header("If-None-Match")
        expect(validator != null && etag in validator) {
            "$probe: notModified was set, but the last request carried If-None-Match $validator, " +
                "not the resource's ETag $etag"
        }
        expect(last?.answered == 304) {
            "$probe: notModified was set, but the server answered the last request ${last?.answered}, not 304"
        }
        expect(response.status == 200 && response.body.decodeToString() == body) {
            "$probe: notModified was set on a ${response.status} that is not the stored 200 with its body"
        }
    }

    /**
     * A resource answered 200 with an ETag and 304 to that validator, read
     * once to warm any cache, then executed under each explicit policy as the
     * SDK sends it (basecamp-sdk SPEC §13 "Revalidated responses", "Cache
     * Policy"): a cache-only answer asked nothing of the origin, so it never
     * carries [ExecutorResponse.notModified], hit or miss; a network-only one
     * carries it only as [notModified] requires.
     */
    private suspend fun notModifiedUnderPolicies(executor: RequestExecutor, server: Loopback): String {
        fun probe(policy: CachePolicy, directive: String) = request(
            server, HttpMethod.Get, POLICY_PATH,
            Headers.build {
                append("Accept", "application/json")
                append("Cache-Control", directive)
            },
            options = RequestOptions.Default.with(CachePolicy.Key, policy),
        )
        executor.execute(request(server, HttpMethod.Get, POLICY_PATH, Headers.build { append("Accept", "application/json") }))

        val cacheOnly = try {
            val response = executor.execute(probe(CachePolicy.CacheOnly, CACHE_ONLY))
            expect(!response.notModified) {
                "a cache-only answer (${response.status}) carried notModified: it asked nothing of the origin"
            }
            "answered ${response.status}"
        } catch (e: ExecutorException.CacheMiss) {
            "missed"
        }

        val before = server.count(POLICY_PATH)
        val network = executor.execute(probe(CachePolicy.NetworkOnly, "no-cache"))
        if (network.notModified) {
            expectRevalidated("network-only", network, server, before, POLICY_PATH, POLICY_ETAG, POLICY_BOARD)
        }
        val changed = networkOnlyAfterAChange(executor, server)
        return "cache-only $cacheOnly, unflagged; network-only " +
            (if (network.notModified) "flagged, a 304-confirmed 200" else "unflagged") + "; $changed"
    }

    /**
     * A resource read once with ETag A, then changed by the server to a body
     * and ETag B, then executed under [CachePolicy.NetworkOnly]: the server
     * answers a request carrying A's ETag 200 B, so a flagged response is
     * judged as [notModified] judges one, against B: the last request during
     * that execute must have carried B's ETag and been answered 304, and the
     * response must be B's 200. Catches an executor that sends its stored
     * validator and flags every network-only success, which the unchanged
     * resource above answers with a real 304; an executor that fetches B and
     * then revalidates it within the same execute passes.
     */
    private suspend fun networkOnlyAfterAChange(executor: RequestExecutor, server: Loopback): String {
        executor.execute(request(server, HttpMethod.Get, CHANGED_PATH, Headers.build { append("Accept", "application/json") }))
        server.changed = true
        val before = server.count(CHANGED_PATH)
        val response = executor.execute(
            request(
                server, HttpMethod.Get, CHANGED_PATH,
                Headers.build {
                    append("Accept", "application/json")
                    append("Cache-Control", "no-cache")
                },
                options = RequestOptions.Default.with(CachePolicy.Key, CachePolicy.NetworkOnly),
            ),
        )
        if (response.notModified) {
            expectRevalidated(
                "a network-only read of a changed resource", response, server, before,
                CHANGED_PATH, CHANGED_ETAG_AFTER, CHANGED_BOARD_AFTER,
            )
        }
        return "a changed resource's network-only answer (${response.status}) " +
            if (response.notModified) "flagged, a 304-confirmed 200 of its new body" else "unflagged"
    }

    private suspend fun streamingBody(executor: RequestExecutor, server: Loopback): String {
        val bytes = ByteArray(STREAM_BYTES) { (it % 251).toByte() }
        val opens = AtomicInteger()
        val lastSent = AtomicLong(-1)
        val body = RequestBody.stream(
            "application/octet-stream",
            length = bytes.size.toLong(),
            onProgress = { sent, _ -> lastSent.set(sent) },
        ) {
            opens.incrementAndGet()
            ByteReadChannel(bytes)
        }
        val response = executor.execute(
            request(
                server,
                HttpMethod.Post,
                "/upload",
                Headers.build { append("Content-Type", "application/octet-stream") },
                body,
            ),
        )
        val seen = server.last("/upload") ?: throw Failure("the server saw no request")
        expect(response.status == 200) { "expected 200, got ${response.status}" }
        expect(opens.get() >= 1) { "the stream was never opened" }
        expect(seen.body.contentEquals(bytes)) { "expected ${bytes.size} bytes as streamed, got ${seen.body.size}" }
        val uploads = server.count("/upload")
        expect(uploads == 1) { "the upload reached the server $uploads times, not once" }
        if (executor.supportsUploadProgress) {
            expect(lastSent.get() == bytes.size.toLong()) { "the last progress report said ${lastSent.get()} bytes sent, not ${bytes.size}" }
            return "${bytes.size} bytes arrived whole, progress reported to the end"
        }
        return "${bytes.size} bytes arrived whole (progress not declared, not checked)"
    }

    private suspend fun cancellation(executor: RequestExecutor, server: Loopback): String = coroutineScope {
        // How execute itself ended: a Deferred cancelled before it started its
        // body reads as cancelled whatever the executor does, so the outcome
        // is recorded inside the call.
        val outcome = AtomicReference<String>("still running")
        val call = async {
            try {
                executor.execute(request(server, HttpMethod.Get, "/stall"))
                outcome.set("returned a response")
            } catch (e: CancellationException) {
                outcome.set("cancelled")
                throw e
            } catch (e: Throwable) {
                outcome.set("threw ${e::class.simpleName}")
            }
        }
        try {
            withTimeout(5_000) { server.stalls.first { it.arrived > 0 } }
        } catch (e: TimeoutCancellationException) {
            call.cancel()
            throw Failure("the stalled request never reached the server")
        }
        // The stall is released only after the verdict, pass or fail, so an
        // executor whose send outlives the caller can finish and nothing leaks.
        try {
            call.cancel()
            try {
                withTimeout(5_000) { call.join() }
            } catch (e: TimeoutCancellationException) {
                throw Failure("execute did not end within 5s of cancellation")
            }
            expect(outcome.get() == "cancelled") {
                "execute ${outcome.get()} instead of ending with the cancellation"
            }
            // Ending the caller is not enough: a send left running detached
            // still holds a connection and still reaches the app's handlers.
            // The stall server watches each held connection by reading it, and
            // has written nothing, so only the client can have closed it. Every
            // one that arrived must close: an executor that sent the request
            // twice and cancelled one send leaves the other running.
            val closed = withTimeoutOrNull(PROBE_MILLIS) { server.stalls.first { it.closed == it.arrived } } != null
            expect(closed) {
                val stalls = server.stalls.value
                "cancelling the call left the request open at the server (${stalls.closed} of ${stalls.arrived} held exchanges closed)"
            }
        } finally {
            server.releaseStall()
        }
        "ended with cancellation; the server saw the request closed"
    }

    /**
     * The suite's own failure type, which no SDK code knows. Copyable on
     * purpose (a message constructor), so coroutine stack-trace recovery could
     * copy it: a copy is not the instance, and fails the case.
     */
    private class SuiteExecutorError(message: String) : Exception(message)

    /**
     * A client on a suite-owned executor that throws a [SuiteExecutorError]
     * surfaces that same instance from a service call: not a network error
     * wrapping it, not a copy (SPEC §13). The app's executor is not called.
     */
    private suspend fun errorsPassThrough(server: Loopback): String {
        val thrown = SuiteExecutorError("the app's own failure")
        val client = clientOn(RequestExecutor { throw thrown }, server)
        val caught = try {
            client.forAccount("1").boards.list()
            null
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            e
        } finally {
            client.close()
        }
        expect(caught !== null) { "the call succeeded though the executor threw" }
        expect(caught === thrown) {
            when {
                caught is FizzyException && caught.cause === thrown ->
                    "the executor's error surfaced wrapped, as ${caught.code}, not as itself"
                caught is SuiteExecutorError ->
                    "the executor's error surfaced as a copy, not the instance it threw"
                else -> "the executor's error surfaced as ${describe(caught)}, not as itself"
            }
        }
        return "the executor's own error surfaced as the instance it threw"
    }

    /** What the server saw of one request. */
    private class Seen(
        val method: String,
        val query: String?,
        val headers: Map<String, List<String>>,
        val body: ByteArray,
    ) {
        /** The status the loopback answered this request with; 0 until it answers. */
        @Volatile var answered: Int = 0

        fun count(name: String): Int =
            headers.entries.filter { it.key.equals(name, ignoreCase = true) }.sumOf { it.value.size }

        fun header(name: String): String? =
            headers.entries.firstOrNull { it.key.equals(name, ignoreCase = true) }?.value?.firstOrNull()

        /** Whether any Cache-Control value carries the only-if-cached directive. */
        fun cacheOnly(): Boolean = headers.entries.filter { it.key.equals("Cache-Control", ignoreCase = true) }
            .flatMap { it.value }
            .flatMap { it.split(',') }
            .any { it.trim().equals(CACHE_ONLY, ignoreCase = true) }
    }

    private data class Stalls(val arrived: Int, val closed: Int)

    /** The loopback server: 127.0.0.1 on an ephemeral port. */
    private class Loopback {
        private val server: HttpServer = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        private val pool = Executors.newCachedThreadPool { r ->
            Thread(r, "executor-conformance").apply { isDaemon = true }
        }
        private val seen = ConcurrentHashMap<String, MutableList<Seen>>()
        // Every request in arrival order, for checks that span paths.
        private val arrived = Collections.synchronizedList(mutableListOf<Pair<String, Seen>>())
        private val release = CountDownLatch(1)

        /** Whether [CHANGED_PATH] now serves its second representation. */
        @Volatile var changed = false

        // The cancellation case's /stall is served over a raw socket of its
        // own: com.sun.net.httpserver gives no disconnect signal, and a
        // connection the server only reads (having written nothing) can be
        // closed by nobody but the client.
        private val stallListener = ServerSocket(0, 8, InetAddress.getByName("127.0.0.1"))
        // Held exchanges that arrived (a whole request head read) and, of
        // those, the ones the client closed.
        val stalls = MutableStateFlow(Stalls(0, 0))
        val baseUrl: String
        val stallUrl: String

        init {
            server.createContext("/") { exchange -> handle(exchange) }
            server.executor = pool
            server.start()
            baseUrl = "http://127.0.0.1:${server.address.port}"
            stallUrl = "http://127.0.0.1:${stallListener.localPort}"
            pool.execute { acceptStalls() }
        }

        fun last(path: String): Seen? = seen[path]?.lastOrNull()

        fun count(path: String): Int = seen[path]?.size ?: 0

        fun countWhere(path: (String) -> Boolean): Int = seen.entries.filter { path(it.key) }.sumOf { it.value.size }

        fun lastWhere(path: (String) -> Boolean): Seen? = seen.entries.firstOrNull { path(it.key) }?.value?.lastOrNull()

        /** A mark for [arrivalsSince]. */
        fun arrivals(): Int = arrived.size

        fun arrivalsSince(mark: Int): List<Pair<String, Seen>> = synchronized(arrived) { arrived.drop(mark) }

        fun releaseStall() = release.countDown()

        fun stop() {
            release.countDown()
            runCatching { stallListener.close() }
            server.stop(0)
            pool.shutdownNow()
        }

        private fun handle(exchange: HttpExchange) {
            exchange.use {
                val path = exchange.requestURI.path
                val body = exchange.requestBody.readBytes()
                val headers = exchange.requestHeaders.mapValues { it.value.toList() }
                val request = Seen(exchange.requestMethod, exchange.requestURI.rawQuery, headers, body)
                seen.computeIfAbsent(path) { Collections.synchronizedList(mutableListOf()) }.add(request)
                arrived.add(path to request)
                val onlyIfCached = request.cacheOnly()
                val answer = exchange.requestHeaders.getFirst(ANSWER_HEADER)?.toIntOrNull()
                when {
                    onlyIfCached -> reply(exchange, request, 504, "nothing cached")
                    answer != null -> {
                        if (answer == 429) exchange.responseHeaders.add("Retry-After", "1")
                        reply(exchange, request, answer, if (answer == 304) "" else """{"error":"status $answer"}""")
                    }
                    path.startsWith("/status/") -> {
                        val code = path.removePrefix("/status/").toInt()
                        exchange.responseHeaders.add("X-Conformance-Status", "$code")
                        if (code == 429) exchange.responseHeaders.add("Retry-After", "1")
                        reply(exchange, request, code, if (code == 304) "" else "status $code")
                    }
                    REVALIDATED_PATH.matches(path) -> revalidate(exchange, request, REVALIDATED_ETAG, REVALIDATED_BOARD)
                    path == PROBED_PATH -> revalidate(exchange, request, PROBED_ETAG, PROBED_BOARD)
                    path == POLICY_PATH -> revalidate(exchange, request, POLICY_ETAG, POLICY_BOARD)
                    path == CHANGED_PATH && changed -> revalidate(exchange, request, CHANGED_ETAG_AFTER, CHANGED_BOARD_AFTER)
                    path == CHANGED_PATH -> revalidate(exchange, request, CHANGED_ETAG_BEFORE, CHANGED_BOARD_BEFORE)
                    path == "/sends" -> {
                        exchange.responseHeaders.add("X-Conformance-Reply", "as-given")
                        reply(exchange, request, 200, SENDS_REPLY)
                    }
                    path == "/unavailable" -> reply(exchange, request, 503, "unavailable")
                    else -> reply(exchange, request, 200, "{}")
                }
            }
        }

        private fun acceptStalls() {
            while (!stallListener.isClosed) {
                val socket = try {
                    stallListener.accept()
                } catch (e: IOException) {
                    return
                }
                pool.execute { socket.use { stall(it) } }
            }
        }

        /**
         * Reads a request head, then holds the reply until released, reading
         * the connection meanwhile: end of stream or a reset is the client
         * closing it, counted in [stalls]. Released, it answers 200.
         */
        private fun stall(socket: Socket) {
            val input = socket.getInputStream()
            // Every read is bounded, the head's too, so an idle or half-sent
            // connection ends with the release (stop releases) or the deadline.
            socket.soTimeout = 50
            val deadline = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(CASE_TIMEOUT_MILLIS)
            var tail = 0
            while (tail != 0x0D0A0D0A) {
                if (System.nanoTime() >= deadline || release.count == 0L) return
                val byte = try {
                    input.read()
                } catch (e: SocketTimeoutException) {
                    continue
                }
                if (byte < 0) return
                tail = (tail shl 8) or byte
            }
            stalls.update { it.copy(arrived = it.arrived + 1) }
            while (System.nanoTime() < deadline && release.count > 0) {
                try {
                    // A GET carries no body, so nothing more is due: end of
                    // stream is the close, and stray bytes are only skipped.
                    if (input.read() < 0) {
                        stalls.update { it.copy(closed = it.closed + 1) }
                        return
                    }
                } catch (e: SocketTimeoutException) {
                    continue
                } catch (e: IOException) {
                    stalls.update { it.copy(closed = it.closed + 1) }
                    return
                }
            }
            runCatching {
                socket.getOutputStream().apply {
                    write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 4\r\nConnection: close\r\n\r\nlate".encodeToByteArray())
                    flush()
                }
            }
        }

        /** 200 with [etag] and [body], or 304 to a GET carrying [etag] as If-None-Match. */
        private fun revalidate(exchange: HttpExchange, request: Seen, etag: String, body: String) {
            exchange.responseHeaders.add("ETag", etag)
            if (exchange.requestHeaders["If-None-Match"].orEmpty().any { etag in it }) {
                reply(exchange, request, 304, "")
            } else {
                reply(exchange, request, 200, body)
            }
        }

        /**
         * Answers [exchange] and records the status on [request], its own
         * record: an exchange's attributes belong to its server context, which
         * every request shares, so they cannot carry it.
         */
        private fun reply(exchange: HttpExchange, request: Seen, status: Int, body: String) {
            val bytes = body.encodeToByteArray()
            // Before the reply leaves: the executor may read it back as soon as it arrives.
            request.answered = status
            exchange.responseHeaders.add("Content-Type", "application/json")
            // -1: no body, as a 304 must have.
            exchange.sendResponseHeaders(status, if (bytes.isEmpty()) -1 else bytes.size.toLong())
            if (bytes.isNotEmpty()) exchange.responseBody.write(bytes)
        }
    }
}
