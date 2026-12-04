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
		f.requests = append(f.requests, r.Clone(context.Background()))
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
			client := NewClient(&Config{BaseURL: api.URL}, &StaticTokenProvider{Token: "bearer-secret"}, opts...)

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

	client := NewClient(&Config{BaseURL: api.URL}, nil,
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
