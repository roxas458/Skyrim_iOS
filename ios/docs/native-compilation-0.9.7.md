# 0.9.7 Native Game Compilation preparation

The private SkyrimIOSGame target and the independent SkyrimIOSNativeCompileFixture now use the same CMake target graph, compiler settings, object library, runtime and link dependencies. The fixture generates four tiny PE32 files and 12 independent C/header files at configure time. The real startup glue is linked but the fixture is fail-closed (IOS_STARTUP_FIXTURE), uses a distinct bundle ID, and is never a playable application.

The new single macOS CI job verifies input records, builds static device MoltenVK using the previously validated device pin, compiles for iphoneos ARM64, and checks Mach-O platform and all four linked function tables/counts. It uploads logs only. No private input, actual game code, device execution or IPA is involved. The previous simulator graphics workflow and pin remain unchanged.

Private build uses the existing local-only instructions in private-build-0.9.3.md, with schema 2 records. Inputs are reverified before compilation, and unchanged manifest headers are not rewritten. Version metadata is 0.9.7/16.

Blocking limitation: tools/regen_gen.sh in this repository is only a placeholder; it does not produce translated code. Native compilation of actual Skyrim requires a lawful, independently available matching generated source set for exe/d3dx9/bink/x3da and a trusted macOS/Xcode environment. No claim is made that any supplied executable is supported or that the game is compiled. A successful fixture build is an ABI/linkage check, not a game build.
