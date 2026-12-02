import hashlib,json,os,pathlib,subprocess
p=pathlib.Path("evidence")
block,pin=int(os.environ["BLOCK"]),os.environ["PIN"]
names=["RetiredRetry","IdentityMismatch","ActiveIsolation"]
if block==2:names.reverse()
results,errors,pids=[],[],set()
total=8388745;limit=12*1048576
def oracle(seed,offset,n):
    return hashlib.sha256(bytes((((i*31)^(i>>13)^(i>>20))&255)^seed for i in range(offset,offset+n))).hexdigest()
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
            if isinstance(t,dict) and t.get("schema")=="B06SpoolRecovery.v1":traces.append((raw,t))
        assert len(traces)==1
        raw,t=traces[0];(p/f"{token}.trace.json").write_bytes(raw)
        assert t["scenario"]==name and t["pid"]>0 and t["pid"] not in pids
        pids.add(t["pid"])
        stages={s["name"]:s for s in t["stages"]}
        final=stages["final"]["budget"]
        records={r["name"]:r for r in t["records"]}
        common=all(s["foreignOK"] and s["markerOK"] and s["budget"]["limit"]==limit and 0<=s["budget"]["retiredBytes"]<=s["budget"]["used"]<=s["budget"]["peak"]<=limit and s["budget"]["granted"]-s["budget"]["returned"]==s["budget"]["used"] and "unregistered" in s["files"] for s in stages.values())
        common=common and final["used"]==final["retired"]==final["retiredBytes"]==0 and final["granted"]==final["returned"] and final["cleanupFailures"]==final["recovered"]==1 and stages["final"]["files"]==["unregistered"]
        def check(key,good,reject=0):
            r=records[key];v=r["result"]
            if not r["readObserved"] or not all(r["close"].values()) or v["pending"]!=0 or len(v["reports"])!=1 or len(r["requests"])!=1:return False
            rep=v["reports"][0];rows=v["rows"];snap=v["snapshot"]
            if good:
                expected=[(0,32768),(total-16384,16384),(0,32768),(total,0)]
                return v["code"]==32768 and v["error"]==0 and [(x["offset"],x["read"]) for x in rows]==expected and all(x["sha256"]==oracle(r["seed"],x["offset"],x["read"]) for x in rows) and rep["reject"]==0 and rep["diskRetained"]==total and snap["spoolBytes"]==total and snap["hasError"]==0
            return v["code"]==v["error"]==-5 and len(rows)==1 and rows[0]["sha256"]==oracle(r["seed"],0,0) and rep["reject"]==reject and rep["diskRetained"]==0 and snap["spoolBytes"]==0 and snap["hasError"]==1
        def state(key,used,retired,files,retry=-1):
            s=stages[key];b=s["budget"]
            return b["used"]==used and b["retired"]==retired and b["retiredBytes"]==(total if retired else 0) and len(s["files"])==files and s["retry"]==retry
        latency=None
        if name=="RetiredRetry":
            ok=check("retired",True) and check("quota",False,5) and check("reuse",True) and state("active",total,0,2,0) and state("retired",total,1,2) and state("quota",total,1,2) and state("recovered",0,0,1,1) and state("idempotent",0,0,1,0) and final["denied"]==1 and final["recoveryRejected"]==0
        elif name=="IdentityMismatch":
            ok=check("retired",True) and state("retired",total,1,2) and state("symlink",total,1,3,0) and state("replacement",total,1,3,0) and state("missing",total,1,2,0) and state("restored",0,0,1,1) and state("idempotent",0,0,1,0) and final["recoveryRejected"]==3 and final["denied"]==0
        else:
            rep=records["cancel"]["result"]["reports"][0]
            latency=(records["cancel"]["result"]["readNS"]-records["cancel"]["cancelNS"])/1e6
            ok=check("retired",True) and check("cancel",False,0) and state("aHeld",65536,0,2) and state("overlap",total+65536,0,3,0) and state("retired",total+65536,1,3) and state("recovered",65536,0,2,1) and records["cancel"]["prefix"]==65536 and rep["completionCode"]==-999 and rep["diskPeak"]==65536 and 0<=latency<8000 and final["recoveryRejected"]==final["denied"]==0
        result={**t,"traceSHA256":hashlib.sha256(raw).hexdigest(),"cancelToReadMs":latency,"acceptance":bool(common and ok and status==0)}
        results.append(result)
        print("B06_SPOOL_RECOVERY_PROCESS "+json.dumps(result,sort_keys=True),flush=True)
    except Exception as e:errors.append({"token":token,"error":repr(e)})
summary={"pin":pin,"block":block,"results":results,"errors":errors}
(p/"summary.json").write_text(json.dumps(summary,indent=2))
print("B06_SPOOL_RECOVERY_SUMMARY "+json.dumps({"pin":pin,"block":block,"count":len(results),"accepted":sum(r["acceptance"] for r in results),"errors":errors}),flush=True)
assert len(results)==len(names) and len(pids)==len(names) and not errors
assert all(r["acceptance"] for r in results),"retired spool recovery gate; preserve red evidence"
