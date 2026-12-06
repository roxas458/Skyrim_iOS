# Skyrim iOS 0.9.0 — iOS Validation Build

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

## Graphics diagnostic
MetalKit remains available without extra dependencies. For Vulkan, supply an
official static MoltenVK package (tested integration target: v1.2.11; not yet
compiled on our CI). The package is not vendored. See the upstream build guide:
https://github.com/KhronosGroup/MoltenVK/tree/v1.2.11

    MOLTENVK_PACKAGE=/absolute/path/to/Package/Latest/MoltenVK sh ios/build.sh iphoneos
    MOLTENVK_PACKAGE=/absolute/path/to/Package/Latest/MoltenVK sh ios/build.sh iphonesimulator

The package must contain the matching iOS ARM64 device/simulator slice and
Vulkan headers. Missing slices fail explicitly. A successful GPU transfer
test is not a game frame. See [graphics audit](docs/graphics-port.md).
DXVK portability changes are preparatory; DXVK is not linked.

## Import original game files
Use Import Skyrim folder in the app and select a locally accessible original 2011
PC installation. The app copies only required PE32 modules, optional original
configuration/input files, and Data into a private Application Support/Game directory.
It verifies the x86 PE headers, the TES4 master signature and three core BSA signatures.
It reports ESM/ESP/BSA counts and a SHA-1 prefix comparison for TESV.exe.
This is a basic format/fingerprint check, not a complete archive parser or proof of version.
Special Edition x64 executables are rejected. No patching or generation occurs on iOS.
Import is staged and validated before replacing the previous game; saves remain in
Documents/SkyrimPort/Documents/My Games/Skyrim/Saves, visible in Files.
Allow enough free space for the staged copy and any previous installation.
Do not distribute the imported game data. Generated code is not yet linked.
The guest path mapper rejects parent traversal and UNC paths, and maps Windows
user paths to the save root. Case-insensitive lookup and wildcard compatibility
are retained. The complete runtime filesystem remains unaudited; import rejects links.

## Audio
The diagnostic now builds bundled SDL2 statically and exposes Test audio.
It produces a quiet generated tone and reports whether the SDL queue drains.
Audio lifecycle state tracks interruptions, route changes and app inactivity.
Original XAudio2 and DirectSound receive iOS-specific changes and compile-only
checks. They are not yet linked to the game. See [audio audit](docs/audio-port.md).

## Touch and controllers
Open Test touch & controllers to inspect multi-touch XInput-style values,
analog movement and look, buttons, and a connected extended gamepad.
The diagnostic persists size, opacity and sensitivity. Original SDL input
and touch sources receive preliminary iOS changes, but the game overlay
is not linked. See [touch audit](docs/touch-port.md).

## Experimental game target
An opt-in private SkyrimIOSGame target links original runtime, local generated
modules, SDL2, DXVK and MoltenVK. It is separate from the default diagnostic.
No generated code or game binaries are committed or built in public CI.
Use only inputs and components you have rights to use; see the upstream license.
See [gameplay integration](docs/gameplay-port.md) for requirements and limitations.
Game target has not been compiled or run yet. The local build script requires
authorized matching inputs, generated source and a static MoltenVK package.

## Performance and integration checks
See [performance profiles and validation](docs/performance.md).
The private game target adds CPU-side frame metrics, 30/60 FPS pacing,
first-run or explicitly selected graphics presets and memory/thermal logs.
An independent manual DXVK compile check needs no game inputs.
No real-device measurements or successful game build have been recorded.

## Validation
The [0.9 validation plan](docs/validation-0.9.md) defines independent host,
device SDK, simulator SDK and DXVK compile checks. The validation request
triggers only when its marker changes on main, or via manual dispatch.
Logs are uploaded; no game binaries are published. Results must be reviewed
before claiming success.

## Build
Requires macOS, Xcode with iOS SDK and CMake 3.22+.

    sh ios/tests/run-host-tests.sh
    sh ios/build.sh iphoneos
    sh ios/build.sh iphonesimulator

Host tests also run on 64-bit Linux. GitHub Actions workflow is manual.
Both iOS builds are unsigned; device installation requires valid signing via Xcode.
The app shows diagnostics only, not the Skyrim menu or gameplay.
No game files are required for compilation or diagnostics. No JIT or special entitlements.
A successful compilation does not establish physical-device compatibility.

## Open work
- Validate the compile-only targets and runtime tests on macOS and iPhone.
- Audit remaining Win32 shims, guest synchronization, generated ARM64 code,
  lifecycle, filesystem paths, memory pressure and actual GPU compatibility.
- Next: fix actual validation failures, then test private game linkage and device launch before 1.0.
  Do not distribute proprietary game files or generated code.








## 0.9.1 integration fixture
See [Runtime integration](docs/runtime-integration-0.9.1.md). Build #5 passed; the new separate fixture attempts full runtime and MoltenVK linkage with synthetic guest code. Game launch is not verified.

## 0.9.2 startup validation
See [startup validation](docs/startup-0.9.2.md). The separate simulator fixture checks real startup glue and explicit rejection of missing, invalid, and mismatched synthetic inputs. Real game startup still requires authorized matching inputs.

## 0.9.3 private build
See [local private build](docs/private-build-0.9.3.md). Public CI validates input-record and metadata logic only; private game inputs and output never enter the public workflow. Actual private game build remains unverified.

## 0.9.4 gameplay test preparation
See [physical-device test guide](docs/gameplay-testing-0.9.4.md). The private target records local startup and presentation evidence. Public CI tests the writer/parser and device compile-only fixture, not private gameplay. Actual private build and iPhone testing remain required.

## 0.9.5 graphics execution
See [graphics execution test](docs/graphics-execution-0.9.5.md). The simulator fixture now requires actual graphics readback and presentation, not merely linking. Private game build and device gameplay remain blocked pending local authorized inputs.

## 0.9.6 module compatibility
See [local module compatibility](docs/module-compatibility-0.9.6.md). Read-only PE inspection and exact local input profiles; no real game execution is implied.

## 0.9.7 native compilation
See [native compilation preparation](docs/native-compilation-0.9.7.md). Shared private and synthetic target graph, local input revalidation and ARM64 link gate. Actual game-derived source remains a local prerequisite.

## 0.9.8 private IPA packaging
See [local IPA builder](docs/private-ipa-0.9.8.md). Windows packaging and staged first-launch bundle import; matching private native app and local receipt required. Actual game IPA remains unbuilt.

## 0.9.8.1 generation integration
See [generation integration](docs/generation-integration-0.9.8.1.md). Portable runner and actual discovery/lifting smoke test with independent synthetic files. Real game generation remains unverified.

## 0.9.8.2 private generation
See [private generation workflow](docs/private-generation-0.9.8.2.md). Local reviewed input gate, generated table validation and private build record. Real game input approval, compilation and execution remain pending.

## 0.9.8.3 input compatibility review
See [read-only input review](docs/input-review-0.9.8.3.md). Reference comparison and explicit separation of format checks from real input approval. No real-game approval is issued.

## 0.9.8.4 runtime compatibility
See [runtime compatibility scope](docs/runtime-compatibility-0.9.8.4.md). Actual host dispatcher and import resolver exercised on independent functions. No original PE loader or game execution is validated.

## 0.9.8.5 private build environment
See [private build environment](docs/private-environment-0.9.8.5.md). Windows tool inventory and trusted Mac public dependency setup, independently of any game input. Actual private host provisioning, compatibility and game execution remain pending.

## 0.9.8.6 native build preparation
See [native preparation](docs/native-preparation-0.9.8.6.md). Compile and package a public unsigned diagnostic IPA for device smoke testing, separate from the private game. No original game content or game startup is included.

## 0.9.8.8 device graphics integration
See [physical-device graphics test](docs/device-graphics-0.9.8.8.md). Independent DXVK/MoltenVK graphics IPA with exportable device report. Real device graphics execution is pending user validation.

## 0.9.9 game engine integration (initial)
See [loader and dependency integration](docs/game-engine-0.9.9.md). Canonical inputs, PE image bounds and linked entry checks, and read-only dependency inventory. Physical-device synthetic graphics passed; original engine integration remains blocked.

## 0.9.9.1 engine import compatibility
See [import coverage review](docs/engine-import-0.9.9.1.md). Read-only normal/delay import comparison, TLS metadata and fail-closed unsupported authentication on iOS. No real-game execution or generation approval.

## 0.9.9.2 runtime import validation
See [observed runtime registry](docs/runtime-import-0.9.9.2.md). Full synthetic iOS simulator registration fixture, representative clock/heap ABI, and local read-only export metadata comparison. No original game execution or authentication validation.
