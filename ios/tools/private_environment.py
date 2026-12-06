#!/usr/bin/env python3
"""Check build tools only; never inspect or transfer game data."""
import argparse
import json
import pathlib
import platform
import re
import subprocess
import sys

from select_moltenvk import select

PIN = "81541f6488c5feeace53867fc8ab612e578766da"


def command(*args):
    try:
        p = subprocess.run(args, capture_output=True, text=True, timeout=30)
        return p.stdout.strip() if p.returncode == 0 else None
    except (OSError, subprocess.SubprocessError):
        return None


def inspect(*, package=None, sdk="iphoneos", system=None, run=command):
    system = system or platform.system()
    cmake = run("cmake", "--version")
    match = re.search(r"cmake version (\d+)\.(\d+)", cmake or "")
    checks = {
        "python_3_10_or_newer": sys.version_info >= (3, 10),
        "git": bool(run("git", "--version")),
        "cmake_3_22_or_newer": bool(match and tuple(map(int, match.groups())) >= (3, 22)),
        "macos": system == "Darwin",
        "xcode": False,
        "ios_sdk": False,
        "clang": False,
        "moltenvk_slice": False,
    }
    if system == "Darwin":
        checks["xcode"] = bool(run("xcodebuild", "-version"))
        checks["ios_sdk"] = bool(run("xcrun", "--sdk", sdk, "--show-sdk-path"))
        checks["clang"] = bool(run("xcrun", "--sdk", sdk, "--find", "clang"))
    if package is not None:
        try:
            select(package, sdk)
            checks["moltenvk_slice"] = True
        except (OSError, ValueError, KeyError, TypeError):
            pass
    toolchain = all(v for k, v in checks.items() if k != "moltenvk_slice")
    return {
        "schema": 1,
        "host": system,
        "sdk": sdk,
        "checks": checks,
        "toolchain_ready": toolchain,
        "dependency_layout_ready": checks["moltenvk_slice"],
        "environment_ready": all(checks.values()),
        "game_compatibility": "not_validated",
        "game_build": "not_performed",
        "generation_approval": False,
        "dependency_pin": PIN,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--moltenvk-package", type=pathlib.Path)
    parser.add_argument("--sdk", default="iphoneos", choices=("iphoneos", "iphonesimulator"))
    parser.add_argument("--require-toolchain", action="store_true")
    parser.add_argument("--require-environment", action="store_true")
    args = parser.parse_args()
    result = inspect(package=args.moltenvk_package, sdk=args.sdk)
    print(json.dumps(result, indent=2))
    if args.require_environment and not result["environment_ready"]:
        return 1
    if args.require_toolchain and not result["toolchain_ready"]:
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
