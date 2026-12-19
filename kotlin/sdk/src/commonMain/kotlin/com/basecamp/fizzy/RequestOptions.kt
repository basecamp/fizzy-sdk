package com.basecamp.fizzy

import io.ktor.client.request.HttpRequestBuilder
import io.ktor.http.HttpMethod
import io.ktor.http.URLBuilder
import io.ktor.util.AttributeKey
import io.ktor.util.Attributes

/**
 * Per-call request options (basecamp-sdk SPEC.md §13 "Per-Call Request Options"): what a
 * caller attaches to one call for its own transport to read.
 *
 * Every generated operation takes a trailing
 * `requestOptions: RequestOptions = RequestOptions.Default`, and the SDK carries
 * the options, unread, to every request that call makes — each retry attempt
 * and every page of a walk.
 *
 * - **values** are opaque. Keys are Ktor [AttributeKey]s the caller defines;
 *   the SDK never reads, logs or serializes a value, save its own
 *   [CachePolicy.Key] (basecamp-sdk SPEC §13 "Cache Policy and Reactive Reads") and
 *   [FreshnessMode.Key] (README, "Read-your-writes tokens"). On each request it copies
 *   every value into [HttpRequestBuilder.attributes] under its own key (and the
 *   whole options object under [Key]), so a plugin installed on the app's
 *   [io.ktor.client.HttpClient] reads `request.attributes[MyKey]`.
 * - **headers** are sent on every request the call makes, replacing a
 *   same-named header the SDK did not own. `Authorization`, `Cookie`,
 *   `User-Agent`, `Accept` and `Content-Type` (any case) are the SDK's; naming one, two
 *   names that differ only by case, a name that is not an RFC 9110 token, or
 *   a value containing a control character other than HTAB (CR, LF and NUL
 *   among them) fails the call with [FizzyException.Usage] before anything
 *   is sent.
 * - **configure** runs on the native [HttpRequestBuilder] of every attempt and
 *   page, after the SDK has set authentication, its own headers, the caller's
 *   headers and the values — so it has the last word, owned headers included.
 *   It may change anything but the request's origin (scheme, host, port): the
 *   request already carries the credential, so a configure that moves it to
 *   another origin fails the call with [FizzyException.Usage] and nothing
 *   is sent. An exception it throws ends the call as is, unretried.
 *
 * Options never persist past the call they were passed to.
 *
 * ```kotlin
 * val TraceTag = AttributeKey<String>("TraceTag")
 *
 * account.boards.list(
 *     requestOptions = RequestOptions.with(TraceTag, "boards-screen"),
 * )
 * // In the app's HttpClient plugin:
 * //   val tag = request.attributes.getOrNull(TraceTag)
 * ```
 */
class RequestOptions private constructor(
    /** Extra request headers, sent on every request the call makes. */
    val headers: Map<String, String>,
    /** Mutates the native request just before it is sent, on every request the call makes. */
    val configure: (HttpRequestBuilder.() -> Unit)?,
    private val values: Map<AttributeKey<*>, Value<*>>,
) {
    constructor(
        headers: Map<String, String> = emptyMap(),
        configure: (HttpRequestBuilder.() -> Unit)? = null,
    ) : this(headers.toMap(), configure, emptyMap())

    private class Value<T : Any>(val key: AttributeKey<T>, val value: T) {
        fun putInto(attributes: Attributes) = attributes.put(key, value)
    }

    /** The keys of the values this carries. */
    val keys: Set<AttributeKey<*>> get() = values.keys

    /**
     * The call's [CachePolicy] (basecamp-sdk SPEC §13): the value under
     * [CachePolicy.Key], or [CachePolicy.Default] when there is none or it is
     * not a [CachePolicy] (an unchecked cast put it there).
     */
    internal val cachePolicy: CachePolicy
        get() = values[CachePolicy.Key]?.value as? CachePolicy ?: CachePolicy.Default

    /**
     * The call's [FreshnessMode] (README, "Read-your-writes tokens"): the
     * value under [FreshnessMode.Key], or [FreshnessMode.Automatic] when there
     * is none or it is not a [FreshnessMode].
     */
    internal val freshness: FreshnessMode
        get() = values[FreshnessMode.Key]?.value as? FreshnessMode ?: FreshnessMode.Automatic

    /**
     * The policy a request with [method] acts on: a cache policy is a GET's,
     * so any other method's is [CachePolicy.Default].
     */
    internal fun cachePolicyFor(method: HttpMethod): CachePolicy =
        if (method == HttpMethod.Get) cachePolicy else CachePolicy.Default

    /**
     * Whether the SDK's ETag store steps aside for this call (basecamp-sdk SPEC
     * §13, §17): a configure, which can rewrite what the key names, or any
     * caller header, which can change the answer (a conditional header
     * included). No lookup, no validator, nothing stored; a cache-only call is
     * a miss, unsent.
     */
    internal val stepsAsideFromStore: Boolean get() = configure != null || headers.isNotEmpty()

    /**
     * These options as a request with [method] sees them: a cache policy is a
     * GET's (basecamp-sdk SPEC §13), so on any other method a non-default
     * policy is replaced with [CachePolicy.Default], for an app executor and in
     * the default stack's request attributes alike.
     */
    internal fun forMethod(method: HttpMethod): RequestOptions =
        if (method != HttpMethod.Get && values.containsKey(CachePolicy.Key) && values[CachePolicy.Key]?.value != CachePolicy.Default) {
            with(CachePolicy.Key, CachePolicy.Default)
        } else {
            this
        }

    /** True when nothing is attached: the default, which changes nothing about a call. */
    val isEmpty: Boolean get() = headers.isEmpty() && configure == null && values.isEmpty()

    /** The value under [key], for the caller's own use; the SDK never calls this. */
    @Suppress("UNCHECKED_CAST")
    operator fun <T : Any> get(key: AttributeKey<T>): T? = values[key]?.value as T?

    /** A copy carrying [value] under [key], replacing any value already there. */
    fun <T : Any> with(key: AttributeKey<T>, value: T): RequestOptions =
        RequestOptions(headers, configure, values + (key to Value(key, value)))

    /** A copy that also sends header [name] with [value]. */
    fun withHeader(name: String, value: String): RequestOptions =
        RequestOptions(headers + (name to value), configure, values)

    /** A copy whose configure hook is [block], replacing any already set. */
    fun withConfigure(block: HttpRequestBuilder.() -> Unit): RequestOptions =
        RequestOptions(headers, block, values)

    /** Names keys and header names only: values and header values never print. */
    override fun toString(): String =
        "RequestOptions(values=${values.keys.map { it.name }}, headers=${headers.keys}, configure=${configure != null})"

    /**
     * Refuses what the SDK must not send, before any request: an owned header,
     * two header names that differ only by ASCII case (which one would win is
     * map order, not the caller's intent), a header name that is not an RFC
     * 9110 token, or a value carrying CR, LF or NUL. Called once per call, at
     * the operation's entry point.
     *
     * Values are held to RFC 9110's field-value, which admits no control
     * character but HTAB: a wider set than the CR, LF and NUL SPEC §13 names,
     * because Ktor's own header builder refuses the rest too, and a value it
     * would refuse mid-request is refused here instead, as a usage error
     * before anything is sent.
     */
    internal fun validate() {
        for ((name, value) in headers) {
            if (name.isEmpty() || !name.all(::isTokenChar)) {
                throw FizzyException.Usage(
                    "Request option header name is not a valid HTTP token: " +
                        FizzyException.truncateMessage(name.filter { it.code in 0x20..0x7e })
                )
            }
            if (OWNED_HEADERS.any { it.equals(name, ignoreCase = true) }) {
                throw FizzyException.Usage(
                    "Request option header $name is owned by the SDK and cannot be set per call"
                )
            }
            if (TRANSPORT_HEADERS.any { it.equals(name, ignoreCase = true) }) {
                throw FizzyException.Usage(
                    "Request option header $name is managed by the HTTP transport (framing or routing) and cannot be set per call"
                )
            }
            if (value.any { (it < ' ' && it != '\t') || it == '\u007f' }) {
                throw FizzyException.Usage(
                    "Request option header $name has a value containing a control character (CR, LF, NUL or another)"
                )
            }
            // README, "Idempotency keys": a caller's key is sent exactly as
            // given, quoted or bare. Refused, on any request before anything is
            // sent, only when no header can carry it whole.
            if (name.equals(IdempotencyKeys.HEADER, ignoreCase = true) && !IdempotencyKeys.isSendable(value)) {
                throw FizzyException.Usage(
                    "Request option header $name must be 1 to ${IdempotencyKeys.MAX_KEY_LENGTH} printable ASCII " +
                        "characters (0x20-0x7E)"
                )
            }
        }
        // Names are tokens by now, so lowercase() folds ASCII case only.
        headers.keys.groupBy { it.lowercase() }.values.firstOrNull { it.size > 1 }?.let { names ->
            throw FizzyException.Usage(
                "Request option headers ${names.joinToString(" and ")} differ only by case; set one of them"
            )
        }
    }

    /**
     * Applies the caller's headers and values to [builder], then runs
     * [configure]. Called last in the SDK's request builder, after its own
     * headers, so caller headers replace same-named non-owned ones and
     * [configure] sees the SDK's final request. [applyHeaders] false skips the
     * headers: on the executor path they already sit in the request's headers,
     * where a wrapper may have replaced them.
     *
     * The request already carries the credential when [configure] runs, so a
     * configure that moves it to another origin (scheme, host or port) is
     * refused as [FizzyException.Usage] and the request is never sent.
     */
    internal fun applyTo(builder: HttpRequestBuilder, applyHeaders: Boolean = true) {
        if (isEmpty) return
        val sent = forMethod(builder.method)
        if (applyHeaders) for ((name, value) in headers) builder.headers[name] = value
        builder.attributes.put(Key, sent)
        for (v in sent.values.values) v.putInto(builder.attributes)
        configure?.let { block ->
            val before = originOf(builder.url)
            val method = builder.method
            block(builder)
            if (originOf(builder.url) != before) {
                throw FizzyException.Usage(
                    "Request options configure changed the request's origin; it may change anything but the scheme, host and port"
                )
            }
            // Retry eligibility and the cache were decided for this method: a
            // GET's retries applied to a write would repeat it when a response is lost.
            if (builder.method != method) {
                throw FizzyException.Usage("Request options configure may not change the request's method")
            }
        }
    }

    companion object {
        /** The empty options: a call made with them behaves as one made without. */
        val Default: RequestOptions = RequestOptions()

        /** Options carrying only [value] under [key]: `RequestOptions.with(TraceTag, "boards-screen")`. */
        fun <T : Any> with(key: AttributeKey<T>, value: T): RequestOptions = Default.with(key, value)

        /**
         * The attribute under which each request a call makes carries that
         * call's whole [RequestOptions]. Absent when the call passed [Default].
         */
        val Key: AttributeKey<RequestOptions> = AttributeKey("com.basecamp.fizzy.RequestOptions")

        /**
         * The SDK's own headers, compared case-insensitively: basecamp-sdk SPEC §13's
         * four required headers plus `Cookie`, which carries the session under
         * [com.basecamp.fizzy.auth.CookieAuth] (`Cookie: session_token=…`). Refused
         * under either auth strategy; [configure] remains the escape hatch.
         */
        internal val OWNED_HEADERS = listOf("Authorization", "Cookie", "User-Agent", "Accept", "Content-Type")

        /**
         * The owned headers that carry credentials: the auth strategy's to set.
         * The other owned headers describe the request, so on the default
         * executor's stack an executor request's own go back on over a strategy's.
         */
        internal val CREDENTIAL_HEADERS = listOf("Authorization", "Cookie")

        /**
         * SPEC §13 "Transport headers": framing and routing are the
         * transport's. One list in every SDK, whatever a given engine would
         * let through: one that refuses a name mid-send fails as a network
         * error that is retried, and one that sends it lets a caller reframe
         * or reroute the request.
         */
        internal val TRANSPORT_HEADERS = listOf(
            "Host", "Content-Length", "Transfer-Encoding", "Connection", "Keep-Alive", "Upgrade", "Expect", "TE", "Trailer",
        )

        /** Scheme, host and effective port, compared case-insensitively where the URL is. */
        private fun originOf(url: URLBuilder): Triple<String, String, Int> {
            val protocol = url.protocol
            val port = if (url.port == 0) protocol.defaultPort else url.port
            return Triple(protocol.name.lowercase(), url.host.lowercase(), port)
        }

        private const val TCHAR_SYMBOLS = "!#$%&'*+-.^_`|~"

        private fun isTokenChar(c: Char): Boolean =
            c in 'a'..'z' || c in 'A'..'Z' || c in '0'..'9' || c in TCHAR_SYMBOLS
    }
}
