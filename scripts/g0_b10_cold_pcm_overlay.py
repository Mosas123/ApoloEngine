"""Disposable two-arm audit after #271 and #274 overlays.
Do not adopt broad no-flush policy in production from this experiment."""
from pathlib import Path
import subprocess
p=Path("Sources/ApoloEngine/AudioDecoder.swift")
assert subprocess.check_output(["git","rev-parse","HEAD:Sources/ApoloEngine/AudioDecoder.swift"],text=True).strip()=="c7bfd8fdf01c2e6c4ee6deea3babb46774340a96"
s=p.read_text()
old='        let omitAdditionalFlush = demuxer == "eac3" && passthroughMode == .passthrough'
new='''        let broadDiagnostic = ProcessInfo.processInfo.environment["APOLO_G0_B10_RAW_NOFLUSH"] == "1"
        let omitAdditionalFlush = demuxer == "eac3" && (passthroughMode == .passthrough || broadDiagnostic)
        print("G0_B10_ROUTE demuxer=\\(demuxer) mode=\\(passthroughMode) target=\\(target) omit=\\(omitAdditionalFlush)")'''
assert s.count(old)==1
p.write_text(s.replace(old,new))
print("G0 B10 diagnostic route comparison enabled")
