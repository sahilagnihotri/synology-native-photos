#!/usr/bin/env bash
# Tests scripts/windows/check-app.sh. First with a stub docker: what it runs, and
# that a failure in the container is a failure of the script. Then, where docker
# is there, for real: errors planted in a copy of platforms/windows are reported.
# Never changes the real tree: the copy is under $TMPDIR, and CHECK_APP_ROOT names it.
# CHECK_APP_SH lets a mutated copy of the script be checked against these cases.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
CHECK="${CHECK_APP_SH:-$REPO/scripts/windows/check-app.sh}"
BASE="$(mktemp -d "${TMPDIR:-/tmp}/check-app.XXXXXX")"
TAG="test-$$"
trap 'rm -rf "$BASE" "$REPO/build/windows/check-app/work-$TAG"' EXIT
mkdir -p "$BASE/bin" "$BASE/tree/platforms"
cp -R "$REPO/platforms/windows" "$BASE/tree/platforms/"
export CHECK_APP_ROOT="$BASE/tree"

fails=0
# expect <name> <exit code> <texts the output must contain, one per line> <command...>
expect() {
  local name="$1" want="$2" texts="$3" rc missing="" t; shift 3
  "$@" >"$BASE/out" 2>&1; rc=$?
  while IFS= read -r t; do grep -qF -- "$t" "$BASE/out" || missing="$missing [$t]"; done <<< "$texts"
  if [ "$rc" -eq "$want" ] && [ -z "$missing" ]; then echo "ok   $name"; else
    echo "FAIL $name: wanted exit $want, got $rc; not in the output:$missing"; tail -15 "$BASE/out"; fails=$((fails + 1))
  fi
}

# The stub has an image when $BASE/image exists, and its run ends with $STUB_RC.
cat > "$BASE/bin/docker" <<STUB
#!/bin/sh
echo "docker \$1 \$2"
case "\$1" in
  image) [ -f "$BASE/image" ] ;;
  build) cat > /dev/null; echo "image built" >&2; touch "$BASE/image" ;;
  run) echo "args \$*"; exit "\${STUB_RC:-0}" ;;
esac
STUB
chmod +x "$BASE/bin/docker"
stub() { PATH="$BASE/bin:$PATH" "$CHECK" -t "$TAG" "$@"; }
expect "a missing image is built" 0 "image built" stub
expect "both configurations by default" 0 "in-container.sh Debug Release" stub
expect "an error in the container fails the script" 1 "has errors" env STUB_RC=1 PATH="$BASE/bin:$PATH" "$CHECK" -t "$TAG" Debug
expect "a mistyped argument is refused" 2 "usage:" stub Debgu
expect "a tag that is a path is refused" 2 "usage:" "$CHECK" -t ../x
expect "a commit that does not exist fails" 128 "" stub --commit no-such-commit

# The two plants: a type error in C#, and a handler in XAML that no code has.
app="$BASE/tree/platforms/windows/src/MySynologyPhotos.App"
echo 'internal static class Planted { public static int Wrong() => "text"; }' > "$app/Planted.cs"
sed 's/Click="OnSync"/Click="OnSyncWrong"/' "$app/Pages/LibraryPage.xaml" > "$BASE/page" && mv "$BASE/page" "$app/Pages/LibraryPage.xaml"
grep -q OnSyncWrong "$app/Pages/LibraryPage.xaml" || { echo "FAIL nothing planted: LibraryPage.xaml has no OnSync"; fails=$((fails + 1)); }
if docker info >/dev/null 2>&1; then
  expect "both planted errors are reported" 1 "Planted.cs(1,62): error CS0029
'OnSyncWrong'" "$CHECK" -t "$TAG" Debug
else
  echo "SKIP both planted errors are reported: docker does not answer"
fi

[ "$fails" -eq 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
