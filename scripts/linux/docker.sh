#!/usr/bin/env bash
# Runs a command in the Linux build container, from Windows (Git Bash), macOS or Linux.
# Usage: scripts/linux/docker.sh [-t <tag>] <command...>     e.g. scripts/linux/docker.sh scripts/linux/test.sh
#
# The container works on a copy of the repo in a Docker volume, because builds
# on a folder shared with Windows are slow. The repo itself is mounted read only,
# apart from build/linux/out, where results go. -t gives a copy of its own, for
# work side by side. The app is for x64, so the container is too, also on a Mac with Apple silicon.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
TAG=main
if [ "${1:-}" = "-t" ]; then TAG="$2"; shift 2; fi
IMAGE=mysynologyphotos-linux
# The image needs these two files and not the rest of the repo.
tar -cf - -C scripts/linux Dockerfile -C ../.. rust-toolchain.toml | docker build --platform linux/amd64 -q -t "$IMAGE" - >/dev/null
mkdir -p build/linux/out
HERE="$(pwd -W 2>/dev/null || pwd)"
MSYS_NO_PATHCONV=1 exec docker run --platform linux/amd64 --rm --init -e CARGO_BUILD_JOBS="${CARGO_BUILD_JOBS:-12}" \
  -v "$HERE:/repo:ro" -v "$HERE/build/linux/out:/out" -v "mysynologyphotos-linux-$TAG:/work" \
  -v mysynologyphotos-linux-cargo:/opt/cargo/registry -v mysynologyphotos-linux-nuget:/home/dev/.nuget \
  "$IMAGE" bash -c '
    mkdir -p /work/src && cd /work/src
    rsync -a --delete --exclude /build --exclude /target --exclude .git --exclude .superpowers /repo/ ./
    mkdir -p build/linux && rm -rf build/linux/out && ln -s /out build/linux/out
    exec "$@"' bash "$@"
