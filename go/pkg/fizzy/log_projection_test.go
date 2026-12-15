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

// hookLogs is what SlogHooks logs for a request to requestURL that failed
// with err, at each hook that logs an error: OnRequestEnd, OnRetry and
// OnOperationEnd, which has no request URL.
func hookLogs(t *testing.T, requestURL string, err error) map[string]string {
	t.Helper()
	logs := map[string]string{}
	for name, log := range map[string]func(*SlogHooks){
		"request end": func(h *SlogHooks) {
			h.OnRequestEnd(context.Background(), RequestInfo{Method: "GET", URL: requestURL, Attempt: 1}, RequestResult{Error: err})
		},
		"retry": func(h *SlogHooks) {
			h.OnRetry(context.Background(), RequestInfo{Method: "GET", URL: requestURL, Attempt: 1}, 2, err)
		},
		"operation end": func(h *SlogHooks) {
			h.OnOperationEnd(context.Background(), OperationInfo{Service: "Devices", Operation: "Unregister"}, err, time.Millisecond)
		},
	} {
		var out syncBuffer
		hooks := NewSlogHooks(slog.New(slog.NewTextHandler(&out, nil)), WithLevel(slog.LevelInfo))
		logsWithin(t, func() { log(hooks) })
		logs[name] = out.String()
	}
	return logs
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

// selfUnwrapError unwraps to itself: errors.Is and errors.As never return on it.
type selfUnwrapError struct{ text string }

func (e *selfUnwrapError) Error() string { return e.text }

func (e *selfUnwrapError) Unwrap() error { return e }

// failingTransport fails every request without sending it.
type failingTransport struct{}

func (failingTransport) RoundTrip(*http.Request) (*http.Response, error) {
	return nil, errors.New("connection reset")
}

// netHTTPError is the *url.Error net/http itself returns for a request to
// rawURL that its transport failed, which quotes the URL with %q.
func netHTTPError(t *testing.T, rawURL string) (string, error) {
	t.Helper()
	req, err := http.NewRequestWithContext(context.Background(), http.MethodGet, rawURL, nil)
	if err != nil {
		t.Fatal(err)
	}
	resp, err := (&http.Client{Transport: failingTransport{}}).Do(req)
	if resp != nil {
		resp.Body.Close()
	}
	var uerr *url.Error
	if !errors.As(err, &uerr) {
		t.Fatalf("probe: net/http should return a *url.Error: %v", err)
	}
	return req.URL.String(), err
}

// The shipped loggers log no error's text, so a secret an error carries, in
// any spelling and in an error of any shape, appears on no line that logs it:
// for each case, the request end, retry and operation end lines carry no part
// of the secret (its distinctive core, which survives every encoding), and
// logging returns. The secrets: a device token in a path, a query value, a
// URL a query carries.
func TestShippedLoggersLogNoErrorText(t *testing.T) {
	nested := func() error {
		err := errors.New("connection reset")
		for i := range 30 {
			err = &url.Error{Op: "Get", URL: fmt.Sprintf("https://fizzy.example/999/devices/fcm-SECRET_%d", i), Err: err}
		}
		return err
	}
	device := func(token string) *url.Error {
		return &url.Error{Op: "Delete", URL: "https://fizzy.example/999/devices/" + token, Err: errors.New("connection reset")}
	}
	selfReferential := func() error {
		target := &url.Error{Op: "Delete", URL: "https://fizzy.example/999/devices/fcm-SECRET_loop"}
		loop := &asOnlyError{target: target}
		target.Err = loop
		return loop
	}
	const nextURL = "https://fizzy.example/999/boards.json?token=SECRET-prefix&next=https%3A%2F%2Fexample.com%2FSECRET-private"
	type tc struct {
		url string
		err error
	}
	cases := map[string]tc{
		"nested *url.Errors":      {"https://fizzy.example/999/devices/fcm-SECRET_29", nested()},
		"As-only *url.Error":      {device("fcm-SECRET_as").URL, &asOnlyError{target: device("fcm-SECRET_as")}},
		"As-only, joined":         {device("fcm-SECRET_as").URL, errors.Join(device("fcm-SECRET_other"), &asOnlyError{target: device("fcm-SECRET_as")})},
		"joined":                  {device("fcm-SECRET_one").URL, fmt.Errorf("unregister: %w", errors.Join(device("fcm-SECRET_one"), device("fcm-SECRET_two")))},
		"joined by %w twice":      {device("fcm-SECRET_one").URL, fmt.Errorf("unregister: %w; %w", device("fcm-SECRET_one"), device("fcm-SECRET_two"))},
		"overlapping URLs":        {device("fcm-SECRET").URL, errors.Join(device("fcm-SECRET"), &url.Error{Op: "Get", URL: "https://fizzy.example/999/devices/fcm-SECRET-SUFFIX?cursor=SECRET_Q", Err: errors.New("x")})},
		"As and Unwrap":           {device("fcm-SECRET_both").URL, &asAndUnwrapError{target: device("fcm-SECRET_both"), cause: errors.New("connection reset")}},
		"self-referential As":     {"https://fizzy.example/999/devices/fcm-SECRET_loop", selfReferential()},
		"self-referential Unwrap": {"https://fizzy.example/999/devices/fcm-SECRET_cycle", &selfUnwrapError{text: "push to fcm-SECRET_cycle failed"}},
		"network error":           {device("fcm-SECRET_net").URL, networkError(device("fcm-SECRET_net"), "https://fizzy.example")},
		"token outside a URL":     {"https://fizzy.example/999/users/5/email_addresses/SECRET-mail/confirmation.json", errors.New("token SECRET-mail expired")},
		"decoded next= URL":       {nextURL, errors.New("rejected token=SECRET-prefix&next=https://example.com/SECRET-private")},
		"encoded next= URL":       {nextURL, errors.New("login at " + url.QueryEscape(nextURL) + " refused")},
		"double-quoted query":     {`https://fizzy.example/999/boards.json?cursor="SECRET_Q"`, &url.Error{Op: "Get", URL: `https://fizzy.example/999/boards.json?cursor="SECRET_Q"`, Err: errors.New("connection reset")}},
		"apostrophe query":        {`https://fizzy.example/999/boards.json?cursor='SECRET_Q'`, &url.Error{Op: "Get", URL: `https://fizzy.example/999/boards.json?cursor='SECRET_Q'`, Err: errors.New("connection reset")}},
		// r4931906397: at OnOperationEnd, with no request URL, a quoted query
		// value, apostrophe or escaped double quote.
		"operation end, apostrophe":           {"", &url.Error{Op: "Get", URL: `https://fizzy.example/999/boards.json?cursor='SECRET_Q'`, Err: errors.New("connection reset")}},
		"operation end, escaped double quote": {"", fmt.Errorf("list boards: %w", &url.Error{Op: "Get", URL: `https://fizzy.example/999/boards.json?cursor="SECRET_Q"`, Err: errors.New("connection reset")})},
		// r4931906477: a value spelled in another encoding than the request
		// sent it in: a device token sent path-escaped and named
		// query-escaped, and a query value sent with + and named with %20.
		"token query-escaped, sent path-escaped": {"https://fizzy.example/999/devices/" + url.PathEscape("fcm SECRET?x"), errors.New("push " + url.QueryEscape("fcm SECRET?x") + " refused")},
		"query value %20, sent +":                {"https://fizzy.example/999/boards.json?cursor=SECRET+token", errors.New("cursor " + url.PathEscape("SECRET token") + " rejected")},
	}
	for name, raw := range map[string]string{
		"double quote": `https://fizzy.example/999/boards.json?cursor="SECRET_Q"&page=x`,
		"apostrophe":   `https://fizzy.example/999/boards.json?cursor='SECRET_Q'&page=x`,
		"backslash":    `https://fizzy.example/999/boards.json?cursor=SECRET_Q\"x`,
	} {
		requestURL, err := netHTTPError(t, raw)
		cases["net/http *url.Error, "+name] = tc{requestURL, err}
	}
	for name, c := range cases {
		if !strings.Contains(c.err.Error(), "SECRET") {
			t.Fatalf("%s: probe: the error should carry the secret: %v", name, c.err)
		}
		for hook, logged := range hookLogs(t, c.url, c.err) {
			if logged == "" {
				t.Errorf("%s, %s: nothing was logged", name, hook)
			}
			if strings.Contains(logged, "SECRET") {
				t.Errorf("%s, %s: the log carries the secret:\n%s", name, hook, logged)
			}
		}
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
