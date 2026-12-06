#!/bin/sh
# Package the public diagnostic target only, never a private game target.
set -eu
test "$(uname -s)" = Darwin || { echo "macOS is required" >&2; exit 1; }
test "$#" -eq 1 || { echo "Usage: sh ios/tools/package-diagnostic.sh /absolute/output.ipa" >&2; exit 2; }
case "$1" in /*.ipa) ;; *) echo "Use a new absolute IPA path" >&2; exit 2;; esac
out="$1"
test ! -e "$out" && test ! -L "$out" || { echo "Output already exists" >&2; exit 2; }
cd "$(dirname "$0")/.."
app="$PWD/build/iphoneos/Release-iphoneos/SkyrimIOS.app"
test -d "$app" || { echo "Build the public diagnostic target first" >&2; exit 1; }
sh tools/verify_bundle.sh "$app" iphoneos
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT HUP INT TERM
mkdir "$stage/Payload"
# Keep the diagnostic separate from any future game install and its save container.
copy="$stage/Payload/SkyrimIOS.app"
ditto "$app" "$copy"
plist="$copy/Info.plist"
pb=/usr/libexec/PlistBuddy
"$pb" -c 'Set :CFBundleIdentifier org.skyrimport.ios.diagnostic' "$plist"
"$pb" -c 'Set :CFBundleDisplayName Skyrim iOS Diagnostic' "$plist"
"$pb" -c 'Set :CFBundleName Skyrim iOS Diagnostic' "$plist"
plutil -lint "$plist"
# The build is unsigned. Refuse an unexpected signature rather than modifying it.
test ! -e "$copy/_CodeSignature"
test ! -e "$copy/embedded.mobileprovision"
python3 tools/diagnostic_ipa.py pack --payload "$stage/Payload" --out "$out"
echo "Public diagnostic IPA prepared; no game content, signing or device test."
