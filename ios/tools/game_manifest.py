#!/usr/bin/env python3
"""Bind a private experimental build to local authorized PE32 inputs.
Does not generate, modify, unpack, or download game executables."""
import argparse
import hashlib
import pathlib
import struct
import sys

MODULES = ("exe", "d3dx9", "bink", "x3da")
DLLS = ("d3dx9_42.dll", "binkw32.dll", "X3DAudio1_7.dll")

def digest(path):
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()

def validate_pe(path):
    with path.open("rb") as f:
        h = f.read(64)
        if len(h) != 64 or h[:2] != b"MZ":
            raise ValueError(f"{path.name}: expected PE32")
        offset = struct.unpack_from("<I", h, 60)[0]
        if offset < 64 or offset > 1024 * 1024:
            raise ValueError(f"{path.name}: invalid PE header")
        f.seek(offset)
        h = f.read(26)
        if len(h) != 26 or h[:4] != b"PE\0\0" or h[4:6] != b"L\x01" or h[24:26] != b"\x0b\x01":
            raise ValueError(f"{path.name}: expected x86 PE32")

def selected(root):
    # Match the existing runtime loader's precedence. Files must be supplied
    # lawfully by the developer, with rights to use the exact generated input.
    exe = next((p for p in (root/"TESV.exe.unpacked.exe", root/"TESV_unpacked.exe", root/"TESV.exe") if p.is_file()), None)
    if exe is None:
        raise ValueError("Missing compatible TESV executable")
    paths = [exe]
    for name in DLLS:
        path = root/name
        if not path.is_file():
            raise ValueError(f"Missing normalized module {name}")
        paths.append(path)
    for p in paths:
        validate_pe(p)
    return paths

def check_generated(gen):
    for module in MODULES:
        if not (gen/f"{module}_table.c").is_file() or not (gen/f"funcs_{module}.h").is_file():
            raise ValueError(f"Missing generated module {module}")
        if not list(gen.glob(f"{module}_[0-9]*.c")):
            raise ValueError(f"No generated translation units for {module}")

def make_header(root,gen,out):
    check_generated(gen)
    paths=selected(root)
    lines=["#pragma once","/* Local input fingerprint; not proof of game version or generation provenance. */",
           "static const char *const ios_game_hashes[4] = {"]
    lines += [f'    "{digest(p)}",' for p in paths]
    lines += ["};",""]
    out.parent.mkdir(parents=True,exist_ok=True)
    out.write_text("\n".join(lines),encoding="ascii")

def main():
    p=argparse.ArgumentParser()
    p.add_argument("--game-dir",type=pathlib.Path,required=True)
    p.add_argument("--gen-dir",type=pathlib.Path,required=True)
    p.add_argument("--out",type=pathlib.Path,required=True)
    a=p.parse_args()
    try: make_header(a.game_dir,a.gen_dir,a.out)
    except (OSError,ValueError) as e: sys.exit(f"Game preflight: {e}")
if __name__=="__main__": main()
