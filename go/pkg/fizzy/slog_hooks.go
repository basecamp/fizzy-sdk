package fizzy

import (
	"context"
	"fmt"
	"log/slog"
	"net/url"
	"os"
	"strings"
	"sync"
	"time"
)

// SlogHooks is a Hooks implementation that logs to a *slog.Logger.
// It provides structured logging for all SDK operations (both semantic and HTTP).
type SlogHooks struct {
	logger *slog.Logger
	level  slog.Level
}

// Ensure SlogHooks implements Hooks at compile time.
var _ Hooks = (*SlogHooks)(nil)

// SlogHooksOption configures a SlogHooks instance.
type SlogHooksOption func(*SlogHooks)

// WithLevel sets the log level for SlogHooks.
// Default is slog.LevelDebug.
func WithLevel(level slog.Level) SlogHooksOption {
	return func(h *SlogHooks) {
		h.level = level
	}
}

// NewSlogHooks creates a new SlogHooks that logs to the given logger.
// If logger is nil, uses slog.Default().
func NewSlogHooks(logger *slog.Logger, opts ...SlogHooksOption) *SlogHooks {
	if logger == nil {
		logger = slog.Default()
	}
	h := &SlogHooks{
		logger: logger,
		level:  slog.LevelDebug,
	}
	for _, opt := range opts {
		opt(h)
	}
	return h
}

// OnOperationStart logs the start of a semantic SDK operation.
func (h *SlogHooks) OnOperationStart(ctx context.Context, op OperationInfo) context.Context {
	h.logger.Log(ctx, h.level, "fizzy operation start",
		slog.String("service", op.Service),
		slog.String("operation", op.Operation),
		slog.String("resource_type", op.ResourceType),
		slog.Bool("is_mutation", op.IsMutation),
	)
	return ctx
}

// OnOperationEnd logs the completion of a semantic SDK operation.
func (h *SlogHooks) OnOperationEnd(ctx context.Context, op OperationInfo, err error, duration time.Duration) {
	attrs := []slog.Attr{
		slog.String("service", op.Service),
		slog.String("operation", op.Operation),
		slog.Duration("duration", duration),
	}

	if err != nil {
		attrs = append(attrs, errorAttrs(err, 0)...)
		h.logger.LogAttrs(ctx, h.level, "fizzy operation failed", attrs...)
	} else {
		h.logger.LogAttrs(ctx, h.level, "fizzy operation complete", attrs...)
	}
}

// OnRequestStart logs the start of an HTTP request.
func (h *SlogHooks) OnRequestStart(ctx context.Context, info RequestInfo) context.Context {
	h.logger.Log(ctx, h.level, "fizzy request start",
		slog.String("method", info.Method),
		slog.String("url", logURL(info.URL)),
		slog.Int("attempt", info.Attempt),
	)
	return ctx
}

// OnRequestEnd logs the completion of an HTTP request.
func (h *SlogHooks) OnRequestEnd(ctx context.Context, info RequestInfo, result RequestResult) {
	attrs := []slog.Attr{
		slog.String("method", info.Method),
		slog.String("url", logURL(info.URL)),
		slog.Duration("duration", result.Duration),
	}

	if result.Error != nil {
		attrs = append(attrs, errorAttrs(result.Error, result.StatusCode)...)
		attrs = append(attrs, slog.Bool("retryable", result.Retryable))
		h.logger.LogAttrs(ctx, h.level, "fizzy request failed", attrs...)
	} else {
		attrs = append(attrs,
			slog.Int("status", result.StatusCode),
			slog.Bool("from_cache", result.FromCache),
		)
		h.logger.LogAttrs(ctx, h.level, "fizzy request complete", attrs...)
	}
}

// OnRetry logs a retry attempt.
func (h *SlogHooks) OnRetry(ctx context.Context, info RequestInfo, attempt int, err error) {
	attrs := append([]slog.Attr{
		slog.String("method", info.Method),
		slog.String("url", logURL(info.URL)),
		slog.Int("attempt", attempt),
	}, errorAttrs(err, 0)...)
	h.logger.LogAttrs(ctx, h.level, "fizzy request retry", attrs...)
}

// logURL is a request URL as the shipped loggers print it (SlogHooks, and the
// debug lines of WithLogger): its origin, then its path as a route. A path
// segment that, less a trailing ".json", is a literal segment of some route
// in the generated route table is kept; any other is "*", keeping a ".json"
// suffix: /999/devices/abc logs as /*/devices/*, /999/boards/x7.json as
// /*/boards/*.json. A segment the caller or the server supplied (an account,
// a device token, an id) never appears, nor do the query and fragment, since a
// page continuation's may carry a token. With no route table to read, only
// the origin. RequestInfo.URL itself is left whole for other hooks.
func logURL(rawURL string) string {
	u, err := url.Parse(rawURL)
	if err != nil {
		return "unparsable"
	}
	origin := (&url.URL{Scheme: u.Scheme, Host: u.Host}).String()
	literals := routeLiterals()
	if len(literals) == 0 {
		return origin
	}
	segments := strings.Split(u.EscapedPath(), "/")
	for i, segment := range segments {
		if segment == "" {
			continue
		}
		name, suffix := segment, ""
		if strings.HasSuffix(name, ".json") {
			name, suffix = strings.TrimSuffix(name, ".json"), ".json"
		}
		if _, ok := literals[name]; !ok {
			segments[i] = "*" + suffix
		}
	}
	return origin + strings.Join(segments, "/")
}

// routeLiterals is the set of literal path segments across the generated route
// table (url-routes.json), ".json" removed: what logURL may print of a path.
var routeLiterals = sync.OnceValue(func() map[string]struct{} {
	literals := map[string]struct{}{}
	for _, route := range URLRoutes() {
		for _, path := range []string{route.Pattern, route.APIPath} {
			for _, segment := range strings.Split(path, "/") {
				segment = strings.TrimSuffix(segment, ".json")
				if segment != "" && !strings.ContainsAny(segment, "{}") {
					literals[segment] = struct{}{}
				}
			}
		}
	}
	return literals
})

// debugURL is a request URL as WithLogger's debug lines print it: logURL's
// route, or the origin alone for a caller's absolute URL (projected), which
// the hooks already see as its origin.
func debugURL(rawURL string, projected bool) string {
	if projected {
		return projectURL(rawURL, false)
	}
	return logURL(rawURL)
}

// errorAttrs describes err for the shipped loggers (SlogHooks, and the debug
// lines of WithLogger) without its text: an error's text can carry a
// credential (a device token, a signed URL, a query value) in spellings the
// SDK cannot reliably find, so none of it is logged. What is logged instead:
//
//   - error_type: err's Go type, and for a *url.Error its cause's type, as
//     "url.Error / *net.OpError".
//   - error_kind: the SDK's own name for the failure, where it knows one
//     (see errorKind); absent otherwise.
//   - error_code: an *Error's code, when it is one of the SDK's codes.
//   - status: the HTTP status the failure carries, when it carries one.
//
// The caller has the error itself: the call returns it, and the hooks receive
// it unchanged.
func errorAttrs(err error, status int) []slog.Attr {
	if err == nil {
		return nil
	}
	kind, code, errStatus := errorKind(err)
	if status == 0 {
		status = errStatus
	}
	attrs := []slog.Attr{slog.String("error_type", errorType(err))}
	if kind != "" {
		attrs = append(attrs, slog.String("error_kind", kind))
	}
	if code != "" {
		attrs = append(attrs, slog.String("error_code", code))
	}
	if status != 0 {
		attrs = append(attrs, slog.Int("status", status))
	}
	return attrs
}

// errorType is err's Go type; a *url.Error names its cause's type too. Its Op
// is not named: a transport may put any text there, and the request's method
// is already in the record.
func errorType(err error) string {
	if e, ok := err.(*url.Error); ok && e != nil { //nolint:errorlint // the top-level type is what is named
		return fmt.Sprintf("url.Error / %T", e.Err)
	}
	return fmt.Sprintf("%T", err)
}

// Kinds of failure errorKind names.
const (
	errorKindCanceled        = "canceled"
	errorKindTimeout         = "timeout"
	errorKindTooLarge        = "too large"
	errorKindRedirectRefused = "redirect refused"
	errorKindHTTPStatus      = "http status"
)

// errorWalkLimit bounds how many errors errorKind looks at: an error's chain
// is the caller's to build, and may be cyclic.
const errorWalkLimit = 16

// errorKind is the SDK's name for err's failure, and an *Error's code and
// status, from a walk of at most errorWalkLimit errors through Unwrap. It
// compares against the SDK's own sentinels and types alone, and calls no
// caller-defined Is or As method (errors.Is and errors.As do, and follow an
// Unwrap chain without limit), so a cyclic or self-exposing error ends it.
// The first kind found in this order wins: canceled, timeout, too large,
// redirect refused, http status.
func errorKind(err error) (kind, code string, status int) {
	var canceled, timeout, tooLarge, redirect bool
	queue := []error{err}
	for seen := 0; len(queue) > 0 && seen < errorWalkLimit; seen++ {
		e := queue[0]
		queue = queue[1:]
		if e == nil {
			continue
		}
		switch e {
		case context.Canceled:
			canceled = true
		case context.DeadlineExceeded, os.ErrDeadlineExceeded, ErrExecutorTimeout:
			timeout = true
		}
		switch t := e.(type) { //nolint:errorlint // one node of a bounded walk
		case *Error:
			if t != nil && status == 0 && t.HTTPStatus != 0 {
				status = t.HTTPStatus
			}
			if t != nil && code == "" && isErrorCode(t.Code) {
				code = t.Code
			}
		case *bodyTooLargeError:
			tooLarge = true
		case *crossOriginRedirectError:
			redirect = true
		}
		var children []error
		switch u := e.(type) { //nolint:errorlint // one node of a bounded walk
		case interface{ Unwrap() error }:
			if cause := u.Unwrap(); cause != nil {
				children = []error{cause}
			}
		case interface{ Unwrap() []error }:
			members := u.Unwrap()
			children = members[:min(len(members), errorWalkLimit)]
		}
		// Timeout is asked of a leaf alone: a wrapper's Timeout, *url.Error's
		// among them, delegates to its cause outside this walk's bound, and
		// never returns on a cause that leads back to the wrapper.
		if ne, ok := e.(interface{ Timeout() bool }); ok && len(children) == 0 && ne.Timeout() {
			timeout = true
		}
		queue = append(queue, children...)
	}
	switch {
	case canceled:
		kind = errorKindCanceled
	case timeout:
		kind = errorKindTimeout
	case tooLarge:
		kind = errorKindTooLarge
	case redirect:
		kind = errorKindRedirectRefused
	case status != 0:
		kind = errorKindHTTPStatus
	}
	return kind, code, status
}

// isErrorCode reports whether code is one of the SDK's error codes: an
// *Error's Code is a string anyone can fill.
func isErrorCode(code string) bool {
	switch code {
	case CodeUsage, CodeNotFound, CodeAuth, CodeForbidden, CodeRateLimit,
		CodeNetwork, CodeAPI, CodeValidation, CodeAmbiguous, CodeCacheMiss:
		return true
	}
	return false
}
