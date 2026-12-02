import AudioToolbox
import CoreMedia
import CryptoKit
import Foundation
import XCTest
@testable import ApoloEngine

// Compare sequential PCM of the same engine/input with seeks. This is not
// an independent acoustic oracle; skip the first buffer for the history
// comparison because the intentional seek ramp changes its samples.
final class B10PCMTailAuditTests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["APOLO_G0_B10_PCM_TAIL"] == "1")
    }
    func testStereoEC3() throws { try audit("Audio_ID_2ch_128kbps_ddp","ec3") }
    func testStereoMP4() throws { try audit("Audio_ID_2ch_128kbps_ddp","mp4") }
    func testStereoTS() throws { try audit("Audio_ID_2ch_128kbps_ddp","ts") }
    func testSurroundEC3() throws { try audit("Audio_ID_6ch_256kbps_ddp","ec3") }
    func testSurroundMP4() throws { try audit("Audio_ID_6ch_256kbps_ddp","mp4") }
    func testSurroundTS() throws { try audit("Audio_ID_6ch_256kbps_ddp","ts") }

    private struct Row {
        let tick: Int64
        let frames: Int
        let hash: String
    }
    private func row(_ sample: CMSampleBuffer) throws -> Row {
        let fmt=try XCTUnwrap(CMSampleBufferGetFormatDescription(sample))
        let asbd=try XCTUnwrap(CMAudioFormatDescriptionGetStreamBasicDescription(fmt)).pointee
        guard asbd.mFormatID==kAudioFormatLinearPCM,asbd.mSampleRate==48000 else {throw ApoloError.unsupportedFormat}
        let pts=CMSampleBufferGetPresentationTimeStamp(sample)
        guard pts.isNumeric else {throw ApoloError.unsupportedFormat}
        let tick=CMTimeConvertScale(pts,timescale:48000,method:.default)
        guard CMTimeCompare(pts,tick)==0 else {throw ApoloError.unsupportedFormat}
        let block=try XCTUnwrap(CMSampleBufferGetDataBuffer(sample))
        let size=CMBlockBufferGetDataLength(block)
        let n=CMSampleBufferGetNumSamples(sample)
        guard size>0,n>0,size==n*Int(asbd.mChannelsPerFrame)*4 else {throw ApoloError.unsupportedFormat}
        var data=Data(count:size)
        let code=data.withUnsafeMutableBytes { raw in
            CMBlockBufferCopyDataBytes(block,atOffset:0,dataLength:size,destination:raw.baseAddress!)
        }
        guard code==kCMBlockBufferNoErr else {throw ApoloError.unsupportedFormat}
        return Row(tick:tick.value,frames:n,hash:SHA256.hash(data:data).map{String(format:"%02x",$0)}.joined())
    }
    private func decoder(_ url:URL) throws -> AudioDecoder {
        let d=AudioDecoder()
        d.limiterEnabled=false
        try d.open(url:url,httpHeaders:[:])
        return d
    }
    private func audit(_ name:String,_ ext:String) throws {
        let url=try XCTUnwrap(Bundle.module.url(forResource:name,withExtension:ext,subdirectory:"Fixtures/G0Dolby"))
        let linear=try decoder(url)
        defer {linear.close()}
        var ref:[Row]=[]
        var linearEOF=false
        while ref.count<2048 {
            guard let sample=try linear.readNextBuffer() else {linearEOF=true;break}
            ref.append(try row(sample))
        }
        XCTAssertTrue(linearEOF)
        let origin=try XCTUnwrap(ref.first).tick
        let end=try XCTUnwrap(ref.last)
        let continuous=zip(ref,ref.dropFirst()).allSatisfy { pair in pair.0.tick+Int64(pair.0.frames)==pair.1.tick }
        XCTAssertTrue(continuous)
        let target=Double(origin)/48000+31.80
        let expected=ref.filter {Double($0.tick)/48000>=target}
        XCTAssertFalse(expected.isEmpty)
        print("G0_B10_PCM_REF name=\(name) ext=\(ext) count=\(ref.count) frames=\(ref.reduce(0){$0+$1.frames}) first=\(origin) last=\(end.tick) tailCount=\(expected.count) tailFirst=\(expected.first?.tick ?? -1) eof=\(linearEOF) continuous=\(continuous)")
        for phase in ["reused","warm","cold"] {
            let d=try decoder(url)
            defer {d.close()}
            var rows:[Row]=[]
            var eof=false,error="none"
            do {
                if phase != "cold" { _=try XCTUnwrap(d.readNextBuffer()) }
                if phase=="reused" {
                    for t in [8.777,0.517,0] {
                        try d.seek(to:Double(origin)/48000+t)
                        for _ in 0..<16 { if try d.readNextBuffer()==nil {break} }
                    }
                }
                try d.seek(to:target)
                while rows.count<32 {
                    guard let sample=try d.readNextBuffer() else {eof=true;break}
                    rows.append(try row(sample))
                }
            } catch let caught {error=String(describing:caught).replacingOccurrences(of:" ",with:"_")}
            var timing=0,pcm=0,postFirst=0,postFirstCompared=0
            for (i,pair) in zip(rows,expected).enumerated() {
                let (a,b)=pair
                if a.tick==b.tick && a.frames==b.frames { timing+=1 }
                if a.hash==b.hash {pcm+=1}
                if i>0 {postFirstCompared+=1;if a.tick==b.tick && a.frames==b.frames && a.hash==b.hash {postFirst+=1}}
                print("G0_B10_PCM_DETAIL name=\(name) ext=\(ext) phase=\(phase) index=\(i) actualTick=\(a.tick) expectedTick=\(b.tick) frames=\(a.frames) actualHash=\(a.hash) expectedHash=\(b.hash)")
            }
            let timeOK=error=="none" && eof && rows.count==expected.count && timing==expected.count
            print("G0_B10_PCM_TAIL name=\(name) ext=\(ext) phase=\(phase) expected=\(expected.count) count=\(rows.count) frames=\(rows.reduce(0){$0+$1.frames}) first=\(rows.first?.tick ?? -1) last=\(rows.last?.tick ?? -1) time=\(timing) pcm=\(pcm) postFirst=\(postFirst) postFirstCompared=\(postFirstCompared) eof=\(eof) error=\(error) timeOK=\(timeOK)")
        }
    }
}
