import hashlib,json,math,os,pathlib,subprocess
p=pathlib.Path("evidence")
block,pin=int(os.environ["BLOCK"]),os.environ["PIN"]
names=["Healthy","Transient","NaNPersist","PosInfPersist","NegInfPersist","StallPersist","Progress","PauseResume","Stop","Replace"]
if block==2: names.reverse()
results,errors,pids=[],[],set()
for n,name in enumerate(names):
    token=f"{block}-{n}-{name}"
    try:
        status=int((p/f"{token}.exit").read_text())
        output=p/f"{token}.attachments"; output.mkdir(exist_ok=False)
        ex=subprocess.run(["xcrun","xcresulttool","export","attachments","--path",str(p/f"{token}.xcresult"),"--output-path",str(output)],capture_output=True,text=True)
        (p/f"{token}.export.log").write_text(ex.stdout+"\n"+ex.stderr)
        assert ex.returncode==0, f"export rc={ex.returncode}, test rc={status}"
        traces=[]
        for f in output.rglob("*"):
            if not f.is_file(): continue
            raw=f.read_bytes()
            try: t=json.loads(raw)
            except (UnicodeDecodeError,json.JSONDecodeError): continue
            if isinstance(t,dict) and t.get("schema")=="B105BoundedDrainTrace.v1": traces.append((raw,t))
        assert len(traces)==1
        raw,t=traces[0]; (p/f"{token}.trace.json").write_bytes(raw)
        assert status==0 and t["scenario"]==name and t["pid"]>0 and t["pid"] not in pids
        pids.add(t["pid"])
        rows=t["rows"]
        assert rows and all(a["ns"]<=b["ns"] for a,b in zip(rows,rows[1:]))
        def one(kind):
            rr=[r for r in rows if r["kind"]==kind]
            assert len(rr)==1,(kind,len(rr))
            return rr[0]
        out=one("outcome"); epoch=out["epoch"]; loaded=one("loadReturn")
        assert loaded["epoch"]==epoch and loaded["route"]=="libavcodec" and loaded["track"]=="first" and out["covered"]
        def ev(prefix):
            return [r for r in rows if r.get("event","").startswith(prefix+" ") and f"epoch={epoch}" in r["event"].split()]
        def discard_events():
            return [r for r in rows if r.get("event","").startswith("b105.host.drainDiscard ") and f"targetEpoch={epoch}" in r["event"].split()]
        def fields(r): return dict(s.split("=",1) for s in r["event"].split() if "=" in s)
        samples=ev("b105.host.drainSeam")
        returned=ev("b105.host.orderEnqueueReturned"); rate=ev("b105.host.orderPostRate")
        assert returned and rate and samples and returned[0]["ns"]<=rate[0]["ns"]<=samples[0]["ns"]
        pcm=ev("b105.host.successorPCM")
        assert pcm and sum(int(fields(r)["samples"]) for r in pcm)==144000
        fs=[fields(r) for r in samples]
        assert fs[0]["mode"]==name
        applied=ev("b105.engine.callbackApplied")
        checks=ev("b105.host.boundedCheck")
        fails=ev("b105.host.boundedFail")
        finish=ev("renderer.finishFired")
        final=one("final")
        def state_is_failed(s): return s.startswith("failed")
        def finish_clock(r): return float(fields(r)["clock"])
        # Keep runtime outcomes observable; acceptance is separate from evidence completeness.
        if name=="Transient": assert math.isnan(float(fs[0]["clock"]))
        if name in ("NaNPersist","PauseResume","Stop","Replace"): assert math.isnan(float(fs[0]["clock"]))
        if name=="PosInfPersist": assert float(fs[0]["clock"])==math.inf
        if name=="NegInfPersist": assert float(fs[0]["clock"])==-math.inf
        if name=="StallPersist": assert float(fs[0]["clock"])==0
        if name=="Progress": assert float(fs[0]["clock"])==0.5
        outcome_ok=False
        if name in ("Healthy","Transient","Progress","PauseResume"):
            outcome_ok=out["finished"] and len(finish)==1 and not fails and finish_clock(finish[0])>=3
            if name=="Transient": outcome_ok=outcome_ok and len(fs)==4 and math.isnan(float(fs[0]["clock"])) and float(fs[1]["clock"])==math.inf and float(fs[2]["clock"])==-math.inf
            if name=="Progress": outcome_ok=outcome_ok and len(fs)==6 and [float(f["clock"]) for f in fs]==[0.5,1,1.5,2,2.5,3]
            if name=="PauseResume": outcome_ok=outcome_ok and one("paused")["state"]=="paused" and one("pauseHeld")["state"]=="paused"
        elif name in ("NaNPersist","PosInfPersist","NegInfPersist","StallPersist"):
            outcome_ok=state_is_failed(final["state"]) and len(fails)==1 and len(fs)==5 and not finish and int(fields(fails[0])["count"])==5
        elif name=="Stop":
            outcome_ok=final["state"]=="idle" and final["epoch"]!=epoch and not finish and not fails and len(discard_events())>=1
        elif name=="Replace":
            new_epoch=one("replaceReturn")["epoch"]
            new_finish=[r for r in rows if r.get("event","").startswith("renderer.finishFired ") and f"epoch={new_epoch}" in r["event"].split()]
            new_pcm=[r for r in rows if r.get("event","").startswith("b105.host.successorPCM ") and f"epoch={new_epoch}" in r["event"].split()]
            outcome_ok=new_epoch!=epoch and final["epoch"]==new_epoch and final["track"]=="second" and out["finished"] and len(new_finish)==1 and finish_clock(new_finish[0])>=3 and sum(int(fields(r)["samples"]) for r in new_pcm)==144000 and not fails and not finish
        result={"scenario":name,"pid":t["pid"],"epoch":epoch,"sha256":hashlib.sha256(raw).hexdigest(),"samples":fs,"pcmFrames":144000,"return":returned[0],"postRate":rate[0],"stateApplied":applied,"checks":checks,"fails":fails,"rearm":ev("b105.host.boundedRearm"),"discard":discard_events(),"held":ev("b105.host.drainHeld"),"finish":finish,"outcome":out,"final":final,"acceptance":outcome_ok,"commands":[r for r in rows if r["kind"] in ("stopReturn","pauseReturn","paused","pauseHeld","playReturn","replaceEnter","replaceReturn")]}
        results.append(result)
        print("B105_BOUNDED_DRAIN_PROCESS "+json.dumps(result,sort_keys=True),flush=True)
    except Exception as e: errors.append({"token":token,"error":repr(e)})
summary={"pin":pin,"block":block,"results":results,"errors":errors}
(p/"summary.json").write_text(json.dumps(summary,indent=2))
print("B105_BOUNDED_DRAIN_SUMMARY "+json.dumps(summary,sort_keys=True),flush=True)
assert len(results)==len(names) and len(pids)==len(names) and not errors
# Behavioral failures remain visible in summary, and fail the gate without losing traces.
assert all(r["acceptance"] for r in results), "bounded policy acceptance failure"
