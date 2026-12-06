#!/usr/bin/env python3
"""Exercise the fail-closed startup fixture on a fresh iOS simulator.
All test files are newly authored minimal invalid/synthetic headers."""
import json
import pathlib
import struct
import subprocess
import sys
import time

BUNDLE="org.skyrimport.ios.startupfixture"
def sim(*args):
    return subprocess.check_output(["xcrun","simctl",*map(str,args)],text=True).strip()
def main():
    app=pathlib.Path(sys.argv[1]).resolve()
    devices=json.loads(sim("list","devices","available","-j"))["devices"]
    iphones=[d for runtime,items in devices.items() if "iOS" in runtime
             for d in items if d.get("isAvailable") and d["name"].startswith("iPhone")]
    if not iphones: raise RuntimeError("No available iPhone simulator")
    device=next((d for d in iphones if d["state"]=="Booted"),iphones[0])
    uid=device["udid"]
    print("Simulator:",device["name"],uid,flush=True)
    if device["state"]!="Booted": sim("boot",uid)
    subprocess.run(["xcrun","simctl","bootstatus",uid,"-b"],check=True,timeout=240)
    subprocess.run(["xcrun","simctl","uninstall",uid,BUNDLE],check=False)
    sim("install",uid,app)
    data=pathlib.Path(sim("get_app_container",uid,BUNDLE,"data"))
    result=data/"Documents"/"SkyrimPort"/"startup-result.txt"
    root=data/"Library"/"Application Support"/"SkyrimIOS"/"Game"
    def run_case(label,expected):
        subprocess.run(["xcrun","simctl","terminate",uid,BUNDLE],check=False)
        result.unlink(missing_ok=True)
        print(sim("launch",uid,BUNDLE),flush=True)
        for _ in range(90):
            if result.exists():
                status=result.read_text().strip()
                if status.startswith("rejected:"):
                    print(label,status,flush=True)
                    if not status.startswith(expected): raise AssertionError(status)
                    return
            time.sleep(1)
        raise TimeoutError(f"{label}: no terminal startup result")
    try:
        run_case("missing installation","rejected:data:")
        root.mkdir(parents=True,exist_ok=True)
        (root/"TESV.exe").write_bytes(b"not a PE file")
        run_case("invalid PE","rejected:data:")
        pe=bytearray(128);pe[:2]=b"MZ";struct.pack_into("<I",pe,60,64)
        pe[64:68]=b"PE\0\0";pe[68:70]=b"L\x01";pe[88:90]=b"\x0b\x01"
        for name in ("TESV.exe","d3dx9_42.dll","binkw32.dll","X3DAudio1_7.dll"):
            (root/name).write_bytes(pe)
        assets=root/"Data";assets.mkdir(exist_ok=True)
        (assets/"Skyrim.esm").write_bytes(b"TES4")
        for name in ("Misc","Meshes","Textures"):
            (assets/f"Skyrim - {name}.bsa").write_bytes(b"BSA\0")
        run_case("mismatched fingerprints","rejected:fingerprint:")
        print("PASS: all three fail-closed startup cases",flush=True)
    finally:
        subprocess.run(["xcrun","simctl","terminate",uid,BUNDLE],check=False)
        subprocess.run(["xcrun","simctl","uninstall",uid,BUNDLE],check=False)
if __name__=="__main__": main()
