#!/usr/bin/env python3
"""Observe the registered runtime imports in a synthetic iOS simulator app."""
import json
import pathlib
import shutil
import subprocess
import sys
import time

sys.path.insert(0,str(pathlib.Path(__file__).parents[1]/"tools"))
from runtime_import_validation import registry
from graphics_simulator import sim, collect_failure_diagnostics, BUNDLE


def main():
    app=pathlib.Path(sys.argv[1]).resolve()
    logs=pathlib.Path(sys.argv[2]).resolve()
    logs.mkdir(parents=True,exist_ok=True)
    devices=json.loads(sim("list","devices","available","-j"))["devices"]
    iphones=[d for runtime,items in devices.items() if "iOS" in runtime
             for d in items if d.get("isAvailable") and d["name"].startswith("iPhone")]
    if not iphones:
        raise RuntimeError("No available iPhone simulator")
    device=next((d for d in iphones if d["state"]=="Booted"),iphones[0])
    uid=device["udid"]
    print("Simulator:",device["name"],uid,flush=True)
    if device["state"]!="Booted":
        sim("boot",uid)
    subprocess.run(["xcrun","simctl","bootstatus",uid,"-b"],check=True,timeout=240)
    subprocess.run(["xcrun","simctl","uninstall",uid,BUNDLE],check=False)
    sim("install",uid,app)
    data=pathlib.Path(sim("get_app_container",uid,BUNDLE,"data"))
    folder=data/"Library"/"Application Support"/"SkyrimIOS"/"Integration"
    result=folder/"registry.tsv"
    passed=False
    started=time.time()
    try:
        print(sim("launch",uid,BUNDLE),flush=True)
        for _ in range(90):
            if result.exists():
                observed=registry(result)
                required={("kernel32.dll","HeapAlloc"),("kernel32.dll","QueryPerformanceCounter"),
                          ("user32.dll","GetDC"),("d3d9.dll","Direct3DCreate9"),
                          ("msvcrt.dll","_iob"),("xinput1_3.dll","#2")}
                if len(observed)<100 or not required<=observed:
                    raise RuntimeError("Registry evidence incomplete")
                shutil.copy2(result,logs/"registry.tsv")
                print("PASS: unique resolved registration pairs:",len(observed),flush=True)
                passed=True
                return
            time.sleep(1)
        raise TimeoutError("No completed registry result")
    finally:
        if not passed:
            collect_failure_diagnostics(uid,logs,started)
        if (folder/"graphics-runtime.log").exists():
            shutil.copy2(folder/"graphics-runtime.log",logs/"registry-runtime.log")
        subprocess.run(["xcrun","simctl","terminate",uid,BUNDLE],check=False)
        subprocess.run(["xcrun","simctl","uninstall",uid,BUNDLE],check=False)


if __name__=="__main__":
    main()
