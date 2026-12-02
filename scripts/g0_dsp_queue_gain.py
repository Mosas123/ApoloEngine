#!/usr/bin/env python3
"""Queue gain observation; changes apply only to disposable runner."""
import pathlib
import re
import sys
import math
from g0_dsp_gain_flow import edit, overlay as flow_overlay

def overlay():
    flow_overlay()
    edit("ApoloEngine.swift", [
        ('    private func applyProcessing() {',
         '    func g0GainHold(_ held: Bool) async {\n        await libavHost?.g0GainHold(held)\n    }\n\n    private func applyProcessing() {'),
        ('        metadataGainDB = track.replayGainDB\n        media = track.media',
         '        metadataGainDB = track.replayGainDB\n        print("G0_QUEUE_GAIN_ADVANCE snapshot=\\(track.effectiveGainDB) tag=\\(track.replayGainDB.map { String($0) } ?? "nil") user=\\(trackGainDB)")\n        media = track.media')
    ])
    edit("LibavcodecAudioHost.swift", [
        ('    private var nextTrack: ApoloTrack?',
         '    private var nextTrack: ApoloTrack?\n    private var g0GainHeld = false'),
        ('    private func startRequesting() {',
         '    func g0GainHold(_ held: Bool) async {\n        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in\n            queue.async {\n                self.g0GainHeld = held\n                print("G0_QUEUE_GAIN_HOLD held=\\(held)")\n                continuation.resume()\n            }\n        }\n    }\n\n    private func startRequesting() {'),
        ('        if let next = nextTrack, start(next: next) {',
         '        // G0 test-only ordering barrier, no delay or candidate gain policy.\n        if nextTrack != nil && g0GainHeld { return }\n        if let next = nextTrack, start(next: next) {'),
        ('            decoder.trackGainDB = track.effectiveGainDB\n            self.trackGainDB = track.effectiveGainDB',
         '            decoder.trackGainDB = track.effectiveGainDB\n            print("G0_QUEUE_GAIN_SUCCESSOR snapshot=\\(track.effectiveGainDB) previousHostGain=\\(self.trackGainDB)")\n            self.trackGainDB = track.effectiveGainDB'),
        ('            self.decoder?.updateProcessing(\n                settings: equalizer,',
         '            print("G0_QUEUE_GAIN_LIBAV_CONFIG gain=\\(trackGainDB) decoder=\\(self.decoder != nil)")\n            self.decoder?.updateProcessing(\n                settings: equalizer,')
    ])
    edit("AVPlayerHost.swift", [
        ('        for processor in tapProcessors {\n            processor.update(',
         '        for (g0Index, processor) in tapProcessors.enumerated() {\n            print("G0_QUEUE_GAIN_NATIVE_UPDATE index=\\(g0Index) gain=\\(trackGainDB)")\n            processor.update(')
    ])

def validate():
    log=pathlib.Path("evidence/test.log").read_text(errors="replace")
    def rows(pattern, text):
        return [dict(re.findall(r"(\w+)=([^\s]+)",x)) for x in re.findall(pattern+r" (.*)",text)]
    fs=rows("G0_QUEUE_GAIN_FIXTURE",log)
    hashes={name:digest for digest,name in (x.split() for x in pathlib.Path("fixtures/SHA256SUMS").read_text().splitlines())}
    assert len(fs)==4 and {x["name"]:x["sha256"] for x in fs}==hashes
    begins=list(re.finditer(r"G0_QUEUE_GAIN_BEGIN scenario=(\S+)",log))
    assert len(begins)==3 and {x.group(1) for x in begins}=={"LibavTagged","LibavPlain","NativeTagged"}
    expected={"LibavTagged":(8.,10.,4.,"6.0"),"LibavPlain":(2.,4.,10.,"nil"),"NativeTagged":(-4.,-2.,4.,"-6.0")}
    for i,b in enumerate(begins):
        name=b.group(1)
        seg=log[b.end():begins[i+1].start() if i+1<len(begins) else len(log)]
        snapshot,latest,prior,tag=expected[name]
        prepared=rows("G0_QUEUE_GAIN_PREPARED",seg)
        end=rows("G0_QUEUE_GAIN_END",seg)
        advanced=rows("G0_QUEUE_GAIN_ADVANCE",seg)
        assert len(prepared)==len(end)==len(advanced)==1,(name,prepared,end,advanced)
        assert float(prepared[0]["snapshot"])==snapshot and float(prepared[0]["latestExpected"])==latest
        assert end[0]["advanced"]=="true" and float(end[0]["snapshot"])==snapshot and float(end[0]["latest"])==latest
        assert advanced[0]["tag"]==tag and float(advanced[0]["user"])==4 and float(advanced[0]["snapshot"])==snapshot
        # Latest engine configuration after actual handoff; don't assume a
        # subsequent PCM buffer exists, or that the renderer played it.
        tail=seg[seg.index("G0_QUEUE_GAIN_ADVANCE "):]
        apply=rows("G0_GAIN_APPLY",tail)
        assert len(apply)>=1 and float(apply[0]["gain"])==latest and apply[0]["metadata"]==tag
        if name.startswith("Libav"):
            succ=rows("G0_QUEUE_GAIN_SUCCESSOR",seg)
            assert len(succ)==1 and float(succ[0]["snapshot"])==snapshot and float(succ[0]["previousHostGain"])==prior,succ
            pcm=rows("G0_GAIN_DECODER_PCM",seg)
            assert len(pcm)==2,(name,pcm)
            p=pcm[1]
            assert float(p["gain"])==snapshot and float(p["preamp"])==1 and p["limiter"]=="false",p
            before,after=float(p["before"]),float(p["after"])
            assert math.isfinite(before) and math.isfinite(after) and abs(before-.125)<1e-6
            assert abs(after-before*10**((snapshot+1)/20))<2e-6
            conf=rows("G0_QUEUE_GAIN_LIBAV_CONFIG",tail)
            assert any(float(x["gain"])==latest and x["decoder"]=="true" for x in conf),conf
            print(name,"snapshot",snapshot,"firstPCM",after,"latestHost",latest)
        else:
            taps=rows("G0_GAIN_NATIVE_TAP",seg)
            assert len(taps)==2 and all(float(x["gain"])==2 for x in taps),taps
            updates=rows("G0_QUEUE_GAIN_NATIVE_UPDATE",seg)
            for gain in (4.,latest):
                assert {int(x["index"]) for x in updates if float(x["gain"])==gain}=={0,1},updates
            print(name,"prepared",snapshot,"tapAttach",2,"userUpdate",4,"advanced",latest)
    assert log.count("G0_QUEUE_GAIN_SUMMARY transitions=3")==1
    print("G0_QUEUE_GAIN_VALIDATED transitions=3 successorPCM=2 nativeAttachments=2")

if __name__=="__main__":
    assert len(sys.argv)==2
    {"overlay":overlay,"validate":validate}[sys.argv[1]]()
