import hashlib,json,math,os,pathlib,subprocess
p=pathlib.Path("evidence")
block,pin=int(os.environ["BLOCK"]),os.environ["PIN"]
names=["Control","LocalPlaying","StallRecover","StallStop","NaN","PosInf","NegInf"]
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
            if isinstance(t,dict) and t.get("schema")=="B105DrainSeamTrace.v1": traces.append((raw,t))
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
        assert all(f["mode"]==name for f in fs)
        assert [int(f["count"]) for f in fs]==list(range(1,len(fs)+1))
        if name in ("StallRecover","StallStop"):
            assert len(fs)>=2 and all(float(f["clock"])==0 for f in fs[:2])
        if name=="NaN": assert math.isnan(float(fs[0]["clock"]))
        if name=="PosInf": assert float(fs[0]["clock"])==math.inf
        if name=="NegInf": assert float(fs[0]["clock"])==-math.inf
        applied=ev("b105.engine.callbackApplied")
        result={"scenario":name,"pid":t["pid"],"epoch":epoch,"sha256":hashlib.sha256(raw).hexdigest(),"samples":fs,"pcmFrames":144000,"return":returned[0],"postRate":rate[0],"stateApplied":applied,"firstFinitePublication":ev("b105.host.firstFinitePublication"),"rearm":ev("b105.host.drainRearm"),"discard":discard_events(),"nonfinite":ev("b105.host.drainNonfinite"),"finish":ev("renderer.finishFired"),"outcome":out,"final":one("final"),"stop": [r for r in rows if r["kind"]=="stopReturn"],"beforeStop":[r for r in rows if r["kind"]=="beforeStop"]}
        results.append(result)
        print("B105_DRAIN_SEAM_PROCESS "+json.dumps(result,sort_keys=True),flush=True)
    except Exception as e: errors.append({"token":token,"error":repr(e)})
summary={"pin":pin,"block":block,"results":results,"errors":errors}
(p/"summary.json").write_text(json.dumps(summary,indent=2))
print("B105_DRAIN_SEAM_SUMMARY "+json.dumps(summary,sort_keys=True),flush=True)
assert len(results)==len(names) and len(pids)==len(names) and not errors
