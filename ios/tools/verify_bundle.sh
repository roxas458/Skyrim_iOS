#!/bin/sh
set -eu
app=${1:?app directory required}
sdk=${2:?SDK required}
case "$sdk" in iphoneos|iphonesimulator) ;; *) exit 2;; esac
plist="$app/Info.plist"
plutil -lint "$plist"
exe=$(/usr/libexec/PlistBuddy -c 'Print CFBundleExecutable' "$plist")
test "$exe" = SkyrimIOS
test "$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$plist")" = 0.9.0
test "$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$plist")" = 9
xcrun lipo -verify_arch arm64 "$app/$exe"
xcrun lipo -info "$app/$exe"
platform=$(xcrun vtool -show-build "$app/$exe")
printf '%s\n' "$platform"
case "$sdk" in
iphoneos) printf '%s\n' "$platform" | grep -Eq 'platform[[:space:]]+IOS$';;
iphonesimulator) printf '%s\n' "$platform" | grep -Eq 'platform[[:space:]]+IOSSIMULATOR$';;
esac
xcrun otool -L "$app/$exe"
echo "Bundle architecture and platform validated; unsigned, not device-tested."
