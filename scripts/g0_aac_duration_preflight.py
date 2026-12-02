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
for base,name in [("exact44","fullTail44"),("rounded44","fullTailRounded44")]:
    original=next(r for r in manifest if r["name"]==base)
    data=bytearray((dest/original["file"]).read_bytes())
    before=bytes(data)
    a,b=one(data,0,len(data),b"moov")
    a,b=one(data,a,b,b"trak")
    a,b=one(data,a,b,b"mdia")
    md,_=one(data,a,b,b"mdhd")
    a,b=one(data,a,b,b"minf")
    a,b=one(data,a,b,b"stbl")
    st,end=one(data,a,b,b"stts")
    entries=struct.unpack_from(">I",data,st+4)[0]
    assert entries>=2 and end==st+8+entries*8
    count,delta=struct.unpack_from(">II",data,end-8)
    assert count==1 and 0<delta<1024
    extend=1024-delta
    struct.pack_into(">I",data,end-4,1024)
    assert data[md]==0
    duration=struct.unpack_from(">I",data,md+16)[0]
    struct.pack_into(">I",data,md+16,duration+extend)
    assert len(data)==len(before) and payload(data)==payload(before)
    assert all(a==b or (end-4<=i<end or md+16<=i<md+20) for i,(a,b) in enumerate(zip(before,data)))
    out=dest/(name+".m4a")
    out.write_bytes(data)
    meta=json.loads(subprocess.check_output(["ffprobe","-v","error","-select_streams","a:0","-show_streams","-show_packets","-of","json",str(out)],timeout=60))
    row=dict(original,name=name,file=out.name,sha256=hashlib.sha256(data).hexdigest(),stream=meta["streams"][0],packetCount=len(meta["packets"]),first=meta["packets"][0],last=meta["packets"][-1],mutation={"parent":base,"parentSHA256":original["sha256"],"payloadSHA256":payload(data),"tailBefore":delta,"tailAfter":1024,"mediaDurationDelta":extend})
    assert row["packetCount"]==original["packetCount"]
    manifest.append(row)
for r in manifest:
    r["payloadSHA256"]=payload((dest/r["file"]).read_bytes())
assert len({r["sha256"] for r in manifest})==6
pathlib.Path("aac-duration-manifest.json").write_text(json.dumps(manifest,sort_keys=True,indent=2)+"\n")
print("AAC duration synthetic fixtures:",len(manifest))
