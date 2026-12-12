package fizzy

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// redirectStatuses are every status net/http follows: 301, 302 and 303 turn a
// write into a GET, and 307 and 308 resend it with its body.
var redirectStatuses = []int{
	http.StatusMovedPermanently, http.StatusFound, http.StatusSeeOther,
	http.StatusTemporaryRedirect, http.StatusPermanentRedirect,
}

// writeCall is one write through the raw client.
type writeCall struct {
	method string
	do     func(*Client) (*Response, error)
}

var writeCalls = []writeCall{
	{http.MethodPost, func(c *Client) (*Response, error) {
		return c.Post(context.Background(), "/999/boards.json", map[string]string{"name": "x"})
	}},
	{http.MethodPatch, func(c *Client) (*Response, error) {
		return c.Patch(context.Background(), "/999/boards/1.json", map[string]string{"name": "x"})
	}},
	{http.MethodPut, func(c *Client) (*Response, error) {
		return c.Put(context.Background(), "/999/boards/1.json", map[string]string{"name": "x"})
	}},
	{http.MethodDelete, func(c *Client) (*Response, error) {
		return c.Delete(context.Background(), "/999/boards/1.json")
	}},
}

// writeRedirectAPI answers every request but one at its Location with status
// and a same-origin Location, and records what it saw.
type writeRedirectAPI struct {
	srv  *httptest.Server
	mu   sync.Mutex
	seen []string
}

const redirectLanded = "/999/boards/2.json"

func newWriteRedirectAPI(t *testing.T, status int) *writeRedirectAPI {
	t.Helper()
	a := &writeRedirectAPI{}
	a.srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = io.Copy(io.Discard, r.Body)
		a.mu.Lock()
		a.seen = append(a.seen, r.Method+" "+r.URL.Path)
		a.mu.Unlock()
		if r.URL.Path == redirectLanded {
			// What a follower would get back: a success, so following is
			// caught by the request count, never passed on a 200.
			w.Header().Set("Content-Type", "application/json")
			_, _ = io.WriteString(w, `{"id":"2","name":"Elsewhere"}`)
			return
		}
		w.Header().Set("Location", redirectLanded)
		w.Header().Set("X-Request-Id", fmt.Sprintf("req-%d", status))
		w.WriteHeader(status)
	}))
	t.Cleanup(a.srv.Close)
	return a
}

func (a *writeRedirectAPI) requests() []string {
	a.mu.Lock()
	defer a.mu.Unlock()
	return append([]string(nil), a.seen...)
}

// A same-origin redirect of a write is never followed, whatever its status:
// the 3xx surfaces as an api_error carrying its status and request id, sent
// once (PATCH, PUT and DELETE are retry-eligible, and are not retried), with
// nothing sent to the Location (basecamp-sdk SPEC §13 "Redirect Handling",
// conformance/tests/security.json).
func TestRedirectOfAWriteIsNeverFollowed(t *testing.T) {
	for _, status := range redirectStatuses {
		for _, call := range writeCalls {
			t.Run(fmt.Sprintf("%s %d", call.method, status), func(t *testing.T) {
				api := newWriteRedirectAPI(t, status)
				client := testNewClient(&Config{BaseURL: api.srv.URL}, &StaticTokenProvider{Token: "t"},
					WithMaxRetries(3), WithBaseDelay(time.Millisecond), WithMaxJitter(time.Millisecond))
				_, err := call.do(client)
				var apiErr *Error
				if !errors.As(err, &apiErr) || apiErr.Code != CodeAPI || apiErr.HTTPStatus != status {
					t.Fatalf("err = %#v, want an api_error carrying %d", err, status)
				}
				if apiErr.Retryable {
					t.Errorf("a write's %d is retryable, want not", status)
				}
				if want := fmt.Sprintf("req-%d", status); apiErr.RequestID != want {
					t.Errorf("RequestID = %q, want the 3xx's %q", apiErr.RequestID, want)
				}
				if seen := api.requests(); len(seen) != 1 || !strings.HasPrefix(seen[0], call.method+" ") || strings.HasSuffix(seen[0], redirectLanded) {
					t.Fatalf("requests = %q, want the write alone: its Location must never be requested", seen)
				}
			})
		}
	}
}

// A GET's and a HEAD's same-origin redirects are still followed.
func TestRedirectOfAReadIsStillFollowed(t *testing.T) {
	for _, status := range redirectStatuses {
		t.Run(fmt.Sprint(status), func(t *testing.T) {
			api := newWriteRedirectAPI(t, status)
			client := testNewClient(&Config{BaseURL: api.srv.URL}, &StaticTokenProvider{Token: "t"})
			resp, err := client.Get(context.Background(), "/999/boards/1.json")
			if err != nil {
				t.Fatalf("a read's same-origin %d should be followed: %v", status, err)
			}
			if string(resp.Data) != `{"id":"2","name":"Elsewhere"}` {
				t.Fatalf("body %s, want the Location's", resp.Data)
			}
			if seen := api.requests(); len(seen) != 2 || seen[1] != "GET "+redirectLanded {
				t.Fatalf("requests = %q, want the read and its hop", seen)
			}
		})
	}
	// HEAD has no raw-client method; the default executor sends one.
	api := newWriteRedirectAPI(t, http.StatusFound)
	d := NewDefaultExecutor(&Config{BaseURL: api.srv.URL}, &StaticTokenProvider{Token: "t"})
	resp, err := d.Execute(context.Background(), &ExecutorRequest{Method: http.MethodHead, URL: mustParseURL(t, api.srv.URL+"/999/boards/1.json"), Header: http.Header{}, Idempotent: true})
	if err != nil {
		t.Fatal(err)
	}
	_ = resp.Body.Close()
	if resp.StatusCode != http.StatusOK || len(api.requests()) != 2 {
		t.Fatalf("HEAD: status %d after %q, want the hop followed", resp.StatusCode, api.requests())
	}
}

// The default executor returns a write's 3xx as the response, unretried,
// whether it was handed the request directly or by a client on it.
func TestDefaultExecutor_ReturnsAWritesRedirect(t *testing.T) {
	for _, status := range redirectStatuses {
		t.Run(fmt.Sprint(status), func(t *testing.T) {
			api := newWriteRedirectAPI(t, status)
			d := NewDefaultExecutor(&Config{BaseURL: api.srv.URL}, &StaticTokenProvider{Token: "t"},
				WithBaseDelay(time.Millisecond), WithMaxJitter(time.Millisecond))
			// PATCH is idempotent, under the retry policy a client sends
			// with it: the write's redirect is its one answer.
			resp, err := d.Execute(context.Background(), &ExecutorRequest{
				Method: http.MethodPatch, URL: mustParseURL(t, api.srv.URL+"/999/boards/1.json"),
				Header: http.Header{"Content-Type": {"application/json"}}, Body: BytesBody("application/json", []byte(`{"name":"x"}`)),
				Idempotent:  true,
				RetryPolicy: RetryPolicy{MaxAttempts: 3, RetryOn: []int{429, 502, 503, 504}, BaseDelay: time.Millisecond, Backoff: "exponential"},
			})
			if err != nil {
				t.Fatalf("Execute: %v, want the %d", err, status)
			}
			_ = resp.Body.Close()
			if resp.StatusCode != status {
				t.Fatalf("status %d, want %d", resp.StatusCode, status)
			}
			if seen := api.requests(); len(seen) != 1 {
				t.Fatalf("requests = %q, want the write alone", seen)
			}
		})
	}
}

// The default executor's loopback exemption lets it send to a local server
// off its base origin; a read's redirect on that same loopback origin is
// followed, and a write's is returned, as on the base origin. The latitude
// is that origin's alone: a hop to another loopback port, or carrying
// userinfo, is still refused, with nothing sent there.
func TestDefaultExecutor_LoopbackRedirectStaysOnItsOrigin(t *testing.T) {
	d := NewDefaultExecutor(&Config{BaseURL: "https://fizzy.example"}, &StaticTokenProvider{Token: "t"})
	execute := func(method, rawURL string) (*http.Response, error) {
		var body *RequestBody
		if method != http.MethodGet {
			body = BytesBody("application/json", []byte(`{"name":"x"}`))
		}
		return d.Execute(context.Background(), &ExecutorRequest{Method: method, URL: mustParseURL(t, rawURL), Header: http.Header{}, Body: body, Idempotent: method == http.MethodGet})
	}

	api := newWriteRedirectAPI(t, http.StatusFound)
	resp, err := execute(http.MethodGet, api.srv.URL+"/999/boards/1.json")
	if err != nil {
		t.Fatalf("GET: %v, want the same-loopback hop followed", err)
	}
	_ = resp.Body.Close()
	if resp.StatusCode != http.StatusOK || len(api.requests()) != 2 {
		t.Fatalf("GET: status %d after %q, want the hop followed", resp.StatusCode, api.requests())
	}

	api = newWriteRedirectAPI(t, http.StatusTemporaryRedirect)
	resp, err = execute(http.MethodPost, api.srv.URL+"/999/boards.json")
	if err != nil {
		t.Fatalf("POST: %v, want the 307", err)
	}
	_ = resp.Body.Close()
	if resp.StatusCode != http.StatusTemporaryRedirect || len(api.requests()) != 1 {
		t.Fatalf("POST: status %d after %q, want the 307 unfollowed", resp.StatusCode, api.requests())
	}

	other := newForeignRecorder(t)
	for name, location := range map[string]string{
		"another loopback port": other.server.URL + "/collect",
		"userinfo":              "", // set per request below
	} {
		t.Run(name, func(t *testing.T) {
			var hits int
			var srv *httptest.Server
			srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				hits++
				loc := location
				if loc == "" {
					loc = strings.Replace(srv.URL, "http://", "http://user:pass@", 1) + "/moved"
				}
				w.Header().Set("Location", loc)
				w.WriteHeader(http.StatusFound)
			}))
			defer srv.Close()
			resp, err := execute(http.MethodGet, srv.URL+"/999/boards.json")
			if resp != nil {
				_ = resp.Body.Close()
			}
			var apiErr *Error
			if !errors.As(err, &apiErr) || apiErr.Code != CodeUsage {
				t.Fatalf("err = %#v, want the usage refusal", err)
			}
			if hits != 1 || other.count() != 0 {
				t.Fatalf("API saw %d, the other port %d; want 1 and 0", hits, other.count())
			}
		})
	}
}

// A write's 3xx is never resent, even under a policy whose RetryOn lists it:
// the executor returns it after one request, whatever MaxAttempts allows.
func TestDefaultExecutor_NeverRetriesAWritesRedirect(t *testing.T) {
	for _, tc := range []struct {
		method string
		status int
	}{
		{http.MethodPatch, http.StatusFound},
		{http.MethodPatch, http.StatusTemporaryRedirect},
		{http.MethodPost, http.StatusFound},
		{http.MethodPost, http.StatusTemporaryRedirect},
		{http.MethodPut, http.StatusPermanentRedirect},
		{http.MethodDelete, http.StatusSeeOther},
	} {
		t.Run(fmt.Sprintf("%s %d", tc.method, tc.status), func(t *testing.T) {
			api := newWriteRedirectAPI(t, tc.status)
			d := NewDefaultExecutor(&Config{BaseURL: api.srv.URL}, &StaticTokenProvider{Token: "t"},
				WithBaseDelay(time.Millisecond), WithMaxJitter(time.Millisecond))
			resp, err := d.Execute(context.Background(), &ExecutorRequest{
				Method: tc.method, URL: mustParseURL(t, api.srv.URL+"/999/boards/1.json"), Header: http.Header{},
				Body:       BytesBody("application/json", []byte(`{"name":"x"}`)),
				Idempotent: true,
				RetryPolicy: RetryPolicy{
					MaxAttempts: 3, BaseDelay: time.Millisecond, Backoff: "constant",
					RetryOn: []int{http.StatusMovedPermanently, http.StatusFound, http.StatusSeeOther, http.StatusTemporaryRedirect, http.StatusPermanentRedirect, http.StatusServiceUnavailable},
				},
			})
			if err != nil {
				t.Fatalf("err = %v, want the %d", err, tc.status)
			}
			_ = resp.Body.Close()
			if resp.StatusCode != tc.status {
				t.Fatalf("status %d, want the %d", resp.StatusCode, tc.status)
			}
			if got := api.requests(); len(got) != 1 {
				t.Fatalf("requests %q, want exactly one", got)
			}
		})
	}
}

// A request that started on loopback stays on its loopback origin for the
// whole chain: a hop on it is followed, but a further hop to the API origin
// (here another loopback server, the client's base) is refused, and nothing
// reaches it.
func TestDefaultExecutor_LoopbackChainCannotLeaveItsOrigin(t *testing.T) {
	var baseHits atomic.Int32
	base := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		baseHits.Add(1)
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, "{}")
	}))
	defer base.Close()
	var startHits atomic.Int32
	start := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		startHits.Add(1)
		switch r.URL.Path {
		case "/start":
			w.Header().Set("Location", "/next")
		default:
			w.Header().Set("Location", base.URL+"/999/boards/1")
		}
		w.WriteHeader(http.StatusFound)
	}))
	defer start.Close()

	d := NewDefaultExecutor(&Config{BaseURL: base.URL}, &StaticTokenProvider{Token: "t"})
	resp, err := d.Execute(context.Background(), &ExecutorRequest{Method: http.MethodGet, URL: mustParseURL(t, start.URL+"/start"), Header: http.Header{}, Idempotent: true})
	if resp != nil {
		_ = resp.Body.Close()
	}
	var apiErr *Error
	if !errors.As(err, &apiErr) || apiErr.Code != CodeUsage {
		t.Fatalf("err = %#v, want the usage refusal of the hop to the API origin", err)
	}
	if startHits.Load() != 2 || baseHits.Load() != 0 {
		t.Fatalf("the loopback origin saw %d, the API origin %d; want 2 and 0", startHits.Load(), baseHits.Load())
	}
}

// offOriginTransport answers every request to the base origin it fronts with
// a 302 to a loopback server, and sends anything else on.
type offOriginTransport struct{ location string }

func (o offOriginTransport) RoundTrip(req *http.Request) (*http.Response, error) {
	if req.URL.Host != "fizzy.example" {
		return http.DefaultTransport.RoundTrip(req)
	}
	if req.Body != nil {
		_ = req.Body.Close()
	}
	return &http.Response{StatusCode: http.StatusFound, Header: http.Header{"Location": {o.location}}, Body: http.NoBody, Request: req}, nil
}

// The loopback latitude is for a request sent to loopback: one sent to the
// base origin and redirected to a loopback server is refused, read or write.
func TestRedirectFromTheBaseOriginToLoopbackIsRefused(t *testing.T) {
	local := newForeignRecorder(t)
	for _, method := range []string{http.MethodGet, http.MethodPost} {
		t.Run(method, func(t *testing.T) {
			client := testNewClient(&Config{BaseURL: "https://fizzy.example"}, &StaticTokenProvider{Token: "t"},
				WithTransport(offOriginTransport{location: local.server.URL + "/collect"}), WithMaxRetries(1))
			var err error
			if method == http.MethodGet {
				_, err = client.Get(context.Background(), "/999/boards.json")
			} else {
				_, err = client.Post(context.Background(), "/999/boards.json", map[string]string{"name": "x"})
			}
			var apiErr *Error
			if !errors.As(err, &apiErr) || apiErr.Code != CodeUsage {
				t.Fatalf("err = %#v, want the usage refusal", err)
			}
			if local.count() != 0 {
				t.Fatalf("the loopback server received %d request(s)", local.count())
			}
		})
	}
}

// The usage refusals come before the write rule: a write redirected off the
// origin, to a Location carrying userinfo, or to one that does not parse, is
// the usage refusal it is for a read, never the 3xx as an api_error.
func TestRedirectOfAWriteKeepsTheUsageRefusalsFirst(t *testing.T) {
	foreign := newForeignRecorder(t)
	for name, location := range map[string]string{
		"off the origin": foreign.server.URL + "/collect",
		"userinfo":       "",
		"unparsable":     "http://[::1/x?sig=SECRETVALUE",
	} {
		for _, status := range []int{http.StatusFound, http.StatusTemporaryRedirect} {
			t.Run(fmt.Sprintf("%s %d", name, status), func(t *testing.T) {
				var hits int
				var api *httptest.Server
				api = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
					hits++
					_, _ = io.Copy(io.Discard, r.Body)
					loc := location
					if loc == "" {
						loc = strings.Replace(api.URL, "http://", "http://user:pass@", 1) + "/moved"
					}
					w.Header().Set("Location", loc)
					w.WriteHeader(status)
				}))
				defer api.Close()
				client := testNewClient(&Config{BaseURL: api.URL}, &StaticTokenProvider{Token: "t"}, WithMaxRetries(3), WithBaseDelay(1), WithMaxJitter(1))
				_, err := client.Patch(context.Background(), "/999/boards/1.json", map[string]string{"name": "x"})
				var apiErr *Error
				if !errors.As(err, &apiErr) || apiErr.Code != CodeUsage || apiErr.Retryable {
					t.Fatalf("err = %#v, want the non-retryable usage refusal", err)
				}
				if hits != 1 || foreign.count() != 0 {
					t.Fatalf("API saw %d, the foreign origin %d; want 1 and 0", hits, foreign.count())
				}
			})
		}
	}
}

// countedStream counts the opens and closes of a stream body.
type countedStream struct {
	mu            sync.Mutex
	opens, closes int
}

func (s *countedStream) open() (io.ReadCloser, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.opens++
	return &countedReader{Reader: strings.NewReader("payload"), s: s}, nil
}

type countedReader struct {
	io.Reader
	s    *countedStream
	once sync.Once
}

func (r *countedReader) Close() error {
	r.once.Do(func() {
		r.s.mu.Lock()
		r.s.closes++
		r.s.mu.Unlock()
	})
	return nil
}

// failsSecondOpen is a stream source whose every open after the first fails,
// as a file deleted, or a stream that cannot be replayed, after its send.
type failsSecondOpen struct {
	mu    sync.Mutex
	opens int
}

func (s *failsSecondOpen) open() (io.ReadCloser, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.opens++
	if s.opens > 1 {
		return nil, errors.New("source cannot be reopened")
	}
	return io.NopCloser(strings.NewReader("payload")), nil
}

// A write's 307 or 308 comes back as the 3xx with its request id, sent once,
// even when its body cannot be reopened: the refused hop never reopens it.
// An idempotent PUT included, which a network error in its place would retry.
func TestDefaultExecutor_WriteRedirectNeedsNoReopen(t *testing.T) {
	for _, tc := range []struct {
		method     string
		status     int
		idempotent bool
	}{
		{http.MethodPut, http.StatusTemporaryRedirect, true},
		{http.MethodPatch, http.StatusPermanentRedirect, true},
		{http.MethodPost, http.StatusTemporaryRedirect, false},
	} {
		t.Run(fmt.Sprintf("%s %d", tc.method, tc.status), func(t *testing.T) {
			var hits atomic.Int32
			api := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				hits.Add(1)
				_, _ = io.Copy(io.Discard, r.Body)
				w.Header().Set("Location", "/999/uploads/elsewhere")
				w.Header().Set("X-Request-Id", "req-reopen")
				w.WriteHeader(tc.status)
			}))
			defer api.Close()
			d := NewDefaultExecutor(&Config{BaseURL: api.URL}, &StaticTokenProvider{Token: "t"},
				WithBaseDelay(time.Millisecond), WithMaxJitter(time.Millisecond))
			src := &failsSecondOpen{}
			resp, err := d.Execute(context.Background(), &ExecutorRequest{
				Method: tc.method, URL: mustParseURL(t, api.URL+"/999/uploads/1"), Header: http.Header{},
				Body:        StreamBody("application/octet-stream", 7, src.open),
				Idempotent:  tc.idempotent,
				RetryPolicy: RetryPolicy{MaxAttempts: 3, BaseDelay: time.Millisecond, Backoff: "constant", RetryOn: []int{http.StatusServiceUnavailable}},
			})
			if err != nil {
				t.Fatalf("err = %v, want the %d", err, tc.status)
			}
			_ = resp.Body.Close()
			if resp.StatusCode != tc.status || resp.Header.Get("X-Request-Id") != "req-reopen" {
				t.Fatalf("status %d, request id %q; want the %d with req-reopen", resp.StatusCode, resp.Header.Get("X-Request-Id"), tc.status)
			}
			if hits.Load() != 1 {
				t.Fatalf("sent %d times, want once", hits.Load())
			}
			src.mu.Lock()
			defer src.mu.Unlock()
			if src.opens != 1 {
				t.Fatalf("source opened %d times, want once, for the send", src.opens)
			}
		})
	}
}

// The default executor's GetBody opens nothing until read, and then yields
// the body from its start: what a transport rewind reads.
func TestExecutorRequest_GetBodyOpensOnRead(t *testing.T) {
	s := &countedStream{}
	hr, err := (&ExecutorRequest{Method: http.MethodPut, URL: mustParseURL(t, "https://fizzy.example/x"), Header: http.Header{},
		Body: StreamBody("application/octet-stream", 7, s.open)}).NewHTTPRequest(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	_ = hr.Body.Close()
	unread, err := hr.GetBody()
	if err != nil {
		t.Fatal(err)
	}
	_ = unread.Close()
	reread, err := hr.GetBody()
	if err != nil {
		t.Fatal(err)
	}
	got, err := io.ReadAll(reread)
	_ = reread.Close()
	if err != nil || string(got) != "payload" {
		t.Fatalf("rewound body %q, %v; want payload", got, err)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.opens != 2 || s.closes != 2 {
		t.Fatalf("opened %d, closed %d; want the send's and the read rewind's, not the unread one's", s.opens, s.closes)
	}
}

// A refused 307 or 308 reopens no body: net/http calls GetBody for the hop
// before the redirect check refuses it, and the default executor's GetBody
// opens nothing until read, so the stream is opened once, for the send, and
// closed.
func TestRedirect_RefusedResendClosesReopenedBody(t *testing.T) {
	foreign := newForeignRecorder(t)
	for name, location := range map[string]string{
		"same origin": "/999/uploads/elsewhere",
		"off origin":  foreign.server.URL + "/collect",
	} {
		for _, status := range []int{http.StatusTemporaryRedirect, http.StatusPermanentRedirect} {
			t.Run(fmt.Sprintf("%s %d", name, status), func(t *testing.T) {
				var hits int
				api := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
					hits++
					_, _ = io.Copy(io.Discard, r.Body)
					w.Header().Set("Location", location)
					w.WriteHeader(status)
				}))
				defer api.Close()
				d := NewDefaultExecutor(&Config{BaseURL: api.URL}, &StaticTokenProvider{Token: "t"})
				s := &countedStream{}
				resp, err := d.Execute(context.Background(), &ExecutorRequest{
					Method: http.MethodPost, URL: mustParseURL(t, api.URL+"/999/uploads"),
					Header: http.Header{}, Body: StreamBody("application/octet-stream", 7, s.open),
				})
				if resp != nil {
					_ = resp.Body.Close()
				}
				if name == "same origin" && (err != nil || resp.StatusCode != status) {
					t.Fatalf("err %v, want the %d returned", err, status)
				}
				if name == "off origin" && err == nil {
					t.Fatalf("status %d, want the usage refusal", resp.StatusCode)
				}
				if hits != 1 || foreign.count() != 0 {
					t.Fatalf("API saw %d, the foreign origin %d; want 1 and 0", hits, foreign.count())
				}
				s.mu.Lock()
				defer s.mu.Unlock()
				if s.opens != 1 || s.closes != 1 {
					t.Fatalf("stream opened %d times, closed %d; want one open, for the send, closed", s.opens, s.closes)
				}
			})
		}
	}
}
