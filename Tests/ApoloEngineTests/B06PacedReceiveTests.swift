#if B06_PACED_RECEIVE_TEST
import Foundation
import Network
import XCTest
import CryptoKit
import AetherLibavformat
@testable import ApoloEngine

private final class B06PacedServer: @unchecked Sendable {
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
        let full=mode=="FullSmall" || mode=="UnknownLarge"
        let start=full ? 0:lo
        let end=full ? total-1:min(total-1,mode=="Oversize" ? lo+3*1048576-1:hi)
        let hold=mode=="CancelFirst" || (mode=="CancelRefill" && lo>=1048576)
        var header="HTTP/1.1 "+(full ? "200 OK":"206 Partial Content")+"\r\nContent-Type: application/octet-stream\r\nConnection: close\r\n"
        if mode != "UnknownLarge" {header+="Content-Length: \(end-start+1)\r\n"}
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
private final class B06PacedReceipt:@unchecked Sendable {
    private let lock=NSLock()
    private var value:[String:Any]=[:]
    func store(_ v:[String:Any]){lock.lock();value=v;lock.unlock()}
    func snapshot()->[String:Any]{lock.lock();defer{lock.unlock()};return value}
}
final class B06PacedReceiveTests:XCTestCase {
    func testRange()throws{try run("Range")}
    func testFullSmall()throws{try run("FullSmall")}
    func testOversize()throws{try run("Oversize")}
    func testUnknownLarge()throws{try run("UnknownLarge")}
    func testCancelFirst()throws{try run("CancelFirst")}
    func testCancelRefill()throws{try run("CancelRefill")}
    private func run(_ mode:String)throws{
        let total=mode=="FullSmall" ? 262281:8388745
        let server=B06PacedServer(mode,total)
        defer{server.close()}
        let url=try server.start()
        let config=URLSessionConfiguration.ephemeral
        config.urlCache=nil
        var stream:HTTPStream?=HTTPStream(url:url,headers:[:],configuration:config)
        weak var weakStream=stream
        let transport=try XCTUnwrap(HTTPTransport(stream:try XCTUnwrap(stream)))
        let receipt=B06PacedReceipt()
        let worker=DispatchQueue(label:"b06.paced.reader",qos:.userInitiated)
        let done=DispatchSemaphore(value:0)
        let cancelling=mode.hasPrefix("Cancel")
        worker.async{[s=stream!] in
            var warm=Data()
            if mode=="CancelRefill" {
                var buf=[UInt8](repeating:0,count:32768)
                let n=buf.withUnsafeMutableBufferPointer{s.read(into:$0.baseAddress!,count:$0.count)}
                warm=Data(buf.prefix(max(0,n)))
                _=s.seek(offset:2097152,whence:0)
            }
            var buf=[UInt8](repeating:0,count:32768)
            let ctx=transport.context!
            let n=buf.withUnsafeMutableBufferPointer{avio_read(ctx,$0.baseAddress!,Int32($0.count))}
            let readNS=DispatchTime.now().uptimeNanoseconds
            let error=ctx.pointee.error
            let data=Data(buf.prefix(max(0,Int(n))))
            let snap=s.b06Snapshot(),reports=s.b06FetchReports(),pending=s.b06PendingCount()
            transport.close();transport.close()
            receipt.store(["read":n,"avioError":error,"sha256":SHA256.hash(data:data).map{String(format:"%02x",Int($0))}.joined(),
                "warmBytes":warm.count,"warmSHA256":SHA256.hash(data:warm).map{String(format:"%02x",Int($0))}.joined(),
                "readNS":readNS,"snapshot":snap,"reports":reports,"pending":pending,"contextNil":transport.context==nil])
        }
        worker.async{done.signal()}
        var prefix:Int64=0,cancelNS:UInt64=0
        var held=false
        if cancelling {
            held=server.held.wait(timeout:.now()+10) == .success
            let deadline=DispatchTime.now().uptimeNanoseconds+5_000_000_000
            while DispatchTime.now().uptimeNanoseconds<deadline {
                prefix=stream?.b06ActiveAccepted() ?? 0
                if prefix>=65536{break}
                Thread.sleep(forTimeInterval:0.005)
            }
            cancelNS=DispatchTime.now().uptimeNanoseconds
            stream?.b06CancelSession()
        }
        let joined=done.wait(timeout:.now()+(cancelling ? 8:25)) == .success
        if !joined {stream?.b06CancelSession();server.close();_ = done.wait(timeout:.now()+10)}
        let result=receipt.snapshot()
        // Snapshot server before local teardown. Observe peer close independently.
        let until=DispatchTime.now().uptimeNanoseconds+1_000_000_000
        if cancelling || mode=="Oversize" || mode=="UnknownLarge" {
            while DispatchTime.now().uptimeNanoseconds<until {
                let last=server.snapshot().last
                if last?["peerEndNS"] != nil || last?["sendErrorNS"] != nil{break}
                Thread.sleep(forTimeInterval:0.01)
            }
        }
        let requests=server.snapshot()
        stream=nil
        let payload:[String:Any]=["schema":"B06PacedReceive.v1","scenario":mode,"pid":Int(getpid()),
            "total":total,"held":held,"prefix":prefix,"cancelNS":cancelNS,"joined":joined,
            "result":result,"requests":requests,"released":weakStream==nil]
        let data=try JSONSerialization.data(withJSONObject:payload,options:[.sortedKeys])
        let a=XCTAttachment(data:data,uniformTypeIdentifier:"public.json");a.name="B06PacedReceive";a.lifetime = .keepAlways;add(a)
    }
}
#endif
