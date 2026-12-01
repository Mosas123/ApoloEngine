#if B05_PRESSURE_TEST
import Foundation
import CoreMedia
import CryptoKit
import XCTest
@testable import ApoloEngine

final class B05CodecPressureTests: XCTestCase {
    func testAACControl() throws { try run("AAC", "Control") }
    func testAACPressure() throws { try run("AAC", "Pressure") }
    func testAACSeek() throws { try run("AAC", "Seek") }
    func testAACReopen() throws { try run("AAC", "Reopen") }
    func testOpusControl() throws { try run("Opus", "Control") }
    func testOpusPressure() throws { try run("Opus", "Pressure") }
    func testOpusSeek() throws { try run("Opus", "Seek") }
    func testOpusReopen() throws { try run("Opus", "Reopen") }
    func testWMA2Control() throws { try run("WMA2", "Control") }
    func testWMA2Pressure() throws { try run("WMA2", "Pressure") }
    func testWMA2Seek() throws { try run("WMA2", "Seek") }
    func testWMA2Reopen() throws { try run("WMA2", "Reopen") }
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
    private func run(_ codec: String, _ mode: String) throws {
        let ext=codec=="AAC" ? "m4a" : (codec=="Opus" ? "opus":"wma")
        let encoded=codec=="AAC" ? B05PressureFixtures.AAC : (codec=="Opus" ? B05PressureFixtures.Opus:B05PressureFixtures.WMA2)
        let data=try XCTUnwrap(Data(base64Encoded:encoded))
        let url=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+"."+ext)
        try data.write(to:url)
        defer { try? FileManager.default.removeItem(at:url) }
        let d=configured()
        defer { d.close() }
        try d.open(url:url,httpHeaders:[:])
        var phases:[String:[String:Any]]=[:]
        var transitionError=""
        if mode=="Control" || mode=="Pressure" {
            phases["actual"]=capture(d,mode)
        } else if mode=="Seek" {
            phases["fault"]=capture(d,"SendFatalOnce")
            do {
                try d.seek(to:0.5)
                phases["actual"]=capture(d,"Control")
                let ref=configured()
                defer { ref.close() }
                try ref.open(url:url,httpHeaders:[:])
                try ref.seek(to:0.5)
                phases["reference"]=capture(ref,"Control")
            } catch { transitionError=String(describing:error) }
        } else {
            phases["fault"]=capture(d,"FlushFatal")
            d.close()
            do {
                try d.open(url:url,httpHeaders:[:])
                phases["actual"]=capture(d,"Control")
            } catch { transitionError=String(describing:error) }
        }
        let payload:[String:Any]=["schema":"B05CodecPressureTrace.v1","codec":codec,"mode":mode,"pid":Int(getpid()),
            "fixtureSHA256":hash(data),"phases":phases,"transitionError":transitionError]
        let json=try JSONSerialization.data(withJSONObject:payload,options:[.sortedKeys])
        let a=XCTAttachment(data:json,uniformTypeIdentifier:"public.json");a.name="B05CodecPressureTrace";a.lifetime = .keepAlways;add(a)
    }
}
#endif
