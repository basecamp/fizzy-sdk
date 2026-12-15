package fizzy

import (
	"bytes"
	"context"
	"errors"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/basecamp/fizzy-sdk/go/pkg/generated"
)

const boardJSON = `{"id":"1","name":"Board 1","all_access":true,"created_at":"2026-01-01T00:00:00Z","url":"https://fizzy.do/999/boards/1"}`

// pageReply is one canned response of a pageServer.
type pageReply struct {
	status  int
	headers map[string]string
	body    string
}

// pageServer is an httptest server that records each request's path and
// query and answers from a queue of replies, then 500.
type pageServer struct {
	*httptest.Server
	mu       sync.Mutex
	requests []string // path?query, in order
	replies  []pageReply
}

func newPageServer(t *testing.T, replies ...pageReply) *pageServer {
	t.Helper()
	ps := &pageServer{replies: replies}
	ps.Server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		ps.mu.Lock()
		ps.requests = append(ps.requests, r.URL.RequestURI())
		idx := len(ps.requests) - 1
		ps.mu.Unlock()
		if idx >= len(ps.replies) {
			w.WriteHeader(http.StatusInternalServerError)
			return
		}
		reply := ps.replies[idx]
		w.Header().Set("Content-Type", "application/json")
		for k, v := range reply.headers {
			w.Header().Set(k, v)
		}
		status := reply.status
		if status == 0 {
			status = http.StatusOK
		}
		w.WriteHeader(status)
		_, _ = w.Write([]byte(reply.body))
	}))
	t.Cleanup(ps.Close)
	return ps
}

func (ps *pageServer) recorded() []string {
	ps.mu.Lock()
	defer ps.mu.Unlock()
	return append([]string(nil), ps.requests...)
}

func pageClient(baseURL string) *AccountClient {
	return NewClient(&Config{BaseURL: baseURL}, &StaticTokenProvider{Token: "test"},
		WithMaxRetries(3), WithBaseDelay(time.Millisecond), WithMaxJitter(time.Millisecond)).
		ForAccount("999")
}

func assertRequests(t *testing.T, ps *pageServer, want ...string) {
	t.Helper()
	got := ps.recorded()
	if len(got) != len(want) {
		t.Fatalf("requests = %q, want %q", got, want)
	}
	for i := range want {
		if got[i] != want[i] {
			t.Fatalf("request %d = %q, want %q", i, got[i], want[i])
		}
	}
}

func assertUsage(t *testing.T, err error) {
	t.Helper()
	var sdkErr *Error
	if !errors.As(err, &sdkErr) || sdkErr.Code != CodeUsage {
		t.Fatalf("expected a usage *Error, got %T: %v", err, err)
	}
}

func TestListPageReadsOnePage(t *testing.T) {
	ps := newPageServer(t,
		pageReply{headers: map[string]string{"Link": `</999/boards.json?page=2>; rel="next"`}, body: "[" + boardJSON + "," + boardJSON + "]"},
		pageReply{body: "[" + boardJSON + "]"},
	)
	page, err := pageClient(ps.URL).Boards().ListPage(context.Background(), "", "")
	if err != nil {
		t.Fatalf("ListPage: %v", err)
	}
	if len(page.Items) != 2 || page.Items[0].Name != "Board 1" {
		t.Errorf("items = %+v, want two boards", page.Items)
	}
	if want := ps.URL + "/999/boards.json?page=2"; page.Next != want {
		t.Errorf("Next = %q, want %q", page.Next, want)
	}
	if !page.HasNext() {
		t.Error("HasNext = false, want true")
	}
	if page.TotalCount != nil {
		t.Errorf("TotalCount = %d, want nil", *page.TotalCount)
	}
	assertRequests(t, ps, "/999/boards.json")
}

func TestListPageReportsTotalCount(t *testing.T) {
	ps := newPageServer(t, pageReply{headers: map[string]string{"X-Total-Count": "42"}, body: "[" + boardJSON + "]"})
	page, err := pageClient(ps.URL).Boards().ListPage(context.Background(), "", "")
	if err != nil {
		t.Fatalf("ListPage: %v", err)
	}
	if page.TotalCount == nil || *page.TotalCount != 42 {
		t.Fatalf("TotalCount = %v, want 42", page.TotalCount)
	}
}

func TestPageTotalCountParsing(t *testing.T) {
	for _, tc := range []struct {
		header string
		want   int
		ok     bool
	}{
		{"42", 42, true},
		{" 7 ", 7, true},
		{"0", 0, true},
		{"", 0, false},
		{"-1", 0, false},
		{"+5", 0, false},
		{"4.2", 0, false},
		{"abc", 0, false},
		{"99999999999999999999999", 0, false},
	} {
		h := http.Header{}
		if tc.header != "" {
			h.Set("X-Total-Count", tc.header)
		}
		got := pageTotalCount(h)
		switch {
		case !tc.ok && got != nil:
			t.Errorf("X-Total-Count %q = %d, want nil", tc.header, *got)
		case tc.ok && (got == nil || *got != tc.want):
			t.Errorf("X-Total-Count %q = %v, want %d", tc.header, got, tc.want)
		}
	}
}

func TestListPageLastPage(t *testing.T) {
	ps := newPageServer(t, pageReply{body: "[]"})
	page, err := pageClient(ps.URL).Boards().ListPage(context.Background(), "", "")
	if err != nil {
		t.Fatalf("ListPage: %v", err)
	}
	if page.Next != "" || page.HasNext() {
		t.Errorf("Next = %q, HasNext = %v; want none", page.Next, page.HasNext())
	}
	if page.Items == nil || len(page.Items) != 0 {
		t.Errorf("Items = %#v, want an empty non-nil slice", page.Items)
	}
	assertRequests(t, ps, "/999/boards.json")
}

func TestListPageFollowsContinuationWithOneRequest(t *testing.T) {
	ps := newPageServer(t,
		pageReply{headers: map[string]string{"Link": `</999/boards.json?page=3>; rel="next"`}, body: "[" + boardJSON + "]"},
	)
	continuation := ps.URL + "/999/boards.json?page=2"
	// The path argument's query is ignored when a continuation is set: the
	// continuation's own query is sent.
	page, err := pageClient(ps.URL).Boards().ListPage(context.Background(), "/boards.json?ignored=1", continuation)
	if err != nil {
		t.Fatalf("ListPage: %v", err)
	}
	assertRequests(t, ps, "/999/boards.json?page=2")
	if want := ps.URL + "/999/boards.json?page=3"; page.Next != want {
		t.Errorf("Next = %q, want %q", page.Next, want)
	}
}

func TestListPageEmptyContinuationReadsFirstPage(t *testing.T) {
	ps := newPageServer(t, pageReply{
		headers: map[string]string{"Link": `</999/boards/b1/columns/c1/cards.json?page=2>; rel="next"`},
		body:    "[]",
	})
	page, err := pageClient(ps.URL).Cards().ListColumnCardsPage(context.Background(), "b1", "c1", "", "")
	if err != nil {
		t.Fatalf("ListColumnCardsPage: %v", err)
	}
	assertRequests(t, ps, "/999/boards/b1/columns/c1/cards.json")
	if want := ps.URL + "/999/boards/b1/columns/c1/cards.json?page=2"; page.Next != want {
		t.Errorf("Next = %q, want %q", page.Next, want)
	}
}

func TestSearchPageSendsItsQuery(t *testing.T) {
	ps := newPageServer(t, pageReply{body: "[]"})
	q := "a b"
	if _, err := pageClient(ps.URL).Search().SearchPage(context.Background(), &q, ""); err != nil {
		t.Fatalf("SearchPage: %v", err)
	}
	assertRequests(t, ps, "/999/search.json?q=a+b")
}

func TestListPageRefusesCrossOriginLink(t *testing.T) {
	ps := newPageServer(t, pageReply{
		headers: map[string]string{"Link": `<https://evil.example.com/999/boards.json?page=2>; rel="next"`},
		body:    "[" + boardJSON + "]",
	})
	page, err := pageClient(ps.URL).Boards().ListPage(context.Background(), "", "")
	if err == nil || !strings.Contains(err.Error(), "pagination Link header points to different origin") {
		t.Fatalf("expected the walk's cross-origin Link error, got page=%+v err=%v", page, err)
	}
	assertRequests(t, ps, "/999/boards.json")
}

// A refused Link names its origin and nothing past it: the server chose the
// URL, and its path or query can carry anything. Unit-level, nextPageURL's
// other refusal (a Link that cannot resolve) names neither URL either.
func TestRefusedLinkNamesOnlyItsOrigin(t *testing.T) {
	const api = "https://fizzy.example/999/boards.json?secret=answered-query-marker"
	for name, link := range map[string]string{
		"cross origin": `<https://evil.example.com/link-path-marker/boards.json?cursor=link-query-marker#link-fragment-marker>; rel="next"`,
		"downgrade":    `<http://fizzy.example/link-path-marker/boards.json?cursor=link-query-marker>; rel="next"`,
		"unresolvable": `<http://[::1/link-path-marker?cursor=link-query-marker>; rel="next"`,
	} {
		t.Run(name, func(t *testing.T) {
			_, err := nextPageURL(api, api, link)
			if err == nil {
				t.Fatal("expected the Link to be refused")
			}
			for _, marker := range []string{"link-path-marker", "link-query-marker", "link-fragment-marker", "answered-query-marker", "/999/boards"} {
				if strings.Contains(err.Error(), marker) {
					t.Errorf("the refusal renders %q: %v", marker, err)
				}
			}
			if name == "cross origin" && !strings.Contains(err.Error(), "https://evil.example.com") {
				t.Errorf("the refusal should name the Link's origin: %v", err)
			}
		})
	}
}

func TestListPageRefusesBadContinuationsBeforeAnyRequest(t *testing.T) {
	ps := newPageServer(t, pageReply{body: "[]"})
	foreign := newPageServer(t, pageReply{body: "[]"})
	for name, continuation := range map[string]string{
		"cross-origin": foreign.URL + "/999/boards.json?page=2",
		"other host":   "https://evil.example.com/999/boards.json?page=2",
		"relative":     "/999/boards.json?page=2",
		"no scheme":    "//" + strings.TrimPrefix(ps.URL, "http://") + "/999/boards.json?page=2",
	} {
		t.Run(name, func(t *testing.T) {
			_, err := pageClient(ps.URL).Boards().ListPage(context.Background(), "", continuation)
			assertUsage(t, err)
			assertRequests(t, ps)
			assertRequests(t, foreign)
		})
	}
}

func TestListPageRefusesAbsolutePath(t *testing.T) {
	ps := newPageServer(t, pageReply{body: "[]"})
	_, err := pageClient(ps.URL).Boards().ListPage(context.Background(), "https://evil.example.com/999/boards.json", "")
	assertUsage(t, err)
	assertRequests(t, ps)
}

func TestListPageResolvesNextAgainstRedirectTarget(t *testing.T) {
	var mu sync.Mutex
	var requests []string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		requests = append(requests, r.URL.RequestURI())
		mu.Unlock()
		if r.URL.Path == "/999/boards.json" {
			http.Redirect(w, r, "/999/archive/boards.json", http.StatusFound)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("Link", `<boards.json?page=2>; rel="next"`)
		_, _ = w.Write([]byte("[]"))
	}))
	defer server.Close()

	page, err := pageClient(server.URL).Boards().ListPage(context.Background(), "", "")
	if err != nil {
		t.Fatalf("ListPage: %v", err)
	}
	if want := server.URL + "/999/archive/boards.json?page=2"; page.Next != want {
		t.Errorf("Next = %q, want %q", page.Next, want)
	}
	if len(requests) != 2 || requests[1] != "/999/archive/boards.json" {
		t.Errorf("requests = %q, want the read and its redirect", requests)
	}
}

// A redirect to another origin is refused before anything is sent there
// (#266), so that origin never answers with a next link to hand out.
func TestListPageRefusesCrossOriginRedirect(t *testing.T) {
	other := newPageServer(t, pageReply{
		headers: map[string]string{"Link": `<boards.json?page=2>; rel="next"`},
		body:    "[]",
	})
	var mu sync.Mutex
	var requests []string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		requests = append(requests, r.URL.RequestURI())
		mu.Unlock()
		http.Redirect(w, r, other.URL+"/999/boards.json", http.StatusFound)
	}))
	defer server.Close()

	_, err := pageClient(server.URL).Boards().ListPage(context.Background(), "", "")
	if err == nil || !strings.Contains(err.Error(), "redirect off the Fizzy origin") {
		t.Fatalf("expected the cross-origin redirect refusal, got %v", err)
	}
	if len(requests) != 1 || requests[0] != "/999/boards.json" {
		t.Errorf("requests = %q, want one", requests)
	}
	assertRequests(t, other)
}

func TestListPageContinuationGetsGETRetries(t *testing.T) {
	ps := newPageServer(t,
		pageReply{status: http.StatusServiceUnavailable, body: "{}"},
		pageReply{body: "[" + boardJSON + "]"},
	)
	continuation := ps.URL + "/999/boards.json?page=2"
	page, err := pageClient(ps.URL).Boards().ListPage(context.Background(), "", continuation)
	if err != nil {
		t.Fatalf("ListPage: %v", err)
	}
	if len(page.Items) != 1 {
		t.Errorf("items = %d, want 1", len(page.Items))
	}
	assertRequests(t, ps, "/999/boards.json?page=2", "/999/boards.json?page=2")
}

func TestPageHasNextOnNil(t *testing.T) {
	var page *Page[generated.Board]
	if page.HasNext() {
		t.Error("nil page HasNext = true")
	}
}

// The walks share nextPageURL with the page siblings: they follow the same
// next link and refuse the same cross-origin one.
func TestWalksShareNextLinkResolution(t *testing.T) {
	t.Run("GetAll follows a relative link", func(t *testing.T) {
		ps := newPageServer(t,
			pageReply{headers: map[string]string{"Link": `<boards.json?page=2>; rel="next"`}, body: "[" + boardJSON + "]"},
			pageReply{body: "[" + boardJSON + "]"},
		)
		items, err := pageClient(ps.URL).GetAll(context.Background(), "/boards.json")
		if err != nil || len(items) != 2 {
			t.Fatalf("GetAll = %d items, %v", len(items), err)
		}
		assertRequests(t, ps, "/999/boards.json", "/999/boards.json?page=2")
	})
	t.Run("GetAll refuses a cross-origin link", func(t *testing.T) {
		ps := newPageServer(t, pageReply{
			headers: map[string]string{"Link": `<https://evil.example.com/999/boards.json?page=2>; rel="next"`},
			body:    "[" + boardJSON + "]",
		})
		_, err := pageClient(ps.URL).GetAll(context.Background(), "/boards.json")
		if err == nil || !strings.Contains(err.Error(), "pagination Link header points to different origin") {
			t.Fatalf("expected a cross-origin error, got %v", err)
		}
		assertRequests(t, ps, "/999/boards.json")
	})
	t.Run("FollowPagination refuses a cross-origin link, but not past its limit", func(t *testing.T) {
		ps := newPageServer(t, pageReply{
			headers: map[string]string{"Link": `<https://evil.example.com/999/boards.json?page=2>; rel="next"`},
			body:    "[" + boardJSON + "]",
		})
		account := pageClient(ps.URL)
		_, resp, err := account.Boards().List(context.Background(), "")
		if err != nil {
			t.Fatalf("List: %v", err)
		}
		httpResp := &http.Response{Header: resp.Headers, Request: &http.Request{}}
		httpResp.Request.URL = mustParseURL(t, ps.URL+"/999/boards.json")
		if _, err := account.parent.FollowPagination(context.Background(), httpResp, 1, 0); err == nil ||
			!strings.Contains(err.Error(), "pagination Link header points to different origin") {
			t.Fatalf("expected a cross-origin error, got %v", err)
		}
		if items, err := account.parent.FollowPagination(context.Background(), httpResp, 1, 1); err != nil || items != nil {
			t.Fatalf("limit already reached: got %v, %v; want nothing", items, err)
		}
		assertRequests(t, ps, "/999/boards.json")
	})
}

// A redirect off the configured origin must not let that origin's Link be
// followed. The client refuses the redirect itself (#266), so GetAll never
// reaches that origin; FollowPagination, handed a response a redirect already
// answered, holds every page to the origin the walk started on (the configured
// base URL), not to the URL that answered after the redirect.
func TestWalksRefuseNextLinkAfterCrossOriginRedirect(t *testing.T) {
	newRedirect := func(t *testing.T, to string) *httptest.Server {
		t.Helper()
		s := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			http.Redirect(w, r, to+r.URL.RequestURI(), http.StatusFound)
		}))
		t.Cleanup(s.Close)
		return s
	}
	t.Run("GetAll", func(t *testing.T) {
		other := newPageServer(t, pageReply{
			headers: map[string]string{"Link": `<boards.json?page=2>; rel="next"`},
			body:    "[" + boardJSON + "]",
		})
		server := newRedirect(t, other.URL)
		_, err := pageClient(server.URL).GetAll(context.Background(), "/boards.json")
		if err == nil || !strings.Contains(err.Error(), "redirect off the Fizzy origin") {
			t.Fatalf("expected the cross-origin redirect refusal, got %v", err)
		}
		assertRequests(t, other)
	})
	t.Run("FollowPagination", func(t *testing.T) {
		other := newPageServer(t,
			pageReply{
				headers: map[string]string{"Link": `<boards.json?page=2>; rel="next"`},
				body:    "[" + boardJSON + "]",
			},
			pageReply{body: "[" + boardJSON + "]"},
		)
		server := newRedirect(t, other.URL)
		// A real redirected response: Request.URL is the redirected request's.
		req, err := http.NewRequestWithContext(context.Background(), http.MethodGet, server.URL+"/999/boards.json", nil)
		if err != nil {
			t.Fatalf("request: %v", err)
		}
		httpResp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatalf("GET: %v", err)
		}
		_ = httpResp.Body.Close()
		if got := httpResp.Request.URL.String(); !strings.HasPrefix(got, other.URL) {
			t.Fatalf("Request.URL = %q, want the redirect target", got)
		}
		account := pageClient(server.URL)
		items, err := account.parent.FollowPagination(context.Background(), httpResp, 1, 0)
		if err == nil || !strings.Contains(err.Error(), "pagination Link header points to different origin") {
			t.Fatalf("expected the cross-origin Link error, got %d items, %v", len(items), err)
		}
		assertRequests(t, other, "/999/boards.json")
	})
}

func mustParseURL(t *testing.T, raw string) *url.URL {
	t.Helper()
	u, err := url.Parse(raw)
	if err != nil {
		t.Fatalf("parse %q: %v", raw, err)
	}
	return u
}

// --- 304 revalidation keeps the page headers ---

// cachedPageClient is pageClient with an ETag cache in a temp dir.
func cachedPageClient(t *testing.T, baseURL string) *AccountClient {
	t.Helper()
	return NewClient(&Config{BaseURL: baseURL}, &StaticTokenProvider{Token: "test"},
		WithCache(NewCache(t.TempDir())),
		WithMaxRetries(1), WithBaseDelay(time.Millisecond), WithMaxJitter(time.Millisecond)).
		ForAccount("999")
}

// ifNoneMatchServer answers from replies like pageServer and records each
// request's If-None-Match.
func ifNoneMatchServer(t *testing.T, replies ...pageReply) (*httptest.Server, *[]string) {
	t.Helper()
	var mu sync.Mutex
	var seen []string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		seen = append(seen, r.Header.Get("If-None-Match"))
		idx := len(seen) - 1
		mu.Unlock()
		if idx >= len(replies) {
			w.WriteHeader(http.StatusInternalServerError)
			return
		}
		reply := replies[idx]
		for k, v := range reply.headers {
			w.Header()[k] = []string{v} // raw name: exercise case-insensitivity
		}
		status := reply.status
		if status == 0 {
			status = http.StatusOK
		}
		w.WriteHeader(status)
		_, _ = w.Write([]byte(reply.body))
	}))
	t.Cleanup(srv.Close)
	return srv, &seen
}

func readCachedPage(t *testing.T, client *AccountClient) *Page[generated.Board] {
	t.Helper()
	page, err := client.Boards().ListPage(context.Background(), "", "")
	if err != nil {
		t.Fatalf("ListPage: %v", err)
	}
	if len(page.Items) != 1 || page.Items[0].Name != "Board 1" {
		t.Fatalf("items = %+v, want the cached board", page.Items)
	}
	return page
}

func TestCachedPageRestoresHeadersOn304(t *testing.T) {
	srv, seen := ifNoneMatchServer(t,
		pageReply{headers: map[string]string{"ETag": `"v1"`, "Link": `</999/boards.json?page=2>; rel="next"`, "X-Total-Count": "7"}, body: "[" + boardJSON + "]"},
		pageReply{status: http.StatusNotModified},
	)
	client := cachedPageClient(t, srv.URL)
	readCachedPage(t, client)
	page := readCachedPage(t, client)

	if want := srv.URL + "/999/boards.json?page=2"; page.Next != want {
		t.Errorf("Next = %q, want %q", page.Next, want)
	}
	if page.TotalCount == nil || *page.TotalCount != 7 {
		t.Errorf("TotalCount = %v, want 7", page.TotalCount)
	}
	if got := (*seen)[1]; got != `"v1"` {
		t.Errorf("If-None-Match = %q, want %q", got, `"v1"`)
	}
}

func TestCachedPage304OwnHeadersWin(t *testing.T) {
	srv, _ := ifNoneMatchServer(t,
		pageReply{headers: map[string]string{"ETag": `"v1"`, "Link": `</999/boards.json?page=2>; rel="next"`, "X-Total-Count": "7"}, body: "[" + boardJSON + "]"},
		pageReply{status: http.StatusNotModified, headers: map[string]string{"link": `</999/boards.json?page=3>; rel="next"`, "x-total-count": "9"}},
	)
	client := cachedPageClient(t, srv.URL)
	readCachedPage(t, client)
	page := readCachedPage(t, client)

	if want := srv.URL + "/999/boards.json?page=3"; page.Next != want {
		t.Errorf("Next = %q, want %q", page.Next, want)
	}
	if page.TotalCount == nil || *page.TotalCount != 9 {
		t.Errorf("TotalCount = %v, want 9", page.TotalCount)
	}
}

func TestCachedPage304StoresLatestContinuation(t *testing.T) {
	srv, seen := ifNoneMatchServer(t,
		pageReply{headers: map[string]string{"ETag": `"v1"`, "Link": `</999/boards.json?page=2>; rel="next"`}, body: "[" + boardJSON + "]"},
		pageReply{status: http.StatusNotModified, headers: map[string]string{"ETag": `"v2"`, "Link": `</999/boards.json?page=3>; rel="next"`}},
		pageReply{status: http.StatusNotModified},
	)
	client := cachedPageClient(t, srv.URL)
	readCachedPage(t, client)
	readCachedPage(t, client)
	page := readCachedPage(t, client)

	if want := srv.URL + "/999/boards.json?page=3"; page.Next != want {
		t.Errorf("Next = %q, want %q", page.Next, want)
	}
	if got := (*seen)[2]; got != `"v2"` {
		t.Errorf("third If-None-Match = %q, want the 304's ETag %q", got, `"v2"`)
	}
}

// interleavedRevalidation holds the race a 304 write-back must not lose:
// request A revalidates v1, and while its 304 is in flight request B stores a
// newer response. The server answers A only after B's read has returned.
// A must answer from the entry it revalidated (v1's body and page headers,
// merged with its own 304), and must not store that merge over B's entry; the
// next read then revalidates B's.
func interleavedRevalidation(t *testing.T, bReply pageReply, wantCBody, wantCNext string) {
	t.Helper()
	var client *AccountClient
	var mu sync.Mutex
	var seen []string
	var bErr error
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		seen = append(seen, r.Header.Get("If-None-Match"))
		idx := len(seen) - 1
		mu.Unlock()
		switch idx {
		case 0:
			w.Header().Set("ETag", `"v1"`)
			w.Header().Set("Link", `</999/boards.json?page=2>; rel="next"`)
			w.Header().Set("X-Total-Count", "7")
			_, _ = w.Write([]byte("[" + boardJSON + "]"))
		case 1: // A: B's whole read lands before A's 304 is answered
			_, bErr = client.Boards().ListPage(r.Context(), "", "")
			w.Header().Set("X-Total-Count", "8")
			w.WriteHeader(http.StatusNotModified)
		case 2: // B
			for k, v := range bReply.headers {
				w.Header().Set(k, v)
			}
			_, _ = w.Write([]byte(bReply.body))
		case 3: // C
			w.WriteHeader(http.StatusNotModified)
		default:
			w.WriteHeader(http.StatusInternalServerError)
		}
	}))
	t.Cleanup(srv.Close)
	client = cachedPageClient(t, srv.URL)

	readCachedPage(t, client)
	a := readCachedPage(t, client) // A: Board 1, v1's body
	if bErr != nil {
		t.Fatalf("B: %v", bErr)
	}
	if want := srv.URL + "/999/boards.json?page=2"; a.Next != want {
		t.Errorf("A.Next = %q, want v1's %q", a.Next, want)
	}
	if a.TotalCount == nil || *a.TotalCount != 8 {
		t.Errorf("A.TotalCount = %v, want the 304's own 8", a.TotalCount)
	}

	c, err := client.Boards().ListPage(context.Background(), "", "")
	if err != nil {
		t.Fatalf("C: %v", err)
	}
	if got := seen[3]; got != bReply.headers["ETag"] {
		t.Errorf("C's If-None-Match = %q, want B's %q", got, bReply.headers["ETag"])
	}
	if len(c.Items) != 1 || c.Items[0].Name != wantCBody {
		t.Errorf("C items = %+v, want %s from B's entry", c.Items, wantCBody)
	}
	if want := srv.URL + wantCNext; c.Next != want {
		t.Errorf("C.Next = %q, want B's %q", c.Next, want)
	}
	if c.TotalCount == nil || *c.TotalCount != 9 {
		t.Errorf("C.TotalCount = %v, want B's 9", c.TotalCount)
	}
}

func TestCachedPage304KeepsANewerEntryStoredMeanwhile(t *testing.T) {
	board2 := strings.ReplaceAll(strings.ReplaceAll(boardJSON, `"1"`, `"2"`), "Board 1", "Board 2")
	interleavedRevalidation(t, pageReply{
		headers: map[string]string{"ETag": `"v2"`, "Link": `</999/boards.json?page=5>; rel="next"`, "X-Total-Count": "9"},
		body:    "[" + board2 + "]",
	}, "Board 2", "/999/boards.json?page=5")
}

func TestCachedPage304KeepsANewerEntryUnderTheSameETag(t *testing.T) {
	interleavedRevalidation(t, pageReply{
		headers: map[string]string{"ETag": `"v1"`, "Link": `</999/boards.json?page=5>; rel="next"`, "X-Total-Count": "9"},
		body:    "[" + boardJSON + "]",
	}, "Board 1", "/999/boards.json?page=5")
}

// --- step 2c: a continuation is scoped to its call's path ---

func TestPageRefusesContinuationForAnotherPathBeforeAnyRequest(t *testing.T) {
	ps := newPageServer(t, pageReply{body: "[]"})
	ctx := context.Background()
	for name, read := range map[string]func(*AccountClient) error{
		"another column": func(c *AccountClient) error {
			_, err := c.Cards().ListColumnCardsPage(ctx, "b1", "c1", "", ps.URL+"/999/boards/b1/columns/c2/cards.json?page=2")
			return err
		},
		"another board": func(c *AccountClient) error {
			_, err := c.Cards().ListColumnCardsPage(ctx, "b1", "c1", "", ps.URL+"/999/boards/b2/columns/c1/cards.json?page=2")
			return err
		},
		"another operation": func(c *AccountClient) error {
			_, err := c.Boards().ListPage(ctx, "", ps.URL+"/999/cards.json?page=2")
			return err
		},
		"another account": func(c *AccountClient) error {
			_, err := c.Boards().ListPage(ctx, "", ps.URL+"/1000/boards.json?page=2")
			return err
		},
		"no account": func(c *AccountClient) error {
			_, err := c.Boards().ListPage(ctx, "", ps.URL+"/boards.json?page=2")
			return err
		},
		"another path override": func(c *AccountClient) error {
			_, err := c.Boards().ListPage(ctx, "/boards/archive.json", ps.URL+"/999/boards.json?page=2")
			return err
		},
		"search, another operation": func(c *AccountClient) error {
			_, err := c.Search().SearchPage(ctx, nil, ps.URL+"/999/boards.json?q=bug&page=2")
			return err
		},
		"encoded differently": func(c *AccountClient) error {
			_, err := c.Boards().ListPage(ctx, "", ps.URL+"/999/boards%2Ejson?page=2")
			return err
		},
	} {
		t.Run(name, func(t *testing.T) {
			assertUsage(t, read(pageClient(ps.URL)))
			assertRequests(t, ps)
		})
	}
}

func TestPageRefusesAbsolutePathWithContinuation(t *testing.T) {
	ps := newPageServer(t, pageReply{body: "[]"})
	// An absolute URL override is refused continuation or not, so it never
	// stands in for the path the continuation is compared with.
	_, err := pageClient(ps.URL).Boards().ListPage(context.Background(), ps.URL+"/999/boards.json", ps.URL+"/999/boards.json?page=2")
	assertUsage(t, err)
	assertRequests(t, ps)
}

func TestPageFollowsContinuationOnItsOwnPath(t *testing.T) {
	ps := newPageServer(t, pageReply{body: "[]"}, pageReply{body: "[" + boardJSON + "]"})
	ctx := context.Background()
	client := pageClient(ps.URL)
	if _, err := client.Cards().ListColumnCardsPage(ctx, "b1", "c1", "", ps.URL+"/999/boards/b1/columns/c1/cards.json?page=3"); err != nil {
		t.Fatalf("ListColumnCardsPage: %v", err)
	}
	// A path override is the path the continuation must name, query aside.
	if _, err := client.Boards().ListPage(ctx, "/boards/archive.json?x=1", ps.URL+"/999/boards/archive.json?page=2"); err != nil {
		t.Fatalf("ListPage: %v", err)
	}
	assertRequests(t, ps, "/999/boards/b1/columns/c1/cards.json?page=3", "/999/boards/archive.json?page=2")
}

func TestSearchPageResumesWithoutQ(t *testing.T) {
	ps := newPageServer(t, pageReply{body: "[]"})
	if _, err := pageClient(ps.URL).Search().SearchPage(context.Background(), nil, ps.URL+"/999/search.json?q=bug&page=2"); err != nil {
		t.Fatalf("SearchPage: %v", err)
	}
	assertRequests(t, ps, "/999/search.json?q=bug&page=2")
}

func TestSearchPageWithoutQOrContinuationIsUsage(t *testing.T) {
	ps := newPageServer(t, pageReply{body: "[]"})
	_, err := pageClient(ps.URL).Search().SearchPage(context.Background(), nil, "")
	assertUsage(t, err)
	assertRequests(t, ps)
}

// A base URL with a path prefix, with or without a trailing slash, builds
// the same request path the server's next link names, so the page read
// follows its own continuation.
func TestPageFollowsOwnContinuationUnderBaseURLPrefix(t *testing.T) {
	for name, suffix := range map[string]string{
		"no prefix, trailing slash": "/",
		"prefix":                    "/api",
		"prefix, trailing slash":    "/api/",
	} {
		t.Run(name, func(t *testing.T) {
			prefix := strings.TrimSuffix(suffix, "/")
			ps := newPageServer(t,
				pageReply{headers: map[string]string{"Link": "<" + prefix + "/999/boards/b1/columns/c1/cards.json?page=2>; rel=\"next\""}, body: "[]"},
				pageReply{body: "[]"},
			)
			client := pageClient(ps.URL + suffix)
			ctx := context.Background()
			first, err := client.Cards().ListColumnCardsPage(ctx, "b1", "c1", "", "")
			if err != nil {
				t.Fatalf("first page: %v", err)
			}
			if _, err := client.Cards().ListColumnCardsPage(ctx, "b1", "c1", "", first.Next); err != nil {
				t.Fatalf("continuation %q: %v", first.Next, err)
			}
			assertRequests(t, ps, prefix+"/999/boards/b1/columns/c1/cards.json", prefix+"/999/boards/b1/columns/c1/cards.json?page=2")
		})
	}
}

// The path probe builds the request and stops it before authentication, so a
// refused continuation fetches no token and fires no request hook.
func TestPageRefusalFetchesNoToken(t *testing.T) {
	ps := newPageServer(t, pageReply{body: "[]"})
	tokens := &countingTokenProvider{}
	client := NewClient(&Config{BaseURL: ps.URL}, tokens).ForAccount("999")
	_, err := client.Boards().ListPage(context.Background(), "", ps.URL+"/999/cards.json")
	assertUsage(t, err)
	if tokens.calls != 0 {
		t.Errorf("token fetched %d times, want 0", tokens.calls)
	}
	assertRequests(t, ps)
}

type countingTokenProvider struct{ calls int }

func (p *countingTokenProvider) AccessToken(context.Context) (string, error) {
	p.calls++
	return "test", nil
}

// --- Link split across header fields ---

// Every Link field counts: a rel="next" in the second is followed by a page
// read and by the walks.
func TestNextLinkInSecondLinkField(t *testing.T) {
	var mu sync.Mutex
	var requests []string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		requests = append(requests, r.URL.RequestURI())
		mu.Unlock()
		w.Header().Set("Content-Type", "application/json")
		if r.URL.Query().Get("page") == "" {
			w.Header().Add("Link", `</999/boards.json?page=0>; rel="prev"`)
			w.Header().Add("Link", `</999/boards.json?page=2>; rel="next"`)
		}
		_, _ = w.Write([]byte("[" + boardJSON + "]"))
	}))
	t.Cleanup(srv.Close)
	client := pageClient(srv.URL)

	page, err := client.Boards().ListPage(context.Background(), "", "")
	if err != nil {
		t.Fatalf("ListPage: %v", err)
	}
	if want := srv.URL + "/999/boards.json?page=2"; page.Next != want {
		t.Errorf("Next = %q, want %q", page.Next, want)
	}

	items, err := client.GetAll(context.Background(), "/boards.json")
	if err != nil {
		t.Fatalf("GetAll: %v", err)
	}
	if len(items) != 2 {
		t.Errorf("GetAll items = %d, want 2 (the walk must follow the second Link field)", len(items))
	}

	req, err := http.NewRequestWithContext(context.Background(), http.MethodGet, srv.URL+"/999/boards.json", nil)
	if err != nil {
		t.Fatalf("request: %v", err)
	}
	httpResp, err := client.parent.httpClient.Do(req)
	if err != nil {
		t.Fatalf("GET: %v", err)
	}
	_ = httpResp.Body.Close()
	rest, err := client.parent.FollowPagination(context.Background(), httpResp, 1, 0)
	if err != nil {
		t.Fatalf("FollowPagination: %v", err)
	}
	if len(rest) != 1 {
		t.Errorf("FollowPagination items = %d, want 1", len(rest))
	}
}

// --- the debug log keeps a continuation's query out ---

func TestDebugLogOmitsContinuationQuery(t *testing.T) {
	ps := newPageServer(t, pageReply{body: "[]"})
	var buf bytes.Buffer
	logger := slog.New(slog.NewTextHandler(&buf, &slog.HandlerOptions{Level: slog.LevelDebug}))
	client := NewClient(&Config{BaseURL: ps.URL}, &StaticTokenProvider{Token: "test"}, WithLogger(logger)).ForAccount("999")
	if _, err := client.Boards().ListPage(context.Background(), "", ps.URL+"/999/boards.json?page=2&token=s3cret"); err != nil {
		t.Fatalf("ListPage: %v", err)
	}
	assertRequests(t, ps, "/999/boards.json?page=2&token=s3cret")
	out := buf.String()
	if !strings.Contains(out, "http request") || !strings.Contains(out, ps.URL+"/*/boards.json") || strings.Contains(out, "/999/") {
		t.Fatalf("expected the request logged with its route, got:\n%s", out)
	}
	if strings.Contains(out, "s3cret") || strings.Contains(out, "page=2") {
		t.Errorf("debug log carries the continuation's query:\n%s", out)
	}
}

// --- SlogHooks keep a continuation's query out of the log ---

func TestSlogHooksOmitContinuationQuery(t *testing.T) {
	ps := newPageServer(t,
		pageReply{status: http.StatusServiceUnavailable, body: "{}"},
		pageReply{body: "[" + boardJSON + "]"},
	)
	var buf bytes.Buffer
	logger := slog.New(slog.NewTextHandler(&buf, &slog.HandlerOptions{Level: slog.LevelDebug}))
	client := NewClient(&Config{BaseURL: ps.URL}, &StaticTokenProvider{Token: "test"},
		WithHooks(NewSlogHooks(logger)),
		WithMaxRetries(3), WithBaseDelay(time.Millisecond), WithMaxJitter(time.Millisecond)).
		ForAccount("999")
	if _, err := client.Boards().ListPage(context.Background(), "", ps.URL+"/999/boards.json?page=2&token=s3cret#frag"); err != nil {
		t.Fatalf("ListPage: %v", err)
	}
	assertRequests(t, ps, "/999/boards.json?page=2&token=s3cret", "/999/boards.json?page=2&token=s3cret")
	out := buf.String()
	for _, msg := range []string{"fizzy request start", "fizzy request retry", "fizzy request complete", "/*/boards.json"} {
		if !strings.Contains(out, msg) {
			t.Fatalf("expected %q in the log, got:\n%s", msg, out)
		}
	}
	if strings.Contains(out, "s3cret") || strings.Contains(out, "page=2") || strings.Contains(out, "frag") {
		t.Errorf("SlogHooks log carries the continuation's query:\n%s", out)
	}
}

// failOnceTransport fails its first round trip with a *url.Error naming the
// request's whole URL, as a custom RoundTripper may, then defers to inner.
type failOnceTransport struct {
	inner  http.RoundTripper
	failed atomic.Bool
}

func (f *failOnceTransport) RoundTrip(req *http.Request) (*http.Response, error) {
	if f.failed.CompareAndSwap(false, true) {
		return nil, &url.Error{Op: "Get", URL: req.URL.String(), Err: errors.New("boom")}
	}
	return f.inner.RoundTrip(req)
}

// A custom transport's *url.Error carries the continuation's query in its URL;
// SlogHooks logs that error's type, not its text.
func TestSlogHooksOmitContinuationQueryFromTransportErrors(t *testing.T) {
	ps := newPageServer(t, pageReply{body: "[" + boardJSON + "]"})
	var buf bytes.Buffer
	logger := slog.New(slog.NewTextHandler(&buf, &slog.HandlerOptions{Level: slog.LevelDebug}))
	client := NewClient(&Config{BaseURL: ps.URL}, &StaticTokenProvider{Token: "test"},
		WithHooks(NewSlogHooks(logger)),
		WithTransport(&failOnceTransport{inner: http.DefaultTransport}),
		WithMaxRetries(3), WithBaseDelay(time.Millisecond), WithMaxJitter(time.Millisecond)).
		ForAccount("999")
	if _, err := client.Boards().ListPage(context.Background(), "", ps.URL+"/999/boards.json?page=2&token=s3cret"); err != nil {
		t.Fatalf("ListPage: %v", err)
	}
	out := buf.String()
	for _, msg := range []string{"fizzy request failed", "fizzy request retry", `error_type="url.Error(Get) / *errors.errorString"`, "/*/boards.json"} {
		if !strings.Contains(out, msg) {
			t.Fatalf("expected %q in the log, got:\n%s", msg, out)
		}
	}
	if strings.Contains(out, "s3cret") || strings.Contains(out, "page=2") {
		t.Errorf("SlogHooks log carries the continuation's query:\n%s", out)
	}
}
