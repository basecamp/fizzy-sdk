package fizzy

import (
	"context"
	"net/http"
	"strings"
)

// RequestOptions are the SDK-understood per-call request options (README,
// "Request options"; basecamp-sdk SPEC §13 "Per-Call Request Options"). Go
// carries them on the call's context, which is already Go's per-call carrier,
// so no operation grows a parameter:
//
//	ctx = fizzy.WithRequestOptions(ctx, fizzy.RequestOptions{
//		Header: http.Header{"X-Request-Tag": {"sync-42"}},
//	})
//	boards, _, err := account.Boards().List(ctx, "")
//
// Opaque per-call values need nothing from the SDK at all: attach them with
// context.WithValue under a key your package owns, and read them in a custom
// http.RoundTripper (WithTransport) from req.Context(). Every request an
// operation sends — each retry attempt, the replay after a token refresh, and
// each page a walk (GetAll, FollowPagination) or a page sibling (ListPage, ...)
// reads — is built from the call's context, so the values and these options
// reach the transport on all of them.
//
// Go has no configure hook: the RoundTripper you pass to WithTransport already
// sees, and may change, every request.
type RequestOptions struct {
	// Header holds extra request headers, sent on every request the call makes
	// to the API origin. A header the SDK owns (Authorization, Cookie,
	// User-Agent, Accept, Content-Type), a transport header (Host,
	// Content-Length, Transfer-Encoding, Connection, Keep-Alive, Upgrade,
	// Expect, TE, Trailer), a name that is not an HTTP token, or a value
	// containing a control character other than horizontal tab (the bytes
	// net/http refuses to send) fails the call with a usage error before
	// anything is sent, and so do two names that differ only by case. Cookie is
	// owned because CookieAuth sends the session as Cookie: session_token=…,
	// so it is refused under either auth strategy. A request to any other
	// origin carries none of these headers. Any header here turns the client's
	// ETag cache off for that request (no lookup, no validator, nothing
	// stored): a caller If-None-Match, and its 304, are the caller's.
	Header http.Header
	// CachePolicy is the SDK-owned cache policy for the call's GETs
	// (basecamp-sdk SPEC §13 "Cache Policy and Reactive Reads"); the zero value
	// is Default, and so is any value not declared below. It is not a caller
	// header: the directive it sets is the SDK's, so it does not turn the ETag
	// cache off, and a Cache-Control in Header still wins.
	CachePolicy CachePolicy
	// Freshness is how the call uses the client's read-your-writes tokens
	// (README, "Read-your-writes tokens"); the zero value is
	// FreshnessAutomatic, and so is any value not declared.
	Freshness FreshnessMode
}

// CachePolicy is how a read uses what is stored, one request wide, with the
// meaning of the matching HTTP request directive (RFC 9111 §5.2.1).
type CachePolicy int

const (
	// CachePolicyDefault revalidates: the ETag cache sends its validator and
	// answers a 304 from what it holds. No directive is sent.
	CachePolicyDefault CachePolicy = iota
	// CachePolicyCacheOnly answers from the ETag cache without sending
	// anything, and is a cache_miss error when it holds nothing (or steps
	// aside for a caller header). Without the cache, or under an executor,
	// the request carries Cache-Control: only-if-cached.
	CachePolicyCacheOnly
	// CachePolicyNetworkOnly goes to the origin before using anything
	// stored: Cache-Control: no-cache, with the cache's validator, so a 304
	// confirms what is stored; the answer is stored.
	CachePolicyNetworkOnly
)

// cachePolicyOf is the policy req is sent under: the call's on a GET, and
// Default on any other method (basecamp-sdk SPEC §13: the policy has no
// effect off a GET).
func cachePolicyOf(req *http.Request) CachePolicy {
	if req.Method != http.MethodGet {
		return CachePolicyDefault
	}
	opts, _ := req.Context().Value(requestOptionsKey{}).(RequestOptions)
	return opts.CachePolicy.normalize()
}

// setCachePolicyHeader sets the directive req's policy means. It runs before
// the caller's headers, so a caller's own Cache-Control wins.
func setCachePolicyHeader(req *http.Request) {
	switch cachePolicyOf(req) {
	case CachePolicyCacheOnly:
		req.Header.Set("Cache-Control", "only-if-cached")
	case CachePolicyNetworkOnly:
		req.Header.Set("Cache-Control", "no-cache")
	case CachePolicyDefault:
	}
}

// normalize is p, or Default for a value not declared above.
func (p CachePolicy) normalize() CachePolicy {
	switch p {
	case CachePolicyDefault, CachePolicyCacheOnly, CachePolicyNetworkOnly:
		return p
	}
	return CachePolicyDefault
}

type requestOptionsKey struct{}

// WithRequestOptions returns a copy of ctx carrying opts for the calls made
// with it. It replaces any options an outer context carried. The header is
// copied, so later changes to opts.Header do not reach calls already made.
func WithRequestOptions(ctx context.Context, opts RequestOptions) context.Context {
	return context.WithValue(ctx, requestOptionsKey{}, RequestOptions{Header: opts.Header.Clone(), CachePolicy: opts.CachePolicy, Freshness: opts.Freshness})
}

// RequestOptionsFromContext returns the options WithRequestOptions attached to
// ctx, for a custom RoundTripper that wants them. The header is a copy.
func RequestOptionsFromContext(ctx context.Context) (RequestOptions, bool) {
	opts, ok := ctx.Value(requestOptionsKey{}).(RequestOptions)
	if !ok {
		return RequestOptions{}, false
	}
	return RequestOptions{Header: opts.Header.Clone(), CachePolicy: opts.CachePolicy, Freshness: opts.Freshness}, true
}

// ownedRequestHeaders are the headers the SDK sets on every request, keyed by
// canonical name. A caller header naming one is refused rather than silently
// dropped or silently allowed to win. Cookie is Fizzy's addition to
// basecamp-sdk's list: CookieAuth carries the session in it.
var ownedRequestHeaders = map[string]bool{
	"Authorization": true,
	"Cookie":        true,
	"User-Agent":    true,
	"Accept":        true,
	"Content-Type":  true,
}

// transportRequestHeaders are the transport headers, keyed by canonical name:
// framing and routing are the transport's. One list in every SDK, whatever
// net/http would let through: a caller Host would reroute the request and a
// caller Transfer-Encoding or Content-Length would reframe it.
var transportRequestHeaders = map[string]bool{
	"Host":              true,
	"Content-Length":    true,
	"Transfer-Encoding": true,
	"Connection":        true,
	"Keep-Alive":        true,
	"Upgrade":           true,
	"Expect":            true,
	"Te":                true,
	"Trailer":           true,
}

// callerHeaders returns the caller's validated headers from ctx, keyed by
// canonical name, or nil when there are none. The request path calls it before
// authenticating, so a refused call sends nothing, not even a token fetch.
func callerHeaders(ctx context.Context) (http.Header, error) {
	opts, ok := ctx.Value(requestOptionsKey{}).(RequestOptions)
	if !ok || len(opts.Header) == 0 {
		return nil, nil
	}
	if err := validateRequestHeaders(opts.Header); err != nil {
		return nil, err
	}
	out := make(http.Header, len(opts.Header))
	for name, values := range opts.Header {
		out[http.CanonicalHeaderKey(name)] = append([]string(nil), values...)
	}
	return out, nil
}

// setCallerHeaders sets headers from callerHeaders on req. It runs after the
// SDK has set its own headers and before the ETag cache looks at the request.
func setCallerHeaders(req *http.Request, h http.Header) {
	for canonical, values := range h {
		req.Header.Del(canonical)
		for _, v := range values {
			req.Header.Add(canonical, v)
		}
	}
}

func validateRequestHeaders(h http.Header) error {
	seen := make(map[string]bool, len(h))
	for name, values := range h {
		canonical := http.CanonicalHeaderKey(name)
		if seen[canonical] {
			return ErrUsage("request options: header " + quoteForError(canonical) + " is given more than once, in names that differ only by case")
		}
		seen[canonical] = true
		if !isHTTPToken(name) {
			return ErrUsage("request options: header name " + quoteForError(name) + " is not a valid HTTP header name")
		}
		if ownedRequestHeaders[canonical] {
			return ErrUsage("request options: header " + canonical + " is set by the SDK and cannot be supplied per call")
		}
		if transportRequestHeaders[canonical] {
			return ErrUsage("request options: header " + canonical + " is managed by the HTTP transport (framing or routing) and cannot be set per call")
		}
		// A key is one value: an empty list would send none and still mint
		// none, and two would send two.
		if canonical == "Idempotency-Key" && len(values) != 1 {
			return ErrUsage("request options: Idempotency-Key must be given exactly one value")
		}
		for _, v := range values {
			if hasControlByte(v) {
				return ErrUsage("request options: header " + canonical + " has a value containing a control character")
			}
			// A key is 1 to 257 printable ASCII characters (README,
			// "Idempotency keys"), sent as given.
			if canonical == "Idempotency-Key" && !validIdempotencyKey(v) {
				return ErrUsage("request options: Idempotency-Key must be 1 to 257 characters, each a printable ASCII character")
			}
		}
	}
	return nil
}

// isHTTPToken reports whether s is an RFC 9110 token (the grammar of a header
// field name).
func isHTTPToken(s string) bool {
	if s == "" {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		switch {
		case c >= 'a' && c <= 'z', c >= 'A' && c <= 'Z', c >= '0' && c <= '9':
		case strings.IndexByte("!#$%&'*+-.^_`|~", c) >= 0:
		default:
			return false
		}
	}
	return true
}

// quoteForError renders a refused header name without letting control bytes
// through into an error message.
func quoteForError(s string) string {
	var b strings.Builder
	b.WriteByte('"')
	for _, r := range s {
		if r < 0x20 || r == 0x7f {
			b.WriteString("?")
		} else {
			b.WriteRune(r)
		}
	}
	b.WriteByte('"')
	return b.String()
}

// hasControlByte reports whether v holds a byte net/http refuses in a header
// value: 0x00-0x1F other than horizontal tab, or DEL.
func hasControlByte(v string) bool {
	for i := 0; i < len(v); i++ {
		if b := v[i]; (b < 0x20 && b != '\t') || b == 0x7f {
			return true
		}
	}
	return false
}
