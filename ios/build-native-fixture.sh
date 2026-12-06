#!/bin/sh
set -eu
cd "$(dirname "$0")"
test "$(uname -s)" = Darwin || { echo "macOS with Xcode is required" >&2; exit 1; }
sdk=iphoneos
: "${MOLTENVK_PACKAGE:?Provide a compatible static MoltenVK package}"
library=$(python3 tools/select_moltenvk.py "$MOLTENVK_PACKAGE" "$sdk" library)
include=$(python3 tools/select_moltenvk.py "$MOLTENVK_PACKAGE" "$sdk" include)
build=build/native-fixture-iphoneos
cmake -S . -B "$build" -G Xcode -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT="$sdk" \
  -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 \
  -DCMAKE_XCODE_ATTRIBUTE_CODE_SIGNING_ALLOWED=NO -DIOS_NATIVE_COMPILE_FIXTURE=ON \
  -DSKYRIM_IOS_GAME=OFF -DIOS_RUNTIME_INTEGRATION=OFF \
  -DIOS_ENABLE_MOLTENVK=ON -DMOLTENVK_LIBRARY="$library" -DMOLTENVK_INCLUDE="$include"
cmake --build "$build" --config Release --target SkyrimIOSNativeCompileFixture --parallel 2
APP=$(find "$build" -name SkyrimIOSNativeCompileFixture.app -type d -print -quit)
test -n "$APP"
EXE="$APP/SkyrimIOSNativeCompileFixture"
xcrun lipo "$EXE" -verify_arch arm64
xcrun vtool -show-build "$EXE" | tee "$build/platform.log"
grep -Eq 'platform[[:space:]]+IOS$' "$build/platform.log"
plutil -lint "$APP/Info.plist"
test "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$APP/Info.plist")" = org.skyrimport.ios.nativefixture
test "$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP/Info.plist")" = 0.9.7
xcrun nm -gU "$EXE" > "$build/symbols.log"
for role in exe d3dx9 bink x3da; do
  grep -Eq "[[:space:]]_g_fn_table_$role$" "$build/symbols.log"
  grep -Eq "[[:space:]]_g_fn_count_$role$" "$build/symbols.log"
done
echo "PASS: ARM64 iOS target linked all four independent synthetic module tables. No game execution."
