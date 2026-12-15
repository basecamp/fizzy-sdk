package fizzy

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// syncBuffer is a bytes.Buffer two loggers can share.
type syncBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *syncBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *syncBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

// flakyServer answers attempt 1 with a 503, drops attempt 2's connection (a
// network error, whose text names the URL), and answers attempt 3 with a 500.
func flakyServer(t *testing.T) (*httptest.Server, *atomic.Int32) {
	t.Helper()
	var n atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch n.Add(1) % 3 {
		case 1:
			w.WriteHeader(http.StatusServiceUnavailable)
		case 2:
			conn, _, err := w.(http.Hijacker).Hijack()
			if err == nil {
				_ = conn.Close()
			}
		default:
			w.WriteHeader(http.StatusInternalServerError)
		}
	}))
	t.Cleanup(srv.Close)
	return srv, &n
}

// The shipped loggers (SlogHooks and WithLogger's debug lines) print a request
// path as its route: a segment that is a route literal is kept, any other is
// "*", and the query never appears. A device token in the path, or anything in
// a query, appears on no start, end, retry or error line.
func TestShippedLoggersPrintTheRouteNotThePath(t *testing.T) {
	const token = "fcm-TOKEN_abc:123"
	for _, underExecutor := range []bool{false, true} {
		name := "default stack"
		if underExecutor {
			name = "default executor"
		}
		t.Run(name, func(t *testing.T) {
			srv, sent := flakyServer(t)
			var out syncBuffer
			logger := slog.New(slog.NewTextHandler(&out, &slog.HandlerOptions{Level: slog.LevelDebug}))
			opts := []ClientOption{WithHooks(NewSlogHooks(logger)), WithLogger(logger),
				WithMaxRetries(3), WithBaseDelay(time.Millisecond), WithMaxJitter(time.Millisecond)}
			cfg := &Config{BaseURL: srv.URL}
			var client *Client
			if underExecutor {
				// The executor's own retries log through its client's hooks
				// and logger; the app's client logs the exchange as a whole.
				d := NewDefaultExecutor(cfg, &StaticTokenProvider{Token: "t"}, opts...)
				client = NewClient(cfg, nil, append(opts, WithExecutor(d))...)
			} else {
				client = NewClient(cfg, &StaticTokenProvider{Token: "t"}, opts...)
			}

			_, err := client.Devices().Unregister(context.Background(), "999", token)
			if err == nil {
				t.Fatal("expected the unregister to fail")
			}
			_, _ = client.ForAccount("999").Get(context.Background(), "/devices/"+token+".json?cursor=QUERY-SECRET#FRAGMENT-SECRET")
			if sent.Load() < 6 {
				t.Fatalf("the server saw %d request(s); the retries did not run", sent.Load())
			}

			logged := out.String()
			for _, line := range []string{"fizzy request start", "fizzy request failed", "fizzy request retry"} {
				if !strings.Contains(logged, line) {
					t.Errorf("no %q line was logged", line)
				}
			}
			for _, secret := range []string{"TOKEN_abc", "QUERY-SECRET", "FRAGMENT-SECRET", "cursor="} {
				if strings.Contains(logged, secret) {
					t.Errorf("the log carries %q:\n%s", secret, logged)
				}
			}
			for _, route := range []string{srv.URL + "/*/devices/*", srv.URL + "/*/devices/*.json"} {
				if !strings.Contains(logged, route) {
					t.Errorf("the log should name the route %q:\n%s", route, logged)
				}
			}
		})
	}
}

func TestLogURLKeepsRouteLiteralsOnly(t *testing.T) {
	for raw, want := range map[string]string{
		"https://fizzy.example/999/devices/abc":                   "https://fizzy.example/*/devices/*",
		"https://fizzy.example/999/boards/x7.json":                "https://fizzy.example/*/boards/*.json",
		"https://fizzy.example/999/boards.json?page=2&cursor=s#f": "https://fizzy.example/*/boards.json",
		"https://fizzy.example/my/identity.json":                  "https://fizzy.example/my/identity.json",
		"https://fizzy.example/999/cards/5/comments/":             "https://fizzy.example/*/cards/*/comments/",
		"https://fizzy.example/a%2Fdevices/devices":               "https://fizzy.example/*/devices",
		"https://user:pass@fizzy.example/999/boards.json":         "https://fizzy.example/*/boards.json",
		"https://fizzy.example":                                   "https://fizzy.example",
		"://bad":                                                  "unparsable",
	} {
		if got := logURL(raw); got != want {
			t.Errorf("logURL(%q) = %q, want %q", raw, got, want)
		}
	}
}

// An operation's error, as a caller's resilience wrapper hands it to
// SlogHooks.OnOperationEnd, logs with its URL projected as the request lines'
// are: a network error's text names the request's URL.
func TestSlogHooksProjectAnOperationsError(t *testing.T) {
	var out syncBuffer
	hooks := NewSlogHooks(slog.New(slog.NewTextHandler(&out, nil)), WithLevel(slog.LevelInfo))
	cause := &url.Error{Op: "Delete", URL: "https://fizzy.example/999/devices/fcm-TOKEN_abc:123", Err: errors.New("connection reset")}
	err := networkError(cause, "https://fizzy.example")
	if !strings.Contains(err.Error(), "TOKEN_abc") {
		t.Fatalf("probe: the network error should name the API path: %v", err)
	}
	hooks.OnOperationEnd(context.Background(), OperationInfo{Service: "Devices", Operation: "Unregister"}, err, time.Millisecond)
	if logged := out.String(); strings.Contains(logged, "TOKEN_abc") || !strings.Contains(logged, "/*/devices/*") {
		t.Fatalf("the operation error should log projected:\n%s", logged)
	}
}

// A caller's wrapper may join several attempts' errors (errors.Join, or a
// %w-twice fmt.Errorf): every branch's URL is projected, not only the first.
func TestSlogHooksProjectEveryBranchOfAJoinedError(t *testing.T) {
	first := &url.Error{Op: "Delete", URL: "https://fizzy.example/999/devices/fcm-TOKEN_one", Err: errors.New("connection reset")}
	second := &url.Error{Op: "Delete", URL: "https://fizzy.example/999/devices/fcm-TOKEN_two", Err: errors.New("connection reset")}
	for name, err := range map[string]error{
		"join":    fmt.Errorf("unregister: %w", errors.Join(first, second)),
		"errorf2": fmt.Errorf("unregister: %w; %w", first, second),
	} {
		var out syncBuffer
		hooks := NewSlogHooks(slog.New(slog.NewTextHandler(&out, nil)), WithLevel(slog.LevelInfo))
		hooks.OnOperationEnd(context.Background(), OperationInfo{Service: "Devices", Operation: "Unregister"}, err, time.Millisecond)
		if logged := out.String(); strings.Contains(logged, "TOKEN_") || strings.Count(logged, "/*/devices/*") != 2 {
			t.Fatalf("%s: every joined branch should log projected:\n%s", name, logged)
		}
	}
}

// One URL extending another (a longer path, a query) is projected whole, not
// cut at the shorter one's end.
func TestSlogHooksProjectOverlappingURLsWhole(t *testing.T) {
	short := &url.Error{Op: "Delete", URL: "https://fizzy.example/999/devices/fcm-TOKEN", Err: errors.New("connection reset")}
	long := &url.Error{Op: "Get", URL: "https://fizzy.example/999/devices/fcm-TOKEN-PRIVATE_SUFFIX?cursor=QUERY_SECRET", Err: errors.New("connection reset")}
	for name, err := range map[string]error{
		"short first": errors.Join(short, long),
		"long first":  errors.Join(long, short),
	} {
		var out syncBuffer
		hooks := NewSlogHooks(slog.New(slog.NewTextHandler(&out, nil)), WithLevel(slog.LevelInfo))
		hooks.OnOperationEnd(context.Background(), OperationInfo{Service: "Devices", Operation: "Unregister"}, err, time.Millisecond)
		if logged := out.String(); strings.Contains(logged, "TOKEN") || strings.Contains(logged, "QUERY_SECRET") {
			t.Fatalf("%s: overlapping URLs should log projected whole:\n%s", name, logged)
		}
	}
}

// A transport's error that exposes its *url.Error through As alone, with no
// Unwrap, still logs projected, alone or as one branch of a join.
func TestSlogHooksProjectAnAsOnlyURLError(t *testing.T) {
	device := &url.Error{Op: "Delete", URL: "https://fizzy.example/999/devices/fcm-TOKEN_as", Err: errors.New("connection reset")}
	other := &url.Error{Op: "Delete", URL: "https://fizzy.example/999/devices/fcm-TOKEN_other", Err: errors.New("connection reset")}
	for name, err := range map[string]error{
		"alone":  &asOnlyError{target: device},
		"joined": errors.Join(other, &asOnlyError{target: device}),
	} {
		var out syncBuffer
		hooks := NewSlogHooks(slog.New(slog.NewTextHandler(&out, nil)), WithLevel(slog.LevelInfo))
		hooks.OnRequestEnd(context.Background(), RequestInfo{Method: "DELETE", URL: "https://fizzy.example/*/devices/*", Attempt: 1},
			RequestResult{Error: err})
		if logged := out.String(); strings.Contains(logged, "TOKEN_") {
			t.Fatalf("%s: an As-only *url.Error should log projected:\n%s", name, logged)
		}
	}
}

// countingLeafError is the innermost error of a chain: it counts how often a walk
// asks it for what it wraps, and stops the test once a walk has come back to
// it more often than a linear walk could.
type countingLeafError struct {
	t      *testing.T
	visits int
}

func (e *countingLeafError) Error() string { return "connection reset" }

func (e *countingLeafError) Unwrap() error {
	e.visits++
	if e.visits > 4 {
		e.t.Fatalf("the walk reached the innermost error %d times; each node should be visited once", e.visits)
	}
	return nil
}

// A chain of nested *url.Errors (a proxy's error wrapping another's, thirty
// deep) is walked once, each node a single time, and every level's URL still
// logs projected.
func TestSlogHooksWalkNestedURLErrorsOnce(t *testing.T) {
	leaf := &countingLeafError{t: t}
	var err error = leaf
	for i := range 30 {
		err = &url.Error{Op: "Get", URL: fmt.Sprintf("https://fizzy.example/999/devices/fcm-TOKEN_%d", i), Err: err}
	}
	var out syncBuffer
	hooks := NewSlogHooks(slog.New(slog.NewTextHandler(&out, nil)), WithLevel(slog.LevelInfo))
	hooks.OnRequestEnd(context.Background(), RequestInfo{Method: "GET", URL: "https://fizzy.example/*/devices/*", Attempt: 1},
		RequestResult{Error: err})
	if leaf.visits != 1 {
		t.Fatalf("the walk reached the innermost error %d times, want 1", leaf.visits)
	}
	if logged := out.String(); strings.Contains(logged, "TOKEN_") || strings.Count(logged, "/*/devices/*") < 30 {
		t.Fatalf("every nested URL should log projected:\n%s", logged)
	}
}
