#!/usr/bin/env bash
# Runs a command with an unlocked keyring of its own: a private D-Bus session, a
# temporary HOME and the password "test". The keyring of the user is never touched.
# Build first: with the temporary HOME, dotnet would download all packages again.
# Usage: scripts/linux/with-keyring.sh <command...>
set -euo pipefail
[ $# -gt 0 ] || { echo "usage: with-keyring.sh <command...>" >&2; exit 2; }
for tool in dbus-run-session gnome-keyring-daemon dbus-send; do
  command -v "$tool" >/dev/null || { echo "with-keyring.sh: $tool is missing" >&2; exit 1; }
done
TEMP_HOME="$(mktemp -d "${TMPDIR:-/tmp}/msp-keyring.XXXXXX")"
trap 'rm -rf -- "$TEMP_HOME"' EXIT
mkdir -m 700 "$TEMP_HOME/run"
export HOME="$TEMP_HOME" XDG_RUNTIME_DIR="$TEMP_HOME/run"
unset XDG_DATA_HOME XDG_CONFIG_HOME XDG_CACHE_HOME XDG_STATE_HOME GNOME_KEYRING_CONTROL DBUS_SESSION_BUS_ADDRESS
dbus-run-session -- bash -c '
  set -euo pipefail
  printf test | gnome-keyring-daemon --daemonize --unlock --components=secrets >/dev/null
  for i in $(seq 50); do
    if dbus-send --session --print-reply --dest=org.freedesktop.DBus / org.freedesktop.DBus.NameHasOwner \
        string:org.freedesktop.secrets | grep -q "boolean true"; then
      # The tests compare this with the bus they are on, so they cannot reach a real keyring.
      export MYSYNOLOGYPHOTOS_TEST_BUS="$DBUS_SESSION_BUS_ADDRESS"
      "$@"; exit
    fi
    sleep 0.1
  done
  echo "with-keyring.sh: the keyring did not start" >&2; exit 1' bash "$@"
