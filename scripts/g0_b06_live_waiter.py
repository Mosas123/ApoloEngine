# Runner-only timestamps; no change in cancel/read semantics.
from pathlib import Path
import json
for path,edits in json.loads(r'''{"Sources/ApoloEngine/LiveAudioBuffer.swift":[{"old":"    private let condition = NSCondition()","next":"    private let condition = NSCondition()\n    let b06Trace = B06LiveWaitTrace()"},{"old":"        condition.lock()\n        defer { condition.unlock() }\n\n        let deadline = Date().addingTimeInterval(max(0, timeout))","next":"        b06Trace.mark(\"ringLockRequest\")\n        condition.lock()\n        b06Trace.mark(\"ringLockAcquired\")\n        defer {\n            condition.unlock()\n            b06Trace.mark(\"ringReadUnlocked\")\n        }\n\n        let deadline = Date().addingTimeInterval(max(0, timeout))"},{"old":"            if !condition.wait(until: deadline) {\n                failed = true","next":"            b06Trace.mark(\"waitEnter\")\n            b06Trace.entered.signal()\n            let woke = condition.wait(until: deadline)\n            b06Trace.mark(\"waitExit\", value: woke ? 1 : 0)\n            if !woke {\n                failed = true"},{"old":"    func close() {\n        condition.lock()\n        closed = true\n        condition.broadcast()\n        condition.unlock()\n    }","next":"    func close() {\n        b06Trace.mark(\"ringCloseLockRequest\")\n        condition.lock()\n        b06Trace.mark(\"ringCloseLockAcquired\")\n        closed = true\n        b06Trace.mark(\"ringBroadcast\")\n        condition.broadcast()\n        condition.unlock()\n        b06Trace.mark(\"ringCloseUnlocked\")\n    }"}],"Sources/ApoloEngine/LiveHTTPStream.swift":[{"old":"    var bufferedBytes: Int { buffer.bufferedBytes }","next":"    var b06Trace: B06LiveWaitTrace { buffer.b06Trace }\n    var bufferedBytes: Int { buffer.bufferedBytes }"},{"old":"        let readCount = buffer.read(\n            into: destination,","next":"        b06Trace.mark(\"streamReadEnter\")\n        let readCount = buffer.read(\n            into: destination,"},{"old":"        if readCount == 0, buffer.hasFailed {","next":"        b06Trace.mark(\"streamRingReturned\", value: Int64(readCount))\n        if readCount == 0, buffer.hasFailed {"},{"old":"        stateLock.lock()\n        if suspended, !stopped, buffer.bufferedBytes <= capacity / 4 {","next":"        b06Trace.mark(\"streamReadStateLockRequest\")\n        stateLock.lock()\n        b06Trace.mark(\"streamReadStateLockAcquired\")\n        if suspended, !stopped, buffer.bufferedBytes <= capacity / 4 {"},{"old":"        fallback?.resumeIfDrained()\n        return readCount","next":"        fallback?.resumeIfDrained()\n        b06Trace.mark(\"streamReadExit\")\n        return readCount"},{"old":"    func close() {\n        stateLock.lock()\n        guard !stopped else {","next":"    func close() {\n        b06Trace.mark(\"streamCloseLockRequest\")\n        stateLock.lock()\n        b06Trace.mark(\"streamCloseLockAcquired\")\n        guard !stopped else {"},{"old":"        buffer.close()\n        legacy?.close()","next":"        b06Trace.mark(\"streamCloseStateUnlocked\")\n        buffer.close()\n        legacy?.close()"},{"old":"        connection?.invalidateAndCancel()\n    }","next":"        connection?.invalidateAndCancel()\n        b06Trace.mark(\"streamCloseExit\")\n    }"}],"Sources/ApoloEngine/LiveStreamCancellation.swift":[{"old":"        current?.close()","next":"        current?.b06Trace.mark(\"tokenDetached\")\n        current?.close()"}]}''').items():
    p=Path(path);s=p.read_text()
    for e in edits:
        assert s.count(e["old"])==1,(path,e["old"])
        s=s.replace(e["old"],e["next"])
    p.write_text(s)
p=Path("Sources/ApoloEngine/LiveAudioBuffer.swift")
p.write_text(p.read_text()+r'''
/* Diagnostic-only, per-ring monotonic event clock. No trace lock is
   held when calling the ring, stream, token or semaphore wait. */
final class B06LiveWaitTrace: @unchecked Sendable {
    let entered = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var events: [[String: Int64]] = []
    private var labels: [String] = []
    func mark(_ label: String, value: Int64 = 0) {
        lock.lock()
        let now = Int64(DispatchTime.now().uptimeNanoseconds)
        labels.append(label)
        events.append(["ns":now,"value":value,"main":Thread.isMainThread ? 1 : 0])
        lock.unlock()
    }
    func snapshot() -> [[String: Any]] {
        lock.lock(); defer { lock.unlock() }
        return zip(labels,events).map { label, event in
            ["event":label,"ns":event["ns"]!,"value":event["value"]!,"main":event["main"]!]
        }
    }
}
''')
