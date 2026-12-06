# 0.9.5 Graphics Runtime Validation
Baseline: run 47612110827 passed host telemetry tests and device SDK
compilation. No game-derived executable was built and no iPhone gameplay
was performed. The private game target remains 0.9.4.

This stage runs the independently authored integration fixture in an iOS
simulator. It must execute the synthetic guest addition, create an SDL
Vulkan window and a Direct3D 9 device through DXVK and MoltenVK, clear
the backbuffer, copy it to a system-memory surface and verify the
expected RGB value 1850a0, then complete 120 successful Present calls.
The result is written atomically; an absent terminal result fails CI.
The fixture writes phase markers before initialization to aid crash
diagnosis. The workflow captures a screenshot of the synthetic frame
and copies logs (including DXVK logs if available). No app or game
resources are distributed.

This validates a small graphics path, not all D3D9 features, game-specific
shaders, visual correctness of Skyrim, performance or physical iPhone
compatibility. Simulator GPU support may be limited or absent on the
hosted runner. Such failures must be investigated, not treated as pass.
The actual private build still requires authorized matching original
modules, generated sources and Xcode; a signed physical-device game
test is required before claiming a playable release.

## Simulator retry #2
Run 47613700687 compiled and launched, passed synthetic dispatch, then aborted at Direct3D initialization. Artifact 15973710348 contains the Metal assertion `MTLPixelFormatInvalid is not supported on this device`. This matches MoltenVK issue #2353, fixed by upstream PR #2361 (merged 2024-10-11). Pin the upstream merge f79ab2a29ec2da87069f389604cc02f32510f69d for this simulator workflow; other workflows retain their original pin. Report phase changes and process exit and print diagnostic tails. The exact readback and 120 Present requirements remain unchanged. No actual success claimed until the retry passes.
https://github.com/KhronosGroup/MoltenVK/pull/2361

## Simulator retry #3
Run 47621801245 compiled and executed synthetic dispatch, then successfully created VkDevice. DXVK failed while initializing a dummy image view with all-zero component mapping (HRESULT 8876086a). MoltenVK explicitly reported VK_ERROR_FEATURE_NOT_PRESENT and requested MVK_CONFIG_FULL_IMAGE_VIEW_SWIZZLE. Set this configuration to 1 in the shared iOS platform initialization before SDL/Vulkan setup, including the private game target. Android and desktop are unchanged. Shader-based swizzling on hardware without native support can carry a performance cost; this is not yet measured. Keep the same pinned upstream simulator fix and unmodified readback/presentation pass criteria. Actual test result remains pending.

## Simulator retry #4
Run 47624166233 created the D3D9 device and read back RGB 1850a0 exactly. The process exited before a terminal presentation result; the last status was `phase=present`, `presented=0` (the previous fixture did not update this counter until the terminal result). The exact failing call and termination reason are unknown. Test the documented MoltenVK semaphore style 3 (CPU completion callbacks instead of MTLEvent) on simulator only. The physical-device configuration is unchanged. Record early and periodic Clear/Present progress, collect app-specific crash reports and simulator logs before uninstall. No pass criteria are relaxed. CPU callbacks may be slower; not a benchmark. This is a targeted experiment, not a confirmed fix.

## Simulator retry #5
Run 47626657003 again passed D3D9 device creation and exact RGB readback. CPU callback semaphore mode did not resolve the presentation failure. The downloaded evidence artifact 15979375197 contains simulator-app.log: MTLSimDriver lost its connection to SimMetalHost (XPC_ERROR_CONNECTION_INTERRUPTED) at 08:37:11.885; the application exited with metal domain 21, code 102. No crash report was present in that artifact. This proves loss of the simulator Metal service connection, not the underlying cause of its termination. MoltenVK issue #2285 documents iOS simulator failures in several samples that work when argument buffers are disabled. Disable Metal argument buffers only in simulator builds and restore default semaphore selection; retain full image-view swizzle and strict 120 Present/readback requirements. Collect recent SimMetalHost reports and targeted host logs in addition to the simulator app logs. Actual result pending; this is a targeted compatibility experiment, not a confirmed root-cause fix. Do not endlessly retry if the service continues to fail; physical iPhone validation is a separate unresolved requirement.
https://github.com/KhronosGroup/MoltenVK/issues/2285
