# Runner-only observation and explicit session invalidation; no AVIO free from caller.
from pathlib import Path
import json
p=Path("Sources/ApoloEngine/HTTPStream.swift")
s=p.read_text()
for e in json.loads(r'''[{"old":"    func b06FetchReports() -> [[String: Int64]] {","next":"    // Diagnostic cancellation of session only; worker owns AVIO destruction.\n    func b06CancelSession() { session.invalidateAndCancel() }\n    func b06ActiveAccepted() -> Int64 { b06Delegate.activeAccepted() }\n    func b06PendingCount() -> Int { b06Delegate.pendingCount() }\n    func b06FetchReports() -> [[String: Int64]] {"},{"old":"    func abort() { finish(URLError(.timedOut)) }","next":"    func abort() { finish(URLError(.timedOut)) }\n    func acceptedCount() -> Int64 {\n        lock.lock(); defer { lock.unlock() }; return accepted\n    }"},{"old":"\"expected\":expected,\"reject\":reject,\"completed\":completed ? 1:0]","next":"\"expected\":expected,\"reject\":reject,\"completed\":completed ? 1:0,\n            \"completionCode\":Int64(completionError.map { ($0 as NSError).code } ?? 0)]"},{"old":"    private func lookup(_ task:URLSessionTask)->B06BoundedFetch? {","next":"    func pendingCount() -> Int {\n        lock.lock(); defer { lock.unlock() }; return pending.count\n    }\n    func activeAccepted() -> Int64 {\n        lock.lock(); let values=Array(pending.values); lock.unlock()\n        return values.reduce(0) { $0 + $1.acceptedCount() }\n    }\n    private func lookup(_ task:URLSessionTask)->B06BoundedFetch? {"}]'''):
    assert s.count(e["old"])==1,e["old"]
    s=s.replace(e["old"],e["next"])
p.write_text(s)
