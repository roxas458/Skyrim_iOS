# Changelog

## Unreleased — iOS stability

This work retains the 0.4.0.1 development identifier. Xcode host and Catalyst checks passed. Gameplay and device measurements are pending. See the [Russian audit and test plan](docs/IOS-STABILITY-RU.md).

### Launcher and saves

- Separate setup scrolling from the right-hand ready menu. Add Game Files, Save Manager, Performance, Support and About. Keep the existing artwork, Steam setup and cache preparation.
- Recheck the executable before starting the game. Ignore stale authentication completions, inspect standard ESM and BSA headers on demand and stop launch on incomplete mod mounts.
- Add LE save import, export, backup and restore with collision-safe names. Check the header and thumbnail bounds. Publish matching SKSE companions before the ESS and preserve existing saves.
- Rotate a backup of the latest valid save at Play. Preserve a local snapshot before a Cloud replacement, check downloaded content and recheck local revisions. Defer incoming replacements while the game runs and require confirmation of upload batches before updating the sync baseline.

### Controls and rendering

- Rebase a camera drag when touch ownership changes. Release cancelled sprint and held keys, stop the display link on detach and keep stick axes from the same input source. Queue repeated text and map shifted printable ASCII.
- Store Battery and Performance presentation limits. Publish upscaling, anti-aliasing and the FPS limit together. Respect thermal and power constraints, handle missing FXAA output and avoid stale SMAA state.
- Validate game preset values before writing preferences, keep the original file if backup fails and display the highest preset as Ultra.

### Mods and host

- Adapt the compact organizer layout from Arefaris/skyrim-ios d0a5be7. Preserve plugin enablement and order, prepare INIs before synchronization and recover configuration from backups.
- Resolve FOMOD file priority before extraction. Reject truncated archives and incomplete mounts, validate staged SKSE replacements and avoid allocating a new buffer for each VFS lookup.
- Pin files and waitable objects during operations and separate the lifetimes of handles to the same named object. Propagate partial write and flush failures. Protect file and INI replacements.
- Check guest allocation arithmetic and the reservation limit. Keep the previous allocation when a resize fails. Validate mapped image bounds before exposing context reads to the overlay.

### Builds and tests

- Select the translation cache by executable digest. Validate PE32 and translation inputs, include dependencies in object caching and check the staged IPA before replacing the output. Check Catalyst signing and package the upstream host license.
- Extend portable regression fixtures and Apple-only integration tests. Keep all existing workflows manual. No game files or new plugin pack are distributed.
- Add manual Codemagic workflows for public host checks, audio dependencies and private game builds. Verify input and output digests, the translation tools, required SKSE hooks and the source revision. Export only a checked IPA and a sanitized receipt.
- Build pinned iPhoneOS FFmpeg libraries for xWMA and include their notices in the app.

## 0.4.0.1 — Launcher Visual Foundation

- Separate the ready-state launcher from the installation and Steam setup UI. Use a right-aligned native text menu with Play, Settings, Mods and Support, with minimum touch target sizes and press feedback.
- Reuse the existing bundled landscape background. Reduce the middle scrim on the ready screen, keep stronger contrast behind the right-hand menu and during setup, and adopt silver typography.
- Add a version/device information label and retain the existing graphics/cache/mod/cloud status summary.
- Place the menu in its own safe-area-constrained scroll view; preserve original setup state transitions, callbacks, Steam authentication, optimization and mod organizer.
- Add a project support alert and repository link, plus ready/missing-state and phone/tablet layout regression assertions. Enable the existing launcher test suite in CI.

The internal development version remains 0.4.0.1; iOS CFBundleShortVersionString uses 0.4.0 with the build number stored separately. The background asset is unchanged. Dedicated file/save pages, localization, additional animations and physical-device visual validation are deferred. No game files or Steam behavior are changed.


## 0.3.4 — Native Mobile Interaction & Input Polish

- Preserve a completed, unpolled digital button press for the next XInput snapshot (expires after 100 ms). Already-polled holds, triggers, sprint latches and cancelled touches retain immediate release behavior. A fresh press supersedes an earlier buffered tap on the same button.
- Discard delayed interaction taps when weapon state changes; clear pending input during layout/context reset. Physical controller state remains independent.
- Improve small-button hit testing with an exact-target-first pass and up to 5 points of additional margin. Existing button positions and sizes are unchanged.
- Improve captions with a slightly larger minimum size and subtle contrast shadow. Cache the native symbol for each control across relayouts; Favorites gets a filled star.
- Extend native multitouch and portable real-pad regression tests for completed versus cancelled taps, expiry, reset, multiple distinct buttons and immediate trigger release.

Buffering is bounded and intentionally coalesces very fast repeated taps on the same button; it is not a full event queue. Native direct shortcuts for inventory/map/magic, game-specific container operations and exact interaction latency still require device verification. No new guest-memory offsets, gameplay changes or asset redistribution.


## 0.3.3 — Contextual Controls & Haptics

- Add native UIKit impact feedback on accepted button presses on active, supported iPhones, with Off/Light/Medium/Strong settings and a 45 ms cooldown. No feedback for rejected duplicate touches or button release; no invented hit/loot detection.
- Release obsolete action touches before a weapon-state change while preserving movement and free camera input. Reset held controls entering and leaving menu/dialogue/frontend contexts, without resetting for journal submode changes.
- Use the existing measured dialogue state for Reply/Exit controls; recognize Favorites as an explicit menu request to avoid the loading-screen hold.
- Fade newly visible controls in over 150 ms, honor Reduce Motion, and hide inactive controls immediately for correct hit testing. Refine pressed outlines and use a generic left-hand icon.
- Add native context-transition, settings and portable haptic-policy regressions.

Container-specific commands and game-event haptics still need verified guest state probes. Haptic hardware output, visual transitions and real-device interaction require device testing. No changes to guest gameplay logic, save data or layout positions.


## 0.3.2 — Advanced HUD & Layout Editor

- Persist per-control opacity multipliers in the existing v2 layout schema, independently for gameplay and menus. Geometry edits preserve opacity; reset restores the device default.
- Add an opacity menu (25/50/75/100%) to the selected-control inspector, and apply it to the native HUD and joystick.
- Add Mobile, Tablet and Exploration gameplay presets with confirmation. Menus are preserved.
- Copy a versioned JSON snapshot to the clipboard and import pasted JSON after validating the entire document. Invalid input leaves existing settings untouched.
- Mark overlapping simultaneously visible controls with orange outlines in the editor; keep user positions unchanged rather than moving controls without consent.
- Extend device layout export and native regression tests for opacity, exchange and preset isolation.

Preset ergonomics and the editor on physical devices still need validation. Overlap warnings are advisory, not automatic collision resolution. No game assets or gameplay changes.


## 0.3.1 — Advanced Touch & Camera Controls

- Default to relative swipe-driven analog camera input, with immediate updates on touch movement and a short decay when motion stops. Keep the legacy held-stick camera as a selectable mode.
- Add a persistent 0–30% radial movement dead zone (default 8%) with full-range rescaling and live controls settings.
- Use the original touch location when starting an action-button camera drag. Free camera touch retains priority. Release sends neutral input immediately, and releasing touch movement restores debug keyboard movement.
- Clear stale touch look and keyboard state on overlay reset without erasing independently supplied physical controller state.
- Add portable camera and actual iOS pad regressions, plus native settings persistence and dead-zone checks.

The camera remains on the original analog gamepad path, not a direct mouse-look injection. Sensitivity, gamepad polling, real device latency and playability still require device validation. Existing gameplay bindings and layouts remain unchanged.


## 0.3.0 — Native Mobile Controls

- Refined native UIKit HUD with translucent circular controls, SF Symbols and readable labels. Scale the joystick thumb with the configured radius.
- Rearranged the default iPhone gameplay profile around the left movement stick, free camera area, compact top menu shortcuts and right-side contextual actions. Preserve existing player overrides and upstream menu/tablet profiles.
- Add a dedicated Activate action when the primary action is the right-hand trigger, a Favorites shortcut using the native d-pad binding, and sprint with the weapon sheathed.
- Lock each button to its first touch and release the primary binding captured at press time. Give free camera touches priority over action-button camera drags and send neutral input on release.
- Extend the existing shared layout editor/export table and add ownership regressions to the native UIKit test suite.

Existing settings, controller bindings, save formats and game logic remain intact. This is a first HUD revision, not a finished mobile gameplay validation. Direct inventory/map/magic shortcuts remain accessible through the original Tween menu; dedicated shortcuts, new camera gesture modes and haptics are deferred until device testing.


## 0.2.5 — Advanced Engine Runtime Optimization

- Publish the immutable guest-function dispatch table with acquire/release semantics and initialize it once across threads. If allocation fails, use the existing sorted lookup instead of crashing or retrying allocation every call.
- Preserve lowest-free Win32 handle allocation while avoiding repeated scans of the occupied table prefix.
- Allocate retained file paths only for ESS handles; preserve save/load notifications and close-time ownership.
- Retry interrupted synchronous and positional reads without changing offsets, EOF, or successful byte counts.
- Added real runtime dispatch concurrency, full handle-table reuse, case-sensitive file and synthetic save notification regressions to CI.

No changes to generated x86 arithmetic, memory ordering of guest instructions, BSA compression, VFS precedence or game data formats. Actual loading times and device CPU savings remain unmeasured.


## 0.2.4 — Advanced Frame Pacing & Thermal Optimization

- Sample iOS thermal state and Low Power Mode at most once per second; target 30 FPS under serious/critical pressure or Low Power Mode.
- Return to a 60 FPS target after 20 seconds of continuous nominal thermal samples without Low Power Mode; suspend gaps and backwards clocks reset recovery.
- Use Metal presentation scheduling on a drawable surface; preserve VSync and the existing diagnostic uncapped bypass.
- Replace software pacing busy-spins with interruptible sleeps and rebase after a late frame.
- Report the current FPS target with existing frame diagnostics. Add portable pacing/hysteresis regression tests.

Thermal adaptation is enabled by default on device builds (can be disabled with FNV_DISABLE_THERMAL_PACING=1). Headless, probe and desktop targets retain their previous 60 FPS ceiling. No resolution, texture quality, guest timing, Havok code or render settings changed. Actual FPS, frame-time distribution and thermal improvement require device measurements.


## 0.2.3 — Advanced Memory & Resource Management

- Select a 64, 128 or 192 MiB per-slot upload ring on iOS by physical memory; keep three slots and the safe overflow path. Desktop and probe capacities are unchanged.
- Limit retained texture conversion scratch to 4 MiB; release larger temporaries after upload and reuse scratch for ASTC, RGB and BC conversion.
- Release obsolete static vertex/index copies when geometry becomes streaming; keep dirty state after failed GPU allocation so a later draw can retry.
- Added portable memory-policy tests, real Metal static-to-streaming regression, and enabled existing heap-corruption/reuse tests in CI.

For a 4 GiB device the base upload buffer allocation falls from 576 MiB to 192 MiB (384 MiB difference); actual process footprint and performance are not yet measured. Texture quality, render scale, shader math and synchronization semantics are unchanged.


## 0.2.2 — Advanced GPU & Metal Rendering Optimization

- Prevented frame upload ring wraparound from overwriting data already referenced by GPU commands. Overflow uses separate Metal buffers with command-buffer lifetime; the original ring capacity remains unchanged.
- Track overflow uploads in frame diagnostics and keep the backing buffers with cached vertex/pixel constants.
- Replaced lossy depth/stencil cache keys with full effective-state equality, preserving masks and creating uncached states if the table is full.
- Reuse two blit sampler objects and include byte lengths in encoder state-cache comparisons.
- Added portable resource-key/alignment regressions and a real Metal overflow/pixel fixture (may skip when the runner has no GPU).

No change to default render resolution, shader precision, AA, texture quality or game logic. Device GPU benchmarks remain pending.


## 0.2.1 — Advanced CPU & Multithreading Optimization

- Added a thread-local cache for process-lifetime guest critical-section mutex mappings. Cache misses use the same canonical locked table; recursive mutex semantics are unchanged.
- Reduced shader prewarm queue overhead with batched FIFO compaction and a dedicated queue mutex.
- Bounded renderer prewarm worker overrides to four; selected one to four launcher workers using CPU count, thermal state and Low Power Mode at startup.
- Made shader cancellation accesses atomic in the launcher and shader workers.
- Added real pthread contention, recursive-lock and cache-collision regressions plus worker-policy tests.

No measured game FPS, CPU time or thermal improvement is claimed yet. Device benchmarking is still required.


## 0.2.0 — Engine & Performance Overhaul

- Build fix: use a validated NSString for compiler metadata and a typed boolean for trace logging, in both UI and headless startup.

- Canonicalized equivalent Metal sampler descriptors and removed permanent retention on cache overflow; capped anisotropy at 16.
- Disabled per-function trace writes by default in iOS game builds; `--call-trace` enables the diagnostic mode. Crash/trap handling remains in place.
- Recorded trace mode and optimization level in IPA metadata and startup logs.
- Fixed object-cache keys and temporary instrumented-source dependencies; atomic cache record replacement.
- Added portable sampler regression and cold/warm/diagnostic native host build checks.

No measured FPS, thermal or memory savings are claimed until matched device runs. Public CI uses only synthetic inputs; full game compilation requires locally supplied game-derived inputs.

## 0.1.1 — Native Build & Runtime Stabilization

- Implemented the six missing probe-only host symbols without replacing production game diagnostics.
- Guarded guest-state reads and diagnostic dumps when no game executable is loaded.
- Corrected the Metal matrix diagnostic pointer type without changing matrix indexing semantics.
- Added regression checks for missing-image state, empty diagnostic buffers and zero IO counters.
- Expanded native CI to compile the real iOS game host separately and retain the probe IPA and validation receipt.

Full game builds and physical-device performance remain unverified.

## 0.1.0 — Project Foundation

- Introduced shared Skyrim_iOS package identity and version metadata.
- Renamed game IPA and Catalyst app; retained the existing bundle identifier and probe name for compatibility.
- Updated launcher branding and corrected installation documentation.
- Removed the hardcoded Xcode beta location from local build scripts.
- Corrected iOS CI entry points and the private build's TESV.exe input path.
- Added portable package-identity tests and a push-triggered iOS probe workflow.

Status: source changes only until CI and physical-device validation are complete. No new performance claims; upstream results remain the baseline. The private game build requires the owner's exact executable, generated source set and native codec dependencies; full audio validation also requires iOS FFmpeg.
