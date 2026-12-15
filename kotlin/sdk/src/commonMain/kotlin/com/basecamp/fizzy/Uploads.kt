package com.basecamp.fizzy

import com.basecamp.fizzy.generated.models.DirectUpload
import com.basecamp.fizzy.generated.services.CreateDirectUploadBody
import com.basecamp.fizzy.generated.services.DirectUploadBlob
import com.basecamp.fizzy.generated.services.UploadsService
import com.basecamp.fizzy.http.FizzyHttpClient
import io.ktor.client.HttpClient
import io.ktor.client.network.sockets.ConnectTimeoutException
import io.ktor.client.network.sockets.SocketTimeoutException
import io.ktor.client.plugins.HttpRequestTimeoutException
import io.ktor.client.request.prepareRequest
import io.ktor.client.request.setBody
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpMethod
import io.ktor.http.Url
import io.ktor.http.content.OutgoingContent
import io.ktor.utils.io.ByteReadChannel
import io.ktor.utils.io.ByteWriteChannel
import io.ktor.utils.io.readAvailable
import io.ktor.utils.io.writeFully
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonPrimitive
import kotlin.concurrent.Volatile
import kotlin.coroutines.cancellation.CancellationException

/** Upload progress: bytes sent so far, of the upload's total. Starts again from 0 when the PUT is resent. */
typealias UploadProgress = (sent: Long, total: Long) -> Unit

// ---------------------------------------------------------------------------
// The one-call upload (README "Uploads"), on the generated Uploads service.
//
// Fizzy's uploads are Active Storage direct uploads: CreateDirectUpload (the
// generated call) takes the file's name, type, size and Content-MD5 and answers
// a signed_id, an attachable_sgid and direct_upload {url, headers}; the bytes
// then go by PUT to direct_upload.url, the "storage hop". Unlike basecamp-sdk,
// whose PUT is a generated operation addressed by sgid on the API's own origin,
// Fizzy has no API route for the PUT, so the composite follows
// direct_upload.url: on Fizzy SaaS a presigned S3 URL on another origin, on a
// self-hosted Fizzy the Disk service on the API's own. Either way the URL
// authenticates the PUT itself, so the PUT carries no client credential.
//
// These are extensions rather than members because the service class and its
// accessor are generated.
// ---------------------------------------------------------------------------

/**
 * Uploads [data] as [filename] and returns the [UploadedFile] to embed or attach.
 * [contentType] defaults to the type [filename]'s extension names, else
 * application/octet-stream; an empty one is unset.
 *
 * The bytes are hashed for their `Content-MD5` (Active Storage requires it at
 * create), then CreateDirectUpload is made, with [requestOptions] and the
 * client's hooks as any generated call. The bytes then go by PUT to the
 * storage service at `direct_upload.url`: never through the client's request
 * executor or auth strategy (no Authorization, no Cookie, none of
 * [requestOptions]), never redirected, firing no request hooks, resent on a
 * network error, 429, 502, 503 or 504 under the client's retry settings. The
 * PUT runs on a client of the SDK's own ([FizzyClientBuilder.storageEngine]),
 * and each attempt sends exactly the hashed number of bytes, from the first.
 * The storage service checks them against the Content-Length and Content-MD5
 * the create signed, so a source changed since its hash is refused there (a
 * 422 from Disk, with its hint; a 400 from S3). A source that ends early or
 * cannot be read fails as usage, and is not resent.
 *
 * On a failed PUT the created blob is left unattached, and Active Storage
 * purges it; start a new upload. The URL expires (on Fizzy, after a period its
 * deployment configures).
 *
 * @throws FizzyException.Usage for a blank [filename], before any request; for
 *   a `direct_upload.url` that is not https (plain http only on localhost and
 *   the client's [FizzyClientBuilder.developmentHttpHosts]) or
 *   carries userinfo, before the PUT.
 * @throws FizzyException.Api for a create answer without a signed_id,
 *   attachable_sgid or `direct_upload.url`, before the PUT; for a redirect
 *   answering the PUT, which is not followed.
 */
suspend fun UploadsService.upload(
    data: ByteArray,
    filename: String,
    contentType: String? = null,
    onProgress: UploadProgress? = null,
    requestOptions: RequestOptions = RequestOptions.Default,
): UploadedFile = uploadBody(RequestBody.bytes(data, ""), filename, contentType, onProgress, requestOptions)

/**
 * Uploads the file at [path], read as it is hashed and again as it is sent,
 * never held whole. [filename] defaults to its last path segment, [contentType]
 * to the type its extension names. Otherwise as [upload].
 *
 * @throws FizzyException.Usage if the file cannot be read, before any request.
 */
suspend fun UploadsService.uploadFile(
    path: String,
    filename: String? = null,
    contentType: String? = null,
    onProgress: UploadProgress? = null,
    requestOptions: RequestOptions = RequestOptions.Default,
): UploadedFile {
    val name = filename ?: uploadBasename(path)
    requireUploadFilename(name)
    requireReadableFile(path)
    return uploadBody(RequestBody.file(path, ""), name, contentType, onProgress, requestOptions)
}

/**
 * Uploads [body] (bytes, a file, or a stream of known length) as [filename],
 * with the body's content type, or the extension's when it is blank. The body
 * is read once for its `Content-MD5` before the create, then again for the PUT
 * and each resend of it: a stream's factory must return a fresh channel from
 * the first byte each time. Never buffered whole. [onProgress], else the
 * body's own [RequestBody.onProgress], hears the PUT's progress.
 *
 * @throws FizzyException.Usage before any request for a blank [filename], a
 *   stream without a length, a body that gives another number of bytes than
 *   its length, or a stream that gives nothing when opened again (one that
 *   can be read only once).
 */
suspend fun UploadsService.upload(
    body: RequestBody,
    filename: String,
    onProgress: UploadProgress? = null,
    requestOptions: RequestOptions = RequestOptions.Default,
): UploadedFile {
    val progress = onProgress ?: body.onProgress?.let { report -> { sent: Long, total: Long -> report(sent, total) } }
    return uploadBody(body, filename, body.contentType, progress, requestOptions)
}

/**
 * Creates the direct upload for the file at [path] and returns its PUT unsent,
 * for the app's own transfer service (WorkManager, an OkHttp call): send
 * [PreparedUpload.method] to [PreparedUpload.url] with exactly
 * [PreparedUpload.headers] and the file as the body, with a Content-Length of
 * [PreparedUpload.byteSize], on a client that adds no credential and follows
 * no redirect, then read its answer with [PreparedUpload.decode]. Or send it
 * here with [sendPreparedUpload].
 *
 * The file is hashed before the create. The URL is a write capability until it
 * expires: store a [PreparedUpload] as you would a credential, and once the
 * storage service refuses it as expired (403 or 404), prepare a new one.
 *
 * Its [PreparedUpload.signedId] names the blob before any byte is sent: keep the
 * file unchanged until its PUT has answered, and once a PUT has answered 2xx,
 * never send that prepared upload again (a resend of a changed file can replace
 * the stored one and then be refused, losing both).
 *
 * @throws FizzyException.Usage if the file cannot be read or [filename] is
 *   blank, before any request; for a `direct_upload.url` it would refuse to send to.
 */
suspend fun UploadsService.prepareUpload(
    path: String,
    filename: String? = null,
    contentType: String? = null,
    requestOptions: RequestOptions = RequestOptions.Default,
): PreparedUpload {
    val name = filename ?: uploadBasename(path)
    requireUploadFilename(name)
    val size = requireReadableFile(path)
    val type = uploadTypeOr(contentType, name)
    val md5 = hashForUpload(RequestBody.file(path, type), size)
    val created = createDirect(CreateDirectUploadBody(DirectUploadBlob(name, type, size, md5)), requestOptions)
    val target = storageTarget(created, accountClient.parent.config.normalizedDevelopmentHttpHosts)
    val file = uploadedFile(created, name, type, size)
    return PreparedUpload(
        url = target.url,
        headers = withUserAgent(target.headers, accountClient.parent.config.userAgent).toMap(LinkedHashMap()),
        filePath = path,
        byteSize = size,
        checksum = md5,
        contentType = file.contentType,
        filename = file.filename,
        signedId = file.signedId,
        attachableSgid = file.attachableSgid,
    )
}

/**
 * Sends [prepared]'s PUT in this process, by the rules [upload] sends one:
 * no credential, no redirect, no request hooks, resent under the client's
 * retry settings. A deserialized [prepared] is checked again first.
 *
 * @throws FizzyException.Usage when its URL or headers are ones [upload] would
 *   refuse, or its file no longer has the size it was prepared with.
 */
suspend fun UploadsService.sendPreparedUpload(
    prepared: PreparedUpload,
    onProgress: UploadProgress? = null,
): UploadedFile {
    val client = accountClient.parent
    client.requireStorageTransport()
    requireStorageUrl(prepared.url, client.config.normalizedDevelopmentHttpHosts)
    val headers = storageHeaders(prepared.headers.toList()) { FizzyException.Usage(it) }
    val size = requireReadableFile(prepared.filePath)
    if (size != prepared.byteSize) {
        throw FizzyException.Usage(
            "The file changed size since its upload was prepared (${prepared.byteSize} bytes, now $size); start a new upload"
        )
    }
    client.putToStorage(prepared.url, headers, RequestBody.file(prepared.filePath, prepared.contentType), size, onProgress)
    return prepared.uploadedFile
}

/**
 * A file stored by a direct upload: embed it in rich text with [richTextTag]
 * (its [attachableSgid]), or set it as a card's image by [signedId].
 */
@Serializable
data class UploadedFile(
    @SerialName("signed_id") val signedId: String,
    @SerialName("attachable_sgid") val attachableSgid: String,
    val filename: String,
    @SerialName("content_type") val contentType: String,
    @SerialName("byte_size") val byteSize: Long,
) {
    /**
     * `<action-text-attachment sgid="…"></action-text-attachment>`, with
     * ` caption="…"` when [caption] is given, each value escaped for an HTML
     * attribute: the tag Fizzy's rich text embeds a file by.
     */
    fun richTextTag(caption: String? = null): String = buildString {
        append("<action-text-attachment sgid=\"").append(escapeAttribute(attachableSgid)).append('"')
        if (caption != null) append(" caption=\"").append(escapeAttribute(caption)).append('"')
        append("></action-text-attachment>")
    }

    private fun escapeAttribute(value: String): String = buildString {
        for (c in value) {
            when (c) {
                '&' -> append("&amp;")
                '<' -> append("&lt;")
                '>' -> append("&gt;")
                '"' -> append("&quot;")
                '\'' -> append("&#39;")
                else -> append(c)
            }
        }
    }
}

/**
 * A direct upload whose file is still to be sent (see [prepareUpload]), for an
 * app's own transfer service. Serializable with kotlinx.serialization
 * (`Json.encodeToString(PreparedUpload.serializer(), prepared)`) for a
 * WorkManager input or a relaunch.
 *
 * It carries no client credential, but [url] is itself one: a signed write
 * capability until it expires. Store it as you would a token.
 * [toString] names the URL's origin only.
 */
@Serializable
class PreparedUpload internal constructor(
    /** The storage service's signed URL: a credential. Never log it. */
    val url: String,
    /** Every header the PUT sends, as the create gave them, with the SDK's User-Agent; Content-Length is the body's ([byteSize]). */
    val headers: Map<String, String>,
    /** The local file the PUT sends. */
    @SerialName("file_path") val filePath: String,
    @SerialName("byte_size") val byteSize: Long,
    /** The file's Content-MD5 as hashed before the create, which the storage service checks the PUT's bytes against. */
    val checksum: String,
    @SerialName("content_type") val contentType: String,
    val filename: String,
    @SerialName("signed_id") val signedId: String,
    @SerialName("attachable_sgid") val attachableSgid: String,
) {
    /** Always PUT. */
    val method: HttpMethod get() = HttpMethod.Put

    /** The file this upload stores, once its PUT has answered 2xx. */
    val uploadedFile: UploadedFile get() = UploadedFile(signedId, attachableSgid, filename, contentType, byteSize)

    /**
     * Maps the PUT's answer: a 2xx is the [UploadedFile]; anything else is the
     * [FizzyException] [upload] makes of it, hint included (a 3xx is
     * `api_error`: the PUT is never redirected). [responseUrl] is the URL the
     * answer came from (OkHttp's `response.request.url`): an answer from any
     * URL but [url] came from wherever a followed redirect pointed, and is
     * `api_error`, never success. Send on a client that follows no redirect
     * (OkHttp's `followRedirects(false)`) so the bytes never go there either.
     */
    fun decode(status: Int, responseUrl: String): UploadedFile {
        if (!isSameResource(responseUrl, url)) {
            throw FizzyException.Api(
                "The upload was answered at another URL, on ${displayOrigin(responseUrl)}, not the one it was sent to",
                status,
                hint = "Send the upload on a client that does not follow redirects, then start a new upload",
                retryable = false,
            )
        }
        if (status in 200..299) return uploadedFile
        throw storageError(status, null, displayOrigin(url))
    }

    /** Names the file and the URL's origin only: the URL is a credential. */
    override fun toString(): String = "PreparedUpload($filename, $byteSize bytes, PUT to ${displayOrigin(url)})"
}

// ---------------------------------------------------------------------------
// The composite
// ---------------------------------------------------------------------------

private suspend fun UploadsService.uploadBody(
    body: RequestBody,
    filename: String,
    contentType: String?,
    onProgress: UploadProgress?,
    requestOptions: RequestOptions,
): UploadedFile {
    val client = accountClient.parent
    requireUploadFilename(filename)
    val size = body.length ?: throw FizzyException.Usage(
        if (body.source is RequestBody.Source.File) "Cannot read the file to upload"
        else "An upload needs its exact byte size before it starts; give the stream's length"
    )
    val type = uploadTypeOr(contentType, filename)
    // A PUT that cannot be sent is refused before a blob is staged for it.
    client.requireStorageTransport()
    val md5 = hashForUpload(body, size)
    val created = createDirect(CreateDirectUploadBody(DirectUploadBlob(filename, type, size, md5)), requestOptions)
    val target = storageTarget(created, client.config.normalizedDevelopmentHttpHosts)
    client.putToStorage(target.url, target.headers, body, size, onProgress)
    return uploadedFile(created, filename, type, size)
}

/**
 * The `Content-MD5` of [body], which must give exactly [size] bytes. Bytes are
 * hashed where they lie; a file or stream is read through, never held. A
 * stream is then opened once more and must give a byte: one that can be read
 * only once (a factory handing back the same, spent channel, or a new channel
 * over a spent InputStream) is refused here, before any request, rather than
 * sending an empty PUT after the create.
 */
internal suspend fun hashForUpload(body: RequestBody, size: Long): String {
    val source = body.source
    if (source is RequestBody.Source.Bytes) return contentMD5(source.bytes)
    val md5 = platformMd5()
    var count = 0L
    val first = try {
        body.open()
    } catch (e: CancellationException) {
        throw e
    } catch (e: Exception) {
        throw FizzyException.Usage("The upload's ${sourceName(body)} could not be opened to hash it")
    }
    try {
        val buffer = ByteArray(CHUNK)
        while (true) {
            val read = try {
                first.readAvailable(buffer, 0, buffer.size)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                throw FizzyException.Usage("The upload's ${sourceName(body)} could not be read to hash it")
            }
            if (read == -1) break
            if (read > 0) {
                md5.update(buffer, 0, read)
                count += read
            }
        }
    } finally {
        first.cancel(null)
    }
    if (count != size) {
        throw FizzyException.Usage(
            "The upload's ${sourceName(body)} gave $count bytes, not the $size its length says"
        )
    }
    if (source is RequestBody.Source.Stream && size > 0) requireReopenable(body, first)
    return base64Md5(md5.digest())
}

private suspend fun requireReopenable(body: RequestBody, first: ByteReadChannel) {
    val again = body.open()
    try {
        val fresh = again !== first && again.awaitContent()
        if (!fresh) {
            throw FizzyException.Usage(
                "The upload's stream gave nothing when opened again. An upload reads its source twice, " +
                    "to hash it before the create and to send it, so a stream must return a fresh channel " +
                    "from its first byte each time it is opened; pass bytes or a file for a source that can be read once"
            )
        }
    } finally {
        again.cancel(null)
    }
}

private fun sourceName(body: RequestBody): String = when (body.source) {
    is RequestBody.Source.File -> "file"
    else -> "stream"
}

/** Where the PUT goes and what it carries besides the body. */
internal class StorageTarget(val url: String, val headers: List<Pair<String, String>>) {
    override fun toString(): String = "StorageTarget(${displayOrigin(url)})"
}

/**
 * The create's answer checked before any PUT: a non-empty signed_id,
 * attachable_sgid and `direct_upload.url` (else `api_error`), a URL the SDK
 * will send to under [devHosts] (else `usage`, [requireStorageUrl]), and
 * headers it can send (else `api_error`).
 */
internal fun storageTarget(created: DirectUpload, devHosts: Set<String>): StorageTarget {
    if (created.signedId.isEmpty()) throw malformedCreate("signed_id")
    if (created.attachableSgid.isEmpty()) throw malformedCreate("attachable_sgid")
    val url = created.directUpload.url
    if (url.isEmpty()) throw malformedCreate("direct_upload.url")
    requireStorageUrl(url, devHosts)
    val given = created.directUpload.headers.map { (name, value) ->
        val text = (value as? JsonPrimitive)?.takeIf { it.isString }?.content
            ?: throw malformedCreate("string value for direct_upload.headers ${printableName(name)}")
        name to text
    }
    return StorageTarget(url, storageHeaders(given) { FizzyException.Api(it, 200, retryable = false) })
}

private fun malformedCreate(what: String): FizzyException = FizzyException.Api(
    "CreateDirectUpload answered without a $what; nothing was sent to storage",
    200,
    hint = "Start a new upload",
    retryable = false,
)

/**
 * Refuses a storage URL the SDK will not send the bytes to, naming
 * `direct_upload.url` and at most its origin: not absolute, carrying userinfo,
 * or neither https nor plain http on a host the client's plain-HTTP policy
 * allows for a base URL: [permitsCleartext] over [devHosts], the client's
 * [FizzyConfig.normalizedDevelopmentHttpHosts] (localhost, and the listed
 * development hosts on any port).
 */
internal fun requireStorageUrl(url: String, devHosts: Set<String>) {
    val parsed = parseAbsoluteUrl(url)
        ?: throw FizzyException.Usage("direct_upload.url is not an absolute URL; the upload was not sent")
    val authority = url.substringAfter("://").let { rest ->
        rest.substring(0, rest.indexOfAny(charArrayOf('/', '?', '#')).let { if (it < 0) rest.length else it })
    }
    if (parsed.user != null || parsed.password != null || '@' in authority) {
        throw FizzyException.Usage("direct_upload.url carries userinfo; the upload was not sent to it")
    }
    val origin = displayOrigin(url)
    when (parsed.protocol.name.lowercase()) {
        "https" -> {}
        // The origin rebuilt from the parse, so what the policy judges is the host the PUT dials.
        "http" -> if (!permitsCleartext(origin, devHosts)) {
            throw FizzyException.Usage(
                "direct_upload.url on $origin is plain HTTP off localhost and the client's development hosts; " +
                    "the upload was not sent, " +
                    "since the bytes and the URL's signature would cross the network in the clear"
            )
        }
        else -> throw FizzyException.Usage("direct_upload.url is not an HTTP(S) URL; the upload was not sent")
    }
}

/** Framing and routing are the transport's: dropped from what the create gave, whatever their case. */
private val STORAGE_SKIPPED_HEADERS = listOf(HttpHeaders.Host, HttpHeaders.ContentLength, HttpHeaders.TransferEncoding, HttpHeaders.Connection)

/**
 * The PUT's headers: [given] as the create gave them (Content-Type, Content-MD5,
 * and on S3 Content-Disposition and any x-amz-meta-*), less framing and routing.
 * One that cannot be sent is refused with [refuse], naming the header, never its value.
 */
internal fun storageHeaders(
    given: List<Pair<String, String>>,
    refuse: (String) -> FizzyException,
): List<Pair<String, String>> = given
    .filter { (name, _) -> STORAGE_SKIPPED_HEADERS.none { it.equals(name, ignoreCase = true) } }
    .onEach { (name, value) ->
        if (name.isEmpty() || !name.all(::isHeaderTokenChar)) {
            throw refuse("direct_upload.headers names a header that is not a valid HTTP token: ${printableName(name)}")
        }
        if (value.any { (it < ' ' && it != '\t') || it == '\u007f' }) {
            throw refuse("direct_upload.headers $name has a value containing a control character")
        }
    }

private fun printableName(name: String): String = FizzyException.truncateMessage(name.filter { it.code in 0x20..0x7e })

private fun isHeaderTokenChar(c: Char): Boolean =
    c in 'a'..'z' || c in 'A'..'Z' || c in '0'..'9' || c in "!#$%&'*+-.^_`|~"

private fun withUserAgent(headers: List<Pair<String, String>>, userAgent: String): List<Pair<String, String>> =
    if (headers.any { it.first.equals(HttpHeaders.UserAgent, ignoreCase = true) }) headers
    else headers + (HttpHeaders.UserAgent to userAgent)

private fun uploadedFile(created: DirectUpload, filename: String, contentType: String, size: Long) = UploadedFile(
    signedId = created.signedId,
    attachableSgid = created.attachableSgid,
    filename = created.filename.ifEmpty { filename },
    contentType = created.contentType.ifEmpty { contentType },
    byteSize = created.byteSize,
)

// ---------------------------------------------------------------------------
// The storage hop
// ---------------------------------------------------------------------------

/** What the PUT is resent on, besides a network error. Never 500: S3 answers that to a fault it has already logged. */
private val STORAGE_RETRY_STATUSES = setOf(429, 502, 503, 504)

private const val CHUNK = 64 * 1024

private class StorageAnswer(val status: Int, val retryAfter: String?)

/**
 * PUTs [body] ([size] bytes exactly) to [url] with [headers], on the client's
 * storage transport ([FizzyClient.withStorageClient]): no executor, no auth
 * strategy, no caller options, no hooks, no redirect. Each attempt reopens the
 * body from its first byte and sends the same headers; a network error, 429,
 * 502, 503 or 504 is resent under the client's retry settings (its attempt
 * cap, base delay and exponential backoff, a Retry-After replacing the
 * computed wait). A Retry-After past [MAX_RETRY_AFTER_SECONDS] is not waited
 * out: the answer is the upload's error, carrying it. A 2xx is success: the storage service checked the bytes
 * against the length and Content-MD5 the create signed. No error renders more
 * of [url] than its origin.
 *
 * Each attempt is bounded wherever no bytes move, never as a whole (see
 * StorageStall.kt): the storage client's HttpTimeout bounds the dial, and a
 * [StallWatchdog] the rest, from before the dial until the answer's status.
 * A stall ends the attempt as a retryable network error naming the phase,
 * resent like any other; a stall once the status has come leaves it standing.
 */
internal suspend fun FizzyClient.putToStorage(
    url: String,
    headers: List<Pair<String, String>>,
    body: RequestBody,
    size: Long,
    onProgress: UploadProgress?,
) {
    val origin = displayOrigin(url)
    val maxAttempts = if (config.enableRetry) config.maxRetries.coerceAtLeast(1) else 1
    withStorageClient { http ->
        var attempt = 1
        while (true) {
            // This attempt's own: a body failure never outlives the attempt it failed.
            val sourceFailure = SourceFailure()
            val watchdog = StallWatchdog(storageBounds)
            var failure: Exception? = null
            // The answer's status, once it has come: it stands, whatever ends the attempt after.
            var answered: StorageAnswer? = null
            // The phase the watchdog ended the attempt in, if it did.
            var stalledIn: StoragePhase? = null
            val answer: StorageAnswer? = try {
                coroutineScope {
                    // Awaited, not joined: join() would swallow a CancellationException
                    // the engine threw, leaving the attempt with no answer and no error.
                    val work = async {
                        http.prepareRequest(url) {
                            method = HttpMethod.Put
                            // Content-Type among them, as written: the body declares none,
                            // so the engine sends the header's own text, which S3 signed.
                            for ((name, value) in headers) this.headers.append(name, value)
                            if (headers.none { it.first.equals(HttpHeaders.UserAgent, ignoreCase = true) }) {
                                this.headers[HttpHeaders.UserAgent] = config.userAgent
                            }
                            setBody(StorageBody(body, size, onProgress, sourceFailure, watchdog))
                        }.execute { response ->
                            watchdog.enter(StoragePhase.RECEIVING)
                            answered = StorageAnswer(response.status.value, response.headers[HttpHeaders.RetryAfter])
                        }
                    }
                    // On a real dispatcher, so a test's virtual time can't fire it.
                    val guard = launch(Dispatchers.Default) {
                        stalledIn = watchdog.awaitStall()
                        work.cancel(CancellationException("The storage PUT stalled"))
                    }
                    // Throws whatever ended the attempt, the watchdog's cancellation included.
                    try {
                        work.await()
                    } finally {
                        guard.cancel()
                    }
                }
                answered
            } catch (e: Throwable) {
                // The caller's own cancellation is theirs, whatever else happened.
                if (!currentCoroutineContext().isActive) throw e
                // The body's own failure (a source that ended early or could not
                // be read, a progress callback that threw) ends the upload as
                // itself, whatever the engine wrapped it in: never a network
                // error, never resent.
                sourceFailure.callback?.let { throw it }
                sourceFailure.error?.let { throw it }
                when {
                    // The status came before the failure: it is the answer.
                    answered != null -> answered
                    // A stall, however it surfaced (the watchdog's cancellation, or an
                    // error of the engine's own): checked before any other reading,
                    // since the watchdog ended the attempt by cancelling it.
                    stalledIn != null -> null
                    e !is Exception -> throw e
                    // Anything else, a CancellationException included: the caller is
                    // still active and the watchdog never fired, so a cancellation here
                    // is the engine's own failure, not anyone's request to stop. It is
                    // resent and reported as the network error it is; rethrown, it
                    // would end a caller's launched upload silently, as though cancelled.
                    else -> {
                        failure = e
                        null
                    }
                }
            }
            // The caller's own progress callback threw: that decides the upload, whatever was answered.
            sourceFailure.callback?.let { throw it }
            val status = answer?.status
            if (status != null && status in 200..299) return@withStorageClient
            // A failed attempt whose body failed: the body's failure decides it.
            sourceFailure.error?.let { throw it }
            val retryable = status == null || status in STORAGE_RETRY_STATUSES
            val retryAfter = storageRetryAfterSeconds(answer?.retryAfter)
            val retryAfterTooLong = retryAfter != null && retryAfter > MAX_RETRY_AFTER_SECONDS
            if (retryable && attempt < maxAttempts && !retryAfterTooLong) {
                val wait = retryAfter?.let { it * 1000L }
                    ?: FizzyHttpClient.calculateBackoffDelay(config.baseRetryDelay.inWholeMilliseconds, attempt)
                delay(wait)
                attempt++
                continue
            }
            throw if (status == null) {
                // The transport's own rendering can carry the URL (Ktor's
                // timeouts quote it): a fixed message and no cause, naming the
                // failure's kind and the origin alone. A stall, or a timeout of
                // the engine's own, names the phase instead.
                val stall = stalledIn
                val what = when {
                    stall != null -> watchdog.describe(stall)
                    failure is ConnectTimeoutException -> "timed out while ${StoragePhase.CONNECTING.description}"
                    failure is SocketTimeoutException || failure is HttpRequestTimeoutException ->
                        "timed out while ${watchdog.current().description}"
                    else -> "failed: ${failure?.let { it::class.simpleName } ?: "network error"}"
                }
                FizzyException.Network(
                    "The upload to the storage service at $origin $what",
                    hint = "Check your network connection, then start a new upload",
                    cause = null,
                )
            } else {
                storageError(status, answer.retryAfter, origin)
            }
        }
    }
}

/**
 * A storage answer's Retry-After in whole seconds as [parseRetryAfter] reads
 * it, saturating rather than overflowing, except that 0 is a value here: a
 * resend at once.
 */
private fun storageRetryAfterSeconds(value: String?): Int? {
    val trimmed = value?.trim()
    return if (!trimmed.isNullOrEmpty() && trimmed.all { it == '0' }) 0 else parseRetryAfter(trimmed)
}

internal const val HINT_STORAGE_REFUSED =
    "The storage service refused the upload: its URL has expired, or the request didn't match the size, type or checksum it was made for. Start a new upload."
internal const val HINT_STORAGE_NOT_FOUND = "The upload's URL has expired or was never valid. Start a new upload."
internal const val HINT_STORAGE_MISMATCH = "The file sent didn't match the size, type or checksum its upload was created with."

/**
 * The error for a storage answer [status]: the SDK's status mapping with the
 * upload's hint (403, 404, 422), or `api_error` for a 3xx, whose Location is
 * never dialled. The body is never read into it: a storage service's error
 * body can quote the signed request it refused.
 */
internal fun storageError(status: Int, retryAfter: String?, origin: String): FizzyException {
    if (status in 300..399) {
        return FizzyException.Api(
            "The storage service at $origin answered the upload with a redirect (HTTP $status), which is not followed",
            status,
            hint = "Start a new upload",
            retryable = false,
        )
    }
    val hint = when (status) {
        403 -> HINT_STORAGE_REFUSED
        404 -> HINT_STORAGE_NOT_FOUND
        422 -> HINT_STORAGE_MISMATCH
        else -> null
    }
    val retryAfterSeconds = storageRetryAfterSeconds(retryAfter)
    return FizzyException.fromHttpStatus(
        status,
        "The storage service at $origin refused the upload (HTTP $status)",
        hint,
        null,
        retryAfterSeconds,
    )
}

/**
 * The PUT's body: exactly [size] bytes read from [body], opened afresh for
 * each attempt, with a Content-Length (never chunked: S3 signs the length and
 * the Disk service compares it). No content type of its own: the request's
 * Content-Type header is the create's, as written.
 *
 * It hands over at most [size] bytes: a source that has grown is cut at [size],
 * and the storage service checks those bytes against the Content-MD5 it was
 * created with. A source that ends before [size], or cannot be opened or read,
 * is recorded in [sourceFailure] and fails the body.
 */
private class StorageBody(
    private val body: RequestBody,
    private val size: Long,
    private val onProgress: UploadProgress?,
    private val sourceFailure: SourceFailure,
    private val watchdog: StallWatchdog,
) : OutgoingContent.WriteChannelContent() {
    override val contentLength: Long get() = size

    /**
     * The watchdog sees the engine ask for the body (the connection is up),
     * each chunk it takes, and the body's end; the source's reads and the
     * progress callback run with its clock stopped. "Taken" is the engine's
     * channel accepting a flushed chunk, which suspends while its buffer is
     * full: the bytes it still holds when this returns go to the wire after.
     */
    override suspend fun writeTo(channel: ByteWriteChannel) {
        watchdog.enter(StoragePhase.SENDING)
        report(0)
        if (size == 0L) {
            watchdog.enter(StoragePhase.AWAITING)
            return
        }
        val source = try {
            watchdog.paused { body.open() }
        } catch (e: Exception) {
            sourceFailed(e, FizzyException.Usage("The upload's ${sourceName(body)} could not be opened again to send it"))
        }
        try {
            val buffer = ByteArray(CHUNK)
            var sent = 0L
            while (sent < size) {
                val want = minOf(buffer.size.toLong(), size - sent).toInt()
                val count = try {
                    watchdog.paused { source.readAvailable(buffer, 0, want) }
                } catch (e: Exception) {
                    sourceFailed(e, FizzyException.Usage("The upload's ${sourceName(body)} could not be read to send it"))
                }
                if (count == -1) {
                    fail(FizzyException.Usage(
                        "The upload's ${sourceName(body)} gave only $sent bytes when sent, not the $size it was hashed with; start a new upload"
                    ))
                }
                if (count == 0) continue
                channel.writeFully(buffer, 0, count)
                // Into the engine's buffer now, rather than when a megabyte has
                // gathered: what it holds unsent is what the watchdog can't see.
                channel.flush()
                watchdog.progress()
                sent += count
                report(sent)
            }
            watchdog.enter(StoragePhase.AWAITING)
        } finally {
            source.cancel(null)
        }
    }

    private suspend fun report(sent: Long) {
        val progress = onProgress ?: return
        // The clock stops for the caller's callback; only the callback's own
        // failure is theirs, never the watchdog's (a cancellation reaching it).
        watchdog.pause()
        try {
            progress(sent, size)
        } catch (e: Throwable) {
            sourceFailure.callback = e
            throw e
        } finally {
            watchdog.resume()
        }
    }

    private fun fail(e: Throwable): Nothing {
        sourceFailure.error = e
        throw e
    }

    /**
     * The source's own failure, [thrown] as it was opened or read, fails the
     * body as [reported]: a CancellationException included, when the writer
     * is still active, since then no one cancelled it but the source itself
     * (a factory cancelling its own producer). Rethrown unrecorded only when
     * the writer was cancelled, by the caller or by the watchdog ending the
     * attempt, whose cancellation the attempt loop reads as its own.
     */
    private suspend fun sourceFailed(thrown: Exception, reported: Throwable): Nothing {
        if (thrown is CancellationException && !currentCoroutineContext().isActive) throw thrown
        fail(reported)
    }
}

/**
 * One PUT attempt's body failures, written by the engine's body writer and read
 * by the attempt loop, on whichever threads the engine runs them.
 */
private class SourceFailure {
    /** The source ended early or could not be opened or read: read only once the attempt has failed. */
    @Volatile var error: Throwable? = null

    /** The caller's progress callback threw: rethrown as itself, whatever the storage service answered. */
    @Volatile var callback: Throwable? = null
}

/**
 * Whether two URLs name the same resource: the same origin (scheme, host and
 * port, in any case), and the same path and query exactly as written, percent
 * escapes included: `/a%2Fb` is not `/a/b`, which a storage service can route
 * elsewhere. A prepared upload's answer is compared this way with its URL.
 */
internal fun isSameResource(answered: String, sent: String): Boolean {
    val a = parseAbsoluteUrl(answered) ?: return false
    val s = parseAbsoluteUrl(sent) ?: return false
    return a.protocol.name.equals(s.protocol.name, ignoreCase = true) &&
        a.port == s.port &&
        a.host.equals(s.host, ignoreCase = true) &&
        rawPathAndQuery(answered) == rawPathAndQuery(sent)
}

/** The path and query of an absolute [url] as written: from the first '/' or '?' after the authority, up to any fragment. */
private fun rawPathAndQuery(url: String): String {
    val rest = url.substringBefore('#').substringAfter("://")
    val start = rest.indexOfAny(charArrayOf('/', '?'))
    val tail = if (start < 0) "" else rest.substring(start)
    // An empty path is the root, as HTTP sends it.
    return if (tail.startsWith("?") || tail.isEmpty()) "/$tail" else tail
}

// ---------------------------------------------------------------------------
// Names and types
// ---------------------------------------------------------------------------

internal fun requireUploadFilename(filename: String) {
    if (filename.isBlank()) {
        throw FizzyException.Usage("An upload needs a filename; none was given or the path has no last segment")
    }
}

internal fun requireReadableFile(path: String): Long =
    fileLength(path) ?: throw FizzyException.Usage("Cannot read the file to upload: $path")

internal fun uploadBasename(path: String): String = path.substringAfterLast('/').substringAfterLast('\\')

private val EXTENSION_TYPES = mapOf(
    "png" to "image/png", "jpg" to "image/jpeg", "jpeg" to "image/jpeg", "gif" to "image/gif",
    "webp" to "image/webp", "svg" to "image/svg+xml", "heic" to "image/heic", "heif" to "image/heif",
    "bmp" to "image/bmp", "tif" to "image/tiff", "tiff" to "image/tiff", "ico" to "image/vnd.microsoft.icon",
    "pdf" to "application/pdf", "txt" to "text/plain", "md" to "text/markdown", "csv" to "text/csv",
    "html" to "text/html", "htm" to "text/html", "css" to "text/css", "js" to "text/javascript",
    "json" to "application/json", "xml" to "application/xml", "zip" to "application/zip",
    "gz" to "application/gzip", "tar" to "application/x-tar", "rtf" to "application/rtf",
    "doc" to "application/msword",
    "docx" to "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
    "xls" to "application/vnd.ms-excel",
    "xlsx" to "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
    "ppt" to "application/vnd.ms-powerpoint",
    "pptx" to "application/vnd.openxmlformats-officedocument.presentationml.presentation",
    "key" to "application/vnd.apple.keynote", "pages" to "application/vnd.apple.pages",
    "numbers" to "application/vnd.apple.numbers",
    "mp3" to "audio/mpeg", "m4a" to "audio/mp4", "wav" to "audio/wav", "ogg" to "audio/ogg",
    "mp4" to "video/mp4", "m4v" to "video/x-m4v", "mov" to "video/quicktime", "webm" to "video/webm",
    "avi" to "video/x-msvideo",
)

/** The type [filename]'s extension names, else application/octet-stream. */
internal fun uploadContentTypeFor(filename: String): String =
    filename.substringAfterLast('.', "").lowercase().let { EXTENSION_TYPES[it] } ?: "application/octet-stream"

/** [contentType], unless it is null or blank: then the type [filename]'s extension names. */
internal fun uploadTypeOr(contentType: String?, filename: String): String =
    contentType?.takeIf { it.isNotBlank() } ?: uploadContentTypeFor(filename)
