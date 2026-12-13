# Fizzy SDK -- Agent Instructions

Multi-language client for the Fizzy API (Go, TypeScript, Ruby, Swift, Kotlin, Rust),
generated from the Smithy spec in `spec/`.

## Hard Rules

1. **Never hand-write API methods.** All operations are generated from the Smithy spec.
   One sanctioned composite: each SDK's one-call upload (`uploads.upload`, README
   "Uploads") calls the generated `CreateDirectUpload`, then PUTs the bytes to the
   `direct_upload.url` it answered. That PUT is a storage hop, not an API request: it
   constructs no path and goes through no executor. Its behaviour is pinned by
   `conformance/tests/uploads.json`.
2. **Never construct URL paths manually.** Use the generated route table -- no
   `fmt.Sprintf` or template literals for paths.
3. **Every new operation needs tests.** Unit tests per language + conformance tests.
   The same applies when an existing operation's *behavior* changes -- never ship a
   behavioral change with language unit tests alone.
4. **Run `make check` before committing.**

Never edit `openapi.json` by hand; it is generated from Smithy and the drift checks in
`make check` will fail when it disagrees with the spec.

## Pipeline

```
spec/fizzy.smithy -> openapi.json -> behavior-model.json -> per-language generators
                                                         -> go/pkg/fizzy/catalog/catalog.json
```

Every operation declares its effects in Smithy: `@fizzyDestructive` and `@fizzyOpenWorld`
on every write, `@fizzyUntrustedContent` on every operation (`spec/fizzy-traits.smithy`
says what each means). `smithy validate` refuses an operation missing one, and
`make behavior-traits-test` proves the validators fire. `make smithy-build` carries them
into `behavior-model.json` and the embedded Go catalog; `make catalog-check` fails on a
stale catalog.

## Development Workflow

1. Check the upstream sources below -- the spec is downstream of them
2. Edit the Smithy spec in `spec/`
3. `make smithy-build` to regenerate OpenAPI
4. Regenerate **every** language, not just the one you were working in.
   `make smithy-build` rewrites the shared `openapi.json`, so all six generated
   service layers go stale at once, and `make check` runs a drift check for each of
   them. This repo has no aggregate `generate-services` target, so name them
   individually:

   ```bash
   make go-generate-services
   make ts-generate-services
   make rb-generate-services
   make kt-generate-services
   make swift-generate
   make rs-generate-services
   ```

   Rust's generator (`rust/generator`) emits types, the route table and the services
   into `rust/fizzy-sdk/src/generated/`; naming overrides live in
   `rust/generator/names.toml`, and `make rs-check-drift` is the generator's own
   `--check` plus the operationId census.
5. Add or update tests
6. `make check`

## Upstream Reference Sources

The SDK pipeline starts from Smithy, but Smithy is kept aligned with upstream Fizzy.
When syncing the spec, treat these as primary:

- **API docs** — [`docs/api/README.md`](https://github.com/basecamp/fizzy/blob/main/docs/api/README.md)
- **API section docs** — [`docs/api/sections/`](https://github.com/basecamp/fizzy/tree/main/docs/api/sections)
- **Routes** — [`config/routes.rb`](https://github.com/basecamp/fizzy/blob/main/config/routes.rb)
- **Controllers** — [`app/controllers/`](https://github.com/basecamp/fizzy/tree/main/app/controllers)
- **Views / JSON rendering** — [`app/views/`](https://github.com/basecamp/fizzy/tree/main/app/views)
- **Relevant models** — [`app/models/`](https://github.com/basecamp/fizzy/tree/main/app/models)

## Auth Model

Fizzy uses **two auth strategies, and no OAuth**:

- **BearerAuth** — `Authorization: Bearer <token>` for CLI/API access tokens
- **CookieAuth** — `Cookie: session_token=<value>` for session-based auth (mobile/web)

**MagicLinkFlow** orchestrates passwordless login: `CreateSession` → `RedeemMagicLink`.

## API Surface

`spec/fizzy.smithy` is the inventory. Read it, or `grep -c '^operation ' spec/fizzy.smithy`
for the count -- do not keep a second copy of the operation list here.

## URL Resolution

Every SDK resolves a Fizzy URL to the read it addresses (`spec/url-resolution.md`).
The paths come from `@fizzyResourceRoute` traits on the read operations:
`make resource-routes` emits `spec/resource-routes.json` and each SDK's table
(one emitter per language in `scripts/resource_routes/`), and `make resource-routes-check`,
part of `make check`, fails on a stale table, a broken invariant or a path without
evidence. Every SDK's tests run `conformance/vectors/url-resolution.json`. A new
route needs its routes.rb draw and controller in `spec/resource-route-evidence.yml`;
re-read the evidence at a sync with `make url-resolution-upstream-check FIZZY_REPO_PATH=...`.
