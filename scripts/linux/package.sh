#!/usr/bin/env bash
# Builds the packages of the Linux app for Debian and Ubuntu (.deb) and for
# Fedora (.rpm) from the same files.
# Output: build/linux/out/mysynologyphotos_<version>_amd64.deb and
# mysynologyphotos-<version>-1.x86_64.rpm, each with its .sha256.
# Runs on Linux; elsewhere: scripts/linux/docker.sh scripts/linux/package.sh
# The version is the one in the project file of the app. The same source gives
# the same packages: every date in it is SOURCE_DATE_EPOCH, or else the last commit.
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
for tool in dpkg-deb dpkg-shlibdeps rpmbuild strip convert python3 desktop-file-validate; do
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

info "Files of the packages, version $VERSION"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
ROOT="$WORK/root"
LIB="$ROOT/usr/lib/$NAME"
DOC="$ROOT/usr/share/doc/$NAME"
mkdir -p "$LIB" "$DOC" "$ROOT/usr/bin" "$OUT"
fill() { tr -d '\r' < "$1" | sed -e "s/@VERSION@/$VERSION/g" -e "s/@DATE@/$(date -u -d "@$SOURCE_DATE_EPOCH" +%F)/g"; }
# lines <file>: without comments and empty lines
lines() { tr -d '\r' < "$1" | sed -e '/^#/d' -e '/^ *$/d'; }
set_dates() { find "$ROOT" -exec touch -h -d "@$SOURCE_DATE_EPOCH" {} +; }
# deliver <file>: into the output folder, with its checksum
deliver() {
  local name="${1##*/}"
  cp "$1" "$OUT/$name"
  (cd "$OUT" && sha256sum "$name" > "$name.sha256")
  ok "$OUT/$name ($(du -h "$OUT/$name" | cut -f1))"
  cat "$OUT/$name.sha256"
}
MAINTAINER="$(sed -n 's/^Maintainer: //p' "$FILES/control.in" | tr -d '\r')"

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

mkdir -p "$ROOT/usr/share/applications" "$ROOT/usr/share/metainfo"
fill "$FILES/$NAME.desktop" > "$ROOT/usr/share/applications/$NAME.desktop"
desktop-file-validate "$ROOT/usr/share/applications/$NAME.desktop"
fill "$FILES/metainfo.xml.in" > "$ROOT/usr/share/metainfo/io.github.sahilagnihotri.MySynologyPhotos.metainfo.xml"
for size in 16 24 32 48 64 128 256 512; do
  icons="$ROOT/usr/share/icons/hicolor/${size}x$size/apps"
  mkdir -p "$icons"
  convert "$APP/Assets/AppIcon.png" -filter Lanczos -resize "${size}x$size" -strip \
    -define png:exclude-chunks=date,time "PNG32:$icons/$NAME.png"
done

mkdir -p "$ROOT/usr/share/man/man1"
fill "$FILES/$NAME.1.in" | gzip -9n > "$ROOT/usr/share/man/man1/$NAME.1.gz"
fill "$FILES/copyright" > "$DOC/copyright"
# The texts are in the folder of the app, because it can show them.
ln -s "../../../lib/$NAME/licenses/ThirdPartyNotices.txt" "$DOC/THIRD-PARTY-NOTICES"
ln -s "../../../lib/$NAME/licenses/RustStandardLibrary.html" "$DOC/RustStandardLibrary.html"
programs=()
while IFS= read -r file; do
  if [ "$(head -c 4 "$file" | tr -d '\0')" = $'\177ELF' ]; then programs+=("$file"); fi
done < <(find "$LIB" -type f | sort)

info "Fedora package"
# elfdeps is what rpmbuild itself uses. It passes over libraries that are not
# marked as programs, as ours are, so it gets a copy that is.
elf_requires() {
  install -m 755 -Dt "$WORK/programs" "${programs[@]}"
  find "$WORK/programs" -type f | /usr/lib/rpm/elfdeps --requires | LC_ALL=C sort -u |
    awk -F '(' 'NR == FNR { own[$0]; next } !($1 in own) && $1 != "rtld"' <(ls "$WORK/programs") -
}
# rpm_list <file>: its dependencies. rpm takes every word of a line for one, so
# a comment without its # would end up in the package.
rpm_list() {
  local wrong
  wrong="$(lines "$1" | grep -vxE '[^ (][^ ]*( (<|<=|=|>=|>) [^ ]+)?|\([^ ].*[^ ]\)' || true)"
  [ -z "$wrong" ] || { err "Not one dependency in $1: $wrong"; return 1; }
  lines "$1"
}
SPEC="$WORK/$NAME.spec"
elf_requires > "$WORK/requires"
[ -s "$WORK/requires" ] || { err "elfdeps found nothing."; exit 1; }
rpm_list "$FILES/rpm-requires" >> "$WORK/requires"
sed 's/^/Requires: /' "$WORK/requires" > "$WORK/requires.spec"
rpm_list "$FILES/rpm-recommends" > "$WORK/recommends"
sed 's/^/Recommends: /' "$WORK/recommends" > "$WORK/recommends.spec"
# The description is the one of the Debian package.
tr -d '\r' < "$FILES/control.in" | sed -e '1,/^Description:/d' -e 's/^ \.$//' -e 's/^ //' > "$WORK/description"
fill "$FILES/$NAME.spec.in" | sed -e "s|@TREE@|$ROOT|" -e "s|@MAINTAINER@|$MAINTAINER|" \
  -e "s|@CHANGED@|$(LC_ALL=C date -u -d "@$SOURCE_DATE_EPOCH" '+%a %b %d %Y')|" \
  -e "/^@REQUIRES@$/{r $WORK/requires.spec" -e 'd}' -e "/^@RECOMMENDS@$/{r $WORK/recommends.spec" -e 'd}' \
  -e "/^@DESCRIPTION@$/{r $WORK/description" -e 'd}' > "$SPEC"
grep -E '^(Requires|Recommends):' "$SPEC"
set_dates
rpmbuild -bb --quiet --target x86_64-linux --define "_topdir $WORK/rpm" "$SPEC" >"$WORK/rpmbuild.log" 2>&1 ||
  { cat "$WORK/rpmbuild.log" >&2; exit 1; }
deliver "$WORK/rpm/RPMS/x86_64/$NAME-$VERSION-1.x86_64.rpm"

info "Debian package"
mkdir -p "$ROOT/DEBIAN" "$ROOT/usr/share/lintian/overrides"
fill "$FILES/lintian-overrides" > "$ROOT/usr/share/lintian/overrides/$NAME"
{
  printf '%s (%s) stable; urgency=medium\n\n  * Version %s of MySynology Photos.\n\n' "$NAME" "$VERSION" "$VERSION"
  printf ' -- %s  %s\n' "$MAINTAINER" "$(LC_ALL=C date -u -R -d "@$SOURCE_DATE_EPOCH")"
} | gzip -9n > "$DOC/changelog.gz"
list() { lines "$1" | paste -sd, | sed 's/,/, /g'; }
# dpkg-shlibdeps wants to run in a source package, so it gets the start of one.
mkdir -p "$WORK/source/debian"
printf 'Source: %s\n\nPackage: %s\nArchitecture: amd64\n' "$NAME" "$NAME" > "$WORK/source/debian/control"
SHLIBS="$(cd "$WORK/source" && dpkg-shlibdeps -O -l"$LIB" "${programs[@]}" 2>"$WORK/shlibdeps.log")" ||
  { cat "$WORK/shlibdeps.log" >&2; exit 1; }
SHLIBS="${SHLIBS#shlibs:Depends=}"
[ -n "$SHLIBS" ] || { err "dpkg-shlibdeps found nothing."; exit 1; }
SIZE="$(du -sk --apparent-size --exclude=DEBIAN "$ROOT" | cut -f1)"
fill "$FILES/control.in" | sed -e "s/@SIZE@/$SIZE/" -e "s/@SHLIBS@/$SHLIBS/" \
  -e "s/@DEPENDS@/$(list "$FILES/depends")/" -e "s/@RECOMMENDS@/$(list "$FILES/recommends")/" > "$ROOT/DEBIAN/control"
(cd "$ROOT" && find usr -type f | LC_ALL=C sort | xargs -d '\n' md5sum) > "$ROOT/DEBIAN/md5sums"
sed -n '/^Depends/p;/^Recommends/p' "$ROOT/DEBIAN/control"

set_dates
DEB="${NAME}_${VERSION}_amd64.deb"
# xz, because older Debian tools cannot read the default of Ubuntu.
dpkg-deb --root-owner-group -Zxz --build "$ROOT" "$WORK/$DEB" >/dev/null
deliver "$WORK/$DEB"
