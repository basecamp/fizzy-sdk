package fizzy

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net/url"
	"os"
	"os/exec"
	"runtime/debug"
	"strings"
	"testing"
	"time"
)

// selfLoopingURLError is a *url.Error whose cause is itself: its Timeout and
// Temporary methods delegate to the cause, so asking it either never returns.
func selfLoopingURLError(rawURL string) *url.Error {
	e := &url.Error{Op: "Get", URL: rawURL}
	e.Err = e
	return e
}

// attrsCaseEnv names the one table case a child test process runs.
const attrsCaseEnv = "FIZZY_ERROR_ATTRS_CASE"

// What the shipped loggers log of an error in place of its text: its type (a
// *url.Error's cause's type too), the SDK's kind for it, an *Error's code and
// status, and the request's URL as logURL projects it. A case marked isolated
// runs in a child process with a small stack, so a logger that recurses
// without end fails that case rather than ending the test binary.
func TestShippedLoggersLogAnErrorsTypeKindAndURL(t *testing.T) {
	const requestURL = "https://fizzy.example/999/devices/fcm-SECRET?cursor=SECRET"
	only := os.Getenv(attrsCaseEnv)
	for name, tc := range map[string]struct {
		err      error
		status   int
		want     []string
		isolated bool
	}{
		"timeout": {
			err:  &url.Error{Op: "Delete", URL: requestURL, Err: context.DeadlineExceeded},
			want: []string{`error_type="url.Error / context.deadlineExceededError"`, "error_kind=timeout"},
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
			want:   []string{`error_type="url.Error / *fizzy.crossOriginRedirectError"`, `error_kind="redirect refused"`, "status=302"},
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
			want: []string{`error_type="url.Error / *errors.errorString"`},
		},
		"a transport's own Op, letters alone": {
			err:  &url.Error{Op: "canarySECRET", URL: requestURL, Err: errors.New("x")},
			want: []string{`error_type="url.Error / *errors.errorString"`},
		},
		"a self-looping *url.Error": {
			err:      selfLoopingURLError(requestURL),
			want:     []string{`error_type="url.Error / *url.Error"`},
			isolated: true,
		},
		"a deadline the net package reports": {
			err:  &url.Error{Op: "Get", URL: requestURL, Err: fmt.Errorf("read: %w", os.ErrDeadlineExceeded)},
			want: []string{"error_kind=timeout"},
		},
		"a code of the caller's": {
			err:  &Error{Code: "SECRET", HTTPStatus: 418},
			want: []string{"error_type=*fizzy.Error", "status=418"},
		},
	} {
		if only != "" && name != only {
			continue
		}
		if tc.isolated && only == "" {
			runIsolatedCase(t, "TestShippedLoggersLogAnErrorsTypeKindAndURL", name)
			continue
		}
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

// runIsolatedCase runs one case of test in a child process, with a stack small
// enough that unbounded recursion overflows it in moments, and fails the case
// if the child fails or does not finish.
func runIsolatedCase(t *testing.T, test, name string) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, os.Args[0], "-test.run=^"+test+"$", "-test.count=1")
	cmd.Env = append(os.Environ(), attrsCaseEnv+"="+name, "FIZZY_TEST_MAX_STACK=1")
	if out, err := cmd.CombinedOutput(); err != nil {
		lines := strings.SplitN(string(out), "\n", 4)
		summary := strings.Join(lines[:min(len(lines), 3)], "\n")
		t.Errorf("%s: the child process failed (%v):\n%s", name, err, summary)
	}
}

func init() {
	if os.Getenv("FIZZY_TEST_MAX_STACK") != "" {
		debug.SetMaxStack(16 << 20)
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
