package fizzy

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"math/rand"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"time"
)

// Executor sends the SDK's API requests for an app that brings its own
// network runtime: its own auth, retry policy, cache, identities (README,
// "Request executor"; basecamp-sdk SPEC §13 "Request Executor"). Install one
// with WithExecutor.
//
// The SDK describes each request and the executor decides how to send it. A
// client on an executor never authenticates, never retries, never consults
// its ETag cache and has no redirect policy: each call, and each page of a
// walk, is exactly one Execute, whatever comes back. The SDK still builds the
// request, validates the caller's headers, fires the request hooks and maps
// the response as it always does.
//
// Execute returns the final response, whatever its status: a 401, 429 or 503
// is a response, not an error. Return ErrCacheMiss (wrapped or not) for a
// cache-only request it cannot answer, ErrExecutorTimeout when it gave up
// waiting, and ctx's own error when ctx is done. Any other error is the app's
// and reaches the caller, and OnRequestEnd, unchanged: the same instance, not
// wrapped as a network error, so the app's own matching on it still works. A
// *fizzy.Error it returns surfaces unchanged too; the default executor
// returns its own transport's failures as one. The response's Request, when
// set, names where the final response came from (after any redirect the
// executor followed); the caller of Execute closes the response body.
//
// Follow a GET's or HEAD's redirects as you like, but never a write's: a 3xx
// answering any other method comes back as that 3xx, with nothing sent to its
// Location (with net/http, a CheckRedirect that returns
// http.ErrUseLastResponse when via[0].Method is neither GET nor HEAD). A
// resent write is a different write, and a write turned into a GET reads
// back a 200 though nothing was written.
type Executor interface {
	Execute(ctx context.Context, req *ExecutorRequest) (*http.Response, error)
}

// ExecutorFunc adapts a function to the Executor interface.
type ExecutorFunc func(ctx context.Context, req *ExecutorRequest) (*http.Response, error)

// Execute calls f(ctx, req).
func (f ExecutorFunc) Execute(ctx context.Context, req *ExecutorRequest) (*http.Response, error) {
	return f(ctx, req)
}

var (
	// ErrCacheMiss is what an executor returns for a request carrying
	// Cache-Control: only-if-cached that it holds nothing for. The client
	// maps it to a cache_miss *Error (not retryable) that wraps it.
	ErrCacheMiss = errors.New("fizzy: cache miss")
	// ErrExecutorTimeout is what an executor returns when it gave up waiting.
	// The client maps it to a retryable network *Error that wraps it; the SDK
	// never resends, so retrying is the caller's call.
	ErrExecutorTimeout = errors.New("fizzy: executor timed out")
)

// ExecutorRequest is one API request, as the SDK built it.
type ExecutorRequest struct {
	// Operation is the generated operation the request belongs to, as
	// Service and Operation ("Boards", "List"). Zero for a request no
	// generated operation built: a walk's or page read's later pages and the
	// raw Client.Get family.
	Operation OperationInfo
	// OperationID is the generated operation's ID ("ListBoards"), empty when
	// Operation is zero.
	OperationID string
	// Method is the method the SDK built. It is the basis of Idempotent.
	Method string
	// URL is absolute and on the API origin; a walk's next page is
	// same-origin by the SDK's Link validation.
	URL *url.URL
	// Header holds User-Agent, Accept, Content-Type and the caller's
	// validated headers. Never Authorization, and never Cookie but the one a
	// MagicLinkFlow sends: its pending token on RedeemMagicLink, the flow's
	// state rather than a credential the executor could hold (see SkipAuth).
	Header http.Header
	// Body is nil for a request without one. JSON bodies are bytes.
	Body *RequestBody
	// Idempotent reports whether resending the request after a lost answer is
	// safe, as the spec classes it: every method but POST (Fizzy's PATCH
	// updates are retried like reads), and a POST the spec marks idempotent.
	Idempotent bool
	// RetryPolicy is the operation's retry policy under the calling client's
	// retry settings: what the default stack would do. The default executor
	// honours all of it (RetryOn, MaxAttempts, BaseDelay, Backoff), so a
	// wrapper that narrows or caps it before delegating changes what it does.
	// A zero policy (MaxAttempts 0, which the SDK never sends) runs on the
	// default executor's own settings. The SDK never retries under an app
	// executor; an executor that wants the SDK's behaviour can honour it.
	RetryPolicy RetryPolicy
	// RequestOptions are the call's options (WithRequestOptions). Opaque
	// per-call values ride ctx, which Execute receives.
	RequestOptions RequestOptions
	// SkipAuth asks for the request to be sent without the client's
	// credentials: no session cookie, no bearer token, nothing the app's auth
	// adds. A MagicLinkFlow sets it on every request it builds, since signing
	// in is the step before there is a session, and the only credential its
	// requests carry is the flow's own Cookie in Header. It is false for every
	// generated operation called normally.
	//
	// The default executor honours it: it runs no auth strategy on any attempt
	// or redirect hop and sends Header's Cookie as given, while every other
	// protection (origin checks, credential refusal, retries, redirect guards,
	// hooks) still applies. An app executor that does its own auth should
	// honour it too, and send no session credentials on such a request.
	SkipAuth bool
}

// UploadProgressReporter is implemented by an executor that declares upload
// progress: SupportsUploadProgress reports whether it calls a RequestBody's
// OnProgress as bytes go out. An executor that does not implement it declares
// no progress. The SDK never depends on OnProgress firing.
type UploadProgressReporter interface {
	SupportsUploadProgress() bool
}

// ExecutorSupportsUploadProgress reports whether e declares upload progress.
func ExecutorSupportsUploadProgress(e Executor) bool {
	r, ok := e.(UploadProgressReporter)
	return ok && r.SupportsUploadProgress()
}

// SupportsUploadProgress reports whether a RequestBody's OnProgress fires on
// this client's requests: always on the default stack, and under an app
// executor only when the executor declares it.
func (c *Client) SupportsUploadProgress() bool {
	return c.executor == nil || ExecutorSupportsUploadProgress(c.executor)
}

// RetryPolicy is a request's retry policy.
type RetryPolicy struct {
	// MaxAttempts is the total attempts, first included: 1 when the request
	// is not retry-eligible.
	MaxAttempts int
	// RetryOn is the statuses the default executor retries.
	RetryOn []int
	// BaseDelay is the delay before the first retry.
	BaseDelay time.Duration
	// Backoff is the delay curve: "exponential", "linear" or "constant". A
	// Retry-After on a retried status replaces the computed delay.
	Backoff string
}

// maxBackoffDelay caps a computed backoff, so no attempt number overflows the
// delay.
const maxBackoffDelay = 5 * time.Minute

// delay is the computed sleep before retry attempt+1 (attempt is 1-based).
// An unknown Backoff is exponential.
func (p RetryPolicy) delay(attempt int) time.Duration {
	base := max(p.BaseDelay, 0)
	attempt = max(attempt, 1)
	switch p.Backoff {
	case "constant":
		return min(base, maxBackoffDelay)
	case "linear":
		if base > 0 && int64(attempt) > int64(maxBackoffDelay)/int64(base) {
			return maxBackoffDelay
		}
		return min(base*time.Duration(attempt), maxBackoffDelay)
	}
	d := base
	for i := 1; i < attempt && d < maxBackoffDelay; i++ {
		d *= 2
	}
	return min(d, maxBackoffDelay)
}

// isWriteRedirect reports whether status is a 3xx answering a method other
// than GET or HEAD: one the client's redirect policy returns unfollowed, and
// that the default executor never resends, whatever a policy's RetryOn says.
func isWriteRedirect(method string, status int) bool {
	return status >= 300 && status <= 399 && method != http.MethodGet && method != http.MethodHead
}

// retryableStatuses are the statuses the default stack retries on an
// idempotent request: 429, 500, 502, 503 and 504.
func retryableStatuses() []int {
	return []int{http.StatusTooManyRequests, http.StatusInternalServerError, http.StatusBadGateway, http.StatusServiceUnavailable, http.StatusGatewayTimeout}
}

// requestIdempotent reports whether a request on ctx is safe to resend, as
// the spec classes it: every method but POST (PATCH included: Fizzy's spec
// retries DELETE and PATCH like a read), and a POST the operation marks
// (WithIdempotent); never an operation the spec marks not to retry
// (WithNoRetry).
func requestIdempotent(ctx context.Context, method string) bool {
	if isNoRetry(ctx) {
		// The spec's @noRetry operations (session ops, ResetJoinCode, the
		// UnTriage/Unpin toggles) are not safe to resend, whatever the method.
		return false
	}
	return method != http.MethodPost || isIdempotent(ctx)
}

// clientRetryPolicy is the policy the default stack applies to a request on
// ctx, under this client's retry settings: as many attempts as doRequestURL
// makes, on the statuses singleRequest marks retryable.
func (c *Client) clientRetryPolicy(ctx context.Context, method string) RetryPolicy {
	p := RetryPolicy{
		MaxAttempts: 1,
		RetryOn:     retryableStatuses(),
		BaseDelay:   max(c.httpOpts.BaseDelay, 0),
		Backoff:     "exponential",
	}
	if requestIdempotent(ctx, method) {
		p.MaxAttempts = max(c.httpOpts.MaxRetries, 1)
	}
	return p
}

// NewHTTPRequest builds an *http.Request for req on ctx, with the body opened
// from its start (reporting progress when the body's OnProgress is set) and a
// GetBody that reopens it, for an executor that sends through net/http.
func (req *ExecutorRequest) NewHTTPRequest(ctx context.Context) (*http.Request, error) {
	if req.URL == nil {
		return nil, errors.New("fizzy: ExecutorRequest has no URL")
	}
	var body io.ReadCloser
	if req.Body != nil {
		rc, err := req.Body.Reader()
		if err != nil {
			return nil, err
		}
		body = rc
	}
	u := *req.URL
	hr, err := http.NewRequestWithContext(ctx, req.Method, u.String(), nil)
	if err != nil {
		if body != nil {
			_ = body.Close()
		}
		return nil, err
	}
	hr.URL = &u
	hr.Header = req.Header.Clone()
	if hr.Header == nil {
		hr.Header = make(http.Header)
	}
	if body != nil {
		hr.Body = body
		hr.ContentLength = req.Body.ContentLength()
		if hr.ContentLength < 0 {
			hr.ContentLength = 0 // unknown: net/http sends it chunked
		}
		if hr.ContentLength == 0 && req.Body.Bytes != nil {
			_ = body.Close()
			hr.Body = http.NoBody
		}
		b := req.Body
		// GetBody opens nothing until read. net/http calls it for a 307 or
		// 308 before the redirect check runs, and the check returns a
		// write's 3xx unread: an eager reopen there would open a file or a
		// caller's stream for nothing, and a failure to reopen would replace
		// the 3xx, its status and request id with a network error (which an
		// idempotent request would retry, sending the write again). A
		// transport rewind (a retry on a fresh connection, HTTP/2's
		// included) reads the body, so it opens then as before.
		hr.GetBody = func() (io.ReadCloser, error) { return &lazyBody{open: b.Reader}, nil }
	}
	// A request that is not Idempotent but carries an Idempotency-Key must not
	// be resent by net/http on its own after a reused connection fails, to an
	// origin not known to honour the key: with a body it gets no GetBody, and
	// without one its key goes under the lowercase name net/http does not
	// count (guardTransportReplay).
	guardTransportReplay(hr, req.Idempotent)
	return hr, nil
}

// lazyBody opens its source on the first Read, so a body handed out and
// closed unread (a write's refused redirect) never opens it.
type lazyBody struct {
	open   func() (io.ReadCloser, error)
	mu     sync.Mutex
	rc     io.ReadCloser
	err    error
	closed bool
}

func (l *lazyBody) Read(p []byte) (int, error) {
	l.mu.Lock()
	if l.rc == nil && l.err == nil {
		if l.closed {
			l.err = errors.New("fizzy: request body read after close")
		} else {
			l.rc, l.err = l.open()
		}
	}
	rc, err := l.rc, l.err
	l.mu.Unlock()
	if err != nil {
		return 0, err
	}
	return rc.Read(p)
}

func (l *lazyBody) Close() error {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.closed = true
	if l.rc != nil {
		return l.rc.Close()
	}
	return nil
}

// WithExecutor sends every API request the client makes through e (README,
// "Request executor"). The client then never authenticates, retries, caches
// or follows a redirect itself, so it needs no token provider: pass nil.
// NewClient refuses, with a usage *Error panic, an executor combined with
// WithTransport, WithHTTPClient, WithCache or Config.CacheEnabled, which
// belong to the default stack.
func WithExecutor(e Executor) ClientOption {
	return func(c *Client) {
		c.executor = e
	}
}

// validateExecutorOptions refuses the options an executor replaces.
func (c *Client) validateExecutorOptions() {
	if c.executor == nil {
		return
	}
	var conflict string
	switch {
	case c.httpOpts.Transport != nil:
		conflict = "WithTransport"
	case c.httpClientSet:
		conflict = "WithHTTPClient"
	case c.cache != nil:
		conflict = "WithCache"
	case c.cfg.CacheEnabled:
		conflict = "Config.CacheEnabled"
	}
	if conflict != "" {
		panic(ErrUsage("fizzy: WithExecutor cannot be combined with " + conflict + ": the executor owns transport and caching"))
	}
}

// operationIDKey carries the generated operation a request belongs to, set by
// the generated service methods.
type operationIDKey struct{}

// withOperation marks ctx with the generated operation id the call belongs to.
func withOperation(ctx context.Context, operationID string) context.Context {
	return context.WithValue(ctx, operationIDKey{}, operationID)
}

// operationFromContext is the generated operation a request on ctx belongs
// to, its id and its service and method from OperationRegistry.
func operationFromContext(ctx context.Context) (string, OperationInfo) {
	id, _ := ctx.Value(operationIDKey{}).(string)
	if id == "" {
		return "", OperationInfo{}
	}
	info := OperationInfo{}
	if method, ok := OperationRegistry[id]; ok {
		service, op, _ := strings.Cut(method, ".")
		info.Service = strings.TrimSuffix(service, "Service")
		info.Operation = op
	}
	return id, info
}

// executeRequest hands req, built by singleRequest, to the client's executor
// once: the descriptive and caller headers set (no Authorization), request
// hooks around it with attempt 1, and the executor's outcome mapped. A status
// is returned as a response for mapResponse.
func (c *Client) executeRequest(ctx context.Context, req *http.Request, body []byte, callerHdr http.Header) (*http.Response, error) {
	rawURL := req.URL.String()
	if !isSameOrigin(rawURL, c.cfg.BaseURL) {
		return nil, ErrUsage("fizzy: an executor sends only API requests; " + describeOrigin(rawURL) + " is not the configured base URL's origin")
	}
	c.setDescriptiveHeaders(req)
	// The cache policy's directive goes on the request too, before the
	// caller's headers (basecamp-sdk SPEC §13 "Cache Policy and Reactive
	// Reads"), so an executor that keys on either sees it.
	setCachePolicyHeader(req)
	c.attachFreshAfter(req)
	setIdempotencyKey(req)
	setCallerHeaders(req, callerHdr)

	u := *req.URL
	er := &ExecutorRequest{
		Method:      req.Method,
		URL:         &u,
		Header:      req.Header.Clone(),
		Idempotent:  requestIdempotent(ctx, req.Method),
		RetryPolicy: c.clientRetryPolicy(ctx, req.Method),
		SkipAuth:    c.skipAuth,
	}
	// A keyed create built while the origin honours keys is retry-eligible
	// under its declared block (README, "Idempotency keys"): what the
	// default stack would do, though under an app executor the SDK itself
	// sends each call once.
	// The one keyless request a refused minted key is resent as carries the
	// operation but no call state: it stays single-attempt.
	if block, keyed := keyedOperationOf(ctx, req.Method); keyed && keyedCallOf(ctx) != nil && c.idempotency.honoured() && !isNoRetry(ctx) {
		er.Idempotent = true
		er.RetryPolicy = RetryPolicy{
			MaxAttempts: min(max(c.httpOpts.MaxRetries, 1), block.MaxAttempts),
			RetryOn:     append([]int(nil), block.RetryOn...),
			BaseDelay:   max(c.httpOpts.BaseDelay, 0),
			Backoff:     block.Backoff,
		}
	}
	er.OperationID, er.Operation = operationFromContext(ctx)
	if er.OperationID != "" {
		er.Operation.IsMutation = req.Method != http.MethodGet
	}
	if opts, ok := RequestOptionsFromContext(ctx); ok {
		er.RequestOptions = opts
	}
	// The policy has no effect off a GET (basecamp-sdk SPEC §13): a write is
	// handed Default, and so is an undeclared value.
	er.RequestOptions.CachePolicy = cachePolicyOf(req)
	if body != nil {
		er.Body = BytesBody(req.Header.Get("Content-Type"), body)
	}

	displayURL := rawURL
	if isProjectedRequest(ctx) {
		displayURL = projectURL(rawURL, false)
	}
	info := RequestInfo{Method: req.Method, URL: displayURL, Attempt: 1}
	hookCtx := c.hooks.OnRequestStart(ctx, info)
	start := time.Now()
	var result RequestResult
	defer func() {
		result.Duration = time.Since(start)
		c.hooks.OnRequestEnd(hookCtx, info, result)
	}()

	c.logger.Debug("executor request", "method", req.Method, "url", projectURL(displayURL, !isProjectedRequest(ctx)))
	resp, err := c.executor.Execute(hookCtx, er)
	if err != nil {
		if resp != nil && resp.Body != nil {
			_ = resp.Body.Close()
		}
		mapped := executorError(err)
		var timedOut *Error
		if errors.Is(err, ErrExecutorTimeout) && errors.As(mapped, &timedOut) {
			// The SDK's own network error: a keyed POST's carries its key and
			// is not retryable, as its lost response on the default stack is
			// (README, "Idempotency keys").
			key := sentIdempotencyKey(req)
			mapped = withIdempotencyKey(keyedNetworkError(ctx, timedOut, key), key)
		}
		result.Error = mapped
		return nil, mapped
	}
	if resp == nil {
		key := sentIdempotencyKey(req)
		mapped := withIdempotencyKey(keyedNetworkError(ctx, ErrNetwork(errors.New("executor returned no response and no error")), key), key)
		result.Error = mapped
		return nil, mapped
	}
	if resp.Body == nil {
		resp.Body = http.NoBody
	}
	// An executor returns the final response: a 1xx is an interim response its
	// stack should have consumed, and a number outside 100-599 is no HTTP
	// status. Either is the executor's defect, refused before any mapping.
	if resp.StatusCode < 200 || resp.StatusCode > 599 {
		_ = resp.Body.Close()
		mapped := ErrUsage(fmt.Sprintf("executor returned status %d; an executor returns the final response, 200 to 599", resp.StatusCode))
		result.Error = mapped
		return nil, mapped
	}
	// The SDK's request stands for the exchange: its headers decide a
	// cache-miss 504. The executor's final URL, when it followed a redirect
	// and says so, is what a walk resolves its next link against.
	final := req
	if resp.Request != nil && resp.Request.URL != nil && resp.Request.URL.String() != rawURL {
		moved := *req
		moved.URL = resp.Request.URL
		final = &moved
	}
	if isRevalidated(resp) {
		// A wrapped DefaultExecutor's 200 made of a 304 keeps its mark, so
		// observeResponse does not read it as a 2xx withdrawing key support.
		final = markRevalidated(final)
	}
	resp.Request = final
	// What the response tells the client is read before anything maps it,
	// whatever its status.
	c.observeResponse(req, resp)
	result.StatusCode = resp.StatusCode
	result.RetryAfter = parseRetryAfter(resp.Header.Get("Retry-After"))
	return resp, nil
}

// executorError maps an executor's error. Only the outcomes the SDK acts on
// are translated: a cache miss and a timeout, which map even past the
// caller's deadline (the executor said which it was), and cancellation, which
// propagates as it is. Any other error is the app's and passes through as the same
// instance; a *fizzy.Error (a wrapped default executor's verdict) included.
func executorError(err error) error {
	var sdkErr *Error
	switch {
	case errors.Is(err, ErrCacheMiss):
		return &Error{Code: CodeCacheMiss, Message: "Cache miss", Hint: "The request was cache-only and nothing was stored", Cause: err}
	case errors.As(err, &sdkErr):
		return err
	case errors.Is(err, ErrExecutorTimeout):
		return &Error{Code: CodeNetwork, Message: "Network error", Hint: "the executor timed out", Retryable: true, Cause: err}
	}
	// Cancellation (ctx done, context.Canceled) propagates as it is, and any
	// other error is the app's: the same instance, not wrapped, copied or
	// re-rendered.
	return err
}

// hasHeader reports whether h carries name, under any spelling of it.
func hasHeader(h http.Header, name string) bool {
	for key, values := range h {
		if len(values) > 0 && http.CanonicalHeaderKey(key) == name {
			return true
		}
	}
	return false
}

// isCacheMissResponse reports whether resp is a 504 answering a request
// carrying Cache-Control: only-if-cached (RFC 9111 §5.2.1.7).
func isCacheMissResponse(req *http.Request, resp *http.Response) bool {
	if resp.StatusCode != http.StatusGatewayTimeout || req == nil {
		return false
	}
	for _, v := range req.Header.Values("Cache-Control") {
		for _, directive := range strings.Split(v, ",") {
			if strings.EqualFold(strings.TrimSpace(directive), "only-if-cached") {
				return true
			}
		}
	}
	return false
}

// errCacheMiss is a cache-only read the ETag cache could not answer, with
// nothing sent (basecamp-sdk SPEC §13 "Cache Policy and Reactive Reads").
func errCacheMiss() *Error {
	return &Error{Code: CodeCacheMiss, Message: "Cache miss", Hint: "The request was cache-only and nothing was stored", Cause: ErrCacheMiss}
}

// errCacheMissStatus is a 504 answering only-if-cached.
func errCacheMissStatus(requestID string) *Error {
	return &Error{
		Code:       CodeCacheMiss,
		Message:    "Cache miss (504)",
		Hint:       "The request was cache-only (Cache-Control: only-if-cached) and nothing was stored",
		HTTPStatus: http.StatusGatewayTimeout,
		RequestID:  requestID,
	}
}

// DefaultExecutor is the SDK's own request stack as an Executor, for an app
// that wraps it (to log, or to route some operations to its own runtime)
// rather than replace it: the auth strategy, the retry policy for idempotent
// requests (Retry-After honoured), the ETag cache, the redirect policy and
// the transport, all configured with the same ClientOptions as NewClient.
//
// Its redirect policy is the client's: a same-origin redirect of a GET or
// HEAD is followed, one off the origin or to a URL carrying userinfo is
// refused with a usage *Error, and a write's redirect is never followed: the
// 3xx is returned as the response, unretried, with nothing sent to its
// Location.
//
// A client built without WithExecutor does not route through a
// DefaultExecutor; it keeps its own stack, which this one mirrors.
type DefaultExecutor struct {
	c *Client
}

// NewDefaultExecutor returns a DefaultExecutor configured like
// NewClient(cfg, tokenProvider, opts...). WithExecutor among opts is refused
// with a usage *Error panic.
func NewDefaultExecutor(cfg *Config, tokenProvider TokenProvider, opts ...ClientOption) *DefaultExecutor {
	c := NewClient(cfg, tokenProvider, opts...)
	if c.executor != nil {
		panic(ErrUsage("fizzy: NewDefaultExecutor cannot take WithExecutor"))
	}
	return &DefaultExecutor{c: c}
}

// SupportsUploadProgress is true: the default executor opens the body through
// NewHTTPRequest, which reports progress as net/http reads it.
func (d *DefaultExecutor) SupportsUploadProgress() bool { return true }

// Execute sends req with the default stack's policy and returns the final
// response, whatever its status.
func (d *DefaultExecutor) Execute(ctx context.Context, req *ExecutorRequest) (*http.Response, error) {
	c := d.c
	if req == nil || req.URL == nil {
		return nil, ErrUsage("executor request has no URL")
	}
	// A URL carrying a username or password is refused on any origin, before
	// the credential provider or the wire is touched, as the client refuses
	// one (requireAPIOrigin): net/http would send it as Basic Authorization.
	// The message names the origin only.
	if req.URL.User != nil {
		return nil, ErrUsage("fizzy: the default executor refuses a URL carrying a username or password; got one on " + describeOrigin(req.URL.String()))
	}
	// Credentials go only to the API origin (loopback aside, for local
	// development and the conformance suite).
	if target := req.URL.String(); !isLocalhost(target) && !isSameOrigin(target, c.cfg.BaseURL) {
		return nil, ErrUsage("fizzy: the default executor sends only API requests; " + describeOrigin(target) + " is not the configured base URL's origin")
	}

	// The policy is the request's own, all of it: a wrapper that narrows or
	// caps it before delegating is obeyed. A request built by hand carries
	// none (MaxAttempts 0) and runs on this executor's own settings.
	policy := req.RetryPolicy
	if policy.MaxAttempts == 0 {
		policy = c.clientRetryPolicy(ctx, req.Method)
		if !req.Idempotent {
			policy.MaxAttempts = 1
		}
	}

	// The call's options are the request's, as a wrapper may have changed
	// them, whatever the context it hands the request on under carries.
	ctx = context.WithValue(ctx, requestOptionsKey{}, RequestOptions{Header: req.RequestOptions.Header.Clone(), CachePolicy: req.RequestOptions.CachePolicy, Freshness: req.RequestOptions.Freshness})

	for attempt := 1; ; attempt++ {
		hr, err := req.NewHTTPRequest(contextWithAttempt(ctx, attempt))
		if err != nil {
			return nil, err
		}
		// A request sent without the client's credentials (SkipAuth) goes out
		// with exactly the headers it carries, its own Cookie included.
		if !req.SkipAuth {
			if err := c.authenticate(ctx, hr); err != nil {
				if hr.Body != nil {
					_ = hr.Body.Close()
				}
				return nil, err
			}
			restoreRequestHeaders(hr, req.Header)
		}
		// The directive the request's options mean, when its headers carry
		// none: a request built by hand, or one a wrapper re-policied and
		// took the old directive off. A Cache-Control it carries wins, as a
		// caller's does on the default stack.
		if !hasHeader(req.Header, "Cache-Control") {
			setCachePolicyHeader(hr)
		}
		hr, cacheKey, cached := d.conditionalGET(req, hr)
		if c.cache != nil && cachePolicyOf(hr) == CachePolicyCacheOnly {
			// Answered from the store without sending anything, or a miss
			// (basecamp-sdk SPEC §13 "Cache Policy and Reactive Reads"),
			// unless the call is already cancelled: that is its answer.
			if hr.Body != nil {
				_ = hr.Body.Close()
			}
			if err := ctx.Err(); err != nil {
				return nil, err
			}
			if !cached.answerable() {
				return nil, ErrCacheMiss
			}
			answered := hr
			if u, perr := url.Parse(cached.URL); perr == nil {
				moved := *hr
				moved.URL = u
				answered = &moved
			}
			return &http.Response{
				Status: "200 OK", StatusCode: http.StatusOK, Proto: "HTTP/1.1", ProtoMajor: 1, ProtoMinor: 1,
				Header: cached.header(), Body: io.NopCloser(bytes.NewReader(cached.Body)), ContentLength: int64(len(cached.Body)), Request: answered,
			}, nil
		}

		hr = watchRedirects(hr)
		key := sentIdempotencyKey(hr)
		guardTransportReplay(hr, req.Idempotent)
		resp, err := c.httpClient.Do(hr)
		if err == nil && cacheKey != "" && evictingStatus(resp.StatusCode) {
			// The credential no longer reads the entry, or the resource is
			// gone (basecamp-sdk SPEC §17).
			_ = c.cache.remove(cacheKey)
		}
		var lastErr error
		switch {
		case err != nil:
			var refused *crossOriginRedirectError
			if errors.As(err, &refused) {
				return nil, ErrUsage(refused.Error())
			}
			if ctx.Err() != nil || errors.Is(err, context.Canceled) {
				// The cancellation, projected as any other transport failure
				// is: http.Client.Do's *url.Error carries the whole URL, a
				// signed query included. The context sentinel survives the
				// projection, so errors.Is still finds it.
				return nil, redactTransportError(err, c.trustedOrigin(ctx))
			}
			// Beneath a projected URL (a caller's absolute URL, which may be
			// signed) only the failure's classification survives, as on the
			// default stack.
			mapped := networkError(err, c.trustedOrigin(ctx))
			lastErr = mapped
			if !req.Idempotent || attempt >= policy.MaxAttempts {
				// A keyed create's lost response carries its key and is not
				// retryable (README, "Idempotency keys").
				return nil, keyedNetworkError(ctx, mapped, key)
			}
		case resp.StatusCode == http.StatusNotModified && cached != nil && answeredAtRequestURL(hr, resp):
			// The store's own validator was answered, for the URL the entry
			// was stored under: the stored 200.
			drainAndClose(resp)
			headers, entry := revalidated(cached, resp.Header, hr.URL.String())
			if freshnessOf(resp.Header) != "stale" {
				// A stale 304 answers from the entry and stores nothing back.
				_ = c.cache.revalidate(cacheKey, cached, entry)
			}
			// Marked, so the client reading it does not take this 200 for a
			// 2xx that says the origin does not honour keys.
			return &http.Response{
				Status: "200 OK", StatusCode: http.StatusOK, Proto: "HTTP/1.1", ProtoMajor: 1, ProtoMinor: 1,
				Header: headers, Body: io.NopCloser(bytes.NewReader(cached.Body)), ContentLength: int64(len(cached.Body)), Request: markRevalidated(resp.Request),
			}, nil
		case resp.StatusCode == http.StatusOK && cacheKey != "" && resp.Header.Get("ETag") != "" && answeredAtRequestURL(hr, resp) && freshnessOf(resp.Header) != "stale":
			b, err := limitedReadAll(resp.Body, MaxResponseBodyBytes)
			_ = resp.Body.Close()
			if err != nil {
				return nil, fmt.Errorf("failed to read response: %w", err)
			}
			_ = c.cache.Put(cacheKey, newCacheEntry(resp.Header.Get("ETag"), b, resp.Header, hr.URL.String()))
			resp.Body = io.NopCloser(bytes.NewReader(b))
			return resp, nil
		case isCacheMissResponse(hr, resp) || isWriteRedirect(req.Method, resp.StatusCode) || !req.Idempotent || attempt >= policy.MaxAttempts ||
			!containsStatus(policy.RetryOn, resp.StatusCode) && !retriesInProgress(hr, resp):
			// A keyed create also retries a 409 whose error body's code is
			// idempotency_in_progress: its first attempt is still running.
			// A write's redirect is its answer, whatever the policy lists:
			// resending it to the same URL would repeat the write the
			// redirect policy declined to follow.
			return resp, nil
		default:
			lastErr = ErrAPI(resp.StatusCode, fmt.Sprintf("Request failed (HTTP %d)", resp.StatusCode))
		}

		delay := policy.delay(attempt) + c.jitter()
		if resp != nil {
			if seconds := parseRetryAfter(resp.Header.Get("Retry-After")); seconds > 0 {
				delay = time.Duration(seconds) * time.Second
			}
			drainAndClose(resp)
		}
		displayURL := req.URL.String()
		if isProjectedRequest(ctx) {
			displayURL = projectURL(displayURL, false)
		}
		c.hooks.OnRetry(ctx, RequestInfo{Method: req.Method, URL: displayURL, Attempt: attempt}, attempt+1, lastErr)
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-time.After(delay):
		}
	}
}

// restoreRequestHeaders puts the executor request's headers back over whatever
// the auth strategy set under the same names, credentials aside: on the
// default stack the caller's headers go on after auth, so a caller's (or a
// wrapper's replacement) X-Tenant or If-None-Match wins on every attempt
// there, and must here too. Authorization and Cookie stay the strategy's.
func restoreRequestHeaders(hr *http.Request, h http.Header) {
	for name, values := range h {
		canonical := http.CanonicalHeaderKey(name)
		if canonical == "Authorization" || canonical == "Cookie" {
			continue
		}
		delete(hr.Header, name)
		hr.Header[canonical] = append([]string(nil), values...)
	}
}

// conditionalGET makes a GET conditional on the ETag store, as the default
// stack does (Client.conditionalGET): only when the store is on, and never
// for a call carrying caller headers or a validator of its own (the caller's
// conditional GET). It returns the request to send, marked when the store set
// its validator; a cache-only read is sent no validator, since it is not sent.
func (d *DefaultExecutor) conditionalGET(req *ExecutorRequest, hr *http.Request) (*http.Request, string, *CacheEntry) {
	key, cached := d.c.conditionalGET(hr, len(req.RequestOptions.Header) > 0, req.Header)
	if cached != nil && cachePolicyOf(hr) != CachePolicyCacheOnly {
		hr = withStoreValidator(hr, cached.ETag)
	}
	return hr, key, cached
}

// jitter is a random delay below MaxJitter.
func (c *Client) jitter() time.Duration {
	if c.httpOpts.MaxJitter <= 0 {
		return 0
	}
	return time.Duration(rand.Int63n(int64(c.httpOpts.MaxJitter))) // #nosec G404 -- jitter doesn't need cryptographic randomness
}

func containsStatus(set []int, status int) bool {
	for _, s := range set {
		if s == status {
			return true
		}
	}
	return false
}

func drainAndClose(resp *http.Response) {
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, MaxErrorBodyBytes))
	_ = resp.Body.Close()
}
