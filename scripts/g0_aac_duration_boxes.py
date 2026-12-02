#!/usr/bin/env python3
"""Independent bounded ISO BMFF table audit for our own synthetic fixtures.
Reads moov only (no mdat, no decoder), supports one audio track, no fragments.
Not a general-purpose MP4 parser or production duration policy."""
import hashlib, json, pathlib, struct, sys
from fractions import Fraction

ROOT=pathlib.Path("Tests/ApoloEngineTests/Fixtures/G0AACDuration")
MANIFEST=pathlib.Path("aac-duration-manifest.json")
CAP=2*1024*1024
def u32(b,p): return struct.unpack_from(">I",b,p)[0]
def u64(b,p): return struct.unpack_from(">Q",b,p)[0]
def i32(b,p): return struct.unpack_from(">i",b,p)[0]
def i64(b,p): return struct.unpack_from(">q",b,p)[0]
def children(b):
    i=0
    while i<len(b):
        assert len(b)-i>=8
        n=u32(b,i); h=8
        tag=b[i+4:i+8]
        if n==1: n=u64(b,i+8);h=16
        if n==0:n=len(b)-i
        assert h<=n<=len(b)-i
        yield tag,b[i+h:i+n]
        i+=n
def one(b,tag):
    found=[v for k,v in children(b) if k==tag]
    assert len(found)==1,(tag,len(found))
    return found[0]
def clock(b):
    if b[0]==0:return u32(b,12),u32(b,16)
    assert b[0]==1
    return u32(b,20),u64(b,24)
def ticks(n,scale,rate):
    if scale<=0:return None
    v=Fraction(n*rate,scale)
    return v.numerator if v.denominator==1 else None
def parse(path,rate):
    with path.open("rb") as f:
        length=path.stat().st_size
        moov=None; fragmented=False; pos=0
        while pos<length:
            f.seek(pos);h=f.read(8)
            assert len(h)==8
            n=u32(h,0);tag=h[4:8];header=8
            if n==1:n=u64(f.read(8),0);header=16
            if n==0:n=length-pos
            assert header<=n<=length-pos
            if tag==b"moof":fragmented=True
            if tag==b"moov":
                assert moov is None and n-header<=CAP
                moov=f.read(n-header)
                assert len(moov)==n-header
            pos+=n
    assert moov is not None
    mvscale,mvdur=clock(one(moov,b"mvhd"))
    tr=one(moov,b"trak");md=one(tr,b"mdia")
    assert one(md,b"hdlr")[8:12]==b"soun"
    mdscale,mddur=clock(one(md,b"mdhd"))
    stbl=one(one(md,b"minf"),b"stbl")
    stts=one(stbl,b"stts");stsz=one(stbl,b"stsz")
    n=u32(stts,4);assert n<=100000 and len(stts)==8+8*n
    entries=[(u32(stts,8+8*i),u32(stts,12+8*i)) for i in range(n)]
    count=sum(a for a,b in entries);duration=sum(a*b for a,b in entries)
    assert count==u32(stsz,8)
    ed=[v for k,v in children(tr) if k==b"edts"]
    assert len(ed)<=1
    edits=[]
    if ed:
        elst=one(ed[0],b"elst")
        assert elst[0] in (0,1)
        wide=elst[0]==1;size=20 if wide else 12
        n=u32(elst,4);assert n<=1000 and len(elst)==8+size*n
        for i in range(n):
            p=8+i*size
            dur=(u64 if wide else u32)(elst,p)
            media=(i64 if wide else i32)(elst,p+(8 if wide else 4))
            speed=i32(elst,p+size-4)
            edits.append([dur,media,speed])
    represented=None;trim=None;available=None;representedRational=None
    if not fragmented and len(edits)==1:
        dur,media,speed=edits[0]
        if media>=0 and speed==65536:
            exact=Fraction(dur*rate,mvscale)
            representedRational=[exact.numerator,exact.denominator]
            represented=ticks(dur,mvscale,rate)
            trim=ticks(media,mdscale,rate)
            available=ticks(duration-media,mdscale,rate)
    return dict(fragmented=fragmented,movieScale=mvscale,movieDuration=mvdur,mediaScale=mdscale,mediaDuration=mddur,tableCount=count,tableTicks=duration,stts=entries,editList=edits,represented=represented,representedRational=representedRational,initialTrim=trim,available=available,moovBytes=len(moov))
def verify():
    rows=json.loads(MANIFEST.read_text())
    for r in rows:
        p=ROOT/r["file"]
        assert hashlib.sha256(p.read_bytes()).hexdigest()==r["sha256"],p
    assert len(rows)==6 and len(list(ROOT.iterdir()))==6
    assert len({r['sha256'] for r in rows})==6
    return rows
if __name__=="__main__":
    rows=verify()
    if len(sys.argv)==2 and sys.argv[1]=="verify":
        print("Verified 6 immutable synthetic fixture hashes")
    else:
        result=[]
        for r in rows:
            row={k:r[k] for k in ("name","sha256","sourceFrames")}
            row.update(parse(ROOT/r["file"],r["rate"]) if r["file"].endswith(".m4a") else {"unsupported":"ADTS"})
            result.append(row)
            print("G0_AAC_BOX "+json.dumps(row,sort_keys=True,separators=(",",":")))
        by={r["name"]:r for r in result}
        assert by["exact44"]["movieScale"]==44100
        for key in ("aligned44","rounded44","rounded48","fullTailRounded44"):
            assert by[key]["movieScale"]==1000,key
        assert by["rounded44"]["representedRational"][1]>1
        assert by["aligned44"]["represented"]==88200
        assert by["rounded48"]["represented"]!=96017
        for parent,child in (("exact44","fullTail44"),("rounded44","fullTailRounded44")):
            a,b=by[parent],by[child]
            assert a["editList"]==b["editList"] and a["tableCount"]==b["tableCount"]
            assert b["stts"]==[[b["tableCount"],1024]] and b["tableTicks"]>a["tableTicks"]
            raw={r["name"]:r for r in rows}
            assert raw[parent]["payloadSHA256"]==raw[child]["payloadSHA256"]
            assert raw[parent]["sha256"]!=raw[child]["sha256"]
        pathlib.Path("aac-duration-boxes.json").write_text(json.dumps(result,indent=2,sort_keys=True)+"\n")
