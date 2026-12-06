#!/usr/bin/env python3
"""Summarize private session evidence without treating Present as visible gameplay."""
import argparse
import json
import pathlib

MANUAL=("main_menu","new_game_loaded","movement_camera","interaction","audio",
        "save_reload","background_resume","ten_minute_session","no_unexpected_exit")
PHASES=("session","preflight_verified","guest_memory","shims_ready","platform_ready",
        "modules_loaded","guest_entry")
def summarize(path,checks):
    lines=pathlib.Path(path).read_text(encoding="utf-8").splitlines()
    if not lines or lines[0]!="skyrim-ios-gameplay-v1":
        raise ValueError("Invalid gameplay event header")
    rows=[]
    for line in lines[1:]:
        t,name,a,b=line.split("\t")
        row=(int(t),name,int(a),int(b))
        if row[0]<0 or (rows and row[0]<rows[-1][0]):raise ValueError("Invalid event time")
        rows.append(row)
    cursor=0
    for row in rows:
        if cursor<len(PHASES) and row[1]==PHASES[cursor]:cursor+=1
    device=next((r for r in rows if r[1]=="create_device" and r[2]==1),None)
    first=next((r for r in rows if r[1]=="first_present" and r[2]==1),None)
    totals=[r for r in rows if r[1]=="present_totals"]
    good,bad=totals[-1][2:] if totals else (0,0)
    if any(r[2]<0 or r[3]<0 for r in totals):raise ValueError("Invalid presentation count")
    if any(b[2]<a[2] or b[3]<a[3] for a,b in zip(totals,totals[1:])):raise ValueError("Nonmonotonic counts")
    seconds=max(0,(totals[-1][0]-first[0])/1000) if first and totals else 0
    manual={k:checks.get(k) is True for k in MANUAL}
    reasons=[]
    if cursor!=len(PHASES):reasons.append("incomplete ordered startup phases")
    if not device or not first or good<120:reasons.append("insufficient successful presentation evidence")
    if seconds<600:reasons.append("less than 10 minutes between first Present and final sample")
    if bad:reasons.append("failed Present calls require investigation")
    if any(r[1]=="startup_rejected" or (r[1]=="runtime_return" and r[2]!=0) for r in rows):reasons.append("startup rejected or nonzero runtime exit")
    if not any(r[1]=="background" for r in rows) or not any(r[1]=="foreground" for r in rows):reasons.append("no observed lifecycle roundtrip")
    if not all(manual.values()):reasons.append("manual device checks incomplete")
    return {"status":"review_ready" if not reasons else "not_verified","successful_presents":good,"failed_presents":bad,
            "elapsed_since_first_present_seconds":seconds,"startup_phases_observed":cursor,
            "manual_checks":manual,"blockers":reasons,
            "limitation":"Present counts and self-reported checks are not independent proof of playable Skyrim."}
def main():
    p=argparse.ArgumentParser()
    p.add_argument("events",type=pathlib.Path)
    p.add_argument("--checklist",type=pathlib.Path)
    a=p.parse_args()
    checks=json.loads(a.checklist.read_text()) if a.checklist else {}
    result=summarize(a.events,checks)
    print(json.dumps(result,indent=2))
    return 0 if result["status"]=="review_ready" else 1
if __name__=="__main__":raise SystemExit(main())
