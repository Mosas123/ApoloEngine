import hashlib, json, math, os, pathlib, subprocess
p=pathlib.Path("evidence")
p.mkdir(exist_ok=True)
block,pin,variant=int(os.environ["BLOCK"]),os.environ["PIN"],os.environ["VARIANT"]
names=["Early","Late","LatePaused","StopPending"]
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
            if isinstance(t,dict) and t.get("schema")=="B105SuccessorTrace.v1": traces.append((raw,t))
        assert len(traces)==1,f"trace count={len(traces)}"
        raw,t=traces[0]
        (p/f"{token}.trace.json").write_bytes(raw)
        assert status==0,f"test rc={status}; trace preserved"
        assert t["noJump"] is (variant in ("nojump","both"))
        assert t["clockBoundary"] is (variant in ("clock","both"))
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
        q,qr,obs=one("queueEnter"),one("queueReturn"),one("preparedObserved")
        final=one("final")
        assert loaded["epoch"]==q["epoch"]==qr["epoch"]==obs["epoch"]==epoch
        assert loaded["route"]=="libavcodec" and loaded["track"]=="first"
        assert loaded["ns"]<=q["ns"]<=qr["ns"]<=obs["ns"]<=final["ns"]<=out["ns"]
        events=kinds("diagnostic")
        def ev(prefix): return [r for r in events if r["event"].startswith(prefix+" ") and f"epoch={epoch}" in r["event"].split()]
        def fields(r): return dict(s.split("=",1) for s in r["event"].split() if "=" in s)
        prepared=ev("b105.host.successorPrepared")
        notify=ev("b105.host.successorNotify")
        applied=ev("b105.engine.trackChangeApplied")
        assert len(prepared)==1 and q["ns"]<=prepared[0]["ns"]<=obs["ns"]
        boundary=float(fields(prepared[0])["boundary"])
        assert math.isfinite(boundary)
        assert all(math.isfinite(float(fields(r)["clock"])) for r in notify)
        pcm=[]
        for r in ev("b105.host.successorPCM"):
            f=fields(r)
            pts,end,clock=map(float,(f["pts"],f["end"],f["clock"]))
            samples=int(f["samples"])
            assert all(math.isfinite(v) for v in (pts,end,clock)) and samples>0
            pcm.append({"ns":r["ns"],"pts":pts,"end":end,"clock":clock,"samples":samples})
        assert pcm
        a=[r for r in pcm if r["ns"]<prepared[0]["ns"]]
        b=[r for r in pcm if r["ns"]>=prepared[0]["ns"]]
        def coverage(rr):
            return {"count":len(rr),"frames":sum(r["samples"] for r in rr),
                "firstPTS":rr[0]["pts"] if rr else None,"end":rr[-1]["end"] if rr else None,
                "maxInternalGap":max((abs(y["pts"]-x["end"]) for x,y in zip(rr,rr[1:])),default=None)}
        result={"token":token,"scenario":t["scenario"],"pid":t["pid"],"epoch":epoch,
            "traceSHA256":hashlib.sha256(raw).hexdigest(),"traceBytes":len(raw),"outcome":out,
            "prepared":prepared,"notify":notify,"trackChanges":applied,"boundary":boundary,
            "notifyOffsets":[float(fields(r)["clock"])-float(fields(r)["boundary"]) for r in notify],
            "a":coverage(a),"b":coverage(b),"pcm":pcm,
            "boundaryGap":b[0]["pts"]-a[-1]["end"] if a and b else None,
            "firstSuccessorClock":b[0]["clock"] if b else None,
            "rearm":ev("b105.host.successorRearm"),"firstPCM":ev("renderer.firstPCM"),
            "boundaryDiscards":[r for r in events if r["event"].startswith(f"b105.host.boundaryDiscard targetEpoch={epoch} ")],
            "finishFired":ev("renderer.finishFired"),"queueEnter":q,"preparedObserved":obs,"final":final}
        eofs=ev("renderer.decoderEOF")
        if name=="Early":
            result["queuedBeforePreparation"]=qr["ns"]<=prepared[0]["ns"]
            result["queueBeforeObservedEOF"]=not any(r["ns"]<qr["ns"] for r in eofs)
        else:
            e=one("eofObserved")
            assert any(r["ns"]<=e["ns"] for r in eofs) and e["ns"]<=q["ns"]
        if name in ("LatePaused","StopPending"):
            paused=one("pauseObserved")
            assert paused["state"]=="paused" and paused["ns"]<=q["ns"]
            assert any("value=paused" in r["event"].split() and r["ns"]<=paused["ns"] for r in ev("b105.engine.callbackApplied"))
            result["pauseObserved"]=paused
        if name=="LatePaused":
            hold,resume=one("holdEnd"),one("resumeEnter")
            assert obs["ns"]<=hold["ns"]<=resume["ns"]
            polls=kinds("holdPoll")
            assert polls and polls[-1]["ns"]-polls[0]["ns"]>=1.45e9
            assert all(r["epoch"]==epoch for r in polls)
            clocks=[r["clock"] for r in polls if isinstance(r["clock"],(int,float))]
            assert clocks
            result.update(holdEnd=hold,holdStates=list(dict.fromkeys(r["state"] for r in polls)),
                holdTracks=list(dict.fromkeys(r["track"] for r in polls)),holdClockDrift=max(clocks)-min(clocks),
                preResumeNotify=[r for r in notify if r["ns"]<resume["ns"]],
                preResumeTrackChanges=[r for r in applied if r["ns"]<resume["ns"]],
                resume=resume)
        if name=="StopPending":
            stop=one("stopReturn")
            assert obs["ns"]<=one("stopEnter")["ns"]<=stop["ns"]<=final["ns"]
            assert final["epoch"]>epoch and final["epoch"]==out["finalEpoch"]
            polls=kinds("stopPoll")
            assert polls and polls[-1]["ns"]-polls[0]["ns"]>=1.95e9
            result.update(stopReturn=stop,postStopNotify=[r for r in notify if r["ns"]>=stop["ns"]],
                postStopApplied=[r for r in applied if r["ns"]>=stop["ns"]],
                stopStates=list(dict.fromkeys(r["state"] for r in polls)),stopTracks=list(dict.fromkeys(r["track"] for r in polls)))
        else:
            assert final["epoch"]==epoch
            result["advanceObserved"]=one("advanceObserved")
        results.append(result)
        print("B105_SUCCESSOR_PROCESS "+json.dumps(result,sort_keys=True),flush=True)
    except Exception as e: errors.append({"token":token,"error":repr(e)})
summary={"pin":pin,"variant":variant,"block":block,"results":results,"errors":errors}
(p/"summary.json").write_text(json.dumps(summary,indent=2))
print("B105_SUCCESSOR_SUMMARY "+json.dumps(summary,sort_keys=True),flush=True)
assert len(results)==4 and len(pids)==4 and not errors
