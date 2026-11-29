import AudioToolbox
import CoreMedia
import Foundation
import XCTest
import AetherLibavcodec
import AetherLibavformat
@testable import ApoloEngine

/// B10 entry gate: conventional Dolby controls, not authentic JOC fixtures.
final class B10AtmosEntryAuditTests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["APOLO_G0_B10_ENTRY"] == "1")
    }

    func testDec3SignalingControls() {
        // One independent substream, no dependents. The optional extension
        // flag follows the 5-byte base record. These are parser records only,
        // NOT Dolby audio or evidence of object metadata.
        let base = Data([0, 0, 0, 0, 0])
        let negative = base + Data([0])
        let positive = base + Data([1, 1])
        let truncated = Data([0, 0, 0, 0])
        func boxed(_ body: Data) -> Data {
            var size = UInt32(body.count + 8).bigEndian
            return withUnsafeBytes(of: &size) { Data($0) } + Data("dec3".utf8) + body
        }
        for (name, record, expected) in [
            ("base", base, false), ("negative", negative, false),
            ("syntheticFlag", positive, true), ("truncated", truncated, false),
            ("boxedNegative", boxed(negative), false), ("boxedFlag", boxed(positive), true)
        ] {
            let actual = EAC3Passthrough.carriesJOC(dec3: record)
            XCTAssertEqual(actual, expected, name)
            print("G0_B10_SIGNAL case=\(name) expected=\(expected) actual=\(actual)")
        }
        XCTAssertTrue(EAC3Passthrough.isMP4MuxerAvailable())
    }

    func testConventionalDolbyBuffers() throws {
        let profiles: [(String, String, Int)] = [
            ("eac3-stereo", "eac3", 2),
            ("eac3-surround", "eac3", 6),
            ("ac3-surround", "ac3", 6)
        ]
        for (name, codec, channels) in profiles {
            let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "mkv", subdirectory: "Fixtures/G0/B10Entry"))
            let info = try MediaProbe.probe(url: url)
            let audio = try XCTUnwrap(info.audioTracks.first)
            XCTAssertEqual(audio.codec, codec)
            XCTAssertEqual(audio.channels, channels)
            XCTAssertEqual(audio.sampleRate, 48000)
            XCTAssertFalse(audio.isAtmos, "Conventional Dolby must not claim JOC")
            var context: UnsafeMutablePointer<AVFormatContext>?
            defer { avformat_close_input(&context) }
            XCTAssertGreaterThanOrEqual(url.path.withCString { avformat_open_input(&context, $0, nil, nil) }, 0)
            let ctx = try XCTUnwrap(context)
            XCTAssertGreaterThanOrEqual(avformat_find_stream_info(ctx, nil), 0)
            let stream = try XCTUnwrap(ctx.pointee.streams[0])
            let par = try XCTUnwrap(stream.pointee.codecpar)
            var packet = av_packet_alloc()
            defer { av_packet_free(&packet) }
            let p = try XCTUnwrap(packet)
            XCTAssertGreaterThanOrEqual(av_read_frame(ctx, p), 0)
            var dec3 = "notApplicable"
            if codec == "eac3" && channels == 6 {
                if let box = EAC3Passthrough.dec3Box(codecpar: par, packet: p) {
                    let joc = EAC3Passthrough.carriesJOC(dec3: box)
                    XCTAssertFalse(joc)
                    dec3 = "negative"
                } else {
                    dec3 = "missing"
                }
            }
            let decoder = AudioDecoder()
            defer { decoder.close() }
            decoder.limiterEnabled = false
            try decoder.open(url: url, httpHeaders: [:])
            var buffers = 0
            var samples = 0
            var pcm = true
            var matchingChannels = true
            while let sample = try decoder.readNextBuffer() {
                let desc = try XCTUnwrap(CMSampleBufferGetFormatDescription(sample))
                let asbd = try XCTUnwrap(CMAudioFormatDescriptionGetStreamBasicDescription(desc)).pointee
                pcm = pcm && asbd.mFormatID == kAudioFormatLinearPCM
                matchingChannels = matchingChannels && Int(asbd.mChannelsPerFrame) == channels
                samples += CMSampleBufferGetNumSamples(sample)
                buffers += 1
                guard buffers < 1000 else { XCTFail("Unexpected unbounded decode"); return }
            }
            XCTAssertGreaterThan(buffers, 0)
            XCTAssertTrue(pcm, "Non-JOC must not take compressed JOC route")
            XCTAssertTrue(matchingChannels)
            print("G0_B10_BUFFER case=\(name) codec=\(audio.codec) profile=\(par.pointee.profile) channels=\(audio.channels) atmosphere=\(audio.isAtmos) dec3=\(dec3) pcm=\(pcm) channelsMatch=\(matchingChannels) buffers=\(buffers) samples=\(samples)")
        }
    }

    func testRouteAndHintControls() {
        for (codec, container, native) in [
            ("eac3", "mov,mp4,m4a", true), ("ac3", "mov,mp4,m4a", true),
            ("eac3", "matroska,webm", false), ("truehd", "matroska,webm", false),
            ("aac", "mov,mp4,m4a", true)
        ] {
            let actual = CodecSupport.route(forCodec: codec, container: container) == .avPlayer
            XCTAssertEqual(actual, native)
            print("G0_B10_ROUTE codec=\(codec) container=\(container) native=\(actual)")
        }
        for (hint, expected) in [("audio/eac3", true), ("audio/ec+3", true), ("audio/ac3", true), ("audio/aac", false), ("audio/truehd", false)] {
            let actual = AVPlayerHost.isSpatialCompressed(hint)
            XCTAssertEqual(actual, expected)
            print("G0_B10_HINT hint=\(hint) bypass=\(actual)")
        }
    }
}
