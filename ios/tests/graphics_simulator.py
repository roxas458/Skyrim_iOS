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

def collect_failure_diagnostics(uid,logs,started):
    # Collect recent reports for the synthetic app and its simulator Metal service.
    roots=[pathlib.Path.home()/"Library"/"Logs"/"DiagnosticReports",
           pathlib.Path.home()/"Library"/"Developer"/"CoreSimulator"/"Devices"/uid/"data"/"Library"/"Logs"/"CrashReporter"]
    for root in roots:
        if root.is_dir():
            for source in (p for name in ("SkyrimIOSIntegration*", "SimMetalHost*") for p in root.rglob(name)):
                try:
                    if source.is_file() and source.suffix in (".ips",".crash") and source.stat().st_mtime>=started-5:
                        shutil.copy2(source,logs/source.name)
                        print("Crash report:",source.name,flush=True)
                except OSError as e:
                    print("Crash report copy failed:",e,flush=True)
    try:
        with (logs/"simulator-app.log").open("w") as out:
            subprocess.run(["xcrun","simctl","spawn",uid,"log","show","--last","5m","--style","compact",
                            "--predicate",'process == "SkyrimIOSIntegration" OR (eventMessage CONTAINS[c] "org.skyrimport.ios.integration")'],
                           stdout=out,stderr=subprocess.STDOUT,timeout=45,check=False)
        print("--- simulator-app.log (tail) ---",flush=True)
        system_log=(logs/"simulator-app.log").read_text(errors="replace")
        print(system_log[-8000:],flush=True)
        for line in system_log.splitlines():
            if any(term in line for term in ("SimMetalHost", "XPC_ERROR_CONNECTION_INTERRUPTED", "domain:metal(", "MTLSimDriver")):
                print("Metal service:",line,flush=True)
        # Host-side service may fail outside the simulated device's log store.
        try:
            with (logs/"metal-host.log").open("w") as out:
                subprocess.run(["/usr/bin/log","show","--last","5m","--style","compact",
                                "--predicate",'process == "SimMetalHost" OR process == "SkyrimIOSIntegration"'],
                               stdout=out,stderr=subprocess.STDOUT,timeout=45,check=False)
        except (OSError,subprocess.TimeoutExpired) as e:
            print("Host Metal log collection unavailable:",e,flush=True)
    except (OSError,subprocess.TimeoutExpired) as e:
        print("Simulator log collection unavailable:",e,flush=True)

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
    started=time.time()
    passed=False
    try:
        launch=sim("launch",uid,BUNDLE)
        print(launch,flush=True)
        pid=int(launch.rsplit(":",1)[1].strip())
        last_status=None
        for _ in range(180):
            if result.exists():
                status=json.loads(result.read_text())
                if status!=last_status:
                    print("Graphics progress:",json.dumps(status),flush=True)
                    last_status=status
                if status.get("state") in ("passed","failed"):
                    print(json.dumps(status,indent=2),flush=True)
                    if (status.get("state")!="passed" or status.get("phase")!="complete"
                        or status.get("dispatch") is not True or status.get("device") is not True
                        or status.get("readback") is not True or status.get("presented")!=120):
                        raise RuntimeError("Graphics fixture did not pass all checks")
                    subprocess.run(["xcrun","simctl","io",uid,"screenshot",str(logs/"synthetic-frame.png")],check=True,timeout=10)
                    print("PASS: synthetic dispatch, D3D9 device, color readback and 120 Present calls",flush=True)
                    passed=True
                    return
            if subprocess.run(["kill","-0",str(pid)],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL).returncode!=0:
                raise RuntimeError(f"Fixture exited before terminal result; last status: {last_status}")
            time.sleep(1)
        raise TimeoutError("No terminal graphics result; inspect last recorded phase and DXVK logs")
    finally:
        if not passed:
            collect_failure_diagnostics(uid,logs,started)
        if folder.is_dir():
            for source in folder.glob("*"):
                if source.is_file() and (source.suffix==".log" or source.name=="graphics-result.json"):
                    shutil.copy2(source,logs/source.name)
                    if source.name=="graphics-result.json" or source.suffix==".log":
                        print(f"--- {source.name} (tail) ---",flush=True)
                        print(source.read_text(errors="replace")[-5000:],flush=True)
        subprocess.run(["xcrun","simctl","terminate",uid,BUNDLE],check=False)
        subprocess.run(["xcrun","simctl","uninstall",uid,BUNDLE],check=False)
if __name__=="__main__":main()
