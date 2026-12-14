#!/usr/bin/env bash
# assemble-app.sh signs each build so that the next satisfies its designated requirement,
# the check macOS makes before it lets a build keep what an earlier one was allowed. Uses
# this Mac's own signing identity, which sign-app.sh makes in a keychain of its own on first
# use. Exits 77 where HOME has no keychain search list, unless DIPLOMAT_SIGNING_REQUIRED=1.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
PKG="$(cd "$HERE/.." && pwd -P)"
ASSEMBLE="$PKG/install/assemble-app.sh"
ASSETS="$PKG/../../diplomat-core/assets"
SCRATCH="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/diplomat-signing.XXXXXX")" && pwd -P)"
trap 'rm -rf "$SCRATCH"' EXIT

check() {   # $1 = what is proven, the rest = the command that proves it
  local name="$1"; shift
  if "$@"; then echo "  ok    $name"; return; fi
  echo "  FAIL  $name" >&2
  for f in "$SCRATCH"/*.txt; do [ -f "$f" ] && { echo "--- $f" >&2; cat "$f" >&2; }; done
  exit 1
}
requirement() { codesign -d -r- "$1" 2>&1 | sed -n 's/^designated => //p'; }
cdhash() { codesign -dvvv "$1" 2>&1 | sed -n 's/^CDHash=//p'; }

for v in 1 2; do
  printf 'int main(void) { return %d; }\n' "$v" > "$SCRATCH/main$v.c"
  clang -o "$SCRATCH/bin$v" "$SCRATCH/main$v.c"
  mkdir "$SCRATCH/build$v"
done

echo "signing: two builds"
"$ASSEMBLE" "$SCRATCH/bin1" "$ASSETS" /checkout 0123abc "$SCRATCH/build1/Diplomat.app" 2> "$SCRATCH/first.txt"
if grep -q "keeps its ad-hoc" "$SCRATCH/first.txt"; then
  [ "${DIPLOMAT_SIGNING_REQUIRED:-}" = 1 ] && { cat "$SCRATCH/first.txt" >&2; exit 1; }
  echo "signing: skipped, this HOME has no keychain search list"
  exit 77
fi
"$ASSEMBLE" "$SCRATCH/bin2" "$ASSETS" /checkout 4567def "$SCRATCH/build2/Diplomat.app" 2> "$SCRATCH/second.txt"
FIRST="$SCRATCH/build1/Diplomat.app" SECOND="$SCRATCH/build2/Diplomat.app"
requirement "$FIRST" > "$SCRATCH/requirement.txt"
check "the first build's requirement names the bundle id and a certificate, not its hash" \
  grep -qE '^identifier "com\.ignacy\.diplomat" and certificate leaf = H"[0-9a-f]{40}"$' "$SCRATCH/requirement.txt"
check "the two builds are different code" test "$(cdhash "$FIRST")" != "$(cdhash "$SECOND")"
check "…yet the second satisfies the first's requirement" \
  codesign --verify -R="$(cat "$SCRATCH/requirement.txt")" "$SECOND"
check "the bundle verifies whole, Info.plist and assets sealed" codesign --verify --strict "$SECOND"

echo "signing: no keychain"
mkdir "$SCRATCH/build3" "$SCRATCH/home"
HOME="$SCRATCH/home" "$ASSEMBLE" "$SCRATCH/bin1" "$ASSETS" /checkout 0123abc \
  "$SCRATCH/build3/Diplomat.app" 2> "$SCRATCH/nokeychain.txt"
check "the bundle is laid out anyway" test -x "$SCRATCH/build3/Diplomat.app/Contents/MacOS/Diplomat"
check "…with the linker's ad-hoc signature" bash -c 'codesign -dv "$1" 2>&1 | grep -qx "Signature=adhoc"' _ "$SCRATCH/build3/Diplomat.app"
check "…and says so" grep -q "keeps its ad-hoc signature" "$SCRATCH/nokeychain.txt"