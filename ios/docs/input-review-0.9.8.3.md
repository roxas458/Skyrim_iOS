# 0.9.8.3 Game Input Compatibility Review

The upstream README identifies the final 2011 Steam PC patch and a short SHA-1 reference prefix. The Windows fixed-file-version field alone does not distinguish all builds. Upstream notes that runtime hooks are build-specific. A short fingerprint match is only a comparison, never proof of exact identity, rights, or runtime compatibility.

The existing private generation and IPA mechanisms require canonical local modules; a compatible authorized exact build and authentication-respecting runtime integration still need independent validation. No verified real-game approval record is supplied.

Read-only Windows command from the repo root, for an authorized installation:

    py -3 ios/tools/input_review.py --game-dir C:\SkyrimImport

The report checks required modules, PE32/version, reference-prefix comparison, core asset headers, and counts external import libraries. Import counts are not symbol-resolution results. It never writes game files, generates source, issues a generation approval or checks licenses. Exit code 0 means only format/asset preflight passed. The report always records runtime compatibility as unverified. A legal original installation is necessary but not sufficient to establish support.

Tests use only independent synthetic PE and asset headers. The existing Ubuntu preflight workflow is reused; no game compilation or private artifact upload occurs. The previous Windows generation workflow failed before jobs started, despite successful local Windows tests.
