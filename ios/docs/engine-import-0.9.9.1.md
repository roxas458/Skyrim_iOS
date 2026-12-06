# 0.9.9.1 Engine Import Compatibility

User-provided ordinary import inventory contained 582 entries across four modules. The new read-only tool enumerates normal and delay lookup tables by name or ordinal and compares them with literal registration candidates in the repository. It distinguishes local exports (not checked), source candidates (not execution-tested), unmatched ordinary dependencies, and authentication dependencies (not validated). It reports TLS directory and callback table presence only. Static scanning does not preprocess C, prove a shim is registered in the target, establish its behavior, or resolve exports. The tool does not generate native code or approve any game inputs.

The inherited runtime contains Steam placeholders. On iOS both ordinary and optional Steam imports now fail closed until a supported authentication backend is available; no placeholder may be counted as working authentication. Host tests exercise rejection without contacting Steam or running proprietary code. No changes to authentication on other platforms. Actual delay import binding and TLS callbacks are not implemented by this update.

For a legally obtained local installation, from Windows repo root:

    py -3 ios/tests/test_engine_import_compat.py
    py -3 ios/tools/engine_import_compat.py --game-dir C:\SkyrimImport

Send only the JSON inventory if further review is desired, not original binaries or generated source. Real game compatibility and compilation remain blocked; the diagnostic graphics result is independent.
