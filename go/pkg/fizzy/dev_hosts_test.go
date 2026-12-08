package fizzy

import (
	"context"
	"crypto/tls"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
)

// devHostRoutes sends each dialed host (port ignored) to a test server's
// listener, so names like dev.test reach httptest servers without DNS. A host
// it does not know fails the dial.
func devHostRoutes(routes map[string]*httptest.Server) *http.Transport {
	return &http.Transport{
		DialContext: func(ctx context.Context, network, addr string) (net.Conn, error) {
			host, _, err := net.SplitHostPort(addr)
			if err != nil {
				return nil, err
			}
			srv, ok := routes[strings.ToLower(host)]
			if !ok {
				return nil, fmt.Errorf("no route for %s", addr)
			}
			var d net.Dialer
			return d.DialContext(ctx, network, srv.Listener.Addr().String())
		},
		TLSClientConfig: &tls.Config{InsecureSkipVerify: true}, // #nosec G402 -- test servers
	}
}

// devHostServer answers 200 [] (or with handle) and records every request's
// credential (Authorization, else Cookie).
type devHostServer struct {
	*httptest.Server
	mu    sync.Mutex
	creds []string
}

func newDevHostServer(t *testing.T, tlsServer bool, handle http.HandlerFunc) *devHostServer {
	t.Helper()
	rs := &devHostServer{}
	h := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		rs.mu.Lock()
		rs.creds = append(rs.creds, r.Header.Get("Authorization")+r.Header.Get("Cookie"))
		rs.mu.Unlock()
		if handle != nil {
			handle(w, r)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprint(w, "[]")
	})
	if tlsServer {
		rs.Server = httptest.NewTLSServer(h)
	} else {
		rs.Server = httptest.NewServer(h)
	}
	t.Cleanup(rs.Close)
	return rs
}

func (rs *devHostServer) requests() []string {
	rs.mu.Lock()
	defer rs.mu.Unlock()
	return append([]string(nil), rs.creds...)
}

// devHostPanic runs construct and returns what it panicked with, or nil.
func devHostPanic(construct func()) (recovered any) {
	defer func() { recovered = recover() }()
	construct()
	return nil
}

func constructionPanicWith(baseURL string, opts ...ClientOption) any {
	return devHostPanic(func() { NewClient(&Config{BaseURL: baseURL}, &StaticTokenProvider{Token: "t"}, opts...) })
}

func isHTTPSRefusal(r any) bool {
	msg, _ := r.(string)
	return strings.HasPrefix(msg, "fizzy: base URL must use HTTPS")
}

func isUsagePanic(r any) bool {
	var e *Error
	err, ok := r.(error)
	return ok && errors.As(err, &e) && e.Code == CodeUsage
}

func TestDevelopmentHTTPHosts_ListedHTTPBaseSendsRequests(t *testing.T) {
	a := newDevHostServer(t, false, nil)
	client := NewClient(&Config{BaseURL: "http://fizzy.10.0.1.1.nip.io:3006"}, &StaticTokenProvider{Token: "secret"},
		WithDevelopmentHTTPHosts("fizzy.10.0.1.1.nip.io"),
		WithTransport(devHostRoutes(map[string]*httptest.Server{"fizzy.10.0.1.1.nip.io": a.Server})),
		WithMaxRetries(1))
	ac := client.ForAccount("999")
	if _, err := ac.Get(context.Background(), "/boards.json"); err != nil {
		t.Fatalf("Get: %v", err)
	}
	// An absolute http URL on the base origin is accepted too.
	if _, err := ac.Get(context.Background(), "http://fizzy.10.0.1.1.nip.io:3006/999/boards.json"); err != nil {
		t.Fatalf("Get same-origin absolute: %v", err)
	}
	if got := a.requests(); len(got) != 2 || got[0] != "Bearer secret" || got[1] != "Bearer secret" {
		t.Fatalf("requests = %q, want two carrying the bearer", got)
	}
}

// An absolute http caller URL accepted on a listed base reaches the hooks
// projected to its origin, as an https one does: it can be a signed URL.
func TestDevelopmentHTTPHosts_AbsoluteHTTPURLProjectedInHooks(t *testing.T) {
	a := newDevHostServer(t, false, nil)
	hooks := &requestRecordingHooks{}
	client := NewClient(&Config{BaseURL: "http://dev.test:3006"}, &StaticTokenProvider{Token: "secret"},
		WithDevelopmentHTTPHosts("dev.test"),
		WithTransport(devHostRoutes(map[string]*httptest.Server{"dev.test": a.Server})),
		WithMaxRetries(1), WithHooks(hooks))
	if _, err := client.Get(context.Background(), "http://dev.test:3006/999/boards.json?sig=SECRETVALUE"); err != nil {
		t.Fatalf("Get: %v", err)
	}
	if len(hooks.infos) != 1 || hooks.infos[0].URL != "http://dev.test:3006" {
		t.Fatalf("hooks saw %+v, want the caller URL projected to http://dev.test:3006", hooks.infos)
	}
}

// Localhost gets the same scheme exemption for an absolute http URL, and no
// origin waiver: a second loopback origin is refused by buildURL and never
// reached.
func TestDevelopmentHTTPHosts_LoopbackAbsoluteHTTPURLHeldToOrigin(t *testing.T) {
	base := newDevHostServer(t, false, nil)
	other := newDevHostServer(t, false, nil)
	client := NewClient(&Config{BaseURL: base.URL}, &StaticTokenProvider{Token: "secret"}, WithMaxRetries(1))
	if _, err := client.Get(context.Background(), base.URL+"/999/boards.json"); err != nil {
		t.Fatalf("same-origin absolute http loopback URL: %v", err)
	}
	if _, err := client.buildURL(other.URL + "/999/boards.json"); err == nil {
		t.Error("buildURL accepted an absolute URL on another loopback origin")
	}
	if _, err := client.Get(context.Background(), other.URL+"/999/boards.json"); err == nil {
		t.Error("absolute URL on another loopback origin was accepted")
	}
	if got := len(other.requests()); got != 0 {
		t.Errorf("the other loopback origin received %d requests, want none", got)
	}
	if got := len(base.requests()); got != 1 {
		t.Errorf("the base received %d requests, want 1", got)
	}
}

// A LAN self-host, as fizzy-cli or fizzy-mcp-server would list one: a bare
// name (dotted or single-label) or an IPv4 literal, listed without a port and
// reached on any. Each base sends its request over plain http with the bearer.
// A port belongs on the base URL, never on the entry (see
// TestDevelopmentHTTPHosts_MalformedEntriesRefused).
func TestDevelopmentHTTPHosts_LANSelfHost(t *testing.T) {
	for _, c := range []struct{ base, listed, host string }{
		{"http://fizzy.lan", "fizzy.lan", "fizzy.lan"},
		{"http://fizzy.lan:3006", "fizzy.lan", "fizzy.lan"},
		{"http://fizzybox:3006", "fizzybox", "fizzybox"},
		{"http://192.168.1.20", "192.168.1.20", "192.168.1.20"},
		{"http://192.168.1.20:3006", "192.168.1.20", "192.168.1.20"},
	} {
		srv := newDevHostServer(t, false, nil)
		client := NewClient(&Config{BaseURL: c.base}, &StaticTokenProvider{Token: "secret"},
			WithDevelopmentHTTPHosts(c.listed),
			WithTransport(devHostRoutes(map[string]*httptest.Server{c.host: srv.Server})),
			WithMaxRetries(1))
		if _, err := client.ForAccount("999").Get(context.Background(), "/boards.json"); err != nil {
			t.Errorf("base %q listing %q: %v", c.base, c.listed, err)
			continue
		}
		if got := srv.requests(); len(got) != 1 || got[0] != "Bearer secret" {
			t.Errorf("base %q listing %q: requests = %q, want one carrying the bearer", c.base, c.listed, got)
		}
	}
	// Listing the name doesn't list the address it resolves to, or the reverse.
	if r := constructionPanicWith("http://192.168.1.20:3006", WithDevelopmentHTTPHosts("fizzy.lan")); !isHTTPSRefusal(r) {
		t.Errorf("an unlisted LAN address: panic %v, want the HTTPS refusal", r)
	}
}

func TestDevelopmentHTTPHosts_BaseURLMatching(t *testing.T) {
	accepted := []struct{ base, listed string }{
		{"http://dev.test", "dev.test"},
		{"http://dev.test:3006", "dev.test"},       // any port
		{"http://DEV.Test:3006/", "dev.TEST"},      // case-insensitive both sides
		{"http://192.168.1.5:3006", "192.168.1.5"}, // IPv4 literal
		{"http://[fe80::1]:3006", "fe80::1"},       // IPv6 literal
		{"https://dev.test", "dev.test"},           // https is unaffected
		{"http://localhost:3006", "dev.test"},      // localhost unchanged
	}
	for _, c := range accepted {
		if r := constructionPanicWith(c.base, WithDevelopmentHTTPHosts(c.listed)); r != nil {
			t.Errorf("base %q listing %q panicked: %v", c.base, c.listed, r)
		}
	}
	refused := []struct{ base, listed string }{
		{"http://other.test", "dev.test"},          // listing A does not admit B
		{"http://x.dev.test", "dev.test"},          // no subdomain match
		{"http://dev.test.evil", "dev.test"},       // no prefix match
		{"http://dev.test@evil.test/", "dev.test"}, // userinfo is not the host
		{"http://dev.test", ""},                    // no option: unchanged
	}
	for _, c := range refused {
		var opts []ClientOption
		if c.listed != "" {
			opts = append(opts, WithDevelopmentHTTPHosts(c.listed))
		}
		if r := constructionPanicWith(c.base, opts...); !isHTTPSRefusal(r) {
			t.Errorf("base %q listing %q: panic %v, want the HTTPS refusal", c.base, c.listed, r)
		}
	}
}

func TestDevelopmentHTTPHosts_MalformedEntriesRefused(t *testing.T) {
	for _, entry := range []string{"", "http://dev.test", "dev.test:3006", "dev.test/path", "*", "*.dev.test", "user@dev.test", ".dev.test", "dev..test"} {
		// An https base, so the only thing that can panic is the entry.
		r := constructionPanicWith("https://fizzy.do", WithDevelopmentHTTPHosts("ok.test", entry))
		if !isUsagePanic(r) {
			t.Errorf("entry %q: panic %v, want a usage *Error", entry, r)
		}
	}
}

func TestDevelopmentHTTPHosts_RepeatedOptionsAccumulate(t *testing.T) {
	c := NewClient(&Config{BaseURL: "https://fizzy.do"}, &StaticTokenProvider{Token: "t"},
		WithDevelopmentHTTPHosts("B.test"), WithDevelopmentHTTPHosts("a.test", "b.test"))
	if got := strings.Join(c.DevelopmentHTTPHosts(), ","); got != "a.test,b.test" {
		t.Errorf("DevelopmentHTTPHosts() = %q", got)
	}
	if got := NewClient(&Config{BaseURL: "https://fizzy.do"}, &StaticTokenProvider{Token: "t"}).DevelopmentHTTPHosts(); got != nil {
		t.Errorf("default DevelopmentHTTPHosts() = %q, want nil", got)
	}
}

// A listed host is exempt from HTTPS only: an absolute URL, a Link or a
// redirect to ANOTHER listed host is refused, and that host never sees the
// bearer.
func TestDevelopmentHTTPHosts_CrossOriginToAnotherListedHostRefused(t *testing.T) {
	storage := newDevHostServer(t, false, nil)
	api := newDevHostServer(t, false, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/999/redirect" {
			http.Redirect(w, r, "http://storage.dev.test/landing", http.StatusFound)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("Link", "<http://storage.dev.test/999/boards.json?page=2>; rel=\"next\"")
		fmt.Fprint(w, `[{"id":"1"}]`)
	})
	client := NewClient(&Config{BaseURL: "http://dev.test"}, &StaticTokenProvider{Token: "secret"},
		WithDevelopmentHTTPHosts("dev.test", "storage.dev.test"),
		WithTransport(devHostRoutes(map[string]*httptest.Server{"dev.test": api.Server, "storage.dev.test": storage.Server})),
		WithMaxRetries(1))
	ac := client.ForAccount("999")

	// buildURL refuses it itself, not only the per-request backstop behind it.
	if _, err := client.buildURL("http://storage.dev.test/999/boards.json"); err == nil {
		t.Error("buildURL accepted an absolute URL to another listed host")
	}
	_, err := ac.Get(context.Background(), "http://storage.dev.test/999/boards.json")
	var e *Error
	if !errors.As(err, &e) || e.Code != CodeUsage || !strings.Contains(e.Message, "must be on the Fizzy origin") {
		t.Errorf("absolute URL to another listed host: err = %v, want the API-origin usage refusal", err)
	}
	if _, err := ac.GetAll(context.Background(), "/boards.json"); err == nil || !strings.Contains(err.Error(), "different origin") {
		t.Errorf("GetAll following a Link to another listed host: err = %v, want a different-origin refusal", err)
	}
	if _, err := ac.Get(context.Background(), "/redirect"); err == nil || !strings.Contains(err.Error(), "redirect off the Fizzy origin") {
		t.Errorf("redirect to another listed host: err = %v, want the cross-origin redirect refusal", err)
	}
	if got := storage.requests(); len(got) != 0 {
		t.Fatalf("the other listed host received %d requests (%q), want none", len(got), got)
	}
	if got := len(api.requests()); got != 2 {
		t.Errorf("base host received %d requests, want 2 (the first page and the redirect)", got)
	}
}

// An https base keeps refusing a downgrade to a listed http host, by Link, by
// redirect and by absolute URL.
func TestDevelopmentHTTPHosts_HTTPSBaseDowngradeRefused(t *testing.T) {
	plain := newDevHostServer(t, false, nil)
	secure := newDevHostServer(t, true, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/999/redirect" {
			http.Redirect(w, r, "http://dev.test/landing", http.StatusFound)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("Link", "<http://dev.test/999/boards.json?page=2>; rel=\"next\"")
		fmt.Fprint(w, `[{"id":"1"}]`)
	})
	// dev.test:443 is the TLS server, dev.test:80 the plain one.
	tr := &http.Transport{
		DialContext: func(ctx context.Context, network, addr string) (net.Conn, error) {
			srv := plain.Server
			if _, port, _ := net.SplitHostPort(addr); port == "443" {
				srv = secure.Server
			}
			var d net.Dialer
			return d.DialContext(ctx, network, srv.Listener.Addr().String())
		},
		TLSClientConfig: &tls.Config{InsecureSkipVerify: true}, // #nosec G402 -- test servers
	}
	client := NewClient(&Config{BaseURL: "https://dev.test"}, &StaticTokenProvider{Token: "secret"},
		WithDevelopmentHTTPHosts("dev.test"), WithTransport(tr), WithMaxRetries(1))
	ac := client.ForAccount("999")

	if _, err := ac.GetAll(context.Background(), "/boards.json"); err == nil || !strings.Contains(err.Error(), "different origin") {
		t.Errorf("Link from an https base down to a listed http host: err = %v, want a different-origin refusal", err)
	}
	if _, err := ac.Get(context.Background(), "/redirect"); err == nil || !strings.Contains(err.Error(), "redirect off the Fizzy origin") {
		t.Errorf("redirect from an https base down to a listed http host: err = %v, want the cross-origin redirect refusal", err)
	}
	if _, err := ac.Get(context.Background(), "http://dev.test/999/boards.json"); err == nil || !strings.Contains(err.Error(), "must be on the Fizzy origin") {
		t.Errorf("absolute http URL on an https base: err = %v, want the API-origin refusal", err)
	}
	if got := plain.requests(); len(got) != 0 {
		t.Fatalf("the http listener received %d requests, want none", len(got))
	}
	if got := len(secure.requests()); got != 2 {
		t.Errorf("the https listener received %d requests, want 2", got)
	}
}

func TestPermitsCleartext(t *testing.T) {
	c := NewClient(&Config{BaseURL: "https://fizzy.do"}, &StaticTokenProvider{Token: "t"}, WithDevelopmentHTTPHosts("dev.test"))
	for raw, want := range map[string]bool{
		"http://dev.test:3006/x":    true,
		"http://DEV.TEST/x":         true,
		"http://localhost/x":        true,
		"http://x.dev.test/x":       false,
		"http://dev.test@evil.test": false,
		"ws://dev.test/cable":       false,
		"ftp://dev.test/x":          false,
		"http://other.test/x":       false,
	} {
		if got := permitsCleartext(raw, c.devHosts); got != want {
			t.Errorf("permitsCleartext(%q) = %v, want %v", raw, got, want)
		}
	}
}

// The executor paths: a WithExecutor client and a DefaultExecutor accept a
// listed http base, and the default executor's localhost latitude (a loopback
// URL of any origin) is not extended to the listed hosts.
func TestDevelopmentHTTPHosts_Executors(t *testing.T) {
	storage := newDevHostServer(t, false, nil)
	api := newDevHostServer(t, false, nil)
	routes := devHostRoutes(map[string]*httptest.Server{"dev.test": api.Server, "storage.dev.test": storage.Server})
	listed := WithDevelopmentHTTPHosts("dev.test", "storage.dev.test")

	if r := devHostPanic(func() { NewDefaultExecutor(&Config{BaseURL: "http://other.test"}, nil, listed) }); !isHTTPSRefusal(r) {
		t.Errorf("NewDefaultExecutor on an unlisted http base: panic %v, want the HTTPS refusal", r)
	}

	def := NewDefaultExecutor(&Config{BaseURL: "http://dev.test:3006"}, &StaticTokenProvider{Token: "secret"},
		listed, WithTransport(routes), WithMaxRetries(1))
	resp, err := def.Execute(context.Background(), &ExecutorRequest{
		Method: "GET", URL: mustParseURL(t, "http://dev.test:3006/999/boards.json"), Header: http.Header{}, Idempotent: true,
	})
	if err != nil {
		t.Fatalf("DefaultExecutor on the listed base: %v", err)
	}
	_ = resp.Body.Close()

	resp, err = def.Execute(context.Background(), &ExecutorRequest{
		Method: "GET", URL: mustParseURL(t, "http://storage.dev.test:3006/999/boards.json"), Header: http.Header{}, Idempotent: true,
	})
	if resp != nil {
		_ = resp.Body.Close()
	}
	var e *Error
	if !errors.As(err, &e) || e.Code != CodeUsage || !strings.Contains(e.Message, "sends only API requests") {
		t.Errorf("DefaultExecutor to another listed host: err = %v, want the API-origin usage refusal", err)
	}

	// A WithExecutor client constructs on the listed base and hands its
	// executor the request; the app executor delegates to the default one.
	client := NewClient(&Config{BaseURL: "http://dev.test:3006"}, nil, listed, WithExecutor(def))
	if _, err := client.ForAccount("999").Get(context.Background(), "/boards.json"); err != nil {
		t.Fatalf("WithExecutor client on the listed base: %v", err)
	}

	if got := storage.requests(); len(got) != 0 {
		t.Fatalf("the other listed host received %d requests (%q), want none", len(got), got)
	}
	if got := api.requests(); len(got) != 2 || got[0] != "Bearer secret" || got[1] != "Bearer secret" {
		t.Errorf("base host requests = %q, want two carrying the bearer", got)
	}
}

// MagicLinkFlow takes the same list for its own base URL check, so a CLI can
// sign in to a Fizzy on the LAN; without it, or listing another host, the
// flow still refuses http.
func TestDevelopmentHTTPHosts_MagicLinkFlow(t *testing.T) {
	sessions := fizzySessions(t, "pend-1")
	httpClient := &http.Client{Transport: devHostRoutes(map[string]*httptest.Server{"fizzy.10.0.1.1.nip.io": sessions})}
	base := "http://fizzy.10.0.1.1.nip.io:3006"

	flow := NewMagicLinkFlow(base, httpClient, WithMagicLinkDevelopmentHTTPHosts("FIZZY.10.0.1.1.nip.io"))
	if _, err := flow.CreateSession(context.Background(), "jane@example.com"); err != nil {
		t.Fatalf("CreateSession: %v", err)
	}
	session, err := flow.RedeemMagicLink(context.Background(), "ABC123")
	if err != nil || session.SessionToken != "st-1" {
		t.Fatalf("RedeemMagicLink = %v, %v; want st-1", session, err)
	}

	// The executor-backed flow builds its clients with the same hosts.
	app := ExecutorFunc(func(ctx context.Context, req *ExecutorRequest) (*http.Response, error) {
		return nil, errors.New("not sent")
	})
	if r := devHostPanic(func() {
		NewMagicLinkFlow(base, nil, WithMagicLinkExecutor(app), WithMagicLinkDevelopmentHTTPHosts("fizzy.10.0.1.1.nip.io"))
	}); r != nil {
		t.Errorf("executor-backed flow on a listed host panicked: %v", r)
	}

	if r := devHostPanic(func() { NewMagicLinkFlow(base, httpClient) }); !isHTTPSRefusal(r) {
		t.Errorf("flow without the option: panic %v, want the HTTPS refusal", r)
	}
	if r := devHostPanic(func() {
		NewMagicLinkFlow("http://storage.fizzy.10.0.1.1.nip.io:3006", httpClient, WithMagicLinkDevelopmentHTTPHosts("fizzy.10.0.1.1.nip.io"))
	}); !isHTTPSRefusal(r) {
		t.Errorf("flow on a subdomain of the listed host: panic %v, want the HTTPS refusal", r)
	}
	if r := devHostPanic(func() {
		NewMagicLinkFlow("https://fizzy.do", nil, WithMagicLinkDevelopmentHTTPHosts("http://fizzy.10.0.1.1.nip.io"))
	}); !isUsagePanic(r) {
		t.Errorf("flow with a malformed entry: panic %v, want a usage *Error", r)
	}
}
