import hashlib,json,os,pathlib,subprocess
p=pathlib.Path("evidence")
block,pin=int(os.environ["BLOCK"]),os.environ["PIN"]
names=["TokenInline","TokenGlobalDefault","TokenGlobalMatched","TokenSerialDefault","RingGlobalDefault"]
if block==2:names.reverse()
results,errors,pids=[],[],set()
for n,name in enumerate(names):
    token=f"{block}-{n}-{name}"
    try:
        status=int((p/f"{token}.exit").read_text())
        output=p/f"{token}.attachments";output.mkdir(exist_ok=False)
        ex=subprocess.run(["xcrun","xcresulttool","export","attachments","--path",str(p/f"{token}.xcresult"),"--output-path",str(output)],capture_output=True,text=True)
        (p/f"{token}.export.log").write_text(ex.stdout+"\n"+ex.stderr)
        assert ex.returncode==0
        traces=[]
        for f in output.rglob("*"):
            if not f.is_file():continue
            raw=f.read_bytes()
            try:t=json.loads(raw)
            except (UnicodeDecodeError,json.JSONDecodeError):continue
            if isinstance(t,dict) and t.get("schema")=="B06LiveWaiterTrace.v1":traces.append((raw,t))
        assert len(traces)==1
        raw,t=traces[0];(p/f"{token}.trace.json").write_bytes(raw)
        assert status==0 and t["scenario"]==name and t["pid"]>0 and t["pid"] not in pids
        pids.add(t["pid"])
        assert [r["trial"] for r in t["trials"]]==[1,2,3]
        trials=[]
        for r in t["trials"]:
            events=r["events"]
            assert [e["ns"] for e in events]==sorted(e["ns"] for e in events)
            by={}
            for e in events:by.setdefault(e["event"],[]).append(e)
            def first(k):return by.get(k,[{}])[0].get("ns")
            def delta(a,b):
                x,y=first(a),first(b)
                return None if x is None or y is None else (y-x)/1e6
            def value(k):return by.get(k,[{}])[0].get("value")
            def ordered(*keys):
                values=[first(k) for k in keys]
                return all(x is not None for x in values) and values==sorted(values)
            direct=name.startswith("Ring")
            coverage=r["waitEntered"] and ordered("workerScheduled","workerStarted","ringLockRequest","ringLockAcquired","waitEnter","callerObservedWait","cancelScheduled","cancelStarted")
            close_order=ordered("cancelStarted","ringCloseLockRequest","ringCloseLockAcquired","ringBroadcast","ringCloseUnlocked","cancelReturned")
            read_order=ordered("ringBroadcast","waitExit","ringReadUnlocked","readReturned","readError")
            if not direct:
                close_order=close_order and ordered("cancelStarted","tokenDetached","streamCloseLockRequest","streamCloseLockAcquired","streamCloseStateUnlocked","ringCloseLockRequest","ringCloseUnlocked","streamCloseExit","cancelReturned")
                read_order=read_order and ordered("ringReadUnlocked","streamRingReturned","streamReadStateLockRequest","streamReadStateLockAcquired","streamReadExit","readReturned")
            latency=delta("cancelStarted","readReturned")
            ok=coverage and r["cancelReturned"] and r["readerReturned"] and close_order and read_order and value("readReturned")==0 and value("readError")==0 and value("waitExit")==1 and latency is not None and 0<=latency<8000
            trials.append({"trial":r["trial"],"acceptance":bool(ok),"coverage":bool(coverage),"cancelReturned":r["cancelReturned"],"readerReturned":r["readerReturned"],
              "workerDispatchMs":delta("workerScheduled","workerStarted"),"cancelDispatchMs":delta("cancelScheduled","cancelStarted"),"cancelCallMs":delta("cancelStarted","cancelReturned"),
              "closeStateLockMs":delta("streamCloseLockRequest","streamCloseLockAcquired"),"ringCloseLockMs":delta("ringCloseLockRequest","ringCloseLockAcquired"),
              "broadcastToWakeMs":delta("ringBroadcast","waitExit"),"wakeToReadReturnMs":delta("waitExit","readReturned"),"readStateLockMs":delta("streamReadStateLockRequest","streamReadStateLockAcquired"),
              "cancelToReadReturnMs":latency,"waitExits":[e["value"] for e in by.get("waitExit",[])],"readCount":value("readReturned"),"readError":value("readError"),"callerMain":by.get("cancelStarted",[{}])[0].get("main"),"events":events})
        result={"scenario":name,"pid":t["pid"],"traceSHA256":hashlib.sha256(raw).hexdigest(),"trials":trials,"acceptance":all(r["acceptance"] for r in trials)}
        results.append(result)
        print("B06_LIVE_WAITER_PROCESS "+json.dumps(result,sort_keys=True),flush=True)
    except Exception as e:errors.append({"token":token,"error":repr(e)})
summary={"pin":pin,"block":block,"results":results,"errors":errors}
(p/"summary.json").write_text(json.dumps(summary,indent=2))
print("B06_LIVE_WAITER_SUMMARY "+json.dumps({"pin":pin,"block":block,"count":len(results),"acceptedTrials":sum(r["acceptance"] for x in results for r in x["trials"]),"errors":errors}),flush=True)
assert len(results)==len(names) and len(pids)==len(names) and not errors
assert all(r["acceptance"] for r in results),"liveness gate; preserve stage evidence"
