package fizzy

import (
	"context"
	"net/http"
	"net/http/httptest"
	"sync"
	"testing"
)

// The ETag store keys an entry to the URL it was stored under. A read that a
// redirect moves to another URL is answered by that URL, never by the entry:
// two resources can share an ETag.

// etagStacks are the two stacks that consult the store: the client's own, and
// the default executor wrapped by a client.
func etagStacks(t *testing.T, baseURL string) map[string]*Client {
	t.Helper()
	return map[string]*Client{
		"client":           NewClient(&Config{BaseURL: baseURL}, &StaticTokenProvider{Token: "secret"}, WithCache(NewCache(t.TempDir()))),
		"default executor": wrappedDefault(t, baseURL, WithCache(NewCache(t.TempDir()))),
	}
}

// redirectingAPI serves /a and /b; handle decides each answer, under a lock,
// and every request's If-None-Match is recorded per path.
type redirectingAPI struct {
	mu     sync.Mutex
	phase  int
	inm    map[string][]string
	server *httptest.Server
}

func newRedirectingAPI(t *testing.T, handle func(phase int, w http.ResponseWriter, r *http.Request)) *redirectingAPI {
	t.Helper()
	api := &redirectingAPI{inm: map[string][]string{}}
	api.server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		api.mu.Lock()
		api.inm[r.URL.Path] = append(api.inm[r.URL.Path], r.Header.Get("If-None-Match"))
		phase := api.phase
		api.mu.Unlock()
		handle(phase, w, r)
	}))
	t.Cleanup(api.server.Close)
	return api
}

func (api *redirectingAPI) next() {
	api.mu.Lock()
	api.phase++
	api.inm = map[string][]string{}
	api.mu.Unlock()
}

func (api *redirectingAPI) sent(path string) []string {
	api.mu.Lock()
	defer api.mu.Unlock()
	return append([]string(nil), api.inm[path]...)
}

func serveETag(w http.ResponseWriter, etag, link, body string) {
	w.Header().Set("ETag", etag)
	w.Header().Set("Link", link)
	w.Header().Set("Content-Type", "application/json")
	_, _ = w.Write([]byte(body))
}

// /a is cached with ETag "1", then redirects to /b, which uses "1" too: /b
// must not receive /a's validator, and the caller gets /b's body and Link.
func TestETagStore_RedirectedReadIsNotAnsweredByTheOriginalEntry(t *testing.T) {
	for name := range map[string]bool{"client": true, "default executor": true} {
		t.Run(name, func(t *testing.T) {
			api := newRedirectingAPI(t, func(phase int, w http.ResponseWriter, r *http.Request) {
				switch {
				case r.URL.Path == "/a" && phase == 0:
					serveETag(w, `"1"`, `<https://x/a?page=2>; rel="next"`, `{"resource":"a"}`)
				case r.URL.Path == "/a":
					http.Redirect(w, r, "/b", http.StatusFound)
				case r.Header.Get("If-None-Match") == `"1"`:
					w.WriteHeader(http.StatusNotModified)
				default:
					serveETag(w, `"1"`, `<https://x/b?page=2>; rel="next"`, `{"resource":"b"}`)
				}
			})
			c := etagStacks(t, api.server.URL)[name]
			if resp, err := c.Get(context.Background(), "/a"); err != nil || string(resp.Data) != `{"resource":"a"}` {
				t.Fatalf("priming read: %v %v", resp, err)
			}
			api.next()
			resp, err := c.Get(context.Background(), "/a")
			if err != nil {
				t.Fatal(err)
			}
			if got := api.sent("/b"); len(got) != 1 || got[0] != "" {
				t.Fatalf("/b received If-None-Match %q; the store's validator for /a must not follow the redirect", got)
			}
			if string(resp.Data) != `{"resource":"b"}` || resp.FromCache || resp.Headers.Get("Link") != `<https://x/b?page=2>; rel="next"` {
				t.Fatalf("got %s (from cache %v), Link %q: want /b's body and Link", resp.Data, resp.FromCache, resp.Headers.Get("Link"))
			}
		})
	}
}

// A 304 from the URL a redirect reached is not an answer to the entry stored
// for the first URL, however it came about.
func TestETagStore_304FromARedirectTargetIsNotTheEntrysBody(t *testing.T) {
	for name := range map[string]bool{"client": true, "default executor": true} {
		t.Run(name, func(t *testing.T) {
			api := newRedirectingAPI(t, func(phase int, w http.ResponseWriter, r *http.Request) {
				switch {
				case r.URL.Path == "/a" && phase == 0:
					serveETag(w, `"1"`, "", `{"resource":"a"}`)
				case r.URL.Path == "/a":
					http.Redirect(w, r, "/b", http.StatusFound)
				default:
					w.WriteHeader(http.StatusNotModified)
				}
			})
			c := etagStacks(t, api.server.URL)[name]
			if _, err := c.Get(context.Background(), "/a"); err != nil {
				t.Fatal(err)
			}
			api.next()
			resp, err := c.Get(context.Background(), "/a")
			if err == nil {
				t.Fatalf("a 304 from /b was answered with /a's stored body: %s (from cache %v)", resp.Data, resp.FromCache)
			}
		})
	}
}

// A 200 that a redirect fetched from another URL is not stored as the first
// URL's entry: later, when /a answers for itself, /b's ETag must not stand
// for it.
func TestETagStore_RedirectedResponseIsNotStoredAsTheFirstURLs(t *testing.T) {
	for name := range map[string]bool{"client": true, "default executor": true} {
		t.Run(name, func(t *testing.T) {
			api := newRedirectingAPI(t, func(phase int, w http.ResponseWriter, r *http.Request) {
				switch {
				case r.URL.Path == "/a" && phase == 0:
					http.Redirect(w, r, "/b", http.StatusFound)
				case r.URL.Path == "/b":
					serveETag(w, `"1"`, "", `{"resource":"b"}`)
				case r.Header.Get("If-None-Match") == `"1"`:
					w.WriteHeader(http.StatusNotModified)
				default:
					serveETag(w, `"2"`, "", `{"resource":"a"}`)
				}
			})
			c := etagStacks(t, api.server.URL)[name]
			if resp, err := c.Get(context.Background(), "/a"); err != nil || string(resp.Data) != `{"resource":"b"}` {
				t.Fatalf("redirected read: %v %v", resp, err)
			}
			api.next()
			resp, err := c.Get(context.Background(), "/a")
			if err != nil {
				t.Fatal(err)
			}
			if string(resp.Data) != `{"resource":"a"}` || resp.FromCache {
				t.Fatalf("got %s (from cache %v), want /a's own body; /a received If-None-Match %q", resp.Data, resp.FromCache, api.sent("/a"))
			}
		})
	}
}

// The caller's own validator is the caller's conditional GET: it follows the
// redirect, and the 304 it earns is the caller's.
func TestETagStore_CallersValidatorFollowsARedirect(t *testing.T) {
	for name := range map[string]bool{"client": true, "default executor": true} {
		t.Run(name, func(t *testing.T) {
			api := newRedirectingAPI(t, func(_ int, w http.ResponseWriter, r *http.Request) {
				if r.URL.Path == "/a" {
					http.Redirect(w, r, "/b", http.StatusFound)
					return
				}
				serveETag(w, `"1"`, "", `{"resource":"b"}`)
			})
			c := etagStacks(t, api.server.URL)[name]
			ctx := WithRequestOptions(context.Background(), RequestOptions{Header: http.Header{"If-None-Match": {`"1"`}}})
			if _, err := c.Get(ctx, "/a"); err != nil {
				t.Fatal(err)
			}
			if got := api.sent("/b"); len(got) != 1 || got[0] != `"1"` {
				t.Fatalf("/b received If-None-Match %q, want the caller's", got)
			}
		})
	}
}
