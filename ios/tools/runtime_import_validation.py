#!/usr/bin/env python3
"""Compare authorized local PE metadata with an observed public iOS registry.
No game code is executed; no native functions or license results are fabricated.
"""
import argparse
from collections import Counter
import json
import pathlib

import game_manifest as gm
from pe_compat import PE32
from engine_import_compat import AUTH_DLLS, import_entries, tls_metadata


def registry(path):
    lines=path.read_text(encoding="utf-8").splitlines()
    if not lines or lines[0]!="# ios-runtime-registry-v1" or lines[-1]!="# complete":
        raise ValueError("Incomplete or unsupported registry report")
    entries=set()
    for line in lines[1:-1]:
        fields=line.split("\t")
        if len(fields)!=3:
            raise ValueError("Malformed registry row")
        dll,name,kind=fields
        dll=dll.lower()+".dll"
        if not name or kind not in ("function","data") or dll in AUTH_DLLS:
            raise ValueError("Invalid registry entry")
        entries.add((dll,name))
    if not entries:
        raise ValueError("Empty registry")
    return entries


def exports(pe):
    """Export directory metadata only; forwarders are not resolved."""
    addr,size=pe.directory(0)
    if not addr:
        return {}
    if size<40:
        pe.fail("short export directory")
    pe.rva(addr,size)
    fields=pe.unpack("<IIHHIIIIIII",pe.rva(addr,40))
    base,nfunc,nnames,funcs,names,ords=fields[5:]
    if nfunc>65536 or nnames>65536 or nnames>nfunc or base+nfunc>0x100000000:
        pe.fail("invalid export table counts")
    if nfunc:
        pe.rva(funcs,4*nfunc)
    if nnames:
        pe.rva(names,4*nnames)
        pe.rva(ords,2*nnames)
    result={}
    for i in range(nfunc):
        target=pe.u32(pe.rva(funcs+4*i,4))
        if not target:
            continue
        if target>=pe.image_size:
            pe.fail("invalid export RVA")
        result["#"+str(base+i)]=("forwarder_unresolved" if addr<=target<addr+size
                                  else "export_metadata_present")
    for i in range(nnames):
        name=pe.cstring(pe.u32(pe.rva(names+4*i,4)))
        ordinal=pe.u16(pe.rva(ords+2*i,2))
        if ordinal>=nfunc:
            pe.fail("invalid export ordinal")
        key="#"+str(base+ordinal)
        if key in result:
            result[name]=result[key]
    return result


def classify(entries,observed,local):
    counts=Counter()
    unresolved=set()
    for dll,name in entries:
        if dll in AUTH_DLLS:
            state="authentication_unvalidated"
        elif dll in local:
            state=local[dll].get(name,"local_export_missing")
        elif (dll,name) in observed:
            state="registered_resolution_observed"
        else:
            state="not_in_observed_registry"
        counts[state]+=1
        if state in ("local_export_missing","not_in_observed_registry","forwarder_unresolved"):
            unresolved.add((dll,name,state))
    return {"total":len(entries),"counts":dict(sorted(counts.items())),
            "unresolved_non_authentication":[{"dll":d,"symbol":n,"status":s}
                                             for d,n,s in sorted(unresolved)]}


def report(root,observed):
    paths=gm.selected(root)
    gm.compatibility_profile(paths)
    parsed={p.name.lower():PE32(p) for p in paths}
    local={name:exports(pe) for name,pe in parsed.items()}
    modules={}
    for role,path in zip(gm.MODULES,paths):
        pe=parsed[path.name.lower()]
        modules[role]={"ordinary":classify(import_entries(pe),observed,local),
                       "delay":classify(import_entries(pe,True),observed,local),
                       "tls":tls_metadata(pe)}
    return {"schema":1,"scope":"observed_simulator_registry_and_local_export_metadata",
            "unique_observed_registry_pairs":len(observed),"modules":modules,
            "authentication":"not_validated","runtime_compatibility":"not_established",
            "generation_approval":False}


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--registry",required=True,type=pathlib.Path)
    parser.add_argument("--game-dir",type=pathlib.Path)
    args=parser.parse_args()
    try:
        observed=registry(args.registry)
        result=report(args.game_dir,observed) if args.game_dir else {
            "unique_observed_registry_pairs":len(observed),"registry_format":"valid"}
        print(json.dumps(result,indent=2))
    except (OSError,ValueError) as error:
        parser.exit(1,f"Runtime import validation: {error}\n")


if __name__=="__main__":
    main()
