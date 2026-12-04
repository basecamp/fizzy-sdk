package com.basecamp.fizzy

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
 * Validates that two URLs share the same origin (scheme + host + port).
 * Used to prevent SSRF via poisoned Link headers.
 */
internal fun isSameOrigin(url1: String, url2: String): Boolean {
    val origin1 = extractOrigin(url1) ?: return false
    val origin2 = extractOrigin(url2) ?: return false
    return origin1 == origin2
}

/** Extracts scheme://host:port from a URL string. */
private fun extractOrigin(url: String): String? {
    val schemeEnd = url.indexOf("://")
    if (schemeEnd < 0) return null
    val afterScheme = schemeEnd + 3
    // Find end of authority (host:port) -- next / or end of string
    val pathStart = url.indexOf('/', afterScheme)
    val authority = if (pathStart < 0) url.substring(afterScheme) else url.substring(afterScheme, pathStart)
    return url.substring(0, schemeEnd) + "://" + authority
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
