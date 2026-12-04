package fizzy

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"sync"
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
	continuation := ps.URL + "/999/boards/archive.json?page=2"
	// The path argument is ignored when a continuation is set.
	page, err := pageClient(ps.URL).Boards().ListPage(context.Background(), "/boards.json?ignored=1", continuation)
	if err != nil {
		t.Fatalf("ListPage: %v", err)
	}
	assertRequests(t, ps, "/999/boards/archive.json?page=2")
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

// After a redirect to another origin, a next link resolves against the
// URL that answered but must stay on the origin the read was sent to.
func TestListPageRefusesNextLinkAfterCrossOriginRedirect(t *testing.T) {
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
	if err == nil || !strings.Contains(err.Error(), "pagination Link header points to different origin") {
		t.Fatalf("expected the cross-origin Link error, got %v", err)
	}
	if len(requests) != 1 || requests[0] != "/999/boards.json" {
		t.Errorf("requests = %q, want one", requests)
	}
	assertRequests(t, other, "/999/boards.json")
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
// followed: the walks hold every page to the origin the walk started on (the
// configured base URL), not to the URL that answered after the redirect.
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
		if err == nil || !strings.Contains(err.Error(), "pagination Link header points to different origin") {
			t.Fatalf("expected the cross-origin Link error, got %v", err)
		}
		assertRequests(t, other, "/999/boards.json")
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
