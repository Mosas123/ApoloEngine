import Foundation
import CryptoKit
import XCTest
import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil
@testable import ApoloEngine

// Metadata-only preflight; no avcodec open/send/receive, no production overlay.
final class G0AACDurationPreflightTests: XCTestCase {
    private let cases: [(String, String, Int64)] = [
        ("mono8","m4a",352800), ("stereo8","m4a",352800),
        ("monoTail","m4a",353241), ("stereoTail","m4a",353682),
        ("oddTail","m4a",88337), ("defaultScale","m4a",88337),
        ("aac48","m4a",96017), ("short","m4a",11025),
        ("noEdit","m4a",88337), ("fragmented","m4a",88337),
        ("adts","aac",88337), ("longer","m4a",1323037)
    ]
    private struct Packet {
        let pts: Int64
        let duration: Int64
        let skip: UInt32
        let discard: UInt32
        let pos: Int64
    }
    private struct Meta {
        let name: String
        let rate: Int32
        let profile: Int32
        let channels: Int32
        let asc: Data
        let num: Int32
        let den: Int32
        let start: Int64
        let duration: Int64
        let frames: Int64
    }
    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["APOLO_G0_AAC_DURATION_PREFLIGHT"] == "1")
    }
    func testMetadataAndBoundedTail() throws {
        for (name, ext, expected) in cases { try audit(name, ext, expected) }
    }
    private func open(_ url: URL, probe: Bool) throws -> (UnsafeMutablePointer<AVFormatContext>, Int32) {
        var c: UnsafeMutablePointer<AVFormatContext>?
        guard url.path.withCString({ avformat_open_input(&c, $0, nil, nil) }) >= 0, let ctx = c else {
            avformat_close_input(&c)
            throw ApoloError.unsupportedFormat
        }
        if probe && avformat_find_stream_info(ctx, nil) < 0 {
            avformat_close_input(&c)
            throw ApoloError.unsupportedFormat
        }
        // No av_find_best_stream dependency on decoder discovery for metadata-only arm.
        for i in 0..<Int(ctx.pointee.nb_streams) {
            if let stream = ctx.pointee.streams[i], stream.pointee.codecpar.pointee.codec_type == AVMEDIA_TYPE_AUDIO {
                return (ctx, Int32(i))
            }
        }
        avformat_close_input(&c)
        throw ApoloError.noAudioTrack
    }
    private func close(_ ctx: UnsafeMutablePointer<AVFormatContext>) {
        var c: UnsafeMutablePointer<AVFormatContext>? = ctx
        avformat_close_input(&c)
    }
    private func meta(_ c: UnsafeMutablePointer<AVFormatContext>, _ index: Int32) throws -> Meta {
        let s = try XCTUnwrap(c.pointee.streams[Int(index)]).pointee
        let par = s.codecpar.pointee
        guard par.codec_id == AV_CODEC_ID_AAC else { throw ApoloError.unsupportedFormat }
        var name = "unknown"
        if let p = c.pointee.iformat?.pointee.name { name = String(cString: p) }
        let asc: Data
        if let ptr = par.extradata, par.extradata_size > 0, par.extradata_size <= 64 {
            asc = Data(bytes: ptr, count: Int(par.extradata_size))
        } else { asc = Data() }
        return Meta(name: name, rate: par.sample_rate, profile: par.profile,
                    channels: par.ch_layout.nb_channels, asc: asc,
                    num: s.time_base.num, den: s.time_base.den, start: s.start_time,
                    duration: s.duration, frames: s.nb_frames)
    }
    private func packet(_ p: UnsafeMutablePointer<AVPacket>) -> Packet {
        var n = 0
        var skip: UInt32 = 0, discard: UInt32 = 0
        if let v = av_packet_get_side_data(p, AV_PKT_DATA_SKIP_SAMPLES, &n), n >= 10 {
            for i in 0..<4 {
                skip |= UInt32(v[i]) << (i*8)
                discard |= UInt32(v[i+4]) << (i*8)
            }
        }
        return Packet(pts:p.pointee.pts,duration:p.pointee.duration,skip:skip,discard:discard,pos:p.pointee.pos)
    }
    // Counts actual av_read_frame calls, including non-audio packets.
    private func read(_ c: UnsafeMutablePointer<AVFormatContext>, _ index: Int32,
                      _ p: UnsafeMutablePointer<AVPacket>, _ calls: inout Int, _ cap: Int) -> (Int32, Packet?) {
        while calls < cap {
            calls += 1
            let code = av_read_frame(c,p)
            if code < 0 { return (code,nil) }
            let result = p.pointee.stream_index == index ? packet(p) : nil
            av_packet_unref(p)
            if let result { return (0,result) }
        }
        return (-22,nil)
    }
    private func sampleTicks(_ ticks: Int64, _ m: Meta) -> Int64? {
        guard ticks != Int64.min, m.num > 0, m.den > 0, m.rate > 0 else { return nil }
        let (x,o1) = ticks.multipliedReportingOverflow(by:Int64(m.num))
        let (y,o2) = x.multipliedReportingOverflow(by:Int64(m.rate))
        guard !o1,!o2,y % Int64(m.den) == 0 else {return nil}
        return y/Int64(m.den)
    }
    // Narrow ASC subset: AAC-LC, explicit table frequency, mono/stereo,
    // 1024-frame GASpecificConfig, no dependencies/extensions except
    // the standard sync extension explicitly signalling SBR absent.
    private func lcASC(_ data: Data, rate: Int32, channels: Int32) -> Bool {
        let bytes = Array(data)
        var at = 0
        func bits(_ n: Int) -> Int? {
            guard at + n <= bytes.count * 8 else { return nil }
            var v = 0
            for _ in 0..<n {
                v = (v << 1) | Int((bytes[at / 8] >> (7 - at % 8)) & 1)
                at += 1
            }
            return v
        }
        guard bits(5) == 2, let freq = bits(4),
              freq == (rate == 44100 ? 4 : rate == 48000 ? 3 : -1),
              channels == 1 || channels == 2, bits(4) == Int(channels),
              bits(1) == 0, bits(1) == 0, bits(1) == 0 else { return false }
        if at == bytes.count * 8 { return true }
        guard bits(11) == 0x2b7, bits(5) == 5, bits(1) == 0 else { return false }
        guard bytes.count * 8 - at < 8 else { return false }
        while at < bytes.count * 8 { if bits(1) != 0 { return false } }
        return true
    }

    func testASCGuard() {
        XCTAssertTrue(lcASC(Data([0x12,0x10]),rate:44100,channels:2))
        XCTAssertTrue(lcASC(Data([0x12,0x08]),rate:44100,channels:1))
        XCTAssertTrue(lcASC(Data([0x11,0x90]),rate:48000,channels:2))
        XCTAssertTrue(lcASC(Data([0x12,0x10,0x56,0xe5,0x00]),rate:44100,channels:2))
        let invalid: [[UInt8]] = [[0x12],[0x2a,0x10],[0x12,0x14],[0x12,0x12],[0x12,0x11],[0x12,0x10,0x56,0xe5,0x80],[0x12,0x10,0],[0x12,0x00]]
        for bytes in invalid {
            XCTAssertFalse(lcASC(Data(bytes),rate:44100,channels:2))
        }
        XCTAssertFalse(lcASC(Data([0x12,0x10]),rate:48000,channels:2))
        XCTAssertFalse(lcASC(Data([0x12,0x10]),rate:44100,channels:1))
        print("G0_AAC_ASC vectors=14")
    }

    private func audit(_ name: String, _ ext: String, _ sourceFrames: Int64) throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource:name,withExtension:ext,subdirectory:"Fixtures/G0AACDuration"))
        let (c,idx) = try open(url,probe:false)
        defer { close(c) }
        let m = try meta(c,idx)
        let ascOK = lcASC(m.asc,rate:m.rate,channels:m.channels)
        let fileHash = SHA256.hash(data:try Data(contentsOf:url)).map{String(format:"%02x",$0)}.joined()
        let ascHex = m.asc.map{String(format:"%02x",$0)}.joined()
        var storage = av_packet_alloc()
        defer { av_packet_free(&storage) }
        let p = try XCTUnwrap(storage)
        var calls = 0
        let (_,first) = read(c,idx,p,&calls,4)
        var seekCode: Int32 = -22
        var tail: Packet? = nil
        var eof = false
        let (end,overflow) = m.start.addingReportingOverflow(m.duration)
        if !overflow,m.start != Int64.min,m.duration > 0,end > m.start,m.frames > 0,
           m.name.split(separator:",").contains("mov") {
            seekCode = avformat_seek_file(c,idx,Int64.min,end-1,Int64.max,AVSEEK_FLAG_BACKWARD)
            if seekCode >= 0 {
                while calls < 16 {
                    let (code,next) = read(c,idx,p,&calls,16)
                    if let next { tail = next } else { eof = code == -541478725;break }
                }
            }
        }
        // A narrowly scoped consistency candidate, not a universal duration oracle.
        // Require AAC LC, sample-aligned timebase, explicit initial skip, positive
        // table count and actual terminal packet verified within bounded reads.
        var candidate: Int64? = nil
        if m.name.split(separator:",").contains("mov"),ascOK,(m.profile == 1 || m.profile == -99),
           (m.rate == 44100 || m.rate == 48000),m.start == 0,
           m.frames > 1, m.frames <= 1_000_000, eof,
           let f = first,let t = tail,
           let fpts=sampleTicks(f.pts,m),let fd=sampleTicks(f.duration,m),
           let tpts=sampleTicks(t.pts,m),let td=sampleTicks(t.duration,m),
           let d=sampleTicks(m.duration,m),d > 0,
           f.skip > 0, fpts == -Int64(f.skip), fd == 1024,
           f.discard == 0,t.skip == 0,t.discard == 0,
           td > 0,td <= 1024,tpts >= 0,tpts <= d,td == d-tpts,
           m.frames*1024-Int64(f.skip)-(1024-td) == d {
            candidate = d
        }
        // Separate reference arm, full demux only (no PCM decode). Never fed into candidate.
        let (r,ri) = try open(url,probe:true)
        defer { close(r) }
        let rm = try meta(r,ri)
        var rcalls = 0,count = 0
        var rf:Packet? = nil,rl:Packet? = nil
        var continuous = true
        var referenceEOF = false
        while rcalls < 10000 {
            let (code,next)=read(r,ri,p,&rcalls,10000)
            guard let next else {referenceEOF=code == -541478725;break}
            if rf == nil {rf=next}
            if let last=rl {
                let (lastEnd,o)=last.pts.addingReportingOverflow(last.duration)
                if o || lastEnd != next.pts {continuous=false}
            }
            rl=next;count+=1
        }
        let refFirst=try XCTUnwrap(rf),refLast=try XCTUnwrap(rl)
        let (rend,ro)=refLast.pts.addingReportingOverflow(refLast.duration)
        let refEnd=ro ? nil:sampleTicks(rend,rm)
        let refStart=sampleTicks(refFirst.pts,rm).map{$0+Int64(refFirst.skip)}
        let refDuration: Int64? = {
            guard let a=refStart,let b=refEnd else{return nil}
            let (d,o)=b.subtractingReportingOverflow(a)
            return o ? nil:d
        }()
        let terminalMatch=tail.map{$0.pts == refLast.pts && $0.duration == refLast.duration && $0.pos == refLast.pos} ?? false
        let candidateRefMatch=candidate != nil && candidate == refDuration
        let sourceMatch=candidate == sourceFrames
        func val(_ x:Int64?) -> String { x.map{String($0)} ?? "none" }
        print("G0_AAC_PREFLIGHT sha256=\(fileHash) asc=\(ascHex.isEmpty ? "none" : ascHex) ascOK=\(ascOK) channels=\(m.channels) name=\(name) demux=\(m.name) rate=\(m.rate) profile=\(m.profile) tb=\(m.num)/\(m.den) start=\(m.start) duration=\(m.duration) tableCount=\(m.frames) firstPTS=\(val(first?.pts)) skip=\(first?.skip ?? 0) tailPTS=\(val(tail?.pts)) tailDuration=\(val(tail?.duration)) seekCode=\(seekCode) calls=\(calls) eof=\(eof) candidate=\(val(candidate)) refCount=\(count) refCalls=\(rcalls) refEOF=\(referenceEOF) continuous=\(continuous) refDuration=\(val(refDuration)) refLastPTS=\(refLast.pts) refLastDuration=\(refLast.duration) terminalMatch=\(terminalMatch) candidateRefMatch=\(candidateRefMatch) sourceFrames=\(sourceFrames) sourceMatch=\(sourceMatch)")
        if ["noEdit","fragmented","adts"].contains(name) { XCTAssertNil(candidate) }
        XCTAssertLessThanOrEqual(calls,16)
        XCTAssertTrue(referenceEOF)
        XCTAssertGreaterThan(count,0)
        // Record false accepts, do not silently downgrade them to success.
        if candidate != nil {
            XCTAssertTrue(candidateRefMatch && terminalMatch && continuous && count == Int(m.frames), name)
        }
    }
}
