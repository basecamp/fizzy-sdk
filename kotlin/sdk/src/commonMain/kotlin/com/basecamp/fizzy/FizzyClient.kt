package com.basecamp.fizzy

import com.basecamp.fizzy.http.ETagCache
import com.basecamp.fizzy.http.FizzyHttpClient
import com.basecamp.fizzy.http.NO_ENGINE_UPLOAD_MESSAGE
import com.basecamp.fizzy.http.defaultEngineAvailable
import com.basecamp.fizzy.http.defaultHttpClient
import com.basecamp.fizzy.http.materializerClient
import io.ktor.client.*
import io.ktor.client.engine.*
import io.ktor.client.plugins.HttpRedirect
import io.ktor.client.plugins.HttpTimeout
import io.ktor.client.plugins.HttpTimeoutConfig
import io.ktor.client.plugins.pluginOrNull
import io.ktor.http.*
import kotlin.jvm.JvmOverloads
import kotlinx.coroutines.CompletableJob
import kotlinx.coroutines.Job
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.Json

/**
 * Builder DSL for configuring a [FizzyClient].
 *
 * ```kotlin
 * val client = FizzyClient {
 *     accessToken("your-token")
 *     userAgent = "my-app/1.0"
 *     enableCache = true
 *     hooks = consoleHooks()
 * }
 * ```
 */
class FizzyClientBuilder {
    /** Token provider for authentication. Set via [accessToken]. */
    var tokenProvider: TokenProvider? = null

    /** Custom authentication strategy. Mutually exclusive with [tokenProvider]. */
    var authStrategy: AuthStrategy? = null

    /** Base URL for the API. Defaults to the production Fizzy API. */
    var baseUrl: String = FizzyConfig.DEFAULT_BASE_URL

    /** User-Agent header. */
    var userAgent: String = FizzyConfig.DEFAULT_USER_AGENT

    /** Enable ETag-based HTTP caching. */
    var enableCache: Boolean = false

    /** Enable automatic retry on 429/503. */
    var enableRetry: Boolean = true

    /**
     * Total attempts per retryable request, the first one included. Floored at
     * one, and a ceiling on each operation's own retry budget: 0 means no
     * retries, not no request.
     */
    var maxRetries: Int = FizzyConfig.DEFAULT_MAX_RETRIES

    /** Observability hooks. */
    var hooks: FizzyHooks = NoopHooks

    /**
     * Hosts allowed to use plain http (see [FizzyConfig.developmentHttpHosts]).
     * Set it only in debug builds: e.g.
     * `developmentHttpHosts = setOf("fizzy.10.0.1.1.nip.io")` with
     * `baseUrl = "http://fizzy.10.0.1.1.nip.io:3006"`. Exact host match, any
     * port; an HTTPS exemption only, never a same-origin one. A malformed entry
     * fails the build with an IllegalArgumentException.
     */
    var developmentHttpHosts: Set<String> = emptySet()

    /** Custom Ktor [HttpClientEngine] (e.g., for testing with MockEngine). */
    var engine: HttpClientEngine? = null

    /** Pre-configured Ktor [HttpClient] to use instead of creating one internally. */
    var httpClient: HttpClient? = null

    /**
     * The app's request executor (basecamp-sdk SPEC.md §13 "Request
     * Executor"): every API request goes to it, once per call (per page of a
     * walk), and the SDK's auth, retry and redirect policy step aside. No token
     * is needed, and an auth strategy set beside it is never called. Cannot be
     * combined with [httpClient], [engine] or [enableCache], which belong to
     * the SDK's own stack ([DefaultExecutor]).
     */
    var executor: RequestExecutor? = null

    /**
     * The Ktor engine an upload's storage PUT runs on, only when set: by
     * default the SDK sends that PUT on a client of its own, over the
     * classpath's engine and never over [engine], [httpClient] or [executor],
     * so no interceptor, cookie jar, credential or redirect setting of the
     * app's reaches it. Set one to opt in to your own (a test's MockEngine,
     * say); the SDK wraps it in a client of its own, with no plugins and no
     * redirect following, but an engine's own configuration (an OkHttp
     * engine's `preconfigured` client and its interceptors) still applies, and
     * must add no credential and follow no redirect. Never closed by the SDK.
     */
    var storageEngine: HttpClientEngine? = null

    /** Set a static access token. */
    fun accessToken(token: String) {
        tokenProvider = StaticTokenProvider(token)
    }

    /** Set a dynamic access token provider. */
    fun accessToken(provider: suspend () -> String) {
        tokenProvider = TokenProvider { provider() }
    }

    /** Set a custom authentication strategy. */
    fun auth(strategy: AuthStrategy) {
        authStrategy = strategy
    }

    internal fun build(): FizzyClient {
        require(tokenProvider == null || authStrategy == null) {
            "Cannot set both accessToken and auth. Use one or the other."
        }
        require(httpClient == null || engine == null) {
            "Cannot set both httpClient and engine. Use one or the other."
        }

        if (executor != null) {
            // These configure the SDK's own stack, which an app executor
            // replaces: refused rather than silently ignored.
            val conflicts = listOfNotNull(
                "httpClient".takeIf { httpClient != null },
                "engine".takeIf { engine != null },
                "enableCache".takeIf { enableCache },
            )
            if (conflicts.isNotEmpty()) {
                throw FizzyException.Usage(
                    "An app request executor cannot be combined with ${conflicts.joinToString(", ")}: " +
                        "those configure the SDK's own stack. Configure them on DefaultExecutor, or in your executor."
                )
            }
        }

        val resolvedAuth = authStrategy
            ?: tokenProvider?.let { BearerAuth(it) }
            ?: if (executor != null) ExecutorOwnsAuth else throw IllegalArgumentException(
                "Authentication must be configured. Use accessToken(\"token\") or auth(strategy)."
            )

        val config = FizzyConfig(
            baseUrl = baseUrl,
            userAgent = userAgent,
            enableCache = enableCache,
            enableRetry = enableRetry,
            maxRetries = maxRetries,
            developmentHttpHosts = developmentHttpHosts,
        )

        requireBaseUrlHost(baseUrl)

        // Validate HTTPS (allow localhost and the listed development hosts)
        if (!permitsCleartext(baseUrl, config.normalizedDevelopmentHttpHosts)) {
            val parsed = Url(baseUrl)
            require(parsed.protocol == URLProtocol.HTTPS) {
                "Base URL must use HTTPS: ${displayOrigin(baseUrl)}"
            }
        }

        return FizzyClient(resolvedAuth, config, hooks, engine, httpClient, executor, storageEngine)
    }
}

/**
 * The auth strategy of a client whose app executor authenticates. The SDK
 * never calls it there: reaching it is an SDK bug, said loudly.
 */
private object ExecutorOwnsAuth : AuthStrategy {
    override suspend fun authenticate(request: io.ktor.client.request.HttpRequestBuilder) {
        error("The app request executor authenticates; the SDK does not")
    }
}

/**
 * Returns true if the URL points to localhost (for dev/test): `localhost`, a
 * `.localhost` name (RFC 6761), `127.0.0.1` or `::1`. The base URL's HTTPS
 * check, the URL resolver's `origins` check and an upload's storage URL
 * check all read it.
 */
internal fun isLocalhost(url: String): Boolean {
    // The host Ktor will send to, so userinfo, a fragment or a query can't pose as it.
    // Absolute only: Ktor reads a string with no scheme as a path on localhost.
    val parsed = parseAbsoluteUrl(url) ?: return false
    if (parsed.user != null || parsed.password != null) return false
    val host = parsed.host.lowercase()
    return host == "localhost" || host.endsWith(".localhost") || host == "127.0.0.1" || host == "::1" || host == "[::1]"
}

/**
 * Refuses a base URL whose host Ktor would invent. Ktor's `Url` reads a
 * missing or blank host (`https://:443`, `https://@`, `https:// `) as
 * `localhost`, so every request, with its credential, would go there; the raw
 * text is checked, since the parsed URL can't tell. Whitespace or a control
 * character anywhere in the authority is refused, and a URL Ktor reads as a
 * localhost host must name that host in its text. Ported from the generated
 * SDKs' `Security.requireValidBaseUrl` (basecamp/sdk seed).
 *
 * @throws IllegalArgumentException as every other builder configuration failure
 *   does. Its message never quotes the URL, which can carry a password or a
 *   signed query.
 */
internal fun requireBaseUrlHost(baseUrl: String) {
    val authority = baseUrl.substringAfter("://", "").let { rest ->
        rest.substring(0, rest.indexOfAny(charArrayOf('/', '?', '#')).let { if (it < 0) rest.length else it })
    }
    require(authority.none { it.isWhitespace() || it.isISOControl() }) {
        "Base URL must not contain whitespace or control characters in its host"
    }
    val parsedHost = try {
        Url(baseUrl).host.lowercase()
    } catch (_: Exception) {
        // Never chained: the parser's error quotes the whole URL.
        throw IllegalArgumentException("Base URL could not be parsed")
    }
    val localHosts = setOf("localhost", "127.0.0.1", "::1", "[::1]")
    require(parsedHost !in localHosts || rawHost(baseUrl).lowercase() in localHosts) {
        "Base URL must name its host"
    }
}

/**
 * Validates one [FizzyConfig.developmentHttpHosts] entry and returns it
 * lowercased. An entry is a bare host: no scheme, port, path, query, fragment,
 * userinfo or wildcard, and not empty. It must also round-trip through
 * [parseAbsoluteUrl] (the transport's own parser) as exactly that host, so an
 * entry can never name a host the client would not dial. IPv6 literals are not
 * accepted (a bracketed host carries a ':', which reads as a port here).
 *
 * @throws IllegalArgumentException on a malformed entry, as every other
 *   builder configuration failure does.
 */
internal fun normalizeDevelopmentHttpHost(entry: String): String {
    val h = entry.lowercase()
    val malformed = h.isEmpty() ||
        h.any { it <= ' ' || it == '\u007f' || it in "/\\:@*?#%[]" } ||
        parseAbsoluteUrl("http://$h/")?.host?.lowercase() != h
    require(!malformed) {
        "developmentHttpHosts entry must be a bare host (no scheme, port, path, userinfo or wildcard): \"$entry\""
    }
    return h
}

/**
 * True when [url] may use plain http under a client's configuration: a
 * localhost URL ([isLocalhost]), or an http(s) URL whose parsed host is one of
 * [devHosts] (lowercased entries, [normalizeDevelopmentHttpHost]) by exact,
 * case-insensitive match, on any port. A SCHEME exemption only, never an origin
 * waiver: every same-origin guard ([isSameOrigin], the redirect and executor
 * origin checks) compares origins exactly and does not consult [devHosts], so a
 * listed host is reached with credentials only as the base URL's own origin.
 */
internal fun permitsCleartext(url: String, devHosts: Set<String>): Boolean {
    if (isLocalhost(url)) return true
    if (devHosts.isEmpty()) return false
    val parsed = parseAbsoluteUrl(url) ?: return false
    return parsed.protocol.name.lowercase() in setOf("http", "https") && parsed.host.lowercase() in devHosts
}

/**
 * Creates a [FizzyClient] using the builder DSL.
 *
 * ```kotlin
 * val client = FizzyClient {
 *     accessToken("your-token")
 *     userAgent = "my-app/1.0"
 * }
 *
 * val account = client.forAccount("12345")
 * val cards = account.cards.list(boardId)
 * ```
 */
fun FizzyClient(block: FizzyClientBuilder.() -> Unit): FizzyClient =
    FizzyClientBuilder().apply(block).build()

/**
 * Root client for the Fizzy API.
 *
 * Holds shared resources (HTTP client, token provider, hooks) and creates
 * [AccountClient] instances for specific Fizzy accounts via [forAccount].
 *
 * Thread-safe after construction.
 */
class FizzyClient internal constructor(
    internal val authStrategy: AuthStrategy,
    internal val config: FizzyConfig,
    internal val hooks: FizzyHooks,
    engine: HttpClientEngine?,
    externalHttpClient: HttpClient?,
    /** The app's executor, or null for the SDK's own stack. */
    executor: RequestExecutor? = null,
    /** The caller's opted-in engine for the upload storage PUT, or null for the SDK's own. */
    private val storageEngine: HttpClientEngine? = null,
) {
    /** Whether the SDK created (and therefore owns) the underlying HttpClient. */
    private val ownsHttpClient = externalHttpClient == null

    internal val json: Json = Json {
        ignoreUnknownKeys = true
        isLenient = true
        coerceInputValues = true
    }

    internal val httpClient: FizzyHttpClient = FizzyHttpClient(
        // A caller's own client is re-wrapped with redirect following off, as the
        // SDK's own is: FizzyHttpClient follows redirects itself, on the API origin
        // only. The wrapper shares the caller's engine, which stays theirs to close.
        // Under an app executor nothing is sent here: the client only
        // materializes the executor's responses.
        httpClient = if (executor != null) materializerClient() else externalHttpClient?.let(::wrapCallersClient) ?: if (engine != null) {
            HttpClient(engine) { configureClient() }
        } else {
            defaultHttpClient { configureClient() }
        },
        authStrategy = authStrategy,
        config = config,
        hooks = hooks,
        json = json,
        requestTimeoutMillis = if (externalHttpClient == null && executor == null) config.timeout.inWholeMilliseconds else null,
        executor = executor,
        // The SDK's ETag store (basecamp-sdk SPEC §17), for its own stack only:
        // enableCache beside an executor is refused by the builder.
        etagCache = if (config.enableCache && executor == null) ETagCache() else null,
    )

    /**
     * The caller's [HttpClient] with Ktor's redirect following off. followRedirects
     * = false stops only Ktor's default HttpRedirect; one the caller install()ed
     * survives config{}, and would follow a redirect off the origin carrying a
     * Cookie or any header but Authorization, so such a client is refused.
     */
    private fun wrapCallersClient(external: HttpClient): HttpClient =
        external.config { followRedirects = false }.also { wrapper ->
            if (wrapper.pluginOrNull(HttpRedirect) != null) {
                releaseCallersWrapper(wrapper)
                throw IllegalArgumentException(
                    "The httpClient installs HttpRedirect, which follows redirects off the Fizzy origin " +
                        "with the request's credentials. Build it without install(HttpRedirect): " +
                        "FizzyClient follows redirects on the Fizzy origin itself."
                )
            }
        }

    /**
     * Ends the wrapper around a caller's client as much of HttpClient.close() as is
     * safe on a client the caller owns: its own job, which is a child of their
     * engine's and, when config{} carried their engine ownership, holds a reference
     * on that engine until it ends. Not its plugins: config{} re-ran the caller's
     * installers, so an instance can hold their objects (HttpCookies.close() closes
     * the CookiesStorage they configured). Only over an [HttpClientEngineBase],
     * whose reference count keeps their engine open past the wrapper; over any
     * other engine an owning wrapper's job would close the engine as it ends, so
     * that wrapper is left open.
     */
    private fun releaseCallersWrapper(wrapper: HttpClient) {
        if (wrapper.engine is HttpClientEngineBase) {
            (wrapper.coroutineContext[Job] as? CompletableJob)?.complete()
        }
    }

    /**
     * Refuses an upload whose storage PUT could not be sent, before anything is
     * staged: without an opted-in [FizzyClientBuilder.storageEngine] the PUT
     * runs on the classpath's engine, and there may be none.
     */
    internal fun requireStorageTransport() {
        if (storageEngine == null && !defaultEngineAvailable()) throw FizzyException.Usage(NO_ENGINE_UPLOAD_MESSAGE)
    }

    /**
     * The storage PUT's own client: the classpath's engine, built on first use
     * and closed by [close]. Never the API's client, engine or executor: the
     * PUT's URL is the storage service's, and its credential is the URL.
     */
    private val storageClientDelegate = lazy {
        requireStorageTransport()
        defaultHttpClient { configureStorageClient() }
    }

    /**
     * Runs [block] on the upload storage hop's client, with no plugin (an auth
     * plugin, a cookie jar, default headers would add their credential), no
     * redirect following, and no transformers (no Accept-Charset): the SDK's
     * own over the classpath's engine, whatever the API calls run on, or a
     * client built for the upload over the caller's opted-in
     * [FizzyClientBuilder.storageEngine] and released after, leaving that
     * engine open.
     */
    internal suspend fun <T> withStorageClient(block: suspend (HttpClient) -> T): T {
        val engine = storageEngine ?: return block(storageClientDelegate.value)
        val client = HttpClient(engine) { configureStorageClient() }
        try {
            return block(client)
        } finally {
            client.close()
        }
    }

    /**
     * The storage hop's bounds: these constants, shortened only by a test or
     * the conformance runner (testing.setStorageStallTimeoutForConformance).
     */
    internal var storageBounds: StorageBounds = StorageBounds()

    /**
     * The dial bounded by [STORAGE_CONNECT_TIMEOUT], whatever the API's
     * timeout, and no other timeout of the engine's: no whole-request budget,
     * so a large file takes as long as it takes to send, and no socket
     * timeout, which CIO runs as a read-idle timer for the whole upload (no
     * byte comes back until the file is sent), so it capped every upload. A
     * stalled connection still fails, on the PUT's [StallWatchdog].
     * HttpTimeout stays installed with no request timeout: that is what turns
     * off CIO's own 15 s one.
     */
    private fun HttpClientConfig<*>.configureStorageClient() {
        expectSuccess = false
        followRedirects = false
        useDefaultTransformers = false
        install(HttpTimeout) {
            connectTimeoutMillis = STORAGE_CONNECT_TIMEOUT.inWholeMilliseconds
            socketTimeoutMillis = HttpTimeoutConfig.INFINITE_TIMEOUT_MS
        }
    }

    private fun HttpClientConfig<*>.configureClient() {
        expectSuccess = false
        // FizzyHttpClient follows redirects itself, on the API origin only: Ktor's
        // HttpRedirect strips only Authorization when a hop leaves the origin.
        followRedirects = false
        install(HttpTimeout) {
            requestTimeoutMillis = config.timeout.inWholeMilliseconds
            connectTimeoutMillis = config.timeout.inWholeMilliseconds
            socketTimeoutMillis = config.timeout.inWholeMilliseconds
        }
    }

    /**
     * Creates an [AccountClient] bound to the given Fizzy account.
     *
     * The returned client shares this parent's HTTP transport, token provider,
     * and hooks. Creating multiple AccountClients is lightweight.
     *
     * @param accountId Account ID (found in your Fizzy URL), escaped as one
     *   path segment in every request path.
     * @throws IllegalArgumentException when [accountId] is blank, "." or "..",
     *   none of which can be one path segment.
     */
    fun forAccount(accountId: String): AccountClient {
        require(accountId.isNotBlank()) { "Account ID must not be blank" }
        // Escaped as one path segment in every request; "." and ".." cannot be one,
        // nor can a string with a lone surrogate, which has no UTF-8 spelling.
        require(isPathSegmentValue(accountId)) { "Account ID must be one path segment: not \".\" or \"..\", in well-formed Unicode" }
        return AccountClient(this, accountId)
    }

    /** Whether an observe's cache pass has anything to read: an app executor, or the SDK's ETag store. */
    private val hasCache: Boolean get() = httpClient.executor != null || httpClient.hasStore

    /**
     * Reads with the cached value first, then the fresh one (basecamp-sdk
     * SPEC.md §13 "Reactive reads"): a cold [Flow] that, when the client has
     * an app executor or the SDK's ETag store ([FizzyClientBuilder.enableCache]),
     * runs [read] once under [CachePolicy.CacheOnly] and emits what it returns
     * ([ObservedSource.Cache]). The store answers that pass without sending
     * anything; an executor sees the policy in the options and `Cache-Control:
     * only-if-cached`. Then it runs [read] under [CachePolicy.NetworkOnly]
     * (`Cache-Control: no-cache`: to the origin, the answer stored for the next
     * cache pass) and emits that ([ObservedSource.Network]), with
     * [Observed.notModified] true when every GET of that pass was a
     * revalidation: a 304 the store answered, or an app executor's 2xx with
     * [ExecutorResponse.notModified] set (SPEC §13 "Revalidated responses"). A
     * cache pass that fails (a cache miss, a timeout the read set itself,
     * anything else) emits nothing; a network pass that fails ends the flow
     * with its error, after any cache emission. Only the collector's own
     * cancellation ends the flow from the cache pass.
     *
     * With neither an executor nor the store there is no cache pass: nothing
     * local can answer, and an `only-if-cached` sent to the origin could come
     * back fresh and be labelled cache. One emission, then.
     *
     * [read] is any read (a generated operation, a page read, a composite)
     * given the options to pass on: [options] with the policy replaced. It must
     * pass them to every call it makes: a read that drops them sends its cache
     * pass over the network, so don't observe one.
     *
     * ```kotlin
     * client.observe { options -> account.boards.list(requestOptions = options) }
     *     .collect { show(it.value) }
     * ```
     *
     * Cancelling the collector cancels the request in flight.
     */
    fun <T> observe(
        options: RequestOptions = RequestOptions.Default,
        read: suspend (RequestOptions) -> T,
    ): Flow<Observed<T>> = flow {
        if (hasCache) {
            val cached: Observed<T>? = try {
                Observed(read(options.with(CachePolicy.Key, CachePolicy.CacheOnly)), ObservedSource.Cache)
            } catch (_: Throwable) {
                cacheFailed()
            }
            if (cached != null) emit(cached)
        }
        // networkOnly, not default (SPEC §13 step 2): the pass exists for the
        // origin's answer, stored for the next observe's cache pass.
        val recorder = ObserveRecorder()
        // runCatching inside: a failure crossing withContext can come back as a
        // stack-trace-recovered copy, and the flow ends with the read's own
        // instance (an app executor's error included, SPEC §13).
        val fresh = withContext(recorder) { runCatching { read(options.with(CachePolicy.Key, CachePolicy.NetworkOnly)) } }
            .getOrThrow()
        emit(Observed(fresh, ObservedSource.Network, recorder.notModified))
    }

    /**
     * [observe] for a paginated list read one page at a time (basecamp-sdk
     * SPEC.md §13 "Reactive reads", observePages): [readPage] is a page
     * sibling (SPEC §8) given a continuation (null for the first page) and the
     * options to pass on.
     *
     * When the client has an app executor or the ETag store, a cache pass
     * reads the first page under [CachePolicy.CacheOnly], then each next page
     * from its continuation, stopping at the first cache miss or other
     * failure; if at least one page hit, it emits them ([ObservedSource.Cache],
     * [ObservedPages.complete] when the last hit had no next page). Unlike
     * [observe] over a whole walk, a miss on page 2 keeps page 1. Then a
     * network pass walks from the first page under [CachePolicy.NetworkOnly]
     * and emits every page ([ObservedSource.Network], [ObservedPages.complete]
     * when the last page read had no next page, so not when `maxPages` stopped
     * it; [ObservedPages.notModified] by [observe]'s rule over the walk); a
     * failure there ends the flow with its error, after any cache emission.
     * With neither there is only the network pass. Each pass reads at most the
     * client's `maxPages` pages (at least one).
     *
     * ```kotlin
     * client.observePages { continuation, options ->
     *     account.cards.listPage(continuation = continuation, requestOptions = options)
     * }.collect { show(it.pages.flatMap { page -> page.items }) }
     * ```
     *
     * Cancelling the collector cancels the read in flight.
     */
    fun <T> observePages(
        options: RequestOptions = RequestOptions.Default,
        readPage: suspend (continuation: String?, options: RequestOptions) -> Page<T>,
    ): Flow<ObservedPages<T>> = flow {
        val maxPages = config.maxPages.coerceAtLeast(1)
        if (hasCache) {
            val cacheOnly = options.with(CachePolicy.Key, CachePolicy.CacheOnly)
            val hits = mutableListOf<Page<T>>()
            var continuation: String? = null
            while (hits.size < maxPages && (hits.isEmpty() || continuation != null)) {
                // A page read that returned (or caught its cancellation and
                // returned a fallback) as the collector was cancelled: read no
                // further page.
                currentCoroutineContext().ensureActive()
                val page = try {
                    readPage(continuation, cacheOnly)
                } catch (_: Throwable) {
                    cacheFailed()
                } ?: break
                hits.add(page)
                continuation = page.next
            }
            if (hits.isNotEmpty()) emit(ObservedPages(hits.toList(), ObservedSource.Cache, complete = hits.last().next == null))
        }
        val networkOnly = options.with(CachePolicy.Key, CachePolicy.NetworkOnly)
        val recorder = ObserveRecorder()
        // runCatching inside, as in observe: the walk's own failure instance.
        val pages = withContext(recorder) {
            runCatching {
                val walked = mutableListOf<Page<T>>()
                var continuation: String? = null
                while (walked.size < maxPages && (walked.isEmpty() || continuation != null)) {
                    currentCoroutineContext().ensureActive()
                    val page = readPage(continuation, networkOnly)
                    walked.add(page)
                    continuation = page.next
                }
                walked.toList()
            }
        }.getOrThrow()
        emit(
            ObservedPages(
                pages, ObservedSource.Network,
                complete = pages.last().next == null, notModified = recorder.notModified,
            ),
        )
    }

    /**
     * A cache pass's failure: nothing to emit, unless the collector itself was
     * cancelled, which ends the flow. Any [Throwable] the read throws counts,
     * not only an [Exception]: an app executor's error passes as itself (a
     * selectively implemented executor's `NotImplementedError` for
     * [CachePolicy.CacheOnly]), and it must not cost the network pass. A
     * [kotlinx.coroutines.CancellationException] from inside the read (a
     * `withTimeout` around it, an executor's own) with the collector still
     * active is a cache error like any other.
     */
    private suspend fun cacheFailed(): Nothing? {
        currentCoroutineContext().ensureActive()
        return null
    }

    /**
     * Shuts down the underlying HTTP client, if the SDK created it.
     * If a caller-provided [HttpClient] was passed to the builder, the SDK
     * does not close it -- the caller retains ownership -- but ends the
     * FizzyClient's own hold on it, so this FizzyClient cannot be used after.
     */
    fun close() {
        httpClient.closeStore()
        if (storageClientDelegate.isInitialized()) storageClientDelegate.value.close()
        // Not close() on the wrapper around a caller's client: Ktor's config{}
        // carries the original's engine ownership and plugin configuration.
        if (ownsHttpClient) {
            httpClient.httpClient.close()
        } else {
            releaseCallersWrapper(httpClient.httpClient)
        }
    }
}

/**
 * Account-scoped client for the Fizzy API.
 *
 * All service accessors are available as properties. Services are lazily
 * initialized and cached for the lifetime of this client.
 *
 * ```kotlin
 * val account = client.forAccount("12345")
 * val cards = account.cards.list(boardId)
 * val card = account.cards.get(cardNumber = 42)
 * ```
 *
 * **Extensibility**: External modules can add services via Kotlin extension
 * properties using the [service] function:
 * ```kotlin
 * val AccountClient.customService: CustomService
 *     get() = service("custom") { CustomService(this) }
 * ```
 */
class AccountClient internal constructor(
    val parent: FizzyClient,
    val accountId: String,
) {
    @PublishedApi
    internal val serviceCache: MutableMap<String, Any> = createServiceCache()

    internal val httpClient: FizzyHttpClient get() = parent.httpClient

    /**
     * Gets or creates a cached service instance.
     *
     * This is the extension point for external modules to add services
     * without subclassing AccountClient.
     */
    inline fun <reified T : Any> service(key: String, crossinline factory: () -> T): T =
        @Suppress("UNCHECKED_CAST")
        (serviceCache.getOrPut(key) { factory() } as T)

    /**
     * Resolves a Fizzy URL from outside the program (a pasted card link, a
     * notification's target, a `url` in a response) to the modeled read it
     * addresses, offline, by spec/url-resolution.md: a [ResolvedUrl.Resource]
     * naming the [ResourceKind] and the read's ids, or why it addresses none.
     * It sends nothing and never guesses from a path's shape.
     *
     * URLs on the base URL's origin resolve, and on every origin of its family
     * (`https://app.fizzy.do` and `https://fizzy.do`, for a client on either).
     * [origins] adds others, a staging or development Fizzy: each a scheme and
     * authority with no path, https unless its host is localhost (`localhost`,
     * a `.localhost` name, `127.0.0.1`).
     *
     * @throws FizzyException.Usage for a malformed [origins] entry, before [url]
     *   is read. Every outcome for [url] itself is a value.
     */
    @JvmOverloads
    fun resolveUrl(url: String, origins: List<String> = emptyList()): ResolvedUrl =
        resolveFizzyUrl(url, origins, parent.config.baseUrl, accountId)
}
