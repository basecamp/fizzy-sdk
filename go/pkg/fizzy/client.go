package fizzy

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"math/rand"
	"net/http"
	"net/url"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

// DefaultUserAgent is the default User-Agent header value.
const DefaultUserAgent = "fizzy-sdk-go/" + Version + " (api:" + APIVersion + ")"

// Client is an HTTP client for the Fizzy API.
// Client holds shared resources and is used to create AccountClient instances
// for specific Fizzy accounts via the ForAccount method.
//
// Client is safe for concurrent use after construction. Do not modify
// the Config after the client is in use by multiple goroutines.
type Client struct {
	httpClient    *http.Client
	tokenProvider TokenProvider
	authStrategy  AuthStrategy
	cfg           *Config
	cache         *Cache
	userAgent     string
	logger        *slog.Logger
	httpOpts      HTTPOptions
	hooks         Hooks

	// executor, when set, sends every API request (WithExecutor; README,
	// "Request executor") in place of the auth, retry, cache and transport
	// stack below it.
	executor      Executor
	httpClientSet bool
	// skipAuth marks every request this client hands its executor SkipAuth:
	// a MagicLinkFlow's client, which signs in before there is a session.
	skipAuth bool
	// devHosts are the hosts WithDevelopmentHTTPHosts lets use plain http,
	// nil for none. A pointer keeps Client comparable.
	devHosts *devHostSet

	// storageTransport, when set, carries Upload's storage PUT in place of the
	// shared one (uploads.go); unexported, a test seam. Never the transport
	// WithTransport or WithHTTPClient gave.
	storageTransport http.RoundTripper
	// storageStall, when positive, replaces storageStallTimeout for this
	// client's storage PUT; unexported, a test seam, so tests needn't wait
	// two minutes.
	storageStall time.Duration

	// credentials records every header the auth strategy has set, so the
	// ETag cache's key covers each credential a request carries
	// (basecamp-sdk SPEC §17 "Cache Key").
	credentials *credentialNames

	// jar holds the read-your-writes tokens the client's writes earned, and
	// idempotency what it knows of its API origin's Idempotency-Key support
	// (README, "Read-your-writes tokens", "Idempotency keys"). Both are the
	// client's for its lifetime, shared by its account clients.
	jar         *FreshAfterJar
	idempotency *idempotencySupport

	// Account-independent services
	accessTokensMu sync.Mutex
	accessTokens   *AccessTokensService
	sessionsMu     sync.Mutex
	sessions       *SessionsService
	devicesMu      sync.Mutex
	devices        *DevicesService
	identityMu     sync.Mutex
	identity       *IdentityService
}

// AccountClient is an HTTP client bound to a specific Fizzy account.
// Create an AccountClient using Client.ForAccount(accountID).
// AccountClient is safe for concurrent use.
//
// The Fizzy API requires an account ID in the URL path. AccountClient shares
// the parent Client's generated API client and HTTP resources. Creating
// multiple AccountClients via ForAccount is lightweight.
type AccountClient struct {
	parent    *Client
	accountID string
	mu        sync.Mutex // protects lazy service initialization

	// Services (lazy-initialized, protected by mu)
	account       *AccountService
	boards        *BoardsService
	columns       *ColumnsService
	cards         *CardsService
	comments      *CommentsService
	steps         *StepsService
	reactions     *ReactionsService
	notifications *NotificationsService
	search        *SearchService
	tags          *TagsService
	users         *UsersService
	pins          *PinsService
	uploads       *UploadsService
	webhooks      *WebhooksService
}

// Response wraps an API response.
type Response struct {
	Data       json.RawMessage
	StatusCode int
	Headers    http.Header
	FromCache  bool

	// requestURL is the URL the request was sent to; answeredURL is the URL
	// that answered it, after any redirect. A next link resolves against the
	// second and must stay on the first's origin (nextPageURL).
	requestURL  string
	answeredURL string
}

// UnmarshalData unmarshals the response data into the given value.
func (r *Response) UnmarshalData(v any) error {
	return json.Unmarshal(r.Data, v)
}

// ClientOption configures a Client.
type ClientOption func(*Client)

// WithHTTPClient sets a custom HTTP client.
func WithHTTPClient(c *http.Client) ClientOption {
	return func(client *Client) {
		client.httpClient = c
		client.httpClientSet = true
	}
}

// WithUserAgent sets the User-Agent header.
func WithUserAgent(ua string) ClientOption {
	return func(client *Client) {
		client.userAgent = ua
	}
}

// WithLogger sets a custom slog logger for debug output.
func WithLogger(l *slog.Logger) ClientOption {
	return func(client *Client) {
		if l != nil {
			client.logger = l
		}
	}
}

// WithCache sets a custom cache.
func WithCache(cache *Cache) ClientOption {
	return func(client *Client) {
		client.cache = cache
	}
}

// WithAuthStrategy sets a custom authentication strategy.
// The default strategy is BearerAuth. Use CookieAuth for session-based auth.
func WithAuthStrategy(strategy AuthStrategy) ClientOption {
	return func(client *Client) {
		client.authStrategy = strategy
	}
}

// NewClient creates a new API client with spec-driven defaults.
//
// The client automatically:
//   - Retries idempotent requests (GET/PUT/PATCH/DELETE) with exponential backoff
//   - Does NOT retry POST on 429/5xx (to avoid duplicating data)
//   - Respects Retry-After headers on 429 responses
//   - Follows pagination via Link headers
func NewClient(cfg *Config, tokenProvider TokenProvider, opts ...ClientOption) *Client {
	cfgCopy := *cfg
	c := &Client{
		tokenProvider: tokenProvider,
		cfg:           &cfgCopy,
		userAgent:     DefaultUserAgent,
		logger:        slog.New(discardHandler{}),
		hooks:         NoopHooks{},
		httpOpts:      DefaultHTTPOptions(),
		credentials:   &credentialNames{},
		jar:           newFreshAfterJar(),
		idempotency:   &idempotencySupport{},
	}

	for _, opt := range opts {
		opt(c)
	}

	// An executor replaces the transport and cache options; refuse them
	// rather than ignore them.
	c.validateExecutorOptions()

	// Default to BearerAuth if no custom auth strategy was provided
	if c.authStrategy == nil {
		c.authStrategy = &BearerAuth{TokenProvider: c.tokenProvider}
	}

	transport := c.httpOpts.Transport
	if transport == nil {
		transport = newDefaultTransport()
	}

	transport = &loggingTransport{inner: transport, client: c}

	c.httpClient = &http.Client{
		Timeout:   c.httpOpts.Timeout,
		Transport: transport,
		CheckRedirect: func(req *http.Request, via []*http.Request) error {
			err := c.checkRedirect(req, via)
			if err == http.ErrUseLastResponse && req.Body != nil && req.Body != http.NoBody {
				// On a write's 307 or 308 net/http has already called GetBody
				// for the hop, and on ErrUseLastResponse it returns without
				// closing what it got. The default executor's GetBody opens
				// nothing until read, but a GetBody of another kind (a body
				// net/http built itself) may have: close it. On any other
				// refusal net/http closes it itself.
				_ = req.Body.Close()
			}
			return err
		},
	}

	// Validate configuration. Localhost and the listed development hosts may
	// use plain http.
	if c.cfg.BaseURL != "" && !permitsCleartext(c.cfg.BaseURL, c.devHosts) {
		if err := requireHTTPS(c.cfg.BaseURL); err != nil {
			panic("fizzy: base URL must use HTTPS: " + c.cfg.BaseURL)
		}
	}
	if c.httpOpts.Timeout <= 0 {
		panic("fizzy: timeout must be positive")
	}
	if c.httpOpts.MaxRetries < 0 {
		panic("fizzy: max retries must be non-negative")
	}
	if c.httpOpts.MaxPages <= 0 {
		panic("fizzy: max pages must be positive")
	}

	// Initialize cache if enabled and not overridden
	if c.cache == nil && cfg.CacheEnabled {
		c.cache = NewCache(cfg.CacheDir)
	}

	return c
}

// checkRedirect is the redirect policy of every request the client sends, on
// the default stack and under the default executor (README "Redirect Origin
// Enforcement"; basecamp-sdk SPEC §13 "Redirect Handling"). In order:
//
//   - A hop off the API origin is refused, not followed with some headers
//     stripped: net/http copies every header of the first request onto the
//     hop, so whatever the AuthStrategy set — a header no deny-list names
//     included — would go with it. Fizzy's API never redirects off its origin.
//     A request that started on a loopback URL (the default executor's
//     local-development exemption) is held to that loopback origin instead:
//     each hop must stay on it, so a loopback chain can never hop onward to
//     the API origin or anywhere else.
//   - A hop to a URL carrying userinfo is refused: net/http would turn it into
//     a Basic Authorization header.
//   - A write is never followed, on any origin: its 3xx is its answer, mapped
//     to an api_error carrying the status and request id, never retried.
//     net/http would resend a 307 or 308 to the Location, a different write,
//     or turn a 301, 302 or 303 into a bodiless GET whose 200 reads as the
//     write's answer though nothing was written. via[0] is the request as
//     sent: req's method is already the rewritten one.
//   - Past 10 hops, the chain stops.
//
// The two refusals come before the write rule, so a write redirected off the
// origin is the usage refusal it is for every method, and before the hop
// limit, so a foreign hop is never the retryable limit error.
func (c *Client) checkRedirect(req *http.Request, via []*http.Request) error {
	target, first := req.URL.String(), via[0].URL.String()
	origin := c.cfg.BaseURL
	if isLocalhost(first) {
		origin = first
	}
	if !isSameOrigin(target, origin) {
		return &crossOriginRedirectError{origin: describeOrigin(target)}
	}
	if req.URL.User != nil {
		return &crossOriginRedirectError{userinfo: true}
	}
	if m := via[0].Method; m != http.MethodGet && m != http.MethodHead {
		return http.ErrUseLastResponse
	}
	if len(via) >= 10 {
		return fmt.Errorf("stopped after 10 redirects")
	}
	noteRedirect(req)
	dropStoreValidator(req, via)
	return nil
}

// ForAccount returns an AccountClient bound to the specified Fizzy account.
// The accountID can be a numeric ID or an account slug, and is escaped as one
// path segment in every request path. ForAccount panics if the accountID is
// empty, ".", or "..", none of which can be one segment.
func (c *Client) ForAccount(accountID string) *AccountClient {
	if accountID == "" {
		panic("fizzy: ForAccount requires non-empty account ID")
	}
	if accountID == "." || accountID == ".." {
		panic("fizzy: ForAccount account ID cannot be a dot segment")
	}

	return &AccountClient{
		parent:    c,
		accountID: accountID,
	}
}

// AccountID returns the account ID this client is bound to.
func (ac *AccountClient) AccountID() string {
	return ac.accountID
}

// Get performs an account-scoped GET request.
func (ac *AccountClient) Get(ctx context.Context, path string) (*Response, error) {
	return ac.parent.doRequest(ctx, "GET", ac.accountPath(path), nil)
}

// Post performs an account-scoped POST request with a JSON body.
func (ac *AccountClient) Post(ctx context.Context, path string, body any) (*Response, error) {
	return ac.parent.doRequest(ctx, "POST", ac.accountPath(path), body)
}

// Put performs an account-scoped PUT request with a JSON body.
func (ac *AccountClient) Put(ctx context.Context, path string, body any) (*Response, error) {
	return ac.parent.doRequest(ctx, "PUT", ac.accountPath(path), body)
}

// Patch performs an account-scoped PATCH request with a JSON body.
func (ac *AccountClient) Patch(ctx context.Context, path string, body any) (*Response, error) {
	return ac.parent.doRequest(ctx, "PATCH", ac.accountPath(path), body)
}

// Delete performs an account-scoped DELETE request.
func (ac *AccountClient) Delete(ctx context.Context, path string) (*Response, error) {
	return ac.parent.doRequest(ctx, "DELETE", ac.accountPath(path), nil)
}

// GetAll fetches all pages for an account-scoped paginated resource.
func (ac *AccountClient) GetAll(ctx context.Context, path string) ([]json.RawMessage, error) {
	return ac.parent.GetAllWithLimit(ctx, ac.accountPath(path), 0)
}

// GetAllWithLimit fetches pages for an account-scoped paginated resource up to a limit.
func (ac *AccountClient) GetAllWithLimit(ctx context.Context, path string, limit int) ([]json.RawMessage, error) {
	return ac.parent.GetAllWithLimit(ctx, ac.accountPath(path), limit)
}

// accountPath prepends the account ID, escaped as one path segment, to the path.
// Absolute URLs are returned unchanged (e.g., pagination Link headers); buildURL
// holds them to the API origin.
func (ac *AccountClient) accountPath(path string) string {
	if strings.HasPrefix(path, "http://") || strings.HasPrefix(path, "https://") {
		return path
	}
	if !strings.HasPrefix(path, "/") {
		path = "/" + path
	}
	prefix := "/" + url.PathEscape(ac.accountID)
	if strings.HasPrefix(path, prefix) {
		rest := path[len(prefix):]
		if rest == "" || rest[0] == '/' || rest[0] == '?' {
			return path
		}
	}
	return prefix + path
}

// discardHandler is a slog.Handler that discards all log records.
type discardHandler struct{}

func (discardHandler) Enabled(context.Context, slog.Level) bool  { return false }
func (discardHandler) Handle(context.Context, slog.Record) error { return nil }
func (h discardHandler) WithAttrs([]slog.Attr) slog.Handler      { return h }
func (h discardHandler) WithGroup(string) slog.Handler           { return h }

// Get performs a GET request.
func (c *Client) Get(ctx context.Context, path string) (*Response, error) {
	return c.doRequest(ctx, "GET", path, nil)
}

// Post performs a POST request with a JSON body.
func (c *Client) Post(ctx context.Context, path string, body any) (*Response, error) {
	return c.doRequest(ctx, "POST", path, body)
}

// Put performs a PUT request with a JSON body.
func (c *Client) Put(ctx context.Context, path string, body any) (*Response, error) {
	return c.doRequest(ctx, "PUT", path, body)
}

// Patch performs a PATCH request with a JSON body.
func (c *Client) Patch(ctx context.Context, path string, body any) (*Response, error) {
	return c.doRequest(ctx, "PATCH", path, body)
}

// Delete performs a DELETE request.
func (c *Client) Delete(ctx context.Context, path string) (*Response, error) {
	return c.doRequest(ctx, "DELETE", path, nil)
}

// GetAll fetches all pages for a paginated resource.
func (c *Client) GetAll(ctx context.Context, path string) ([]json.RawMessage, error) {
	return c.GetAllWithLimit(ctx, path, 0)
}

// GetAllWithLimit fetches pages for a paginated resource up to a limit.
func (c *Client) GetAllWithLimit(ctx context.Context, path string, limit int) ([]json.RawMessage, error) {
	// Non-nil from the start, so a list the server sends as [] comes back as an
	// empty slice (and re-marshals as []) rather than nil.
	allResults := []json.RawMessage{}
	baseURL, err := c.buildURL(path)
	if err != nil {
		return nil, err
	}
	ctx = markCallerURL(ctx, path)
	url := baseURL
	var page int

	for page = 1; page <= c.httpOpts.MaxPages; page++ {
		resp, err := c.doRequestURL(ctx, "GET", url, nil)
		if err != nil {
			return nil, err
		}

		var items []json.RawMessage
		if err := json.Unmarshal(resp.Data, &items); err != nil {
			return nil, fmt.Errorf("failed to parse response: %w", err)
		}
		allResults = append(allResults, items...)

		if limit > 0 && len(allResults) >= limit {
			allResults = allResults[:limit]
			break
		}

		// Resolved against the URL that answered and held to the first
		// request's origin (nextPageURL, shared with the page siblings).
		nextURL, err := nextPageURL(resp.answeredURL, baseURL, linkHeader(resp.Headers))
		if err != nil {
			return nil, err
		}
		if nextURL == "" {
			break
		}
		url = nextURL
	}

	if page > c.httpOpts.MaxPages {
		c.logger.Warn("pagination capped", "maxPages", c.httpOpts.MaxPages)
	}

	return allResults, nil
}

func (c *Client) doRequest(ctx context.Context, method, path string, body any) (*Response, error) {
	url, err := c.buildURL(path)
	if err != nil {
		return nil, err
	}
	// A page sibling's path probe (checkContinuationPath): the URL is what
	// this request would be sent to, and nothing is sent.
	if probe, ok := probedURL(ctx); ok {
		*probe = url
		return nil, errPathProbed
	}
	return c.doRequestURL(markCallerURL(ctx, path), method, url, body)
}

// markCallerURL marks ctx when path is a caller's absolute URL rather than an API
// path: it can be a signed one (buildURL holds it to the API origin), and the hooks
// and the network error see it projected.
func markCallerURL(ctx context.Context, path string) context.Context {
	if strings.HasPrefix(path, "https://") || strings.HasPrefix(path, "http://") {
		return markProjectedRequest(ctx)
	}
	return ctx
}

// trustedOrigin is the API origin a network error on this request may keep its cause
// beneath, or none for a request the hooks see projected.
func (c *Client) trustedOrigin(ctx context.Context) string {
	if isProjectedRequest(ctx) {
		return ""
	}
	return c.cfg.BaseURL
}

func (c *Client) doRequestURL(ctx context.Context, method, url string, body any) (*Response, error) {
	// The retry hook sees the URL as the request hooks do: projected on a request the
	// transport projects.
	displayURL := url
	if isProjectedRequest(ctx) {
		displayURL = projectURL(url, false)
	}
	// A generated POST operation the spec does not mark idempotent carries an
	// Idempotency-Key, and retries only while the origin honours it.
	if block, keyed := keyedOperationOf(ctx, method); keyed {
		return c.doKeyedPost(ctx, url, body, block, displayURL)
	}

	// POST and operations that opt out via WithNoRetry: single attempt only.
	// Exception: POST requests marked as idempotent via WithIdempotent get full retry.
	if (method == "POST" && !isIdempotent(ctx)) || isNoRetry(ctx) {
		resp, err := c.singleRequest(ctx, method, url, body, 1)
		if err == nil {
			return resp, nil
		}
		// Only retry if this was a 401 that triggered successful token refresh.
		// Never under an app executor: one execute per call, whatever it
		// returned.
		if apiErr, ok := err.(*Error); ok && c.executor == nil && apiErr.Retryable && apiErr.Code == CodeAuth {
			c.logger.Debug("token refreshed, retrying mutation", "method", method)
			info := RequestInfo{Method: method, URL: displayURL, Attempt: 1}
			c.hooks.OnRetry(ctx, info, 2, err)
			return c.singleRequest(ctx, method, url, body, 2)
		}
		return nil, err
	}

	// Idempotent requests (GET, PUT, PATCH, DELETE): retry with exponential backoff
	var attempt int
	var lastErr error

	// MaxRetries is the total attempt count, floored at one: a cap of 0 means "no
	// retries", not "no request". The floor lives here because this loop is pre-check
	// and a directly-struct-built Client never passes through NewClient's validation.
	maxAttempts := max(c.httpOpts.MaxRetries, 1)
	if c.executor != nil {
		// Under an app executor each call is one execute.
		maxAttempts = 1
	}

	for attempt = 1; attempt <= maxAttempts; attempt++ {
		resp, err := c.singleRequest(ctx, method, url, body, attempt)
		if err == nil {
			return resp, nil
		}

		var retryAfter time.Duration
		switch e := err.(type) {
		case *retryableError:
			lastErr = e.err
			retryAfter = e.retryAfter
		case *Error:
			// Under an app executor a bare *Error is the executor's own (a
			// wrapped default executor's verdict): it reaches the caller as
			// the executor returned it, the same instance. A status the SDK
			// mapped arrives as a *retryableError instead.
			if !e.Retryable || c.executor != nil {
				return nil, err
			}
			lastErr = err
		default:
			return nil, err
		}

		// After the final attempt there is no retry: don't compute or sleep a
		// backoff, or announce an attempt that will never be made.
		if attempt >= maxAttempts {
			break
		}

		delay := retryAfter
		if delay <= 0 {
			delay = c.backoffDelay(attempt)
		}

		c.logger.Debug("retrying request", "attempt", attempt, "maxAttempts", maxAttempts, "delay", delay, "error", lastErr)

		info := RequestInfo{Method: method, URL: displayURL, Attempt: attempt}
		c.hooks.OnRetry(ctx, info, attempt+1, lastErr)

		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-time.After(delay):
			continue
		}
	}

	noun := "attempts"
	if maxAttempts == 1 {
		noun = "attempt"
	}
	return nil, fmt.Errorf("request failed after %d %s: %w", maxAttempts, noun, lastErr)
}

func (c *Client) singleRequest(ctx context.Context, method, url string, body any, attempt int) (*Response, error) {
	ctx = contextWithAttempt(ctx, attempt)

	// Per-call request options (README, "Request options") are refused before
	// anything else, Authenticate included, which may fetch a token over the
	// wire.
	callerHdr, err := callerHeaders(ctx)
	if err != nil {
		return nil, err
	}

	var bodyBytes []byte
	var bodyReader io.Reader
	if body != nil {
		b, err := json.Marshal(body)
		if err != nil {
			return nil, fmt.Errorf("failed to marshal body: %w", err)
		}
		bodyBytes = b
		bodyReader = bytes.NewReader(b)
	}

	req, err := http.NewRequestWithContext(ctx, method, url, bodyReader)
	if err != nil {
		return nil, err
	}

	// Backstop for buildURL's refusal: credentials go to the API origin only,
	// whatever path reached here, and an app's executor gets no request off it.
	if err := c.requireAPIOrigin(url); err != nil {
		return nil, err
	}

	if c.executor != nil {
		resp, err := c.executeRequest(ctx, req, bodyBytes, callerHdr)
		if err != nil {
			return nil, err
		}
		defer func() { _ = resp.Body.Close() }()
		out, err := c.mapResponse(method, url, req, resp, "", nil)
		return out, withIdempotencyKey(err, sentIdempotencyKey(req))
	}

	if err := c.authenticate(ctx, req); err != nil {
		return nil, err
	}
	c.setDescriptiveHeaders(req)

	// The cache policy's directive (basecamp-sdk SPEC §13 "Cache Policy and
	// Reactive Reads"), then the caller's headers after the SDK's own (the
	// request is on the API origin: requireAPIOrigin above), so a caller's
	// Cache-Control replaces the directive.
	setCachePolicyHeader(req)
	// Read-your-writes tokens on a read, and a keyed call's minted key, go
	// on after the SDK's headers and before the caller's, so a caller's
	// Fresh-After, Cache-Control or Idempotency-Key replaces them. Neither is
	// a caller header: the ETag cache still applies.
	c.attachFreshAfter(req)
	setIdempotencyKey(req)
	if callerHdr != nil {
		setCallerHeaders(req, callerHdr)
	}

	// Make a cached GET conditional (conditionalGET). A cache-only read is
	// answered from the store, or is a miss, without sending anything.
	cacheKey, cached := c.conditionalGET(req, callerHdr != nil, nil)
	if cacheKey != "" && cached != nil && cachePolicyOf(req) != CachePolicyCacheOnly {
		req = withStoreValidator(req, cached.ETag)
		c.logger.Debug("cache conditional request", "etag", cached.ETag)
	}
	if c.cache != nil && cachePolicyOf(req) == CachePolicyCacheOnly {
		// A call already cancelled is answered with that, not the store's
		// entry or its miss.
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		if !cached.answerable() {
			return nil, errCacheMiss()
		}
		c.logger.Debug("cache-only hit")
		// A store cannot confirm a read fresh.
		if err := requireFresh(req, http.StatusOK, cached.header()); err != nil {
			return nil, err
		}
		return &Response{
			Data:        cached.Body,
			StatusCode:  http.StatusOK,
			Headers:     cached.header(),
			FromCache:   true,
			requestURL:  url,
			answeredURL: cached.URL,
		}, nil
	}

	// The log line never carries the query: a continuation's can hold a token.
	logURL := projectURL(url, !isProjectedRequest(ctx))
	c.logger.Debug("http request", "method", method, "url", logURL, "attempt", attempt)

	req = watchRedirects(req)
	key := sentIdempotencyKey(req)
	call := keyedCallOf(ctx)
	// A keyed attempt sent while its origin honours keys, and a request the
	// operation marks safe to resend (WithIdempotent, any method but POST),
	// keep net/http's own replay whatever key a caller gave it.
	guardTransportReplay(req, (call != nil && call.eligible) || requestIdempotent(ctx, method))
	resp, err := c.httpClient.Do(req)
	if err != nil {
		var refused *crossOriginRedirectError
		if errors.As(err, &refused) {
			return nil, ErrUsage(refused.Error())
		}
		if call != nil && key != "" {
			call.lost = ambiguousFailure(err)
		}
		return nil, keyedNetworkError(ctx, networkError(err, c.trustedOrigin(ctx)), key)
	}
	defer func() { _ = resp.Body.Close() }()
	// What the response tells the client is read before anything maps it,
	// whatever its status.
	c.observeResponse(req, resp)
	out, err := c.mapResponse(method, url, req, resp, cacheKey, cached)
	return out, withIdempotencyKey(err, key)
}

// setDescriptiveHeaders sets the three SDK headers that describe a request.
// Content-Type is set on every request, body or not, as the SDK always has.
func (c *Client) setDescriptiveHeaders(req *http.Request) {
	req.Header.Set("User-Agent", c.userAgent)
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Accept", "application/json")
}

// mapResponse maps the final response to a request (SPEC §6), under the
// default stack or an executor: req is the request the SDK built, whose
// headers decide a cache-miss 504. cacheKey and cached are the ETag store's
// part in the exchange, empty under an executor.
func (c *Client) mapResponse(method, url string, req *http.Request, resp *http.Response, cacheKey string, cached *CacheEntry) (*Response, error) {
	answeredURL := url
	if resp.Request != nil && resp.Request.URL != nil {
		answeredURL = resp.Request.URL.String()
	}

	c.logger.Debug("http response", "status", resp.StatusCode)

	requestID := resp.Header.Get("X-Request-Id")

	// The credential no longer reads the entry, or the resource is gone
	// (basecamp-sdk SPEC §17).
	if cacheKey != "" && evictingStatus(resp.StatusCode) {
		_ = c.cache.remove(cacheKey)
	}

	switch resp.StatusCode {
	case http.StatusNotModified: // 304
		// Only a 304 for the URL the entry was stored under answers from it:
		// after a redirect it is another resource's, whatever its ETag.
		if cached != nil && answeredAtRequestURL(req, resp) {
			c.logger.Debug("cache hit", "status", 304)
			// A 304 need not repeat Link or X-Total-Count; restore them from the
			// entry the request revalidated (the 304's own win), and store the
			// merge back over that entry only, so a later 304 restores the latest
			// continuation without rolling back a newer response stored meanwhile.
			headers, entry := revalidated(cached, resp.Header, url)
			if freshnessOf(resp.Header) != "stale" {
				// A 304 carrying Freshness: stale answers from the entry it
				// validated and stores nothing back: the copy confirmed is
				// not fresh.
				_ = c.cache.revalidate(cacheKey, cached, entry)
			}
			if err := requireFresh(answeringRequest(req, resp), http.StatusOK, headers); err != nil {
				return nil, err
			}
			return &Response{
				Data:        cached.Body,
				StatusCode:  http.StatusOK,
				Headers:     headers,
				FromCache:   true,
				requestURL:  url,
				answeredURL: answeredURL,
			}, nil
		}
		return nil, ErrAPI(304, "304 received but no cached response available")

	case http.StatusOK, http.StatusCreated, http.StatusNoContent:
		respBody, err := limitedReadAll(resp.Body, MaxResponseBodyBytes)
		if err != nil {
			return nil, fmt.Errorf("failed to read response: %w", err)
		}

		if resp.StatusCode == http.StatusNoContent {
			respBody = json.RawMessage("null")
		}

		// A FreshnessRequire read the server did not confirm fresh fails here,
		// after its response was captured and before anything decodes it.
		if err := requireFresh(answeringRequest(req, resp), resp.StatusCode, resp.Header); err != nil {
			return nil, err
		}

		// Cache GET responses with ETag. A response carrying Freshness: stale
		// is returned and never stored; the entry held stays.
		if method == "GET" && cacheKey != "" && answeredAtRequestURL(req, resp) && freshnessOf(resp.Header) != "stale" {
			if etag := resp.Header.Get("ETag"); etag != "" {
				_ = c.cache.Put(cacheKey, newCacheEntry(etag, respBody, resp.Header, url))
				c.logger.Debug("cache stored", "etag", etag)
			}
		}

		return &Response{
			Data:        respBody,
			StatusCode:  resp.StatusCode,
			Headers:     resp.Header,
			requestURL:  url,
			answeredURL: answeredURL,
		}, nil

	case http.StatusTooManyRequests: // 429
		retryAfter := parseRetryAfter(resp.Header.Get("Retry-After"))
		return nil, &retryableError{
			err: &Error{
				Code:       CodeRateLimit,
				Message:    "Rate limited",
				HTTPStatus: 429,
				Retryable:  true,
				RequestID:  requestID,
			},
			retryAfter: time.Duration(retryAfter) * time.Second,
		}

	case http.StatusUnauthorized: // 401
		return nil, &Error{Code: CodeAuth, Message: "Authentication failed", HTTPStatus: 401, RequestID: requestID}

	case http.StatusForbidden: // 403
		if method != "GET" {
			return nil, &Error{Code: CodeForbidden, Message: "Access denied: insufficient scope", Hint: "Re-authenticate with full scope", HTTPStatus: 403, RequestID: requestID}
		}
		return nil, &Error{Code: CodeForbidden, Message: "Access denied", HTTPStatus: 403, RequestID: requestID}

	case http.StatusNotFound: // 404
		return nil, &Error{Code: CodeNotFound, Message: fmt.Sprintf("Resource not found: %s", url), HTTPStatus: 404, RequestID: requestID}

	case http.StatusUnprocessableEntity: // 422
		respBody, _ := limitedReadAll(resp.Body, MaxErrorBodyBytes)
		return nil, validationError(respBody, requestID)

	case http.StatusInternalServerError: // 500
		return nil, &Error{Code: CodeAPI, Message: "Server error (500)", HTTPStatus: 500, Retryable: true, RequestID: requestID}

	case http.StatusBadGateway, http.StatusServiceUnavailable, http.StatusGatewayTimeout: // 502, 503, 504
		// A 504 answering only-if-cached is RFC 9111 §5.2.1.7's "nothing
		// stored": the request asked not to reach the origin, so a resend
		// cannot change the answer.
		if isCacheMissResponse(req, resp) {
			return nil, errCacheMissStatus(requestID)
		}
		mapped := &Error{
			Code:       CodeAPI,
			Message:    fmt.Sprintf("Gateway error (%d)", resp.StatusCode),
			HTTPStatus: resp.StatusCode,
			Retryable:  true,
			RequestID:  requestID,
		}
		// A keyed create's 503 (idempotency_unavailable among them) is
		// retried after its Retry-After once the origin honours keys.
		if resp.StatusCode == http.StatusServiceUnavailable && sentIdempotencyKey(req) != "" {
			if after := parseRetryAfter(resp.Header.Get("Retry-After")); after > 0 {
				return nil, &retryableError{err: mapped, retryAfter: time.Duration(after) * time.Second}
			}
		}
		return nil, mapped

	default:
		respBody, _ := limitedReadAll(resp.Body, MaxErrorBodyBytes)
		var apiErr struct {
			Error   string `json:"error"`
			Message string `json:"message"`
		}
		msg := ""
		if json.Unmarshal(respBody, &apiErr) == nil {
			msg = apiErr.Error
			if msg == "" {
				msg = apiErr.Message
			}
		}
		// A keyed POST's refusals of its key map by the body's code (README,
		// "Idempotency keys"): {"error": "...", "code": "idempotency_..."}.
		var code string
		if key := sentIdempotencyKey(req); key != "" {
			code = errorBodyCode(respBody)
			if err := outcomeUnknownError(resp.StatusCode, code, msg, key, requestID); err != nil {
				return nil, err
			}
		}
		mapped := &Error{Code: CodeAPI, Message: fmt.Sprintf("Request failed (HTTP %d)", resp.StatusCode), HTTPStatus: resp.StatusCode, RequestID: requestID, serverCode: code}
		if msg != "" {
			mapped.Message = truncateString(msg, MaxErrorMessageBytes)
		}
		// The first attempt still running is retried like a 503, after its
		// Retry-After, once the origin honours keys.
		if resp.StatusCode == http.StatusConflict && code == refusalInProgress {
			if after := parseRetryAfter(resp.Header.Get("Retry-After")); after > 0 {
				return nil, &retryableError{err: mapped, retryAfter: time.Duration(after) * time.Second}
			}
		}
		return nil, mapped
	}
}

// authenticate runs the client's AuthStrategy on req and records the headers
// it set, so the ETag cache keys on them beside Authorization and Cookie.
func (c *Client) authenticate(ctx context.Context, req *http.Request) error {
	before := req.Header.Clone()
	if err := c.authStrategy.Authenticate(ctx, req); err != nil {
		return err
	}
	c.credentials.record(before, req.Header)
	return nil
}

// conditionalGET is the ETag cache's part in a request (basecamp-sdk SPEC §13
// "Cache Policy and Reactive Reads", §17 "Cache Algorithm"). It returns the
// cache key, empty when the cache steps aside, and the stored entry, read once
// as one snapshot (nil when there is none), so the validator sent and the
// body and page headers a 304 restores come from the same response. The
// caller sends the entry's validator, unless the policy is cache-only.
//
//   - Only GETs, and only with a cache configured.
//   - Not a call carrying any caller header (callerSet), conditional headers
//     included: a caller If-None-Match and its 304 are the caller's. The
//     cache policy's directive is the SDK's, not the caller's.
//   - The key is the URL and the credentials the SDK sees on the request
//     when it builds it: Authorization, Cookie, and any other header the
//     auth strategy has set, each by name and value (basecamp-sdk SPEC §17;
//     a header added below the SDK, by a RoundTripper, is not among them).
//     Under the default executor, handed is the header set it was handed,
//     and every name in it is keyed too (credentialNames.identity); nil on
//     the default stack. A request carrying no credential gives the cache
//     nothing to tell callers apart by, and is not stored.
func (c *Client) conditionalGET(req *http.Request, callerSet bool, handed http.Header) (string, *CacheEntry) {
	if c.cache == nil || req.Method != http.MethodGet || callerSet ||
		req.Header.Get("If-None-Match") != "" || req.Header.Get("If-Modified-Since") != "" {
		return "", nil
	}
	if c.credentials.identity(req.Header, nil) == "" {
		return "", nil
	}
	identity := c.credentials.identity(req.Header, handed)
	key := c.cache.Key(req.URL.String(), "", identity) // the URL already includes the account
	cached := c.cache.Get(key)
	if cached != nil && cached.ETag == "" {
		cached = nil
	}
	return key, cached
}

func (c *Client) buildURL(path string) (string, error) {
	if strings.HasPrefix(path, "https://") {
		// Every request carries the client's credentials (Authorization, or
		// Cookie under CookieAuth), so an absolute URL is accepted only on the
		// API origin, as a redirect hop is (fizzy #266). Refused before anything
		// is sent; the error names origins only, since the URL can be signed.
		if err := c.requireAPIOrigin(path); err != nil {
			return "", err
		}
		return path, nil
	}
	if strings.HasPrefix(path, "http://") {
		// Localhost and a listed development host are exempt from HTTPS here
		// as they are for the base URL, and from nothing else: the URL must
		// still be on the API origin (requireAPIOrigin), so a different listed
		// host, or a localhost URL off the base origin, is refused.
		if !permitsCleartext(path, c.devHosts) {
			return "", fmt.Errorf("URL must use HTTPS, got: %s", describeOrigin(path))
		}
		if err := c.requireAPIOrigin(path); err != nil {
			return "", err
		}
		return path, nil
	}
	if !strings.HasPrefix(path, "/") {
		path = "/" + path
	}
	base := strings.TrimSuffix(c.cfg.BaseURL, "/")
	return base + path, nil
}

// requireAPIOrigin refuses, as a usage error, a request URL off the configured
// base URL's origin: the SDK attaches credentials to every request, and they go
// to the API origin only. Unlike basecamp-sdk's assertCredentialOrigin there is
// no localhost carve-out here; the default executor's loopback latitude, which
// the redirect check follows (checkRedirect), is its own. The message names
// origins only: the URL can be a signed one.
func (c *Client) requireAPIOrigin(rawURL string) error {
	// A URL carrying a username or password is refused on any origin: net/http
	// turns it into a Basic Authorization header the SDK never chose to send.
	if u, err := url.Parse(rawURL); err == nil && u.User != nil {
		return ErrUsage("URL must not carry a username or password; got one on " + describeOrigin(rawURL))
	}
	if isSameOrigin(rawURL, c.cfg.BaseURL) {
		return nil
	}
	return ErrUsage("URL must be on the Fizzy origin " + describeOrigin(c.cfg.BaseURL) +
		", got one on " + describeOrigin(rawURL) + "; credentials are sent to the API origin only")
}

func (c *Client) backoffDelay(attempt int) time.Duration {
	delay := c.httpOpts.BaseDelay * time.Duration(1<<(attempt-1))
	if c.httpOpts.MaxJitter <= 0 {
		return delay
	}
	jitter := time.Duration(rand.Int63n(int64(c.httpOpts.MaxJitter))) // #nosec G404 -- jitter doesn't need cryptographic randomness
	return delay + jitter
}

// parseRetryAfter parses the Retry-After header value.
func parseRetryAfter(header string) int {
	if header == "" {
		return 0
	}
	if seconds, err := strconv.Atoi(header); err == nil && seconds > 0 {
		return seconds
	}
	if t, err := http.ParseTime(header); err == nil {
		seconds := int(time.Until(t).Seconds())
		if seconds > 0 {
			return seconds
		}
	}
	return 0
}

// Config returns a copy of the client configuration.
func (c *Client) Config() Config {
	return *c.cfg
}

// --- Account-independent services (on Client) ---

// AccessTokens returns the AccessTokensService for access token operations.
func (c *Client) AccessTokens() *AccessTokensService {
	c.accessTokensMu.Lock()
	defer c.accessTokensMu.Unlock()
	if c.accessTokens == nil {
		c.accessTokens = NewAccessTokensService(c)
	}
	return c.accessTokens
}

// Sessions returns the SessionsService for session operations.
func (c *Client) Sessions() *SessionsService {
	c.sessionsMu.Lock()
	defer c.sessionsMu.Unlock()
	if c.sessions == nil {
		c.sessions = NewSessionsService(c)
	}
	return c.sessions
}

// Devices returns the DevicesService for device operations.
func (c *Client) Devices() *DevicesService {
	c.devicesMu.Lock()
	defer c.devicesMu.Unlock()
	if c.devices == nil {
		c.devices = NewDevicesService(c)
	}
	return c.devices
}

// Identity returns the IdentityService for identity operations.
func (c *Client) Identity() *IdentityService {
	c.identityMu.Lock()
	defer c.identityMu.Unlock()
	if c.identity == nil {
		c.identity = NewIdentityService(c)
	}
	return c.identity
}

// --- Account-scoped services (on AccountClient) ---

// Account returns the AccountService for account settings and management.
func (ac *AccountClient) Account() *AccountService {
	ac.mu.Lock()
	defer ac.mu.Unlock()
	if ac.account == nil {
		ac.account = NewAccountService(ac)
	}
	return ac.account
}

// Boards returns the BoardsService for board operations.
func (ac *AccountClient) Boards() *BoardsService {
	ac.mu.Lock()
	defer ac.mu.Unlock()
	if ac.boards == nil {
		ac.boards = NewBoardsService(ac)
	}
	return ac.boards
}

// Columns returns the ColumnsService for column operations.
func (ac *AccountClient) Columns() *ColumnsService {
	ac.mu.Lock()
	defer ac.mu.Unlock()
	if ac.columns == nil {
		ac.columns = NewColumnsService(ac)
	}
	return ac.columns
}

// Cards returns the CardsService for card operations.
func (ac *AccountClient) Cards() *CardsService {
	ac.mu.Lock()
	defer ac.mu.Unlock()
	if ac.cards == nil {
		ac.cards = NewCardsService(ac)
	}
	return ac.cards
}

// Comments returns the CommentsService for comment operations.
func (ac *AccountClient) Comments() *CommentsService {
	ac.mu.Lock()
	defer ac.mu.Unlock()
	if ac.comments == nil {
		ac.comments = NewCommentsService(ac)
	}
	return ac.comments
}

// Steps returns the StepsService for step operations.
func (ac *AccountClient) Steps() *StepsService {
	ac.mu.Lock()
	defer ac.mu.Unlock()
	if ac.steps == nil {
		ac.steps = NewStepsService(ac)
	}
	return ac.steps
}

// Reactions returns the ReactionsService for reaction operations.
func (ac *AccountClient) Reactions() *ReactionsService {
	ac.mu.Lock()
	defer ac.mu.Unlock()
	if ac.reactions == nil {
		ac.reactions = NewReactionsService(ac)
	}
	return ac.reactions
}

// Notifications returns the NotificationsService for notification operations.
func (ac *AccountClient) Notifications() *NotificationsService {
	ac.mu.Lock()
	defer ac.mu.Unlock()
	if ac.notifications == nil {
		ac.notifications = NewNotificationsService(ac)
	}
	return ac.notifications
}

// Search returns the SearchService for search operations.
func (ac *AccountClient) Search() *SearchService {
	ac.mu.Lock()
	defer ac.mu.Unlock()
	if ac.search == nil {
		ac.search = NewSearchService(ac)
	}
	return ac.search
}

// Tags returns the TagsService for tag operations.
func (ac *AccountClient) Tags() *TagsService {
	ac.mu.Lock()
	defer ac.mu.Unlock()
	if ac.tags == nil {
		ac.tags = NewTagsService(ac)
	}
	return ac.tags
}

// Users returns the UsersService for user operations.
func (ac *AccountClient) Users() *UsersService {
	ac.mu.Lock()
	defer ac.mu.Unlock()
	if ac.users == nil {
		ac.users = NewUsersService(ac)
	}
	return ac.users
}

// Pins returns the PinsService for pin operations.
func (ac *AccountClient) Pins() *PinsService {
	ac.mu.Lock()
	defer ac.mu.Unlock()
	if ac.pins == nil {
		ac.pins = NewPinsService(ac)
	}
	return ac.pins
}

// Uploads returns the UploadsService for upload operations.
func (ac *AccountClient) Uploads() *UploadsService {
	ac.mu.Lock()
	defer ac.mu.Unlock()
	if ac.uploads == nil {
		ac.uploads = NewUploadsService(ac)
	}
	return ac.uploads
}

// Webhooks returns the WebhooksService for webhook operations.
func (ac *AccountClient) Webhooks() *WebhooksService {
	ac.mu.Lock()
	defer ac.mu.Unlock()
	if ac.webhooks == nil {
		ac.webhooks = NewWebhooksService(ac)
	}
	return ac.webhooks
}

// --- Service type declarations ---
// These are placeholder types for the generated service layer.
// The actual methods are generated from the OpenAPI spec.

// AccessTokensService handles access token operations (account-independent).
type AccessTokensService struct{ client *Client }

// NewAccessTokensService creates a new AccessTokensService.
func NewAccessTokensService(client *Client) *AccessTokensService {
	return &AccessTokensService{client: client}
}

// SessionsService handles session operations (account-independent).
type SessionsService struct{ client *Client }

// NewSessionsService creates a new SessionsService.
func NewSessionsService(client *Client) *SessionsService {
	return &SessionsService{client: client}
}

// DevicesService handles device registration operations (account-independent).
type DevicesService struct{ client *Client }

// NewDevicesService creates a new DevicesService.
func NewDevicesService(client *Client) *DevicesService {
	return &DevicesService{client: client}
}

// IdentityService handles identity operations (account-independent).
type IdentityService struct{ client *Client }

// NewIdentityService creates a new IdentityService.
func NewIdentityService(client *Client) *IdentityService {
	return &IdentityService{client: client}
}

// AccountService handles account settings and management operations.
type AccountService struct{ client *AccountClient }

// NewAccountService creates a new AccountService.
func NewAccountService(client *AccountClient) *AccountService {
	return &AccountService{client: client}
}

// BoardsService handles board operations.
type BoardsService struct{ client *AccountClient }

// NewBoardsService creates a new BoardsService.
func NewBoardsService(client *AccountClient) *BoardsService {
	return &BoardsService{client: client}
}

// ColumnsService handles column operations.
type ColumnsService struct{ client *AccountClient }

// NewColumnsService creates a new ColumnsService.
func NewColumnsService(client *AccountClient) *ColumnsService {
	return &ColumnsService{client: client}
}

// CardsService handles card operations.
type CardsService struct{ client *AccountClient }

// NewCardsService creates a new CardsService.
func NewCardsService(client *AccountClient) *CardsService {
	return &CardsService{client: client}
}

// CommentsService handles comment operations.
type CommentsService struct{ client *AccountClient }

// NewCommentsService creates a new CommentsService.
func NewCommentsService(client *AccountClient) *CommentsService {
	return &CommentsService{client: client}
}

// StepsService handles step operations.
type StepsService struct{ client *AccountClient }

// NewStepsService creates a new StepsService.
func NewStepsService(client *AccountClient) *StepsService {
	return &StepsService{client: client}
}

// ReactionsService handles reaction operations.
type ReactionsService struct{ client *AccountClient }

// NewReactionsService creates a new ReactionsService.
func NewReactionsService(client *AccountClient) *ReactionsService {
	return &ReactionsService{client: client}
}

// NotificationsService handles notification operations.
type NotificationsService struct{ client *AccountClient }

// NewNotificationsService creates a new NotificationsService.
func NewNotificationsService(client *AccountClient) *NotificationsService {
	return &NotificationsService{client: client}
}

// SearchService handles search operations.
type SearchService struct{ client *AccountClient }

// NewSearchService creates a new SearchService.
func NewSearchService(client *AccountClient) *SearchService {
	return &SearchService{client: client}
}

// TagsService handles tag operations.
type TagsService struct{ client *AccountClient }

// NewTagsService creates a new TagsService.
func NewTagsService(client *AccountClient) *TagsService {
	return &TagsService{client: client}
}

// UsersService handles user operations.
type UsersService struct{ client *AccountClient }

// NewUsersService creates a new UsersService.
func NewUsersService(client *AccountClient) *UsersService {
	return &UsersService{client: client}
}

// PinsService handles pin operations.
type PinsService struct{ client *AccountClient }

// NewPinsService creates a new PinsService.
func NewPinsService(client *AccountClient) *PinsService {
	return &PinsService{client: client}
}

// UploadsService handles upload operations.
type UploadsService struct{ client *AccountClient }

// NewUploadsService creates a new UploadsService.
func NewUploadsService(client *AccountClient) *UploadsService {
	return &UploadsService{client: client}
}

// WebhooksService handles webhook operations.
type WebhooksService struct{ client *AccountClient }

// NewWebhooksService creates a new WebhooksService.
func NewWebhooksService(client *AccountClient) *WebhooksService {
	return &WebhooksService{client: client}
}

// validationError maps a 422. Fizzy answers one with {"error": "..."}, or with
// Rails' per-field errors, {"avatar": ["must be a JPEG, PNG, GIF, or WebP
// image"]} (Fizzy's docs/api/README.md, "Error Responses"). The message is the
// server's own "error" or "message" string; failing that, the field errors,
// each "field: message, message", joined with "; " in sorted key order (byte
// order, as every SDK sorts, so the message does not depend on the order a
// body lists its fields in); failing that, "Validation failed". Body keeps the answer for a caller that wants the
// fields themselves, as the Rust SDK's Error::body does.
func validationError(body []byte, requestID string) *Error {
	msg := "Validation failed"
	var parsed map[string]json.RawMessage
	if json.Unmarshal(body, &parsed) == nil {
		if s := jsonString(parsed["error"]); s != "" {
			msg = s
		} else if s := jsonString(parsed["message"]); s != "" {
			msg = s
		} else if fields := fieldErrors(parsed); fields != "" {
			msg = fields
		}
	}
	err := &Error{Code: CodeValidation, Message: truncateString(msg, MaxErrorMessageBytes), HTTPStatus: 422, RequestID: requestID}
	if len(body) > 0 {
		err.Body = string(body)
	}
	return err
}

// jsonString reads raw as a JSON string, or "" when it is not one.
func jsonString(raw json.RawMessage) string {
	var s string
	if raw == nil || json.Unmarshal(raw, &s) != nil {
		return ""
	}
	return s
}

// fieldErrors renders Rails' {"field": ["message", ...]} errors, a field whose
// value is one string included, in sorted key order. Empty strings and nulls in
// a list are dropped; values of any other shape are left to Body.
func fieldErrors(parsed map[string]json.RawMessage) string {
	fields := make([]string, 0, len(parsed))
	for field := range parsed {
		fields = append(fields, field)
	}
	sort.Strings(fields)
	parts := make([]string, 0, len(fields))
	for _, field := range fields {
		var messages []string
		if s := jsonString(parsed[field]); s != "" {
			messages = []string{s}
		} else if json.Unmarshal(parsed[field], &messages) != nil {
			continue
		}
		kept := messages[:0]
		for _, m := range messages {
			if m != "" {
				kept = append(kept, m)
			}
		}
		if len(kept) > 0 {
			parts = append(parts, field+": "+strings.Join(kept, ", "))
		}
	}
	return strings.Join(parts, "; ")
}
