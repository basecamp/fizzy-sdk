package fizzy

import (
	"fmt"
	"log/slog"
	"strings"
)

// Bearer members render redacted (basecamp-sdk SPEC.md §9 "Bearer Members
// Render Redacted"): a value whose holder can act with it renders as
// [REDACTED] under every fmt verb and in slog. The generated types with a
// member openapi.json marks x-fizzy-sensitive bearer get Format and LogValue
// from go/templates/typedef.tmpl; the hand-written types below hold the same
// values (a session token, an access token, a pending-authentication token)
// and render them the same way. Each keeps its fields' types and values, so
// reading them, encoding them as JSON and comparing are unchanged.
// TestBearerMembersRenderRedacted holds this set to the spec's.

// redactedText is what a bearer value renders as.
const redactedText = "[REDACTED]"

// redactedMember is a bearer value's stand-in: [REDACTED], or the value
// itself when it is empty, since whether it is set is not the secret.
func redactedMember(v string) string {
	if v == "" {
		return v
	}
	return redactedText
}

// formatRedacted writes v, a redacted copy typed as a method-less local type,
// under the verb and flags fmt called Format with. Under %#v it names the
// public type rather than the local one.
func formatRedacted(f fmt.State, verb rune, publicName string, v any) {
	out := fmt.Sprintf(fmt.FormatString(f, verb), v)
	if verb == 'v' && f.Flag('#') {
		out = strings.Replace(out, "fizzy.plain{", "fizzy."+publicName+"{", 1)
	}
	_, _ = fmt.Fprint(f, out)
}

func (c Credentials) redacted() Credentials {
	c.SessionToken = redactedMember(c.SessionToken)
	return c
}

// Format renders SessionToken as [REDACTED].
func (c Credentials) Format(f fmt.State, verb rune) {
	type plain Credentials
	formatRedacted(f, verb, "Credentials", plain(c.redacted()))
}

// LogValue renders SessionToken as [REDACTED] in slog.
func (c Credentials) LogValue() slog.Value {
	type plain Credentials
	return slog.AnyValue(plain(c.redacted()))
}

func (p StaticTokenProvider) redacted() StaticTokenProvider {
	p.Token = redactedMember(p.Token)
	return p
}

// Format renders Token as [REDACTED].
func (p StaticTokenProvider) Format(f fmt.State, verb rune) {
	type plain StaticTokenProvider
	formatRedacted(f, verb, "StaticTokenProvider", plain(p.redacted()))
}

// LogValue renders Token as [REDACTED] in slog.
func (p StaticTokenProvider) LogValue() slog.Value {
	type plain StaticTokenProvider
	return slog.AnyValue(plain(p.redacted()))
}

// Format renders the flow as its pending-authentication token alone,
// [REDACTED] when one is held. Its other fields are a client and a lock,
// which say nothing a caller can use, so they are left out rather than
// copied (a MagicLinkFlow holds a sync.Mutex and must not be copied).
func (f *MagicLinkFlow) Format(s fmt.State, verb rune) {
	if f == nil {
		_, _ = fmt.Fprint(s, "<nil>")
		return
	}
	type plain struct{ pending string }
	formatRedacted(s, verb, "MagicLinkFlow", &plain{redactedMember(f.PendingToken())})
}

// LogValue renders the flow as its pending-authentication token alone,
// [REDACTED] when one is held.
func (f *MagicLinkFlow) LogValue() slog.Value {
	if f == nil {
		return slog.AnyValue(nil)
	}
	return slog.GroupValue(slog.String("pending", redactedMember(f.PendingToken())))
}
