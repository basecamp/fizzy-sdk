package com.basecamp.fizzy

import com.basecamp.fizzy.auth.CookieAuth
import com.basecamp.fizzy.generated.uploads
import io.ktor.client.HttpClient
import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.MockRequestHandleScope
import io.ktor.client.engine.mock.respond
import io.ktor.client.request.HttpRequestData
import io.ktor.client.request.HttpResponseData
import io.ktor.client.plugins.api.Send
import io.ktor.client.plugins.api.createClientPlugin
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.http.headersOf
import io.ktor.utils.io.ByteChannel
import io.ktor.utils.io.ByteReadChannel
import io.ktor.utils.io.writeFully
import io.ktor.utils.io.writer
import kotlinx.coroutines.DelicateCoroutinesApi
import kotlinx.coroutines.GlobalScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.withTimeout
import java.io.IOException
import java.util.Collections
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlin.time.Duration
import kotlin.time.Duration.Companion.milliseconds
import kotlin.time.Duration.Companion.seconds

/**
 * The download (README "Downloads"), mirroring go/pkg/fizzy/download_test.go:
 * hop 1 with the client's credential and nothing else, hop 2 over the storage
 * transport with nothing of the client's, and neither URL rendered past its
 * origin anywhere.
 */
class DownloadsTest {

    private val base = "https://fizzy.do"
    private val secret = "SECRETSIG"
    private val storage = "https://storage.example/blobs/key?X-Amz-Signature=$secret"
    private val path = "/999/rails/active_storage/blobs/redirect/abc/q3%20report.pdf"

    private class Spy : FizzyHooks {
        val seen: MutableList<String> = Collections.synchronizedList(mutableListOf())
        val retries: MutableList<Int> = Collections.synchronizedList(mutableListOf())
        override fun onOperationStart(info: OperationInfo) { seen += "op $info" }
        override fun onRequestStart(info: RequestInfo) { seen += "start ${info.method} ${info.url}" }
        override fun onRequestEnd(info: RequestInfo, result: RequestResult) { seen += "end ${info.method} ${info.url} ${result.statusCode} ${result.error}" }
        override fun onRetry(info: RequestInfo, attempt: Int, error: Throwable, delayMs: Long) {
            seen += "retry ${info.url} $error"
            retries += attempt
        }
    }

    /** Every request either engine got, in order. */
    private class Wire(val handler: suspend MockRequestHandleScope.(Int, HttpRequestData) -> HttpResponseData) {
        val requests: MutableList<HttpRequestData> = Collections.synchronizedList(mutableListOf())
        val engine = MockEngine { request ->
            val i = synchronized(requests) { requests += request; requests.size - 1 }
            handler(i, request)
        }
    }

    private fun MockRequestHandleScope.redirect(location: String?, status: HttpStatusCode = HttpStatusCode.Found) =
        respond("", status, if (location == null) headersOf() else headersOf(HttpHeaders.Location, location))

    private fun MockRequestHandleScope.file(body: String = "file data", type: String = "application/pdf") =
        respond(body, HttpStatusCode.OK, headersOf(HttpHeaders.ContentType to listOf(type), HttpHeaders.ContentLength to listOf(body.length.toString())))

    private fun client(
        wire: Wire,
        hooks: FizzyHooks = NoopHooks,
        auth: AuthStrategy = BearerAuth(StaticTokenProvider("t")),
        enableRetry: Boolean = true,
        maxRetries: Int = 3,
        timeout: Duration = 30.seconds,
    ) = FizzyClient(
        authStrategy = auth,
        config = FizzyConfig(
            baseUrl = base, userAgent = "test/1.0", enableRetry = enableRetry, maxRetries = maxRetries,
            timeout = timeout, baseRetryDelay = 10.milliseconds,
        ),
        hooks = hooks,
        engine = wire.engine,
        externalHttpClient = null,
        storageEngine = wire.engine,
    )

    /** Every rendering a caller could see of an error. */
    private fun Throwable.rendered(): String = listOf(message, (this as? FizzyException)?.hint, toString(), cause?.toString()).joinToString(" | ")

    private fun assertRendersNoTarget(e: Throwable, vararg secrets: String) {
        val text = e.rendered()
        for (s in listOf(secret, "q3", "active_storage", "blobs/key") + secrets) {
            assertFalse(s in text, "the error renders \"$s\": $text")
        }
    }

    @Test
    fun followsTheRedirectWithoutCredentials() = runTest {
        val spy = Spy()
        val wire = Wire { i, _ -> if (i == 0) redirect(storage) else file() }
        val result = client(wire, spy).forAccount("999").uploads.download(path)
        val body = result.body.readBytes().decodeToString()

        assertEquals("file data", body)
        assertEquals("application/pdf", result.contentType)
        assertEquals(9L, result.contentLength)
        assertEquals("q3 report.pdf", result.filename)

        assertEquals(2, wire.requests.size)
        val (hop1, hop2) = wire.requests
        assertEquals(base + path, hop1.url.toString())
        assertEquals("Bearer t", hop1.headers[HttpHeaders.Authorization])
        assertEquals("test/1.0", hop1.headers[HttpHeaders.UserAgent])
        assertNull(hop1.headers[HttpHeaders.Accept], "hop 1 carries no Accept")
        assertNull(hop1.headers[HttpHeaders.AcceptCharset], "hop 1 carries no Accept-Charset")
        assertNull(hop1.headers[HttpHeaders.ContentType])

        assertEquals(storage, hop2.url.toString())
        assertNull(hop2.headers[HttpHeaders.Authorization], "hop 2 carries no credential")
        assertNull(hop2.headers[HttpHeaders.Cookie], "hop 2 carries no cookie")
        assertNull(hop2.headers[HttpHeaders.Accept])
        assertEquals("test/1.0", hop2.headers[HttpHeaders.UserAgent])

        // The hooks see hop 1 alone, as its origin; nothing of hop 2.
        assertEquals(listOf("start GET $base", "end GET $base 302 null"), spy.seen)
    }

    @Test
    fun rewritesAnAbsoluteUrlOntoTheApiOrigin() = runTest {
        val wire = Wire { _, _ -> file("x") }
        val account = client(wire).forAccount("999")
        account.uploads.download("http://other.example:8443/999/files/a.txt?x=1&y=2#frag").close()
        account.uploads.download("https://fizzy.do/999/files/b.txt").close()
        assertEquals(listOf("$base/999/files/a.txt?x=1&y=2", "$base/999/files/b.txt"), wire.requests.map { it.url.toString() })
    }

    @Test
    fun refusesABadUrlBeforeAnyRequest() = runTest {
        val wire = Wire { _, _ -> file() }
        val account = client(wire).forAccount("999")
        for (bad in listOf("", "//evil.example/x", "relative/path", "ftp://host/x", "mailto:a@b", "https:///nohost", "javascript:alert(1)")) {
            assertFailsWith<FizzyException.Usage>("'$bad'") { account.uploads.download(bad) }
        }
        assertEquals(0, wire.requests.size)
    }

    @Test
    fun returnsADirectAnswerAsTheFile() = runTest {
        val wire = Wire { _, _ -> respond("plain notes", HttpStatusCode.OK, headersOf()) }
        val result = client(wire).forAccount("999").uploads.download("/999/files/notes")
        assertEquals("plain notes", result.body.readBytes().decodeToString())
        assertEquals("", result.contentType)
        assertEquals("notes", result.filename)
        assertEquals(1, wire.requests.size)
    }

    @Test
    fun aRedirectToSignInIsAnAuthError() = runTest {
        for (location in listOf("$base/session/new", "/session/menu", "/session")) {
            val wire = Wire { _, _ -> redirect(location) }
            val e = assertFailsWith<FizzyException.Auth> { client(wire).forAccount("999").uploads.download(path) }
            assertEquals(FizzyException.CODE_AUTH, e.code)
            assertTrue("sign in" in (e.hint ?: ""))
            assertEquals(1, wire.requests.size, location)
        }
    }

    @Test
    fun followsASameOriginDiskRedirectWithoutCredentials() = runTest {
        val disk = "/rails/active_storage/disk/TOKEN/report.pdf"
        val wire = Wire { i, _ -> if (i == 0) redirect(disk) else file("disk") }
        val result = client(wire, auth = CookieAuth("sess")).forAccount("999").uploads.download(path)
        assertEquals("disk", result.body.readBytes().decodeToString())
        val (hop1, hop2) = wire.requests
        assertTrue("session_token=sess" in (hop1.headers[HttpHeaders.Cookie] ?: ""), "hop 1 carries the session")
        assertEquals(base + disk, hop2.url.toString())
        assertNull(hop2.headers[HttpHeaders.Cookie], "the Disk hop carries no cookie, on the API's own origin")
        assertNull(hop2.headers[HttpHeaders.Authorization])
    }

    @Test
    fun refusesAnUnsafeLocation() = runTest {
        val unsafe = listOf(
            null, "", "http://storage.example/k?sig=$secret", "https://user:pw@storage.example/k",
            "ftp://storage.example/k", "https://%zz", "https://stor age.example/k",
        )
        for (location in unsafe) {
            val wire = Wire { _, _ -> redirect(location, HttpStatusCode.TemporaryRedirect) }
            val e = assertFailsWith<FizzyException.Api>("$location") { client(wire).forAccount("999").uploads.download(path) }
            assertEquals(307, e.httpStatus)
            assertFalse(e.retryable)
            assertRendersNoTarget(e, "storage.example", "pw", "%zz")
            assertEquals(1, wire.requests.size)
        }
        // An @ past the authority is not userinfo: the query holds it.
        val wire = Wire { i, _ -> if (i == 0) redirect("https://storage.example?key=report@2026") else file() }
        assertEquals("file data", client(wire).forAccount("999").uploads.download(path).body.readBytes().decodeToString())
        assertEquals(2, wire.requests.size)
    }

    @Test
    fun hop1ResendsOn503And429ButNeverOn500() = runTest {
        val spy = Spy()
        val wire = Wire { i, _ ->
            when (i) {
                0 -> respond("", HttpStatusCode.ServiceUnavailable, headersOf(HttpHeaders.RetryAfter, "0"))
                1 -> respond("", HttpStatusCode.TooManyRequests, headersOf(HttpHeaders.RetryAfter, "0"))
                2 -> redirect(storage)
                else -> file()
            }
        }
        client(wire, spy).forAccount("999").uploads.download(path).use { assertEquals("file data", it.body.readBytes().decodeToString()) }
        assertEquals(4, wire.requests.size, "three hop-1 attempts, then hop 2")
        assertEquals(listOf(2, 3), spy.retries)
        assertTrue(spy.seen.none { secret in it || "q3" in it }, spy.seen.toString())

        val five = Wire { _, _ -> respond("""{"error":"boom"}""", HttpStatusCode.InternalServerError, headersOf(HttpHeaders.ContentType, "application/json")) }
        val e500 = assertFailsWith<FizzyException.Api> { client(five).forAccount("999").uploads.download(path) }
        assertEquals(500, e500.httpStatus)
        assertFalse(e500.retryable, "a 500 is never offered as retryable")
        assertEquals(1, five.requests.size)

        val off = Wire { _, _ -> respond("", HttpStatusCode.ServiceUnavailable) }
        val e503 = assertFailsWith<FizzyException> { client(off, enableRetry = false).forAccount("999").uploads.download(path) }
        assertEquals(503, e503.httpStatus)
        assertEquals(1, off.requests.size, "no retry sends once")

        val gone = Wire { _, _ -> respond("", HttpStatusCode.NotFound) }
        val e404 = assertFailsWith<FizzyException> { client(gone).forAccount("999").uploads.download(path) }
        assertEquals(404, e404.httpStatus)
        assertRendersNoTarget(e404)
        assertEquals(1, gone.requests.size)
    }

    @Test
    fun hop1ResendsANetworkErrorAndRendersNoPath() = runTest {
        val flaky = Wire { i, _ -> if (i == 0) throw IOException("reset reading $base$path") else file() }
        client(flaky).forAccount("999").uploads.download("/999/files/x.pdf").close()
        assertEquals(2, flaky.requests.size)

        val dead = Wire { _, _ -> throw IOException("unreachable $base$path") }
        val e = assertFailsWith<FizzyException.Network> { client(dead, maxRetries = 2).forAccount("999").uploads.download(path) }
        assertTrue(e.retryable)
        assertTrue(base in (e.hint ?: ""), e.rendered())
        assertRendersNoTarget(e, "unreachable")
        assertEquals(2, dead.requests.size)
    }

    @Test
    fun hop1TimesOutBeforeItsHeadersAndRendersNoPath() = runBlocking {
        val wire = Wire { _, _ -> delay(10_000); file() }
        val e = assertFailsWith<FizzyException.Network> {
            client(wire, enableRetry = false, timeout = 300.milliseconds).forAccount("999").uploads.download(path)
        }
        assertTrue("timed out" in (e.hint ?: ""), e.rendered())
        assertTrue(base in (e.hint ?: ""))
        assertRendersNoTarget(e)
    }

    @OptIn(DelicateCoroutinesApi::class)
    @Test
    fun aDirectAnswersBodyIsNotBoundedByTheTimeout() = runBlocking {
        val wire = Wire { _, _ ->
            val slow = GlobalScope.writer {
                channel.writeFully("first ".encodeToByteArray())
                channel.flush()
                delay(900)
                channel.writeFully("second".encodeToByteArray())
            }.channel
            respond(slow, HttpStatusCode.OK, headersOf())
        }
        val result = client(wire, enableRetry = false, timeout = 300.milliseconds).forAccount("999").uploads.download(path)
        assertEquals("first second", result.body.readBytes().decodeToString())
    }

    @OptIn(DelicateCoroutinesApi::class)
    @Test
    fun aSecondReadWhileOneWaitsIsRefusedAndTheFirstKeepsItsPlace() = runBlocking {
        val gate = kotlinx.coroutines.CompletableDeferred<Unit>()
        val wire = Wire { _, _ ->
            val slow = GlobalScope.writer {
                gate.await()
                channel.writeFully("late".encodeToByteArray())
            }.channel
            respond(slow, HttpStatusCode.OK, headersOf())
        }
        val result = client(wire, enableRetry = false).forAccount("999").uploads.download(path)
        val first = async { ByteArray(8).let { it.decodeToString(0, result.body.read(it)) } }
        delay(100)
        val e = assertFailsWith<FizzyException.Usage> { result.body.read(ByteArray(8)) }
        assertTrue("one read at a time" in e.message!!, e.message)
        gate.complete(Unit)
        assertEquals("late", first.await())
        result.close()
    }

    @Test
    fun hop2IsNeverResentAndNeverFollowsARedirect() = runTest {
        for ((status, message) in listOf(503 to "download failed with status 503", 403 to "download failed with status 403")) {
            val wire = Wire { i, _ -> if (i == 0) redirect(storage) else respond("<Error>$secret</Error>", HttpStatusCode.fromValue(status)) }
            val e = assertFailsWith<FizzyException.Api> { client(wire).forAccount("999").uploads.download(path) }
            assertEquals(message, e.message)
            assertEquals(status, e.httpStatus)
            assertFalse(e.retryable, "hop 2's HTTP failure is final")
            assertEquals(2, wire.requests.size, "hop 2 is sent once")
            assertRendersNoTarget(e, "storage.example")
        }
        val wire = Wire { i, _ -> if (i == 0) redirect(storage) else redirect("https://foreign.example/x?sig=$secret") }
        val e = assertFailsWith<FizzyException.Api> { client(wire).forAccount("999").uploads.download(path) }
        assertEquals("redirect 302 on the signed download hop is not followed", e.message)
        assertEquals(302, e.httpStatus)
        assertEquals(2, wire.requests.size)
        assertTrue(wire.requests.none { it.url.host == "foreign.example" })
        assertRendersNoTarget(e, "foreign.example")
    }

    @Test
    fun underAnAppExecutor() = runTest {
        val handed = mutableListOf<ExecutorRequest>()
        val storageWire = Wire { _, _ -> file("stored") }
        val spy = Spy()
        val executor = RequestExecutor { request ->
            handed += request
            ExecutorResponse(302, headersOf(HttpHeaders.Location, storage))
        }
        val client = FizzyClient {
            baseUrl = base
            this.executor = executor
            storageEngine = storageWire.engine
            hooks = spy
        }
        val result = client.forAccount("999").uploads.download(path)
        assertEquals("stored", result.body.readBytes().decodeToString())
        assertEquals(1, handed.size, "one execute")
        val request = handed.single()
        assertEquals(base + path, request.url)
        assertEquals("GET", request.method.value)
        assertNull(request.headers[HttpHeaders.Accept], "no Accept for the executor either")
        assertTrue(request.headers[HttpHeaders.UserAgent] != null)
        assertEquals(setOf(429, 502, 503, 504), request.retryPolicy.retryOn)
        assertFalse(500 in request.retryPolicy.retryOn)
        assertNull(storageWire.requests.single().headers[HttpHeaders.Authorization])
        assertEquals(listOf("start GET $base", "end GET $base 302 null"), spy.seen)

        // An executor that followed the redirect itself: its 2xx is the file, and hop 2 is not sent.
        val following = Wire { _, _ -> file() }
        val followed = FizzyClient {
            baseUrl = base
            this.executor = RequestExecutor { ExecutorResponse(200, headersOf(HttpHeaders.ContentType, "text/plain"), "followed".encodeToByteArray(), url = storage) }
            storageEngine = following.engine
        }.forAccount("999").uploads.download(path)
        assertEquals("followed", followed.body.readBytes().decodeToString())
        assertEquals("q3 report.pdf", followed.filename)
        assertEquals(0, following.requests.size)
    }

    /**
     * The default executor sends no downloads: a usage error before any
     * request, from it and through a wrapper that rebuilds the request. A call
     * the wrapper makes of its own while the download is under way still runs.
     */
    @Test
    fun theDefaultExecutorRefuses() = runTest {
        val api = Wire { _, _ -> respond("[]", headers = headersOf(HttpHeaders.ContentType, "application/json")) }
        val inner = DefaultExecutor { accessToken("t"); baseUrl = base; engine = api.engine }
        val nested = mutableListOf<Int>()
        val wrapper = RequestExecutor { r ->
            nested += inner.execute(ExecutorRequest(
                operation = OperationInfo("Boards", "ListBoards", "board", false), method = r.method,
                url = "$base/999/boards", headers = headersOf(HttpHeaders.Accept, "application/json"), body = null,
                idempotent = true, requestOptions = RequestOptions.Default,
            )).status
            inner.execute(ExecutorRequest(
                operation = r.operation, method = r.method, url = r.url, headers = r.headers, body = r.body,
                idempotent = r.idempotent, requestOptions = r.requestOptions,
            ))
        }
        for (executor in listOf(inner, wrapper)) {
            val client = FizzyClient { baseUrl = base; this.executor = executor; storageEngine = api.engine }
            val e = assertFailsWith<FizzyException.Usage> { client.forAccount("999").uploads.download(path) }
            assertEquals("The default executor sends no downloads", e.message)
            assertFalse(e.retryable)
        }
        assertEquals(listOf(200), nested)
        assertEquals(listOf("$base/999/boards"), api.requests.map { it.url.toString() }, "the nested read alone was sent")
    }

    @Test
    fun anUnparsableLocationIsFinal() = runTest {
        val wire = Wire { _, _ -> redirect("https://%zz") }
        val e = assertFailsWith<FizzyException.Api> { client(wire).forAccount("999").uploads.download(path) }
        assertEquals(302, e.httpStatus)
        assertEquals(1, wire.requests.size)
    }

    /**
     * An engine or a plugin that throws the SDK's own errors is believed: the
     * kind survives, and hop 1 is resent only for one a resend can help.
     */
    @Test
    fun aTypedErrorFromTheEngineKeepsItsKind() = runTest {
        for (thrown in listOf(
            FizzyException.Usage("not here"), FizzyException.Auth("no token"),
            FizzyException.Api("boom", 500), FizzyException.CacheMiss(),
        )) {
            val wire = Wire { _, _ -> throw thrown }
            val e = assertFailsWith<FizzyException> { client(wire).forAccount("999").uploads.download(path) }
            assertEquals(thrown::class, e::class)
            assertEquals(thrown.message, e.message)
            assertEquals(1, wire.requests.size, "${thrown::class.simpleName} is not resent")
        }

        for (thrown in listOf(
            FizzyException.Network("offline", hint = "turn it on", cause = IOException("GET $base$path?sig=$secret")),
            FizzyException.RateLimit(0), FizzyException.Api("busy", 503),
        )) {
            val wire = Wire { i, _ -> if (i == 0) throw thrown else file() }
            val spy = Spy()
            assertEquals("file data", client(wire, spy).forAccount("999").uploads.download(path).body.readBytes().decodeToString())
            assertEquals(2, wire.requests.size, "${thrown::class.simpleName} is resent")
            assertFalse(spy.seen.any { secret in it }, "${spy.seen}")

            val always = Wire { _, _ -> throw thrown }
            val e = assertFailsWith<FizzyException> { client(always, enableRetry = false).forAccount("999").uploads.download(path) }
            assertEquals(thrown::class, e::class)
            assertEquals(thrown.message, e.message)
            assertEquals(thrown.hint, e.hint)
            assertRendersNoTarget(e)
        }
    }

    /**
     * A typed error the engine or a plugin throws on hop 1 follows the status
     * rule a returned answer does: resent only at a status the policy names,
     * and a 500 neither resent nor offered as retryable.
     */
    @Test
    fun aTypedStatusErrorFollowsHop1sStatusRule() = runTest {
        for ((status, calls, retryable) in listOf(Triple(500, 1, false), Triple(501, 1, true), Triple(503, 3, true))) {
            val wire = Wire { _, _ -> throw FizzyException.Api("boom", status, retryable = true) }
            val e = assertFailsWith<FizzyException> { client(wire, maxRetries = 3).forAccount("999").uploads.download(path) }
            assertEquals(status, e.httpStatus)
            assertEquals(retryable, e.retryable, "$status")
            assertEquals(calls, wire.requests.size, "$status")
        }
    }

    /**
     * A body that cannot be set up is never the caller's to close: the download
     * lets the response go, ending the coroutine that holds it open. Ktor
     * cancels the failed body itself, so the holder is what shows it.
     */
    @Test
    fun aBodyThatCannotBeSetUpReleasesTheResponse() = runBlocking {
        val stream = ByteChannel()
        stream.writeFully("file data".encodeToByteArray())
        stream.flush()
        var holder: Job? = null
        val failing = createClientPlugin("Failing") {
            // The send runs on the coroutine that holds the response open.
            on(Send) { request -> holder = currentCoroutineContext()[Job]; proceed(request) }
            transformResponseBody { _, _, _ -> throw IllegalStateException("the plugin's own") }
        }
        val http = HttpClient(MockEngine { _ -> respond(stream, HttpStatusCode.OK, headersOf(HttpHeaders.ContentType, "application/pdf")) }) { install(failing) }
        val client = FizzyClient {
            baseUrl = base
            accessToken("t")
            httpClient = http
        }
        val e = assertFailsWith<IllegalStateException> { client.forAccount("999").uploads.download(path) }
        assertEquals("the plugin's own", e.message)
        withTimeout(5.seconds) { holder!!.join() }
    }

    /** A download's path is a signed blob id and a file name: its request renders the origin alone. */
    @Test
    fun theExecutorRequestRendersNoPath() = runTest {
        var rendered = ""
        val executor = RequestExecutor { r -> rendered = r.toString(); ExecutorResponse(404, headersOf(), ByteArray(0)) }
        val client = FizzyClient { baseUrl = base; this.executor = executor }
        assertFailsWith<FizzyException.NotFound> { client.forAccount("999").uploads.download(path) }
        assertEquals("ExecutorRequest(UploadsDownload, GET $base)", rendered)
    }

    /** Hop 1 asks for the URL it was handed, its repeated and empty parameters where they were. */
    @Test
    fun hop1AsksForTheUrlAsWritten() = runTest {
        val wire = Wire { _, _ -> file() }
        val client = FizzyClient { accessToken("t"); baseUrl = base; engine = wire.engine }
        val url = "$path?x=1&y=2&x=3&&z"
        val result = client.forAccount("999").uploads.download(url)
        assertEquals("file data", result.body.readBytes().decodeToString())
        assertEquals("$base$url", wire.requests.single().url.toString())
    }

    /**
     * Hop 2's URL is signed as it was written: Ktor would group a repeated
     * key's values and drop what it reads as empty. On a real engine, as the
     * server reads the request line.
     */
    @Test
    fun theSignedUrlGoesOutAsWritten() = runBlocking<Unit> {
        val lines = Collections.synchronizedList(mutableListOf<String>())
        val server = com.sun.net.httpserver.HttpServer.create(java.net.InetSocketAddress("127.0.0.1", 0), 0)
        server.createContext("/") { exchange ->
            lines += exchange.requestURI.toString()
            exchange.sendResponseHeaders(200, 2)
            exchange.responseBody.use { it.write("ok".toByteArray()) }
        }
        server.start()
        try {
            val targets = listOf("/k/q3%20r%2Bx.pdf?x=1&y=%2b&x=2&&z&w=&a+b=c%20d~*", "/?x=1&y=2&x=3", "/plain")
            for (target in targets) {
                val wire = Wire { _, _ -> redirect("http://127.0.0.1:${server.address.port}$target") }
                val client = FizzyClient { accessToken("t"); baseUrl = base; engine = wire.engine }
                assertEquals("ok", client.forAccount("999").uploads.download(path).body.readBytes().decodeToString())
            }
            assertEquals(targets, lines.toList())
        } finally {
            server.stop(0)
        }
    }

    @Test
    fun filename() {
        assertEquals("q3 report.pdf", filenameOf("https://fizzy.do/a/q3%20report.pdf?x=1"))
        assertEquals("y", filenameOf("https://x/y/"))
        assertEquals("download", filenameOf("https://x/"))
        assertEquals("download", filenameOf("https://x"))
        assertEquals("b.pdf", filenameOf("https://x/a/b.pdf#frag"))
        // Never a name that walks out of a directory: decoded once, then refused.
        assertEquals("download", filenameOf("https://x/files/%2e%2e%2fetc%2fpasswd"))
        assertEquals("a b.png", filenameOf("https://x/files/a%20b.png"))
        assertEquals("download", filenameOf("https://x/files/.."))
        assertEquals("download", filenameOf("https://x/files/a%5Cb"))
        assertEquals("%2541", filenameOf("https://x/files/%252541"), "decoded exactly once")
    }
}
