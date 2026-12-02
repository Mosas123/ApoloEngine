import hashlib,json,os,pathlib,subprocess
p=pathlib.Path("evidence")
block,pin=int(os.environ["BLOCK"]),os.environ["PIN"]
names=["Range","FullSmall","Oversize","UnknownLarge","CancelFirst","CancelRefill"]
if block==2:names.reverse()
results,errors,pids=[],[],set()
oracle=hashlib.sha256(bytes(((i*31)^(i>>13)^(i>>20))&255 for i in range(32768))).hexdigest()
empty=hashlib.sha256(b"").hexdigest()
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
            if isinstance(t,dict) and t.get("schema")=="B06PacedReceive.v1":traces.append((raw,t))
        assert len(traces)==1
        raw,t=traces[0];(p/f"{token}.trace.json").write_bytes(raw)
        assert status==0 and t["scenario"]==name and t["pid"]>0 and t["pid"] not in pids
        pids.add(t["pid"])
        r=t["result"];req=t["requests"];reports=r.get("reports",[])
        cancelled=name.startswith("Cancel");good=name in ("Range","FullSmall")
        latency=(r["readNS"]-t["cancelNS"])/1e6 if cancelled and "readNS" in r and t["cancelNS"] else None
        common=t["joined"] and t["released"] and r.get("contextNil")==True and r.get("pending")==0 and len(req)==len(reports)==(2 if name=="CancelRefill" else 1)
        common=common and all(x["completed"]==1 and 0<=x["peak"]<=x["limit"] and 0<=x["retained"]<=x["limit"] and x["accepted"]<=x["received"] for x in reports)
        common=common and all(q["hi"]-q["lo"]+1==1048576 and 0<=q["sent"]<=q["body"] for q in req)
        ok=False
        if common:
            last=reports[-1];snap=r["snapshot"]
            if good:
                ok=r["read"]==32768 and r["sha256"]==oracle and snap["hasError"]==0 and last["reject"]==0 and last["completionCode"]==0 and req[-1]["sent"]==req[-1]["body"]
            else:
                ok=r["read"]==-5 and r["avioError"]==-5 and r["sha256"]==empty and snap["hasError"]==1 and last["retained"]==0
                if cancelled:
                    ok=ok and t["held"] and t["prefix"]>=65536 and last["accepted"]>=65536 and last["completionCode"]==-999 and last["reject"]==0 and latency is not None and 0<=latency<8000 and req[-1]["hold"]==1 and req[-1]["sent"]==65536
                    if name=="CancelRefill":
                        ok=ok and r["warmBytes"]==32768 and r["warmSHA256"]==oracle and req[0]["lo"]==0 and req[1]["lo"]==2097152 and snap["cacheBytes"]==1048576
                    else:ok=ok and snap["cacheBytes"]==0
                else:
                    ok=ok and last["reject"]==(1 if name=="Oversize" else 2) and snap["cacheBytes"]==0 and snap["fullBytes"]==0
        result={**t,"traceSHA256":hashlib.sha256(raw).hexdigest(),"cancelToReadMs":latency,
                "peerEndObserved":bool(req and ("peerEndNS" in req[-1] or "sendErrorNS" in req[-1])),"acceptance":bool(ok)}
        results.append(result)
        print("B06_PACED_RECEIVE_PROCESS "+json.dumps(result,sort_keys=True),flush=True)
    except Exception as e:errors.append({"token":token,"error":repr(e)})
summary={"pin":pin,"block":block,"results":results,"errors":errors}
(p/"summary.json").write_text(json.dumps(summary,indent=2))
print("B06_PACED_RECEIVE_SUMMARY "+json.dumps({"pin":pin,"block":block,"count":len(results),"accepted":sum(r["acceptance"] for r in results),"errors":errors}),flush=True)
assert len(results)==len(names) and len(pids)==len(names) and not errors
assert all(r["acceptance"] for r in results),"paced receive gate; preserve red evidence"
