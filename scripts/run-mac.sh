#!/bin/bash
# Run the Catalyst build. Game data comes from the player's installed Skyrim.app, so nothing
# is copied. stderr goes to ~/Documents/fnv.log, not to this terminal.
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="$ROOT/build-catalyst/Skyrim_iOS.app"
export SKYRIM_ROOT="${SKYRIM_ROOT:-$HOME/Applications/Skyrim.app/Contents/Resources/GameData}"
[ -d "$APP" ] || { echo "not built yet: $APP" >&2; echo "build it first: scripts/build-mac.sh" >&2; exit 1; }
[ -d "$SKYRIM_ROOT" ] || { echo "no game data: $SKYRIM_ROOT" >&2; exit 1; }
echo "SKYRIM_ROOT=$SKYRIM_ROOT"
echo "log: $HOME/Documents/fnv.log"
exec "$APP/Contents/MacOS/Skyrim_iOS" "$@"
