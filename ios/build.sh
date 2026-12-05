#!/bin/sh
set -eu
cd "$(dirname "$0")"
sdk=${1:-iphoneos}
case "$sdk" in
  iphoneos|iphonesimulator) ;;
  *) echo "Usage: sh ios/build.sh [iphoneos|iphonesimulator]" >&2; exit 2 ;;
esac
test "$(uname -s)" = Darwin || { echo "macOS with Xcode is required" >&2; exit 1; }
mode=OFF
library=
include=
if [ -n "${MOLTENVK_PACKAGE:-}" ]; then
  library=$(python3 tools/select_moltenvk.py "$MOLTENVK_PACKAGE" "$sdk" library)
  include=$(python3 tools/select_moltenvk.py "$MOLTENVK_PACKAGE" "$sdk" include)
  mode=ON
fi
cmake -S . -B "build/$sdk" -G Xcode \
  -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT="$sdk" \
  -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 \
  -DCMAKE_XCODE_ATTRIBUTE_CODE_SIGNING_ALLOWED=NO \
  -DIOS_ENABLE_MOLTENVK="$mode" -DMOLTENVK_LIBRARY="$library" -DMOLTENVK_INCLUDE="$include"
cmake --build "build/$sdk" --config Release --target SkyrimIOS --parallel 2
