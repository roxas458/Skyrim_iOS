# 0.9.8.4 Runtime Compatibility Validation

The Ubuntu host test links the actual runtime/dispatch.c, runtime/modules.c and runtime/shims.c with independently authored C functions and isolated synthetic import definitions. It exercises four module tables, cdecl and stdcall stack restoration, 256 calls, indirect call caching, DLL-name lookup, a guest export, optional missing imports and required unresolved-call failure. The child processes must exit with the expected fatal status. Production shim initializers are deliberately not called. Existing memory, heap, x87, threading and timing host tests also run.

This is host-side ABI validation, not PE loader execution, resolution of actual game imports, real Apple ARM64 execution or authentication validation. No protection changes, generated game code or uploads are included. The previous ARM64 compile-only and simulator graphics evidence remains distinct.

The read-only runtime_readiness.py command summarizes an authorized local installation's format review and explicitly lists unresolved real-game checks. It is not a new approval gate and cannot issue a generation record. Windows commands from the repository root:

    py -3 ios/tests/test_runtime_readiness.py
    py -3 ios/tools/runtime_readiness.py --game-dir C:\SkyrimImport

Real-game work remains blocked pending independently verified exact-build compatibility, rights for the intended use and an authentication-respecting integration path. A short reference fingerprint match cannot establish these. Do not generate or package from unverified or unauthorized files. Private Xcode compilation and physical-device testing are still required.
