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
