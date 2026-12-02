#if B06_SPOOL_BUDGET_TEST
import Foundation
import Network
import XCTest
import CryptoKit
import AetherLibavformat
@testable import ApoloEngine

private final class B06BudgetServer: @unchecked Sendable {
    let queue=DispatchQueue(label:"b06.paced.server")
    let ready=DispatchSemaphore(value:0)
    let held=DispatchSemaphore(value:0)
    let mode:String
    let total:Int
    let seed:Int
    private let lock=NSLock()
    private var rows:[[String:Int64]]=[]
    private var connections:[NWConnection]=[]
    private var listener:NWListener?
    private var stopped=false
    init(_ mode:String,_ total:Int,_ seed:Int){self.mode=mode;self.total=total;self.seed=seed}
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
        let data=Data((offset..<stop).map{Self.byte($0) ^ UInt8(seed)})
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
private final class B06BudgetReceipt:@unchecked Sendable {
    private let lock=NSLock()
    private var value:[String:Any]=[:]
    func store(_ v:[String:Any]){lock.lock();value=v;lock.unlock()}
    func snapshot()->[String:Any]{lock.lock();defer{lock.unlock()};return value}
}


private final class B06BudgetTrial {
    let server:B06BudgetServer
    private var stream:HTTPStream?
    private weak var weakStream:HTTPStream?
    private let transport:HTTPTransport
    private let receipt=B06BudgetReceipt()
    private let returned=DispatchSemaphore(value:0)
    private let closeGate=DispatchSemaphore(value:0)
    private let done=DispatchSemaphore(value:0)
    private var closed=false
    private var observed=false
    let seed:Int
    let total:Int
    init(directory:URL,budget:B06SpoolBudget,seed:Int,hold:Bool=false,fault:Bool=false)throws {
        self.seed=seed;total=8388745
        server=B06BudgetServer(hold ? "CancelDisk":"LargeKnown",8388745,seed)
        let url=try server.start(),config=URLSessionConfiguration.ephemeral
        config.urlCache=nil
        let s=HTTPStream(url:url,headers:[:],configuration:config,b06SpoolDirectory:directory,b06Budget:budget,b06Fault:fault)
        stream=s;weakStream=s;transport=try XCTUnwrap(HTTPTransport(stream:s))
    }
    func start(){
        let s=stream!,t=transport,r=receipt,ready=returned,gate=closeGate,finished=done
        let total=self.total
        let worker=DispatchQueue(label:"b06.budget.worker",qos:.userInitiated)
        worker.async{
            var bytes=[UInt8](repeating:0,count:32768)
            let ctx=t.context!
            let code=bytes.withUnsafeMutableBufferPointer{avio_read(ctx,$0.baseAddress!,Int32($0.count))}
            let readNS=DispatchTime.now().uptimeNanoseconds
            let error=ctx.pointee.error
            var rows:[[String:Any]]=[["offset":0,"read":code,"sha256":Self.hash(Data(bytes.prefix(max(0,Int(code)))))]]
            if code>0 {
                for offset in [total-16384,0,total] {
                    let seek=s.seek(offset:Int64(offset),whence:0)
                    let n=bytes.withUnsafeMutableBufferPointer{s.read(into:$0.baseAddress!,count:$0.count)}
                    rows.append(["offset":offset,"seek":seek,"read":n,"sha256":Self.hash(Data(bytes.prefix(max(0,n))))])
                }
            }
            r.store(["rows":rows,"code":code,"error":error,"readNS":readNS,"reports":s.b06FetchReports(),
                "pending":s.b06PendingCount(),"snapshot":s.b06Snapshot()])
            ready.signal()
            _=gate.wait(timeout:.now()+60)
            t.close();t.close()
        }
        worker.async{finished.signal()}
    }
    private static func hash(_ data:Data)->String{SHA256.hash(data:data).map{String(format:"%02x",Int($0))}.joined()}
    func waitRead(_ seconds:Double=25)->Bool{
        if !observed{observed=returned.wait(timeout:.now()+seconds) == .success}
        return observed
    }
    func waitPrefix()->Int64{
        guard server.held.wait(timeout:.now()+10) == .success else{return -1}
        let until=DispatchTime.now().uptimeNanoseconds+5_000_000_000
        while DispatchTime.now().uptimeNanoseconds<until{
            let n=stream?.b06ActiveAccepted() ?? 0
            if n>=65536{return n}
            Thread.sleep(forTimeInterval:0.005)
        }
        return -1
    }
    func cancel()->UInt64{let ns=DispatchTime.now().uptimeNanoseconds;stream?.b06CancelSession();return ns}
    func snapshot()->[String:Any]{receipt.snapshot()}
    func close()->[String:Any]{
        if !closed {
            if !observed{_ = cancel()}
            closeGate.signal()
            closed=done.wait(timeout:.now()+10) == .success
            stream=nil
        }
        return ["joined":closed,"released":weakStream==nil,"contextNil":closed && transport.context==nil]
    }
    deinit{if !closed{_ = cancel();closeGate.signal()};server.close()}
}
final class B06SpoolBudgetTests:XCTestCase{
    func testBudgetReuse()throws{try run("BudgetReuse")}
    func testParallelCancel()throws{try run("ParallelCancel")}
    func testPartialWrite()throws{try run("PartialWrite")}
    private func run(_ mode:String)throws{
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent("b06-budget-"+UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:false)
        defer{try? FileManager.default.removeItem(at:directory)}
        let budget=B06SpoolBudget(limit:12*1048576)
        var stages:[[String:Any]]=[],trials:[B06BudgetTrial]=[]
        defer{for trial in trials{_ = trial.close()}}
        func launch(_ seed:Int,hold:Bool=false,fault:Bool=false)throws->B06BudgetTrial{
            let t=try B06BudgetTrial(directory:directory,budget:budget,seed:seed,hold:hold,fault:fault)
            trials.append(t);t.start();return t
        }
        func stage(_ name:String)throws{
            let files=try FileManager.default.contentsOfDirectory(at:directory,includingPropertiesForKeys:[.fileSizeKey])
            stages.append(["name":name,"budget":budget.snapshot(),"files":try files.map{try $0.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? -1}.sorted()])
        }
        var records:[[String:Any]]=[]
        func finish(_ t:B06BudgetTrial,_ name:String,_ cancelNS:UInt64=0,_ prefix:Int64=0){
            let read=t.waitRead(),result=t.snapshot()
            records.append(["name":name,"seed":t.seed,"readObserved":read,"result":result,"cancelNS":cancelNS,"prefix":prefix,
                "close":t.close(),"requests":t.server.snapshot()])
        }
        if mode=="BudgetReuse" {
            let a=try launch(11)
            XCTAssertTrue(a.waitRead());try stage("aRetained")
            let b=try launch(29)
            XCTAssertTrue(b.waitRead());try stage("bRejected")
            finish(b,"quota");try stage("afterB")
            finish(a,"first");try stage("afterA")
            let c=try launch(47)
            XCTAssertTrue(c.waitRead());try stage("cRetained")
            finish(c,"reuse")
        } else if mode=="ParallelCancel" {
            let a=try launch(11,hold:true)
            let prefix=a.waitPrefix();try stage("aHeld")
            let b=try launch(29)
            XCTAssertTrue(b.waitRead());try stage("overlap")
            let ns=a.cancel()
            finish(a,"cancel",ns,prefix);try stage("afterA")
            finish(b,"survivor")
        } else {
            let a=try launch(11,fault:true)
            XCTAssertTrue(a.waitRead());try stage("writeFailed")
            finish(a,"fault")
            let b=try launch(29)
            XCTAssertTrue(b.waitRead());try stage("reuseRetained")
            finish(b,"reuse")
        }
        try stage("final")
        let payload:[String:Any]=["schema":"B06SpoolBudget.v1","scenario":mode,"pid":Int(getpid()),"stages":stages,"records":records]
        let data=try JSONSerialization.data(withJSONObject:payload,options:[.sortedKeys])
        let a=XCTAttachment(data:data,uniformTypeIdentifier:"public.json");a.name="B06SpoolBudget";a.lifetime = .keepAlways;add(a)
    }
}
#endif
