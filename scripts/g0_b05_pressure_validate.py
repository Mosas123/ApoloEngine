import hashlib,json,os,pathlib,subprocess
p=pathlib.Path("evidence")
block,pin=int(os.environ["BLOCK"]),os.environ["PIN"]
names=["AACControl","AACPressure","AACSeek","AACReopen","OpusControl","OpusPressure","OpusSeek","OpusReopen","WMA2Control","WMA2Pressure","WMA2Seek","WMA2Reopen"]
if block==2:names.reverse()
manifest={r["key"]:r for r in json.loads(pathlib.Path("b05-fixtures/manifest.json").read_text())["fixtures"]}
results,errors,pids=[],[],set()
def summarize(t):
    ev=t["events"]
    packets=[r for r in ev if r["kind"]=="packet"]
    sends=[r for r in ev if r["kind"]=="send"]
    releases=[r for r in ev if r["kind"]=="release"]
    flush=[r for r in ev if r["kind"]=="flushSend"]
    receives=[r for r in ev if r["kind"]=="receive"]
    assert [r["id"] for r in packets]==list(range(1,len(packets)+1))
    assert [r["id"] for r in releases]==[r["id"] for r in packets]
    for packet,release in zip(packets,releases):
        ss=[r for r in sends if r["id"]==packet["id"]]
        assert ss and all(r["fingerprint"]==packet["fingerprint"]==release["fingerprint"] for r in ss)
        assert release["accepted"]==(ss[-1]["result"]>=0)
    assert t["frames"]==sum(r["frames"] for r in t["buffers"])
    accepted_flush=next((i for i,r in enumerate(ev) if r["kind"]=="flushSend" and r["result"]>=0),None)
    after_flush=sum(r["samples"] for r in ev[accepted_flush+1:] if r["kind"]=="receive" and r["result"]>=0) if accepted_flush is not None else 0
    pressure=[r for r in sends+flush if r["result"]==-35 and not r["injected"]]
    return {**{k:t[k] for k in ("terminal","error","frames","buffers","pcmSHA256","repeatTerminal","repeatError","repeatDelta")},
        "packets":len(packets),"accepted":sum(r["accepted"] for r in releases),"sendCount":len(sends),
        "actualAgain":len(pressure),"actualSendAgain":sum(r["kind"]=="send" for r in pressure),"actualFlushAgain":sum(r["kind"]=="flushSend" for r in pressure),
        "afterAcceptedFlushFrames":after_flush,"lastReceive":receives[-1]["result"] if receives else None,
        "flush":flush,"injected":[r for r in ev if r.get("injected")]}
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
            if isinstance(t,dict) and t.get("schema")=="B05CodecPressureTrace.v1":traces.append((raw,t))
        assert len(traces)==1
        raw,t=traces[0];(p/f"{token}.trace.json").write_bytes(raw)
        assert status==0 and t["codec"]+t["mode"]==name and t["pid"]>0 and t["pid"] not in pids
        pids.add(t["pid"])
        assert t["fixtureSHA256"]==manifest[t["codec"]]["fileSHA256"]
        phases={k:summarize(v) for k,v in t["phases"].items()}
        result={"scenario":name,"codec":t["codec"],"mode":t["mode"],"pid":t["pid"],"fixtureSHA256":t["fixtureSHA256"],"traceSHA256":hashlib.sha256(raw).hexdigest(),"transitionError":t["transitionError"],"phases":phases}
        results.append(result)
    except Exception as e:errors.append({"token":token,"error":repr(e)})
def repeat_ok(a):return a["repeatTerminal"]==a["terminal"] and a["repeatError"]==a["error"] and a["repeatDelta"]==0
def exact(a,b):return a["frames"]==b["frames"] and a["pcmSHA256"]==b["pcmSHA256"] and a["buffers"]==b["buffers"]
def good(a):return a["terminal"]=="eof" and a["frames"]>0 and a["accepted"]==a["packets"] and a["lastReceive"]==-541478725 and repeat_ok(a)
controls={r["codec"]:r["phases"].get("actual") for r in results if r["mode"]=="Control"}
for r in results:
    mode=r["mode"]; ph=r["phases"]; a=ph.get("actual"); f=ph.get("fault"); control=controls.get(r["codec"])
    ok=bool(a and control and good(a) and not r["transitionError"])
    if mode=="Pressure":ok=ok and a["actualSendAgain"]>0 and not a["injected"] and exact(a,control)
    if mode in ("Seek","Reopen"):
        ok=ok and f is not None and f["terminal"]=="throw" and "-1094995529" in f["error"] and repeat_ok(f)
        if mode=="Seek":ok=ok and ph.get("reference") is not None and good(ph["reference"]) and exact(a,ph["reference"])
        else:ok=ok and exact(a,control)
    r["acceptance"]=bool(ok)
    # Preserve full attachments; print compact summaries rather than all buffer hashes.
    print("B05_PRESSURE_PROCESS "+json.dumps({**r,"phases":{k:{x:y for x,y in q.items() if x!="buffers"} for k,q in ph.items()}},sort_keys=True),flush=True)
summary={"pin":pin,"block":block,"results":results,"errors":errors}
(p/"summary.json").write_text(json.dumps(summary,indent=2))
print("B05_PRESSURE_SUMMARY "+json.dumps({"pin":pin,"block":block,"count":len(results),"accepted":sum(r["acceptance"] for r in results),"errors":errors}),flush=True)
assert len(results)==len(names) and len(pids)==len(names) and not errors
assert all(r["acceptance"] for r in results),"candidate behavioral gate; see saved traces"
