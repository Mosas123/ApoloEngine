#if B06_LIVE_WAITER_TEST
import Foundation
import XCTest
@testable import ApoloEngine

final class B06LiveWaiterTests: XCTestCase {
    func testTokenInline() throws { try run("TokenInline") }
    func testTokenGlobalDefault() throws { try run("TokenGlobalDefault") }
    func testTokenGlobalMatched() throws { try run("TokenGlobalMatched") }
    func testTokenSerialDefault() throws { try run("TokenSerialDefault") }
    func testRingGlobalDefault() throws { try run("RingGlobalDefault") }
    private func trial(_ mode: String, _ index: Int) -> [String: Any] {
        let ring = LiveAudioBuffer(capacity: 128)
        let stream = LiveHTTPStream(url: URL(string:"https://station.example/stream")!,headers:[:],capacity:128)
        let token = LiveStreamCancellation()
        let direct = mode.hasPrefix("Ring")
        let trace = direct ? ring.b06Trace : stream.b06Trace
        if !direct { token.register(stream) }
        let cancelDone = DispatchSemaphore(value:0)
        let readDone = DispatchSemaphore(value:0)
        let reader: @Sendable () -> Void = {
            trace.mark("workerStarted")
            var bytes=[UInt8](repeating:0,count:4)
            let n=bytes.withUnsafeMutableBufferPointer { p in
                direct ? ring.read(into:p.baseAddress!,count:p.count,timeout:20) :
                    stream.read(into:p.baseAddress!,count:p.count)
            }
            trace.mark("readReturned",value:Int64(n))
            trace.mark("readError",value:(direct ? ring.hasFailed : stream.hasError) ? 1:0)
            readDone.signal()
        }
        let cancel: @Sendable () -> Void = {
            trace.mark("cancelStarted")
            if direct { ring.close() } else { token.cancel() }
            trace.mark("cancelReturned")
            cancelDone.signal()
        }
        trace.mark("workerScheduled")
        if mode=="TokenSerialDefault" {
            DispatchQueue(label:"b06.live.reader",qos:.userInitiated).async(execute:reader)
        } else {
            DispatchQueue.global(qos:.userInitiated).async(execute:reader)
        }
        let entered=trace.entered.wait(timeout:.now()+5) == .success
        trace.mark("callerObservedWait",value:entered ? 1:0)
        trace.mark("cancelScheduled")
        print("B06_LIVE_WAITER_STAGE mode=\(mode) trial=\(index) waitEntered=\(entered) cancelScheduled")
        if mode=="TokenInline" { cancel() }
        else {
            DispatchQueue(label:"b06.live.cancel",qos:mode=="TokenGlobalMatched" ? .userInitiated:.default).async(execute:cancel)
        }
        let cancelReturned=cancelDone.wait(timeout:.now()+8) == .success
        let readerReturned=readDone.wait(timeout:.now()+8) == .success
        trace.mark("observedCompletion",value:cancelReturned && readerReturned ? 1:0)
        print("B06_LIVE_WAITER_STAGE mode=\(mode) trial=\(index) cancelReturned=\(cancelReturned) readerReturned=\(readerReturned)")
        return ["trial":index,"waitEntered":entered,"cancelReturned":cancelReturned,"readerReturned":readerReturned,"events":trace.snapshot()]
    }
    private func run(_ mode: String) throws {
        var trials:[[String:Any]]=[]
        for index in 1...3 { trials.append(trial(mode,index)) }
        let payload:[String:Any]=["schema":"B06LiveWaiterTrace.v1","scenario":mode,"pid":Int(getpid()),"trials":trials]
        let data=try JSONSerialization.data(withJSONObject:payload,options:[.sortedKeys])
        let a=XCTAttachment(data:data,uniformTypeIdentifier:"public.json");a.name="B06LiveWaiterTrace";a.lifetime = .keepAlways;add(a)
    }
}
#endif
