package fizzy

import (
	"context"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

const downloadSecret = "SIGNEDSECRET"

// dlRecord is one request a download test server saw.
type dlRecord struct {
	Method, Path, RawQuery string
	Header                 http.Header
}

// dlServer answers each request with the next of answers (500 past them), and
// records it.
type dlServer struct {
	srv     *httptest.Server
	mu      sync.Mutex
	reqs    []dlRecord
	answers []func(w http.ResponseWriter, r *http.Request)
}

func newDLServer(t *testing.T, answers ...func(w http.ResponseWriter, r *http.Request)) *dlServer {
	t.Helper()
	s := &dlServer{answers: answers}
	s.srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		s.mu.Lock()
		s.reqs = append(s.reqs, dlRecord{r.Method, r.URL.Path, r.URL.RawQuery, r.Header.Clone()})
		i := len(s.reqs) - 1
		s.mu.Unlock()
		if i < len(s.answers) {
			s.answers[i](w, r)
			return
		}
		w.WriteHeader(http.StatusInternalServerError)
	}))
	t.Cleanup(s.srv.Close)
	return s
}

func (s *dlServer) requests() []dlRecord {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]dlRecord(nil), s.reqs...)
}

func redirectTo(location string) func(http.ResponseWriter, *http.Request) {
	return func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Location", location)
		w.WriteHeader(http.StatusFound)
	}
}

func file200(body, contentType string) func(http.ResponseWriter, *http.Request) {
	return func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", contentType)
		_, _ = io.WriteString(w, body)
	}
}

func dlAccount(api *dlServer, opts ...ClientOption) *AccountClient {
	opts = append([]ClientOption{WithBaseDelay(time.Millisecond), WithMaxJitter(time.Millisecond)}, opts...)
	return NewClient(&Config{BaseURL: api.srv.URL}, &StaticTokenProvider{Token: "test-token"}, opts...).ForAccount("999")
}

const blobPath = "/999/rails/active_storage/blobs/redirect/eyJfcmFpbHMi--abc/q3%20report.pdf"

func readAll(t *testing.T, r *DownloadResult) string {
	t.Helper()
	defer func() { _ = r.Body.Close() }()
	b, err := io.ReadAll(r.Body)
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

func TestDownloadFollowsTheRedirectWithoutCredentials(t *testing.T) {
	storage := newDLServer(t, file200("FILEBYTES", "application/pdf"))
	api := newDLServer(t, redirectTo(storage.srv.URL+"/bucket/key?X-Amz-Signature="+downloadSecret))
	hooks := &recordingHooks{}
	result, err := dlAccount(api, WithHooks(hooks)).Uploads().Download(context.Background(), blobPath+"?disposition=attachment")
	if err != nil {
		t.Fatal(err)
	}
	if got := readAll(t, result); got != "FILEBYTES" {
		t.Errorf("body = %q", got)
	}
	if result.ContentType != "application/pdf" || result.ContentLength != 9 || result.Filename != "q3 report.pdf" {
		t.Errorf("result = %+v", result)
	}
	hop1 := api.requests()
	if len(hop1) != 1 {
		t.Fatalf("hop 1 requests = %d", len(hop1))
	}
	h := hop1[0]
	if h.Method != "GET" || h.Path != "/999/rails/active_storage/blobs/redirect/eyJfcmFpbHMi--abc/q3 report.pdf" || h.RawQuery != "disposition=attachment" {
		t.Errorf("hop 1 = %+v", h)
	}
	if h.Header.Get("Authorization") != "Bearer test-token" || h.Header.Get("User-Agent") == "" {
		t.Errorf("hop 1 headers = %v", h.Header)
	}
	if h.Header.Get("Accept") != "" || h.Header.Get("Content-Type") != "" || h.Header.Get("Cache-Control") != "" {
		t.Errorf("hop 1 carried the JSON API's headers: %v", h.Header)
	}
	hop2 := storage.requests()
	if len(hop2) != 1 || hop2[0].RawQuery != "X-Amz-Signature="+downloadSecret {
		t.Fatalf("hop 2 = %+v", hop2)
	}
	for _, name := range []string{"Authorization", "Cookie", "Accept", "Content-Type"} {
		if hop2[0].Header.Get(name) != "" {
			t.Errorf("hop 2 carried %s", name)
		}
	}
	if hop2[0].Header.Get("User-Agent") == "" {
		t.Error("hop 2 carried no User-Agent")
	}
	// The hooks see hop 1 projected to its origin, and never hop 2.
	if len(hooks.urls) != 1 || hooks.urls[0] != "GET "+api.srv.URL {
		t.Errorf("hooks saw %v", hooks.urls)
	}
}

func TestDownloadRewritesAnAbsoluteURLToTheAPIOrigin(t *testing.T) {
	storage := newDLServer(t, file200("x", "text/plain"))
	api := newDLServer(t, redirectTo(storage.srv.URL+"/k"))
	result, err := dlAccount(api).Uploads().Download(context.Background(), "https://elsewhere.example"+blobPath+"?disposition=attachment#frag")
	if err != nil {
		t.Fatal(err)
	}
	_ = readAll(t, result)
	if r := api.requests(); len(r) != 1 || r[0].RawQuery != "disposition=attachment" {
		t.Errorf("hop 1 = %+v", r)
	}
}

func TestDownloadRefusesABadURLBeforeAnyRequest(t *testing.T) {
	api := newDLServer(t)
	for _, raw := range []string{"", "//evil.example/x", "relative/path", "ftp://host/x", "mailto:a@b", "https:///nohost"} {
		_, err := dlAccount(api).Uploads().Download(context.Background(), raw)
		var e *Error
		if !errors.As(err, &e) || e.Code != CodeUsage {
			t.Errorf("%q: err = %v, want a usage error", raw, err)
		}
	}
	if n := len(api.requests()); n != 0 {
		t.Errorf("%d requests sent", n)
	}
}

func TestDownloadReturnsADirectAnswer(t *testing.T) {
	api := newDLServer(t, file200("<svg/>", "image/svg+xml"))
	result, err := dlAccount(api).Uploads().Download(context.Background(), "/999/files/notes")
	if err != nil {
		t.Fatal(err)
	}
	if got := readAll(t, result); got != "<svg/>" || result.ContentType != "image/svg+xml" || result.Filename != "notes" {
		t.Errorf("result = %+v, body %q", result, got)
	}
}

func TestDownloadRedirectToSignInIsAnAuthError(t *testing.T) {
	for _, loc := range []string{"/session/new", "/session/menu", "/session"} {
		api := newDLServer(t, redirectTo(loc))
		_, err := dlAccount(api).Uploads().Download(context.Background(), blobPath)
		var e *Error
		if !errors.As(err, &e) || e.Code != CodeAuth {
			t.Errorf("%s: err = %v, want an auth error", loc, err)
		}
		if n := len(api.requests()); n != 1 {
			t.Errorf("%s: %d requests, want hop 1 alone", loc, n)
		}
	}
}

func TestDownloadFollowsASameOriginDiskRedirectWithoutCredentials(t *testing.T) {
	api := newDLServer(t,
		redirectTo("/999/rails/active_storage/disk/"+downloadSecret+"/q3.pdf"),
		file200("DISK", "application/octet-stream"))
	result, err := dlAccount(api, WithAuthStrategy(&CookieAuth{TokenProvider: &StaticTokenProvider{Token: "test-token"}})).
		Uploads().Download(context.Background(), blobPath)
	if err != nil {
		t.Fatal(err)
	}
	if got := readAll(t, result); got != "DISK" {
		t.Errorf("body = %q", got)
	}
	r := api.requests()
	if len(r) != 2 {
		t.Fatalf("requests = %+v", r)
	}
	if r[0].Header.Get("Cookie") == "" {
		t.Error("hop 1 carried no session cookie")
	}
	if r[1].Header.Get("Cookie") != "" || r[1].Header.Get("Authorization") != "" {
		t.Errorf("hop 2 carried credentials: %v", r[1].Header)
	}
}

func TestDownloadRefusesAnUnsafeLocation(t *testing.T) {
	for _, loc := range []string{"", "http://storage.example/k", "https://user:pw@storage.example/k", "ftp://storage.example/k", "https://%zz"} {
		api := newDLServer(t, func(w http.ResponseWriter, _ *http.Request) {
			if loc != "" {
				w.Header()["Location"] = []string{loc}
			}
			w.WriteHeader(http.StatusFound)
		})
		_, err := dlAccount(api).Uploads().Download(context.Background(), blobPath)
		var e *Error
		if !errors.As(err, &e) || e.Code != CodeAPI || e.Retryable || e.HTTPStatus != http.StatusFound {
			t.Errorf("%q: err = %v, want an API error on the 302", loc, err)
			continue
		}
		if n := len(api.requests()); n != 1 {
			t.Errorf("%q: hop 1 sent %d times", loc, n)
		}
		if loc != "" && strings.Contains(rendered(err), "storage.example") {
			t.Errorf("%q: the error renders the location: %s", loc, rendered(err))
		}
	}
}

func TestDownloadHop1RetryPolicy(t *testing.T) {
	storage := newDLServer(t, file200("ok", "text/plain"))
	api := newDLServer(t, status(503, "Retry-After", "0"), status(429), redirectTo(storage.srv.URL+"/k"))
	hooks := &recordingHooks{}
	result, err := dlAccount(api, WithHooks(hooks)).Uploads().Download(context.Background(), blobPath)
	if err != nil {
		t.Fatal(err)
	}
	_ = readAll(t, result)
	if n := len(api.requests()); n != 3 || hooks.retries != 2 {
		t.Errorf("hop 1 requests = %d, retries = %d; want 3 and 2", n, hooks.retries)
	}

	api = newDLServer(t, status(500), redirectTo(storage.srv.URL+"/k"))
	_, err = dlAccount(api).Uploads().Download(context.Background(), blobPath)
	var e *Error
	if !errors.As(err, &e) || e.HTTPStatus != 500 || e.Retryable {
		t.Errorf("500: err = %+v, want a non-retryable API error", err)
	}
	if n := len(api.requests()); n != 1 {
		t.Errorf("500 was resent: %d requests", n)
	}

	api = newDLServer(t, status(503), redirectTo(storage.srv.URL+"/k"))
	_, err = dlAccount(api).Uploads().Download(WithNoRetry(context.Background()), blobPath)
	if err == nil || len(api.requests()) != 1 {
		t.Errorf("WithNoRetry: err = %v, %d requests", err, len(api.requests()))
	}

	api = newDLServer(t, status(404))
	_, err = dlAccount(api).Uploads().Download(context.Background(), blobPath+"?disposition=attachment")
	if !errors.As(err, &e) || e.Code != CodeNotFound || strings.Contains(rendered(err), "eyJfcmFpbHMi") {
		t.Errorf("404: err = %v", err)
	}
}

func TestDownloadHop2IsNeverResentAndNeverFollowsARedirect(t *testing.T) {
	foreign := newDLServer(t, file200("WRONG", "text/plain"))
	for _, answer := range []func(http.ResponseWriter, *http.Request){
		status(503), status(403), redirectTo(foreign.srv.URL + "/elsewhere"),
	} {
		storage := newDLServer(t, answer, file200("late", "text/plain"))
		api := newDLServer(t, redirectTo(storage.srv.URL+"/k?X-Amz-Signature="+downloadSecret))
		_, err := dlAccount(api).Uploads().Download(context.Background(), blobPath)
		var e *Error
		if !errors.As(err, &e) || e.Code != CodeAPI {
			t.Errorf("err = %v, want an API error", err)
		}
		if strings.Contains(rendered(err), downloadSecret) || strings.Contains(rendered(err), "/k") {
			t.Errorf("the error renders the signed URL: %s", rendered(err))
		}
		if n := len(storage.requests()); n != 1 {
			t.Errorf("hop 2 sent %d times", n)
		}
	}
	if n := len(foreign.requests()); n != 0 {
		t.Errorf("hop 2's redirect was followed %d times", n)
	}
}

func TestDownloadUnderAnAppExecutor(t *testing.T) {
	storage := newDLServer(t, file200("FILE", "text/plain"), file200("FILE", "text/plain"))
	api := newDLServer(t, redirectTo(storage.srv.URL+"/k"))
	var executed atomic.Int32
	var seen *ExecutorRequest
	exec := ExecutorFunc(func(ctx context.Context, req *ExecutorRequest) (*http.Response, error) {
		executed.Add(1)
		seen = req
		hr, err := req.NewHTTPRequest(ctx)
		if err != nil {
			return nil, err
		}
		hr.Header.Set("Authorization", "Bearer app-token")
		return http.DefaultTransport.RoundTrip(hr)
	})
	account := NewClient(&Config{BaseURL: api.srv.URL}, nil, WithExecutor(exec)).ForAccount("999")
	result, err := account.Uploads().Download(context.Background(), blobPath)
	if err != nil {
		t.Fatal(err)
	}
	if got := readAll(t, result); got != "FILE" {
		t.Errorf("body = %q", got)
	}
	if executed.Load() != 1 || seen.Header.Get("Accept") != "" || seen.Method != "GET" {
		t.Errorf("executed %d times; request %+v", executed.Load(), seen)
	}
	for _, s := range seen.RetryPolicy.RetryOn {
		if s == 500 {
			t.Error("the executor was told to resend a 500")
		}
	}
	if r := storage.requests(); len(r) != 1 || r[0].Header.Get("Authorization") != "" {
		t.Errorf("hop 2 = %+v", r)
	}

	// An executor that followed the redirect has fetched the file.
	api = newDLServer(t, redirectTo(storage.srv.URL+"/k"))
	following := ExecutorFunc(func(ctx context.Context, req *ExecutorRequest) (*http.Response, error) {
		hr, err := req.NewHTTPRequest(ctx)
		if err != nil {
			return nil, err
		}
		return http.DefaultClient.Do(hr)
	})
	account = NewClient(&Config{BaseURL: api.srv.URL}, nil, WithExecutor(following)).ForAccount("999")
	result, err = account.Uploads().Download(context.Background(), blobPath)
	if err != nil {
		t.Fatal(err)
	}
	if got := readAll(t, result); got != "FILE" {
		t.Errorf("followed body = %q", got)
	}
}

func TestDownloadUnderTheDefaultExecutor(t *testing.T) {
	storage := newDLServer(t, file200("FILE", "text/plain"))
	api := newDLServer(t, redirectTo(storage.srv.URL+"/k?X-Amz-Signature="+downloadSecret))
	cfg := &Config{BaseURL: api.srv.URL}
	tokens := &StaticTokenProvider{Token: "test-token"}
	account := NewClient(cfg, nil, WithExecutor(NewDefaultExecutor(cfg, tokens))).ForAccount("999")
	result, err := account.Uploads().Download(context.Background(), blobPath)
	if err != nil {
		t.Fatal(err)
	}
	if got := readAll(t, result); got != "FILE" {
		t.Errorf("body = %q", got)
	}
	if r := api.requests(); len(r) != 1 || r[0].Header.Get("Authorization") != "Bearer test-token" || r[0].Header.Get("Accept") != "" {
		t.Errorf("hop 1 = %+v", r)
	}
	if r := storage.requests(); len(r) != 1 || r[0].Header.Get("Authorization") != "" {
		t.Errorf("hop 2 = %+v", r)
	}

	// A Location that doesn't parse is final, never resent.
	api = newDLServer(t, func(w http.ResponseWriter, _ *http.Request) {
		w.Header()["Location"] = []string{"https://%zz"}
		w.WriteHeader(http.StatusFound)
	}, redirectTo(storage.srv.URL+"/k"))
	cfg = &Config{BaseURL: api.srv.URL}
	account = NewClient(cfg, nil, WithExecutor(NewDefaultExecutor(cfg, tokens, WithBaseDelay(time.Millisecond)))).ForAccount("999")
	_, err = account.Uploads().Download(context.Background(), blobPath)
	var e *Error
	if !errors.As(err, &e) || e.Code != CodeAPI || e.Retryable {
		t.Errorf("unparsable Location: err = %v", err)
	}
	if n := len(api.requests()); n != 1 {
		t.Errorf("unparsable Location: hop 1 sent %d times", n)
	}
}

// What makes hop 1 a download is the request, not the context: a call an
// executor makes on its ctx during a download follows its own redirect, and a
// download rebuilt by hand is still one, its SkipAuth obeyed.
func TestDownloadIsMarkedOnTheRequest(t *testing.T) {
	storage := newDLServer(t, file200("FILE", "text/plain"))
	api := newDLServer(t,
		redirectTo("/999/boards/moved"),
		file200(`{"id":"b1","name":"Moved"}`, "application/json"),
		redirectTo(storage.srv.URL+"/k"))
	cfg := &Config{BaseURL: api.srv.URL}
	tokens := &StaticTokenProvider{Token: "test-token"}
	inner := NewClient(cfg, tokens).ForAccount("999")
	def := NewDefaultExecutor(cfg, tokens)
	exec := ExecutorFunc(func(ctx context.Context, req *ExecutorRequest) (*http.Response, error) {
		board, _, err := inner.Boards().Get(ctx, "b1")
		if err != nil {
			return nil, err
		}
		if board.Name != "Moved" {
			t.Errorf("nested read = %+v", board)
		}
		return def.Execute(ctx, &ExecutorRequest{
			Operation: req.Operation, OperationID: req.OperationID, Method: req.Method,
			URL: req.URL, Header: req.Header, Idempotent: req.Idempotent, SkipAuth: true,
		})
	})
	result, err := NewClient(cfg, nil, WithExecutor(exec)).ForAccount("999").Uploads().Download(context.Background(), blobPath)
	if err != nil {
		t.Fatal(err)
	}
	if got := readAll(t, result); got != "FILE" {
		t.Errorf("body = %q", got)
	}
	r := api.requests()
	if len(r) != 3 || !strings.Contains(r[0].Header.Get("Accept"), "json") || r[1].Path != "/999/boards/moved" {
		t.Fatalf("requests = %+v", r)
	}
	if r[2].Header.Get("Authorization") != "" || r[2].Header.Get("Accept") != "" {
		t.Errorf("hop 1 with SkipAuth = %+v", r[2])
	}
}

type freshContextHooks struct{ NoopHooks }

func (freshContextHooks) OnRequestStart(context.Context, RequestInfo) context.Context {
	return context.Background()
}

// A hook that hands back a context of its own doesn't unmark hop 1: the
// default executor still follows no redirect, so a same-origin Disk URL gets
// no credential.
func TestDownloadUnderTheDefaultExecutorSurvivesAHooksOwnContext(t *testing.T) {
	api := newDLServer(t,
		redirectTo("/999/rails/active_storage/disk/"+downloadSecret+"/q3.pdf"),
		file200("DISK", "application/octet-stream"))
	cfg := &Config{BaseURL: api.srv.URL}
	tokens := &StaticTokenProvider{Token: "test-token"}
	account := NewClient(cfg, nil, WithExecutor(NewDefaultExecutor(cfg, tokens)), WithHooks(freshContextHooks{})).ForAccount("999")
	result, err := account.Uploads().Download(context.Background(), blobPath)
	if err != nil {
		t.Fatal(err)
	}
	if got := readAll(t, result); got != "DISK" {
		t.Errorf("body = %q", got)
	}
	r := api.requests()
	if len(r) != 2 || r[1].Header.Get("Authorization") != "" {
		t.Errorf("requests = %+v", r)
	}
}

// A redirect's body is never read: one that never ends doesn't hold the
// download.
func TestDownloadClosesTheRedirectBodyUnread(t *testing.T) {
	storage := newDLServer(t, file200("FILE", "text/plain"))
	stop := make(chan struct{})
	defer close(stop)
	api := newDLServer(t, func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Location", storage.srv.URL+"/k")
		w.Header().Set("Content-Length", "1000")
		w.WriteHeader(http.StatusFound)
		_, _ = w.Write([]byte("partial"))
		w.(http.Flusher).Flush()
		select {
		case <-stop:
		case <-time.After(10 * time.Second):
		}
	})
	started := time.Now()
	result, err := dlAccount(api).Uploads().Download(context.Background(), blobPath)
	if err != nil {
		t.Fatal(err)
	}
	if got := readAll(t, result); got != "FILE" {
		t.Errorf("body = %q", got)
	}
	if took := time.Since(started); took > 3*time.Second {
		t.Errorf("download took %v behind the redirect's body", took)
	}
}

// A cache policy in the context never reaches a download: under a cached
// DefaultExecutor, CacheOnly would otherwise answer a miss without a request.
func TestDownloadIgnoresTheCachePolicy(t *testing.T) {
	storage := newDLServer(t, file200("FILE", "text/plain"))
	api := newDLServer(t, redirectTo(storage.srv.URL+"/k"))
	cfg := &Config{BaseURL: api.srv.URL}
	tokens := &StaticTokenProvider{Token: "test-token"}
	exec := NewDefaultExecutor(cfg, tokens, WithCache(NewCache(t.TempDir())))
	account := NewClient(cfg, nil, WithExecutor(exec)).ForAccount("999")
	result, err := account.Uploads().Download(policyCtx(CachePolicyCacheOnly), blobPath)
	if err != nil {
		t.Fatal(err)
	}
	if got := readAll(t, result); got != "FILE" {
		t.Errorf("body = %q", got)
	}
	if n := len(api.requests()); n != 1 {
		t.Errorf("hop 1 sent %d times", n)
	}
}

func TestDownloadHop1TimeoutAndNetworkErrors(t *testing.T) {
	// A hop 1 that never answers fails once the client's timeout lapses, and
	// is resent like any network error.
	release := make(chan struct{})
	t.Cleanup(func() { close(release) })
	storage := newDLServer(t, file200("ok", "text/plain"))
	api := newDLServer(t, func(_ http.ResponseWriter, r *http.Request) { wait(r, release) }, redirectTo(storage.srv.URL+"/k"))
	hooks := &recordingHooks{}
	result, err := dlAccount(api, WithTimeout(100*time.Millisecond), WithHooks(hooks)).Uploads().Download(context.Background(), blobPath)
	if err != nil {
		t.Fatal(err)
	}
	_ = readAll(t, result)
	if n := len(api.requests()); n != 2 || hooks.retries != 1 {
		t.Errorf("hop 1 sent %d times with %d retries; want 2 and 1", n, hooks.retries)
	}

	// With one attempt, the timeout is the error: retryable, network, naming
	// the origin alone.
	api = newDLServer(t, func(_ http.ResponseWriter, r *http.Request) { wait(r, release) })
	_, err = dlAccount(api, WithTimeout(100*time.Millisecond), WithMaxRetries(1)).Uploads().Download(context.Background(), blobPath+"?sig="+downloadSecret)
	var e *Error
	if !errors.As(err, &e) || e.Code != CodeNetwork || !e.Retryable {
		t.Fatalf("timeout: err = %v", err)
	}
	if text := rendered(err) + e.Hint; strings.Contains(text, downloadSecret) || strings.Contains(text, "eyJfcmFpbHMi") {
		t.Errorf("the timeout renders the URL: %s", text)
	}

	// A dial failure renders none of the path or query either.
	closed := httptest.NewServer(http.NotFoundHandler())
	base := closed.URL
	closed.Close()
	hooks = &recordingHooks{}
	account := NewClient(&Config{BaseURL: base}, &StaticTokenProvider{Token: "t"},
		WithMaxRetries(2), WithBaseDelay(time.Millisecond), WithMaxJitter(time.Millisecond), WithHooks(hooks)).ForAccount("999")
	_, err = account.Uploads().Download(context.Background(), blobPath+"?sig="+downloadSecret)
	if !errors.As(err, &e) || e.Code != CodeNetwork {
		t.Fatalf("dial failure: err = %v", err)
	}
	if hooks.retries != 1 {
		t.Errorf("dial failure resent %d times, want 1", hooks.retries)
	}
	text := rendered(err) + e.Hint + strings.Join(hooks.errs, "\n") + strings.Join(hooks.urls, "\n")
	if strings.Contains(text, downloadSecret) || strings.Contains(text, "eyJfcmFpbHMi") {
		t.Errorf("the network error renders the URL: %s", text)
	}
}

func TestDownloadHop2StallBounds(t *testing.T) {
	const stall = 150 * time.Millisecond
	release := make(chan struct{})
	t.Cleanup(func() { close(release) })
	// Headers and part of the body, then nothing.
	storage := newDLServer(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Length", "100")
		w.WriteHeader(200)
		_, _ = io.WriteString(w, "partial")
		w.(http.Flusher).Flush()
		wait(r, release)
	})
	api := newDLServer(t, redirectTo(storage.srv.URL+"/k?X-Amz-Signature="+downloadSecret))
	account := dlAccount(api)
	account.parent.storageStall = stall
	result, err := account.Uploads().Download(context.Background(), blobPath)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = result.Body.Close() }()
	// Time between reads is the caller's: well past the bound, the bytes the
	// storage service sent are still there.
	time.Sleep(3 * stall)
	buf := make([]byte, 7)
	if n, err := io.ReadFull(result.Body, buf); err != nil || string(buf[:n]) != "partial" {
		t.Fatalf("read after a pause = %q, %v", buf[:n], err)
	}
	start := time.Now()
	_, err = io.ReadAll(result.Body)
	var e *Error
	if !errors.As(err, &e) || e.Code != CodeNetwork || !e.Retryable || !strings.Contains(e.Hint, "reading the file from the storage service") {
		t.Fatalf("stalled read: err = %#v", err)
	}
	if elapsed := time.Since(start); elapsed > 20*stall {
		t.Errorf("the stall took %s to surface", elapsed)
	}
	if strings.Contains(rendered(err), downloadSecret) {
		t.Errorf("the stall renders the signed URL: %s", rendered(err))
	}

	// No answer at all fails Download itself, naming the wait.
	silent := newDLServer(t, func(_ http.ResponseWriter, r *http.Request) { wait(r, release) })
	api = newDLServer(t, redirectTo(silent.srv.URL+"/k"))
	account = dlAccount(api)
	account.parent.storageStall = stall
	_, err = account.Uploads().Download(context.Background(), blobPath)
	if !errors.As(err, &e) || e.Code != CodeNetwork || !strings.Contains(e.Hint, "waiting for the storage service to answer") {
		t.Fatalf("silent storage: err = %v", err)
	}
	if n := len(silent.requests()); n != 1 {
		t.Errorf("hop 2 sent %d times", n)
	}
}

func TestDownloadCancelledMidBody(t *testing.T) {
	release := make(chan struct{})
	t.Cleanup(func() { close(release) })
	storage := newDLServer(t, func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(200)
		w.(http.Flusher).Flush()
		wait(r, release)
	})
	api := newDLServer(t, redirectTo(storage.srv.URL+"/k"))
	ctx, cancel := context.WithCancel(context.Background())
	result, err := dlAccount(api).Uploads().Download(ctx, blobPath)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = result.Body.Close() }()
	time.AfterFunc(50*time.Millisecond, cancel)
	if _, err := io.ReadAll(result.Body); !errors.Is(err, context.Canceled) {
		t.Errorf("err = %v, want context.Canceled", err)
	}
}

// wait holds a handler until the test ends or the client hangs up.
func wait(r *http.Request, release <-chan struct{}) {
	select {
	case <-release:
	case <-r.Context().Done():
	}
}

func TestDownloadFilename(t *testing.T) {
	for raw, want := range map[string]string{
		"/1/rails/active_storage/blobs/redirect/s/a%20b.png?disposition=attachment": "a b.png",
		"/":                                "download",
		"https://x/y/":                     "y",
		"/1/export.zip":                    "export.zip",
		"/1/blobs/s/%2e%2e%2fetc%2fpasswd": "download",
		"/1/blobs/s/..":                    "download",
		"/1/blobs/s/a%5Cb":                 "download",
		"/1/blobs/s/100%25":                "100%",
	} {
		if got := filenameFromURL(raw); got != want {
			t.Errorf("%q: %q, want %q", raw, got, want)
		}
	}
}
