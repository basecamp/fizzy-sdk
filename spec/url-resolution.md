# URL Resolution

Fizzy URLs reach apps and tools they were not asked for: a pasted card link, a
notification's target, a `url` in a response, a link in an email. Each tool
has matched them with hand-written patterns (strip the query, take the last
segment, guess the type). The resolver answers one question, **which modeled
read does this URL address?**, offline and without guessing: either a typed
resource reference (the kind, the read's ids, and the generated operation) or a
typed reason it addresses nothing the SDK can read.

This is the Fizzy port of basecamp-sdk's SPEC §25 (URL Resolution, merged in
basecamp/basecamp-sdk#1207). The algorithm and the result are the same; the
places Fizzy differs from Basecamp are listed under [Departures from
Basecamp](#departures-from-basecamp).

A `Resource` result is the *modeled address* the URL spells, not a promise
about what Fizzy will serve there. The record may have been moved, deleted or
never existed, or the caller may not be able to see it; the generated read is
what finds out. A resolved URL is never sent: the caller reads the resource
through the named generated operation with the ids the resolver returns.

## Model

The routing knowledge lives in the spec, once. A read a URL can address carries
`@fizzyResourceRoute(kind, paths)` (`spec/fizzy-traits.smithy`, projected as
`x-fizzy-resource-route`):

- `kind` names the resource (`Card`, `Comment`). Kinds are unique: one kind,
  one read operation.
- The operation's own `@http` URI, with the account segment and `.json`
  removed, always addresses it. `paths` lists further paths that do, relative
  to the account segment, in `@http` label syntax. Every one of the
  operation's labels (other than `accountId`) appears in every path, so a match
  always yields everything the read needs. No read needs one today.

A label is one of two types, read from the operation's OpenAPI parameter:

- **integer**: ASCII digits with no leading zero, from 1 to the largest value
  the operation's parameter holds: 2^31 − 1 for an `int32`, 2^63 − 1 for an
  `int64` (`cardNumber`), 2^53 − 1 otherwise. A larger number is
  `Unrecognized`, never rounded. TypeScript reads to 2^53 − 1 at most
  (`Number.MAX_SAFE_INTEGER`), since a JavaScript number holds no larger
  integer exactly and its generated methods take a card number as a `number`:
  past that it answers `Unrecognized`, where the other SDKs read the whole
  `int64` range. The vectors mark those cases with `expect_typescript`.
- **id**: a Fizzy record id, exactly 25 characters of `[0-9a-z]`. Fizzy's
  ids are UUIDv7s written in base 36 and padded to 25
  (`lib/rails_ext/active_record_uuid_type.rb`, `BASE36_LENGTH`), and that is
  the only spelling it writes. Fizzy *reads* any base-36 string, but a looser
  grammar would resolve its own action pages as records: `boards/new` as a
  Board, `boards/{id}/columns/closed` as a Column, `users/joins` as a User.
  No word in `config/routes.rb` is 25 characters long.

`scripts/generate-resource-routes` (`make resource-routes`, part of
regenerating after a spec change) derives `spec/resource-routes.json` from
`openapi.json`: every kind, its operation, its labels in `@http` order with
their types and bounds, and its paths, plus the origin families below. That
file is the roster; this document does not restate it. The same script emits it
as source for each SDK, through one emitter per language in
`scripts/resource_routes/`, so no SDK reads JSON at runtime. The matching
algorithm below is the only hand-written part.

`scripts/check-resource-routes.rb` (`make resource-routes-check`, in `make
check`) holds the invariants:

- every output matches regeneration from `openapi.json`;
- every trait sits on a GET with no request body whose only required inputs
  are its path labels; kinds are unique; every path's labels are exactly the
  operation's labels, in the operation's order;
- no two paths, of one kind or two, can match the same URL path under the rules
  below, so match order never matters;
- every path is in `spec/resource-route-evidence.yml` with the
  `config/routes.rb` draw that routes it and the controller whose `show`
  answers it, and that file's revision is the pin `spec/api-provenance.json`
  holds. `make url-resolution-upstream-check FIZZY_REPO_PATH=...` re-reads every
  draw and controller at that revision (CI has no Fizzy checkout).

## Result

```
UNION ResolvedUrl
  Resource(kind, operation, account_id, params, anchor?)
      kind        : ResourceKind    -- generated closed enum, one value per kind
      operation   : String          -- the operation id, e.g. "GetCard"
      account_id  : String          -- decimal, no leading zeros, as Fizzy writes the slug
      params      : ordered (label → Int | Id)  -- the operation's labels other than
                                                -- accountId, in @http order
      anchor      : Id?             -- a comment id from "#comment_<id>"
  OtherAccount(account_id)          -- an address in an account other than this client's
  Unrecognized(account_id?)         -- this client's Fizzy, but no modeled read
  Foreign                           -- not one of this client's Fizzy origins
  Invalid                           -- not a URL the resolver will read (step 1)
END
```

`params` keeps the operation's label names (`cardNumber`, `commentId`) so a
caller passes them straight to the generated method. An `Int` is held in the
type the SDK's generated read takes for it; an `Id` is a string.

`anchor` is the comment a card page was opened scrolled to. Fizzy writes a
comment's link from an activity, a mention or a notification as its card's page
with `#comment_<id>` (`config/routes.rb` `resolve "Comment"`, which sets
`anchor: dom_id(comment)`; `app/views/activities/_activity.json.jbuilder`).
Nothing checks that the comment exists or belongs to the card: it is a focus id,
and the result still names the page's read. A caller that wants the comment
reads it with `GetComment(cardNumber, anchor)`. Any other fragment is ignored,
not refused.

## Resolution Algorithm

```
FUNCTION resolveUrl(url, origins?) → ResolvedUrl
  0. accepted ← acceptedOrigins(config.base_url, origins), which may throw for a
     bad `origins` before url is read at all.
  1. Read the string as written; no URL parser repairs or decodes it.
     a. If it holds a character at or below U+0020, U+007F, a non-ASCII
        character, or a `\` → Invalid.
     b. It must begin with `https://` or `http://` (scheme in any case).
        Split the rest at the first `/`, `?` or `#`: before is the authority,
        after is the remainder. The authority is a host, optionally `:` and a
        port: the host one or more dot-separated labels of ASCII letters, digits
        and `-` (no label empty, none starting or ending with `-`), the port 1 to
        5 ASCII digits from 1 to 65535. Anything else (empty, `@`, `%`, `[`,
        a second `:`) → Invalid.
     c. Split the remainder at the first `#` (fragment after it), then at the
        first `?` (query after it, ignored). What is left is the path, which is
        empty or starts with `/`. Any `%` in the path not followed by two hex
        digits → Invalid.
  2. origin ← (lowercased scheme, lowercased host, port or the scheme's default).
     If origin is not in accepted → Foreign.
  3. If the path is empty or `/` → Unrecognized(⊥). Drop one trailing `/`.
     Split on `/` after the leading one. If any segment is empty, is `.` or `..`
     in any letter case or percent-encoding, or contains `%2F` or `%5C` in
     either case → Invalid.
  4. The first segment is the account slug, as Fizzy's `AccountSlug` reads it:
     one or more ASCII digits, the whole segment. If it is not → Unrecognized(⊥).
     If its decimal value is zero → Unrecognized(⊥). account_id ← that value
     written in decimal with no leading zeros (`AccountSlug.encode` is
     `to_s`: `0001234` is `1234`). If its value ≠ config.account_id's,
     compared as decimal values → OtherAccount(account_id).
  5. If the last segment ends in `.json`, remove that once.
  6. Match the remaining segments against every path in the table:
     - a literal segment matches itself exactly, letter case included;
     - `{label}` matches a whole segment holding a value of the label's type
       (Model, above).
     No path matches → Unrecognized(account_id). The table is unambiguous, so at
     most one does.
  7. anchor ← the id when the fragment is exactly `comment_` followed by an id
     (25 characters of `[0-9a-z]`); otherwise absent.
  8. → Resource(kind, operation, account_id, params, anchor).
END

FUNCTION acceptedOrigins(base_url, origins?) → Set<Origin>
  1. S ← { origin(base_url) }.
  2. For each origin family in spec/resource-routes.json that contains origin(base_url)
     exactly (scheme, host and port), add every origin of the family.
  3. For each of the caller's `origins`: it must be exactly a scheme, `://` and an
     authority as in step 1b, with no path (a lone trailing `/` is allowed),
     and be HTTPS unless its host is localhost by the rule the SDK already
     applies to its base URL (`localhost`, a `.localhost` name, `127.0.0.1`);
     add it. An origin that fails → ⊥ the SDK's usage error before anything is
     resolved: `origins` is the program's own configuration, not data.
  4. → S
END
```

The query is ignored: web links carry filters and view parameters, and no
address in the table is chosen by one (`cards?tag_ids[]=…` is the card list,
which is `Unrecognized` with or without its query).

The host grammar of step 1b admits names and dotted IPv4 literals; an IPv6
literal (`http://[::1]:3000`) is `Invalid`, so a client configured on one
resolves nothing. A config.account_id that is not a decimal number equals no
slug, so for such a client every account path is `OtherAccount`.

The one origin family is hosted Fizzy (`spec/resource-route-origins.json`,
which records the evidence for each origin): `https://app.fizzy.do`, where
Fizzy writes every URL, and `https://fizzy.do`, the marketing site, which was
the SDKs' default base URL before it became `https://app.fizzy.do`: a client
still configured with it accepts the URLs `app.fizzy.do` writes.
A self-hosted Fizzy is its base URL's origin alone, and a development or
staging host comes in through `origins`.

**Why results, not errors.** A URL handed to the resolver is data from outside
the program, and "not ours" is an ordinary answer, so every outcome is a
value; only a malformed `origins` argument throws. The resolver sends nothing,
reads nothing and calls no hook.

**Why other accounts are not resolved.** A multi-account tool routes a URL for
account B to B's client. `OtherAccount` gives it B's id to do that; resolving
the resource against A's client would invite reading it with A's credential.

**Why the table, not the URL's shape.** A path such as `/123/cards/42` looks
self-describing, and hand-written matchers read it that way: take the last
segment, guess the type from the one before it. That is right until it is not:
`cards/42#comment_…` is the card scrolled to a comment, `cards/42/reactions`
is a list, `boards/new` is a form, and every guess is wrong in silence. The
table names exactly the paths Fizzy serves for each read, and anything else is
`Unrecognized`.

**Not addressed, on purpose**, each `Unrecognized` (a caller opens it in a
web view):

- collection and filter pages (`cards`, `boards/{id}/columns/{id}/cards`,
  `cards/{n}/comments`, `cards/{n}/reactions`), and the stream, not-now and
  closed pseudo-columns, whose reads list cards;
- reads with no id: `account/settings`, `account/join_code`,
  `notifications/settings`, and every untenanted page (`my/…`, `session`);
- pages no read answers: `notifications/{id}` (it redirects to its target),
  a single reaction, `users/{id}/avatar`, `join/{code}`, a public board
  (`public/boards/{key}`, read by publication key, not by any operation here);
- `edit`, `new` and every other action page;
- the legacy redirects `collections/{id}` and
  `collections/{id}/cards/{number}`, which Fizzy still answers with a redirect
  to the board or card. They are left out as basecamp-sdk leaves out its legacy
  spellings: no current page writes them.

A kind is added by adding the trait to its read and regenerating.

## Surface

Resolution needs the configured base URL and an account id, so it sits beside
the services: on the account-scoped client where an SDK has one, and on the
client with the account as an argument in Ruby, whose services take
`account_id:` on every call. It is pure and synchronous. A malformed caller
origin is the SDK's usage error; every URL, however malformed, is a value.

| SDK | Call | Result | Kind and params |
|-----|------|--------|-----------------|
| Go | `account.ResolveURL(rawURL, fizzy.WithOrigins(...)) (ResolvedURL, error)` | struct: `Outcome` (`ResolvedResource`, `ResolvedOtherAccount`, `ResolvedUnrecognized`, `ResolvedForeign`, `ResolvedInvalid`), `AccountID`, `Resource *ResourceRef` (`Kind`, `Operation`, `Params`, `Anchor`) | `type ResourceKind string` constants; params `{Name, Value string}`, as the services take them |
| TypeScript | `account.resolveUrl(url, { origins? })` | union on `outcome`: `resource` (`accountId`, `kind`, `operation`, `params`, `anchor?`), `other_account`, `unrecognized`, `foreign`, `invalid` | `ResourceKind` string literals; `params` a tuple of `{ name, value }` typed per kind (`number` card numbers, `string` ids) |
| Ruby | `client.resolve_url(url, account_id:, origins: nil)` | frozen `Fizzy::ResolvedUrl`: `outcome` symbol, `account_id`, `resource` (`Fizzy::ResourceRef`: `kind`, `operation`, `params`, `anchor`) | snake_case symbols (`:card`); `params` a hash keyed by the generated method's keywords, so it splats into it |
| Kotlin | `account.resolveUrl(url, origins = emptyList())` | `sealed interface ResolvedUrl`: `Resource`, `OtherAccount`, `Unrecognized`, `Foreign`, `Invalid` | `enum class ResourceKind`; `ResourceParam.Integer` (`Long`) or `ResourceParam.Id` |
| Swift | `client.forAccount(id).resolveURL(_:origins:) throws` | `enum ResolvedURL`: `.resource(ResourceRef)`, `.otherAccount`, `.unrecognized`, `.foreign`, `.invalid` | `enum ResourceKind: String`; `ResourceParam.Value` `.int` or `.id` |
| Rust | `account.resolve_url(url, &[origins]) -> Result<ResolvedUrl, fizzy_sdk::Error>` | `enum ResolvedUrl`: `Resource(ResourceRef)`, `OtherAccount`, `Unrecognized`, `Foreign`, `Invalid` | `#[non_exhaustive] enum ResourceKind`; `ParamValue::Int32`, `Int64` or `Id`, typed as the generated method takes it (a card number is `Int64`) |

The root README shows each call reading what it found.

## Classification

Infrastructure: it calls no operation, builds no request path and sends nothing.
It reads a route table the generators emit from the spec.

## Earlier Route Matchers

Go's `URLRoutes`/`URLRouteByOperation` (`go/pkg/fizzy/url_routes.go`, over
`url-routes.json`) and Rust's `url.rs` recognize the path shape of any
modeled operation, for any method, and check no origin or account. They stay,
unchanged, for the callers that use them to name an operation from a path; they
are not resolvers in this document's sense, and new code resolving a URL from
outside uses `resolveUrl`.

## Conformance

`conformance/vectors/url-resolution.json` holds the cases, each with its
expected outcome written out by hand, and every SDK's unit tests run all of
them:

- every distinct `url`-family value in Fizzy's API documentation
  (`docs/api/`) at the pin, verbatim (their ids are the docs' own synthetic
  ones), each with its outcome written by hand. `make
  url-resolution-upstream-check` fails on a documented URL with no vector and
  on a `docs` vector the documentation no longer has, so a new shape in the
  documentation is a new decision, not a silent pass;
- every path in the table, with and without `.json` (these restate the table,
  so they hold each SDK's emitted copy and matcher to it);
- each origin of the production family, a caller-supplied development origin,
  invalid `origins` entries, and foreign hosts (`app.fizzy.do.evil.example`,
  `app.fizzy.do@evil.example`, a percent-encoded host, a production host on a
  non-default port);
- another account, a zero-padded slug, a non-numeric first segment, the account
  root, an untenanted path;
- every step-1 and step-3 refusal, one and two trailing slashes, a query, an
  unknown fragment, the comment anchor, integer bounds and leading zeros, and
  ids one character short and long, in upper case, and spelled as Fizzy's own
  action pages.

## Departures from Basecamp

- **Ids are strings.** Basecamp's labels are integers (and one date); Fizzy's
  records are base-36 UUIDs, and only a card is addressed by an integer, its
  number (`Card#to_param`, `find_by!(number:)`). The `id` label type and its
  25-character grammar are new.
- **The account slug is unpadded.** bc3 reads a slug only as seven or more
  digits and writes it padded to seven; Fizzy's `AccountSlug` reads any digit
  run (`/(\d+)/`) and writes `to_s`. So any nonzero digit run is a slug, and
  `account_id` has no leading zeros.
- **No bucket.** Fizzy has no project segment, so there is no `bucket_id` and
  no reserved label, and no `@`-joined segment or date label.
- **The anchor is a comment.** bc3 writes `#__recording_<id>`, of unknown
  kind; Fizzy writes `#comment_<id>`, so the anchor is known to be a comment
  id, though still unverified.
- **One origin per deployment.** Fizzy serves its pages and its API on one
  origin, so the family holds no API/app pair; it holds the SDK's default and
  the host Fizzy writes.

## Status

Every SDK implements this document: Go, TypeScript, Ruby, Kotlin, Swift and
Rust.
