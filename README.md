# Skyrim_iOS — Native Skyrim for iPhone and iPad

> An independent, community-developed continuation of [Arefaris/skyrim-ios (SKYgame)](https://github.com/Arefaris/skyrim-ios), maintained by [roxas458](https://github.com/roxas458).

## About the project

Skyrim_iOS builds on Arefaris's original iOS port rather than starting from scratch. Our goal is to improve performance, frame pacing, memory usage, thermal behavior, mobile controls, and the launcher experience while preserving compatibility with the original game and existing port features.

**Skyrim_iOS is based on the source code of [Arefaris/skyrim-ios (SKYgame)](https://github.com/Arefaris/skyrim-ios).** The original implementation, commit history, third-party credits and applicable license notices are preserved. This project is unofficial and is not affiliated with Bethesda or Valve.

**Development build based on 0.4.0.1.** Xcode host, diagnostic IPA and Catalyst checks passed on Apple Silicon. Physical device testing is pending. Screenshots and performance figures below come from upstream. There are no new iPhone 13 measurements yet.

The ready menu opens **Play**, **Settings**, **Game Files**, **Save Manager**, **Mod Manager**, **Performance**, **Support** and **About**. Game Files can recheck the executable and inspect standard ESM and BSA headers. Performance stores a 30 or 60 FPS ceiling. Low Power Mode and serious heat can lower the effective target. Render scale changes take effect on launch.

**Protect your saves before updating.** Use Save Manager to export an LE save and its matching companion files to a location outside the app. Restore creates a separate copy. The automatic launch backup rotates on a subsequent Play, and a Cloud download keeps the previous local version of the affected slot. Manual backups stay in the app container until exported. Deleting the app can remove all local copies.

[Installation and updates](docs/INSTALL.md) · [Сводка изменений, результаты тестов и проверка на iPhone 13](docs/IOS-STABILITY-RU.md) · [Предыдущий аудит](docs/IOS-AUDIT-0.4.0.1-RU.md) · [Portable checks](docs/portable-ci.md)

## Technical overview

A native `arm64` iOS and iPadOS port of **The Elder Scrolls V: Skyrim** (32-bit DirectX 9 "Oldrim", build `1.9.32.0.8`, Steam AppID `72850`), built by **static recompilation**: the game's x86 machine code is translated to C ahead of time and compiled directly into the app, so nothing is emulated or JIT-compiled at runtime. Direct3D 9 translates straight to **Metal** — no Wine, no DXVK, no MoltenVK, one layer.

**Bring your own game.** The IPA needs your original installation, including the matching executable and `Data/`. It contains native code generated from your executable. Keep the IPA, translation and any private build inputs out of public releases and source control.

---

## Upstream screenshots

| iOS Launcher | In-Game Gameplay (Riverwood) |
|---|---|
| ![SKYgame iOS Launcher](docs/assets/launcher.jpg) | ![Skyrim Gameplay on iPad with Touch Controls](docs/assets/gameplay-riverwood.jpg) |

---

## Inherited features

- **Built-in iOS Launcher & Auto-Unpacker (`Skyrim_iOS`):**
  - Supports **two installation methods**: copy your own PC Skyrim installation via Files / Finder / USB, or sign in via Steam (**Password + Steam Guard** or **QR Code**) directly in the launcher to download your owned Steam depots.
  - Built-in **SteamStub v2.1 unpacker** automatically unpacks `TESV.exe` on-device when needed and verifies executable integrity.
- **Built-In Mod Organizer (MO2-Style VFS) & Nexus Mods Browser:**
  - Non-destructive **Win32 Virtual File System (`mod_vfs.c`)** inside the host shim keeps each mod isolated under `Mods/mods/` so vanilla `Data/` stays untouched; higher-priority mods win file conflicts cleanly without overwriting originals.
  - Built-in **Nexus Mods Browser** (`WKWebView`): browse Skyrim LE mods directly in the **Mods** menu and tap **Manual Download** (or `nxm://` with an optional Keychain-stored Nexus API key) to download `.zip`, `.7z`, and `.rar` archives automatically.
  - Step-by-step **FOMOD Installer Wizard** (`fomod/ModuleConfig.xml`) with preview images, option descriptions, and conditional flags, plus smart `Data/` root detection.
  - **Load Order & Conflict Inspector:** reorder mod priority and `.esm`/`.esp` plugins, topological **Auto-Sort** from TES4 `MAST` headers, missing-master warnings, Skyrim SE / SKSE DLL compatibility warnings, and per-mod file conflict inspection.
- **Direct BC1–BC5 → Hardware ASTC 4×4 Texture Pipeline & On-Device Cache:**
  - Apple GPUs without native desktop BC texture compression (such as **iPad A16**) transcode `DXT1/3/5`, `ATI1` (`BC4`), and `ATI2` (`BC5` normal maps) directly into hardware **`MTLPixelFormatASTC_4x4_LDR`** instead of decompressing to uncompressed RGBA8 in RAM.
  - At first launch on non-BC GPUs, the launcher builds a deduplicated **on-device ASTC disk cache** (`UserDocuments/textures_astc.cache`) from your BSA / DDS archives in parallel (with a progress bar and **Skip for Now** option), cutting runtime texture stalls and keeping memory footprint low.
- **One-Time Shader Precompilation & Sharded `MTLBinaryArchive` Pipeline Cache:**
  - At first launch, **Optimizing Shaders** extracts all unique DX9 shaders (`6,659` unique shaders across `Skyrim - Shaders.bsa`) and compiles them in parallel into Metal's system source cache (with a progress bar and **Skip for Now** button).
  - Pipelines are built synchronously on first sight (eliminating missing/popping geometry) and persisted across sessions into write-once **sharded `MTLBinaryArchive` files** (`UserDocuments/pipelines_cache/*.metallib`) when the app enters the background.
- **MetalFX Spatial Upscaling & Full Graphics Settings:**
  - Built-in **Graphics Settings** screen in both the launcher and in-game pause overlay: render scale slider, **MetalFX** spatial upscaler or native scaling, anti-aliasing (`Off`, `FXAA`, `SMAA`), camera sensitivity, and direct `SkyrimPrefs.ini` controls (`Low`, `Medium`, `High`, `Ultra` and `Custom` settings, texture detail, shadow resolution, shadow distance, anisotropic filtering, object/grass draw distances) — exposing settings Skyrim does not have an in-game menu for.
- **Customizable Touch Controls & Automatic Context Switching:**
  - Floating analog movement stick whose stick origin and touch activation zone can be moved **independently** in the layout editor.
  - Drag, resize, and hide any control with separate saved layouts for **gameplay** and **menus/journal**.
  - Automatic game-state detection switches instantly between gameplay, menus, journal, dialogue, lockpicking/loading screens, and native iOS text entry (character naming / console).
  - Ships per-device default control profiles (`ios/FNVLayoutProfiles.m`).
- **Steam Cloud Save Sync with Conflict Protection:**
  - The iOS Keychain stores the Steam session token. Steam Cloud syncs `.ess` files only. Keep matching `.skse` and `.skse_plugins.json` files with your exported save.
  - Configurable sync cap (autosaves/quicksaves + latest `3`, `5`, `10`, or `All` manual `.ess` saves) so tens of gigabytes of PC saves do not fill mobile storage.
  - **3-way conflict detection** against the last synced SHA-1 baseline: if saves differ on both the device and Steam Cloud, the launcher prompts **Keep Device Saves (Upload)**, **Use Steam Cloud Saves (Download)**, or **Don't Sync** before overwriting anything.
- **Low-Level Runtime Optimizations:**
  - Native ARM64 atomic intrinsics for `11,011` interlocked guest sites (`tools/translate/emit.py`, `rt.h`), lowered SSE ops (`sqrtps`, `psllw`, `packssdw`), lazy guest heap page allocation (~700 MB lower footprint), hardware `AVFoundation` video/audio decoding, and per-frame CPU/GPU/thermal diagnostics.

---

## Upstream performance baseline

Reported by Arefaris from tests on the original project's **iPad (`iPad15,7`, A16)** running **65% render scale** (`1534×1066` → `2360×1640` via MetalFX, `Low` graphics preset, `Half` textures, ASTC 4×4 cache + precompiled shader cache):

| Device / Build | Result |
|---|---|
| **iPad (`iPad15,7`, A16)** — Open world exploration & gameplay (`139s`, `8,015` frames, up to `1,360` draws/frame) | **57.6–58.6 FPS average**, **60.0 FPS median** (`71–89%` of windows locked at `≥ 58 FPS`, `94–98%` at `≥ 50 FPS`) |
| Frame timing (`iPad15,7`) | `8.3–9.3 ms` main-thread CPU average, `15.6–15.8 ms` GPU average, **thermal state `0`** (no throttling) |
| Resident RAM (`iPad15,7`) | **~1.4–1.7 GB** (`1,512 MB` avg, down from `~1.9+ GB` before ASTC 4×4) |
| **iPhone 15 (`iPhone15,4`, A16)** — Active gameplay (`162s`, `8,437` frames, up to `1,426` draws/frame, `65%` scale `1660×764` → `2556×1178` MetalFX, `Low`/`Half`, precompiled shaders, live ASTC 4×4 fallback) | **52.2 FPS average**, **52.6 FPS median** (`37.5%` at `≥ 58 FPS`, `60.0%` at `≥ 50 FPS`, `92.5%` at `≥ 40 FPS`), `12.3 ms` CPU / `15.1 ms` GPU avg, `~1.65 GB` RAM avg (`~2.1 GB` peak), `thermal=2`. Menus/Journal: **57.4 FPS avg**, **60.1 FPS median** |
| **Mac (Apple Silicon)** | Runs natively as a Mac Catalyst `.app` (`Skyrim_iOS.app`) |

> Reported by the upstream author; these are not independent Skyrim_iOS benchmarks and are not guaranteed across devices or OS versions.

---

## Installing `Skyrim_iOS.ipa` (End Users)

### Requirements
- **iPhone or iPad running iOS / iPadOS 18.0 or later**.
- **~15–16 GB of free storage** (for Skyrim game files + the on-device ASTC 4×4 texture cache on non-BC devices).
- **Your own legally owned copy of The Elder Scrolls V: Skyrim (2011, 32-bit LE, Steam AppID `72850`)**, patch `1.9.32.0.8`.
  > **Note:** **Special Edition** and **Anniversary Edition** (64-bit DirectX 11, AppID `489830`) are **not supported**.
- A sideloading / signing tool to install an unsigned IPA on your device (**AltStore**, **SideStore**, **Sideloadly**, **LiveContainer**, or **Xcode** with an Apple ID).

### Step 1: Install the App
1. Build **`Skyrim_iOS.ipa`** locally (see *Building from Source* below), or use a verified project release when available.
2. Sign and install `Skyrim_iOS.ipa` onto your iPhone or iPad using AltStore, SideStore, Sideloadly, LiveContainer, or Xcode.
3. Launch **Skyrim_iOS** once so iOS creates the app's `Documents` folder and displays the setup screen.

### Step 2: Add Your Copy of Skyrim (Choose One Method)

#### Option A — Copy Your Existing PC Installation (No Steam Sign-In)
1. On a PC with **Skyrim (2011, LE)** installed, locate your Skyrim folder containing `TESV.exe`, `Data/`, and `.ini` files.
2. Transfer those files into the app's `Skyrim` directory:
   ```text
   Files → On My iPad / iPhone → Skyrim_iOS → Skyrim/
     ├── TESV.exe
     ├── Data/            (Skyrim.esm, Update.esm, .bsa archives, DLCs)
     └── *.ini            (Skyrim_default.ini, etc.)
   ```
   You can copy them over USB using **Finder → iPad/iPhone → Files → Skyrim_iOS**, over AirDrop / Files app, or via `afcclient --container <bundle-id>` (`libimobiledevice`).
3. Return to the **Skyrim_iOS** launcher and tap **Recheck Folder**.
   - If your `TESV.exe` still has SteamStub DRM, the launcher unpacks it automatically on-device into the runnable binary.

#### Option B — Sign In with Steam (Password + Steam Guard or QR Code)
1. Open **Skyrim_iOS** — the launcher displays a **Sign In with Steam** card with two modes:
   - **Password + Steam Guard** *(works directly on a single iPhone)*: enter your Steam username and password, then approve the login notification in the **Steam Mobile App** on your phone (or enter the 5-character Steam Guard code / email code).
     - Your password is encrypted in-memory with Steam's ≥2048-bit RSA public key (`PKCS#1`), wiped immediately from memory and UI fields (`UITextField` & UTF-8 buffer) before the request is sent, and is **never** stored anywhere.
   - **QR Code** *(great for iPad)*: scan the QR code using the **Steam Mobile App** on your phone.
   - Both methods authenticate directly over HTTPS/WSS (`api.steampowered.com` / Valve CM WebSockets), and only the resulting session refresh token is stored in the **device-only iOS Keychain** (`AfterFirstUnlockThisDeviceOnly`, excluded from backups) — and only after verifying your account owns Skyrim (2011, AppID `72850`).
2. Once license ownership (`72850`) is verified, **Skyrim_iOS** downloads the official depots straight from Steam's CDN servers, verifies chunk SHA-1 hashes, and unpacks `TESV.exe`. Downloads support pause/resume via checkpoints if interrupted.
3. *(Optional)* Signing in also enables **Steam Cloud Save Sync** in **Settings → Steam Cloud** (configure how many recent saves to sync: `3`, `5`, `10`, or `All`).

### Step 3: One-Time First-Launch Optimization
When game files are ready, the launcher runs one-time on-device optimization (you can tap **Skip for Now** at any time, though performance will be smoother if allowed to finish):
1. **Optimizing Textures** *(on devices without hardware BC texture support, such as iPad A16)*: converts game textures into hardware ASTC 4×4 (`UserDocuments/textures_astc.cache`, ~3.9 GB).
2. **Optimizing Shaders**: precompiles Skyrim's DX9 shaders into Metal's local shader cache (~3–4 minutes once per app installation/iOS update).

Once finished, tap **Play** to launch Skyrim.

---

## Building from Source

Choose a local **Apple Silicon Mac** with **Xcode** (iOS SDK) or a [manual private Codemagic build](docs/CODEMAGIC.md). Both game builds require your own compatible **Skyrim (2011) `TESV.exe`** and its translation. The steps below cover a local Mac.

Use the exact compatible executable for the generated sources. The local translation cache is keyed by the first 12 hex digits of its SHA-256. If using the existing Mac installer to produce the cache, use a **working copy** of your files. The installer moves the game into the Mac application bundle and normally deletes its build cache. Its `--keep-cache` option preserves the translation (see [Mac build notes](docs/MACOS-PORT.md)). For an existing translation, point `SKYRIM_GENERATED` at the directory containing `table.c`, `stubs.c` and `tu_*.c`, and `SKYRIM_EXE` at the matching executable. Keep those inputs private.

```sh
# Use the verified public codec archive, or build from source with
# python3 tools/build_codecs.py ios --out deps/codecs-ios
python3 tools/fetch_codecs.py ios --out deps/codecs-ios/prefix
bash scripts/build-ffmpeg-ios.sh                    # xWMA support, run once in a clean checkout
scripts/build-ios.sh --check-only                   # validate local inputs without invoking Xcode
scripts/build-ios.sh                                # build and verify unsigned build/Skyrim_iOS.ipa
```

The check inspects the pinned Ogg/Vorbis files, PE32 section bounds and required SKSE sites. A matching version string alone cannot establish compatibility. If the check reports an incompatible image, confirm that you selected the exact private input used to produce the translation before building. Custom translation paths still require independent confirmation of their provenance. A complete FFmpeg prefix at `deps/ffmpeg-ios` enables xWMA voices and music. Without it, the tool warns about missing audio. The build writes `build/game-validation.json` after package verification. Installing on a device requires signing. Neither a probe nor a successful package inspection establishes game startup.

For Mac Catalyst with its own prerequisites, use `scripts/build-mac.sh` and `scripts/run-mac.sh`. Set `SKYRIM_GENERATED` explicitly when using a non-default cache path.

---

## Touch Controls & Settings

- **Movement & Camera:** Left-side floating analog stick; right-half drag looks around; contextual main button adapts to gameplay and prompts.
- **Customization:** Open **Settings → Edit Layout** from the in-game overlay to drag, resize, reset, or hide buttons. Gameplay and Menu/Journal layouts are edited independently, and the **movement stick** and **stick activation zone** can be positioned separately.
- **Documentation:** [`docs/TOUCH-CONTROLS.md`](docs/TOUCH-CONTROLS.md), [`docs/TOUCH-SETTINGS.md`](docs/TOUCH-SETTINGS.md), [`docs/TOUCH-DESIGN.md`](docs/TOUCH-DESIGN.md).

---

## Tests

The portable checks use synthetic data. Metal and UIKit tests require Apple SDKs.

```sh
bash tests/run_ios_portable.sh              # input, dispatch, synchronization, ASTC and build checks
bash tests/run.sh                           # host probe: guest map, D3D COM, input
python3 tests/ios_layout_test.py            # touch layout, profiles, settings, INI presets
python3 tests/world_state_test.py           # world/load-screen/menu state transitions (+35 mutants)
python3 tests/ios_launcher_test.py          # Steam proto/VDF/LZMA/AES, SteamStub, Cloud planner, Shader prewarm
python3 tests/ios_mods_test.py              # MO2 VFS + Win32 file shims, libarchive, FOMOD, TES4 plugins, UI
python3 tests/astc_transcode_test.py        # real Metal GPU BC1-BC5 -> ASTC 4x4 & BSA cache tests
python3 tests/async_pipeline_test.py        # Metal synchronous pipeline compile & sharded binary archive
python3 tests/movie_draw_test.py            # movie FVF draw & Metal perf counters
python3 tests/inline_atomics_test.py        # native ARM64 atomics
python3 tests/sync_shims_test.py            # Win32 wait/event shims
python3 tests/virtual_alloc_test.py         # guest virtual memory allocator
```

---

## Further Documentation

| Document | Contents |
|---|---|
| [`docs/DEVELOPMENT.md`](docs/DEVELOPMENT.md) | Build entry points and working loop |
| [`docs/INSTALL.md`](docs/INSTALL.md) | Detailed sideloading & data container notes |
| [`docs/IOS-LAUNCHER.md`](docs/IOS-LAUNCHER.md) | Launcher architecture, Steam QR downloader & SteamStub unpacker |
| [`docs/PERFORMANCE-INVESTIGATION.md`](docs/PERFORMANCE-INVESTIGATION.md) | Frame-time breakdown and historical device profiling |
| [`docs/PORT-MAP.md`](docs/PORT-MAP.md) | Symbol mapping when bringing the iOS layer back |
| [`docs/MACOS-PORT.md`](docs/MACOS-PORT.md) | macOS base repository documentation |

---

## Credits

- **[roxas458](https://github.com/roxas458)** — Skyrim_iOS project owner and maintainer.
- **[Arefaris](https://github.com/Arefaris)** — original SKYgame iOS port developer and upstream project author.

The following upstream projects also provide foundational code:

| Project | Author | What it provides |
|---|---|---|
| **[Fallout-NV-MacOS](https://github.com/thetheoryofR/Fallout-NV-MacOS)** | **thetheoryofR** | The static recompiler itself — a bring-your-own-game x86→C/ARM64 translator — plus the Win32/COM host, the first D3D9→Metal renderer and the Unicorn-based fallback interpreter. |
| **[FNV-iOS-Shim](https://github.com/arjuk95-dot/FNV-iOS-Shim)** | **arjuk95-dot** | The iOS layer: the UIKit application, the touch overlay and its gesture model, the floating movement stick, the layout editor, `AVAudioEngine` mixing, the Ogg/Vorbis bridge, `AVFoundation` video and the DirectShow pull source. |
| **[Skyrim-macOS-Port](https://github.com/pedroh77/Skyrim-macOS-Port)** | **pedroh77** | Everything Skyrim-specific: the renderer grown to Skyrim's scale, the XAudio2 implementation, the Steam shims, the Ghidra analysis scripts and the symbol tables for `TESV.exe` (78,497 functions). The base this repository was forked from. |
| **[macIV](https://github.com/tanmayisdumb/macIV)** | **tanmayisdumb** | App bundle packaging and the shape of `quick-install.sh`. |

Also relied on: **[Ghidra](https://ghidra-sre.org/)** for disassembly/p-code, **[Steamless](https://github.com/atom0s/Steamless)** by **atom0s** (SteamStub algorithm reference), **Unicorn**, **libogg/libvorbis**, and **FFmpeg**.
