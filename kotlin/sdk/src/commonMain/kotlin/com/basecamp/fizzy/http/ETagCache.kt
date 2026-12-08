package com.basecamp.fizzy.http

/**
 * The SDK's in-memory ETag store (basecamp-sdk SPEC §17 "ETag Caching"), used
 * by the default stack's GETs when the client is built with `enableCache`.
 *
 * Entries are keyed by [Key]: the URL and every header the client's auth
 * strategy set on the request as the SDK builds it (`Authorization`,
 * CookieAuth's `Cookie`, or a custom strategy's own), each by name and value,
 * so two identities the strategy tells apart never share an entry. A
 * credential added below the SDK — an app's Ktor plugin (HttpCookies, say),
 * its engine, or an executor wrapper — is not in the key: the SDK never sees
 * it (basecamp-sdk SPEC §17 "Cache Key"). An entry keeps the response's
 * `Link`, `X-Total-Count` and URL with its body, so a walk answered from the
 * store resolves its pages as the network walk would; a redirected answer is
 * never stored.
 *
 * Bounded to [maxEntries], evicting the oldest-inserted entry (FIFO).
 * Thread-safe via synchronized access.
 */
internal class ETagCache(private val maxEntries: Int = MAX_CACHE_ENTRIES) {
    // Insertion-ordered: the first key is the oldest.
    private val entries = LinkedHashMap<Key, Entry>()

    /**
     * What an entry is stored under. Never logged or rendered: [toString]
     * names nothing, since the credentials are in it.
     */
    class Key(val url: String, credentials: List<Pair<String, String>>) {
        // Names folded to lower case and sorted, so the order a strategy set
        // headers in is not identity; a header's repeated values keep their
        // order (a stable sort by name), since that order can be meaning.
        private val credentials: List<Pair<String, String>> =
            credentials.map { (name, value) -> name.lowercase() to value }.sortedBy { it.first }

        override fun equals(other: Any?): Boolean =
            other is Key && other.url == url && other.credentials == credentials

        override fun hashCode(): Int = 31 * url.hashCode() + credentials.hashCode()

        override fun toString(): String = "ETagCache.Key"
    }

    /**
     * One stored response, read and written as one value, so a reader never
     * pairs one response's body with another's continuation. Compared by
     * identity: every store is a new instance.
     */
    class Entry(
        val etag: String,
        val body: ByteArray,
        /** The response's `Link`, or null. */
        val link: String?,
        /** The response's `X-Total-Count`, or null. */
        val totalCount: String?,
        /** The URL that answered (after redirects), which a walk resolves the page's relative links against. */
        val url: String,
    )

    @Synchronized
    fun get(key: Key): Entry? = entries[key]

    @Synchronized
    fun put(key: Key, entry: Entry) {
        // Re-inserted at the end: a replaced entry is the newest.
        entries.remove(key)
        if (entries.size >= maxEntries) {
            entries.keys.firstOrNull()?.let { entries.remove(it) }
        }
        entries[key] = entry
    }

    /**
     * Stores [merged] over [snapshot], the entry a 304 revalidated, only while
     * [snapshot] is still the one stored: a 200 or 304 stored since is newer
     * than this 304 and keeps its place.
     */
    @Synchronized
    fun revalidate(key: Key, snapshot: Entry, merged: Entry) {
        if (entries[key] === snapshot) entries[key] = merged
    }

    @Synchronized
    fun remove(key: Key) {
        entries.remove(key)
    }

    @Synchronized
    fun clear() {
        entries.clear()
    }

    @Synchronized
    fun size(): Int = entries.size

    companion object {
        /** basecamp-sdk SPEC §17 "Constants". */
        const val MAX_CACHE_ENTRIES = 1000

        /** Statuses that remove the entry: it is no longer the caller's to read (basecamp-sdk SPEC §13, §17). */
        val EVICTING_STATUSES = setOf(401, 403, 404, 410)
    }
}
