import hashlib, json, os, pathlib, subprocess
p = pathlib.Path("evidence")
p.mkdir(exist_ok=True)
block, pin, variant = int(os.environ["BLOCK"]), os.environ["PIN"], os.environ["VARIANT"]
names = ["FreshDefault","FreshPause","WarmDefault","WarmPause","FreshPausePlay","WarmPausePlay","FreshStop","WarmReplace","FreshShortPause"]
if block == 2: names.reverse()
results, errors, pids = [], [], set()
for n, name in enumerate(names):
    token = f"{block}-{n}-{name}"
    try:
        status_file = p / f"{token}.exit"
        status = int(status_file.read_text()) if status_file.exists() else None
        bundle = p / f"{token}.xcresult"
        output = p / f"{token}.attachments"
        output.mkdir(exist_ok=False)
        ex = subprocess.run(["xcrun","xcresulttool","export","attachments","--path",str(bundle),"--output-path",str(output)],capture_output=True,text=True)
        (p/f"{token}.export.log").write_text(ex.stdout+"\n"+ex.stderr)
        assert ex.returncode == 0, f"export rc={ex.returncode}, test rc={status}"
        traces = []
        for f in output.rglob("*"):
            if not f.is_file(): continue
            raw = f.read_bytes()
            try: t = json.loads(raw)
            except (UnicodeDecodeError,json.JSONDecodeError): continue
            if isinstance(t,dict) and t.get("schema") == "B105EventBoundedTrace.v1":
                traces.append((raw,t))
        assert len(traces)==1, f"trace count={len(traces)}"
        raw,t=traces[0]
        (p/f"{token}.trace.json").write_bytes(raw)
        assert status == 0, f"test rc={status}; trace preserved"
        assert t["intentFix"] is (variant=="both") and t["stateFix"] is (variant=="both")
        assert t["pid"]>0 and t["pid"] not in pids
        pids.add(t["pid"])
        prefix = "Fresh" if name.startswith("Fresh") else "Warm"
        action = name[len(prefix):].lower()
        assert t["scenario"] == prefix.lower()+"-"+action
        rows=t["rows"]
        assert rows and all(a["ns"]<=b["ns"] for a,b in zip(rows,rows[1:]))
        def one(kind):
            found=[r for r in rows if r["kind"]==kind]
            assert len(found)==1,(kind,len(found))
            return found[0]
        probe, outcome, final = one("probeRequested"),one("outcome"),one("final")
        epoch=outcome["epoch"]
        assert probe["epoch"]==epoch and probe["target"]
        events=[r for r in rows if r["kind"]=="diagnostic"]
        def ev(prefix):
            return [r for r in events if r["event"].startswith(prefix+" ") and f"epoch={epoch}" in r["event"].split()]
        result={"token":token,"scenario":t["scenario"],"pid":t["pid"],"epoch":epoch,"pin":pin,"variant":variant,"traceSHA256":hashlib.sha256(raw).hexdigest(),"traceBytes":len(raw),"finalState":final["state"],"outcome":outcome}
        if action in ("stop","replace"):
            assert outcome["invalidated"] and final["epoch"]>epoch and not final["target"]
            discard=[r for r in events if r["event"].startswith(f"b105.engine.probeDiscard targetEpoch={epoch} ")]
            assert len(discard)==1 and not ev("renderer.firstPCM") and not ev(f"b105.engine.installLibav targetEpoch={epoch}")
            assert discard[0]["ns"]>=one("invalidateEnter")["ns"]
            result.update(invalidated=True,discarded=True)
        else:
            returned=one("loadReturn"); end=one("autonomousEnd")
            assert returned["epoch"]==end["epoch"]==epoch and returned["target"] and end["target"]
            assert returned["route"]=="libavcodec" and end["ns"]>=returned["ns"]
            poll=[r for r in rows if r["kind"]=="beforePlayPoll"]
            assert poll and all(r["epoch"]==epoch and r["target"] for r in poll)
            play=[r for r in rows if r["kind"]=="playEnter"]
            assert len(play)==int(outcome["recoveryIssued"])
            assert not play or play[0]["ns"]>=end["ns"]
            before=end["ns"]
            first=ev("renderer.firstPCM")
            begin=ev("b105.host.firstEnqueueBegin")
            done=ev("b105.host.firstEnqueueReturn")
            assert len(first)<=1 and len(begin)<=1 and len(done)<=1
            if begin: assert first and first[0]["ns"]<=begin[0]["ns"]
            if done: assert begin and begin[0]["ns"]<=done[0]["ns"]
            applied=[r for r in ev("b105.engine.callbackApplied") if f"callbackEpoch={epoch}" in r["event"].split()]
            post=[r for r in poll if done and r["ns"]>=done[0]["ns"] and isinstance(r["clock"],(int,float))]
            eof=ev("renderer.decoderEOF")
            fired=ev("renderer.finishFired")
            def prior(rr): return [r for r in rr if r["ns"]<=before]
            result.update(invalidated=False, observationReason=outcome["observationReason"],
                stateAtAutonomousEnd=end["state"], clockAtAutonomousEnd=end["clock"],
                autonomousFinished=outcome["autonomousFinished"], recoveryIssued=outcome["recoveryIssued"],
                firstPCMBeforeRecovery=bool(prior(first)), enqueueReturnBeforeRecovery=bool(prior(done)),
                enqueueMs=(done[0]["ns"]-begin[0]["ns"])/1e6 if done else None,
                postEnqueuePollCount=len(post), postEnqueueClockMin=min((r["clock"] for r in post),default=None),
                postEnqueueClockMax=max((r["clock"] for r in post),default=None),
                preRecoveryEOF=prior(eof),preRecoveryFinish=prior(fired),preRecoveryApplied=prior(applied),
                firstPCM=first,firstEnqueueBegin=begin,firstEnqueueReturn=done,
                firstRate=ev("b105.host.firstRateBefore requested=0")+ev("b105.host.firstRateBefore requested=1"),
                actualRate=ev("b105.host.firstRateAfter"),
                finitePublication=ev("b105.host.firstFinitePublication value=playing")+ev("b105.host.firstFinitePublication value=paused"),
                allApplied=applied)
        results.append(result)
        print("B105_EVENT_PROCESS "+json.dumps(result,sort_keys=True),flush=True)
    except Exception as e:
        errors.append({"token":token,"error":repr(e)})
summary={"block":block,"pin":pin,"variant":variant,"results":results,"errors":errors}
(p/"summary.json").write_text(json.dumps(summary,indent=2))
print("B105_EVENT_SUMMARY "+json.dumps(summary,sort_keys=True),flush=True)
assert len(results)==9 and len(pids)==9 and not errors
