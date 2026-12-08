package fizzy

import (
	"context"
	"net/http"
	"net/http/httptest"
	"sync"
	"testing"
)

// uriServer records each request's RequestURI: the target as sent, escapes
// intact. r.URL.Path is decoded, so it cannot tell /cards/a%2Fb from /cards/a/b.
func uriServer(t *testing.T) (*httptest.Server, func() []string) {
	t.Helper()
	var mu sync.Mutex
	var uris []string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		uris = append(uris, r.RequestURI)
		mu.Unlock()
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{}`))
	}))
	t.Cleanup(server.Close)
	return server, func() []string {
		mu.Lock()
		defer mu.Unlock()
		return append([]string(nil), uris...)
	}
}

func TestPathArgumentsStayInsideTheirSegment(t *testing.T) {
	cases := []struct {
		name, arg, want string
	}{
		{"plain", "42", "/999/cards/42"},
		{"slash", "1/closure.json", "/999/cards/1%2Fclosure.json"},
		{"query", "1?x=y", "/999/cards/1%3Fx=y"},
		{"fragment", "1#top", "/999/cards/1%23top"},
		{"percent", "1%2F2", "/999/cards/1%252F2"},
		{"traversal", "../boards/7", "/999/cards/..%2Fboards%2F7"},
		{"space", "a b", "/999/cards/a%20b"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			server, uris := uriServer(t)
			cards := NewClient(&Config{BaseURL: server.URL}, &StaticTokenProvider{Token: "test"}).ForAccount("999").Cards()
			if _, err := cards.Delete(context.Background(), tc.arg); err != nil {
				t.Fatalf("Delete(%q): %v", tc.arg, err)
			}
			if got := uris(); len(got) != 1 || got[0] != tc.want {
				t.Fatalf("Delete(%q) sent %q, want [%q]", tc.arg, got, tc.want)
			}
		})
	}
}

func TestEveryPathArgumentIsEscaped(t *testing.T) {
	server, uris := uriServer(t)
	steps := NewClient(&Config{BaseURL: server.URL}, &StaticTokenProvider{Token: "test"}).ForAccount("999").Steps()
	if _, _, err := steps.Get(context.Background(), "1/x", "2?y"); err != nil {
		t.Fatalf("Steps.Get: %v", err)
	}
	if got, want := uris(), "/999/cards/1%2Fx/steps/2%3Fy"; len(got) != 1 || got[0] != want {
		t.Fatalf("Steps.Get sent %q, want [%q]", got, want)
	}
}

func TestAccountIDIsEscaped(t *testing.T) {
	server, uris := uriServer(t)
	cards := NewClient(&Config{BaseURL: server.URL}, &StaticTokenProvider{Token: "test"}).ForAccount("9/9").Cards()
	if _, err := cards.Delete(context.Background(), "1"); err != nil {
		t.Fatalf("Delete: %v", err)
	}
	if got, want := uris(), "/9%2F9/cards/1"; len(got) != 1 || got[0] != want {
		t.Fatalf("sent %q, want [%q]", got, want)
	}
}

func TestDotAndEmptyPathArgumentsAreRefused(t *testing.T) {
	server, uris := uriServer(t)
	client := NewClient(&Config{BaseURL: server.URL}, &StaticTokenProvider{Token: "test"})
	cards := client.ForAccount("999").Cards()
	for _, arg := range []string{"", ".", ".."} {
		_, err := cards.Delete(context.Background(), arg)
		assertUsage(t, err)
		_, _, err = cards.ListColumnCards(context.Background(), "b1", arg, "")
		assertUsage(t, err)
		_, err = client.Devices().Unregister(context.Background(), "999", arg)
		assertUsage(t, err)
		_, err = client.Identity().UpdateMyTimezone(context.Background(), arg, nil)
		assertUsage(t, err)
	}
	if got := uris(); len(got) != 0 {
		t.Fatalf("refused calls sent %q", got)
	}
}

func TestForAccountRefusesDotSegments(t *testing.T) {
	client := NewClient(&Config{BaseURL: "https://fizzy.example"}, &StaticTokenProvider{Token: "test"})
	for _, id := range []string{".", ".."} {
		func() {
			defer func() {
				if recover() == nil {
					t.Errorf("ForAccount(%q) did not panic", id)
				}
			}()
			client.ForAccount(id)
		}()
	}
}

// A list whose arguments need escaping still reads its continuation: the
// first page's path and the Link the server answers with compare escaped.
func TestEscapedListPathFollowsItsContinuation(t *testing.T) {
	ps := newPageServer(t,
		pageReply{headers: map[string]string{"Link": `</999/boards/b%2F1/columns/c1/cards.json?page=2>; rel="next"`}, body: "[]"},
		pageReply{body: "[]"},
	)
	cards := pageClient(ps.URL).Cards()
	page, err := cards.ListColumnCardsPage(context.Background(), "b/1", "c1", "", "")
	if err != nil {
		t.Fatalf("first page: %v", err)
	}
	if _, err := cards.ListColumnCardsPage(context.Background(), "b/1", "c1", "", page.Next); err != nil {
		t.Fatalf("continuation: %v", err)
	}
	assertRequests(t, ps, "/999/boards/b%2F1/columns/c1/cards.json", "/999/boards/b%2F1/columns/c1/cards.json?page=2")
}

func TestURLPathByOperationRefusesUnsegmentableValues(t *testing.T) {
	for _, value := range []string{"", ".", ".."} {
		if path, ok := URLPathByOperation("UpdateMyTimezone", map[string]string{"accountId": value}); ok {
			t.Errorf("URLPathByOperation(%q) = %q, true; want false", value, path)
		}
	}
	path, ok := URLPathByOperation("UpdateMyTimezone", map[string]string{"accountId": "9/9"})
	if !ok || path != "/9%2F9/my/timezone.json" {
		t.Errorf("URLPathByOperation(\"9/9\") = %q, %v; want /9%%2F9/my/timezone.json, true", path, ok)
	}
}
