import hashlib,json,os,pathlib,subprocess
p=pathlib.Path("evidence")
block,pin=int(os.environ["BLOCK"]),os.environ["PIN"]
names=["Range","FullSmall","LargeKnown","LargeUnknown","OverKnown","OverUnknown","CancelDisk","CreateFailure"]
if block==2:names.reverse()
results,errors,pids=[],[],set()
mib=1048576
def oracle(offset,n):
    return hashlib.sha256(bytes(((i*31)^(i>>13)^(i>>20))&255 for i in range(offset,offset+n))).hexdigest()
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
            if isinstance(t,dict) and t.get("schema")=="B06DiskSpool.v1":traces.append((raw,t))
        assert len(traces)==1
        raw,t=traces[0];(p/f"{token}.trace.json").write_bytes(raw)
        assert status==0 and t["scenario"]==name and t["pid"]>0 and t["pid"] not in pids
        pids.add(t["pid"])
        r=t["result"];rows=r.get("rows",[]);reports=r.get("reports",[]);req=t["requests"]
        good=name in ("Range","FullSmall","LargeKnown","LargeUnknown")
        disk=name in ("LargeKnown","LargeUnknown")
        common=t["joined"] and t["released"] and t["filesAfter"]==[] and r.get("contextNil")==True and r.get("pending")==0
        common=common and len(req)==len(reports)==(3 if name=="Range" else 1)
        common=common and all(x["completed"]==1 and 0<=x["peak"]<=2*mib and 0<=x["diskPeak"]<=16*mib and x["accepted"]<=x["received"] and x["diskRetained"]<=x["diskPeak"] for x in reports)
        latency=None;ok=False
        if common:
            last=reports[-1]
            if good:
                expected=[0,32768,t["total"]-16384,0,t["total"]]
                exact=len(rows)==5 and [x["offset"] for x in rows]==expected
                for x in rows:
                    amount=min(32768,t["total"]-x["offset"])
                    exact=exact and x["seek"]==x["offset"] and x["read"]==amount and x["sha256"]==oracle(x["offset"],amount) and x["snapshot"]["position"]==x["offset"]+amount and x["snapshot"]["hasError"]==0
                ok=exact and all(x["reject"]==0 and x["completionCode"]==0 for x in reports) and r["avioCode"]==32768 and r["avioError"]==0
                if disk:ok=ok and r["filesBefore"]==[t["total"]] and last["diskRetained"]==last["diskPeak"]==t["total"] and last["peak"]==0 and all(x["snapshot"]["spoolBytes"]==t["total"] and x["snapshot"]["cacheBytes"]==x["snapshot"]["fullBytes"]==0 for x in rows)
                else:ok=ok and r["filesBefore"]==[] and all(x["diskPeak"]==0 for x in reports)
            else:
                ok=len(rows)==1 and rows[0]["read"]==-5 and r["avioError"]==-5 and rows[0]["sha256"]==oracle(0,0) and rows[0]["snapshot"]["hasError"]==1 and rows[0]["snapshot"]["spoolBytes"]==0 and last["retained"]==last["diskRetained"]==0 and r["filesBefore"]==[]
                if name=="CancelDisk":
                    latency=(rows[0]["readNS"]-t["cancelNS"])/1e6
                    ok=ok and t["held"] and t["prefix"]==65536 and last["accepted"]==last["diskPeak"]==65536 and last["completionCode"]==-999 and last["reject"]==0 and 0<=latency<8000
                elif name=="OverKnown":ok=ok and last["reject"]==1 and last["diskPeak"]==0
                elif name=="OverUnknown":ok=ok and last["reject"]==2 and last["diskPeak"]<=16*mib and last["received"]>16*mib
                else:ok=ok and last["reject"]==4 and last["diskPeak"]==0
        result={**t,"traceSHA256":hashlib.sha256(raw).hexdigest(),"cancelToReadMs":latency,"acceptance":bool(ok)}
        results.append(result)
        print("B06_DISK_SPOOL_PROCESS "+json.dumps(result,sort_keys=True),flush=True)
    except Exception as e:errors.append({"token":token,"error":repr(e)})
summary={"pin":pin,"block":block,"results":results,"errors":errors}
(p/"summary.json").write_text(json.dumps(summary,indent=2))
print("B06_DISK_SPOOL_SUMMARY "+json.dumps({"pin":pin,"block":block,"count":len(results),"accepted":sum(r["acceptance"] for r in results),"errors":errors}),flush=True)
assert len(results)==len(names) and len(pids)==len(names) and not errors
assert all(r["acceptance"] for r in results),"bounded disk spool gate; preserve red evidence"
