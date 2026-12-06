#!/usr/bin/env python3
"""Run the synthetic graphics fixture in a simulator, never the private game."""
import json
import pathlib
import shutil
import subprocess
import sys
import time

BUNDLE="org.skyrimport.ios.integration"
def sim(*args):
    return subprocess.check_output(["xcrun","simctl",*map(str,args)],text=True).strip()

def main():
    app=pathlib.Path(sys.argv[1]).resolve()
    logs=pathlib.Path(sys.argv[2]).resolve()
    logs.mkdir(parents=True,exist_ok=True)
    devices=json.loads(sim("list","devices","available","-j"))["devices"]
    iphones=[d for runtime,items in devices.items() if "iOS" in runtime
             for d in items if d.get("isAvailable") and d["name"].startswith("iPhone")]
    if not iphones:raise RuntimeError("No available iPhone simulator")
    device=next((d for d in iphones if d["state"]=="Booted"),iphones[0])
    uid=device["udid"]
    print("Simulator:",device["name"],uid,flush=True)
    if device["state"]!="Booted":sim("boot",uid)
    subprocess.run(["xcrun","simctl","bootstatus",uid,"-b"],check=True,timeout=240)
    subprocess.run(["xcrun","simctl","uninstall",uid,BUNDLE],check=False)
    sim("install",uid,app)
    data=pathlib.Path(sim("get_app_container",uid,BUNDLE,"data"))
    folder=data/"Library"/"Application Support"/"SkyrimIOS"/"Integration"
    result=folder/"graphics-result.json"
    try:
        print(sim("launch",uid,BUNDLE),flush=True)
        for _ in range(180):
            if result.exists():
                status=json.loads(result.read_text())
                if status.get("state") in ("passed","failed"):
                    print(json.dumps(status,indent=2),flush=True)
                    if (status.get("state")!="passed" or status.get("phase")!="complete"
                        or status.get("dispatch") is not True or status.get("device") is not True
                        or status.get("readback") is not True or status.get("presented")!=120):
                        raise RuntimeError("Graphics fixture did not pass all checks")
                    subprocess.run(["xcrun","simctl","io",uid,"screenshot",str(logs/"synthetic-frame.png")],check=True,timeout=10)
                    print("PASS: synthetic dispatch, D3D9 device, color readback and 120 Present calls",flush=True)
                    return
            time.sleep(1)
        raise TimeoutError("No terminal graphics result; inspect last recorded phase and DXVK logs")
    finally:
        if folder.is_dir():
            for source in folder.glob("*"):
                if source.is_file() and (source.suffix==".log" or source.name=="graphics-result.json"):
                    shutil.copy2(source,logs/source.name)
        subprocess.run(["xcrun","simctl","terminate",uid,BUNDLE],check=False)
        subprocess.run(["xcrun","simctl","uninstall",uid,BUNDLE],check=False)
if __name__=="__main__":main()
