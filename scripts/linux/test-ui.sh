#!/usr/bin/env bash
# Drives the real program in a real window with a mouse and a keyboard, on the
# made up library and a display of its own. The screens themselves are tested by
# MySynologyPhotos.Linux.ScreenTests; this is about what needs a window system:
# start, focus, menu keys, a second start, the clean end. What happened is read
# from the files the made up NAS writes and from the window.
# Usage: scripts/linux/test-ui.sh     (needs scripts/linux/build.sh debug first)
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
. scripts/shared/common.sh
APP="$PWD/build/linux/dotnet/bin/MySynologyPhotos.Linux/debug_linux-x64/MySynologyPhotos"
[ -x "$APP" ] || { err "No app. Run scripts/linux/build.sh debug first."; exit 1; }
for tool in Xvfb openbox xdotool import; do have "$tool" || { err "$tool is missing. Use scripts/linux/docker.sh scripts/linux/test-ui.sh"; exit 1; }; done
export TMPDIR; TMPDIR="$(mktemp -d /tmp/msp-ui.XXXXXX)" # the made up library lives in here too
# An app that already runs would take over the start.
mkdir -m 700 "$TMPDIR/home" "$TMPDIR/run"; export HOME="$TMPDIR/home" XDG_RUNTIME_DIR="$TMPDIR/run"
unset XDG_DATA_HOME XDG_CONFIG_HOME XDG_CACHE_HOME
DATA="$TMPDIR/MySynologyPhotos-demo"
LOG="$TMPDIR/app.log"
SHOTS="${SHOTS:-build/linux/out/test-ui}"; mkdir -p "$SHOTS"
PIDS=()
cleanup() { for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null || true; done; wait 2>/dev/null || true; rm -rf -- "$TMPDIR"; }
trap cleanup EXIT

exec 3< <(exec Xvfb -displayfd 1 -screen 0 1400x900x24 2>/dev/null); PIDS+=($!)
read -r number <&3; export DISPLAY=":$number"
openbox >/dev/null 2>&1 & PIDS+=($!)

COUNT=0
# until_ok <what> <command...>: waits up to 20 seconds.
until_ok() {
  local what="$1"; shift
  for _ in $(seq 100); do if "$@" >/dev/null 2>&1; then ok "$what"; COUNT=$((COUNT + 1)); return; fi; sleep .2; done
  import -window root "$SHOTS/failed.png" || true
  err "$what. Screen: $SHOTS/failed.png"; cat "$LOG"; exit 1
}
shot() { import -window root "$SHOTS/$1.png"; }
key() { xdotool key --delay 80 "$@"; }
write() { xdotool type --delay 20 "$1"; }
window() { xdotool search --onlyvisible --name '^MySynology Photos$'; }
click() { xdotool mousemove --window "$WINDOW" "$1" "$2"; sleep .2; xdotool click "${3:-1}"; } # a place in the window
# Nothing moves on screen: the page has loaded.
still() { local a b; a="$(import -window root rgb:- | md5sum)"; sleep .7; b="$(import -window root rgb:- | md5sum)"; [ "$a" = "$b" ]; }
# Something colourful is at this place in the window; the app itself is grey there.
picture_at() {
  local r g b; IFS=, read -r r g b < <(import -window "$WINDOW" -crop "1x1+$1+$2" -depth 8 rgb:- | od -An -tu1 | awk '{print $1","$2","$3}')
  [ $((r > b ? r - b : b - r)) -gt 20 ] || [ $((r > g ? r - g : g - r)) -gt 20 ]
}
originals() { find "$DATA/cache/originals" -type f 2>/dev/null | wc -l; }
originals_are() { [ "$(originals)" = "$1" ]; }

"$APP" demo > "$LOG" 2>&1 & MAIN=$!; PIDS+=($MAIN)
until_ok "The window opens" window
WINDOW="$(window | tail -n 1)"
until_ok "It has the keyboard" bash -c "[ \"\$(xdotool getactivewindow)\" = $WINDOW ]"
until_ok "Sign in is shown" still
write https://demo-nas; key Tab; write demo; key Tab; write secret; key Return
sleep 1; until_ok "The certificate is shown" still
shot certificate
click 763 575 # Trust and sign in
sleep 1; until_ok "The code is asked for" still
write 123456; key Return
until_ok "Signed in, the first photo is shown" picture_at 303 200
until_ok "The library is shown" still
shot library

click 303 243; key Return
until_ok "Enter opens a photo" originals_are 1
key Escape; sleep .5
key Right shift+F10; sleep .7; shot menu
key Down Return
until_ok "Shift+F10 opens the menu, and its first item the next photo" originals_are 2
key Escape; sleep .5
click 303 453 3; sleep .7; shot menu-mouse
xdotool mousemove_relative 40 48; sleep .3; xdotool click 1 # Save a copy
until_ok "The right mouse button too, and Save a copy asks for a place" xdotool search --onlyvisible --name '^Save a copy$'
until_ok "The window of the system is ready" still
key ctrl+a; write "$HOME/copy.jpg"; key Return
until_ok "The copy is the original" bash -c "cmp '$HOME/copy.jpg' \"\$(ls -t '$DATA'/cache/originals/*.* | head -n 1)\""
until_ok "It has the usual rights of a file of the user" bash -c "[ \"\$(stat -c %a '$HOME/copy.jpg')\" = \"\$(printf %o \$((0666 & ~\$(umask))))\" ]"
until_ok "The library is shown again" still
shot saved

# A second start hands over to the first one and ends.
xdotool windowminimize "$WINDOW"
until_ok "The window is minimised" bash -c "! xdotool search --onlyvisible --name '^MySynology Photos\$'"
"$APP" demo && ok "The second start ends without an error"
until_ok "and brings the window back" bash -c "[ \"\$(xdotool getactivewindow)\" = $WINDOW ]"
[ "$(pgrep -fc "$APP")" = 1 ] || { err "Two apps are running"; exit 1; }

xdotool windowclose "$WINDOW" 2>/dev/null || true
until_ok "Closing the window ends the program" bash -c "! kill -0 $MAIN"
# The display has no service for screen readers, which GTK reports.
! grep -v AT-SPI "$LOG" | grep -iE 'exception|error|fail' || { err "The program reported an error"; exit 1; }
[ "$(stat -c %a "$DATA")" = 700 ] || { err "Others can read the data: $(stat -c %a "$DATA")"; exit 1; }
ok "$COUNT checks in the real window passed."
