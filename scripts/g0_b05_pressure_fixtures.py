# Synthetic, rights-clear samples shared by all paired runners.
import base64,hashlib,json,pathlib,subprocess,wave,struct,math
p=pathlib.Path("b05-fixtures");p.mkdir(exist_ok=True)
raw=bytearray()
for i in range(48137):
    for c in range(2):
        t=i/48000
        raw.extend(struct.pack("<h",round(3500*math.sin(2*math.pi*((340+170*c)*t+37*t*t)))))
with wave.open(str(p/"source.wav"),"wb") as w:
    w.setnchannels(2);w.setsampwidth(2);w.setframerate(48000);w.writeframes(raw)
specs=[("AAC","m4a",["-c:a","aac","-b:a","192k"]),("Opus","opus",["-c:a","libopus","-b:a","128k"]),("WMA2","wma",["-c:a","wmav2","-b:a","192k"])]
lines=["#if B05_PRESSURE_TEST","enum B05PressureFixtures {"]
meta=[]
for key,ext,flags in specs:
    out=p/f"{key}.{ext}"
    subprocess.run(["ffmpeg","-nostdin","-v","error","-y","-i",str(p/"source.wav"),"-map","0:a:0",*flags,str(out)],check=True)
    data=out.read_bytes()
    probe=json.loads(subprocess.check_output(["ffprobe","-v","error","-select_streams","a:0","-show_streams","-show_packets","-of","json",str(out)]))
    (p/f"{key}.probe.json").write_text(json.dumps(probe,indent=2))
    pcm=subprocess.check_output(["ffmpeg","-nostdin","-v","error","-i",str(out),"-map","0:a:0","-c:a","pcm_f32le","-f","f32le","-"])
    assert len(pcm)%8==0 and len(pcm)>0
    meta.append({"key":key,"extension":ext,"fileSHA256":hashlib.sha256(data).hexdigest(),"hostPCMFrames":len(pcm)//8,"hostPCMSHA256":hashlib.sha256(pcm).hexdigest(),"packets":len(probe["packets"]),"stream":probe["streams"][0]})
    b64=base64.b64encode(data).decode("ascii")
    lines.append(f'    static let {key}: String = [')
    lines.extend('        "'+b64[i:i+8192]+'",' for i in range(0,len(b64),8192))
    lines.append("    ].joined()")
lines.extend(["}","#endif"])
(p/"B05PressureFixtures.swift").write_text("\n".join(lines)+"\n")
(p/"manifest.json").write_text(json.dumps({"sourceSHA256":hashlib.sha256(raw).hexdigest(),"fixtures":meta},indent=2))
