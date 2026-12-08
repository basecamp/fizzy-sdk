package fizzy

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"testing/iotest"
	"time"
)

// --- Content-MD5 -----------------------------------------------------------

type md5Vectors struct {
	Cases []struct {
		Name   string  `json:"name"`
		UTF8   *string `json:"utf8"`
		Repeat *struct {
			Byte  string `json:"byte"`
			Count int    `json:"count"`
		} `json:"repeat"`
		ContentMD5 string `json:"contentMD5"`
	} `json:"cases"`
}

// TestContentMD5Vectors checks the incremental hash against the shared
// vectors three ways: whole, a byte at a time, and 7 bytes, 64, then the rest.
func TestContentMD5Vectors(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("..", "..", "..", "conformance", "vectors", "content-md5.json"))
	if err != nil {
		t.Fatal(err)
	}
	var v md5Vectors
	if err := json.Unmarshal(raw, &v); err != nil {
		t.Fatal(err)
	}
	if len(v.Cases) < 10 {
		t.Fatalf("only %d vectors", len(v.Cases))
	}
	for _, c := range v.Cases {
		var input []byte
		switch {
		case c.UTF8 != nil:
			input = []byte(*c.UTF8)
		case c.Repeat != nil && len(c.Repeat.Byte) == 1:
			input = bytes.Repeat([]byte(c.Repeat.Byte), c.Repeat.Count)
		default:
			t.Fatalf("%s: neither utf8 nor a one-byte repeat", c.Name)
		}
		ways := map[string][][]byte{"whole": {input}}
		var single [][]byte
		for i := range input {
			single = append(single, input[i:i+1])
		}
		ways["byte at a time"] = single
		uneven := make([][]byte, 0, 3)
		rest := input
		for _, n := range []int{7, 64} {
			n = min(n, len(rest))
			uneven = append(uneven, rest[:n])
			rest = rest[n:]
		}
		ways["7/64/rest"] = append(uneven, rest)
		for way, chunks := range ways {
			h := newContentMD5()
			for _, chunk := range chunks {
				_, _ = h.Write(chunk)
			}
			if got := h.Sum(); got != c.ContentMD5 {
				t.Errorf("%s (%s): got %s, want %s", c.Name, way, got, c.ContentMD5)
			}
			if h.Len() != int64(len(input)) {
				t.Errorf("%s (%s): counted %d bytes, want %d", c.Name, way, h.Len(), len(input))
			}
		}
	}
}

// --- harness -----------------------------------------------------------------

const (
	helloMD5     = "u5DT3gEmPtJ7lZyy7/An+Q==" // "hello upload"
	emptyMD5     = "1B2M2Y8AsgTpgAmY7PhCfg=="
	uploadSecret = "SECRETSIG"
)

type upRecord struct {
	Method           string
	Path             string
	RawQuery         string
	Header           http.Header
	Body             []byte
	ContentLength    int64
	TransferEncoding []string
}

// upServer is the API (it answers the create) and, unless a test points the
// direct upload elsewhere, the Disk service on the same origin (it answers each
// PUT with the next of puts, else 204).
type upServer struct {
	srv  *httptest.Server
	mu   sync.Mutex
	reqs []upRecord
	// putURL is the direct_upload.url the create answers, given the origin.
	putURL func(origin string) string
	// create, when set, is the whole create answer, given the origin.
	create      func(origin string) string
	createCode  int
	putHeaders  map[string]string
	puts        []func(w http.ResponseWriter, r *http.Request)
	putsAnswerd int
}

func newUpServer(t *testing.T) *upServer {
	t.Helper()
	s := &upServer{
		putURL: func(origin string) string {
			return origin + "/rails/active_storage/disk/TOKEN/logo.png?X-Amz-Signature=" + uploadSecret
		},
		putHeaders: map[string]string{"Content-Type": "image/png", "Content-MD5": helloMD5},
		createCode: 200,
	}
	s.srv = httptest.NewServer(http.HandlerFunc(s.serve))
	t.Cleanup(s.srv.Close)
	return s
}

func (s *upServer) serve(w http.ResponseWriter, r *http.Request) {
	body, _ := io.ReadAll(r.Body)
	s.mu.Lock()
	s.reqs = append(s.reqs, upRecord{r.Method, r.URL.Path, r.URL.RawQuery, r.Header.Clone(), body, r.ContentLength, r.TransferEncoding})
	s.mu.Unlock()
	origin := "http://" + r.Host
	if r.Method == http.MethodPost {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(s.createCode)
		if s.create != nil {
			_, _ = w.Write([]byte(s.create(origin)))
			return
		}
		_, _ = w.Write([]byte(createAnswer(s.putURL(origin), s.putHeaders)))
		return
	}
	s.mu.Lock()
	var answer func(http.ResponseWriter, *http.Request)
	if s.putsAnswerd < len(s.puts) {
		answer = s.puts[s.putsAnswerd]
	}
	s.putsAnswerd++
	s.mu.Unlock()
	if answer == nil {
		w.WriteHeader(http.StatusNoContent)
		return
	}
	answer(w, r)
}

func (s *upServer) requests() []upRecord {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]upRecord(nil), s.reqs...)
}

func status(code int, headers ...string) func(http.ResponseWriter, *http.Request) {
	return func(w http.ResponseWriter, _ *http.Request) {
		for i := 0; i+1 < len(headers); i += 2 {
			w.Header().Set(headers[i], headers[i+1])
		}
		w.WriteHeader(code)
	}
}

func createAnswer(putURL string, headers map[string]string) string {
	answer := map[string]any{
		"id": "blob-1", "key": "k1", "filename": "logo.png", "content_type": "image/png",
		"byte_size": 12, "checksum": helloMD5,
		"direct_upload": map[string]any{"url": putURL, "headers": headers},
		"signed_id":     "signed-123", "attachable_sgid": "sgid-456",
	}
	b, _ := json.Marshal(answer)
	return string(b)
}

func upAccount(s *upServer, opts ...ClientOption) *AccountClient {
	opts = append([]ClientOption{WithBaseDelay(time.Millisecond), WithMaxJitter(time.Millisecond)}, opts...)
	return NewClient(&Config{BaseURL: s.srv.URL}, &StaticTokenProvider{Token: "test-token"}, opts...).ForAccount("999")
}

func hello() *RequestBody { return BytesBody("", []byte("hello upload")) }

func pngOpts() *UploadOptions { return &UploadOptions{Filename: "logo.png", ContentType: "image/png"} }

// recordingHooks records every request URL and retry the hooks see.
type recordingHooks struct {
	NoopHooks
	mu      sync.Mutex
	urls    []string
	retries int
	errs    []string
}

func (h *recordingHooks) OnRequestStart(ctx context.Context, info RequestInfo) context.Context {
	h.mu.Lock()
	h.urls = append(h.urls, info.Method+" "+info.URL)
	h.mu.Unlock()
	return ctx
}

func (h *recordingHooks) OnRequestEnd(_ context.Context, _ RequestInfo, r RequestResult) {
	if r.Error != nil {
		h.mu.Lock()
		h.errs = append(h.errs, r.Error.Error())
		h.mu.Unlock()
	}
}

func (h *recordingHooks) OnRetry(context.Context, RequestInfo, int, error) {
	h.mu.Lock()
	h.retries++
	h.mu.Unlock()
}

// rendered is every rendering of err (renderings, security_test.go) in one string.
func rendered(err error) string { return strings.Join(renderings(err), "\n") }

// --- the composite -----------------------------------------------------------

func TestUploadCreatesThenPutsExactly(t *testing.T) {
	s := newUpServer(t)
	uploaded, err := upAccount(s).Uploads().Upload(context.Background(), hello(), pngOpts())
	if err != nil {
		t.Fatalf("Upload: %v", err)
	}
	reqs := s.requests()
	if len(reqs) != 2 {
		t.Fatalf("%d requests, want 2", len(reqs))
	}

	create := reqs[0]
	if create.Method != http.MethodPost || create.Path != "/999/rails/active_storage/direct_uploads" {
		t.Errorf("create = %s %s", create.Method, create.Path)
	}
	var sent map[string]map[string]any
	if err := json.Unmarshal(create.Body, &sent); err != nil {
		t.Fatal(err)
	}
	want := map[string]any{"filename": "logo.png", "content_type": "image/png", "byte_size": float64(12), "checksum": helloMD5}
	if !reflect.DeepEqual(sent["blob"], want) {
		t.Errorf("create blob = %v, want %v", sent["blob"], want)
	}

	put := reqs[1]
	if put.Method != http.MethodPut || put.Path != "/rails/active_storage/disk/TOKEN/logo.png" || put.RawQuery != "X-Amz-Signature="+uploadSecret {
		t.Errorf("put = %s %s?%s", put.Method, put.Path, put.RawQuery)
	}
	if string(put.Body) != "hello upload" {
		t.Errorf("put body = %q", put.Body)
	}
	if put.ContentLength != 12 || len(put.TransferEncoding) != 0 {
		t.Errorf("framing: Content-Length %d, Transfer-Encoding %v", put.ContentLength, put.TransferEncoding)
	}
	// Exactly the direct upload's headers, Content-Length and User-Agent.
	names := make([]string, 0, len(put.Header))
	for name := range put.Header {
		names = append(names, name)
	}
	sort.Strings(names)
	if got := strings.Join(names, ","); got != "Content-Length,Content-Md5,Content-Type,User-Agent" {
		t.Errorf("put headers = %s", got)
	}
	if put.Header.Get("Content-Md5") != helloMD5 || put.Header.Get("Content-Type") != "image/png" ||
		put.Header.Get("Content-Length") != "12" || put.Header.Get("User-Agent") != DefaultUserAgent {
		t.Errorf("put header values = %v", put.Header)
	}

	wantFile := &UploadedFile{SignedID: "signed-123", AttachableSGID: "sgid-456", Filename: "logo.png", ContentType: "image/png", ByteSize: 12}
	if !reflect.DeepEqual(uploaded, wantFile) {
		t.Errorf("uploaded = %+v", uploaded)
	}
}

func TestUploadSendsDirectUploadHeadersVerbatim(t *testing.T) {
	s := newUpServer(t)
	s.putHeaders = map[string]string{
		"Content-Type":          "image/png",
		"Content-MD5":           helloMD5,
		"Content-Disposition":   `inline; filename="logo.png"`,
		"x-amz-meta-custom_key": "v1",
		"Host":                  "evil.example",
		"Content-Length":        "999",
		"Transfer-Encoding":     "chunked",
		"Connection":            "close",
	}
	if _, err := upAccount(s).Uploads().Upload(context.Background(), hello(), pngOpts()); err != nil {
		t.Fatal(err)
	}
	put := s.requests()[1]
	if put.Header.Get("Content-Disposition") != `inline; filename="logo.png"` || put.Header.Get("X-Amz-Meta-Custom_key") != "v1" {
		t.Errorf("headers = %v", put.Header)
	}
	if put.ContentLength != 12 || len(put.TransferEncoding) != 0 || put.Header.Get("Connection") != "" {
		t.Errorf("a framing header from the answer reached the wire: %v", put)
	}
}

func TestUploadPutCarriesNoCredentials(t *testing.T) {
	cases := map[string][]ClientOption{
		"bearer": nil,
		"cookie": {WithAuthStrategy(&CookieAuth{TokenProvider: &StaticTokenProvider{Token: "test-token"}})},
		// A caller transport that adds a credential to everything it sends:
		// the storage PUT never goes through it.
		"caller transport": {WithTransport(roundTripFunc(func(r *http.Request) (*http.Response, error) {
			r = r.Clone(r.Context())
			r.Header.Set("X-Api-Key", "leak")
			r.Header.Set("Proxy-Authorization", "Basic leak")
			return http.DefaultTransport.RoundTrip(r)
		}))},
		"caller http client": {WithHTTPClient(&http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
			r = r.Clone(r.Context())
			r.Header.Set("X-Api-Key", "leak")
			return http.DefaultTransport.RoundTrip(r)
		})})},
	}
	for name, opts := range cases {
		t.Run(name, func(t *testing.T) {
			s := newUpServer(t)
			if _, err := upAccount(s, opts...).Uploads().Upload(context.Background(), hello(), pngOpts()); err != nil {
				t.Fatal(err)
			}
			reqs := s.requests()
			if len(reqs) != 2 {
				t.Fatalf("%d requests", len(reqs))
			}
			if reqs[0].Header.Get("Authorization") == "" && reqs[0].Header.Get("Cookie") == "" {
				t.Errorf("the create carried no credential: %v", reqs[0].Header)
			}
			for _, h := range []string{"Authorization", "Cookie", "X-Api-Key", "Proxy-Authorization"} {
				if v := reqs[1].Header.Values(h); len(v) > 0 {
					t.Errorf("the PUT carried %s: %v", h, v)
				}
			}
		})
	}
}

func TestUploadUnderAnAppExecutor(t *testing.T) {
	s := newUpServer(t)
	var executed atomic.Int32
	exec := ExecutorFunc(func(ctx context.Context, req *ExecutorRequest) (*http.Response, error) {
		executed.Add(1)
		hr, err := req.NewHTTPRequest(ctx)
		if err != nil {
			return nil, err
		}
		hr.Header.Set("Authorization", "Bearer app-token")
		hr.Header.Set("Cookie", "session_token=app")
		return http.DefaultTransport.RoundTrip(hr)
	})
	account := NewClient(&Config{BaseURL: s.srv.URL}, nil, WithExecutor(exec)).ForAccount("999")
	if _, err := account.Uploads().Upload(context.Background(), hello(), pngOpts()); err != nil {
		t.Fatal(err)
	}
	if n := executed.Load(); n != 1 {
		t.Errorf("executor ran %d times, want 1 (the create alone)", n)
	}
	reqs := s.requests()
	if len(reqs) != 2 || reqs[0].Header.Get("Authorization") != "Bearer app-token" {
		t.Fatalf("requests = %+v", reqs)
	}
	if reqs[1].Header.Get("Authorization") != "" || reqs[1].Header.Get("Cookie") != "" {
		t.Errorf("the PUT carried the executor's credentials: %v", reqs[1].Header)
	}
}

func TestUploadRequestOptionsReachTheCreateOnly(t *testing.T) {
	s := newUpServer(t)
	ctx := WithRequestOptions(context.Background(), RequestOptions{Header: http.Header{"X-Request-Tag": {"sync-42"}}})
	if _, err := upAccount(s).Uploads().Upload(ctx, hello(), pngOpts()); err != nil {
		t.Fatal(err)
	}
	reqs := s.requests()
	if reqs[0].Header.Get("X-Request-Tag") != "sync-42" {
		t.Errorf("create lacks the caller header")
	}
	if reqs[1].Header.Get("X-Request-Tag") != "" {
		t.Errorf("the caller header reached the PUT")
	}
}

func TestUploadHooksSeeTheCreateOnly(t *testing.T) {
	s := newUpServer(t)
	s.puts = []func(http.ResponseWriter, *http.Request){status(503), status(204)}
	hooks := &recordingHooks{}
	if _, err := upAccount(s, WithHooks(hooks)).Uploads().Upload(context.Background(), hello(), pngOpts()); err != nil {
		t.Fatal(err)
	}
	if len(hooks.urls) != 1 || !strings.HasPrefix(hooks.urls[0], "POST ") {
		t.Errorf("hooks saw %v, want the create alone", hooks.urls)
	}
	if hooks.retries != 0 {
		t.Errorf("OnRetry fired %d times for the storage PUT", hooks.retries)
	}
	if len(s.requests()) != 3 {
		t.Errorf("%d requests, want 3", len(s.requests()))
	}
}

func TestUploadDoesNotFollowARedirect(t *testing.T) {
	var foreign atomic.Int32
	elsewhere := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		foreign.Add(1)
		w.WriteHeader(204)
	}))
	defer elsewhere.Close()
	for _, code := range []int{301, 302, 303, 307, 308} {
		for _, loc := range []string{elsewhere.URL + "/elsewhere?X-Amz-Signature=LOCSECRET", "http://[::1%zz/LOCSECRET"} {
			s := newUpServer(t)
			s.puts = []func(http.ResponseWriter, *http.Request){status(code, "Location", loc)}
			_, err := upAccount(s).Uploads().Upload(context.Background(), hello(), pngOpts())
			e := asError(t, err)
			if e.Code != CodeAPI || e.HTTPStatus != code || e.Retryable {
				t.Errorf("%d: error = %+v", code, e)
			}
			if r := rendered(err); strings.Contains(r, "LOCSECRET") || strings.Contains(r, uploadSecret) {
				t.Errorf("%d: error renders the URL: %s", code, r)
			}
			if n := len(s.requests()); n != 2 {
				t.Errorf("%d: %d requests, want 2 (no resend)", code, n)
			}
		}
	}
	if foreign.Load() != 0 {
		t.Errorf("the redirect was followed %d times", foreign.Load())
	}
}

func TestUploadRefusesAnUnsafeURLBeforeThePut(t *testing.T) {
	cases := map[string]string{
		"plain http off localhost": "http://storage.example.test/bucket/key?X-Amz-Signature=" + uploadSecret,
		"userinfo":                 "https://user:" + uploadSecret + "@storage.example.test/bucket/key",
		"userinfo on localhost":    "http://user:" + uploadSecret + "@127.0.0.1:1/key",
		"relative":                 "/rails/active_storage/disk/" + uploadSecret,
		"no host":                  "https:///bucket/" + uploadSecret,
		"other scheme":             "ftp://storage.example.test/" + uploadSecret,
		"unparsable":               "https://storage.example.test:bad/" + uploadSecret,
	}
	for name, u := range cases {
		t.Run(name, func(t *testing.T) {
			s := newUpServer(t)
			s.putURL = func(string) string { return u }
			_, err := upAccount(s).Uploads().Upload(context.Background(), hello(), pngOpts())
			e := asError(t, err)
			if e.Code != CodeUsage || !strings.Contains(e.Error(), "direct_upload.url") {
				t.Errorf("error = %v (%s)", e, e.Code)
			}
			if strings.Contains(rendered(err), uploadSecret) {
				t.Errorf("error renders the URL: %s", rendered(err))
			}
			if n := len(s.requests()); n != 1 {
				t.Errorf("%d requests, want the create alone", n)
			}
		})
	}
}

func TestUploadAllowsAPlainHTTPLocalhostURLOffTheAPIOrigin(t *testing.T) {
	storage := newUpServer(t) // a second origin on 127.0.0.1, like a dev minio
	s := newUpServer(t)
	s.putURL = func(string) string { return storage.srv.URL + "/bucket/key?X-Amz-Signature=x" }
	if _, err := upAccount(s).Uploads().Upload(context.Background(), hello(), pngOpts()); err != nil {
		t.Fatal(err)
	}
	if len(s.requests()) != 1 || len(storage.requests()) != 1 || storage.requests()[0].Method != http.MethodPut {
		t.Errorf("api %d, storage %d requests", len(s.requests()), len(storage.requests()))
	}
	if storage.requests()[0].Header.Get("Authorization") != "" {
		t.Errorf("the foreign PUT carried Authorization")
	}
}

// A development host (WithDevelopmentHTTPHosts) is let through over plain http
// exactly as the base URL is, and an unlisted host is still refused before any
// PUT.
func TestUploadHonoursDevelopmentHTTPHosts(t *testing.T) {
	for _, c := range []struct {
		host string
		ok   bool
	}{{"storage.dev.test", true}, {"STORAGE.dev.test", true}, {"other.dev.test", false}, {"sub.storage.dev.test", false}} {
		t.Run(c.host, func(t *testing.T) {
			s := newUpServer(t)
			s.putURL = func(string) string { return "http://" + c.host + ":3006/bucket/key?X-Amz-Signature=" + uploadSecret }
			client := NewClient(&Config{BaseURL: s.srv.URL}, &StaticTokenProvider{Token: "t"},
				WithDevelopmentHTTPHosts("storage.dev.test"))
			var puts []*http.Request
			client.storageTransport = roundTripFunc(func(r *http.Request) (*http.Response, error) {
				if r.Body != nil {
					_, _ = io.Copy(io.Discard, r.Body)
					_ = r.Body.Close()
				}
				puts = append(puts, r)
				return &http.Response{StatusCode: http.StatusNoContent, Body: http.NoBody, Request: r}, nil
			})
			_, err := client.ForAccount("999").Uploads().Upload(context.Background(), hello(), pngOpts())
			if c.ok {
				if err != nil {
					t.Fatal(err)
				}
				if len(puts) != 1 || puts[0].Method != http.MethodPut || puts[0].URL.Scheme != "http" || puts[0].URL.Host != c.host+":3006" {
					t.Errorf("puts = %v", puts)
				}
				return
			}
			if e := asError(t, err); e.Code != CodeUsage || !strings.Contains(e.Error(), "direct_upload.url") {
				t.Errorf("error = %v (%s)", e, e.Code)
			}
			if strings.Contains(rendered(err), uploadSecret) {
				t.Errorf("error renders the URL: %s", rendered(err))
			}
			if len(puts) != 0 || len(s.requests()) != 1 {
				t.Errorf("%d PUTs, %d API requests; want the create alone", len(puts), len(s.requests()))
			}
		})
	}
}

func TestUploadOverHTTPS(t *testing.T) {
	var put upRecord
	storage := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		put = upRecord{Method: r.Method, Header: r.Header.Clone(), Body: body, ContentLength: r.ContentLength}
		w.WriteHeader(200)
	}))
	defer storage.Close()
	s := newUpServer(t)
	s.putURL = func(string) string { return storage.URL + "/bucket/key?X-Amz-Signature=x" }
	c := NewClient(&Config{BaseURL: s.srv.URL}, &StaticTokenProvider{Token: "t"})
	c.storageTransport = storage.Client().Transport
	if _, err := c.ForAccount("999").Uploads().Upload(context.Background(), hello(), pngOpts()); err != nil {
		t.Fatal(err)
	}
	if put.Method != http.MethodPut || string(put.Body) != "hello upload" || put.Header.Get("Authorization") != "" {
		t.Errorf("put = %+v", put)
	}
}

func TestUploadRefusesAnIncompleteCreateAnswer(t *testing.T) {
	cases := map[string]func(origin string) string{
		"no signed_id": func(o string) string {
			return strings.Replace(createAnswer(o+"/k", nil), `"signed_id":"signed-123"`, `"signed_id":""`, 1)
		},
		"no attachable_sgid": func(o string) string {
			return strings.Replace(createAnswer(o+"/k", nil), `"attachable_sgid":"sgid-456"`, `"attachable_sgid":""`, 1)
		},
		"no url":            func(string) string { return createAnswer("", nil) },
		"no direct_upload":  func(string) string { return `{"signed_id":"s","attachable_sgid":"a"}` },
		"not an object":     func(string) string { return `["x"]` },
		"wrong typed url":   func(string) string { return `{"signed_id":"s","attachable_sgid":"a","direct_upload":{"url":7}}` },
		"unsendable header": func(o string) string { return createAnswer(o+"/k", map[string]string{"X-Bad": "a\nb"}) },
		"bad header name":   func(o string) string { return createAnswer(o+"/k", map[string]string{"X Bad": "a"}) },
	}
	for name, create := range cases {
		t.Run(name, func(t *testing.T) {
			s := newUpServer(t)
			s.create = create
			_, err := upAccount(s).Uploads().Upload(context.Background(), hello(), pngOpts())
			if e := asError(t, err); e.Code != CodeAPI {
				t.Errorf("code = %s (%v)", e.Code, e)
			}
			if n := len(s.requests()); n != 1 {
				t.Errorf("%d requests, want 1", n)
			}
		})
	}
}

func TestUploadTheCreateIsNotResent(t *testing.T) {
	s := newUpServer(t)
	s.createCode = 503
	_, err := upAccount(s).Uploads().Upload(context.Background(), hello(), pngOpts())
	if err == nil || len(s.requests()) != 1 {
		t.Errorf("err %v, %d requests", err, len(s.requests()))
	}
}

func TestUploadErrorsCarryHintsAndNeverTheURL(t *testing.T) {
	cases := []struct {
		status int
		code   string
		hint   string
	}{
		{403, CodeForbidden, uploadForbiddenHint},
		{404, CodeNotFound, uploadNotFoundHint},
		{422, CodeValidation, uploadMismatchHint},
		{401, CodeAuth, ""},
		{400, CodeAPI, ""},
		{500, CodeAPI, ""},
	}
	for _, c := range cases {
		t.Run(fmt.Sprint(c.status), func(t *testing.T) {
			s := newUpServer(t)
			s.puts = []func(http.ResponseWriter, *http.Request){func(w http.ResponseWriter, r *http.Request) {
				w.Header().Set("Content-Type", "application/xml")
				w.WriteHeader(c.status)
				// S3 restates the signed request in its error document.
				_, _ = io.WriteString(w, `<Error><Message>bad</Message><CanonicalRequest>PUT /k X-Amz-Signature=`+uploadSecret+`</CanonicalRequest></Error>`)
			}}
			var logs bytes.Buffer
			hooks := &recordingHooks{}
			account := upAccount(s, WithHooks(hooks), WithLogger(slog.New(slog.NewTextHandler(&logs, &slog.HandlerOptions{Level: slog.LevelDebug}))))
			_, err := account.Uploads().Upload(context.Background(), hello(), pngOpts())
			e := asError(t, err)
			if e.Code != c.code || e.HTTPStatus != c.status || e.Hint != c.hint || e.Retryable {
				t.Errorf("error = %+v", e)
			}
			for where, text := range map[string]string{"error": rendered(err), "logs": logs.String(), "hooks": strings.Join(append(hooks.urls, hooks.errs...), "\n")} {
				if strings.Contains(text, uploadSecret) || strings.Contains(text, "TOKEN") {
					t.Errorf("%s render the signed URL: %s", where, text)
				}
			}
			if n := len(s.requests()); n != 2 {
				t.Errorf("%d requests, want 2", n)
			}
		})
	}
}

func TestUploadResendsIdenticalBytesAndHeaders(t *testing.T) {
	s := newUpServer(t)
	s.puts = []func(http.ResponseWriter, *http.Request){status(503, "Retry-After", "0"), status(429), status(502), status(504), status(204)}
	var opens atomic.Int32
	source := StreamBody("", 12, func() (io.ReadCloser, error) {
		opens.Add(1)
		return io.NopCloser(iotest.OneByteReader(strings.NewReader("hello upload"))), nil
	})
	var progress [][2]int64
	opts := pngOpts()
	opts.OnProgress = func(sent, total int64) { progress = append(progress, [2]int64{sent, total}) }
	if _, err := upAccount(s, WithMaxRetries(5)).Uploads().Upload(context.Background(), source, opts); err != nil {
		t.Fatal(err)
	}
	reqs := s.requests()
	if len(reqs) != 6 {
		t.Fatalf("%d requests, want 6", len(reqs))
	}
	first := reqs[1]
	for i, put := range reqs[1:] {
		if !bytes.Equal(put.Body, first.Body) || string(put.Body) != "hello upload" {
			t.Errorf("attempt %d sent %q", i+1, put.Body)
		}
		if !reflect.DeepEqual(put.Header, first.Header) || put.ContentLength != 12 || len(put.TransferEncoding) != 0 {
			t.Errorf("attempt %d headers %v, want %v", i+1, put.Header, first.Header)
		}
	}
	if n := opens.Load(); n != 6 {
		t.Errorf("Open called %d times, want 6 (one hash, five sends)", n)
	}
	// Each attempt reports from its first byte (the stream yields one byte a
	// read), every report carrying the total.
	starts := 0
	for _, p := range progress {
		if p[1] != 12 {
			t.Errorf("progress total %d", p[1])
		}
		if p[0] == 1 {
			starts++
		}
	}
	if starts != 5 {
		t.Errorf("progress restarted %d times, want 5: %v", starts, progress)
	}
	if len(progress) == 0 || progress[len(progress)-1] != [2]int64{12, 12} {
		t.Errorf("progress = %v", progress)
	}
}

func TestUploadResendsAfterANetworkError(t *testing.T) {
	s := newUpServer(t)
	s.puts = []func(http.ResponseWriter, *http.Request){func(w http.ResponseWriter, _ *http.Request) {
		conn, _, err := w.(http.Hijacker).Hijack()
		if err == nil {
			_ = conn.Close()
		}
	}}
	if _, err := upAccount(s).Uploads().Upload(context.Background(), hello(), pngOpts()); err != nil {
		t.Fatal(err)
	}
	if n := len(s.requests()); n != 3 {
		t.Errorf("%d requests, want 3", n)
	}
}

func TestUploadNetworkFailureNeverRendersTheURL(t *testing.T) {
	dead := httptest.NewServer(http.NotFoundHandler())
	deadURL := dead.URL
	dead.Close()
	s := newUpServer(t)
	s.putURL = func(string) string { return deadURL + "/bucket/key?X-Amz-Signature=" + uploadSecret }
	var logs bytes.Buffer
	_, err := upAccount(s, WithMaxRetries(2), WithLogger(slog.New(slog.NewTextHandler(&logs, &slog.HandlerOptions{Level: slog.LevelDebug})))).
		Uploads().Upload(context.Background(), hello(), pngOpts())
	e := asError(t, err)
	if e.Code != CodeNetwork || !e.Retryable {
		t.Errorf("error = %+v", e)
	}
	if strings.Contains(rendered(err), uploadSecret) || strings.Contains(rendered(err), "/bucket") || strings.Contains(logs.String(), uploadSecret) {
		t.Errorf("rendered: %s\nlogs: %s", rendered(err), logs.String())
	}
}

func TestUploadRetryDisabledIsOnePut(t *testing.T) {
	for _, opt := range []ClientOption{WithMaxRetries(0), WithMaxRetries(1)} {
		s := newUpServer(t)
		s.puts = []func(http.ResponseWriter, *http.Request){status(503), status(204)}
		_, err := upAccount(s, opt).Uploads().Upload(context.Background(), hello(), pngOpts())
		if e := asError(t, err); e.HTTPStatus != 503 || !e.Retryable {
			t.Errorf("error = %+v", e)
		}
		if n := len(s.requests()); n != 2 {
			t.Errorf("%d requests, want 2", n)
		}
	}
	s := newUpServer(t)
	s.puts = []func(http.ResponseWriter, *http.Request){status(503), status(204)}
	if _, err := upAccount(s).Uploads().Upload(WithNoRetry(context.Background()), hello(), pngOpts()); err == nil || len(s.requests()) != 2 {
		t.Errorf("WithNoRetry: err %v, %d requests", err, len(s.requests()))
	}
}

func TestUploadHonoursRetryAfter(t *testing.T) {
	s := newUpServer(t)
	s.puts = []func(http.ResponseWriter, *http.Request){status(429, "Retry-After", "1"), status(204)}
	start := time.Now()
	if _, err := upAccount(s).Uploads().Upload(context.Background(), hello(), pngOpts()); err != nil {
		t.Fatal(err)
	}
	if d := time.Since(start); d < 900*time.Millisecond {
		t.Errorf("resent after %v, before the Retry-After", d)
	}
}

func TestUploadCancelledDuringBackoff(t *testing.T) {
	s := newUpServer(t)
	s.puts = []func(http.ResponseWriter, *http.Request){status(503, "Retry-After", "30")}
	ctx, cancel := context.WithTimeout(context.Background(), 100*time.Millisecond)
	defer cancel()
	_, err := upAccount(s).Uploads().Upload(ctx, hello(), pngOpts())
	if !errors.Is(err, context.DeadlineExceeded) {
		t.Errorf("err = %v", err)
	}
}

func TestUploadSources(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "notes.txt")
	if err := os.WriteFile(path, []byte("hello upload"), 0o600); err != nil {
		t.Fatal(err)
	}
	empty := filepath.Join(dir, "empty.bin")
	if err := os.WriteFile(empty, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	cases := []struct {
		name     string
		source   *RequestBody
		opts     *UploadOptions
		filename string
		ctype    string
		data     string
	}{
		{"file", must(FileBody("", path)), nil, "notes.txt", "text/plain", "hello upload"},
		{"file renamed", must(FileBody("", path)), &UploadOptions{Filename: "x.png", ContentType: ""}, "x.png", "image/png", "hello upload"},
		{"stream", StreamBody("application/pdf", 12, func() (io.ReadCloser, error) { return io.NopCloser(strings.NewReader("hello upload")), nil }), &UploadOptions{Filename: "a.bin"}, "a.bin", "application/pdf", "hello upload"},
		{"bytes unknown type", hello(), &UploadOptions{Filename: "data.zzunknown"}, "data.zzunknown", "application/octet-stream", "hello upload"},
		{"empty bytes", BytesBody("", nil), &UploadOptions{Filename: "e.bin"}, "e.bin", "application/octet-stream", ""},
		{"empty file", must(FileBody("", empty)), nil, "empty.bin", "application/octet-stream", ""},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			s := newUpServer(t)
			s.create = func(o string) string {
				return `{"signed_id":"s","attachable_sgid":"a","direct_upload":{"url":"` + o + `/k","headers":{}}}`
			}
			uploaded, err := upAccount(s).Uploads().Upload(context.Background(), c.source, c.opts)
			if err != nil {
				t.Fatal(err)
			}
			reqs := s.requests()
			var sent map[string]map[string]any
			_ = json.Unmarshal(reqs[0].Body, &sent)
			blob := sent["blob"]
			if blob["filename"] != c.filename || blob["content_type"] != c.ctype || blob["byte_size"] != float64(len(c.data)) {
				t.Errorf("blob = %v", blob)
			}
			put := reqs[1]
			if string(put.Body) != c.data || put.ContentLength != int64(len(c.data)) || len(put.TransferEncoding) != 0 || put.Header.Get("Content-Length") != fmt.Sprint(len(c.data)) {
				t.Errorf("put body %q, Content-Length %d (%q), TE %v", put.Body, put.ContentLength, put.Header.Get("Content-Length"), put.TransferEncoding)
			}
			if c.data == "" && blob["checksum"] != emptyMD5 {
				t.Errorf("empty checksum = %v", blob["checksum"])
			}
			// Fields the create didn't answer fall back to what was sent.
			if uploaded.Filename != c.filename || uploaded.ContentType != c.ctype || uploaded.ByteSize != int64(len(c.data)) {
				t.Errorf("uploaded = %+v", uploaded)
			}
		})
	}
}

func must(b *RequestBody, err error) *RequestBody {
	if err != nil {
		panic(err)
	}
	return b
}

func TestUploadRefusesABadSourceBeforeAnyRequest(t *testing.T) {
	stream := func(n int64, data string) *RequestBody {
		return StreamBody("", n, func() (io.ReadCloser, error) { return io.NopCloser(strings.NewReader(data)), nil })
	}
	cases := map[string]struct {
		source *RequestBody
		opts   *UploadOptions
	}{
		"nil":                            {nil, pngOpts()},
		"no source":                      {&RequestBody{}, pngOpts()},
		"two sources":                    {&RequestBody{Bytes: []byte("x"), Path: "/tmp/x"}, pngOpts()},
		"stream of unknown length":       {stream(0, "hello upload"), pngOpts()},
		"stream of negative length":      {stream(-1, "hello upload"), pngOpts()},
		"stream shorter than its length": {stream(20, "hello upload"), pngOpts()},
		"stream longer than its length":  {stream(5, "hello upload"), pngOpts()},
		"bytes without a filename":       {hello(), &UploadOptions{ContentType: "image/png"}},
		"stream without a filename":      {stream(12, "hello upload"), nil},
		"directory":                      {&RequestBody{Path: t.TempDir()}, nil},
	}
	for name, c := range cases {
		t.Run(name, func(t *testing.T) {
			s := newUpServer(t)
			_, err := upAccount(s).Uploads().Upload(context.Background(), c.source, c.opts)
			if e := asError(t, err); e.Code != CodeUsage {
				t.Errorf("error = %v (%s)", e, e.Code)
			}
			if n := len(s.requests()); n != 0 {
				t.Errorf("%d requests sent", n)
			}
		})
	}
}

// A source that ends before the size it was hashed at is a usage error after
// one attempt, never a network error each retry repeats.
func TestUploadSourceShorterAfterTheHashIsNotResent(t *testing.T) {
	s := newUpServer(t)
	var opens atomic.Int32
	source := StreamBody("", 12, func() (io.ReadCloser, error) {
		if opens.Add(1) == 1 {
			return io.NopCloser(strings.NewReader("hello upload")), nil
		}
		return io.NopCloser(strings.NewReader("hello")), nil
	})
	_, err := upAccount(s, WithMaxRetries(4)).Uploads().Upload(context.Background(), source, pngOpts())
	if e := asError(t, err); e.Code != CodeUsage || e.Retryable || !strings.Contains(e.Error(), "changed after it was hashed") {
		t.Errorf("error = %+v", e)
	}
	if n := opens.Load(); n != 2 {
		t.Errorf("Open called %d times, want 2 (the hash and one PUT)", n)
	}
}

// A source longer than it was hashed is cut at the hashed size: storage
// checks those bytes.
func TestUploadSourceLongerAfterTheHashSendsTheHashedSize(t *testing.T) {
	s := newUpServer(t)
	var opens atomic.Int32
	source := StreamBody("", 12, func() (io.ReadCloser, error) {
		if opens.Add(1) == 1 {
			return io.NopCloser(strings.NewReader("hello upload")), nil
		}
		return io.NopCloser(strings.NewReader("hello upload and more")), nil
	})
	if _, err := upAccount(s).Uploads().Upload(context.Background(), source, pngOpts()); err != nil {
		t.Fatal(err)
	}
	reqs := s.requests()
	if len(reqs) != 2 {
		t.Fatalf("%d requests, want 2", len(reqs))
	}
	if put := reqs[1]; string(put.Body) != "hello upload" || put.ContentLength != 12 {
		t.Errorf("put body %q, Content-Length %d", put.Body, put.ContentLength)
	}
}

// A source whose read fails is the caller's error, keeping its cause, and is
// not resent as though the network had failed.
func TestUploadSourceReadErrorIsNotResent(t *testing.T) {
	s := newUpServer(t)
	boom := errors.New("disk on fire")
	var opens atomic.Int32
	source := StreamBody("", 12, func() (io.ReadCloser, error) {
		if opens.Add(1) == 1 {
			return io.NopCloser(strings.NewReader("hello upload")), nil
		}
		return io.NopCloser(io.MultiReader(strings.NewReader("hello"), iotest.ErrReader(boom))), nil
	})
	_, err := upAccount(s, WithMaxRetries(4)).Uploads().Upload(context.Background(), source, pngOpts())
	if e := asError(t, err); e.Code != CodeUsage || e.Retryable || !strings.Contains(e.Error(), "failed while it was read") {
		t.Errorf("error = %+v", e)
	}
	if !errors.Is(err, boom) {
		t.Errorf("error %v does not wrap the read error", err)
	}
	if n := opens.Load(); n != 2 {
		t.Errorf("Open called %d times, want 2 (the hash and one PUT)", n)
	}
}

// net/http calls GetBody inside RoundTrip to rewind a body for a stale pooled
// connection; an open that fails there is the source's failure, not the
// network's, and is not resent.
func TestUploadSourceReopenFailureInsideRoundTripIsNotResent(t *testing.T) {
	s := newUpServer(t)
	boom := errors.New("disk on fire")
	var opens atomic.Int32
	source := StreamBody("", 12, func() (io.ReadCloser, error) {
		// The hash and the first PUT's opening succeed and the rewind's
		// fails; a resend's openings would succeed again.
		if opens.Add(1) != 3 {
			return io.NopCloser(strings.NewReader("hello upload")), nil
		}
		return nil, boom
	})
	var trips atomic.Int32
	c := NewClient(&Config{BaseURL: s.srv.URL}, &StaticTokenProvider{Token: "t"},
		WithMaxRetries(4), WithBaseDelay(time.Millisecond), WithMaxJitter(time.Millisecond))
	c.storageTransport = roundTripFunc(func(r *http.Request) (*http.Response, error) {
		trips.Add(1)
		if r.Body != nil {
			_ = r.Body.Close()
		}
		if _, err := r.GetBody(); err != nil {
			return nil, fmt.Errorf("net/http: cannot rewind body after connection loss: %w", err)
		}
		return nil, errors.New("connection reset")
	})
	_, err := c.ForAccount("999").Uploads().Upload(context.Background(), source, pngOpts())
	if e := asError(t, err); e.Code != CodeUsage || e.Retryable {
		t.Errorf("error = %+v", e)
	}
	if !errors.Is(err, boom) {
		t.Errorf("error %v does not wrap the open error", err)
	}
	if n := trips.Load(); n != 1 {
		t.Errorf("RoundTrip called %d times, want 1", n)
	}
	if n := opens.Load(); n != 3 {
		t.Errorf("Open called %d times, want 3 (the hash, the PUT and its rewind)", n)
	}
}

// checkMD5 is a storage service's own check, as the Disk service and S3 make
// it: a body whose MD5 isn't the Content-MD5 the create named is refused (422,
// as the Disk service answers). Otherwise it answers 204.
func checkMD5(w http.ResponseWriter, r *http.Request) {
	body, _ := io.ReadAll(r.Body)
	h := newContentMD5()
	_, _ = h.Write(body)
	if h.Sum() != r.Header.Get("Content-MD5") {
		w.WriteHeader(http.StatusUnprocessableEntity)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

// A same-length edit after the hash is refused by storage, which checks the
// Content-MD5 the create fixed; the refusal surfaces with its hint, unresent,
// whether the edit lands before the first PUT or between attempts.
func TestUploadSourceEditedAfterTheHashIsRefusedByStorage(t *testing.T) {
	for name, c := range map[string]struct {
		editAt int32
		puts   []func(http.ResponseWriter, *http.Request)
	}{
		"before the first PUT": {2, []func(http.ResponseWriter, *http.Request){checkMD5, checkMD5}},
		"between attempts":     {3, []func(http.ResponseWriter, *http.Request){status(503), checkMD5, checkMD5}},
	} {
		t.Run(name, func(t *testing.T) {
			s := newUpServer(t)
			s.puts = c.puts
			var opens atomic.Int32
			source := StreamBody("", 12, func() (io.ReadCloser, error) {
				if opens.Add(1) >= c.editAt {
					return io.NopCloser(strings.NewReader("HELLO UPLOAD")), nil
				}
				return io.NopCloser(strings.NewReader("hello upload")), nil
			})
			uploaded, err := upAccount(s, WithMaxRetries(4)).Uploads().Upload(context.Background(), source, pngOpts())
			if uploaded != nil {
				t.Errorf("uploaded = %+v", uploaded)
			}
			if e := asError(t, err); e.Code != CodeValidation || e.HTTPStatus != 422 || e.Retryable || e.Hint != uploadMismatchHint {
				t.Errorf("error = %+v", e)
			}
			if n := opens.Load(); n != c.editAt {
				t.Errorf("Open called %d times, want %d (no resend after the refusal)", n, c.editAt)
			}
			if n := len(s.requests()) - 1; n != int(c.editAt)-1 {
				t.Errorf("%d PUTs, want %d", n, c.editAt-1)
			}
		})
	}
}

func TestUploadFileEditedBetweenTheHashAndThePutIsRefusedByStorage(t *testing.T) {
	path := filepath.Join(t.TempDir(), "logo.png")
	if err := os.WriteFile(path, []byte("hello upload"), 0o600); err != nil {
		t.Fatal(err)
	}
	s := newUpServer(t)
	s.puts = []func(http.ResponseWriter, *http.Request){status(503), checkMD5, checkMD5}
	// The create rewrites the file at the same length: the first PUT's
	// opening was taken before it, so the resend is the one that sees it.
	s.create = func(o string) string {
		_ = os.WriteFile(path, []byte("HELLO UPLOAD"), 0o600)
		return createAnswer(s.putURL(o), s.putHeaders)
	}
	uploaded, err := upAccount(s).Uploads().Upload(context.Background(), must(FileBody("", path)), nil)
	if uploaded != nil {
		t.Errorf("uploaded = %+v", uploaded)
	}
	if e := asError(t, err); e.Code != CodeValidation || e.HTTPStatus != 422 || e.Hint != uploadMismatchHint {
		t.Errorf("error = %+v", e)
	}
	if n := len(s.requests()) - 1; n != 2 {
		t.Errorf("%d PUTs, want 2 (the 503, then the refused resend)", n)
	}
}

// A source that can't be read twice is refused before the create stages a blob.
func TestUploadRefusesAOneShotSourceBeforeTheCreate(t *testing.T) {
	spent := io.NopCloser(strings.NewReader("hello upload"))
	cases := map[string]func() (io.ReadCloser, error){
		"returns its spent stream": func() (io.ReadCloser, error) { return spent, nil },
		"fails when reopened": func() func() (io.ReadCloser, error) {
			var n atomic.Int32
			return func() (io.ReadCloser, error) {
				if n.Add(1) > 1 {
					return nil, errors.New("already consumed")
				}
				return io.NopCloser(strings.NewReader("hello upload")), nil
			}
		}(),
	}
	for name, open := range cases {
		t.Run(name, func(t *testing.T) {
			s := newUpServer(t)
			_, err := upAccount(s).Uploads().Upload(context.Background(), StreamBody("", 12, open), pngOpts())
			if e := asError(t, err); e.Code != CodeUsage || !strings.Contains(e.Error(), "second time") {
				t.Errorf("error = %+v", e)
			}
			if n := len(s.requests()); n != 0 {
				t.Errorf("%d requests sent", n)
			}
		})
	}
}

// A create answer that doesn't decode is reported without any of its body,
// which holds the signed URL.
func TestUploadMalformedCreateAnswerRendersNoneOfIt(t *testing.T) {
	for name, body := range map[string]string{
		"wrong type": `{"signed_id":7,"attachable_sgid":"a","direct_upload":{"url":"https://s.example/k?X-Amz-Signature=` + uploadSecret + `"}}`,
		"truncated":  `{"direct_upload":{"url":"https://s.example/k?X-Amz-Signature=` + uploadSecret + `"},"signed_id":`,
	} {
		t.Run(name, func(t *testing.T) {
			s := newUpServer(t)
			s.create = func(string) string { return body }
			hooks := &recordingHooks{}
			_, err := upAccount(s, WithHooks(hooks)).Uploads().Upload(context.Background(), hello(), pngOpts())
			if e := asError(t, err); e.Code != CodeAPI {
				t.Errorf("error = %+v", e)
			}
			if r := rendered(err) + strings.Join(hooks.errs, "\n"); strings.Contains(r, uploadSecret) || strings.Contains(r, "s.example") {
				t.Errorf("rendered: %s", r)
			}
		})
	}
}

func TestUploadedFileRichTextTag(t *testing.T) {
	f := &UploadedFile{AttachableSGID: `a"b<c>&'`}
	if got := f.RichTextTag(""); got != `<action-text-attachment sgid="a&quot;b&lt;c&gt;&amp;&#39;"></action-text-attachment>` {
		t.Errorf("tag = %s", got)
	}
	f = &UploadedFile{AttachableSGID: "sgid-456"}
	if got := f.RichTextTag(`Tom & "Jerry"`); got != `<action-text-attachment sgid="sgid-456" caption="Tom &amp; &quot;Jerry&quot;"></action-text-attachment>` {
		t.Errorf("tag = %s", got)
	}
}
