import hashlib,json,os,pathlib,subprocess
p=pathlib.Path("evidence")
block,pin=int(os.environ["BLOCK"]),os.environ["PIN"]
names=["Window","CrossWindow","Tail","FullSmall","FullLarge","Oversize"]
if block==2:names.reverse()
results,errors,pids=[],[],set()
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
            if isinstance(t,dict) and t.get("schema")=="B06HTTPWindowTrace.v1":traces.append((raw,t))
        assert len(traces)==1
        raw,t=traces[0];(p/f"{token}.trace.json").write_bytes(raw)
        assert status==0 and t["scenario"]==name and t["pid"]>0 and t["pid"] not in pids
        pids.add(t["pid"])
        rows,req=t["rows"],t["requests"]
        expected={"Window":9,"CrossWindow":6,"Tail":4,"FullSmall":5,"FullLarge":5,"Oversize":5}[name]
        assert len(rows)==expected and req
        assert rows[-1]["requestAfter"]==len(req)
        prev=0
        for r in rows:
            assert r["requestBefore"]==prev and r["requestAfter"]>=prev
            prev=r["requestAfter"]
            expected=min(r["requested"],t["total"]-r["offset"])
            assert r["expected"]==expected
            b=bytes(((i*31)^(i>>13)^(i>>20))&255 for i in range(r["offset"],r["offset"]+expected))
            r["oracleExact"]=r["sha256"]==hashlib.sha256(b).hexdigest() and r["read"]==expected
            assert r["exact"]==r["oracleExact"]
            assert r["after"]["position"]==r["offset"]+r["read"]
        for r in req:
            assert r["requestEnd"]-r["requestStart"]+1==1048576
            assert r["bodyBytes"]==r["responseEnd"]-r["responseStart"]+1
        logical=max(max(r["after"]["cacheBytes"],r["after"]["fullBytes"]) for r in rows)
        result={"scenario":name,"pid":t["pid"],"traceSHA256":hashlib.sha256(raw).hexdigest(),"total":t["total"],"reads":len(rows),"exactReads":sum(r["oracleExact"] for r in rows),"deliveredBytes":sum(r["read"] for r in rows),
                "responseBytes":sum(r["bodyBytes"] for r in req),"maxLogicalRetainedBytes":logical,"maxCacheBytes":max(r["after"]["cacheBytes"] for r in rows),"maxFullBytes":max(r["after"]["fullBytes"] for r in rows),
                "requests":req,"rows":rows,"retainedBeforeClose":t["retainedBeforeClose"],"releasedAfterClose":t["releasedAfterClose"],"contextNil":t["contextNil"],
                "overWindowResponses":sum(r["status"]==206 and r["bodyBytes"]>1048576 for r in req)}
        results.append(result)
        print("B06_HTTP_WINDOW_PROCESS "+json.dumps(result,sort_keys=True),flush=True)
    except Exception as e:errors.append({"token":token,"error":repr(e)})
summary={"pin":pin,"block":block,"results":results,"errors":errors}
(p/"summary.json").write_text(json.dumps(summary,indent=2))
print("B06_HTTP_WINDOW_SUMMARY "+json.dumps({"pin":pin,"block":block,"count":len(results),"errors":errors}),flush=True)
assert len(results)==len(names) and len(pids)==len(names) and not errors
# Observational lab: bounds, integrity and ownership defects preserved, not converted into coverage failures.
