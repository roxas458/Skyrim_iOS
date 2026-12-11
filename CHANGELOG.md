# Changelog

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
