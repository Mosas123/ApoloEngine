# Runner-only candidate; after #251 observational snapshot.
import json
from pathlib import Path
p=Path("Sources/ApoloEngine/HTTPStream.swift")
s=p.read_text()
for e in json.loads(r'''[{"old":"    private let session: URLSession","next":"    private let session: URLSession\n    private let b06Delegate: B06BoundedDelegate\n    private var b06Reports: [[String: Int64]] = []"},{"old":"        session = URLSession(configuration: configuration)","next":"        let delegate = B06BoundedDelegate()\n        b06Delegate = delegate\n        session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)"},{"old":"    func b06Snapshot() -> [String: Int64] {","next":"    func b06FetchReports() -> [[String: Int64]] {\n        lock.lock(); defer { lock.unlock() }; return b06Reports\n    }\n    func b06Snapshot() -> [String: Int64] {"},{"old":"        if start >= cacheStart,\n           start + Int64(needed) <= cacheStart + Int64(cache.count) {","next":"        let remaining = totalSize.map { max(0, $0 - start) }\n        let required = min(Int64(needed), remaining ?? Int64(needed))\n        if required > 0, start >= cacheStart,\n           start + required <= cacheStart + Int64(cache.count) {"},{"old":"        let result = FetchResult()\n        let semaphore = DispatchSemaphore(value: 0)\n        let task = session.dataTask(with: request) { data, response, error in\n            result.set(data: data, response: response, error: error)\n            semaphore.signal()\n        }\n        task.resume()\n\n        if semaphore.wait(timeout: .now() + 60) == .timedOut {\n            task.cancel()\n            return .failure(URLError(.timedOut))\n        }\n\n        let fetched = result.value()\n        if let error = fetched.error {\n            return .failure(error)\n        }\n        guard let http = fetched.response as? HTTPURLResponse,\n              let data = fetched.data else {\n            return .failure(URLError(.badServerResponse))\n        }\n        return .success((http, data))\n    }\n","next":"        let result = B06BoundedFetch(start: start, rangeLimit: chunkSize, fullLimit: 2 * chunkSize)\n        let task = session.dataTask(with: request)\n        b06Delegate.register(task, result)\n        task.resume()\n        if result.done.wait(timeout: .now() + 60) == .timedOut {\n            result.abort()\n            task.cancel()\n        }\n        b06Delegate.remove(task)\n        let outcome = result.outcome()\n        lock.lock()\n        b06Reports.append(outcome.report)\n        lock.unlock()\n        return outcome.result\n    }\n"},{"old":"        guard parts.count == 2 else { return nil }","next":"        guard parts.count == 2, parts[0].lowercased() == \"bytes\" else { return nil }"}]'''):
    assert s.count(e["old"])==1,e["old"]
    s=s.replace(e["old"],e["next"])
p.write_text(s+r'''
/* Runner-only application-owned accumulator; not CFNetwork/RSS bounds. */
private final class B06BoundedFetch: @unchecked Sendable {
    let done = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private let start: Int64
    private let rangeLimit: Int
    private let fullLimit: Int
    private var response: HTTPURLResponse?
    private var body = Data()
    private var limit = 0
    private var expected: Int64 = -1
    private var received: Int64 = 0
    private var accepted: Int64 = 0
    private var peak: Int64 = 0
    private var reject: Int64 = 0
    private var completed = false
    private var completionError: Error?
    init(start: Int64, rangeLimit: Int, fullLimit: Int) {
        self.start=start; self.rangeLimit=rangeLimit; self.fullLimit=fullLimit
    }
    func header(_ raw: URLResponse) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !completed, reject == 0, let http=raw as? HTTPURLResponse else {
            reject=1; return false
        }
        response=http
        let status=http.statusCode
        if status == 206 {
            guard let r=HTTPStream.parseContentRange(http.value(forHTTPHeaderField:"Content-Range")),
                  r.start==start, r.end>=start, r.end-start<Int64(rangeLimit),
                  (r.total.map { r.end < $0 } ?? true) else {
                reject=1; return false
            }
            expected=r.end-start+1; limit=Int(expected)
            if http.expectedContentLength >= 0 && http.expectedContentLength != expected {
                reject=1; return false
            }
        } else if status == 200 {
            limit=fullLimit; expected=http.expectedContentLength
            if expected > Int64(limit) { reject=1; return false }
        } else {
            limit=0
        }
        return true
    }
    func data(_ chunk: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        received += Int64(chunk.count)
        guard !completed, reject==0 else { return false }
        guard let response else { reject=2; return false }
        if response.statusCode != 200 && response.statusCode != 206 { return true }
        guard chunk.count <= limit-body.count else {
            reject=2; body.removeAll(keepingCapacity:false); return false
        }
        body.append(chunk)
        accepted += Int64(chunk.count)
        peak=max(peak,Int64(body.count))
        return true
    }
    func finish(_ error: Error?) {
        lock.lock()
        if completed { lock.unlock(); return }
        completed=true
        completionError=error
        if reject==0 && error==nil, let response,
           response.statusCode==200 || response.statusCode==206 {
            if (expected>=0 && Int64(body.count) != expected) || body.isEmpty { reject=3 }
        }
        if reject != 0 || error != nil { body.removeAll(keepingCapacity:false) }
        lock.unlock()
        done.signal()
    }
    func abort() { finish(URLError(.timedOut)) }
    func outcome() -> (result: Result<(HTTPURLResponse,Data),Error>, report: [String:Int64]) {
        lock.lock(); defer { lock.unlock() }
        let report: [String:Int64] = ["status":Int64(response?.statusCode ?? 0),"received":received,
            "accepted":accepted,"peak":peak,"retained":Int64(body.count),"limit":Int64(limit),
            "expected":expected,"reject":reject,"completed":completed ? 1:0]
        if reject != 0 { return (.failure(URLError(.badServerResponse)),report) }
        if let completionError { return (.failure(completionError),report) }
        guard let response else { return (.failure(URLError(.badServerResponse)),report) }
        return (.success((response,body)),report)
    }
}
private final class B06BoundedDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock=NSLock()
    private var pending:[Int:B06BoundedFetch]=[:]
    func register(_ task: URLSessionTask,_ result:B06BoundedFetch) {
        lock.lock(); pending[task.taskIdentifier]=result; lock.unlock()
    }
    func remove(_ task: URLSessionTask) {
        lock.lock(); pending.removeValue(forKey:task.taskIdentifier); lock.unlock()
    }
    private func lookup(_ task:URLSessionTask)->B06BoundedFetch? {
        lock.lock(); defer { lock.unlock() }; return pending[task.taskIdentifier]
    }
    func urlSession(_ session:URLSession,dataTask:URLSessionDataTask,didReceive response:URLResponse,
                    completionHandler:@escaping @Sendable (URLSession.ResponseDisposition)->Void) {
        completionHandler(lookup(dataTask)?.header(response)==true ? .allow:.cancel)
    }
    func urlSession(_ session:URLSession,dataTask:URLSessionDataTask,didReceive data:Data) {
        if lookup(dataTask)?.data(data) != true { dataTask.cancel() }
    }
    func urlSession(_ session:URLSession,task:URLSessionTask,didCompleteWithError error:Error?) {
        lookup(task)?.finish(error)
    }
}
''')
