#if B06_DISK_SPOOL_TEST
import Foundation
import Network
import XCTest
import CryptoKit
import AetherLibavformat
@testable import ApoloEngine

private final class B06SpoolServer: @unchecked Sendable {
    let queue=DispatchQueue(label:"b06.paced.server")
    let ready=DispatchSemaphore(value:0)
    let held=DispatchSemaphore(value:0)
    let mode:String
    let total:Int
    private let lock=NSLock()
    private var rows:[[String:Int64]]=[]
    private var connections:[NWConnection]=[]
    private var listener:NWListener?
    private var stopped=false
    init(_ mode:String,_ total:Int){self.mode=mode;self.total=total}
    static func byte(_ i:Int)->UInt8 { UInt8(truncatingIfNeeded:(i &* 31) ^ (i >> 13) ^ (i >> 20)) }
    func start()throws->URL {
        let p=NWParameters.tcp
        p.requiredLocalEndpoint = .hostPort(host:"127.0.0.1",port:.any)
        let l=try NWListener(using:p);listener=l
        l.stateUpdateHandler={ [weak self] state in if case .ready=state {self?.ready.signal()} }
        l.newConnectionHandler={ [weak self] c in self?.accept(c) }
        l.start(queue:queue)
        guard ready.wait(timeout:.now()+5) == .success else {throw NSError(domain:"B06Listener",code:1)}
        return try XCTUnwrap(URL(string:"http://127.0.0.1:\(try XCTUnwrap(l.port?.rawValue))/data"))
    }
    func snapshot()->[[String:Int64]]{lock.lock();defer{lock.unlock()};return rows}
    private func mark(_ i:Int,_ key:String,_ value:Int64){
        lock.lock();defer{lock.unlock()}
        if rows[i][key]==nil {rows[i][key]=value}
    }
    private func addSent(_ i:Int,_ n:Int){
        lock.lock();defer{lock.unlock()};rows[i]["sent",default:0]+=Int64(n)
    }
    private func accept(_ c:NWConnection){
        lock.lock()
        if stopped {lock.unlock();c.cancel();return}
        connections.append(c);lock.unlock()
        c.stateUpdateHandler={ [weak self,weak c] s in
            if case .ready=s,let self,let c {self.receive(c,Data())}
        }
        c.start(queue:queue)
    }
    private func receive(_ c:NWConnection,_ prefix:Data){
        c.receive(minimumIncompleteLength:1,maximumLength:4096){[weak self,weak c] data,_,complete,error in
            guard let self,let c,error==nil,let data else{return}
            let request=prefix+data
            if request.range(of:Data([13,10,13,10]))==nil {
                if !complete && request.count<16384 {self.receive(c,request)}
                return
            }
            self.respond(c,request)
        }
    }
    private func respond(_ c:NWConnection,_ request:Data){
        let lines=String(decoding:request,as:UTF8.self).components(separatedBy:"\r\n")
        guard let range=lines.first(where:{$0.lowercased().hasPrefix("range:")}),let value=range.split(separator:"=").last else{c.cancel();return}
        let parts=value.split(separator:"-")
        guard parts.count==2,let lo=Int(parts[0]),let hi=Int(parts[1]),lo>=0,lo<total,hi>=lo else{c.cancel();return}
        let full=mode != "Range"
        let start=full ? 0:lo
        let end=full ? total-1:min(total-1,hi)
        let hold=mode=="CancelDisk"
        var header="HTTP/1.1 "+(full ? "200 OK":"206 Partial Content")+"\r\nContent-Type: application/octet-stream\r\nConnection: close\r\n"
        if mode != "LargeUnknown" && mode != "OverUnknown" {header+="Content-Length: \(end-start+1)\r\n"}
        if !full {header+="Content-Range: bytes \(start)-\(end)/\(total)\r\n"}
        header+="\r\n"
        lock.lock();let i=rows.count
        rows.append(["lo":Int64(lo),"hi":Int64(hi),"body":Int64(end-start+1),"sent":0,"hold":hold ? 1:0,"status":full ? 200:206])
        lock.unlock()
        // Peer EOF/error is an observation, not a count of wire bytes.
        c.receive(minimumIncompleteLength:1,maximumLength:4096){[weak self] _,_,complete,error in
            if complete || error != nil { self?.mark(i,"peerEndNS",Int64(DispatchTime.now().uptimeNanoseconds)) }
        }
        c.send(content:Data(header.utf8),completion:.contentProcessed{[weak self,weak c] error in
            guard let self,let c else{return}
            if error != nil {self.mark(i,"sendErrorNS",Int64(DispatchTime.now().uptimeNanoseconds));return}
            self.sendChunk(c,i,start,end,hold,0)
        })
    }
    private func sendChunk(_ c:NWConnection,_ i:Int,_ offset:Int,_ end:Int,_ hold:Bool,_ sent:Int){
        if hold && sent>=65536 {held.signal();return}
        if offset>end {
            mark(i,"allSentNS",Int64(DispatchTime.now().uptimeNanoseconds))
            c.send(content:nil,contentContext:.finalMessage,isComplete:true,completion:.contentProcessed{_ in})
            return
        }
        let stop=min(end+1,offset+65536)
        let data=Data((offset..<stop).map(Self.byte))
        c.send(content:data,completion:.contentProcessed{[weak self,weak c] error in
            guard let self,let c else{return}
            if error != nil {self.mark(i,"sendErrorNS",Int64(DispatchTime.now().uptimeNanoseconds));return}
            self.addSent(i,stop-offset)
            self.queue.asyncAfter(deadline:.now() + .milliseconds(20)){[weak self,weak c] in
                guard let self,let c else{return}
                self.sendChunk(c,i,stop,end,hold,sent+stop-offset)
            }
        })
    }
    func close(){
        lock.lock();stopped=true;let cs=connections;connections.removeAll();lock.unlock()
        listener?.cancel();for c in cs{c.cancel()}
    }
}
private final class B06SpoolReceipt:@unchecked Sendable {
    private let lock=NSLock()
    private var value:[String:Any]=[:]
    func store(_ v:[String:Any]){lock.lock();value=v;lock.unlock()}
    func snapshot()->[String:Any]{lock.lock();defer{lock.unlock()};return value}
}

final class B06DiskSpoolTests:XCTestCase {
    func testRange()throws{try run("Range")}
    func testFullSmall()throws{try run("FullSmall")}
    func testLargeKnown()throws{try run("LargeKnown")}
    func testLargeUnknown()throws{try run("LargeUnknown")}
    func testOverKnown()throws{try run("OverKnown")}
    func testOverUnknown()throws{try run("OverUnknown")}
    func testCancelDisk()throws{try run("CancelDisk")}
    func testCreateFailure()throws{try run("CreateFailure")}
    private func run(_ mode:String)throws {
        let mib=1048576
        let total=mode=="FullSmall" ? 262281 : (mode.hasPrefix("Over") ? 16*mib+65536 : 8*mib+137)
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent("b06-test-"+UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:false)
        defer {try? FileManager.default.removeItem(at:directory)}
        let target=mode=="CreateFailure" ? directory.appendingPathComponent("missing",isDirectory:true):directory
        let server=B06SpoolServer(mode,total)
        defer{server.close()}
        let url=try server.start(), config=URLSessionConfiguration.ephemeral
        config.urlCache=nil
        var stream:HTTPStream?=HTTPStream(url:url,headers:[:],configuration:config,b06SpoolDirectory:target)
        weak var weakStream=stream
        let transport=try XCTUnwrap(HTTPTransport(stream:try XCTUnwrap(stream)))
        let receipt=B06SpoolReceipt(), done=DispatchSemaphore(value:0)
        let worker=DispatchQueue(label:"b06.spool.reader",qos:.userInitiated)
        let good=mode=="Range" || mode=="FullSmall" || mode=="LargeKnown" || mode=="LargeUnknown"
        worker.async{[s=stream!] in
            let offsets=good ? [0,32768,total-16384,0,total] : [0]
            var rows:[[String:Any]]=[]
            var avioCode:Int32=0,avioError:Int32=0
            for (i,offset) in offsets.enumerated() {
                let seek=s.seek(offset:Int64(offset),whence:0)
                var bytes=[UInt8](repeating:0,count:32768)
                // First read through the real AVIO callback; subsequent seeks
                // through the stream to avoid FFmpeg buffering obscuring offsets.
                let n:Int
                if i==0 {
                    let ctx=transport.context!
                    avioCode=bytes.withUnsafeMutableBufferPointer{avio_read(ctx,$0.baseAddress!,Int32($0.count))}
                    avioError=ctx.pointee.error
                    n=Int(avioCode)
                } else {
                    n=bytes.withUnsafeMutableBufferPointer{s.read(into:$0.baseAddress!,count:$0.count)}
                }
                let readNS=DispatchTime.now().uptimeNanoseconds
                let data=Data(bytes.prefix(max(0,min(n,bytes.count))))
                rows.append(["offset":offset,"seek":seek,"read":n,"readNS":readNS,
                    "sha256":SHA256.hash(data:data).map{String(format:"%02x",Int($0))}.joined(),"snapshot":s.b06Snapshot()])
            }
            let files=(try? FileManager.default.contentsOfDirectory(at:directory,includingPropertiesForKeys:[.fileSizeKey])) ?? []
            let sizes=files.map{(try? $0.resourceValues(forKeys:[.fileSizeKey]).fileSize) ?? -1}
            let reports=s.b06FetchReports(),pending=s.b06PendingCount()
            transport.close();transport.close()
            receipt.store(["rows":rows,"reports":reports,"pending":pending,"contextNil":transport.context==nil,
                "avioCode":avioCode,"avioError":avioError,"filesBefore":sizes])
        }
        worker.async{done.signal()}
        var prefix:Int64=0,cancelNS:UInt64=0,held=false
        if mode=="CancelDisk" {
            held=server.held.wait(timeout:.now()+10) == .success
            let until=DispatchTime.now().uptimeNanoseconds+5_000_000_000
            while DispatchTime.now().uptimeNanoseconds<until {
                prefix=stream?.b06ActiveAccepted() ?? 0
                if prefix>=65536{break}
                Thread.sleep(forTimeInterval:0.005)
            }
            cancelNS=DispatchTime.now().uptimeNanoseconds
            stream?.b06CancelSession()
        }
        let joined=done.wait(timeout:.now()+(mode=="CancelDisk" ? 8:45)) == .success
        if !joined {stream?.b06CancelSession();server.close();_ = done.wait(timeout:.now()+10)}
        let result=receipt.snapshot()
        let requests=server.snapshot()
        stream=nil
        let filesAfter=try FileManager.default.contentsOfDirectory(atPath:directory.path)
        let payload:[String:Any]=["schema":"B06DiskSpool.v1","scenario":mode,"pid":Int(getpid()),"total":total,
            "held":held,"prefix":prefix,"cancelNS":cancelNS,"joined":joined,"result":result,"requests":requests,
            "released":weakStream==nil,"filesAfter":filesAfter]
        let data=try JSONSerialization.data(withJSONObject:payload,options:[.sortedKeys])
        let a=XCTAttachment(data:data,uniformTypeIdentifier:"public.json");a.name="B06DiskSpool";a.lifetime = .keepAlways;add(a)
    }
}
#endif
