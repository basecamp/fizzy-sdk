$version: "2"

namespace fizzy.traits

use smithy.openapi#specificationExtension

// ─── Retry ───────────────────────────────────────────────────────────────
// Per-operation retry configuration. Applied via @fizzyRetry on each
// operation in the Smithy model; emitted as x-fizzy-retry in OpenAPI.

@trait(selector: "operation")
@specificationExtension(as: "x-fizzy-retry")
structure fizzyRetry {
    @required
    maxAttempts: Integer

    baseDelayMs: Integer

    backoff: String

    retryOn: RetryStatusCodes
}

list RetryStatusCodes {
    member: Integer
}

// ─── Pagination ──────────────────────────────────────────────────────────
// Link-header pagination. Fizzy uses `rel="next"` with `?page=N`.
// No X-Total-Count header (unlike Basecamp).

@trait(selector: "operation")
@specificationExtension(as: "x-fizzy-pagination")
structure fizzyPagination {
    @required
    style: String

    @required
    pageParam: String

    maxPageSize: Integer
}

// ─── No-content success ─────────────────────────────────────────────────
/// The operation may also succeed with 204 No Content and no body, in place of
/// its declared output. Smithy names one success code per operation, so this
/// carries the second: generators make the operation's result optional, present
/// on a 200 and absent (nil, null, None, undefined) on a 204. `when` says in
/// which case the server answers 204, for the generated docs.

@trait(selector: "operation")
@specificationExtension(as: "x-fizzy-no-content-success")
structure fizzyNoContentSuccess {
    @required
    when: String
}

// ─── Idempotency ─────────────────────────────────────────────────────────
// Marks operations as naturally idempotent (same input → same state).
// Used by generators to decide retry behavior.

@trait(selector: "operation")
@specificationExtension(as: "x-fizzy-idempotent")
structure fizzyIdempotent {
    natural: Boolean
}

// ─── Sensitive ───────────────────────────────────────────────────────────
// Applied to structure members containing PII or credentials. Generators use
// this to redact values in logs and hook payloads.

@trait(selector: "structure > member")
@specificationExtension(as: "x-fizzy-sensitive")
structure fizzySensitive {
    @required
    category: String

    redact: Boolean

    /// A value whose holder can act with it: a token, a code, a secret. Every
    /// SDK's rendering of its own model and request types (Go's fmt and slog,
    /// Kotlin's toString, Swift's description and Mirror, Rust's Debug) prints
    /// such a member as [REDACTED]; its value, wire encoding and equality are
    /// unchanged. Independent of category: a push token is pii and bearer.
    /// basecamp-sdk SPEC §9 "Bearer members" (basecamp-sdk#1234).
    bearer: Boolean
}

// ─── Resource route ──────────────────────────────────────────────────────
/// A read a Fizzy URL can address (spec/url-resolution.md). `kind` names the
/// resource, one kind per read. The operation's own @http path (account segment
/// and .json removed) always addresses it; `paths` lists further paths that
/// do, relative to the account segment, in @http label syntax. Every one of the
/// operation's path labels appears in every path.
///
/// scripts/generate-resource-routes derives spec/resource-routes.json and each
/// SDK's copy from the projected x-fizzy-resource-route extension;
/// scripts/check-resource-routes.rb holds the table's invariants.
@trait(selector: "operation")
@specificationExtension(as: "x-fizzy-resource-route")
structure fizzyResourceRoute {
    @required
    kind: String

    paths: ResourceRoutePaths
}

list ResourceRoutePaths {
    member: String
}

// ─── Wire format ─────────────────────────────────────────────────────────
/// The format a string carries on the wire, for the strings Smithy has no shape
/// for. The mapper (spec/smithy-bare-arrays WireFormatSchemaMapper) projects it
/// onto the OpenAPI schema of every member that targets the string:
///
/// "date"              -> `format: date` (RFC 3339 full-date, `2026-12-03`).
/// "date-time"         -> `format: date-time` (RFC 3339 date-time; Fizzy sends
///                        milliseconds and `Z`).
/// "date-or-date-time" -> no `format`, and `x-fizzy-date-or-date-time: true`:
///                        a value that is a bare date for some records and a
///                        timestamp for others. A `oneOf` of the two formats
///                        cannot say that, because `format` is an annotation
///                        and a date string satisfies both branches.
///
/// Fizzy renders only instants today, so only "date-time" has members; the
/// generators refuse the other two until a member needs them.
///
/// Smithy's own `timestamp` shape is not used for "date-time": it has no
/// date-only twin and no either-or form, and one trait read in one place keeps
/// the three formats from being projected three different ways.
@trait(selector: "string")
enum wireFormat {
    DATE = "date"
    DATE_TIME = "date-time"
    DATE_OR_DATE_TIME = "date-or-date-time"
}
