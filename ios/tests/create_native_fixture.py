#!/usr/bin/env python3
"""Generate independent synthetic PE and multi-TU C inputs for the build graph."""
import pathlib
import sys
sys.path.insert(0, str(pathlib.Path(__file__).parents[1] / "tools"))
from pe_fixture import synthetic_pe
import game_manifest as gm


def create(root):
    root.mkdir(parents=True, exist_ok=True)
    game = root / "game"
    gen = root / "gen"
    data = game / "Data"
    gen.mkdir(exist_ok=True)
    data.mkdir(parents=True, exist_ok=True)
    for name in ("TESV.exe",) + gm.DLLS:
        (game / name).write_bytes(synthetic_pe(dll=name != "TESV.exe"))
    (data / "Skyrim.esm").write_bytes(b"TES4")
    for name in ("Misc", "Meshes", "Textures"):
        (data / f"Skyrim - {name}.bsa").write_bytes(b"BSA\0")
    for index, role in enumerate(gm.MODULES):
        (gen / f"funcs_{role}.h").write_text(
            f'#pragma once\n#include "rt.h"\nvoid fixture_{role}(CPU *c);\n',
            encoding="ascii")
        (gen / f"{role}_00.c").write_text(
            f'#include "funcs_{role}.h"\nvoid fixture_{role}(CPU *c) {{ RETC(ARG(0) + {index+1}u); }}\n',
            encoding="ascii")
        address = (0x00401000, 0x08001000, 0x09001000, 0x0a001000)[index]
        (gen / f"{role}_table.c").write_text(
            f'#include "funcs_{role}.h"\n#include "rt_table.h"\n'
            f'const FnEntry g_fn_table_{role}[] = {{{{0x{address:08x}u, fixture_{role}}}}};\n'
            f'const unsigned g_fn_count_{role} = 1;\n', encoding="ascii")
    record = root / "inputs.json"
    if record.exists():
        # A reconfiguration must match the same independently generated files.
        gm.verify_snapshot(game, gen, record)
    else:
        gm.record_snapshot(game, gen, record)


if __name__ == "__main__":
    create(pathlib.Path(sys.argv[1]))
