// Command gen-catalog distills the Fizzy SDK's tool Catalog from its own spec
// artifacts and writes it as go/pkg/fizzy/catalog/catalog.json.
//
// Ported from basecamp-sdk scripts/gen-catalog, whose catalog shape this keeps
// (operationId, tag, method, path, doc, readonly, idempotent, destructive,
// retry, pagination, params, body). What differs, and why:
//
//   - The tag comes from behavior-model.json, not openapi.json. Fizzy's Smithy
//     operations carry @tags, but openapi.json is built without them: the
//     Ruby, Kotlin and Swift generators group operations by OpenAPI tag when
//     one is present, so emitting tags there would move operations between
//     their generated services. scripts/generate-behavior-model copies each
//     operation's single @tags entry into the model, refusing an operation
//     with none or several. An openapi.json operation that does carry tags
//     must agree with it.
//   - The effect traits are Fizzy's own, ported from hey-sdk: destructive,
//     openWorld and untrustedContent (spec/fizzy-traits.smithy). Every
//     operation declares them, so where basecamp's destructive may be absent,
//     here a missing one refuses the build.
//   - Pagination and retry mirror Fizzy's behavior model verbatim, in its own
//     vocabulary (page_param, max_page_size). There is no write-semantics
//     field: Fizzy's model declares none.
//   - The emission bound is the five verbs the Fizzy generators emit (GET,
//     POST, PUT, PATCH, DELETE). Fizzy has no shared declaration of that set
//     to derive it from, so it is a constant here.
//
// # What it is
//
// The Catalog is the join, done once at the source, of two build products the
// generate pipeline already produces:
//
//   - openapi.json        — identity and wire shape: operationId, HTTP method,
//     path, description, path/query parameters, and the request-body JSON
//     schema.
//   - behavior-model.json — per-operation traits distilled from the Smithy
//     model: tag, readonly, idempotent, retry, pagination, and the effect
//     traits.
//
// Downstream catalog consumers (fizzy-mcp-server, fizzy-cli's MCP gateway)
// read the single embedded catalog.json from the pinned SDK module instead of
// hand-writing operation tables or vendoring the two model files and
// re-joining them. Request-body $refs are inlined so each operation is
// self-contained.
//
// # It is the tag view, not a service map
//
// Operations are grouped by their single Smithy tag, the operation view a
// domain-gateway consumer is built around. That is not a claim about any
// per-language SDK's service grouping, which each generator derives itself.
//
// # The join is strict, and bounded to the generated surface
//
// Every operation must appear in BOTH inputs, carry exactly one non-blank tag,
// and declare all three effect traits; a torn regeneration fails loudly here
// rather than shipping a half-built catalog. Each path item is walked by
// exclusion (skipping its structural members and x-* extensions), and any
// remaining slot whose verb is outside the generated set is refused.
//
// # Usage
//
//	go run ./scripts/gen-catalog [openapi.json] [behavior-model.json] [output.json]
//
// Run from the repository root; all three arguments default to their
// repo-relative locations. The openapi.json it reads must have its open enums
// collapsed (scripts/collapse-open-enums), and it refuses the raw document, so
// use the make targets: `make catalog` regenerates in place; `make
// catalog-check` regenerates to a temp file and diffs, byte-for-byte.
package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"sort"
	"strings"
)

const (
	defaultOpenAPI  = "openapi.json"
	defaultBehavior = "behavior-model.json"
	defaultOutput   = "go/pkg/fizzy/catalog/catalog.json"

	catalogSchema  = "https://fizzy.do/schemas/catalog.json"
	catalogVersion = "1.0.0"

	// maxRefDepth caps request-body $ref inlining. Deeper (usually recursive)
	// structures terminate in a self-contained truncation stub rather than
	// expanding forever. Matches basecamp-sdk's generator and the toolkit
	// loader.
	maxRefDepth = 8
)

// generatedVerbs is the emission bound: the HTTP methods every Fizzy SDK
// generator emits. An operation on any other verb is one no client exposes.
var generatedVerbs = map[string]bool{"get": true, "post": true, "put": true, "patch": true, "delete": true}

func main() {
	openapiPath := arg(1, defaultOpenAPI)
	behaviorPath := arg(2, defaultBehavior)
	outputPath := arg(3, defaultOutput)

	if err := run(openapiPath, behaviorPath, outputPath); err != nil {
		fmt.Fprintln(os.Stderr, "gen-catalog:", err)
		os.Exit(1)
	}
}

func arg(i int, def string) string {
	if len(os.Args) > i && os.Args[i] != "" {
		return os.Args[i]
	}
	return def
}

func run(openapiPath, behaviorPath, outputPath string) error {
	var oa openapiDoc
	if err := readJSON(openapiPath, &oa); err != nil {
		return err
	}
	var bm behaviorModel
	if err := readJSON(behaviorPath, &bm); err != nil {
		return err
	}

	cat, err := Build(&oa, &bm, generatedVerbs)
	if err != nil {
		return err
	}

	out, err := marshalCatalog(cat)
	if err != nil {
		return err
	}
	if err := os.WriteFile(outputPath, out, 0o644); err != nil {
		return fmt.Errorf("write %s: %w", outputPath, err)
	}

	fmt.Printf("Generated %s\n", outputPath)
	fmt.Printf("  Operations: %d (across %d tags)\n", len(cat.Operations), countTags(cat.Operations))
	return nil
}

// requireCollapsedOpenEnums refuses openapi.json's wire form of an open enum,
// anyOf [{type, enum}, {type}]. The catalog states an open enum as {type,
// enum, x-fizzy-open-enum}, so its consumers read `enum`; `make catalog` and
// `make catalog-check` pass the document through scripts/collapse-open-enums
// first. Run on the raw document, this fails rather than changing the catalog.
func requireCollapsedOpenEnums(oa *openapiDoc) error {
	names := make([]string, 0, len(oa.Components.Schemas))
	for name := range oa.Components.Schemas {
		names = append(names, name)
	}
	sort.Strings(names)
	for _, name := range names {
		schema := oa.Components.Schemas[name]
		if _, wrapped := schema["anyOf"]; wrapped && schema["x-fizzy-open-enum"] == true {
			return fmt.Errorf("schema %s is an open enum in its anyOf wire form; "+
				"read openapi.json through scripts/collapse-open-enums (make catalog does)", name)
		}
	}
	return nil
}

func readJSON(path string, v any) error {
	data, err := os.ReadFile(path)
	if err != nil {
		return fmt.Errorf("read %s: %w", path, err)
	}
	if err := json.Unmarshal(data, v); err != nil {
		return fmt.Errorf("parse %s: %w", path, err)
	}
	return nil
}

// marshalCatalog renders the catalog deterministically: HTML escaping off (so
// descriptions keep their literal <, >, &), two-space indent, trailing
// newline. Map keys in inlined body schemas are sorted by encoding/json, so
// the output is a pure function of the inputs — which is what the byte-for-byte
// drift gate depends on.
func marshalCatalog(cat *Catalog) ([]byte, error) {
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	enc.SetIndent("", "  ")
	if err := enc.Encode(cat); err != nil {
		return nil, err
	}
	return buf.Bytes(), nil
}

func countTags(ops []*Operation) int {
	seen := map[string]bool{}
	for _, op := range ops {
		seen[op.Tag] = true
	}
	return len(seen)
}

// ---------------------------------------------------------------------------
// Input shapes (the subset of each artifact the join reads)
// ---------------------------------------------------------------------------

type behaviorModel struct {
	Version    string                    `json:"version"`
	Operations map[string]behaviorTraits `json:"operations"`
}

type behaviorTraits struct {
	ReadOnly   bool `json:"readonly"`
	Idempotent bool `json:"idempotent"`
	// Tag is the operation's single Smithy @tags entry (see the package doc
	// for why it comes from here rather than openapi.json).
	Tag string `json:"tag"`
	// The effect traits. Pointers so a model that lost one is told apart from
	// one declaring false; Build refuses a nil.
	Destructive      *bool       `json:"destructive"`
	OpenWorld        *bool       `json:"open_world"`
	UntrustedContent *bool       `json:"untrusted_content"`
	Retry            *Retry      `json:"retry"`
	Pagination       *Pagination `json:"pagination"`
}

type openapiDoc struct {
	// Paths maps each path to its Path Item Object, kept as raw messages so the
	// generator walks the item by EXCLUSION (structural keys below) rather than
	// a verb allow-list — the same shape as #922's require-tags gate, so it
	// cannot fail open on a key it does not recognize.
	Paths      map[string]map[string]json.RawMessage `json:"paths"`
	Components struct {
		Schemas map[string]map[string]any `json:"schemas"`
	} `json:"components"`
}

// structuralPathKeys are the non-operation members of an OpenAPI Path Item
// Object. Everything in a path item that is not one of these (and not an x-*
// extension) is treated as an operation slot and MUST be a generated verb —
// walking by exclusion means an unrecognized key fails loudly rather than
// being silently skipped.
var structuralPathKeys = map[string]bool{
	"$ref":        true,
	"summary":     true,
	"description": true,
	"servers":     true,
	"parameters":  true,
}

// isStructuralPathKey reports whether a path-item key is a known non-operation
// member (or a specification extension) rather than an HTTP-method operation.
func isStructuralPathKey(key string) bool {
	return structuralPathKeys[key] || strings.HasPrefix(key, "x-")
}

type openapiOperation struct {
	OperationID string   `json:"operationId"`
	Tags        []string `json:"tags"`
	Description string   `json:"description"`
	Parameters  []Param  `json:"parameters"`
	RequestBody *struct {
		Ref      string `json:"$ref"`
		Required bool   `json:"required"`
		Content  map[string]struct {
			Schema map[string]any `json:"schema"`
		} `json:"content"`
	} `json:"requestBody"`
}

// ---------------------------------------------------------------------------
// Output shapes — these mirror go/pkg/fizzy/catalog exactly. The catalog
// package's roundtrip test (DisallowUnknownFields over the committed
// catalog.json) fails if this emitter ever grows a field the loader cannot
// read, keeping the two definitions in agreement without importing across the
// module boundary.
// ---------------------------------------------------------------------------

// Catalog is the distilled, versioned tool catalog.
type Catalog struct {
	Schema       string       `json:"$schema"`
	Version      string       `json:"version"`
	ModelVersion string       `json:"modelVersion"`
	Generated    bool         `json:"generated"`
	Operations   []*Operation `json:"operations"`
}

// Operation is one API operation joined across openapi.json and
// behavior-model.json.
type Operation struct {
	ID               string      `json:"operationId"`
	Tag              string      `json:"tag"`
	Method           string      `json:"method"`
	Path             string      `json:"path"`
	Doc              string      `json:"doc,omitempty"`
	ReadOnly         bool        `json:"readonly"`
	Idempotent       bool        `json:"idempotent"`
	Destructive      *bool       `json:"destructive,omitempty"`
	OpenWorld        *bool       `json:"openWorld,omitempty"`
	UntrustedContent *bool       `json:"untrustedContent,omitempty"`
	Retry            *Retry      `json:"retry,omitempty"`
	Pagination       *Pagination `json:"pagination,omitempty"`
	Params           []Param     `json:"params,omitempty"`
	// Body is the request-body JSON schema with $refs inlined, present only
	// for application/json bodies. Nil for operations with no body or a
	// non-JSON body (see BodyMediaType).
	Body map[string]any `json:"body,omitempty"`
	// BodyMediaType names the sole request-body media type when it is not
	// application/json. Empty for JSON or bodyless operations.
	BodyMediaType string `json:"bodyMediaType,omitempty"`
	// BodyRequired reports whether the request body itself must be supplied
	// (OpenAPI requestBody.required).
	BodyRequired bool `json:"bodyRequired,omitempty"`
}

// Retry mirrors the behavior model's retry policy verbatim.
type Retry struct {
	Max         int    `json:"max"`
	BaseDelayMs int    `json:"base_delay_ms,omitempty"`
	Backoff     string `json:"backoff,omitempty"`
	RetryOn     []int  `json:"retry_on,omitempty"`
}

// Pagination mirrors the behavior model's pagination descriptor verbatim.
type Pagination struct {
	Style       string `json:"style"`
	PageParam   string `json:"page_param,omitempty"`
	MaxPageSize int    `json:"max_page_size,omitempty"`
}

// Param is one path or query parameter, schema inlined.
type Param struct {
	Ref         string         `json:"$ref,omitempty"`
	Name        string         `json:"name"`
	In          string         `json:"in"`
	Required    bool           `json:"required,omitempty"`
	Description string         `json:"description,omitempty"`
	Schema      map[string]any `json:"schema,omitempty"`
}

// ---------------------------------------------------------------------------
// The join
// ---------------------------------------------------------------------------

// Build joins the two model files into a Catalog. The join is strict both
// ways: an operation in one file but not the other, an operation without
// exactly one tag, a missing effect trait, or an unresolvable body $ref is a
// hard error. verbs is the emission bound (generatedVerbs); an operation slot
// on any verb outside it is refused by name, never silently skipped.
func Build(oa *openapiDoc, bm *behaviorModel, verbs map[string]bool) (*Catalog, error) {
	if err := requireCollapsedOpenEnums(oa); err != nil {
		return nil, err
	}
	ops := make([]*Operation, 0, len(bm.Operations))
	seen := map[string]bool{}

	for path, item := range oa.Paths {
		for key, raw := range item {
			// Path-item parameters would bind every operation under the path,
			// and a path-item $ref would hold the operations elsewhere: the
			// catalog resolves neither, so it refuses them rather than emit an
			// operation missing a parameter or skip the operations outright.
			// Fizzy's export carries neither.
			if (key == "parameters" || key == "$ref") && string(raw) != "[]" && string(raw) != "null" {
				return nil, fmt.Errorf("path %s: path-item %q is not supported (put parameters on each operation in the SDK export)", path, key)
			}
			// Walk the path item by exclusion: skip its structural members and
			// extensions; everything else is an operation slot.
			if isStructuralPathKey(key) {
				continue
			}
			method := strings.ToLower(key)
			// Bound the catalog to the generated surface. A non-generated verb
			// (HEAD/OPTIONS/TRACE, or any unrecognized method key) is an
			// operation no SDK client exposes; emitting or silently skipping it
			// both misrepresent the surface, so refuse to build.
			if !verbs[method] {
				return nil, fmt.Errorf("path %s: operation slot %q uses a verb the SDK generators don't emit, so a catalog built from it would list an operation no client can call; add it to generatedVerbs only once every SDK can serve it", path, key)
			}
			if len(raw) == 0 || string(raw) == "null" {
				return nil, fmt.Errorf("%s %s: null operation", strings.ToUpper(method), path)
			}
			var op openapiOperation
			if err := json.Unmarshal(raw, &op); err != nil {
				return nil, fmt.Errorf("%s %s: %w", strings.ToUpper(method), path, err)
			}
			if op.OperationID == "" {
				return nil, fmt.Errorf("%s %s: missing operationId", strings.ToUpper(method), path)
			}
			if seen[op.OperationID] {
				return nil, fmt.Errorf("duplicate operationId %q", op.OperationID)
			}
			seen[op.OperationID] = true

			if op.RequestBody != nil && op.RequestBody.Ref != "" {
				return nil, fmt.Errorf("operation %q: requestBody $ref is not supported (inline the body in the SDK export)", op.OperationID)
			}

			traits, ok := bm.Operations[op.OperationID]
			if !ok {
				return nil, fmt.Errorf("operation %q in openapi.json but not behavior-model.json", op.OperationID)
			}

			// The catalog is the tag-based operation view: each operation is
			// grouped by its single tag, the domain a tool-catalog consumer
			// gates on. Require a non-blank one: an empty or whitespace tag
			// reads as "grouped" while grouping nothing. An openapi.json that
			// carries tags must agree with the model's.
			if strings.TrimSpace(traits.Tag) == "" {
				return nil, fmt.Errorf("operation %q: tag is empty or blank (%q) in behavior-model.json", op.OperationID, traits.Tag)
			}
			if len(op.Tags) > 0 && (len(op.Tags) != 1 || op.Tags[0] != traits.Tag) {
				return nil, fmt.Errorf("operation %q: openapi.json tags %v disagree with behavior-model.json tag %q (expected exactly one tag)", op.OperationID, op.Tags, traits.Tag)
			}
			for name, v := range map[string]*bool{"destructive": traits.Destructive, "open_world": traits.OpenWorld, "untrusted_content": traits.UntrustedContent} {
				if v == nil {
					return nil, fmt.Errorf("operation %q: behavior-model.json does not declare %s (spec/fizzy-traits.smithy makes every operation declare it)", op.OperationID, name)
				}
			}

			params, err := resolveParams(op.Parameters, oa)
			if err != nil {
				return nil, fmt.Errorf("operation %q: %w", op.OperationID, err)
			}
			body, mediaType, err := resolveBody(&op, oa)
			if err != nil {
				return nil, fmt.Errorf("operation %q: %w", op.OperationID, err)
			}
			if traits.ReadOnly && (*traits.Destructive || *traits.OpenWorld) {
				return nil, fmt.Errorf("operation %q is declared both readonly and destructive or open-world", op.OperationID)
			}

			ops = append(ops, &Operation{
				ID:               op.OperationID,
				Tag:              traits.Tag,
				Method:           strings.ToUpper(method),
				Path:             path,
				Doc:              op.Description,
				ReadOnly:         traits.ReadOnly,
				Idempotent:       traits.Idempotent,
				Destructive:      traits.Destructive,
				OpenWorld:        traits.OpenWorld,
				UntrustedContent: traits.UntrustedContent,
				Retry:            traits.Retry,
				Pagination:       traits.Pagination,
				Params:           params,
				Body:             body,
				BodyMediaType:    mediaType,
				BodyRequired:     op.RequestBody != nil && op.RequestBody.Required,
			})
		}
	}

	for id := range bm.Operations {
		if !seen[id] {
			return nil, fmt.Errorf("operation %q in behavior-model.json but not openapi.json", id)
		}
	}

	sort.Slice(ops, func(i, j int) bool { return ops[i].ID < ops[j].ID })

	return &Catalog{
		Schema:       catalogSchema,
		Version:      catalogVersion,
		ModelVersion: bm.Version,
		Generated:    true,
		Operations:   ops,
	}, nil
}

// resolveParams copies parameters, inlining any schema $refs and refusing the
// Reference-Object parameter form the SDK exports never emit.
func resolveParams(params []Param, oa *openapiDoc) ([]Param, error) {
	if len(params) == 0 {
		return nil, nil
	}
	out := make([]Param, len(params))
	for i, p := range params {
		if p.Ref != "" {
			return nil, fmt.Errorf("parameter $ref %q is not supported (inline parameters in the SDK export)", p.Ref)
		}
		if p.Name == "" || p.In == "" {
			return nil, fmt.Errorf("parameter (name %q, in %q) is missing its identity", p.Name, p.In)
		}
		if p.Schema != nil {
			resolved, err := resolveRefs(p.Schema, oa, 0)
			if err != nil {
				return nil, fmt.Errorf("parameter %q: %w", p.Name, err)
			}
			p.Schema = asSchema(resolved)
		}
		out[i] = p
	}
	return out, nil
}

// resolveBody returns the request-body schema with $refs inlined for
// application/json bodies. For a single non-JSON body it returns a nil schema
// and the media type; for no body it returns nil, "".
func resolveBody(op *openapiOperation, oa *openapiDoc) (map[string]any, string, error) {
	if op.RequestBody == nil {
		return nil, "", nil
	}
	if content, ok := op.RequestBody.Content["application/json"]; ok {
		resolved, err := resolveRefs(content.Schema, oa, 0)
		if err != nil {
			return nil, "", fmt.Errorf("request body: %w", err)
		}
		schema := asSchema(resolved)
		if len(schema) == 0 {
			return nil, "", fmt.Errorf("request body has no schema (the SDK exports always constrain JSON bodies)")
		}
		return schema, "", nil
	}
	// A non-JSON body: capture its single media type (multipart/form-data or
	// application/octet-stream for the binary uploads) and carry no schema.
	types := make([]string, 0, len(op.RequestBody.Content))
	for mt := range op.RequestBody.Content {
		types = append(types, mt)
	}
	sort.Strings(types)
	if len(types) != 1 {
		return nil, "", fmt.Errorf("request body has %d media types %v (expected exactly one)", len(types), types)
	}
	return nil, types[0], nil
}

// resolveRefs inlines "#/components/schemas/*" references so bodies are
// self-contained, and drops "x-go-*" codegen extensions, which are noise to a
// catalog consumer. Sibling keys alongside a $ref are overlaid on the resolved
// target. A depth cap terminates recursive structures in a self-contained
// stub. Ported from basecamp-sdk (and github.com/basecamp/mcp/catalog) so the
// SDKs' inlining and the toolkit's agree.
func resolveRefs(v any, oa *openapiDoc, depth int) (any, error) {
	switch t := v.(type) {
	case map[string]any:
		if ref, ok := t["$ref"].(string); ok {
			name := strings.TrimPrefix(ref, "#/components/schemas/")
			if name == ref {
				return nil, fmt.Errorf("unsupported $ref %q (only #/components/schemas/* is emitted by the SDK export)", ref)
			}
			target, found := oa.Components.Schemas[name]
			if !found {
				return nil, fmt.Errorf("unresolvable $ref %q", ref)
			}
			if depth >= maxRefDepth {
				return map[string]any{
					"type":        "object",
					"description": fmt.Sprintf("truncated: recursive reference to %s", name),
				}, nil
			}
			rv, err := resolveRefs(deepCopy(target), oa, depth+1)
			if err != nil {
				return nil, err
			}
			resolved, _ := rv.(map[string]any)
			for k, val := range t {
				if k == "$ref" || strings.HasPrefix(k, "x-go-") {
					continue
				}
				sv, err := resolveRefs(val, oa, depth)
				if err != nil {
					return nil, err
				}
				resolved[k] = sv
			}
			return resolved, nil
		}
		out := make(map[string]any, len(t))
		for k, val := range t {
			if strings.HasPrefix(k, "x-go-") {
				continue
			}
			sv, err := resolveRefs(val, oa, depth)
			if err != nil {
				return nil, err
			}
			out[k] = sv
		}
		return out, nil
	case []any:
		out := make([]any, len(t))
		for i, val := range t {
			sv, err := resolveRefs(val, oa, depth)
			if err != nil {
				return nil, err
			}
			out[i] = sv
		}
		return out, nil
	default:
		return v, nil
	}
}

func deepCopy(m map[string]any) map[string]any {
	out := make(map[string]any, len(m))
	for k, v := range m {
		switch t := v.(type) {
		case map[string]any:
			out[k] = deepCopy(t)
		case []any:
			cp := make([]any, len(t))
			for i, e := range t {
				if em, ok := e.(map[string]any); ok {
					cp[i] = deepCopy(em)
				} else {
					cp[i] = e
				}
			}
			out[k] = cp
		default:
			out[k] = v
		}
	}
	return out
}

func asSchema(v any) map[string]any {
	if m, ok := v.(map[string]any); ok {
		return m
	}
	return nil
}
