package fizzy

import (
	"context"
	"net/http"
	"net/http/cookiejar"
	"net/http/httptest"
	"net/url"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

// countingTransport is a caller's RoundTripper that counts what it carries.
type countingTransport struct {
	inner http.RoundTripper
	n     atomic.Int32
}

func (t *countingTransport) RoundTrip(req *http.Request) (*http.Response, error) {
	t.n.Add(1)
	return t.inner.RoundTrip(req)
}

// newClientOrRefusal runs NewClient with no token provider, reporting a panic's value in place of a
// client.
func newClientOrRefusal(cfg *Config, opts ...ClientOption) (c *Client, refused any) {
	defer func() { refused = recover() }()
	return NewClient(cfg, nil, opts...), nil
}

// requireUsageRefusal fails unless refused is the usage *Error NewClient
// panics with, naming want.
func requireUsageRefusal(t *testing.T, refused any, want string) {
	t.Helper()
	err, ok := refused.(*Error)
	if !ok || err.Code != CodeUsage || !strings.Contains(err.Error(), want) {
		t.Fatalf("NewClient should refuse with a usage error naming %q, got %#v", want, refused)
	}
}

// The caller's client is not ignored: its Transport carries every request and
// its Timeout bounds it, on the default stack and under a default executor.
func TestWithHTTPClient_TransportAndTimeoutAreUsed(t *testing.T) {
	release := make(chan struct{})
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/999/slow.json" {
			select {
			case <-release:
			case <-r.Context().Done():
			}
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{}`))
	}))
	defer srv.Close()
	defer close(release)

	for name, build := range map[string]func(*Config, TokenProvider, ...ClientOption) *Client{
		"default stack":    NewClient,
		"default executor": defaultExecutorClient,
	} {
		t.Run(name, func(t *testing.T) {
			tr := &countingTransport{inner: http.DefaultTransport}
			caller := &http.Client{Transport: tr, Timeout: 150 * time.Millisecond}
			client := build(&Config{BaseURL: srv.URL}, &StaticTokenProvider{Token: "t"},
				WithHTTPClient(caller), WithMaxRetries(1))

			if _, err := client.Get(context.Background(), "/999/boards.json"); err != nil {
				t.Fatal(err)
			}
			if tr.n.Load() != 1 {
				t.Fatalf("the caller's Transport carried %d request(s), want 1", tr.n.Load())
			}

			start := time.Now()
			_, err := client.Get(context.Background(), "/999/slow.json")
			if elapsed := time.Since(start); err == nil || elapsed > 5*time.Second {
				t.Fatalf("the caller's Timeout should bound the request: err=%v after %v", err, elapsed)
			}
			if caller.Transport != tr || caller.Timeout != 150*time.Millisecond || caller.CheckRedirect != nil || caller.Jar != nil {
				t.Fatal("NewClient modified the caller's client")
			}
		})
	}
}

// WithTimeout and WithTransport, whatever their order, take the place of the
// caller's client's Timeout and Transport.
func TestWithHTTPClient_ExplicitOptionsWin(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{}`))
	}))
	defer srv.Close()

	callers, mine := &countingTransport{inner: http.DefaultTransport}, &countingTransport{inner: http.DefaultTransport}
	caller := &http.Client{Transport: callers, Timeout: time.Nanosecond}
	for _, opts := range [][]ClientOption{
		{WithTransport(mine), WithTimeout(5 * time.Second), WithHTTPClient(caller)},
		{WithHTTPClient(caller), WithTransport(mine), WithTimeout(5 * time.Second)},
	} {
		client := NewClient(&Config{BaseURL: srv.URL}, &StaticTokenProvider{Token: "t"}, opts...)
		if _, err := client.Get(context.Background(), "/999/boards.json"); err != nil {
			t.Fatalf("WithTimeout should replace the caller's Timeout: %v", err)
		}
	}
	if callers.n.Load() != 0 || mine.n.Load() != 2 {
		t.Fatalf("WithTransport should replace the caller's Transport: caller's carried %d, WithTransport's %d", callers.n.Load(), mine.n.Load())
	}
}

// A caller's CheckRedirect that waves every hop through cannot re-enable a
// cross-origin follow: NewClient refuses the client, and nothing reaches the
// foreign origin. The SDK's redirect policy is the only one.
func TestWithHTTPClient_CallerCheckRedirectCannotFollowOffTheOrigin(t *testing.T) {
	foreign := newForeignRecorder(t)
	api := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, foreign.server.URL+"/collect", http.StatusFound)
	}))
	defer api.Close()

	caller := &http.Client{CheckRedirect: func(*http.Request, []*http.Request) error { return nil }}
	client, refused := newClientOrRefusal(&Config{BaseURL: api.URL},
		WithHTTPClient(caller),
		WithAuthStrategy(&CookieAuth{TokenProvider: &StaticTokenProvider{Token: "session-secret"}}))
	if client != nil {
		resp, err := client.Get(context.Background(), "/999/boards.json")
		if err == nil {
			t.Errorf("the cross-origin hop was taken as the answer: %s", resp.Data)
		}
	}
	if n := foreign.count(); n != 0 {
		t.Fatalf("foreign origin received %d request(s); Cookie=%q", n, foreign.requests[0].Header.Get("Cookie"))
	}
	requireUsageRefusal(t, refused, "CheckRedirect")
}

// A caller's cookie Jar never carries the session cookie across a redirect to
// another origin, another port of the API host included (a jar scopes cookies
// by domain, not origin, and net/http adds them after CheckRedirect runs):
// NewClient refuses a client with a Jar.
func TestWithHTTPClient_CallerJarCannotCarryTheSessionOffTheOrigin(t *testing.T) {
	foreign := newForeignRecorder(t) // 127.0.0.1, another port
	api := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.SetCookie(w, &http.Cookie{Name: "session_token", Value: "jar-secret", Path: "/"})
		http.Redirect(w, r, foreign.server.URL+"/collect", http.StatusFound)
	}))
	defer api.Close()

	jar, err := cookiejar.New(nil)
	if err != nil {
		t.Fatal(err)
	}
	apiURL, _ := url.Parse(api.URL)
	jar.SetCookies(apiURL, []*http.Cookie{{Name: "session_token", Value: "jar-secret", Path: "/"}})

	client, refused := newClientOrRefusal(&Config{BaseURL: api.URL},
		WithHTTPClient(&http.Client{Jar: jar}),
		WithAuthStrategy(&CookieAuth{TokenProvider: &StaticTokenProvider{Token: "session-secret"}}))
	if client != nil {
		_, _ = client.Get(context.Background(), "/999/boards.json")
	}
	for _, r := range foreign.requests {
		if c := r.Header.Get("Cookie"); strings.Contains(c, "secret") {
			t.Fatalf("the session cookie reached another origin: %q", c)
		}
	}
	requireUsageRefusal(t, refused, "Jar")
}

// WithHTTPClient(nil) is ignored, and a client given with it is refused
// beside WithExecutor, whatever it holds.
func TestWithHTTPClient_NilAndExecutor(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{}`))
	}))
	defer srv.Close()

	tr := &countingTransport{inner: http.DefaultTransport}
	client := NewClient(&Config{BaseURL: srv.URL}, &StaticTokenProvider{Token: "t"},
		WithHTTPClient(&http.Client{Transport: tr}), WithHTTPClient(nil))
	if _, err := client.Get(context.Background(), "/999/boards.json"); err != nil || tr.n.Load() != 1 {
		t.Fatalf("WithHTTPClient(nil) should leave the earlier client: err=%v, carried %d", err, tr.n.Load())
	}

	d := NewDefaultExecutor(&Config{BaseURL: srv.URL}, &StaticTokenProvider{Token: "t"})
	_, refused := newClientOrRefusal(&Config{BaseURL: srv.URL}, WithExecutor(d), WithHTTPClient(&http.Client{}))
	requireUsageRefusal(t, refused, "WithHTTPClient")
	_, refused = newClientOrRefusal(&Config{BaseURL: srv.URL}, WithExecutor(d), WithTransport(nil))
	requireUsageRefusal(t, refused, "WithTransport")
}

// A negative Timeout on the caller's client is refused as WithTimeout's is.
func TestWithHTTPClient_NegativeTimeoutPanics(t *testing.T) {
	_, refused := newClientOrRefusal(&Config{BaseURL: "https://fizzy.example"},
		WithHTTPClient(&http.Client{Timeout: -time.Second}))
	if s, ok := refused.(string); !ok || !strings.Contains(s, "timeout must be positive") {
		t.Fatalf("want the timeout panic, got %#v", refused)
	}
}
