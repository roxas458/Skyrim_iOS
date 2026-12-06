#!/usr/bin/env python3
"""Read-only readiness summary; does not launch, translate or alter a game."""
import argparse
import json
import pathlib

import input_review as ir


def summarize(root):
    result=ir.review(root)
    checks=result["checks"]
    return {
        "schema":1,
        "format_and_asset_preflight":result["format_and_asset_preflight"],
        "upstream_reference_prefix":checks["upstream_reference_prefix"],
        "external_import_counts":checks.get("external_import_counts",{}),
        "import_resolution":"not_tested_on_game",
        "exact_build_compatibility":"not_established",
        "authorization":"not_established_by_file_inspection",
        "authentication":"not_validated",
        "native_game_execution":"not_tested",
        "device_execution":"not_tested",
        "status":"blocked_pending_independent_review",
        "generation_approval":False,
    }


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--game-dir",required=True,type=pathlib.Path)
    args=parser.parse_args()
    result=summarize(args.game_dir)
    print(json.dumps(result,indent=2))
    return 0 if result["format_and_asset_preflight"]=="passed" else 1


if __name__=="__main__":
    raise SystemExit(main())
