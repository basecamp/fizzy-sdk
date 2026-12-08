package fizzy

import (
	"net/url"
	"strconv"
	"strings"
)

// URL resolution (spec/url-resolution.md).
//
// ResolveURL answers one question about a Fizzy URL from outside the program
// (a pasted card link, a notification's target, a url in a response): which
// modeled read does it address? It is offline and never guesses. The paths it
// knows come from the generated route table (resource_routes_gen.go, emitted
// from the spec's @fizzyResourceRoute traits); this file is only the matching
// algorithm. It sends nothing, reads nothing and calls no hook.

// ResourceKind names a resource the resolver can address, one per read
// operation. The constants are generated (ResourceKindCard, ...).
type ResourceKind string

// ResolveOutcome says what a URL turned out to be.
type ResolveOutcome string

const (
	// ResolvedResource: the URL addresses a modeled read; Resource names it.
	ResolvedResource ResolveOutcome = "resource"
	// ResolvedOtherAccount: an address in another account; AccountID names it.
	ResolvedOtherAccount ResolveOutcome = "other_account"
	// ResolvedUnrecognized: this client's Fizzy, but no modeled read.
	// AccountID is set when the path named this client's account.
	ResolvedUnrecognized ResolveOutcome = "unrecognized"
	// ResolvedForeign: not one of this client's Fizzy origins.
	ResolvedForeign ResolveOutcome = "foreign"
	// ResolvedInvalid: not a URL the resolver will read.
	ResolvedInvalid ResolveOutcome = "invalid"
)

// ResolvedURL is the result of ResolveURL. Every outcome is a value; only a
// malformed WithOrigins argument is an error.
type ResolvedURL struct {
	Outcome ResolveOutcome `json:"outcome"`
	// AccountID is the account the path names, in decimal with no leading
	// zeros, as Fizzy writes its slug. Set for ResolvedResource and
	// ResolvedOtherAccount, and for ResolvedUnrecognized when the path named
	// this client's account.
	AccountID string `json:"account_id,omitempty"`
	// Resource is set for ResolvedResource only.
	Resource *ResourceRef `json:"resource,omitempty"`
}

// ResourceRef names a modeled read and the ids it takes. It is the address the
// URL spells, not a promise that the record exists: the read finds out.
type ResourceRef struct {
	Kind ResourceKind `json:"kind"`
	// Operation is the generated operation id, e.g. "GetCard".
	Operation string `json:"operation"`
	// Params are the operation's path labels other than accountId, in the
	// operation's order, named as the operation names them.
	Params []ResourceParam `json:"params"`
	// Anchor is the comment a card page was opened scrolled to
	// ("#comment_<id>"): an unverified comment id, which GetComment reads with
	// the card's number. Empty when the URL has none.
	Anchor string `json:"anchor,omitempty"`
}

// ResourceParam is one label of a ResourceRef. Value is the label as the
// generated service method takes it: a card number in decimal, or a Fizzy id.
type ResourceParam struct {
	Name  string `json:"name"`
	Value string `json:"value"`
}

// Param returns the value of the label name, and whether the reference has it.
func (r *ResourceRef) Param(name string) (string, bool) {
	for _, p := range r.Params {
		if p.Name == name {
			return p.Value, true
		}
	}
	return "", false
}

// ResolveOption configures one ResolveURL call.
type ResolveOption func(*resolveOptions)

type resolveOptions struct {
	origins []string
}

// WithOrigins adds origins whose URLs count as this client's Fizzy, beyond the
// base URL's origin family: a development or staging Fizzy, say. Each must be
// a scheme and an authority with no path, and use https unless its host is
// localhost (localhost, a .localhost name, 127.0.0.1).
func WithOrigins(origins ...string) ResolveOption {
	return func(o *resolveOptions) { o.origins = append(o.origins, origins...) }
}

type resourceLabel struct {
	name string
	id   bool  // a Fizzy id; otherwise an integer up to max
	max  int64 // the integer's bound
}

type resourceRoute struct {
	kind      ResourceKind
	operation string
	labels    []resourceLabel
	paths     []string
}

// fizzyIDLength is the length of every id Fizzy writes: a UUID in base 36,
// padded to 25 (lib/rails_ext/active_record_uuid_type.rb BASE36_LENGTH).
const fizzyIDLength = 25

// ResolveURL resolves rawURL to the modeled read it addresses, by
// spec/url-resolution.md's algorithm. The error is non-nil only for a
// malformed WithOrigins origin.
func (ac *AccountClient) ResolveURL(rawURL string, opts ...ResolveOption) (ResolvedURL, error) {
	var o resolveOptions
	for _, opt := range opts {
		opt(&o)
	}
	accepted, err := acceptedOrigins(ac.parent.cfg.BaseURL, o.origins)
	if err != nil {
		return ResolvedURL{}, err
	}
	return resolveRaw(rawURL, accepted, ac.accountID), nil
}

// acceptedOrigins is the algorithm's acceptedOrigins: the base URL's origin,
// its origin family, and the caller's origins, each validated.
func acceptedOrigins(baseURL string, extra []string) (map[string]bool, error) {
	accepted := map[string]bool{}
	if base, err := url.Parse(baseURL); err == nil && base.Host != "" {
		origin := originKey(base.Scheme, base.Hostname(), base.Port())
		accepted[origin] = true
		for _, family := range resourceOriginFamilies {
			if containsOrigin(family, origin) {
				for _, member := range family {
					u, _ := url.Parse(member)
					accepted[originKey(u.Scheme, u.Hostname(), u.Port())] = true
				}
			}
		}
	}
	for _, raw := range extra {
		scheme, host, port, rest, ok := splitAuthority(raw)
		if !ok || (rest != "" && rest != "/") || hasForbiddenByte(raw) {
			return nil, ErrUsage("resolver origin refused: it is not a scheme and authority with no path")
		}
		if !strings.EqualFold(scheme, "https") && !isLocalhost(scheme+"://"+strings.ToLower(host)) {
			return nil, ErrUsage("resolver origin refused: plain http is allowed only for localhost")
		}
		accepted[originKey(scheme, host, port)] = true
	}
	return accepted, nil
}

func containsOrigin(family []string, origin string) bool {
	for _, member := range family {
		u, err := url.Parse(member)
		if err == nil && originKey(u.Scheme, u.Hostname(), u.Port()) == origin {
			return true
		}
	}
	return false
}

// originKey is an origin with its scheme and host lowercased and its port
// always written.
func originKey(scheme, host, port string) string {
	scheme = strings.ToLower(scheme)
	if port == "" {
		port = map[string]string{"https": "443", "http": "80"}[scheme]
	}
	if n, err := strconv.Atoi(port); err == nil {
		port = strconv.Itoa(n)
	}
	return scheme + "://" + strings.ToLower(host) + ":" + port
}

func hasForbiddenByte(s string) bool {
	for i := 0; i < len(s); i++ {
		if b := s[i]; b <= 0x20 || b >= 0x7f || b == '\\' {
			return true
		}
	}
	return false
}

// splitAuthority is step 1b: the scheme, the host and optional port of a
// string as written, and what follows the authority.
func splitAuthority(s string) (scheme, host, port, rest string, ok bool) {
	lower := strings.ToLower(s)
	switch {
	case strings.HasPrefix(lower, "https://"):
		scheme, rest = "https", s[len("https://"):]
	case strings.HasPrefix(lower, "http://"):
		scheme, rest = "http", s[len("http://"):]
	default:
		return "", "", "", "", false
	}
	authority := rest
	if i := strings.IndexAny(rest, "/?#"); i >= 0 {
		authority, rest = rest[:i], rest[i:]
	} else {
		rest = ""
	}
	host = authority
	if i := strings.IndexByte(authority, ':'); i >= 0 {
		host, port = authority[:i], authority[i+1:]
		if !validPort(port) {
			return "", "", "", "", false
		}
	}
	if !validHost(host) {
		return "", "", "", "", false
	}
	return scheme, host, port, rest, true
}

func validPort(p string) bool {
	if len(p) == 0 || len(p) > 5 || !isDigits(p) {
		return false
	}
	n, _ := strconv.Atoi(p)
	return n >= 1 && n <= 65535
}

func validHost(h string) bool {
	if h == "" {
		return false
	}
	for _, label := range strings.Split(h, ".") {
		if label == "" || label[0] == '-' || label[len(label)-1] == '-' {
			return false
		}
		for i := 0; i < len(label); i++ {
			if !isLDH(label[i]) {
				return false
			}
		}
	}
	return true
}

// isLDH reports an ASCII letter, digit or hyphen.
func isLDH(c byte) bool {
	return c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '-'
}

func isDigits(s string) bool {
	for i := 0; i < len(s); i++ {
		if s[i] < '0' || s[i] > '9' {
			return false
		}
	}
	return s != ""
}

func isHexDigit(c byte) bool {
	return c >= '0' && c <= '9' || c >= 'a' && c <= 'f' || c >= 'A' && c <= 'F'
}

// resolveRaw is steps 1 to 8.
func resolveRaw(raw string, accepted map[string]bool, accountID string) ResolvedURL {
	invalid := ResolvedURL{Outcome: ResolvedInvalid}

	// Step 1.
	if hasForbiddenByte(raw) {
		return invalid
	}
	scheme, host, port, rest, ok := splitAuthority(raw)
	if !ok {
		return invalid
	}
	path, fragment := rest, ""
	if i := strings.IndexByte(path, '#'); i >= 0 {
		path, fragment = path[:i], path[i+1:]
	}
	if i := strings.IndexByte(path, '?'); i >= 0 {
		path = path[:i]
	}
	for i := 0; i < len(path); i++ {
		if path[i] == '%' && (i+2 >= len(path) || !isHexDigit(path[i+1]) || !isHexDigit(path[i+2])) {
			return invalid
		}
	}

	// Step 2.
	if !accepted[originKey(scheme, host, port)] {
		return ResolvedURL{Outcome: ResolvedForeign}
	}

	// Step 3.
	if path == "" || path == "/" {
		return ResolvedURL{Outcome: ResolvedUnrecognized}
	}
	path = strings.TrimSuffix(path, "/")
	segments := strings.Split(path[1:], "/")
	for _, seg := range segments {
		lower := strings.ToLower(seg)
		dots := strings.ReplaceAll(lower, "%2e", ".")
		if seg == "" || dots == "." || dots == ".." || strings.Contains(lower, "%2f") || strings.Contains(lower, "%5c") {
			return invalid
		}
	}

	// Step 4: Fizzy's AccountSlug reads any digit run and writes it with to_s.
	slug := segments[0]
	if !isDigits(slug) {
		return ResolvedURL{Outcome: ResolvedUnrecognized}
	}
	account := strings.TrimLeft(slug, "0")
	if account == "" {
		return ResolvedURL{Outcome: ResolvedUnrecognized}
	}
	if !isDigits(accountID) || account != strings.TrimLeft(accountID, "0") {
		return ResolvedURL{Outcome: ResolvedOtherAccount, AccountID: account}
	}

	// Step 5.
	rest2 := segments[1:]
	if n := len(rest2); n > 0 && strings.HasSuffix(rest2[n-1], ".json") {
		rest2 = append(append([]string(nil), rest2[:n-1]...), strings.TrimSuffix(rest2[n-1], ".json"))
	}

	// Step 6.
	for i := range resourceRoutes {
		route := &resourceRoutes[i]
		for _, pattern := range route.paths {
			values, ok := matchResourcePath(pattern, rest2, route.labels)
			if !ok {
				continue
			}
			ref := &ResourceRef{Kind: route.kind, Operation: route.operation}
			for _, l := range route.labels {
				ref.Params = append(ref.Params, ResourceParam{Name: l.name, Value: values[l.name]})
			}
			// Step 7.
			if id, ok := strings.CutPrefix(fragment, "comment_"); ok && isFizzyID(id) {
				ref.Anchor = id
			}
			return ResolvedURL{Outcome: ResolvedResource, AccountID: account, Resource: ref}
		}
	}
	return ResolvedURL{Outcome: ResolvedUnrecognized, AccountID: account}
}

// matchResourcePath matches segments against one table path (step 6),
// returning each label's value by name.
func matchResourcePath(pattern string, segments []string, labels []resourceLabel) (map[string]string, bool) {
	parts := strings.Split(pattern, "/")
	if len(parts) != len(segments) {
		return nil, false
	}
	byName := map[string]resourceLabel{}
	for _, l := range labels {
		byName[l.name] = l
	}
	values := map[string]string{}
	for i, part := range parts {
		seg := segments[i]
		if !strings.HasPrefix(part, "{") {
			if part != seg {
				return nil, false
			}
			continue
		}
		l := byName[part[1:len(part)-1]]
		if l.id && !isFizzyID(seg) || !l.id && !isResolvedInt(seg, l.max) {
			return nil, false
		}
		values[l.name] = seg
	}
	return values, true
}

// isResolvedInt reads an integer label: ASCII digits, no leading zero, 1 to max.
func isResolvedInt(s string, limit int64) bool {
	if s == "" || len(s) > 19 || s[0] == '0' || !isDigits(s) {
		return false
	}
	n, err := strconv.ParseInt(s, 10, 64)
	return err == nil && n <= limit
}

// isFizzyID reads an id label: exactly 25 characters of [0-9a-z].
func isFizzyID(s string) bool {
	if len(s) != fizzyIDLength {
		return false
	}
	for i := 0; i < len(s); i++ {
		if c := s[i]; (c < '0' || c > '9') && (c < 'a' || c > 'z') {
			return false
		}
	}
	return true
}
