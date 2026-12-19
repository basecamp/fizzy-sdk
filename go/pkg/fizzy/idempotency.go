package fizzy

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"strings"
	"sync/atomic"
	"time"
)

// Idempotency keys (README, "Idempotency keys"). Ported from basecamp-sdk's
// go/pkg/basecamp/idempotency.go (SPEC §13 "Idempotency Keys"), with the retry
// gate its generated client carries moved into doRequestURL: Fizzy's Go
// services are hand-shaped over the raw verbs, not an oapi-codegen client.
//
// Every call of a generated POST operation the spec does not mark idempotent
// (keyedOperations) carries an Idempotency-Key: the caller's, sent as given,
// or a UUIDv7 minted once per call. The client learns from its API origin's
// responses whether that origin honours keys, and while it does, such a
// create retries under its declared retry block, every attempt carrying the
// call's one key. While the client does not know yet, a create that fails
// ambiguously sends one GetMyIdentity to find out.

// Support states for the client's API origin.
const (
	supportUnknown int32 = iota
	supportHonoured
	supportNotHonoured
)

// idempotencySupport is what a client knows about its API origin's handling
// of Idempotency-Key: unknown until a response says, for the client's
// lifetime, shared by its account clients, never persisted. A nil one (a
// Client built without NewClient) stays unknown and learns nothing.
type idempotencySupport struct{ state atomic.Int32 }

func (s *idempotencySupport) honoured() bool { return s != nil && s.state.Load() == supportHonoured }
func (s *idempotencySupport) unknown() bool  { return s == nil || s.state.Load() == supportUnknown }

// observe reads one API-origin response: Idempotency-Key-Honored: ?1, at any
// status, makes the origin honoured; a 2xx without it makes it not honoured.
// Nothing else changes it. A 200 the ETag cache made of a 304 is read as the
// 304 it was.
func (s *idempotencySupport) observe(resp *http.Response) {
	if s == nil {
		return
	}
	switch {
	case advertisesKeys(resp.Header):
		s.state.Store(supportHonoured)
	case resp.StatusCode >= 200 && resp.StatusCode < 300 && !isRevalidated(resp):
		s.state.Store(supportNotHonoured)
	}
}

// revalidatedKey marks the request of a 200 the ETag cache made of a 304.
type revalidatedKey struct{}

func markRevalidated(req *http.Request) *http.Request {
	if req == nil {
		return nil
	}
	return req.WithContext(context.WithValue(req.Context(), revalidatedKey{}, true))
}

func isRevalidated(resp *http.Response) bool {
	if resp.Request == nil {
		return false
	}
	revalidated, _ := resp.Request.Context().Value(revalidatedKey{}).(bool)
	return revalidated
}

// advertisesKeys reports whether h carries Idempotency-Key-Honored: ?1, the
// structured-field true, exactly once.
func advertisesKeys(h http.Header) bool {
	v := h.Values("Idempotency-Key-Honored")
	return len(v) == 1 && strings.TrimSpace(v[0]) == "?1"
}

// keyedCall is one call of a keyed operation: the key the SDK minted for it
// (empty when the caller passed their own), whether it has probed, and
// whether its last attempt's response was lost. It rides the call's context
// to every attempt.
type keyedCall struct {
	key string
	// probed holds "at most once per call". Nothing reaches it twice today
	// (support never returns to unknown, and a call retries only while
	// honoured), so it states the rule rather than enforcing it.
	probed bool
	// lost is set by singleRequest when the attempt failed after its request
	// may have been sent (ambiguousFailure).
	lost bool
	// eligible is whether the attempt in flight was built retry-eligible: its
	// origin honoured keys when it was sent.
	eligible bool
}

type keyedCallKey struct{}

func keyedCallOf(ctx context.Context) *keyedCall {
	call, _ := ctx.Value(keyedCallKey{}).(*keyedCall)
	return call
}

// withoutKeyedCall masks a call's state from ctx: for the probe, and for the
// one request a refused minted key is resent as, neither of which carries a
// key.
func withoutKeyedCall(ctx context.Context) context.Context {
	return context.WithValue(ctx, keyedCallKey{}, (*keyedCall)(nil))
}

// keyedOperationOf is the declared retry block of the keyed operation a POST
// on ctx belongs to, and whether it is one: a generated operation the spec
// does not mark idempotent. A raw Client.Post carries no operation and no key.
func keyedOperationOf(ctx context.Context, method string) (RetryPolicy, bool) {
	if method != http.MethodPost || isIdempotent(ctx) {
		return RetryPolicy{}, false
	}
	id, _ := ctx.Value(operationIDKey{}).(string)
	block, ok := keyedOperations[id]
	return block, ok
}

// mintIdempotencyKey is a lowercase version 7 UUID (RFC 9562) as a
// structured-field string, the UUID between double quotes: the first 48 bits
// are now in Unix milliseconds, then the version, 12 random bits, the variant
// and 62 more random bits, all read from random.
func mintIdempotencyKey(now time.Time, random io.Reader) string {
	var b [16]byte
	if _, err := io.ReadFull(random, b[6:]); err != nil {
		panic("fizzy: reading random bytes for an Idempotency-Key: " + err.Error())
	}
	ms := uint64(now.UnixMilli()) //nolint:gosec // a UUIDv7 timestamp is the low 48 bits of Unix ms
	for i := 5; i >= 0; i-- {
		b[i] = byte(ms)
		ms >>= 8
	}
	b[6] = b[6]&0x0f | 0x70
	b[8] = b[8]&0x3f | 0x80
	h := hex.EncodeToString(b[:])
	return `"` + h[0:8] + "-" + h[8:12] + "-" + h[12:16] + "-" + h[16:20] + "-" + h[20:32] + `"`
}

// validIdempotencyKey reports whether a header can carry v as a key: 1 to
// 257 characters (255 between a pair of quotes), every one from 0x20-0x7E.
// The form is the caller's: a bare token and a structured-field string both
// pass, and neither is quoted nor unquoted.
func validIdempotencyKey(v string) bool {
	if len(v) == 0 || len(v) > 257 {
		return false
	}
	for i := 0; i < len(v); i++ {
		if c := v[i]; c < 0x20 || c > 0x7e {
			return false
		}
	}
	return true
}

// callerPassesKey reports whether the call's request options carry an
// Idempotency-Key, matched case-insensitively.
func callerPassesKey(ctx context.Context) bool {
	opts, _ := ctx.Value(requestOptionsKey{}).(RequestOptions)
	for name := range opts.Header {
		if strings.EqualFold(name, "Idempotency-Key") {
			return true
		}
	}
	return false
}

// setIdempotencyKey sets the call's minted key on req, if it has one. It runs
// before the caller's headers; a call whose caller passed a key mints none.
func setIdempotencyKey(req *http.Request) {
	if call := keyedCallOf(req.Context()); call != nil && call.key != "" && req.Method == http.MethodPost {
		req.Header.Set("Idempotency-Key", call.key)
	}
}

// sentIdempotencyKey is the Idempotency-Key req sent as a keyed POST (the
// caller's or the SDK's), or "" for any other request: under its canonical
// name, or the lowercase one guardTransportReplay may have moved it to.
func sentIdempotencyKey(req *http.Request) string {
	if req == nil || req.Method != http.MethodPost || keyedCallOf(req.Context()) == nil {
		return ""
	}
	if v := req.Header.Get("Idempotency-Key"); v != "" {
		return v
	}
	if v := respelledKey(req.Header); len(v) > 0 {
		return v[0]
	}
	return ""
}

// respelledKey is the key guardTransportReplay moved under its lowercase
// name, read where net/http does not look.
func respelledKey(h http.Header) []string {
	return h["idempotency-key"] //nolint:staticcheck // SA1008: the non-canonical name is the point (guardTransportReplay)
}

// errorBodyCode is the top-level "code" string of an error body, or "" when
// there is none. Fizzy's refusals arrive as {"error": "...", "code":
// "idempotency_..."}.
func errorBodyCode(body []byte) string {
	var parsed struct {
		Code json.RawMessage `json:"code"`
	}
	if json.Unmarshal(body, &parsed) != nil {
		return ""
	}
	var code string
	if json.Unmarshal(parsed.Code, &code) != nil {
		return ""
	}
	return code
}

// Refusal codes a server that honours keys answers with (README,
// "Idempotency keys").
const (
	refusalInProgress     = "idempotency_in_progress"
	refusalOutcomeUnknown = "idempotency_outcome_unknown"
	refusalUnreplayable   = "idempotency_unreplayable"
	refusalKeyExpired     = "idempotency_key_expired"
	refusalUnsupported    = "idempotency_unsupported"
)

// outcomeUnknownError is the error a keyed POST's refusal maps to when the
// create may or may not have happened, or nil for any other answer.
func outcomeUnknownError(status int, code, message, key, requestID string) *Error {
	switch {
	case status == http.StatusConflict && (code == refusalOutcomeUnknown || code == refusalUnreplayable),
		status == http.StatusGone && code == refusalKeyExpired:
	default:
		return nil
	}
	if message == "" {
		message = "The create may or may not have happened"
	}
	return &Error{
		Code:           CodeOutcomeUnknown,
		Message:        truncateString(message, MaxErrorMessageBytes),
		Hint:           "Check whether it happened, or resend it under the same Idempotency-Key",
		HTTPStatus:     status,
		RequestID:      requestID,
		IdempotencyKey: key,
		serverCode:     code,
	}
}

// withIdempotencyKey adds the key a keyed POST sent to err, the error it
// failed with, when err is the SDK's own.
func withIdempotencyKey(err error, key string) error {
	var sdkErr *Error
	if key != "" && errors.As(err, &sdkErr) && sdkErr.IdempotencyKey == "" {
		sdkErr.IdempotencyKey = key
	}
	return err
}

// keyedNetworkError marks a keyed POST's network error: it carries the key
// the request sent, and is not retryable, since a create's lost response is
// not safe to resend blind; only under this key, to a server that honours
// it, which the caller must judge. The caller's own cancellation is left as
// it is.
func keyedNetworkError(ctx context.Context, mapped *Error, key string) *Error {
	if key == "" || ctx.Err() != nil {
		return mapped
	}
	mapped.IdempotencyKey = key
	mapped.Retryable = false
	return mapped
}

// ambiguousFailure reports whether an attempt's response was lost: a
// transport error once the request may have been sent (not one that failed to
// connect). A status, 5xx included, is an answer: an honoured origin resends
// only what its retry block names, so a probe after one could never lead to a
// resend.
func ambiguousFailure(err error) bool {
	if err == nil || errors.Is(err, context.Canceled) {
		return false
	}
	// net/http reports a connection it never opened, a failed lookup
	// included, as a dial error: nothing was sent.
	var opErr *net.OpError
	return !errors.As(err, &opErr) || opErr.Op != "dial"
}

// probeKey marks the probe's context: its response tells the client the
// origin's support and nothing else.
type probeKey struct{}

func isProbe(ctx context.Context) bool {
	probe, _ := ctx.Value(probeKey{}).(bool)
	return probe
}

// probe sends one GetMyIdentity when a keyed create's response was lost
// while its origin's support is unknown, through the generated operation and
// the client's own stack, single attempt, with no Fresh-After and none of the
// call's request options or key. Only what its response says about support
// counts; its body, status and any failure are discarded. A call probes at
// most once, and never under an app executor, whose retries are its own, nor
// when no resend could follow (one attempt allowed, or the call's context
// done). GetMyIdentity is not account-scoped, so any keyed create can probe.
func (c *Client) probe(ctx context.Context, call *keyedCall, maxAttempts int) {
	if call == nil || call.probed || !call.lost || c.executor != nil || !c.idempotency.unknown() ||
		maxAttempts <= 1 || ctx.Err() != nil {
		return
	}
	call.probed = true
	probeCtx := withoutKeyedCall(WithRequestOptions(ctx, RequestOptions{Freshness: FreshnessOmit}))
	probeCtx = WithNoRetry(context.WithValue(probeCtx, probeKey{}, true))
	_, _, _ = c.Identity().GetMyIdentity(probeCtx)
}

// doKeyedPost sends a call of a keyed operation (README, "Idempotency
// keys"). It mints the call's key once, outside every retry, and sends the
// first attempt. While the origin is not known to honour keys the call is
// sent once, as every create was before, save the probe after a lost
// response and the one replay after a token refresh the SDK has always made.
// While it honours them the call retries under its declared block, capped by
// the client's MaxRetries: a status the block lists, a 409
// idempotency_in_progress, and a lost response, each resend carrying the
// same key. A 400 idempotency_unsupported refusing the key the SDK minted is
// sent once more without it, and that request is never retried.
func (c *Client) doKeyedPost(ctx context.Context, url string, body any, block RetryPolicy, displayURL string) (*Response, error) {
	call := &keyedCall{}
	if !callerPassesKey(ctx) {
		call.key = mintIdempotencyKey(time.Now(), rand.Reader)
	}
	ctx = context.WithValue(ctx, keyedCallKey{}, call)

	maxAttempts := min(max(c.httpOpts.MaxRetries, 1), max(block.MaxAttempts, 1))
	if c.executor != nil || isNoRetry(ctx) {
		// Under an app executor each call is one execute; a call marked
		// WithNoRetry is sent once, keyed all the same.
		maxAttempts = 1
	}

	refreshed := false
	retried := false
	sent := 0 // requests sent: the attempt number hooks and the transport see
	var lastErr error
	for attempt := 1; ; attempt++ {
		call.lost = false
		call.eligible = c.idempotency.honoured()
		sent++
		resp, err := c.singleRequest(ctx, http.MethodPost, url, body, sent)
		if err == nil {
			return resp, nil
		}
		lastErr = err

		var sdkErr *Error
		if !errors.As(err, &sdkErr) {
			return nil, err
		}
		// A 401 that refreshed the token is replayed once, as any mutation
		// is, outside the attempt budget. Never under an app executor.
		if c.executor == nil && !refreshed && sdkErr.Retryable && sdkErr.Code == CodeAuth {
			refreshed = true
			c.logger.Debug("token refreshed, retrying mutation", "method", http.MethodPost)
			c.hooks.OnRetry(ctx, RequestInfo{Method: http.MethodPost, URL: displayURL, Attempt: sent}, sent+1, err)
			attempt--
			continue
		}
		if call.key != "" && sdkErr.HTTPStatus == http.StatusBadRequest && sdkErr.serverCode == refusalUnsupported {
			// The origin refuses keys on this route: one more request,
			// without the key, never retried.
			return c.singleRequest(withoutKeyedCall(ctx), http.MethodPost, url, body, sent+1)
		}
		if !c.idempotency.honoured() {
			c.probe(ctx, call, maxAttempts)
		}
		if !c.idempotency.honoured() || attempt >= maxAttempts || !keyedRetryable(sdkErr, call, block) {
			break
		}

		delay := c.backoffDelay(attempt)
		var r *retryableError
		if errors.As(err, &r) && r.retryAfter > 0 {
			delay = r.retryAfter
		}
		c.logger.Debug("retrying keyed request", "attempt", attempt, "maxAttempts", maxAttempts, "delay", delay, "error", err)
		c.hooks.OnRetry(ctx, RequestInfo{Method: http.MethodPost, URL: displayURL, Attempt: sent}, sent+1, err)
		retried = true
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-time.After(delay):
		}
	}
	if !retried {
		// Sent once, as every create was: the error as it was mapped.
		return nil, lastErr
	}
	return nil, fmt.Errorf("request failed after %d attempts: %w", maxAttempts, lastErr)
}

// keyedRetryable reports whether a keyed attempt's error is one its declared
// block retries while the origin honours keys: a lost response, a status the
// block lists, or a 409 idempotency_in_progress (retried like a 503).
func keyedRetryable(err *Error, call *keyedCall, block RetryPolicy) bool {
	switch {
	case err.Code == CodeNetwork:
		return call.lost
	case err.HTTPStatus == http.StatusConflict:
		return err.serverCode == refusalInProgress
	case err.HTTPStatus != 0:
		return containsStatus(block.RetryOn, err.HTTPStatus)
	}
	return false
}

// guardTransportReplay keeps net/http from resending req on its own. net/http
// treats a request carrying Idempotency-Key as replayable, and resends it
// after a reused keep-alive connection fails, which for a create on an origin
// not known to honour keys is the duplicate the key exists to prevent. A
// keyed attempt sent while its origin honours keys (eligible) is left as it
// is.
//
// Without GetBody a request with a body is not replayable, so the guard drops
// it. That has two costs, ported from basecamp-sdk as the source accepted
// them. An unconfirmed keyed create no longer follows a 307 or 308: Fizzy
// sends no 307 to an HTTPS client, and checkRedirect never follows a write's
// redirect anyway. And HTTP/2's own resend of a request whose body was
// already written, after a GOAWAY, a REFUSED_STREAM or an unusable connection
// (errors that say the server never processed the stream, so that resend was
// safe), needs GetBody: such a create now fails as a network error that isn't
// retryable, and sends the probe, where net/http resent it before. A GOAWAY
// is what a server sends when it restarts, at a deploy. That resend is lost
// only while the origin's support is unknown or not honoured: once it
// advertises Idempotency-Key-Honored, the attempt is eligible, GetBody stays,
// and HTTP/2 resends it again. The SDK's own retry loops rebuild each attempt.
//
// A POST with no body stays replayable whatever GetBody is, and an empty
// non-NoBody body would be sent chunked. Seven of Fizzy's keyed creates are
// bodiless (PostponeCard, PublishCard, SelfAssignCard, MoveColumnLeft,
// MoveColumnRight, ConfirmEmailAddressChange, CreateUserDataExport), and a
// replay of most of them is not the same state: a column moves twice, and
// SelfAssignCard toggles back. net/http looks the key up by its canonical
// name alone, so on such a request the guard writes the header under its
// lowercase name: the same header on the wire (field names are
// case-insensitive; HTTP/2 lowercases every one), which net/http does not
// count as a key. A RoundTripper beneath the SDK (WithTransport) reading the
// key on such a request finds it under "idempotency-key" in req.Header.
func guardTransportReplay(req *http.Request, eligible bool) {
	if eligible || (len(req.Header.Values("Idempotency-Key")) == 0 && len(req.Header.Values("X-Idempotency-Key")) == 0) {
		return
	}
	req.GetBody = nil
	if req.Body == nil || req.Body == http.NoBody {
		for _, name := range []string{"Idempotency-Key", "X-Idempotency-Key"} {
			if v, ok := req.Header[name]; ok {
				delete(req.Header, name)
				req.Header[strings.ToLower(name)] = v
			}
		}
	}
}

// peekErrorBodyCode reads resp's error body code, leaving the body for its
// reader: the bytes read are put back in front of the rest.
func peekErrorBodyCode(resp *http.Response) string {
	if resp == nil || resp.Body == nil || resp.Body == http.NoBody {
		return ""
	}
	prefix, _ := io.ReadAll(io.LimitReader(resp.Body, MaxErrorBodyBytes))
	resp.Body = struct {
		io.Reader
		io.Closer
	}{io.MultiReader(bytes.NewReader(prefix), resp.Body), resp.Body}
	return errorBodyCode(prefix)
}

// retriesInProgress reports whether resp is the 409 a server answers a keyed
// POST with while the key's first attempt is still running, retried like a
// 503 (its Retry-After honoured). Any other 409 is final.
func retriesInProgress(req *http.Request, resp *http.Response) bool {
	if resp == nil || resp.StatusCode != http.StatusConflict || req == nil || req.Method != http.MethodPost {
		return false
	}
	if req.Header.Get("Idempotency-Key") == "" && len(respelledKey(req.Header)) == 0 {
		return false
	}
	return peekErrorBodyCode(resp) == refusalInProgress
}
