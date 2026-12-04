/**
 * In-memory ETag cache for the Fizzy SDK.
 *
 * Provides HTTP conditional request support using ETag/If-None-Match headers.
 * Entries are isolated by auth token hash to prevent cache poisoning across
 * different auth contexts.
 */

/**
 * The pagination headers a cache entry keeps beside its body, so a 304 that
 * omits them still yields the page's continuation and total count.
 */
export interface CachedPageHeaders {
  link?: string;
  totalCount?: string;
}

/**
 * One cached response: ETag, body and page headers, stored and read as a
 * single value so a reader never pairs one response's body with another's
 * headers.
 */
export interface CacheEntry {
  readonly etag: string;
  readonly body: string;
  readonly headers: Readonly<CachedPageHeaders>;
}

export interface ETagCacheOptions {
  /** Maximum number of cached responses (default: 1000) */
  maxEntries?: number;
  /** Maximum number of token hash entries (default: 100) */
  maxTokenHashes?: number;
}

/**
 * In-memory ETag cache with token-hash isolation.
 * Uses Map insertion-order iteration to approximate LRU eviction.
 */
export class ETagCache {
  private readonly cache = new Map<string, CacheEntry>();
  private readonly maxEntries: number;
  private readonly maxTokenHashes: number;
  private readonly hashTokenMap = new Map<string, string>();
  private readonly pendingHashes = new Map<string, Promise<string>>();

  constructor(options?: ETagCacheOptions) {
    this.maxEntries = options?.maxEntries ?? 1000;
    this.maxTokenHashes = options?.maxTokenHashes ?? 100;
  }

  /**
   * Get the stored ETag for a URL (if any).
   */
  getETag(cacheKey: string): string | undefined {
    return this.cache.get(cacheKey)?.etag;
  }

  /**
   * Get the stored response body for a URL (if any). Kept for existing
   * callers; the SDK itself reads whole entries with {@link get}.
   */
  getBody(cacheKey: string): string | undefined {
    return this.cache.get(cacheKey)?.body;
  }

  /**
   * Get the whole stored entry (ETag, body and page headers) for a URL, as
   * one snapshot.
   */
  get(cacheKey: string): CacheEntry | undefined {
    return this.cache.get(cacheKey);
  }

  /**
   * Store an ETag, response body and page headers as one entry.
   */
  set(cacheKey: string, etag: string, body: string, headers: CachedPageHeaders = {}): void {
    if (!this.cache.has(cacheKey)) this.evictOldest();
    this.cache.delete(cacheKey);
    this.cache.set(cacheKey, Object.freeze({ etag, body, headers: Object.freeze({ ...headers }) }));
  }

  /**
   * Store a 304's merge of `snapshot`, the entry its request revalidated:
   * the same body under `etag` and `headers`. Stored only when the merge
   * changed something, and only while `snapshot` is still the entry held
   * for the key, compared by identity (every {@link set} stores a new
   * object): an entry stored since is newer than this 304 and keeps its
   * place, even under the same ETag. Returns whether it stored.
   */
  revalidate(cacheKey: string, snapshot: CacheEntry, etag: string, headers: CachedPageHeaders): boolean {
    const unchanged =
      etag === snapshot.etag &&
      headers.link === snapshot.headers.link &&
      headers.totalCount === snapshot.headers.totalCount;
    if (unchanged || this.cache.get(cacheKey) !== snapshot) return false;
    this.set(cacheKey, etag, snapshot.body, headers);
    return true;
  }

  /**
   * Derive a cache key from URL and auth header.
   */
  async getCacheKey(url: string, authHeader: string | null): Promise<string> {
    const tokenHash = await this.getTokenHash(authHeader);
    return `${tokenHash}:${url}`;
  }

  /** Number of cached entries. */
  get size(): number {
    return this.cache.size;
  }

  /** Clear all cached entries. */
  clear(): void {
    this.cache.clear();
  }

  private async getTokenHash(authHeader: string | null): Promise<string> {
    if (!authHeader) return "";

    const cached = this.hashTokenMap.get(authHeader);
    if (cached) return cached;

    const pending = this.pendingHashes.get(authHeader);
    if (pending) return pending;

    const promise = (async () => {
      const data = new TextEncoder().encode(authHeader);
      const hashBuffer = await crypto.subtle.digest("SHA-256", data);
      const hashArray = new Uint8Array(hashBuffer);
      const hash = Array.from(hashArray.slice(0, 8))
        .map((b) => b.toString(16).padStart(2, "0"))
        .join("");
      this.evictOldestHash();
      this.hashTokenMap.set(authHeader, hash);
      return hash;
    })();

    this.pendingHashes.set(authHeader, promise);
    promise.finally(() => this.pendingHashes.delete(authHeader));

    return promise;
  }

  private evictOldest(): void {
    if (this.cache.size >= this.maxEntries) {
      const firstKey = this.cache.keys().next().value;
      if (firstKey) this.cache.delete(firstKey);
    }
  }

  private evictOldestHash(): void {
    if (this.hashTokenMap.size >= this.maxTokenHashes) {
      const firstKey = this.hashTokenMap.keys().next().value;
      if (firstKey) this.hashTokenMap.delete(firstKey);
    }
  }
}
