#!/bin/sh
set -eu
cd "$(dirname "$0")"
test "$(uname -s)" = Darwin || { echo "macOS with Xcode is required" >&2; exit 1; }
sdk=${1:-iphoneos}
case "$sdk" in iphoneos|iphonesimulator) ;; *) exit 2;; esac
: "${MOLTENVK_PACKAGE:?Provide a local static MoltenVK package}"
: "${IOS_GAME_DIR:?Provide matching authorized local game inputs}"
: "${IOS_GEN_DIR:?Provide matching local generated source directory}"
: "${IOS_AUTHORIZED_GAME_INPUTS:?Confirm rights to all runtime and generated inputs}"
test "$IOS_AUTHORIZED_GAME_INPUTS" = YES || exit 2
library=$(python3 tools/select_moltenvk.py "$MOLTENVK_PACKAGE" "$sdk" library)
include=$(python3 tools/select_moltenvk.py "$MOLTENVK_PACKAGE" "$sdk" include)
game=$(cd "$IOS_GAME_DIR" && pwd)
gen=$(cd "$IOS_GEN_DIR" && pwd)
cmake -S . -B "build/game-$sdk" -G Xcode \
  -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT="$sdk" -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 -DCMAKE_XCODE_ATTRIBUTE_CODE_SIGNING_ALLOWED=NO \
  -DSKYRIM_IOS_GAME=ON -DIOS_AUTHORIZED_GAME_INPUTS=ON -DIOS_GAME_DIR="$game" -DIOS_GEN_DIR="$gen" \
  -DIOS_ENABLE_MOLTENVK=ON -DMOLTENVK_LIBRARY="$library" -DMOLTENVK_INCLUDE="$include"
cmake --build "build/game-$sdk" --config Release --target SkyrimIOSGame --parallel 2
