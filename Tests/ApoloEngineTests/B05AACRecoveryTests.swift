#if B05_AAC_RECOVERY_TEST
import Foundation
import CoreMedia
import CryptoKit
import XCTest
@testable import ApoloEngine

final class B05AACRecoveryTests: XCTestCase {
    func testHistoryFlush() throws { try run("HistoryFlush") }
    func testFatalFlush() throws { try run("FatalFlush") }
    func testHistoryFresh() throws { try run("HistoryFresh") }
    func testFatalFresh() throws { try run("FatalFresh") }
    private func hash(_ data: Data) -> String {
        SHA256.hash(data:data).map { String(format:"%02x",Int($0)) }.joined()
    }
    private func capture(_ d: AudioDecoder, _ mode: String) -> [String: Any] {
        B05PacketSeam.shared.configure(mode)
        var frames=0, terminal="limit", errorText=""
        var buffers:[[String:Any]]=[]
        var pcm=Data()
        do {
            for _ in 0..<1000 {
                guard let b=try d.readNextBuffer() else { terminal="eof"; break }
                let n=CMSampleBufferGetNumSamples(b)
                let block=try XCTUnwrap(CMSampleBufferGetDataBuffer(b))
                let length=CMBlockBufferGetDataLength(block)
                var data=Data(count:length)
                let status=data.withUnsafeMutableBytes { ptr in
                    CMBlockBufferCopyDataBytes(block,atOffset:0,dataLength:length,destination:ptr.baseAddress!)
                }
                XCTAssertEqual(status,noErr)
                pcm.append(data); frames+=n
                let pts=CMSampleBufferGetPresentationTimeStamp(b)
                buffers.append(["frames":n,"ptsValue":pts.value,"ptsScale":pts.timescale,"bytes":length,"sha256":hash(data)])
            }
        } catch { terminal="throw"; errorText=String(describing:error) }
        let before=B05PacketSeam.shared.snapshot().count
        var repeatTerminal="buffer", repeatError=""
        do { if try d.readNextBuffer() == nil { repeatTerminal="eof" } }
        catch { repeatTerminal="throw"; repeatError=String(describing:error) }
        return ["terminal":terminal,"error":errorText,"frames":frames,"buffers":buffers,"pcmSHA256":hash(pcm),
            "repeatTerminal":repeatTerminal,"repeatError":repeatError,"repeatDelta":B05PacketSeam.shared.snapshot().count-before,
            "events":B05PacketSeam.shared.snapshot()]
    }
    private func configured() -> AudioDecoder {
        let d=AudioDecoder(); d.limiterEnabled=false; d.processingSettings = .flat; return d
    }
    private func run(_ mode: String) throws {
        let data=try XCTUnwrap(Data(base64Encoded:B05PressureFixtures.AAC))
        let url=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+".m4a")
        try data.write(to:url)
        defer { try? FileManager.default.removeItem(at:url) }
        let d=configured()
        defer { d.close() }
        try d.open(url:url,httpHeaders:[:])
        var phases:[String:[String:Any]]=[:]
        var prefixReady = -1
        if mode.hasPrefix("Fatal") {
            phases["prefix"]=capture(d,"SendFatalOnce")
        } else {
            B05PacketSeam.shared.configure("Control")
            prefixReady=try d.b05HistoryPrefix()
            phases["prefix"]=["events":B05PacketSeam.shared.snapshot()]
        }
        d.b05RecreateOnSeek=mode.hasSuffix("Fresh")
        try d.seek(to:0.5)
        phases["actual"]=capture(d,"Control")
        let ref=configured()
        defer { ref.close() }
        try ref.open(url:url,httpHeaders:[:])
        try ref.seek(to:0.5)
        phases["reference"]=capture(ref,"Control")
        let payload:[String:Any]=["schema":"B05AACRecoveryTrace.v1","mode":mode,"pid":Int(getpid()),
            "fixtureSHA256":hash(data),"prefixReady":prefixReady,"phases":phases]
        let json=try JSONSerialization.data(withJSONObject:payload,options:[.sortedKeys])
        let a=XCTAttachment(data:json,uniformTypeIdentifier:"public.json");a.name="B05AACRecoveryTrace";a.lifetime = .keepAlways;add(a)
    }
}
#endif
