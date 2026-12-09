package com.basecamp.fizzy

import kotlin.time.Duration
import kotlin.time.Duration.Companion.seconds

/**
 * Configuration for a [FizzyClient].
 *
 * Use the builder DSL via [FizzyClient] factory function rather than
 * constructing this directly.
 */
data class FizzyConfig(
    /** Base URL for the Fizzy API. */
    val baseUrl: String = DEFAULT_BASE_URL,
    /** User-Agent header value. */
    val userAgent: String = DEFAULT_USER_AGENT,
    /** Enable ETag-based HTTP caching. */
    val enableCache: Boolean = false,
    /** Enable automatic retry on 429/503 with exponential backoff. */
    val enableRetry: Boolean = true,
    /** Request timeout. */
    val timeout: Duration = 30.seconds,
    /**
     * Total attempts per retryable request, the first one included. Floored at
     * one, and a ceiling on each operation's own retry budget.
     */
    val maxRetries: Int = DEFAULT_MAX_RETRIES,
    /** Maximum pages to follow for pagination (safety cap). */
    val maxPages: Int = DEFAULT_MAX_PAGES,
    /** Base delay for exponential backoff. */
    val baseRetryDelay: Duration = 1.seconds,
    /**
     * Hosts allowed to use plain http, for a development Fizzy reached over a
     * LAN or self-hosted name (e.g. `fizzy.10.0.1.1.nip.io`) that no localhost
     * form covers. Set it only in debug builds. Each entry is a bare host (no
     * scheme, port, path, userinfo or wildcard), matched exactly and
     * case-insensitively against the host the URL parser yields, on any port;
     * listing a host does not admit its subdomains. It exempts those hosts from
     * the HTTPS requirement only, never from a same-origin check: the
     * credential, pagination, page continuations and redirects stay on the base
     * URL's origin. The SDK's side of Android's network_security_config
     * `cleartextTrafficPermitted` domains (Apple ATS `NSExceptionDomains`).
     * Code-only: never read from the environment or a config file.
     *
     * @throws IllegalArgumentException on a malformed entry, as the client
     *   builder's other configuration failures do.
     */
    val developmentHttpHosts: Set<String> = emptySet(),
) {
    /** [developmentHttpHosts], validated and lowercased. */
    internal val normalizedDevelopmentHttpHosts: Set<String> =
        developmentHttpHosts.mapTo(LinkedHashSet()) { normalizeDevelopmentHttpHost(it) }

    companion object {
        const val VERSION = "0.4.1"
        const val API_VERSION = "2026-03-01"
        const val DEFAULT_BASE_URL = "https://app.fizzy.do"
        const val DEFAULT_USER_AGENT = "fizzy-sdk-kotlin/$VERSION (api:$API_VERSION)"
        const val DEFAULT_MAX_RETRIES = 3
        const val DEFAULT_MAX_PAGES = 10_000
    }
}
