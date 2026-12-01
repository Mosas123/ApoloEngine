# Runner-only; after #247 and #248. Reuse lifecycle reset candidate, do not certify it here.
import json
from pathlib import Path
p=Path("Sources/ApoloEngine/AudioDecoder.swift")
s=p.read_text()
for e in json.loads(r'''[{"old":"                accepted = true\n                _ = try b05Drain(context, flushing: false)\n                return","next":"                accepted = true\n                // Pressure arm delays receive, not send. C itself returns EAGAIN.\n                if !B05PacketSeam.shared.holdReceive {\n                    _ = try b05Drain(context, flushing: false)\n                }\n                return"},{"old":"    func snapshot() -> [[String: Any]] { events }","next":"    var holdReceive: Bool { mode == \"Pressure\" }\n    func snapshot() -> [[String: Any]] { events }"},{"old":"    func close() {\n        seekTargetTicks = nil","next":"    func close() {\n        // Previously isolated lifecycle candidate (#197); composed in all arms.\n        reachedEnd = false\n        runningSamples = 0\n        seekTargetTicks = nil"}]'''):
    assert s.count(e["old"])==1,e["old"]
    s=s.replace(e["old"],e["next"])
p.write_text(s)
