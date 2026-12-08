#!/usr/bin/env bash
set -euo pipefail

# Check Swift service drift against OpenAPI, and that the committed generated
# Swift is current.
#
# 1. Every OpenAPI operationId has a generated Swift operation, and no more.
# 2. Regenerating into a temp directory reproduces swift/Sources/Fizzy/Generated
#    and the target table in swift/Package.swift (TargetPlan.swift writes it).
#    Non-mutating: the committed tree is never touched.
# 3. The manifest's products, as SwiftPM evaluates them: no FizzyShared*
#    target is published, and the core, a service, and the umbrella are.
#
# Exit codes: 0 no drift, 1 drift, 2 swift toolchain not available.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
OPENAPI="$ROOT_DIR/openapi.json"
GENERATED_DIR="$ROOT_DIR/swift/Sources/Fizzy/Generated"
SWIFT_SERVICES="$GENERATED_DIR/Services"

if [ ! -f "$OPENAPI" ]; then
  echo "SKIP: openapi.json not found"
  exit 0
fi

if [ ! -d "$SWIFT_SERVICES" ] || ! ls "$SWIFT_SERVICES"/*.swift >/dev/null 2>&1; then
  echo "SKIP: No generated Swift service files found"
  exit 0
fi

# Extract operationIds from OpenAPI using HTTP method allowlist
openapi_ops=$(jq -r '[.paths | to_entries[] | .value | to_entries[] | select(.key | test("^(get|post|put|patch|delete)$")) | .value.operationId | select(. != null)] | .[]' "$OPENAPI" | LC_ALL=C sort -u)

# Extract operation strings from generated Swift service files
swift_ops=$(grep -rohE 'operation: "[^"]*"' "$SWIFT_SERVICES"/*.swift 2>/dev/null | sed 's/operation: "\(.*\)"/\1/' | LC_ALL=C sort -u)

missing=$(comm -23 <(echo "$openapi_ops") <(echo "$swift_ops"))
extra=$(comm -13 <(echo "$openapi_ops") <(echo "$swift_ops"))

if [ -n "$missing" ] || [ -n "$extra" ]; then
  [ -n "$missing" ] && echo "MISSING from Swift:" && echo "$missing" | sed 's/^/  /'
  [ -n "$extra" ] && echo "EXTRA in Swift:" && echo "$extra" | sed 's/^/  /'
  exit 1
fi

if ! command -v swift >/dev/null 2>&1; then
  echo "ERROR: swift is required to regenerate the Swift SDK but was not found" >&2
  exit 2
fi

TMP_OUT="$(mktemp -d "${TMPDIR:-/tmp}/swift-service-drift.XXXXXX")"
trap 'rm -rf "${TMP_OUT:?}"' EXIT

echo "==> Regenerating Swift SDK into a temp directory..."
mkdir -p "$TMP_OUT/Generated" "$TMP_OUT/manifest"
cp "$ROOT_DIR/swift/Package.swift" "$TMP_OUT/manifest/Package.swift"
(cd "$ROOT_DIR/swift" && \
  swift run FizzyGenerator \
    --openapi "$OPENAPI" \
    --behavior "$ROOT_DIR/behavior-model.json" \
    --sources "$ROOT_DIR/swift/Sources/Fizzy" \
    --manifest "$TMP_OUT/manifest/Package.swift" \
    --output "$TMP_OUT/Generated") > /dev/null

echo "==> Diffing against swift/Sources/Fizzy/Generated/ and swift/Package.swift's target table..."
drift=0
diff -rq "$GENERATED_DIR" "$TMP_OUT/Generated" > /dev/null || drift=1
cmp -s "$ROOT_DIR/swift/Package.swift" "$TMP_OUT/manifest/Package.swift" || drift=1
if [ "$drift" -ne 0 ]; then
  echo "ERROR: Generated Swift is out of date. Run 'make swift-generate'"
  diff -rq "$GENERATED_DIR" "$TMP_OUT/Generated" || true
  diff -u "$ROOT_DIR/swift/Package.swift" "$TMP_OUT/manifest/Package.swift" || true
  exit 1
fi

# The products are the contract SwiftPM consumers name, so read them as
# SwiftPM evaluates the manifest, not from the table: a shared-models target's
# name follows the API and must never be published.
echo "==> Checking the manifest's products..."
dump="$(cd "$ROOT_DIR/swift" && swift package --scratch-path "$TMP_OUT/scratch" dump-package)"
published="$(printf '%s' "$dump" | jq -r '.products[].name')"
shared="$(printf '%s\n' "$published" | sed -n '/^FizzyShared/p')"
if [ -n "$shared" ]; then
  echo "ERROR: swift/Package.swift publishes shared-model targets as products:" >&2
  printf '%s\n' "$shared" >&2
  exit 1
fi
for name in FizzySDKCore FizzyBoards FizzyPins FizzySessions Fizzy FizzyExecutorConformance; do
  if ! printf '%s\n' "$published" | grep -qx "$name"; then
    echo "ERROR: swift/Package.swift no longer publishes $name" >&2
    exit 1
  fi
done

echo "No Swift service drift detected."
