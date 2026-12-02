#!/usr/bin/env python3
"""Observational runner-only overlay and strict trace validator."""
import math
import pathlib
import re
import sys

def edit(name, pairs):
    p = pathlib.Path("Sources/ApoloEngine") / name
    s = p.read_text()
    for old, new in pairs:
        assert s.count(old) == 1, (name, old)
        s = s.replace(old,new)
    p.write_text(s)

def overlay():
    edit("ApoloEngine.swift", [
        ('        let gain = (metadataGainDB ?? 0) + trackGainDB\n        host.configure(',
         '        let gain = (metadataGainDB ?? 0) + trackGainDB\n        print("G0_GAIN_APPLY epoch=\(loadEpoch) metadata=\(metadataGainDB.map { String($0) } ?? "nil") user=\(trackGainDB) gain=\(gain) preamp=\(equalizer.preampDB)")\n        host.configure(')
    ])
    edit("AVPlayerHost.swift", [
        ('        guard let tap = processor.makeTap() else { return }\n        tapProcessors.append(processor)',
         '        guard let tap = processor.makeTap() else { return }\n        print("G0_GAIN_NATIVE_TAP gain=\(trackGainDB) preamp=\(equalizer.preampDB) limiter=\(limiterEnabled)")\n        tapProcessors.append(processor)')
    ])
    edit("AudioDecoder.swift", [
        ('    private var processingChain: AudioProcessingChain?',
         '    private var processingChain: AudioProcessingChain?\n    private var g0GainObserved = false'),
        ('        chain.process(\n            interleaved: pointer.assumingMemoryBound(to: Float.self),\n            frames: frames\n        )',
         '        let g0First = pointer.assumingMemoryBound(to: Float.self).pointee\n        chain.process(\n            interleaved: pointer.assumingMemoryBound(to: Float.self),\n            frames: frames\n        )\n        if !g0GainObserved {\n            g0GainObserved = true\n            let after = pointer.assumingMemoryBound(to: Float.self).pointee\n            print("G0_GAIN_DECODER_PCM gain=\(trackGainDB) preamp=\(processingSettings.preampDB) limiter=\(limiterEnabled) before=\(g0First) after=\(after) frames=\(frames)")\n        }')
    ])

def validate():
    log = pathlib.Path("evidence/test.log").read_text(errors="replace")
    def fields(line):
        return dict(re.findall(r"(\w+)=([^\s]+)",line))
    probes = [fields(x) for x in re.findall(r"G0_GAIN_PROBE (.*)",log)]
    assert len(probes)==4,probes
    assert {x["name"]:x["tag"] for x in probes}=={
        "tagged.flac":"6.0","plain.flac":"nil","native.m4a":"-6.0","extreme.flac":"800.0"},probes
    fixture_records=[fields(x) for x in re.findall(r"G0_GAIN_FIXTURE (.*)",log)]
    assert len(fixture_records)==4
    expected_hashes={name:digest for digest,name in (x.split() for x in pathlib.Path("fixtures/SHA256SUMS").read_text().splitlines())}
    assert {x["name"]:x["sha256"] for x in fixture_records}==expected_hashes
    loads = list(re.finditer(r"G0_GAIN_LOAD_BEGIN name=(\S+)",log))
    assert [x.group(1) for x in loads]==["tagged.flac","plain.flac","native.m4a"]
    for i,(name,tag,gain,route) in enumerate([
        ("tagged.flac","6.0",8.0,"libavcodec"),
        ("plain.flac","nil",2.0,"libavcodec"),
        ("native.m4a","nil",2.0,"avPlayer")]):
        segment=log[loads[i].end():loads[i+1].start() if i+1<len(loads) else len(log)]
        end=[fields(x) for x in re.findall(r"G0_GAIN_LOAD_END (.*)",segment)]
        assert len(end)==1 and end[0]["name"]==name and end[0]["route"]==route,end
        apply=[fields(x) for x in re.findall(r"G0_GAIN_APPLY (.*)",segment)]
        matching=[x for x in apply if x["epoch"]==end[0]["epoch"]]
        assert len(matching)==1,matching
        a=matching[0]
        assert a["metadata"]==tag and float(a["user"])==2 and float(a["gain"])==gain and float(a["preamp"])==1,a
        if route=="libavcodec":
            assert end[0]["firstPCM"]=="true"
            pcm=[fields(x) for x in re.findall(r"G0_GAIN_DECODER_PCM (.*)",segment)]
            assert len(pcm)==1,pcm
            p=pcm[0]
            before,after=float(p["before"]),float(p["after"])
            assert float(p["gain"])==gain and float(p["preamp"])==1 and p["limiter"]=="false",p
            assert math.isfinite(before) and math.isfinite(after) and abs(before-.125)<1e-6,p
            assert abs(after-before*10**((gain+1)/20))<2e-6,p
            print(name,"gain",gain,"pcm",before,after)
        else:
            taps=[fields(x) for x in re.findall(r"G0_GAIN_NATIVE_TAP (.*)",segment)]
            assert len(taps)==1,taps
            t=taps[0]
            assert float(t["gain"])==gain and float(t["preamp"])==1 and t["limiter"]=="false",t
            print(name,"tag independently probed -6; direct native tap configured +2 and preamp +1; no actual callback PCM claim")
    assert log.count("G0_GAIN_FLOW_SUMMARY probes=4 loads=3")==1
    print("G0_GAIN_FLOW_VALIDATED probes=4 loads=3 decoderPCM=2 nativeTap=1 extremePlayback=0")

if __name__=="__main__":
    assert len(sys.argv)==2
    {"overlay":overlay,"validate":validate}[sys.argv[1]]()
