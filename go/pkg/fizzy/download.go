package fizzy

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptrace"
	"net/url"
	"strings"
	"sync"
	"time"
)

// Two-hop download (README "Downloads"), ported from basecamp-sdk's
// AccountClient.DownloadURL (go/pkg/basecamp/download.go) and its SPEC §14
// hop-2 bounds onto Fizzy's Active Storage blob URLs. Where Fizzy differs from
// Basecamp:
//
//   - The input may be a path: a rich-text attachment's url is relative and
//     account-prefixed (/123/rails/active_storage/blobs/redirect/…), so a path
//     is resolved against the base URL. Basecamp takes absolute URLs only. An
//     absolute URL has its origin replaced by the base URL's, as in Basecamp
//     (an export's download_url is absolute).
//   - A hop-1 redirect to Fizzy's own sign-in (/session/…) is an auth error, not
//     a file: a lapsed cookie session answers the blob URL that way, and the
//     login page would otherwise come back as the download.
//   - Hop 2 goes out over the transport Upload's storage PUT uses, and is bounded
//     by the same watchdog: Basecamp's signed transport and stall bound, under
//     Fizzy's names.
//   - The request hooks see hop 1 projected to its origin, as Fizzy projects
//     every caller-supplied URL; Basecamp keeps the path.

// DownloadResult is a downloaded file. The caller reads Body and must close it.
type DownloadResult struct {
	// Body is the file's bytes, streamed. Close it when done, read or not.
	Body io.ReadCloser
	// ContentType is the answer's Content-Type, empty when it named none.
	ContentType string
	// ContentLength is the answer's Content-Length, -1 when unknown.
	ContentLength int64
	// Filename is the last segment of the URL's path, percent-decoded, or
	// "download" when it has none.
	Filename string
}

// downloadOperationID is the operation a download's hop 1 says it is, on the
// executor request itself, as basecamp-sdk's does ("DownloadURL"): no spec
// operation has the name, and a wrapper that rebuilds the request carries it.
const downloadOperationID = "UploadsDownload"

// isDownloadHop reports whether req is a download's hop 1, by what it says it
// is and never by the context it runs under, which an SDK call made from
// inside an executor shares.
func (req *ExecutorRequest) isDownloadHop() bool {
	return req.OperationID == downloadOperationID && req.Method == http.MethodGet
}

// downloadRetryPolicy is hop 1's: 429, 502, 503 and 504 under this client's
// retry settings. 500 is not among them: a server error is not resent.
func (c *Client) downloadRetryPolicy(ctx context.Context) RetryPolicy {
	policy := c.clientRetryPolicy(ctx, http.MethodGet)
	policy.RetryOn = []int{http.StatusTooManyRequests, http.StatusBadGateway, http.StatusServiceUnavailable, http.StatusGatewayTimeout}
	return policy
}

// Download fetches a file Fizzy serves through an authenticated URL: a rich-text
// attachment's url (a path, /{account}/rails/active_storage/blobs/redirect/…),
// an export's download_url, or any other blob URL on the API. The URL names the
// account itself; none is added.
//
// rawURL is a path beginning with a single "/", resolved against the client's
// base URL, or an absolute http or https URL, whose origin is replaced by the
// base URL's (its path and query are kept). Anything else is a usage error
// before any request.
//
// Hop 1 is an authenticated GET to that URL, with the client's auth strategy
// and User-Agent and nothing else: no request-option headers, no cache, no
// redirect followed. Network errors and 429, 502, 503 and 504 are resent under
// the client's retry settings (Retry-After honoured; WithNoRetry is one
// attempt); a 500 is not. Under an executor hop 1 is one Execute, and an
// executor that followed the redirect has fetched the file. The client's
// timeout bounds hop 1 until its answer has come; the request hooks see it
// projected to its origin.
//
// A redirect is hop 2's target. A redirect to Fizzy's sign-in is an auth error.
// A Location that is missing, carries a username or password, or isn't https
// (plain http only where the client allows it for its base URL) is an API error
// naming none of it. A 2xx is the file itself. Any other status is mapped as
// for any request.
//
// Hop 2 is a GET to the redirect's target, on Upload's storage transport,
// whatever its origin: no credentials, no executor, no hooks, nothing but the
// User-Agent. It is never resent, and follows no redirect (an API error). A
// non-2xx is an API error, "download failed with status N", and its body is not
// read. Hop 2 is bounded wherever no bytes move, never as a whole: 40 seconds to
// connect, and two minutes for the storage service to answer, or, once it has,
// for a read of Body to get a byte. Time the caller spends between reads isn't
// counted. A stall is a retryable CodeNetwork error naming the phase, from
// Download or from Body's Read. No error, hook or log line renders more of the
// target than its origin: it is signed.
func (s *UploadsService) Download(ctx context.Context, rawURL string) (*DownloadResult, error) {
	c := s.client.parent
	target, err := c.downloadURL(rawURL)
	if err != nil {
		return nil, err
	}
	resp, err := c.requestDownloadHop(ctx, target)
	if err != nil {
		return nil, err
	}
	filename := filenameFromURL(target)
	switch {
	case isRedirectStatus(resp.StatusCode):
		location, err := c.downloadLocation(target, resp)
		if err != nil {
			return nil, err
		}
		return c.fetchSignedDownload(ctx, location, filename)
	case resp.StatusCode >= 200 && resp.StatusCode < 300:
		return &DownloadResult{
			Body:          resp.Body,
			ContentType:   resp.Header.Get("Content-Type"),
			ContentLength: resp.ContentLength,
			Filename:      filename,
		}, nil
	default:
		defer func() { _ = resp.Body.Close() }()
		return nil, c.downloadStatusError(resp)
	}
}

// downloadURL is the URL hop 1 requests: rawURL on the base URL's origin.
func (c *Client) downloadURL(rawURL string) (string, error) {
	if rawURL == "" {
		return "", ErrUsage("download URL is required")
	}
	if strings.HasPrefix(rawURL, "//") {
		return "", ErrUsage("download URL must be a path or an absolute http or https URL")
	}
	parsed, err := url.Parse(rawURL)
	if err != nil {
		return "", ErrUsage("download URL does not parse")
	}
	switch {
	case parsed.IsAbs() && (parsed.Scheme == "http" || parsed.Scheme == "https") && parsed.Host != "":
	case !parsed.IsAbs() && parsed.Host == "" && strings.HasPrefix(parsed.Path, "/"):
	default:
		return "", ErrUsage("download URL must be a path or an absolute http or https URL")
	}
	base, err := url.Parse(c.cfg.BaseURL)
	if err != nil {
		return "", fmt.Errorf("invalid base URL: %w", err)
	}
	rewritten := &url.URL{
		Scheme:   base.Scheme,
		Host:     base.Host,
		Path:     parsed.Path,
		RawPath:  parsed.RawPath,
		RawQuery: parsed.RawQuery,
	}
	return rewritten.String(), nil
}

// requestDownloadHop sends hop 1, through the executor when the client has
// one, and returns its final answer, whatever its status. The caller closes the
// body.
func (c *Client) requestDownloadHop(ctx context.Context, target string) (*http.Response, error) {
	ctx = contextWithAttempt(ctx, 1)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, target, nil)
	if err != nil {
		return nil, errors.New("fizzy: failed to build the download request")
	}
	u := *req.URL
	// The User-Agent alone, and no request options: a download takes none, so
	// no cache policy reaches an executor that would answer a miss unsent.
	er := &ExecutorRequest{
		Operation:   OperationInfo{Service: "Uploads", Operation: "Download"},
		OperationID: downloadOperationID,
		Method:      http.MethodGet,
		URL:         &u,
		Header:      http.Header{"User-Agent": {c.userAgent}},
		Idempotent:  requestIdempotent(ctx, http.MethodGet),
		RetryPolicy: c.downloadRetryPolicy(ctx),
		SkipAuth:    c.skipAuth,
	}
	if c.executor != nil {
		// One Execute, whatever it answers: an executor's error is mapped as
		// for any request, and never resent.
		return c.runExecutor(ctx, req, er, true)
	}
	return c.sendDownload(ctx, er)
}

// sendDownload sends a download's hop 1 on this client's own stack, under the
// request's retry policy, and returns its final answer, whatever its status:
// the client's own send, and DefaultExecutor's. It follows no redirect, reads
// no cache, and shows the hooks the URL's origin alone.
func (c *Client) sendDownload(ctx context.Context, req *ExecutorRequest) (*http.Response, error) {
	// A request built by hand carries no policy and runs on this client's.
	policy := req.RetryPolicy
	if policy.MaxAttempts == 0 {
		policy = c.downloadRetryPolicy(ctx)
	}
	if !req.Idempotent {
		policy.MaxAttempts = 1
	}
	for attempt := 1; ; attempt++ {
		attemptCtx := contextWithAttempt(ctx, attempt)
		hr, err := req.NewHTTPRequest(attemptCtx)
		if err != nil {
			return nil, err
		}
		if !req.SkipAuth {
			if err := c.authenticate(attemptCtx, hr); err != nil {
				return nil, err
			}
			restoreRequestHeaders(hr, req.Header)
		}
		resp, err := c.sendDownloadHop(hr)

		var lastErr error
		delay := policy.delay(attempt) + c.jitter()
		switch {
		case err != nil:
			if ctxErr := ctx.Err(); ctxErr != nil {
				return nil, ctxErr
			}
			var mapped *Error
			if attempt >= policy.MaxAttempts || errors.As(err, &mapped) && !mapped.Retryable {
				return nil, err
			}
			lastErr = err
		case attempt >= policy.MaxAttempts || !containsStatus(policy.RetryOn, resp.StatusCode):
			return resp, nil
		default:
			if seconds := parseRetryAfter(resp.Header.Get("Retry-After")); seconds > 0 {
				delay = time.Duration(seconds) * time.Second
			}
			lastErr = c.downloadStatusError(resp)
			_ = resp.Body.Close()
		}
		c.logger.Debug("retrying download", "attempt", attempt, "maxAttempts", policy.MaxAttempts, "delay", delay)
		c.hooks.OnRetry(ctx, RequestInfo{Method: http.MethodGet, URL: projectURL(req.URL.String(), false), Attempt: attempt}, attempt+1, lastErr)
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

// errDownloadHopTimeout is why hop 1 was given up: the client's timeout
// lapsed before its answer had come.
var errDownloadHopTimeout = errors.New("fizzy: the download request timed out")

// sendDownloadHop sends one hop-1 request through the client's transport (its
// hooks included) without following a redirect. The client's timeout bounds it
// until the answer's headers have come and, for anything but a 2xx, until its
// body is closed; a 2xx's body is the file, the caller's to read for as long
// as it takes. Its failure is a network error that renders no URL.
func (c *Client) sendDownloadHop(req *http.Request) (*http.Response, error) {
	// The transport's hooks and log see the URL projected to its origin.
	ctx, cancel := context.WithCancelCause(markProjectedRequest(req.Context()))
	timer := time.AfterFunc(c.httpOpts.Timeout, func() { cancel(errDownloadHopTimeout) })
	release := func() {
		timer.Stop()
		cancel(nil)
	}
	hc := &http.Client{
		Transport: c.httpClient.Transport,
		Jar:       c.httpClient.Jar,
		CheckRedirect: func(*http.Request, []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}
	resp, err := hc.Do(req.WithContext(ctx)) // #nosec G704 -- the URL is on the API origin (downloadURL)
	if err != nil {
		timedOut := errors.Is(context.Cause(ctx), errDownloadHopTimeout)
		release()
		if req.Context().Err() != nil {
			return nil, req.Context().Err()
		}
		var refused *crossOriginRedirectError
		if errors.As(err, &refused) {
			// The transport's guard against a Location that doesn't parse.
			return nil, &Error{Code: CodeAPI, Message: "The download's redirect names a Location that does not parse; not followed", HTTPStatus: refused.status, RequestID: refused.requestID}
		}
		if timedOut {
			return nil, &Error{Code: CodeNetwork, Message: "Network timeout", Hint: "The download request to " + describeOrigin(req.URL.String()) + " timed out", Retryable: true}
		}
		return nil, networkError(err, "")
	}
	if resp.StatusCode >= 200 && resp.StatusCode < 300 {
		timer.Stop()
	}
	resp.Body = &releasingBody{ReadCloser: resp.Body, release: release}
	return resp, nil
}

// releasingBody runs release once, when it is closed.
type releasingBody struct {
	io.ReadCloser
	release func()
	once    sync.Once
}

func (b *releasingBody) Close() error {
	err := b.ReadCloser.Close()
	b.once.Do(b.release)
	return err
}

// downloadStatusError maps a hop-1 status that is neither a redirect nor a
// 2xx, rendering the URL as its origin. A 500 is not retryable here: hop 1
// never resends one.
func (c *Client) downloadStatusError(resp *http.Response) error {
	displayURL := ""
	if resp.Request != nil && resp.Request.URL != nil {
		displayURL = projectURL(resp.Request.URL.String(), false)
	}
	_, err := c.mapResponse(http.MethodGet, displayURL, resp.Request, resp, "", nil)
	var retryable *retryableError
	if errors.As(err, &retryable) {
		err = retryable.err
	}
	var apiErr *Error
	if errors.As(err, &apiErr) && apiErr.HTTPStatus == http.StatusInternalServerError {
		apiErr.Retryable = false
	}
	return err
}

// downloadLocation is hop 1's redirect target, resolved against the URL it
// answered, or why it isn't followed. The redirect's body is closed unread:
// only its status and Location matter, and a body that never ends must not
// hold the download.
func (c *Client) downloadLocation(target string, resp *http.Response) (*url.URL, error) {
	status := resp.StatusCode
	requestID := resp.Header.Get("X-Request-Id")
	location := resp.Header.Get("Location")
	_ = resp.Body.Close()

	refused := func(why string) error {
		return &Error{Code: CodeAPI, HTTPStatus: status, RequestID: requestID,
			Message: fmt.Sprintf("The download's redirect (HTTP %d) %s; not followed", status, why)}
	}
	if location == "" {
		return nil, refused("has no Location")
	}
	base, err := url.Parse(target)
	if err != nil {
		return nil, refused("can't be resolved")
	}
	ref, err := url.Parse(location)
	if err != nil {
		return nil, refused("names a Location that does not parse")
	}
	u := base.ResolveReference(ref)
	u.Fragment, u.RawFragment = "", ""
	resolved := u.String()
	switch {
	case u.User != nil:
		return nil, refused("names a Location carrying a username or password")
	case isSameOrigin(resolved, c.cfg.BaseURL) && isSignInPath(u.Path):
		// Fizzy answers a request it can't authenticate (a lapsed cookie
		// session) by redirecting to sign in.
		return nil, &Error{Code: CodeAuth, HTTPStatus: status, RequestID: requestID,
			Message: "Authentication failed",
			Hint:    "Fizzy redirected the download to sign in: the session has expired or the credential isn't accepted"}
	case u.Scheme == "https" && u.Host != "":
	case u.Scheme == "http" && u.Host != "" && permitsCleartext(resolved, c.devHosts):
	default:
		return nil, refused("does not name an https URL")
	}
	return u, nil
}

// isSignInPath reports whether p is Fizzy's sign-in (/session, /session/new,
// /session/menu and the like).
func isSignInPath(p string) bool {
	return p == "/session" || strings.HasPrefix(p, "/session/")
}

// isRedirectStatus reports whether status is a redirect the download
// dispatches on (hop 1) or refuses (hop 2).
func isRedirectStatus(status int) bool {
	switch status {
	case http.StatusMovedPermanently, http.StatusFound, http.StatusSeeOther,
		http.StatusTemporaryRedirect, http.StatusPermanentRedirect:
		return true
	}
	return false
}

// fetchSignedDownload is hop 2: one GET to the signed target on the storage
// transport, with the User-Agent alone. It calls the transport's RoundTrip
// itself, so it follows no redirect, uses no cookie jar and adds no
// Authorization, whatever the URL holds.
func (c *Client) fetchSignedDownload(ctx context.Context, target *url.URL, filename string) (*DownloadResult, error) {
	origin := describeOrigin(target.String())
	hop, watchdog := startStallWatchdog(ctx, c.storageStallLimit(), storageConnectTimeout)
	watchdog.mu.Lock()
	watchdog.download = true
	watchdog.mu.Unlock()
	trace := &httptrace.ClientTrace{
		GotConn: func(httptrace.GotConnInfo) { watchdog.enter(phaseSending) },
		WroteRequest: func(info httptrace.WroteRequestInfo) {
			if info.Err == nil {
				watchdog.enter(phaseAwaiting)
			}
		},
	}
	u := *target
	req, err := http.NewRequestWithContext(httptrace.WithClientTrace(hop, trace), http.MethodGet, "", nil)
	if err != nil {
		watchdog.stop()
		return nil, errors.New("fizzy: failed to build the download request")
	}
	req.URL = &u
	req.Host = u.Host
	req.Header = http.Header{"User-Agent": {c.userAgent}}

	c.logger.Debug("download storage GET", "origin", origin)
	resp, err := c.storageRoundTripper().RoundTrip(req) //nolint:bodyclose // the body goes to the caller in DownloadResult, or is closed below
	if err != nil {
		watchdog.stop()
		if ctxErr := ctx.Err(); ctxErr != nil {
			return nil, ctxErr
		}
		return nil, downloadNetworkError(hop, watchdog, err, origin)
	}
	watchdog.enter(phaseReceiving)
	watchdog.hold() // until the caller reads the body
	body := &signedBody{rc: resp.Body, ctx: ctx, hop: hop, w: watchdog, origin: origin}

	status := resp.StatusCode
	switch {
	case isRedirectStatus(status):
		_ = body.Close()
		return nil, &Error{Code: CodeAPI, HTTPStatus: status, RequestID: resp.Header.Get("X-Request-Id"),
			Message: fmt.Sprintf("redirect %d on the signed download hop is not followed", status)}
	case status < 200 || status >= 300:
		_ = body.Close()
		return nil, &Error{Code: CodeAPI, HTTPStatus: status, RequestID: resp.Header.Get("X-Request-Id"),
			Message: fmt.Sprintf("download failed with status %d", status)}
	}
	return &DownloadResult{
		Body:          body,
		ContentType:   resp.Header.Get("Content-Type"),
		ContentLength: resp.ContentLength,
		Filename:      filename,
	}, nil
}

// downloadNetworkError is hop 2's transport failure: a stall or a bound of the
// transport's own as a network timeout naming the phase, anything else as a
// network error; either names the origin alone, and keeps only the failure's
// classification beneath it.
func downloadNetworkError(hop context.Context, watchdog *stallWatchdog, err error, origin string) *Error {
	stand, _ := classifyFailure(err)
	timeout := stalled(hop)
	if timeout == nil && (stand.timeout || errors.Is(err, context.DeadlineExceeded)) {
		timeout = watchdog.timeout()
	}
	if timeout != nil {
		return &Error{
			Code:      CodeNetwork,
			Message:   "Network timeout",
			Hint:      "The download from " + origin + " " + timeout.Error(),
			Retryable: true,
			Cause:     timeout,
		}
	}
	return &Error{
		Code:      CodeNetwork,
		Message:   "Network error",
		Hint:      "The download from " + origin + " failed in transit",
		Retryable: true,
		Cause:     stand,
	}
}

// signedBody is hop 2's body as the caller reads it. The watchdog's clock runs
// only inside Read: a byte delivered is progress, and time between reads is the
// caller's. Close ends the watchdog and releases the hop.
type signedBody struct {
	rc     io.ReadCloser
	ctx    context.Context // the caller's
	hop    context.Context
	w      *stallWatchdog
	origin string
	once   sync.Once
}

func (b *signedBody) Read(p []byte) (int, error) {
	b.w.resume(false)
	n, err := b.rc.Read(p)
	if n > 0 {
		b.w.progress()
	}
	b.w.hold()
	if err != nil && !errors.Is(err, io.EOF) {
		if ctxErr := b.ctx.Err(); ctxErr != nil {
			return n, ctxErr
		}
		return n, downloadNetworkError(b.hop, b.w, err, b.origin)
	}
	return n, err
}

func (b *signedBody) Close() error {
	err := b.rc.Close()
	b.once.Do(b.w.stop)
	return err
}

// filenameFromURL is the last non-empty segment of rawURL's path as sent, percent-decoded
// once, or "download" when there is none or it would name a directory: empty,
// ".", "..", or holding a slash or backslash once decoded.
func filenameFromURL(rawURL string) string {
	u, err := url.Parse(rawURL)
	if err != nil {
		return "download"
	}
	escaped := strings.TrimRight(u.EscapedPath(), "/")
	name := escaped[strings.LastIndex(escaped, "/")+1:]
	if unescaped, err := url.PathUnescape(name); err == nil {
		name = unescaped
	}
	if name == "" || name == "." || name == ".." || strings.ContainsAny(name, "/\\") {
		return "download"
	}
	return name
}
