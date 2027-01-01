#!/usr/bin/env bash
# Tests the packages of the Linux app on clean systems, the .deb on Debian and
# Ubuntu, the .rpm on Fedora. Each system is a container of its own, all at the
# same time: install, libraries, start, install over the running app, remove. One
# more container checks the .deb with lintian, appstreamcli and desktop-file-validate.
# On Fedora a HEIC photo and HEVC videos are opened too, first without a decoder
# and then with the one of RPM Fusion, by the class HevcScreen of the screen tests.
# Runs on the host and needs only Docker. Without packages it builds them.
# Logs: build/linux/out/test-package/<system>.log
# Usage: scripts/linux/test-package.sh [--no-window] [--only <system>] [<package.deb or .rpm>]
#   --no-window   do not start the app, and open no photos and videos
#   --only        ubuntu:22.04, ubuntu:24.04, debian:12, debian:13, fedora:44, fedora:45 or lint
# With a package named, only the systems that it is for.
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
# What differs between the systems. Packages are installed without the
# recommended ones, so that a missing dependency shows.
if command -v dnf >/dev/null; then
  SUFFIX=rpm LIBS=/usr/lib64 TOOLS="man-db xorg-x11-server-Xvfb xdotool xprop procps-ng desktop-file-utils"
  prepare() {
    # The image leaves out documentation. A real system does not.
    sed -i '/^tsflags=nodocs/d' /etc/dnf/dnf.conf
    dnf -q -y install --setopt=install_weak_deps=False util-linux findutils diffutils
  }
  install_only() { dnf -q -y install --setopt=install_weak_deps=False "$@"; }
  install_again() { dnf -q -y reinstall "$@"; }
  remove() { dnf -q -y remove "$@"; }
  is_installed() { rpm -q "$NAME"; }
  verify() { rpm -V "$NAME"; }
  files_of() { rpm -ql "$NAME"; }
  # --assumeno shows the plan and then ends as if it failed.
  plan() { dnf -y install --assumeno "$1" 2>&1 || true; }
  package_records() { nothing rpm -qa "*$NAME*"; }
else
  SUFFIX=deb LIBS=/usr/lib/x86_64-linux-gnu TOOLS="man-db xvfb xdotool x11-utils procps desktop-file-utils"
  prepare() {
    # Docker images leave out /usr/share/doc. A real system does not.
    rm -f /etc/dpkg/dpkg.cfg.d/excludes /etc/dpkg/dpkg.cfg.d/docker
    # The container is thrown away, so dpkg need not wait for the disk.
    echo force-unsafe-io > /etc/dpkg/dpkg.cfg.d/unsafe-io
    apt update
  }
  install_only() { apt install --no-install-recommends "$@"; }
  install_again() { apt install --reinstall --no-install-recommends "$@"; }
  remove() { apt remove "$@"; }
  is_installed() { dpkg -s "$NAME"; }
  verify() { dpkg --verify "$NAME"; }
  files_of() { dpkg -L "$NAME"; }
  plan() { apt-get install -s "$1"; }
  package_records() { nothing find /var/lib/dpkg/info -name "*$NAME*"; }
fi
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
  { ldd "$LIBS/libheif.so.1"; find "$LIBS/libheif" -name '*.so*' 2>/dev/null || true; } | grep libde265
}
# Exactly these, so nothing gets in by mistake. It is the list of rpm-recommends.
recommends() {
  diff <(printf '%s\n' '(gnome-keyring or kf6-kwallet)' 'libGL.so.1()(64bit)' libavcodec-freeworld \
    libheif-freeworld xdg-utils) <(rpm -qp --recommends "$1" | LC_ALL=C sort)
}
rpm_fusion() {
  local release; release="$(rpm -E %fedora)"
  install_only "https://mirrors.rpmfusion.org/free/fedora/rpmfusion-free-release-$release.noarch.rpm" &&
    install_only libheif-freeworld libavcodec-freeworld
}
# hevc <missing|present>: the screen tests for it, with the libraries of this system.
hevc() {
  local output code=0
  # No sound card here. Without one VLC would play no sound at all.
  echo 'pcm.!default { type null }' > /home/tester/.asoundrc
  output="$(as_user env HEVC="$1" timeout 400 /screens/MySynologyPhotos.Linux.ScreenTests -noColor -class '*HevcScreen' 2>&1)" || code=$?
  rm /home/tester/.asoundrc
  grep -vE '^ALSA|^ +at ' <<<"$output"
  # Not one of them left out, so that an empty run does not pass.
  [ "$code" = 0 ] && grep -q 'Total: 3, Errors: 0, Failed: 0, Skipped: 0, Not Run: 0' <<<"$output"
}
video_decoder() { ls "$LIBS/vlc/plugins/codec/libavcodec_plugin.so"; }
wrong_modes() {
  find "$LIB" "/usr/share/doc/$NAME" ! -type l \( ! -user root -o ! -group root -o -perm /022 \) -printf '%m %u:%g %p\n'
  find "$LIB" -type d ! -perm 755 -printf '%m %p\n'
  find "$LIB" -type f ! -name MySynologyPhotos ! -name createdump ! -perm 644 -printf '%m %p\n'
  find "$LIB/MySynologyPhotos" ! -perm 755 -printf '%m %p\n'
}
license_texts() {
  local doc="/usr/share/doc/$NAME" word
  [ -s "$doc/copyright" ] && [ -s "$doc/RustStandardLibrary.html" ] || return 1
  [ "$SUFFIX" = rpm ] || gzip -t "$doc/changelog.gz" || return 1
  for word in 'Avalonia ' 'LibVLCSharp ' 'You may replace LibVLCSharp.dll' 'GNU LESSER GENERAL PUBLIC LICENSE' \
      'SkiaSharp.NativeAssets.Linux ' 'Microsoft.NETCore.App.Runtime.linux-x64 ' 'Inter, the font' 'SIL OPEN FONT LICENSE' 'rusqlite '; do
    grep -q "$word" "$doc/THIRD-PARTY-NOTICES" || { echo "Not in THIRD-PARTY-NOTICES: $word"; return 1; }
  done
}

# As man shows it, without a complaint, and with the command and the version.
man_page() {
  local text word version man=man
  # The image of Ubuntu has a note in the place of man, and moves the real one.
  [ ! -x /usr/bin/man.REAL ] || man=man.REAL
  text="$(MANWIDTH=80 LC_ALL=C.UTF-8 "$man" --warnings "$NAME" 2>&1 | sed 's/.\x08//g')"
  if grep -E '^[a-z]*:.*(warning|error)' <<<"$text"; then return 1; fi
  version="$(if [ "$SUFFIX" = rpm ]; then rpm -q --qf '%{VERSION}' "$NAME"; else dpkg-query -W -f '${Version}' "$NAME"; fi)"
  for word in "$NAME forget" "MySynology Photos $version" "EXIT STATUS"; do
    grep -qF "$word" <<<"$text" || { echo "Not in the man page: $word"; printf '%s\n' "$text" | head -n 12; return 1; }
  done
}
# The command forget, as the man page tells it.
forget_waits() {
  local output code=0; output="$(as_user "$NAME" forget 2>&1)" || code=$?
  echo "Exit code $code: $output"
  [ "$code" = 1 ] && [ "$output" = "Close MySynology Photos first." ] && [ -d "$DATA/db" ]
}
forget() {
  local left
  [ -d "$DATA/db" ] && nothing as_user "$NAME" forget || return 1
  left="$(cd "$DATA" && find . -type f)"
  [ "$left" = ./kept/file ] || { echo "Left: $left"; return 1; }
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
# Every size is there and really has that size: the bytes 16 to 23 of a PNG.
icons() {
  local size file
  for size in 16 24 32 48 64 128 256 512; do
    file="/usr/share/icons/hicolor/${size}x$size/apps/$NAME.png"
    [ "$(od -An -tx1 -j16 -N8 "$file" | tr -d ' \n')" = "$(printf '%08x%08x' "$size" "$size")" ] || { echo "Wrong: $file"; return 1; }
  done
}
private_data() {
  [ -d "$DATA" ] && [ -n "$(find "$DATA" -type f)" ] || { echo "Nothing in $DATA."; return 1; }
  nothing find "$DATA" \( -type d ! -perm 700 -o -type f ! -perm 600 \) -printf '%m %p\n'
}
home_state() { (cd /home/tester && find . -type f -print0 | sort -z | xargs -0 -r sha256sum); }

in_plan() { local plan; plan="$(plan "$1")"; grep -E "^(Inst)? *$2 " <<<"$plan" || { printf '%s\n' "$plan"; return 1; }; }

inside_system() {
  local package="$1" with_window="$2" before files
  prepare >/dev/null
  useradd -m tester
  mkdir -p "$DATA/kept"; echo mine > "$DATA/kept/file"; chown -R tester: /home/tester/.local
  chmod 700 "$DATA" "$DATA/kept"; chmod 600 "$DATA/kept/file"

  check "a keyring comes with a normal install" in_plan "$package" gnome-keyring
  [ "$SUFFIX" = deb ] || check "the recommended packages are the ones meant" recommends "$package"
  check "install" install_only "$package"
  if ! is_installed >/dev/null 2>&1; then echo "  FAIL  the package is not installed"; exit 1; fi
  check "the installed files are complete" nothing verify
  check "owner and modes" nothing wrong_modes
  check "every library resolves" nothing missing_libraries
  check "libraries opened by name are there" nothing missing_names
  # Fedora itself has no HEVC decoder. See the end for the one of RPM Fusion.
  [ "$SUFFIX" = rpm ] || check "HEIC photos can be decoded" heic_decoder
  check "videos can be decoded" video_decoder
  check "license texts" license_texts
  check "icons" icons
  files="$(files_of | while read -r f; do [ -d "$f" ] && [ ! -L "$f" ] || echo "$f"; done)"

  # Only now, because these tools bring libraries that the package may lack.
  check "install the test tools" install_only $TOOLS
  check "man page" man_page
  check "desktop file" desktop-file-validate "/usr/share/applications/$NAME.desktop"

  if [ "$with_window" = yes ]; then
    install -d -m 1777 /tmp/.X11-unix
    as_user Xvfb :99 -screen 0 1280x800x24 >/tmp/xvfb.log 2>&1 &
    sleep 2
    start_app "the app opens its window"
    check "the window stays open" stays_open
    check "the window belongs to the desktop file" window_class
    check "data is readable by the user only" private_data
    check "forget does nothing while the app is open" forget_waits
    check "install over the running app" install_again "$package"
    check "the running app goes on" stays_open
    stop_app
    start_app "the app starts after the update"
    stop_app
    cp -a "$DATA" /tmp/data
    check "forget removes what the app made and nothing else" forget
    cp -a /tmp/data/. "$DATA/"
  else
    check "install over it" install_again "$package"
  fi

  if [ "$SUFFIX" = rpm ]; then
    [ "$with_window" = no ] || check "without a decoder HEIC shows the preview and HEVC a message" hevc missing
    check "the addition for HEIC and HEVC in linux.md installs" rpm_fusion
    check "HEIC photos can be decoded with it" heic_decoder
    [ "$with_window" = no ] || check "HEIC and HEVC open with it" hevc present
  fi

  before="$(home_state)"
  check "remove" remove "$NAME"
  check "nothing is left of the package" nothing bash -c \
    "while read -r f; do [ ! -e \"\$f\" ] && [ ! -L \"\$f\" ] || echo \"\$f\"; done; find /usr /etc /opt -iname '*$NAME*'" <<<"$files"
  check "the system does not list it any more" package_records
  check "the data in the home folder is still there" [ "$before" = "$(home_state)" ]
  check "the photos folder is still there" [ -f "$DATA/kept/file" ]
}

inside_lint() {
  local deb="$1"
  prepare >/dev/null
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
  export DEBIAN_FRONTEND=noninteractive
  package="/tmp/$NAME.$SUFFIX"
  cp /package "$package"; chmod 644 "$package"
  if [ "$2" = lint ]; then inside_lint "$package"; else inside_system "$package" "$3"; fi
  exit "$FAILED"
fi

# ---- on the host ------------------------------------------------------------

START="$PWD"
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
. scripts/shared/common.sh
WINDOW=yes PACKAGE="" ONLY="" DEB="" RPM=""
while [ $# -gt 0 ]; do
  case "$1" in
    --no-window) WINDOW=no ;;
    --only) ONLY="${2:?}"; shift ;;
    -*) err "usage: test-package.sh [--no-window] [--only <system>] [<package.deb or .rpm>]"; exit 2 ;;
    *) case "$1" in /*|[A-Za-z]:*) PACKAGE="$1" ;; *) PACKAGE="$START/$1" ;; esac ;;
  esac
  shift
done
newest() { find build/linux/out -maxdepth 1 -name "$1" -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -n 1 | cut -d' ' -f2-; }
find_packages() { DEB="$(newest "${NAME}_*_amd64.deb")"; RPM="$(newest "$NAME-*.x86_64.rpm")"; }
case "$PACKAGE" in
  "")
    find_packages
    if [ -z "$DEB" ] || [ -z "$RPM" ]; then info "No packages yet, building them"; scripts/linux/docker.sh scripts/linux/package.sh; find_packages; fi
    DEB="$PWD/$DEB" RPM="$PWD/$RPM" ;;
  *.deb) DEB="$PACKAGE" ;;
  *.rpm) RPM="$PACKAGE" ;;
  *) err "$PACKAGE is no .deb and no .rpm."; exit 2 ;;
esac
SYSTEMS=()
[ -z "$DEB" ] || SYSTEMS+=(ubuntu:22.04 ubuntu:24.04 debian:12 debian:13 lint)
[ -z "$RPM" ] || SYSTEMS+=(fedora:44 fedora:45)
[ -z "$ONLY" ] || SYSTEMS=("$ONLY")
package_for() { case "$1" in fedora:*) echo "$RPM" ;; *) echo "$DEB" ;; esac; }
for system in "${SYSTEMS[@]}"; do
  [ -f "$(package_for "$system")" ] || { err "No package for $system: '$(package_for "$system")'"; exit 1; }
done
HERE="$(pwd -W 2>/dev/null || pwd)"
LOGS=build/linux/out/test-package
mkdir -p "$LOGS"
info "Testing ${DEB##*/} ${RPM##*/} on ${SYSTEMS[*]}"

SCREENS=()
if [ "$WINDOW" = yes ] && [[ " ${SYSTEMS[*]}" == *" fedora:"* ]]; then
  info "Building the screen tests"
  scripts/linux/docker.sh bash -c 'set -e; scripts/linux/build.sh core-debug
    dotnet build platforms/linux/tests/MySynologyPhotos.Linux.ScreenTests -c Debug -v quiet -nologo
    rm -rf /out/test-package/screens
    cp -r build/linux/dotnet/bin/MySynologyPhotos.Linux.ScreenTests/debug* /out/test-package/screens'
  SCREENS=(-v "$HERE/$LOGS/screens:/screens:ro")
fi

pids=()
for system in "${SYSTEMS[@]}"; do
  image="$system"; [ "$system" != lint ] || image=debian:13
  package="$(package_for "$system")"
  if have cygpath; then package="$(cygpath -m "$package")"; fi
  MSYS_NO_PATHCONV=1 docker run --rm --init --cpus 2 -v "$package:/package:ro" \
    -v "$HERE/scripts/linux/test-package.sh:/test-package.sh:ro" "${SCREENS[@]}" \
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
