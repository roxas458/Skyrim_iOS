# Changelog

## 0.1.0 — Project Foundation

- Introduced shared Skyrim_iOS package identity and version metadata.
- Renamed game IPA and Catalyst app; retained the existing bundle identifier and probe name for compatibility.
- Updated launcher branding and corrected installation documentation.
- Removed the hardcoded Xcode beta location from local build scripts.
- Corrected iOS CI entry points and the private build's TESV.exe input path.
- Added portable package-identity tests and a push-triggered iOS probe workflow.

Status: source changes only until CI and physical-device validation are complete. No new performance claims; upstream results remain the baseline. The private game build requires the owner's exact executable, generated source set and native codec dependencies; full audio validation also requires iOS FFmpeg.
