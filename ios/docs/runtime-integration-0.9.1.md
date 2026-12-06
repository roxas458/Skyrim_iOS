# 0.9.1 Runtime Integration
Baseline: validation build #5 (run 47539473980) passed all five checks.
New optional fixture compiles all runtime C/C++ sources, SDL2, DXVK and real
static MoltenVK v1.2.11 pinned to commit 81541f6488c5feeace53867fc8ab612e578766da.
It contains independently authored synthetic guest addition code, never
original game executables or generated game code. Its separate bundle ID
prevents replacing the diagnostic or private game app.
The fixture is designed to check guest dispatch (19+23), stack restoration,
allocation, Direct3D device creation, clear and 120 Present calls on device.
CI validates compilation/linkage and binary metadata only, not execution.
Dependency compilation or linkage can fail. Do not mask unresolved guest
symbols with fake game implementations. No CI binaries are distributed.
The existing diagnostic and private game targets remain at 0.9.0.
Next: resolve real link errors, verify graphics on a signed device,
then build the private game with matching legally authorized local inputs.
A playable release requires real game startup and gameplay tests.
