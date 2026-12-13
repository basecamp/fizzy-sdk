// Package catalog exposes the Fizzy SDK's embedded tool Catalog: one
// operation per API endpoint, joined from the SDK's own spec artifacts and
// shipped inside the module. Ported from basecamp-sdk's
// go/pkg/basecamp/catalog, whose shape and API it keeps.
//
// The Catalog answers "what are all the operations, and everything a tool
// catalog needs to describe and dispatch each one?": operationId, tag
// (domain), HTTP method and path, behavior traits (readonly, idempotent), the
// effect traits (destructive, openWorld, untrustedContent), retry and
// pagination policy, and the request's parameter and body JSON schemas ($refs
// inlined so each operation is self-contained).
//
// It is generated, not hand-maintained. `make catalog` distills catalog.json
// from openapi.json + behavior-model.json (scripts/gen-catalog); `make
// catalog-check` fails if the committed artifact is not byte-identical to a
// fresh distillation, so the embedded catalog cannot drift from the spec.
//
// # The tag view of the generated surface
//
// Operation.Tag is the operation's single Smithy tag, and the catalog is that
// tag-based operation view: what a domain-gateway consumer groups on. It is
// NOT a claim about any per-language SDK's service grouping, which each
// generator derives itself.
//
// # For downstream consumers
//
// A tool-catalog consumer (fizzy-mcp-server, fizzy-cli's MCP gateway) depends
// on the pinned SDK module and calls Load, rather than hand-writing operation
// tables or vendoring openapi.json + behavior-model.json and re-joining them.
// The consumer supplies only the product-specific parts the SDK cannot know:
// the tool-name prefix, the tag→domain grouping, the wire spelling of the
// action name, and its own summaries where the spec carries no description.
//
// Paths are the API's own templates: account-scoped operations start with
// "/{accountId}", and Fizzy's paths end in ".json" where the API's do.
//
// # The effect traits
//
// Destructive, OpenWorld and UntrustedContent come from the Smithy model's
// @fizzyDestructive, @fizzyOpenWorld and @fizzyUntrustedContent traits
// (spec/fizzy-traits.smithy, ported from hey-sdk), which every operation must
// declare: a read is never destructive or open-world, and the generator
// refuses a model that lost one. They are pointers for shape parity with
// basecamp-sdk's catalog, where destructive may be undeclared; in this
// catalog none is nil. They are curated semantic judgments, deliberately not
// derived from the HTTP method: Fizzy serves reversible toggles over DELETE
// (ReopenCard, UnTriageCard, UngoldCard, UnwatchCard), while UnpublishBoard,
// ResetJoinCode, and UpdateBoard and MoveCard (which can take people's access
// and the pins, watches and notifications Fizzy keeps for them) destroy
// something no later call restores.
//
// OpenWorld means the operation creates or changes a destination outside
// Fizzy that account content will be sent to: a new place starts receiving
// content (a published board, a webhook, a push subscription or device, a
// confirmed new email address, a mailed link), whoever that place belongs to,
// since an agent misled by injected text can register one that isn't the
// person's. Sending more or less often to a destination already in place
// (UpdateNotificationSettings) is not open-world, and neither is a later
// write that travels a destination an earlier call opened.
package catalog

import (
	"bytes"
	_ "embed"
	"encoding/json"
	"fmt"
	"sync"
)

//go:embed catalog.json
var catalogJSON []byte

// Catalog is the full set of SDK operations plus the metadata identifying the
// distillation. Treat a Catalog returned by Load as read-only: Load caches and
// shares a single instance.
type Catalog struct {
	// Schema is the JSON Schema identifier for the catalog artifact.
	Schema string `json:"$schema"`
	// Version is the catalog schema version.
	Version string `json:"version"`
	// ModelVersion is the version of the behavior model the traits came from.
	ModelVersion string `json:"modelVersion"`
	// Generated is always true for the embedded artifact.
	Generated bool `json:"generated"`
	// Operations are sorted by ID.
	Operations []*Operation `json:"operations"`
}

// Operation is one API operation with everything a tool catalog needs to list,
// describe, and dispatch it.
type Operation struct {
	// ID is the SDK operationId, e.g. "CreateCard".
	ID string `json:"operationId"`
	// Tag is the operation's single Smithy tag — its domain, e.g. "Cards".
	Tag string `json:"tag"`
	// Method is the upper-case HTTP method, e.g. "POST".
	Method string `json:"method"`
	// Path is the API path template, e.g. "/{accountId}/cards.json".
	Path string `json:"path"`
	// Doc is the operation's OpenAPI description, when the spec has one.
	Doc string `json:"doc,omitempty"`
	// ReadOnly reports that the operation does not mutate server state.
	ReadOnly bool `json:"readonly"`
	// Idempotent is the model's @idempotent trait: a write that has the same
	// effect repeated as performed once. Reads carry ReadOnly instead and
	// leave it false, as basecamp-sdk's catalog does; a read is trivially
	// idempotent, so a consumer computing MCP's idempotentHint, which applies
	// only when readOnlyHint is false, needs nothing more.
	Idempotent bool `json:"idempotent"`
	// Destructive reports whether the operation can remove a record, an
	// attachment or someone's access with no way back (@fizzyDestructive).
	// Never nil here.
	Destructive *bool `json:"destructive,omitempty"`
	// OpenWorld reports whether the operation can reach outside the Fizzy
	// account by creating or changing a destination account content will be
	// sent to (@fizzyOpenWorld; see the package doc).
	// Never nil here.
	OpenWorld *bool `json:"openWorld,omitempty"`
	// UntrustedContent reports whether the response can carry text written by
	// someone other than the caller (@fizzyUntrustedContent). Never nil here.
	UntrustedContent *bool `json:"untrustedContent,omitempty"`
	// Retry is the operation's declared retry policy.
	Retry *Retry `json:"retry,omitempty"`
	// Pagination describes how a list operation pages; nil when not paginated.
	Pagination *Pagination `json:"pagination,omitempty"`
	// Params are the path and query parameters, with schema $refs inlined.
	Params []Param `json:"params,omitempty"`
	// Body is the request-body JSON schema with $refs inlined, present only for
	// application/json bodies. Nil for a bodyless operation or a non-JSON body
	// (see BodyMediaType). It is the flat body the SDK's own clients send,
	// with no Rails wrapper key around it.
	Body map[string]any `json:"body,omitempty"`
	// BodyMediaType names the sole request-body media type when it is not
	// application/json. Empty for JSON or bodyless operations.
	BodyMediaType string `json:"bodyMediaType,omitempty"`
	// BodyRequired reports whether the request body itself must be supplied.
	BodyRequired bool `json:"bodyRequired,omitempty"`
}

// Paginated reports whether the operation pages its results.
func (o *Operation) Paginated() bool { return o != nil && o.Pagination != nil }

// IsDestructive reports the operation's destructive trait as a plain bool.
func (o *Operation) IsDestructive() bool {
	return o != nil && o.Destructive != nil && *o.Destructive
}

// IsOpenWorld reports the operation's open-world trait as a plain bool.
func (o *Operation) IsOpenWorld() bool {
	return o != nil && o.OpenWorld != nil && *o.OpenWorld
}

// HasUntrustedContent reports the operation's untrusted-content trait as a
// plain bool.
func (o *Operation) HasUntrustedContent() bool {
	return o != nil && o.UntrustedContent != nil && *o.UntrustedContent
}

// Retry is an operation's declared retry policy, mirroring the behavior model.
type Retry struct {
	Max         int    `json:"max"`
	BaseDelayMs int    `json:"base_delay_ms,omitempty"`
	Backoff     string `json:"backoff,omitempty"`
	RetryOn     []int  `json:"retry_on,omitempty"`
}

// Pagination describes how a list operation pages, in the behavior model's
// own vocabulary.
type Pagination struct {
	// Style is the pagination mechanism: "link" (RFC 5988 Link header).
	Style string `json:"style"`
	// PageParam is the query parameter naming the page.
	PageParam string `json:"page_param,omitempty"`
	// MaxPageSize is the server's page-size cap, when declared.
	MaxPageSize int `json:"max_page_size,omitempty"`
}

// Param is one path or query parameter of an operation, schema inlined.
type Param struct {
	Name        string         `json:"name"`
	In          string         `json:"in"`
	Required    bool           `json:"required,omitempty"`
	Description string         `json:"description,omitempty"`
	Schema      map[string]any `json:"schema,omitempty"`
}

var (
	loaded    *Catalog
	loadOnce  sync.Once
	errLoaded error
)

// Load returns the embedded catalog, parsed once and shared across calls. The
// returned *Catalog is shared; treat it as read-only. Load never fails for the
// embedded artifact in a correctly built module (the catalog-check gate and the
// package tests guarantee it parses), but it returns an error rather than
// panicking so callers can surface a corrupt build cleanly.
func Load() (*Catalog, error) {
	loadOnce.Do(func() {
		loaded, errLoaded = parse(catalogJSON)
	})
	return loaded, errLoaded
}

// parse decodes catalog bytes, rejecting any field the Operation/Catalog types
// do not model so a drifted artifact fails here rather than losing data
// silently.
func parse(data []byte) (*Catalog, error) {
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.DisallowUnknownFields()
	var c Catalog
	if err := dec.Decode(&c); err != nil {
		return nil, fmt.Errorf("catalog: parse embedded catalog.json: %w", err)
	}
	if len(c.Operations) == 0 {
		return nil, fmt.Errorf("catalog: embedded catalog.json has no operations")
	}
	return &c, nil
}

// Operations returns the embedded catalog's operations, sorted by ID. It is a
// convenience over Load for callers that need only the slice.
func Operations() ([]*Operation, error) {
	c, err := Load()
	if err != nil {
		return nil, err
	}
	return c.Operations, nil
}

// Operation returns the operation with the given operationId.
func (c *Catalog) Operation(id string) (*Operation, bool) {
	for _, op := range c.Operations {
		if op.ID == id {
			return op, true
		}
	}
	return nil, false
}

// ByTag groups the catalog's operations by tag, each group sorted by ID (the
// order they already hold in Operations).
func (c *Catalog) ByTag() map[string][]*Operation {
	out := make(map[string][]*Operation)
	for _, op := range c.Operations {
		out[op.Tag] = append(out[op.Tag], op)
	}
	return out
}
