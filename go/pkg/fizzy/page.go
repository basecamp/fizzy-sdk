package fizzy

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"strconv"
	"strings"
)

// Page is one page of a link-paginated list, as returned by a page sibling
// (BoardsService.ListPage, CardsService.ListColumnCardsPage,
// SearchService.SearchPage, ...). A page sibling sends exactly one request and
// hands back that page's items with a continuation for the page after it
// (README, "Single-page reads").
//
// A caller that reads one page at a time (a cache it revalidates, an
// infinite-scroll view, a reader that stops once it has enough) persists Next
// as a plain string and passes it back to the same page sibling later.
type Page[T any] struct {
	// Items holds this page's items, decoded exactly as the list method
	// decodes them. Never nil: an empty page is an empty slice.
	Items []T `json:"items"`

	// Next is the continuation for the page after this one: the absolute URL
	// of the response's Link rel="next" target, resolved against the URL the
	// response answered. Empty on the last page. It is opaque: pass it back
	// verbatim to the page sibling of the operation that produced it, and
	// nothing else.
	Next string `json:"next,omitempty"`

	// TotalCount is the X-Total-Count header, or nil when the response carried
	// none. Fizzy sends none today, so it is nil unless that changes.
	TotalCount *int `json:"total_count,omitempty"`
}

// HasNext reports whether a further page exists (Next is non-empty).
func (p *Page[T]) HasNext() bool {
	return p != nil && p.Next != ""
}

// nextPageURL is the one next-link resolution every Link-following path in
// this package shares: the walks (GetAllWithLimit, FollowPagination) and the
// page siblings. It parses rel="next" from linkHeader, resolves it against
// answeredURL (the URL that answered, after any redirect), and refuses a
// target off originURL's origin (the URL the read was sent to), so a walk and
// a page read cannot disagree about what the next page is. It returns "" when
// there is no next link.
//
// Callers reach it only where they are about to follow a link (or, for a page
// read, hand one out): a walk that stopped at its limit only reports what it
// has, and must not start failing on a link it never follows.
func nextPageURL(answeredURL, originURL, linkHeader string) (string, error) {
	raw := parseNextLink(linkHeader)
	if raw == "" {
		return "", nil
	}
	next := resolveURL(answeredURL, raw)
	if u, err := url.Parse(next); err != nil || !u.IsAbs() {
		// Neither URL is named: the server chose the Link, and the answered
		// URL's query can be a continuation's.
		return "", errors.New("failed to resolve the pagination Link header URL")
	}
	if !isSameOrigin(originURL, next) {
		// The origin alone, as a refused redirect names its Location: the
		// server chose the path and query, which can carry anything.
		return "", fmt.Errorf("pagination Link header points to different origin: %s", describeOrigin(next))
	}
	return next, nil
}

// linkHeader is every Link field of h joined into one list, as RFC 9110
// §5.3 allows a recipient to: a rel="next" in any field counts, not only the
// first.
func linkHeader(h http.Header) string {
	return strings.Join(h.Values("Link"), ", ")
}

// pageTotalCount parses X-Total-Count for a Page: only a non-negative
// decimal integer (surrounding whitespace trimmed) counts; anything else, or
// no header, is nil.
func pageTotalCount(h http.Header) *int {
	v := strings.TrimSpace(h.Get("X-Total-Count"))
	if v == "" || strings.TrimLeft(v, "0123456789") != "" {
		return nil
	}
	n, err := strconv.Atoi(v)
	if err != nil {
		return nil
	}
	return &n
}

// checkContinuation validates a caller-held continuation before any request
// is sent: it must be an absolute URL (scheme and host) on the configured base
// URL's origin. A persisted continuation is input whoever can write the
// caller's storage controls, so this check is what keeps credentials on the
// configured origin.
func (c *Client) checkContinuation(continuation string) error {
	u, err := url.Parse(continuation)
	if err != nil || u.Scheme == "" || u.Host == "" {
		return ErrUsage("page continuation must be an absolute URL")
	}
	if !isSameOrigin(continuation, c.cfg.BaseURL) {
		return ErrUsage("page continuation is not on the configured base URL's origin")
	}
	return nil
}

// checkPagePath refuses an absolute URL as a page sibling's path argument,
// continuation or not. The list methods accept one there unchecked; a page
// sibling reads a URL only as a continuation, where its origin and path are
// checked, so an absolute URL is never sent as a first request, nor stands in
// for the path a continuation is compared with.
func checkPagePath(path string) error {
	u, err := url.Parse(path)
	if err != nil {
		return ErrUsage("page read path is not a valid API path")
	}
	if u.Scheme != "" || u.Host != "" {
		return ErrUsage("page read path must be an API path, not a URL; pass a URL as the continuation")
	}
	return nil
}

// pathProbeKey marks a context whose request is built but not sent: doRequest
// records the URL it built into the *string the key holds and returns
// errPathProbed instead of sending it.
type pathProbeKey struct{}

// errPathProbed stops a probed request after its URL is built and before
// anything is sent, so no request, hook, token fetch or cache read happens.
var errPathProbed = errors.New("fizzy: first-request path probed, not sent")

// probedURL reports the URL to record a probed request into, when ctx is a
// probe.
func probedURL(ctx context.Context) (*string, bool) {
	probe, ok := ctx.Value(pathProbeKey{}).(*string)
	return probe, ok
}

// checkContinuationPath refuses a continuation whose path is not the path of
// the request first would send (README, "Single-page reads", step 2c), so a
// continuation saved from another list, operation or account is not read as
// this call's page. It learns that path by running first, the list method
// itself, under a probe context: the request is built by the code that builds
// real ones (the path parameters or path override, the account segment and the
// base URL's path prefix) and stopped in doRequest before it is sent. Both
// paths are compared exactly, as the URL parser reports them with their
// percent-encoding kept; queries are aside.
func checkContinuationPath(ctx context.Context, continuation string, first func(context.Context) error) error {
	var built string
	err := first(context.WithValue(ctx, pathProbeKey{}, &built))
	if !errors.Is(err, errPathProbed) {
		if err == nil {
			// first sent its request rather than going through doRequest: a
			// bug in this package, never a caller's.
			return fmt.Errorf("fizzy: page sibling's first request was sent while probing its path")
		}
		return err
	}
	want, err := url.Parse(built)
	if err != nil {
		return ErrUsage("page read path is not a valid API path")
	}
	got, err := url.Parse(continuation)
	if err != nil {
		return ErrUsage("page continuation must be an absolute URL")
	}
	if got.EscapedPath() != want.EscapedPath() {
		return ErrUsage("page continuation is for another list: its path is not the one this call's arguments build")
	}
	return nil
}

// readPage is the body of every generated page sibling. With no continuation
// it calls first, the list method itself, so the first request is the one the
// list method sends (path parameters, path and filters). With one, it
// validates the continuation (origin, then the path first would build) and
// GETs it verbatim through doRequestURL, the
// request path the walks use for every page after the first (authentication,
// headers, hooks, retry policy and error mapping). Either way exactly one
// request is sent, plus the retries a GET already gets.
func readPage[T any](
	ctx context.Context,
	c *Client,
	continuation string,
	first func(context.Context) ([]T, *Response, error),
) (*Page[T], error) {
	var items []T
	var resp *Response
	if continuation != "" {
		if err := c.checkContinuation(continuation); err != nil {
			return nil, err
		}
		if err := checkContinuationPath(ctx, continuation, func(ctx context.Context) error {
			_, _, err := first(ctx)
			return err
		}); err != nil {
			return nil, err
		}
		r, err := c.doRequestURL(ctx, http.MethodGet, continuation, nil)
		if err != nil {
			return nil, err
		}
		if err := r.UnmarshalData(&items); err != nil {
			return nil, err
		}
		resp = r
	} else {
		firstItems, r, err := first(ctx)
		if err != nil {
			return nil, err
		}
		items, resp = firstItems, r
	}
	if resp == nil {
		return nil, fmt.Errorf("page read: no response")
	}
	next, err := nextPageURL(resp.answeredURL, resp.requestURL, linkHeader(resp.Headers))
	if err != nil {
		return nil, err
	}
	if items == nil {
		items = []T{}
	}
	return &Page[T]{Items: items, Next: next, TotalCount: pageTotalCount(resp.Headers)}, nil
}
