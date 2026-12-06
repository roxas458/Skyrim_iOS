#!/bin/sh
set -eu
cd "$(dirname "$0")"
test "$(uname -s)" = Darwin || { echo "macOS with Xcode is required" >&2; exit 1; }
sdk=${1:-iphoneos}
target=${2:-SkyrimIOSIntegration}
case "$target" in SkyrimIOSIntegration|SkyrimIOSStartupFixture) ;; *) exit 2;; esac
case "$sdk" in iphoneos|iphonesimulator) ;; *) exit 2;; esac
: "${MOLTENVK_PACKAGE:?Provide a compatible static MoltenVK package}"
library=$(python3 tools/select_moltenvk.py "$MOLTENVK_PACKAGE" "$sdk" library)
include=$(python3 tools/select_moltenvk.py "$MOLTENVK_PACKAGE" "$sdk" include)
cmake -S . -B "build/integration-$sdk" -G Xcode -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT="$sdk" -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 -DCMAKE_XCODE_ATTRIBUTE_CODE_SIGNING_ALLOWED=NO -DIOS_RUNTIME_INTEGRATION=ON -DIOS_REGISTRY_FIXTURE="${IOS_REGISTRY_FIXTURE:-OFF}" -DIOS_ENABLE_MOLTENVK=ON -DMOLTENVK_LIBRARY="$library" -DMOLTENVK_INCLUDE="$include"
cmake --build "build/integration-$sdk" --config Release --target "$target" --parallel 2
