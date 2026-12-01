import hashlib, json, os, pathlib, subprocess
p=pathlib.Path("evidence")
p.mkdir(exist_ok=True)
block,pin,variant=int(os.environ["BLOCK"]),os.environ["PIN"],os.environ["VARIANT"]
names=["SeekBack","SeekForward","RepeatedPause","QueuePaused","QueueEarly","NativePause"]
if block==2: names.reverse()
results,errors,pids=[],[],set()
for n,name in enumerate(names):
    token=f"{block}-{n}-{name}"
    try:
        status_file=p/f"{token}.exit"
        status=int(status_file.read_text()) if status_file.exists() else None
        output=p/f"{token}.attachments"
        output.mkdir(exist_ok=False)
        ex=subprocess.run(["xcrun","xcresulttool","export","attachments","--path",str(p/f"{token}.xcresult"),"--output-path",str(output)],capture_output=True,text=True)
        (p/f"{token}.export.log").write_text(ex.stdout+"\n"+ex.stderr)
        assert ex.returncode==0,f"export rc={ex.returncode}, test rc={status}"
        traces=[]
        for f in output.rglob("*"):
            if not f.is_file(): continue
            raw=f.read_bytes()
            try: t=json.loads(raw)
            except (UnicodeDecodeError,json.JSONDecodeError): continue
            if isinstance(t,dict) and t.get("schema")=="B105DrainInteractionTrace.v1": traces.append((raw,t))
        assert len(traces)==1,f"trace count={len(traces)}"
        raw,t=traces[0]
        (p/f"{token}.trace.json").write_bytes(raw)
        assert status==0,f"test rc={status}; trace preserved"
        assert t["clockFix"] is (variant=="clock")
        assert t["pid"]>0 and t["pid"] not in pids
        pids.add(t["pid"])
        assert t["scenario"]==name.lower()
        rows=t["rows"]
        assert rows and all(a["ns"]<=b["ns"] for a,b in zip(rows,rows[1:]))
        def kinds(kind): return [r for r in rows if r["kind"]==kind]
        def one(kind):
            rr=kinds(kind)
            assert len(rr)==1,(kind,len(rr))
            return rr[0]
        out=one("outcome")
        epoch=out["epoch"]
        loaded=one("loadReturn")
        final=one("final")
        assert loaded["epoch"]==final["epoch"]==epoch and loaded["track"]=="first"
        assert loaded["route"]==("avPlayer" if name=="NativePause" else "libavcodec")
        events=[r for r in rows if r["kind"]=="diagnostic"]
        def ev(prefix): return [r for r in events if r["event"].startswith(prefix+" ") and f"epoch={epoch}" in r["event"].split()]
        first=ev("renderer.firstPCM")
        eof=ev("renderer.decoderEOF")
        fired=ev("renderer.finishFired")
        applied=ev("b105.engine.callbackApplied")
        changes=ev("b105.engine.trackChangeApplied")
        result={"token":token,"scenario":t["scenario"],"pid":t["pid"],"epoch":epoch,
            "traceSHA256":hashlib.sha256(raw).hexdigest(),"traceBytes":len(raw),"outcome":out,
            "final":final,"firstPCM":first,"eof":eof,"finishFired":fired,"applied":applied,
            "trackChanges":changes,"successorNotify":ev("b105.host.successorNotify"),
            "held":ev("b105.host.drainHeld"),"discard":[r for r in events if r["event"].startswith(f"b105.host.drainDiscard targetEpoch={epoch} ")],
            "rearm":ev("b105.host.drainRearm"),"nonfinite":ev("b105.host.drainNonfinite")}
        if name=="NativePause":
            assert not first and not fired and not changes
            result["nativeStart"]=one("nativeStartObserved")
            if out["started"]:
                assert one("pauseEnter")["ns"]<=one("pauseObserved")["ns"]<=one("resumeEnter")["ns"]<=final["ns"]
        elif name=="QueueEarly":
            q=one("queueEnter"); qr=one("queueReturn")
            assert loaded["ns"]<=q["ns"]<=qr["ns"]<=one("advanceObserved")["ns"]
            result["queueBeforeObservedEOF"]=not any(r["ns"]<qr["ns"] for r in eof)
        else:
            pause=one("pauseEnter"); paused=one("pauseObserved"); e=one("eofObserved")
            assert first and eof and first[0]["ns"]<=eof[0]["ns"]<=e["ns"]<=pause["ns"]<=paused["ns"]
            assert any("value=paused" in r["event"].split() and pause["ns"]<=r["ns"]<=paused["ns"] for r in applied)
            hold=one("holdEnd"); resume=one("resumeEnter")
            assert paused["ns"]<=hold["ns"]<=resume["ns"]<=final["ns"]
            result.update(pauseObserved=paused,holdEnd=hold,resume=resume,
                preResumeFire=[r for r in fired if pause["ns"]<=r["ns"]<resume["ns"]],
                preResumeFinished=[r for r in applied if "value=finished" in r["event"].split() and pause["ns"]<=r["ns"]<resume["ns"]],
                postResumeFinished=[r for r in applied if "value=finished" in r["event"].split() and r["ns"]>=resume["ns"]],
                preResumeTrackChanges=[r for r in changes if r["ns"]<resume["ns"]])
            if name.startswith("Seek"):
                seek=one("seekEnter"); observed=one("seekObserved"); so=one("seekOutcome")
                assert paused["ns"]<=seek["ns"]<=observed["ns"]<=hold["ns"] and so["reprime"]
                assert any(seek["ns"]<=r["ns"]<=observed["ns"] for r in first)
                result.update(seekOutcome=so,seekObserved=observed)
            if name=="RepeatedPause":
                assert len(kinds("cyclePauseObserved"))==len(kinds("cyclePlayEnter"))==2
                result["cycles"]=kinds("cyclePauseObserved")
            if name=="QueuePaused":
                assert paused["ns"]<=one("queueEnter")["ns"]<=one("queueReturn")["ns"]<=hold["ns"]
        polls=kinds("holdPoll")
        if polls:
            clocks=[r["clock"] for r in polls if isinstance(r["clock"],(int,float))]
            assert clocks and all(r["epoch"]==epoch for r in polls)
            assert polls[-1]["ns"]-polls[0]["ns"] >= (0.95 if name=="NativePause" else 2.95)*1e9
            result.update(holdClockMin=min(clocks),holdClockMax=max(clocks),holdClockDrift=max(clocks)-min(clocks),
                holdStates=list(dict.fromkeys(r["state"] for r in polls)),
                holdTracks=list(dict.fromkeys(r["track"] for r in polls)))
        results.append(result)
        print("B105_DRAIN_PROCESS "+json.dumps(result,sort_keys=True),flush=True)
    except Exception as e: errors.append({"token":token,"error":repr(e)})
policy_file=p/"policy.exit"
policy_status=int(policy_file.read_text()) if policy_file.exists() else None
summary={"pin":pin,"variant":variant,"block":block,"results":results,"errors":errors,"policyExit":policy_status}
(p/"summary.json").write_text(json.dumps(summary,indent=2))
print("B105_DRAIN_SUMMARY "+json.dumps(summary,sort_keys=True),flush=True)
assert len(results)==6 and len(pids)==6 and not errors and policy_status==0
