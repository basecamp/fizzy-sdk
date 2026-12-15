package fizzy

import (
	"context"
	"errors"
	"log/slog"
	"net/url"
	"regexp"
	"sort"
	"strconv"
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
		attrs = append(attrs, slog.Any("error", logError(err, "")))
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
			slog.Any("error", logError(result.Error, info.URL)),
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
		slog.Any("error", logError(err, info.URL)),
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

// logError is err as the shipped loggers print it (SlogHooks, and the debug
// lines of WithLogger), given the URL of the request it belongs to, or "" when
// there is none, as at OnOperationEnd. It works on err's rendered text alone,
// in two string passes. The first carries the guarantee: every spelling of the
// request's own secrets (see requestSecrets) is replaced with [REDACTED]
// wherever it appears. The second is cosmetic: every http(s) URL left in the
// text is reduced as logURL reduces the url attribute. Running the secret pass
// first means nothing the URL pass does (projecting a URL a query carries,
// stopping at a quote) can change the text a secret is matched against. What
// err wraps, joins or exposes through an As method is never asked: both
// passes read only the text, so how an error is built changes neither what
// they see nor whether they return. err itself is left untouched for other
// hooks.
func logError(err error, requestURL string) error {
	if err == nil {
		return nil
	}
	rendered := err.Error()
	msg := rendered
	for _, secret := range requestSecrets(requestURL) {
		msg = strings.ReplaceAll(msg, secret, redactedText)
	}
	msg = loggedURLPattern.ReplaceAllStringFunc(msg, logURL)
	if msg == rendered {
		return err
	}
	return errors.New(msg)
}

// loggedURLPattern is an http(s) URL in an error's text: up to whitespace, a
// quote or an angle bracket, which net/http's *url.Error puts around it.
var loggedURLPattern = regexp.MustCompile(`(?i)https?://[^\s"'<>]+`)

// requestSecrets is every spelling, in an error's text, of every value of the
// request at rawURL that the SDK sends in its URL and the shipped loggers must
// not print, longest first, so a spelling that another one extends is never
// left half-replaced. The values: each path parameter named as a token (a
// device token, an email address token) in a route of the generated route
// table the path matches; the query whole, and each of its values; the
// fragment; and the URL's password. rawURL is the request's own URL, which the
// SDK built, so the values are known exactly; see secretSpellings for how each
// may be spelled.
func requestSecrets(rawURL string) []string {
	if rawURL == "" {
		return nil
	}
	u, err := url.Parse(rawURL)
	if err != nil {
		return nil
	}
	values := secretPathSegments(u.EscapedPath())
	values = append(values, u.RawQuery, u.EscapedFragment())
	for _, pair := range strings.FieldsFunc(u.RawQuery, func(r rune) bool { return r == '&' || r == ';' }) {
		if _, value, ok := strings.Cut(pair, "="); ok {
			values = append(values, value)
		}
	}
	if password, ok := u.User.Password(); ok {
		values = append(values, password)
	}
	spellings := map[string]struct{}{}
	for _, value := range values {
		for _, spelling := range secretSpellings(value) {
			if spelling != "" {
				spellings[spelling] = struct{}{}
			}
		}
	}
	secrets := make([]string, 0, len(spellings))
	for spelling := range spellings {
		secrets = append(secrets, spelling)
	}
	sort.Slice(secrets, func(i, j int) bool {
		if len(secrets[i]) != len(secrets[j]) {
			return len(secrets[i]) > len(secrets[j])
		}
		return secrets[i] < secrets[j]
	})
	return secrets
}

// secretSpellings is the finite set of ways Go's standard library spells
// value in an error's text: as it is, path- and query-escaped (as inside
// another URL's next=), path- and query-unescaped where that succeeds, and
// each of those inside strconv.Quote's quotes (as *url.Error renders its URL
// with %q), less the quotes themselves.
func secretSpellings(value string) []string {
	if value == "" {
		return nil
	}
	forms := []string{value, url.PathEscape(value), url.QueryEscape(value)}
	if plain, err := url.PathUnescape(value); err == nil {
		forms = append(forms, plain)
	}
	if plain, err := url.QueryUnescape(value); err == nil {
		forms = append(forms, plain)
	}
	for _, form := range forms[:len(forms):len(forms)] {
		quoted := strconv.Quote(form)
		forms = append(forms, quoted[1:len(quoted)-1])
	}
	return forms
}

// secretPathSegments is the segments of escapedPath, ".json" removed, that
// fill a token parameter (isSecretPathParam) of a route in the generated route
// table whose pattern or API path the path matches segment for segment.
func secretPathSegments(escapedPath string) []string {
	segments := strings.Split(strings.TrimSuffix(escapedPath, ".json"), "/")
	var secrets []string
	for _, route := range URLRoutes() {
		for _, path := range []string{route.Pattern, route.APIPath} {
			parts := strings.Split(strings.TrimSuffix(path, ".json"), "/")
			if len(parts) != len(segments) {
				continue
			}
			if !matchesRoute(parts, segments) {
				continue
			}
			for i, part := range parts {
				if name, ok := strings.CutPrefix(part, "{"); ok && isSecretPathParam(strings.TrimSuffix(name, "}")) && segments[i] != "" {
					secrets = append(secrets, segments[i])
				}
			}
		}
	}
	return secrets
}

// matchesRoute reports whether every literal part of a route's path equals the
// path's segment in the same place.
func matchesRoute(parts, segments []string) bool {
	for i, part := range parts {
		if !strings.HasPrefix(part, "{") && part != segments[i] {
			return false
		}
	}
	return true
}

// isSecretPathParam reports whether a route's path parameter carries a secret:
// one named as a token, deviceToken and emailAddressToken today.
func isSecretPathParam(name string) bool {
	return strings.HasSuffix(name, "Token")
}
