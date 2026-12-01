# Runner-only; no transport behavior changes.
import json
from pathlib import Path
p=Path("Sources/ApoloEngine/HTTPStream.swift")
s=p.read_text()
for e in json.loads(r'''[{"old":"    func read(into buffer: UnsafeMutablePointer<UInt8>, count: Int) -> Int {","next":"    // Diagnostic snapshot: Data counts, not allocated capacity or RSS.\n    func b06Snapshot() -> [String: Int64] {\n        lock.lock()\n        defer { lock.unlock() }\n        return [\"cacheBytes\":Int64(cache.count),\"fullBytes\":Int64(fullData?.count ?? 0),\n                \"cacheStart\":cacheStart,\"position\":position,\"totalSize\":totalSize ?? -1,\n                \"hasError\":loadError == nil ? 0 : 1]\n    }\n\n    func read(into buffer: UnsafeMutablePointer<UInt8>, count: Int) -> Int {"}]'''):
    assert s.count(e["old"])==1,e["old"]
    s=s.replace(e["old"],e["next"])
p.write_text(s)
