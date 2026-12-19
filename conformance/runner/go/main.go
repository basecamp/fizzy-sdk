package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/basecamp/fizzy-sdk/go/pkg/fizzy"
	"github.com/basecamp/fizzy-sdk/go/pkg/generated"
)

// TestCase represents a single conformance test case.
type TestCase struct {
	Name            string           `json:"name"`
	Description     string           `json:"description"`
	Operation       string           `json:"operation"`
	Method          string           `json:"method"`
	Path            string           `json:"path"`
	PathParams      map[string]any   `json:"pathParams"`
	QueryParams     map[string]any   `json:"queryParams"`
	RequestBody     map[string]any   `json:"requestBody"`
	ConfigOverrides *ConfigOverrides `json:"configOverrides"`
	MockResponses   []MockResponse   `json:"mockResponses"`
	Assertions      []Assertion      `json:"assertions"`
	Tags            []string         `json:"tags"`
	// Continuation is passed verbatim to the first call of a page sibling
	// (README, "Single-page reads"), except that "{origin}" in it stands for
	// the mock server's origin; absent means the first page.
	Continuation *string `json:"continuation"`
	// FollowNext is how many more times a page sibling is called after the
	// first, each with the previous page's continuation, stopping early on the
	// last page. Assertions read the last page.
	FollowNext int `json:"followNext"`
	// RequestOptions are the case's per-call request options; nil means the
	// call is made with none.
	RequestOptions *RequestOptionsCase `json:"requestOptions"`
	// PriorCalls are made first, in order, on the same client: what one call
	// leaves on the client for the next (the read-your-writes jar, whether
	// the API origin honours Idempotency-Key).
	PriorCalls []PriorCall `json:"priorCalls"`
}

// PriorCall is one of a case's priorCalls: dispatched as the case's own
// operation is, its result unasserted, and a failure a fixture error.
type PriorCall struct {
	Operation      string              `json:"operation"`
	Method         string              `json:"method"`
	Path           string              `json:"path"`
	PathParams     map[string]any      `json:"pathParams"`
	QueryParams    map[string]any      `json:"queryParams"`
	RequestBody    map[string]any      `json:"requestBody"`
	RequestOptions *RequestOptionsCase `json:"requestOptions"`
}

// asCase is the prior call as a case dispatch runs, on the case's client
// configuration.
func (p PriorCall) asCase(tc TestCase) TestCase {
	return TestCase{
		Name:            tc.Name,
		Operation:       p.Operation,
		Method:          p.Method,
		Path:            p.Path,
		PathParams:      p.PathParams,
		QueryParams:     p.QueryParams,
		RequestBody:     p.RequestBody,
		RequestOptions:  p.RequestOptions,
		ConfigOverrides: tc.ConfigOverrides,
		Tags:            tc.Tags,
	}
}

// RequestOptionsCase is a fixture's per-call request options (README,
// "Request options"). Headers and CachePolicy ride fizzy.WithRequestOptions,
// the policy under the SDK's own key (RequestOptions.CachePolicy); Probe rides the
// call's context under a key this runner owns, and probeTransport (standing in
// for an app's RoundTripper) reflects it into X-Conformance-Probe so the mock
// server can see that it reached the transport.
type RequestOptionsCase struct {
	Headers     map[string]string `json:"headers"`
	Probe       string            `json:"probe"`
	CachePolicy string            `json:"cachePolicy"`
	// Freshness is the call's freshness mode (README, "Read-your-writes
	// tokens"): "automatic", "require" or "omit".
	Freshness string `json:"freshness"`
}

// freshnessModes maps a fixture's freshness onto the SDK's own option.
var freshnessModes = map[string]fizzy.FreshnessMode{
	"automatic": fizzy.FreshnessAutomatic,
	"require":   fizzy.FreshnessRequire,
	"omit":      fizzy.FreshnessOmit,
}

// cachePolicies maps a fixture's cachePolicy onto the SDK's values (basecamp-sdk
// SPEC §13 "Cache Policy and Reactive Reads").
var cachePolicies = map[string]fizzy.CachePolicy{
	"default":      fizzy.CachePolicyDefault,
	"cache-only":   fizzy.CachePolicyCacheOnly,
	"network-only": fizzy.CachePolicyNetworkOnly,
}

type conformanceProbeKey struct{}

type probeTransport struct{ inner http.RoundTripper }

func (p probeTransport) RoundTrip(req *http.Request) (*http.Response, error) {
	if v, ok := req.Context().Value(conformanceProbeKey{}).(string); ok {
		req = req.Clone(req.Context())
		req.Header.Set("X-Conformance-Probe", v)
	}
	return p.inner.RoundTrip(req)
}

// requestOptionsContext attaches a case's request options to ctx, refusing a
// cachePolicy the SDK has no value for.
func requestOptionsContext(ctx context.Context, ro *RequestOptionsCase) (context.Context, error) {
	if ro == nil {
		return ctx, nil
	}
	if ro.Probe != "" {
		ctx = context.WithValue(ctx, conformanceProbeKey{}, ro.Probe)
	}
	var opts fizzy.RequestOptions
	if ro.CachePolicy != "" {
		policy, ok := cachePolicies[ro.CachePolicy]
		if !ok {
			return ctx, fmt.Errorf("requestOptions.cachePolicy %q is not one the Go runner maps", ro.CachePolicy)
		}
		opts.CachePolicy = policy
	}
	if ro.Freshness != "" {
		mode, ok := freshnessModes[ro.Freshness]
		if !ok {
			// A mode the runner can't map must not run as automatic.
			return ctx, fmt.Errorf("requestOptions.freshness %q is not one the Go runner maps", ro.Freshness)
		}
		opts.Freshness = mode
	}
	if len(ro.Headers) > 0 {
		opts.Header = http.Header{}
		for k, v := range ro.Headers {
			opts.Header[k] = []string{v} // as written: the SDK, not the runner, canonicalizes
		}
	}
	// One RequestOptions: a second WithRequestOptions would replace the first.
	if opts.Header != nil || ro.CachePolicy != "" || ro.Freshness != "" {
		ctx = fizzy.WithRequestOptions(ctx, opts)
	}
	return ctx, nil
}

// ConfigOverrides allows test cases to override client configuration.
type ConfigOverrides struct {
	BaseURL  string `json:"baseUrl"`
	MaxPages int    `json:"maxPages"`
	MaxItems int    `json:"maxItems"`
	// MaxRetries overrides the client-wide retry cap as a TOTAL attempt count. A
	// pointer because 0 is the value this override exists for — "no retries,
	// exactly one attempt" — and an int would make it indistinguishable from
	// absent, silently restoring the runner default.
	MaxRetries *int `json:"maxRetries"`
	// Auth is the strategy the client is built with over the token
	// "test-token": "bearer" (the default, also when empty) or "cookie", the
	// SDK's CookieAuth. Anything else is a fixture error.
	Auth string `json:"auth"`
	// StorageStallTimeoutMs shortens the storage hop's stall bound through
	// the SDK's fizzyconformance-tagged seam, which is why this runner is
	// built with -tags fizzyconformance.
	StorageStallTimeoutMs int `json:"storageStallTimeoutMs"`
	// CacheEnabled turns on the SDK's ETag store (fizzy.WithCache), in a
	// directory of the case's own that the runner removes afterwards.
	CacheEnabled bool `json:"cacheEnabled"`
	// DevelopmentHTTPHosts are passed through fizzy.WithDevelopmentHTTPHosts.
	// Such a case's base URL names a host that does not resolve, so the client
	// is built on that base URL and its requests are dialed to the mock server
	// (devHostTransport).
	DevelopmentHTTPHosts []string `json:"developmentHttpHosts"`
}

// devHostTransport routes a development-host case's requests to the mock
// server's listener: the base URL's exact origin (scheme, host and port), and
// every OTHER listed host on any scheme and port, so a request the SDK wrongly
// sends to one shares the mock queue and is counted rather than failing as an
// unreachable host, which a refusal case would also accept. A request to the
// base host on another scheme or port is not answered, so the positive case
// pins the origin the SDK dialed. Any other host is dialed as usual.
func devHostTransport(mockURL, baseURL string, hosts []string) http.RoundTripper {
	mock, _ := url.Parse(mockURL)
	base, _ := url.Parse(baseURL)
	listed := make(map[string]bool, len(hosts))
	for _, h := range hosts {
		if !strings.EqualFold(h, base.Hostname()) {
			listed[strings.ToLower(h)] = true
		}
	}
	inner := &http.Transport{
		DialContext: func(ctx context.Context, network, addr string) (net.Conn, error) {
			host, _, err := net.SplitHostPort(addr)
			if err != nil {
				return nil, err
			}
			if strings.EqualFold(host, base.Hostname()) || listed[strings.ToLower(host)] {
				addr = mock.Host
			}
			var d net.Dialer
			return d.DialContext(ctx, network, addr)
		},
	}
	return devHostOriginGuard{inner: inner, base: base}
}

// devHostOriginGuard refuses a request to the base URL's host on any origin
// but the base URL's own, before it is dialed.
type devHostOriginGuard struct {
	inner http.RoundTripper
	base  *url.URL
}

func (g devHostOriginGuard) RoundTrip(req *http.Request) (*http.Response, error) {
	if strings.EqualFold(req.URL.Hostname(), g.base.Hostname()) &&
		(!strings.EqualFold(req.URL.Scheme, g.base.Scheme) || originPort(req.URL) != originPort(g.base)) {
		return nil, fmt.Errorf("conformance runner: %s://%s is not the base URL's origin; not routed to the mock", req.URL.Scheme, req.URL.Host)
	}
	return g.inner.RoundTrip(req)
}

// originPort is u's port, or its scheme's default.
func originPort(u *url.URL) string {
	if p := u.Port(); p != "" {
		return p
	}
	if strings.EqualFold(u.Scheme, "https") {
		return "443"
	}
	return "80"
}

// MockResponse defines a mock HTTP response.
type MockResponse struct {
	Status  int               `json:"status"`
	Headers map[string]string `json:"headers"`
	Body    json.RawMessage   `json:"body"`
	Delay   int               `json:"delay"`
	// NetworkError answers the request by closing its connection with
	// nothing written: a response lost after the request was sent.
	NetworkError bool `json:"networkError"`
}

// Assertion defines a test assertion.
type Assertion struct {
	Type     string `json:"type"`
	Expected any    `json:"expected"`
	Path     string `json:"path"`
	Min      int    `json:"min"`
	// Max is foreignRequestCount's upper bound. any, not int: absent has to
	// differ from 0, and a non-integer has to fail its case rather than the
	// whole file's decode.
	Max any `json:"max"`
	// Index selects the recorded request an assertion reads. Absent, it is
	// the first request, except for headerPresent, headerValue and
	// requestBodyField, which read the last (conformance/schema.json).
	Index *int `json:"index"`
	// OtherIndex is requestHeaderSame's second request, indexed as Index is.
	OtherIndex *int `json:"otherIndex"`
	// Value is requestBodyField's expected JSON value for the field. Raw, so
	// an absent value (presence check only) differs from false or null.
	Value json.RawMessage `json:"value"`
}

// at is the assertion's index, or def when the case gives none.
func (a Assertion) at(def int) int {
	if a.Index == nil {
		return def
	}
	return *a.Index
}

// ExecResult captures the result of executing a test operation.
type ExecResult struct {
	err      error
	resp     *fizzy.Response
	items    []json.RawMessage
	panicMsg string
	// foreignRequests is how many requests the second mock origin received.
	foreignRequests int
	// fixtureErr fails the case before any assertion is read.
	fixtureErr error
	// meta is a page read's portable metadata, for responseMeta assertions.
	meta map[string]any
	// origin is the client's configured base-URL origin, substituted for
	// "{origin}" in expected responseMeta values.
	origin string
	// decoded is the SDK's typed result, for responseBody assertions; nil
	// when the case was not run through a typed read.
	decoded any
	// typed is set when a typed read ran and returned without error, so a
	// responseBody that expects no value can tell an absent result from a
	// case that never reached the SDK's typed method.
	typed bool
}

// RequestRecord captures details about a request made to the mock server.
type RequestRecord struct {
	Time     time.Time
	Method   string
	Path     string
	RawQuery string
	Body     []byte
	Header   http.Header
}

// noRetryOps holds operation names that have retry_on: null and are not POST.
// These operations should use fizzy.WithNoRetry(ctx) to disable retry.
var noRetryOps map[string]bool

// idempotentPostOps holds POST operation names marked idempotent in the behavior model.
// These operations should use fizzy.WithIdempotent(ctx) to enable retry.
var idempotentPostOps map[string]bool

type behaviorModel struct {
	Operations map[string]struct {
		Idempotent bool `json:"idempotent"`
		Retry      struct {
			RetryOn json.RawMessage `json:"retry_on"`
		} `json:"retry"`
	} `json:"operations"`
}

func loadNoRetryOps(behaviorPath, openapiPath string) map[string]bool {
	result := map[string]bool{}

	// Load behavior model
	bData, err := os.ReadFile(behaviorPath)
	if err != nil {
		return result
	}
	var bm behaviorModel
	if err := json.Unmarshal(bData, &bm); err != nil {
		return result
	}

	// Load openapi spec to get HTTP methods per operation
	oData, err := os.ReadFile(openapiPath)
	if err != nil {
		return result
	}
	var spec struct {
		Paths map[string]map[string]struct {
			OperationID string `json:"operationId"`
		} `json:"paths"`
	}
	if err := json.Unmarshal(oData, &spec); err != nil {
		return result
	}

	// Build operation -> HTTP method map
	opMethods := map[string]string{}
	for _, methods := range spec.Paths {
		for method, op := range methods {
			if op.OperationID != "" {
				opMethods[op.OperationID] = strings.ToUpper(method)
			}
		}
	}

	// Find non-POST operations with retry_on: null
	for opID, entry := range bm.Operations {
		if string(entry.Retry.RetryOn) == "null" {
			if m, ok := opMethods[opID]; ok && m != "POST" {
				result[opID] = true
			}
		}
	}

	return result
}

func loadIdempotentPostOps(behaviorPath, openapiPath string) map[string]bool {
	result := map[string]bool{}

	bData, err := os.ReadFile(behaviorPath)
	if err != nil {
		return result
	}
	var bm behaviorModel
	if err := json.Unmarshal(bData, &bm); err != nil {
		return result
	}

	oData, err := os.ReadFile(openapiPath)
	if err != nil {
		return result
	}
	var spec struct {
		Paths map[string]map[string]struct {
			OperationID string `json:"operationId"`
		} `json:"paths"`
	}
	if err := json.Unmarshal(oData, &spec); err != nil {
		return result
	}

	opMethods := map[string]string{}
	for _, methods := range spec.Paths {
		for method, op := range methods {
			if op.OperationID != "" {
				opMethods[op.OperationID] = strings.ToUpper(method)
			}
		}
	}

	for opID, entry := range bm.Operations {
		if entry.Idempotent {
			if m, ok := opMethods[opID]; ok && m == "POST" {
				result[opID] = true
			}
		}
	}

	return result
}

func main() {
	testsDir := "../../tests/"
	if len(os.Args) > 1 {
		testsDir = os.Args[1]
	}

	// Load behavior model to determine which operations need WithNoRetry or WithIdempotent.
	// behavior-model.json and openapi.json are at the repo root (3 levels up from runner dir).
	repoRoot := filepath.Join(testsDir, "..", "..")
	noRetryOps = loadNoRetryOps(
		filepath.Join(repoRoot, "behavior-model.json"),
		filepath.Join(repoRoot, "openapi.json"),
	)
	idempotentPostOps = loadIdempotentPostOps(
		filepath.Join(repoRoot, "behavior-model.json"),
		filepath.Join(repoRoot, "openapi.json"),
	)

	files, err := filepath.Glob(filepath.Join(testsDir, "*.json"))
	if err != nil {
		fmt.Fprintf(os.Stderr, "Error finding test files: %v\n", err)
		os.Exit(1)
	}
	if len(files) == 0 {
		fmt.Fprintf(os.Stderr, "No test files found in %s\n", testsDir)
		os.Exit(1)
	}

	sort.Strings(files)

	passed, failed, skipped := 0, 0, 0

	for _, file := range files {
		basename := filepath.Base(file)
		data, err := os.ReadFile(file)
		if err != nil {
			fmt.Fprintf(os.Stderr, "Error reading %s: %v\n", file, err)
			failed++
			continue
		}

		var cases []TestCase
		dec := json.NewDecoder(strings.NewReader(string(data)))
		dec.UseNumber()
		if err := dec.Decode(&cases); err != nil {
			fmt.Fprintf(os.Stderr, "Error parsing %s: %v\n", file, err)
			failed++
			continue
		}

		fmt.Printf("\n=== %s (%d tests) ===\n", basename, len(cases))

		for _, tc := range cases {
			result, records := runTest(tc)
			switch checkAssertions(tc, result, records) {
			case assertPass:
				fmt.Printf("  PASS  %s\n", tc.Name)
				passed++
			case assertSkip:
				fmt.Printf("  SKIP  %s\n", tc.Name)
				skipped++
			case assertFail:
				fmt.Printf("  FAIL  %s\n", tc.Name)
				failed++
			}
		}
	}

	fmt.Printf("\n%d passed, %d failed, %d skipped\n", passed, failed, skipped)
	if failed > 0 {
		os.Exit(1)
	}
}

// paramStr returns a path param value as a string.
func paramStr(v any) string {
	switch n := v.(type) {
	case json.Number:
		return n.String()
	case float64:
		if n == float64(int64(n)) {
			return fmt.Sprintf("%d", int64(n))
		}
		return fmt.Sprintf("%g", n)
	case string:
		return n
	default:
		return fmt.Sprint(v)
	}
}

// expandPath replaces {param} placeholders in a path template with values from
// pathParams, each escaped as one path segment, as the SDK sends it.
func expandPath(tmpl string, params map[string]any) string {
	result := tmpl
	for k, v := range params {
		result = strings.ReplaceAll(result, "{"+k+"}", url.PathEscape(paramStr(v)))
	}
	return result
}

// sentPath is the request's path as it went over the wire, escapes intact:
// the request target without its query. r.URL.Path is decoded, so it cannot
// tell /boards/a%2Fb from /boards/a/b.
func sentPath(r *http.Request) string {
	path, _, _ := strings.Cut(r.RequestURI, "?")
	return path
}

// hasDelayAssertions returns true if the test has any delayBetweenRequests assertions.
func hasDelayAssertions(tc TestCase) bool {
	for _, a := range tc.Assertions {
		if a.Type == "delayBetweenRequests" {
			return true
		}
	}
	return false
}

// rewriteLinkHeaders replaces origins in Link header values so that
// same-origin links point to the mock server while cross-origin links are left alone.
func rewriteLinkHeaders(headers map[string]string, configBaseURL, serverURL string) map[string]string {
	linkVal, ok := headers["Link"]
	if !ok || configBaseURL == "" {
		return headers
	}

	// Parse the config base URL to get the origin to replace
	cu, err := url.Parse(configBaseURL)
	if err != nil {
		return headers
	}
	configOrigin := cu.Scheme + "://" + cu.Host

	su, err := url.Parse(serverURL)
	if err != nil {
		return headers
	}
	serverOrigin := su.Scheme + "://" + su.Host

	// Replace the config origin with mock server origin in Link headers
	newLink := strings.ReplaceAll(linkVal, configOrigin, serverOrigin)

	result := make(map[string]string, len(headers))
	for k, v := range headers {
		result[k] = v
	}
	result["Link"] = newLink
	return result
}

// foreignOriginToken, anywhere in a mock response header value, is replaced by
// the second mock origin (conformance/schema.json).
const foreignOriginToken = "{{foreignOrigin}}"

// resolveMockHeaders returns the fixture's mock responses with
// {{foreignOrigin}} replaced in every header value. Any other "{{" left in a
// value is a fixture error, not a literal: a typo'd {{foreignOrigin}} served
// verbatim reads as a same-origin path, and a case counting foreign requests
// would pass having never named the foreign origin.
func resolveMockHeaders(mocks []MockResponse, foreignOrigin string) ([]MockResponse, error) {
	resolved := make([]MockResponse, len(mocks))
	for i, mock := range mocks {
		resolved[i] = mock
		if mock.Headers == nil {
			continue
		}
		headers := make(map[string]string, len(mock.Headers))
		for k, v := range mock.Headers {
			v = strings.ReplaceAll(v, foreignOriginToken, foreignOrigin)
			if strings.Contains(v, "{{") {
				return nil, fmt.Errorf("mockResponses[%d].headers.%s: unrecognised header token in %q; only {{foreignOrigin}} is defined (conformance/schema.json)", i, k, v)
			}
			headers[k] = v
		}
		resolved[i].Headers = headers
	}
	return resolved, nil
}

// originToken, in a string anywhere in a mock response body, is replaced by
// the mock server's origin, and foreignOriginToken by the foreign recorder's
// (conformance/schema.json).
const originToken = "{{origin}}"

// resolveMockBodies returns mocks with {{origin}} and {{foreignOrigin}}
// replaced in every string of every body. As in headers, any other "{{" left
// in a body string is a fixture error.
func resolveMockBodies(mocks []MockResponse, origin, foreignOrigin string) ([]MockResponse, error) {
	resolved := make([]MockResponse, len(mocks))
	for i, mock := range mocks {
		resolved[i] = mock
		if len(mock.Body) == 0 || !strings.Contains(string(mock.Body), "{{") {
			continue
		}
		dec := json.NewDecoder(strings.NewReader(string(mock.Body)))
		dec.UseNumber()
		var body any
		if err := dec.Decode(&body); err != nil {
			return nil, fmt.Errorf("mockResponses[%d].body: %w", i, err)
		}
		var bad error
		var walk func(v any) any
		walk = func(v any) any {
			switch x := v.(type) {
			case string:
				s := strings.ReplaceAll(x, originToken, origin)
				s = strings.ReplaceAll(s, foreignOriginToken, foreignOrigin)
				if strings.Contains(s, "{{") && bad == nil {
					bad = fmt.Errorf("mockResponses[%d].body: unrecognised token in %q; only {{origin}} and {{foreignOrigin}} are defined (conformance/schema.json)", i, x)
				}
				return s
			case map[string]any:
				for k, e := range x {
					x[k] = walk(e)
				}
				return x
			case []any:
				for j, e := range x {
					x[j] = walk(e)
				}
				return x
			default:
				return v
			}
		}
		body = walk(body)
		if bad != nil {
			return nil, bad
		}
		encoded, err := json.Marshal(body)
		if err != nil {
			return nil, err
		}
		resolved[i].Body = encoded
	}
	return resolved, nil
}

// runTest executes a single test case and returns the result and request records.
// The records are the API origin's alone; the second (foreign) origin's count
// rides on the result.
func runTest(tc TestCase) (*ExecResult, []RequestRecord) {
	var (
		mu             sync.Mutex
		records        []RequestRecord
		foreignRecords []RequestRecord
		mockIdx        int
	)

	// conformance/schema.json: an entry is a status or a lost response, never
	// both, and a lost response carries no headers or body. The schema states
	// it; this runner, which every PR's CI runs, holds every fixture to it.
	for i, mock := range tc.MockResponses {
		if mock.NetworkError && (mock.Status != 0 || mock.Headers != nil || len(mock.Body) != 0) {
			return &ExecResult{fixtureErr: fmt.Errorf("mockResponses[%d]: networkError sets no status, headers or body", i)}, nil
		}
	}

	if tc.ConfigOverrides != nil {
		switch tc.ConfigOverrides.Auth {
		case "", "bearer", "cookie":
		default:
			return &ExecResult{fixtureErr: fmt.Errorf("configOverrides.auth %q is not bearer or cookie", tc.ConfigOverrides.Auth)}, nil
		}
	}

	// Determine the base URL for Link header rewriting.
	// When configOverrides has a baseUrl, rewrite that origin.
	// When no configOverrides, rewrite the default base URL (https://fizzy.do).
	var configBaseURL string
	if tc.ConfigOverrides != nil && tc.ConfigOverrides.BaseURL != "" {
		configBaseURL = tc.ConfigOverrides.BaseURL
	} else {
		configBaseURL = "https://fizzy.do"
	}

	var mockResponses []MockResponse

	// serve records the request into *into, then answers it with the next
	// unconsumed mock response. Both origins share it, and so the one queue.
	serve := func(into *[]RequestRecord, w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		mu.Lock()
		*into = append(*into, RequestRecord{
			Time:     time.Now(),
			Method:   r.Method,
			Path:     sentPath(r),
			RawQuery: r.URL.RawQuery,
			Body:     body,
			Header:   r.Header.Clone(),
		})
		idx := mockIdx
		mockIdx++
		mockResponses := mockResponses
		mu.Unlock()

		if idx < len(mockResponses) {
			mock := mockResponses[idx]
			if mock.Delay > 0 {
				time.Sleep(time.Duration(mock.Delay) * time.Millisecond)
			}
			if mock.NetworkError {
				// A real socket close the SDK sees as a lost response.
				if hj, ok := w.(http.Hijacker); ok {
					if conn, _, err := hj.Hijack(); err == nil {
						_ = conn.Close()
						return
					}
				}
				panic(http.ErrAbortHandler)
			}
			// Rewrite Link headers to point to mock server
			headers := mock.Headers
			if configBaseURL != "" {
				headers = rewriteLinkHeaders(headers, configBaseURL, "http://"+r.Host)
			}
			for k, v := range headers {
				w.Header().Set(k, v)
			}
			w.WriteHeader(mock.Status)
			if mock.Body != nil && string(mock.Body) != "null" {
				w.Write(mock.Body)
			}
		} else {
			// Overflow: if any response had a Link header, return empty array
			hasLink := false
			for _, m := range tc.MockResponses {
				if _, ok := m.Headers["Link"]; ok {
					hasLink = true
					break
				}
			}
			if hasLink {
				w.Header().Set("Content-Type", "application/json")
				w.WriteHeader(200)
				w.Write([]byte("[]"))
			} else {
				w.WriteHeader(500)
			}
		}
	}

	// The foreign origin is a real second listener, so an SDK that followed a
	// redirect there would reach it and be counted.
	foreign := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		serve(&foreignRecords, w, r)
	}))
	defer foreign.Close()

	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		serve(&records, w, r)
	}))
	defer server.Close()

	// Resolved before the case runs, so before either listener is asked anything.
	resolved, err := resolveMockHeaders(tc.MockResponses, foreign.URL)
	if err != nil {
		return &ExecResult{fixtureErr: err}, nil
	}
	resolved, err = resolveMockBodies(resolved, server.URL, foreign.URL)
	if err != nil {
		return &ExecResult{fixtureErr: err}, nil
	}
	mu.Lock()
	mockResponses = resolved
	mu.Unlock()

	result := safeExecute(tc, server.URL)
	mu.Lock()
	result.foreignRequests = len(foreignRecords)
	mu.Unlock()
	return result, records
}

// safeExecute runs the case's prior calls and then its operation, all on
// one client, with panic recovery for HTTPS enforcement tests.
func safeExecute(tc TestCase, serverURL string) (result *ExecResult) {
	defer func() {
		if r := recover(); r != nil {
			result = &ExecResult{
				panicMsg: fmt.Sprint(r),
				err: &fizzy.Error{
					Code:    fizzy.CodeUsage,
					Message: fmt.Sprint(r),
				},
			}
		}
	}()

	client, baseURL, cleanup, err := newCaseClient(tc, serverURL)
	if err != nil {
		return &ExecResult{fixtureErr: err}
	}
	defer cleanup()
	for i, prior := range tc.PriorCalls {
		if r := executeOperation(prior.asCase(tc), client, baseURL); r.err != nil || r.fixtureErr != nil {
			cause := r.err
			if cause == nil {
				cause = r.fixtureErr
			}
			return &ExecResult{fixtureErr: fmt.Errorf("priorCalls[%d] (%s) failed: %w", i, prior.Operation, cause)}
		}
	}
	return executeOperation(tc, client, baseURL)
}

// newCaseClient builds the client a case and its prior calls share, and
// the base URL it was built on.
func newCaseClient(tc TestCase, serverURL string) (*fizzy.Client, string, func(), error) {
	cleanup := func() {}
	// Determine the base URL for the client.
	// If configOverrides has a baseUrl that should cause a client construction error
	// (non-localhost HTTP), use it directly so the panic is triggered.
	// Otherwise, always use the mock server URL.
	baseURL := serverURL
	devHosts := tc.ConfigOverrides != nil && len(tc.ConfigOverrides.DevelopmentHTTPHosts) > 0
	if devHosts && tc.ConfigOverrides.BaseURL != "" {
		// The listed host is the case's point: build on it, routed to the mock.
		baseURL = tc.ConfigOverrides.BaseURL
	} else if tc.ConfigOverrides != nil && tc.ConfigOverrides.BaseURL != "" {
		overrideURL := tc.ConfigOverrides.BaseURL
		// Only use the override URL when it should trigger HTTPS enforcement
		// (no mock responses means the test expects client construction to fail)
		if len(tc.MockResponses) == 0 {
			baseURL = overrideURL
		}
		// Otherwise keep serverURL — the mock server handles the requests
	}

	cfg := &fizzy.Config{BaseURL: baseURL}

	maxRetries := fizzy.DefaultMaxRetries
	if tc.ConfigOverrides != nil && tc.ConfigOverrides.MaxRetries != nil {
		maxRetries = *tc.ConfigOverrides.MaxRetries
	}
	opts := []fizzy.ClientOption{fizzy.WithMaxRetries(maxRetries)}

	// Only use fast retry delays if the test doesn't assert on delay timing
	if !hasDelayAssertions(tc) {
		opts = append(opts,
			fizzy.WithBaseDelay(1*time.Millisecond),
			fizzy.WithMaxJitter(1*time.Millisecond),
		)
	}

	tokenProvider := &fizzy.StaticTokenProvider{Token: "test-token"}
	if tc.ConfigOverrides != nil && tc.ConfigOverrides.Auth == "cookie" {
		opts = append(opts, fizzy.WithAuthStrategy(&fizzy.CookieAuth{TokenProvider: tokenProvider}))
	}

	inner := http.DefaultTransport
	if devHosts {
		opts = append(opts, fizzy.WithDevelopmentHTTPHosts(tc.ConfigOverrides.DevelopmentHTTPHosts...))
		inner = devHostTransport(serverURL, baseURL, tc.ConfigOverrides.DevelopmentHTTPHosts)
		opts = append(opts, fizzy.WithTransport(inner))
	}
	if usesRequestOptions(tc) {
		opts = append(opts, fizzy.WithTransport(probeTransport{inner: inner}))
	}
	if tc.ConfigOverrides != nil && tc.ConfigOverrides.CacheEnabled {
		dir, err := os.MkdirTemp("", "conformance-go-cache-")
		if err != nil {
			return nil, "", cleanup, fmt.Errorf("creating the ETag store's directory: %w", err)
		}
		cleanup = func() { _ = os.RemoveAll(dir) }
		opts = append(opts, fizzy.WithCache(fizzy.NewCache(dir)))
	}

	client := fizzy.NewClient(cfg, tokenProvider, opts...)
	if tc.ConfigOverrides != nil && tc.ConfigOverrides.StorageStallTimeoutMs > 0 {
		fizzy.SetStorageStallTimeoutForConformance(client, time.Duration(tc.ConfigOverrides.StorageStallTimeoutMs)*time.Millisecond)
	}
	return client, baseURL, cleanup, nil
}

// usesRequestOptions reports whether the case or a prior call carries
// request options, which the probe transport is installed for.
func usesRequestOptions(tc TestCase) bool {
	if tc.RequestOptions != nil {
		return true
	}
	for _, p := range tc.PriorCalls {
		if p.RequestOptions != nil {
			return true
		}
	}
	return false
}

// executeOperation dispatches one operation on the case's client.
func executeOperation(tc TestCase, client *fizzy.Client, baseURL string) *ExecResult {
	ctx, err := requestOptionsContext(context.Background(), tc.RequestOptions)
	if err != nil {
		return &ExecResult{err: err}
	}
	path := expandPath(tc.Path, tc.PathParams)

	// Append query params from fixture to path
	if len(tc.QueryParams) > 0 {
		qv := url.Values{}
		for k, v := range tc.QueryParams {
			if arr, ok := v.([]any); ok {
				for _, item := range arr {
					qv.Add(k, paramStr(item))
				}
			} else {
				qv.Set(k, paramStr(v))
			}
		}
		path += "?" + qv.Encode()
	}

	accountID := ""
	if v, ok := tc.PathParams["accountId"]; ok {
		accountID = paramStr(v)
	}

	// The one-call upload composite (README "Uploads"): requestBody is its
	// input, and its result is the UploadedFile, re-serialized snake_case.
	if tc.Operation == "UploadsUpload" {
		return executeUpload(ctx, client, tc, accountID)
	}

	if hasResponseBodyAssertions(tc) {
		return executeTyped(ctx, client, tc, accountID)
	}

	if strings.HasSuffix(tc.Operation, "Page") {
		origin := strings.TrimSuffix(baseURL, "/")
		result := executePage(ctx, client, tc, origin)
		result.origin = origin
		return result
	}

	// An operation with a generated dispatch goes through its generated
	// method, so a request-options probe proves the options reach the wire
	// from the entry point an app calls, and a path case proves the method
	// builds (and escapes) its own path, not only the raw verbs. A walk stays
	// on GetAll: the generated List methods read one page.
	if call, ok := generatedCalls[tc.Operation]; ok && !needsWalk(tc) {
		return executeGenerated(ctx, client, tc, accountID, call)
	}

	isList := strings.HasPrefix(tc.Operation, "List")

	if isList {
		return executeList(ctx, client, tc, path, accountID)
	}

	return executeSingle(ctx, client, tc, path, accountID)
}

// executeList handles list operations that may involve pagination.
func executeList(ctx context.Context, client *fizzy.Client, tc TestCase, path string, accountID string) *ExecResult {
	if needsWalk(tc) {
		// Use GetAll to exercise pagination
		if accountID != "" {
			account := client.ForAccount(accountID)
			cleanPath := strings.TrimPrefix(path, "/"+url.PathEscape(accountID))
			items, err := account.GetAll(ctx, cleanPath)
			if err != nil {
				return &ExecResult{err: err}
			}
			return &ExecResult{items: items}
		}
		items, err := client.GetAll(ctx, path)
		if err != nil {
			return &ExecResult{err: err}
		}
		return &ExecResult{items: items}
	}

	// No pagination — use single GET to get the response for statusCode assertions
	if accountID != "" {
		account := client.ForAccount(accountID)
		cleanPath := strings.TrimPrefix(path, "/"+url.PathEscape(accountID))
		resp, err := account.Get(ctx, cleanPath)
		return &ExecResult{resp: resp, err: err}
	}
	resp, err := client.Get(ctx, path)
	return &ExecResult{resp: resp, err: err}
}

// needsWalk reports whether a list case needs GetAll's walk: multiple mock
// responses with Link headers (actual pagination), or urlOrigin assertions
// (cross-origin Link rejection).
func needsWalk(tc TestCase) bool {
	hasPagination := false
	if len(tc.MockResponses) > 1 {
		for _, m := range tc.MockResponses {
			if _, ok := m.Headers["Link"]; ok {
				hasPagination = true
				break
			}
		}
	}
	for _, a := range tc.Assertions {
		if a.Type == "urlOrigin" {
			hasPagination = true
			break
		}
	}

	return hasPagination
}

// generatedCall runs one operation through its generated service method. It
// returns the operation's *fizzy.Response, which the assertions read.
type generatedCall func(ctx context.Context, client *fizzy.Client, account *fizzy.AccountClient, tc TestCase) (*fizzy.Response, error)

// generatedCalls are the operations the request-options cases name, each
// through its generated method.
var generatedCalls = map[string]generatedCall{
	"GetMyIdentity": func(ctx context.Context, client *fizzy.Client, _ *fizzy.AccountClient, _ TestCase) (*fizzy.Response, error) {
		_, resp, err := client.Identity().GetMyIdentity(ctx)
		return resp, err
	},
	"ListBoards": func(ctx context.Context, _ *fizzy.Client, account *fizzy.AccountClient, _ TestCase) (*fizzy.Response, error) {
		_, resp, err := account.Boards().List(ctx, "")
		return resp, err
	},
	"GetBoard": func(ctx context.Context, _ *fizzy.Client, account *fizzy.AccountClient, tc TestCase) (*fizzy.Response, error) {
		_, resp, err := account.Boards().Get(ctx, paramStr(tc.PathParams["boardId"]))
		return resp, err
	},
	"CreateBoard": func(ctx context.Context, _ *fizzy.Client, account *fizzy.AccountClient, tc TestCase) (*fizzy.Response, error) {
		body, err := typedBody(tc.RequestBody, new(generated.CreateBoardRequest))
		if err != nil {
			return nil, err
		}
		_, resp, err := account.Boards().Create(ctx, body.(*generated.CreateBoardRequest))
		return resp, err
	},
	"DeleteBoard": func(ctx context.Context, _ *fizzy.Client, account *fizzy.AccountClient, tc TestCase) (*fizzy.Response, error) {
		return account.Boards().Delete(ctx, paramStr(tc.PathParams["boardId"]))
	},
	"UpdateBoard": func(ctx context.Context, _ *fizzy.Client, account *fizzy.AccountClient, tc TestCase) (*fizzy.Response, error) {
		body, err := typedBody(tc.RequestBody, new(generated.UpdateBoardRequest))
		if err != nil {
			return nil, err
		}
		_, resp, err := account.Boards().Update(ctx, paramStr(tc.PathParams["boardId"]), body.(*generated.UpdateBoardRequest))
		return resp, err
	},
	// The keyed creates go through their generated methods, so the cases
	// that send them see the Idempotency-Key and support rules an app gets.
	"CreateCard": func(ctx context.Context, _ *fizzy.Client, account *fizzy.AccountClient, tc TestCase) (*fizzy.Response, error) {
		body, err := typedBody(tc.RequestBody, new(generated.CreateCardRequest))
		if err != nil {
			return nil, err
		}
		_, resp, err := account.Cards().Create(ctx, body.(*generated.CreateCardRequest))
		return resp, err
	},
	"CloseCard": func(ctx context.Context, _ *fizzy.Client, account *fizzy.AccountClient, tc TestCase) (*fizzy.Response, error) {
		return account.Cards().Close(ctx, paramStr(tc.PathParams["cardNumber"]))
	},
	"PostponeCard": func(ctx context.Context, _ *fizzy.Client, account *fizzy.AccountClient, tc TestCase) (*fizzy.Response, error) {
		return account.Cards().Postpone(ctx, paramStr(tc.PathParams["cardNumber"]))
	},
	"TriageCard": func(ctx context.Context, _ *fizzy.Client, account *fizzy.AccountClient, tc TestCase) (*fizzy.Response, error) {
		body, err := typedBody(tc.RequestBody, new(generated.TriageCardRequest))
		if err != nil {
			return nil, err
		}
		return account.Cards().Triage(ctx, paramStr(tc.PathParams["cardNumber"]), body.(*generated.TriageCardRequest))
	},
	"MoveColumnLeft": func(ctx context.Context, _ *fizzy.Client, account *fizzy.AccountClient, tc TestCase) (*fizzy.Response, error) {
		return account.Columns().MoveLeft(ctx, paramStr(tc.PathParams["columnId"]))
	},
	"MoveColumnRight": func(ctx context.Context, _ *fizzy.Client, account *fizzy.AccountClient, tc TestCase) (*fizzy.Response, error) {
		return account.Columns().MoveRight(ctx, paramStr(tc.PathParams["columnId"]))
	},
}

// executeGenerated runs a case through generatedCalls, with the retry
// markers executeSingle applies.
func executeGenerated(ctx context.Context, client *fizzy.Client, tc TestCase, accountID string, call generatedCall) *ExecResult {
	if noRetryOps[tc.Operation] {
		ctx = fizzy.WithNoRetry(ctx)
	}
	if idempotentPostOps[tc.Operation] {
		ctx = fizzy.WithIdempotent(ctx)
	}
	var account *fizzy.AccountClient
	if accountID != "" {
		account = client.ForAccount(accountID)
	}
	resp, err := call(ctx, client, account, tc)
	return &ExecResult{resp: resp, err: err}
}

// followPages drives a page sibling the way the page-read cases ask (README,
// "Single-page reads"): one call with the case's continuation, then up to
// FollowNext more, each passed the previous page's continuation through its
// string form, stopping early on the last page. read returns that page's
// continuation ("" on the last page). "{origin}" in the case's continuation
// is the mock server's origin.
func followPages(tc TestCase, origin string, read func(continuation string) (string, error)) error {
	continuation := ""
	if tc.Continuation != nil {
		continuation = strings.ReplaceAll(*tc.Continuation, "{origin}", origin)
	}
	next, err := read(continuation)
	if err != nil {
		return err
	}
	for i := 0; i < tc.FollowNext && next != ""; i++ {
		if next, err = read(next); err != nil {
			return err
		}
	}
	return nil
}

// pageMeta exposes a page's portable metadata for responseMeta assertions.
// Absent next and totalCount are a bare nil, so "expected": null compares.
func pageMeta[T any](page *fizzy.Page[T]) map[string]any {
	var next any
	if page.Next != "" {
		next = page.Next
	}
	var totalCount any
	if page.TotalCount != nil {
		totalCount = *page.TotalCount
	}
	return map[string]any{
		"itemCount":  len(page.Items),
		"hasNext":    page.HasNext(),
		"next":       next,
		"totalCount": totalCount,
	}
}

// readPages calls a page sibling as followPages directs and returns the last
// page's metadata.
func readPages[T any](tc TestCase, origin string, call func(continuation string) (*fizzy.Page[T], error)) *ExecResult {
	var last *fizzy.Page[T]
	err := followPages(tc, origin, func(continuation string) (string, error) {
		page, err := call(continuation)
		if err != nil {
			return "", err
		}
		last = page
		return page.Next, nil
	})
	if err != nil {
		return &ExecResult{err: err}
	}
	return &ExecResult{meta: pageMeta(last)}
}

// executePage dispatches a page-read case (operation id + "Page") to the
// generated page sibling. An unknown page operation fails the case rather
// than falling through to the generic list path.
func executePage(ctx context.Context, client *fizzy.Client, tc TestCase, origin string) *ExecResult {
	// A page sibling builds its first request from its own path parameters,
	// as its list method does. The path-string siblings take no filters, so a
	// case's queryParams would have nowhere to go: only the search sibling's
	// q is passed, and any other is refused rather than dropped.
	var q *string
	for name, value := range tc.QueryParams {
		if tc.Operation == "SearchCardsPage" && name == "q" {
			s := paramStr(value)
			q = &s
			continue
		}
		return &ExecResult{err: fmt.Errorf("page case %q has queryParams %q, which the Go page dispatch does not pass", tc.Name, name)}
	}
	account := client.ForAccount(paramStr(tc.PathParams["accountId"]))
	switch tc.Operation {
	case "SearchCardsPage":
		return readPages(tc, origin, func(continuation string) (*fizzy.Page[generated.Card], error) {
			return account.Search().SearchPage(ctx, q, continuation)
		})
	case "ListBoardsPage":
		return readPages(tc, origin, func(continuation string) (*fizzy.Page[generated.Board], error) {
			return account.Boards().ListPage(ctx, "", continuation)
		})
	case "ListColumnCardsPage":
		boardID := paramStr(tc.PathParams["boardId"])
		columnID := paramStr(tc.PathParams["columnId"])
		return readPages(tc, origin, func(continuation string) (*fizzy.Page[generated.Card], error) {
			return account.Cards().ListColumnCardsPage(ctx, boardID, columnID, "", continuation)
		})
	default:
		return &ExecResult{err: fmt.Errorf("no page sibling dispatch for operation %q", tc.Operation)}
	}
}

// typedRequestBodies are the operations whose fixture body the runner sends
// through the SDK's generated request type rather than as a raw map, so the
// case sees what that type's json tags put on the wire. These are the request
// types with list fields, where an empty list has to reach the server as []
// and not be dropped as unset, and those with optional booleans, where false
// has to reach it and not be dropped as unset, and those with an explicit
// clear (a Clear<Field> flag), where "" has to reach it and not be dropped.
var typedRequestBodies = map[string]func() any{
	"BulkReadNotifications": func() any { return new(generated.BulkReadNotificationsRequest) },
	"CreateBoard":           func() any { return new(generated.CreateBoardRequest) },
	"CreateStep":            func() any { return new(generated.CreateStepRequest) },
	"CreateWebhook":         func() any { return new(generated.CreateWebhookRequest) },
	"UpdateBoard":           func() any { return new(generated.UpdateBoardRequest) },
	"UpdateCard":            func() any { return new(generated.UpdateCardRequest) },
	"UpdateStep":            func() any { return new(generated.UpdateStepRequest) },
	"UpdateUser":            func() any { return new(generated.UpdateUserRequest) },
	"UpdateWebhook":         func() any { return new(generated.UpdateWebhookRequest) },
}

// typedBody decodes a fixture's request body into dst, the generated request
// type, refusing any key the type doesn't have so a fixture can't pass by
// sending a field the type would drop.
func typedBody(raw map[string]any, dst any) (any, error) {
	encoded, err := json.Marshal(raw)
	if err != nil {
		return nil, err
	}
	// A type with its own UnmarshalJSON (the explicit-clear request types)
	// decodes without the decoder's DisallowUnknownFields, so the keys are
	// checked first against a method-less struct of the same fields.
	if _, custom := dst.(json.Unmarshaler); custom {
		if err := disallowUnknownFields(encoded, dst); err != nil {
			return nil, err
		}
	}
	dec := json.NewDecoder(strings.NewReader(string(encoded)))
	dec.DisallowUnknownFields()
	if err := dec.Decode(dst); err != nil {
		return nil, fmt.Errorf("request body doesn't fit %T: %w", dst, err)
	}
	return dst, nil
}

// disallowUnknownFields refuses a key of encoded that dst's struct type has
// no field for, decoding into a struct with dst's fields and none of its
// methods.
func disallowUnknownFields(encoded []byte, dst any) error {
	t := reflect.TypeOf(dst).Elem()
	fields := make([]reflect.StructField, t.NumField())
	for i := range fields {
		fields[i] = t.Field(i)
	}
	dec := json.NewDecoder(strings.NewReader(string(encoded)))
	dec.DisallowUnknownFields()
	if err := dec.Decode(reflect.New(reflect.StructOf(fields)).Interface()); err != nil {
		return fmt.Errorf("request body doesn't fit %T: %w", dst, err)
	}
	return nil
}

// hasResponseBodyAssertions reports whether a case reads the SDK's decoded
// result, which only a typed read produces.
func hasResponseBodyAssertions(tc TestCase) bool {
	for _, a := range tc.Assertions {
		if a.Type == "responseBody" {
			return true
		}
	}
	return false
}

// typedReads run an operation through its generated service method, so a
// responseBody assertion sees what the SDK's model decoded rather than the
// raw body. A case asserting responseBody on an operation missing here fails.
var typedReads = map[string]func(ctx context.Context, account *fizzy.AccountClient, p map[string]any, body map[string]any) (any, *fizzy.Response, error){
	"GetCard": func(ctx context.Context, account *fizzy.AccountClient, p map[string]any, body map[string]any) (any, *fizzy.Response, error) {
		return account.Cards().Get(ctx, paramStr(p["cardNumber"]))
	},
	"GetUser": func(ctx context.Context, account *fizzy.AccountClient, p map[string]any, body map[string]any) (any, *fizzy.Response, error) {
		return account.Users().Get(ctx, paramStr(p["userId"]))
	},
	"GetAccountExport": func(ctx context.Context, account *fizzy.AccountClient, p map[string]any, body map[string]any) (any, *fizzy.Response, error) {
		return account.Account().GetExport(ctx, paramStr(p["exportId"]))
	},
	"GetNotificationSettings": func(ctx context.Context, account *fizzy.AccountClient, _ map[string]any, body map[string]any) (any, *fizzy.Response, error) {
		return account.Notifications().GetSettings(ctx)
	},
	"CreateDirectUpload": func(ctx context.Context, account *fizzy.AccountClient, _ map[string]any, body map[string]any) (any, *fizzy.Response, error) {
		req, err := typedBody(body, new(generated.CreateDirectUploadRequest))
		if err != nil {
			return nil, nil, err
		}
		return account.Uploads().CreateDirectUpload(ctx, req.(*generated.CreateDirectUploadRequest))
	},
	"PublishBoard": func(ctx context.Context, account *fizzy.AccountClient, p map[string]any, _ map[string]any) (any, *fizzy.Response, error) {
		return account.Boards().Publish(ctx, paramStr(p["boardId"]))
	},
	"GetJoinCode": func(ctx context.Context, account *fizzy.AccountClient, _ map[string]any, body map[string]any) (any, *fizzy.Response, error) {
		return account.Account().GetJoinCode(ctx)
	},
	// UpdateBoard may answer 204 with no board (x-fizzy-no-content-success),
	// so its typed method's result is optional: the nil *generated.Board is
	// returned as is, for responseBody's no-value check to see.
	"UpdateBoard": func(ctx context.Context, account *fizzy.AccountClient, p map[string]any, body map[string]any) (any, *fizzy.Response, error) {
		req, err := typedBody(body, new(generated.UpdateBoardRequest))
		if err != nil {
			return nil, nil, err
		}
		return account.Boards().Update(ctx, paramStr(p["boardId"]), req.(*generated.UpdateBoardRequest))
	},
	"UpdateUser": func(ctx context.Context, account *fizzy.AccountClient, p map[string]any, body map[string]any) (any, *fizzy.Response, error) {
		req, err := typedBody(body, new(generated.UpdateUserRequest))
		if err != nil {
			return nil, nil, err
		}
		return account.Users().Update(ctx, paramStr(p["userId"]), req.(*generated.UpdateUserRequest))
	},
}

// executeUpload runs a case through UploadsService.Upload with requestBody's
// filename, contentType and data (the file's bytes as a UTF-8 string). Any
// other key is a fixture error.
func executeUpload(ctx context.Context, client *fizzy.Client, tc TestCase, accountID string) *ExecResult {
	if accountID == "" {
		return &ExecResult{fixtureErr: fmt.Errorf("UploadsUpload needs an accountId path parameter")}
	}
	var input struct {
		Filename    string  `json:"filename"`
		ContentType string  `json:"contentType"`
		Data        *string `json:"data"`
	}
	if _, err := typedBody(tc.RequestBody, &input); err != nil {
		return &ExecResult{fixtureErr: err}
	}
	if input.Data == nil {
		return &ExecResult{fixtureErr: fmt.Errorf("UploadsUpload's requestBody needs data")}
	}
	uploaded, err := client.ForAccount(accountID).Uploads().Upload(ctx,
		fizzy.BytesBody("", []byte(*input.Data)),
		&fizzy.UploadOptions{Filename: input.Filename, ContentType: input.ContentType})
	if err != nil {
		return &ExecResult{err: err}
	}
	return &ExecResult{decoded: uploaded, typed: true}
}

// executeTyped runs a case through typedReads and keeps the decoded model.
func executeTyped(ctx context.Context, client *fizzy.Client, tc TestCase, accountID string) *ExecResult {
	read, ok := typedReads[tc.Operation]
	if !ok {
		return &ExecResult{fixtureErr: fmt.Errorf("responseBody needs a typed read; the Go runner has none for %q (add it to typedReads)", tc.Operation)}
	}
	if accountID == "" {
		return &ExecResult{fixtureErr: fmt.Errorf("typed read %q needs an accountId path parameter", tc.Operation)}
	}
	if noRetryOps[tc.Operation] {
		ctx = fizzy.WithNoRetry(ctx)
	}
	decoded, resp, err := read(ctx, client.ForAccount(accountID), tc.PathParams, tc.RequestBody)
	if err != nil {
		return &ExecResult{resp: resp, err: err}
	}
	return &ExecResult{resp: resp, decoded: decoded, typed: true}
}

// isAbsent reports whether a typed result is the SDK's "no value": a nil
// interface, or a nil pointer inside one (a typed method's *T result). A nil
// slice or map is not absent here: no typed method returns one for "none".
func isAbsent(v any) bool {
	if v == nil {
		return true
	}
	rv := reflect.ValueOf(v)
	return rv.Kind() == reflect.Pointer && rv.IsNil()
}

// responseBodyAt re-serializes the decoded result to JSON and reads the
// dot-separated path in it (a number indexes an array).
func responseBodyAt(decoded any, path string) (any, error) {
	encoded, err := json.Marshal(decoded)
	if err != nil {
		return nil, fmt.Errorf("re-encode the decoded result: %w", err)
	}
	var cur any
	if err := json.Unmarshal(encoded, &cur); err != nil {
		return nil, err
	}
	if path == "" {
		return cur, nil
	}
	for _, key := range strings.Split(path, ".") {
		switch node := cur.(type) {
		case map[string]any:
			v, ok := node[key]
			if !ok {
				return nil, fmt.Errorf("%q: no key %q in the re-encoded result", path, key)
			}
			cur = v
		case []any:
			var i int
			if _, err := fmt.Sscanf(key, "%d", &i); err != nil || i < 0 || i >= len(node) || fmt.Sprint(i) != key {
				return nil, fmt.Errorf("%q: %q is not an index of a %d-element array", path, key, len(node))
			}
			cur = node[i]
		default:
			return nil, fmt.Errorf("%q: %q reads into a %T", path, key, cur)
		}
	}
	return cur, nil
}

// bodyValueEqual compares a responseBody value with its expectation. Two
// RFC 3339 strings compare as instants, since the Go SDK decodes instants
// into time.Time and re-encodes them in its own spelling of the same moment
// (Z for +00:00, no .000). Anything else compares as JSON values.
func bodyValueEqual(expected, actual any) bool {
	if es, ok := expected.(string); ok {
		if as, ok := actual.(string); ok {
			et, eerr := time.Parse(time.RFC3339Nano, es)
			at, aerr := time.Parse(time.RFC3339Nano, as)
			if eerr == nil && aerr == nil {
				return et.Equal(at)
			}
		}
	}
	return reflect.DeepEqual(normalizeNumbers(expected), normalizeNumbers(actual))
}

// normalizeNumbers makes every JSON number a float64, so json.Number and
// float64 decodings of the same number compare equal.
func normalizeNumbers(v any) any {
	switch x := v.(type) {
	case json.Number:
		f, err := x.Float64()
		if err != nil {
			return x.String()
		}
		return f
	case map[string]any:
		out := make(map[string]any, len(x))
		for k, e := range x {
			out[k] = normalizeNumbers(e)
		}
		return out
	case []any:
		out := make([]any, len(x))
		for i, e := range x {
			out[i] = normalizeNumbers(e)
		}
		return out
	default:
		return v
	}
}

// executeSingle handles non-list operations (GET, POST, PATCH, PUT, DELETE).
func executeSingle(ctx context.Context, client *fizzy.Client, tc TestCase, path string, accountID string) *ExecResult {
	// Wrap ctx with WithNoRetry for operations that have retry_on: null and are not POST
	if noRetryOps[tc.Operation] {
		ctx = fizzy.WithNoRetry(ctx)
	}
	// Wrap ctx with WithIdempotent for POST operations marked idempotent
	if idempotentPostOps[tc.Operation] {
		ctx = fizzy.WithIdempotent(ctx)
	}

	var body any
	if tc.RequestBody != nil {
		body = tc.RequestBody
		if typed, ok := typedRequestBodies[tc.Operation]; ok {
			v, err := typedBody(tc.RequestBody, typed())
			if err != nil {
				return &ExecResult{err: err}
			}
			body = v
		}
	}

	if accountID != "" {
		account := client.ForAccount(accountID)
		cleanPath := strings.TrimPrefix(path, "/"+url.PathEscape(accountID))

		switch tc.Method {
		case "GET":
			resp, err := account.Get(ctx, cleanPath)
			return &ExecResult{resp: resp, err: err}
		case "POST":
			resp, err := account.Post(ctx, cleanPath, body)
			return &ExecResult{resp: resp, err: err}
		case "PATCH":
			resp, err := account.Patch(ctx, cleanPath, body)
			return &ExecResult{resp: resp, err: err}
		case "PUT":
			resp, err := account.Put(ctx, cleanPath, body)
			return &ExecResult{resp: resp, err: err}
		case "DELETE":
			resp, err := account.Delete(ctx, cleanPath)
			return &ExecResult{resp: resp, err: err}
		default:
			return &ExecResult{err: fmt.Errorf("unsupported method %q for account-scoped path", tc.Method)}
		}
	}

	switch tc.Method {
	case "GET":
		resp, err := client.Get(ctx, path)
		return &ExecResult{resp: resp, err: err}
	case "POST":
		resp, err := client.Post(ctx, path, body)
		return &ExecResult{resp: resp, err: err}
	case "PATCH":
		resp, err := client.Patch(ctx, path, body)
		return &ExecResult{resp: resp, err: err}
	case "PUT":
		resp, err := client.Put(ctx, path, body)
		return &ExecResult{resp: resp, err: err}
	case "DELETE":
		resp, err := client.Delete(ctx, path)
		return &ExecResult{resp: resp, err: err}
	}

	return &ExecResult{err: fmt.Errorf("unsupported method: %s", tc.Method)}
}

// asFizzyError extracts a *fizzy.Error from an error chain.
func asFizzyError(err error) (*fizzy.Error, bool) {
	var apiErr *fizzy.Error
	if errors.As(err, &apiErr) {
		return apiErr, true
	}
	return nil, false
}

// assertResult represents the outcome of checking a single assertion.
type assertResult int

const (
	assertPass assertResult = iota
	assertFail
	assertSkip
)

// checkAssertions validates all assertions for a test case.
// Returns pass, fail, or skip. A test is skipped only when every assertion was skipped.
func checkAssertions(tc TestCase, result *ExecResult, records []RequestRecord) assertResult {
	if result.fixtureErr != nil {
		fmt.Printf("    FIXTURE ERROR: %v\n", result.fixtureErr)
		return assertFail
	}

	anyFailed := false
	anyEvaluated := false

	for _, a := range tc.Assertions {
		switch checkAssertion(tc, a, result, records) {
		case assertFail:
			anyFailed = true
			anyEvaluated = true
		case assertPass:
			anyEvaluated = true
		}
	}

	if anyFailed {
		return assertFail
	}
	if !anyEvaluated {
		return assertSkip
	}
	return assertPass
}

// checkAssertion validates a single assertion.
func checkAssertion(tc TestCase, a Assertion, result *ExecResult, records []RequestRecord) assertResult {
	switch a.Type {
	case "requestCount":
		expected := toInt(a.Expected)
		actual := len(records)
		if actual != expected {
			fmt.Printf("    ASSERT FAIL [requestCount]: expected %d, got %d\n", expected, actual)
			return assertFail
		}
		return assertPass

	case "delayBetweenRequests":
		minMs := a.Min
		if minMs <= 0 {
			minMs = toInt(a.Expected)
		}
		if len(records) < 2 {
			fmt.Printf("    ASSERT FAIL [delayBetweenRequests]: need at least 2 requests, got %d\n", len(records))
			return assertFail
		}
		for i := 1; i < len(records); i++ {
			delay := records[i].Time.Sub(records[i-1].Time)
			if delay.Milliseconds() < int64(minMs) {
				fmt.Printf("    ASSERT FAIL [delayBetweenRequests]: delay between request %d and %d was %dms, expected >= %dms\n",
					i, i+1, delay.Milliseconds(), minMs)
				return assertFail
			}
		}
		return assertPass

	case "statusCode":
		expected := toInt(a.Expected)
		var actual int
		if result.resp != nil {
			actual = result.resp.StatusCode
		} else if result.err != nil {
			if apiErr, ok := asFizzyError(result.err); ok {
				actual = apiErr.HTTPStatus
				// Infer HTTP status from error code when HTTPStatus is not set
				if actual == 0 {
					actual = inferHTTPStatus(apiErr.Code)
				}
			}
		}
		if actual != expected {
			fmt.Printf("    ASSERT FAIL [statusCode]: expected %d, got %d (err=%v)\n", expected, actual, result.err)
			return assertFail
		}
		return assertPass

	case "noError":
		if result.err != nil {
			fmt.Printf("    ASSERT FAIL [noError]: got error: %v\n", result.err)
			return assertFail
		}
		return assertPass

	case "errorCode":
		expected := fmt.Sprint(a.Expected)
		if result.err == nil {
			fmt.Printf("    ASSERT FAIL [errorCode]: expected error with code %q, got no error\n", expected)
			return assertFail
		}
		// A FreshnessRequire read not confirmed fresh is its own type, not a
		// status-mapped *fizzy.Error (README, "Read-your-writes tokens").
		var notConfirmed *fizzy.NotConfirmedError
		if errors.As(result.err, &notConfirmed) {
			if expected != "not_confirmed" {
				fmt.Printf("    ASSERT FAIL [errorCode]: expected %q, got %q (%v)\n", expected, "not_confirmed", result.err)
				return assertFail
			}
			return assertPass
		}
		apiErr, ok := asFizzyError(result.err)
		if !ok {
			fmt.Printf("    ASSERT FAIL [errorCode]: error is not *fizzy.Error: %T: %v\n", result.err, result.err)
			return assertFail
		}
		if apiErr.Code != expected {
			fmt.Printf("    ASSERT FAIL [errorCode]: expected %q, got %q\n", expected, apiErr.Code)
			return assertFail
		}
		return assertPass

	case "errorField":
		if result.err == nil {
			fmt.Printf("    ASSERT FAIL [errorField]: expected error, got nil\n")
			return assertFail
		}
		apiErr, ok := asFizzyError(result.err)
		if !ok {
			fmt.Printf("    ASSERT FAIL [errorField]: error is not *fizzy.Error\n")
			return assertFail
		}
		expected := fmt.Sprint(a.Expected)
		switch a.Path {
		case "requestId":
			if apiErr.RequestID != expected {
				fmt.Printf("    ASSERT FAIL [errorField.requestId]: expected %q, got %q\n", expected, apiErr.RequestID)
				return assertFail
			}
		case "httpStatus":
			if want := toInt(a.Expected); apiErr.HTTPStatus != want {
				fmt.Printf("    ASSERT FAIL [errorField.httpStatus]: expected %d, got %d\n", want, apiErr.HTTPStatus)
				return assertFail
			}
		case "retryable":
			want, isBool := a.Expected.(bool)
			if !isBool || apiErr.Retryable != want {
				fmt.Printf("    ASSERT FAIL [errorField.retryable]: expected %v, got %v\n", a.Expected, apiErr.Retryable)
				return assertFail
			}
		case "idempotencyKey":
			if apiErr.IdempotencyKey != expected {
				fmt.Printf("    ASSERT FAIL [errorField.idempotencyKey]: expected %q, got %q\n", expected, apiErr.IdempotencyKey)
				return assertFail
			}
		case "message":
			// The error's own message, exactly: errorMessage only checks containment.
			if apiErr.Message != expected {
				fmt.Printf("    ASSERT FAIL [errorField.message]: expected %q, got %q\n", expected, apiErr.Message)
				return assertFail
			}
		default:
			fmt.Printf("    ASSERT FAIL [errorField]: unknown field path %q\n", a.Path)
			return assertFail
		}
		return assertPass

	case "headerPresent":
		headerName := a.Path
		if len(records) == 0 {
			fmt.Printf("    ASSERT FAIL [headerPresent]: no requests recorded\n")
			return assertFail
		}
		last, ok := indexedRecord("headerPresent", a, records, len(records)-1)
		if !ok {
			return assertFail
		}
		if last.Header.Get(headerName) == "" {
			fmt.Printf("    ASSERT FAIL [headerPresent]: header %q not present\n", headerName)
			return assertFail
		}
		return assertPass

	case "headerValue":
		headerName := a.Path
		expected := fmt.Sprint(a.Expected)
		if len(records) == 0 {
			fmt.Printf("    ASSERT FAIL [headerValue]: no requests recorded\n")
			return assertFail
		}
		last, ok := indexedRecord("headerValue", a, records, len(records)-1)
		if !ok {
			return assertFail
		}
		actual := last.Header.Get(headerName)
		if actual != expected {
			fmt.Printf("    ASSERT FAIL [headerValue]: header %q expected %q, got mismatch (len=%d)\n", headerName, expected, len(actual))
			return assertFail
		}
		return assertPass

	case "requestPath":
		expected := fmt.Sprint(a.Expected)
		if len(records) == 0 {
			fmt.Printf("    ASSERT FAIL [requestPath]: no requests recorded\n")
			return assertFail
		}
		// index selects the request (default 0: the initial request, not retries)
		if a.at(0) < 0 || a.at(0) >= len(records) {
			fmt.Printf("    ASSERT FAIL [requestPath]: no request at index %d (%d recorded)\n", a.at(0), len(records))
			return assertFail
		}
		got := records[a.at(0)]
		if got.Path != expected {
			fmt.Printf("    ASSERT FAIL [requestPath]: request %d expected %q, got %q\n", a.at(0), expected, got.Path)
			return assertFail
		}
		return assertPass

	case "requestQueryParam":
		paramName := a.Path
		if len(records) == 0 {
			fmt.Printf("    ASSERT FAIL [requestQueryParam]: no requests recorded\n")
			return assertFail
		}
		// index selects the request (default 0: the first request)
		if a.at(0) < 0 || a.at(0) >= len(records) {
			fmt.Printf("    ASSERT FAIL [requestQueryParam]: no request at index %d (%d recorded)\n", a.at(0), len(records))
			return assertFail
		}
		vals, _ := url.ParseQuery(records[a.at(0)].RawQuery)
		if arr, ok := a.Expected.([]any); ok {
			expected := make([]string, len(arr))
			for i, item := range arr {
				expected[i] = fmt.Sprint(item)
			}
			actual := vals[paramName]
			if !slices.Equal(actual, expected) {
				fmt.Printf("    ASSERT FAIL [requestQueryParam]: param %q expected %q, got %q\n", paramName, expected, actual)
				return assertFail
			}
			return assertPass
		}
		expected := fmt.Sprint(a.Expected)
		actual := vals.Get(paramName)
		if actual != expected {
			fmt.Printf("    ASSERT FAIL [requestQueryParam]: param %q expected %q, got %q\n", paramName, expected, actual)
			return assertFail
		}
		return assertPass

	case "urlOrigin":
		expected := fmt.Sprint(a.Expected)
		if expected == "rejected" {
			if result.err != nil {
				return assertPass
			}
			fmt.Printf("    ASSERT FAIL [urlOrigin]: expected error (rejected), got success\n")
			return assertFail
		}
		return assertPass

	case "responseMeta":
		if result.meta == nil {
			fmt.Printf("    ASSERT FAIL [responseMeta]: no page metadata (err=%v)\n", result.err)
			return assertFail
		}
		actual, ok := result.meta[a.Path]
		if !ok {
			fmt.Printf("    ASSERT FAIL [responseMeta]: unknown path %q\n", a.Path)
			return assertFail
		}
		if !metaEqual(a.Expected, actual, result.origin) {
			fmt.Printf("    ASSERT FAIL [responseMeta]: %s expected %v, got %v\n", a.Path, a.Expected, actual)
			return assertFail
		}
		return assertPass

	case "responseBody":
		if !result.typed {
			fmt.Printf("    ASSERT FAIL [responseBody]: no typed result (err=%v)\n", result.err)
			return assertFail
		}
		// No path: the whole result. Expected null passes only when the SDK
		// returned no value, not a zero-valued model that re-encodes as {}.
		if a.Path == "" && a.Expected == nil {
			if !isAbsent(result.decoded) {
				fmt.Printf("    ASSERT FAIL [responseBody]: expected no value, got %T %+v\n", result.decoded, result.decoded)
				return assertFail
			}
			return assertPass
		}
		if isAbsent(result.decoded) {
			fmt.Printf("    ASSERT FAIL [responseBody]: %q expected %v, but the SDK returned no value\n", a.Path, a.Expected)
			return assertFail
		}
		actual, err := responseBodyAt(result.decoded, a.Path)
		if err != nil {
			fmt.Printf("    ASSERT FAIL [responseBody]: %v\n", err)
			return assertFail
		}
		if !bodyValueEqual(a.Expected, actual) {
			fmt.Printf("    ASSERT FAIL [responseBody]: %s expected %v, got %v\n", a.Path, a.Expected, actual)
			return assertFail
		}
		return assertPass

	case "errorMessage":
		if result.err == nil {
			fmt.Printf("    ASSERT FAIL [errorMessage]: expected error, got nil\n")
			return assertFail
		}
		expected := fmt.Sprint(a.Expected)
		if !strings.Contains(result.err.Error(), expected) {
			fmt.Printf("    ASSERT FAIL [errorMessage]: expected message containing %q, got %q\n", expected, result.err.Error())
			return assertFail
		}
		return assertPass

	case "headerInjected":
		expected := fmt.Sprint(a.Expected)
		if a.at(0) < 0 || a.at(0) >= len(records) {
			fmt.Printf("    ASSERT FAIL [headerInjected]: expected %s=%q on request index %d, but %d requests were recorded\n", a.Path, expected, a.at(0), len(records))
			return assertFail
		}
		if actual := records[a.at(0)].Header.Get(a.Path); actual != expected {
			fmt.Printf("    ASSERT FAIL [headerInjected]: expected %s=%q on request index %d, got %q\n", a.Path, expected, a.at(0), actual)
			return assertFail
		}
		return assertPass

	case "headerAbsent":
		// a.Path is the header name; http.Header canonicalizes it, so the
		// match is case-insensitive. An empty name names no header, and its
		// absence would pass whatever was sent: the fixture is malformed.
		if strings.TrimSpace(a.Path) == "" {
			fmt.Printf("    ASSERT FAIL [headerAbsent]: path must name a header\n")
			return assertFail
		}
		if a.at(0) < 0 || a.at(0) >= len(records) {
			fmt.Printf("    ASSERT FAIL [headerAbsent]: expected no %s on request index %d, but %d requests were recorded\n", a.Path, a.at(0), len(records))
			return assertFail
		}
		if values := records[a.at(0)].Header.Values(strings.TrimSpace(a.Path)); len(values) > 0 {
			fmt.Printf("    ASSERT FAIL [headerAbsent]: expected no %s on request index %d, got %q\n", a.Path, a.at(0), values)
			return assertFail
		}
		return assertPass

	case "requestHeaderSame":
		if msg := requestHeaderSameFailure(a, records); msg != "" {
			fmt.Printf("    ASSERT FAIL [requestHeaderSame]: %s\n", msg)
			return assertFail
		}
		return assertPass

	case "requestMethod":
		expected := fmt.Sprint(a.Expected)
		got, ok := indexedRecord("requestMethod", a, records, 0)
		if !ok {
			return assertFail
		}
		if got.Method != expected {
			fmt.Printf("    ASSERT FAIL [requestMethod]: request %d expected %q, got %q\n", a.at(0), expected, got.Method)
			return assertFail
		}
		return assertPass

	case "errorMessageAbsent":
		expected := fmt.Sprint(a.Expected)
		if expected == "" {
			fmt.Printf("    ASSERT FAIL [errorMessageAbsent]: expected must name the text\n")
			return assertFail
		}
		if result.err == nil {
			fmt.Printf("    ASSERT FAIL [errorMessageAbsent]: expected an error, got none\n")
			return assertFail
		}
		// Every rendering: the error's text, %+v, and each link of its chain.
		for e := result.err; e != nil; e = errors.Unwrap(e) {
			for _, text := range []string{e.Error(), fmt.Sprintf("%+v", e)} {
				if strings.Contains(text, expected) {
					fmt.Printf("    ASSERT FAIL [errorMessageAbsent]: the error renders %q\n", expected)
					return assertFail
				}
			}
		}
		return assertPass

	case "requestScheme":
		if len(records) == 0 {
			fmt.Printf("    ASSERT FAIL [requestScheme]: no requests recorded\n")
			return assertFail
		}
		return assertPass

	case "foreignRequestCount":
		actual := result.foreignRequests
		if a.Expected != nil {
			expected, ok := exactInt(a.Expected)
			if !ok {
				fmt.Printf("    ASSERT FAIL [foreignRequestCount]: expected must be an integer, got %v\n", a.Expected)
				return assertFail
			}
			if actual != expected {
				fmt.Printf("    ASSERT FAIL [foreignRequestCount]: expected %d, got %d\n", expected, actual)
				return assertFail
			}
			return assertPass
		}
		max, ok := exactInt(a.Max)
		if !ok {
			fmt.Printf("    ASSERT FAIL [foreignRequestCount]: needs an integer expected or max, got expected=%v max=%v\n", a.Expected, a.Max)
			return assertFail
		}
		if actual > max {
			fmt.Printf("    ASSERT FAIL [foreignRequestCount]: expected at most %d, got %d\n", max, actual)
			return assertFail
		}
		return assertPass

	case "requestBodyField":
		expected := fmt.Sprint(a.Expected)
		if len(records) == 0 {
			fmt.Printf("    ASSERT FAIL [requestBodyField]: no requests recorded\n")
			return assertFail
		}
		last, ok := indexedRecord("requestBodyField", a, records, lastWithBody(records))
		if !ok {
			return assertFail
		}
		var bodyMap map[string]any
		if err := json.Unmarshal(last.Body, &bodyMap); err != nil {
			fmt.Printf("    ASSERT FAIL [requestBodyField]: could not parse request body: %v\n", err)
			return assertFail
		}
		got, ok := bodyMap[expected]
		if !ok {
			fmt.Printf("    ASSERT FAIL [requestBodyField]: field %q not found in request body (keys: %v)\n", expected, mapKeys(bodyMap))
			return assertFail
		}
		if a.Value != nil {
			var want any
			if err := json.Unmarshal(a.Value, &want); err != nil {
				fmt.Printf("    ASSERT FAIL [requestBodyField]: value %s is not JSON: %v\n", a.Value, err)
				return assertFail
			}
			if !reflect.DeepEqual(normalizeNumbers(want), normalizeNumbers(got)) {
				fmt.Printf("    ASSERT FAIL [requestBodyField]: field %q is %#v, expected %s\n", expected, got, a.Value)
				return assertFail
			}
		}
		return assertPass

	default:
		fmt.Printf("    ASSERT SKIP [%s]: unsupported assertion type\n", a.Type)
		return assertSkip
	}
}

// lastWithBody is the index of the last recorded request that carried a body,
// else the last request (conformance/schema.json: an un-indexed
// requestBodyField reads "the last with a body").
func lastWithBody(records []RequestRecord) int {
	for i := len(records) - 1; i >= 0; i-- {
		if len(records[i].Body) > 0 {
			return i
		}
	}
	return len(records) - 1
}

// indexedRecord is the recorded request an assertion's index selects (absent:
// def), reporting a failure when there is none.
func indexedRecord(kind string, a Assertion, records []RequestRecord, def int) (RequestRecord, bool) {
	i := a.at(def)
	if i < 0 || i >= len(records) {
		fmt.Printf("    ASSERT FAIL [%s]: no request at index %d (%d recorded)\n", kind, i, len(records))
		return RequestRecord{}, false
	}
	return records[i], true
}

// metaEqual compares an expected responseMeta value from a fixture with the
// SDK's: null only matches a bare nil, numbers compare as integers, and
// "{origin}" in an expected string is the client's configured origin.
func metaEqual(expected, actual any, origin string) bool {
	switch exp := expected.(type) {
	case nil:
		return actual == nil
	case json.Number:
		want, err := exp.Int64()
		got, ok := actual.(int)
		return err == nil && ok && int64(got) == want
	case bool:
		got, ok := actual.(bool)
		return ok && got == exp
	case string:
		got, ok := actual.(string)
		return ok && got == strings.ReplaceAll(exp, "{origin}", origin)
	default:
		return false
	}
}

// inferHTTPStatus maps an error code to the expected HTTP status code
// when the SDK doesn't set HTTPStatus on the error.
func inferHTTPStatus(code string) int {
	switch code {
	case fizzy.CodeAuth:
		return 401
	case fizzy.CodeNotFound:
		return 404
	case fizzy.CodeForbidden:
		return 403
	case fizzy.CodeRateLimit:
		return 429
	case fizzy.CodeValidation:
		return 422
	default:
		return 0
	}
}

// toInt converts an assertion expected value to int.
func toInt(v any) int {
	switch n := v.(type) {
	case float64:
		return int(n)
	case json.Number:
		i, _ := n.Int64()
		return int(i)
	case int:
		return n
	case string:
		var i int
		fmt.Sscanf(n, "%d", &i)
		return i
	default:
		return 0
	}
}

// exactInt converts a JSON integer to int, refusing anything else (a fraction,
// a string, null), where toInt would read them all as 0.
func exactInt(v any) (int, bool) {
	switch n := v.(type) {
	case json.Number:
		i, err := n.Int64()
		return int(i), err == nil
	case float64:
		return int(n), n == float64(int(n))
	case int:
		return n, true
	}
	return 0, false
}

// mapKeys returns the keys of a map.
func mapKeys(m map[string]any) []string {
	keys := make([]string, 0, len(m))
	for k := range m {
		keys = append(keys, k)
	}
	return keys
}

// requestHeaderSameFailure checks a requestHeaderSame assertion: the header
// a.Path is on the request at index and the one at otherIndex exactly once
// each, and a.Expected (a boolean) says whether the two values are equal. It
// pins a value the SDK minted, which no fixture can spell. It returns the
// failure, or "" when the assertion passes.
func requestHeaderSameFailure(a Assertion, records []RequestRecord) string {
	expected, isBool := a.Expected.(bool)
	if !isBool {
		return fmt.Sprintf("expected must be a boolean, got %T", a.Expected)
	}
	if a.Index == nil || a.OtherIndex == nil {
		return "needs index and otherIndex"
	}
	if strings.TrimSpace(a.Path) == "" {
		return "path must name a header"
	}
	var values [2]string
	for i, idx := range [2]int{*a.Index, *a.OtherIndex} {
		if idx < 0 || idx >= len(records) {
			return fmt.Sprintf("no request at index %d (%d recorded)", idx, len(records))
		}
		v := records[idx].Header.Values(a.Path)
		if len(v) != 1 {
			return fmt.Sprintf("header %s sent %d times on request %d, want once: %q", a.Path, len(v), idx, v)
		}
		values[i] = v[0]
	}
	if same := values[0] == values[1]; same != expected {
		relation := "differ"
		if expected {
			relation = "be equal"
		}
		return fmt.Sprintf("header %s on requests %d and %d should %s, got %q and %q", a.Path, *a.Index, *a.OtherIndex, relation, values[0], values[1])
	}
	return ""
}
