#!/bin/bash
# Mac Catalyst build: the same app that ships to the iPad, in a window on the Mac.
# The repository root is found from this script, so the tree can be moved or cloned anywhere.
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# Respect an explicitly selected Xcode, otherwise use the system selection.
if ! xcrun --sdk macosx --show-sdk-path >/dev/null 2>&1; then
    echo "Select a full Xcode installation with xcode-select or DEVELOPER_DIR." >&2
    exit 1
fi
[ -x /opt/homebrew/bin/brew ] && eval "$(/opt/homebrew/bin/brew shellenv)"

# Inputs that live outside the repository: the translated sources, the player's own TESV.exe,
# and the prebuilt codec/ffmpeg prefixes. Override any of them from the environment.
GEN="${SKYRIM_GENERATED:-$HOME/Library/Caches/skyrim-macos/translate-d97eb0cc0cee/generated}"
EXE="${SKYRIM_EXE:-$HOME/Applications/Skyrim.app/Contents/Resources/GameData/TESV.exe}"
DEPS="${SKYRIM_DEPS:-$ROOT/deps}"
CACHE="${SKYRIM_OBJCACHE:-$ROOT/build/objcache-catalyst}"

for p in "$GEN" "$EXE" "$DEPS/codecs-cat/prefix" "$DEPS/ffmpeg-cat"; do
    [ -e "$p" ] || { echo "missing: $p" >&2; exit 1; }
done

echo "root:     $ROOT"
echo "start:     $(date '+%H:%M:%S')"
cd "$ROOT" || exit 1
python3 tools/build_ios.py game --catalyst \
    --generated "$GEN" --exe "$EXE" \
    --codec-prefix "$DEPS/codecs-cat/prefix" --ffmpeg-prefix "$DEPS/ffmpeg-cat" \
    --cache "$CACHE" --out "$ROOT/build-catalyst" --jobs "${JOBS:-3}"
rc=$?
echo "exit=$rc  finished $(date '+%H:%M:%S')"
exit $rc
