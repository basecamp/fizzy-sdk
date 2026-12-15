package fizzy

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net/url"
	"strings"
	"testing"
	"time"
)

// What the shipped loggers log of an error in place of its text: its type (a
// *url.Error's operation and its cause's type), the SDK's kind for it, an
// *Error's code and status, and the request's URL as logURL projects it.
func TestShippedLoggersLogAnErrorsTypeKindAndURL(t *testing.T) {
	const requestURL = "https://fizzy.example/999/devices/fcm-SECRET?cursor=SECRET"
	for name, tc := range map[string]struct {
		err    error
		status int
		want   []string
	}{
		"timeout": {
			err:  &url.Error{Op: "Delete", URL: requestURL, Err: context.DeadlineExceeded},
			want: []string{`error_type="url.Error(Delete) / context.deadlineExceededError"`, "error_kind=timeout"},
		},
		"canceled": {
			err:  fmt.Errorf("unregister: %w", context.Canceled),
			want: []string{"error_type=*fmt.wrapError", "error_kind=canceled"},
		},
		"executor timeout": {
			err:  ErrExecutorTimeout,
			want: []string{"error_type=*errors.errorString", "error_kind=timeout"},
		},
		"too large": {
			err:  fmt.Errorf("failed to read response: %w", &bodyTooLargeError{limit: 10}),
			want: []string{`error_kind="too large"`},
		},
		"redirect refused": {
			err:    &url.Error{Op: "Get", URL: requestURL, Err: &crossOriginRedirectError{unparsable: true}},
			status: 302,
			want:   []string{`error_type="url.Error(Get) / *fizzy.crossOriginRedirectError"`, `error_kind="redirect refused"`, "status=302"},
		},
		"http status": {
			err:  &retryableError{err: ErrAPI(503, "Service unavailable")},
			want: []string{"error_type=*fizzy.retryableError", `error_kind="http status"`, "error_code=api_error", "status=503"},
		},
		"network error": {
			err:  networkError(&url.Error{Op: "Delete", URL: requestURL, Err: errors.New("connection reset")}, "https://fizzy.example"),
			want: []string{"error_type=*fizzy.Error", "error_code=network"},
		},
		"a transport's own Op": {
			err:  &url.Error{Op: "Get SECRET", URL: requestURL, Err: errors.New("x")},
			want: []string{`error_type="url.Error(Request) / *errors.errorString"`},
		},
		"a code of the caller's": {
			err:  &Error{Code: "SECRET", HTTPStatus: 418},
			want: []string{"error_type=*fizzy.Error", "status=418"},
		},
	} {
		var out syncBuffer
		hooks := NewSlogHooks(slog.New(slog.NewTextHandler(&out, nil)), WithLevel(slog.LevelInfo))
		hooks.OnRequestEnd(context.Background(), RequestInfo{Method: "DELETE", URL: requestURL, Attempt: 1}, RequestResult{Error: tc.err, StatusCode: tc.status})
		logged := out.String()
		for _, want := range append(tc.want, "url=https://fizzy.example/*/devices/*") {
			if !strings.Contains(logged, want) {
				t.Errorf("%s: the log should carry %s:\n%s", name, want, logged)
			}
		}
		if strings.Contains(logged, "SECRET") {
			t.Errorf("%s: the log carries the secret:\n%s", name, logged)
		}
	}
}

// errorKind's walk is bounded: an error that unwraps to itself ends it, as
// errors.Is would not, and a kind past the bound is not found.
func TestErrorKindWalkIsBounded(t *testing.T) {
	done := make(chan struct{})
	go func() {
		defer close(done)
		if kind, _, _ := errorKind(&selfUnwrapError{text: "x"}); kind != "" {
			t.Errorf("kind = %q, want none", kind)
		}
	}()
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("errorKind did not return on a self-unwrapping error")
	}
	deep := fmt.Errorf("wrap: %w", context.Canceled)
	for range errorWalkLimit - 1 {
		deep = fmt.Errorf("wrap: %w", deep)
	}
	if kind, _, _ := errorKind(deep); kind != "" {
		t.Errorf("kind past the walk's bound = %q, want none", kind)
	}
}
