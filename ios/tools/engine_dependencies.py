#!/usr/bin/env python3
"""Read-only inventory of ordinary PE imports; never approves or translates a game."""
import argparse
import json
import pathlib
from pe_compat import PE32
import game_manifest as gm


def dependencies(pe):
    addr,size=pe.directory(1)
    if not addr:
        return {}
    # Reuse the bounded descriptor/name validation.
    pe.imports()
    counts={}
    for i in range(size//20):
        original,stamp,forward,name,first=pe.unpack("<IIIII",pe.rva(addr+i*20,20))
        if not any((original,stamp,forward,name,first)):
            break
        dll=pe.cstring(name).lower()
        count=0
        for slot in range(65536):
            entry=pe.u32(pe.rva((original or first)+4*slot,4))
            pe.rva(first+4*slot,4)
            if not entry:
                break
            if not entry&0x80000000:
                pe.rva(entry,2)
                pe.cstring(entry+2)
            elif entry&0x7fff0000:
                pe.fail("invalid ordinal import")
            count+=1
        else:
            pe.fail("unterminated import lookup table")
        counts[dll]=counts.get(dll,0)+count
    return counts


def report(root):
    paths=gm.selected(root)
    gm.compatibility_profile(paths)
    names={p.name.lower() for p in paths}
    modules={}
    for role,path in zip(gm.MODULES,paths):
        pe=PE32(path)
        imports=dependencies(pe)
        modules[role]={
            "ordinary_imports":imports,
            "external_dlls":sorted(set(imports)-names),
            "ordinary_import_count":sum(imports.values()),
            "delay_imports_present":bool(pe.directory(13)[0]),
            "tls_directory_present":bool(pe.directory(9)[0]),
            "linked_native_entry":"not_tested",
        }
    return {"schema":1,"modules":modules,"scope":"ordinary_import_inventory_only",
            "runtime_compatibility":"not_established","authentication":"not_validated",
            "generation_approval":False}


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--game-dir",required=True,type=pathlib.Path)
    args=parser.parse_args()
    try:
        result=report(args.game_dir)
    except (OSError,ValueError) as error:
        parser.exit(1,f"Engine dependency review: {error}\n")
    print(json.dumps(result,indent=2))


if __name__=="__main__":
    main()
