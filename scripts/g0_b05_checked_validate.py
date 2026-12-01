import hashlib,json,os,pathlib,subprocess
p=pathlib.Path("evidence")
block,pin=int(os.environ["BLOCK"]),os.environ["PIN"]
names=["Control","SendAgainOnce","SendAgainTwice","SendFatalOnce","ReceiveFatal","ReceiveEOF","FlushAgain","FlushAgainTwice","FlushFatal","FlushReceiveFatal","FlushReceiveAgain"]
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
            if isinstance(t,dict) and t.get("schema")=="B05CheckedPacketTrace.v1": traces.append((raw,t))
        assert len(traces)==1
        raw,t=traces[0]; (p/f"{token}.trace.json").write_bytes(raw)
        assert status==0 and t["mode"]==name and t["pid"]>0 and t["pid"] not in pids
        pids.add(t["pid"])
        ev=t["events"]; packets=[r for r in ev if r["kind"]=="packet"]
        sends=[r for r in ev if r["kind"]=="send"]
        releases=[r for r in ev if r["kind"]=="release"]
        flush=[r for r in ev if r["kind"]=="flushSend"]
        received=[r for r in ev if r["kind"]=="receive"]
        assert len(packets)>=2 and [r["id"] for r in packets]==list(range(1,len(packets)+1))
        assert [r["id"] for r in releases]==[r["id"] for r in packets]
        assert len(flush)<=16 and t["terminal"] in ("eof","throw")
        for packet,release in zip(packets,releases):
            ss=[r for r in sends if r["id"]==packet["id"]]
            assert 1<=len(ss)<=16
            assert [r["attempt"] for r in ss]==list(range(1,len(ss)+1))
            assert all(r["fingerprint"]==packet["fingerprint"]==release["fingerprint"] for r in ss)
            assert release["accepted"]==(ss[-1]["result"]>=0)
        injected=[r for r in ev if r.get("injected")]
        expected=0 if name=="Control" else (2 if name.endswith("Twice") else 1)
        assert len(injected)==expected,(name,len(injected))
        if name.startswith("Send"): assert all(r["kind"]=="send" and r["id"]==2 for r in injected)
        if name.startswith("Receive"): assert all(r["kind"]=="receive" and r["id"]==2 for r in injected)
        if name.startswith("FlushReceive"): assert all(r["kind"]=="receive" and r["flushing"] for r in injected)
        elif name.startswith("Flush"): assert all(r["kind"]=="flushSend" for r in injected)
        assert t["frames"]==sum(b["frames"] for b in t["buffers"])
        result={"scenario":name,"pid":t["pid"],"traceSHA256":hashlib.sha256(raw).hexdigest(),"terminal":t["terminal"],"error":t["error"],"repeatTerminal":t["repeatTerminal"],"repeatError":t["repeatError"],"repeatEventDelta":t["repeatEventDelta"],"frames":t["frames"],"pcmSHA256":t["pcmSHA256"],"packetCount":len(packets),"sendCount":len(sends),"accepted":sum(r["accepted"] for r in releases),"dropped":[r["id"] for r in releases if not r["accepted"]],"receivedFrames":sum(r["samples"] for r in received),"receiveResults":[r["result"] for r in received if r["result"]<0],"injected":injected,"packet2Sends":[r for r in sends if r["id"]==2],"flush":flush,"buffers":t["buffers"],"lastReceive":received[-1] if received else None}
        results.append(result)
        print("B05_CHECKED_PROCESS "+json.dumps(result,sort_keys=True),flush=True)
    except Exception as e: errors.append({"token":token,"error":repr(e)})
control=next((r for r in results if r["scenario"]=="Control"),None)
if control:
    assert control["terminal"]=="eof" and control["frames"]==12000 and control["accepted"]==control["packetCount"]
    for r in results:
        name=r["scenario"]
        ok_repeat=r["repeatTerminal"]==r["terminal"] and r["repeatEventDelta"]==0 and r["repeatError"]==r["error"]
        if name in ("Control","SendAgainOnce","FlushAgain"):
            ok=r["terminal"]=="eof" and r["frames"]==12000 and r["pcmSHA256"]==control["pcmSHA256"] and r["buffers"]==control["buffers"] and r["accepted"]==3 and not r["dropped"] and r["flush"][-1]["result"]==0 and r["lastReceive"]["result"]==-541478725
        else:
            codes={"SendAgainTwice":-35,"SendFatalOnce":-1094995529,"ReceiveFatal":-1094995529,"ReceiveEOF":-541478725,"FlushAgainTwice":-35,"FlushFatal":-1094995529,"FlushReceiveFatal":-1094995529,"FlushReceiveAgain":-35}
            ok=r["terminal"]=="throw" and str(codes[name]) in r["error"]
            if name.startswith("Send"): ok=ok and r["packetCount"]==2 and r["dropped"]==[2] and r["accepted"]==1
            if name.startswith("Receive"): ok=ok and r["packetCount"]==2 and r["accepted"]==2 and not r["dropped"]
            if name.startswith("Flush"): ok=ok and r["frames"]==12000 and r["pcmSHA256"]==control["pcmSHA256"] and r["accepted"]==3
        r["acceptance"]=bool(ok and ok_repeat)
        r["vsControl"]={"framesDelta":r["frames"]-control["frames"],"pcmExact":r["pcmSHA256"]==control["pcmSHA256"],"bufferExact":r["buffers"]==control["buffers"]}
summary={"pin":pin,"block":block,"results":results,"errors":errors}
(p/"summary.json").write_text(json.dumps(summary,indent=2))
print("B05_CHECKED_SUMMARY "+json.dumps(summary,sort_keys=True),flush=True)
assert len(results)==len(names) and len(pids)==len(names) and not errors and control
assert all(r["acceptance"] for r in results), "candidate behavioral gate"
