import hashlib,json,os,pathlib,subprocess,re
p=pathlib.Path("evidence")
scope=os.environ["SCOPE"];block=int(os.environ["BLOCK"])
root=pathlib.Path(".build/DerivedData/SourcePackages/checkouts")
actual={}
if root.exists():
    for d in root.iterdir():
        if d.is_dir():
            actual[d.name]=subprocess.check_output(["git","-C",str(d),"rev-parse","HEAD"],text=True).strip()
pin="13f1dc4f0b2e6bc637e085ac73bc01797bf127f8"
status=int((p/"test.exit").read_text()) if (p/"test.exit").exists() else None
log=(p/"test.log").read_text(errors="replace") if (p/"test.log").exists() else ""
results=[]
for line in log.splitlines():
    if "B06_LIVE_CI_RESULT {" in line:
        results.append(json.loads(line.split("B06_LIVE_CI_RESULT ",1)[1]))
stages=[m.group(0) for m in re.finditer(r"B06_LIVE_CI_STAGE [A-Za-z]+ ns=\d+ value=-?\d+",log)]
summaries=[]
for t in results:
    events=t["events"]
    by={}
    for e in events:by.setdefault(e["event"],[]).append(e)
    def ms(a,b):
        if a not in by or b not in by:return None
        return (by[b][0]["ns"]-by[a][0]["ns"])/1e6
    summary={"schema":t["schema"],"pid":t["pid"],"elapsedSeconds":t["elapsedSeconds"],"result":t["result"],
        "workerDispatchMs":ms("workerScheduled","workerStarted"),"startedWaitMs":ms("startedWaitEnter","startedWaitExit"),
        "cancelCallMs":ms("cancelEnter","cancelExit"),"broadcastToWakeMs":ms("ringBroadcast","waitExit"),
        "wakeToReadMs":ms("waitExit","readerReturned"),"cancelToReadMs":ms("cancelEnter","readerReturned"),
        "readToFinishedMs":ms("readerReturned","finishedFulfilled"),"readToWaitExitMs":ms("readerReturned","finishedWaitExit"),
        "finishedWaitMs":ms("finishedWaitEnter","finishedWaitExit"),"waitEnteredBeforeCancel":ms("waitEnter","cancelEnter"),
        "waitExits":[e["value"] for e in by.get("waitExit",[])],"events":events}
    summaries.append(summary)
out={"scope":scope,"block":block,"status":status,"pins":actual,"stages":stages,"summaries":summaries,
     "priorityWarnings":log.count("Thread Performance Checker:"),"timeoutLines":[l for l in log.splitlines() if "exceeded execution time allowance" in l],
     "suiteSummaries":[l for l in log.splitlines() if "Executed " in l and "tests skipped" in l][-2:]}
(p/"context-summary.json").write_text(json.dumps(out,indent=2))
print("B06_LIVE_CI_CONTEXT "+json.dumps(out,sort_keys=True),flush=True)
assert list(actual.values()).count(pin)==1,"dependency not verified"
# Retain original XCTest failure rather than normalize a red observation.
assert status==0 and len(summaries)==1,"CI gate or coverage failed"
assert summaries[0]["result"]==0 and summaries[0]["elapsedSeconds"]<8
