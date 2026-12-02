import AudioToolbox
import CoreMedia
import CryptoKit
import Foundation
import XCTest
import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil
@testable import ApoloEngine

// Real decoder, with the #271 candidate applied only by the diagnostic runner.
// Absolute stream-time seek contract, not a host-relative UI position test.
final class B10JOCSeekAuditTests: XCTestCase {
    private struct Ref {
        let name: String
        let count: Int
        let digest: String
        let dec3: String
    }
    private let refs = [
        Ref(name: "Audio_ID_514ch_448kbps_ddp", count: 1000, digest: "cf06c0a5e655be5d0ad8c9216a311afeae20c2b81da6229cd68a711284acaa34", dec3: "0e00200f00010c"),
        Ref(name: "Audio_ID_6ch_1024kbps_ddp_joc", count: 5933, digest: "626251144b31af379668a1985ef85fccbab1251c2dde0c891a67051ee3679c2d", dec3: "2000200f000110"),
        Ref(name: "Audio_ID_special_6ch_640kbps_ddp_joc", count: 627, digest: "3a27b8533526610795d34200a16c3fdd373f1ce662eda89e3ba1281399eee066", dec3: "1400200f000107")
    ]

    private struct Packet {
        let pts: Int64
        let dts: Int64
        let rawTick: Int64
        let tick90k: Int64
        let digest: Data
        let size: Int
    }
    private struct Source {
        let url: URL
        let packets: [Packet]
        let num: Int32
        let den: Int32
        let ref: Ref
        let ext: String
    }
    private struct Observation {
        let tick: Int64
        let durationOK: Bool
        let cookieOK: Bool
        let digest: Data
        let size: Int
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["APOLO_G0_B10_JOC_SEEK"] == "1")
    }

    func testEC3_514() throws { try audit(refs[0], "ec3") }
    func testEC3_1024() throws { try audit(refs[1], "ec3") }
    func testEC3_special() throws { try audit(refs[2], "ec3") }
    func testMP4_514() throws { try audit(refs[0], "mp4") }
    func testMP4_1024() throws { try audit(refs[1], "mp4") }
    func testMP4_special() throws { try audit(refs[2], "mp4") }
    func testTS_514() throws { try audit(refs[0], "ts") }
    func testTS_1024() throws { try audit(refs[1], "ts") }
    func testTS_special() throws { try audit(refs[2], "ts") }
    func testComposeEC3TS() throws { try compose("ec3", "ts") }
    func testComposeTSMP4() throws { try compose("ts", "mp4") }
    func testComposeMP4EC3() throws { try compose("mp4", "ec3") }


    private func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }

    // Independent oracle: checked integer conversion, only grid-aligned source
    // timestamps accepted. All selected genuine streams should satisfy this.
    private func source90k(_ ticks: Int64, num: Int32, den: Int32) throws -> Int64 {
        let (n, a) = ticks.multipliedReportingOverflow(by: Int64(num))
        let (m, b) = n.multipliedReportingOverflow(by: 90_000)
        guard num > 0, den > 0, !a, !b, m % Int64(den) == 0 else {
            throw ApoloError.unsupportedFormat
        }
        return m / Int64(den)
    }

    private func source(_ ref: Ref, _ ext: String) throws -> Source {
        let url = try XCTUnwrap(Bundle.module.url(forResource: ref.name, withExtension: ext, subdirectory: "Fixtures/G0Dolby"))
        var ctx: UnsafeMutablePointer<AVFormatContext>?
        defer { avformat_close_input(&ctx) }
        guard url.path.withCString({ avformat_open_input(&ctx, $0, nil, nil) }) >= 0,
              let c = ctx, avformat_find_stream_info(c, nil) >= 0 else { throw ApoloError.unsupportedFormat }
        let index = av_find_best_stream(c, AVMEDIA_TYPE_AUDIO, -1, -1, nil, 0)
        guard index >= 0 else { throw ApoloError.noAudioTrack }
        let stream = try XCTUnwrap(c.pointee.streams[Int(index)])
        let tb = stream.pointee.time_base
        var p = av_packet_alloc()
        defer { av_packet_free(&p) }
        let packet = try XCTUnwrap(p)
        var list: [Packet] = []
        var all = SHA256()
        while true {
            let code = av_read_frame(c, packet)
            if code == -541478725 { break }
            guard code >= 0 else { throw ApoloError.readFailed(code: code) }
            defer { av_packet_unref(packet) }
            if packet.pointee.stream_index != index { continue }
            let pts = packet.pointee.pts
            let dts = packet.pointee.dts
            let raw = pts != Int64.min ? pts : dts
            guard raw != Int64.min, packet.pointee.size > 0, let data = packet.pointee.data,
                  list.count < ref.count else { throw ApoloError.unsupportedFormat }
            let size = Int(packet.pointee.size)
            let hash = Data(SHA256.hash(data: Data(bytes: data, count: size)))
            var n = UInt32(size).bigEndian
            withUnsafeBytes(of: &n) { all.update(data: Data($0)) }
            all.update(data: hash)
            let tick = try source90k(raw, num: tb.num, den: tb.den)
            if let previous = list.last { XCTAssertEqual(tick - previous.tick90k, 2880) }
            list.append(Packet(pts: pts, dts: dts, rawTick: raw, tick90k: tick, digest: hash, size: size))
        }
        XCTAssertEqual(list.count, ref.count)
        XCTAssertEqual(hex(Data(all.finalize())), ref.digest)
        guard list.count == ref.count else { throw ApoloError.unsupportedFormat }
        return Source(url: url, packets: list, num: tb.num, den: tb.den, ref: ref, ext: ext)
    }

    private func observation(_ sample: CMSampleBuffer, _ ref: Ref) throws -> Observation {
        let format = try XCTUnwrap(CMSampleBufferGetFormatDescription(sample))
        let asbd = try XCTUnwrap(CMAudioFormatDescriptionGetStreamBasicDescription(format)).pointee
        guard asbd.mFormatID == kAudioFormatEnhancedAC3,
              asbd.mSampleRate == 48000, asbd.mChannelsPerFrame == 6,
              CMSampleBufferGetNumSamples(sample) == 1 else { throw ApoloError.unsupportedFormat }
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        guard pts.isNumeric, pts.timescale == 90_000 else { throw ApoloError.unsupportedFormat }
        let block = try XCTUnwrap(CMSampleBufferGetDataBuffer(sample))
        let n = CMBlockBufferGetDataLength(block)
        guard n > 0 else { throw ApoloError.unsupportedFormat }
        var data = Data(count: n)
        let status = data.withUnsafeMutableBytes { raw in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: n, destination: raw.baseAddress!)
        }
        guard status == kCMBlockBufferNoErr else { throw ApoloError.unsupportedFormat }
        var size = 0
        var cookieOK = false
        if let cookie = CMAudioFormatDescriptionGetMagicCookie(format, sizeOut: &size), size >= 8 {
            let bytes = Data(bytes: cookie, count: size)
            cookieOK = bytes.subdata(in: 4..<8) == Data("dec3".utf8) && hex(Data(bytes.dropFirst(8))) == ref.dec3
        }
        let duration = CMSampleBufferGetDuration(sample)
        return Observation(tick: pts.value, durationOK: CMTimeCompare(duration, CMTime(value: 1536, timescale: 48000)) == 0,
                           cookieOK: cookieOK, digest: Data(SHA256.hash(data: data)), size: n)
    }

    private func decoder(_ source: Source, offset: Double) throws -> AudioDecoder {
        let d = AudioDecoder()
        d.limiterEnabled = false
        d.startOffsetSeconds = offset
        try d.open(url: source.url, httpHeaders: [:])
        return d
    }

    private func matches(_ obs: Observation, _ packet: Packet, _ offset: Int64) -> Bool {
        obs.tick == packet.tick90k + offset && obs.digest == packet.digest &&
        obs.size == packet.size && obs.cookieOK && obs.durationOK
    }

    private func audit(_ ref: Ref, _ ext: String) throws {
        let s = try source(ref, ext)
        let first = s.packets[0].tick90k
        let last = s.packets[s.packets.count - 1].tick90k
        let d = try decoder(s, offset: 2)
        defer { d.close() }
        // Resolve undecided JOC route before exercising seek.
        let warm = try observation(try XCTUnwrap(d.readNextBuffer()), ref)
        XCTAssertTrue(matches(warm, s.packets[0], 180000))
        // Target in 90k ticks is absolute stream time; offsets intentionally
        // vary across commands. Tail drains to EOF before the final restart.
        let scenarios: [(String, Int64, Double, Int64, Bool)] = [
            ("forward", first + 789930, 2, 180000, false),
            ("backward", first + 46530, 0.125, 11250, false),
            ("origin", first, -0.375, -33750, false),
            ("tailEOF", last - 7200, 0.000006, 1, true),
            ("restart", first + 289530, -0.000006, -1, false)
        ]
        for (label, target90k, offset, offset90k, drain) in scenarios {
            d.startOffsetSeconds = offset
            let seconds = Double(target90k) / 90000
            let rate = Double(s.num) / Double(s.den)
            let decoderTarget = Int64(seconds / rate)
            let expected = s.packets.firstIndex { $0.rawTick >= decoderTarget } ?? s.packets.count
            let ideal = s.packets.firstIndex { $0.tick90k >= target90k } ?? s.packets.count
            let n = min(16, s.packets.count - expected)
            var count = 0, exact = 0, payload = 0, time = 0, cookie = 0, duration = 0
            var firstActual: Int64? = nil
            var eof = false
            var failed = false
            do {
                try d.seek(to: seconds)
                while count < n {
                    guard let sample = try d.readNextBuffer() else { eof = true; break }
                    let o = try observation(sample, ref)
                    if firstActual == nil { firstActual = o.tick }
                    let p = s.packets[expected + count]
                    if matches(o, p, offset90k) { exact += 1 }
                    if o.digest == p.digest && o.size == p.size { payload += 1 }
                    if o.tick == p.tick90k + offset90k { time += 1 }
                    if o.cookieOK { cookie += 1 }
                    if o.durationOK { duration += 1 }
                    count += 1
                }
                if drain && !eof { eof = try d.readNextBuffer() == nil }
            } catch {
                failed = true
                print("G0_B10_SEEK_ERROR name=\(ref.name) ext=\(ext) phase=\(label) error=\(String(describing: error))")
            }
            let expectedTick = expected < s.packets.count ? String(s.packets[expected].tick90k + offset90k) : "none"
            let actualTick = firstActual.map { String($0) } ?? "none"
            let ok = !failed && count == n && exact == n && expected == ideal && (!drain || eof)
            print("G0_B10_SEEK name=\(ref.name) ext=\(ext) phase=\(label) origin=\(first) target90k=\(target90k) rawTarget=\(decoderTarget) offset90k=\(offset90k) expectedOrdinal=\(expected) idealOrdinal=\(ideal) expectedTick=\(expectedTick) actualTick=\(actualTick) expectedCount=\(n) count=\(count) exact=\(exact) payload=\(payload) time=\(time) cookie=\(cookie) duration=\(duration) eof=\(eof) error=\(failed) ok=\(ok)")
            XCTAssertTrue(ok, "\(ext) \(ref.name) \(label)")
        }
    }


    // New scope: seek immediately after open, before any route-confirming read.
    // Do not assert an unproven fix. Retain every scenario and its failures.
    func testColdEC3() throws { try cold(refs[0],"ec3") }
    func testColdMP4() throws { try cold(refs[0],"mp4") }
    func testColdTS() throws { try cold(refs[0],"ts") }

    private func cold(_ ref: Ref, _ ext: String) throws {
        let s = try source(ref,ext)
        let first = s.packets[0].tick90k
        let last = s.packets[s.packets.count-1].tick90k
        for (phase,target,drain) in [("origin",first,false),("forward",first+789930,false),("tail",last-7200,true)] {
            let d = try decoder(s,offset:0)
            defer { d.close() }
            let seconds = Double(target)/90000
            let raw = Int64(seconds/(Double(s.num)/Double(s.den)))
            let expected = s.packets.firstIndex { $0.rawTick >= raw } ?? s.packets.count
            let ideal = s.packets.firstIndex { $0.tick90k >= target } ?? s.packets.count
            let n = min(6,s.packets.count-expected)
            var count=0, payload=0, time=0, exact=0
            var eof=false, error="none", actual="none", formatID="none"
            do {
                try d.seek(to:seconds)
                while count<n {
                    guard let sample=try d.readNextBuffer() else { eof=true;break }
                    if let fmt=CMSampleBufferGetFormatDescription(sample),
                       let asbd=CMAudioFormatDescriptionGetStreamBasicDescription(fmt) {
                        formatID=String(asbd.pointee.mFormatID)
                    }
                    let o=try observation(sample,ref)
                    if count==0 {actual=String(o.tick)}
                    let p=s.packets[expected+count]
                    if o.digest==p.digest && o.size==p.size {payload+=1}
                    if o.tick==p.tick90k {time+=1}
                    if matches(o,p,0) {exact+=1}
                    count+=1
                }
                if drain && !eof {eof=try d.readNextBuffer()==nil}
            } catch let caught {error=String(describing:caught).replacingOccurrences(of:" ",with:"_")}
            let ok=error=="none" && expected==ideal && count==n && exact==n && (!drain || eof)
            print("G0_B10_COLD ext=\(ext) phase=\(phase) expectedOrdinal=\(expected) idealOrdinal=\(ideal) expectedCount=\(n) count=\(count) payload=\(payload) time=\(time) exact=\(exact) first=\(actual) formatID=\(formatID) eof=\(eof) error=\(error) ok=\(ok)")
        }
    }

    private func compose(_ extA: String, _ extB: String) throws {
        let a = try source(refs[0], extA)
        let b = try source(refs[2], extB)
        let da = try decoder(a, offset: 0.125)
        defer { da.close() }
        var count = 0, exact = 0
        var last: Int64? = nil
        while let sample = try da.readNextBuffer() {
            guard count < a.packets.count else { throw ApoloError.unsupportedFormat }
            let o = try observation(sample, a.ref)
            if matches(o, a.packets[count], 11250) { exact += 1 }
            last = o.tick
            count += 1
        }
        let end = try XCTUnwrap(last) + 2880
        let offsetTicks = end - b.packets[0].tick90k
        // Simulate explicit offset composition at decoder boundary, not host gapless.
        let db = try decoder(b, offset: Double(offsetTicks) / 90000)
        defer { db.close() }
        var second = 0, secondExact = 0
        var nextFirst: Int64? = nil
        while second < 32, let sample = try db.readNextBuffer() {
            let o = try observation(sample, b.ref)
            if nextFirst == nil { nextFirst = o.tick }
            if matches(o, b.packets[second], offsetTicks) { secondExact += 1 }
            second += 1
        }
        let gap = try XCTUnwrap(nextFirst) - end
        let ok = count == a.packets.count && exact == count && second == 32 && secondExact == 32 && gap == 0
        print("G0_B10_COMPOSE from=\(extA) to=\(extB) sourceOrigin=\(a.packets[0].tick90k) nextOrigin=\(b.packets[0].tick90k) end=\(end) offset90k=\(offsetTicks) nextFirst=\(try XCTUnwrap(nextFirst)) gapTicks=\(gap) firstCount=\(count) firstExact=\(exact) nextCount=\(second) nextExact=\(secondExact) ok=\(ok)")
        XCTAssertTrue(ok)
    }
}
