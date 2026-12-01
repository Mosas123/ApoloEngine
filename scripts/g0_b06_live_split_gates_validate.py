import json,os,pathlib,subprocess,re
p=pathlib.Path("evidence")
scope=os.environ["SCOPE"];block=int(os.environ["BLOCK"])
root=pathlib.Path(".build/DerivedData/SourcePackages/checkouts")
actual={}
if root.exists():
    for d in root.iterdir():
        if d.is_dir():
            actual[d.name]=subprocess.check_output(["git","-C",str(d),"rev-parse","HEAD"],text=True).strip()
pin="c12701ebf9b51fab0940948dd630c22f041fcfe9"
def classify(cancel,worker,observer,count,failed,entered,wall):
    worker_ms=None if worker is None or worker<cancel else (worker-cancel)/1e6
    observer_ms=(observer-cancel)/1e6
    worker_ok=entered and count==0 and failed is False and worker_ms is not None and worker_ms<8000
    observer_ok=0<=wall<8 and 0<=observer_ms<8000
    if worker is None: verdict="missingReceipt"
    elif not entered or worker<cancel: verdict="coverageInvalid"
    elif not worker_ok: verdict="workerGateRed"
    elif not observer_ok: verdict="observerGateRed"
    else: verdict="bothGreen"
    return worker_ms,observer_ms,worker_ok,observer_ok,verdict
# Deterministic classifier controls, not runtime observations.
calibrations=[
    ("bothGreen", (0,50000000,100000000,0,False,True,.1), True,True),
    ("observerGateRed",(0,50000000,9000000000,0,False,True,9),True,False),
    ("workerGateRed",(0,8100000000,8200000000,0,False,True,8.2),False,False),
    ("missingReceipt",(0,None,9000000000,-999,None,True,9),False,False),
    ("coverageInvalid",(100,-1,200,0,False,True,.000001),False,True),
    ("coverageInvalid",(0,50000000,100000000,0,False,False,.1),False,True),
    ("workerGateRed",(0,50000000,100000000,0,True,True,.1),False,True),
    ("workerGateRed",(0,50000000,100000000,1,False,True,.1),False,True),
    ("observerGateRed",(0,50000000,8000000000,0,False,True,7.99),True,False),
    ("observerGateRed",(0,50000000,100000000,0,False,True,8),True,False)]
for expected,args,w,o in calibrations:
    got=classify(*args)
    assert got[2:]==(w,o,expected),(expected,got)
status=int((p/"test.exit").read_text()) if (p/"test.exit").exists() else None
log=(p/"test.log").read_text(errors="replace") if (p/"test.log").exists() else ""
results=[]
for line in log.splitlines():
    if "B06_LIVE_CI_RESULT {" in line:
        results.append(json.loads(line.split("B06_LIVE_CI_RESULT ",1)[1]))
stages=[m.group(0) for m in re.finditer(r"B06_LIVE_CI_STAGE [A-Za-z]+ ns=\d+ value=-?\d+",log)]
summaries=[];errors=[]
for t in results:
    try:
        assert t["schema"]=="B06LiveSplitGates.v1" and t["pid"]>0
        w,o,wok,ook,verdict=classify(t["cancelNS"],t["workerNS"],t["observerNS"],t["result"],t["workerFailed"],t["waitEntered"],t["elapsedSeconds"])
        assert t["workerOK"]==wok and t["observerOK"]==ook
        assert (w is None and t["workerMS"] is None) or (w is not None and abs(w-t["workerMS"])<1e-6)
        assert abs(o-t["observerMS"])<1e-6
        events=t["events"]
        assert [e["ns"] for e in events]==sorted(e["ns"] for e in events)
        by={}
        for e in events:by.setdefault(e["event"],[]).append(e)
        assert any(e["ns"]<t["cancelNS"] for e in by.get("waitEnter",[]))==t["waitEntered"]
        if wok: assert any(e["value"]==1 for e in by.get("waitExit",[]))
        def ms(a,b):
            return None if a not in by or b not in by else (by[b][0]["ns"]-by[a][0]["ns"])/1e6
        summaries.append({**t,"classification":verdict,"workerToObserverMS":None if w is None else o-w,
            "cancelCallMS":ms("cancelEnter","cancelExit"),"broadcastToWakeMS":ms("ringBroadcast","waitExit"),
            "workerToFulfillMS":None if t["workerNS"] is None or "finishedFulfilled" not in by else (by["finishedFulfilled"][0]["ns"]-t["workerNS"])/1e6})
    except Exception as e:
        errors.append(repr(e))
out={"scope":scope,"block":block,"status":status,"pins":actual,"calibrationPassed":len(calibrations),
     "summaries":summaries,"errors":errors,"stages":stages,"priorityWarnings":log.count("Thread Performance Checker:"),
     "timeoutLines":[l for l in log.splitlines() if "exceeded execution time allowance" in l],
     "suiteFailures":[l for l in log.splitlines() if "Test Case" in l and "failed (" in l],
     "suiteSummaries":[l for l in log.splitlines() if "Executed " in l and "tests skipped" in l][-2:]}
(p/"split-summary.json").write_text(json.dumps(out,indent=2))
print("B06_LIVE_SPLIT_GATES "+json.dumps(out,sort_keys=True),flush=True)
assert actual.get("FFmpegBuild")==pin,"dependency not verified"
assert len(summaries)==1 and not errors,"coverage/receipt validation failed"
assert summaries[0]["workerOK"] and summaries[0]["observerOK"],"independent gate red"
assert status==0,"historical suite red; preserve failure"
