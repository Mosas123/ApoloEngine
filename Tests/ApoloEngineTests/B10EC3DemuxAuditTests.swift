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
final class B10EC3DemuxAuditTests: XCTestCase {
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
        let pos: Int64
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
        try XCTSkipUnless(ProcessInfo.processInfo.environment["APOLO_G0_B10_EC3_DEMUX"] == "1")
    }

    func testEC3_514() throws { try audit(refs[0]) }
    func testEC3_1024() throws { try audit(refs[1]) }
    func testEC3_special() throws { try audit(refs[2]) }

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
            list.append(Packet(pos: packet.pointee.pos, pts: pts, dts: dts, rawTick: raw, tick90k: tick, digest: hash, size: size))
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

    private struct Scenario {
        let label: String
        let target: Int64
        let offset: Double
        let offsetTick: Int64
        let drain: Bool
    }

    private func openDemux(_ s: Source) throws -> (UnsafeMutablePointer<AVFormatContext>, Int32) {
        var context: UnsafeMutablePointer<AVFormatContext>?
        guard s.url.path.withCString({ avformat_open_input(&context, $0, nil, nil) }) >= 0,
              let c = context, avformat_find_stream_info(c, nil) >= 0 else {
            avformat_close_input(&context)
            throw ApoloError.unsupportedFormat
        }
        let index = av_find_best_stream(c, AVMEDIA_TYPE_AUDIO, -1, -1, nil, 0)
        guard index >= 0 else {
            avformat_close_input(&context)
            throw ApoloError.noAudioTrack
        }
        return (c, index)
    }

    private func closeDemux(_ c: UnsafeMutablePointer<AVFormatContext>) {
        var context: UnsafeMutablePointer<AVFormatContext>? = c
        avformat_close_input(&context)
    }

    private func readAudio(_ c: UnsafeMutablePointer<AVFormatContext>, _ index: Int32,
                           _ p: UnsafeMutablePointer<AVPacket>) -> Int32 {
        while true {
            let code = av_read_frame(c, p)
            if code < 0 || p.pointee.stream_index == index { return code }
            av_packet_unref(p)
        }
    }

    private func warm(_ c: UnsafeMutablePointer<AVFormatContext>, _ index: Int32) throws {
        var packet = av_packet_alloc()
        defer { av_packet_free(&packet) }
        let p = try XCTUnwrap(packet)
        guard readAudio(c, index, p) >= 0 else { throw ApoloError.unsupportedFormat }
    }

    // AVIOContext.pos is the underlying buffered read cursor, NOT the
    // logical next byte. AVPacket.pos is independently compared with reference.
    private func cursor(_ c: UnsafeMutablePointer<AVFormatContext>) -> Int64 {
        c.pointee.pb?.pointee.pos ?? -1
    }

    private func identity(_ digest: Data, _ size: Int, in s: Source,
                          lookup: [Data: [Int]]) -> [Int] {
        (lookup[digest] ?? []).filter { s.packets[$0].size == size }
    }

    private func ordinals(_ indices: [Int]) -> String {
        indices.isEmpty ? "none" : indices.map { String($0) }.joined(separator: ",")
    }

    private func runDemux(_ s: Source, _ c: UnsafeMutablePointer<AVFormatContext>, _ index: Int32,
                          _ q: Scenario, arm: String, seek: Bool, flush: Bool,
                          lookup: [Data: [Int]]) throws {
        let seconds = Double(q.target) / 90000
        let rawTarget = Int64(seconds / (Double(s.num) / Double(s.den)))
        let expected = s.packets.firstIndex { $0.rawTick >= rawTarget } ?? s.packets.count
        let n = min(16, s.packets.count - expected)
        let before = cursor(c)
        let seekCode = seek ? avformat_seek_file(c, index, Int64.min, rawTarget, Int64.max, AVSEEK_FLAG_BACKWARD) : 0
        let afterSeek = cursor(c)
        if seekCode >= 0 && flush { avformat_flush(c) }
        let afterFlush = cursor(c)
        var packet = av_packet_alloc()
        defer { av_packet_free(&packet) }
        let p = try XCTUnwrap(packet)
        var target: Int64? = rawTarget
        var rawCount = 0, kept = 0, payload = 0, time = 0, posMatches = 0, unknown = 0
        var exact = 0, duplicates = 0, missingPTS = 0, missingBoth = 0
        var code: Int32 = seekCode
        var eof = false
        if seekCode >= 0 {
            while rawCount < s.packets.count + 32 && (kept < n || q.drain) {
                code = readAudio(c, index, p)
                if code < 0 { eof = code == -541478725; break }
                defer { av_packet_unref(p) }
                let rawOrdinal = rawCount
                rawCount += 1
                let pts = p.pointee.pts, dts = p.pointee.dts
                if pts == Int64.min { missingPTS += 1 }
                if pts == Int64.min && dts == Int64.min { missingBoth += 1 }
                var keep = true
                // Precisely reproduce AudioDecoder's PTS-only seek filter.
                if let t = target, pts != Int64.min {
                    if pts < t { keep = false } else { target = nil }
                }
                guard p.pointee.size > 0, let data = p.pointee.data else {
                    throw ApoloError.unsupportedFormat
                }
                let size = Int(p.pointee.size)
                let digest = Data(SHA256.hash(data: Data(bytes: data, count: size)))
                let ids = identity(digest, size, in: s, lookup: lookup)
                let byPos = ids.filter { s.packets[$0].pos == p.pointee.pos && p.pointee.pos >= 0 }
                let wanted = expected + kept
                let want = wanted < s.packets.count ? s.packets[wanted] : nil
                let tick = pts != Int64.min ? pts : dts
                if keep {
                    if ids.isEmpty { unknown += 1 }
                    if ids.count > 1 { duplicates += 1 }
                    let h = ids.contains(wanted)
                    let t = want?.rawTick == tick
                    if h { payload += 1 }
                    if t { time += 1 }
                    if byPos.contains(wanted) { posMatches += 1 }
                    if h && t { exact += 1 }
                    kept += 1
                }
                // Report leading raw and retained packets, plus final retained
                // packet in the expected window. No raw audio bytes.
                if rawOrdinal < 3 || (keep && (kept <= 3 || kept == n)) {
                    print("G0_B10_EC3_PACKET name=\(s.ref.name) arm=\(arm) phase=\(q.label) raw=\(rawOrdinal) keep=\(keep) kept=\(kept) expected=\(wanted) pts=\(pts) dts=\(dts) duration=\(p.pointee.duration) tb=\(s.num)/\(s.den) pos=\(p.pointee.pos) cursor=\(cursor(c)) size=\(size) sha256=\(hex(digest)) ids=\(ordinals(ids)) posIds=\(ordinals(byPos))")
                }
            }
        }
        let ok = seekCode >= 0 && kept == n && exact == n && (!q.drain || eof)
        print("G0_B10_EC3_SUM name=\(s.ref.name) arm=\(arm) phase=\(q.label) target90k=\(q.target) rawTarget=\(rawTarget) expected=\(expected) expectedCount=\(n) seekCode=\(seekCode) before=\(before) afterSeek=\(afterSeek) afterFlush=\(afterFlush) afterRead=\(cursor(c)) rawCount=\(rawCount) kept=\(kept) payload=\(payload) time=\(time) exact=\(exact) posMatches=\(posMatches) unknown=\(unknown) duplicates=\(duplicates) missingPTS=\(missingPTS) missingBoth=\(missingBoth) code=\(code) eof=\(eof) ok=\(ok)")
        // Diagnostic outcomes stay visible, only linear positive control gates.
        if arm == "linear" { XCTAssertTrue(ok, "\(s.ref.name) \(q.label) linear control") }
    }

    private func runDecoder(_ s: Source, _ scenarios: [Scenario], lookup: [Data: [Int]]) throws {
        let d = try decoder(s, offset: 2)
        defer { d.close() }
        let warm = try observation(try XCTUnwrap(d.readNextBuffer()), s.ref)
        XCTAssertTrue(matches(warm, s.packets[0], 180000))
        for q in scenarios {
            d.startOffsetSeconds = q.offset
            let seconds = Double(q.target) / 90000
            let target = Int64(seconds / (Double(s.num) / Double(s.den)))
            let expected = s.packets.firstIndex { $0.rawTick >= target } ?? s.packets.count
            let n = min(16, s.packets.count - expected)
            var count = 0, exact = 0, payload = 0, time = 0, unknown = 0, duplicates = 0
            var cookie = 0, duration = 0, eof = false, failed = false
            do {
                try d.seek(to: seconds)
                while count < n || q.drain {
                    guard count < s.packets.count + 32 else { break }
                    guard let sample = try d.readNextBuffer() else { eof = true; break }
                    let o = try observation(sample, s.ref)
                    let ids = identity(o.digest, o.size, in: s, lookup: lookup)
                    let want = expected + count
                    if ids.isEmpty { unknown += 1 }
                    if ids.count > 1 { duplicates += 1 }
                    if ids.contains(want) { payload += 1 }
                    if want < s.packets.count {
                        if o.tick == s.packets[want].tick90k + q.offsetTick { time += 1 }
                        if matches(o, s.packets[want], q.offsetTick) { exact += 1 }
                    }
                    if o.cookieOK { cookie += 1 }
                    if o.durationOK { duration += 1 }
                    if count < 3 || count + 1 == n {
                        print("G0_B10_EC3_DEC_PACKET name=\(s.ref.name) phase=\(q.label) ordinal=\(count) expected=\(want) tick=\(o.tick) offset=\(q.offsetTick) size=\(o.size) sha256=\(hex(o.digest)) ids=\(ordinals(ids))")
                    }
                    count += 1
                }
            } catch {
                failed = true
                print("G0_B10_EC3_DEC_ERROR name=\(s.ref.name) phase=\(q.label) error=\(String(describing: error))")
            }
            let ok = !failed && count == n && exact == n && (!q.drain || eof)
            print("G0_B10_EC3_DEC_SUM name=\(s.ref.name) phase=\(q.label) expected=\(expected) expectedCount=\(n) count=\(count) exact=\(exact) payload=\(payload) time=\(time) unknown=\(unknown) duplicates=\(duplicates) cookie=\(cookie) duration=\(duration) eof=\(eof) error=\(failed) ok=\(ok)")
        }
    }

    private func audit(_ ref: Ref) throws {
        let s = try source(ref, "ec3")
        let first = s.packets[0].tick90k
        let last = s.packets[s.packets.count - 1].tick90k
        var lookup: [Data: [Int]] = [:]
        for (i, p) in s.packets.enumerated() { lookup[p.digest, default: []].append(i) }
        let q = [
            Scenario(label: "forward", target: first + 789930, offset: 2, offsetTick: 180000, drain: false),
            Scenario(label: "backward", target: first + 46530, offset: 0.125, offsetTick: 11250, drain: false),
            Scenario(label: "origin", target: first, offset: -0.375, offsetTick: -33750, drain: false),
            Scenario(label: "tailEOF", target: last - 7200, offset: 0.000006, offsetTick: 1, drain: true),
            Scenario(label: "restart", target: first + 289530, offset: -0.000006, offsetTick: -1, drain: false)
        ]
        print("G0_B10_EC3_REF name=\(ref.name) count=\(s.packets.count) uniqueHashes=\(lookup.count) firstPos=\(s.packets[0].pos) lastPos=\(s.packets[s.packets.count-1].pos) firstTick=\(first) lastTick=\(last) tb=\(s.num)/\(s.den)")
        for scenario in q {
            for arm in ["linear", "freshFlush", "freshNoFlush"] {
                let (c, idx) = try openDemux(s)
                defer { closeDemux(c) }
                if arm != "linear" { try warm(c, idx) }
                try runDemux(s, c, idx, scenario, arm: arm, seek: arm != "linear",
                             flush: arm == "freshFlush", lookup: lookup)
            }
        }
        for arm in ["reusedFlush", "reusedNoFlush"] {
            let (c, idx) = try openDemux(s)
            defer { closeDemux(c) }
            try warm(c, idx)
            for scenario in q {
                try runDemux(s, c, idx, scenario, arm: arm, seek: true,
                             flush: arm == "reusedFlush", lookup: lookup)
            }
        }
        try runDecoder(s, q, lookup: lookup)
    }
}
