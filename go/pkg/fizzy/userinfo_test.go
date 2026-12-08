package fizzy

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
)

// countingRoundTripper counts what reaches the transport.
type countingRoundTripper struct {
	inner http.RoundTripper
	n     atomic.Int64
}

func (rt *countingRoundTripper) RoundTrip(r *http.Request) (*http.Response, error) {
	rt.n.Add(1)
	return rt.inner.RoundTrip(r)
}

// assertNoMarkers fails when err, anywhere in its chain, or any hook payload
// carries the userinfo or query markers.
func assertNoMarkers(t *testing.T, err error, hooks *requestRecordingHooks, markers ...string) {
	t.Helper()
	var texts []string
	for e := err; e != nil; e = errors.Unwrap(e) {
		texts = append(texts, e.Error(), fmt.Sprintf("%+v", e))
		var fe *Error
		if errors.As(e, &fe) {
			texts = append(texts, fe.Hint)
		}
	}
	for _, info := range hooks.infos {
		texts = append(texts, fmt.Sprintf("%+v", info))
	}
	for _, r := range hooks.results {
		texts = append(texts, fmt.Sprintf("%+v", r))
	}
	for _, text := range texts {
		for _, m := range markers {
			if strings.Contains(text, m) {
				t.Fatalf("%q carries %q", text, m)
			}
		}
	}
}

// The default executor refuses a URL carrying userinfo as usage before the
// credential provider or the wire is touched: net/http would send it as Basic
// Authorization.
func TestDefaultExecutor_RefusesUserinfoBeforeAuthOrWire(t *testing.T) {
	var served atomic.Int64
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		served.Add(1)
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte("{}"))
	}))
	defer srv.Close()
	tokens := &countingTokenProvider{}
	rt := &countingRoundTripper{inner: http.DefaultTransport}
	hooks := &requestRecordingHooks{}
	for name, auth := range map[string]AuthStrategy{"bearer": &BearerAuth{TokenProvider: tokens}, "cookie": &CookieAuth{TokenProvider: tokens}} {
		t.Run(name, func(t *testing.T) {
			d := NewDefaultExecutor(&Config{BaseURL: srv.URL}, nil, WithAuthStrategy(auth), WithTransport(rt), WithHooks(hooks))
			target := strings.Replace(srv.URL, "http://", "http://user:SECRETPW@", 1) + "/999/boards.json?sig=QMARK"
			resp, err := d.Execute(context.Background(), &ExecutorRequest{Method: "GET", URL: mustParseURL(t, target), Header: http.Header{}, Idempotent: true})
			if resp != nil {
				_ = resp.Body.Close()
				t.Fatal("a response for a URL carrying userinfo")
			}
			if e := asError(t, err); e.Code != CodeUsage || e.Retryable {
				t.Fatalf("%+v", e)
			}
			if tokens.calls != 0 || rt.n.Load() != 0 || served.Load() != 0 {
				t.Fatalf("token fetched %d times, transport saw %d, server %d; want none", tokens.calls, rt.n.Load(), served.Load())
			}
			if len(hooks.infos) != 0 || len(hooks.results) != 0 {
				t.Fatalf("request hooks fired for a refused URL: %+v %+v", hooks.infos, hooks.results)
			}
			assertNoMarkers(t, err, hooks, "SECRETPW", "user:", "user@", "QMARK")
		})
	}
}

// The client refuses one the same way (requireAPIOrigin), on its own stack:
// under CookieAuth net/http would otherwise send the userinfo as Basic.
func TestClient_RefusesUserinfoOnTheAPIOrigin(t *testing.T) {
	var served atomic.Int64
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		served.Add(1)
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte("{}"))
	}))
	defer srv.Close()
	tokens := &countingTokenProvider{}
	hooks := &requestRecordingHooks{}
	c := NewClient(&Config{BaseURL: srv.URL}, nil, WithAuthStrategy(&CookieAuth{TokenProvider: tokens}), WithTransport(srv.Client().Transport), WithHooks(hooks))
	target := strings.Replace(srv.URL, "https://", "https://user:SECRETPW@", 1) + "/999/boards.json?sig=QMARK"
	_, err := c.Get(context.Background(), target)
	if e := asError(t, err); e.Code != CodeUsage {
		t.Fatalf("%+v", e)
	}
	if tokens.calls != 0 || served.Load() != 0 {
		t.Fatalf("token fetched %d times, server saw %d; want none", tokens.calls, served.Load())
	}
	assertNoMarkers(t, err, hooks, "SECRETPW", "user:", "user@", "QMARK")
}
