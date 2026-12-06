# 0.9.9 Game Engine Integration — initial loader work

The user reported a physical iPhone 13 graphics pass on the 0.9.8.8 independent graphics fixture: state passed, phase complete, dispatch/device/readback true, presented 120, hresult 00000000. This does not establish Skyrim rendering or gameplay.

This change aligns iOS startup fingerprint verification, importer, input manifest and native loader on canonical modules. The loader rejects invalid image layout and missing linked native entry points before copying image bytes. It retains rejection of unsupported protected images. It does not modify authentication or approve any real input. Nested relocation/import/export and TLS behavior are not completely validated by the layout gate.

The read-only engine dependency inventory enumerates ordinary import lookup entries and counts per DLL, and notes delay-import/TLS directory presence. It does not check every symbol implementation, emulate authentication, generate code, or execute original files. From Windows repository root, for authorized local inputs:

    py -3 ios/tools/engine_dependencies.py --game-dir C:\SkyrimImport

CI exercises independent synthetic headers and compiles the iOS loader without game input. Actual engine integration is incomplete: an independently reviewed compatible authorized build, an authentication-respecting integration, generated native source, trusted macOS compilation and device game execution are still required. Do not treat 0.9.9 as a playable release.
