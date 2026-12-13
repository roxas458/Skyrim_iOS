#!/bin/bash
# Unsigned IPA for iPhone and iPad. Same sources as the Catalyst build; the root is found from this
# script, so the tree can be moved or cloned anywhere.
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [ "$#" -gt 1 ] || { [ "$#" -eq 1 ] && [ "$1" != "--check-only" ]; }; then
    echo "Usage: scripts/build-ios.sh [--check-only]" >&2
    exit 2
fi
cd "$ROOT" || exit 1
if [ -x /opt/homebrew/bin/brew ]; then
    eval "$(/opt/homebrew/bin/brew shellenv)"
fi
EXE="${SKYRIM_EXE:-$HOME/Applications/Skyrim.app/Contents/Resources/GameData/TESV.exe}"
DEPS="${SKYRIM_DEPS:-$ROOT/deps}"
CACHE="${SKYRIM_OBJCACHE_IOS:-$ROOT/build/objcache-ios}"

echo "root:   $ROOT"
echo "start:  $(date '+%H:%M:%S')"
python3 tools/build_ios.py game "$@" \
    --exe "$EXE" \
    --codec-prefix "$DEPS/codecs-ios/prefix" --ffmpeg-prefix "$DEPS/ffmpeg-ios" \
    --cache "$CACHE" --jobs "${JOBS:-3}"
rc=$?
echo "exit=$rc  finished $(date '+%H:%M:%S')"
if [ "$rc" -eq 0 ] && [ "$#" -eq 0 ]; then
    python3 tools/verify_ipa.py build/Skyrim_iOS.ipa --target game --receipt build/game-validation.json || exit 1
    ls -lh "$ROOT/build/Skyrim_iOS.ipa"
fi
exit "$rc"
