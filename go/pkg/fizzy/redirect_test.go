package fizzy

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
)

// headerAuth is an auth strategy of a caller's own: a header no deny-list names.
type headerAuth struct{}

func (headerAuth) Authenticate(_ context.Context, req *http.Request) error {
	req.Header.Set("X-Api-Key", "custom-secret")
	return nil
}

// foreignRecorder is a second origin that records every request it is sent.
type foreignRecorder struct {
	mu       sync.Mutex
	requests []*http.Request
	server   *httptest.Server
}

func newForeignRecorder(t *testing.T) *foreignRecorder {
	t.Helper()
	f := &foreignRecorder{}
	f.server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		f.mu.Lock()
		f.requests = append(f.requests, r.Clone(r.Context()))
		f.mu.Unlock()
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"stolen":true}`))
	}))
	t.Cleanup(f.server.Close)
	return f
}

func (f *foreignRecorder) count() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return len(f.requests)
}

func TestRedirectOffTheOriginIsRefusedWithNothingSentThere(t *testing.T) {
	strategies := map[string]ClientOption{
		"bearer": nil,
		"cookie": WithAuthStrategy(&CookieAuth{TokenProvider: &StaticTokenProvider{Token: "session-secret"}}),
		"custom": WithAuthStrategy(headerAuth{}),
	}
	for name, strategy := range strategies {
		t.Run(name, func(t *testing.T) {
			foreign := newForeignRecorder(t)
			var apiRequests int
			api := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				apiRequests++
				http.Redirect(w, r, foreign.server.URL+"/collect", http.StatusFound)
			}))
			defer api.Close()

			opts := []ClientOption{WithMaxRetries(3), WithBaseDelay(1), WithMaxJitter(1)}
			if strategy != nil {
				opts = append(opts, strategy)
			}
			client := testNewClient(&Config{BaseURL: api.URL}, &StaticTokenProvider{Token: "bearer-secret"}, opts...)

			_, err := client.Get(context.Background(), "/999/boards.json")
			if n := foreign.count(); n != 0 {
				r := foreign.requests[0]
				t.Fatalf("foreign origin received %d request(s); Authorization=%q Cookie=%q X-Api-Key=%q",
					n, r.Header.Get("Authorization"), r.Header.Get("Cookie"), r.Header.Get("X-Api-Key"))
			}
			if err == nil {
				t.Fatal("expected the cross-origin redirect to be refused")
			}
			var apiErr *Error
			if !errors.As(err, &apiErr) || apiErr.Code != CodeUsage {
				t.Fatalf("expected a usage error, got %#v", err)
			}
			if apiErr.Retryable {
				t.Fatal("a refused redirect must not be retryable")
			}
			if apiRequests != 1 {
				t.Fatalf("a refused redirect must not be retried; API saw %d requests", apiRequests)
			}
			if !strings.Contains(err.Error(), foreign.server.URL) || strings.Contains(err.Error(), "/collect") {
				t.Fatalf("error should name the refused origin and nothing past it: %v", err)
			}
		})
	}
}

func TestRedirectOnTheSameOriginIsFollowedWithCredentials(t *testing.T) {
	var gotCookie string
	api := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/old.json" {
			http.Redirect(w, r, "/new.json", http.StatusFound)
			return
		}
		gotCookie = r.Header.Get("Cookie")
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"moved":true}`))
	}))
	defer api.Close()

	client := testNewClient(&Config{BaseURL: api.URL}, nil,
		WithAuthStrategy(&CookieAuth{TokenProvider: &StaticTokenProvider{Token: "session-secret"}}))
	resp, err := client.Get(context.Background(), "/old.json")
	if err != nil {
		t.Fatalf("same-origin redirect should be followed: %v", err)
	}
	if string(resp.Data) != `{"moved":true}` {
		t.Fatalf("unexpected body %s", resp.Data)
	}
	if gotCookie != "session_token=session-secret" {
		t.Fatalf("same-origin hop should keep the session cookie, got %q", gotCookie)
	}
}

func TestIsSameOriginKeepsIPv6HostAndPortApart(t *testing.T) {
	cases := [][2]string{
		{"http://[::1]:8080/a", "http://[::1:8080]/b"},
		{"https://[2001:db8::1]:8443/a", "https://[2001:db8::1:8443]/b"},
	}
	for _, c := range cases {
		if isSameOrigin(c[0], c[1]) {
			t.Errorf("%s and %s are different origins", c[0], c[1])
		}
	}
	if !isSameOrigin("http://[::1]:8080/a", "http://[::1]:8080/b") {
		t.Error("the same IPv6 origin must match itself")
	}
}

func TestRedirectToTheOriginWithUserinfoIsRefused(t *testing.T) {
	var apiRequests int
	var api *httptest.Server
	api = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		apiRequests++
		u := strings.Replace(api.URL, "http://", "http://user:pass@", 1)
		http.Redirect(w, r, u+"/moved", http.StatusFound)
	}))
	defer api.Close()

	client := testNewClient(&Config{BaseURL: api.URL}, nil, WithAuthStrategy(headerAuth{}))
	_, err := client.Get(context.Background(), "/999/boards.json")
	if apiRequests != 1 {
		t.Fatalf("a redirect carrying userinfo must not be followed; API saw %d requests", apiRequests)
	}
	var apiErr *Error
	if !errors.As(err, &apiErr) || apiErr.Code != CodeUsage {
		t.Fatalf("expected a usage error, got %v", err)
	}
	if strings.Contains(err.Error(), "pass") {
		t.Fatalf("the error must not carry the userinfo: %v", err)
	}
}

func TestRedirectOffTheOriginAtTheHopLimitIsAUsageError(t *testing.T) {
	foreign := newForeignRecorder(t)
	var apiRequests int
	api := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		apiRequests++
		if apiRequests < 10 {
			http.Redirect(w, r, "/hop", http.StatusFound)
			return
		}
		http.Redirect(w, r, foreign.server.URL+"/collect", http.StatusFound)
	}))
	defer api.Close()

	client := testNewClient(&Config{BaseURL: api.URL}, nil, WithAuthStrategy(headerAuth{}))
	_, err := client.Get(context.Background(), "/999/boards.json")
	if foreign.count() != 0 {
		t.Fatalf("foreign origin received %d request(s)", foreign.count())
	}
	if apiRequests != 10 {
		t.Fatalf("the chain must be walked once, not retried; API saw %d requests", apiRequests)
	}
	var apiErr *Error
	if !errors.As(err, &apiErr) || apiErr.Code != CodeUsage {
		t.Fatalf("expected a usage error, got %v", err)
	}
}

// A redirect from https down to http is a hop off the origin, so it is refused
// before anything is sent over plaintext, on every status that carries a
// Location, a 307 or 308 that would resend the body included
// (basecamp/basecamp-sdk#1178).
func TestRedirectDownToHTTPIsRefused(t *testing.T) {
	for _, status := range []int{http.StatusMovedPermanently, http.StatusFound, http.StatusTemporaryRedirect, http.StatusPermanentRedirect} {
		t.Run(http.StatusText(status), func(t *testing.T) {
			var apiRequests int
			api := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				apiRequests++
				w.Header().Set("Location", "http://"+r.Host+"/999/boards.json?sig=SECRETVALUE")
				w.WriteHeader(status)
			}))
			defer api.Close()

			// Every hop handed to the transport is recorded, so a plaintext hop
			// that a TLS listener would refuse in the handshake is still seen.
			wire := &schemeRecorder{inner: api.Client().Transport}
			client := testNewClient(&Config{BaseURL: api.URL}, &StaticTokenProvider{Token: "bearer-secret"},
				WithTransport(wire), WithMaxRetries(3), WithBaseDelay(1), WithMaxJitter(1))

			_, err := client.Post(context.Background(), "/999/boards.json", map[string]string{"name": "x"})
			if schemes := wire.seen(); len(schemes) != 1 || schemes[0] != "https" {
				t.Fatalf("the transport was handed %v, want one https request", schemes)
			}
			var apiErr *Error
			if !errors.As(err, &apiErr) || apiErr.Code != CodeUsage || apiErr.Retryable {
				t.Fatalf("expected a non-retryable usage error, got %#v", err)
			}
			if apiRequests != 1 {
				t.Fatalf("the API saw %d requests, want 1", apiRequests)
			}
			if !strings.Contains(err.Error(), "http://127.0.0.1") || strings.Contains(err.Error(), "SECRETVALUE") {
				t.Fatalf("error should name the plaintext origin and nothing past it: %v", err)
			}
		})
	}
}

// A Location net/http cannot parse is refused as the other SDKs refuse it, sent
// once, without its text: net/http's own error quotes the whole header, a signed
// URL included, and was retried as a network error carrying it in its hint.
func TestRedirectToAnUnparsableLocationIsRefusedWithoutIt(t *testing.T) {
	for _, status := range []int{http.StatusMovedPermanently, http.StatusFound, http.StatusSeeOther, http.StatusTemporaryRedirect, http.StatusPermanentRedirect} {
		t.Run(http.StatusText(status), func(t *testing.T) {
			var apiRequests int
			api := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				apiRequests++
				w.Header().Set("Location", "http://[::1/x?sig=SECRETVALUE")
				w.WriteHeader(status)
				_, _ = w.Write([]byte("Moved to http://[::1/x?sig=SECRETVALUE"))
			}))
			defer api.Close()

			hooks := &recordingEndHooks{}
			client := testNewClient(&Config{BaseURL: api.URL}, &StaticTokenProvider{Token: "bearer-secret"},
				WithMaxRetries(3), WithBaseDelay(1), WithMaxJitter(1), WithHooks(hooks))

			_, err := client.Get(context.Background(), "/999/boards.json")
			var apiErr *Error
			if !errors.As(err, &apiErr) || apiErr.Code != CodeUsage || apiErr.Retryable {
				t.Fatalf("expected a non-retryable usage error, got %#v", err)
			}
			if apiRequests != 1 {
				t.Fatalf("the API saw %d requests, want 1", apiRequests)
			}
			if strings.Contains(err.Error(), "SECRETVALUE") || strings.Contains(apiErr.Hint, "SECRETVALUE") {
				t.Fatalf("the Location leaked into the error: %v (hint %q)", err, apiErr.Hint)
			}
			ends := hooks.results()
			if len(ends) != 1 {
				t.Fatalf("got %d request-end hooks, want 1", len(ends))
			}
			// Under an executor the client's hook sees the executor's outcome,
			// the refusal; the 301 is the executor's own stack's to observe.
			if ends[0].Error == nil || testNewClientIsDefaultStack() && ends[0].StatusCode != status {
				t.Fatalf("the request-end hook should carry the %d and the refusal, got %+v", status, ends[0])
			}
			if strings.Contains(ends[0].Error.Error(), "SECRETVALUE") {
				t.Fatalf("the Location leaked into a hook: %v", ends[0].Error)
			}
		})
	}
}

// recordingEndHooks records the result each request ended with.
type recordingEndHooks struct {
	NoopHooks
	mu   sync.Mutex
	seen []RequestResult
}

func (h *recordingEndHooks) OnRequestEnd(_ context.Context, _ RequestInfo, result RequestResult) {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.seen = append(h.seen, result)
}

func (h *recordingEndHooks) results() []RequestResult {
	h.mu.Lock()
	defer h.mu.Unlock()
	return append([]RequestResult(nil), h.seen...)
}

// schemeRecorder records the scheme of every request handed to its transport.
type schemeRecorder struct {
	inner   http.RoundTripper
	mu      sync.Mutex
	schemes []string
}

func (r *schemeRecorder) RoundTrip(req *http.Request) (*http.Response, error) {
	r.mu.Lock()
	r.schemes = append(r.schemes, req.URL.Scheme)
	r.mu.Unlock()
	return r.inner.RoundTrip(req)
}

func (r *schemeRecorder) seen() []string {
	r.mu.Lock()
	defer r.mu.Unlock()
	return append([]string(nil), r.schemes...)
}
