package fizzy

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
)

// Cache provides ETag-based HTTP caching.
//
// On disk, etags.json maps keys to validators and responses/<key>.body holds
// the bodies. The page headers a 304 may omit (Link, X-Total-Count) go in
// responses/<key>.headers with the validator they were stored with; headers
// whose validator is not the entry's are ignored, so they are never paired with
// another response's body. The Rust SDK's FileCache uses the same layout. All
// three files are read and written under one lock and returned as one
// CacheEntry snapshot.
type Cache struct {
	dir string
	mu  sync.RWMutex
}

// CacheEntry is one cached response: its validator, body, and the headers a
// page read needs that a 304 may omit.
type CacheEntry struct {
	ETag       string `json:"etag"`
	Body       []byte `json:"body"`
	Link       string `json:"link,omitempty"`
	TotalCount string `json:"total_count,omitempty"`
}

// storedHeaders is the JSON in responses/<key>.headers.
type storedHeaders struct {
	ETag       string `json:"etag"`
	Link       string `json:"link,omitempty"`
	TotalCount string `json:"total_count,omitempty"`
}

// NewCache creates a new cache with the given directory.
func NewCache(dir string) *Cache {
	return &Cache{dir: dir}
}

// Key generates a cache key for a URL, account, and token.
// The key includes a token hash to ensure different auth contexts don't share cache.
func (c *Cache) Key(url, accountID, token string) string {
	tokenHash := ""
	if token != "" {
		h := sha256.Sum256([]byte(token))
		tokenHash = hex.EncodeToString(h[:8])
	}

	input := url + ":" + accountID + ":" + tokenHash
	h := sha256.Sum256([]byte(input))
	return hex.EncodeToString(h[:])
}

func (c *Cache) etagsPath() string          { return filepath.Join(c.dir, "etags.json") }
func (c *Cache) bodyPath(key string) string { return filepath.Join(c.dir, "responses", key+".body") }
func (c *Cache) headersPath(key string) string {
	return filepath.Join(c.dir, "responses", key+".headers")
}

// readETags reads etags.json; the caller holds the lock.
func (c *Cache) readETags() map[string]string {
	etags := make(map[string]string)
	if data, err := os.ReadFile(c.etagsPath()); err == nil {
		_ = json.Unmarshal(data, &etags)
	}
	return etags
}

// writeETags replaces etags.json; the caller holds the write lock.
func (c *Cache) writeETags(etags map[string]string) error {
	data, err := json.MarshalIndent(etags, "", "  ")
	if err != nil {
		return err
	}
	return writeFileAtomic(c.etagsPath(), data)
}

// writeFileAtomic replaces path with data through a temporary file of its own
// in the same directory (os.CreateTemp: unique name, mode 0600), so two
// writers, in this process or another sharing the cache directory, never
// write into one temporary file, and a reader sees the old file or the new.
func writeFileAtomic(path string, data []byte) error {
	f, err := os.CreateTemp(filepath.Dir(path), filepath.Base(path)+".*.tmp")
	if err != nil {
		return err
	}
	tmp := f.Name()
	_, werr := f.Write(data)
	cerr := f.Close()
	if werr != nil || cerr != nil {
		_ = os.Remove(tmp)
		return errors.Join(werr, cerr)
	}
	if err := os.Rename(tmp, path); err != nil {
		_ = os.Remove(tmp)
		return err
	}
	return nil
}

// Get returns the cached entry for a key, or nil if there is none: the
// validator, body and matching page headers, read as one snapshot.
func (c *Cache) Get(key string) *CacheEntry {
	c.mu.RLock()
	defer c.mu.RUnlock()

	stored, ok := c.storedHeader(key)
	if !ok {
		return nil
	}
	body, err := os.ReadFile(c.bodyPath(key))
	if err != nil {
		return nil
	}
	return &CacheEntry{ETag: stored.ETag, Body: body, Link: stored.Link, TotalCount: stored.TotalCount}
}

// storedHeader reads a key's validator and the page headers stored with it,
// as Get pairs them, without the body; ok is false when the key has no
// validator. The caller holds the lock.
func (c *Cache) storedHeader(key string) (storedHeaders, bool) {
	etag, ok := c.readETags()[key]
	if !ok {
		return storedHeaders{}, false
	}
	header := storedHeaders{ETag: etag}
	if data, err := os.ReadFile(c.headersPath(key)); err == nil {
		var stored storedHeaders
		if json.Unmarshal(data, &stored) == nil && stored.ETag == etag {
			header.Link = stored.Link
			header.TotalCount = stored.TotalCount
		}
	}
	return header, true
}

// GetETag returns the cached ETag for a key, or empty string if not found.
func (c *Cache) GetETag(key string) string {
	c.mu.RLock()
	defer c.mu.RUnlock()
	return c.readETags()[key]
}

// GetBody returns the cached response body for a key, or nil if not found.
func (c *Cache) GetBody(key string) []byte {
	c.mu.RLock()
	defer c.mu.RUnlock()
	data, err := os.ReadFile(c.bodyPath(key))
	if err != nil {
		return nil
	}
	return data
}

// Set stores a response body and ETag for a key, with no page headers.
func (c *Cache) Set(key string, body []byte, etag string) error {
	return c.Put(key, CacheEntry{ETag: etag, Body: body})
}

// Put stores a whole entry for a key, replacing any earlier one. With neither
// page header, the headers file is removed.
func (c *Cache) Put(key string, entry CacheEntry) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.write(key, entry)
}

// revalidate stores merged, the entry a 304 made of snapshot, but only over
// snapshot itself, and only when the 304 changed it. snapshot is the entry
// the conditional request sent the ETag of; another response stored since is
// newer than this 304, and its body and page headers are not this one's, so
// it keeps its place. Its ETag alone can't tell: a concurrent 200 or 304 can
// change Link or X-Total-Count under the same ETag, so the validator and both
// page headers are compared. The body is not, since an ETag stands for one
// body. (Within one process; another process sharing the directory can still
// write between this compare and the write.)
func (c *Cache) revalidate(key string, snapshot *CacheEntry, merged CacheEntry) error {
	if merged.ETag == snapshot.ETag && merged.Link == snapshot.Link && merged.TotalCount == snapshot.TotalCount {
		return nil
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	stored, ok := c.storedHeader(key)
	if !ok || stored != (storedHeaders{ETag: snapshot.ETag, Link: snapshot.Link, TotalCount: snapshot.TotalCount}) {
		return nil
	}
	return c.write(key, merged)
}

// write publishes an entry; the caller holds the write lock.
func (c *Cache) write(key string, entry CacheEntry) error {
	if err := os.MkdirAll(filepath.Join(c.dir, "responses"), 0700); err != nil {
		return err
	}
	if err := writeFileAtomic(c.bodyPath(key), entry.Body); err != nil {
		return err
	}
	if entry.Link == "" && entry.TotalCount == "" {
		if err := os.Remove(c.headersPath(key)); err != nil && !os.IsNotExist(err) {
			return err
		}
	} else {
		data, err := json.Marshal(storedHeaders{ETag: entry.ETag, Link: entry.Link, TotalCount: entry.TotalCount})
		if err != nil {
			return err
		}
		if err := writeFileAtomic(c.headersPath(key), data); err != nil {
			return err
		}
	}
	etags := c.readETags()
	etags[key] = entry.ETag
	return c.writeETags(etags)
}

// Clear removes all cached data.
func (c *Cache) Clear() error {
	c.mu.Lock()
	defer c.mu.Unlock()

	if err := os.RemoveAll(filepath.Join(c.dir, "responses")); err != nil {
		return err
	}
	_ = os.Remove(c.etagsPath())
	return nil
}

// Invalidate removes cached data for a specific key.
func (c *Cache) Invalidate(key string) error {
	c.mu.Lock()
	defer c.mu.Unlock()

	_ = os.Remove(c.bodyPath(key))
	_ = os.Remove(c.headersPath(key))

	etags := c.readETags()
	delete(etags, key)
	return c.writeETags(etags)
}

// newCacheEntry captures a response's body and page headers.
func newCacheEntry(etag string, body []byte, h http.Header) CacheEntry {
	return CacheEntry{
		ETag:       etag,
		Body:       body,
		Link:       strings.Join(h.Values("Link"), ", "),
		TotalCount: h.Get("X-Total-Count"),
	}
}

// revalidated merges a 304 into the cached entry it revalidated: the 304's
// own Link and X-Total-Count win, else the cached ones are restored; the
// 304's ETag replaces the cached one when it sent one. It returns the headers
// the rebuilt response carries and the entry to store back, through
// Cache.revalidate, over that same entry only.
func revalidated(cached *CacheEntry, notModified http.Header) (http.Header, CacheEntry) {
	headers := notModified.Clone()
	if headers == nil {
		headers = http.Header{}
	}
	for name, value := range map[string]string{"Link": cached.Link, "X-Total-Count": cached.TotalCount} {
		if len(headers.Values(name)) == 0 && value != "" {
			headers.Set(name, value)
		}
	}
	etag := cached.ETag
	if e := notModified.Get("ETag"); e != "" {
		etag = e
	}
	return headers, newCacheEntry(etag, cached.Body, headers)
}

// sdkValidatorKey marks, in a request's context, the If-None-Match the SDK's
// ETag store set on it (the caller's own validator is never marked).
type sdkValidatorKey struct{}

// withStoreValidator makes req conditional on the store's entry for its URL.
// net/http copies the first request's headers onto every redirect hop, so the
// mark is what lets CheckRedirect take the store's validator off a hop to
// another URL: there it names a different resource's entry.
func withStoreValidator(req *http.Request, etag string) *http.Request {
	req.Header.Set("If-None-Match", etag)
	return req.WithContext(context.WithValue(req.Context(), sdkValidatorKey{}, etag))
}

// dropStoreValidator removes the store's validator from a redirect hop to a URL
// other than the first request's. A validator the caller set stays: it is the
// caller's conditional GET, and its 304 is the caller's.
func dropStoreValidator(req *http.Request, via []*http.Request) {
	etag, ok := req.Context().Value(sdkValidatorKey{}).(string)
	if ok && len(via) > 0 && req.URL.String() != via[0].URL.String() && req.Header.Get("If-None-Match") == etag {
		req.Header.Del("If-None-Match")
	}
}

// answeredAtRequestURL reports whether resp answers req's own URL, not one a
// redirect moved it to. An ETag entry belongs to the URL it was stored under:
// a 304 answers from it, and a 200 is stored as it, only there.
func answeredAtRequestURL(req *http.Request, resp *http.Response) bool {
	return resp.Request == nil || resp.Request.URL == nil || resp.Request.URL.String() == req.URL.String()
}
