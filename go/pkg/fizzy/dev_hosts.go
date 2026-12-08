package fizzy

import (
	"fmt"
	"net"
	"net/url"
	"sort"
	"strings"
)

// WithDevelopmentHTTPHosts names hosts the client may reach over plain http,
// the way it already may reach localhost: for an app, the CLI or an MCP
// server talking to a Fizzy on the LAN or a self-hosted development box that
// no localhost form covers, e.g.
//
//	fizzy.WithDevelopmentHTTPHosts("fizzy.10.0.1.1.nip.io")
//
// Set it only in development builds. It is code-only by design: there is no
// Config field, environment variable or config file for it.
//
// Each entry is a bare host, matched exactly and case-insensitively against
// the URL's host, with any port: no scheme, port, path, userinfo or wildcard,
// and a listed host does not admit its subdomains. NewClient panics with a
// usage *Error on a malformed entry. Repeated options add to the set.
//
// It exempts those exact hosts from HTTPS only, never from a same-origin
// check: an absolute URL, pagination Link, continuation or redirect on a
// listed host is still refused unless it is on the base URL's origin, a
// different listed host is cross-origin like any other, and an https-to-http
// downgrade is still refused. The default executor's localhost latitude, which
// lets a loopback URL of any origin through, stays localhost's alone. It is the
// SDK's counterpart of Apple ATS NSExceptionDomains and Android
// network_security_config cleartextTrafficPermitted, which an app needs for
// the same hosts. MagicLinkFlow takes the same list through
// WithMagicLinkDevelopmentHTTPHosts.
func WithDevelopmentHTTPHosts(hosts ...string) ClientOption {
	set, err := parseDevHosts(hosts)
	return func(client *Client) {
		if err != nil {
			panic(ErrUsage("fizzy: WithDevelopmentHTTPHosts: " + err.Error()))
		}
		client.devHosts = client.devHosts.union(set)
	}
}

// DevelopmentHTTPHosts returns the hosts WithDevelopmentHTTPHosts listed,
// lowercased and sorted, or nil.
func (c *Client) DevelopmentHTTPHosts() []string {
	return c.devHosts.hosts()
}

// devHostSet is an immutable set of lowercased bare hosts. A nil *devHostSet
// is the empty set; Client holds a pointer so it stays comparable.
type devHostSet struct {
	set map[string]struct{}
}

// parseDevHosts validates entries and returns their set, nil when there are
// none. An entry is a bare host: a DNS name of letters, digits, '-', '_' and
// non-empty dot-separated labels, or an IP literal (IPv6 unbracketed).
func parseDevHosts(entries []string) (*devHostSet, error) {
	if len(entries) == 0 {
		return nil, nil
	}
	s := &devHostSet{set: make(map[string]struct{}, len(entries))}
	for _, entry := range entries {
		host, err := normalizeDevHost(entry)
		if err != nil {
			return nil, err
		}
		s.set[host] = struct{}{}
	}
	return s, nil
}

func normalizeDevHost(entry string) (string, error) {
	if entry == "" {
		return "", fmt.Errorf("development HTTP host entry is empty")
	}
	host := strings.ToLower(entry)
	if ip := net.ParseIP(host); ip != nil {
		return host, nil
	}
	if strings.HasPrefix(host, ".") || strings.HasSuffix(host, ".") || strings.Contains(host, "..") {
		return "", fmt.Errorf("development HTTP host %q has an empty label", entry)
	}
	for i := 0; i < len(host); i++ {
		b := host[i]
		if (b >= 'a' && b <= 'z') || (b >= '0' && b <= '9') || b == '-' || b == '_' || b == '.' {
			continue
		}
		return "", fmt.Errorf("development HTTP host %q must be a bare host: no scheme, port, path, userinfo or wildcard", entry)
	}
	return host, nil
}

// union returns the set holding both s and o.
func (s *devHostSet) union(o *devHostSet) *devHostSet {
	switch {
	case s == nil:
		return o
	case o == nil:
		return s
	}
	u := &devHostSet{set: make(map[string]struct{}, len(s.set)+len(o.set))}
	for h := range s.set {
		u.set[h] = struct{}{}
	}
	for h := range o.set {
		u.set[h] = struct{}{}
	}
	return u
}

// contains reports whether host (a url.URL Hostname(): port and brackets
// already stripped) is listed, ignoring case.
func (s *devHostSet) contains(host string) bool {
	if s == nil || host == "" {
		return false
	}
	_, ok := s.set[strings.ToLower(host)]
	return ok
}

func (s *devHostSet) hosts() []string {
	if s == nil {
		return nil
	}
	out := make([]string, 0, len(s.set))
	for h := range s.set {
		out = append(out, h)
	}
	sort.Strings(out)
	return out
}

// permitsCleartext reports whether rawURL may use plain http: its scheme is
// http(s) and its host is localhost-class (isLocalhost) or one of the client's
// development hosts, matched on the host url.Parse reads, the parser net/http
// dials with. It is a scheme exemption only: a caller that also needs the URL
// on the base URL's origin checks that separately.
func permitsCleartext(rawURL string, dev *devHostSet) bool {
	if isLocalhost(rawURL) {
		return true
	}
	u, err := url.Parse(rawURL)
	if err != nil {
		return false
	}
	scheme := strings.ToLower(u.Scheme)
	if scheme != "http" && scheme != "https" {
		return false
	}
	return dev.contains(u.Hostname())
}
