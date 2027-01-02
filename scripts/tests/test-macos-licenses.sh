#!/usr/bin/env bash
# Tests scripts/macos/licenses.sh: every library has its text in the output, and
# a library without one stops it. A stub cargo names the libraries of the second
# part. LICENSES_SCRIPT lets a mutated copy in scripts/macos be checked.
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="${LICENSES_SCRIPT:-$REPO/scripts/macos/licenses.sh}"
BASE="$(mktemp -d "${TMPDIR:-/tmp}/mac-licenses.XXXXXX")"
trap 'rm -rf "$BASE"' EXIT
fails=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: expected $2, got $3"; fails=$((fails + 1)); fi; }

out="$("$SCRIPT" "$BASE/real" 2>&1)"; rc=$?
check "the real libraries pass" 0 "$rc"
[ "$rc" -eq 0 ] || echo "$out"
for file in ThirdPartyNotices.txt RustStandardLibrary.html MySynologyPhotos.txt; do
  check "$file has content" yes "$([ -s "$BASE/real/$file" ] && echo yes || echo no)"
done
for name in rustls ring rusqlite uniffi tokio; do
  check "$name is named" yes "$(grep -qE "^$name [0-9]" "$BASE/real/ThirdPartyNotices.txt" 2>/dev/null && echo yes || echo no)"
done

# A fake registry with one library that has a text and one that has none.
mkdir -p "$BASE/home/registry/src/index/good-1.0.0" "$BASE/home/registry/src/index/bare-1.0.0" "$BASE/bin"
echo "The text of good" > "$BASE/home/registry/src/index/good-1.0.0/LICENSE"
touch "$BASE/home/env"
cat > "$BASE/bin/cargo" <<'X'
#!/bin/sh
[ "$1" = tree ] || exit 0
printf '%b' "$FAKE_TREE"
X
chmod +x "$BASE/bin/cargo"
RUSTUP="${RUSTUP_HOME:-$HOME/.rustup}"
fake() {
  env HOME="$BASE/home" RUSTUP_HOME="$RUSTUP" CARGO_HOME="$BASE/home" \
    PATH="$BASE/bin:$PATH" FAKE_TREE="$1" "$SCRIPT" "$BASE/fake" 2>&1
}
out="$(fake 'photoscore v1.0.0 (/repo/core)|MIT|\ngood v1.0.0|Zlib|https://example.com/good\n')"; rc=$?
check "a library with a text passes" 0 "$rc"
[ "$rc" -eq 0 ] || echo "$out"
check "its text is there" 1 "$(grep -c 'The text of good' "$BASE/fake/ThirdPartyNotices.txt" 2>/dev/null)"
out="$(fake 'good v1.0.0|Zlib|x\nbare v1.0.0|Zlib|x\n')"; rc=$?
check "a library without a text stops it" 1 "$rc"
check "and is named" 1 "$(echo "$out" | grep -c 'bare v1.0.0 (Zlib) has no license text')"
out="$(fake 'good v1.0.0|Zlib|x\ngone v1.0.0|MIT|x\n')"; rc=$?
check "a library without its source stops it" 1 "$rc"
out="$(fake '')"; rc=$?
check "an empty list stops it" 1 "$rc"
exit "$((fails > 0))"
