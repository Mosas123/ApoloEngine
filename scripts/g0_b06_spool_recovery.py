# Runner-only retired-file recovery. No scanning or cross-process ownership claim.
from pathlib import Path
import json
p=Path("Sources/ApoloEngine/HTTPStream.swift")
s=p.read_text()
for e in json.loads(r'''[{"old":"import Foundation\n","next":"import Foundation\nimport Darwin\n"},{"old":"    private let file: FileHandle\n    private(set) var length=0","next":"    private let file: FileHandle\n    private let identity:B06SpoolIdentity\n    private(set) var length=0"},{"old":"        do { file=try FileHandle(forUpdating:path);url=path }\n        catch { try? FileManager.default.removeItem(at:path);throw error }","next":"        do {\n            let opened=try FileHandle(forUpdating:path)\n            do {\n                identity=try B06SpoolIdentity.fromFD(opened.fileDescriptor)\n                file=opened;url=path\n            } catch {try? opened.close();throw error}\n        } catch { try? FileManager.default.removeItem(at:path);throw error }"},{"old":"            try file.close()\n            try FileManager.default.removeItem(at:url)\n            budget.release(reserved)\n        } catch {\n            // Fail closed: do not recycle bytes if cleanup failed.\n            budget.recordCleanupFailure()\n        }","next":"            try file.close()\n            budget.retireOrRelease(url,identity:identity,bytes:reserved)\n        } catch {\n            // A failed close is not a recoverable retired entry.\n            budget.recordCleanupFailure()\n        }"},{"old":"    init(limit:Int){precondition(limit>0);self.limit=limit}","next":"    private struct Retired {\n        let identity:B06SpoolIdentity\n        let bytes:Int\n    }\n    private var retired:[URL:Retired]=[:]\n    private var injectFailures=0,recovered=0,recoveryRejected=0\n    init(limit:Int){precondition(limit>0);self.limit=limit}\n    func injectCleanupFailureOnce(){lock.lock();injectFailures+=1;lock.unlock()}\n    // Only closed files with identities captured from their original FD enter this registry.\n    fileprivate func retireOrRelease(_ url:URL,identity:B06SpoolIdentity,bytes:Int){\n        lock.lock();defer{lock.unlock()}\n        precondition(retired[url]==nil && bytes>=0 && bytes<=used)\n        let injected=injectFailures>0\n        if injected{injectFailures-=1}\n        if !injected && Self.unlinkOwned(url,identity) {\n            used-=bytes;returned+=bytes\n        } else {\n            retired[url]=Retired(identity:identity,bytes:bytes)\n            cleanupFailures+=1\n        }\n    }\n    // Same-process retry only. No directory scan or recursive removal.\n    func recoverRetired()->Int {\n        lock.lock();defer{lock.unlock()}\n        var count=0\n        for (url,entry) in Array(retired) {\n            if Self.unlinkOwned(url,entry.identity) {\n                precondition(entry.bytes<=used)\n                used-=entry.bytes;returned+=entry.bytes\n                retired.removeValue(forKey:url);recovered+=1;count+=1\n            } else {recoveryRejected+=1}\n        }\n        return count\n    }\n    private static func unlinkOwned(_ url:URL,_ expected:B06SpoolIdentity)->Bool {\n        // Assumes a private, exclusively managed directory. This is not\n        // an atomic identity-check+unlink against external path mutation.\n        guard (try? B06SpoolIdentity.fromPath(url.path))==expected else{return false}\n        return url.path.withCString{Darwin.unlink($0)}==0\n    }"},{"old":"\"denied\":denied,\"faults\":faults,\"faultBytes\":faultBytes,\"cleanupFailures\":cleanupFailures]","next":"\"denied\":denied,\"faults\":faults,\"faultBytes\":faultBytes,\"cleanupFailures\":cleanupFailures,\n                \"retired\":retired.count,\"retiredBytes\":retired.values.reduce(0){$0+$1.bytes},\n                \"recovered\":recovered,\"recoveryRejected\":recoveryRejected]"}]'''):
    assert s.count(e["old"])==1,e["old"]
    s=s.replace(e["old"],e["next"])
p.write_text(s+r'''
fileprivate struct B06SpoolIdentity: Equatable {
    let device:Int64
    let inode:UInt64
    private init(_ info:stat)throws{
        guard (info.st_mode & mode_t(S_IFMT))==mode_t(S_IFREG),info.st_nlink==1 else{
            throw URLError(.cannotRemoveFile)
        }
        device=Int64(info.st_dev);inode=UInt64(info.st_ino)
    }
    static func fromFD(_ fd:Int32)throws->Self{
        var info=stat()
        guard Darwin.fstat(fd,&info)==0 else{throw URLError(.cannotOpenFile)}
        return try Self(info)
    }
    static func fromPath(_ path:String)throws->Self{
        var info=stat()
        guard path.withCString({Darwin.lstat($0,&info)})==0 else{throw URLError(.cannotOpenFile)}
        return try Self(info)
    }
}
''')
