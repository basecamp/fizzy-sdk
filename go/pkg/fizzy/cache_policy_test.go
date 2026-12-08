package fizzy

import (
	"context"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"slices"
	"strconv"
	"sync"
	"sync/atomic"
	"testing"

	"github.com/basecamp/fizzy-sdk/go/pkg/generated"
)

// Cache policy and the ETag store (basecamp-sdk SPEC §13 "Cache Policy and
// Reactive Reads", §17 "ETag Caching"), ported from basecamp-sdk's
// etag_store_test.go, executor_test.go and page_request_options_test.go.

// storeServer answers GETs with an ETag, 304 to a matching If-None-Match, and
// records what each GET carried. status, when set, answers every GET instead.
type storeServer struct {
	*httptest.Server
	mu     sync.Mutex
	inm    []string
	cc     []string
	writes int
	etag   atomic.Value
	status atomic.Int64
}

func newStoreServer(t *testing.T) *storeServer {
	t.Helper()
	s := &storeServer{}
	s.etag.Store(`"v1"`)
	s.Server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = io.Copy(io.Discard, r.Body)
		s.mu.Lock()
		if r.Method == http.MethodGet {
			s.inm = append(s.inm, r.Header.Get("If-None-Match"))
			s.cc = append(s.cc, r.Header.Get("Cache-Control"))
		} else {
			s.writes++
		}
		s.mu.Unlock()
		if code := int(s.status.Load()); code != 0 && r.Method == http.MethodGet {
			w.WriteHeader(code)
			return
		}
		etag := s.etag.Load().(string)
		if r.Method == http.MethodGet && r.Header.Get("If-None-Match") == etag {
			w.WriteHeader(http.StatusNotModified)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		if r.Method == http.MethodGet {
			w.Header().Set("ETag", etag)
		}
		if r.Method == http.MethodPost {
			w.WriteHeader(http.StatusCreated)
		}
		_, _ = io.WriteString(w, boardJSON)
	}))
	t.Cleanup(s.Close)
	return s
}

func (s *storeServer) gets() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return len(s.inm)
}

func (s *storeServer) lastINM() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.inm[len(s.inm)-1]
}

func (s *storeServer) sent(i int) (inm, cc string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.inm[i], s.cc[i]
}

// storePaths are the two stacks the ETag store runs in: the client's own,
// and a default executor an app wraps.
var storePaths = []string{"stack", "executor"}

// storeAccount builds an account client on path whose ETag store is cache,
// authenticating with auth (BearerAuth over token "t" when nil).
func storeAccount(t *testing.T, path, baseURL string, cache *Cache, auth AuthStrategy, opts ...ClientOption) *AccountClient {
	t.Helper()
	cfg := &Config{BaseURL: baseURL}
	stackOpts := []ClientOption{WithCache(cache), WithMaxRetries(1)}
	if auth != nil {
		stackOpts = append(stackOpts, WithAuthStrategy(auth))
	}
	tp := &StaticTokenProvider{Token: "t"}
	if path == "stack" {
		return NewClient(cfg, tp, append(stackOpts, opts...)...).ForAccount("999")
	}
	d := NewDefaultExecutor(cfg, tp, stackOpts...)
	return NewClient(cfg, nil, append([]ClientOption{WithExecutor(d)}, opts...)...).ForAccount("999")
}

func policyCtx(p CachePolicy) context.Context {
	return WithRequestOptions(context.Background(), RequestOptions{CachePolicy: p})
}

func getBoard(ctx context.Context, a *AccountClient) error {
	_, _, err := a.Boards().Get(ctx, "1")
	return err
}

// storeIdentity is the store identity of a storeAccount GET over token "t" on
// path: under the default executor, the headers the client hands it (the
// descriptive ones; the policy's directive is not keyed) are keyed too.
func storeIdentity(path string) string {
	if path == "stack" {
		return bearerIdentity()
	}
	handed := http.Header{"User-Agent": {DefaultUserAgent}, "Content-Type": {"application/json"}, "Accept": {"application/json"}, "Cache-Control": {"no-cache"}}
	sent := handed.Clone()
	sent.Set("Authorization", "Bearer t")
	return (*credentialNames)(nil).identity(sent, handed)
}

// bearerIdentity is the store identity of a BearerAuth request over token "t".
func bearerIdentity() string {
	return (*credentialNames)(nil).identity(http.Header{"Authorization": {"Bearer t"}}, nil)
}

// switchingAuth sends its credential in header name, with a value that can
// change between calls.
type switchingAuth struct {
	name  string
	value atomic.Value
}

func (a *switchingAuth) Authenticate(_ context.Context, req *http.Request) error {
	req.Header.Set(a.name, a.value.Load().(string))
	return nil
}

// The key carries every credential the request carries, by name and value:
// a cookie session and a header the auth strategy sets are each cached, and
// never share an entry with another identity.
func TestETagStore_KeysOnEveryCredential(t *testing.T) {
	for _, path := range storePaths {
		for _, name := range []string{"Authorization", "Cookie", "X-Api-Key"} {
			t.Run(path+"/"+name, func(t *testing.T) {
				s := newStoreServer(t)
				auth := &switchingAuth{name: name}
				auth.value.Store("A")
				a := storeAccount(t, path, s.URL, NewCache(t.TempDir()), auth)
				for range 2 {
					if err := getBoard(context.Background(), a); err != nil {
						t.Fatal(err)
					}
				}
				if got := s.lastINM(); got != `"v1"` {
					t.Fatalf("A's second read sent If-None-Match %q, want its stored \"v1\"", got)
				}
				auth.value.Store("B")
				if err := getBoard(context.Background(), a); err != nil {
					t.Fatal(err)
				}
				if got := s.lastINM(); got != "" {
					t.Fatalf("B's read sent A's validator %q", got)
				}
			})
		}
	}
}

// A bearer token and a cookie session holding the same string are two
// identities: neither reads the other's entry.
func TestETagStore_BearerAndCookieNeverShareAnEntry(t *testing.T) {
	s := newStoreServer(t)
	cache := NewCache(t.TempDir())
	tp := &StaticTokenProvider{Token: "same"}
	bearer := NewClient(&Config{BaseURL: s.URL}, tp, WithCache(cache)).ForAccount("999")
	cookie := NewClient(&Config{BaseURL: s.URL}, tp, WithCache(cache), WithAuthStrategy(&CookieAuth{TokenProvider: tp})).ForAccount("999")
	if err := getBoard(context.Background(), bearer); err != nil {
		t.Fatal(err)
	}
	if err := getBoard(context.Background(), cookie); err != nil {
		t.Fatal(err)
	}
	if got := s.lastINM(); got != "" {
		t.Fatalf("the cookie session sent the bearer token's validator %q", got)
	}
	if _, _, err := cookie.Boards().List(policyCtx(CachePolicyCacheOnly), ""); asError(t, err).Code != CodeCacheMiss {
		t.Fatalf("cookie cache-only read of an entry only the bearer stored: %v", err)
	}
}

// A request carrying no credential gives the store nothing to tell callers
// apart by: nothing is stored or sent from it.
func TestETagStore_NoCredentialIsNotStored(t *testing.T) {
	for _, path := range storePaths {
		t.Run(path, func(t *testing.T) {
			s := newStoreServer(t)
			a := storeAccount(t, path, s.URL, NewCache(t.TempDir()), noAuth{})
			for range 2 {
				if err := getBoard(context.Background(), a); err != nil {
					t.Fatal(err)
				}
			}
			if got := s.lastINM(); got != "" {
				t.Fatalf("an uncredentialed read sent a stored validator %q", got)
			}
		})
	}
}

type noAuth struct{}

func (noAuth) Authenticate(context.Context, *http.Request) error { return nil }

// A call carrying any caller header steps the store aside: no validator,
// nothing stored.
func TestETagStore_CallerHeaderStepsAside(t *testing.T) {
	for _, path := range storePaths {
		for _, h := range []http.Header{
			{"Accept-Language": {"fr"}},
			{"If-None-Match": {`"theirs"`}},
			{"Cache-Control": {"no-cache"}},
		} {
			name := ""
			for k := range h {
				name = k
			}
			t.Run(path+"/"+name, func(t *testing.T) {
				s := newStoreServer(t)
				a := storeAccount(t, path, s.URL, NewCache(t.TempDir()), nil)
				if err := getBoard(context.Background(), a); err != nil {
					t.Fatal(err)
				}
				s.etag.Store(`"v2"`)
				_ = getBoard(WithRequestOptions(context.Background(), RequestOptions{Header: h}), a)
				if got, want := s.lastINM(), h.Get("If-None-Match"); got != want {
					t.Fatalf("caller call sent If-None-Match %q, want %q (the caller's own or none)", got, want)
				}
				// Nothing stored by the caller's call: the next plain read still
				// revalidates the first entry.
				s.etag.Store(`"v1"`)
				if err := getBoard(context.Background(), a); err != nil {
					t.Fatal(err)
				}
				if got := s.lastINM(); got != `"v1"` {
					t.Fatalf("plain read after the caller's call sent %q, want \"v1\"", got)
				}
			})
		}
	}
}

// An entry is removed on 401, 403, 404 and 410.
func TestETagStore_EvictsOnAuthAndGoneStatuses(t *testing.T) {
	for _, path := range storePaths {
		for _, code := range []int{401, 403, 404, 410} {
			t.Run(path+"/"+strconv.Itoa(code), func(t *testing.T) {
				s := newStoreServer(t)
				a := storeAccount(t, path, s.URL, NewCache(t.TempDir()), nil)
				if err := getBoard(context.Background(), a); err != nil {
					t.Fatal(err)
				}
				s.status.Store(int64(code))
				if err := getBoard(context.Background(), a); err == nil {
					t.Fatalf("%d answered as success", code)
				}
				s.status.Store(0)
				if err := getBoard(context.Background(), a); err != nil {
					t.Fatal(err)
				}
				if got := s.lastINM(); got != "" {
					t.Fatalf("after a %d the entry was kept: sent If-None-Match %q", code, got)
				}
			})
		}
	}
}

// CacheOnly answers from the store without sending anything, typed and raw.
func TestCachePolicy_CacheOnlyHitSendsNothing(t *testing.T) {
	for _, path := range storePaths {
		t.Run(path, func(t *testing.T) {
			s := newStoreServer(t)
			a := storeAccount(t, path, s.URL, NewCache(t.TempDir()), nil)
			if err := getBoard(context.Background(), a); err != nil {
				t.Fatal(err)
			}
			before := s.gets()
			b, resp, err := a.Boards().Get(policyCtx(CachePolicyCacheOnly), "1")
			if err != nil || b.Name != "Board 1" {
				t.Fatalf("typed cache-only read: %+v, %v", b, err)
			}
			if path == "stack" && !resp.FromCache {
				t.Fatal("a cache-only answer is not marked FromCache")
			}
			if _, err := a.Get(policyCtx(CachePolicyCacheOnly), "/boards/1"); err != nil {
				t.Fatalf("raw cache-only read: %v", err)
			}
			if n := s.gets() - before; n != 0 {
				t.Fatalf("cache-only reads sent %d requests, want 0", n)
			}
		})
	}
}

// walkServer serves two pages of boards, each with its own ETag; page 1's
// Link names page 2.
func walkServer(t *testing.T) (*httptest.Server, *atomic.Int64) {
	t.Helper()
	var hits atomic.Int64
	var srv *httptest.Server
	srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
		page := r.URL.Query().Get("page")
		etag := `"p` + page + `"`
		if r.Header.Get("If-None-Match") == etag {
			w.WriteHeader(http.StatusNotModified)
			return
		}
		w.Header().Set("ETag", etag)
		w.Header().Set("Content-Type", "application/json")
		if page == "" {
			w.Header().Set("Link", "<"+srv.URL+"/999/boards.json?page=2>; rel=\"next\"")
			w.Header().Set("X-Total-Count", "2")
		}
		_, _ = io.WriteString(w, "["+boardJSON+"]")
	}))
	t.Cleanup(srv.Close)
	return srv, &hits
}

// A walk answered from the store resolves its pages as the network walk did:
// the store keeps each page's Link.
func TestCachePolicy_CacheOnlyWalkFollowsStoredLinks(t *testing.T) {
	for _, path := range storePaths {
		t.Run(path, func(t *testing.T) {
			srv, hits := walkServer(t)
			a := storeAccount(t, path, srv.URL, NewCache(t.TempDir()), nil)
			if _, err := a.GetAll(context.Background(), "/boards.json"); err != nil {
				t.Fatal(err)
			}
			before := hits.Load()
			items, err := a.GetAll(policyCtx(CachePolicyCacheOnly), "/boards.json")
			if err != nil {
				t.Fatal(err)
			}
			if len(items) != 2 {
				t.Fatalf("cache-only walk returned %d boards, want both pages' 2", len(items))
			}
			if n := hits.Load() - before; n != 0 {
				t.Fatalf("cache-only walk sent %d requests", n)
			}
		})
	}
}

// A page sibling's cache-only read, first page and continuation alike, is
// answered from the store without sending, with the stored continuation.
func TestPageSibling_CacheOnlyAnswersFromTheStore(t *testing.T) {
	for _, path := range storePaths {
		t.Run(path, func(t *testing.T) {
			srv, hits := walkServer(t)
			a := storeAccount(t, path, srv.URL, NewCache(t.TempDir()), nil)
			first, err := a.Boards().ListPage(context.Background(), "", "")
			if err != nil {
				t.Fatal(err)
			}
			if _, err := a.Boards().ListPage(context.Background(), "", first.Next); err != nil {
				t.Fatal(err)
			}
			before := hits.Load()
			ctx := policyCtx(CachePolicyCacheOnly)
			cached, err := a.Boards().ListPage(ctx, "", "")
			if err != nil || len(cached.Items) != 1 || cached.Next != first.Next {
				t.Fatalf("cache-only first page: %+v, %v", cached, err)
			}
			if cached.TotalCount == nil || *cached.TotalCount != 2 {
				t.Fatalf("cache-only first page lost X-Total-Count: %v", cached.TotalCount)
			}
			if _, err := a.Boards().ListPage(ctx, "", cached.Next); err != nil {
				t.Fatalf("cache-only continuation: %v", err)
			}
			if n := hits.Load() - before; n != 0 {
				t.Fatalf("cache-only page reads sent %d requests", n)
			}
		})
	}
}

// CacheOnly with nothing stored, with an entry Cache.Set wrote (no URL, so no
// word on a next page), or with the store stepped aside for a caller header,
// is a non-retryable cache_miss and sends nothing.
func TestCachePolicy_CacheOnlyMissSendsNothing(t *testing.T) {
	for _, path := range storePaths {
		for _, name := range []string{"no entry", "Cache.Set entry", "caller header", "caller Cache-Control"} {
			t.Run(path+"/"+name, func(t *testing.T) {
				s := newStoreServer(t)
				cache := NewCache(t.TempDir())
				a := storeAccount(t, path, s.URL, cache, nil)
				opts := RequestOptions{CachePolicy: CachePolicyCacheOnly}
				switch name {
				case "caller header":
					opts.Header = http.Header{"Accept-Language": {"fr"}}
				case "caller Cache-Control":
					opts.Header = http.Header{"Cache-Control": {"max-age=60"}}
				case "Cache.Set entry":
					if err := cache.Set(cache.Key(s.URL+"/999/boards/1", "", storeIdentity(path)), []byte(boardJSON), `"v1"`); err != nil {
						t.Fatal(err)
					}
				}
				if name != "no entry" && name != "Cache.Set entry" {
					if err := getBoard(context.Background(), a); err != nil {
						t.Fatal(err)
					}
				}
				before := s.gets()
				ctx := WithRequestOptions(context.Background(), opts)
				e := asError(t, getBoard(ctx, a))
				if e.Code != CodeCacheMiss || e.Retryable || !errors.Is(e, ErrCacheMiss) {
					t.Fatalf("typed: %+v, want a non-retryable cache_miss", e)
				}
				if _, err := a.Get(ctx, "/boards/1"); asError(t, err).Code != CodeCacheMiss {
					t.Fatalf("raw: %v, want cache_miss", err)
				}
				if n := s.gets() - before; n != 0 {
					t.Fatalf("a cache-only miss sent %d requests", n)
				}
			})
		}
	}
}

// NetworkOnly goes to the origin with no-cache and the stored validator, and
// stores the answer.
func TestCachePolicy_NetworkOnlyRevalidatesAndStores(t *testing.T) {
	for _, path := range storePaths {
		t.Run(path, func(t *testing.T) {
			s := newStoreServer(t)
			a := storeAccount(t, path, s.URL, NewCache(t.TempDir()), nil)
			if err := getBoard(context.Background(), a); err != nil {
				t.Fatal(err)
			}
			// A 304 confirms what is stored.
			if err := getBoard(policyCtx(CachePolicyNetworkOnly), a); err != nil {
				t.Fatal(err)
			}
			if inm, cc := s.sent(1); inm != `"v1"` || cc != "no-cache" {
				t.Fatalf("network-only read sent If-None-Match %q, Cache-Control %q; want \"v1\" and no-cache", inm, cc)
			}
			// A changed resource is fetched and stored.
			s.etag.Store(`"v2"`)
			if err := getBoard(policyCtx(CachePolicyNetworkOnly), a); err != nil {
				t.Fatal(err)
			}
			if err := getBoard(context.Background(), a); err != nil {
				t.Fatal(err)
			}
			if got := s.lastINM(); got != `"v2"` {
				t.Fatalf("read after network-only sent %q, want the stored \"v2\"", got)
			}
		})
	}
}

// Without a store, a GET carries the policy's directive, set before the
// caller's headers; an unknown value is Default; a write carries none.
func TestCachePolicy_HeaderWithoutAStore(t *testing.T) {
	for _, tc := range []struct {
		name   string
		opts   RequestOptions
		method string
		want   string
	}{
		{"default", RequestOptions{}, http.MethodGet, ""},
		{"cache-only", RequestOptions{CachePolicy: CachePolicyCacheOnly}, http.MethodGet, "only-if-cached"},
		{"network-only", RequestOptions{CachePolicy: CachePolicyNetworkOnly}, http.MethodGet, "no-cache"},
		{"unknown", RequestOptions{CachePolicy: CachePolicy(99)}, http.MethodGet, ""},
		{"caller's own wins", RequestOptions{CachePolicy: CachePolicyCacheOnly, Header: http.Header{"Cache-Control": {"max-age=0"}}}, http.MethodGet, "max-age=0"},
		{"write", RequestOptions{CachePolicy: CachePolicyCacheOnly}, http.MethodPost, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var cc atomic.Value
			cc.Store("unsent")
			var seenPolicy atomic.Int64
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				cc.Store(r.Header.Get("Cache-Control"))
				w.Header().Set("Content-Type", "application/json")
				if r.Method == http.MethodPost {
					w.WriteHeader(http.StatusCreated)
				}
				_, _ = io.WriteString(w, boardJSON)
			}))
			defer srv.Close()
			// The transport (Go's configure) receives the key with the rest of
			// the options.
			spy := roundTripFunc(func(r *http.Request) (*http.Response, error) {
				opts, _ := RequestOptionsFromContext(r.Context())
				seenPolicy.Store(int64(opts.CachePolicy))
				return http.DefaultTransport.RoundTrip(r)
			})
			a := NewClient(&Config{BaseURL: srv.URL}, &StaticTokenProvider{Token: "t"}, WithTransport(spy)).ForAccount("999")
			ctx := WithRequestOptions(context.Background(), tc.opts)
			var err error
			if tc.method == http.MethodPost {
				_, _, err = a.Boards().Create(ctx, &generated.CreateBoardRequest{Name: "b"})
			} else {
				err = getBoard(ctx, a)
			}
			if err != nil {
				t.Fatal(err)
			}
			if got := cc.Load(); got != tc.want {
				t.Fatalf("Cache-Control %q, want %q", got, tc.want)
			}
			if got := CachePolicy(seenPolicy.Load()); got != tc.opts.CachePolicy {
				t.Fatalf("the transport saw policy %v, want the call's %v", got, tc.opts.CachePolicy)
			}
		})
	}
}

type roundTripFunc func(*http.Request) (*http.Response, error)

func (f roundTripFunc) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

// Under an app executor the policy reaches Execute in the request options and
// the directive is on the request; a write's options, and an undeclared
// value's, carry Default.
func TestCachePolicy_ReachesTheExecutor(t *testing.T) {
	f := &fakeExecutor{respond: func(_ int, req *ExecutorRequest) (*http.Response, error) {
		if req.Method == http.MethodPost {
			return answer(http.StatusCreated, boardJSON), nil
		}
		return answer(http.StatusOK, boardJSON), nil
	}}
	_, a := executorAccount(t, f)
	if err := getBoard(policyCtx(CachePolicyCacheOnly), a); err != nil {
		t.Fatal(err)
	}
	if _, _, err := a.Boards().Create(policyCtx(CachePolicyCacheOnly), &generated.CreateBoardRequest{Name: "b"}); err != nil {
		t.Fatal(err)
	}
	if err := getBoard(policyCtx(CachePolicy(99)), a); err != nil {
		t.Fatal(err)
	}
	if err := getBoard(WithRequestOptions(context.Background(), RequestOptions{CachePolicy: CachePolicyNetworkOnly, Header: http.Header{"Cache-Control": {"max-age=0"}}}), a); err != nil {
		t.Fatal(err)
	}
	for i, want := range []struct {
		policy CachePolicy
		cc     string
	}{
		{CachePolicyCacheOnly, "only-if-cached"},
		{CachePolicyDefault, ""},
		{CachePolicyDefault, ""},
		{CachePolicyNetworkOnly, "max-age=0"},
	} {
		r := f.reqs[i]
		if r.RequestOptions.CachePolicy != want.policy || r.Header.Get("Cache-Control") != want.cc {
			t.Fatalf("request %d (%s): policy %v, Cache-Control %q; want %v, %q", i, r.Method, r.RequestOptions.CachePolicy, r.Header.Get("Cache-Control"), want.policy, want.cc)
		}
	}
}

// A page sibling's options, the cache policy included, reach its first
// request and a continuation's under an app executor.
func TestPageSibling_CarriesTheCachePolicyToTheExecutor(t *testing.T) {
	f := &fakeExecutor{respond: func(_ int, req *ExecutorRequest) (*http.Response, error) {
		if req.URL.Query().Get("page") == "" {
			return answer(http.StatusOK, "["+boardJSON+"]", "Link", "<"+execBase+"/999/boards.json?page=2>; rel=\"next\""), nil
		}
		return answer(http.StatusOK, "["+boardJSON+"]"), nil
	}}
	_, a := executorAccount(t, f)
	ctx := policyCtx(CachePolicyNetworkOnly)
	first, err := a.Boards().ListPage(ctx, "", "")
	if err != nil || !first.HasNext() {
		t.Fatalf("first page: %+v, %v", first, err)
	}
	if _, err := a.Boards().ListPage(ctx, "", first.Next); err != nil {
		t.Fatal(err)
	}
	if _, err := a.GetAll(ctx, "/boards.json"); err != nil {
		t.Fatal(err)
	}
	if f.count() != 4 {
		t.Fatalf("%d executes, want 4", f.count())
	}
	for i, r := range f.reqs {
		if r.RequestOptions.CachePolicy != CachePolicyNetworkOnly || r.Header.Get("Cache-Control") != "no-cache" {
			t.Fatalf("page request %d (%s) lost the call's policy: %v, Cache-Control %q", i, r.URL, r.RequestOptions.CachePolicy, r.Header.Get("Cache-Control"))
		}
	}
}

// A 304 brings an entry stored without a URL (Cache.Set's) up to date, so it
// becomes answerable cache-only.
func TestCachePolicy_NotModifiedRefreshesTheEntry(t *testing.T) {
	for _, path := range storePaths {
		t.Run(path, func(t *testing.T) {
			s := newStoreServer(t)
			cache := NewCache(t.TempDir())
			a := storeAccount(t, path, s.URL, cache, nil)
			if err := cache.Set(cache.Key(s.URL+"/999/boards/1", "", storeIdentity(path)), []byte(boardJSON), `"v1"`); err != nil {
				t.Fatal(err)
			}
			if err := getBoard(context.Background(), a); err != nil {
				t.Fatal(err)
			}
			if got := s.lastINM(); got != `"v1"` {
				t.Fatalf("seeded entry not revalidated: %q", got)
			}
			before := s.gets()
			if err := getBoard(policyCtx(CachePolicyCacheOnly), a); err != nil {
				t.Fatalf("cache-only after a 304: %v", err)
			}
			if n := s.gets() - before; n != 0 {
				t.Fatalf("sent %d", n)
			}
		})
	}
}

// An executor wrapping the default one may hand it a context of its own, or
// change the request's options; the request's options are what it obeys.
func TestCachePolicy_WrappedDefaultExecutorReadsTheRequestOptions(t *testing.T) {
	s := newStoreServer(t)
	cfg := &Config{BaseURL: s.URL}
	inner := NewDefaultExecutor(cfg, &StaticTokenProvider{Token: "t"}, WithCache(NewCache(t.TempDir())))
	var override atomic.Bool
	wrapper := ExecutorFunc(func(_ context.Context, req *ExecutorRequest) (*http.Response, error) {
		if override.Load() {
			req.RequestOptions.CachePolicy = CachePolicyNetworkOnly
			req.Header.Del("Cache-Control")
		}
		return inner.Execute(context.Background(), req) //nolint:contextcheck // the wrapper drops the call's context on purpose
	})
	a := NewClient(cfg, nil, WithExecutor(wrapper)).ForAccount("999")
	if err := getBoard(context.Background(), a); err != nil {
		t.Fatal(err)
	}
	before := s.gets()
	if err := getBoard(policyCtx(CachePolicyCacheOnly), a); err != nil {
		t.Fatal(err)
	}
	if n := s.gets() - before; n != 0 {
		t.Fatalf("cache-only through a wrapper sent %d requests", n)
	}
	override.Store(true)
	if err := getBoard(policyCtx(CachePolicyCacheOnly), a); err != nil {
		t.Fatal(err)
	}
	if n := s.gets() - before; n != 1 {
		t.Fatalf("a wrapper's network-only sent %d requests, want 1", n)
	}
	override.Store(false)
	if err := getBoard(WithRequestOptions(context.Background(), RequestOptions{Header: http.Header{"Accept-Language": {"fr"}}}), a); err != nil {
		t.Fatal(err)
	}
	if got := s.lastINM(); got != "" {
		t.Fatalf("a caller header through a wrapper still sent the stored validator %q", got)
	}
}

// With a store, an undeclared policy is Default and a write is sent.
func TestCachePolicy_UnknownAndWritesWithAStore(t *testing.T) {
	for _, path := range storePaths {
		t.Run(path, func(t *testing.T) {
			s := newStoreServer(t)
			a := storeAccount(t, path, s.URL, NewCache(t.TempDir()), nil)
			if err := getBoard(context.Background(), a); err != nil {
				t.Fatal(err)
			}
			if err := getBoard(policyCtx(CachePolicy(99)), a); err != nil {
				t.Fatal(err)
			}
			if inm, cc := s.sent(1); inm != `"v1"` || cc != "" {
				t.Fatalf("undeclared policy sent If-None-Match %q, Cache-Control %q; want the Default revalidation", inm, cc)
			}
			if _, _, err := a.Boards().Update(policyCtx(CachePolicyCacheOnly), "1", &generated.UpdateBoardRequest{}); err != nil {
				t.Fatalf("a write under cache-only: %v", err)
			}
			s.mu.Lock()
			writes := s.writes
			s.mu.Unlock()
			if writes != 1 {
				t.Fatalf("the write under cache-only was sent %d times, want 1", writes)
			}
		})
	}
}

// A cache-only read on the default stack sends nothing, so no request hook
// fires for it, and every request start still has its end.
func TestCachePolicy_CacheOnlyKeepsRequestHooksPaired(t *testing.T) {
	s := newStoreServer(t)
	hooks := &execRecordingHooks{}
	a := storeAccount(t, "stack", s.URL, NewCache(t.TempDir()), nil, WithHooks(hooks))
	if err := getBoard(context.Background(), a); err != nil {
		t.Fatal(err)
	}
	hooks.mu.Lock()
	warm := hooks.reqStart
	hooks.mu.Unlock()
	ctx := policyCtx(CachePolicyCacheOnly)
	_ = getBoard(ctx, a)               // hit
	_, _, _ = a.Boards().Get(ctx, "2") // miss
	_, _ = a.Get(ctx, "/boards/3")     // miss
	hooks.mu.Lock()
	defer hooks.mu.Unlock()
	if hooks.reqStart != warm || hooks.reqStart != hooks.reqEnd || hooks.retry != 0 {
		t.Fatalf("request hooks: %d starts (%d before the cache-only reads), %d ends, %d retries", hooks.reqStart, warm, hooks.reqEnd, hooks.retry)
	}
}

// The options round-trip through the context with their policy.
func TestRequestOptionsFromContext_CarriesTheCachePolicy(t *testing.T) {
	opts, ok := RequestOptionsFromContext(policyCtx(CachePolicyNetworkOnly))
	if !ok || opts.CachePolicy != CachePolicyNetworkOnly {
		t.Fatalf("got %+v, %v", opts, ok)
	}
}

// lowercaseTenantAuth sends a fixed bearer and a tenant header written into
// the map under a noncanonical key, which net/http sends as written.
type lowercaseTenantAuth struct{ tenant atomic.Value }

func (a *lowercaseTenantAuth) Authenticate(_ context.Context, req *http.Request) error {
	req.Header.Set("Authorization", "Bearer fixed")
	req.Header["x-tenant"] = []string{a.tenant.Load().(string)}
	return nil
}

// A credential the auth strategy writes under a noncanonical name is in the
// key: changing it, with the bearer fixed, reaches neither the old entry nor
// its validator.
func TestETagStore_KeysOnANoncanonicalCredentialName(t *testing.T) {
	for _, path := range storePaths {
		t.Run(path, func(t *testing.T) {
			s := newStoreServer(t)
			auth := &lowercaseTenantAuth{}
			auth.tenant.Store("a")
			a := storeAccount(t, path, s.URL, NewCache(t.TempDir()), auth)
			if err := getBoard(context.Background(), a); err != nil {
				t.Fatal(err)
			}
			auth.tenant.Store("b")
			before := s.gets()
			if e := asError(t, getBoard(policyCtx(CachePolicyCacheOnly), a)); e.Code != CodeCacheMiss {
				t.Fatalf("tenant b's cache-only read: %+v, want cache_miss", e)
			}
			if n := s.gets() - before; n != 0 {
				t.Fatalf("the cache-only miss sent %d requests", n)
			}
			if err := getBoard(context.Background(), a); err != nil {
				t.Fatal(err)
			}
			if got := s.lastINM(); got != "" {
				t.Fatalf("tenant b's read sent tenant a's validator %q", got)
			}
		})
	}
}

// A redirect chain that comes back to the request's URL (A to B to A) is a
// redirected answer: its 200 is not stored, and its 304 is not answered from
// the store. The store's validator goes on the first hop only: net/http copies
// the first request's headers onto every hop, the return to A included, and
// there the validator would ask for a 304 the store then refuses.
func TestETagStore_RedirectBackToTheSameURLIsNotDirect(t *testing.T) {
	for _, path := range storePaths {
		// conditional304: the return to A answers 304 only to a validator it
		// receives; always304: it answers 304 whatever it receives.
		for _, terminal := range []string{"200", "conditional304", "always304"} {
			t.Run(path+"/"+terminal, func(t *testing.T) {
				var bounce atomic.Bool
				var mu sync.Mutex
				var inms []string
				srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
					if bounce.Load() {
						mu.Lock()
						inms = append(inms, r.Header.Get("If-None-Match"))
						step := len(inms)
						mu.Unlock()
						switch step {
						case 1: // A
							http.Redirect(w, r, "/999/elsewhere", http.StatusFound)
							return
						case 2: // B
							http.Redirect(w, r, "/999/boards/1", http.StatusFound)
							return
						}
						if terminal == "always304" || (terminal == "conditional304" && r.Header.Get("If-None-Match") != "") {
							w.WriteHeader(http.StatusNotModified)
							return
						}
					}
					w.Header().Set("Content-Type", "application/json")
					w.Header().Set("ETag", `"v1"`)
					_, _ = io.WriteString(w, boardJSON)
				}))
				defer srv.Close()
				a := storeAccount(t, path, srv.URL, NewCache(t.TempDir()), nil)
				if terminal != "200" {
					// Seed the entry with a direct read.
					if err := getBoard(context.Background(), a); err != nil {
						t.Fatal(err)
					}
				}
				bounce.Store(true)
				err := getBoard(context.Background(), a)
				switch terminal {
				case "always304":
					if err == nil {
						t.Fatal("a 304 at the end of A to B to A was answered from the store")
					}
				case "conditional304":
					if err != nil {
						t.Fatalf("A to B to A with the store's validator on A only: %v", err)
					}
					if want := []string{`"v1"`, "", ""}; !slices.Equal(inms, want) {
						t.Fatalf("If-None-Match per hop = %q, want %q", inms, want)
					}
				case "200":
					if err != nil {
						t.Fatal(err)
					}
					if e := asError(t, getBoard(policyCtx(CachePolicyCacheOnly), a)); e.Code != CodeCacheMiss {
						t.Fatalf("cache-only after a redirected 200: %+v, want cache_miss (nothing stored)", e)
					}
				}
			})
		}
	}
}

// sharedTenantAuth sends a fixed bearer and the tenant tenant holds.
type sharedTenantAuth struct{ tenant *atomic.Value }

func (a sharedTenantAuth) Authenticate(_ context.Context, req *http.Request) error {
	req.Header.Set("Authorization", "Bearer fixed")
	req.Header.Set("X-Tenant", a.tenant.Load().(string))
	return nil
}

// A credential the auth strategy writes is in the key even when the wrapper
// handed the default executor the same value: the write is the strategy's,
// whatever value it overwrote.
func TestETagStore_KeysOnACredentialTheWrapperAlsoHanded(t *testing.T) {
	s := newStoreServer(t)
	cfg := &Config{BaseURL: s.URL}
	var tenant atomic.Value
	tenant.Store("a")
	inner := NewDefaultExecutor(cfg, nil, WithCache(NewCache(t.TempDir())), WithAuthStrategy(sharedTenantAuth{&tenant}))
	wrapper := ExecutorFunc(func(ctx context.Context, req *ExecutorRequest) (*http.Response, error) {
		req.Header.Set("X-Tenant", tenant.Load().(string))
		return inner.Execute(ctx, req)
	})
	a := NewClient(cfg, nil, WithExecutor(wrapper)).ForAccount("999")
	if err := getBoard(context.Background(), a); err != nil {
		t.Fatal(err)
	}
	tenant.Store("b")
	before := s.gets()
	if e := asError(t, getBoard(policyCtx(CachePolicyCacheOnly), a)); e.Code != CodeCacheMiss {
		t.Fatalf("tenant b's cache-only read: %+v, want cache_miss", e)
	}
	if n := s.gets() - before; n != 0 {
		t.Fatalf("the cache-only miss sent %d requests", n)
	}
	if err := getBoard(context.Background(), a); err != nil {
		t.Fatal(err)
	}
	if got := s.lastINM(); got != "" {
		t.Fatalf("tenant b's read sent tenant a's validator %q", got)
	}
}

// inPlaceTenantAuth sends a fixed bearer and changes the X-Tenant it was
// handed in place, to the tenant tenant holds: no new slice, no new length.
type inPlaceTenantAuth struct{ tenant *atomic.Value }

func (a inPlaceTenantAuth) Authenticate(_ context.Context, req *http.Request) error {
	req.Header.Set("Authorization", "Bearer fixed")
	if values := req.Header["X-Tenant"]; len(values) > 0 {
		values[0] = a.tenant.Load().(string)
	}
	return nil
}

// A handed header is in the key whatever the auth strategy does to it, an
// in-place write of the value already there included.
func TestETagStore_KeysOnAHandedHeaderTheStrategyWritesInPlace(t *testing.T) {
	s := newStoreServer(t)
	cfg := &Config{BaseURL: s.URL}
	var tenant atomic.Value
	tenant.Store("a")
	inner := NewDefaultExecutor(cfg, nil, WithCache(NewCache(t.TempDir())), WithAuthStrategy(inPlaceTenantAuth{&tenant}))
	wrapper := ExecutorFunc(func(ctx context.Context, req *ExecutorRequest) (*http.Response, error) {
		req.Header.Set("X-Tenant", tenant.Load().(string))
		return inner.Execute(ctx, req)
	})
	a := NewClient(cfg, nil, WithExecutor(wrapper)).ForAccount("999")
	if err := getBoard(context.Background(), a); err != nil {
		t.Fatal(err)
	}
	tenant.Store("b")
	before := s.gets()
	if e := asError(t, getBoard(policyCtx(CachePolicyCacheOnly), a)); e.Code != CodeCacheMiss {
		t.Fatalf("tenant b's cache-only read: %+v, want cache_miss", e)
	}
	if n := s.gets() - before; n != 0 {
		t.Fatalf("the cache-only miss sent %d requests", n)
	}
	if err := getBoard(context.Background(), a); err != nil {
		t.Fatal(err)
	}
	if got := s.lastINM(); got != "" {
		t.Fatalf("tenant b's read sent tenant a's validator %q", got)
	}
}

// The default executor sends the directive the request's options mean when
// its headers carry no Cache-Control (a request built by hand, or one a
// wrapper re-policied and stripped), and a Cache-Control it carries wins.
func TestDefaultExecutor_SendsTheOptionsDirective(t *testing.T) {
	var seen []string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		seen = append(seen, r.Header.Get("Cache-Control"))
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, boardJSON)
	}))
	defer srv.Close()
	d := NewDefaultExecutor(&Config{BaseURL: srv.URL}, &StaticTokenProvider{Token: "t"})
	for _, c := range []struct {
		policy CachePolicy
		header http.Header
		want   string
	}{
		{CachePolicyCacheOnly, http.Header{}, "only-if-cached"},
		{CachePolicyNetworkOnly, nil, "no-cache"},
		{CachePolicyDefault, http.Header{}, ""},
		{CachePolicyCacheOnly, http.Header{"Cache-Control": {"max-age=0"}}, "max-age=0"},
	} {
		seen = nil
		req := &ExecutorRequest{Method: "GET", URL: mustParseURL(t, srv.URL+"/999/boards/1"), Header: c.header, Idempotent: true, RequestOptions: RequestOptions{CachePolicy: c.policy}}
		resp, err := d.Execute(context.Background(), req)
		if err != nil {
			t.Fatal(err)
		}
		_ = resp.Body.Close()
		if len(seen) != 1 || seen[0] != c.want {
			t.Fatalf("policy %d with %v sent Cache-Control %q, want %q", c.policy, c.header, seen, c.want)
		}
	}
}

// A wrapper that turns a call cache-only and drops the handed directive: the
// default executor sends only-if-cached and returns the 504, sent once. The
// client classifies the answer from the request it built, which asked no
// such thing, so it is a gateway error, not a cache_miss: a wrapper that
// rewrites the call's caching owns that classification.
func TestCachePolicy_RepoliciedWrapperOwnsTheClassification(t *testing.T) {
	var sent atomic.Int64
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		sent.Add(1)
		if r.Header.Get("Cache-Control") != "only-if-cached" {
			w.Header().Set("Content-Type", "application/json")
			_, _ = io.WriteString(w, boardJSON)
			return
		}
		w.WriteHeader(http.StatusGatewayTimeout)
	}))
	defer srv.Close()
	cfg := &Config{BaseURL: srv.URL}
	inner := NewDefaultExecutor(cfg, &StaticTokenProvider{Token: "t"})
	wrapper := ExecutorFunc(func(ctx context.Context, req *ExecutorRequest) (*http.Response, error) {
		req.RequestOptions.CachePolicy = CachePolicyCacheOnly
		req.Header.Del("Cache-Control")
		return inner.Execute(ctx, req)
	})
	a := NewClient(cfg, nil, WithExecutor(wrapper)).ForAccount("999")
	if e := asError(t, getBoard(context.Background(), a)); e.Code != CodeAPI || e.HTTPStatus != http.StatusGatewayTimeout {
		t.Fatalf("got %+v, want the client's gateway error for its own request", e)
	}
	if n := sent.Load(); n != 1 {
		t.Fatalf("sent %d, want 1 (the wire only-if-cached 504 is not retried)", n)
	}
}

// A cache-only read the store would answer, hit or miss, first page or
// continuation, under a context already cancelled, is the cancellation.
func TestCachePolicy_CacheOnlyHonoursCancellation(t *testing.T) {
	for _, path := range storePaths {
		t.Run(path, func(t *testing.T) {
			srv, hits := walkServer(t)
			a := storeAccount(t, path, srv.URL, NewCache(t.TempDir()), nil)
			first, err := a.Boards().ListPage(context.Background(), "", "")
			if err != nil {
				t.Fatal(err)
			}
			before := hits.Load()
			ctx, cancel := context.WithCancel(policyCtx(CachePolicyCacheOnly))
			cancel()
			if _, err := a.Boards().ListPage(ctx, "", ""); !errors.Is(err, context.Canceled) {
				t.Fatalf("cancelled cache-only hit: %v, want context.Canceled", err)
			}
			if _, err := a.Boards().ListPage(ctx, "", first.Next); !errors.Is(err, context.Canceled) {
				t.Fatalf("cancelled cache-only continuation (a miss): %v, want context.Canceled", err)
			}
			if _, err := a.GetAll(ctx, "/boards.json"); !errors.Is(err, context.Canceled) {
				t.Fatalf("cancelled cache-only walk: %v, want context.Canceled", err)
			}
			if _, err := a.Get(ctx, "/boards/9"); !errors.Is(err, context.Canceled) {
				t.Fatalf("cancelled cache-only raw miss: %v, want context.Canceled", err)
			}
			if n := hits.Load() - before; n != 0 {
				t.Fatalf("sent %d", n)
			}
		})
	}
}
