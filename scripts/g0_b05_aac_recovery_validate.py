import hashlib,json,os,pathlib,subprocess
p=pathlib.Path("evidence")
block,pin=int(os.environ["BLOCK"]),os.environ["PIN"]
names=["HistoryFlush","FatalFlush","HistoryFresh","FatalFresh"]
if block==2:names.reverse()
fixture="f1bef6fe134735730803e32e06c712eecbe550e33ccbaebec13d9aa94a1e09c6"
reference="b137f92e1c9f9983ee6add953296fe3bf4a5bf750727d6bdf3ed3a5b40cb68d1"
original="8483b82c0ac96cc7cb5f8a28c02dfcbd984a813d803860cc411d52702767e3e3"
results,errors,pids=[],[],set()
def kind(t,k):return [r for r in t["events"] if r["kind"]==k]
def good(t):
    packets,sends,releases=kind(t,"packet"),kind(t,"send"),kind(t,"release")
    flush,receive=kind(t,"flushSend"),kind(t,"receive")
    assert [r["id"] for r in packets]==list(range(1,len(packets)+1))
    assert [r["id"] for r in packets]==[r["id"] for r in releases]
    assert all(r["accepted"] for r in releases)
    for packet,release in zip(packets,releases):
        ss=[r for r in sends if r["id"]==packet["id"]]
        assert ss and ss[-1]["result"]==0 and all(r["fingerprint"]==packet["fingerprint"]==release["fingerprint"] for r in ss)
    assert not any(r.get("injected") for r in t["events"])
    return t["terminal"]=="eof" and t["repeatTerminal"]=="eof" and t["repeatDelta"]==0 and t["frames"]==24576 and len(packets)==25 and len(flush)==1 and flush[0]["result"]==0 and receive[-1]["result"]==-541478725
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
            if isinstance(t,dict) and t.get("schema")=="B05AACRecoveryTrace.v1":traces.append((raw,t))
        assert len(traces)==1
        raw,t=traces[0];(p/f"{token}.trace.json").write_bytes(raw)
        assert status==0 and t["mode"]==name and t["pid"]>0 and t["pid"] not in pids and t["fixtureSHA256"]==fixture
        pids.add(t["pid"])
        pre,a,b=[t["phases"][k] for k in ("prefix","actual","reference")]
        pp=kind(pre,"packet");ps=kind(pre,"send");pr=kind(pre,"receive");release=kind(pre,"release")
        assert len(pp)==2 and len(release)==2 and [r["accepted"] for r in release]==[True,False]
        assert ps[0]["id"]==1 and ps[0]["result"]==0 and not ps[0]["injected"]
        assert all(r["id"]==1 for r in pr)
        if name.startswith("Fatal"):
            assert pre["terminal"]=="throw" and "-1094995529" in pre["error"] and pre["frames"]==0 and pre["repeatTerminal"]=="throw" and pre["repeatDelta"]==0
            assert len(ps)==2 and ps[1]["id"]==2 and ps[1]["injected"] and ps[1]["result"]==-1094995529
        else:assert len(ps)==1 and t["prefixReady"]==0
        coverage=good(a) and good(b) and b["pcmSHA256"]==reference
        pa,pb=kind(a,"packet"),kind(b,"packet")
        exact=a["pcmSHA256"]==b["pcmSHA256"] and a["buffers"]==b["buffers"]
        same_packets=pa==pb
        diffs=[i for i,(x,y) in enumerate(zip(a["buffers"],b["buffers"])) if x!=y]
        same_timing=[(x["frames"],x["ptsValue"],x["ptsScale"]) for x in a["buffers"]]==[(x["frames"],x["ptsValue"],x["ptsScale"]) for x in b["buffers"]]
        ok=coverage and (exact and same_packets if name.endswith("Fresh") else (a["pcmSHA256"]==original and not exact if name=="FatalFlush" else True))
        result={"scenario":name,"pid":t["pid"],"traceSHA256":hashlib.sha256(raw).hexdigest(),"fixtureSHA256":fixture,
                "prefixPackets":pp,"prefixSend":ps,"prefixReceive":pr,"frames":a["frames"],"actualPCM":a["pcmSHA256"],"referencePCM":b["pcmSHA256"],
                "packetExact":same_packets,"firstPacketActual":pa[0],"firstPacketReference":pb[0],"bufferExact":exact,"timingExact":same_timing,"differentBufferIndices":diffs,
                "coverage":coverage,"acceptance":ok}
        results.append(result)
        print("B05_AAC_RECOVERY_PROCESS "+json.dumps(result,sort_keys=True),flush=True)
    except Exception as e:errors.append({"token":token,"error":repr(e)})
prefixes=[(r["prefixPackets"],r["prefixReceive"]) for r in results]
matched=bool(prefixes) and all(x==prefixes[0] for x in prefixes)
summary={"pin":pin,"block":block,"results":results,"errors":errors,"matchedPrefix":matched}
(p/"summary.json").write_text(json.dumps(summary,indent=2))
print("B05_AAC_RECOVERY_SUMMARY "+json.dumps(summary,sort_keys=True),flush=True)
assert len(results)==len(names) and len(pids)==len(names) and not errors and matched
assert all(r["acceptance"] for r in results),"candidate behavioral gate; preserve original red evidence"
