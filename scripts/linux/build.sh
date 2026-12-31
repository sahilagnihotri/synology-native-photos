#!/usr/bin/env bash
# Builds the core and the Linux app. Runs on Linux; elsewhere: scripts/linux/docker.sh scripts/linux/build.sh
#   debug    build/linux/dotnet/bin/MySynologyPhotos.Linux/debug_linux-x64
#   release  build/linux/app, complete with .NET
# Usage: scripts/linux/build.sh [debug|release|core-debug|core-release]
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
. scripts/shared/common.sh
WHAT="${1:-release}"
KIND="${WHAT#core-}"
case "$KIND" in debug|release) ;; *) err "usage: build.sh [debug|release|core-debug|core-release]"; exit 2 ;; esac

info "Building the core ($KIND)"
flags=(); [ "$KIND" = release ] && flags=(--release)
# No path of the build machine in what is delivered.
RUSTFLAGS="--remap-path-prefix=$PWD=src --remap-path-prefix=${CARGO_HOME:-$HOME/.cargo}=cargo" \
  cargo build --locked -p photoscore --target-dir target/linux-app "${flags[@]}"
mkdir -p "build/linux/core/$KIND"
cp "target/linux-app/$KIND/libphotoscore.so" "build/linux/core/$KIND/"
[ "$WHAT" = "$KIND" ] || exit 0

APP=platforms/linux/src/MySynologyPhotos.Linux
info "Building the app ($KIND)"
if [ "$KIND" = debug ]; then dotnet build "$APP" -c Debug -v quiet -nologo; exit; fi
rm -rf build/linux/app
dotnet publish "$APP" -c Release -o build/linux/app -v quiet -nologo -p:PublishReadyToRun=true -p:DebugType=none
[ -x build/linux/app/MySynologyPhotos ] && [ -f build/linux/app/libphotoscore.so ] || { err "The app is incomplete."; exit 1; }
info "App in build/linux/app"
