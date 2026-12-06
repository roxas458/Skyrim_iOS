#!/usr/bin/env python3
"""Read-only import coverage estimate against literal Runtime registration tables."""
import argparse
from collections import Counter
import json
import pathlib
import re

import game_manifest as gm
from pe_compat import PE32

RUNTIME = pathlib.Path(__file__).resolve().parents[2] / "runtime"
REGISTRY_FILES = ("kernel32.c","user32.c","misc.c","input.c","d3d9_bridge.cpp",
                  "dinput.c","dsound.c","msvcrt.c","marvel_shims.c",
                  "skyrim_shims.c","xaudio2.c")
AUTH_DLLS = {"steam_api.dll", "steam_api64.dll", "steamclient.dll", "steamclient64.dll"}


def lookup(pe, lookup_rva, iat_rva, *, va_names=False):
    if not lookup_rva or not iat_rva:
        pe.fail("missing import table")
    result=[]
    for i in range(65536):
        entry=pe.u32(pe.rva(lookup_rva+4*i,4))
        pe.rva(iat_rva+4*i,4)
        if not entry:
            return result
        if entry & 0x80000000:
            if entry & 0x7fff0000:
                pe.fail("invalid ordinal import")
            result.append("#"+str(entry&65535))
        else:
            if va_names:
                entry-=pe.image_base
            pe.rva(entry,2)
            result.append(pe.cstring(entry+2))
    pe.fail("unterminated lookup table")


def import_entries(pe, delay=False):
    addr,size=pe.directory(13 if delay else 1)
    if not addr:
        return []
    width=32 if delay else 20
    if size<width or size>width*4096:
        pe.fail("invalid descriptor size")
    pe.rva(addr,size)
    result=[]
    for i in range(size//width):
        fields=pe.unpack("<"+"I"*(width//4),pe.rva(addr+i*width,width))
        if not any(fields):
            return result
        if delay:
            attrs,name,_,iat,ilt,_,_,_=fields
            if attrs not in (0,1):
                pe.fail("unsupported delay attributes")
            if attrs==0:
                name-=pe.image_base
                iat-=pe.image_base
                ilt-=pe.image_base
            symbols=lookup(pe,ilt,iat,va_names=attrs==0)
        else:
            ilt,_,_,name,iat=fields
            symbols=lookup(pe,ilt or iat,iat)
        dll=pe.cstring(name).lower()
        result.extend((dll,symbol) for symbol in symbols)
    pe.fail("missing import descriptor terminator")


def tls_metadata(pe):
    addr,size=pe.directory(9)
    if not addr:
        return {"present":False,"callback_table_present":False}
    if size<24:
        pe.fail("invalid TLS directory")
    _,_,_,callbacks,_,_=pe.unpack("<IIIIII",pe.rva(addr,24))
    return {"present":True,"callback_table_present":bool(callbacks)}


def source_candidates(root):
    """Recognize the repository's literal ShimDef entries and common macros.
    This is not a preprocessor: conditional availability and behavior are untested.
    """
    pairs=set()
    for filename in REGISTRY_FILES:
        source=(root/filename).read_text(encoding="utf-8")
        source=re.sub(r"/\*.*?\*/|//[^\n]*","",source,flags=re.S)
        for table in re.findall(r"static\s+const\s+ShimDef\s+\w+\s*\[\s*\]\s*=\s*\{(.*?)^\s*\};",source,flags=re.S|re.M):
            macros={}
            for line in table.splitlines():
                line=line.strip()
                define=re.fullmatch(r'#define\s+(\w+)\(([^)]*)\)\s+\{\s*("[^"]+"|\w+)\s*,\s*(#?\w+)\s*,[^}]+\},?',line)
                if define:
                    macro,args,dll,name=define.groups()
                    macros[macro]=(tuple(a.strip() for a in args.split(",")),dll,name)
                    continue
                undef=re.fullmatch(r"#undef\s+(\w+)",line)
                if undef:
                    macros.pop(undef.group(1),None)
                    continue
                if line.startswith("#"):
                    continue
                pairs.update((d.lower(),n) for d,n in re.findall(r'\{\s*"([^"]+)"\s*,\s*"([^"]+)"\s*,\s*[^}]+\}',line))
                for macro,args in re.findall(r'\b(\w+)\(([^()]*)\)',line):
                    if macro not in macros:
                        continue
                    params,dll,name=macros[macro]
                    values=[a.strip() for a in args.split(",")]
                    if len(values)!=len(params):
                        continue
                    mapping=dict(zip(params,values))
                    d=mapping.get(dll,dll).strip('"')
                    n=mapping.get(name.lstrip("#"),name).strip('"')
                    pairs.add((d.lower(),n))
        pairs.update((d.lower(),n) for d,n in re.findall(r'rt_register_data\(\s*"([^"]+)"\s*,\s*"([^"]+)"',source))
    return pairs


def classify(entries, candidates, local):
    counts=Counter()
    unmatched=set()
    for dll,name in entries:
        if dll in AUTH_DLLS:
            state="authentication_unvalidated"
        elif dll in local:
            state="local_export_not_verified"
        elif (dll,name) in candidates:
            state="source_candidate_not_tested"
        else:
            state="no_source_match"
            unmatched.add((dll,name))
        counts[state]+=1
    return {"total":len(entries),"counts":dict(sorted(counts.items())),
            "unmatched_non_authentication":[{"dll":d,"symbol":n} for d,n in sorted(unmatched)]}


def report(root):
    paths=gm.selected(root)
    gm.compatibility_profile(paths)
    candidates=source_candidates(RUNTIME)
    local={p.name.lower() for p in paths}
    modules={}
    for role,path in zip(gm.MODULES,paths):
        pe=PE32(path)
        modules[role]={"ordinary":classify(import_entries(pe),candidates,local),
                       "delay":classify(import_entries(pe,True),candidates,local),
                       "tls":tls_metadata(pe)}
    return {"schema":1,"scope":"static_source_candidates_only",
            "candidate_registry_entries":len(candidates),"modules":modules,
            "authentication":"not_validated","runtime_compatibility":"not_established",
            "generation_approval":False}


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--game-dir",required=True,type=pathlib.Path)
    args=parser.parse_args()
    try:
        print(json.dumps(report(args.game_dir),indent=2))
    except (OSError,ValueError) as error:
        parser.exit(1,f"Import compatibility: {error}\n")


if __name__=="__main__":
    main()
