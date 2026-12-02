import AudioToolbox
import CoreMedia
import CryptoKit
import Foundation
import XCTest
import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil
@testable import ApoloEngine

// No media in Git: the opt-in runner uses the official, hash-pinned kit.
final class B10GenuineJOCAuditTests: XCTestCase {
    private struct Reference {
        let name: String
        let joc: Bool
        let packets: Int
        let bytes: Int
        let dec3: String
        let digest: String
    }
    private let refs: [Reference] = [
        .init(name: "Audio_ID_2ch_128kbps_ddp", joc: false, packets: 1000, bytes: 512000, dec3: "0400200400", digest: "c72d88689182fbfa9c6768e8e558ffc8579244f4ff4505e27fe49e9c69dc8953"),
        .init(name: "Audio_ID_514ch_448kbps_ddp", joc: true, packets: 1000, bytes: 1792000, dec3: "0e00200f00010c", digest: "cf06c0a5e655be5d0ad8c9216a311afeae20c2b81da6229cd68a711284acaa34"),
        .init(name: "Audio_ID_6ch_1024kbps_ddp_joc", joc: true, packets: 5933, bytes: 24301568, dec3: "2000200f000110", digest: "626251144b31af379668a1985ef85fccbab1251c2dde0c891a67051ee3679c2d"),
        .init(name: "Audio_ID_6ch_256kbps_ddp", joc: false, packets: 1000, bytes: 1024000, dec3: "0800200f00", digest: "e2d0a56b9b10791efe48dc562c82d21da4dbf44aef09215ae19a1d014a9ea04a"),
        .init(name: "Audio_ID_6ch_640kbps_ddp_joc", joc: true, packets: 1000, bytes: 2560000, dec3: "1400200f000110", digest: "1f31ddbbb1f06f43568601755c638397bf3f1d7ea935f9cebe5a000fc04eec63"),
        .init(name: "Audio_ID_special_6ch_640kbps_ddp_joc", joc: true, packets: 627, bytes: 1605120, dec3: "1400200f000107", digest: "3a27b8533526610795d34200a16c3fdd373f1ce662eda89e3ba1281399eee066"),
        .init(name: "AVSync_2ch_384kbps_25fps_ddp", joc: false, packets: 5626, bytes: 8641536, dec3: "0c00200400", digest: "4881eb321b69554007f6a1c5b9df3b44c865ccb160683eda24851d7919240540"),
        .init(name: "AVSync_2ch_384kbps_2997fps_ddp", joc: false, packets: 5632, bytes: 8650752, dec3: "0c00200400", digest: "46c2c93fa81ca1b4fb4c7774416e5523d9a5fd303bb394c84ac74dec6a183f1f"),
        .init(name: "AVSync_6ch_640kbps_25fps_ddp_joc", joc: true, packets: 5669, bytes: 14512640, dec3: "1400200f000110", digest: "99041025536e5cf88676fbb54d939996bda0907220f2d0a5f8572901f3615093"),
        .init(name: "AVSync_6ch_640kbps_2997fps_ddp_joc", joc: true, packets: 5673, bytes: 14522880, dec3: "1400200f000110", digest: "2bd5905e59c654326944eae99f9f3e089f73759a3a7678ce15849b70110a5c81"),
        .init(name: "Holi_en_6ch_256kbps_ddp", joc: false, packets: 2661, bytes: 2724864, dec3: "0800200f00", digest: "46a5afd853139b36fa3382902a26c30ae2f0fdeffee3967307b12bc98a9ce322"),
        .init(name: "Holi_fr_6ch_256kbps_ddp", joc: false, packets: 2661, bytes: 2724864, dec3: "0800200f00", digest: "545da4f4925a4bde065e3cb2245d37d1635eb5f22ff85fc49692fa712ef8e587"),
    ]

    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["APOLO_G0_B10_JOC"] == "1")
    }

    func test_ec3_00() throws { try audit(refs[0], "ec3") }
    func test_ec3_01() throws { try audit(refs[1], "ec3") }
    func test_ec3_02() throws { try audit(refs[2], "ec3") }
    func test_ec3_03() throws { try audit(refs[3], "ec3") }
    func test_ec3_04() throws { try audit(refs[4], "ec3") }
    func test_ec3_05() throws { try audit(refs[5], "ec3") }
    func test_ec3_06() throws { try audit(refs[6], "ec3") }
    func test_ec3_07() throws { try audit(refs[7], "ec3") }
    func test_ec3_08() throws { try audit(refs[8], "ec3") }
    func test_ec3_09() throws { try audit(refs[9], "ec3") }
    func test_ec3_10() throws { try audit(refs[10], "ec3") }
    func test_ec3_11() throws { try audit(refs[11], "ec3") }
    func test_mp4_00() throws { try audit(refs[0], "mp4") }
    func test_mp4_01() throws { try audit(refs[1], "mp4") }
    func test_mp4_02() throws { try audit(refs[2], "mp4") }
    func test_mp4_03() throws { try audit(refs[3], "mp4") }
    func test_mp4_04() throws { try audit(refs[4], "mp4") }
    func test_mp4_05() throws { try audit(refs[5], "mp4") }
    func test_mp4_06() throws { try audit(refs[6], "mp4") }
    func test_mp4_07() throws { try audit(refs[7], "mp4") }
    func test_mp4_08() throws { try audit(refs[8], "mp4") }
    func test_mp4_09() throws { try audit(refs[9], "mp4") }
    func test_mp4_10() throws { try audit(refs[10], "mp4") }
    func test_mp4_11() throws { try audit(refs[11], "mp4") }
    func test_ts_00() throws { try audit(refs[0], "ts") }
    func test_ts_01() throws { try audit(refs[1], "ts") }
    func test_ts_02() throws { try audit(refs[2], "ts") }
    func test_ts_03() throws { try audit(refs[3], "ts") }
    func test_ts_04() throws { try audit(refs[4], "ts") }
    func test_ts_05() throws { try audit(refs[5], "ts") }
    func test_ts_06() throws { try audit(refs[6], "ts") }
    func test_ts_07() throws { try audit(refs[7], "ts") }
    func test_ts_08() throws { try audit(refs[8], "ts") }
    func test_ts_09() throws { try audit(refs[9], "ts") }
    func test_ts_10() throws { try audit(refs[10], "ts") }
    func test_ts_11() throws { try audit(refs[11], "ts") }

    private func hex<T: Sequence>(_ bytes: T) -> String where T.Element == UInt8 {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    private func update(_ hash: inout SHA256, _ data: Data) {
        var size = UInt32(data.count).bigEndian
        withUnsafeBytes(of: &size) { hash.update(data: Data($0)) }
        hash.update(data: Data(SHA256.hash(data: data)))
    }

    // Independent integer rational oracle. Return nil on unavailable input or
    // arithmetic overflow; never silently interpret either as a match.
    private func nearest90k(_ ticks: Int64, num: Int32, den: Int32) -> Int64? {
        guard ticks != Int64.min, num > 0, den > 0 else { return nil }
        let (product, pOverflow) = ticks.multipliedReportingOverflow(by: Int64(num))
        let (shifted, sOverflow) = product.addingReportingOverflow(2 * Int64(den))
        let (scaled, mOverflow) = shifted.multipliedReportingOverflow(by: 90_000)
        guard !pOverflow, !sOverflow, !mOverflow else { return nil }
        let divisor = Int64(den)
        let q = scaled / divisor
        let r = scaled % divisor
        if 2 * abs(r) < divisor { return q }
        let (rounded, overflow) = q.addingReportingOverflow(r < 0 ? -1 : 1)
        return overflow ? nil : rounded
    }

    private struct TimingSource {
        let pts: Int64
        let dts: Int64
        let duration: Int64
        let digest: String
        let helper: CMTime
        let requested: CMTime
        let rational90k: Int64?
    }

    private func stamp(_ value: CMTime) -> String {
        "\(value.value)/\(value.timescale)/\(value.flags.rawValue)"
    }

    private func audit(_ ref: Reference, _ ext: String) throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: ref.name, withExtension: ext, subdirectory: "Fixtures/G0Dolby"))
        var context: UnsafeMutablePointer<AVFormatContext>?
        defer { avformat_close_input(&context) }
        let opened = url.path.withCString { avformat_open_input(&context, $0, nil, nil) }
        XCTAssertGreaterThanOrEqual(opened, 0)
        let ctx = try XCTUnwrap(context)
        XCTAssertGreaterThanOrEqual(avformat_find_stream_info(ctx, nil), 0)
        let index = av_find_best_stream(ctx, AVMEDIA_TYPE_AUDIO, -1, -1, nil, 0)
        guard index >= 0 else { XCTFail("no audio stream"); return }
        let stream = try XCTUnwrap(ctx.pointee.streams[Int(index)])
        let par = try XCTUnwrap(stream.pointee.codecpar)
        XCTAssertEqual(par.pointee.codec_id, AV_CODEC_ID_EAC3)
        XCTAssertEqual(par.pointee.sample_rate, 48000)
        let tb = stream.pointee.time_base
        guard tb.den > 0 else { XCTFail("invalid timebase"); return }
        var packet = av_packet_alloc()
        defer { av_packet_free(&packet) }
        let p = try XCTUnwrap(packet)
        var input = SHA256()
        var times: [Double] = []
        var timing: [TimingSource] = []
        var directFormat: CMAudioFormatDescription?
        var bytes = 0
        var dec3 = ""
        var detected = false
        while true {
            let code = av_read_frame(ctx, p)
            if code == -541478725 { break }
            guard code >= 0 else { XCTFail("demux \(code)"); return }
            if p.pointee.stream_index != index { av_packet_unref(p); continue }
            guard p.pointee.size > 0, let data = p.pointee.data else { XCTFail("empty packet"); return }
            let payload = Data(bytes: data, count: Int(p.pointee.size))
            if times.isEmpty {
                let box = try XCTUnwrap(EAC3Passthrough.dec3Box(codecpar: par, packet: p))
                guard box.count >= 8, box.subdata(in: 4..<8) == Data("dec3".utf8) else {
                    XCTFail("invalid dec3 box"); return
                }
                dec3 = hex(box.dropFirst(8))
                detected = EAC3Passthrough.carriesJOC(dec3: box)
                if ref.joc {
                    let entry = try XCTUnwrap(EAC3Passthrough.formatDescription(codecpar: par, packet: p))
                    XCTAssertTrue(entry.carriesJOC)
                    directFormat = entry.description
                }
            }
            let ticks = p.pointee.pts != Int64.min ? p.pointee.pts : p.pointee.dts
            times.append(ticks == Int64.min ? 0 : Double(ticks) * Double(tb.num) / Double(tb.den))
            if ref.joc {
                let seconds = times[times.count - 1] + 2
                let requested = CMTime(seconds: seconds, preferredTimescale: 90_000)
                let direct = try XCTUnwrap(EAC3Passthrough.sampleBuffer(
                    packet: p, seconds: seconds, formatDescription: try XCTUnwrap(directFormat)))
                timing.append(TimingSource(pts: p.pointee.pts, dts: p.pointee.dts,
                    duration: p.pointee.duration, digest: hex(SHA256.hash(data: payload)),
                    helper: CMSampleBufferGetPresentationTimeStamp(direct), requested: requested,
                    rational90k: nearest90k(ticks, num: tb.num, den: tb.den)))
            }
            update(&input, payload)
            bytes += payload.count
            av_packet_unref(p)
            guard times.count <= ref.packets else { XCTFail("excess demux packets"); return }
        }
        let inputDigest = hex(input.finalize())
        XCTAssertEqual(times.count, ref.packets)
        XCTAssertEqual(bytes, ref.bytes)
        XCTAssertEqual(inputDigest, ref.digest)
        // Compare against the official original MP4 payload, not just its length.
        XCTAssertEqual(dec3, ref.dec3)
        XCTAssertEqual(detected, ref.joc)

        let decoder = AudioDecoder()
        defer { decoder.close() }
        decoder.limiterEnabled = false
        decoder.startOffsetSeconds = 2
        try decoder.open(url: url, httpHeaders: [:])
        var output = SHA256()
        var compressed = 0
        var pcm = 0
        var outputBytes = 0
        var ptsMatches = 0
        var durationMatches = 0
        var cookieMatches = 0
        var bufferCount = 0
        var actualTimes: [CMTime] = []
        var mismatchIndices: [Int] = []
        var helperMatches = 0
        var rationalMatches = 0
        var rationalUnavailable = 0
        var helperVsRequest = 0
        var sourceHashMatches = 0
        var missingSource = 0
        var maxAbsoluteDelta = 0.0
        while let sample = try decoder.readNextBuffer() {
            bufferCount += 1
            guard bufferCount <= 25000 else { XCTFail("unbounded output"); return }
            let format = try XCTUnwrap(CMSampleBufferGetFormatDescription(sample))
            let asbd = try XCTUnwrap(CMAudioFormatDescriptionGetStreamBasicDescription(format)).pointee
            if asbd.mFormatID == kAudioFormatLinearPCM {
                pcm += 1
                continue
            }
            guard asbd.mFormatID == kAudioFormatEnhancedAC3 else { XCTFail("unexpected output format"); return }
            XCTAssertEqual(asbd.mSampleRate, 48000)
            XCTAssertEqual(asbd.mChannelsPerFrame, 6)
            XCTAssertEqual(asbd.mFramesPerPacket, 1536)
            XCTAssertEqual(CMSampleBufferGetNumSamples(sample), 1)
            let block = try XCTUnwrap(CMSampleBufferGetDataBuffer(sample))
            let length = CMBlockBufferGetDataLength(block)
            guard length > 0 else { XCTFail("empty compressed buffer"); return }
            var copied = Data(count: length)
            let status = copied.withUnsafeMutableBytes { raw in
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: raw.baseAddress!)
            }
            XCTAssertEqual(status, kCMBlockBufferNoErr)
            update(&output, copied)
            outputBytes += length
            let actual = CMSampleBufferGetPresentationTimeStamp(sample)
            actualTimes.append(actual)
            // Original floating-point tolerance and gate retained verbatim in meaning.
            if compressed < times.count && abs(actual.seconds - (times[compressed] + 2)) <= 1.0 / 90000 {
                ptsMatches += 1
            } else {
                mismatchIndices.append(compressed)
            }
            if compressed < timing.count {
                let src = timing[compressed]
                if src.digest == hex(SHA256.hash(data: copied)) { sourceHashMatches += 1 }
                if CMTimeCompare(actual, src.helper) == 0 { helperMatches += 1 }
                if CMTimeCompare(src.helper, src.requested) == 0 { helperVsRequest += 1 }
                if src.pts == Int64.min && src.dts == Int64.min { missingSource += 1 }
                if let ideal = src.rational90k {
                    if CMTimeCompare(actual, CMTime(value: ideal, timescale: 90_000)) == 0 { rationalMatches += 1 }
                } else { rationalUnavailable += 1 }
                let delta = abs(actual.seconds - (times[compressed] + 2))
                if delta.isFinite { maxAbsoluteDelta = max(maxAbsoluteDelta, delta) }
            }
            if abs(CMSampleBufferGetDuration(sample).seconds - 0.032) <= 1.0 / 48000 { durationMatches += 1 }
            var size = 0
            if let cookie = CMAudioFormatDescriptionGetMagicCookie(format, sizeOut: &size), size >= 8 {
                let value = Data(bytes: cookie, count: size)
                if value.subdata(in: 4..<8) == Data("dec3".utf8) && hex(value.dropFirst(8)) == ref.dec3 { cookieMatches += 1 }
            }
            compressed += 1
        }
        let outputDigest = hex(output.finalize())
        print("G0_B10_JOC name=\(ref.name) ext=\(ext) joc=\(ref.joc) detected=\(detected) demux=\(times.count) bytes=\(bytes) digest=\(inputDigest) dec3=\(dec3) compressed=\(compressed) pcmBuffers=\(pcm) outBytes=\(outputBytes) outDigest=\(outputDigest) ptsMatches=\(ptsMatches) durationMatches=\(durationMatches) cookieMatches=\(cookieMatches)")
        if ref.joc {
            // Emit only technical metadata around all deviations; no packet bytes.
            var neighbors = Set<Int>()
            for ordinal in mismatchIndices where ordinal < timing.count {
                for i in max(0, ordinal - 2)...min(timing.count - 1, ordinal + 2) {
                    neighbors.insert(i)
                }
            }
            for i in neighbors.sorted() where i < actualTimes.count {
                let src = timing[i]
                let actual = actualTimes[i]
                let delta = (actual.seconds - (times[i] + 2)) * 1_000_000
                let rational = src.rational90k.map { String($0) } ?? "NA"
                print("G0_B10_TIME name=\(ref.name) ext=\(ext) ordinal=\(i) mismatch=\(mismatchIndices.contains(i)) pts=\(src.pts) dts=\(src.dts) duration=\(src.duration) tb=\(tb.num)/\(tb.den) sha256=\(src.digest) requested=\(stamp(src.requested)) helper=\(stamp(src.helper)) actual=\(stamp(actual)) rational90k=\(rational) signedUs=\(String(format: "%.9f", delta))")
            }
            print("G0_B10_TIME_SUM name=\(ref.name) ext=\(ext) packets=\(compressed) originalMatches=\(ptsMatches) mismatches=\(mismatchIndices.count) helperMatches=\(helperMatches) helperVsRequest=\(helperVsRequest) rationalMatches=\(rationalMatches) rationalUnavailable=\(rationalUnavailable) sourceHashMatches=\(sourceHashMatches) missingSource=\(missingSource) maxAbsUs=\(String(format: "%.9f", maxAbsoluteDelta * 1_000_000))")
            XCTAssertEqual(sourceHashMatches, ref.packets)
            XCTAssertEqual(pcm, 0)
            XCTAssertEqual(compressed, ref.packets)
            XCTAssertEqual(outputBytes, ref.bytes)
            XCTAssertEqual(outputDigest, ref.digest)
            XCTAssertEqual(ptsMatches, ref.packets)
            XCTAssertEqual(durationMatches, ref.packets)
            XCTAssertEqual(cookieMatches, ref.packets)
        } else {
            XCTAssertEqual(compressed, 0)
            XCTAssertGreaterThan(pcm, 0)
        }
    }
}
