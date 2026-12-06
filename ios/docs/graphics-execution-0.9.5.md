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
