package fizzy

// Typed values: the open enums and the instants the generated models decode.
// An open enum (x-fizzy-open-enum) is a named string type: a value the SDK
// lists decodes as its constant, and one Fizzy adds later still decodes,
// keeps its exact string and re-encodes unchanged. Valid() says whether a
// value is one this SDK lists. An instant (format: date-time) is time.Time.

import (
	"context"
	"encoding/json"
	"errors"
	"go/ast"
	"go/parser"
	"go/token"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"sort"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/basecamp/fizzy-sdk/go/pkg/generated"
)

// openAPIDoc is the part of openapi.json these tests read.
type openAPIDoc struct {
	Components struct {
		Schemas map[string]struct {
			AnyOf []struct {
				Type string   `json:"type"`
				Enum []string `json:"enum"`
			} `json:"anyOf"`
			OpenEnum   json.RawMessage `json:"x-fizzy-open-enum"`
			Properties map[string]struct {
				Ref    string `json:"$ref"`
				Format string `json:"format"`
			} `json:"properties"`
		} `json:"schemas"`
	} `json:"components"`
}

func readOpenAPI(t *testing.T) openAPIDoc {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join("..", "..", "..", "openapi.json"))
	if err != nil {
		t.Fatalf("read openapi.json: %v", err)
	}
	var doc openAPIDoc
	if err := json.Unmarshal(raw, &doc); err != nil {
		t.Fatalf("parse openapi.json: %v", err)
	}
	return doc
}

// openEnumSchemas reads every x-fizzy-open-enum component schema from
// openapi.json: name -> known values. openapi.json writes each as
// anyOf [{type, enum: known}, {type}]; the known values are the first branch's.
func openEnumSchemas(t *testing.T) map[string][]string {
	t.Helper()
	out := map[string][]string{}
	for name, s := range readOpenAPI(t).Components.Schemas {
		if string(s.OpenEnum) != "true" {
			continue
		}
		if len(s.AnyOf) != 2 || s.AnyOf[1].Type != "string" || len(s.AnyOf[1].Enum) != 0 || len(s.AnyOf[0].Enum) == 0 {
			t.Fatalf("%s: open enum is not anyOf [known values, any string]", name)
		}
		out[name] = s.AnyOf[0].Enum
	}
	if len(out) == 0 {
		t.Fatal("openapi.json declares no x-fizzy-open-enum schema; the reader is broken")
	}
	return out
}

// generatedEnumConsts parses types.gen.go: constant name -> (type, value),
// for every typed string constant.
func generatedEnumConsts(t *testing.T) map[string][2]string {
	t.Helper()
	path := filepath.Join("..", "generated", "types.gen.go")
	f, err := parser.ParseFile(token.NewFileSet(), path, nil, 0)
	if err != nil {
		t.Fatalf("parse %s: %v", path, err)
	}
	consts := map[string][2]string{}
	for _, decl := range f.Decls {
		gd, ok := decl.(*ast.GenDecl)
		if !ok || gd.Tok != token.CONST {
			continue
		}
		for _, spec := range gd.Specs {
			s := spec.(*ast.ValueSpec)
			typ, ok := s.Type.(*ast.Ident)
			if !ok || len(s.Values) != len(s.Names) {
				continue
			}
			for i, n := range s.Names {
				if lit, ok := s.Values[i].(*ast.BasicLit); ok && lit.Kind == token.STRING {
					v, _ := strconv.Unquote(lit.Value)
					consts[n.Name] = [2]string{typ.Name, v}
				}
			}
		}
	}
	return consts
}

// TestOpenEnums_MatchSpec holds the generated constants to the spec: every
// open enum's values each have exactly one constant of that type, named
// <Type><Value>, and the type has no constant the spec doesn't list.
func TestOpenEnums_MatchSpec(t *testing.T) {
	spec := openEnumSchemas(t)
	consts := generatedEnumConsts(t)
	if len(spec) != 7 {
		t.Errorf("openapi.json has %d open enums, this test was written for 7: review the new one's field coverage below", len(spec))
	}
	for enum, values := range spec {
		t.Run(enum, func(t *testing.T) {
			byValue := map[string]string{}
			for name, c := range consts {
				if c[0] != enum {
					continue
				}
				if prev, dup := byValue[c[1]]; dup {
					t.Errorf("%s and %s both spell %q", prev, name, c[1])
				}
				if !strings.HasPrefix(name, enum) {
					t.Errorf("constant %s is not prefixed with its type %s", name, enum)
				}
				byValue[c[1]] = name
			}
			for _, v := range values {
				if _, ok := byValue[v]; !ok {
					t.Errorf("no %s constant spells %q", enum, v)
				}
			}
			if len(byValue) != len(values) {
				t.Errorf("generated has %d %s constants, spec lists %d values", len(byValue), enum, len(values))
			}
		})
	}
}

// openEnum is what every generated open enum is: a string with Valid().
type openEnum interface {
	~string
	Valid() bool
}

// enumField decodes {"<field>": value} into the model M, reads the enum from
// it, and re-encodes the model.
func enumField[M any, E openEnum](field string, get func(*M) E) func(t *testing.T, value string) (got string, valid bool, reencoded any) {
	return func(t *testing.T, value string) (string, bool, any) {
		t.Helper()
		var m M
		in, _ := json.Marshal(map[string]string{field: value})
		if err := json.Unmarshal(in, &m); err != nil {
			t.Fatalf("decode %s: %v", in, err)
		}
		e := get(&m)
		out, err := json.Marshal(&m)
		if err != nil {
			t.Fatalf("re-encode: %v", err)
		}
		var back map[string]any
		if err := json.Unmarshal(out, &back); err != nil {
			t.Fatal(err)
		}
		return string(e), e.Valid(), back[field]
	}
}

// enumFields is every response field whose schema is an open enum, keyed
// Schema.property and paired with its enum. TestOpenEnums_EveryFieldDecodes
// fails when openapi.json grows one this table lacks.
var enumFields = map[string]struct {
	enum  string
	check func(t *testing.T, value string) (string, bool, any)
}{
	"Card.status":                                 {"CardStatus", enumField("status", func(m *generated.Card) generated.CardStatus { return m.Status })},
	"ActivityEventable.status":                    {"CardStatus", enumField("status", func(m *generated.ActivityEventable) generated.CardStatus { return m.Status })},
	"NotificationCard.status":                     {"CardStatus", enumField("status", func(m *generated.NotificationCard) generated.CardStatus { return m.Status })},
	"User.role":                                   {"UserRole", enumField("role", func(m *generated.User) generated.UserRole { return m.Role })},
	"BoardAccessUser.role":                        {"UserRole", enumField("role", func(m *generated.BoardAccessUser) generated.UserRole { return m.Role })},
	"BoardAccessUser.involvement":                 {"BoardInvolvement", enumField("involvement", func(m *generated.BoardAccessUser) generated.BoardInvolvement { return m.Involvement })},
	"DataExport.status":                           {"ExportStatus", enumField("status", func(m *generated.DataExport) generated.ExportStatus { return m.Status })},
	"AccountExport.status":                        {"ExportStatus", enumField("status", func(m *generated.AccountExport) generated.ExportStatus { return m.Status })},
	"WebhookDelivery.state":                       {"WebhookDeliveryState", enumField("state", func(m *generated.WebhookDelivery) generated.WebhookDeliveryState { return m.State })},
	"AccessToken.permission":                      {"AccessTokenPermission", enumField("permission", func(m *generated.AccessToken) generated.AccessTokenPermission { return m.Permission })},
	"NotificationSettings.bundle_email_frequency": {"BundleEmailFrequency", enumField("bundle_email_frequency", func(m *generated.NotificationSettings) generated.BundleEmailFrequency { return m.BundleEmailFrequency })},
}

// TestOpenEnums_EveryFieldDecodes decodes every value of every open enum,
// read from openapi.json, on every field that carries it, plus one value the
// SDK does not list: each decodes, keeps its string, and re-encodes as sent.
func TestOpenEnums_EveryFieldDecodes(t *testing.T) {
	doc := readOpenAPI(t)
	spec := openEnumSchemas(t)

	var inSpec []string
	for schema, s := range doc.Components.Schemas {
		for prop, p := range s.Properties {
			name := strings.TrimPrefix(p.Ref, "#/components/schemas/")
			if _, ok := spec[name]; ok && p.Ref != "" {
				key := schema + "." + prop
				inSpec = append(inSpec, key)
				if enumFields[key].enum != name {
					t.Errorf("%s is a %s in openapi.json; enumFields has %q", key, name, enumFields[key].enum)
				}
			}
		}
	}
	if len(inSpec) != len(enumFields) {
		sort.Strings(inSpec)
		t.Errorf("openapi.json has %d open-enum fields %v, enumFields covers %d", len(inSpec), inSpec, len(enumFields))
	}

	values := 0
	for key, f := range enumFields {
		for _, v := range spec[f.enum] {
			got, valid, back := f.check(t, v)
			if got != v || !valid || back != v {
				t.Errorf("%s %q: decoded %q (valid %v), re-encoded %v", key, v, got, valid, back)
			}
			values++
		}
		unknown := "a_value_this_sdk_predates"
		got, valid, back := f.check(t, unknown)
		if got != unknown || valid || back != unknown {
			t.Errorf("%s unknown %q: decoded %q (valid %v), re-encoded %v", key, unknown, got, valid, back)
		}
	}
	if values == 0 {
		t.Fatal("no enum value was checked")
	}
}

func TestOpenEnums_ConstantsSpellTheWireValue(t *testing.T) {
	for got, want := range map[string]string{
		string(generated.CardStatusPublished):               "published",
		string(generated.UserRoleAdmin):                     "admin",
		string(generated.BoardInvolvementAccessOnly):        "access_only",
		string(generated.ExportStatusProcessing):            "processing",
		string(generated.WebhookDeliveryStateInProgress):    "in_progress",
		string(generated.AccessTokenPermissionWrite):        "write",
		string(generated.BundleEmailFrequencyEveryFewHours): "every_few_hours",
	} {
		if got != want {
			t.Errorf("constant spells %q, want %q", got, want)
		}
	}
}

// generatedFields parses types.gen.go: "Struct.json_name" -> (Go type, json tag)
// for every struct field.
func generatedFields(t *testing.T) map[string][2]string {
	t.Helper()
	path := filepath.Join("..", "generated", "types.gen.go")
	f, err := parser.ParseFile(token.NewFileSet(), path, nil, 0)
	if err != nil {
		t.Fatalf("parse %s: %v", path, err)
	}
	out := map[string][2]string{}
	ast.Inspect(f, func(n ast.Node) bool {
		ts, ok := n.(*ast.TypeSpec)
		if !ok {
			return true
		}
		st, ok := ts.Type.(*ast.StructType)
		if !ok {
			return false
		}
		for _, fld := range st.Fields.List {
			if fld.Tag == nil {
				continue
			}
			tag, _ := strconv.Unquote(fld.Tag.Value)
			jsonTag := reflect.StructTag(tag).Get("json")
			typ := ""
			switch x := fld.Type.(type) {
			case *ast.SelectorExpr:
				typ = x.X.(*ast.Ident).Name + "." + x.Sel.Name
			case *ast.Ident:
				typ = x.Name
			case *ast.StarExpr:
				typ = "*"
			}
			out[ts.Name.Name+"."+strings.Split(jsonTag, ",")[0]] = [2]string{typ, jsonTag}
		}
		return false
	})
	return out
}

// TestInstants_FormatDateTimeIsTimeTime: every format: date-time member of a
// component schema is a time.Time field tagged omitzero (so an absent one
// stays absent on re-encode), and every other string member a plain string:
// the mapping keys on format, never on a field name ending in _at.
func TestInstants_FormatDateTimeIsTimeTime(t *testing.T) {
	fields := generatedFields(t)
	instants := 0
	for schema, s := range readOpenAPI(t).Components.Schemas {
		for prop, p := range s.Properties {
			key := schema + "." + prop
			got, ok := fields[key]
			if !ok {
				if p.Format == "date-time" {
					t.Errorf("%s is format: date-time but types.gen.go has no field for it", key)
				}
				continue
			}
			if p.Format == "date-time" {
				instants++
				if got[0] != "time.Time" || !strings.HasSuffix(got[1], ",omitzero") {
					t.Errorf("%s is format: date-time; generated %s `json:%q`, want time.Time omitzero", key, got[0], got[1])
				}
			} else if got[0] == "time.Time" {
				t.Errorf("%s has no format: date-time but generated time.Time", key)
			}
		}
	}
	if instants == 0 {
		t.Fatal("no format: date-time member found; the reader is broken")
	}
	// The request bodies' timestamps carry format: date-time too, so a caller
	// sends a time.Time and an unset one is left out of the body.
	for _, key := range []string{"CreateCardRequestContent.created_at", "CreateCardRequestContent.last_active_at", "UpdateCardRequestContent.created_at", "CreateCommentRequestContent.created_at"} {
		if fields[key][0] != "time.Time" {
			t.Errorf("%s generated %q, want time.Time", key, fields[key][0])
		}
	}
}

// cardJSON is a card with the given created_at and extra members.
func cardJSON(createdAt, extra string) string {
	return `{"id":"c1","number":7,"title":"t","status":"published",` + extra + `"created_at":"` + createdAt + `","url":"u"}`
}

func TestInstants_DecodeEverySpelling(t *testing.T) {
	ist := time.FixedZone("", 5*3600+30*60)
	pst := time.FixedZone("", -8*3600)
	cases := []struct {
		in   string
		want time.Time
	}{
		{"2026-03-25T09:00:00.123Z", time.Date(2026, 3, 25, 9, 0, 0, 123e6, time.UTC)},
		{"2026-03-25T09:00:00Z", time.Date(2026, 3, 25, 9, 0, 0, 0, time.UTC)},
		{"2026-03-25T09:00:00.000Z", time.Date(2026, 3, 25, 9, 0, 0, 0, time.UTC)},
		{"2026-03-25T09:00:00.123+05:30", time.Date(2026, 3, 25, 9, 0, 0, 123e6, ist)},
		{"2026-03-25T09:00:00+05:30", time.Date(2026, 3, 25, 9, 0, 0, 0, ist)},
		{"2026-03-25T09:00:00.123456-08:00", time.Date(2026, 3, 25, 9, 0, 0, 123456e3, pst)},
	}
	for _, tt := range cases {
		var c generated.Card
		if err := json.Unmarshal([]byte(cardJSON(tt.in, "")), &c); err != nil {
			t.Fatalf("%s: %v", tt.in, err)
		}
		if !c.CreatedAt.Equal(tt.want) {
			t.Errorf("%s: decoded %v, want %v", tt.in, c.CreatedAt, tt.want)
		}
		_, wantOff := tt.want.Zone()
		if _, off := c.CreatedAt.Zone(); off != wantOff {
			t.Errorf("%s: offset %d, want %d (the server's offset is kept)", tt.in, off, wantOff)
		}
		// Re-encoded, it names the same moment in the same offset.
		out, err := json.Marshal(c)
		if err != nil {
			t.Fatal(err)
		}
		var back struct {
			CreatedAt string `json:"created_at"`
		}
		_ = json.Unmarshal(out, &back)
		again, err := time.Parse(time.RFC3339Nano, back.CreatedAt)
		if err != nil || !again.Equal(tt.want) {
			t.Errorf("%s: re-encoded as %q", tt.in, back.CreatedAt)
		}
		if _, off := again.Zone(); off != wantOff {
			t.Errorf("%s: re-encoded %q lost the offset", tt.in, back.CreatedAt)
		}
	}
}

// An optional instant that is absent or null stays absent: it decodes as the
// zero time and re-encodes without the key, never as 0001-01-01T00:00:00Z.
// One that is present is kept.
func TestInstants_AbsentOrNullStaysAbsent(t *testing.T) {
	cases := map[string]struct {
		body  string
		field string
		model func() any
		get   func(any) time.Time
	}{
		"card last_active_at absent": {cardJSON("2026-03-25T09:00:00Z", ""), "last_active_at",
			func() any { return new(generated.Card) }, func(m any) time.Time { return m.(*generated.Card).LastActiveAt }},
		"card last_active_at null": {cardJSON("2026-03-25T09:00:00Z", `"last_active_at":null,`), "last_active_at",
			func() any { return new(generated.Card) }, func(m any) time.Time { return m.(*generated.Card).LastActiveAt }},
		"notification read_at absent": {`{"id":"n1","read":false,"unread_count":1,"created_at":"2026-03-25T09:00:00Z"}`, "read_at",
			func() any { return new(generated.Notification) }, func(m any) time.Time { return m.(*generated.Notification).ReadAt }},
		"notification read_at null": {`{"id":"n1","read":false,"unread_count":1,"read_at":null,"created_at":"2026-03-25T09:00:00Z"}`, "read_at",
			func() any { return new(generated.Notification) }, func(m any) time.Time { return m.(*generated.Notification).ReadAt }},
		"webhook updated_at absent": {`{"id":"w1","name":"n","payload_url":"u","active":true,"created_at":"2026-03-25T09:00:00Z"}`, "updated_at",
			func() any { return new(generated.Webhook) }, func(m any) time.Time { return m.(*generated.Webhook).UpdatedAt }},
	}
	for name, tt := range cases {
		m := tt.model()
		if err := json.Unmarshal([]byte(tt.body), m); err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		if got := tt.get(m); !got.IsZero() {
			t.Errorf("%s: decoded %v, want the zero time", name, got)
		}
		out, err := json.Marshal(m)
		if err != nil {
			t.Fatal(err)
		}
		if strings.Contains(string(out), `"`+tt.field+`"`) || strings.Contains(string(out), "0001-01-01") {
			t.Errorf("%s: re-encoded %s", name, out)
		}
	}

	var n generated.Notification
	if err := json.Unmarshal([]byte(`{"id":"n1","read":true,"unread_count":0,"read_at":"2026-03-26T10:00:00.5Z","created_at":"2026-03-25T09:00:00Z"}`), &n); err != nil {
		t.Fatal(err)
	}
	out, _ := json.Marshal(n)
	if !strings.Contains(string(out), `"read_at":"2026-03-26T10:00:00.5Z"`) {
		t.Errorf("a present read_at re-encoded as %s", out)
	}
}

// typedValuesAccount serves body for every request.
func typedValuesAccount(t *testing.T, body string) *AccountClient {
	t.Helper()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(body))
	}))
	t.Cleanup(server.Close)
	return NewClient(&Config{BaseURL: server.URL}, &StaticTokenProvider{Token: "test"}).ForAccount("999")
}

// Through the service: an unknown status and an unknown role read, keep
// their strings, and a known status compares equal to its constant.
func TestTypedValues_ThroughTheService(t *testing.T) {
	ctx := context.Background()
	card, _, err := typedValuesAccount(t, cardJSON("2026-03-25T09:00:00.123+05:30",
		`"creator":{"id":"u1","name":"n","role":"guest","active":true,"email_address":"e","created_at":"2026-01-01T00:00:00Z","url":"u"},`)).
		Cards().Get(ctx, "7")
	if err != nil {
		t.Fatal(err)
	}
	if card.Status != generated.CardStatusPublished {
		t.Errorf("status = %q, want CardStatusPublished", card.Status)
	}
	if card.Creator.Role != "guest" || card.Creator.Role.Valid() {
		t.Errorf("creator role = %q (valid %v), want the unknown \"guest\"", card.Creator.Role, card.Creator.Role.Valid())
	}

	export, _, err := typedValuesAccount(t, `{"id":"e1","status":"expired","created_at":"2026-02-01T12:00:00.000Z"}`).
		Account().GetExport(ctx, "e1")
	if err != nil {
		t.Fatal(err)
	}
	if export.Status != "expired" || export.Status.Valid() {
		t.Errorf("export status = %q (valid %v)", export.Status, export.Status.Valid())
	}
}

// Through the service, over HTTP: a request's time.Time goes out as RFC 3339
// for the same instant, and an unset one is left out of the body rather than
// sent as year 1.
func TestInstants_RequestBodyThroughTheService(t *testing.T) {
	var sent map[string]any
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if err := json.NewDecoder(r.Body).Decode(&sent); err != nil {
			t.Errorf("request body: %v", err)
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(cardJSON("2026-01-01T00:00:00.100Z", "")))
	}))
	t.Cleanup(server.Close)
	account := NewClient(&Config{BaseURL: server.URL}, &StaticTokenProvider{Token: "test"}).ForAccount("999")

	ist := time.FixedZone("", 5*3600+30*60)
	at := time.Date(2026, 1, 1, 5, 30, 0, 100_000_000, ist)
	card, _, err := account.Cards().Create(context.Background(), &generated.CreateCardRequest{
		BoardId: "1", Title: "Imported", CreatedAt: at,
	})
	if err != nil {
		t.Fatal(err)
	}
	wire, ok := sent["created_at"].(string)
	if !ok {
		t.Fatalf("created_at sent as %#v, want an RFC 3339 string", sent["created_at"])
	}
	got, err := time.Parse(time.RFC3339Nano, wire)
	if err != nil || !got.Equal(at) {
		t.Errorf("created_at sent as %q (%v), want the instant %s", wire, err, at.UTC().Format(time.RFC3339Nano))
	}
	if _, present := sent["last_active_at"]; present {
		t.Errorf("unset last_active_at was sent as %#v; want it left out", sent["last_active_at"])
	}
	if !card.CreatedAt.Equal(time.Date(2026, 1, 1, 0, 0, 0, 100_000_000, time.UTC)) {
		t.Errorf("answer created_at = %s", card.CreatedAt)
	}
}

// A malformed instant in a response fails the read the way any undecodable
// body does: the service returns the decode error and no model.
func TestInstants_MalformedFailsTheRead(t *testing.T) {
	for _, bad := range []string{"yesterday", "2026-03-25", "2026-03-25 09:00:00", "2026-03-25T09:00:00"} {
		card, _, err := typedValuesAccount(t, cardJSON(bad, "")).Cards().Get(context.Background(), "7")
		var perr *time.ParseError
		if err == nil || card != nil || !errors.As(err, &perr) {
			t.Errorf("created_at %q: card %v, err %v; want a *time.ParseError and no card", bad, card, err)
		}
	}
}
