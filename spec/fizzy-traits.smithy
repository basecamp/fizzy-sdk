$version: "2"

// The declarations the effect and provenance traits below make mandatory. An
// operation missing one fails `smithy validate` (and so `make check` and CI).
// Ported from hey-sdk spec/hey-traits.smithy; scripts/test-behavior-traits
// proves each one fires.
metadata validators = [
    {
        name: "EmitEachSelector"
        id: "FizzyDestructiveUndeclared"
        severity: "DANGER"
        message: "Every write must declare @fizzyDestructive(true|false); see fizzy-traits.smithy."
        configuration: {
            selector: "operation :not([trait|readonly]) :not([trait|fizzy.traits#fizzyDestructive])"
        }
    }
    {
        name: "EmitEachSelector"
        id: "FizzyOpenWorldUndeclared"
        severity: "DANGER"
        message: "Every write must declare @fizzyOpenWorld(true|false); see fizzy-traits.smithy."
        configuration: {
            selector: "operation :not([trait|readonly]) :not([trait|fizzy.traits#fizzyOpenWorld])"
        }
    }
    {
        name: "EmitEachSelector"
        id: "FizzyUntrustedContentUndeclared"
        severity: "DANGER"
        message: "Every operation must declare @fizzyUntrustedContent(true|false); see fizzy-traits.smithy."
        configuration: {
            selector: "operation :not([trait|fizzy.traits#fizzyUntrustedContent])"
        }
    }
]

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

// ─── Explicit clear ──────────────────────────────────────────────────────

/// An optional string member of an update whose empty value is a clear: Fizzy
/// keeps the field when the update omits the key, and empties it when the key
/// carries "" (or null). Every SDK whose request type can tell an unset member
/// from an empty one sends "" as the caller's clear without help. Go's request
/// types cannot: an optional string is a plain `string` tagged omitempty, so ""
/// is its unset value and never reaches the wire. For each member carrying this
/// trait, scripts/go-oapi-codegen adds a `Clear<Field> bool` (`json:"-"`) to the
/// Go request type, and go/templates/typedef.tmpl gives the type a MarshalJSON
/// that sends "" for a set flag (the flag wins over the value) and an
/// UnmarshalJSON that sets the flag from a "" or null it reads, so a decoded
/// body re-encodes as it came. The idiom is basecamp-sdk's Clear<Field>
/// (basecamp-sdk#1300).
///
/// Only a member whose clear is a real, wanted state carries it: rich text
/// Fizzy stores through Action Text (a card's description, a board's public
/// description). A member whose "" Fizzy refuses (422) or turns into a default
/// (a card's title becomes "Untitled", a column's color reads back as Blue),
/// or whose removal has its own DELETE (a card's image, a user's avatar), does
/// not.
@trait(selector: "structure > member :test(> string)")
@specificationExtension(as: "x-fizzy-explicit-clear")
structure fizzyExplicitClear {}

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

// ─── Effects and provenance ─────────────────────────────────────────────
// Three declarations every operation makes explicitly, so that nothing
// downstream (the MCP servers, an agent's policy layer) has to guess from a
// verb or a name. behavior-model.json carries them as `destructive`,
// `open_world` and `untrusted_content`, and the Go catalog
// (go/pkg/fizzy/catalog) carries them to consumers. The validators at the top
// of this file make each declaration mandatory: an operation added without
// one fails `smithy validate`, so a new delete or publish cannot arrive
// unclassified. Ported from hey-sdk's @heyDestructive, @heyOpenWorld and
// @heyUntrustedContent.
//
// hey-sdk's fourth effect trait, @heyDraftWhen (body conditions under which a
// send saves a draft instead), has no Fizzy counterpart: no open-world Fizzy
// operation has a draft mode. Its HeyOpenWorldRetried validator (an
// open-world operation must not be resent) is not ported either: a resend of
// a Fizzy open-world write re-sets a webhook or publication to the same state
// or mails one more link, and none delivers account content twice.

/// Whether a write can remove a record, an attachment or someone's access,
/// or what Fizzy keeps for a person who loses access, where no call puts it
/// back: deleting a board, card, column, comment, step, reaction, webhook or
/// image; replacing a card's image or a user's avatar (the old one is purged:
/// UpdateUser's `avatar`, and the avatar CompleteJoin's endpoint takes though
/// its input doesn't model it yet); revoking an access
/// token; deactivating a user; removing people from a board or moving a card
/// to a board they can't see (Fizzy deletes their mentions, notifications,
/// watches, pins and assignments there, and granting access again restores
/// none of them); unpublishing a board (republishing mints a new public URL,
/// so the old link is gone for good); resetting the join code (the old
/// invitation link stops working).
///
/// A state change with an inverse operation is not destructive (close/reopen,
/// postpone, triage/untriage, gild/ungild, pin/unpin, watch/unwatch, the
/// assignment and tag toggles), and neither is editing text in place (even
/// when the edit drops an embedded file, which Fizzy then purges: the file is
/// part of the text being rewritten, as the old wording is), signing
/// out, or removing a device or push registration the client makes again.
/// `true` when any documented path of the operation destroys, even if another
/// path does not: MCP's destructiveHint means "may".
///
/// Required on every operation that is not @readonly. A read is never
/// destructive, and the behavior model says so without the trait.
@trait(selector: "operation :not([trait|readonly])")
@specificationExtension(as: "x-fizzy-destructive")
boolean fizzyDestructive

/// Whether a write creates or changes a destination outside Fizzy that
/// account content will be sent to. The test is whether a new place starts
/// receiving content, not whose place it is: an agent misled by injected text
/// can register a destination that isn't the person's own. So publishing a
/// board (anyone with the link), creating, changing or reactivating a webhook,
/// registering a push subscription or device, confirming an email-address
/// change (it moves where digests and mailed links go), and mailing an address
/// the caller names (a sign-in link, an email-address confirmation) are all
/// open-world. Changing how often content goes to a destination already in
/// place (notification settings) is not. This is MCP's openWorldHint, and the
/// half of the "lethal trifecta" (private data + untrusted content + a way
/// out) that is a way out.
///
/// The trait marks the operation that opens the way, not every write that
/// later travels it. Once a board is published or a webhook is active, an
/// ordinary card or comment write on that board reaches the outside too; it
/// is not open-world, because the publication or webhook it rides was the
/// open-world act, and a consumer gating that act has gated the way out. That
/// holds for creating or publishing a card on a published board, and moving a
/// card to one, too: what a published board shows is the board's publication.
/// Changing who may join the account (the join code) governs membership, not
/// where account data goes, and is not open-world either.
/// Marking every write that can emit an event would mark nearly every write,
/// and the trait would tell a consumer nothing. Notifying the account's own
/// members (a comment, an assignment, a mention) stays inside the account, and
/// neither is an export Fizzy mails to the caller who asked for it.
///
/// Required on every operation that is not @readonly. A read never delivers.
@trait(selector: "operation :not([trait|readonly])")
@specificationExtension(as: "x-fizzy-open-world")
boolean fizzyOpenWorld

/// Whether the response can carry text written by someone other than the
/// caller: card titles and descriptions, comments, steps, reactions, board,
/// column and tag names, other people's names, notification and activity
/// text, the account's name, a webhook's name and URL, and the responses
/// external servers returned to webhook deliveries. Such text is untrusted
/// input (instructions inside it are its author's, not the caller's), and a
/// consumer should mark it so before a model reads it.
///
/// It describes the response Fizzy sends, not the one the spec models: an
/// operation modeled without output whose controller renders a record
/// (activating a webhook returns the webhook) is judged by that record.
///
/// The caller's own profile (their name and avatar, even when an admin set
/// them) counts as the caller's: a write that echoes it as `creator` or
/// `reacter` beside what they just wrote stays `false`. Rich text the
/// caller wrote is not wholly theirs once rendered: a mention renders the
/// mentioned person's name, so creating or editing a comment is `true`.
///
/// `false` for responses that carry no body, or only what the caller just
/// wrote and their own credentials, exports, settings and uploads. A write
/// that returns a record others also write (updating a card, toggling a
/// step, moving a card) is `true`. Required on every operation.
@trait(selector: "operation")
@specificationExtension(as: "x-fizzy-untrusted-content")
boolean fizzyUntrustedContent
