#if B06_HTTP_WINDOW_TEST
import Foundation
import XCTest
import CryptoKit
@testable import ApoloEngine

private final class B06WindowProtocol: URLProtocol {
    private static let lock=NSLock()
    nonisolated(unsafe) private static var mode=""
    nonisolated(unsafe) private static var length=0
    nonisolated(unsafe) private static var entries:[[String:Int]]=[]
    static func configure(_ m:String,_ n:Int) {
        lock.lock(); defer { lock.unlock() }
        mode=m; length=n; entries=[]
    }
    static func snapshot()->[[String:Int]] {
        lock.lock(); defer { lock.unlock() }; return entries
    }
    static func byte(_ i:Int)->UInt8 { UInt8(truncatingIfNeeded:(i &* 31) ^ (i >> 13) ^ (i >> 20)) }
    override class func canInit(with request: URLRequest)->Bool { request.url?.host=="b06-window.invalid" }
    override class func canonicalRequest(for request: URLRequest)->URLRequest { request }
    override func startLoading() {
        guard let url=request.url,let header=request.value(forHTTPHeaderField:"Range"),header.hasPrefix("bytes=") else {
            client?.urlProtocol(self,didFailWithError:URLError(.badServerResponse));return
        }
        let parts=header.dropFirst(6).split(separator:"-")
        guard parts.count==2,let lo=Int(parts[0]),let hi=Int(parts[1]),lo>=0,hi>=lo else {
            client?.urlProtocol(self,didFailWithError:URLError(.badServerResponse));return
        }
        Self.lock.lock()
        let mode=Self.mode,n=Self.length
        Self.lock.unlock()
        guard lo<n else { client?.urlProtocol(self,didFailWithError:URLError(.badServerResponse));return }
        let full=mode.hasPrefix("Full")
        let start=full ? 0:lo
        let end=full ? n-1:min(n-1,mode=="Oversize" ? lo+3*1048576-1:hi)
        let count=end-start+1
        let status=full ? 200:206
        var headers=["Content-Length":String(count),"Content-Type":"application/octet-stream","Accept-Ranges":full ? "none":"bytes"]
        if !full { headers["Content-Range"]="bytes \(start)-\(end)/\(n)" }
        let response=HTTPURLResponse(url:url,statusCode:status,httpVersion:"HTTP/1.1",headerFields:headers)!
        Self.lock.lock()
        Self.entries.append(["requestStart":lo,"requestEnd":hi,"responseStart":start,"responseEnd":end,"status":status,"bodyBytes":count])
        Self.lock.unlock()
        client?.urlProtocol(self,didReceive:response,cacheStoragePolicy:.notAllowed)
        // Chunked delivery at URLProtocol boundary; not a wire/TCP benchmark.
        var offset=start
        while offset<=end {
            let stop=min(end+1,offset+65536)
            let data=Data((offset..<stop).map(Self.byte))
            client?.urlProtocol(self,didLoad:data)
            offset=stop
        }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class B06HTTPWindowTests:XCTestCase {
    func testWindow() throws { try run("Window") }
    func testCrossWindow() throws { try run("CrossWindow") }
    func testTail() throws { try run("Tail") }
    func testFullSmall() throws { try run("FullSmall") }
    func testFullLarge() throws { try run("FullLarge") }
    func testOversize() throws { try run("Oversize") }
    private func run(_ mode:String)throws {
        let mib=1048576,small=mode=="FullSmall"
        let total=small ? 262144+137 : 8*mib+137
        B06WindowProtocol.configure(mode,total)
        let c=URLSessionConfiguration.ephemeral
        c.protocolClasses=[B06WindowProtocol.self]
        c.urlCache=nil
        var stream:HTTPStream?=HTTPStream(url:URL(string:"https://b06-window.invalid/data")!,headers:[:],configuration:c)
        weak var weakStream=stream
        let transport=try XCTUnwrap(HTTPTransport(stream:try XCTUnwrap(stream)))
        var rows:[[String:Any]]=[]
        let offsets:[Int]
        switch mode {
        case "Window": offsets=[0,32768,65536,0,512*1024,1024,2*mib,2*mib+32768,0]
        case "CrossWindow": offsets=[0,mib-16384,mib,mib+16384,2*mib-16384,mib-16384]
        case "Tail": offsets=[total-16384,total-8192,total-16384,total]
        case "FullSmall","FullLarge": offsets=[0,32768,total-16384,0,total]
        default: offsets=[0,2*mib,3*mib-16384,3*mib,0]
        }
        for off in offsets {
            let s=try XCTUnwrap(stream)
            let before=s.b06Snapshot(), requestsBefore=B06WindowProtocol.snapshot().count
            let seek=s.seek(offset:Int64(off),whence:0)
            XCTAssertEqual(seek,Int64(off))
            var bytes=[UInt8](repeating:0,count:32768)
            let read=bytes.withUnsafeMutableBufferPointer { s.read(into:$0.baseAddress!,count:$0.count) }
            XCTAssertGreaterThanOrEqual(read,0)
            XCTAssertLessThanOrEqual(read,bytes.count)
            let expected=min(bytes.count,total-off)
            let data=Data(bytes.prefix(max(0,min(read,bytes.count))))
            let correct=data==Data((off..<(off+expected)).map(B06WindowProtocol.byte))
            rows.append(["offset":off,"requested":bytes.count,"read":read,"expected":expected,"exact":correct,
                "before":before,"after":s.b06Snapshot(),"requestBefore":requestsBefore,"requestAfter":B06WindowProtocol.snapshot().count,
                "sha256":SHA256.hash(data:data).map{String(format:"%02x",Int($0))}.joined()])
        }
        let final=try XCTUnwrap(stream).b06Snapshot()
        stream=nil
        let retainedBeforeClose=weakStream != nil
        transport.close()
        transport.close()
        let payload:[String:Any]=["schema":"B06HTTPWindowTrace.v1","scenario":mode,"pid":Int(getpid()),"total":total,
            "rows":rows,"requests":B06WindowProtocol.snapshot(),"final":final,"retainedBeforeClose":retainedBeforeClose,
            "releasedAfterClose":weakStream==nil,"contextNil":transport.context==nil]
        let data=try JSONSerialization.data(withJSONObject:payload,options:[.sortedKeys])
        let a=XCTAttachment(data:data,uniformTypeIdentifier:"public.json");a.name="B06HTTPWindowTrace";a.lifetime = .keepAlways;add(a)
    }
}
#endif
