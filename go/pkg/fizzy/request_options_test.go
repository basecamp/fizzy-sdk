package fizzy

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/basecamp/fizzy-sdk/go/pkg/generated"
)

type probeValueKey struct{}

// optionsProbe stands in for an app's transport: it records, for every request
// it carries, the opaque context value, the caller header on the wire request,
// and the header RequestOptionsFromContext reports.
type optionsProbe struct {
	mu    sync.Mutex
	seen  []string
	inner http.RoundTripper
}

func (p *optionsProbe) RoundTrip(req *http.Request) (*http.Response, error) {
	value, _ := req.Context().Value(probeValueKey{}).(string)
	opts, _ := RequestOptionsFromContext(req.Context())
	p.mu.Lock()
	p.seen = append(p.seen, fmt.Sprintf("%s %s value=%s tag=%s opt=%s", req.Method, req.URL.RequestURI(), value, req.Header.Get("X-Request-Tag"), opts.Header.Get("X-Request-Tag")))
	p.mu.Unlock()
	return p.inner.RoundTrip(req)
}

func (p *optionsProbe) requests() []string {
	p.mu.Lock()
	defer p.mu.Unlock()
	return append([]string(nil), p.seen...)
}

func requestOptionsClient(t *testing.T, handler http.HandlerFunc, extra ...ClientOption) (*AccountClient, *optionsProbe) {
	t.Helper()
	server := httptest.NewServer(handler)
	t.Cleanup(server.Close)
	probe := &optionsProbe{inner: http.DefaultTransport}
	opts := append([]ClientOption{WithTransport(probe), WithBaseDelay(time.Millisecond), WithMaxJitter(time.Millisecond)}, extra...)
	return NewClient(&Config{BaseURL: server.URL}, &StaticTokenProvider{Token: "token"}, opts...).ForAccount("999"), probe
}

// countingAuth counts Authenticate calls, which stand for a token fetch that
// may go over the wire.
type countingAuth struct {
	mu    sync.Mutex
	n     int
	inner AuthStrategy
}

func (a *countingAuth) Authenticate(ctx context.Context, req *http.Request) error {
	a.mu.Lock()
	a.n++
	a.mu.Unlock()
	return a.inner.Authenticate(ctx, req)
}

func (a *countingAuth) calls() int {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.n
}

func optionsContext(tag string) context.Context {
	ctx := context.WithValue(context.Background(), probeValueKey{}, "cache-then-network")
	return WithRequestOptions(ctx, RequestOptions{Header: http.Header{"X-Request-Tag": {tag}}})
}

func assertSeen(t *testing.T, got []string, want ...string) {
	t.Helper()
	if strings.Join(got, "\n") != strings.Join(want, "\n") {
		t.Fatalf("requests:\n got  %q\n want %q", got, want)
	}
}

func boardsHandler(link func(r *http.Request) string) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		if l := link(r); l != "" {
			w.Header().Set("Link", l)
		}
		fmt.Fprint(w, "["+boardJSON+"]")
	}
}

func TestRequestOptions_ReachEveryRetryAttempt(t *testing.T) {
	var mu sync.Mutex
	var n int
	account, probe := requestOptionsClient(t, func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		n++
		first := n == 1
		mu.Unlock()
		if first {
			w.WriteHeader(http.StatusServiceUnavailable)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprint(w, boardJSON)
	})

	if _, _, err := account.Boards().Get(optionsContext("retry"), "1"); err != nil {
		t.Fatalf("Get: %v", err)
	}
	assertSeen(t, probe.requests(),
		"GET /999/boards/1 value=cache-then-network tag=retry opt=retry",
		"GET /999/boards/1 value=cache-then-network tag=retry opt=retry",
	)
}

func TestRequestOptions_ReachAMutationReplayedAsIdempotent(t *testing.T) {
	var mu sync.Mutex
	var n int
	account, probe := requestOptionsClient(t, func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		n++
		first := n == 1
		mu.Unlock()
		if first {
			w.WriteHeader(http.StatusServiceUnavailable)
			return
		}
		w.WriteHeader(http.StatusNoContent)
	})

	if _, _, err := account.Boards().Publish(WithIdempotent(optionsContext("post")), "1"); err != nil {
		t.Fatalf("Publish: %v", err)
	}
	got := probe.requests()
	if len(got) != 2 {
		t.Fatalf("requests = %q, want two attempts", got)
	}
	for _, line := range got {
		if !strings.HasSuffix(line, "value=cache-then-network tag=post opt=post") {
			t.Fatalf("attempt missing the options: %q", line)
		}
	}
}

func TestRequestOptions_ReachEveryPageOfAWalk(t *testing.T) {
	var serverURL string
	account, probe := requestOptionsClient(t, boardsHandler(func(r *http.Request) string {
		if r.URL.Query().Get("page") == "" {
			return "<" + serverURL + "/999/boards.json?page=2>; rel=\"next\""
		}
		return ""
	}))
	serverURL = account.parent.cfg.BaseURL

	items, err := account.GetAll(optionsContext("walk"), "/boards.json")
	if err != nil {
		t.Fatalf("GetAll: %v", err)
	}
	if len(items) != 2 {
		t.Fatalf("got %d items, want 2", len(items))
	}
	assertSeen(t, probe.requests(),
		"GET /999/boards.json value=cache-then-network tag=walk opt=walk",
		"GET /999/boards.json?page=2 value=cache-then-network tag=walk opt=walk",
	)
}

func TestRequestOptions_ReachEveryPageFollowPaginationReads(t *testing.T) {
	var serverURL string
	account, probe := requestOptionsClient(t, boardsHandler(func(r *http.Request) string {
		if r.URL.Query().Get("page") == "" {
			return "<" + serverURL + "/999/boards.json?page=2>; rel=\"next\""
		}
		return ""
	}))
	serverURL = account.parent.cfg.BaseURL
	ctx := optionsContext("follow")

	_, resp, err := account.Boards().List(ctx, "")
	if err != nil {
		t.Fatalf("List: %v", err)
	}
	first, _ := http.NewRequestWithContext(ctx, http.MethodGet, resp.requestURL, nil)
	rest, err := account.parent.FollowPagination(ctx, &http.Response{Header: resp.Headers, Request: first}, 1, 0)
	if err != nil {
		t.Fatalf("FollowPagination: %v", err)
	}
	if len(rest) != 1 {
		t.Fatalf("got %d more items, want 1", len(rest))
	}
	assertSeen(t, probe.requests(),
		"GET /999/boards.json value=cache-then-network tag=follow opt=follow",
		"GET /999/boards.json?page=2 value=cache-then-network tag=follow opt=follow",
	)
}

func TestRequestOptions_ReachAPageReadAndItsContinuation(t *testing.T) {
	var serverURL string
	account, probe := requestOptionsClient(t, boardsHandler(func(r *http.Request) string {
		if r.URL.Query().Get("page") == "" {
			return "<" + serverURL + "/999/boards.json?page=2>; rel=\"next\""
		}
		return ""
	}))
	serverURL = account.parent.cfg.BaseURL

	page, err := account.Boards().ListPage(optionsContext("page-1"), "", "")
	if err != nil {
		t.Fatalf("ListPage: %v", err)
	}
	if _, err := account.Boards().ListPage(optionsContext("page-2"), "", page.Next); err != nil {
		t.Fatalf("ListPage(next): %v", err)
	}
	assertSeen(t, probe.requests(),
		"GET /999/boards.json value=cache-then-network tag=page-1 opt=page-1",
		"GET /999/boards.json?page=2 value=cache-then-network tag=page-2 opt=page-2",
	)
}

func TestRequestOptions_OwnedHeadersAndUnsafeValuesAreRefusedBeforeSending(t *testing.T) {
	cases := map[string]http.Header{
		"authorization lower-case":    {"authorization": {"Bearer someone-else"}},
		"cookie upper-case":           {"COOKIE": {"session_token=someone-else"}},
		"cookie canonical":            {"Cookie": {"a=b"}},
		"user agent":                  {"USER-AGENT": {"x"}},
		"accept":                      {"Accept": {"text/html"}},
		"content type":                {"Content-Type": {"text/plain"}},
		"CRLF in value":               {"X-Request-Tag": {"a\r\nX-Injected: 1"}},
		"NUL in value":                {"X-Request-Tag": {"a\x00b"}},
		"DEL in value":                {"X-Request-Tag": {"a\x7fb"}},
		"bad name":                    {"X Bad": {"v"}},
		"empty name":                  {"": {"v"}},
		"names differing by case":     {"X-Request-Tag": {"a"}, "x-request-tag": {"b"}},
		"transport Host":              {"Host": {"x"}},
		"transport Content-Length":    {"content-length": {"x"}},
		"transport Transfer-Encoding": {"Transfer-Encoding": {"x"}},
		"transport Connection":        {"connection": {"x"}},
		"transport Keep-Alive":        {"Keep-Alive": {"x"}},
		"transport Upgrade":           {"upgrade": {"x"}},
		"transport Expect":            {"Expect": {"x"}},
		"transport TE":                {"te": {"x"}},
		"transport Trailer":           {"Trailer": {"x"}},
	}
	strategies := map[string]func(TokenProvider) AuthStrategy{
		"bearer": func(tp TokenProvider) AuthStrategy { return &BearerAuth{TokenProvider: tp} },
		"cookie": func(tp TokenProvider) AuthStrategy { return &CookieAuth{TokenProvider: tp} },
	}
	for name, header := range cases {
		for strategyName, strategy := range strategies {
			t.Run(name+"/"+strategyName, func(t *testing.T) {
				var mu sync.Mutex
				var hits int
				auth := &countingAuth{inner: strategy(&StaticTokenProvider{Token: "token"})}
				var serverURL string
				account, probe := requestOptionsClient(t, func(w http.ResponseWriter, r *http.Request) {
					mu.Lock()
					hits++
					mu.Unlock()
					w.Header().Set("Content-Type", "application/json")
					fmt.Fprint(w, "[]")
				}, WithAuthStrategy(auth))
				serverURL = account.parent.cfg.BaseURL
				ctx := WithRequestOptions(context.Background(), RequestOptions{Header: header})

				calls := map[string]func() error{
					"List": func() error { _, _, err := account.Boards().List(ctx, ""); return err },
					"Get":  func() error { _, _, err := account.Boards().Get(ctx, "1"); return err },
					"Create": func() error {
						_, _, err := account.Boards().Create(ctx, &generated.CreateBoardRequest{Name: "x"})
						return err
					},
					"Delete":   func() error { _, err := account.Boards().Delete(ctx, "1"); return err },
					"ListPage": func() error { _, err := account.Boards().ListPage(ctx, "", ""); return err },
					"ListPage next": func() error {
						_, err := account.Boards().ListPage(ctx, "", serverURL+"/999/boards.json?page=2")
						return err
					},
					"GetAll":   func() error { _, err := account.GetAll(ctx, "/boards.json"); return err },
					"raw Get":  func() error { _, err := account.parent.Get(ctx, "/999/boards.json"); return err },
					"Identity": func() error { _, _, err := account.parent.Identity().GetMyIdentity(ctx); return err },
				}
				for callName, call := range calls {
					err := call()
					var apiErr *Error
					if !errors.As(err, &apiErr) || apiErr.Code != CodeUsage {
						t.Fatalf("%s error = %v, want a usage error", callName, err)
					}
				}
				mu.Lock()
				defer mu.Unlock()
				if hits != 0 || len(probe.requests()) != 0 {
					t.Fatalf("sent %d requests (%d at the transport), want none", hits, len(probe.requests()))
				}
				// Refused before authenticating, which may fetch a token over the wire.
				if auth.calls() != 0 {
					t.Fatalf("authenticated %d times, want none", auth.calls())
				}
			})
		}
	}
}

func TestRequestOptions_MutationCarriesHeaderAndKeepsOwnedHeaders(t *testing.T) {
	for _, cookie := range []bool{false, true} {
		var got http.Header
		var extra []ClientOption
		if cookie {
			extra = append(extra, WithAuthStrategy(&CookieAuth{TokenProvider: &StaticTokenProvider{Token: "token"}}))
		}
		account, _ := requestOptionsClient(t, func(w http.ResponseWriter, r *http.Request) {
			got = r.Header.Clone()
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusCreated)
			fmt.Fprint(w, boardJSON)
		}, extra...)
		ctx := WithRequestOptions(context.Background(), RequestOptions{Header: http.Header{"idempotency-key": {"key-4"}}})

		if _, _, err := account.Boards().Create(ctx, &generated.CreateBoardRequest{Name: "New"}); err != nil {
			t.Fatalf("Create: %v", err)
		}
		if got.Get("Idempotency-Key") != "key-4" || got.Get("Content-Type") != "application/json" || got.Get("Accept") != "application/json" || got.Get("User-Agent") != DefaultUserAgent {
			t.Fatalf("headers = %v", got)
		}
		if cookie && got.Get("Cookie") != "session_token=token" || !cookie && got.Get("Authorization") != "Bearer token" {
			t.Fatalf("credential header lost: %v", got)
		}
	}
}

func TestRequestOptions_EmptyAndAbsentChangeNothing(t *testing.T) {
	var got []http.Header
	account, _ := requestOptionsClient(t, func(w http.ResponseWriter, r *http.Request) {
		got = append(got, r.Header.Clone())
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprint(w, boardJSON)
	})

	if _, _, err := account.Boards().Get(context.Background(), "1"); err != nil {
		t.Fatalf("Get: %v", err)
	}
	if _, _, err := account.Boards().Get(WithRequestOptions(context.Background(), RequestOptions{}), "1"); err != nil {
		t.Fatalf("Get: %v", err)
	}
	if _, _, err := account.Boards().Get(WithRequestOptions(context.Background(), RequestOptions{Header: http.Header{}}), "1"); err != nil {
		t.Fatalf("Get: %v", err)
	}
	if fmt.Sprint(got[0]) != fmt.Sprint(got[1]) || fmt.Sprint(got[0]) != fmt.Sprint(got[2]) {
		t.Fatalf("empty options changed the request:\n%v\n%v\n%v", got[0], got[1], got[2])
	}
}

func TestRequestOptions_CallerHeadersTurnTheCacheAside(t *testing.T) {
	var mu sync.Mutex
	var seen []string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		seen = append(seen, r.Header.Get("If-None-Match"))
		mu.Unlock()
		if r.Header.Get("If-None-Match") != "" {
			w.WriteHeader(http.StatusNotModified)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("ETag", `"stored"`)
		fmt.Fprint(w, boardJSON)
	}))
	t.Cleanup(server.Close)
	account := NewClient(&Config{BaseURL: server.URL}, &StaticTokenProvider{Token: "token"}, WithCache(NewCache(t.TempDir()))).ForAccount("999")

	// Prime the store, then show it revalidates.
	if _, _, err := account.Boards().Get(context.Background(), "1"); err != nil {
		t.Fatalf("Get: %v", err)
	}
	if _, resp, err := account.Boards().Get(context.Background(), "1"); err != nil || !resp.FromCache {
		t.Fatalf("Get: %v, from cache %v; want a revalidated read", err, resp != nil && resp.FromCache)
	}

	// The caller's own conditional GET goes out as written, and its 304 is
	// the caller's: the store neither replaces the validator nor answers it.
	ctx := WithRequestOptions(context.Background(), RequestOptions{Header: http.Header{"If-None-Match": {`"mine"`}}})
	_, _, err := account.Boards().Get(ctx, "1")
	var apiErr *Error
	if !errors.As(err, &apiErr) || apiErr.HTTPStatus != http.StatusNotModified {
		t.Fatalf("Get with caller If-None-Match = %v, want the 304 as an API error", err)
	}

	// Any other caller header turns it aside too: no validator is sent.
	tagged := WithRequestOptions(context.Background(), RequestOptions{Header: http.Header{"X-Request-Tag": {"x"}}})
	if _, resp, err := account.Boards().Get(tagged, "1"); err != nil || resp.FromCache {
		t.Fatalf("Get with a caller header: %v; want a fresh 200", err)
	}

	mu.Lock()
	defer mu.Unlock()
	if want := []string{"", `"stored"`, `"mine"`, ""}; fmt.Sprint(seen) != fmt.Sprint(want) {
		t.Fatalf("If-None-Match sent = %q, want %q", seen, want)
	}
}

func TestRequestOptions_HeaderIsCopied(t *testing.T) {
	h := http.Header{"X-Request-Tag": {"before"}}
	ctx := WithRequestOptions(context.Background(), RequestOptions{Header: h})
	h.Set("X-Request-Tag", "after")

	opts, ok := RequestOptionsFromContext(ctx)
	if !ok || opts.Header.Get("X-Request-Tag") != "before" {
		t.Fatalf("options = %v, %v; want the header as attached", opts, ok)
	}
	opts.Header.Set("X-Request-Tag", "mutated")
	again, _ := RequestOptionsFromContext(ctx)
	if again.Header.Get("X-Request-Tag") != "before" {
		t.Fatalf("RequestOptionsFromContext returned a shared header")
	}
	if _, ok := RequestOptionsFromContext(context.Background()); ok {
		t.Fatalf("a bare context reported options")
	}
}

func TestRequestOptions_NeverLeaveTheAPIOrigin(t *testing.T) {
	var mu sync.Mutex
	var foreign []http.Header
	other := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		foreign = append(foreign, r.Header.Clone())
		mu.Unlock()
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprint(w, "["+boardJSON+"]")
	}))
	t.Cleanup(other.Close)

	var sameOriginTag string
	account, _ := requestOptionsClient(t, func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/999/boards/1":
			http.Redirect(w, r, other.URL+"/elsewhere", http.StatusFound)
		case "/999/boards/2":
			http.Redirect(w, r, "/999/boards/3", http.StatusFound)
		default:
			sameOriginTag = r.Header.Get("X-Request-Tag")
			w.Header().Set("Content-Type", "application/json")
			fmt.Fprint(w, boardJSON)
		}
	}, WithTransport(nil))

	// A redirect off the API origin is refused (fizzy #266), so the caller's
	// headers never reach it.
	_, _, err := account.Boards().Get(optionsContext("redirect"), "1")
	var apiErr *Error
	if !errors.As(err, &apiErr) || apiErr.Code != CodeUsage {
		t.Fatalf("Get across origins = %v, want a usage refusal", err)
	}

	// A same-origin hop keeps them.
	if _, _, err := account.Boards().Get(optionsContext("same"), "2"); err != nil {
		t.Fatalf("Get same origin: %v", err)
	}
	if sameOriginTag != "same" {
		t.Fatalf("same-origin redirect carried X-Request-Tag %q, want %q", sameOriginTag, "same")
	}

	mu.Lock()
	if len(foreign) != 0 {
		t.Fatalf("foreign origin got %d requests, want none", len(foreign))
	}
	mu.Unlock()
}

// recordingTLSServer is an HTTPS server that records each request's headers.
// httptest's TLS servers share one certificate, so one server's client
// transport reaches every other.
type recordingTLSServer struct {
	*httptest.Server
	mu   sync.Mutex
	seen []http.Header
}

func newRecordingTLSServer(t *testing.T, body string) *recordingTLSServer {
	t.Helper()
	s := &recordingTLSServer{}
	s.Server = httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		s.mu.Lock()
		s.seen = append(s.seen, r.Header.Clone())
		s.mu.Unlock()
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprint(w, body)
	}))
	t.Cleanup(s.Close)
	return s
}

func (s *recordingTLSServer) requests() []http.Header {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]http.Header(nil), s.seen...)
}

// A caller's absolute URL off the API origin, which the list methods and the
// raw verbs accept as their path, is refused as a usage error before anything
// is sent or any token fetched: every request carries the client's
// credentials, Authorization under BearerAuth and Cookie under CookieAuth, so
// the foreign origin gets no request at all, with or without request options.
// The same URL on the API origin is still sent, credentials and caller headers
// included.
func TestAbsoluteURLOffTheAPIOriginIsRefused(t *testing.T) {
	for _, auth := range []string{"bearer", "cookie"} {
		t.Run(auth, func(t *testing.T) {
			api := newRecordingTLSServer(t, "["+boardJSON+"]")
			foreign := newRecordingTLSServer(t, "["+boardJSON+"]")
			tokens := &countingTokenProvider{}
			opts := []ClientOption{WithTransport(api.Client().Transport), WithMaxRetries(1)}
			if auth == "cookie" {
				opts = append(opts, WithAuthStrategy(&CookieAuth{TokenProvider: tokens}))
			}
			client := NewClient(&Config{BaseURL: api.URL}, tokens, opts...)
			account := client.ForAccount("999")

			signed := foreign.URL + "/999/boards.json?sig=SECRETVALUE"
			calls := map[string]func() error{
				"List with options": func() error {
					_, _, err := account.Boards().List(optionsContext("absolute"), signed)
					return err
				},
				"List": func() error {
					_, _, err := account.Boards().List(context.Background(), signed)
					return err
				},
				"Client.Get":  func() error { _, err := client.Get(context.Background(), signed); return err },
				"Account.Get": func() error { _, err := account.Get(context.Background(), signed); return err },
				"Post": func() error {
					_, err := account.Post(context.Background(), signed, map[string]string{"name": "x"})
					return err
				},
				"GetAll": func() error { _, err := account.GetAll(context.Background(), signed); return err },
			}
			for name, call := range calls {
				err := call()
				var sdkErr *Error
				if !errors.As(err, &sdkErr) || sdkErr.Code != CodeUsage {
					t.Fatalf("%s off the API origin = %v, want a usage refusal", name, err)
				}
				for _, text := range renderings(err) {
					if strings.Contains(text, "SECRETVALUE") || strings.Contains(text, "/999/boards.json") {
						t.Errorf("%s: the refusal quotes the URL beyond its origin: %q", name, text)
					}
				}
			}
			if n := len(foreign.requests()); n != 0 {
				t.Fatalf("foreign origin got %d requests, want none", n)
			}
			if tokens.calls != 0 {
				t.Fatalf("token fetched %d times for refused requests, want 0", tokens.calls)
			}

			// The same absolute URL on the API origin is sent, with the
			// credential and the caller's headers.
			if _, _, err := account.Boards().List(optionsContext("same"), api.URL+"/999/boards.json"); err != nil {
				t.Fatalf("List at the API origin: %v", err)
			}
			seen := api.requests()
			if len(seen) != 1 {
				t.Fatalf("API origin got %d requests, want 1", len(seen))
			}
			credential := seen[0].Get("Authorization")
			if auth == "cookie" {
				credential = seen[0].Get("Cookie")
			}
			if credential == "" || seen[0].Get("X-Request-Tag") != "same" {
				t.Fatalf("API-origin absolute URL lost its headers: %v", seen[0])
			}
		})
	}
}

// The singleRequest backstop refuses a foreign URL that reached it without
// passing buildURL, before Authenticate.
func TestCredentialBackstopRefusesAForeignURL(t *testing.T) {
	for _, auth := range []string{"bearer", "cookie"} {
		t.Run(auth, func(t *testing.T) {
			foreign := newRecordingTLSServer(t, "[]")
			tokens := &countingTokenProvider{}
			opts := []ClientOption{WithTransport(foreign.Client().Transport), WithMaxRetries(1)}
			if auth == "cookie" {
				opts = append(opts, WithAuthStrategy(&CookieAuth{TokenProvider: tokens}))
			}
			client := NewClient(&Config{BaseURL: "https://api.example.test"}, tokens, opts...)
			_, err := client.doRequestURL(context.Background(), "GET", foreign.URL+"/999/boards.json", nil)
			assertUsage(t, err)
			if n := len(foreign.requests()); n != 0 {
				t.Fatalf("foreign origin got %d requests, want none", n)
			}
			if tokens.calls != 0 {
				t.Fatalf("token fetched %d times, want 0", tokens.calls)
			}
		})
	}
}

// buildURL, the chokepoint every path argument goes through, refuses an
// absolute URL off the API origin and passes one on it.
func TestBuildURLHoldsAbsoluteURLsToTheAPIOrigin(t *testing.T) {
	client := NewClient(&Config{BaseURL: "https://api.example.test"}, &StaticTokenProvider{Token: "t"})
	for _, foreign := range []string{
		"https://evil.example.test/999/boards.json",
		"https://api.example.test:8443/999/boards.json",
		"https://api.example.test.evil.example/999/boards.json",
	} {
		_, err := client.buildURL(foreign)
		assertUsage(t, err)
	}
	// Userinfo is refused on the API origin too, and never echoed: net/http would
	// send it as Basic Authorization.
	for _, withUser := range []string{
		"https://user:s3cret@api.example.test/999/boards.json",
		"https://user@api.example.test/999/boards.json",
	} {
		_, err := client.buildURL(withUser)
		assertUsage(t, err)
		if strings.Contains(err.Error(), "s3cret") || strings.Contains(err.Error(), "user@") || strings.Contains(err.Error(), "user:") {
			t.Fatalf("buildURL(%q) error echoes the userinfo: %v", withUser, err)
		}
	}
	for _, same := range []string{"https://api.example.test/999/boards.json", "https://API.example.test:443/x"} {
		if got, err := client.buildURL(same); err != nil || got != same {
			t.Fatalf("buildURL(%q) = %q, %v; want it unchanged", same, got, err)
		}
	}
}
