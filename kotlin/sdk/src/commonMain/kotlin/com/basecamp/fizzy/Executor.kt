package com.basecamp.fizzy

import com.basecamp.fizzy.http.isDownloadHop
import io.ktor.http.Headers
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpMethod
import io.ktor.utils.io.ByteReadChannel

/**
 * The seam above the SDK's retry, auth and redirect loop (basecamp-sdk SPEC.md
 * §13 "Request Executor"). Generated operations describe the request; the
 * executor decides how to send it.
 *
 * A client built with no executor uses the SDK's own stack, unchanged. A
 * client built with one (`FizzyClient { executor = … }`) sends every API
 * request through it, exactly once per call (per page of a walk), and the SDK's
 * own policy steps aside: no Authorization or session Cookie, no retry, no
 * redirect policy. Hooks still fire, once per [execute], with attempt 1.
 *
 * Outcomes: return an [ExecutorResponse] for any final status the server
 * answered, 200 to 599 (a 401, a 429 and a 503 included, mapped as any
 * response is; a 1xx or a number outside that range is refused with
 * [FizzyException.Usage]); throw [ExecutorException.CacheMiss] for an
 * `only-if-cached` read you cannot answer, [ExecutorException.Timeout] when
 * you gave up waiting; let [kotlin.coroutines.cancellation.CancellationException]
 * propagate. Any other throwable, an [Error] such as [NotImplementedError]
 * included, is your own failure in your own vocabulary, and reaches the caller
 * (and onRequestEnd) as the instance you threw, unwrapped; a [FizzyException]
 * passes as itself.
 *
 * [DefaultExecutor] is the SDK's own stack behind this interface, for an app
 * that wants to wrap it rather than replace it.
 */
fun interface RequestExecutor {
    suspend fun execute(request: ExecutorRequest): ExecutorResponse

    /**
     * Whether this executor calls a stream body's [RequestBody.onProgress] as
     * bytes go out. False unless it says so; the SDK never assumes progress
     * fires.
     */
    val supportsUploadProgress: Boolean get() = false
}

/**
 * One request, as the SDK built it (basecamp-sdk SPEC.md §13 "ExecutorRequest").
 *
 * [headers] carries User-Agent, Accept, Content-Type (when there is a body),
 * the `Cache-Control` a GET's [CachePolicy] implies, and the caller's
 * validated headers (a caller `Cache-Control` replacing the policy's). Never Authorization or the session
 * Cookie: the executor authenticates. The one exception is a request marked
 * [skipAuth] (a MagicLinkFlow's), whose Cookie, when present, is the flow's own
 * credential and is sent as given, with no other.
 *
 * [headers] is the complete set: set each one on the outgoing request,
 * replacing any value your own stack would add under the same name (an
 * interceptor that appends a User-Agent or Accept doubles the header). Add
 * headers of your own, such as Authorization, freely.
 */
class ExecutorRequest(
    /** What the call is. */
    val operation: OperationInfo,
    /** The method the SDK built; never changed after this point. */
    val method: HttpMethod,
    /** Absolute, on the API origin (a walk's next page: same-origin). */
    val url: String,
    val headers: Headers,
    /** The body, or null. JSON bodies are [RequestBody.Source.Bytes]. */
    val body: RequestBody?,
    /** Whether resending after a lost answer is safe (an idempotent method, or the operation's idempotent trait). */
    val idempotent: Boolean,
    /**
     * The call's options, values untouched — save that a cache policy is a
     * GET's: on any other method [CachePolicy.Key] carries
     * [CachePolicy.Default]. Read [CachePolicy.Key] here for the call's cache
     * policy (basecamp-sdk SPEC §13 "Cache Policy and Reactive Reads").
     */
    val requestOptions: RequestOptions,
    /**
     * The operation's own retry policy, read-only: what the default stack
     * would do. The SDK never retries under an app executor; an executor that
     * wants the SDK's behaviour honours this rather than guessing.
     *
     * Every request the SDK builds carries the operation's policy. A request
     * built by hand without one carries [RetryPolicy.OPERATION_DEFAULT], which
     * [DefaultExecutor] resolves to the operation's declared policy, never to
     * none. To send once, pass a policy with maxAttempts 1.
     */
    val retryPolicy: RetryPolicy = RetryPolicy.OPERATION_DEFAULT,
    /**
     * Send without the client's auth strategy: no Authorization and no session
     * Cookie of the client's, on any attempt or redirect hop. The request's
     * own Cookie (in [headers]) is sent as given. False for every generated
     * operation called normally; [com.basecamp.fizzy.auth.MagicLinkFlow] sets
     * it on every request it builds, since a sign-in is pre-authentication
     * and its only credential is the flow's own cookie.
     *
     * [DefaultExecutor] honours it and still applies everything else: the
     * origin check, credential refusal, retries, redirect guards, hooks. An
     * app executor that does its own auth should honour it too: send no
     * session credentials of its own. A wrapper that rebuilds a request must
     * carry it over, or the rebuilt request is authenticated again.
     */
    val skipAuth: Boolean = false,
) {
    /**
     * Names the method and the URL's origin and path only: a query can carry a
     * signature. A download's path holds a signed blob id and a file name, so
     * its request names the origin alone, as the hooks see it.
     */
    override fun toString(): String =
        "ExecutorRequest(${operation.operation}, ${method.value} ${if (isDownloadHop) displayOrigin(url) else displayUrl(url)})"
}

/**
 * An operation's retry policy, as [ExecutorRequest.retryPolicy] carries it. A
 * Retry-After on a retried 429 replaces the computed delay.
 */
class RetryPolicy(
    /** Total attempts, the first included: 1 when the request is not retry-eligible. */
    val maxAttempts: Int,
    /** The statuses the default stack retries. */
    val retryOn: Set<Int>,
    /** The base of the backoff. */
    val baseDelayMs: Long,
    val backoff: Backoff,
) {
    enum class Backoff {
        Exponential, Linear, Constant;

        internal companion object {
            fun from(name: String?): Backoff = when (name?.lowercase()) {
                "linear" -> Linear
                "constant" -> Constant
                else -> Exponential
            }
        }
    }

    override fun toString(): String =
        "RetryPolicy(maxAttempts=$maxAttempts, retryOn=$retryOn, baseDelayMs=$baseDelayMs, backoff=$backoff)"

    companion object {
        /** One attempt, nothing retried. */
        val NONE: RetryPolicy = RetryPolicy(1, emptySet(), 0, Backoff.Exponential)

        /**
         * "No policy given": the default for a hand-built [ExecutorRequest],
         * told apart by identity (`request.retryPolicy === OPERATION_DEFAULT`).
         * [DefaultExecutor] replaces it with the operation's declared policy
         * under its own client's settings. Its values are the client defaults
         * (3 attempts, 429, 500 and 503, 1 s exponential), for an executor that
         * reads it without resolving it.
         */
        val OPERATION_DEFAULT: RetryPolicy = RetryPolicy(
            FizzyConfig.DEFAULT_MAX_RETRIES, setOf(429, 500, 503), 1000, Backoff.Exponential,
        )
    }
}

/**
 * The final response an executor got, whatever its status (basecamp-sdk
 * SPEC.md §13 "ExecutorResponse"): [status] is from 200 to 599. A 1xx is an
 * interim response the executor's HTTP stack should have consumed; it, or a
 * number outside 100 to 599, is refused with [FizzyException.Usage].
 */
class ExecutorResponse(
    val status: Int,
    val headers: Headers = Headers.Empty,
    val body: ByteArray = ByteArray(0),
    /** Where the final response came from, when the executor followed a redirect; null otherwise. */
    val url: String? = null,
    /**
     * Whether this is a revalidation (basecamp-sdk SPEC.md §13 "Revalidated
     * responses"): the executor's cache sent its validators for this request,
     * the origin answered 304, and this is the stored 200. Set it only then:
     * not for a response the cache served as fresh without asking the origin,
     * nor for a cache-only answer, since a wrong true hides a change. Left
     * false, it costs only a redraw.
     *
     * The SDK reads it on a GET answered 2xx and ignores it on anything else
     * (a 304 returned as the status is still `api_error`): the request hooks'
     * [RequestResult.fromCache], and [FizzyClient.observe]'s
     * [Observed.notModified], report it. [DefaultExecutor] never sets it: its
     * execute sends on the SDK's stack without the ETag store, so nothing it
     * returns was revalidated.
     */
    val notModified: Boolean = false,
) {
    /** The constructor from before [notModified], kept for code compiled against it. */
    @Deprecated("Kept for binary compatibility", level = DeprecationLevel.HIDDEN)
    constructor(
        status: Int,
        headers: Headers = Headers.Empty,
        body: ByteArray = ByteArray(0),
        url: String? = null,
    ) : this(status, headers, body, url, false)
}

/** The typed outcomes an executor throws (basecamp-sdk SPEC.md §13 "Request Executor"). */
sealed class ExecutorException(message: String, cause: Throwable?) : Exception(message, cause) {
    /**
     * An `only-if-cached` read (the request carries `Cache-Control: only-if-cached`)
     * that the executor cannot answer from its cache. Surfaces as
     * [FizzyException.CacheMiss], not retryable.
     */
    class CacheMiss(
        message: String = "Nothing is cached for this request",
        cause: Throwable? = null,
    ) : ExecutorException(message, cause)

    /** The executor gave up waiting. Surfaces as a retryable [FizzyException.Network]; the SDK never resends. */
    class Timeout(
        message: String = "The request executor timed out",
        cause: Throwable? = null,
    ) : ExecutorException(message, cause)
}

/**
 * A request body (basecamp-sdk SPEC.md §13 "Bodies"): bytes, a file, or a
 * stream factory, with an optional progress callback.
 *
 * No generated Fizzy operation takes a raw body today: the SDK builds JSON
 * bodies as [Source.Bytes]. A stream's [open] may be called more than once:
 * once per attempt under [DefaultExecutor], which re-opens the stream for each
 * resend.
 *
 * An executor must deliver every byte [open] yields and, when [onProgress] is
 * set, report progress as it sends.
 */
class RequestBody private constructor(
    val contentType: String,
    /** Bytes, when known. */
    val length: Long?,
    val source: Source,
    /** Upload progress: bytes sent so far, and the total when known. */
    val onProgress: ((sent: Long, total: Long?) -> Unit)?,
) {
    /** Where the bytes come from. */
    sealed class Source {
        class Bytes(val bytes: ByteArray) : Source()

        /** A file on the local filesystem. */
        class File(val path: String) : Source()

        /**
         * A factory for the body's bytes. Called once per send; each call must
         * return a fresh channel positioned at the start.
         */
        class Stream(val open: suspend () -> ByteReadChannel) : Source()
    }

    /**
     * Opens the body as a fresh channel, whatever its [source]: the one way an
     * executor needs to read it. Call it once per send.
     */
    suspend fun open(): ByteReadChannel = when (source) {
        is Source.Bytes -> ByteReadChannel(source.bytes)
        is Source.File -> openFileChannel(source.path)
        is Source.Stream -> source.open()
    }

    /** A copy reporting progress to [onProgress]. */
    fun withProgress(onProgress: (sent: Long, total: Long?) -> Unit): RequestBody =
        RequestBody(contentType, length, source, onProgress)

    override fun toString(): String = "RequestBody($contentType, length=$length, ${source::class.simpleName})"

    companion object {
        /** A body held in memory. */
        fun bytes(
            bytes: ByteArray,
            contentType: String,
            onProgress: ((sent: Long, total: Long?) -> Unit)? = null,
        ): RequestBody = RequestBody(contentType, bytes.size.toLong(), Source.Bytes(bytes), onProgress)

        /** A file read as it is sent; its length is read from the filesystem. */
        fun file(
            path: String,
            contentType: String,
            onProgress: ((sent: Long, total: Long?) -> Unit)? = null,
        ): RequestBody = RequestBody(contentType, fileLength(path), Source.File(path), onProgress)

        /**
         * A stream: [open] returns a fresh [ByteReadChannel] each time it is
         * called. Give [length] when known, so the request carries a
         * Content-Length and progress a total.
         *
         * @throws FizzyException.Usage for a negative [length]: no request
         *   could carry it as a Content-Length.
         */
        fun stream(
            contentType: String,
            length: Long? = null,
            onProgress: ((sent: Long, total: Long?) -> Unit)? = null,
            open: suspend () -> ByteReadChannel,
        ): RequestBody {
            if (length != null && length < 0) {
                throw FizzyException.Usage("A stream's length cannot be negative (got $length)")
            }
            return RequestBody(contentType, length, Source.Stream(open), onProgress)
        }
    }
}

/** Opens a local file as a channel (platform file I/O). */
internal expect fun openFileChannel(path: String): ByteReadChannel

/** A local file's length, or null when it cannot be read. */
internal expect fun fileLength(path: String): Long?

/**
 * Whether request [headers] carry the `only-if-cached` directive (RFC 9111
 * section 5.2.1.7) in any `Cache-Control` field. A 504 answering such a
 * request is `cache_miss`, never retried: the request asked not to reach the
 * origin, so a resend cannot change the answer.
 */
internal fun carriesOnlyIfCached(headers: Headers): Boolean =
    headers.getAll(HttpHeaders.CacheControl).orEmpty()
        .flatMap { it.split(',') }
        .any { it.substringBefore("=").trim().equals("only-if-cached", ignoreCase = true) }
