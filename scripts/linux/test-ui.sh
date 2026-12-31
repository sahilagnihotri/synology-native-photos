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
for tool in Xvfb openbox xdotool import python3; do have "$tool" || { err "$tool is missing. Use scripts/linux/docker.sh scripts/linux/test-ui.sh"; exit 1; }; done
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
# A download has no extension until it is complete.
originals() { find "$DATA/cache/originals" -type f -name '*.*' 2>/dev/null | wc -l; }
originals_are() { [ "$(originals)" = "$1" ]; }
newest() { find "$DATA/cache/originals" -type f -name '*.*' -printf '%T@ %p\n' | sort -n | tail -n 1 | cut -d' ' -f2-; }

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
key Right; sleep .3; until_ok "The next photo is selected" still
BEFORE="$(import -window root rgb:- | md5sum)" # without a menu Return would open the photo too
key Menu; until_ok "The menu key opens the menu" bash -c "[ \"\$(import -window root rgb:- | md5sum)\" != '$BEFORE' ]"
sleep .5; shot menu
key Escape; sleep .5
BEFORE="$(import -window root rgb:- | md5sum)"
key shift+F10; until_ok "Shift+F10 opens it too" bash -c "[ \"\$(import -window root rgb:- | md5sum)\" != '$BEFORE' ]"
sleep .5
key Return
until_ok "and its first item the next photo" originals_are 2
SECOND="$(newest)" # which photo it is shows when it is dragged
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

# Dragging photos to another program. It stands in for a file manager: GTK takes
# the drop, as in Files of GNOME, and the script copies what the drop names.
DROPS="$TMPDIR/drops"; mkdir "$DROPS"
cat > "$TMPDIR/drop-target.py" <<'EOF'
import ctypes, os, shutil, sys, urllib.parse
folder, drops = sys.argv[1], 0
g = ctypes.CDLL("libgtk-3.so.0")
P, I, U = ctypes.c_void_p, ctypes.c_int, ctypes.c_uint
g.gtk_window_new.restype, g.gtk_window_new.argtypes = P, [I]
g.gtk_window_set_title.argtypes = [P, ctypes.c_char_p]
g.gtk_window_set_accept_focus.argtypes = g.gtk_window_set_keep_above.argtypes = [P, I]
g.gtk_window_set_default_size.argtypes = g.gtk_window_move.argtypes = [P, I, I]
g.gtk_drag_dest_set.argtypes = [P, I, P, I, I]
g.gtk_drag_dest_add_uri_targets.argtypes = g.gtk_widget_show_all.argtypes = [P]
g.gtk_selection_data_get_uris.restype, g.gtk_selection_data_get_uris.argtypes = ctypes.POINTER(ctypes.c_char_p), [P]
RECEIVED = ctypes.CFUNCTYPE(None, P, P, I, I, P, U, U, P)
g.g_signal_connect_data.argtypes = [P, ctypes.c_char_p, RECEIVED, P, P, I]

@RECEIVED
def received(widget, context, x, y, data, info, time, user):
    global drops
    uris, target, i = g.gtk_selection_data_get_uris(data), f"{folder}/{drops + 1}", 0
    os.mkdir(target + ".part")
    try:
        while uris and uris[i]:
            uri = urllib.parse.urlparse(uris[i].decode())
            assert uri.scheme == "file" and uri.netloc in ("", "localhost"), uris[i]
            path = urllib.parse.unquote(uri.path)
            shutil.copyfile(path, f"{target}.part/{os.path.basename(path)}")
            i += 1
    except Exception as e:
        open(f"{target}.part/failed", "w").write(repr(e))
    os.rename(target + ".part", target) # complete
    drops += 1

g.gtk_init(None, None)
window = g.gtk_window_new(0)
g.gtk_window_set_title(window, b"Drop here")
g.gtk_window_set_default_size(window, 400, 120)
g.gtk_window_set_accept_focus(window, 0)
g.gtk_window_set_keep_above(window, 1)
g.gtk_drag_dest_set(window, 7, None, 0, 2) # all of the usual behaviour, copy only
g.gtk_drag_dest_add_uri_targets(window)
g.g_signal_connect_data(window, b"drag-data-received", received, None, None, 0)
g.gtk_window_move(window, 780, 220)
g.gtk_widget_show_all(window)
g.gtk_main()
EOF
python3 "$TMPDIR/drop-target.py" "$DROPS" > "$TMPDIR/drop-target.log" 2>&1 & TARGET=$!; PIDS+=("$TARGET")
until_ok "Another program that takes files is open" xdotool search --onlyvisible --name '^Drop here$'
until_ok "and shown" still
# The app makes copies for the other program first and marks each finished one read only.
copies_are() { [ "$(find "$DATA/cache/opened" -type f ! -perm /222 2>/dev/null | wc -l)" = "$1" ]; }
# drag <x> <y> <condition> [<name>]: drags the photo at this place in the window onto the
# other program, and holds the button until the condition is true.
drag() {
  local at X Y WIDTH HEIGHT
  at="$(xdotool search --onlyvisible --name '^Drop here$' | tail -n 1)"
  eval "$(xdotool getwindowgeometry --shell "$at" | grep -E '^(X|Y|WIDTH|HEIGHT)=')"
  xdotool mousemove --window "$WINDOW" "$1" "$2"; sleep .2; xdotool mousedown 1; sleep .1
  for _ in 1 2 3 4; do xdotool mousemove_relative 5 5; sleep .05; done
  for _ in $(seq 100); do ! $3 || break; sleep .2; done # busy computers need longer
  sleep 1
  xdotool mousemove "$((X + WIDTH / 2 - 20))" "$((Y + HEIGHT / 2))"; sleep .2
  for _ in 1 2 3 4; do xdotool mousemove_relative 5 0; sleep .1; done
  [ -z "${4:-}" ] || shot "$4"
  xdotool mouseup 1
}
# dropped <number> <name> <original>...: this drop had these files, whole, and no others.
dropped() {
  local folder="$DROPS/$1" count; shift; count=$(($# / 2))
  [ -d "$folder" ] && [ "$(find "$folder" -type f | wc -l)" = "$count" ] || return 1
  while [ $# -gt 0 ]; do cmp "$folder/$1" "$2" || return 1; shift 2; done
}
# The fourth photo of the library. Its original is not here yet, so the first drag only fetches it.
drag 468 453 "originals_are 4"
until_ok "A drag of a photo that is not here yet fetches it" originals_are 4
FOURTH="$(newest)"
until_ok "The screen is quiet" still
[ -z "$(ls "$DROPS")" ] || { err "Something was dropped before the original was here"; exit 1; }
drag 468 453 "copies_are 1" drag
until_ok "Now the other program gets the photo with its name" dropped 1 IMG_9996.jpg "$FOURTH"
until_ok "The drag has ended" still
click 468 453; sleep .3
xdotool keydown ctrl; click 468 243; xdotool keyup ctrl; sleep .3
drag 468 243 "copies_are 3" drag-two
until_ok "Two selected photos arrive together" dropped 2 IMG_9998.jpg "$SECOND" IMG_9996.jpg "$FOURTH"
until_ok "The originals are still here" originals_are 4
kill "$TARGET"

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
