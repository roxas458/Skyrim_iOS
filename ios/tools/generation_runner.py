"""Portable discovery/lifting driver. No executable modification or downloading."""
import os
import pathlib
import subprocess
import sys

TOOLS = pathlib.Path(__file__).resolve().parents[2] / "tools"
ROLES = ("exe", "d3dx9", "bink", "x3da")
BASES = (None, "08000000", "09000000", "0A000000")


def translate_module(path, role, analysis, gen, timeout=None, buckets=None, log=None):
    if role not in ROLES:
        raise ValueError("Unknown module role")
    base = BASES[ROLES.index(role)]
    suffix = [base] if base else []
    env = os.environ.copy()
    env["LIFT_GAME"] = "skyrim"
    env.pop("LIFT_FILES", None)
    if buckets is not None:
        env["LIFT_FILES"] = str(buckets)
    mapping = analysis / (role + ".json")
    commands = [
        [sys.executable, "-u", str(TOOLS/"discover.py"), str(path), str(mapping), *suffix],
        [sys.executable, "-u", str(TOOLS/"lift.py"), str(path), str(mapping), str(gen), role, *suffix],
    ]
    for command in commands:
        if log is None:
            subprocess.run(command, cwd=TOOLS, env=env, check=True, timeout=timeout)
        else:
            # Unbuffered child output is retained even if a stage fails.
            print(f"{role}: {pathlib.Path(command[2]).name}", flush=True)
            with log.open("a", encoding="utf-8") as stream:
                stream.write(f"\n=== {role}: {pathlib.Path(command[2]).name} ===\n")
                stream.flush()
                subprocess.run(command, cwd=TOOLS, env=env, check=True, timeout=timeout,
                               stdout=stream, stderr=subprocess.STDOUT)
    if not (gen/f"{role}_table.c").is_file() or not (gen/f"funcs_{role}.h").is_file():
        raise ValueError(f"{role}: expected generated table and header")
