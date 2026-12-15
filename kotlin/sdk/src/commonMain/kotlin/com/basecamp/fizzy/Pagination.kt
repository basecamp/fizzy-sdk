package com.basecamp.fizzy

import io.ktor.http.Url

/**
 * Metadata about a paginated list response.
 *
 * Fizzy does not return X-Total-Count headers, so [truncated] indicates
 * whether more results exist beyond what was returned.
 */
data class ListMeta(
    /** True when results were truncated (by maxItems or page safety cap). */
    val truncated: Boolean,
)

/**
 * Options for controlling pagination behavior.
 */
data class PaginationOptions(
    /**
     * Maximum number of items to return across all pages.
     * When null or 0, all pages are fetched.
     */
    val maxItems: Int? = null,
)

/**
 * A list of results with pagination metadata.
 *
 * Delegates to `List<T>` so it's fully compatible with all collection operations
 * (`.forEach()`, `.map()`, `.size`, indexing, etc.). Additional metadata is
 * accessible via the [meta] property.
 *
 * ```kotlin
 * val cards = account.cards.list(boardId)
 * println("Got ${cards.size} cards (truncated: ${cards.meta.truncated})")
 * cards.forEach { println(it.title) }
 * ```
 */
class ListResult<T>(
    private val items: List<T>,
    /** Pagination metadata (truncation status). */
    val meta: ListMeta,
) : List<T> by items {

    override fun toString(): String = "ListResult(size=$size, meta=$meta)"

    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is ListResult<*>) return false
        return items == other.items && meta == other.meta
    }

    override fun hashCode(): Int = 31 * items.hashCode() + meta.hashCode()
}

/**
 * One page of a link-paginated list, as an operation's page sibling returns it
 * (README, "Single-page reads").
 *
 * Every walking list method (`list`, `listClosedCards`, ...) has a sibling
 * named with `Page` appended (`listPage`, `listClosedCardsPage`, ...) that
 * sends exactly one request and returns this. To read the following page, pass
 * [next] back to the same sibling as its `continuation`:
 *
 * ```kotlin
 * val first = account.boards.listPage()
 * first.forEach { println(it.name) }
 * val saved: String? = first.next          // persist as a plain string
 * if (saved != null) {
 *     val second = account.boards.listPage(continuation = saved)
 * }
 * ```
 *
 * A page is an immutable value (it copies the items it is given); iterating it
 * iterates its [items].
 */
class Page<T>(
    items: List<T>,
    /**
     * The continuation for the page after this one: the absolute URL of the
     * response's `Link: rel="next"` target, resolved against the URL the
     * response answered and already checked to be on the configured base URL's
     * origin.
     * Null on the last page.
     *
     * Treat it as opaque: persist it as a string and hand it back to the page
     * sibling of the operation that produced it. Its form may change.
     */
    val next: String?,
    /**
     * The `X-Total-Count` header as an integer, or null when the response did
     * not carry one. Fizzy sends none today.
     */
    val totalCount: Long?,
) : Iterable<T> {
    /**
     * This page's items, decoded exactly as the walking method decodes them.
     * A copy taken at construction, so changing the list passed in does not
     * change the page.
     */
    val items: List<T> = items.toList()

    /** True when a further page exists, i.e. [next] is not null. */
    val hasNext: Boolean get() = next != null

    override fun iterator(): Iterator<T> = items.iterator()

    override fun equals(other: Any?): Boolean =
        this === other ||
            (other is Page<*> && items == other.items && next == other.next && totalCount == other.totalCount)

    override fun hashCode(): Int = (31 * items.hashCode() + next.hashCode()) * 31 + totalCount.hashCode()

    override fun toString(): String = "Page(items=$items, next=$next, totalCount=$totalCount)"
}

/**
 * Parses an X-Total-Count header value for a [Page]: a non-negative decimal
 * integer (surrounding whitespace trimmed), or null when the header is absent
 * or anything else (a sign, a fraction, an overflow).
 */
internal fun parsePageTotalCount(value: String?): Long? =
    value?.trim()?.takeIf { it.isNotEmpty() && it.all { c -> c in '0'..'9' } }?.toLongOrNull()

/**
 * Extracts the `rel="next"` URL from a Link header.
 * Returns null if no next link exists.
 *
 * Example: `<https://fizzy.do/api/cards?page=2>; rel="next"` -> the URL
 */
internal fun parseNextLink(linkHeader: String?): String? {
    if (linkHeader.isNullOrBlank()) return null
    for (part in linkHeader.split(",")) {
        val trimmed = part.trim()
        if (trimmed.contains("""rel="next"""")) {
            val start = trimmed.indexOf('<')
            val end = trimmed.indexOf('>')
            if (start >= 0 && end > start) {
                return trimmed.substring(start + 1, end)
            }
        }
    }
    return null
}

/**
 * Joins every value of a response's `Link` header field into one list, as
 * RFC 9110 section 5.3 allows: a server (or a proxy) may send the links in
 * several `Link` fields, and `rel="next"` may sit in any of them.
 */
internal fun linkHeaderValue(headers: io.ktor.http.Headers): String? =
    headers.getAll("Link")?.takeIf { it.isNotEmpty() }?.joinToString(", ")

/**
 * Validates that two URLs share the same origin (scheme + host + port).
 * Used to prevent SSRF via poisoned Link headers and caller-held page
 * continuations.
 *
 * Both sides are parsed by Ktor's URL parser, the one the transport sends
 * with, and compared as origins: scheme and host case-insensitively, and the
 * effective port, so an explicit default port (`https://fizzy.do:443`) is
 * the same origin as none. Anything that is not an absolute URL with a scheme
 * and a host is never same-origin. Userinfo must match too (in practice: be
 * absent on both), so a URL that would carry credentials of its own is refused.
 */
internal fun isSameOrigin(url1: String, url2: String): Boolean {
    val origin1 = parseOrigin(url1) ?: return false
    val origin2 = parseOrigin(url2) ?: return false
    return origin1 == origin2
}

/** An absolute URL: a scheme, then `//` and a non-empty authority. */
private val ABSOLUTE_URL_PREFIX = Regex("^[A-Za-z][A-Za-z0-9+.-]*://[^/?#]")

/**
 * Parses [url] with Ktor's URL parser when it is an absolute URL with a scheme
 * and a host, else null. Ktor reads a relative or schemeless string as a URL
 * on `localhost`, so the explicit prefix check is what refuses those; it reads
 * an empty host in the authority (`https://:443/`, `http://@/`) as
 * `localhost` too, so the raw host is checked before the parser runs.
 */
internal fun parseAbsoluteUrl(url: String): Url? {
    if (!ABSOLUTE_URL_PREFIX.containsMatchIn(url)) return null
    if (rawHost(url).isEmpty()) return null
    val parsed = try {
        Url(url)
    } catch (_: Exception) {
        return null
    }
    return parsed.takeIf { it.host.isNotEmpty() }
}

/**
 * The host of [url]'s authority as written: the text between `://` and the
 * first `/`, `?` or `#`, less any userinfo up to the last `@` and any
 * trailing `:port`. A bracketed IPv6 host (`[::1]:8080`) keeps its brackets.
 */
internal fun rawHost(url: String): String {
    val rest = url.substringAfter("://")
    val end = rest.indexOfAny(charArrayOf('/', '?', '#')).let { if (it < 0) rest.length else it }
    val hostPort = rest.substring(0, end).substringAfterLast('@')
    return if (hostPort.startsWith("[")) {
        hostPort.substringBefore(']') + "]"
    } else {
        hostPort.substringBefore(':')
    }
}

private data class Origin(val scheme: String, val host: String, val port: Int, val user: String?, val password: String?)

private fun parseOrigin(url: String): Origin? {
    val parsed = parseAbsoluteUrl(url) ?: return null
    return Origin(
        scheme = parsed.protocol.name.lowercase(),
        host = parsed.host.lowercase(),
        port = parsed.port,
        user = parsed.user,
        password = parsed.password,
    )
}

/**
 * Parses the Retry-After header value.
 * Supports integer seconds format.
 * Returns null if the header is missing or cannot be parsed.
 */
internal fun parseRetryAfter(value: String?): Int? {
    if (value.isNullOrBlank()) return null
    val seconds = value.trim().toIntOrNull()
    return if (seconds != null && seconds > 0) seconds else null
}
