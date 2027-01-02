#!/usr/bin/env bash
# Compile check of the Windows app from a Mac or Linux, in the container of
# scripts/linux/docker.sh. Nothing is run, and the repo is not written to,
# apart from build/windows/check-app.
#
# Sees: C# errors and warnings in the app, in Core with its Windows only files,
# and in the Windows tests. In XAML: unknown types, properties and resource keys,
# bad enum and number values, missing event handlers or ones with the wrong
# signature, and an x:Name that code uses but no XAML has.
# Cannot see: what only the real XAML compiler checks (it runs on Windows only;
# check-app/xaml-check.cs stands in for it), x:Bind, packaging, the native core,
# the installer, and anything at run time. Test on Windows before a release.
#
# Usage:
#   scripts/windows/check-app.sh [options] [Debug] [Release]   # both by default
#   --commit <rev>  check a commit, not the working tree
#   -t <tag>        a work folder of its own, for runs side by side
#   --print         make the copy, print the docker command and stop
#                   (for a sandbox that allows docker only as a bare command)
# CHECK_APP_ROOT=<dir> takes the working tree from another folder (the test does).
#
# Exit codes: 0 clean, 1 errors found or the check could not run, 2 bad usage.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../shared/common.sh
. "$SCRIPT_DIR/../shared/common.sh"

ROOT="$(repo_root)"
IMAGE=mysynologyphotos-linux
TAG=main COMMIT="" PRINT=0 CONFIGS=()
usage() { err "usage: $(basename "$0") [--commit <rev>] [-t <tag>] [--print] [Debug] [Release]"; exit 2; }
while [ $# -gt 0 ]; do
  case "$1" in
    --commit) COMMIT="${2:-}"; [ -n "$COMMIT" ] || usage; shift ;;
    -t) TAG="${2:-}"; [[ "$TAG" =~ ^[A-Za-z0-9_-]+$ ]] || usage; shift ;;
    --print) PRINT=1 ;;
    Debug|Release) CONFIGS+=("$1") ;;
    *) usage ;;
  esac
  shift
done
[ ${#CONFIGS[@]} -gt 0 ] || CONFIGS=(Debug Release)

BASE="$ROOT/build/windows/check-app"
WORK="$BASE/work-$TAG"
rm -rf "$WORK"
mkdir -p "$WORK/src" "$BASE/nuget"
if [ -n "$COMMIT" ]; then
  git -C "$ROOT" archive "$COMMIT" platforms/windows | tar -xf - -C "$WORK/src"
else
  tar -cf - -C "${CHECK_APP_ROOT:-$ROOT}" --exclude bin --exclude obj platforms/windows | tar -xf - -C "$WORK/src"
fi

RUN=(docker run --platform linux/amd64 --rm --init -v "$WORK:/w" -v "$BASE/nuget:/nuget" -v "$SCRIPT_DIR/check-app:/check:ro"
  "$IMAGE" bash /check/in-container.sh "${CONFIGS[@]}")
if [ "$PRINT" = 1 ]; then printf '%q ' "${RUN[@]}"; echo; exit 0; fi

have docker || { err "docker is not installed"; exit 1; }
if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
  info "building the image $IMAGE"
  tar -cf - -C "$ROOT/scripts/linux" Dockerfile -C "$ROOT" rust-toolchain.toml | docker build --platform linux/amd64 -q -t "$IMAGE" - >/dev/null
fi
step "Compile check of the Windows app (${COMMIT:-working tree}; ${CONFIGS[*]})"
if "${RUN[@]}"; then ok "the Windows app compiles"; else err "the Windows app has errors, or the check could not run"; exit 1; fi
