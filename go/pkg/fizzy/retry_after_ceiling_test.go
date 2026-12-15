package fizzy

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
	"time"
)

// A Retry-After past MaxRetryAfter is not sat out: the answer comes back at
// once, unresent, carrying the server's value. One at or under it is honoured.

const farFutureDate = "Fri, 31 Dec 9999 23:59:59 GMT"

var pastCeiling = []struct {
	name, header string
	want         int
}{
	{"a day", "86400", 86400},
	{"wider than an int32", "99999999999", maxRetryAfterSeconds},
	{"25 digits", "1234567890123456789012345", maxRetryAfterSeconds},
	{"a far-future HTTP-date", farFutureDate, maxRetryAfterSeconds},
}

func TestParseRetryAfter(t *testing.T) {
	for header, want := range map[string]int{
		"":                              0,
		"0":                             0,
		"1":                             1,
		"60":                            60,
		"86400":                         86400,
		"2147483646":                    2147483646,
		"2147483647":                    maxRetryAfterSeconds,
		"2147483648":                    maxRetryAfterSeconds,
		"0000000000002147483647":        maxRetryAfterSeconds,
		"0000000000000000000000060":     60,
		"99999999999":                   maxRetryAfterSeconds,
		"1234567890123456789012345":     maxRetryAfterSeconds,
		farFutureDate:                   maxRetryAfterSeconds,
		"Thu, 01 Jan 1970 00:00:00 GMT": 0,
		"+5":                            0,
		"-5":                            0,
		"5s":                            0,
		"1.5":                           0,
		"soon":                          0,
	} {
		if got := parseRetryAfter(header); got != want {
			t.Errorf("parseRetryAfter(%q) = %d, want %d", header, got, want)
		}
	}
}

func TestParseRetryAfterRoundsAnHTTPDateUp(t *testing.T) {
	// A date between 60 and 61 seconds away (the second after next minute's,
	// counted from the start of this one) reads as 61, past the ceiling:
	// truncated, it would read 60 and be waited out, and resent before the date.
	date := time.Now().Truncate(time.Second).Add(MaxRetryAfter + time.Second).UTC().Format(http.TimeFormat)
	if got := parseRetryAfter(date); !retryAfterPastCeiling(got) {
		t.Errorf("parseRetryAfter(%q) = %d, want past the %v ceiling", date, got, MaxRetryAfter)
	}
}

func TestRateLimiterCooldownStopsAtTheCeiling(t *testing.T) {
	now := time.Now()
	cooldown := func(status, retryAfter int) time.Duration {
		rl := newRateLimiter(&RateLimitConfig{
			RequestsPerSecond: 100,
			BurstSize:         10,
			RespectRetryAfter: true,
			Now:               func() time.Time { return now },
		})
		hooks := &resilienceHooks{inner: NoopHooks{}, rateLimiter: rl}
		hooks.OnRequestEnd(context.Background(), RequestInfo{}, RequestResult{StatusCode: status, RetryAfter: retryAfter})
		return rl.RetryAfterRemaining()
	}
	for _, status := range []int{429, 503} {
		if got := cooldown(status, maxRetryAfterSeconds); got != MaxRetryAfter {
			t.Errorf("a %d's saturated Retry-After holds the limiter %v, want %v", status, got, MaxRetryAfter)
		}
		if got := cooldown(status, 5); got != 5*time.Second {
			t.Errorf("a %d asking for 5s holds the limiter %v, want 5s", status, got)
		}
	}
}

func TestRetryAfterPastCeiling(t *testing.T) {
	for seconds, want := range map[int]bool{0: false, 1: false, 60: false, 61: true, maxRetryAfterSeconds: true} {
		if got := retryAfterPastCeiling(seconds); got != want {
			t.Errorf("retryAfterPastCeiling(%d) = %v, want %v", seconds, got, want)
		}
	}
}

func TestClient_RetryAfterPastTheCeilingIsNotWaited(t *testing.T) {
	for _, tc := range pastCeiling {
		t.Run(tc.name, func(t *testing.T) {
			var requests atomic.Int32
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				if requests.Add(1) == 1 {
					w.Header().Set("Retry-After", tc.header)
					w.WriteHeader(http.StatusTooManyRequests)
					return
				}
				w.Header().Set("Content-Type", "application/json")
				_, _ = w.Write([]byte(`{"ok":true}`))
			}))
			defer server.Close()

			hooks := &retryAfterRecordingHooks{}
			client := NewClient(&Config{BaseURL: server.URL}, &StaticTokenProvider{Token: "test-token"},
				WithMaxRetries(3), WithBaseDelay(time.Millisecond), WithMaxJitter(time.Millisecond), WithHooks(hooks))

			start := time.Now()
			_, err := client.Get(context.Background(), "/cards/1")
			if elapsed := time.Since(start); elapsed > 5*time.Second {
				t.Errorf("took %v: the Retry-After was waited out", elapsed)
			}
			var apiErr *Error
			if !errors.As(err, &apiErr) || apiErr.Code != CodeRateLimit {
				t.Fatalf("err = %v, want a rate-limit error", err)
			}
			if got := requests.Load(); got != 1 {
				t.Errorf("requests = %d, want 1", got)
			}
			if want := fmt.Sprintf("Try again in %d seconds", tc.want); apiErr.Hint != want {
				t.Errorf("hint %q, want %q", apiErr.Hint, want)
			}
			if got := hooks.retryAfter.Load(); got != int64(tc.want) {
				t.Errorf("hooks saw RetryAfter %d, want %d", got, tc.want)
			}
		})
	}
}

func TestClient_RetryAfterUnderTheCeilingIsHonoured(t *testing.T) {
	var requests atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		if requests.Add(1) == 1 {
			w.Header().Set("Retry-After", "1")
			w.WriteHeader(http.StatusTooManyRequests)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"ok":true}`))
	}))
	defer server.Close()

	client := NewClient(&Config{BaseURL: server.URL}, &StaticTokenProvider{Token: "test-token"},
		WithBaseDelay(time.Millisecond), WithMaxJitter(time.Millisecond))
	start := time.Now()
	if _, err := client.Get(context.Background(), "/cards/1"); err != nil {
		t.Fatal(err)
	}
	if d := time.Since(start); d < 900*time.Millisecond {
		t.Errorf("resent after %v, before the Retry-After", d)
	}
	if got := requests.Load(); got != 2 {
		t.Errorf("requests = %d, want 2", got)
	}
}

func TestDefaultExecutor_RetryAfterPastTheCeilingIsNotWaited(t *testing.T) {
	for _, tc := range pastCeiling {
		t.Run(tc.name, func(t *testing.T) {
			var requests atomic.Int32
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				if requests.Add(1) == 1 {
					w.Header().Set("Retry-After", tc.header)
					w.WriteHeader(http.StatusTooManyRequests)
					return
				}
				w.Header().Set("Content-Type", "application/json")
				_, _ = w.Write([]byte("[" + boardJSON + "]"))
			}))
			defer srv.Close()

			c := wrappedDefault(t, srv.URL)
			start := time.Now()
			_, _, err := c.ForAccount("999").Boards().List(context.Background(), "")
			if elapsed := time.Since(start); elapsed > 5*time.Second {
				t.Errorf("took %v: the Retry-After was waited out", elapsed)
			}
			var apiErr *Error
			if !errors.As(err, &apiErr) || apiErr.Code != CodeRateLimit {
				t.Fatalf("err = %v, want a rate-limit error", err)
			}
			if got := requests.Load(); got != 1 {
				t.Errorf("requests = %d, want 1", got)
			}
			if want := fmt.Sprintf("Try again in %d seconds", tc.want); apiErr.Hint != want {
				t.Errorf("hint %q, want %q", apiErr.Hint, want)
			}
		})
	}
}

func TestUploadStorageRetryAfterPastTheCeilingIsNotResent(t *testing.T) {
	for _, code := range []int{http.StatusServiceUnavailable, http.StatusTooManyRequests} {
		for _, tc := range pastCeiling {
			t.Run(http.StatusText(code)+"/"+tc.name, func(t *testing.T) {
				s := newUpServer(t)
				s.puts = []func(http.ResponseWriter, *http.Request){status(code, "Retry-After", tc.header), status(204)}
				start := time.Now()
				_, err := upAccount(s).Uploads().Upload(context.Background(), hello(), pngOpts())
				if elapsed := time.Since(start); elapsed > 5*time.Second {
					t.Errorf("took %v: the Retry-After was waited out", elapsed)
				}
				var apiErr *Error
				if !errors.As(err, &apiErr) || apiErr.HTTPStatus != code {
					t.Fatalf("err = %v, want the storage %d", err, code)
				}
				if want := fmt.Sprintf("Try again in %d seconds", tc.want); apiErr.Hint != want {
					t.Errorf("hint %q, want %q", apiErr.Hint, want)
				}
				// The create, then one PUT.
				if got := len(s.requests()); got != 2 {
					t.Errorf("requests = %d, want the create and one PUT", got)
				}
			})
		}
	}
}

// retryAfterRecordingHooks records the RetryAfter of the last request.
type retryAfterRecordingHooks struct {
	NoopHooks
	retryAfter atomic.Int64
}

func (h *retryAfterRecordingHooks) OnRequestEnd(_ context.Context, _ RequestInfo, result RequestResult) {
	h.retryAfter.Store(int64(result.RetryAfter))
}

// A 503's Retry-After is read as a 429's is, as the Rust client reads it: one
// at or under the ceiling replaces the backoff, one past it ends the retries.

func TestClient_ServiceUnavailableRetryAfterIsHonoured(t *testing.T) {
	var requests atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		if requests.Add(1) == 1 {
			w.Header().Set("Retry-After", "1")
			w.WriteHeader(http.StatusServiceUnavailable)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"ok":true}`))
	}))
	defer server.Close()

	client := NewClient(&Config{BaseURL: server.URL}, &StaticTokenProvider{Token: "test-token"},
		WithBaseDelay(time.Millisecond), WithMaxJitter(time.Millisecond))
	start := time.Now()
	if _, err := client.Get(context.Background(), "/cards/1"); err != nil {
		t.Fatal(err)
	}
	if d := time.Since(start); d < 900*time.Millisecond {
		t.Errorf("resent after %v, before the Retry-After", d)
	}
	if got := requests.Load(); got != 2 {
		t.Errorf("requests = %d, want 2", got)
	}
}

func TestClient_ServiceUnavailableRetryAfterPastTheCeilingIsNotWaited(t *testing.T) {
	for _, tc := range pastCeiling {
		t.Run(tc.name, func(t *testing.T) {
			var requests atomic.Int32
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				if requests.Add(1) == 1 {
					w.Header().Set("Retry-After", tc.header)
					w.WriteHeader(http.StatusServiceUnavailable)
					return
				}
				w.Header().Set("Content-Type", "application/json")
				_, _ = w.Write([]byte(`{"ok":true}`))
			}))
			defer server.Close()

			client := NewClient(&Config{BaseURL: server.URL}, &StaticTokenProvider{Token: "test-token"},
				WithMaxRetries(3), WithBaseDelay(time.Millisecond), WithMaxJitter(time.Millisecond))
			start := time.Now()
			_, err := client.Get(context.Background(), "/cards/1")
			if elapsed := time.Since(start); elapsed > 5*time.Second {
				t.Errorf("took %v: the Retry-After was waited out", elapsed)
			}
			var apiErr *Error
			if !errors.As(err, &apiErr) || apiErr.HTTPStatus != http.StatusServiceUnavailable {
				t.Fatalf("err = %v, want the 503", err)
			}
			if got := requests.Load(); got != 1 {
				t.Errorf("requests = %d, want 1", got)
			}
			if want := fmt.Sprintf("Try again in %d seconds", tc.want); apiErr.Hint != want {
				t.Errorf("hint %q, want %q", apiErr.Hint, want)
			}
		})
	}
}

func TestClient_ServiceUnavailableRetryAfterDoesNotResendAPost(t *testing.T) {
	var requests atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		requests.Add(1)
		w.Header().Set("Retry-After", "1")
		w.WriteHeader(http.StatusServiceUnavailable)
	}))
	defer server.Close()

	client := NewClient(&Config{BaseURL: server.URL}, &StaticTokenProvider{Token: "test-token"},
		WithBaseDelay(time.Millisecond), WithMaxJitter(time.Millisecond))
	_, err := client.Post(context.Background(), "/cards.json", map[string]string{"title": "x"})
	var apiErr *Error
	if !errors.As(err, &apiErr) || apiErr.HTTPStatus != http.StatusServiceUnavailable {
		t.Fatalf("err = %v, want the 503", err)
	}
	if got := requests.Load(); got != 1 {
		t.Errorf("requests = %d, want 1", got)
	}
}

func TestDefaultExecutor_ServiceUnavailableRetryAfter(t *testing.T) {
	var requests atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		if requests.Add(1) == 1 {
			w.Header().Set("Retry-After", "1")
			w.WriteHeader(http.StatusServiceUnavailable)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte("[" + boardJSON + "]"))
	}))
	defer srv.Close()

	c := wrappedDefault(t, srv.URL)
	start := time.Now()
	if _, _, err := c.ForAccount("999").Boards().List(context.Background(), ""); err != nil {
		t.Fatal(err)
	}
	if d := time.Since(start); d < 900*time.Millisecond {
		t.Errorf("resent after %v, before the Retry-After", d)
	}
	if got := requests.Load(); got != 2 {
		t.Errorf("requests = %d, want 2", got)
	}
}
