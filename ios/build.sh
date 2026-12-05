#!/bin/sh
set -eu
cd "$(dirname "$0")"
sdk=${1:-iphoneos}
case "$sdk" in
  iphoneos|iphonesimulator) ;;
  *) echo "Usage: sh ios/build.sh [iphoneos|iphonesimulator]" >&2; exit 2 ;;
esac
test "$(uname -s)" = Darwin || { echo "macOS with Xcode is required" >&2; exit 1; }
cmake -S . -B "build/$sdk" -G Xcode \
  -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT="$sdk" \
  -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 \
  -DCMAKE_XCODE_ATTRIBUTE_CODE_SIGNING_ALLOWED=NO
cmake --build "build/$sdk" --config Release
