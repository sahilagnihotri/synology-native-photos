#!/usr/bin/env bash
# Builds the Debian package of the Linux app.
# Output: build/linux/out/mysynologyphotos_<version>_amd64.deb and its .sha256.
# Runs on Linux; elsewhere: scripts/linux/docker.sh scripts/linux/package.sh
# The version is the one in the project file of the app. The same source gives
# the same package: every date in it is SOURCE_DATE_EPOCH, or else the last commit.
# Usage: scripts/linux/package.sh [--no-build]     --no-build takes build/linux/app as it is
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
. scripts/shared/common.sh
umask 022
NAME=mysynologyphotos
FILES=platforms/linux/package
APP=build/linux/app
OUT=build/linux/out
PROJECT=platforms/linux/src/MySynologyPhotos.Linux/MySynologyPhotos.Linux.csproj

case "${1:-}" in
  "") scripts/linux/build.sh release ;;
  --no-build) [ -x "$APP/MySynologyPhotos" ] || { err "No app in $APP. Run without --no-build."; exit 1; } ;;
  *) err "usage: package.sh [--no-build]"; exit 2 ;;
esac
for tool in dpkg-deb dpkg-shlibdeps strip convert python3 desktop-file-validate; do
  have "$tool" || { err "$tool is missing. Use scripts/linux/docker.sh scripts/linux/package.sh"; exit 1; }
done

VERSION="$(sed -n 's:.*<Version>\([0-9][0-9.]*\)</Version>.*:\1:p' "$PROJECT")"
[ -n "$VERSION" ] || { err "No <Version> in $PROJECT."; exit 1; }
# The container has the repo with its history in /repo, and a copy without it here.
commit_date() { git -c safe.directory='*' -C "$1" log -1 --format=%ct 2>/dev/null; }
SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-$(commit_date . || commit_date /repo || stat -c %Y "$PROJECT")}"
export SOURCE_DATE_EPOCH

info "License texts"
scripts/linux/licenses.sh "$APP"

info "Files of the package $VERSION"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
ROOT="$WORK/root"
LIB="$ROOT/usr/lib/$NAME"
DOC="$ROOT/usr/share/doc/$NAME"
mkdir -p "$LIB" "$DOC" "$ROOT/DEBIAN" "$ROOT/usr/bin"
fill() { tr -d '\r' < "$1" | sed -e "s/@VERSION@/$VERSION/g" -e "s/@DATE@/$(date -u -d "@$SOURCE_DATE_EPOCH" +%F)/g"; }

cp -r "$APP/." "$LIB/"
# Tracing for developers of .NET. It needs a library that newer systems do not have.
rm -f "$LIB/libcoreclrtraceptprovider.so"
find "$LIB" -type d -exec chmod 755 {} +
find "$LIB" -type f -exec chmod 644 {} +
chmod 755 "$LIB/MySynologyPhotos"
[ ! -f "$LIB/createdump" ] || chmod 755 "$LIB/createdump"
# Names of internal functions, which only a debugger uses.
strip --strip-unneeded "$LIB/libphotoscore.so" "$LIB/libSkiaSharp.so" "$LIB/libHarfBuzzSharp.so"
ln -s "../lib/$NAME/MySynologyPhotos" "$ROOT/usr/bin/$NAME"

mkdir -p "$ROOT/usr/share/applications" "$ROOT/usr/share/metainfo" "$ROOT/usr/share/lintian/overrides"
fill "$FILES/$NAME.desktop" > "$ROOT/usr/share/applications/$NAME.desktop"
desktop-file-validate "$ROOT/usr/share/applications/$NAME.desktop"
fill "$FILES/metainfo.xml.in" > "$ROOT/usr/share/metainfo/io.github.sahilagnihotri.MySynologyPhotos.metainfo.xml"
fill "$FILES/lintian-overrides" > "$ROOT/usr/share/lintian/overrides/$NAME"
for size in 16 24 32 48 64 128 256 512; do
  icons="$ROOT/usr/share/icons/hicolor/${size}x$size/apps"
  mkdir -p "$icons"
  convert "$APP/Assets/AppIcon.png" -filter Lanczos -resize "${size}x$size" -strip \
    -define png:exclude-chunks=date,time "PNG32:$icons/$NAME.png"
done

fill "$FILES/copyright" > "$DOC/copyright"
# The texts are in the folder of the app, because it can show them.
ln -s "../../../lib/$NAME/licenses/ThirdPartyNotices.txt" "$DOC/THIRD-PARTY-NOTICES"
ln -s "../../../lib/$NAME/licenses/RustStandardLibrary.html" "$DOC/RustStandardLibrary.html"
{
  printf '%s (%s) stable; urgency=medium\n\n  * Version %s of MySynology Photos.\n\n' "$NAME" "$VERSION" "$VERSION"
  printf ' -- %s  %s\n' "$(sed -n 's/^Maintainer: //p' "$FILES/control.in" | tr -d '\r')" \
    "$(LC_ALL=C date -u -R -d "@$SOURCE_DATE_EPOCH")"
} | gzip -9n > "$DOC/changelog.gz"

info "Dependencies"
list() { tr -d '\r' < "$1" | sed -e '/^#/d' -e '/^ *$/d' | paste -sd, | sed 's/,/, /g'; }
# dpkg-shlibdeps wants to run in a source package, so it gets the start of one.
mkdir -p "$WORK/source/debian"
printf 'Source: %s\n\nPackage: %s\nArchitecture: amd64\n' "$NAME" "$NAME" > "$WORK/source/debian/control"
programs=()
while IFS= read -r file; do
  if [ "$(head -c 4 "$file" | tr -d '\0')" = $'\177ELF' ]; then programs+=("$file"); fi
done < <(find "$LIB" -type f | sort)
SHLIBS="$(cd "$WORK/source" && dpkg-shlibdeps -O -l"$LIB" "${programs[@]}" 2>"$WORK/shlibdeps.log")" ||
  { cat "$WORK/shlibdeps.log" >&2; exit 1; }
SHLIBS="${SHLIBS#shlibs:Depends=}"
[ -n "$SHLIBS" ] || { err "dpkg-shlibdeps found nothing."; exit 1; }
SIZE="$(du -sk --apparent-size --exclude=DEBIAN "$ROOT" | cut -f1)"
fill "$FILES/control.in" | sed -e "s/@SIZE@/$SIZE/" -e "s/@SHLIBS@/$SHLIBS/" \
  -e "s/@DEPENDS@/$(list "$FILES/depends")/" -e "s/@RECOMMENDS@/$(list "$FILES/recommends")/" > "$ROOT/DEBIAN/control"
(cd "$ROOT" && find usr -type f | LC_ALL=C sort | xargs -d '\n' md5sum) > "$ROOT/DEBIAN/md5sums"
sed -n '/^Depends/p;/^Recommends/p' "$ROOT/DEBIAN/control"

info "Package"
find "$ROOT" -exec touch -h -d "@$SOURCE_DATE_EPOCH" {} +
mkdir -p "$OUT"
DEB="${NAME}_${VERSION}_amd64.deb"
# xz, because older Debian tools cannot read the default of Ubuntu.
dpkg-deb --root-owner-group -Zxz --build "$ROOT" "$WORK/$DEB" >/dev/null
cp "$WORK/$DEB" "$OUT/$DEB"
(cd "$OUT" && sha256sum "$DEB" > "$DEB.sha256")
ok "$OUT/$DEB ($(du -h "$OUT/$DEB" | cut -f1))"
cat "$OUT/$DEB.sha256"
