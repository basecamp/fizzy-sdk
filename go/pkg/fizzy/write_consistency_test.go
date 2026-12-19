package fizzy

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"regexp"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/basecamp/fizzy-sdk/go/pkg/generated"
)

// README "Read-your-writes tokens" and "Idempotency keys": what the
// conformance fixtures cannot reach (a clock, a 401 replay, several account
// clients, a walk, a keep-alive race). Ported from basecamp-sdk's
// write_consistency_test.go and idempotency_test.go.

const rywCardJSON = `{"id":"c1","number":7,"title":"t","status":"published","created_at":"2026-01-01T00:00:00Z","url":"u"}`

const rywIdentityJSON = `{"id":"u1","accounts":[]}`

// rywServer records every request it is sent and answers with h.
type rywServer struct {
	*httptest.Server
	mu   sync.Mutex
	reqs []*http.Request
}

func (s *rywServer) requests() []*http.Request {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]*http.Request(nil), s.reqs...)
}

func (s *rywServer) lines() []string {
	reqs := s.requests()
	out := make([]string, 0, len(reqs))
	for _, r := range reqs {
		out = append(out, r.Method+" "+r.URL.Path)
	}
	return out
}

func newRYWServer(t *testing.T, h func(n int, w http.ResponseWriter, r *http.Request)) *rywServer {
	t.Helper()
	s := &rywServer{}
	s.Server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = io.Copy(io.Discard, r.Body)
		s.mu.Lock()
		s.reqs = append(s.reqs, r.Clone(r.Context()))
		n := len(s.reqs)
		s.mu.Unlock()
		w.Header().Set("Content-Type", "application/json")
		h(n, w, r)
	}))
	t.Cleanup(s.Close)
	return s
}

func rywClient(srv *rywServer, opts ...ClientOption) *Client {
	opts = append([]ClientOption{WithBaseDelay(time.Millisecond), WithMaxJitter(time.Millisecond)}, opts...)
	return NewClient(&Config{BaseURL: srv.URL}, &StaticTokenProvider{Token: "t"}, opts...)
}

func isUsage(err error) bool {
	var e *Error
	return errors.As(err, &e) && e.Code == CodeUsage
}

func createCard(ctx context.Context, ac *AccountClient) error {
	_, _, err := ac.Cards().Create(ctx, &generated.CreateCardRequest{BoardId: "1", Title: "t"})
	return err
}

// --- Read-your-writes tokens ---

func TestFreshAfterJar_ExpiresFifteenSecondsAfterArrival(t *testing.T) {
	now := time.Unix(1_000_000, 0)
	jar := newFreshAfterJar()
	jar.now = func() time.Time { return now }
	if err := jar.Absorb("v1.a"); err != nil {
		t.Fatal(err)
	}
	now = now.Add(10 * time.Second)
	if err := jar.Absorb("v1.b"); err != nil {
		t.Fatal(err)
	}
	now = now.Add(4*time.Second + 999*time.Millisecond)
	if got := jar.Tokens(); strings.Join(got, ",") != "v1.a,v1.b" {
		t.Fatalf("at 14.999 s: %q, want both", got)
	}
	now = now.Add(time.Millisecond)
	if got := jar.Tokens(); strings.Join(got, ",") != "v1.b" {
		t.Fatalf("at 15 s: %q, want only the newer", got)
	}
	if got := jar.header(); got != "v1.b" {
		t.Fatalf("header %q, want v1.b", got)
	}
	now = now.Add(10 * time.Second)
	if got := jar.Tokens(); len(got) != 0 {
		t.Fatalf("at 25 s: %q, want none", got)
	}
}

func TestFreshAfterJar_KeepsTheNewestFour(t *testing.T) {
	jar := newFreshAfterJar()
	for i := 1; i <= 5; i++ {
		if err := jar.Absorb(fmt.Sprintf("v1.t%d", i)); err != nil {
			t.Fatal(err)
		}
	}
	if got := strings.Join(jar.Tokens(), ","); got != "v1.t2,v1.t3,v1.t4,v1.t5" {
		t.Fatalf("tokens %q, want the newest four oldest first", got)
	}
}

func TestFreshAfterJar_HeaderDropsTheOldestPast2048Bytes(t *testing.T) {
	tokens := make([]string, 0, 4)
	for _, c := range "abcd" {
		tokens = append(tokens, strings.Repeat(string(c), freshAfterMaxTokenLength))
	}
	srv := newRYWServer(t, func(_ int, w http.ResponseWriter, _ *http.Request) { _, _ = io.WriteString(w, boardJSON) })
	client := rywClient(srv)
	for _, tok := range tokens {
		if err := client.FreshAfter().Absorb(tok); err != nil {
			t.Fatal(err)
		}
	}
	// Four 512-byte tokens joined are 2,054 bytes: the oldest is left off.
	if _, _, err := client.ForAccount("999").Boards().Get(context.Background(), "1"); err != nil {
		t.Fatal(err)
	}
	sent := srv.requests()[0].Header.Values("Fresh-After")
	want := strings.Join(tokens[1:], ", ")
	if len(sent) != 1 || sent[0] != want {
		t.Fatalf("Fresh-After %d values, want the newest three joined (%d bytes)", len(sent), len(want))
	}
	if len(client.FreshAfter().Tokens()) != 4 {
		t.Fatalf("the jar dropped a token the header left off")
	}
}

func TestFreshAfterJar_AbsorbTokensClear(t *testing.T) {
	client := NewClient(&Config{BaseURL: "https://app.fizzy.do"}, &StaticTokenProvider{Token: "t"})
	jar := client.FreshAfter()
	if jar == nil || client.ForAccount("1").FreshAfter() != jar || client.ForAccount("2").FreshAfter() != jar {
		t.Fatal("account clients do not share the client's jar")
	}
	for _, bad := range []string{"", "has space", "comma,separated", "quoted\"", strings.Repeat("a", 513), "v1.é"} {
		if err := jar.Absorb(bad); !isUsage(err) {
			t.Errorf("Absorb(%q) = %v, want a usage error", bad, err)
		}
	}
	if len(jar.Tokens()) != 0 {
		t.Fatalf("a refused token was kept: %q", jar.Tokens())
	}
	for _, good := range []string{"v1.a", "v1.b", "v1.a", strings.Repeat("Z", 512)} {
		if err := jar.Absorb(good); err != nil {
			t.Fatalf("Absorb(%q) = %v", good[:min(len(good), 8)], err)
		}
	}
	if got := jar.Tokens(); len(got) != 3 || got[0] != "v1.b" || got[1] != "v1.a" {
		t.Fatalf("tokens %q: an absorbed duplicate replaces its older copy", got)
	}
	jar.Clear()
	if got := jar.Tokens(); len(got) != 0 {
		t.Fatalf("after Clear: %q", got)
	}
}

func TestFreshAfter_CapturedFromAWriteAttachedToReadsOnly(t *testing.T) {
	srv := newRYWServer(t, func(n int, w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodPost {
			w.Header().Set("Fresh-After", "v1.w")
			w.WriteHeader(http.StatusCreated)
			_, _ = io.WriteString(w, rywCardJSON)
			return
		}
		_, _ = io.WriteString(w, boardJSON)
	})
	ac := rywClient(srv).ForAccount("999")
	ctx := context.Background()
	if err := createCard(ctx, ac); err != nil {
		t.Fatal(err)
	}
	if _, _, err := ac.Boards().Get(ctx, "1"); err != nil {
		t.Fatal(err)
	}
	if _, _, err := ac.Boards().Get(WithRequestOptions(ctx, RequestOptions{Freshness: FreshnessOmit}), "1"); err != nil {
		t.Fatal(err)
	}
	if err := createCard(ctx, ac); err != nil {
		t.Fatal(err)
	}
	reqs := srv.requests()
	if got := reqs[0].Header.Get("Fresh-After"); got != "" {
		t.Errorf("the write carried Fresh-After %q", got)
	}
	if got, cc := reqs[1].Header.Get("Fresh-After"), reqs[1].Header.Get("Cache-Control"); got != "v1.w" || cc != "no-cache" {
		t.Errorf("the read carried Fresh-After %q, Cache-Control %q; want v1.w, no-cache", got, cc)
	}
	if got := reqs[2].Header.Get("Fresh-After"); got != "" {
		t.Errorf("an omit read carried Fresh-After %q", got)
	}
	if got := reqs[3].Header.Get("Fresh-After"); got != "" {
		t.Errorf("the second write carried Fresh-After %q", got)
	}
}

func TestFreshAfter_CallerHeadersReplaceTheSDKs(t *testing.T) {
	srv := newRYWServer(t, func(_ int, w http.ResponseWriter, _ *http.Request) { _, _ = io.WriteString(w, boardJSON) })
	client := rywClient(srv)
	_ = client.FreshAfter().Absorb("v1.jar")
	ctx := WithRequestOptions(context.Background(), RequestOptions{Header: http.Header{"Fresh-After": {"v1.mine"}, "Cache-Control": {"max-age=0"}}})
	if _, _, err := client.ForAccount("999").Boards().Get(ctx, "1"); err != nil {
		t.Fatal(err)
	}
	r := srv.requests()[0]
	if got, cc := r.Header.Values("Fresh-After"), r.Header.Get("Cache-Control"); len(got) != 1 || got[0] != "v1.mine" || cc != "max-age=0" {
		t.Fatalf("sent Fresh-After %q, Cache-Control %q; want the caller's alone", got, cc)
	}
}

func TestFreshAfter_InvalidDropsNothing(t *testing.T) {
	// No server sends Freshness: invalid; it is unknown like any other value,
	// and the next read still carries the token.
	srv := newRYWServer(t, func(_ int, w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Freshness", "invalid")
		_, _ = io.WriteString(w, boardJSON)
	})
	client := rywClient(srv)
	_ = client.FreshAfter().Absorb("v1.a")
	if _, _, err := client.ForAccount("999").Boards().Get(context.Background(), "1"); err != nil {
		t.Fatal(err)
	}
	if _, _, err := client.ForAccount("999").Boards().Get(context.Background(), "1"); err != nil {
		t.Fatal(err)
	}
	if got := client.FreshAfter().Tokens(); len(got) != 1 || got[0] != "v1.a" {
		t.Fatalf("tokens after invalid: %q, want v1.a kept", got)
	}
	if got := srv.requests()[1].Header.Get("Fresh-After"); got != "v1.a" {
		t.Fatalf("the read after invalid carried Fresh-After %q, want v1.a", got)
	}
}

func TestFreshAfter_SerialWritesKeepBoth(t *testing.T) {
	// A newer token never replaces an older one: after a failover it need not
	// cover the write the older one names, and the server joins both.
	srv := newRYWServer(t, func(n int, w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Fresh-After", fmt.Sprintf("v1.w%d", n))
		_, _ = io.WriteString(w, boardJSON)
	})
	client := rywClient(srv)
	ac := client.ForAccount("999")
	for _, name := range []string{"a", "b"} {
		if _, _, err := ac.Boards().Update(context.Background(), "1", &generated.UpdateBoardRequest{Name: name}); err != nil {
			t.Fatal(err)
		}
	}
	if got := strings.Join(client.FreshAfter().Tokens(), ","); got != "v1.w1,v1.w2" {
		t.Fatalf("tokens %q, want both, oldest first", got)
	}
}

func TestFreshAfter_OverlappingWritesAnsweredInReverseKeepBoth(t *testing.T) {
	// The second write is sent before the first is answered; both tokens are
	// kept, in the order they arrived.
	release := make(chan struct{})
	srv := newRYWServer(t, func(n int, w http.ResponseWriter, _ *http.Request) {
		if n == 1 {
			<-release
			w.Header().Set("Fresh-After", "v1.first")
		} else {
			w.Header().Set("Fresh-After", "v1.second")
		}
		_, _ = io.WriteString(w, boardJSON)
	})
	client := rywClient(srv)
	ac := client.ForAccount("999")
	done := make(chan error, 1)
	go func() {
		_, _, err := ac.Boards().Update(context.Background(), "1", &generated.UpdateBoardRequest{Name: "a"})
		done <- err
	}()
	for len(srv.requests()) < 1 {
		time.Sleep(time.Millisecond)
	}
	if _, _, err := ac.Boards().Update(context.Background(), "1", &generated.UpdateBoardRequest{Name: "b"}); err != nil {
		t.Fatal(err)
	}
	close(release)
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	if got := strings.Join(client.FreshAfter().Tokens(), ","); got != "v1.second,v1.first" {
		t.Fatalf("tokens %q, want both, in arrival order", got)
	}
}

func TestFreshnessRequire(t *testing.T) {
	var freshness atomic.Value
	freshness.Store("fresh")
	srv := newRYWServer(t, func(_ int, w http.ResponseWriter, _ *http.Request) {
		if f := freshness.Load().(string); f != "" {
			w.Header().Set("Freshness", f)
		}
		w.Header().Set("ETag", `"b1"`)
		_, _ = io.WriteString(w, boardJSON)
	})
	client := rywClient(srv, WithCache(NewCache(t.TempDir())))
	ac := client.ForAccount("999")
	require := WithRequestOptions(context.Background(), RequestOptions{Freshness: FreshnessRequire})
	if _, _, err := ac.Boards().Get(require, "1"); err != nil {
		t.Fatalf("a fresh read failed: %v", err)
	}
	for _, f := range []string{"stale", "invalid", "", "Fresh"} {
		freshness.Store(f)
		_, _, err := ac.Boards().Get(require, "1")
		var nc *NotConfirmedError
		want := f
		if f == "" || f == "Fresh" || f == "invalid" {
			want = "unknown"
		}
		if !errors.As(err, &nc) || nc.Freshness != want || nc.HTTPStatus != http.StatusOK {
			t.Errorf("Freshness %q: %v, want NotConfirmedError(%s)", f, err, want)
		}
	}
	// A cache-only read is answered from the store, which confirms nothing.
	cacheOnly := WithRequestOptions(context.Background(), RequestOptions{Freshness: FreshnessRequire, CachePolicy: CachePolicyCacheOnly})
	var nc *NotConfirmedError
	if _, _, err := ac.Boards().Get(cacheOnly, "1"); !errors.As(err, &nc) || nc.Freshness != "unknown" {
		t.Errorf("cache-only require: %v, want NotConfirmedError(unknown)", err)
	}
	// Ignored on a write.
	freshness.Store("stale")
	if _, _, err := ac.Boards().Update(require, "1", &generated.UpdateBoardRequest{Name: "x"}); err != nil {
		t.Errorf("a write under require failed: %v", err)
	}
}

func TestFreshnessRequire_WalkFailsOnTheFirstNonFreshPage(t *testing.T) {
	var srv *rywServer
	srv = newRYWServer(t, func(n int, w http.ResponseWriter, _ *http.Request) {
		if n == 1 {
			w.Header().Set("Freshness", "fresh")
			w.Header().Set("Link", `<`+srv.URL+`/999/boards.json?page=2>; rel="next"`)
		} else {
			w.Header().Set("Freshness", "stale")
		}
		_, _ = io.WriteString(w, "["+boardJSON+"]")
	})
	ac := rywClient(srv).ForAccount("999")
	require := WithRequestOptions(context.Background(), RequestOptions{Freshness: FreshnessRequire})
	_, err := ac.GetAll(require, "/boards.json")
	var nc *NotConfirmedError
	if !errors.As(err, &nc) || nc.Freshness != "stale" {
		t.Fatalf("walk: %v, want NotConfirmedError(stale)", err)
	}
	if n := len(srv.requests()); n != 2 {
		t.Fatalf("sent %d, want 2 (the stale page fails the walk)", n)
	}
}

func TestFreshAfter_StaleAnswersAreNeverStored(t *testing.T) {
	var mode atomic.Value
	mode.Store("ok")
	srv := newRYWServer(t, func(_ int, w http.ResponseWriter, r *http.Request) {
		switch mode.Load().(string) {
		case "stale200":
			w.Header().Set("Freshness", "stale")
			w.Header().Set("ETag", `"b2"`)
			_, _ = io.WriteString(w, strings.Replace(boardJSON, "Board 1", "Stale", 1))
		case "stale304":
			w.Header().Set("Freshness", "stale")
			w.Header().Set("ETag", `"b3"`)
			w.WriteHeader(http.StatusNotModified)
		default:
			w.Header().Set("ETag", `"b1"`)
			_, _ = io.WriteString(w, boardJSON)
		}
	})
	ac := rywClient(srv, WithCache(NewCache(t.TempDir()))).ForAccount("999")
	ctx := context.Background()
	cacheOnly := WithRequestOptions(ctx, RequestOptions{CachePolicy: CachePolicyCacheOnly})
	if _, _, err := ac.Boards().Get(ctx, "1"); err != nil {
		t.Fatal(err)
	}
	mode.Store("stale200")
	if b, _, err := ac.Boards().Get(ctx, "1"); err != nil || b.Name != "Stale" {
		t.Fatalf("stale 200: %v %+v, want it returned", err, b)
	}
	if b, _, err := ac.Boards().Get(cacheOnly, "1"); err != nil || b.Name != "Board 1" {
		t.Fatalf("after a stale 200 the store holds %+v (%v), want the entry it held", b, err)
	}
	mode.Store("stale304")
	if b, _, err := ac.Boards().Get(ctx, "1"); err != nil || b.Name != "Board 1" {
		t.Fatalf("stale 304: %v %+v, want the entry", err, b)
	}
	mode.Store("ok")
	if _, _, err := ac.Boards().Get(ctx, "1"); err != nil {
		t.Fatal(err)
	}
	reqs := srv.requests()
	if inm := reqs[len(reqs)-1].Header.Get("If-None-Match"); inm != `"b1"` {
		t.Fatalf("after a stale 304 the validator is %q, want the entry's own \"b1\" (nothing stored back)", inm)
	}
}

// --- Idempotency keys ---

var uuidV7 = regexp.MustCompile(`^"[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}"$`)

func TestIdempotencyKey_UUIDv7Layout(t *testing.T) {
	now := time.UnixMilli(0x0123456789ab)
	key := mintIdempotencyKey(now, bytes.NewReader(bytes.Repeat([]byte{0xff}, 10)))
	if !uuidV7.MatchString(key) {
		t.Fatalf("key %s is not a quoted lowercase UUIDv7", key)
	}
	if !strings.HasPrefix(key, `"01234567-89ab-7fff-bfff-`) {
		t.Fatalf("key %s: timestamp, version or variant bits wrong", key)
	}
	if a, b := mintIdempotencyKey(time.Now(), randReader{}), mintIdempotencyKey(time.Now(), randReader{}); a == b {
		t.Fatal("two mints are equal")
	}
}

type randReader struct{}

var randCounter atomic.Uint64

func (randReader) Read(p []byte) (int, error) {
	v := randCounter.Add(1)
	for i := range p {
		p[i] = byte(v >> (8 * (i % 8)))
	}
	return len(p), nil
}

func TestIdempotencyKey_OnKeyedCreatesOnly(t *testing.T) {
	srv := newRYWServer(t, func(_ int, w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodPost {
			w.WriteHeader(http.StatusCreated)
			_, _ = io.WriteString(w, rywCardJSON)
			return
		}
		_, _ = io.WriteString(w, boardJSON)
	})
	client := rywClient(srv)
	ac := client.ForAccount("999")
	ctx := context.Background()
	_ = createCard(ctx, ac)
	_ = createCard(ctx, ac)
	_, _ = ac.Cards().Close(ctx, "7")               // a POST the spec marks idempotent
	_, _ = client.Post(ctx, "/999/cards.json", nil) // a raw POST: no operation
	_, _, _ = ac.Boards().Get(ctx, "1")             // a read
	reqs := srv.requests()
	k1, k2 := reqs[0].Header.Get("Idempotency-Key"), reqs[1].Header.Get("Idempotency-Key")
	if !uuidV7.MatchString(k1) || !uuidV7.MatchString(k2) || k1 == k2 {
		t.Fatalf("create keys %q, %q: want a fresh UUIDv7 per call", k1, k2)
	}
	for i, r := range reqs[2:] {
		if got := r.Header.Values("Idempotency-Key"); len(got) != 0 {
			t.Errorf("request %d (%s %s) carried a key %q", i+2, r.Method, r.URL.Path, got)
		}
	}
}

func TestIdempotencyKey_CallerKeySentAsGivenUnlessNoHeaderCanCarryIt(t *testing.T) {
	srv := newRYWServer(t, func(_ int, w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusCreated)
		_, _ = io.WriteString(w, rywCardJSON)
	})
	ac := rywClient(srv).ForAccount("999")
	for _, given := range []string{"outbox-42", `"quoted"`, strings.Repeat("k", 257)} {
		ctx := WithRequestOptions(context.Background(), RequestOptions{Header: http.Header{"idempotency-key": {given}}})
		if err := createCard(ctx, ac); err != nil {
			t.Fatal(err)
		}
	}
	for i, r := range srv.requests() {
		if got := r.Header.Values("Idempotency-Key"); len(got) != 1 || uuidV7.MatchString(got[0]) {
			t.Errorf("request %d sent %q, want the caller's key alone", i, got)
		}
	}
	for _, bad := range []string{"", strings.Repeat("k", 258), "café"} {
		ctx := WithRequestOptions(context.Background(), RequestOptions{Header: http.Header{"Idempotency-Key": {bad}}})
		if err := createCard(ctx, ac); !isUsage(err) {
			t.Errorf("key %q: %v, want a usage error", bad, err)
		}
	}
	if n := len(srv.requests()); n != 3 {
		t.Fatalf("sent %d, want 3: a refused key sends nothing", n)
	}
}

func TestIdempotencyKey_HonouredRetriesTheDeclaredSetUnderOneKey(t *testing.T) {
	cases := []struct {
		name     string
		statuses []int
		body     string
		want     int
	}{
		{"503 retried", []int{503, 503, 201}, "", 3},
		{"429 retried", []int{429, 201}, "", 2},
		{"500 is an answer", []int{500, 201}, "", 1},
		{"409 in progress retried", []int{409, 201}, `{"error":"busy","code":"idempotency_in_progress"}`, 2},
		{"other 409 final", []int{409, 201}, `{"error":"taken","code":"conflict"}`, 1},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			srv := newRYWServer(t, func(n int, w http.ResponseWriter, r *http.Request) {
				w.Header().Set("Idempotency-Key-Honored", "?1")
				if r.Method == http.MethodGet {
					_, _ = io.WriteString(w, rywIdentityJSON)
					return
				}
				status := tc.statuses[min(n-2, len(tc.statuses)-1)]
				w.WriteHeader(status)
				if status == 201 {
					_, _ = io.WriteString(w, rywCardJSON)
				} else {
					_, _ = io.WriteString(w, tc.body)
				}
			})
			client := rywClient(srv)
			if _, _, err := client.Identity().GetMyIdentity(context.Background()); err != nil {
				t.Fatal(err)
			}
			_ = createCard(context.Background(), client.ForAccount("999"))
			posts := srv.requests()[1:]
			if len(posts) != tc.want {
				t.Fatalf("sent %d creates, want %d", len(posts), tc.want)
			}
			key := posts[0].Header.Get("Idempotency-Key")
			for i, r := range posts {
				if r.Header.Get("Idempotency-Key") != key {
					t.Fatalf("attempt %d key %q, want %q", i+1, r.Header.Get("Idempotency-Key"), key)
				}
			}
		})
	}
}

// A 409 idempotency_in_progress is retried after its Retry-After, not the
// (here 1 ms) backoff.
func TestIdempotencyKey_InProgressWaitsItsRetryAfter(t *testing.T) {
	srv := newRYWServer(t, func(n int, w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Idempotency-Key-Honored", "?1")
		if n == 1 {
			w.Header().Set("Retry-After", "1")
			w.WriteHeader(http.StatusConflict)
			_, _ = io.WriteString(w, `{"error":"busy","code":"idempotency_in_progress"}`)
			return
		}
		w.WriteHeader(http.StatusCreated)
		_, _ = io.WriteString(w, rywCardJSON)
	})
	start := time.Now()
	if err := createCard(context.Background(), rywClient(srv).ForAccount("999")); err != nil {
		t.Fatal(err)
	}
	if got := len(srv.requests()); got != 2 {
		t.Fatalf("sent %d creates, want 2", got)
	}
	if waited := time.Since(start); waited < time.Second {
		t.Fatalf("retried after %v, want the 1 s Retry-After", waited)
	}
}

func TestIdempotencyKey_SessionCreateIsSentOnceEvenWhenHonoured(t *testing.T) {
	srv := newRYWServer(t, func(_ int, w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Idempotency-Key-Honored", "?1")
		if r.Method == http.MethodGet {
			_, _ = io.WriteString(w, rywIdentityJSON)
			return
		}
		w.WriteHeader(http.StatusServiceUnavailable)
	})
	client := rywClient(srv)
	_, _, _ = client.Identity().GetMyIdentity(context.Background())
	_, _, _ = client.Sessions().Create(context.Background(), &generated.CreateSessionRequest{EmailAddress: "a@b.c"})
	if got := srv.lines(); len(got) != 2 {
		t.Fatalf("sent %q, want the read and one CreateSession", got)
	}
}

func TestIdempotencyKey_ErrorsCarryTheKeyAndOutcomeUnknownMaps(t *testing.T) {
	cases := []struct {
		status int
		body   string
		code   string
	}{
		{409, `{"error":"unknown","code":"idempotency_outcome_unknown"}`, CodeOutcomeUnknown},
		{409, `{"error":"no replay","code":"idempotency_unreplayable"}`, CodeOutcomeUnknown},
		{410, `{"error":"expired","code":"idempotency_key_expired"}`, CodeOutcomeUnknown},
		{410, `{"error":"gone"}`, CodeAPI},
		{422, `{"title":["can't be blank"]}`, CodeValidation},
		{404, ``, CodeNotFound},
	}
	for _, tc := range cases {
		t.Run(fmt.Sprintf("%d %s", tc.status, tc.code), func(t *testing.T) {
			srv := newRYWServer(t, func(_ int, w http.ResponseWriter, _ *http.Request) {
				w.WriteHeader(tc.status)
				_, _ = io.WriteString(w, tc.body)
			})
			err := createCard(context.Background(), rywClient(srv).ForAccount("999"))
			var e *Error
			if !errors.As(err, &e) || e.Code != tc.code {
				t.Fatalf("%v, want code %s", err, tc.code)
			}
			if sent := srv.requests()[0].Header.Get("Idempotency-Key"); e.IdempotencyKey != sent || sent == "" {
				t.Fatalf("error key %q, sent %q", e.IdempotencyKey, sent)
			}
			if e.Retryable || (tc.code == CodeOutcomeUnknown && e.ExitCode() != ExitAPI) {
				t.Fatalf("retryable %v exit %d", e.Retryable, e.ExitCode())
			}
		})
	}
	// A request that is not a keyed create carries no key on its error.
	srv := newRYWServer(t, func(_ int, w http.ResponseWriter, _ *http.Request) { w.WriteHeader(404) })
	_, _, err := rywClient(srv).ForAccount("999").Boards().Get(context.Background(), "1")
	var e *Error
	if !errors.As(err, &e) || e.IdempotencyKey != "" {
		t.Fatalf("a read's error: %v key %q", err, e.IdempotencyKey)
	}
}

func TestIdempotencyResend_OnceAndOnlyForAMintedKey(t *testing.T) {
	refuse := func(n int, w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Idempotency-Key") != "" {
			w.WriteHeader(http.StatusBadRequest)
			_, _ = io.WriteString(w, `{"error":"no keys here","code":"idempotency_unsupported"}`)
			return
		}
		w.WriteHeader(http.StatusCreated)
		_, _ = io.WriteString(w, rywCardJSON)
	}
	srv := newRYWServer(t, refuse)
	if err := createCard(context.Background(), rywClient(srv).ForAccount("999")); err != nil {
		t.Fatalf("minted key refused: %v, want the resend's success", err)
	}
	reqs := srv.requests()
	if len(reqs) != 2 || reqs[1].Header.Get("Idempotency-Key") != "" {
		t.Fatalf("sent %d, want the keyed create and one resend without the key", len(reqs))
	}
	srv2 := newRYWServer(t, refuse)
	ctx := WithRequestOptions(context.Background(), RequestOptions{Header: http.Header{"Idempotency-Key": {"mine"}}})
	err := createCard(ctx, rywClient(srv2).ForAccount("999"))
	var e *Error
	if !errors.As(err, &e) || e.HTTPStatus != 400 || e.IdempotencyKey != "mine" || len(srv2.requests()) != 1 {
		t.Fatalf("caller's key refused: %v, sent %d; want the 400, once", err, len(srv2.requests()))
	}
}

// lostServer answers the first POST by closing its connection unanswered
// (a lost response), and everything else from h.
func lostServer(t *testing.T, h func(n int, w http.ResponseWriter, r *http.Request)) *rywServer {
	t.Helper()
	var lost atomic.Int32
	return newRYWServer(t, func(n int, w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodPost && lost.Add(1) == 1 {
			conn, _, err := w.(http.Hijacker).Hijack()
			if err == nil {
				_ = conn.Close()
			}
			return
		}
		h(n, w, r)
	})
}

func TestIdempotencyProbe_ALostCreateProbesOnceAndIsNotResentUnlessHonoured(t *testing.T) {
	for _, honoured := range []bool{false, true} {
		t.Run(fmt.Sprintf("honoured=%v", honoured), func(t *testing.T) {
			srv := lostServer(t, func(_ int, w http.ResponseWriter, r *http.Request) {
				if honoured {
					w.Header().Set("Idempotency-Key-Honored", "?1")
				}
				if r.Method == http.MethodGet {
					_, _ = io.WriteString(w, rywIdentityJSON)
					return
				}
				w.WriteHeader(http.StatusCreated)
				_, _ = io.WriteString(w, rywCardJSON)
			})
			client := rywClient(srv)
			_ = client.FreshAfter().Absorb("v1.live")
			ctx := WithRequestOptions(context.Background(), RequestOptions{Header: http.Header{"X-Trace": {"call"}}})
			err := createCard(ctx, client.ForAccount("999"))
			got := srv.lines()
			if !honoured {
				want := []string{"POST /999/cards.json", "GET /my/identity.json"}
				if strings.Join(got, ",") != strings.Join(want, ",") {
					t.Fatalf("sent %q, want %q", got, want)
				}
				var e *Error
				if !errors.As(err, &e) || e.Code != CodeNetwork || e.Retryable || e.IdempotencyKey == "" {
					t.Fatalf("error %v: want a network error, not retryable, carrying the key", err)
				}
			} else {
				want := []string{"POST /999/cards.json", "GET /my/identity.json", "POST /999/cards.json"}
				if strings.Join(got, ",") != strings.Join(want, ",") || err != nil {
					t.Fatalf("sent %q (%v), want %q and success", got, err, want)
				}
				reqs := srv.requests()
				if reqs[0].Header.Get("Idempotency-Key") != reqs[2].Header.Get("Idempotency-Key") {
					t.Fatal("the resend carried another key")
				}
			}
			probe := srv.requests()[1]
			for _, name := range []string{"Idempotency-Key", "Fresh-After", "X-Trace"} {
				if v := probe.Header.Values(name); len(v) != 0 {
					t.Errorf("the probe carried %s %q", name, v)
				}
			}
		})
	}
}

func TestIdempotencyProbe_NeverAfterAStatusOrWhenNoResendCanFollow(t *testing.T) {
	statusSrv := newRYWServer(t, func(_ int, w http.ResponseWriter, _ *http.Request) { w.WriteHeader(503) })
	_ = createCard(context.Background(), rywClient(statusSrv).ForAccount("999"))
	if got := statusSrv.lines(); len(got) != 1 {
		t.Errorf("503 while unknown: sent %q, want the create once and no probe", got)
	}

	answer := func(_ int, w http.ResponseWriter, _ *http.Request) { _, _ = io.WriteString(w, rywIdentityJSON) }
	oneAttempt := lostServer(t, answer)
	_ = createCard(context.Background(), rywClient(oneAttempt, WithMaxRetries(1)).ForAccount("999"))
	if got := oneAttempt.lines(); len(got) != 1 {
		t.Errorf("MaxRetries 1: sent %q, want no probe", got)
	}

	session := lostServer(t, answer)
	_, _, _ = rywClient(session).Sessions().Create(context.Background(), &generated.CreateSessionRequest{EmailAddress: "a@b.c"})
	if got := session.lines(); len(got) != 1 {
		t.Errorf("CreateSession (max 1): sent %q, want no probe", got)
	}

	noRetry := lostServer(t, answer)
	_ = createCard(WithNoRetry(context.Background()), rywClient(noRetry).ForAccount("999"))
	if got := noRetry.lines(); len(got) != 1 {
		t.Errorf("WithNoRetry: sent %q, want no probe", got)
	}

	// A connection that never opened sent nothing: no probe.
	ln, err := (&net.ListenConfig{}).Listen(context.Background(), "tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	addr := ln.Addr().String()
	_ = ln.Close()
	client := NewClient(&Config{BaseURL: "http://" + addr}, &StaticTokenProvider{Token: "t"}, WithBaseDelay(time.Millisecond))
	if err := createCard(context.Background(), client.ForAccount("999")); err == nil || !client.idempotency.unknown() {
		t.Errorf("dial failure: %v, support unknown=%v", err, client.idempotency.unknown())
	}
}

func TestIdempotencySupport_SetAndClearedByTheAPIOriginOnly(t *testing.T) {
	var honour atomic.Bool
	srv := newRYWServer(t, func(_ int, w http.ResponseWriter, _ *http.Request) {
		if honour.Load() {
			w.Header().Set("Idempotency-Key-Honored", "?1")
		}
		_, _ = io.WriteString(w, boardJSON)
	})
	client := rywClient(srv)
	ac := client.ForAccount("999")
	if !client.idempotency.unknown() {
		t.Fatal("a new client knows its origin's support")
	}
	honour.Store(true)
	_, _, _ = ac.Boards().Get(context.Background(), "1")
	if !client.idempotency.honoured() || !client.ForAccount("1").parent.idempotency.honoured() {
		t.Fatal("not honoured after ?1, or not shared")
	}
	honour.Store(false)
	_, _, _ = ac.Boards().Get(context.Background(), "1")
	if client.idempotency.honoured() || client.idempotency.unknown() {
		t.Fatal("a 2xx without ?1 did not make the origin not honoured")
	}
}

// TestGuardTransportReplay_KeepAliveRace: net/http resends a request carrying
// Idempotency-Key on its own when a reused keep-alive connection fails after
// the request was written. It runs against a real net/http server that
// closes the reused connection unanswered. The control shows net/http does
// replay (so the test can see one); the SDK's keyed creates, with a body and
// without, are sent once. The bodiless cases fail without the guard's
// lowercase key name, since dropping GetBody leaves a bodiless POST
// replayable.
func TestGuardTransportReplay_KeepAliveRace(t *testing.T) {
	newRace := func(t *testing.T) *rywServer {
		var posts atomic.Int32
		return newRYWServer(t, func(_ int, w http.ResponseWriter, r *http.Request) {
			if r.Method == http.MethodPost && posts.Add(1) == 1 {
				// The request arrived on the reused connection; close it
				// unanswered, as a server dropping an idle connection does.
				conn, _, err := w.(http.Hijacker).Hijack()
				if err == nil {
					_ = conn.Close()
				}
				return
			}
			_, _ = io.WriteString(w, boardJSON)
		})
	}
	countPosts := func(srv *rywServer) int {
		n := 0
		for _, r := range srv.requests() {
			if r.Method == http.MethodPost {
				n++
			}
		}
		return n
	}

	t.Run("control: net/http replays a keyed bodiless POST", func(t *testing.T) {
		srv := newRace(t)
		hc := &http.Client{Transport: &http.Transport{}}
		warm, _ := http.NewRequestWithContext(context.Background(), http.MethodGet, srv.URL+"/warm", nil)
		resp, err := hc.Do(warm)
		if err != nil {
			t.Fatal(err)
		}
		_, _ = io.Copy(io.Discard, resp.Body)
		_ = resp.Body.Close()
		req, _ := http.NewRequestWithContext(context.Background(), http.MethodPost, srv.URL+"/999/columns/1/left_position.json", nil)
		req.Header.Set("Idempotency-Key", `"k"`)
		if resp, err := hc.Do(req); err == nil {
			_ = resp.Body.Close()
		}
		if n := countPosts(srv); n != 2 {
			t.Fatalf("net/http sent the POST %d times; the race this test stages did not happen", n)
		}
	})

	for _, tc := range []struct {
		name string
		call func(ac *AccountClient) error
	}{
		{"bodiless MoveColumnLeft", func(ac *AccountClient) error { _, err := ac.Columns().MoveLeft(context.Background(), "1"); return err }},
		{"bodiless SelfAssignCard", func(ac *AccountClient) error { _, err := ac.Cards().SelfAssign(context.Background(), "7"); return err }},
		{"CreateCard with a body", func(ac *AccountClient) error { return createCard(context.Background(), ac) }},
	} {
		t.Run(tc.name, func(t *testing.T) {
			srv := newRace(t)
			client := rywClient(srv, WithMaxRetries(1))
			ac := client.ForAccount("999")
			if _, _, err := ac.Boards().Get(context.Background(), "1"); err != nil {
				t.Fatal(err)
			}
			err := tc.call(ac)
			if n := countPosts(srv); n != 1 {
				t.Fatalf("sent the create %d times, want once", n)
			}
			var e *Error
			if !errors.As(err, &e) || e.Code != CodeNetwork || e.IdempotencyKey == "" {
				t.Fatalf("%v: want the network error carrying the key", err)
			}
			if got := srv.requests()[1].Header.Get("Idempotency-Key"); got != e.IdempotencyKey {
				t.Fatalf("the server read key %q, the error carries %q", got, e.IdempotencyKey)
			}
		})
	}
}

func TestIdempotencyExecutor_IdempotentReflectsSupportAndNoProbe(t *testing.T) {
	var honoured atomic.Bool
	var seen []*ExecutorRequest
	exec := ExecutorFunc(func(_ context.Context, req *ExecutorRequest) (*http.Response, error) {
		seen = append(seen, req)
		h := http.Header{"Content-Type": {"application/json"}}
		if honoured.Load() {
			h.Set("Idempotency-Key-Honored", "?1")
		}
		if req.Method == http.MethodPost && len(seen) == 1 {
			return nil, errors.New("connection reset")
		}
		return &http.Response{StatusCode: 201, Header: h, Body: io.NopCloser(strings.NewReader(rywCardJSON))}, nil
	})
	client := NewClient(&Config{BaseURL: "https://app.fizzy.do"}, nil, WithExecutor(exec))
	ac := client.ForAccount("999")
	_ = createCard(context.Background(), ac)
	if len(seen) != 1 {
		t.Fatalf("executed %d, want the create once and no probe", len(seen))
	}
	if seen[0].Idempotent || seen[0].Header.Get("Idempotency-Key") == "" {
		t.Fatalf("unknown support: Idempotent %v key %q", seen[0].Idempotent, seen[0].Header.Get("Idempotency-Key"))
	}
	honoured.Store(true)
	_ = createCard(context.Background(), ac) // learns honoured
	_ = createCard(context.Background(), ac)
	last := seen[len(seen)-1]
	if !last.Idempotent || last.RetryPolicy.MaxAttempts != 3 || fmt.Sprint(last.RetryPolicy.RetryOn) != "[429 503]" {
		t.Fatalf("honoured: Idempotent %v policy %+v, want the declared block", last.Idempotent, last.RetryPolicy)
	}
}

func TestIdempotencyDefaultExecutor_RetriesTheInProgress409(t *testing.T) {
	srv := newRYWServer(t, func(n int, w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Idempotency-Key-Honored", "?1")
		if n == 2 {
			w.WriteHeader(http.StatusConflict)
			_, _ = io.WriteString(w, `{"error":"busy","code":"idempotency_in_progress"}`)
			return
		}
		w.WriteHeader(http.StatusCreated)
		_, _ = io.WriteString(w, rywCardJSON)
	})
	inner := NewDefaultExecutor(&Config{BaseURL: srv.URL}, &StaticTokenProvider{Token: "t"}, WithBaseDelay(time.Millisecond))
	client := NewClient(&Config{BaseURL: srv.URL}, &StaticTokenProvider{Token: "t"}, WithExecutor(inner))
	ac := client.ForAccount("999")
	if err := createCard(context.Background(), ac); err != nil { // learns honoured
		t.Fatal(err)
	}
	if err := createCard(context.Background(), ac); err != nil {
		t.Fatalf("in-progress 409 then 201: %v", err)
	}
	reqs := srv.requests()
	if len(reqs) != 3 || reqs[1].Header.Get("Idempotency-Key") != reqs[2].Header.Get("Idempotency-Key") {
		t.Fatalf("sent %d, want the 409 retried under its key", len(reqs))
	}
}

// --- Round-1 review fixes ---

// An app executor sending through ExecutorRequest.NewHTTPRequest gets the
// same replay guard as the default stack: a bodiless unconfirmed keyed POST
// carries its key under the lowercase name net/http does not count, and an
// Idempotent one keeps the canonical name.
func TestNewHTTPRequest_GuardsABodilessUnconfirmedKeyedPost(t *testing.T) {
	u, _ := url.Parse("https://app.fizzy.do/999/cards/1/publication")
	for _, idempotent := range []bool{false, true} {
		req := &ExecutorRequest{Method: http.MethodPost, URL: u, Header: http.Header{"Idempotency-Key": {`"k"`}}, Idempotent: idempotent}
		hr, err := req.NewHTTPRequest(context.Background())
		if err != nil {
			t.Fatal(err)
		}
		_, canonical := hr.Header["Idempotency-Key"]
		if canonical == !idempotent || (!idempotent && respelledKey(hr.Header)[0] != `"k"`) {
			t.Fatalf("idempotent %v: header %v", idempotent, hr.Header)
		}
	}
}

// A request the operation marks safe to resend keeps its GetBody, and so
// net/http's own replay, when the caller gives it an Idempotency-Key.
func TestGuardTransportReplay_SparesAnIdempotentPostWithACallerKey(t *testing.T) {
	var getBody atomic.Int32
	rt := roundTripperFunc(func(r *http.Request) (*http.Response, error) {
		if r.GetBody != nil {
			getBody.Add(1)
		}
		return &http.Response{StatusCode: 200, Header: http.Header{"Content-Type": {"application/json"}}, Body: io.NopCloser(strings.NewReader(`{}`)), Request: r}, nil
	})
	client := NewClient(&Config{BaseURL: "https://app.fizzy.do"}, &StaticTokenProvider{Token: "t"}, WithTransport(rt))
	ctx := WithRequestOptions(context.Background(), RequestOptions{Header: http.Header{"Idempotency-Key": {"mine"}}})
	if _, err := client.Post(WithIdempotent(ctx), "/999/things", map[string]string{"a": "b"}); err != nil {
		t.Fatal(err)
	}
	if _, err := client.Post(ctx, "/999/things", map[string]string{"a": "b"}); err != nil {
		t.Fatal(err)
	}
	if got := getBody.Load(); got != 1 {
		t.Fatalf("%d requests kept GetBody, want only the idempotent one", got)
	}
}

type roundTripperFunc func(*http.Request) (*http.Response, error)

func (f roundTripperFunc) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

// The keyless request a refused minted key is resent as is single-attempt
// under an app executor, even while the origin honours keys.
func TestIdempotencyExecutor_KeylessResendIsSingleAttempt(t *testing.T) {
	var seen []*ExecutorRequest
	exec := ExecutorFunc(func(_ context.Context, req *ExecutorRequest) (*http.Response, error) {
		seen = append(seen, req)
		h := http.Header{"Content-Type": {"application/json"}, "Idempotency-Key-Honored": {"?1"}}
		if req.Method == http.MethodPost && req.Header.Get("Idempotency-Key") != "" {
			return &http.Response{StatusCode: 400, Header: h, Body: io.NopCloser(strings.NewReader(`{"error":"no","code":"idempotency_unsupported"}`))}, nil
		}
		return &http.Response{StatusCode: 201, Header: h, Body: io.NopCloser(strings.NewReader(rywCardJSON))}, nil
	})
	client := NewClient(&Config{BaseURL: "https://app.fizzy.do"}, nil, WithExecutor(exec))
	ac := client.ForAccount("999")
	_, _, _ = ac.Boards().Get(context.Background(), "1") // learns honoured
	seen = nil
	if err := createCard(context.Background(), ac); err != nil {
		t.Fatal(err)
	}
	if len(seen) != 2 || !seen[0].Idempotent {
		t.Fatalf("executed %d, want the honoured keyed create then the keyless resend", len(seen))
	}
	if resend := seen[1]; resend.Idempotent || resend.RetryPolicy.MaxAttempts != 1 || resend.Header.Get("Idempotency-Key") != "" {
		t.Fatalf("keyless resend: Idempotent %v policy %+v", resend.Idempotent, resend.RetryPolicy)
	}
}

// An Idempotency-Key option is exactly one value: an empty list would mint
// no key and send none.
func TestIdempotencyKey_CallerKeyIsExactlyOneValue(t *testing.T) {
	srv := newRYWServer(t, func(_ int, w http.ResponseWriter, _ *http.Request) { _, _ = io.WriteString(w, rywCardJSON) })
	for _, values := range [][]string{nil, {}, {"a", "b"}} {
		ctx := WithRequestOptions(context.Background(), RequestOptions{Header: http.Header{"Idempotency-Key": values}})
		if err := createCard(ctx, rywClient(srv).ForAccount("999")); !isUsage(err) {
			t.Fatalf("values %q: %v, want a usage error", values, err)
		}
	}
	if n := len(srv.requests()); n != 0 {
		t.Fatalf("sent %d", n)
	}
}

// An executor's timeout on a keyed create is the SDK's lost response: it
// carries the key and is not retryable, as on the default stack.
func TestIdempotencyExecutor_TimeoutOnAKeyedCreateIsNotRetryable(t *testing.T) {
	exec := ExecutorFunc(func(_ context.Context, req *ExecutorRequest) (*http.Response, error) {
		return nil, ErrExecutorTimeout
	})
	client := NewClient(&Config{BaseURL: "https://app.fizzy.do"}, nil, WithExecutor(exec))
	err := createCard(context.Background(), client.ForAccount("999"))
	var e *Error
	if !errors.As(err, &e) || e.Code != CodeNetwork || e.Retryable || e.IdempotencyKey == "" {
		t.Fatalf("got %#v, want a non-retryable network error carrying the key", err)
	}
	_, _, err = client.ForAccount("999").Boards().Get(context.Background(), "1")
	if !errors.As(err, &e) || !e.Retryable {
		t.Fatalf("a read's timeout: %v, want retryable", err)
	}
}

// A wrapped DefaultExecutor's 200 made of a 304 withdraws no key support.
func TestIdempotencyExecutor_RevalidatedAnswerKeepsSupport(t *testing.T) {
	exec := ExecutorFunc(func(ctx context.Context, req *ExecutorRequest) (*http.Response, error) {
		hr, _ := http.NewRequestWithContext(ctx, req.Method, req.URL.String(), nil)
		resp := &http.Response{StatusCode: 200, Header: http.Header{"Content-Type": {"application/json"}}, Body: io.NopCloser(strings.NewReader(boardJSON)), Request: hr}
		if req.Method == http.MethodPost {
			resp.StatusCode = 201
			resp.Header.Set("Idempotency-Key-Honored", "?1")
			resp.Body = io.NopCloser(strings.NewReader(rywCardJSON))
		} else {
			resp.Request = markRevalidated(hr)
		}
		return resp, nil
	})
	client := NewClient(&Config{BaseURL: "https://app.fizzy.do"}, nil, WithExecutor(exec))
	ac := client.ForAccount("999")
	_ = createCard(context.Background(), ac)
	_, _, _ = ac.Boards().Get(context.Background(), "1")
	if !client.idempotency.honoured() {
		t.Fatal("a revalidated 200 withdrew key support")
	}
}

// A keyed create's 503 waits its Retry-After once the origin honours keys.
func TestIdempotencyKey_503WaitsItsRetryAfter(t *testing.T) {
	srv := newRYWServer(t, func(n int, w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Idempotency-Key-Honored", "?1")
		if n == 1 {
			w.Header().Set("Retry-After", "1")
			w.WriteHeader(http.StatusServiceUnavailable)
			_, _ = io.WriteString(w, `{"error":"later","code":"idempotency_unavailable"}`)
			return
		}
		w.WriteHeader(http.StatusCreated)
		_, _ = io.WriteString(w, rywCardJSON)
	})
	client := rywClient(srv)
	client.idempotency.observe(&http.Response{StatusCode: 200, Header: http.Header{"Idempotency-Key-Honored": {"?1"}}})
	start := time.Now()
	if err := createCard(context.Background(), client.ForAccount("999")); err != nil {
		t.Fatal(err)
	}
	if got := len(srv.requests()); got != 2 {
		t.Fatalf("sent %d creates, want 2", got)
	}
	if waited := time.Since(start); waited < time.Second {
		t.Fatalf("retried after %v, want the 1 s Retry-After", waited)
	}
}
