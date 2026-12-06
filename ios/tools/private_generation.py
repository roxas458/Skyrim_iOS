#!/usr/bin/env python3
"""Generate a private source set from independently reviewed, authorized PE32 inputs.

Does not remove protection, alter executables, approve unknown builds or upload files.
"""
import argparse
import json
import pathlib
import re
import subprocess
import sys

import game_manifest as gm
from generation_runner import translate_module, TOOLS, ROLES, BASES

REPO = TOOLS.parent


def write_json(path, value):
    with path.open("x", encoding="utf-8") as stream:
        json.dump(value, stream, sort_keys=True, indent=2)
        stream.write("\n")


def reviewed_inputs(root, review):
    # The reviewed profile must come from an independent compatibility review,
    # not from a hash of an unknown executable or a self-generated approval.
    paths = [gm.checked_file(root/name) for name in ("TESV.exe",)+gm.DLLS]
    if gm.selected(root) != paths:
        raise ValueError("Alternate executable names are not accepted")
    profile = gm.compatibility_profile(paths)
    if review.get("schema") != 1 or review.get("status") != "reviewed_compatible":
        raise ValueError("A reviewed compatibility profile is required")
    if review.get("profile_id") != profile["profile_id"]:
        raise ValueError("Inputs differ from reviewed compatibility profile")
    expected = {role: value["sha256"] for role,value in profile["modules"].items()}
    if review.get("module_sha256") != expected:
        raise ValueError("Reviewed module hashes do not match")
    # Reject known protected/packed sections; this is not a comprehensive DRM detector.
    for value in profile["modules"].values():
        if any(s.lower().startswith((".bind","upx","themida","vmp"))
               for s in value["sections"]):
            raise ValueError("Protected or packed input is not supported")
    gm.check_assets(root)
    return paths, profile


def validate_translation(role, index, profile, analysis, gen):
    discovered = json.loads((analysis/f"{role}.json").read_text(encoding="utf-8"))
    table = (gen/f"{role}_table.c").read_text(encoding="utf-8")
    rejected = json.loads((gen/f"{role}_rejected.json").read_text(encoding="utf-8"))
    count = re.search(r"\bg_fn_count_"+role+r"\s*=\s*(\d+)\s*;",table)
    addresses = [int(a,16) for a in re.findall(r"\{0x([0-9A-Fa-f]+)u,\s*f_[0-9A-Fa-f]+\}",table)]
    functions = {int(a,16) for a in discovered["functions"]}
    module = profile["modules"][role]
    base = int(BASES[index],16) if BASES[index] else module["image_base"]
    entry = base + module["entry_rva"]
    if (count is None or int(count.group(1)) != len(addresses)
            or not addresses or addresses != sorted(set(addresses))
            or not set(addresses) <= functions
            or any(not base <= addr < base+module["image_size"] for addr in addresses)):
        raise ValueError(f"{role}: inconsistent generated function table")
    if module["entry_rva"] and entry not in addresses:
        raise ValueError(f"{role}: entry point not translated")
    return {"discovered":len(functions),"lifted":len(addresses),
            "rejected":len(rejected),"entry_translated":bool(module["entry_rva"])}


def generator_fingerprint():
    return {name: gm.digest(TOOLS/name) for name in ("discover.py","lift.py","peimg.py")}


def generate(root, review_path, out, *, timeout=None):
    root, out = root.resolve(), out.resolve()
    if (out == REPO or REPO in out.parents or out == root or root in out.parents
            or out in root.parents):
        raise ValueError("Choose a new private output directory outside the repository and game directory")
    review = json.loads(gm.checked_file(review_path).read_text(encoding="utf-8"))
    if not isinstance(review,dict):
        raise ValueError("Invalid reviewed profile")
    paths, profile = reviewed_inputs(root,review)
    fingerprint = generator_fingerprint()
    # Do not reuse partial directories or mix source sets from different runs.
    out.mkdir(parents=True,exist_ok=False)
    analysis,gen = out/"analysis",out/"gen"
    analysis.mkdir()
    gen.mkdir()
    log = out/"generation.log"
    log.touch(exist_ok=False)
    counts = {}
    try:
        for index,(role,path) in enumerate(zip(ROLES,paths)):
            print(f"[{index+1}/4] {role}",flush=True)
            translate_module(path,role,analysis,gen,timeout=timeout,log=log)
            counts[role] = validate_translation(role,index,profile,analysis,gen)
            print(f"{role}: {counts[role]}",flush=True)
        _, after = reviewed_inputs(root,review)
        if after != profile or generator_fingerprint() != fingerprint:
            raise ValueError("Inputs or generator changed during translation")
        gm.check_generated(gen)
        # Reuse the existing schema-2 build record, kept entirely local.
        gm.record_snapshot(root,gen,out/"inputs.json")
        gm.verify_snapshot(root,gen,out/"inputs.json")
        write_json(out/"generation-result.json",{
            "schema":1,"status":"translated_not_runtime_validated",
            "profile_id":profile["profile_id"],"modules":counts,
            "generator_sha256":fingerprint,
            "input_record_sha256":gm.digest(out/"inputs.json"),
        })
    except BaseException:
        print(f"Generation incomplete; inspect the local log at {log}",file=sys.stderr)
        raise
    print("Source generation completed. Native compilation and execution remain unverified.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("game-dir","review","out"):
        parser.add_argument("--"+name,required=True,type=pathlib.Path)
    parser.add_argument("--authorized-inputs",action="store_true",required=True,
                        help="Confirm rights to use the exact reviewed inputs")
    args = parser.parse_args()
    try:
        generate(args.game_dir,args.review,args.out)
    except (OSError,ValueError,TypeError,KeyError,subprocess.SubprocessError) as error:
        parser.exit(1,f"Private generation: {error}\n")


if __name__=="__main__":
    main()
