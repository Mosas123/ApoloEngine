import hashlib, json, math, os, pathlib, subprocess
p=pathlib.Path("evidence")
p.mkdir(exist_ok=True)
block,pin,variant=int(os.environ["BLOCK"]),os.environ["PIN"],os.environ["VARIANT"]
names=["Single","Successor"]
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
            if isinstance(t,dict) and t.get("schema")=="B105EnqueueOrderTrace.v1": traces.append((raw,t))
        assert len(traces)==1,f"trace count={len(traces)}"
        raw,t=traces[0]
        (p/f"{token}.trace.json").write_bytes(raw)
        assert status==0,f"test rc={status}; trace preserved"
        after=variant in ("after","afterdelay")
        delay=variant in ("beforedelay","afterdelay")
        assert t["after"] is after and t["delay"] is delay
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
        loaded,final=one("loadReturn"),one("final")
        assert loaded["epoch"]==final["epoch"]==epoch and loaded["route"]=="libavcodec" and loaded["track"]=="first"
        events=kinds("diagnostic")
        def ev(prefix): return [r for r in events if r["event"].startswith(prefix+" ") and f"epoch={epoch}" in r["event"].split()]
        def fields(r): return dict(s.split("=",1) for s in r["event"].split() if "=" in s)
        def first(prefix):
            rr=ev(prefix)
            assert rr,prefix
            return rr[0]
        firstpcm=first("renderer.firstPCM")
        before=first("b105.host.orderPreEnqueue")
        begin=first("b105.host.firstEnqueueBegin")
        returned=first("b105.host.orderEnqueueReturned")
        ratebefore=first("b105.host.firstRateBefore")
        rateafter=first("b105.host.firstRateAfter")
        post=first("b105.host.orderPostRate")
        assert firstpcm["ns"]<=before["ns"]<=begin["ns"]<=returned["ns"]<=post["ns"]<=out["ns"]
        if after: assert returned["ns"]<=ratebefore["ns"]<=rateafter["ns"]<=post["ns"]
        else: assert firstpcm["ns"]<=ratebefore["ns"]<=rateafter["ns"]<=before["ns"]
        def clock(r):
            v=float(fields(r)["clock"])
            assert math.isfinite(v)
            return v
        def rate(r):
            v=float(fields(r)["rate"])
            assert math.isfinite(v)
            return v
        result={"token":token,"scenario":t["scenario"],"pid":t["pid"],"epoch":epoch,
            "traceSHA256":hashlib.sha256(raw).hexdigest(),"traceBytes":len(raw),"outcome":out,
            "firstPCM":firstpcm,"preEnqueue":before,"actualEnqueueBegin":begin,"actualEnqueueReturn":returned,
            "actualEnqueueMs":(returned["ns"]-begin["ns"])/1e6,"clockAtReturn":clock(returned),
            "rateAtReturn":rate(returned),"firstRateBefore":ratebefore,"firstRateAfter":rateafter,
            "postRate":post,"postRateClock":clock(post),"final":final}
        db,de=ev("b105.host.orderDelayBegin"),ev("b105.host.orderDelayEnd")
        if delay:
            assert db and de and before["ns"]<=db[0]["ns"]<=de[0]["ns"]<=begin["ns"]
            elapsed=(de[0]["ns"]-db[0]["ns"])/1e6
            assert elapsed>=3490
            result.update(delayBegin=db[0],delayEnd=de[0],delayMs=elapsed,delayClockDelta=clock(de[0])-clock(db[0]))
        else: assert not db and not de
        pcm=[]
        for r in ev("b105.host.successorPCM"):
            f=fields(r)
            v={k:float(f[k]) for k in ("pts","end","clock")}
            assert all(math.isfinite(x) for x in v.values())
            v.update(ns=r["ns"],samples=int(f["samples"]))
            assert v["samples"]>0
            pcm.append(v)
        prepared=ev("b105.host.successorPrepared")
        assert len(prepared)<=1
        a=[r for r in pcm if not prepared or r["ns"]<prepared[0]["ns"]]
        b=[r for r in pcm if prepared and r["ns"]>=prepared[0]["ns"]]
        def coverage(rr): return {"frames":sum(r["samples"] for r in rr),"count":len(rr),
            "first":rr[0]["pts"] if rr else None,"end":rr[-1]["end"] if rr else None}
        result.update(pcm=pcm,a=coverage(a),b=coverage(b),prepared=prepared,
            boundaryGap=b[0]["pts"]-a[-1]["end"] if a and b else None,
            firstAClock=a[0]["clock"] if a else None,
            firstAClockAhead=a[0]["clock"]-a[0]["pts"] if a else None,
            applied=ev("b105.engine.callbackApplied"),notify=ev("b105.host.successorNotify"),
            trackChanges=ev("b105.engine.trackChangeApplied"),finish=ev("renderer.finishFired"))
        if name=="Single": assert not prepared and not b
        else:
            q,qr=one("queueEnter"),one("queueReturn")
            assert loaded["ns"]<=q["ns"]<=qr["ns"]<=final["ns"]
            result.update(queueEnter=q,queueReturn=qr)
        results.append(result)
        print("B105_ORDER_PROCESS "+json.dumps(result,sort_keys=True),flush=True)
    except Exception as e: errors.append({"token":token,"error":repr(e)})
summary={"pin":pin,"variant":variant,"block":block,"results":results,"errors":errors}
(p/"summary.json").write_text(json.dumps(summary,indent=2))
print("B105_ORDER_SUMMARY "+json.dumps(summary,sort_keys=True),flush=True)
assert len(results)==2 and len(pids)==2 and not errors
