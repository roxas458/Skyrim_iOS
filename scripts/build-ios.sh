#!/bin/bash
# Unsigned IPA for the iPad. Same sources as the Catalyst build; the root is found from this
# script, so the tree can be moved or cloned anywhere.
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# Respect an explicitly selected Xcode, otherwise use the system selection.
if ! xcrun --sdk iphoneos --show-sdk-path >/dev/null 2>&1; then
    echo "Select a full Xcode installation with xcode-select or DEVELOPER_DIR." >&2
    exit 1
fi
[ -x /opt/homebrew/bin/brew ] && eval "$(/opt/homebrew/bin/brew shellenv)"

GEN="${SKYRIM_GENERATED:-$HOME/Library/Caches/skyrim-macos/translate-d97eb0cc0cee/generated}"
EXE="${SKYRIM_EXE:-$HOME/Applications/Skyrim.app/Contents/Resources/GameData/TESV.exe}"
DEPS="${SKYRIM_DEPS:-$ROOT/deps}"
CACHE="${SKYRIM_OBJCACHE_IOS:-$ROOT/build/objcache-ios}"

for p in "$GEN" "$EXE" "$DEPS/codecs-ios/prefix" "$DEPS/ffmpeg-ios"; do
    [ -e "$p" ] || { echo "missing: $p" >&2; exit 1; }
done

echo "root:   $ROOT"
echo "start:  $(date '+%H:%M:%S')"
cd "$ROOT" || exit 1
python3 tools/build_ios.py game \
    --generated "$GEN" --exe "$EXE" \
    --codec-prefix "$DEPS/codecs-ios/prefix" --ffmpeg-prefix "$DEPS/ffmpeg-ios" \
    --cache "$CACHE" --jobs "${JOBS:-3}"
rc=$?
echo "exit=$rc  finished $(date '+%H:%M:%S')"
ls -lh "$ROOT/build/"*.ipa 2>/dev/null
exit $rc
