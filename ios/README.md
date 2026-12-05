# Skyrim iOS 0.2.0 — ARM64 Runtime Migration

Unofficial experimental fork of [ttom795/Skyrim_Android](https://github.com/ttom795/Skyrim_Android).
Preserve upstream and third-party notices. See ../LICENSE.md. No game assets,
generated game code or proprietary binaries are included.

## Migration scope
- Native UIKit/MetalKit diagnostic app; arm64, iOS 15+, landscape, iPhone/iPad.
- Data-only 4 GiB virtual guest range, protected 64 KiB null guard, actual host page-size check.
- Diagnostic links the existing runtime heap and x87 implementation, validates allocation,
  reallocation, zero-filled VirtualAlloc reuse, floating-point round trips and two pthreads.
- Darwin compatibility for thread IDs and stat timestamps; Android-only affinity storage
  guarded; Linux profiler and signal watchdog disabled on iOS. Use Instruments.
- Darwin VirtualAlloc release explicitly clears memory. Physical page reclamation remains
  an optimization task; a 4 GiB virtual reservation does not imply 4 GiB physical RAM.
- Runtime main, kernel32, dispatch and profiler are compile-only targets, not the game.
- Android/desktop branches retain their behavior. No generated game code is compiled yet.

## Build
Requires macOS, Xcode with iOS SDK and CMake 3.22+.

    sh ios/tests/run-host-tests.sh
    sh ios/build.sh iphoneos
    sh ios/build.sh iphonesimulator

Host tests also run on 64-bit Linux. GitHub Actions workflow is manual.
Both iOS builds are unsigned; device installation requires valid signing via Xcode.
The app shows diagnostics only, not the Skyrim menu or gameplay.
No game files are required for this stage. No JIT or special entitlements.
A successful compilation does not establish physical-device compatibility.

## Open work
- Validate the compile-only targets and runtime tests on macOS and iPhone.
- Audit remaining Win32 shims, guest synchronization, generated ARM64 code,
  lifecycle, filesystem paths, memory pressure and actual GPU compatibility.
- Next: 0.3.0 Metal Graphics Integration: evaluate DXVK + MoltenVK, including
  Vulkan portability restrictions. Do not distribute proprietary game files or generated code.
