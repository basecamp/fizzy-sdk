package fizzy

import (
	"context"
	"errors"
	"log/slog"
	"net/url"
	"strings"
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
		attrs = append(attrs, operationErrorAttrs(err)...)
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

// logURL is a request URL as SlogHooks logs it: scheme, host and path, with
// the query and fragment dropped, since a page continuation's query may carry
// a token. RequestInfo.URL itself is left whole for other hooks.
func logURL(rawURL string) string {
	return projectURL(rawURL, true)
}

// logError is err as SlogHooks logs it: the URL of every *url.Error in its
// chain reduced as logURL reduces the url attribute, since a custom transport's
// *url.Error may name the request's whole URL, a continuation's query
// included. err itself is left untouched for other hooks.
func logError(err error) error {
	if err == nil {
		return nil
	}
	msg := err.Error()
	for e := err; e != nil; {
		var ue *url.Error
		if !errors.As(e, &ue) {
			break
		}
		if ue.URL != "" {
			msg = strings.ReplaceAll(msg, ue.URL, logURL(ue.URL))
		}
		e = ue.Err
	}
	if msg == err.Error() {
		return err
	}
	return errors.New(msg)
}

// operationErrorAttrs is an operation's error as SlogHooks logs it. An SDK
// error is logged by its code, status and request id, never its message: the
// message can name a request's URL (a caller's absolute URL may be signed in
// its path) or carry the API's own text (a 422's validation message), and the
// request hooks log neither. Any other error is logged as logError reduces it.
func operationErrorAttrs(err error) []slog.Attr {
	var e *Error
	if !errors.As(err, &e) {
		return []slog.Attr{slog.Any("error", logError(err))}
	}
	attrs := []slog.Attr{slog.String("code", e.Code)}
	if e.HTTPStatus != 0 {
		attrs = append(attrs, slog.Int("status", e.HTTPStatus))
	}
	if e.RequestID != "" {
		attrs = append(attrs, slog.String("request_id", e.RequestID))
	}
	return attrs
}
