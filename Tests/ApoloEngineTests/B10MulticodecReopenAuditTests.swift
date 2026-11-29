#if APOLO_G0_MULTICODEC_REOPEN_OVERLAY
import AudioToolbox
import CoreMedia
import Foundation
import XCTest
@testable import ApoloEngine

/// B10.4h. The workflow alone activates this file and instruments AudioDecoder.
final class B10MulticodecReopenAuditTests: XCTestCase {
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
        try XCTSkipUnless(ProcessInfo.processInfo.environment["APOLO_G0_B10_MULTICODEC_REOPEN"] == "1")
    }

    func testNaturalAndMissingPTS() throws {
        for fixture in fixtures {
            let natural = try audit(fixture, mode: "natural", naturalReference: nil)
            _ = try audit(fixture, mode: "missing", naturalReference: natural)
        }
    }

    func testForcedResamplerTail() throws {
        let fixture = try XCTUnwrap(fixtures.first { $0.name == "wav48" })
        _ = try audit(fixture, mode: "tail", naturalReference: nil)
    }

    private func decoder(mode: String) -> AudioDecoder {
        let d = AudioDecoder()
        d.limiterEnabled = false
        d.g0AuditForceMissingPTS = mode == "missing"
        d.g0AuditOutputRate = mode == "tail" ? 44100 : nil
        return d
    }

    private func audit(_ f: Fixture, mode: String, naturalReference: [Frame]?) throws -> [Frame] {
        let url = try XCTUnwrap(Bundle.module.url(forResource: f.name, withExtension: f.ext, subdirectory: "Fixtures/G0/B10MulticodecReopen"))
        let rate: Int32 = mode == "tail" ? 44100 : f.rate
        let referenceDecoder = decoder(mode: mode)
        defer { referenceDecoder.close() }
        try referenceDecoder.open(url: url, httpHeaders: [:])
        let reference = try drain(referenceDecoder, rate: rate, channels: f.channels)
        XCTAssertFalse(reference.isEmpty)
        let refPCM = reference.flatMap { $0.pcm }
        let refState = referenceDecoder.g0AuditRestartState
        let refCount = reference.reduce(0) { $0 + $1.count }
        if mode == "missing" {
            let natural = try XCTUnwrap(naturalReference)
            XCTAssertEqual(refPCM.map(\.bitPattern), natural.flatMap { $0.pcm }.map(\.bitPattern))
            XCTAssertEqual(reference.map(\.count), natural.map(\.count))
            XCTAssertGreaterThan(try number(refState, "fallbackFrames"), 0)
            var cursor: Int64 = 0
            for frame in reference {
                XCTAssertEqual(frame.pts, cursor)
                cursor += Int64(frame.count)
            }
        }
        if mode == "tail" {
            XCTAssertGreaterThan(try number(refState, "tailSamples"), 0, "No actual SWR tail: invalid experiment")
        }
        for arm in ["fresh", "replacePartial", "replaceEOF", "reopenPartial", "reopenEOF"] {
            let original = decoder(mode: mode)
            var active = original
            defer { active.close(); if active !== original { original.close() } }
            try active.open(url: url, httpHeaders: [:])
            var states: [String: Any] = [:]
            if arm != "fresh" {
                _ = try XCTUnwrap(active.readNextBuffer())
                if arm.hasSuffix("EOF") {
                    _ = try drain(active, rate: rate, channels: f.channels)
                }
                if arm.hasPrefix("replace") {
                    let replacement = decoder(mode: mode)
                    try replacement.open(url: url, httpHeaders: [:])
                    original.close()
                    active = replacement
                } else {
                    states["beforeClose"] = active.g0AuditRestartState
                    active.close()
                    states["afterClose"] = active.g0AuditRestartState
                    try active.open(url: url, httpHeaders: [:])
                    states["afterOpen"] = active.g0AuditRestartState
                }
            }
            let actual = try drain(active, rate: rate, channels: f.channels)
            let actualState = active.g0AuditRestartState
            let actualPCM = actual.flatMap { $0.pcm }
            let actualCount = actual.reduce(0) { $0 + $1.count }
            let compared = min(actualPCM.count, refPCM.count)
            let different = zip(actualPCM, refPCM).reduce(0) { $0 + ($1.0.bitPattern == $1.1.bitPattern ? 0 : 1) }
            let sameCounts = actual.map(\.count) == reference.map(\.count)
            let samePTS = actual.map(\.pts) == reference.map(\.pts)
            let pcmExact = actualPCM.count == refPCM.count && different == 0
            let exact = pcmExact && sameCounts && samePTS
            if arm == "fresh" || arm.hasPrefix("replace") {
                XCTAssertTrue(exact, "\(f.name) \(mode) \(arm)")
                XCTAssertGreaterThan(compared, 0)
            }
            let ptsDelta = sameCounts ? zip(actual, reference).map { $0.pts - $1.pts } : []
            let row: [String: Any] = [
                "schema": "apolo.b10.multicodecreopen.v1", "fixture": f.name, "mode": mode, "arm": arm,
                "channels": f.channels, "rate": rate, "referenceSamples": refCount, "actualSamples": actualCount,
                "compared": compared, "different": different, "pcmExact": pcmExact, "sameCounts": sameCounts,
                "samePTS": samePTS, "exact": exact,
                "referenceFrames": reference.map { ["pts": $0.pts, "count": Int64($0.count)] },
                "actualFrames": actual.map { ["pts": $0.pts, "count": Int64($0.count)] },
                "deltaMin": ptsDelta.min().map { $0 as Any } ?? NSNull(),
                "deltaMax": ptsDelta.max().map { $0 as Any } ?? NSNull(),
                "referenceState": refState, "actualState": actualState, "restartStates": states
            ]
            let a = XCTAttachment(data: try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]), uniformTypeIdentifier: "public.json")
            a.name = "B10-\(f.name)-\(mode)-\(arm).json"
            a.lifetime = .keepAlways
            add(a)
        }
        return reference
    }

    private func number(_ state: [String: Any], _ key: String) throws -> Int64 {
        try XCTUnwrap(state[key] as? NSNumber).int64Value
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
