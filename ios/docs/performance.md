# Performance and integration validation — 0.8.0
Default: 30 FPS cap, low preset and up to 540p for first-run preferences.
Existing preferences are retained unless a recognized explicit profile is
present. Place a single word in Documents/SkyrimPort/performance.cfg:
battery (360p/30), balanced (540p/30), quality (720p/30, medium),
smooth (540p/60). Resolution uses the closest available mode at or below
the requested height, subject to the actual mode list; these are targets,
not measured results. An explicit profile reapplies the preset each launch;
remove the file to keep subsequent manual game preferences. Back up INIs.
On iOS, use VSync and cap Present completion with a monotonic-clock sleep.
Report average frame interval, maximum interval, failed presents and CPU
time around Present/event pump every 120 samples to startup.log. This is
not GPU execution timing. No A15 benchmark or FPS guarantee yet.
Monitor process physical footprint, thermal state, low-power mode and
memory warning notifications in the game target. VirtualAlloc now checks
rounding overflow and commits extending beyond an existing reservation;
zero-on-free remains unchanged to preserve guest semantics.
New manual iOS DXVK Compile Validation workflow compiles the static archive
without game modules or MoltenVK. It cannot validate final linkage, shaders
or presentation. Default diagnostic CI remains separate. All workflows
are manual; no game files are uploaded. Build and device runs are pending.
