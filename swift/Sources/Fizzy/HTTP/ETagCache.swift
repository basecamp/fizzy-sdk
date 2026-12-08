import Foundation

/// In-memory cache for ETag-based HTTP caching.
///
/// Entries are stored under a key the caller builds: `HTTPClient` keys each
/// by the URL and a hash of the request's credential (`HTTPClient.cacheKey`),
/// so two identities never share one.
///
/// Thread-safe via `NSLock`. Bounded to `maxEntries` to prevent unbounded growth.
/// When the cache is full, the oldest entry (by insertion order) is evicted (FIFO).
package final class ETagCache: Sendable {
    package static let defaultMaxEntries = 1000

    /// One cached response: its ETag, body, the body-describing headers
    /// (`Link`, `X-Total-Count`) and the URL it finally came from, which a
    /// stored relative `Link` resolves against (basecamp-sdk SPEC §13 "Cache
    /// Policy and Reactive Reads"). Always read and written together.
    package struct Entry: Sendable, Equatable {
        package let etag: String
        package let data: Data
        package let headers: [String: String]
        package let url: URL?

        package init(etag: String, data: Data, headers: [String: String] = [:], url: URL? = nil) {
            self.etag = etag
            self.data = data
            self.headers = headers
            self.url = url
        }
    }

    private let lock = NSLock()
    private let maxEntries: Int
    // Nonisolated(unsafe) because access is serialized by NSLock
    nonisolated(unsafe) private var entries: [String: Entry] = [:]
    nonisolated(unsafe) private var insertionOrder: [String] = []

    package init(maxEntries: Int = defaultMaxEntries) {
        self.maxEntries = maxEntries
    }

    /// Returns the cached ETag for a key, or nil if not cached.
    package func etag(for key: String) -> String? {
        lock.withLock {
            entries[key]?.etag
        }
    }

    /// Returns the cached response data for a key, or nil if not cached.
    package func data(for key: String) -> Data? {
        lock.withLock {
            entries[key]?.data
        }
    }

    /// Returns the whole cached entry for a key (ETag, body and headers as
    /// one snapshot), or nil if not cached.
    package func entry(for key: String) -> Entry? {
        lock.withLock {
            entries[key]
        }
    }

    /// Removes the entry for a key, if any: the origin refused the resource
    /// (basecamp-sdk SPEC §13 "Stale on error").
    package func remove(_ key: String) {
        lock.withLock {
            if entries.removeValue(forKey: key) != nil {
                insertionOrder.removeAll { $0 == key }
            }
        }
    }

    /// Revalidates `snapshot`, the entry a conditional GET sent the ETag of,
    /// on its 304: each of `headerNames` takes the 304's value when it sent
    /// one, else keeps the snapshot's; a non-empty ETag likewise, and the URL
    /// the 304 answered from. Returns the
    /// merge, which answers the request. A merge that changed anything is
    /// stored back, so a later 304 restores the latest continuation rather
    /// than the first 200's, but only over the snapshot itself: an entry a
    /// concurrent 200 or 304 stored since is newer than this 304 and keeps its
    /// place, even under the same ETag, so the whole entry is compared.
    ///
    /// - Parameter notModifiedValue: the 304's own value for a header name
    ///   (looked up case-insensitively by the caller), or nil.
    package func revalidate(
        key: String, snapshot: Entry, etag: String?, headerNames: [String],
        responseURL: URL? = nil, notModifiedValue: (String) -> String?
    ) -> Entry {
        var headers: [String: String] = [:]
        for name in headerNames {
            if let value = notModifiedValue(name) ?? snapshot.headers[name] {
                headers[name] = value
            }
        }
        let freshETag = etag.flatMap { $0.isEmpty ? nil : $0 }
        let merged = Entry(
            etag: freshETag ?? snapshot.etag, data: snapshot.data, headers: headers, url: responseURL ?? snapshot.url)
        if merged != snapshot {
            lock.withLock {
                if entries[key] == snapshot {
                    entries[key] = merged
                }
            }
        }
        return merged
    }

    /// Stores a response with its ETag under a key, plus any headers that
    /// describe the body (`Link`, `X-Total-Count`) so a 304 that omits them
    /// can still be read as the page it stands for, and the URL the response
    /// finally came from.
    package func store(
        key: String, data: Data, etag: String, headers: [String: String] = [:], responseURL: URL? = nil
    ) {
        lock.withLock {
            let isUpdate = entries[key] != nil

            // Remove existing entry from insertion order if updating
            if isUpdate {
                insertionOrder.removeAll { $0 == key }
            }

            // Evict oldest if at capacity (only needed for new entries)
            if !isUpdate, entries.count >= maxEntries, let oldest = insertionOrder.first {
                entries.removeValue(forKey: oldest)
                insertionOrder.removeFirst()
            }

            entries[key] = Entry(etag: etag, data: data, headers: headers, url: responseURL)
            insertionOrder.append(key)
        }
    }

    /// Removes all cached entries.
    package func removeAll() {
        lock.withLock {
            entries.removeAll()
            insertionOrder.removeAll()
        }
    }
}
