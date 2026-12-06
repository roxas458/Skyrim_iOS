#!/bin/sh
set -eu
app=${1:?app directory required}
sdk=${2:?SDK required}
case "$sdk" in iphoneos|iphonesimulator) ;; *) exit 2;; esac
plist="$app/Info.plist"
plutil -lint "$plist"
test "$(/usr/libexec/PlistBuddy -c 'Print CFBundleExecutable' "$plist")" = SkyrimIOSGame
test "$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$plist")" = 0.9.3
test "$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$plist")" = 12
exe="$app/SkyrimIOSGame"
xcrun lipo "$exe" -verify_arch arm64
platform=$(xcrun vtool -show-build "$exe")
printf '%s\n' "$platform"
case "$sdk" in
iphoneos) printf '%s\n' "$platform" | grep -Eq 'platform[[:space:]]+IOS$';;
iphonesimulator) printf '%s\n' "$platform" | grep -Eq 'platform[[:space:]]+IOSSIMULATOR$';;
esac
# Source sets are linked privately, never bundled as separate game resources.
if find "$app" -type f \( -iname '*.exe' -o -iname '*.dll' -o -iname '*.bsa' -o -iname '*.esm' -o -iname '*.esp' -o -iname '*.c' \) -print | grep -q .; then
    echo "Unexpected loose game input or generated source in app bundle" >&2;exit 1
fi
echo "Bundle metadata verified; not a signing or gameplay test."
