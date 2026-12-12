package fizzy_test

import (
	"bytes"
	"context"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"sort"
	"strings"
	"testing"
	"time"

	"github.com/basecamp/fizzy-sdk/go/pkg/fizzy"
	"github.com/basecamp/fizzy-sdk/go/pkg/generated"
)

// bearerMembersFromSpec reads openapi.json's bearer members: schema name ->
// the JSON names of its properties whose x-fizzy-sensitive has bearer true,
// the predicate every SDK's rendering keys on.
func bearerMembersFromSpec(t *testing.T) map[string][]string {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join("..", "..", "..", "openapi.json"))
	if err != nil {
		t.Fatalf("read openapi.json: %v", err)
	}
	var doc struct {
		Components struct {
			Schemas map[string]struct {
				Properties map[string]struct {
					Sensitive *struct {
						Bearer bool `json:"bearer"`
					} `json:"x-fizzy-sensitive"`
				} `json:"properties"`
			} `json:"schemas"`
		} `json:"components"`
	}
	if err := json.Unmarshal(raw, &doc); err != nil {
		t.Fatalf("parse openapi.json: %v", err)
	}
	out := map[string][]string{}
	for name, schema := range doc.Components.Schemas {
		for prop, ps := range schema.Properties {
			if ps.Sensitive != nil && ps.Sensitive.Bearer {
				out[name] = append(out[name], prop)
			}
		}
	}
	for name := range out {
		sort.Strings(out[name])
	}
	if out["SessionAuthorization"] == nil {
		t.Fatal("openapi.json marks no SessionAuthorization member bearer; the reader is broken")
	}
	return out
}

// redactingTypes is every Go type that carries a schema with a bearer member:
// the generated type, and each hand-written type holding the same value
// (Credentials keeps a session token, StaticTokenProvider an access token).
var redactingTypes = map[string][]any{
	"AccessToken":                          {generated.AccessToken{}, fizzy.StaticTokenProvider{}},
	"CreatePushSubscriptionRequestContent": {generated.CreatePushSubscriptionRequestContent{}},
	"PendingAuthentication":                {generated.PendingAuthentication{}},
	"RedeemMagicLinkRequestContent":        {generated.RedeemMagicLinkRequestContent{}},
	"RegisterDeviceRequestContent":         {generated.RegisterDeviceRequestContent{}},
	"SessionAuthorization":                 {generated.SessionAuthorization{}, fizzy.Credentials{}},
	"Webhook":                              {generated.Webhook{}},
}

// memberName is the wire name a struct field stands for: its json tag, or its
// lowercased name where it has none (StaticTokenProvider).
func memberName(f reflect.StructField) string {
	if tag, ok := f.Tag.Lookup("json"); ok {
		return strings.Split(tag, ",")[0]
	}
	return strings.ToLower(f.Name)
}

// filled returns a value of v's type with every string and *string field set
// to its own canary, and the canaries of the bearer members and of the rest.
func filled(t *testing.T, v any, bearer []string) (any, []string, []string) {
	t.Helper()
	rv := reflect.New(reflect.TypeOf(v)).Elem()
	want := map[string]bool{}
	for _, m := range bearer {
		want[m] = true
	}
	var secret, plain []string
	for i := 0; i < rv.NumField(); i++ {
		f := rv.Type().Field(i)
		canary := fmt.Sprintf("canary-%s-%s-7f3a", rv.Type().Name(), f.Name)
		switch {
		case f.Type == reflect.TypeOf(""):
			rv.Field(i).SetString(canary)
		case f.Type == reflect.TypeOf((*string)(nil)):
			rv.Field(i).Set(reflect.ValueOf(&canary))
			if !want[memberName(f)] {
				continue // fmt shows a pointer field as its address
			}
		default:
			if want[memberName(f)] {
				t.Fatalf("%T.%s is a bearer member but is a %s, not a string", v, f.Name, f.Type)
			}
			continue
		}
		if want[memberName(f)] {
			secret = append(secret, canary)
			delete(want, memberName(f))
		} else {
			plain = append(plain, canary)
		}
	}
	for m := range want {
		t.Fatalf("%T has no field for the bearer member %q", v, m)
	}
	return rv.Interface(), secret, plain
}

// renderings is every way a caller prints or logs a value: each fmt verb, on
// the value, a pointer to it, and nested in a slice, a struct and a map; and
// slog's JSON and text handlers, on the value and a pointer, and slog's text
// handler on a slice. Not slog's JSON handler on a slice, map or struct
// holding one: it encodes those with encoding/json, which is the wire
// encoding and keeps the value (basecamp-sdk SPEC.md §9 names this limit).
func renderings(v any) map[string]string {
	ptr := reflect.New(reflect.TypeOf(v))
	ptr.Elem().Set(reflect.ValueOf(v))
	return renderingsOf(v, ptr.Interface())
}

func renderingsOf(v, ptr any) map[string]string {
	slice := reflect.MakeSlice(reflect.SliceOf(reflect.TypeOf(v)), 0, 1)
	slice = reflect.Append(slice, reflect.ValueOf(v))
	nested := struct{ Inner any }{v}
	m := map[string]any{"k": v}
	out := map[string]string{}
	for _, verb := range []string{"%v", "%+v", "%#v", "%s", "%q", "%x", "%X", "%d", "%10.3v"} {
		out[verb] = fmt.Sprintf(verb, v)
		out["pointer "+verb] = fmt.Sprintf(verb, ptr)
		out["slice "+verb] = fmt.Sprintf(verb, slice.Interface())
		out["nested "+verb] = fmt.Sprintf(verb, nested)
		out["map "+verb] = fmt.Sprintf(verb, m)
	}
	out["Sprint"] = fmt.Sprint(v)
	out["Sprintln"] = fmt.Sprintln(v)
	for name, handler := range map[string]func(*bytes.Buffer) slog.Handler{
		"slog json": func(b *bytes.Buffer) slog.Handler { return slog.NewJSONHandler(b, nil) },
		"slog text": func(b *bytes.Buffer) slog.Handler { return slog.NewTextHandler(b, nil) },
	} {
		var b bytes.Buffer
		slog.New(handler(&b)).Info("m", "value", v, "pointer", ptr)
		out[name] = b.String()
	}
	var b bytes.Buffer
	slog.New(slog.NewTextHandler(&b, nil)).Info("m", "slice", slice.Interface(), "nested", nested)
	out["slog text, nested"] = b.String()
	return out
}

// leaks reports each rendering that carries a secret, as itself or hex.
func leaks(t *testing.T, renderings map[string]string, secrets []string) {
	t.Helper()
	for how, text := range renderings {
		for _, s := range secrets {
			if strings.Contains(text, s) || strings.Contains(strings.ToLower(text), hex.EncodeToString([]byte(s))) {
				t.Errorf("%s renders the bearer value %q: %s", how, s, text)
			}
		}
	}
}

func TestBearerMembersRenderRedacted(t *testing.T) {
	spec := bearerMembersFromSpec(t)

	for name := range spec {
		if _, ok := redactingTypes[name]; !ok {
			t.Errorf("openapi.json schema %s has bearer members %v but no entry in redactingTypes: give its Go types a redacted rendering and list them", name, spec[name])
		}
	}
	for name := range redactingTypes {
		if _, ok := spec[name]; !ok {
			t.Errorf("redactingTypes lists %s, which openapi.json no longer marks bearer", name)
		}
	}

	for name, values := range redactingTypes {
		for _, v := range values {
			t.Run(fmt.Sprintf("%s/%T", name, v), func(t *testing.T) {
				value, secret, plain := filled(t, v, spec[name])
				leaks(t, renderings(value), secret)
				// slog's JSON handler follows pointers, so it shows every
				// bearer member, where fmt shows a pointer field's address.
				var logged bytes.Buffer
				slog.New(slog.NewJSONHandler(&logged, nil)).Info("m", "value", value)
				if got := strings.Count(logged.String(), "[REDACTED]"); got != len(secret) {
					t.Errorf("slog JSON shows %d [REDACTED], want %d: %s", got, len(secret), logged.String())
				}
				shown := fmt.Sprintf("%+v", value)
				for _, p := range plain {
					if !strings.Contains(shown, p) {
						t.Errorf("%%+v drops the unredacted member %q: %s", p, shown)
					}
				}
				if goSyntax := fmt.Sprintf("%#v", value); !strings.HasPrefix(goSyntax, reflect.TypeOf(value).String()+"{") {
					t.Errorf("%%#v names %q, not the type: %s", goSyntax[:min(len(goSyntax), 40)], goSyntax)
				}

				// The wire, the fields and equality keep the value.
				if _, hasJSON := reflect.TypeOf(value).Field(0).Tag.Lookup("json"); hasJSON {
					wire, err := json.Marshal(value)
					if err != nil {
						t.Fatal(err)
					}
					for _, s := range secret {
						if !bytes.Contains(wire, []byte(s)) {
							t.Errorf("JSON lost the bearer value %q: %s", s, wire)
						}
					}
				}
				rv := reflect.ValueOf(value)
				for i := 0; i < rv.NumField(); i++ {
					if f := rv.Field(i); f.Kind() == reflect.String && strings.Contains(f.String(), "[REDACTED]") {
						t.Errorf("field %s holds %q after rendering", rv.Type().Field(i).Name, f.String())
					}
				}
				again, _, _ := filled(t, v, spec[name])
				if !reflect.DeepEqual(value, again) {
					t.Error("two values filled alike are not equal")
				}
			})
		}
	}
}

// An empty member renders as itself: whether it is set is not the secret.
func TestBearerMemberEmptyRendersAsItself(t *testing.T) {
	for _, v := range []any{
		generated.AccessToken{Description: "cli"},
		generated.SessionAuthorization{},
		fizzy.Credentials{UserID: "u1"},
		fizzy.StaticTokenProvider{},
	} {
		if got := fmt.Sprintf("%+v", v); strings.Contains(got, "[REDACTED]") {
			t.Errorf("%T with no value renders %s", v, got)
		}
	}
	if got := fmt.Sprintf("%+v", generated.Webhook{Name: "hook"}); !strings.Contains(got, "SigningSecret:") || strings.Contains(got, "[REDACTED]") {
		t.Errorf("empty signing secret: %s", got)
	}
}

// A magic-link flow holds the pending-authentication token in a private
// field, beside a client and a lock; printed or logged, it shows the token
// as [REDACTED] and nothing else.
func TestMagicLinkFlowRendersItsPendingTokenRedacted(t *testing.T) {
	const pending = "canary-pending-7f3a"
	flow := fizzy.ResumeMagicLinkFlow("https://fizzy.example", nil, pending)
	if flow.PendingToken() != pending {
		t.Fatalf("PendingToken() = %q", flow.PendingToken())
	}
	r := renderingsOf(flow, &flow)
	leaks(t, r, []string{pending})
	for _, how := range []string{"%v", "%+v", "slog json", "slog text"} {
		if !strings.Contains(r[how], "[REDACTED]") {
			t.Errorf("%s does not show the pending token as [REDACTED]: %s", how, r[how])
		}
	}
	if got := r["%#v"]; !strings.HasPrefix(got, "&fizzy.MagicLinkFlow{") {
		t.Errorf("%%#v names %s", got)
	}
	if got := fmt.Sprintf("%+v", fizzy.ResumeMagicLinkFlow("https://fizzy.example", nil, "")); strings.Contains(got, "[REDACTED]") {
		t.Errorf("a flow with no pending token renders %s", got)
	}
	var none *fizzy.MagicLinkFlow
	if got := fmt.Sprintf("%v", none); got != "<nil>" {
		t.Errorf("nil flow renders %q", got)
	}
}

// recordingHooks renders everything the SDK hands a hook, as a hook that logs
// it would: every argument, and every error in an error's chain.
type recordingHooks struct{ lines []string }

func renderChain(err error) string {
	var b strings.Builder
	for err != nil {
		fmt.Fprintf(&b, "%v %+v %#v ", err, err, err)
		err = errors.Unwrap(err)
	}
	return b.String()
}

func (h *recordingHooks) OnOperationStart(ctx context.Context, op fizzy.OperationInfo) context.Context {
	h.lines = append(h.lines, fmt.Sprintf("%+v", op))
	return ctx
}

func (h *recordingHooks) OnOperationEnd(_ context.Context, op fizzy.OperationInfo, err error, d time.Duration) {
	h.lines = append(h.lines, fmt.Sprintf("%+v %v %s", op, d, renderChain(err)))
}

func (h *recordingHooks) OnRequestStart(ctx context.Context, info fizzy.RequestInfo) context.Context {
	h.lines = append(h.lines, fmt.Sprintf("%+v", info))
	return ctx
}

func (h *recordingHooks) OnRequestEnd(_ context.Context, info fizzy.RequestInfo, result fizzy.RequestResult) {
	h.lines = append(h.lines, fmt.Sprintf("%+v %+v %s", info, result, renderChain(result.Error)))
}

func (h *recordingHooks) OnRetry(_ context.Context, info fizzy.RequestInfo, attempt int, err error) {
	h.lines = append(h.lines, fmt.Sprintf("%+v %d %s", info, attempt, renderChain(err)))
}

// TestHooksNeverCarryABearerValue holds the SDK's own hook output: no hook
// argument, and no SlogHooks line in either handler, carries a push token, a
// magic-link code, a session token or an access token, on success or on
// failure.
func TestHooksNeverCarryABearerValue(t *testing.T) {
	const (
		pushToken    = "apns-7f3a-secret-push-token"
		code         = "code-7f3a-secret"
		sessionToken = "session-7f3a-secret"
		accessToken  = "access-7f3a-secret"
	)
	registers := 0
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch {
		case r.Method == http.MethodPost && r.URL.Path == "/99999/devices":
			registers++
			if registers == 1 {
				w.WriteHeader(http.StatusCreated)
				return
			}
			w.WriteHeader(http.StatusUnprocessableEntity)
			fmt.Fprintf(w, `{"error":"Validation failed","device":{"token":%q}}`, pushToken)
		case r.Method == http.MethodPost && r.URL.Path == "/session/magic_link.json":
			fmt.Fprintf(w, `{"session_token":%q,"requires_signup_completion":false}`, sessionToken)
		case r.Method == http.MethodPost && r.URL.Path == "/my/access_tokens.json":
			w.WriteHeader(http.StatusCreated)
			fmt.Fprintf(w, `{"id":"t1","description":"cli","permission":"read","token":%q,"created_at":"2026-12-11T00:00:00Z"}`, accessToken)
		default:
			http.NotFound(w, r)
		}
	}))
	t.Cleanup(server.Close)

	var text, js bytes.Buffer
	debug := &slog.HandlerOptions{Level: slog.LevelDebug}
	recording := &recordingHooks{}
	client := fizzy.NewClient(&fizzy.Config{BaseURL: server.URL}, &fizzy.StaticTokenProvider{Token: "test-token"},
		fizzy.WithHooks(fizzy.NewChainHooks(recording,
			fizzy.NewSlogHooks(slog.New(slog.NewTextHandler(&text, debug))),
			fizzy.NewSlogHooks(slog.New(slog.NewJSONHandler(&js, debug))))))
	ctx := context.Background()

	// Success: the push token goes out in the request body.
	if _, err := client.Devices().Register(ctx, "99999", &generated.RegisterDeviceRequest{Name: "phone", Platform: "apple", Token: pushToken}); err != nil {
		t.Fatal(err)
	}
	// Failure: a 422 whose body carries the push token.
	var rejected *fizzy.Error
	if _, err := client.Devices().Register(ctx, "99999", &generated.RegisterDeviceRequest{Platform: "apple", Token: pushToken}); !errors.As(err, &rejected) || rejected.HTTPStatus != http.StatusUnprocessableEntity {
		t.Fatalf("expected a 422, got %v", err)
	}
	// A magic-link redeem: the code goes out, the session token comes back.
	session, _, err := client.Sessions().RedeemMagicLink(ctx, &generated.RedeemMagicLinkRequest{Code: code})
	if err != nil || session.SessionToken != sessionToken {
		t.Fatalf("redeem: %v %+v", err, session)
	}
	// An access token's creation: the token comes back.
	created, _, err := client.AccessTokens().Create(ctx, &generated.CreateAccessTokenRequest{Description: "cli", Permission: "read"})
	if err != nil || created.Token != accessToken {
		t.Fatalf("create access token: %v %+v", err, created)
	}

	if len(recording.lines) < 8 || text.Len() == 0 || js.Len() == 0 {
		t.Fatalf("hooks did not fire: %d lines, %d text bytes, %d json bytes", len(recording.lines), text.Len(), js.Len())
	}
	for _, out := range append(recording.lines, text.String(), js.String()) {
		for _, secret := range []string{pushToken, code, sessionToken, accessToken} {
			if strings.Contains(out, secret) {
				t.Errorf("hook output carries %q: %s", secret, out)
			}
		}
	}
}
