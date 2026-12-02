"""G0 B10.2g: apply after the unchanged, guarded #271 rational overlay."""
from pathlib import Path
import subprocess

p = Path("Sources/ApoloEngine/AudioDecoder.swift")
assert subprocess.check_output(["git", "rev-parse", "HEAD:Sources/ApoloEngine/AudioDecoder.swift"], text=True).strip() == "c7bfd8fdf01c2e6c4ee6deea3babb46774340a96"
s = p.read_text()
assert "EAC3Passthrough.diagnosticTimestamp(" in s
old = """        // Drop packets the demuxer queued before the seek point.
        avformat_flush(formatContext)
        avcodec_flush_buffers(codecContext)"""
new = """        // G0 diagnostic candidate: preserve seek-established timing only
        // for the verified elementary eac3 demuxer and resolved JOC route.
        // All PCM, undecided and container paths retain the previous policy.
        let demuxer: String
        if let name = formatContext.pointee.iformat?.pointee.name {
            demuxer = String(cString: name)
        } else {
            demuxer = ""
        }
        let omitAdditionalFlush = demuxer == "eac3" && passthroughMode == .passthrough
        print("G0_B10_POLICY demuxer=\\(demuxer) omit=\\(omitAdditionalFlush)")
        if !omitAdditionalFlush {
            avformat_flush(formatContext)
        }
        avcodec_flush_buffers(codecContext)"""
assert s.count(old) == 1
p.write_text(s.replace(old, new))
print("B10.2g scoped seek overlay applied")
