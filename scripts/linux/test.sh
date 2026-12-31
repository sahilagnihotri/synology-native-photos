#!/usr/bin/env bash
# All tests of the Linux app: the code it shares with the Windows app, its own
# pieces with a keyring made for the test, the screens on a made up library, and
# the real program in a window. Runs on Linux; elsewhere:
# scripts/linux/docker.sh scripts/linux/test.sh
# A failed, skipped or missing test fails the run.
# Usage: scripts/linux/test.sh [shared|pieces|screens|window]     default: all
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
. scripts/shared/common.sh
WHAT="${1:-all}"
case "$WHAT" in all|shared|pieces|screens|window) ;; *) err "usage: test.sh [shared|pieces|screens|window]"; exit 2 ;; esac
BIN=build/linux/dotnet/bin
LOG="$(mktemp)"
trap 'rm -f "$LOG"' EXIT
FAILED=0

# suite <name> <project> <Debug|Release> [<wrapper>]
suite() {
  local name="$1" project="$2" kind="$3" folder code=0
  local wrapper=("${@:4}")
  step "== $name ($kind)"
  dotnet build "$project" -c "$kind" -v quiet -nologo
  name="$(basename "$project")"
  folder="$(ls -d "$BIN/$name/${kind,,}"* | head -n 1)"
  "${wrapper[@]}" "$folder/$name" -noColor > "$LOG" 2>&1 || code=$?
  local total; total="$(grep -E 'Total: [0-9]+' "$LOG" | tail -n 1 || true)"
  if [ $code -eq 0 ] && [[ "$total" =~ Total:\ [1-9] ]] && [[ "$total" == *"Failed: 0, Skipped: 0, Not Run: 0"* ]]; then ok "$total"; else
    cat "$LOG"; err "$name ($kind) failed, exit code $code"; FAILED=1
  fi
}

want() { [ "$WHAT" = all ] || [ "$WHAT" = "$1" ]; }
SHARED=platforms/windows/tests/MySynologyPhotos.Tests
TESTS=platforms/linux/tests
scripts/linux/build.sh core-debug
# Both ways across the border to the core: some mistakes there show only in optimised code.
if want shared || want pieces; then scripts/linux/build.sh core-release; fi
if want shared; then for kind in Debug Release; do suite "Shared code" "$SHARED" "$kind"; done; fi
if want pieces; then for kind in Debug Release; do suite "Linux pieces" "$TESTS/MySynologyPhotos.Linux.Tests" "$kind" scripts/linux/with-keyring.sh; done; fi
# The made up library exists only in Debug.
if want screens; then suite "Screens" "$TESTS/MySynologyPhotos.Linux.ScreenTests" Debug; fi
if want window; then scripts/linux/build.sh debug; scripts/linux/test-ui.sh || FAILED=1; fi
[ $FAILED -eq 0 ] || exit 1
ok "The tests of the Linux app passed."
