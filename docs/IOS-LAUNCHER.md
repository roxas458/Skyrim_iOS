# iOS Launcher & Native Steam Downloader

The iOS, iPadOS and Catalyst launcher checks `Documents/Skyrim` or `$SKYRIM_ROOT` before starting the game. It supports a local installation and Steam setup for owners of Skyrim (2011, AppID `72850`). Setup and the ready menu scroll independently on compact screens.

---

## 1. File Map

| File | Purpose |
|---|---|
| [ios/FNVLauncherViewController.h](../ios/FNVLauncherViewController.h), [ios/FNVLauncherViewController.m](../ios/FNVLauncherViewController.m) | Landscape launcher UI, `FNVLauncherInspectGameRoot`, `FNVQRCodeImageForString`, ready menu and management sheets, QR login / ownership / download state machine |
| [ios/Assets/LauncherBackground.jpg](../ios/Assets/LauncherBackground.jpg) | 1264×848 Nordic twilight mountain/ruins artwork rendered full-bleed behind a directional dark scrim |
| [ios/FNVApp.m](../ios/FNVApp.m) | Launches `FNVLauncherViewController` at scene connection, prepares `UserDocuments` (`plugins.txt`, INIs), transitions into `GameViewController` on Play, guards lifecycle callbacks on `gameStarted` |
| [ios/FNVSettingsViewController.h](../ios/FNVSettingsViewController.h), [ios/FNVSettingsViewController.m](../ios/FNVSettingsViewController.m) | Mode split: `FNVSettingsModeLauncher` (pre-launch graphics) vs `FNVSettingsModeInGame` (live settings only) |
| [ios/FNVSettings.h](../ios/FNVSettings.h), [ios/FNVSettings.m](../ios/FNVSettings.m) | Added `FNVSettingsPrepareLauncher(...)` for pre-launch INI inspection/seeding and `resetLiveRenderingSettings` |
| [ios/FNVGameGraphics.h](../ios/FNVGameGraphics.h), [ios/FNVGameGraphics.m](../ios/FNVGameGraphics.m) | Added `presetStatusTextShowingPending:` so launcher Graphics Settings omits mid-game "Restart the game to apply" banners |
| [ios/FNVSettingsCoordinator.m](../ios/FNVSettingsCoordinator.m) | Opens `FNVSettingsViewController` explicitly with `FNVSettingsModeInGame` |
| [ios/steam/FNVProtobuf.h](../ios/steam/FNVProtobuf.h), [ios/steam/FNVProtobuf.c](../ios/steam/FNVProtobuf.c) | Minimal zero-dependency protobuf wire encoder/decoder (varint, fixed64, bytes, fixed32) |
| [ios/steam/FNVSteamVDF.h](../ios/steam/FNVSteamVDF.h), [ios/steam/FNVSteamVDF.c](../ios/steam/FNVSteamVDF.c) | Binary KeyValues (`appids` from PICS package info) + text KeyValues (`depots` / `manifests.public` / `config` from PICS app info) |
| [ios/steam/FNVLzmaDec.h](../ios/steam/FNVLzmaDec.h), [ios/steam/FNVLzmaDec.c](../ios/steam/FNVLzmaDec.c) | Standalone C LZMA1 decoder for Steam VZip chunks |
| [ios/steam/FNVSteamChunk.h](../ios/steam/FNVSteamChunk.h), [ios/steam/FNVSteamChunk.m](../ios/steam/FNVSteamChunk.m) | Steam custom Adler-32 (`a=0, b=0`), gzip (`EMsgMulti`), AES-256-ECB IV + AES-256-CBC PKCS7 decrypt, Base64 filename decrypt, VZip & ZIP decompression, SHA-1/CRC verification |
| [ios/steam/FNVSteamStubUnpacker.h](../ios/steam/FNVSteamStubUnpacker.h), [ios/steam/FNVSteamStubUnpacker.c](../ios/steam/FNVSteamStubUnpacker.c) | Native 32-bit PE32 SteamStub Variant 2.1 (`.bind`) unpacker reproducing Steamless CLI behavior |
| [ios/steam/FNVSteamClient.h](../ios/steam/FNVSteamClient.h), [ios/steam/FNVSteamClient.m](../ios/steam/FNVSteamClient.m) | Steam Web API QR auth (`BeginAuthSessionViaQR`, `PollAuthSessionStatus`), CM WebSocket session, `EMsgMulti`, logon/heartbeat, license & PICS ownership check, depot key & manifest request code RPC |
| [ios/steam/FNVSteamDownloader.h](../ios/steam/FNVSteamDownloader.h), [ios/steam/FNVSteamDownloader.m](../ios/steam/FNVSteamDownloader.m) | CDN server discovery, manifest download/parse, storage headroom check, 6-way parallel chunk download/verify/`pwrite`, JSON resume checkpoint, post-download `TESV.exe` unpack |
| [tools/build_ios.py](../tools/build_ios.py) | Adds launcher + Steam sources to non-probe builds, `-I ios/steam`, `CoreImage`, `-lz`, and bundles `LauncherBackground.jpg` |
| [tests/ios_layout_test.m](../tests/ios_layout_test.m), [tests/ios_layout_test.py](../tests/ios_layout_test.py) | Updated settings UI tests for `FNVSettingsModeLauncher` & `FNVSettingsModeInGame`; scans `FNVLauncherViewController.m` for forbidden strings |
| [tests/ios_launcher_test.m](../tests/ios_launcher_test.m), [tests/ios_launcher_test.py](../tests/ios_launcher_test.py) | Unit & integration tests for protobuf, VDF, LZMA1 VZip/ZIP+AES, manifest parsing, SteamStub v2.1 PE32 unpacking, QR generation, and launcher state transitions |

---

## 2. Launcher UI & Startup Flow

### Startup & Lifecycle (`ios/FNVApp.m`)

1. `#ifdef FNV_PROBE` builds remain completely unchanged and boot straight into the Metal/input probe.
2. In normal builds, `scene:willConnectToSession:options:` initializes the window, opens `Documents/fnv.log`, applies `Documents/fnv.env`, resolves `gameRoot` (`$SKYRIM_ROOT` if set, otherwise `Documents/Skyrim`), and checks `SKYRIM_SKIP_LAUNCHER=1`:
   - If `SKYRIM_SKIP_LAUNCHER=1` AND `FNVLauncherInspectGameRoot(...) == FNVLauncherGameStateReady`, the app skips the launcher UI and launches immediately (for automated profiling or unattended Catalyst runs).
   - Otherwise, if the game is already `Ready`, it runs `FNVPrepareGameDirectory` + `FNVSettingsPrepareLauncher` so INI files and Low+Half initial defaults exist before opening Graphics Settings, then presents `FNVLauncherViewController`.
3. `FNVApp.m` gates touch resets, audio/media activation (`fnv_media_active`), key releases, and `d3d_save_pipeline_cache()` in `sceneWillResignActive:`, `sceneDidEnterBackground:`, and `sceneDidBecomeActive:` behind `self.gameStarted` so backgrounding during QR login or a multi-gigabyte Steam download never touches uninitialized game/Metal state. `setActive(YES/NO)` stays unconditional so `fnv_wait_active()` still tracks foreground state accurately.
4. **Play** rechecks the installation off the UI thread, pauses incoming Cloud replacements and attempts a backup of the latest valid save. After the final mod selection, an incomplete VFS mount returns an error to the launcher. On success the app cross-dissolves (`0.25s`) from `FNVLauncherViewController` to `GameViewController` (`MetalView` + `FNVGameplayTouchView` + `FNVSettingsCoordinator`), `chdir`s to `gameRoot`, sets `SKYRIM_ROOT`/`FNV_ROOT`, runs `FNVSettingsConfigureDisplay` (writing the final `iSize W`/`iSize H` to `SkyrimPrefs.ini` and capturing `launchRenderScalePct` + `gameGraphics` launch snapshot), starts `fnv_audio_start()`, and spawns the 8 MB game thread executing `fnv_run_game`.

### Game Detection States (`FNVLauncherInspectGameRoot`)

- **`FNVLauncherGameStateReady`**: Both `Data/Skyrim.esm` and `TESV.exe` are nonempty, readable regular files, `TESV.exe` has no `.bind` section, and (when `FNVExecutableSHA256` is set in `Info.plist`) its SHA-256 matches. The ready menu and status footer are visible.
- **`FNVLauncherGameStateMissingGame`**: Either `Data/Skyrim.esm` or `TESV.exe` is missing. Automatically enters the Steam QR setup card on the right while keeping step-by-step instructions and **Recheck Folder** on the left (for USB / Files-app sideloading).
- **`FNVLauncherGameStateNeedsUnpack`**: `TESV.exe` is present but still contains a `.bind` section (SteamStub DRM, e.g. from a user copying Steam files manually). The launcher automatically backs up `TESV.exe` to `TESV.exe.og`, runs `fnv_steamstub_unpack_file` on a background queue, atomically replaces `TESV.exe`, and transitions to `Ready`.
- **`FNVLauncherGameStateHashMismatch`**: `TESV.exe` is unpacked but its SHA-256 differs from `FNVExecutableSHA256`. Offers **Recheck Folder** and **Download from Steam**.

### Ready menu

- **Play** starts the guarded sequence above. **Settings** opens the pre-launch configuration.
- **Game Files** checks the executable against the build and reads standard master and archive headers. It offers **Recheck Folder**. A plausible header does not guarantee that the full asset payload is intact.
- **Save Manager** supports export, import, manual backups and restore to a new name. See [Updating](INSTALL.md#updating) for companion files and backup locations.
- **Mod Manager** opens the organizer for archives, priority, plugins, dependencies and file conflicts. Changes are mounted at Play.
- **Performance** shows power and thermal state with the 30 and 60 FPS options.
- **Support** offers troubleshooting and the issue tracker. **About** shows build information, credits and a source link. No log is uploaded automatically.

### Background Artwork & QR Rendering

- [LauncherBackground.jpg](../ios/Assets/LauncherBackground.jpg) is bundled into `Contents/Resources/` (Catalyst) or the `.app` root (iPhoneOS). It is rendered `ScaleAspectFill` beneath a directional horizontal dark gradient scrim (`0.86 -> 0.42 -> 0.66` alpha) with a deep slate-blue fallback gradient if absent.
- `FNVQRCodeImageForString` uses `CIFilter` (`CIQRCodeGenerator`, error correction level `"M"`) rendered with `CIContext` and scaled onto a white quiet-zone bitmap using `kCGInterpolationNone` so QR modules stay razor-sharp.

---

## 3. Graphics Settings Split (Launcher vs. In-Game)

Previously, changing INI settings or render scale mid-game required restarting the app and triggered orange `"Restart the game to apply..."` warnings inside the in-game Settings sheet. Those restart-required settings now live exclusively in the launcher (`FNVSettingsModeLauncher`), while live frame-by-frame / overlay controls remain in the in-game Settings sheet (`FNVSettingsModeInGame`):

| Setting | Launcher (`FNVSettingsModeLauncher`) | In-Game (`FNVSettingsModeInGame`) | Application Behavior |
|---|---|---|---|
| Quality preset (`Low`–`Very High`) | Yes (`Game graphics`) | Removed | Merged atomically into `SkyrimPrefs.ini` immediately; read by guest on Play |
| Detail (`Texture detail`, `Anisotropic filtering`, `Shadow resolution`, `Shadow distance`, `Draw distance`, `Trees`, `Grass`, `Water reflections`) | Yes (`Detail`) | Removed | Saved to `SkyrimPrefs.ini` immediately; read by guest on Play |
| `Render scale` (50%–100%) | Yes (`Rendering`) | Removed | Written to `iSize W`/`iSize H` by `FNVSettingsConfigureDisplay` when Play is tapped |
| `Upscaler` (Bilinear / MetalFX Spatial) | Yes (`Rendering`, sets launch default) | Yes (`Rendering`, live) | Read per-frame by `d3d_backend_present_impl` |
| `Anti-aliasing` (Off / SMAA / FXAA) | Yes (`Rendering`, sets launch default) | Yes (`Rendering`, live) | Read per-frame by `d3d_backend_present_impl` |
| On-screen controls (Visibility, Size, Opacity, Camera sensitivity, Stick radius) | Removed | Yes | Live properties on `FNVGameplayTouchView` |
| Layout editor (`Edit Control Layout…`) | Removed | Yes | Opens `FNVLayoutEditorController` |
| Reset action | `Reset Display Settings` (`resetGraphicsSettings`, keeps `SkyrimPrefs.ini`) | `Reset Settings to Defaults` (`resetLiveRenderingSettings` + `resetControlSettings`, keeps `renderScalePct`, `SkyrimPrefs.ini`, and custom layout) | Non-destructive separation |

Note on `resetGraphicsSettings` vs `resetLiveRenderingSettings`: resetting in-game calls `resetLiveRenderingSettings` (`upscaler = 1`, `antiAliasing = 0`) + `resetControlSettings` so `renderScalePct` tuned before launch in the launcher is never accidentally overwritten mid-session.

---

## 4. Native Steam QR Authentication, Ownership Check & Downloader

Implemented cleanly in pure C/Objective-C using `NSURLSession` / `NSURLSessionWebSocketTask`, `CommonCrypto`, `zlib`, and the bundled encoders/decoders (`ios/steam/*`):

### QR Authentication (`FNVSteamClient`)

1. `POST https://api.steampowered.com/IAuthenticationService/BeginAuthSessionViaQR/v1/?format=protobuf_raw` with form-encoded `input_protobuf_encoded` carrying `platform_type = 1` (`k_EAuthTokenPlatformType_SteamClient`), `os_type = 16`, and `website_id = "Client"`. Setting `platform_type = 1` is required so the issued refresh token is valid for CM WebSocket logon.
2. Displays `challenge_url` as a QR code (plus an **Open in Steam App** deep link button for users authenticating on the same device) and polls `PollAuthSessionStatus/v1/` at the server's `interval` (clamped to `[3, 10]` s). Handles rotated `new_challenge_url`, `had_remote_interaction`, and `X-eresult: 27` expiration.
3. Extracts the 64-bit `steamID` from the returned JWT `refresh_token`'s `"sub"` claim (`FNVSteamIDFromRefreshTokenJWT`).

### CM WebSocket Session & Skyrim (2011) Ownership Verification

1. Queries `ISteamDirectory/GetCMListForConnect/v1/?cellid=0&cmtype=websockets`, connects `wss://<endpoint>/cmsocket/` (failing over up to 3 endpoints), and logs on with `EMsgClientLogon` (`5514`). Handles `EMsgMulti` (`1`) gzipped multi-packet batches and runs an `EMsgClientHeartBeat` (`703`) timer using the server-returned interval.
2. Collects `EMsgClientLicenseList` (`780`), batches package PICS requests (`8903`/`8904`, accumulating `response_pending` chunks), and extracts owned AppIDs from the binary KeyValues `appids` node (`fnv_vdf_bin_extract_appids`).
3. Fetches the PICS app access token (`8905`/`8906`) and app info VDF (`8903`/`8904`) for **AppID `72850`** (*The Elder Scrolls V: Skyrim*, 2011).
4. Selects depots (`fnv_vdf_text_parse_depots`):
   - Keeps Windows/OS-neutral base depots (`72851` content, `72852` executables) and English localization (`72853`).
   - Includes owned story DLCs (`211720` Dawnguard, `220760` Hearthfire, `226880` Dragonborn).
   - **Excludes** `HighResTexturePack01–03` (`202485–202487`) to protect iOS RAM ceilings and storage.
   - Skips foreign language depots and unowned DLCs.
5. Requests 32-byte AES-256 decryption keys for each selected depot via `EMsgClientGetDepotDecryptionKey` (`5438`/`5439`). Requires both license ownership of `72850` and valid keys for core depots `72851` + `72852`; otherwise reports clearly that Skyrim (2011, AppID `72850`) is not owned (explaining that Skyrim Special Edition `489830` is separate).

### CDN Manifest & Concurrent Chunk Download (`FNVSteamDownloader`)

1. Discovers HTTPS CDN/SteamCache servers via `IContentServerDirectoryService/GetServersForSteamPipe/v1/?cell_id=<cellID>` (sorted by `weighted_load`).
2. Obtains a per-manifest request code via `ContentServerDirectory.GetManifestRequestCode#1` (`EMsgServiceMethodCallFromClient` `151` -> `147`), downloads `/depot/<id>/manifest/<gid>/5/<code>`, unzips if `PK\x03\x04`, parses magic-delimited protobuf sections (`0x71F617D0` payload, `0x1F4812BE` metadata, `0x1B81B817` sig, `0x32C415AB` EOF), decrypts Base64 filenames if encrypted, and rejects any path traversal (`..`).
3. Verifies free storage via `NSURLVolumeAvailableCapacityForImportantUsageKey` requiring `remainingBytes + 512 MiB` headroom before starting writes.
4. Pre-creates directories and pre-sizes target files (`ftruncate`), skipping files already completed in `<gameRoot>/.steam_download_state.json`. Disables idle sleep (`UIApplication.idleTimerDisabled = YES`) for the duration of the download and restores `NO` on any finish/cancel/error path.
5. Downloads chunks across up to **6 concurrent workers** with multi-CDN failover retries. Each chunk goes through `FNVSteamProcessChunk`:
   - AES-256-ECB decrypt first 16 bytes -> IV; AES-256-CBC PKCS7 decrypt remaining payload;
   - Decompress VZip (`VZa`..`zv` using `fnv_lzma1_decode` + CRC32) or ZIP (`PK\x03\x04` using zlib inflate + CRC32);
   - Verify uncompressed byte length, SHA-1, and Steam custom Adler-32 (`a=0, b=0`);
   - Write directly to byte offset via `pwrite()`, then verify full-file SHA-1 when all chunks of a file complete and update the resume checkpoint.

### Native SteamStub Variant 2.1 Unpacker (`FNVSteamStubUnpacker`)

After downloading (or when manually placed wrapped files trigger `FNVLauncherGameStateNeedsUnpack`), `TESV.exe` contains SteamStub v2.1 `.bind` DRM protection (originally requiring an external x86 Windows Steamless CLI pass on Mac/PC before building/packaging). `FNVSteamStubUnpacker.c` performs the exact 6-step Steamless Variant 2.1 unpack natively in C:

1. Verifies PE32 headers, `.bind` section, `kBindSig` prologue, `0xC0DEC0DE` signature before `AddressOfEntryPoint`, scans x86 entry stub parameters (`hdr_rva`, `hdr_size`, initial `xor_key`), and XOR-chain-decodes `StubHeader` (`SteamStubVar21Header` / `D0Variant`).
2. Reads and XOR-decodes `PayloadData` using the chained key.
3. Reads `SteamDRMPDllVirtualAddress` and `SteamDRMPDllSize` as **byte offsets inside `PayloadData`**, resolves `SteamDRMP.dll`, and decrypts it with 32-round CBC-chained XTEA (`0x55555555` IV).
4. Scans `SteamDRMP.dll` with the three Steamless wildcard signatures to recover the 8 payload offsets (`flags`, OEP VA, `.text` VA, encrypted size, AES key, encrypted IV, stolen 16-byte prefix).
5. Removes `.bind` and (when `(flags & 4) == 0`) reconstructs the real IV via AES-256-ECB, then decrypts `stolen || .text[0..code_enc_sz-1]` via AES-256-CBC with **`PaddingMode.None`** (`CCCrypt` options = `0`).
6. Realigns sections, restores `AddressOfEntryPoint = oep_va - image_base`, recalculates `SizeOfImage`, zeroes `CheckSum`, preserves PE overlay, and writes `TESV.exe` atomically via `rename()` (while keeping the original at `TESV.exe.og`).

---

## 5. Build System (`tools/build_ios.py`)

Non-probe `game` and `host-check` targets now compile `FNVLauncherViewController.m` and all 7 `ios/steam/*` translation units with `-I ios/steam`, link against `-lz` and `-framework CoreImage`, and copy `ios/Assets/LauncherBackground.jpg` into `Contents/Resources/` (Catalyst) or `.app/` (iPhoneOS). `probe` builds exclude launcher/Steam files so the minimal hardware probe stays self-contained.

---

## 6. Verification Scope & Environment Notes

### Automatically Verified (2026-12-03)
- **`python3 tests/ios_layout_test.py`**: Passed (`ios layout/settings: all checks passed`). Verifies zero crash/OOM wording across all player-facing Objective-C sources including `FNVLauncherViewController.m`, validates `FNVSettingsModeLauncher` vs `FNVSettingsModeInGame` sections/controls/notes, `resetLiveRenderingSettings`, layout store, overlay, and INI presets.
- **`python3 tests/ios_launcher_test.py`**: Passed (`ios_launcher_test: all checks passed`). Verifies `FNVProtobuf` round-trips, `FNVSteamVDF` binary & text parsing, real Python `lzma.FORMAT_ALONE` VZip + ZIP + AES-256 chunk decryption & decompression, encrypted filename decryption, gzip inflate, JWT SteamID parsing, manifest parsing & traversal rejection, end-to-end synthetic SteamStub v2.1 PE32 unpacking (XOR + XTEA + pattern scan + AES-CBC `PaddingMode.None` + `.bind` removal + `.text`/OEP restoration), `FNVQRCodeImageForString`, `FNVLauncherInspectGameRoot`, and `FNVLauncherViewController` UI setup.
- **`python3 tools/build_ios.py host-check --catalyst`**: Passed (`PASS: compiled 47 public game-host sources; no game inputs or package`) with zero errors and zero warnings in any launcher/Steam source file.
- **`./scripts/build-ios.sh` + `python3 tools/verify_ipa.py build/Skyrim_iOS.ipa --target game`**: Builds the unsigned arm64 iPhoneOS `build/Skyrim_iOS.ipa` using the selected Xcode installation with `Payload/Skyrim_iOS.app/LauncherBackground.jpg` bundled inside.

### Requires Live Environment / Device
- **Real Steam account end-to-end download**: Network protocol messages and codecs are unit-tested and matched against Steam's protobuf/KeyValues/CDN specs and Steamless Variant 2.1 IL (`Steamless.Unpacker.Variant21.x86`), while live authentication (`BeginAuthSessionViaQR` -> CM WebSocket -> `72850` download -> unpacked `TESV.exe` SHA-256 check against real Steam servers) requires an interactive scan with the Steam Mobile App on device.
