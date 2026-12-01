import hashlib, json, os, pathlib, subprocess
from fractions import Fraction
p=pathlib.Path("evidence")
p.mkdir(exist_ok=True)
block,pin,variant=int(os.environ["BLOCK"]),os.environ["PIN"],os.environ["VARIANT"]
names=["DecoderBack","DecoderForward","HostBack","HostForward"]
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
            if isinstance(t,dict) and t.get("schema")=="B105SeekBridgeTrace.v1": traces.append((raw,t))
        assert len(traces)==1,f"trace count={len(traces)}"
        raw,t=traces[0]
        (p/f"{token}.trace.json").write_bytes(raw)
        assert status==0,f"test rc={status}; trace preserved"
        assert t["noFlush"] is (variant=="noflush")
        assert t["pid"]>0 and t["pid"] not in pids
        pids.add(t["pid"])
        assert t["scenario"]==name.lower()
        target=19200 if name.endswith("Back") else 120000
        assert Fraction(str(t["target"]))*48000==target
        rows=t["rows"]
        assert rows and all(a["ns"]<=b["ns"] for a,b in zip(rows,rows[1:]))
        def kinds(kind): return [r for r in rows if r["kind"]==kind]
        def one(kind):
            rr=kinds(kind)
            assert len(rr)==1,(kind,len(rr))
            return rr[0]
        out=one("outcome")
        seek=one("seekEnter")
        returned=one("seekReturn")
        assert seek["ns"]<=returned["ns"]<=out["ns"]
        result={"token":token,"scenario":t["scenario"],"pid":t["pid"],"targetTicks":target,
                "expectedFrames":144000-target,"traceSHA256":hashlib.sha256(raw).hexdigest(),
                "traceBytes":len(raw),"outcome":out}
        if name.startswith("Decoder"):
            initial=one("initialEOF")
            assert initial["frames"]==144000 and initial["ns"]<=seek["ns"]
            events=[r["event"] for r in kinds("decoderEvent")]
            seek_results=[e for e in events if e.startswith("seekResult ")]
            assert len(seek_results)==1 and "rc=0 " in seek_results[0] and f"target={target} " in seek_results[0] and "eofBefore=true" in seek_results[0]
            assert out["eof"] and out["repeatedEOF"]
            pcm=kinds("pcm")
            ticks=[Fraction(r["ptsValue"]*48000,r["ptsScale"]) for r in pcm]
            frames=[r["frames"] for r in pcm]
            assert all(n>0 for n in frames) and sum(frames)==out["frames"]
            assert all(x.denominator==1 for x in ticks)
            ticks=list(map(int,ticks))
            gaps=[b-(a+n) for a,n,b in zip(ticks,frames,ticks[1:])]
            first=ticks[0] if ticks else None
            end=ticks[-1]+frames[-1] if ticks else None
            discards=[e for e in events if e.startswith("discard ")]
            result.update(seekResult=seek_results[0],packets=[e for e in events if e.startswith("packet ")],
                rawFrames=[e for e in events if e.startswith("frame ")],discards=discards,
                discardedFrames=sum(int(e.split("samples=")[1].split()[0]) for e in discards),
                readStatuses=[e for e in events if e.startswith("readStatus ")],
                pcm=pcm,firstTicks=first,endTicks=end,gaps=gaps,
                exactTimeline=(first==target and end==144000 and sum(frames)==144000-target and all(g==0 for g in gaps)))
        else:
            epoch=out["epoch"]
            loaded=one("loadReturn")
            eof=one("eofObserved")
            paused=one("pauseObserved")
            observed=one("seekObserved")
            hold=one("holdEnd")
            resume=one("resumeEnter")
            final=one("final")
            assert loaded["ns"]<=eof["ns"]<=one("pauseEnter")["ns"]<=paused["ns"]<=seek["ns"]<=returned["ns"]<=observed["ns"]<=hold["ns"]<=resume["ns"]<=final["ns"]<=out["ns"]
            assert all(r["epoch"]==epoch and r["track"] and r["route"]=="libavcodec" for r in [loaded,eof,paused,observed,hold,resume,final])
            assert paused["state"]=="paused"
            events=kinds("diagnostic")
            def ev(prefix): return [r for r in events if r["event"].startswith(prefix+" ") and f"epoch={epoch}" in r["event"].split()]
            first=ev("renderer.firstPCM")
            eofs=ev("renderer.decoderEOF")
            applied=ev("b105.engine.callbackApplied")
            fires=ev("renderer.finishFired")
            assert any(r["ns"]<=eof["ns"] for r in eofs)
            assert any(r["ns"]<=eof["ns"] for r in first)
            assert any("value=paused" in r["event"].split() and r["ns"]<=paused["ns"] for r in applied)
            post_seek=[r for r in first if seek["ns"]<=r["ns"]<=observed["ns"]]
            # Event may arrive between wait result and observation: retain raw
            # timing rather than converting a boundary race into false certainty.
            if out["reprime"]: assert post_seek
            polls=kinds("holdPoll")
            assert polls and polls[-1]["ns"]-polls[0]["ns"]>=1.45e9
            assert all(r["epoch"]==epoch and r["track"] for r in polls)
            clocks=[r["clock"] for r in polls if isinstance(r["clock"],(int,float))]
            assert clocks
            post_resume=[r for r in applied if "value=finished" in r["event"].split() and r["ns"]>=resume["ns"]]
            if out["finished"]: assert post_resume
            result.update(firstPCM=first,postSeekFirstPCM=post_seek,eof=eofs,applied=applied,
                seekObserved=observed,holdEnd=hold,holdStates=list(dict.fromkeys(r["state"] for r in polls)),
                holdClockMin=min(clocks),holdClockMax=max(clocks),holdClockDrift=max(clocks)-min(clocks),
                preResumeFire=[r for r in fires if seek["ns"]<=r["ns"]<resume["ns"]],
                postResumeFire=[r for r in fires if r["ns"]>=resume["ns"]],
                postResumeFinished=post_resume,final=final)
        results.append(result)
        print("B105_SEEK_PROCESS "+json.dumps(result,sort_keys=True),flush=True)
    except Exception as e: errors.append({"token":token,"error":repr(e)})
summary={"pin":pin,"variant":variant,"block":block,"results":results,"errors":errors}
(p/"summary.json").write_text(json.dumps(summary,indent=2))
print("B105_SEEK_SUMMARY "+json.dumps(summary,sort_keys=True),flush=True)
assert len(results)==4 and len(pids)==4 and not errors
