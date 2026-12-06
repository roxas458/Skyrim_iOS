#!/usr/bin/env python3
"""Bind a private experimental build to local authorized PE32 inputs.
Does not generate, modify, unpack, or download game executables."""
import argparse
import hashlib
import json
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

def checked_file(p):
    if p.is_symlink() or not p.is_file():
        raise ValueError(f"Expected regular local file: {p.name}")
    return p

def check_assets(root):
    data=root/"Data"
    if not data.is_dir() or data.is_symlink():
        raise ValueError("Missing or linked Data directory")
    for name,magic in (("Skyrim.esm",b"TES4"),)+tuple(
            (f"Skyrim - {name}.bsa",b"BSA\0") for name in ("Misc","Meshes","Textures")):
        with checked_file(data/name).open("rb") as f:
            if f.read(4)!=magic:
                raise ValueError(f"Invalid asset header: {name}")

def input_snapshot(root,gen):
    # This records developer-attested matching inputs, not verified generation
    # provenance, a game-version guarantee, or proof of authorization.
    check_generated(gen)
    paths=selected(root)
    check_assets(root)
    sources=sorted(p for p in gen.iterdir() if p.suffix in (".c",".h"))
    if not sources: raise ValueError("Missing generated source")
    return {"schema":1,"modules":{p.name:digest(checked_file(p)) for p in paths},
            "sources":{p.name:digest(checked_file(p)) for p in sources}}

def record_snapshot(root,gen,record):
    if record.exists(): raise ValueError("Record exists; choose a fresh path for a new authorized input set")
    snapshot=input_snapshot(root,gen)
    record.parent.mkdir(parents=True,exist_ok=True)
    with record.open("x",encoding="ascii") as f:
        json.dump(snapshot,f,indent=2,sort_keys=True)
        f.write("\n")

def verify_snapshot(root,gen,record):
    if not record.is_file(): raise ValueError("Missing local input record")
    expected=json.loads(record.read_text(encoding="ascii"))
    if expected!=input_snapshot(root,gen):
        raise ValueError("Local inputs or generated sources changed since recording; review matching source set")
    return expected

def make_header(root,gen,out,record=None):
    check_generated(gen)
    paths=selected(root)
    if record is not None: verify_snapshot(root,gen,record)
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
    p.add_argument("--out",type=pathlib.Path)
    p.add_argument("--record",type=pathlib.Path,required=True)
    p.add_argument("--record-inputs",action="store_true")
    a=p.parse_args()
    try:
        if a.record_inputs:
            if a.out is not None: raise ValueError("Record mode does not produce a header")
            record_snapshot(a.game_dir,a.gen_dir,a.record)
            print("Local input snapshot recorded; not proof of game compatibility")
        else:
            if a.out is None: raise ValueError("--out is required for build verification")
            make_header(a.game_dir,a.gen_dir,a.out,a.record)
            print("Local input snapshot verified")
    except (OSError,ValueError) as e: sys.exit(f"Game preflight: {e}")
if __name__=="__main__": main()
