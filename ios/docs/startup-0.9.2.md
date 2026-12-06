# 0.9.2 Game Startup Validation
0.9.1 integration run 47608212188 passed full synthetic Runtime linking on iOS.
The startup fixture now links the actual Objective-C startup glue, importer,
audio session and performance monitor with the same Runtime/DXVK/MoltenVK
sources. It uses a separate bundle and synthetic manifest; compile-time
guards prevent it from entering the game even if preflight would pass.
CI builds the simulator dependency and installs the fixture in a simulator.
Three negative cases check missing data, invalid PE, and fingerprint mismatch
with minimal synthetic headers. A status file must confirm explicit rejection.
No real game code or assets are uploaded; no gameplay or GPU test is claimed.
Private game target version is 0.9.2. It validates imported game data before
hash checks and logs startup phases in Documents/SkyrimPort/startup-result.txt.
The diagnostic and integration targets keep their existing versions.
Actual original game modules and corresponding generated source are still
needed in an authorized private build. Test on a signed physical device.
