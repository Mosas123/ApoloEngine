import hashlib, json, os, pathlib, subprocess
p = pathlib.Path("evidence")
p.mkdir(exist_ok=True)
block, pin, variant = int(os.environ["BLOCK"]), os.environ["PIN"], os.environ["VARIANT"]
names = ["ShortPause","NearEOF","ResumeEarly","Stop","Replace","Autoplay","ShortAutoplay","LocalPause"]
if block == 2: names.reverse()
results, errors, pids = [], [], set()
for n, name in enumerate(names):
    token = f"{block}-{n}-{name}"
    try:
        status_file = p/f"{token}.exit"
        status = int(status_file.read_text()) if status_file.exists() else None
        bundle = p/f"{token}.xcresult"
        output = p/f"{token}.attachments"
        output.mkdir(exist_ok=False)
        ex = subprocess.run(["xcrun","xcresulttool","export","attachments","--path",str(bundle),"--output-path",str(output)],capture_output=True,text=True)
        (p/f"{token}.export.log").write_text(ex.stdout+"\n"+ex.stderr)
        assert ex.returncode==0, f"export rc={ex.returncode}, test rc={status}"
        traces=[]
        for f in output.rglob("*"):
            if not f.is_file(): continue
            raw=f.read_bytes()
            try: t=json.loads(raw)
            except (UnicodeDecodeError,json.JSONDecodeError): continue
            if isinstance(t,dict) and t.get("schema")=="B105ClockFinishTrace.v1":
                traces.append((raw,t))
        assert len(traces)==1, f"trace count={len(traces)}"
        raw,t=traces[0]
        (p/f"{token}.trace.json").write_bytes(raw)
        assert status==0, f"test rc={status}; trace preserved"
        assert t["clockFix"] is (variant=="clock")
        assert t["pid"]>0 and t["pid"] not in pids
        pids.add(t["pid"])
        assert t["scenario"]==name.lower()
        rows=t["rows"]
        assert rows and all(a["ns"]<=b["ns"] for a,b in zip(rows,rows[1:]))
        def one(kind):
            found=[r for r in rows if r["kind"]==kind]
            assert len(found)==1,(kind,len(found))
            return found[0]
        out=one("outcome")
        epoch=out["epoch"]
        loaded=one("loadReturn")
        eof_observed=one("eofObserved")
        final=one("final")
        assert loaded["epoch"]==eof_observed["epoch"]==epoch and loaded["target"] and eof_observed["target"]
        assert loaded["route"]==eof_observed["route"]=="libavcodec"
        events=[r for r in rows if r["kind"]=="diagnostic"]
        def ev(prefix):
            return [r for r in events if r["event"].startswith(prefix+" ") and f"epoch={epoch}" in r["event"].split()]
        first=ev("renderer.firstPCM")
        enqueues=ev("b105.host.firstEnqueueReturn")
        eof=ev("renderer.decoderEOF")
        fired=ev("renderer.finishFired")
        applied=[r for r in ev("b105.engine.callbackApplied") if f"callbackEpoch={epoch}" in r["event"].split()]
        finished_applied=[r for r in applied if "value=finished" in r["event"].split()]
        assert first and enqueues and eof
        assert first[0]["ns"]<=enqueues[0]["ns"]<=eof[0]["ns"]<=eof_observed["ns"]
        res={"scenario":t["scenario"],"pid":t["pid"],"epoch":epoch,"pin":pin,"variant":variant,
            "token":token,"traceSHA256":hashlib.sha256(raw).hexdigest(),"traceBytes":len(raw),
            "outcome":out,"firstPCM":first,"firstEnqueue":enqueues,"eof":eof,"finishFired":fired,
            "applied":applied,"drainHeld":ev("b105.host.drainHeld"),"drainRearm":ev("b105.host.drainRearm"),
            "drainDiscard":[r for r in events if r["event"].startswith(f"b105.host.drainDiscard targetEpoch={epoch} ")],
            "drainNonfinite":ev("b105.host.drainNonfinite"),"final":final}
        if name in ("Autoplay","ShortAutoplay"):
            assert out["finished"] and final["target"] and final["epoch"]==epoch and finished_applied and fired
        else:
            pause=one("pauseEnter")
            pause_observed=one("pauseObserved")
            paused_applied=[r for r in applied if "value=paused" in r["event"].split() and pause["ns"]<=r["ns"]<=pause_observed["ns"]]
            assert paused_applied and pause["ns"]<=one("pauseReturn")["ns"]<=pause_observed["ns"]
            if name!="ShortPause": assert eof[0]["ns"]<=pause["ns"]
            else: assert pause["ns"]<eof[0]["ns"]
            res.update(pause=pause,pauseObserved=pause_observed,pausedApplied=paused_applied)
            if name in ("Stop","Replace"):
                inv=one("invalidateEnter")
                returned=one("invalidateReturn")
                assert pause_observed["ns"]<=inv["ns"]<=returned["ns"]<=final["ns"]
                assert out["invalidated"] and final["epoch"]==out["finalEpoch"]>epoch and not final["target"]
                assert not [r for r in applied if r["ns"]>=returned["ns"]], "old epoch accepted after invalidation return"
                res.update(oldFireAfterInvalidate=[r for r in fired if r["ns"]>=inv["ns"]],
                    oldFinishBeforeInvalidate=[r for r in finished_applied if r["ns"]<inv["ns"]])
            else:
                hold=one("holdEnd")
                resume=one("resumeEnter")
                assert pause_observed["ns"]<=hold["ns"]<=resume["ns"]<=one("resumeReturn")["ns"]<=final["ns"]
                polls=[r for r in rows if r["kind"]=="pausedPoll"]
                assert polls and all(r["epoch"]==epoch and r["target"] for r in polls)
                clocks=[r["clock"] for r in polls if isinstance(r["clock"],(int,float))]
                assert clocks
                min_hold={"ResumeEarly":0.09,"ShortPause":1.45}.get(name,2.65)
                assert hold["ns"]-polls[0]["ns"]>=min_hold*1e9
                res.update(holdEnd=hold,resume=resume,holdClockMin=min(clocks),holdClockMax=max(clocks),
                    holdClockDrift=max(clocks)-min(clocks),holdStates=list(dict.fromkeys(r["state"] for r in polls)),
                    preResumeFire=[r for r in fired if r["ns"]<resume["ns"]],
                    preResumeFinished=[r for r in finished_applied if r["ns"]<resume["ns"]],
                    postResumeFire=[r for r in fired if r["ns"]>=resume["ns"]],
                    postResumeFinished=[r for r in finished_applied if r["ns"]>=resume["ns"]])
                assert final["epoch"]==epoch and final["target"]
                if out["finished"]: assert res["postResumeFinished"]
        results.append(res)
        print("B105_FINISH_PROCESS "+json.dumps(res,sort_keys=True),flush=True)
    except Exception as e:
        errors.append({"token":token,"error":repr(e)})
summary={"pin":pin,"variant":variant,"block":block,"results":results,"errors":errors}
(p/"summary.json").write_text(json.dumps(summary,indent=2))
print("B105_FINISH_SUMMARY "+json.dumps(summary,sort_keys=True),flush=True)
assert len(results)==8 and len(pids)==8 and not errors
