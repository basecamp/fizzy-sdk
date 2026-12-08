package com.basecamp.fizzy

import com.basecamp.fizzy.http.ETagCache
import com.basecamp.fizzy.http.FizzyHttpClient
import com.basecamp.fizzy.http.defaultHttpClient
import com.basecamp.fizzy.http.materializerClient
import io.ktor.client.*
import io.ktor.client.engine.*
import io.ktor.client.plugins.HttpRedirect
import io.ktor.client.plugins.HttpTimeout
import io.ktor.client.plugins.pluginOrNull
import io.ktor.http.*
import kotlin.jvm.JvmOverloads
import kotlinx.coroutines.CompletableJob
import kotlinx.coroutines.Job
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
        )

        // Validate HTTPS (allow localhost for testing)
        if (!isLocalhost(baseUrl)) {
            val parsed = Url(baseUrl)
            require(parsed.protocol == URLProtocol.HTTPS) {
                "Base URL must use HTTPS: $baseUrl"
            }
        }

        return FizzyClient(resolvedAuth, config, hooks, engine, httpClient, executor)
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
 * check and the URL resolver's `origins` check both read it.
 */
internal fun isLocalhost(url: String): Boolean {
    // The host Ktor will send to, so userinfo, a fragment or a query can't pose as it.
    val parsed = runCatching { Url(url) }.getOrNull() ?: return false
    if (parsed.user != null || parsed.password != null) return false
    val host = parsed.host.lowercase()
    return host == "localhost" || host.endsWith(".localhost") || host == "127.0.0.1" || host == "::1" || host == "[::1]"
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
     * @param accountId Account ID (found in your Fizzy URL).
     */
    fun forAccount(accountId: String): AccountClient {
        require(accountId.isNotBlank()) { "Account ID must not be blank" }
        return AccountClient(this, accountId)
    }

    /**
     * Shuts down the underlying HTTP client, if the SDK created it.
     * If a caller-provided [HttpClient] was passed to the builder, the SDK
     * does not close it -- the caller retains ownership -- but ends the
     * FizzyClient's own hold on it, so this FizzyClient cannot be used after.
     */
    fun close() {
        httpClient.closeStore()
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
