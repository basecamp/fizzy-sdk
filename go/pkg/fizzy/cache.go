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
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
)

// Cache provides ETag-based HTTP caching.
//
// On disk, etags.json maps keys to validators and responses/<key>.body holds
// the bodies. The page headers a 304 may omit (Link, X-Total-Count) and the
// URL the response answered go in responses/<key>.headers with the validator
// they were stored with; headers
// whose validator is not the entry's are ignored, so they are never paired with
// another response's body. The Rust SDK's FileCache uses the same layout. All
// three files are read and written under one lock and returned as one
// CacheEntry snapshot.
type Cache struct {
	dir string
	mu  sync.RWMutex
}

// CacheEntry is one cached response: its validator, body, the headers a
// page read needs that a 304 may omit, and the URL it answered.
type CacheEntry struct {
	ETag       string `json:"etag"`
	Body       []byte `json:"body"`
	Link       string `json:"link,omitempty"`
	TotalCount string `json:"total_count,omitempty"`
	// URL is the URL the stored response answered, the final URL a walk
	// resolves its next page against (basecamp-sdk SPEC §17). The client
	// stores only a response that answered its own request URL, so it is
	// that URL. An entry without one (Cache.Set's) can't say whether its page
	// had a next one, so a cache-only read treats it as a miss until a 304
	// revalidates it.
	URL string `json:"url,omitempty"`
}

// storedHeaders is the JSON in responses/<key>.headers.
type storedHeaders struct {
	ETag       string `json:"etag"`
	Link       string `json:"link,omitempty"`
	TotalCount string `json:"total_count,omitempty"`
	URL        string `json:"url,omitempty"`
}

// NewCache creates a new cache with the given directory.
func NewCache(dir string) *Cache {
	return &Cache{dir: dir}
}

// Key generates a cache key for a URL, account, and credential identity.
// The client passes as token the credentials the SDK sees on the request when
// it builds it (Authorization, Cookie, and any other header the client's auth
// strategy has set), each as a "Name:value" line in sorted name order
// (basecamp-sdk SPEC §17 "Cache Key"), so different auth contexts don't share
// an entry; the key includes a hash of it.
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
	return &CacheEntry{ETag: stored.ETag, Body: body, Link: stored.Link, TotalCount: stored.TotalCount, URL: stored.URL}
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
			header.URL = stored.URL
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
// change Link or X-Total-Count under the same ETag, so the validator, both
// page headers and the URL are compared. The body is not, since an ETag stands for one
// body. (Within one process; another process sharing the directory can still
// write between this compare and the write.)
func (c *Cache) revalidate(key string, snapshot *CacheEntry, merged CacheEntry) error {
	if merged.ETag == snapshot.ETag && merged.Link == snapshot.Link && merged.TotalCount == snapshot.TotalCount && merged.URL == snapshot.URL {
		return nil
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	stored, ok := c.storedHeader(key)
	if !ok || stored != (storedHeaders{ETag: snapshot.ETag, Link: snapshot.Link, TotalCount: snapshot.TotalCount, URL: snapshot.URL}) {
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
	if entry.Link == "" && entry.TotalCount == "" && entry.URL == "" {
		if err := os.Remove(c.headersPath(key)); err != nil && !os.IsNotExist(err) {
			return err
		}
	} else {
		data, err := json.Marshal(storedHeaders{ETag: entry.ETag, Link: entry.Link, TotalCount: entry.TotalCount, URL: entry.URL})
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

// remove is Invalidate for an evicting status (basecamp-sdk SPEC §17): it
// rewrites nothing when the key has no entry, which is the usual case for a
// 404 or 403.
func (c *Cache) remove(key string) error {
	c.mu.RLock()
	_, ok := c.readETags()[key]
	c.mu.RUnlock()
	if !ok {
		return nil
	}
	return c.Invalidate(key)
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

// newCacheEntry captures a response's body and page headers, and the URL it
// answered.
func newCacheEntry(etag string, body []byte, h http.Header, url string) CacheEntry {
	return CacheEntry{
		ETag:       etag,
		Body:       body,
		Link:       strings.Join(h.Values("Link"), ", "),
		TotalCount: h.Get("X-Total-Count"),
		URL:        url,
	}
}

// revalidated merges a 304 into the cached entry it revalidated: the 304's
// own Link and X-Total-Count win, else the cached ones are restored; the
// 304's ETag replaces the cached one when it sent one, and url, the URL the
// 304 answered, becomes the entry's. It returns the headers the rebuilt
// response carries and the entry to store back, through Cache.revalidate,
// over that same entry only.
func revalidated(cached *CacheEntry, notModified http.Header, url string) (http.Header, CacheEntry) {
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
	return headers, newCacheEntry(etag, cached.Body, headers, url)
}

// answerable reports whether a cache-only read can be answered from e
// (basecamp-sdk SPEC §13 "Cache Policy and Reactive Reads"): an entry without
// the URL it answered can't say whether its page had a next one, so it is a
// miss rather than a walk cut short.
func (e *CacheEntry) answerable() bool {
	return e != nil && e.URL != ""
}

// header is the stored 200's headers: what a walk reads, and the body's.
func (e *CacheEntry) header() http.Header {
	h := http.Header{}
	h.Set("Content-Type", "application/json; charset=utf-8")
	h.Set("Content-Length", strconv.Itoa(len(e.Body)))
	if e.Link != "" {
		h.Set("Link", e.Link)
	}
	if e.TotalCount != "" {
		h.Set("X-Total-Count", e.TotalCount)
	}
	return h
}

// evictingStatus reports whether status removes a stored entry: the
// credential no longer reads it, or the resource is gone (basecamp-sdk SPEC
// §13, §17).
func evictingStatus(status int) bool {
	switch status {
	case http.StatusUnauthorized, http.StatusForbidden, http.StatusNotFound, http.StatusGone:
		return true
	}
	return false
}

// credentialNames is the set of headers the auth strategy has set on any
// request, beside Authorization and Cookie, so the cache key covers the
// credentials the SDK sees on the request when it builds it: Authorization,
// Cookie, and any other header the client's auth strategy has set
// (basecamp-sdk SPEC §17 "Cache Key"). A header added below the SDK (a custom
// RoundTripper) is outside the key by that contract. Under the default
// executor, every header the request was handed is in the key too
// (identity's handed): see there.
type credentialNames struct {
	mu    sync.Mutex
	names map[string]bool
}

// record adds every header whose values differ between before and after.
// A write of the value already there does not show; identity's handed covers
// the one place that can happen, a header the default executor was handed.
func (n *credentialNames) record(before, after http.Header) {
	if n == nil {
		return
	}
	n.mu.Lock()
	defer n.mu.Unlock()
	for name, values := range after {
		if !slices.Equal(before[name], values) {
			if n.names == nil {
				n.names = map[string]bool{}
			}
			n.names[http.CanonicalHeaderKey(name)] = true
		}
	}
}

// requestConditional names the headers a handed request carries that say how
// to answer it, not who asks: the policy's directive and the validators. They
// stay out of the key, so default, network-only, cache-only and a 304's merge
// all key one entry. (A request carrying a validator of its own never reaches
// the store.)
var requestConditional = map[string]bool{
	"Cache-Control": true, "If-None-Match": true, "If-Modified-Since": true, "Content-Length": true,
	// The client's read-your-writes tokens say how fresh a read must be, not
	// who reads it: keyed, a live token would split the store.
	"Fresh-After": true,
}

// identity is the credentials h carries, name and value, in a fixed order
// (sorted names, one "name:value" line each, repeated values joined by NUL):
// Authorization, Cookie, the names record learned, and, with handed, every
// name handed carries but requestConditional's. Empty when it carries none.
// A nil receiver knows Authorization and Cookie.
//
// handed is the header set an app's executor (or a wrapper of the default
// executor) handed the default executor before the auth strategy ran on it.
// A strategy writing the value a handed header already holds, or changing a
// handed slice in place, leaves no trace record can see, so every handed
// name is keyed instead: what goes out under it is in the key whoever wrote
// it. A wrapper that hands a per-call header (a trace or request id) then
// never hits the store; that fails safe, as a miss.
//
// Names match case-insensitively: an auth strategy may write a key into the
// map as-is (h["x-tenant"]), which net/http sends as written but
// http.Header.Values would not find.
func (n *credentialNames) identity(h, handed http.Header) string {
	set := map[string]bool{"Authorization": true, "Cookie": true}
	if n != nil {
		n.mu.Lock()
		for name := range n.names {
			set[name] = true
		}
		n.mu.Unlock()
	}
	for name := range handed {
		if canonical := http.CanonicalHeaderKey(name); !requestConditional[canonical] {
			set[canonical] = true
		}
	}
	names := make([]string, 0, len(set))
	for name := range set {
		names = append(names, name)
	}
	slices.Sort(names)
	var b strings.Builder
	keys := make([]string, 0, len(h))
	for key := range h {
		keys = append(keys, key)
	}
	slices.Sort(keys) // a fixed order across spellings of one name
	for _, name := range names {
		var values []string
		for _, key := range keys {
			if http.CanonicalHeaderKey(key) == name {
				values = append(values, h[key]...)
			}
		}
		if len(values) > 0 {
			b.WriteString(name + ":" + strings.Join(values, "\x00") + "\n")
		}
	}
	return b.String()
}

// sdkValidatorKey marks, in a request's context, the If-None-Match the SDK's
// ETag store set on it (the caller's own validator is never marked).
type sdkValidatorKey struct{}

// withStoreValidator makes req conditional on the store's entry for its URL.
// net/http copies the first request's headers onto every redirect hop, so the
// mark is what lets CheckRedirect take the store's validator off every hop:
// a redirected answer is never the store's.
func withStoreValidator(req *http.Request, etag string) *http.Request {
	req.Header.Set("If-None-Match", etag)
	return req.WithContext(context.WithValue(req.Context(), sdkValidatorKey{}, etag))
}

// dropStoreValidator removes the store's validator from every redirect hop.
// net/http copies the first request's headers onto each hop, a return to the
// first URL (A to B to A) included, and a redirected answer neither answers
// from the store nor is stored, so the validator would only ask for a 304 the
// SDK then refuses. A validator the caller set stays: it is the caller's
// conditional GET, and its 304 is the caller's.
func dropStoreValidator(req *http.Request, via []*http.Request) {
	etag, ok := req.Context().Value(sdkValidatorKey{}).(string)
	if ok && len(via) > 0 && req.Header.Get("If-None-Match") == etag {
		req.Header.Del("If-None-Match")
	}
}

// answeredAtRequestURL reports whether resp answers req itself, with no
// redirect followed. An ETag entry belongs to the URL it was stored under: a
// 304 answers from it, and a 200 is stored as it, only there. Whether a
// redirect was followed is what decides, not the final URL: a chain that
// comes back to req's URL (A to B to A) is still a redirected answer. req
// carries the mark watchRedirects put on it.
func answeredAtRequestURL(req *http.Request, resp *http.Response) bool {
	if followed, ok := req.Context().Value(redirectFollowedKey{}).(*atomic.Bool); ok && followed.Load() {
		return false
	}
	return resp.Request == nil || resp.Request.URL == nil || resp.Request.URL.String() == req.URL.String()
}

// redirectFollowedKey carries, on a request's context, the flag CheckRedirect
// sets when net/http follows a redirect for it.
type redirectFollowedKey struct{}

// watchRedirects returns req with a fresh redirect flag on its context. Every
// hop net/http builds shares the first request's context, so noteRedirect
// finds the same flag on each.
func watchRedirects(req *http.Request) *http.Request {
	return req.WithContext(context.WithValue(req.Context(), redirectFollowedKey{}, new(atomic.Bool)))
}

// noteRedirect marks the request a hop belongs to as redirected.
func noteRedirect(hop *http.Request) {
	if followed, ok := hop.Context().Value(redirectFollowedKey{}).(*atomic.Bool); ok {
		followed.Store(true)
	}
}
