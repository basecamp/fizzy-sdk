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

// logsWithin runs log, which writes one hook's line, and fails the test if it
// has not returned within a few seconds: logging an error of any shape ends.
func logsWithin(t *testing.T, log func()) {
	t.Helper()
	done := make(chan struct{})
	go func() {
		defer close(done)
		log()
	}()
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("logging the error did not return")
	}
}

// requestEndLog is what SlogHooks logs at OnRequestEnd for a request to
// requestURL that failed with err.
func requestEndLog(t *testing.T, requestURL string, err error) string {
	t.Helper()
	var out syncBuffer
	hooks := NewSlogHooks(slog.New(slog.NewTextHandler(&out, nil)), WithLevel(slog.LevelInfo))
	logsWithin(t, func() {
		hooks.OnRequestEnd(context.Background(), RequestInfo{Method: "DELETE", URL: requestURL, Attempt: 1}, RequestResult{Error: err})
	})
	return out.String()
}

// A transport's error that exposes its *url.Error through As alone, with no
// Unwrap, logs with no token, alone or as one branch of a join.
func TestSlogHooksProjectAnAsOnlyURLError(t *testing.T) {
	device := &url.Error{Op: "Delete", URL: "https://fizzy.example/999/devices/fcm-TOKEN_as", Err: errors.New("connection reset")}
	other := &url.Error{Op: "Delete", URL: "https://fizzy.example/999/devices/fcm-TOKEN_other", Err: errors.New("connection reset")}
	for name, err := range map[string]error{
		"alone":  &asOnlyError{target: device},
		"joined": errors.Join(other, &asOnlyError{target: device}),
	} {
		if logged := requestEndLog(t, device.URL, err); strings.Contains(logged, "TOKEN_") {
			t.Fatalf("%s: an As-only *url.Error should log with no token:\n%s", name, logged)
		}
	}
}

// asAndUnwrapError exposes a *url.Error through As and unwraps to a cause
// that names no URL, rendering the URL itself.
type asAndUnwrapError struct {
	target *url.Error
	cause  error
}

func (e *asAndUnwrapError) Error() string {
	return "request " + e.target.URL + " failed: " + e.cause.Error()
}

func (e *asAndUnwrapError) Unwrap() error { return e.cause }

func (e *asAndUnwrapError) As(target any) bool {
	if p, ok := target.(**url.Error); ok {
		*p = e.target
		return true
	}
	return false
}

// An error with both As and Unwrap, whose As exposes a *url.Error its Unwrap
// never reaches, logs with no token.
func TestSlogHooksProjectAnAsAndUnwrapURLError(t *testing.T) {
	device := &url.Error{Op: "Delete", URL: "https://fizzy.example/999/devices/fcm-TOKEN_both", Err: errors.New("connection reset")}
	err := &asAndUnwrapError{target: device, cause: errors.New("connection reset")}
	if logged := requestEndLog(t, device.URL, err); strings.Contains(logged, "TOKEN_") {
		t.Fatalf("an As-and-Unwrap *url.Error should log with no token:\n%s", logged)
	}
}

// An As-only error whose exposed *url.Error wraps that same error again: a
// cycle a walk of the error tree could follow forever. Logging it returns,
// with no token.
func TestSlogHooksLogASelfReferentialError(t *testing.T) {
	device := &url.Error{Op: "Delete", URL: "https://fizzy.example/999/devices/fcm-TOKEN_loop"}
	loop := &asOnlyError{target: device}
	device.Err = loop
	if logged := requestEndLog(t, device.URL, loop); strings.Contains(logged, "TOKEN_") || !strings.Contains(logged, "/*/devices/*") {
		t.Fatalf("a self-referential error should log with no token:\n%s", logged)
	}
}

// A chain of nested *url.Errors (a proxy's error wrapping another's, thirty
// deep) logs every level's URL with no token.
func TestSlogHooksProjectNestedURLErrors(t *testing.T) {
	err := errors.New("connection reset")
	for i := range 30 {
		err = &url.Error{Op: "Get", URL: fmt.Sprintf("https://fizzy.example/999/devices/fcm-TOKEN_%d", i), Err: err}
	}
	if logged := requestEndLog(t, "https://fizzy.example/999/devices/fcm-TOKEN_29", err); strings.Contains(logged, "TOKEN_") || strings.Count(logged, "/*/devices/*") < 30 {
		t.Fatalf("every nested URL should log with no token:\n%s", logged)
	}
}

// A request's own secrets are redacted wherever its error names them, in a
// URL or not, escaped as sent or not: a device or email address token in the
// path, the query, the fragment and the URL's password.
func TestSlogHooksRedactTheRequestsSecrets(t *testing.T) {
	for name, tc := range map[string]struct{ url, text string }{
		"device token":        {"https://fizzy.example/999/devices/fcm%20TOKEN:x", "push fcm TOKEN:x refused; retried fcm%20TOKEN:x"},
		"email address token": {"https://fizzy.example/999/users/5/email_addresses/TOKEN-mail/confirmation.json", "token TOKEN-mail expired"},
		"query and fragment":  {"https://fizzy.example/999/boards.json?cursor=TOKEN%2Bq#TOKEN-frag", "cursor=TOKEN+q or cursor=TOKEN%2Bq at TOKEN-frag"},
		"password":            {"https://user:TOKEN-pass@fizzy.example/999/boards.json", "auth TOKEN-pass refused"},
	} {
		if logged := requestEndLog(t, tc.url, errors.New(tc.text)); strings.Contains(logged, "TOKEN") || !strings.Contains(logged, redactedText) {
			t.Errorf("%s: the request's secret should log redacted:\n%s", name, logged)
		}
	}
	// Values that are not secrets, an account or a card number, are left as they are.
	if logged := requestEndLog(t, "https://fizzy.example/999/cards/5", errors.New("card 5 of account 999 is gone")); !strings.Contains(logged, "card 5 of account 999") {
		t.Errorf("an id should log as it is:\n%s", logged)
	}
}

// The secret path parameters are the route table's token parameters; a new
// one named otherwise would print in an error that names it outside a URL.
func TestSecretPathParamsAreTheRouteTablesTokens(t *testing.T) {
	found := map[string]bool{}
	for _, route := range URLRoutes() {
		for name := range route.Params {
			if isSecretPathParam(name) {
				found[name] = true
			}
		}
	}
	if len(found) != 2 || !found["deviceToken"] || !found["emailAddressToken"] {
		t.Fatalf("secret path parameters: %v, want deviceToken and emailAddressToken", found)
	}
}

// tokenNamingTransport fails every request with an error that names the
// request's device token outside any URL, as a custom transport may.
type tokenNamingTransport struct{}

func (tokenNamingTransport) RoundTrip(req *http.Request) (*http.Response, error) {
	segments := strings.Split(req.URL.Path, "/")
	return nil, fmt.Errorf("device %s: %w", segments[len(segments)-1], errors.New("connection reset"))
}

// Through a real client, an Unregister whose transport names the device token
// outside a URL logs no token on any request, retry or debug line.
func TestShippedLoggersRedactATokenATransportNames(t *testing.T) {
	const token = "fcm-TOKEN_e2e"
	var out syncBuffer
	logger := slog.New(slog.NewTextHandler(&out, &slog.HandlerOptions{Level: slog.LevelDebug}))
	client := NewClient(&Config{BaseURL: "https://fizzy.example"}, &StaticTokenProvider{Token: "t"},
		WithHooks(NewSlogHooks(logger)), WithLogger(logger), WithTransport(tokenNamingTransport{}),
		WithMaxRetries(2), WithBaseDelay(time.Millisecond), WithMaxJitter(time.Millisecond))
	if _, err := client.Devices().Unregister(context.Background(), "999", token); err == nil || !strings.Contains(err.Error(), token) {
		t.Fatalf("probe: the transport's error should name the token: %v", err)
	}
	logged := out.String()
	for _, line := range []string{"fizzy request failed", "fizzy request retry", "retrying request"} {
		if !strings.Contains(logged, line) {
			t.Errorf("no %q line was logged:\n%s", line, logged)
		}
	}
	if strings.Contains(logged, "TOKEN") {
		t.Fatalf("the log carries the device token:\n%s", logged)
	}
}

// A request's secrets are redacted before any URL in the error is projected,
// so projecting a URL the query carries (a next= continuation, decoded in the
// error's text) can't change the text a secret is matched against; and a value
// the error spells encoded once more than sent, as inside another URL's
// next=, is redacted too.
func TestSlogHooksRedactASecretBesideAnEmbeddedURL(t *testing.T) {
	const requestURL = "https://fizzy.example/999/boards.json?token=TOKEN-prefix&next=https%3A%2F%2Fexample.com%2Fprivate"
	for name, text := range map[string]string{
		"decoded":         "rejected token=TOKEN-prefix&next=https://example.com/private",
		"encoded in next": "login at https%3A%2F%2Ffizzy.example%2F999%2Fboards.json%3Ftoken%3DTOKEN-prefix%26next%3Dhttps%253A%252F%252Fexample.com%252Fprivate refused",
	} {
		if logged := requestEndLog(t, requestURL, errors.New(text)); strings.Contains(logged, "TOKEN") || strings.Contains(logged, "private") {
			t.Errorf("%s: the request's query should log redacted:\n%s", name, logged)
		}
	}
}

// A query value holding a quote: *url.Error renders its URL with %q, which
// escapes a double quote, and a URL in text ends at either quote. The value is
// redacted in every spelling, whatever the URL pass makes of the rest.
func TestSlogHooksRedactAQuotedQueryValue(t *testing.T) {
	for name, requestURL := range map[string]string{
		"double quote": `https://fizzy.example/999/boards.json?cursor="QUERY_SECRET"`,
		"apostrophe":   `https://fizzy.example/999/boards.json?cursor='QUERY_SECRET'`,
	} {
		err := &url.Error{Op: "Get", URL: requestURL, Err: errors.New("connection reset")}
		if logged := requestEndLog(t, requestURL, err); strings.Contains(logged, "QUERY_SECRET") {
			t.Errorf("%s: the quoted query value should log redacted:\n%s", name, logged)
		}
	}
}

// failingTransport fails every request without sending it.
type failingTransport struct{}

func (failingTransport) RoundTrip(*http.Request) (*http.Response, error) {
	return nil, errors.New("connection reset")
}

// The *url.Error net/http itself returns, which quotes the URL with %q, logs
// with no query value, quote or no quote.
func TestSlogHooksRedactAQuotedURLFromNetHTTP(t *testing.T) {
	for name, requestURL := range map[string]string{
		"double quote": `https://fizzy.example/999/boards.json?cursor="QUERY_SECRET"&page=x`,
		"apostrophe":   `https://fizzy.example/999/boards.json?cursor='QUERY_SECRET'&page=x`,
		"backslash":    `https://fizzy.example/999/boards.json?cursor=QUERY_SECRET\"x`,
	} {
		req, err := http.NewRequestWithContext(context.Background(), http.MethodGet, requestURL, nil)
		if err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		resp, err := (&http.Client{Transport: failingTransport{}}).Do(req)
		if resp != nil {
			resp.Body.Close()
		}
		var uerr *url.Error
		if !errors.As(err, &uerr) || !strings.Contains(err.Error(), "QUERY_SECRET") {
			t.Fatalf("%s: probe: net/http should return a *url.Error naming the query: %v", name, err)
		}
		if logged := requestEndLog(t, req.URL.String(), err); strings.Contains(logged, "QUERY_SECRET") {
			t.Errorf("%s: net/http's *url.Error should log with no query value:\n%s", name, logged)
		}
	}
}
