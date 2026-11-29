import AudioToolbox
import CoreMedia
import Foundation
import XCTest
import AetherLibavcodec
import AetherLibavformat
@testable import ApoloEngine

/// B10.2a: exercise the compressed-buffer builder on real conventional
/// E-AC-3 packets without mislabeling them JOC or changing decoder routing.
final class B10PacketIntegrityAuditTests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["APOLO_G0_B10_PACKET"] == "1")
    }

    func testMatroska() throws { try audit("mkv") }
    func testMP4() throws { try audit("mp4") }

    private func audit(_ ext: String) throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "eac3-surround", withExtension: ext, subdirectory: "Fixtures/G0/B10Packet"))
        var context: UnsafeMutablePointer<AVFormatContext>?
        defer { avformat_close_input(&context) }
        XCTAssertGreaterThanOrEqual(url.path.withCString { avformat_open_input(&context, $0, nil, nil) }, 0)
        let ctx = try XCTUnwrap(context)
        XCTAssertGreaterThanOrEqual(avformat_find_stream_info(ctx, nil), 0)
        XCTAssertEqual(ctx.pointee.nb_streams, 1)
        let stream = try XCTUnwrap(ctx.pointee.streams[0])
        let par = try XCTUnwrap(stream.pointee.codecpar)
        XCTAssertEqual(par.pointee.codec_id, AV_CODEC_ID_EAC3)
        XCTAssertEqual(par.pointee.sample_rate, 48000)
        XCTAssertEqual(par.pointee.ch_layout.nb_channels, 6)
        var packet = av_packet_alloc()
        defer { av_packet_free(&packet) }
        let p = try XCTUnwrap(packet)
        let tb = stream.pointee.time_base
        XCTAssertGreaterThan(tb.den, 0)
        var description: CMAudioFormatDescription?
        var cookieMatch = false
        var packets = 0
        var bytes = 0
        var matches = 0
        var ptsMatches = 0
        var durationMatches = 0
        var monotonic = true
        var previous: Double?
        var maxGapError = 0.0
        while true {
            let code = av_read_frame(ctx, p)
            if code == -541478725 { break }
            guard code >= 0 else { XCTFail("Demux error \(code)"); return }
            let count = Int(p.pointee.size)
            guard count > 0, let data = p.pointee.data, p.pointee.pts != Int64.min else {
                XCTFail("Missing packet data or timestamp"); return
            }
            let original = Data(bytes: data, count: count)
            let seconds = Double(p.pointee.pts) * Double(tb.num) / Double(tb.den)
            if description == nil {
                let box = try XCTUnwrap(EAC3Passthrough.dec3Box(codecpar: par, packet: p))
                let entry = try XCTUnwrap(EAC3Passthrough.formatDescription(codecpar: par, packet: p))
                XCTAssertFalse(entry.carriesJOC)
                XCTAssertFalse(EAC3Passthrough.carriesJOC(dec3: box))
                let asbd = try XCTUnwrap(CMAudioFormatDescriptionGetStreamBasicDescription(entry.description)).pointee
                XCTAssertEqual(asbd.mFormatID, kAudioFormatEnhancedAC3)
                XCTAssertEqual(asbd.mSampleRate, 48000)
                XCTAssertEqual(asbd.mChannelsPerFrame, 6)
                XCTAssertEqual(asbd.mFramesPerPacket, 1536)
                var size = 0
                if let cookie = CMAudioFormatDescriptionGetMagicCookie(entry.description, sizeOut: &size) {
                    cookieMatch = Data(bytes: cookie, count: size) == box
                }
                description = entry.description
            }
            let format = try XCTUnwrap(description)
            // Offset is an independent positive control for timeline mapping.
            let target = seconds + 2.0
            let sample = try XCTUnwrap(EAC3Passthrough.sampleBuffer(packet: p, seconds: target, formatDescription: format))
            // Release the demux packet before inspecting the sample's copy.
            av_packet_unref(p)
            let block = try XCTUnwrap(CMSampleBufferGetDataBuffer(sample))
            XCTAssertEqual(CMBlockBufferGetDataLength(block), count)
            var copied = Data(count: count)
            let status = copied.withUnsafeMutableBytes { raw in
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count, destination: raw.baseAddress!)
            }
            XCTAssertEqual(status, kCMBlockBufferNoErr)
            if copied == original { matches += 1 }
            let timestamp = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            if abs(timestamp - target) <= 1.0 / 90000 { ptsMatches += 1 }
            let duration = CMSampleBufferGetDuration(sample).seconds
            if duration.isFinite && abs(duration - 0.032) <= 1.0 / 48000 { durationMatches += 1 }
            if let previous {
                monotonic = monotonic && timestamp > previous
                maxGapError = max(maxGapError, abs(timestamp - previous - 0.032))
            }
            previous = timestamp
            XCTAssertEqual(CMSampleBufferGetNumSamples(sample), 1)
            packets += 1
            bytes += count
            guard packets < 1000 else { XCTFail("Unbounded packet count"); return }
        }
        XCTAssertGreaterThan(packets, 0)
        XCTAssertEqual(matches, packets)
        XCTAssertEqual(ptsMatches, packets)
        XCTAssertTrue(monotonic)
        // Cookie and duration are deliberately reported independently;
        // a mismatch must remain visible without suppressing other evidence.
        print("G0_B10_PACKET container=\(ext) packets=\(packets) bytes=\(bytes) exactBytes=\(matches) exactPTS=\(ptsMatches) duration32ms=\(durationMatches) cookieExact=\(cookieMatch) monotonic=\(monotonic) maxGapError=\(maxGapError)")
    }
}
