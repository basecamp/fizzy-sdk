package fizzy

import (
	"context"
	"errors"
	"log/slog"
	"net/url"
	"sort"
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
		attrs = append(attrs, slog.Any("error", logError(err)))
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
		attrs = append(attrs,
			slog.Any("error", logError(result.Error)),
			slog.Bool("retryable", result.Retryable),
		)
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
	h.logger.Log(ctx, h.level, "fizzy request retry",
		slog.String("method", info.Method),
		slog.String("url", logURL(info.URL)),
		slog.Int("attempt", attempt),
		slog.Any("error", logError(err)),
	)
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

// logError is err as SlogHooks logs it: the URL of every *url.Error in its
// tree (every branch of an errors.Join, and one an error exposes through As
// alone) reduced as logURL reduces the url attribute, since a custom
// transport's *url.Error may name the request's whole URL, a continuation's
// query included. Longest first, so a URL that another one extends is never
// left half-replaced. err itself is left untouched for other hooks.
func logError(err error) error {
	if err == nil {
		return nil
	}
	urls := errorURLs(err, map[string]struct{}{})
	raws := make([]string, 0, len(urls))
	for raw := range urls {
		raws = append(raws, raw)
	}
	sort.Slice(raws, func(i, j int) bool { return len(raws[i]) > len(raws[j]) })
	msg := err.Error()
	for _, raw := range raws {
		msg = strings.ReplaceAll(msg, raw, logURL(raw))
	}
	if msg == err.Error() {
		return err
	}
	return errors.New(msg)
}

// errorURLs adds to urls the URL of every *url.Error in err's tree, walking
// the tree once, each node a single time: a *url.Error's URL is recorded and
// its Unwrap followed like any other node's, through Unwrap() error or
// Unwrap() []error. Only a node with no Unwrap is asked errors.As, for a
// *url.Error it exposes through an As method alone, which is then walked in
// turn.
func errorURLs(err error, urls map[string]struct{}) map[string]struct{} {
	pending := []error{err}
	for len(pending) > 0 {
		node := pending[len(pending)-1]
		pending = pending[:len(pending)-1]
		if ue, ok := node.(*url.Error); ok && ue != nil && ue.URL != "" {
			urls[ue.URL] = struct{}{}
		}
		switch e := node.(type) {
		case interface{ Unwrap() error }:
			if inner := e.Unwrap(); inner != nil {
				pending = append(pending, inner)
			}
		case interface{ Unwrap() []error }:
			for _, inner := range e.Unwrap() {
				if inner != nil {
					pending = append(pending, inner)
				}
			}
		default:
			var ue *url.Error
			if errors.As(node, &ue) && ue != nil {
				pending = append(pending, ue)
			}
		}
	}
	return urls
}
