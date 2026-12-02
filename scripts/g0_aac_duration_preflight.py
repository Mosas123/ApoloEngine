#!/usr/bin/env python3
"""Synthetic AAC duration metadata probes; no external media or decoder oracle injection."""
import hashlib, json, math, pathlib, struct, subprocess, tempfile, wave

dest = pathlib.Path("Tests/ApoloEngineTests/Fixtures/G0AACDuration")
dest.mkdir(parents=True, exist_ok=False)
cases = [
    ("exact44",44100,2,88337,"m4a",["-movie_timescale","44100"]),
    ("aligned44",44100,2,88200,"m4a",["-movie_timescale","1000"]),
    ("rounded44",44100,2,88337,"m4a",["-movie_timescale","1000"]),
    ("rounded48",48000,2,96017,"m4a",["-movie_timescale","1000"]),
]
manifest=[]
with tempfile.TemporaryDirectory() as tmp:
    wav=pathlib.Path(tmp)/"source.wav"
    for name,rate,ch,n,ext,opts in cases:
        raw=bytearray()
        for i in range(n):
            for c in range(ch):
                raw.extend(struct.pack("<h",round(12000*math.sin(2*math.pi*(440+113*c)*i/rate))))
        with wave.open(str(wav),"wb") as f:
            f.setnchannels(ch);f.setsampwidth(2);f.setframerate(rate);f.writeframes(raw)
        out=dest/(name+"."+ext)
        subprocess.run(["ffmpeg","-nostdin","-v","error","-y","-i",str(wav),"-map","0:a:0","-c:a","aac","-profile:a","aac_low","-b:a","128k",*opts,str(out)],check=True,timeout=90)
        meta=json.loads(subprocess.check_output(["ffprobe","-v","error","-select_streams","a:0","-show_streams","-show_packets","-of","json",str(out)],timeout=60))
        stream=meta["streams"][0]; packets=meta["packets"]
        assert stream["codec_name"]=="aac" and int(stream["sample_rate"])==rate and int(stream["channels"])==ch
        manifest.append(dict(name=name,rate=rate,channels=ch,sourceFrames=n,options=opts,file=out.name,sha256=hashlib.sha256(out.read_bytes()).hexdigest(),sourceSHA256=hashlib.sha256(raw).hexdigest(),stream=stream,packetCount=len(packets),first=packets[0],last=packets[-1]))
# Synthetic metadata-only variant: extend the final stts duration to the
# full AAC frame and mdhd duration accordingly. Preserve edit list, media
# payload, sample count and offsets. This is not a reproduction of a specific
# FFmpeg version; it isolates table capacity versus presentation duration.
def boxes(data,start,end):
    p=start
    while p<end:
        assert end-p>=8
        n=struct.unpack_from(">I",data,p)[0]
        assert 8<=n<=end-p  # generator's small ordinary 32-bit boxes only
        yield bytes(data[p+4:p+8]),p+8,p+n
        p+=n
def one(data,start,end,tag):
    matches=[(a,b) for k,a,b in boxes(data,start,end) if k==tag]
    assert len(matches)==1,(tag,matches)
    return matches[0]
def payload(data):
    a,b=one(data,0,len(data),b"mdat")
    return hashlib.sha256(data[a:b]).hexdigest()
def rewrite_tail(data, desired):
    # Rewrite only timing boxes; if stts needs a second entry, resize the
    # containing moov hierarchy. Our generator writes moov after mdat,
    # so media offsets remain unchanged. Reject any other layout.
    source=bytes(data)
    moov=one(data,0,len(data),b"moov")
    mdat=one(data,0,len(data),b"mdat")
    assert mdat[1]<=moov[0]-8 and moov[1]==len(data)
    track=one(data,*moov,b"trak")
    mdia=one(data,*track,b"mdia")
    md,_=one(data,*mdia,b"mdhd")
    minf=one(data,*mdia,b"minf")
    stbl=one(data,*minf,b"stbl")
    st,end=one(data,*stbl,b"stts")
    entries=struct.unpack_from(">I",data,st+4)[0]
    assert entries in (1,2) and end==st+8+entries*8
    old=[struct.unpack_from(">II",data,st+8+8*i) for i in range(entries)]
    count=sum(n for n,d in old)
    assert count>1 and all(n>0 and 0<d<=1024 for n,d in old)
    assert all(d==1024 for n,d in old[:-1])
    assert entries==1 and old[0][1]==1024 or entries==2 and old[-1][0]==1
    assert 0<desired<=1024
    new=[(count,1024)] if desired==1024 else [(count-1,1024),(1,desired)]
    oldduration=sum(n*d for n,d in old)
    newduration=sum(n*d for n,d in new)
    assert data[md]==0
    oldmdhd=struct.unpack_from(">I",data,md+16)[0]
    body=data[st:st+4]+struct.pack(">I",len(new))+b"".join(struct.pack(">II",n,d) for n,d in new)
    replacement=struct.pack(">I4s",len(body)+8,b"stts")+body
    shift=len(replacement)-(end-(st-8))
    out=bytearray(data)
    struct.pack_into(">I",out,md+16,newduration)
    for start,_ in (moov,track,mdia,minf,stbl):
        size=struct.unpack_from(">I",out,start-8)[0]
        struct.pack_into(">I",out,start-8,size+shift)
    out[st-8:end]=replacement
    assert payload(out)==payload(source)
    assert out[:moov[0]-8]==source[:moov[0]-8]
    return out,dict(oldSTTS=old,newSTTS=new,oldMediaDuration=oldmdhd,newMediaDuration=newduration,tableDelta=newduration-oldduration,moovResize=shift)

def refresh(row,out,data):
    out.write_bytes(data)
    meta=json.loads(subprocess.check_output(["ffprobe","-v","error","-select_streams","a:0","-show_streams","-show_packets","-of","json",str(out)],timeout=60))
    assert len(meta["packets"])==row["packetCount"]
    return dict(row,file=out.name,sha256=hashlib.sha256(data).hexdigest(),stream=meta["streams"][0],first=meta["packets"][0],last=meta["packets"][-1])
for base,name in [("exact44","fullTail44"),("rounded44","fullTailRounded44")]:
    index=next(i for i,r in enumerate(manifest) if r["name"]==base)
    original=manifest[index]
    out=dest/original["file"]
    native=out.read_bytes()
    short=(original["sourceFrames"]+1024)%1024
    assert short>0
    normalized,change=rewrite_tail(native,short)
    if normalized!=native:
        original=refresh(original,out,normalized)
        original["normalizedFrom"]={"sha256":manifest[index]["sha256"],"change":change,"nativeStream":manifest[index]["stream"],"nativeLast":manifest[index]["last"]}
        manifest[index]=original
    full,change=rewrite_tail(normalized,1024)
    assert bytes(full)!=bytes(normalized)
    row=refresh(dict(original,name=name),dest/(name+".m4a"),full)
    row["mutation"]={"parent":base,"parentSHA256":original["sha256"],"payloadSHA256":payload(full),"change":change}
    manifest.append(row)
for r in manifest:
    r["payloadSHA256"]=payload((dest/r["file"]).read_bytes())
assert len({r["sha256"] for r in manifest})==6
pathlib.Path("aac-duration-manifest.json").write_text(json.dumps(manifest,sort_keys=True,indent=2)+"\n")
print("AAC duration synthetic fixtures:",len(manifest))
