# 0.9.3 Private Game Build
Baseline: 0.9.2 simulator negative startup tests passed (run 47609898869).
Private build is opt-in and local only. Do not copy game executables,
generated sources, hashes, signing credentials or game-derived applications
into GitHub or public Actions. Check upstream rights before using the runtime.

Requirements: a trusted Mac with Xcode/iOS SDK, CMake 3.22+, Python 3,
static MoltenVK for the selected SDK, authorized compatible original
2011 PC x86 modules, matching already-generated local C sources, and Data.
The developer must independently confirm the source was generated from
those exact files; the record only detects later changes, not provenance.
The tool neither downloads nor modifies game executable files.

Record the reviewed local set once (absolute local paths outside the repo):
```sh
python3 ios/tools/game_manifest.py --game-dir "$IOS_GAME_DIR" \
 --gen-dir "$IOS_GEN_DIR" --record "$IOS_INPUT_RECORD" --record-inputs
```
After setting the four absolute paths IOS_GAME_DIR, IOS_GEN_DIR,
IOS_INPUT_RECORD, MOLTENVK_PACKAGE and confirming rights:
```sh
IOS_AUTHORIZED_GAME_INPUTS=YES sh ios/build-game.sh iphoneos
```
The build refuses missing or altered recorded modules/sources and missing
core asset headers. It builds the local ARM64 app, checks Mach-O platform,
version, and absence of loose game files. Sign locally through Xcode with
your own legitimate provisioning; no signing credentials are requested
or stored here. Import the matching local installation via Files in
Documents/SkyrimImport, keeping the data private. Startup logs are in
Documents/SkyrimPort. Do not distribute the game-derived app.

Public CI exercises only synthetic preflight and shell/metadata tests.
It cannot verify generated code linkage, signing, performance or gameplay.
The actual private build cannot be completed without authorized inputs
and a suitable Mac. 0.9.4 is gated on an actual signed build and device test.
