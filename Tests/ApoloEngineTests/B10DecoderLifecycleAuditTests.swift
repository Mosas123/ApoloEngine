#if APOLO_G0_DECODER_LIFECYCLE_OVERLAY
import AudioToolbox
import CoreMedia
import Foundation
import XCTest
@testable import ApoloEngine

/// B10.4i. The workflow alone activates this file and instruments AudioDecoder.
final class B10DecoderLifecycleAuditTests: XCTestCase {
    private struct Frame {
        let pts: Int64
        let count: Int
        let pcm: [Float]
    }
    private struct Fixture {
        let name: String
        let ext: String
        let rate: Int32
        let channels: Int
    }
    private let fixtures: [Fixture] = [
        Fixture(name: "flac48", ext: "flac", rate: 48000, channels: 2),
        Fixture(name: "alac48", ext: "m4a", rate: 48000, channels: 2),
        Fixture(name: "wav48", ext: "wav", rate: 48000, channels: 2),
        Fixture(name: "mp348", ext: "mp3", rate: 48000, channels: 2),
        Fixture(name: "aac48", ext: "m4a", rate: 48000, channels: 2),
        Fixture(name: "aac44", ext: "m4a", rate: 44100, channels: 2),
        Fixture(name: "opus48", ext: "opus", rate: 48000, channels: 2),
        Fixture(name: "ac348", ext: "mkv", rate: 48000, channels: 2),
        Fixture(name: "eac348", ext: "mkv", rate: 48000, channels: 2),
        Fixture(name: "eac3surround", ext: "mkv", rate: 48000, channels: 6)
    ]

    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["APOLO_G0_B10_DECODER_LIFECYCLE"] == "1")
    }

    func testDifferentTrackLifecycle() throws {
        let pairs = [("wav48", "aac44"), ("aac44", "eac3surround"),
                     ("eac3surround", "flac48"), ("flac48", "wav48")]
        for (from, to) in pairs {
            let a = try XCTUnwrap(fixtures.first { $0.name == from })
            let b = try XCTUnwrap(fixtures.first { $0.name == to })
            for mode in ["natural", "missing"] {
                for arm in ["fresh", "partial", "eof", "doubleClose", "failedOpen", "seek"] {
                    try audit(a, b, mode: mode, arm: arm)
                }
            }
        }
    }

    private func decoder(mode: String) -> AudioDecoder {
        let d = AudioDecoder()
        d.limiterEnabled = false
        d.g0AuditForceMissingPTS = mode == "missing"
        return d
    }

    private func url(_ f: Fixture) throws -> URL {
        try XCTUnwrap(Bundle.module.url(forResource: f.name, withExtension: f.ext, subdirectory: "Fixtures/G0/B10MulticodecReopen"))
    }

    private func capture(_ d: AudioDecoder, _ f: Fixture, seek: Bool) throws -> (frames: [Frame], seekOK: Bool) {
        if seek {
            // Use identical first-read and seek protocol for both decoder instances.
            // An absent initial buffer is observable, never a passing seek.
            guard try d.readNextBuffer() != nil else { return ([], false) }
            do { try d.seek(to: 0.25) }
            catch { return ([], false) }
        }
        return (try drain(d, rate: f.rate, channels: f.channels), true)
    }

    private func audit(_ a: Fixture, _ b: Fixture, mode: String, arm: String) throws {
        let ref = decoder(mode: mode)
        let active = decoder(mode: mode)
        defer { ref.close(); active.close() }
        ref.startOffsetSeconds = 2
        try ref.open(url: url(b), httpHeaders: [:])
        let expected = try capture(ref, b, seek: arm == "seek")
        if arm != "seek" {
            XCTAssertFalse(expected.frames.isEmpty)
        }
        var states: [String: Any] = [:]
        var rejected = false
        var closedReadNil = true
        if arm != "fresh" {
            active.startOffsetSeconds = 1
            try active.open(url: url(a), httpHeaders: [:])
            _ = try XCTUnwrap(active.readNextBuffer())
            if arm != "partial" {
                _ = try drain(active, rate: a.rate, channels: a.channels)
            }
            states["beforeClose"] = active.g0AuditRestartState
            active.close()
            states["afterClose"] = active.g0AuditRestartState
            closedReadNil = try active.readNextBuffer() == nil
            XCTAssertTrue(closedReadNil)
            if arm == "doubleClose" {
                active.close()
                states["afterSecondClose"] = active.g0AuditRestartState
                XCTAssertNil(try active.readNextBuffer())
            }
            if arm == "failedOpen" {
                let missing = try url(a).deletingLastPathComponent().appendingPathComponent("not-a-fixture-\(UUID().uuidString).invalid")
                do { try active.open(url: missing, httpHeaders: [:]) }
                catch { rejected = true }
                XCTAssertTrue(rejected)
                states["afterFailure"] = active.g0AuditRestartState
                XCTAssertNil(try active.readNextBuffer())
            }
        }
        // Offset is a caller-owned setting, deliberately set for the new track.
        active.startOffsetSeconds = 2
        try active.open(url: url(b), httpHeaders: [:])
        states["afterOpen"] = active.g0AuditRestartState
        let actual = try capture(active, b, seek: arm == "seek")
        let refPCM = expected.frames.flatMap { $0.pcm }
        let actPCM = actual.frames.flatMap { $0.pcm }
        let compared = min(refPCM.count, actPCM.count)
        let different = zip(refPCM, actPCM).reduce(0) { $0 + ($1.0.bitPattern == $1.1.bitPattern ? 0 : 1) }
        let sameCounts = expected.frames.map(\.count) == actual.frames.map(\.count)
        let samePTS = expected.frames.map(\.pts) == actual.frames.map(\.pts)
        let exact = expected.seekOK && actual.seekOK && compared > 0 && refPCM.count == actPCM.count && different == 0 && sameCounts && samePTS
        if arm == "fresh" { XCTAssertTrue(exact) }
        let row: [String: Any] = [
            "schema": "apolo.b10.lifecycle.v1", "from": a.name, "to": b.name, "mode": mode, "arm": arm,
            "rate": b.rate, "channels": b.channels, "offset": 2, "closedReadNil": closedReadNil,
            "failedOpenRejected": rejected, "referenceSeekOK": expected.seekOK, "actualSeekOK": actual.seekOK,
            "referenceSamples": expected.frames.reduce(0) { $0 + $1.count },
            "actualSamples": actual.frames.reduce(0) { $0 + $1.count },
            "referenceFrames": expected.frames.map { ["pts": $0.pts, "count": Int64($0.count)] },
            "actualFrames": actual.frames.map { ["pts": $0.pts, "count": Int64($0.count)] },
            "compared": compared, "different": different, "sameCounts": sameCounts, "samePTS": samePTS, "exact": exact,
            "states": states
        ]
        let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]), uniformTypeIdentifier: "public.json")
        attachment.name = "B10-Lifecycle-\(a.name)-\(b.name)-\(mode)-\(arm).json"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func drain(_ d: AudioDecoder, rate: Int32, channels: Int) throws -> [Frame] {
        var result: [Frame] = []
        while let sample = try d.readNextBuffer() {
            let desc = try XCTUnwrap(CMSampleBufferGetFormatDescription(sample))
            let asbd = try XCTUnwrap(CMAudioFormatDescriptionGetStreamBasicDescription(desc)).pointee
            XCTAssertEqual(asbd.mFormatID, kAudioFormatLinearPCM)
            XCTAssertEqual(asbd.mSampleRate, Double(rate))
            XCTAssertEqual(Int(asbd.mChannelsPerFrame), channels)
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            XCTAssertTrue(pts.isNumeric)
            let count = CMSampleBufferGetNumSamples(sample)
            XCTAssertGreaterThan(count, 0)
            let block = try XCTUnwrap(CMSampleBufferGetDataBuffer(sample))
            var pcm = [Float](repeating: 0, count: count * channels)
            XCTAssertEqual(CMBlockBufferGetDataLength(block), pcm.count * MemoryLayout<Float>.size)
            let status = pcm.withUnsafeMutableBytes { raw in
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: raw.count, destination: raw.baseAddress!)
            }
            XCTAssertEqual(status, kCMBlockBufferNoErr)
            XCTAssertTrue(pcm.allSatisfy { $0.isFinite })
            result.append(Frame(pts: CMTimeConvertScale(pts, timescale: rate, method: .roundHalfAwayFromZero).value, count: count, pcm: pcm))
            guard result.count < 1000 else { throw NSError(domain: "B10MulticodecUnbounded", code: 1) }
        }
        return result
    }
}
#endif
