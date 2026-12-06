# 0.9.8.1 Game Code Generation Integration

The upstream discovery and lifting scripts already exist. The new portable runner uses the active Python interpreter, argument arrays (no shell), explicit module roles and rebasing settings. The smoke test feeds only independent, tiny synthetic PE32 files into the actual upstream scripts, checks entry point discovery and generated function tables, and removes all temporary outputs. It does not read SkyrimImport or other installed games.

From the repository root on Windows:
```bat
py -3 -m pip install --only-binary=:all: -r ios\tools\requirements-generation.txt
py -3 ios\tests\test_generation_smoke.py
```

CI uses Python 3.12 on Windows; other versions, including 3.15, require a local import and smoke check. No real-game generator CLI is enabled in this increment. A compatible lawful original source set, validated fixed-address runtime assumptions, generation provenance, and a private Xcode build remain prerequisites. Neither the runner nor test modifies protection or game executables. Never upload game-derived source or private build artifacts.
