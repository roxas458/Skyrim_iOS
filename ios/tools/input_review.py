#!/usr/bin/env python3
"""Read-only input compatibility review, never a generation approval."""
import argparse
import hashlib
import json
import pathlib

import game_manifest as gm

# Documented upstream reference only. A 32-bit prefix is not a full identity.
REFERENCE_SHA1_PREFIX = "f39aeceb"
REFERENCE = "Upstream README.md, final Steam PC patch 1.9.32.0.8"


def sha1_prefix(path):
    h = hashlib.sha1()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024*1024), b""):
            h.update(chunk)
    return h.hexdigest()[:8]


def review(root):
    checks = {}
    report = {
        "schema": 1,
        "status": "not_approved",
        "reference": REFERENCE,
        "checks": checks,
        "runtime_compatibility": "unverified",
        "authorization": "not_established_by_file_inspection",
        "generation_approval": False,
    }
    names = ("TESV.exe",)+gm.DLLS
    paths = [root/name for name in names]
    checks["required_modules"] = {
        name: "present" if p.is_file() and not p.is_symlink() else "missing_or_linked"
        for name,p in zip(names,paths)
    }
    checks["canonical_names"] = not any(
        (root/name).exists() or (root/name).is_symlink()
        for name in ("TESV.exe.unpacked.exe","TESV_unpacked.exe")
    )
    try:
        profile = gm.compatibility_profile([gm.checked_file(p) for p in paths])
        checks["pe32_and_exe_version"] = "passed"
        checks["module_versions"] = {
            role: v["versions"] for role,v in profile["modules"].items()
        }
        checks["external_import_counts"] = {
            role: len(v["external_imports"]) for role,v in profile["modules"].items()
        }
        checks["upstream_reference_prefix"] = (
            "match_not_identity_proof" if sha1_prefix(paths[0]) == REFERENCE_SHA1_PREFIX
            else "different"
        )
    except (OSError,ValueError) as error:
        checks["pe32_and_exe_version"] = "failed"
        checks["module_error"] = str(error)
        checks["upstream_reference_prefix"] = "not_checked"
    try:
        gm.check_assets(root)
        checks["core_asset_headers"] = "passed"
    except (OSError,ValueError) as error:
        checks["core_asset_headers"] = "failed"
        checks["asset_error"] = str(error)
    report["format_and_asset_preflight"] = (
        "passed" if checks["pe32_and_exe_version"] == "passed"
        and checks["core_asset_headers"] == "passed" and checks["canonical_names"]
        else "failed"
    )
    report["remaining_requirements"] = [
        "Lawfully obtained inputs with authorization for intended use",
        "Independent exact-build compatibility evidence, not just version or SHA-1 prefix",
        "Runtime integration that respects applicable protection and authentication",
        "Private native compilation and physical-device validation",
    ]
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--game-dir", required=True, type=pathlib.Path)
    args = parser.parse_args()
    # No approval record, source code, or modified executable is emitted.
    report = review(args.game_dir)
    print(json.dumps(report,indent=2,ensure_ascii=True))
    return 0 if report["format_and_asset_preflight"] == "passed" else 1


if __name__ == "__main__":
    raise SystemExit(main())
