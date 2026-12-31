#!/usr/bin/env bash
# Tests the Debian package of the Linux app on clean systems, each in a container
# of its own, all at the same time: install, libraries, start, install over the
# running app, remove. One more container checks the package with lintian,
# appstreamcli and desktop-file-validate.
# Runs on the host and needs only Docker. Without a package it builds one.
# Logs: build/linux/out/test-package/<system>.log
# Usage: scripts/linux/test-package.sh [--no-window] [--only <system>] [<package.deb>]
#   --no-window   do not start the app
#   --only        ubuntu:22.04, ubuntu:24.04, debian:12, debian:13 or lint
set -euo pipefail

NAME=mysynologyphotos
LIB="/usr/lib/$NAME"
FAILED=0

# check <what> <command...>: runs it, shows its output only when it fails, and goes on.
check() {
  local what="$1" output; shift
  if output="$("$@" 2>&1)"; then echo "  ok    $what"; else
    echo "  FAIL  $what"; printf '%s\n' "$output" | tail -n 15 | sed 's/^/        /'; FAILED=1
  fi
}
# nothing <command...>: succeeds when the command prints nothing.
nothing() { local output; output="$("$@")"; [ -z "$output" ] || { printf '%s\n' "$output"; return 1; }; }

# ---- in the container -------------------------------------------------------

apt() { apt-get -qq -y -o Acquire::Retries=3 -o Dpkg::Use-Pty=0 "$@"; }
programs() { find "$LIB" -name '*.so*' -type f; echo "$LIB/MySynologyPhotos"; [ ! -f "$LIB/createdump" ] || echo "$LIB/createdump"; }
missing_libraries() {
  local file
  programs | while read -r file; do ldd "$file" 2>&1 | grep 'not found' | sed "s:^:${file##*/}:" || true; done
}
# Libraries that the app, Avalonia and .NET open by name while they run.
missing_names() {
  local name known
  known="$(ldconfig -p)"
  for name in libsecret-1.so.0 libheif.so.1 libvlc.so.5 libssl.so.3 libfontconfig.so.1 libX11.so.6 libICE.so.6 \
      libSM.so.6 libXext.so.6 libXi.so.6 libXrandr.so.2 libXcursor.so.1; do
    grep -q "^[[:space:]]*$name " <<<"$known" || echo "$name"
  done
}
# HEIC needs the HEVC decoder: inside libheif, or beside it in newer versions.
heic_decoder() {
  local libs=/usr/lib/x86_64-linux-gnu
  { ldd "$libs/libheif.so.1"; find "$libs/libheif" -name '*.so*' 2>/dev/null || true; } | grep libde265
}
video_decoder() { ls /usr/lib/x86_64-linux-gnu/vlc/plugins/codec/libavcodec_plugin.so; }
wrong_modes() {
  find "$LIB" "/usr/share/doc/$NAME" ! -type l \( ! -user root -o ! -group root -o -perm /022 \) -printf '%m %u:%g %p\n'
  find "$LIB" -type d ! -perm 755 -printf '%m %p\n'
  find "$LIB" -type f ! -name MySynologyPhotos ! -name createdump ! -perm 644 -printf '%m %p\n'
  find "$LIB/MySynologyPhotos" ! -perm 755 -printf '%m %p\n'
}
license_texts() {
  local doc="/usr/share/doc/$NAME" word
  [ -s "$doc/copyright" ] && gzip -t "$doc/changelog.gz" && [ -s "$doc/RustStandardLibrary.html" ] || return 1
  for word in 'Avalonia ' 'LibVLCSharp ' 'You may replace LibVLCSharp.dll' 'GNU LESSER GENERAL PUBLIC LICENSE' \
      'SkiaSharp.NativeAssets.Linux ' 'Microsoft.NETCore.App.Runtime.linux-x64 ' 'Inter, the font' 'SIL OPEN FONT LICENSE' 'rusqlite '; do
    grep -q "$word" "$doc/THIRD-PARTY-NOTICES" || { echo "Not in THIRD-PARTY-NOTICES: $word"; return 1; }
  done
}

as_user() { runuser -u tester -- env -i HOME=/home/tester USER=tester PATH=/usr/bin:/bin LANG=C.UTF-8 DISPLAY=:99 "$@"; }
window() { as_user xdotool search --name '^MySynology Photos$' 2>/dev/null | head -n 1; }
running() { pgrep -u tester -f "MySynologyPhotos|$NAME" >/dev/null; }
wait_for_window() {
  local i
  for ((i = 0; i < 120; i++)); do
    [ -z "$(window)" ] || return 0
    running || break
    sleep 0.5
  done
  echo "No window."; tail -n 12 /tmp/app.log; return 1
}
stays_open() { sleep 5; running && [ -n "$(window)" ] || { tail -n 12 /tmp/app.log; return 1; }; }
# The desktop shows the icon and name of the desktop file whose StartupWMClass the window has.
window_class() {
  local class found; class="$(sed -n 's/^StartupWMClass=//p' "/usr/share/applications/$NAME.desktop")"
  found="$(as_user xprop -id "$(window)" WM_CLASS)" || true
  echo "$found, the desktop file has $class"
  [ -n "$class" ] && [[ "$found" == *"\"$class\"" ]]
}
start_app() {
  as_user "$NAME" >/tmp/app.log 2>&1 &
  check "$1" wait_for_window
}
stop_app() {
  pkill -u tester -f "MySynologyPhotos|$NAME" || true
  local i; for ((i = 0; i < 20; i++)); do running || return 0; sleep 0.5; done
  pkill -9 -u tester -f "MySynologyPhotos|$NAME" || true
}
DATA=/home/tester/.local/share/MySynologyPhotos
private_data() {
  [ -d "$DATA" ] && [ -n "$(find "$DATA" -type f)" ] || { echo "Nothing in $DATA."; return 1; }
  nothing find "$DATA" \( -type d ! -perm 700 -o -type f ! -perm 600 \) -printf '%m %p\n'
}
home_state() { (cd /home/tester && find . -type f -print0 | sort -z | xargs -0 -r sha256sum); }

inside_system() {
  local deb="$1" with_window="$2" before files
  export DEBIAN_FRONTEND=noninteractive
  # Docker images leave out /usr/share/doc. A real system does not.
  rm -f /etc/dpkg/dpkg.cfg.d/excludes /etc/dpkg/dpkg.cfg.d/docker
  apt update >/dev/null
  useradd -m tester
  mkdir -p "$DATA/kept"; echo mine > "$DATA/kept/file"; chown -R tester: /home/tester/.local
  chmod 700 "$DATA" "$DATA/kept"; chmod 600 "$DATA/kept/file"

  # Without the recommended packages, so that a missing dependency shows.
  check "a keyring comes with a normal install" bash -c "apt-get install -s '$deb' | grep '^Inst gnome-keyring '"
  check "install" apt install --no-install-recommends "$deb"
  if ! dpkg -s "$NAME" >/dev/null 2>&1; then echo "  FAIL  the package is not installed"; exit 1; fi
  check "the installed files are complete" nothing dpkg --verify "$NAME"
  check "owner and modes" nothing wrong_modes
  check "every library resolves" nothing missing_libraries
  check "libraries opened by name are there" nothing missing_names
  check "HEIC photos can be decoded" heic_decoder
  check "videos can be decoded" video_decoder
  check "license texts" license_texts
  files="$(dpkg -L "$NAME" | while read -r f; do [ -d "$f" ] && [ ! -L "$f" ] || echo "$f"; done)"

  # Only now, because these tools bring libraries that the package may lack.
  check "install the test tools" apt install --no-install-recommends xvfb xdotool x11-utils procps desktop-file-utils
  check "desktop file" desktop-file-validate "/usr/share/applications/$NAME.desktop"

  if [ "$with_window" = yes ]; then
    install -d -m 1777 /tmp/.X11-unix
    as_user Xvfb :99 -screen 0 1280x800x24 >/tmp/xvfb.log 2>&1 &
    sleep 2
    start_app "the app opens its window"
    check "the window stays open" stays_open
    check "the window belongs to the desktop file" window_class
    check "data is readable by the user only" private_data
    check "install over the running app" apt install --reinstall --no-install-recommends "$deb"
    check "the running app goes on" stays_open
    stop_app
    start_app "the app starts after the update"
    stop_app
  else
    check "install over it" apt install --reinstall --no-install-recommends "$deb"
  fi

  before="$(home_state)"
  check "remove" apt remove "$NAME"
  check "nothing is left of the package" nothing bash -c \
    "while read -r f; do [ ! -e \"\$f\" ] && [ ! -L \"\$f\" ] || echo \"\$f\"; done; find /usr /etc /opt /var/lib/dpkg/info -iname '*$NAME*'" <<<"$files"
  check "the data in the home folder is still there" [ "$before" = "$(home_state)" ]
  check "the photos folder is still there" [ -f "$DATA/kept/file" ]
}

inside_lint() {
  local deb="$1"
  export DEBIAN_FRONTEND=noninteractive
  apt update >/dev/null
  apt install --no-install-recommends lintian appstream desktop-file-utils >/dev/null 2>&1
  dpkg-deb -x "$deb" /tmp/files
  check "lintian finds no error" lintian --fail-on error --tag-display-limit 0 --allow-root "$deb"
  check "appstreamcli validate" appstreamcli validate --no-net /tmp/files/usr/share/metainfo/*.xml
  check "desktop-file-validate" desktop-file-validate "/tmp/files/usr/share/applications/$NAME.desktop"
  echo "  warnings of lintian:"
  lintian --allow-root "$deb" 2>/dev/null | sed 's/^/        /' || true
}

if [ "${1:-}" = --inside ]; then
  # apt reads the package as its own user, so it must not be in a private folder.
  # The container is thrown away, so dpkg need not wait for the disk.
  echo force-unsafe-io > /etc/dpkg/dpkg.cfg.d/unsafe-io
  cp /package.deb "/tmp/$NAME.deb"; chmod 644 "/tmp/$NAME.deb"
  if [ "$2" = lint ]; then inside_lint "/tmp/$NAME.deb"; else inside_system "/tmp/$NAME.deb" "$3"; fi
  exit "$FAILED"
fi

# ---- on the host ------------------------------------------------------------

START="$PWD"
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
. scripts/shared/common.sh
WINDOW=yes DEB="" SYSTEMS=(ubuntu:22.04 ubuntu:24.04 debian:12 debian:13 lint)
while [ $# -gt 0 ]; do
  case "$1" in
    --no-window) WINDOW=no ;;
    --only) SYSTEMS=("${2:?}"); shift ;;
    -*) err "usage: test-package.sh [--no-window] [--only <system>] [<package.deb>]"; exit 2 ;;
    *) case "$1" in /*|[A-Za-z]:*) DEB="$1" ;; *) DEB="$START/$1" ;; esac ;;
  esac
  shift
done
newest() { find build/linux/out -maxdepth 1 -name "${NAME}_*_amd64.deb" -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -n 1 | cut -d' ' -f2-; }
if [ -z "$DEB" ]; then
  DEB="$(newest)"
  if [ -z "$DEB" ]; then info "No package yet, building it"; scripts/linux/docker.sh scripts/linux/package.sh; DEB="$(newest)"; fi
  DEB="$PWD/$DEB"
fi
[ -f "$DEB" ] || { err "$DEB is not there."; exit 1; }
if have cygpath; then DEB="$(cygpath -m "$DEB")"; fi
HERE="$(pwd -W 2>/dev/null || pwd)"
LOGS=build/linux/out/test-package
mkdir -p "$LOGS"
info "Testing $DEB on ${SYSTEMS[*]}"

pids=()
for system in "${SYSTEMS[@]}"; do
  image="$system"; [ "$system" != lint ] || image=debian:13
  MSYS_NO_PATHCONV=1 docker run --rm --init --cpus 2 -v "$DEB:/package.deb:ro" \
    -v "$HERE/scripts/linux/test-package.sh:/test-package.sh:ro" \
    "$image" bash /test-package.sh --inside "$system" "$WINDOW" >"$LOGS/${system/:/-}.log" 2>&1 &
  pids+=($!)
done
result=0; table=""
for i in "${!SYSTEMS[@]}"; do
  log="$LOGS/${SYSTEMS[$i]/:/-}.log"
  if wait "${pids[$i]}"; then verdict=ok; else verdict=FAILED; result=1; fi
  table+="$(printf '%-14s %-8s %3s ok, %s failed' "${SYSTEMS[$i]}" "$verdict" "$(grep -c '^  ok ' "$log" || true)" "$(grep -c '^  FAIL ' "$log" || true)")"$'\n'
  if [ "$verdict" = FAILED ]; then step "${SYSTEMS[$i]}"; tail -n 60 "$log"; fi
done
echo; printf '%s' "$table"
[ "$WINDOW" = yes ] || warn "The app was not started (--no-window)."
exit "$result"
