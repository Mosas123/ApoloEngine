import hashlib,json,os,pathlib,subprocess
p=pathlib.Path("evidence")
block,pin=int(os.environ["BLOCK"]),os.environ["PIN"]
names=["Window","CrossWindow","Tail","FullSmall","FullLimit","FullLarge","FullUnknownSmall","FullUnknownLarge","Oversize"]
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
            if isinstance(t,dict) and t.get("schema")=="B06BoundedReceiveTrace.v1":traces.append((raw,t))
        assert len(traces)==1
        raw,t=traces[0];(p/f"{token}.trace.json").write_bytes(raw)
        assert status==0 and t["scenario"]==name and t["pid"]>0 and t["pid"] not in pids
        pids.add(t["pid"])
        rows,req=t["rows"],t["requests"]
        expected={"Window":9,"CrossWindow":6,"Tail":4,"FullSmall":5,"FullLimit":5,"FullLarge":5,"FullUnknownSmall":5,"FullUnknownLarge":5,"Oversize":5}[name]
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
        reports=t["reports"]
        assert len(reports)==len(req)
        assert all(r["completed"]==1 and 0<=r["peak"]<=r["limit"] and 0<=r["retained"]<=r["limit"] and r["accepted"]<=r["received"] for r in reports)
        rejected=name in ("FullLarge","FullUnknownLarge","Oversize")
        expected_requests={"Window":3,"CrossWindow":4,"Tail":1,"FullSmall":1,"FullLimit":1,"FullUnknownSmall":1,"FullLarge":1,"FullUnknownLarge":1,"Oversize":1}[name]
        common=t["retainedBeforeClose"] and t["releasedAfterClose"] and t["contextNil"] and len(req)==expected_requests
        if rejected:
            ok=common and t["final"]["hasError"]==1 and t["avioCode"]==-5 and t["avioError"]==-5 and logical==0 and all(r["read"]==0 for r in rows) and len(reports)==1 and reports[0]["retained"]==0
            ok=ok and reports[0]["reject"]==(2 if name=="FullUnknownLarge" else 1)
        else:
            ok=common and t["final"]["hasError"]==0 and all(r["oracleExact"] for r in rows) and all(r["reject"]==0 for r in reports)
            ok=ok and logical<=(2097152 if name.startswith("Full") else 1048576)
        result.update({"reports":reports,"avioCode":t["avioCode"],"avioError":t["avioError"],"acceptance":bool(ok)})
        results.append(result)
        print("B06_BOUNDED_RECEIVE_PROCESS "+json.dumps(result,sort_keys=True),flush=True)
    except Exception as e:errors.append({"token":token,"error":repr(e)})
summary={"pin":pin,"block":block,"results":results,"errors":errors}
(p/"summary.json").write_text(json.dumps(summary,indent=2))
print("B06_BOUNDED_RECEIVE_SUMMARY "+json.dumps({"pin":pin,"block":block,"count":len(results),"errors":errors}),flush=True)
assert len(results)==len(names) and len(pids)==len(names) and not errors
assert all(r["acceptance"] for r in results), "candidate behavioral gate; preserve traces"
