# Runner-only shared spool reservation ledger and partial write injection.
from pathlib import Path
import json
p=Path("Sources/ApoloEngine/HTTPStream.swift")
s=p.read_text()
for e in json.loads(r'''[{"old":"    private let b06SpoolDirectory: URL","next":"    private let b06SpoolDirectory: URL\n    private let b06Budget: B06SpoolBudget\n    private let b06Fault: Bool"},{"old":"        b06SpoolDirectory: URL = FileManager.default.temporaryDirectory\n    ) {\n        self.b06SpoolDirectory = b06SpoolDirectory","next":"        b06SpoolDirectory: URL = FileManager.default.temporaryDirectory,\n        b06Budget: B06SpoolBudget = .shared,\n        b06Fault: Bool = false\n    ) {\n        self.b06SpoolDirectory = b06SpoolDirectory\n        self.b06Budget = b06Budget\n        self.b06Fault = b06Fault"},{"old":"fullLimit: 2 * chunkSize, directory: b06SpoolDirectory)","next":"fullLimit: 2 * chunkSize, directory: b06SpoolDirectory, budget:b06Budget, fault:b06Fault)"},{"old":"    private let directory: URL\n    private var diskPeak: Int64 = 0","next":"    private let directory: URL\n    private let budget: B06SpoolBudget\n    private let fault: Bool\n    private var diskPeak: Int64 = 0"},{"old":"    init(start: Int64, rangeLimit: Int, fullLimit: Int, directory: URL) {\n        self.start=start; self.rangeLimit=rangeLimit; self.fullLimit=fullLimit; self.directory=directory\n    }","next":"    init(start: Int64, rangeLimit: Int, fullLimit: Int, directory: URL, budget:B06SpoolBudget, fault:Bool) {\n        self.start=start; self.rangeLimit=rangeLimit; self.fullLimit=fullLimit; self.directory=directory\n        self.budget=budget; self.fault=fault\n    }"},{"old":"B06DiskSpool(directory:directory)","next":"B06DiskSpool(directory:directory,budget:budget,fault:fault)"},{"old":"            catch { reject=4; completionError=error; self.spool=nil; return false }","next":"            catch {\n                diskPeak=max(diskPeak,Int64(spool.length))\n                reject = error is B06SpoolQuotaError ? 5 : 4\n                completionError=error; self.spool=nil; return false\n            }"},{"old":"    private(set) var length=0\n    init(directory: URL) throws {","next":"    private(set) var length=0\n    private let budget:B06SpoolBudget\n    private let fault:Bool\n    private var reserved=0\n    init(directory: URL,budget:B06SpoolBudget,fault:Bool) throws {\n        self.budget=budget;self.fault=fault"},{"old":"    func append(_ data: Data) throws {\n        try file.write(contentsOf:data)\n        length += data.count\n    }","next":"    func append(_ data: Data) throws {\n        // Reserve the entire incoming chunk before writing. A failed write\n        // can be partial; keep its reservation until the file is removed.\n        guard budget.reserve(data.count) else {throw B06SpoolQuotaError()}\n        reserved += data.count\n        if fault && length>=65536 {\n            let partial=Data(data.prefix(4096))\n            try file.write(contentsOf:partial)\n            length += partial.count\n            budget.recordFault(partial.count)\n            throw URLError(.cannotWriteToFile)\n        }\n        try file.write(contentsOf:data)\n        length += data.count\n    }"},{"old":"    deinit {\n        try? file.close()\n        try? FileManager.default.removeItem(at:url)\n    }","next":"    deinit {\n        do {\n            try file.close()\n            try FileManager.default.removeItem(at:url)\n            budget.release(reserved)\n        } catch {\n            // Fail closed: do not recycle bytes if cleanup failed.\n            budget.recordCleanupFailure()\n        }\n    }"}]'''):
    assert s.count(e["old"])==1,e["old"]
    s=s.replace(e["old"],e["next"])
p.write_text(s+r'''
private struct B06SpoolQuotaError: Error {}
// Runner-only process-wide logical reservation ledger; not physical disk allocation.
final class B06SpoolBudget: @unchecked Sendable {
    static let shared=B06SpoolBudget(limit:12*1048576)
    let limit:Int
    private let lock=NSLock()
    private var used=0, peak=0, granted=0, returned=0, denied=0, faults=0, faultBytes=0, cleanupFailures=0
    init(limit:Int){precondition(limit>0);self.limit=limit}
    func reserve(_ n:Int)->Bool {
        lock.lock();defer{lock.unlock()}
        guard n>=0,n<=limit-used else{denied+=1;return false}
        used+=n;granted+=n;peak=max(peak,used);return true
    }
    func release(_ n:Int){
        lock.lock();defer{lock.unlock()}
        precondition(n>=0 && n<=used)
        used-=n;returned+=n
    }
    func recordFault(_ n:Int){lock.lock();faults+=1;faultBytes+=n;lock.unlock()}
    func recordCleanupFailure(){lock.lock();cleanupFailures+=1;lock.unlock()}
    func snapshot()->[String:Int]{
        lock.lock();defer{lock.unlock()}
        return ["limit":limit,"used":used,"peak":peak,"granted":granted,"returned":returned,
                "denied":denied,"faults":faults,"faultBytes":faultBytes,"cleanupFailures":cleanupFailures]
    }
}
''')
