#!/bin/sh
# Local-only private build. Never upload game-derived binaries or input snapshots.
set -eu
caller=$(pwd)
cd "$(dirname "$0")"
test "$(uname -s)" = Darwin || { echo "macOS with Xcode is required" >&2; exit 1; }
sdk=${1:-iphoneos}
case "$sdk" in iphoneos|iphonesimulator) ;; *) exit 2;; esac
: "${MOLTENVK_PACKAGE:?Provide a local static MoltenVK package}"
: "${IOS_GAME_DIR:?Provide matching authorized local game inputs}"
: "${IOS_GEN_DIR:?Provide matching authorized local generated source}"
: "${IOS_INPUT_RECORD:?Provide reviewed local input snapshot}"
test "${IOS_AUTHORIZED_GAME_INPUTS:-}" = YES || { echo "Confirm rights to all inputs with IOS_AUTHORIZED_GAME_INPUTS=YES" >&2; exit 2; }
# Absolute paths preserve meaning after changing to the iOS source directory.
case "$IOS_GAME_DIR:$IOS_GEN_DIR:$IOS_INPUT_RECORD:$MOLTENVK_PACKAGE" in /*:/*:/*:/*) ;; *) echo "Use absolute paths for all local inputs" >&2;exit 2;;esac
xcrun --sdk "$sdk" --show-sdk-path >/dev/null
game=$(cd "$IOS_GAME_DIR" && pwd)
gen=$(cd "$IOS_GEN_DIR" && pwd)
library=$(python3 tools/select_moltenvk.py "$MOLTENVK_PACKAGE" "$sdk" library)
include=$(python3 tools/select_moltenvk.py "$MOLTENVK_PACKAGE" "$sdk" include)
build="build/private-game-$sdk"
# Refuse an accidental cached fixture configuration; private inputs stay local.
mkdir -p "$build/private"
python3 tools/game_manifest.py --game-dir "$game" --gen-dir "$gen" --record "$IOS_INPUT_RECORD" --out "$build/private/game_manifest.h"
cmake -S . -B "$build" -G Xcode \
  -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT="$sdk" -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 -DCMAKE_XCODE_ATTRIBUTE_CODE_SIGNING_ALLOWED=NO \
  -DSKYRIM_IOS_GAME=ON -DIOS_NATIVE_COMPILE_FIXTURE=OFF -DIOS_RUNTIME_INTEGRATION=OFF -DIOS_AUTHORIZED_GAME_INPUTS=ON -DIOS_GAME_DIR="$game" -DIOS_GEN_DIR="$gen" \
  -DIOS_INPUT_RECORD="$IOS_INPUT_RECORD" -DIOS_ENABLE_MOLTENVK=ON -DMOLTENVK_LIBRARY="$library" -DMOLTENVK_INCLUDE="$include"
cmake --build "$build" --config Release --target SkyrimIOSGame --parallel "${IOS_BUILD_JOBS:-2}"
APP="$build/Release-$sdk/SkyrimIOSGame.app"
if [ ! -d "$APP" ]; then APP=$(find "$build" -name SkyrimIOSGame.app -type d -print -quit); fi
test -n "$APP" && test -d "$APP"
sh tools/verify-private-bundle.sh "$APP" "$sdk"
if [ "$sdk" = iphoneos ]; then
  python3 tools/private_ipa.py receipt --app "$APP" --game-dir "$game" --gen-dir "$gen" --record "$IOS_INPUT_RECORD" --out "$build/private/ipa-receipt.json"
  printf 'Local packaging receipt: %s/%s/private/ipa-receipt.json\\n' "$(pwd)" "$build"
fi
printf '\nPrivate unsigned application: %s/%s\n' "$(pwd)" "$APP"
printf 'Local Xcode project: %s/%s/SkyrimIOS.xcodeproj\n' "$(pwd)" "$build"
echo "Use authorized local signing in Xcode. No IPA, release upload, or device test is implied."
