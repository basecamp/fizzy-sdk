package com.basecamp.fizzy

import com.basecamp.fizzy.auth.CookieAuth
import com.basecamp.fizzy.generated.uploads
import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.MockRequestHandleScope
import io.ktor.client.engine.mock.respond
import io.ktor.client.engine.mock.toByteArray
import io.ktor.client.request.HttpRequestData
import io.ktor.client.request.HttpResponseData
import io.ktor.http.Headers
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.http.headersOf
import io.ktor.utils.io.ByteReadChannel
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.io.File
import java.io.IOException
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNull
import kotlin.test.assertTrue

/**
 * The one-call upload (README "Uploads"): hash, CreateDirectUpload, then the
 * storage PUT to direct_upload.url, which carries no client credential,
 * follows no redirect, fires no hooks, and never renders its URL past the origin.
 */
class UploadsUploadTest {

    private val base = "https://fizzy.do"
    private val data = "hello upload".encodeToByteArray()
    private val md5 = "u5DT3gEmPtJ7lZyy7/An+Q=="

    /** The signed query and the Disk-style path token: neither may render anywhere. */
    private val secret = "SECRETSIG"
    private val token = "TOKENPATH"
    private val storageUrl = "https://bucket.s3.example.com/$token/key?X-Amz-Signature=$secret"

    private fun created(
        url: String = storageUrl,
        headers: String = """{"Content-Type":"text/plain","Content-MD5":"$md5"}""",
        signedId: String = "signed-1",
        sgid: String = "sgid-1",
        byteSize: Int = 12,
    ) = """{"id":"b1","key":"k1","filename":"hello.txt","content_type":"text/plain","byte_size":$byteSize,""" +
        """"checksum":"$md5","direct_upload":{"url":"$url","headers":$headers},""" +
        """"signed_id":"$signedId","attachable_sgid":"$sgid"}"""

    private class Sent(val request: HttpRequestData, val body: ByteArray) {
        val method get() = request.method.value
        val url get() = request.url.toString()
        val headers: Headers get() = request.headers
        val contentLength get() = request.body.contentLength
        val contentType get() = request.body.contentType?.toString()
    }

    private class Spy : FizzyHooks {
        val seen = mutableListOf<String>()
        val errors = mutableListOf<Throwable>()
        override fun onOperationStart(info: OperationInfo) { seen += info.toString() }
        override fun onOperationEnd(info: OperationInfo, result: OperationResult) {
            seen += "$info $result"
            result.error?.let { errors += it }
        }
        override fun onRequestStart(info: RequestInfo) { seen += "start $info" }
        override fun onRequestEnd(info: RequestInfo, result: RequestResult) { seen += "end $info $result" }
        override fun onRetry(info: RequestInfo, attempt: Int, error: Throwable, delayMs: Long) {
            seen += "retry $info $error"
            errors += error
        }
    }

    /** A client whose engine answers the create with [create], then each later request from [storage] in turn. */
    private fun scripted(
        create: String = created(),
        storage: List<suspend MockRequestHandleScope.(HttpRequestData) -> HttpResponseData> = listOf({ respond("", HttpStatusCode.NoContent) }),
        hooks: FizzyHooks = NoopHooks,
        block: FizzyClientBuilder.() -> Unit = { accessToken("api-token") },
    ): Pair<FizzyClient, MutableList<Sent>> {
        val sent = mutableListOf<Sent>()
        var n = 0
        val mock = MockEngine { request ->
                sent += Sent(request, request.body.toByteArray())
                val i = n++
                if (i == 0) {
                    respond(create, HttpStatusCode.OK, headersOf(HttpHeaders.ContentType, "application/json"))
                } else {
                    val answer = storage.getOrNull(i - 1) ?: { respond("", HttpStatusCode.InternalServerError) }
                    answer(request)
                }
            }
        val client = FizzyClient {
            baseUrl = base
            this.hooks = hooks
            engine = mock
            // The PUT runs on the SDK's own client unless an engine is opted in.
            storageEngine = mock
            block()
        }
        return client to sent
    }

    private fun renderings(e: Throwable): String = generateSequence(e) { it.cause }.joinToString("\n") {
        "${it.message}\n$it\n${(it as? FizzyException)?.hint}\n${it.stackTraceToString()}"
    }

    private fun assertNoSecret(text: String) {
        assertFalse(secret in text, "the signed query rendered: $text")
        assertFalse(token in text, "the URL's path rendered: $text")
    }

    private fun tempFile(bytes: ByteArray, name: String = "hello.txt"): File =
        File.createTempFile("fizzy-upload", "-$name").apply { writeBytes(bytes); deleteOnExit() }

    @Test
    fun uploadHashesCreatesThenPutsExactlyTheGivenHeaders() = runTest {
        val (client, sent) = scripted()
        val file = client.forAccount("9").uploads.upload(data, "hello.txt")

        assertEquals(UploadedFile("signed-1", "sgid-1", "hello.txt", "text/plain", 12), file)
        assertEquals(2, sent.size)
        val create = sent[0]
        assertEquals("POST", create.method)
        assertEquals("/9/rails/active_storage/direct_uploads", io.ktor.http.Url(create.url).encodedPath)
        val blob = Json.parseToJsonElement(create.body.decodeToString()).jsonObject["blob"]!!.jsonObject
        assertEquals("hello.txt", blob["filename"]!!.jsonPrimitive.content)
        assertEquals("text/plain", blob["content_type"]!!.jsonPrimitive.content)
        assertEquals("12", blob["byte_size"]!!.jsonPrimitive.content)
        assertEquals(md5, blob["checksum"]!!.jsonPrimitive.content)

        val put = sent[1]
        assertEquals("PUT", put.method)
        assertEquals(storageUrl, put.url)
        assertContentEquals(data, put.body)
        assertEquals(12L, put.contentLength)
        assertEquals(md5, put.headers["Content-MD5"])
        assertEquals("text/plain", put.headers[HttpHeaders.ContentType] ?: put.contentType)
        assertEquals(FizzyConfig.DEFAULT_USER_AGENT, put.headers[HttpHeaders.UserAgent])
        assertEquals(
            setOf("content-md5", "content-type", "user-agent"),
            put.headers.names().map { it.lowercase() }.toSet() - "accept-charset",
        )
        assertNull(put.headers[HttpHeaders.AcceptCharset])
        assertNull(put.headers[HttpHeaders.Authorization])
        assertNull(put.headers[HttpHeaders.Cookie])
    }

    @Test
    fun noCredentialOnASameOriginUrlUnderBearer() = runTest {
        val (client, sent) = scripted(create = created(url = "$base/rails/active_storage/disk/$token/hello.txt"))
        client.forAccount("9").uploads.upload(data, "hello.txt")
        assertEquals("Bearer api-token", sent[0].headers[HttpHeaders.Authorization])
        assertNull(sent[1].headers[HttpHeaders.Authorization])
        assertNull(sent[1].headers[HttpHeaders.Cookie])
    }

    @Test
    fun noCredentialOnASameOriginUrlUnderCookieAuth() = runTest {
        val (client, sent) = scripted(create = created(url = "$base/rails/active_storage/disk/$token/hello.txt")) {
            auth(CookieAuth("session-secret"))
        }
        client.forAccount("9").uploads.upload(data, "hello.txt")
        assertTrue(sent[0].headers[HttpHeaders.Cookie]!!.contains("session-secret"))
        assertNull(sent[1].headers[HttpHeaders.Cookie])
        assertNull(sent[1].headers[HttpHeaders.Authorization])
    }

    @Test
    fun callerRequestOptionsReachTheCreateButNeverThePut() = runTest {
        val (client, sent) = scripted()
        client.forAccount("9").uploads.upload(
            data, "hello.txt",
            requestOptions = RequestOptions(headers = mapOf("X-Trace" to "t1")) { headers.append("X-Configured", "c1") },
        )
        assertEquals("t1", sent[0].headers["X-Trace"])
        assertEquals("c1", sent[0].headers["X-Configured"])
        assertNull(sent[1].headers["X-Trace"])
        assertNull(sent[1].headers["X-Configured"])
    }

    @Test
    fun thePutFiresNoHooksAndNothingHookedRendersTheUrl() = runTest {
        val spy = Spy()
        val (client, _) = scripted(hooks = spy, storage = listOf({ respond("", HttpStatusCode.Forbidden) }))
        val e = assertFailsWith<FizzyException.Forbidden> { client.forAccount("9").uploads.upload(data, "hello.txt") }
        assertEquals(1, spy.seen.count { it.startsWith("start ") }, "the create alone is a hooked request: ${spy.seen}")
        assertNoSecret(spy.seen.joinToString("\n"))
        assertNoSecret(renderings(e))
    }

    @Test
    fun aMalformedCreateAnswerNeverRendersItsBodyToTheCallerOrHooks() = runTest {
        val spy = Spy()
        // Malformed JSON: the decoder's own error quotes the body it read.
        val (client, sent) = scripted(
            create = """{"signed_id":"s","direct_upload":{"url":"$storageUrl","headers":{}} trailing""",
            hooks = spy,
        )
        val e = assertFailsWith<FizzyException.Api> { client.forAccount("9").uploads.upload(data, "hello.txt") }
        assertEquals(1, sent.size)
        assertNull(e.cause)
        assertNoSecret(renderings(e))
        assertTrue(spy.errors.isNotEmpty())
        assertNoSecret(spy.errors.joinToString("\n") { renderings(it) })
        assertNoSecret(spy.seen.joinToString("\n"))
    }

    @Test
    fun aBodylessCreateAnswerIsAnApiErrorBeforeAnyPut() = runTest {
        var n = 0
        val mock = MockEngine { n++; respond("", HttpStatusCode.NoContent) }
        val client = FizzyClient { accessToken("t"); baseUrl = base; engine = mock; storageEngine = mock }
        val e = assertFailsWith<FizzyException.Api> { client.forAccount("9").uploads.upload(data, "hello.txt") }
        assertEquals("api_error", e.code)
        assertNull(e.cause)
        assertEquals(1, n)
    }

    @Test
    fun anExecutorsOwnClassCastExceptionPropagatesAsItself() = runTest {
        val client = FizzyClient { baseUrl = base; executor = RequestExecutor { throw ClassCastException("the app's own") } }
        val e = assertFailsWith<ClassCastException> { client.forAccount("9").uploads.upload(data, "hello.txt") }
        assertEquals("the app's own", e.message)
    }

    @Test
    fun aBodyless204ReachesHooksAsTheFixedTextError() = runTest {
        val spy = Spy()
        val mock = MockEngine { respond("", HttpStatusCode.NoContent) }
        val client = FizzyClient { accessToken("t"); baseUrl = base; engine = mock; storageEngine = mock; hooks = spy }
        val e = assertFailsWith<FizzyException.Api> { client.forAccount("9").uploads.upload(data, "hello.txt") }
        assertEquals(204, e.httpStatus)
        assertEquals(listOf<Throwable>(e), spy.errors)
    }

    @Test
    fun aRedirectIsNotFollowed() = runTest {
        val (client, sent) = scripted(storage = listOf({
            respond("", HttpStatusCode.TemporaryRedirect, headersOf(HttpHeaders.Location, "https://elsewhere.example/x"))
        }))
        val e = assertFailsWith<FizzyException.Api> { client.forAccount("9").uploads.upload(data, "hello.txt") }
        assertEquals(307, e.httpStatus)
        assertEquals("api_error", e.code)
        assertEquals(2, sent.size)
        assertNoSecret(renderings(e))
    }

    @Test
    fun refusedUrlsSendNothingToThemAndRenderAtMostTheOrigin() = runTest {
        val refused = listOf(
            "http://storage.example.test/bucket/key?X-Amz-Signature=$secret",
            "https://user:pw@storage.example.test/$token?X-Amz-Signature=$secret",
            "http://localhost:80@evil.example/$token?X-Amz-Signature=$secret",
            "https://storage.example.test@evil.example/$token?X-Amz-Signature=$secret",
            "ftp://storage.example.test/$token?X-Amz-Signature=$secret",
            "/relative/$token?X-Amz-Signature=$secret",
        )
        for (url in refused) {
            val (client, sent) = scripted(create = created(url = url))
            val e = assertFailsWith<FizzyException.Usage>(url) { client.forAccount("9").uploads.upload(data, "hello.txt") }
            assertEquals(1, sent.size, "$url: only the create was sent")
            assertTrue("direct_upload.url" in e.message!!, e.message)
            assertNoSecret(renderings(e))
        }
    }

    @Test
    fun plainHttpIsAllowedOnLocalhost() = runTest {
        val (client, sent) = scripted(create = created(url = "http://localhost:3000/rails/active_storage/disk/$token/x"))
        client.forAccount("9").uploads.upload(data, "hello.txt")
        assertEquals(2, sent.size)
    }

    @Test
    fun plainHttpIsAllowedOnTheClientsDevelopmentHostsOnly() = runTest {
        val dev = "fizzy.10.0.1.1.nip.io"
        val listed: FizzyClientBuilder.() -> Unit = { accessToken("api-token"); developmentHttpHosts = setOf(dev.uppercase()) }

        val onDev = "http://$dev:3006/rails/active_storage/disk/$token/x"
        val (client, sent) = scripted(create = created(url = onDev), block = listed)
        client.forAccount("9").uploads.upload(data, "hello.txt")
        assertEquals(2, sent.size)
        assertEquals("PUT", sent[1].method)
        assertEquals(onDev, sent[1].url)

        val elsewhere = "http://storage.example.test/$token?X-Amz-Signature=$secret"
        val (refusing, refusedSent) = scripted(create = created(url = elsewhere), block = listed)
        val e = assertFailsWith<FizzyException.Usage> { refusing.forAccount("9").uploads.upload(data, "hello.txt") }
        assertEquals(1, refusedSent.size, "only the create was sent")
        assertTrue("direct_upload.url" in e.message!!, e.message)
        assertNoSecret(renderings(e))
    }

    @Test
    fun aCreateAnswerMissingWhatThePutNeedsIsAnApiError() = runTest {
        for (answer in listOf(created(url = ""), created(signedId = ""), created(sgid = ""))) {
            val (client, sent) = scripted(create = answer)
            val e = assertFailsWith<FizzyException.Api> { client.forAccount("9").uploads.upload(data, "hello.txt") }
            assertEquals("api_error", e.code)
            assertEquals(1, sent.size)
        }
    }

    @Test
    fun unsendableCreateHeadersAreRefusedNamingOnlyTheHeader() = runTest {
        val (client, sent) = scripted(create = created(headers = """{"Content-Type":"text/plain","X-Bad":"a\r\nX-Injected: $secret"}"""))
        val e = assertFailsWith<FizzyException.Api> { client.forAccount("9").uploads.upload(data, "hello.txt") }
        assertEquals(1, sent.size)
        assertTrue("X-Bad" in e.message!!)
        assertNoSecret(renderings(e))
    }

    @Test
    fun framingHeadersFromTheCreateAreDropped() = runTest {
        val (client, sent) = scripted(
            create = created(headers = """{"Content-Type":"text/plain","Content-MD5":"$md5","Host":"evil.example","content-length":"999","Transfer-Encoding":"chunked","Connection":"close","x-amz-meta-k":"v"}"""),
        )
        client.forAccount("9").uploads.upload(data, "hello.txt")
        val put = sent[1]
        assertEquals(12L, put.contentLength)
        assertNull(put.headers[HttpHeaders.TransferEncoding])
        assertNull(put.headers[HttpHeaders.Connection])
        assertEquals("v", put.headers["x-amz-meta-k"])
    }

    @Test
    fun aResendSendsIdenticalBytesAndHeadersAndProgressRestarts() = runTest {
        val progress = mutableListOf<Pair<Long, Long>>()
        val (client, sent) = scripted(storage = listOf(
            { respond("", HttpStatusCode.ServiceUnavailable, headersOf(HttpHeaders.RetryAfter, "0")) },
            { respond("", HttpStatusCode.TooManyRequests, headersOf(HttpHeaders.RetryAfter, "0")) },
            { respond("", HttpStatusCode.NoContent) },
        ))
        val file = tempFile(data)
        client.forAccount("9").uploads.uploadFile(file.path, onProgress = { s, t -> progress += s to t })
        assertEquals(4, sent.size)
        val puts = sent.drop(1)
        for (put in puts) {
            assertContentEquals(data, put.body)
            assertEquals(puts[0].headers.entries().toSet(), put.headers.entries().toSet())
            assertEquals(12L, put.contentLength)
        }
        assertEquals(3, progress.count { it.first == 0L }, "each attempt reports from 0: $progress")
        assertEquals(12L to 12L, progress.last())
    }

    @Test
    fun aNetworkErrorIsResentAndNeverRendersTheUrl() = runTest {
        val (client, sent) = scripted(storage = listOf(
            { throw IOException("connect to $storageUrl failed") },
            { throw IOException("connect to $storageUrl failed") },
            { throw IOException("connect to $storageUrl failed") },
        )) { accessToken("api-token"); maxRetries = 3 }
        val e = assertFailsWith<FizzyException.Network> { client.forAccount("9").uploads.upload(data, "hello.txt") }
        assertEquals(4, sent.size)
        assertNoSecret(renderings(e))
    }

    /**
     * A CancellationException the storage engine throws while nobody cancelled
     * the upload is a failure of the transport, not the caller's cancellation:
     * resent like a network error, and named in the one that ends the upload.
     */
    @Test
    fun aCancellationTheEngineThrowsIsANetworkErrorNamingIt() = runTest {
        val (client, sent) = scripted(storage = List(4) {
            { throw kotlinx.coroutines.CancellationException("dial to $storageUrl cancelled") }
        }) { accessToken("api-token"); maxRetries = 3 }
        val e = assertFailsWith<FizzyException.Network> { client.forAccount("9").uploads.upload(data, "hello.txt") }
        assertEquals(4, sent.size)
        assertEquals(
            "The upload to the storage service at https://bucket.s3.example.com failed: CancellationException",
            e.message,
        )
        assertNoSecret(renderings(e))
    }

    /** The caller's own cancellation mid-PUT is theirs: it propagates, and nothing is resent. */
    @Test
    fun theCallersCancellationMidPutIsNeitherResentNorANetworkError() = runTest {
        val reached = kotlinx.coroutines.CompletableDeferred<Unit>()
        val (client, sent) = scripted(storage = List(4) {
            { reached.complete(Unit); kotlinx.coroutines.awaitCancellation() }
        }) { accessToken("api-token"); maxRetries = 3 }
        var outcome: Throwable? = null
        val job = launch {
            try {
                client.forAccount("9").uploads.upload(data, "hello.txt")
            } catch (t: Throwable) {
                outcome = t
                throw t
            }
        }
        reached.await()
        job.cancelAndJoin()
        assertIs<kotlinx.coroutines.CancellationException>(outcome)
        assertFalse(outcome is FizzyException)
        assertEquals(2, sent.size)
    }

    @Test
    fun aRetryAfterReplacesTheComputedWait() = runTest {
        val (client, sent) = scripted(storage = listOf(
            { respond("", HttpStatusCode.ServiceUnavailable, headersOf(HttpHeaders.RetryAfter, "7")) },
            { respond("", HttpStatusCode.NoContent) },
        ))
        val start = testScheduler.currentTime
        client.forAccount("9").uploads.upload(data, "hello.txt")
        assertEquals(7000L, testScheduler.currentTime - start)
        assertEquals(3, sent.size)
    }

    @Test
    fun aRetryAfterPastTheCeilingIsNotWaitedOutOnTheStorageHop() = runTest {
        val cases = listOf(
            Triple(HttpStatusCode.TooManyRequests, "86400", 86400),
            Triple(HttpStatusCode.TooManyRequests, "99999999999", Int.MAX_VALUE),
            Triple(HttpStatusCode.TooManyRequests, "1234567890123456789012345", Int.MAX_VALUE),
            Triple(HttpStatusCode.TooManyRequests, "Fri, 31 Dec 9999 23:59:59 GMT", Int.MAX_VALUE),
            Triple(HttpStatusCode.ServiceUnavailable, "99999999999", null),
        )
        for ((status, header, reported) in cases) {
            val (client, sent) = scripted(storage = listOf(
                { respond("", status, headersOf(HttpHeaders.RetryAfter, header)) },
                { respond("", HttpStatusCode.NoContent) },
            ))
            val start = testScheduler.currentTime
            val e = assertFailsWith<FizzyException> { client.forAccount("9").uploads.upload(data, "hello.txt") }
            assertEquals(status.value, e.httpStatus, "$status Retry-After $header")
            assertEquals(2, sent.size, "$status Retry-After $header was resent")
            assertEquals(0L, testScheduler.currentTime - start, "$status Retry-After $header was waited on")
            if (reported != null) assertEquals(reported, assertIs<FizzyException.RateLimit>(e).retryAfterSeconds)
        }
    }

    @Test
    fun aServiceUnavailableRetryAfterIsWaitedOutOnTheStorageHop() = runTest {
        for (seconds in listOf(2, MAX_RETRY_AFTER_SECONDS)) {
            val (client, sent) = scripted(storage = listOf(
                { respond("", HttpStatusCode.ServiceUnavailable, headersOf(HttpHeaders.RetryAfter, "$seconds")) },
                { respond("", HttpStatusCode.NoContent) },
            ))
            val start = testScheduler.currentTime
            client.forAccount("9").uploads.upload(data, "hello.txt")
            assertEquals(3, sent.size, "Retry-After $seconds")
            assertEquals(seconds * 1000L, testScheduler.currentTime - start, "Retry-After $seconds")
        }
    }

    @Test
    fun theCreateIsNotRetriedByTheComposite() = runTest {
        // No PUT is reached, so no storage engine is needed.
        var n = 0
        val client = FizzyClient {
            accessToken("t"); baseUrl = base
            engine = MockEngine { n++; respond("", HttpStatusCode.ServiceUnavailable, headersOf(HttpHeaders.RetryAfter, "0")) }
        }
        assertFailsWith<FizzyException> { client.forAccount("9").uploads.upload(data, "hello.txt") }
        assertEquals(1, n)
    }

    @Test
    fun withRetryDisabledThereIsExactlyOnePut() = runTest {
        val (client, sent) = scripted(storage = listOf(
            { respond("", HttpStatusCode.ServiceUnavailable, headersOf(HttpHeaders.RetryAfter, "0")) },
            { respond("", HttpStatusCode.NoContent) },
        )) { accessToken("api-token"); enableRetry = false }
        val e = assertFailsWith<FizzyException.Api> { client.forAccount("9").uploads.upload(data, "hello.txt") }
        assertEquals(503, e.httpStatus)
        assertEquals(2, sent.size)
    }

    @Test
    fun aServerErrorOtherThanTheRetriedOnesIsNotResent() = runTest {
        val (client, sent) = scripted(storage = listOf({ respond("", HttpStatusCode.InternalServerError) }))
        assertFailsWith<FizzyException.Api> { client.forAccount("9").uploads.upload(data, "hello.txt") }
        assertEquals(2, sent.size)
    }

    @Test
    fun refusalsCarryTheirHintsAndNeverTheBody() = runTest {
        val cases = mapOf(403 to HINT_STORAGE_REFUSED, 404 to HINT_STORAGE_NOT_FOUND, 422 to HINT_STORAGE_MISMATCH)
        for ((status, hint) in cases) {
            val (client, _) = scripted(storage = listOf({
                respond("<Error><StringToSign>PUT $storageUrl</StringToSign></Error>", HttpStatusCode.fromValue(status))
            }))
            val e = assertFailsWith<FizzyException> { client.forAccount("9").uploads.upload(data, "hello.txt") }
            assertEquals(status, e.httpStatus)
            assertEquals(hint, e.hint)
            assertNoSecret(renderings(e))
        }
    }

    @Test
    fun anEmptyFileUploads() = runTest {
        val (client, sent) = scripted(create = created(byteSize = 0))
        val file = tempFile(ByteArray(0), "empty.txt")
        val uploaded = client.forAccount("9").uploads.uploadFile(file.path)
        assertEquals(0L, uploaded.byteSize)
        val blob = Json.parseToJsonElement(sent[0].body.decodeToString()).jsonObject["blob"]!!.jsonObject
        assertEquals("1B2M2Y8AsgTpgAmY7PhCfg==", blob["checksum"]!!.jsonPrimitive.content)
        assertEquals(0L, sent[1].contentLength)
        assertEquals(0, sent[1].body.size)
    }

    @Test
    fun filenameAndTypeDefaults() = runTest {
        val (client, sent) = scripted()
        val file = tempFile(data, "Photo.JPG")
        client.forAccount("9").uploads.uploadFile(file.path)
        val blob = Json.parseToJsonElement(sent[0].body.decodeToString()).jsonObject["blob"]!!.jsonObject
        assertEquals(file.name, blob["filename"]!!.jsonPrimitive.content)
        assertEquals("image/jpeg", blob["content_type"]!!.jsonPrimitive.content)
        assertEquals("application/octet-stream", uploadContentTypeFor("noext"))
        assertEquals("text/plain", uploadTypeOr("", "a.txt"))
        assertEquals("image/png", uploadTypeOr("image/png", "a.txt"))
    }

    @Test
    fun aBlankFilenameIsRefusedBeforeAnyRequest() = runTest {
        val (client, sent) = scripted()
        assertFailsWith<FizzyException.Usage> { client.forAccount("9").uploads.upload(data, " ") }
        assertEquals(0, sent.size)
    }

    @Test
    fun aOneShotStreamIsRefusedBeforeAnyRequest() = runTest {
        val (client, sent) = scripted()
        val once = ByteReadChannel(data)
        val body = RequestBody.stream("text/plain", length = 12) { once }
        assertFailsWith<FizzyException.Usage> { client.forAccount("9").uploads.upload(body, "hello.txt") }
        // A new channel over a source already read: empty the second time.
        val input = data.inputStream()
        val drained = RequestBody.stream("text/plain", length = 12) { ByteReadChannel(input.readBytes()) }
        assertFailsWith<FizzyException.Usage> { client.forAccount("9").uploads.upload(drained, "hello.txt") }
        assertEquals(0, sent.size)
    }

    @Test
    fun aStreamWithoutALengthOrOfAnotherLengthIsRefusedBeforeAnyRequest() = runTest {
        val (client, sent) = scripted()
        assertFailsWith<FizzyException.Usage> {
            client.forAccount("9").uploads.upload(RequestBody.stream("text/plain") { ByteReadChannel(data) }, "hello.txt")
        }
        assertFailsWith<FizzyException.Usage> {
            client.forAccount("9").uploads.upload(RequestBody.stream("text/plain", 11) { ByteReadChannel(data) }, "hello.txt")
        }
        assertEquals(0, sent.size)
    }

    @Test
    fun aReopenableStreamUploadsAndIsResentWhole() = runTest {
        val (client, sent) = scripted(storage = listOf(
            { respond("", HttpStatusCode.BadGateway, headersOf(HttpHeaders.RetryAfter, "0")) },
            { respond("", HttpStatusCode.NoContent) },
        ))
        client.forAccount("9").uploads.upload(RequestBody.stream("text/plain", 12) { ByteReadChannel(data) }, "hello.txt")
        assertEquals(3, sent.size)
        assertContentEquals(data, sent[1].body)
        assertContentEquals(data, sent[2].body)
    }

    @Test
    fun aStreamLongerOnSendSendsExactlyTheHashedLength() = runTest {
        val (client, sent) = scripted()
        var opens = 0
        val body = RequestBody.stream("text/plain", 12) {
            opens++
            ByteReadChannel(if (opens <= 2) data else data + "and more".encodeToByteArray())
        }
        val file = client.forAccount("9").uploads.upload(body, "hello.txt")
        assertEquals(12L, file.byteSize)
        assertEquals(2, sent.size)
        assertEquals(12L, sent[1].contentLength)
        assertContentEquals(data, sent[1].body)
    }

    @Test
    fun anUnreadableFileIsRefusedBeforeAnyRequest() = runTest {
        val (client, sent) = scripted()
        assertFailsWith<FizzyException.Usage> { client.forAccount("9").uploads.uploadFile("/nonexistent/x.png") }
        assertEquals(0, sent.size)
    }

    @Test
    fun richTextTagEscapesEveryAttributeValue() {
        val file = UploadedFile("s", "a&b<c>\"d'e", "f", "t", 1)
        assertEquals("<action-text-attachment sgid=\"a&amp;b&lt;c&gt;&quot;d&#39;e\"></action-text-attachment>", file.richTextTag())
        assertEquals(
            "<action-text-attachment sgid=\"a&amp;b&lt;c&gt;&quot;d&#39;e\" caption=\"&lt;b&gt;\"></action-text-attachment>",
            file.richTextTag("<b>"),
        )
    }

    @Test
    fun uploadedFileSerializesSnakeCase() {
        val text = Json.encodeToString(UploadedFile.serializer(), UploadedFile("s", "g", "f", "t", 3))
        assertEquals("""{"signed_id":"s","attachable_sgid":"g","filename":"f","content_type":"t","byte_size":3}""", text)
    }

    // -- Prepared uploads --------------------------------------------------

    @Test
    fun prepareUploadCreatesWithoutSendingAndRedactsItsUrl() = runTest {
        val (client, sent) = scripted()
        val file = tempFile(data)
        val prepared = client.forAccount("9").uploads.prepareUpload(file.path, filename = "hello.txt")
        assertEquals(1, sent.size)
        assertEquals(storageUrl, prepared.url)
        assertEquals("PUT", prepared.method.value)
        assertEquals(md5, prepared.headers["Content-MD5"])
        assertEquals(FizzyConfig.DEFAULT_USER_AGENT, prepared.headers[HttpHeaders.UserAgent])
        assertEquals(12L, prepared.byteSize)
        assertEquals(md5, prepared.checksum)
        assertNoSecret(prepared.toString())

        val restored = Json.decodeFromString(PreparedUpload.serializer(), Json.encodeToString(PreparedUpload.serializer(), prepared))
        assertEquals(prepared.url, restored.url)
        assertEquals(prepared.headers, restored.headers)

        val uploaded = client.forAccount("9").uploads.sendPreparedUpload(restored)
        assertEquals("sgid-1", uploaded.attachableSgid)
        assertEquals(2, sent.size)
        assertEquals("PUT", sent[1].method)
        assertNull(sent[1].headers[HttpHeaders.Authorization])
        assertContentEquals(data, sent[1].body)
        assertEquals(sent[1].headers[HttpHeaders.UserAgent], FizzyConfig.DEFAULT_USER_AGENT)
    }

    @Test
    fun sendPreparedUploadChecksADeserializedUploadAgain() = runTest {
        val (client, sent) = scripted()
        val file = tempFile(data)
        val tampered = Json.decodeFromString(
            PreparedUpload.serializer(),
            """{"url":"http://evil.example/$token?X-Amz-Signature=$secret","headers":{"Content-Type":"text/plain"},""" +
                """"file_path":"${file.path}","byte_size":12,"checksum":"$md5","content_type":"text/plain","filename":"hello.txt",""" +
                """"signed_id":"s","attachable_sgid":"g"}""",
        )
        val e = assertFailsWith<FizzyException.Usage> { client.forAccount("9").uploads.sendPreparedUpload(tampered) }
        assertNoSecret(renderings(e))
        val badHeader = Json.decodeFromString(
            PreparedUpload.serializer(),
            """{"url":"$storageUrl","headers":{"X-Bad":"a\nb"},""" +
                """"file_path":"${file.path}","byte_size":12,"checksum":"$md5","content_type":"text/plain","filename":"hello.txt",""" +
                """"signed_id":"s","attachable_sgid":"g"}""",
        )
        assertFailsWith<FizzyException.Usage> { client.forAccount("9").uploads.sendPreparedUpload(badHeader) }
        val resized = Json.decodeFromString(
            PreparedUpload.serializer(),
            """{"url":"$storageUrl","headers":{},""" +
                """"file_path":"${file.path}","byte_size":13,"checksum":"$md5","content_type":"text/plain","filename":"hello.txt",""" +
                """"signed_id":"s","attachable_sgid":"g"}""",
        )
        assertFailsWith<FizzyException.Usage> { client.forAccount("9").uploads.sendPreparedUpload(resized) }
        assertEquals(0, sent.size)
    }

    @Test
    fun preparedDecodeMapsAnswersAndRefusesOneFromElsewhere() = runTest {
        val (client, _) = scripted()
        val prepared = client.forAccount("9").uploads.prepareUpload(tempFile(data).path, filename = "hello.txt")
        assertEquals("sgid-1", prepared.decode(204, storageUrl).attachableSgid)
        assertEquals("sgid-1", prepared.decode(200, storageUrl.replace("bucket.s3.example.com", "BUCKET.s3.example.com")).attachableSgid)
        val forbidden = assertFailsWith<FizzyException.Forbidden> { prepared.decode(403, storageUrl) }
        assertEquals(HINT_STORAGE_REFUSED, forbidden.hint)
        assertIs<FizzyException.Api>(assertFailsWith<FizzyException> { prepared.decode(302, storageUrl) })
        val elsewhere = assertFailsWith<FizzyException.Api> { prepared.decode(200, "https://elsewhere.example/$token?X-Amz-Signature=$secret") }
        assertNoSecret(renderings(elsewhere))
        assertFailsWith<FizzyException.Api> { prepared.decode(200, storageUrl.replace(secret, "OTHER")) }
        // Percent escapes are compared as written: an escaped slash names another path.
        val escaped = Json.decodeFromString(
            PreparedUpload.serializer(),
            Json.encodeToString(PreparedUpload.serializer(), prepared).replace("/$token/key", "/$token%2Fkey"),
        )
        assertEquals("sgid-1", escaped.decode(204, escaped.url).attachableSgid)
        assertFailsWith<FizzyException.Api> { escaped.decode(204, storageUrl) }
        assertFailsWith<FizzyException.Api> { prepared.decode(204, escaped.url) }
        assertFailsWith<FizzyException.Api> { prepared.decode(204, storageUrl.replace("/key", "/%6Bey")) }
    }
}
