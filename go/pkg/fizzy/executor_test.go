package fizzy

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/basecamp/fizzy-sdk/go/pkg/generated"
)

const execBase = "https://fizzy.example"

// fakeExecutor records every request and answers with respond.
type fakeExecutor struct {
	mu      sync.Mutex
	reqs    []*ExecutorRequest
	ctxs    []context.Context
	respond func(n int, req *ExecutorRequest) (*http.Response, error)
}

func (f *fakeExecutor) Execute(ctx context.Context, req *ExecutorRequest) (*http.Response, error) {
	f.mu.Lock()
	n := len(f.reqs)
	f.reqs = append(f.reqs, req)
	f.ctxs = append(f.ctxs, ctx)
	f.mu.Unlock()
	return f.respond(n, req)
}

func (f *fakeExecutor) count() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return len(f.reqs)
}

func answer(status int, body string, header ...string) *http.Response {
	h := http.Header{}
	for i := 0; i+1 < len(header); i += 2 {
		h.Add(header[i], header[i+1])
	}
	if body != "" && h.Get("Content-Type") == "" {
		h.Set("Content-Type", "application/json")
	}
	return &http.Response{StatusCode: status, Header: h, Body: io.NopCloser(strings.NewReader(body))}
}

func always(status int, body string, header ...string) func(int, *ExecutorRequest) (*http.Response, error) {
	return func(int, *ExecutorRequest) (*http.Response, error) { return answer(status, body, header...), nil }
}

func executorAccount(t *testing.T, e Executor, opts ...ClientOption) (*Client, *AccountClient) {
	t.Helper()
	c := NewClient(&Config{BaseURL: execBase}, nil, append([]ClientOption{WithExecutor(e)}, opts...)...)
	return c, c.ForAccount("999")
}

func asError(t *testing.T, err error) *Error {
	t.Helper()
	var e *Error
	if !errors.As(err, &e) {
		t.Fatalf("want *Error, got %T %v", err, err)
	}
	return e
}

// One execute per call, whatever the answer.

func TestExecutor_GET503_IsOneExecute(t *testing.T) {
	f := &fakeExecutor{respond: always(503, "", "Retry-After", "0")} //nolint:bodyclose // the SDK closes each answer
	c, account := executorAccount(t, f, WithBaseDelay(time.Millisecond))

	_, _, err := account.Boards().List(context.Background(), "")
	if e := asError(t, err); e.HTTPStatus != 503 || !e.Retryable {
		t.Fatalf("want a retryable 503, got %+v", e)
	}
	if n := f.count(); n != 1 {
		t.Fatalf("typed GET answered 503: %d executes, want 1", n)
	}
	_, err = c.Get(context.Background(), "/999/boards.json")
	if e := asError(t, err); e.HTTPStatus != 503 {
		t.Fatalf("raw GET: %+v", e)
	}
	if n := f.count(); n != 2 {
		t.Fatalf("raw GET answered 503: %d executes in total, want 2", n)
	}
}

func TestExecutor_IdempotentWrites503_AreOneExecute(t *testing.T) {
	f := &fakeExecutor{respond: always(503, "")} //nolint:bodyclose // the SDK closes each answer
	_, account := executorAccount(t, f, WithBaseDelay(time.Millisecond))

	_, _, err := account.Boards().Update(context.Background(), "7", &generated.UpdateBoardRequest{})
	asError(t, err)
	_, _, err = account.Boards().Publish(context.Background(), "7")
	asError(t, err)
	if n := f.count(); n != 2 {
		t.Fatalf("PUT and idempotent POST answered 503: %d executes, want 2", n)
	}
	for i, want := range []struct{ method, op string }{{"PATCH", "UpdateBoard"}, {"POST", "PublishBoard"}} {
		r := f.reqs[i]
		if r.Method != want.method || r.OperationID != want.op || !r.Idempotent || r.RetryPolicy.MaxAttempts != DefaultMaxRetries {
			t.Fatalf("request %d: %s %s idempotent=%v policy=%+v", i, r.Method, r.OperationID, r.Idempotent, r.RetryPolicy)
		}
	}
}

// A retryable auth error is the default stack's token-refresh replay; under
// an executor nothing is replayed.
func TestExecutor_RetryableAuthErrorIsNotReplayed(t *testing.T) {
	authErr := &Error{Code: CodeAuth, Message: "refreshed", Retryable: true}
	f := &fakeExecutor{respond: func(int, *ExecutorRequest) (*http.Response, error) { return nil, authErr }}
	_, account := executorAccount(t, f)
	_, _, err := account.Boards().Create(context.Background(), &generated.CreateBoardRequest{Name: "x"})
	if err != authErr {
		t.Fatalf("want the executor's *Error unchanged, got %T %v", err, err)
	}
	if n := f.count(); n != 1 {
		t.Fatalf("%d executes, want 1", n)
	}
}

// An executor's own error reaches the caller, and OnRequestEnd, as the same
// instance (basecamp-sdk #1172).
func TestExecutor_ForeignErrorPassesThroughUnchanged(t *testing.T) {
	type appError struct{ error }
	foreign := &appError{errors.New("dial tcp: connection refused")}
	f := &fakeExecutor{respond: func(int, *ExecutorRequest) (*http.Response, error) { return nil, foreign }}
	h := &execRecordingHooks{}
	c, account := executorAccount(t, f, WithHooks(h), WithBaseDelay(time.Millisecond))

	_, _, err := account.Boards().List(context.Background(), "")
	if err != foreign {
		t.Fatalf("typed: want the executor's own error, got %T %v", err, err)
	}
	_, err = c.Get(context.Background(), "/999/boards.json")
	if err != foreign {
		t.Fatalf("raw: got %T %v", err, err)
	}
	_, err = account.GetAll(context.Background(), "/boards.json")
	if err != foreign {
		t.Fatalf("walk: got %T %v", err, err)
	}
	if n := f.count(); n != 3 {
		t.Fatalf("three calls failing to send: %d executes, want 3", n)
	}
	if len(h.endErrs) != 3 {
		t.Fatalf("OnRequestEnd saw %d errors, want 3", len(h.endErrs))
	}
	for i, e := range h.endErrs {
		if e != foreign {
			t.Fatalf("OnRequestEnd %d saw %T %v, want the executor's own error", i, e, e)
		}
	}
	var sdkErr *Error
	if errors.As(err, &sdkErr) {
		t.Fatal("a foreign error must not be wrapped as a *fizzy.Error")
	}
}

func TestExecutor_TypedOutcomes(t *testing.T) {
	cases := []struct {
		name      string
		err       error
		code      string
		retryable bool
	}{
		{"cache miss", ErrCacheMiss, CodeCacheMiss, false},
		{"wrapped cache miss", errors.Join(errors.New("disk"), ErrCacheMiss), CodeCacheMiss, false},
		{"timeout", ErrExecutorTimeout, CodeNetwork, true},
		{"wrapped timeout", fmt.Errorf("pool: %w", ErrExecutorTimeout), CodeNetwork, true},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			f := &fakeExecutor{respond: func(int, *ExecutorRequest) (*http.Response, error) { return nil, tc.err }}
			_, account := executorAccount(t, f)
			_, _, err := account.Boards().List(context.Background(), "")
			e := asError(t, err)
			if e.Code != tc.code || e.Retryable != tc.retryable || e.HTTPStatus != 0 || !errors.Is(err, tc.err) {
				t.Fatalf("got %+v", e)
			}
			if f.count() != 1 {
				t.Fatalf("%d executes", f.count())
			}
		})
	}
	if ExitCodeFor(CodeCacheMiss) != 11 {
		t.Fatalf("cache_miss exit code %d, want 11", ExitCodeFor(CodeCacheMiss))
	}
}

func TestExecutor_CancellationPropagatesUnwrapped(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	f := &fakeExecutor{respond: func(int, *ExecutorRequest) (*http.Response, error) {
		cancel()
		return nil, ctx.Err()
	}}
	c, account := executorAccount(t, f)
	_, _, err := account.Boards().List(ctx, "")
	var e *Error
	if !errors.Is(err, context.Canceled) || errors.As(err, &e) {
		t.Fatalf("typed: want bare context.Canceled, got %T %v", err, err)
	}
	_, err = c.Get(ctx, "/999/boards.json")
	if !errors.Is(err, context.Canceled) || errors.As(err, &e) {
		t.Fatalf("raw: want bare context.Canceled, got %T %v", err, err)
	}
}

// The typed sentinels map even when the executor reports them past the
// caller's deadline: the executor said which outcome it was.
func TestExecutor_TypedSentinelsMapPastTheDeadline(t *testing.T) {
	for _, tc := range []struct {
		err  error
		code string
	}{{ErrExecutorTimeout, CodeNetwork}, {ErrCacheMiss, CodeCacheMiss}} {
		ctx, cancel := context.WithTimeout(context.Background(), time.Millisecond)
		f := &fakeExecutor{respond: func(int, *ExecutorRequest) (*http.Response, error) {
			<-ctx.Done()
			return nil, tc.err
		}}
		_, account := executorAccount(t, f)
		_, _, err := account.Boards().List(ctx, "")
		cancel()
		var e *Error
		if !errors.As(err, &e) || e.Code != tc.code || !errors.Is(err, tc.err) {
			t.Fatalf("%v past the deadline: got %T %v, want %s", tc.err, err, err, tc.code)
		}
	}
}

// A NoRetry operation is not idempotent to an executor, whatever its method.
func TestExecutor_NoRetryOperationIsNotIdempotent(t *testing.T) {
	f := &fakeExecutor{respond: always(204, "")} //nolint:bodyclose // the SDK closes each answer
	_, account := executorAccount(t, f)
	if _, err := account.Cards().Unpin(context.Background(), "5"); err != nil {
		t.Fatal(err)
	}
	if _, err := account.Boards().Delete(context.Background(), "5"); err != nil {
		t.Fatal(err)
	}
	unpin, del := f.reqs[0], f.reqs[1]
	if unpin.Method != "DELETE" || unpin.OperationID != "UnpinCard" || unpin.Idempotent || unpin.RetryPolicy.MaxAttempts != 1 {
		t.Fatalf("NoRetry DELETE: %s %s idempotent=%v policy=%+v", unpin.Method, unpin.OperationID, unpin.Idempotent, unpin.RetryPolicy)
	}
	if !del.Idempotent || del.RetryPolicy.MaxAttempts != DefaultMaxRetries {
		t.Fatalf("plain DELETE: idempotent=%v policy=%+v", del.Idempotent, del.RetryPolicy)
	}
}

func TestExecutor_OnlyIfCached504_IsCacheMiss(t *testing.T) {
	f := &fakeExecutor{respond: always(504, "")} //nolint:bodyclose // the SDK closes each answer
	c, account := executorAccount(t, f)
	ctx := WithRequestOptions(context.Background(), RequestOptions{Header: http.Header{"Cache-Control": {"only-if-cached"}}})

	_, _, err := account.Boards().List(ctx, "")
	if e := asError(t, err); e.Code != CodeCacheMiss || e.HTTPStatus != 504 || e.Retryable {
		t.Fatalf("typed: %+v", e)
	}
	_, err = c.Get(ctx, "/999/boards.json")
	if e := asError(t, err); e.Code != CodeCacheMiss || e.HTTPStatus != 504 || e.Retryable {
		t.Fatalf("raw: %+v", e)
	}
	// Without the directive a 504 is the usual retryable api_error.
	_, _, err = account.Boards().List(context.Background(), "")
	if e := asError(t, err); e.Code != CodeAPI || !e.Retryable {
		t.Fatalf("plain 504: %+v", e)
	}
}

func TestDefaultStack_OnlyIfCached504_IsNotRetried(t *testing.T) {
	var hits atomic.Int64
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
		w.WriteHeader(http.StatusGatewayTimeout)
	}))
	defer srv.Close()
	c := NewClient(&Config{BaseURL: srv.URL}, &StaticTokenProvider{Token: "t"}, WithBaseDelay(time.Millisecond), WithMaxJitter(time.Millisecond))
	ctx := WithRequestOptions(context.Background(), RequestOptions{Header: http.Header{"Cache-Control": {"max-age=0, Only-If-Cached"}}})
	_, err := c.Get(ctx, "/999/boards.json")
	if e := asError(t, err); e.Code != CodeCacheMiss || e.HTTPStatus != 504 || e.Retryable {
		t.Fatalf("raw: %+v", e)
	}
	if n := hits.Load(); n != 1 {
		t.Fatalf("raw GET: %d requests, want 1", n)
	}
	// A plain 504 is still retried.
	_, _ = c.Get(context.Background(), "/999/boards.json")
	if n := hits.Load(); n != 1+DefaultMaxRetries {
		t.Fatalf("plain 504: %d requests in total, want %d", n, 1+DefaultMaxRetries)
	}
}

func TestExecutor_RequestShape(t *testing.T) {
	f := &fakeExecutor{respond: func(n int, req *ExecutorRequest) (*http.Response, error) {
		if req.Method == http.MethodPost {
			return answer(201, boardJSON), nil
		}
		return answer(200, "["+boardJSON+"]"), nil
	}}
	_, account := executorAccount(t, f)
	type ctxKey struct{}
	ctx := context.WithValue(context.Background(), ctxKey{}, "opaque")
	ctx = WithRequestOptions(ctx, RequestOptions{Header: http.Header{"X-Trace": {"abc"}}})

	if _, _, err := account.Boards().List(ctx, ""); err != nil {
		t.Fatal(err)
	}
	if _, _, err := account.Boards().Create(ctx, &generated.CreateBoardRequest{Name: "x"}); err != nil {
		t.Fatal(err)
	}
	list, create := f.reqs[0], f.reqs[1]

	if list.OperationID != "ListBoards" || list.Operation.Service != "Boards" || list.Operation.Operation != "List" || list.Operation.IsMutation {
		t.Fatalf("list operation: %q %+v", list.OperationID, list.Operation)
	}
	if list.Method != "GET" || list.URL.String() != execBase+"/999/boards.json" || list.Body != nil || !list.Idempotent {
		t.Fatalf("list: %s %s body=%v idempotent=%v", list.Method, list.URL, list.Body, list.Idempotent)
	}
	if list.RetryPolicy.MaxAttempts != DefaultMaxRetries || len(list.RetryPolicy.RetryOn) != 5 || list.RetryPolicy.Backoff != "exponential" {
		t.Fatalf("list policy: %+v", list.RetryPolicy)
	}
	for _, r := range f.reqs {
		if r.Header.Get("Authorization") != "" || r.Header.Get("Cookie") != "" {
			t.Fatalf("credentials reached the executor: %v", r.Header)
		}
		if r.Header.Get("User-Agent") != DefaultUserAgent || r.Header.Get("Accept") != "application/json" || r.Header.Get("X-Trace") != "abc" {
			t.Fatalf("headers: %v", r.Header)
		}
		if r.RequestOptions.Header.Get("X-Trace") != "abc" {
			t.Fatalf("request options: %+v", r.RequestOptions)
		}
	}
	for i, c := range f.ctxs {
		if c.Value(ctxKey{}) != "opaque" {
			t.Fatalf("request %d: the caller's context did not reach Execute", i)
		}
	}

	if create.OperationID != "CreateBoard" || !create.Operation.IsMutation || create.Idempotent || create.RetryPolicy.MaxAttempts != 1 {
		t.Fatalf("create: %q %+v idempotent=%v policy=%+v", create.OperationID, create.Operation, create.Idempotent, create.RetryPolicy)
	}
	if create.Body == nil || create.Body.ContentType != "application/json" || create.Body.ContentLength() != int64(len(create.Body.Bytes)) {
		t.Fatalf("create body: %+v", create.Body)
	}
	var sent map[string]any
	if err := json.Unmarshal(create.Body.Bytes, &sent); err != nil || sent["name"] != "x" {
		t.Fatalf("create body %s: %v", create.Body.Bytes, err)
	}
}

// Every generated operation names itself to the executor, and every name is
// in the registry.
func TestExecutor_EveryGeneratedOperationIsRegistered(t *testing.T) {
	for id, method := range OperationRegistry {
		_, info := operationFromContext(withOperation(context.Background(), id))
		if info.Service == "" || info.Operation == "" || info.Service+"Service."+info.Operation != method {
			t.Fatalf("%s: %+v from %q", id, info, method)
		}
	}
}

func TestExecutor_RefusedHeaderSendsNothing(t *testing.T) {
	f := &fakeExecutor{respond: always(200, "[]")} //nolint:bodyclose // the SDK closes each answer
	c, account := executorAccount(t, f)
	for _, h := range []http.Header{{"Authorization": {"Bearer x"}}, {"Cookie": {"session_token=x"}}, {"X-Ok": {"a\nb"}}} {
		ctx := WithRequestOptions(context.Background(), RequestOptions{Header: h})
		_, _, err := account.Boards().List(ctx, "")
		if e := asError(t, err); e.Code != CodeUsage {
			t.Fatalf("typed: %+v", e)
		}
		_, err = c.Get(ctx, "/999/boards.json")
		if e := asError(t, err); e.Code != CodeUsage {
			t.Fatalf("raw: %+v", e)
		}
	}
	if f.count() != 0 {
		t.Fatalf("%d executes for refused calls", f.count())
	}
}

// The executor is for API requests: a caller's absolute URL on another
// origin never reaches it.
func TestExecutor_ForeignURLNeverReachesTheExecutor(t *testing.T) {
	f := &fakeExecutor{respond: always(200, "[]")} //nolint:bodyclose // the SDK closes each answer
	c, account := executorAccount(t, f)
	if _, err := c.Get(context.Background(), "https://other.example/999/boards.json"); asError(t, err).Code != CodeUsage {
		t.Fatalf("raw: %v", err)
	}
	if _, _, err := account.Boards().List(context.Background(), "https://other.example/999/boards.json"); asError(t, err).Code != CodeUsage {
		t.Fatalf("typed: %v", err)
	}
	if f.count() != 0 {
		t.Fatalf("%d executes", f.count())
	}
}

func TestExecutor_WalkIsOneExecutePerPage(t *testing.T) {
	f := &fakeExecutor{respond: func(n int, req *ExecutorRequest) (*http.Response, error) {
		switch n {
		case 0:
			return answer(200, "["+boardJSON+"]", "Link", "<"+execBase+"/999/boards.json?page=2>; rel=\"next\""), nil
		case 1:
			return answer(200, "["+boardJSON+"]", "Link", "</999/boards.json?page=3>; rel=\"next\""), nil
		}
		return answer(200, "["+boardJSON+"]"), nil
	}}
	_, account := executorAccount(t, f)
	ctx := WithRequestOptions(context.Background(), RequestOptions{Header: http.Header{"X-Trace": {"walk"}}})
	items, err := account.GetAll(ctx, "/boards.json")
	if err != nil {
		t.Fatal(err)
	}
	if len(items) != 3 || f.count() != 3 {
		t.Fatalf("%d boards over %d executes, want 3 and 3", len(items), f.count())
	}
	for i, r := range f.reqs {
		if r.Header.Get("X-Trace") != "walk" || !r.Idempotent || r.Method != "GET" {
			t.Fatalf("page %d: %+v", i+1, r)
		}
	}
	if f.reqs[2].URL.String() != execBase+"/999/boards.json?page=3" {
		t.Fatalf("page 3 URL %s", f.reqs[2].URL)
	}
}

func TestExecutor_PageReadAndContinuationAreOneExecuteEach(t *testing.T) {
	f := &fakeExecutor{respond: func(n int, req *ExecutorRequest) (*http.Response, error) {
		if n == 0 {
			return answer(200, "["+boardJSON+"]", "Link", "</999/boards.json?page=2>; rel=\"next\""), nil
		}
		return answer(200, "["+boardJSON+"]"), nil
	}}
	_, account := executorAccount(t, f)
	page, err := account.Boards().ListPage(context.Background(), "", "")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := account.Boards().ListPage(context.Background(), "", page.Next); err != nil {
		t.Fatal(err)
	}
	if f.count() != 2 {
		t.Fatalf("%d executes, want 2", f.count())
	}
	if f.reqs[0].OperationID != "ListBoards" || f.reqs[1].URL.String() != execBase+"/999/boards.json?page=2" {
		t.Fatalf("requests: %q %s", f.reqs[0].OperationID, f.reqs[1].URL)
	}
	// The continuation read is the same operation as the first page: an
	// executor routing or labelling by operation must not see it unnamed.
	if f.reqs[1].OperationID != f.reqs[0].OperationID || f.reqs[1].Operation != f.reqs[0].Operation {
		t.Fatalf("continuation operation %q %+v, want page 1's %q %+v",
			f.reqs[1].OperationID, f.reqs[1].Operation, f.reqs[0].OperationID, f.reqs[0].Operation)
	}
}

func TestExecutor_WalkRefusesForeignNextLink(t *testing.T) {
	f := &fakeExecutor{respond: func(n int, req *ExecutorRequest) (*http.Response, error) {
		return answer(200, "["+boardJSON+"]", "Link", "<https://evil.example/999/boards.json?page=2>; rel=\"next\""), nil
	}}
	_, account := executorAccount(t, f)
	if _, err := account.GetAll(context.Background(), "/boards.json"); err == nil {
		t.Fatal("want the foreign next link refused")
	}
	if f.count() != 1 {
		t.Fatalf("%d executes", f.count())
	}
}

// A walk resolves a relative next link against the URL the executor says the
// page came from, after a redirect it followed.
func TestExecutor_WalkResolvesAgainstTheFinalURL(t *testing.T) {
	f := &fakeExecutor{respond: func(n int, req *ExecutorRequest) (*http.Response, error) {
		if n == 0 {
			resp := answer(200, "["+boardJSON+"]", "Link", "<boards.json?page=2>; rel=\"next\"")
			moved, _ := http.NewRequest(http.MethodGet, execBase+"/moved/boards.json", nil) //nolint:noctx // a response's Request, never sent
			resp.Request = moved
			return resp, nil
		}
		return answer(200, "["+boardJSON+"]"), nil
	}}
	_, account := executorAccount(t, f)
	if _, err := account.GetAll(context.Background(), "/boards.json"); err != nil {
		t.Fatal(err)
	}
	if f.count() != 2 || f.reqs[1].URL.String() != execBase+"/moved/boards.json?page=2" {
		t.Fatalf("%d executes; page 2 %v", f.count(), f.reqs[len(f.reqs)-1].URL)
	}
}

// execRecordingHooks counts every hook call.
type execRecordingHooks struct {
	mu               sync.Mutex
	retry            int
	reqStart, reqEnd int
	attempts         []int
	endErrs          []error
}

func (h *execRecordingHooks) OnOperationStart(ctx context.Context, _ OperationInfo) context.Context {
	return ctx
}
func (h *execRecordingHooks) OnOperationEnd(context.Context, OperationInfo, error, time.Duration) {}
func (h *execRecordingHooks) OnRequestStart(ctx context.Context, info RequestInfo) context.Context {
	h.mu.Lock()
	h.reqStart++
	h.attempts = append(h.attempts, info.Attempt)
	h.mu.Unlock()
	return ctx
}
func (h *execRecordingHooks) OnRequestEnd(_ context.Context, _ RequestInfo, r RequestResult) {
	h.mu.Lock()
	h.reqEnd++
	if r.Error != nil {
		h.endErrs = append(h.endErrs, r.Error)
	}
	h.mu.Unlock()
}
func (h *execRecordingHooks) OnRetry(context.Context, RequestInfo, int, error) {
	h.mu.Lock()
	h.retry++
	h.mu.Unlock()
}

func TestExecutor_Hooks(t *testing.T) {
	f := &fakeExecutor{respond: func(n int, req *ExecutorRequest) (*http.Response, error) {
		if n == 0 {
			return answer(200, "["+boardJSON+"]", "Link", "</999/boards.json?page=2>; rel=\"next\""), nil
		}
		return answer(503, ""), nil
	}}
	h := &execRecordingHooks{}
	c, account := executorAccount(t, f, WithHooks(h), WithBaseDelay(time.Millisecond))
	_, _ = account.GetAll(context.Background(), "/boards.json")
	_, _ = c.Get(context.Background(), "/999/boards.json")

	if h.reqStart != f.count() || h.reqEnd != f.count() || f.count() != 3 {
		t.Fatalf("request hooks %d/%d for %d executes, want 3 each", h.reqStart, h.reqEnd, f.count())
	}
	for _, a := range h.attempts {
		if a != 1 {
			t.Fatalf("attempts %v, want all 1", h.attempts)
		}
	}
	if h.retry != 0 {
		t.Fatalf("OnRetry fired %d times under an executor", h.retry)
	}
}

func TestExecutor_ConstructionRefusals(t *testing.T) {
	f := &fakeExecutor{respond: always(200, "[]")} //nolint:bodyclose // the SDK closes each answer
	cfg := func() *Config { return &Config{BaseURL: execBase} }
	cases := map[string]func(){
		"WithTransport": func() {
			NewClient(cfg(), nil, WithExecutor(f), WithTransport(http.DefaultTransport))
		},
		"WithHTTPClient": func() {
			NewClient(cfg(), nil, WithHTTPClient(&http.Client{}), WithExecutor(f))
		},
		"WithCache": func() {
			NewClient(cfg(), nil, WithExecutor(f), WithCache(NewCache(t.TempDir())))
		},
		"Config.CacheEnabled": func() {
			NewClient(&Config{BaseURL: execBase, CacheEnabled: true, CacheDir: t.TempDir()}, nil, WithExecutor(f))
		},
		"NewDefaultExecutor+WithExecutor": func() { NewDefaultExecutor(cfg(), nil, WithExecutor(f)) },
	}
	for name, build := range cases {
		t.Run(name, func(t *testing.T) {
			defer func() {
				p := recover()
				e, ok := p.(*Error)
				if !ok || e.Code != CodeUsage || !strings.Contains(e.Message, strings.Split(name, "+")[0]) && name != "NewDefaultExecutor+WithExecutor" {
					t.Fatalf("want a usage *Error panic naming %s, got %v", name, p)
				}
			}()
			build()
		})
	}
	// No token is needed to construct or call.
	_, account := executorAccount(t, f)
	if _, _, err := account.Boards().List(context.Background(), ""); err != nil {
		t.Fatalf("nil token provider: %v", err)
	}
}

func TestExecutor_StatusOutsideTheFinalRangeIsUsage(t *testing.T) {
	for _, status := range []int{0, 100, 199, 600} {
		f := &fakeExecutor{respond: always(status, "")} //nolint:bodyclose // the SDK closes each answer
		_, account := executorAccount(t, f)
		_, _, err := account.Boards().List(context.Background(), "")
		if e := asError(t, err); e.Code != CodeUsage {
			t.Fatalf("status %d: %+v", status, e)
		}
		if f.count() != 1 {
			t.Fatalf("status %d: %d executes", status, f.count())
		}
	}
}

func TestExecutor_NilResponseIsNetwork(t *testing.T) {
	f := &fakeExecutor{respond: func(int, *ExecutorRequest) (*http.Response, error) { return nil, nil }}
	_, account := executorAccount(t, f)
	_, _, err := account.Boards().List(context.Background(), "")
	if e := asError(t, err); e.Code != CodeNetwork {
		t.Fatalf("%+v", e)
	}
}

type progressExecutor struct{ fakeExecutor }

func (*progressExecutor) SupportsUploadProgress() bool { return true }

func TestClient_SupportsUploadProgress(t *testing.T) {
	if !NewClient(&Config{BaseURL: execBase}, nil).SupportsUploadProgress() {
		t.Fatal("default stack declares progress")
	}
	c, _ := executorAccount(t, &fakeExecutor{})
	if c.SupportsUploadProgress() {
		t.Fatal("an executor that declares nothing declares no progress")
	}
	c, _ = executorAccount(t, &progressExecutor{})
	if !c.SupportsUploadProgress() {
		t.Fatal("a declaring executor")
	}
	if !ExecutorSupportsUploadProgress(NewDefaultExecutor(&Config{BaseURL: execBase}, nil)) {
		t.Fatal("the default executor declares progress")
	}
}

func TestRetryPolicy_Delay(t *testing.T) {
	cases := []struct {
		p    RetryPolicy
		n    int
		want time.Duration
	}{
		{RetryPolicy{BaseDelay: time.Second, Backoff: "exponential"}, 1, time.Second},
		{RetryPolicy{BaseDelay: time.Second, Backoff: "exponential"}, 3, 4 * time.Second},
		{RetryPolicy{BaseDelay: time.Second}, 3, 4 * time.Second},
		{RetryPolicy{BaseDelay: time.Second, Backoff: "linear"}, 3, 3 * time.Second},
		{RetryPolicy{BaseDelay: time.Second, Backoff: "constant"}, 3, time.Second},
		{RetryPolicy{BaseDelay: time.Second, Backoff: "exponential"}, 1000, maxBackoffDelay},
		{RetryPolicy{BaseDelay: time.Second, Backoff: "linear"}, 1 << 40, maxBackoffDelay},
	}
	for _, tc := range cases {
		if got := tc.p.delay(tc.n); got != tc.want {
			t.Fatalf("%+v attempt %d: %v, want %v", tc.p, tc.n, got, tc.want)
		}
	}
}

func TestRequestBody_Sources(t *testing.T) {
	b := BytesBody("text/plain", nil)
	if b.ContentLength() != 0 || b.Bytes == nil {
		t.Fatalf("nil bytes: %+v", b)
	}
	if _, err := (&RequestBody{}).Reader(); asError(t, err).Code != CodeUsage {
		t.Fatalf("no source: %v", err)
	}
	if _, err := FileBody("text/plain", t.TempDir()); asError(t, err).Code != CodeUsage {
		t.Fatalf("directory: %v", err)
	}
	var reported []int64
	s := StreamBody("text/plain", 0, func() (io.ReadCloser, error) { return io.NopCloser(strings.NewReader("hello")), nil })
	s.OnProgress = func(sent, total int64) { reported = append(reported, sent, total) }
	r, err := s.Reader()
	if err != nil {
		t.Fatal(err)
	}
	got, _ := io.ReadAll(r)
	_ = r.Close()
	if string(got) != "hello" || len(reported) < 2 || reported[len(reported)-2] != 5 || reported[len(reported)-1] != -1 {
		t.Fatalf("stream: %q progress %v", got, reported)
	}
	if _, err := (&ExecutorRequest{}).NewHTTPRequest(context.Background()); err == nil {
		t.Fatal("NewHTTPRequest without a URL")
	}
}

// The default executor, wrapped by a client, keeps the default stack's
// behaviour.

func wrappedDefault(t *testing.T, baseURL string, opts ...ClientOption) *Client {
	t.Helper()
	opts = append([]ClientOption{WithBaseDelay(time.Millisecond), WithMaxJitter(time.Millisecond)}, opts...)
	d := NewDefaultExecutor(&Config{BaseURL: baseURL}, &StaticTokenProvider{Token: "secret"}, opts...)
	return NewClient(&Config{BaseURL: baseURL}, nil, WithExecutor(d), WithBaseDelay(time.Millisecond), WithMaxJitter(time.Millisecond))
}

func TestDefaultExecutor_AuthenticatesAndRetriesIdempotentRequests(t *testing.T) {
	var hits atomic.Int64
	var auth atomic.Value
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		auth.Store(r.Header.Get("Authorization"))
		if hits.Add(1) < 3 {
			w.Header().Set("Retry-After", "0")
			w.WriteHeader(http.StatusServiceUnavailable)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprint(w, "["+boardJSON+"]")
	}))
	defer srv.Close()
	h := &execRecordingHooks{}
	c := wrappedDefault(t, srv.URL, WithHooks(h))
	boards, _, err := c.ForAccount("999").Boards().List(context.Background(), "")
	if err != nil || len(boards) != 1 {
		t.Fatalf("%v %v", boards, err)
	}
	if hits.Load() != 3 || auth.Load() != "Bearer secret" || h.retry != 2 {
		t.Fatalf("hits %d auth %q retries %d", hits.Load(), auth.Load(), h.retry)
	}
}

func TestDefaultExecutor_NeverRetriesANonIdempotentRequest(t *testing.T) {
	var hits atomic.Int64
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
		w.WriteHeader(http.StatusServiceUnavailable)
	}))
	defer srv.Close()
	c := wrappedDefault(t, srv.URL)
	_, _, err := c.ForAccount("999").Boards().Create(context.Background(), &generated.CreateBoardRequest{Name: "x"})
	if e := asError(t, err); e.HTTPStatus != 503 {
		t.Fatalf("%+v", e)
	}
	if hits.Load() != 1 {
		t.Fatalf("%d requests, want 1", hits.Load())
	}
}

// policyCappingExecutor narrows each request's policy before delegating.
type policyCappingExecutor struct {
	inner Executor
	cap   RetryPolicy
}

func (x policyCappingExecutor) Execute(ctx context.Context, req *ExecutorRequest) (*http.Response, error) {
	clone := *req
	clone.RetryPolicy = x.cap
	return x.inner.Execute(ctx, &clone)
}

func TestDefaultExecutor_HonoursTheRequestsPolicy(t *testing.T) {
	var hits atomic.Int64
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
		w.WriteHeader(http.StatusServiceUnavailable)
	}))
	defer srv.Close()
	d := NewDefaultExecutor(&Config{BaseURL: srv.URL}, &StaticTokenProvider{Token: "t"}, WithMaxJitter(time.Millisecond))
	for name, tc := range map[string]struct {
		cap  RetryPolicy
		want int64
	}{
		"MaxAttempts 2":   {RetryPolicy{MaxAttempts: 2, RetryOn: []int{503}, BaseDelay: time.Millisecond}, 2},
		"503 not in set":  {RetryPolicy{MaxAttempts: 5, RetryOn: []int{429}, BaseDelay: time.Millisecond}, 1},
		"MaxAttempts 1":   {RetryPolicy{MaxAttempts: 1, RetryOn: []int{503}, BaseDelay: time.Millisecond}, 1},
		"four on the set": {RetryPolicy{MaxAttempts: 4, RetryOn: []int{503}, BaseDelay: time.Millisecond, Backoff: "constant"}, 4},
	} {
		t.Run(name, func(t *testing.T) {
			hits.Store(0)
			c := NewClient(&Config{BaseURL: srv.URL}, nil, WithExecutor(policyCappingExecutor{d, tc.cap}))
			_, _ = c.Get(context.Background(), "/999/boards.json")
			if hits.Load() != tc.want {
				t.Fatalf("%d requests, want %d", hits.Load(), tc.want)
			}
		})
	}
}

func TestDefaultExecutor_HandBuiltRequestKeepsItsOwnSettings(t *testing.T) {
	var hits atomic.Int64
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
		w.WriteHeader(http.StatusBadGateway)
	}))
	defer srv.Close()
	d := NewDefaultExecutor(&Config{BaseURL: srv.URL}, &StaticTokenProvider{Token: "t"}, WithMaxRetries(2), WithBaseDelay(time.Millisecond), WithMaxJitter(time.Millisecond))
	u := mustParseURL(t, srv.URL+"/999/boards.json")
	for _, tc := range []struct {
		idempotent bool
		want       int64
	}{{true, 2}, {false, 1}} {
		hits.Store(0)
		resp, err := d.Execute(context.Background(), &ExecutorRequest{Method: "GET", URL: u, Header: http.Header{}, Idempotent: tc.idempotent})
		if err != nil {
			t.Fatal(err)
		}
		_ = resp.Body.Close()
		if resp.StatusCode != 502 || hits.Load() != tc.want {
			t.Fatalf("idempotent=%v: status %d after %d requests, want %d", tc.idempotent, resp.StatusCode, hits.Load(), tc.want)
		}
	}
}

func TestDefaultExecutor_RefusesAForeignOrigin(t *testing.T) {
	d := NewDefaultExecutor(&Config{BaseURL: execBase}, &StaticTokenProvider{Token: "t"})
	resp, err := d.Execute(context.Background(), &ExecutorRequest{Method: "GET", URL: mustParseURL(t, "https://other.example/x"), Header: http.Header{}})
	if resp != nil {
		_ = resp.Body.Close()
		t.Fatal("a response for a foreign origin")
	}
	if asError(t, err).Code != CodeUsage {
		t.Fatalf("%v", err)
	}
}

func TestDefaultExecutor_TransportFailureIsANetworkError(t *testing.T) {
	srv := httptest.NewServer(http.NotFoundHandler())
	base := srv.URL
	srv.Close() // nothing listens there now
	c := wrappedDefault(t, base, WithMaxRetries(1))
	_, err := c.Get(context.Background(), "/999/boards.json")
	if e := asError(t, err); e.Code != CodeNetwork || !e.Retryable {
		t.Fatalf("%+v", e)
	}
}

func TestDefaultExecutor_RedirectOffTheOriginIsRefused(t *testing.T) {
	foreign := newForeignRecorder(t)
	api := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, foreign.server.URL+"/collect", http.StatusFound)
	}))
	defer api.Close()
	c := wrappedDefault(t, api.URL)
	_, err := c.Get(context.Background(), "/999/boards.json")
	if e := asError(t, err); e.Code != CodeUsage || e.Retryable {
		t.Fatalf("%+v", e)
	}
	if foreign.count() != 0 {
		t.Fatalf("foreign origin received %d request(s)", foreign.count())
	}
}

func TestDefaultExecutor_ETagCacheRevalidates(t *testing.T) {
	var mu sync.Mutex
	var inm []string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		inm = append(inm, r.Header.Get("If-None-Match"))
		mu.Unlock()
		if r.Header.Get("If-None-Match") == "\"v1\"" {
			w.WriteHeader(http.StatusNotModified)
			return
		}
		w.Header().Set("ETag", "\"v1\"")
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprint(w, "["+boardJSON+"]")
	}))
	defer srv.Close()
	c := wrappedDefault(t, srv.URL, WithCache(NewCache(t.TempDir())))
	account := c.ForAccount("999")
	for i := range 2 {
		boards, _, err := account.Boards().List(context.Background(), "")
		if err != nil || len(boards) != 1 {
			t.Fatalf("read %d: %v %v", i+1, boards, err)
		}
	}
	// A call carrying its own headers turns the store aside.
	ctx := WithRequestOptions(context.Background(), RequestOptions{Header: http.Header{"X-Trace": {"t"}}})
	if _, _, err := account.Boards().List(ctx, ""); err != nil {
		t.Fatal(err)
	}
	if strings.Join(inm, "|") != "|\"v1\"|" {
		t.Fatalf("If-None-Match sent: %q", inm)
	}
}

// The request's options are the ones the default executor obeys, whatever the
// context a wrapper hands it carries.
func TestDefaultExecutor_ObeysTheRequestsOptionsOverTheContexts(t *testing.T) {
	var seen []string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		seen = append(seen, r.Header.Get("X-Trace"))
		w.Header().Set("ETag", "\"v1\"")
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprint(w, "[]")
	}))
	defer srv.Close()
	d := NewDefaultExecutor(&Config{BaseURL: srv.URL}, &StaticTokenProvider{Token: "t"}, WithCache(NewCache(t.TempDir())))
	ctx := WithRequestOptions(context.Background(), RequestOptions{Header: http.Header{"X-Trace": {"ctx"}}})
	resp, err := d.Execute(ctx, &ExecutorRequest{Method: "GET", URL: mustParseURL(t, srv.URL+"/999/boards.json"), Header: http.Header{}, Idempotent: true})
	if err != nil {
		t.Fatal(err)
	}
	_ = resp.Body.Close()
	// The request carried no options, so the store was consulted and kept
	// the 200; the context's options did not turn it aside.
	key := d.c.cache.Key(srv.URL+"/999/boards.json", "", d.c.credentials.identity(http.Header{"Authorization": {"Bearer t"}}, nil))
	if d.c.cache.Get(key) == nil || len(seen) != 1 || seen[0] != "" {
		t.Fatalf("seen %q, stored %v", seen, d.c.cache.Get(key) != nil)
	}
}

// testNewClient builds the clients of the redirect (#266) and signed-URL
// (#268) tests; TestSecurityUnderTheDefaultExecutor swaps in
// defaultExecutorClient to run the same tests through a wrapped default
// executor.
var testNewClient = NewClient

// testNewClientIsDefaultStack reports whether testNewClient builds a client on
// the default stack, rather than one wrapping the default executor.
func testNewClientIsDefaultStack() bool { return !underDefaultExecutor }

var underDefaultExecutor bool

// defaultExecutorClient is NewClient(cfg, tokenProvider, opts...) as an app
// that wraps the default executor builds it: the stack's options (transport,
// HTTP client, cache, auth) go to the executor, the hooks to the client, the
// rest to both.
func defaultExecutorClient(cfg *Config, tokenProvider TokenProvider, opts ...ClientOption) *Client {
	var stackOpts, clientOpts []ClientOption
	for _, opt := range opts {
		probe := &Client{}
		opt(probe)
		isStack := probe.httpOpts.Transport != nil || probe.httpClientSet || probe.cache != nil || probe.authStrategy != nil
		if probe.hooks == nil {
			stackOpts = append(stackOpts, opt)
		}
		if !isStack {
			clientOpts = append(clientOpts, opt)
		}
	}
	stackCfg, clientCfg := *cfg, *cfg
	d := NewDefaultExecutor(&stackCfg, tokenProvider, stackOpts...)
	return NewClient(&clientCfg, nil, append(clientOpts, WithExecutor(d))...)
}

// The redirect policy (#266) and the signed-URL redaction (#268) hold under a
// client wrapping the default executor.
func TestSecurityUnderTheDefaultExecutor(t *testing.T) {
	testNewClient, underDefaultExecutor = defaultExecutorClient, true
	t.Cleanup(func() { testNewClient, underDefaultExecutor = NewClient, false })
	for name, test := range map[string]func(*testing.T){
		"RedirectOffTheOriginIsRefusedWithNothingSentThere": TestRedirectOffTheOriginIsRefusedWithNothingSentThere,
		"RedirectOnTheSameOriginIsFollowedWithCredentials":  TestRedirectOnTheSameOriginIsFollowedWithCredentials,
		"RedirectToTheOriginWithUserinfoIsRefused":          TestRedirectToTheOriginWithUserinfoIsRefused,
		"RedirectOffTheOriginAtTheHopLimitIsAUsageError":    TestRedirectOffTheOriginAtTheHopLimitIsAUsageError,
		"RedirectDownToHTTPIsRefused":                       TestRedirectDownToHTTPIsRefused,
		"RedirectToAnUnparsableLocationIsRefusedWithoutIt":  TestRedirectToAnUnparsableLocationIsRefusedWithoutIt,
		"RedirectOfAWriteIsNeverFollowed":                   TestRedirectOfAWriteIsNeverFollowed,
		"RedirectOfAReadIsStillFollowed":                    TestRedirectOfAReadIsStillFollowed,
		"RedirectFromTheBaseOriginToLoopbackIsRefused":      TestRedirectFromTheBaseOriginToLoopbackIsRefused,
		"RedirectOfAWriteKeepsTheUsageRefusalsFirst":        TestRedirectOfAWriteKeepsTheUsageRefusalsFirst,
		"CallerAbsoluteURLRendersNoSignedURL":               TestCallerAbsoluteURLRendersNoSignedURL,
		"CallerInsecureURLRendersNoSignedURL":               TestCallerInsecureURLRendersNoSignedURL,
	} {
		t.Run(name, test)
	}
}

// The default executor's transport failures render as the default stack's do:
// the diagnostic kept beneath the API origin, only the classification beneath
// a caller's projected URL, and a retry hook that shows the projection. A
// caller's URL on another origin never reaches an executor at all.
func TestDefaultExecutor_NetworkErrorRendersNoSignedURL(t *testing.T) {
	const origin = "https://127.0.0.1:1"
	retries := &retryURLHooks{}
	d := NewDefaultExecutor(&Config{BaseURL: origin}, &StaticTokenProvider{Token: "test"},
		WithMaxJitter(time.Millisecond), WithHooks(retries))
	// The request's policy, from the client's settings, is the one obeyed.
	client := NewClient(&Config{BaseURL: origin}, nil, WithExecutor(d),
		WithMaxRetries(2), WithBaseDelay(time.Millisecond), WithMaxJitter(time.Millisecond))

	_, err := client.Get(context.Background(), "/x?sig=SECRETVALUE")
	sdkErr := asError(t, err)
	if sdkErr.Code != CodeNetwork || !strings.Contains(sdkErr.Hint, "connection refused") || strings.Contains(sdkErr.Hint, "SECRETVALUE") {
		t.Fatalf("API-origin failure: %+v", sdkErr)
	}

	retries.urls = nil
	signed := origin + "/rails/active_storage/disk/SECRETVALUE/file.txt"
	_, err = client.Get(context.Background(), signed)
	sdkErr = asError(t, err)
	for _, text := range append(renderings(err), sdkErr.Hint) {
		if strings.Contains(text, "SECRETVALUE") {
			t.Errorf("the signed path leaked into %q", text)
		}
	}
	if len(retries.urls) != 1 || retries.urls[0] != origin {
		t.Fatalf("OnRetry URLs %q, want the projection once", retries.urls)
	}

	_, err = client.Get(context.Background(), "https://127.0.0.2:1/x?sig=SECRETVALUE")
	if e := asError(t, err); e.Code != CodeUsage || strings.Contains(err.Error(), "SECRETVALUE") {
		t.Fatalf("foreign origin: %v", err)
	}
}

type retryURLHooks struct {
	NoopHooks
	urls []string
}

func (h *retryURLHooks) OnRetry(_ context.Context, info RequestInfo, _ int, _ error) {
	h.urls = append(h.urls, info.URL)
}

// With an app's executor installed, an absolute URL off the API origin is
// refused as usage before the executor sees it, whether it comes through a
// list method's path (buildURL) or reaches singleRequest directly (the
// backstop, which runs ahead of the executor branch).
func TestExecutorNeverSeesAnAbsoluteURLOffTheAPIOrigin(t *testing.T) {
	for _, auth := range []string{"bearer", "cookie"} {
		t.Run(auth, func(t *testing.T) {
			var calls atomic.Int32
			exec := ExecutorFunc(func(context.Context, *ExecutorRequest) (*http.Response, error) {
				calls.Add(1)
				return nil, errors.New("the executor was called")
			})
			tokens := &countingTokenProvider{}
			opts := []ClientOption{WithExecutor(exec), WithMaxRetries(1)}
			if auth == "cookie" {
				opts = append(opts, WithAuthStrategy(&CookieAuth{TokenProvider: tokens}))
			}
			client := NewClient(&Config{BaseURL: execBase}, tokens, opts...)
			foreign := "https://elsewhere.example/999/boards.json?sig=SECRETVALUE"

			_, _, err := client.ForAccount("999").Boards().List(optionsContext("absolute"), foreign)
			assertUsage(t, err)
			_, err = client.doRequestURL(context.Background(), "GET", foreign, nil)
			assertUsage(t, err)
			if n := calls.Load(); n != 0 {
				t.Fatalf("executor called %d times, want 0", n)
			}
			if tokens.calls != 0 {
				t.Fatalf("token fetched %d times, want 0", tokens.calls)
			}
		})
	}
}

// Cancelling an in-flight request through the default executor projects
// http.Client.Do's *url.Error as every other transport failure is: the signed
// URL reaches neither the error, its chain, nor either side's hooks, and the
// cancellation is still context.Canceled.
func TestDefaultExecutor_CancellationRendersNoSignedURL(t *testing.T) {
	received := make(chan struct{}, 1)
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		received <- struct{}{}
		<-r.Context().Done()
		// Abort rather than return: a normal return writes a 200 that can
		// race the client's cancel and come back as a successful response.
		panic(http.ErrAbortHandler)
	}))
	defer srv.Close()

	// An API path's URL is the API's own and reaches the hooks whole on the
	// default stack too; a caller's absolute URL reaches them projected.
	for _, tc := range []struct {
		name, target string
		projected    bool
	}{
		{"API path with a signed query", "/x?sig=SECRETVALUE", false},
		{"caller's signed absolute URL", srv.URL + "/rails/active_storage/disk/SECRETVALUE/file.txt?sig=SECRETVALUE", true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			stackHooks, clientHooks := &cancelRecordingHooks{}, &cancelRecordingHooks{}
			d := NewDefaultExecutor(&Config{BaseURL: srv.URL}, &StaticTokenProvider{Token: "test"},
				WithTransport(srv.Client().Transport), WithHooks(stackHooks))
			client := NewClient(&Config{BaseURL: srv.URL}, nil, WithExecutor(d), WithHooks(clientHooks))

			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			go func() {
				<-received
				cancel()
			}()
			_, err := client.Get(ctx, tc.target)
			if !errors.Is(err, context.Canceled) {
				t.Fatalf("want context.Canceled, got %T %v", err, err)
			}
			texts := renderings(err)
			for _, h := range []*cancelRecordingHooks{stackHooks, clientHooks} {
				texts = append(texts, h.errorTexts()...)
				if tc.projected {
					texts = append(texts, h.urlTexts()...)
				}
			}
			if len(clientHooks.ends) != 1 {
				t.Fatalf("client OnRequestEnd fired %d times, want 1", len(clientHooks.ends))
			}
			for _, text := range texts {
				if strings.Contains(text, "SECRETVALUE") {
					t.Errorf("the signed URL leaked into %q", text)
				}
			}
		})
	}
}

// cancelRecordingHooks records every URL and error the hooks are shown.
type cancelRecordingHooks struct {
	NoopHooks
	mu   sync.Mutex
	urls []string
	ends []error
}

func (h *cancelRecordingHooks) OnRequestStart(ctx context.Context, info RequestInfo) context.Context {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.urls = append(h.urls, info.URL)
	return ctx
}

func (h *cancelRecordingHooks) OnRequestEnd(_ context.Context, info RequestInfo, result RequestResult) {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.urls = append(h.urls, info.URL)
	h.ends = append(h.ends, result.Error)
}

func (h *cancelRecordingHooks) OnRetry(_ context.Context, info RequestInfo, _ int, err error) {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.urls = append(h.urls, info.URL)
	if err != nil {
		h.ends = append(h.ends, err)
	}
}

func (h *cancelRecordingHooks) urlTexts() []string {
	h.mu.Lock()
	defer h.mu.Unlock()
	return append([]string(nil), h.urls...)
}

func (h *cancelRecordingHooks) errorTexts() []string {
	h.mu.Lock()
	defer h.mu.Unlock()
	var out []string
	for _, e := range h.ends {
		if e != nil {
			out = append(out, renderings(e)...)
		}
	}
	return out
}

// The executor request's headers win over an auth strategy's same-named
// header on every send, a retry and a same-origin redirect included, as the
// caller's do on the default stack: the caller's value, or the replacement a
// wrapper made before delegating.
func TestDefaultExecutor_RequestHeadersWinOverAuthOnEverySend(t *testing.T) {
	for _, tc := range []struct {
		name    string
		replace string
		want    string
	}{
		{"caller's header", "", "caller"},
		{"wrapper's replacement", "wrapper", "wrapper"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var mu sync.Mutex
			var tenants [][]string
			var auths []string
			srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				mu.Lock()
				tenants = append(tenants, r.Header.Values("X-Tenant"))
				auths = append(auths, r.Header.Get("Authorization"))
				n := len(tenants)
				mu.Unlock()
				switch n {
				case 1:
					w.Header().Set("Retry-After", "0")
					w.WriteHeader(http.StatusServiceUnavailable)
				case 2:
					http.Redirect(w, r, "/moved.json", http.StatusFound)
				default:
					w.Header().Set("Content-Type", "application/json")
					_, _ = w.Write([]byte("[]"))
				}
			}))
			defer srv.Close()

			d := NewDefaultExecutor(&Config{BaseURL: srv.URL}, nil,
				WithAuthStrategy(tenantAuth{}), WithTransport(srv.Client().Transport),
				WithMaxRetries(3), WithBaseDelay(time.Millisecond), WithMaxJitter(time.Millisecond))
			var e Executor = d
			if tc.replace != "" {
				e = ExecutorFunc(func(ctx context.Context, req *ExecutorRequest) (*http.Response, error) {
					req.Header.Set("X-Tenant", tc.replace)
					return d.Execute(ctx, req)
				})
			}
			client := NewClient(&Config{BaseURL: srv.URL}, nil, WithExecutor(e),
				WithMaxRetries(3), WithBaseDelay(time.Millisecond), WithMaxJitter(time.Millisecond))

			ctx := WithRequestOptions(context.Background(), RequestOptions{Header: http.Header{"X-Tenant": {"caller"}}})
			if _, err := client.Get(ctx, "/x.json"); err != nil {
				t.Fatal(err)
			}
			if len(tenants) != 3 {
				t.Fatalf("%d sends, want 3 (503, 302, 200)", len(tenants))
			}
			for i, got := range tenants {
				if len(got) != 1 || got[0] != tc.want {
					t.Errorf("send %d carried X-Tenant %q, want only %q", i+1, got, tc.want)
				}
				if auths[i] != "Bearer t" {
					t.Errorf("send %d carried Authorization %q", i+1, auths[i])
				}
			}
		})
	}
}

// tenantAuth authenticates and also sets a header a caller may set.
type tenantAuth struct{}

func (tenantAuth) Authenticate(_ context.Context, req *http.Request) error {
	req.Header.Set("Authorization", "Bearer t")
	req.Header.Set("X-Tenant", "auth")
	return nil
}

// A retryable *Error an executor returns reaches the caller as that same
// instance on a retry-eligible request too, not wrapped in "request failed
// after 1 attempt".
func TestExecutor_RetryableSDKErrorPassesThroughUnchanged(t *testing.T) {
	verdict := &Error{Code: CodeNetwork, Message: "Network error", Retryable: true}
	f := &fakeExecutor{respond: func(int, *ExecutorRequest) (*http.Response, error) { return nil, verdict }}
	c, account := executorAccount(t, f)

	for name, call := range map[string]func() error{
		"typed GET": func() error {
			_, _, err := account.Boards().List(context.Background(), "")
			return err
		},
		"raw GET": func() error {
			_, err := c.Get(context.Background(), "/999/boards.json")
			return err
		},
		"idempotent PATCH": func() error {
			_, _, err := account.Boards().Update(context.Background(), "7", &generated.UpdateBoardRequest{})
			return err
		},
	} {
		err := call()
		var got *Error
		if err != error(verdict) || !errors.As(err, &got) || got != verdict {
			t.Errorf("%s: got %T %v, want the executor's *Error itself", name, err, err)
		}
	}
	if n := f.count(); n != 3 {
		t.Fatalf("%d executes, want 3", n)
	}
}

// describingAuth writes the credentials and also the descriptive headers the
// executor request already carries.
type describingAuth struct{}

func (describingAuth) Authenticate(_ context.Context, req *http.Request) error {
	req.Header.Set("Authorization", "Bearer token")
	req.Header.Set("Cookie", "session_token=auth")
	req.Header.Set("Accept", "application/xml")
	req.Header.Set("User-Agent", "strategy/1.0")
	req.Header.Set("Content-Type", "text/plain")
	return nil
}

// The executor request's Accept, User-Agent and Content-Type win over the
// auth strategy's on every send, a retry and a redirect hop included, while
// the credentials stay the strategy's. The hop is a read's: a write's
// redirect is never followed (TestRedirectOfAWriteIsNeverFollowed).
func TestDefaultExecutor_RequestsDescriptiveHeadersWinOverTheAuthStrategys(t *testing.T) {
	type send struct {
		method, path                          string
		accept, ua, contentType, auth, cookie []string
	}
	for _, tc := range []struct {
		name string
		call func(*Client) error
		want []send
	}{
		{
			name: "GET answered 302, then its Location",
			call: func(c *Client) error {
				_, err := c.Get(context.Background(), "/999/boards/old")
				return err
			},
			want: []send{
				{"GET", "/999/boards/old", []string{"application/json"}, []string{"app/1.0"}, []string{"application/json"}, []string{"Bearer token"}, []string{"session_token=auth"}},
				// net/http drops Content-Type on a 302's hop, which carries no body.
				{"GET", "/999/boards/b1", []string{"application/json"}, []string{"app/1.0"}, nil, []string{"Bearer token"}, []string{"session_token=auth"}},
			},
		},
		{
			name: "PUT answered 503, then retried",
			call: func(c *Client) error {
				_, err := c.Put(context.Background(), "/999/boards/b1", map[string]string{"name": "New"})
				return err
			},
			want: []send{
				{"PUT", "/999/boards/b1", []string{"application/json"}, []string{"app/1.0"}, []string{"application/json"}, []string{"Bearer token"}, []string{"session_token=auth"}},
				{"PUT", "/999/boards/b1", []string{"application/json"}, []string{"app/1.0"}, []string{"application/json"}, []string{"Bearer token"}, []string{"session_token=auth"}},
			},
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var mu sync.Mutex
			var sent []send
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				mu.Lock()
				sent = append(sent, send{r.Method, r.URL.Path,
					r.Header.Values("Accept"), r.Header.Values("User-Agent"), r.Header.Values("Content-Type"),
					r.Header.Values("Authorization"), r.Header.Values("Cookie")})
				n := len(sent)
				mu.Unlock()
				switch {
				case r.URL.Path == "/999/boards/old":
					http.Redirect(w, r, "/999/boards/b1", http.StatusFound)
				case r.Method == http.MethodPut && n == 1:
					w.Header().Set("Retry-After", "0")
					w.WriteHeader(http.StatusServiceUnavailable)
				default:
					w.Header().Set("Content-Type", "application/json")
					fmt.Fprint(w, boardJSON)
				}
			}))
			defer srv.Close()

			d := NewDefaultExecutor(&Config{BaseURL: srv.URL}, nil, WithAuthStrategy(describingAuth{}),
				WithMaxRetries(3), WithBaseDelay(time.Millisecond), WithMaxJitter(time.Millisecond))
			client := NewClient(&Config{BaseURL: srv.URL}, nil, WithExecutor(d), WithUserAgent("app/1.0"),
				WithMaxRetries(3), WithBaseDelay(time.Millisecond), WithMaxJitter(time.Millisecond))
			if err := tc.call(client); err != nil {
				t.Fatal(err)
			}
			if !reflect.DeepEqual(sent, tc.want) {
				t.Fatalf("sends:\n got %+v\nwant %+v", sent, tc.want)
			}
		})
	}
}
