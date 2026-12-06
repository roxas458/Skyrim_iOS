# 0.9.8.2 Private Game Code Generation

The local generation driver now runs upstream discovery/lifting sequentially for four reviewed, authorized canonical PE32 modules. It checks the input profile against an independently reviewed compatibility record (schema 1, status reviewed_compatible, profile_id and module_sha256 keyed by exe/d3dx9/bink/x3da). The repository does not ship a real-game review; an independent maintainer must establish compatibility and rights first. Do not treat an inspect report or a matching version number as approval. Known packed/protected section names are rejected; this is not comprehensive protection detection. No protection removal or modification is performed.

The output directory must be new and outside the repository and game directory. It contains analysis, gen, generation.log, inputs.json (existing schema 2) and generation-result.json only after successful translation and revalidation. Generated tables are checked for sorted unique addresses, counts, discovery membership and translated entry points. Rejected function counts are reported, not suppressed. A completed source set is still not evidence of runtime correctness. Do not publish any generated files, receipts or logs containing private game-derived information.

The actual generation procedure requires the independent review above. No compatible original game input set has been confirmed for this project; do not generate from the previously unverified installation. The public Windows job runs only independently authored synthetic inputs. Local test commands from repository root:

    py -3 ios/tests/test_generation_smoke.py
    py -3 ios/tests/test_private_generation.py

After valid generation, a trusted macOS/Xcode environment remains necessary for the existing private build and IPA packaging. No device launch or original game build is claimed.
