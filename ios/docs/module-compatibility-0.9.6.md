# 0.9.6 Universal Game Module Compatibility

Status: implementation and synthetic preflight; actual game compatibility is not established.

On Windows or macOS with Python 3, run from the repository root:

    python ios/tools/game_manifest.py --game-dir "C:\SkyrimImport" --inspect

The read-only JSON report inspects x86 PE32 headers, section bounds, entry point, ordinary import DLL names, fixed file version resources and numeric resource language IDs. TESV must declare an unambiguous 1.9.32.0 file version; DLLs must be PE32 DLL images. Different language resources are accepted, not assumed interchangeable. Each set has a SHA-256 profile ID. External import names are inventory only: no assertion that runtime shims implement every import, no delay import or individual symbol resolution yet. No executable is modified or decrypted.

Existing local record/verify commands continue to bind exact modules and generated C/H files. Records now use schema 2 with the compatibility profile; schema 1 records must be reviewed and recreated at a fresh local path. A record is developer attestation, not proof that generated code corresponds semantically to the binary. Never publish private input records or game files.

The existing private-build preflight runs independent synthetic PE fixtures, including language differences, invalid headers, missing or different file versions and changed source/module checks. No real game is compiled in CI. The successful 0.9.5 simulator graphics configuration is unchanged.
