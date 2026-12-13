package main

import (
	"encoding/json"
	"strings"
	"testing"
)

// testVerbs is the emission bound the Build tests run against.
func testVerbs() map[string]bool { return generatedVerbs }

// rawOp marshals an operation into the json.RawMessage form a path item holds.
func rawOp(t *testing.T, op openapiOperation) json.RawMessage {
	t.Helper()
	b, err := json.Marshal(op)
	if err != nil {
		t.Fatalf("marshal fixture op: %v", err)
	}
	return b
}

func jsonBody(schema map[string]any, required bool) *struct {
	Ref      string `json:"$ref"`
	Required bool   `json:"required"`
	Content  map[string]struct {
		Schema map[string]any `json:"schema"`
	} `json:"content"`
} {
	return &struct {
		Ref      string `json:"$ref"`
		Required bool   `json:"required"`
		Content  map[string]struct {
			Schema map[string]any `json:"schema"`
		} `json:"content"`
	}{
		Required: required,
		Content: map[string]struct {
			Schema map[string]any `json:"schema"`
		}{
			"application/json": {Schema: schema},
		},
	}
}

// fixtureDoc builds a minimal openapi doc with one component-ref body.
func fixtureDoc(t *testing.T) *openapiDoc {
	return &openapiDoc{
		Paths: map[string]map[string]json.RawMessage{
			"/{accountId}/things.json": {
				"get": rawOp(t, openapiOperation{
					OperationID: "ListThings",
					Description: "List things.",
				}),
				"post": rawOp(t, openapiOperation{
					OperationID: "CreateThing",
					Description: "Create a thing.",
					RequestBody: jsonBody(map[string]any{"$ref": "#/components/schemas/CreateThingRequestContent"}, true),
				}),
			},
		},
	}
}

func withSchemas(oa *openapiDoc) *openapiDoc {
	oa.Components.Schemas = map[string]map[string]any{
		"CreateThingRequestContent": {
			"type": "object",
			"properties": map[string]any{
				"name":  map[string]any{"type": "string", "x-go-name": "Name"},
				"child": map[string]any{"$ref": "#/components/schemas/Child"},
			},
			"required": []any{"name"},
		},
		"Child": {"type": "object", "properties": map[string]any{"id": map[string]any{"type": "integer"}}},
	}
	return oa
}

func doc(t *testing.T) *openapiDoc { return withSchemas(fixtureDoc(t)) }

func TestBuildJoinsAndInlines(t *testing.T) {
	cat, err := Build(doc(t), fixtureModel(), testVerbs())
	if err != nil {
		t.Fatalf("Build: %v", err)
	}
	if got := len(cat.Operations); got != 2 {
		t.Fatalf("got %d operations, want 2", got)
	}
	if cat.ModelVersion != "9.9.9" {
		t.Errorf("ModelVersion = %q, want 9.9.9", cat.ModelVersion)
	}
	// Sorted by ID: CreateThing before ListThings.
	if cat.Operations[0].ID != "CreateThing" || cat.Operations[1].ID != "ListThings" {
		t.Errorf("operations not sorted by ID: %q, %q", cat.Operations[0].ID, cat.Operations[1].ID)
	}

	create := cat.Operations[0]
	if create.Method != "POST" || create.Tag != "Things" {
		t.Errorf("CreateThing method/tag = %q/%q", create.Method, create.Tag)
	}
	if !create.BodyRequired {
		t.Error("CreateThing should be BodyRequired")
	}
	// $ref inlined, nested $ref inlined, x-go-* stripped.
	body, _ := json.Marshal(create.Body)
	if strings.Contains(string(body), "$ref") {
		t.Errorf("body retains a $ref: %s", body)
	}
	if strings.Contains(string(body), "x-go-name") {
		t.Errorf("body retains an x-go-* extension: %s", body)
	}
	if !strings.Contains(string(body), `"child"`) || !strings.Contains(string(body), `"id"`) {
		t.Errorf("nested Child schema not inlined: %s", body)
	}
}

func ptr(b bool) *bool { return &b }

func fixtureModel() *behaviorModel {
	return &behaviorModel{
		Version: "9.9.9",
		Operations: map[string]behaviorTraits{
			"ListThings": {
				ReadOnly: true, Tag: "Things",
				Destructive: ptr(false), OpenWorld: ptr(false), UntrustedContent: ptr(true),
				Retry:      &Retry{Max: 3, BaseDelayMs: 1000, Backoff: "exponential", RetryOn: []int{429, 503}},
				Pagination: &Pagination{Style: "link", PageParam: "page"},
			},
			"CreateThing": {
				Idempotent: true, Tag: "Things",
				Destructive: ptr(false), OpenWorld: ptr(true), UntrustedContent: ptr(false),
			},
		},
	}
}

func TestBuildRejectsAnOpenEnumInItsWireForm(t *testing.T) {
	oa := doc(t)
	oa.Components.Schemas["Status"] = map[string]any{
		"anyOf": []any{
			map[string]any{"type": "string", "enum": []any{"active"}},
			map[string]any{"type": "string"},
		},
		"x-fizzy-open-enum": true,
	}
	if _, err := Build(oa, fixtureModel(), testVerbs()); err == nil || !strings.Contains(err.Error(), "collapse-open-enums") {
		t.Fatalf("Build accepted an uncollapsed open enum: %v", err)
	}

	oa.Components.Schemas["Status"] = map[string]any{"type": "string", "enum": []any{"active"}, "x-fizzy-open-enum": true}
	if _, err := Build(oa, fixtureModel(), testVerbs()); err != nil {
		t.Fatalf("Build refused a collapsed open enum: %v", err)
	}
}

func TestBuildRejectsTornModel(t *testing.T) {
	// Operation in openapi but not behavior model.
	bm := fixtureModel()
	delete(bm.Operations, "ListThings")
	if _, err := Build(doc(t), bm, testVerbs()); err == nil || !strings.Contains(err.Error(), "not behavior-model.json") {
		t.Errorf("expected torn-model error, got %v", err)
	}

	// Operation in behavior model but not openapi.
	bm2 := fixtureModel()
	bm2.Operations["Ghost"] = behaviorTraits{}
	if _, err := Build(doc(t), bm2, testVerbs()); err == nil || !strings.Contains(err.Error(), "not openapi.json") {
		t.Errorf("expected ghost-op error, got %v", err)
	}
}

func TestBuildRejectsBlankTag(t *testing.T) {
	for _, blank := range []string{"", "   ", "\t"} {
		bm := fixtureModel()
		tr := bm.Operations["ListThings"]
		tr.Tag = blank
		bm.Operations["ListThings"] = tr
		if _, err := Build(doc(t), bm, testVerbs()); err == nil || !strings.Contains(err.Error(), "empty or blank") {
			t.Errorf("tag %q: expected blank-tag error, got %v", blank, err)
		}
	}
}

// TestBuildChecksOpenAPITagsAgainstTheModel: openapi.json carries no tags
// today, but one that does must name exactly the model's tag.
func TestBuildChecksOpenAPITagsAgainstTheModel(t *testing.T) {
	for _, tags := range [][]string{{"Other"}, {"Things", "Extra"}} {
		oa := doc(t)
		oa.Paths["/{accountId}/things.json"]["get"] = rawOp(t, openapiOperation{
			OperationID: "ListThings", Tags: tags, Description: "List things.",
		})
		if _, err := Build(oa, fixtureModel(), testVerbs()); err == nil || !strings.Contains(err.Error(), "disagree") {
			t.Errorf("tags %v: expected disagreement error, got %v", tags, err)
		}
	}
	oa := doc(t)
	oa.Paths["/{accountId}/things.json"]["get"] = rawOp(t, openapiOperation{
		OperationID: "ListThings", Tags: []string{"Things"}, Description: "List things.",
	})
	if _, err := Build(oa, fixtureModel(), testVerbs()); err != nil {
		t.Errorf("an agreeing tag was refused: %v", err)
	}
}

// TestBuildRejectsAnUndeclaredEffect: the model must declare every effect
// trait on every operation; a nil is a torn model, never read as false.
func TestBuildRejectsAnUndeclaredEffect(t *testing.T) {
	for _, name := range []string{"destructive", "open_world", "untrusted_content"} {
		bm := fixtureModel()
		tr := bm.Operations["CreateThing"]
		switch name {
		case "destructive":
			tr.Destructive = nil
		case "open_world":
			tr.OpenWorld = nil
		case "untrusted_content":
			tr.UntrustedContent = nil
		}
		bm.Operations["CreateThing"] = tr
		if _, err := Build(doc(t), bm, testVerbs()); err == nil || !strings.Contains(err.Error(), "does not declare "+name) {
			t.Errorf("%s: expected undeclared-effect error, got %v", name, err)
		}
	}
}

// TestBuildRejectsNonGeneratedVerb: an operation on a verb no SDK generates
// must refuse to build, not silently ship a phantom op.
func TestBuildRejectsNonGeneratedVerb(t *testing.T) {
	for _, verb := range []string{"head", "options", "trace"} {
		oa := doc(t)
		oa.Paths["/{accountId}/things.json"][verb] = rawOp(t, openapiOperation{
			OperationID: "PeekThing", Description: "Peek.",
		})
		_, err := Build(oa, fixtureModel(), testVerbs())
		if err == nil || !strings.Contains(err.Error(), "the SDK generators don't emit") {
			t.Errorf("verb %q: expected non-generated-verb error, got %v", verb, err)
		}
	}
}

// TestBuildExcludesStructuralPathKeys checks the exclusion walk: a path item
// carrying structural members and extensions builds cleanly, treating none of
// them as operations.
func TestBuildExcludesStructuralPathKeys(t *testing.T) {
	oa := doc(t)
	item := oa.Paths["/{accountId}/things.json"]
	item["parameters"] = json.RawMessage(`[]`)
	item["summary"] = json.RawMessage(`"Things path"`)
	item["description"] = json.RawMessage(`"Everything things"`)
	item["servers"] = json.RawMessage(`[{"url":"https://example.com"}]`)
	item["x-fizzy-note"] = json.RawMessage(`"hi"`)
	cat, err := Build(oa, fixtureModel(), testVerbs())
	if err != nil {
		t.Fatalf("Build with structural keys: %v", err)
	}
	if len(cat.Operations) != 2 {
		t.Errorf("got %d operations, want 2 (structural keys must not become operations)", len(cat.Operations))
	}
}

// TestBuildRefusesPathItemParametersAndRefs: the catalog resolves neither, so
// a path item carrying either would emit operations missing a parameter or
// drop them.
func TestBuildRefusesPathItemParametersAndRefs(t *testing.T) {
	for key, val := range map[string]string{
		"parameters": `[{"name":"accountId","in":"path","required":true,"schema":{"type":"string"}}]`,
		"$ref":       `"#/components/pathItems/Things"`,
	} {
		oa := doc(t)
		oa.Paths["/{accountId}/things.json"][key] = json.RawMessage(val)
		if _, err := Build(oa, fixtureModel(), testVerbs()); err == nil || !strings.Contains(err.Error(), "not supported") {
			t.Errorf("path-item %s: expected a refusal, got %v", key, err)
		}
	}
}

func TestBuildRejectsReadonlyDestructive(t *testing.T) {
	bm := fixtureModel()
	tr := bm.Operations["ListThings"]
	tr.Destructive = ptr(true)
	bm.Operations["ListThings"] = tr
	if _, err := Build(doc(t), bm, testVerbs()); err == nil || !strings.Contains(err.Error(), "readonly and destructive") {
		t.Errorf("expected readonly/destructive contradiction error, got %v", err)
	}
	bm = fixtureModel()
	tr = bm.Operations["ListThings"]
	tr.OpenWorld = ptr(true)
	bm.Operations["ListThings"] = tr
	if _, err := Build(doc(t), bm, testVerbs()); err == nil || !strings.Contains(err.Error(), "open-world") {
		t.Errorf("expected readonly/open-world contradiction error, got %v", err)
	}
}

// TestBuildCarriesTheModelsTraits: tag, effects, retry and pagination come
// through from the behavior model as declared.
func TestBuildCarriesTheModelsTraits(t *testing.T) {
	cat, err := Build(doc(t), fixtureModel(), testVerbs())
	if err != nil {
		t.Fatalf("Build: %v", err)
	}
	create, list := cat.Operations[0], cat.Operations[1]
	if create.Tag != "Things" || list.Tag != "Things" {
		t.Errorf("tags = %q, %q; want Things", create.Tag, list.Tag)
	}
	if create.Destructive == nil || *create.Destructive || create.OpenWorld == nil || !*create.OpenWorld ||
		create.UntrustedContent == nil || *create.UntrustedContent {
		t.Errorf("CreateThing effects = %v/%v/%v, want declared false/true/false", create.Destructive, create.OpenWorld, create.UntrustedContent)
	}
	if list.UntrustedContent == nil || !*list.UntrustedContent {
		t.Error("ListThings untrustedContent lost")
	}
	if list.Pagination == nil || list.Pagination.PageParam != "page" || list.Retry == nil || list.Retry.Max != 3 {
		t.Errorf("ListThings pagination/retry = %+v / %+v", list.Pagination, list.Retry)
	}
}

func TestBuildRejectsUnresolvableRef(t *testing.T) {
	oa := fixtureDoc(t) // no components schemas registered
	if _, err := Build(oa, fixtureModel(), testVerbs()); err == nil || !strings.Contains(err.Error(), "unresolvable $ref") {
		t.Errorf("expected unresolvable-ref error, got %v", err)
	}
}

func TestMarshalIsDeterministic(t *testing.T) {
	cat, err := Build(doc(t), fixtureModel(), testVerbs())
	if err != nil {
		t.Fatalf("Build: %v", err)
	}
	a, err := marshalCatalog(cat)
	if err != nil {
		t.Fatalf("marshal: %v", err)
	}
	cat2, _ := Build(doc(t), fixtureModel(), testVerbs())
	b, err := marshalCatalog(cat2)
	if err != nil {
		t.Fatalf("marshal: %v", err)
	}
	if string(a) != string(b) {
		t.Error("marshalCatalog is not deterministic across builds")
	}
	if !strings.HasSuffix(string(a), "\n") {
		t.Error("output is not newline-terminated")
	}
	if strings.Contains(string(a), "\\u003c") {
		t.Error("HTML escaping is on; expected literal < > &")
	}
}
