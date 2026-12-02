#!/usr/bin/env python3
"""Synthetic AAC duration metadata probes; no external media or decoder oracle injection."""
import hashlib, json, math, pathlib, struct, subprocess, tempfile, wave

dest = pathlib.Path("Tests/ApoloEngineTests/Fixtures/G0AACDuration")
dest.mkdir(parents=True, exist_ok=False)
cases = [
    ("mono8",44100,1,352800,"m4a",["-movie_timescale","44100"]),
    ("stereo8",44100,2,352800,"m4a",["-movie_timescale","44100"]),
    ("monoTail",44100,1,353241,"m4a",["-movie_timescale","44100"]),
    ("stereoTail",44100,2,353682,"m4a",["-movie_timescale","44100"]),
    ("oddTail",44100,2,88337,"m4a",["-movie_timescale","44100"]),
    ("defaultScale",44100,2,88337,"m4a",[]),
    ("aac48",48000,2,96017,"m4a",["-movie_timescale","48000"]),
    ("short",44100,1,11025,"m4a",["-movie_timescale","44100"]),
    ("noEdit",44100,2,88337,"m4a",["-use_editlist","0"]),
    ("fragmented",44100,2,88337,"m4a",["-movflags","empty_moov+frag_keyframe+default_base_moof"]),
    ("adts",44100,2,88337,"aac",[]),
    ("longer",44100,2,1323037,"m4a",["-movie_timescale","44100"]),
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
pathlib.Path("aac-duration-manifest.json").write_text(json.dumps(manifest,sort_keys=True,indent=2)+"\n")
print("AAC duration synthetic fixtures:",len(manifest))
