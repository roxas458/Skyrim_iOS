# Skyrim iOS 0.1.0 — Project Foundation

Unofficial experimental fork of [ttom795/Skyrim_Android](https://github.com/ttom795/Skyrim_Android).
Preserve upstream and third-party notices. See ../LICENSE.md. No release APKs, game assets,
generated game code or proprietary binaries are included.

## What works in source
- Separate native UIKit application target; arm64, iOS 15+, landscape, iPhone/iPad.
- MetalKit diagnostic surface and command-buffer clear.
- Non-executable 4 GiB virtual address-space reservation and first/last page read/write test.
  This is a feasibility probe, not the upstream guest allocator.
- Android and desktop files remain unchanged.

## Build
Requires macOS, Xcode with iOS SDK and CMake 3.22+.

    sh ios/build.sh iphoneos
    sh ios/build.sh iphonesimulator

Both builds are unsigned; device installation requires valid signing via Xcode.
The app shows diagnostics only, not the Skyrim menu or gameplay.
No game files are required for this stage. No JIT or special entitlements.
A successful compilation does not establish physical-device compatibility.

Portable memory probe test (64-bit macOS/Linux):

    cc -std=c11 -Wall -Wextra -Werror ios/src/runtime_probe.c ios/tests/probe_test.c -o /tmp/skyrim-ios-probe
    /tmp/skyrim-ios-probe

## Next: 0.2.0 ARM64 Runtime Migration
Audit upstream Linux-specific APIs and host/guest memory assumptions, Apple page size,
signals, threading and timing. Integrate only appropriately licensed runtime source.
Then evaluate DXVK + MoltenVK on real devices, including Vulkan portability restrictions.
Game-specific static code must be generated locally from lawfully usable inputs; do not redistribute it.
