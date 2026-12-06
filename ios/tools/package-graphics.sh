#!/bin/sh
# Package the independent graphics fixture, never the game or simulator.
set -eu
test "$(uname -s)" = Darwin
test "$#" -eq 1
case "$1" in /*.ipa) ;; *) echo "Use a new absolute IPA path" >&2; exit 2;; esac
out="$1"
test ! -e "$out" && test ! -L "$out"
cd "$(dirname "$0")/.."
app="$PWD/build/integration-iphoneos/Release-iphoneos/SkyrimIOSIntegration.app"
test -d "$app"
exe="$app/SkyrimIOSIntegration"
plist="$app/Info.plist"
plutil -lint "$plist"
test "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$plist")" = org.skyrimport.ios.integration
test "$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$plist")" = 0.9.8.8
xcrun lipo "$exe" -verify_arch arm64
xcrun vtool -show-build "$exe" | grep -Eq 'platform[[:space:]]+IOS$'
test ! -e "$app/_CodeSignature"
test ! -e "$app/embedded.mobileprovision"
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT HUP INT TERM
mkdir "$stage/Payload"
ditto "$app" "$stage/Payload/SkyrimIOSIntegration.app"
python3 tools/diagnostic_ipa.py pack --graphics --payload "$stage/Payload" --out "$out"
echo "Public unsigned device graphics IPA; device execution not verified."
