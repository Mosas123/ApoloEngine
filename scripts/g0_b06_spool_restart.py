"""Supervise only our own child processes; SIGKILL deliberately tests process death."""
import hashlib,json,os,pathlib,select,signal,subprocess,tempfile,time,traceback
p=pathlib.Path("evidence");p.mkdir(exist_ok=True)
exe=str(pathlib.Path("evidence/spool-restart").resolve())
block=int(os.environ["BLOCK"])
names=["Restart","Lease","Identity","CreateGap","UnlinkGap","CorruptManifest"]
if block==2:names.reverse()
results=[];errors=[]
def sha(data):return hashlib.sha256(data).hexdigest()
expected=bytes(((i*31)^(i>>13)^(i>>20))&255 for i in range(65536))
def run_case(name):
    records=[];children=[]
    with tempfile.TemporaryDirectory(prefix="b06-restart-") as t:
        top=pathlib.Path(t);root=top/"owned";root.mkdir(mode=0o700)
        foreign=top/"foreign";foreign.write_bytes(b"foreign sentinel")
        marker=root/"unregistered";marker.write_bytes(b"inner sentinel")
        manifest=root/"registry.json"
        def sentinels():
            assert foreign.read_bytes()==b"foreign sentinel"
            assert marker.read_bytes()==b"inner sentinel"
        def start(mode,state):
            q=subprocess.Popen([exe,mode,str(root)],stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
            children.append(q)
            ready,_,_=select.select([q.stdout],[],[],15)
            assert ready,"child did not publish checkpoint"
            line=q.stdout.readline()
            assert line,line
            value=json.loads(line)
            assert value["state"]==state and value["pid"]==q.pid,(mode,value)
            return q,value
        def stop(q,v):
            assert q.poll() is None,"child exited before planned kill"
            q.kill();out,err=q.communicate(timeout=10)
            assert q.returncode==-signal.SIGKILL,(q.returncode,out,err)
            records.append({**v,"exit":q.returncode,"killed":True,"stderr":err})
            sentinels()
        def call(mode,state,code,reason=None):
            q,v=start(mode,state);out,err=q.communicate(timeout=10)
            assert q.returncode==code,(q.returncode,out,err,v)
            if reason is not None:assert v.get("reason")==reason,v
            records.append({**v,"exit":code,"killed":False,"stderr":err})
            sentinels()
            return v
        def check_recover(file):
            e=call("recover","recovered",0)
            assert e["released"]==8388745 and e["bytes"]==65536 and e["reserved"]==0
            assert not file.exists() and not manifest.exists()
            call("recover","empty",0)
            assert sorted(x.name for x in root.iterdir())==[".lease","unregistered"]
        try:
            if name=="CreateGap":
                q,v=start("create-gap","created-before-register")
                f=root/v["name"]
                assert f.is_file() and f.stat().st_size==0 and not manifest.exists()
                stop(q,v)
                call("recover","blocked",20,"unregistered-candidate")
                call("write","blocked",20,"unregistered-candidate")
                assert f.is_file() and f.stat().st_size==0 and not manifest.exists()
            else:
                q,v=start("write","registered-prefix");f=root/v["name"]
                assert v["reserved"]==8388745 and v["bytes"]==65536
                assert f.read_bytes()==expected
                original=manifest.read_bytes()
                m=json.loads(original)
                assert m["name"]==f.name and m["reserved"]==8388745 and m["version"]==1
                if name=="Lease":
                    call("recover","busy",21)
                    call("write","busy",21)
                    assert f.read_bytes()==expected and manifest.read_bytes()==original
                stop(q,v)
                assert f.read_bytes()==expected and manifest.read_bytes()==original
                if name=="Identity":
                    saved=root/"saved-original";f.rename(saved)
                    f.symlink_to(foreign)
                    call("recover","blocked",20,"registered-type-or-size")
                    # macOS temporary paths may use /var or /private/var aliases.
                    assert f.is_symlink(),str(f)
                    assert f.resolve(strict=True)==foreign.resolve(strict=True),(str(f.resolve()),str(foreign.resolve()),str(foreign))
                    f.unlink();f.write_bytes(b"replacement");f.chmod(0o600)
                    call("recover","blocked",20,"identity-mismatch")
                    assert f.read_bytes()==b"replacement"
                    f.unlink()
                    call("recover","blocked",20,"registered-path-missing")
                    assert manifest.read_bytes()==original
                    saved.rename(f)
                    check_recover(f)
                elif name=="UnlinkGap":
                    q2,v2=start("unlink-gap","unlinked-before-clear")
                    assert not f.exists() and manifest.read_bytes()==original
                    stop(q2,v2)
                    call("recover","blocked",20,"registered-path-missing")
                    call("write","blocked",20,"existing-reservation")
                    assert manifest.read_bytes()==original and not f.exists()
                elif name=="CorruptManifest":
                    manifest.write_bytes(b"{bad json")
                    call("recover","blocked",20,"manifest-invalid")
                    call("write","blocked",20,"manifest-invalid")
                    assert f.read_bytes()==expected and manifest.read_bytes()==b"{bad json"
                    manifest.write_bytes(original)
                    check_recover(f)
                else:check_recover(f)
            sentinels()
            return {"scenario":name,"block":block,"processes":records,"prefixSHA256":sha(expected),
                    "finalEntries":sorted(x.name for x in root.iterdir()),"manifestPresent":manifest.exists(),"acceptance":True}
        finally:
            for q in children:
                if q.poll() is None:q.kill();q.communicate(timeout=10)
for name in names:
    try:
        result=run_case(name)
        results.append(result)
        print("B06_SPOOL_RESTART_CASE "+json.dumps(result,sort_keys=True),flush=True)
    except Exception as exc:
        errors.append({"scenario":name,"error":repr(exc),"traceback":traceback.format_exc()})
        print("B06_SPOOL_RESTART_ERROR "+json.dumps(errors[-1]),flush=True)
summary={"block":block,"results":results,"errors":errors}
(p/"summary.json").write_text(json.dumps(summary,indent=2))
print("B06_SPOOL_RESTART_SUMMARY "+json.dumps({"block":block,"count":len(results),"processes":sum(len(r["processes"]) for r in results),"kills":sum(v["killed"] for r in results for v in r["processes"]),"errors":errors}),flush=True)
assert len(results)==len(names) and not errors
