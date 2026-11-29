#if APOLO_G0_SUCCESSOR_TRANSACTION_OVERLAY
import AudioToolbox
import CoreMedia
import Foundation
import XCTest
@testable import ApoloEngine

final class B10SuccessorTransactionTests: XCTestCase {
    private struct Frame {
        let pts: Int64
        let count: Int
        let pcm: [Float]
    }
    private final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var states: [(PlaybackState, UInt64)] = []
        private var tracks = 0
        func append(_ state: PlaybackState, _ epoch: UInt64) {
            lock.lock(); defer { lock.unlock() }
            states.append((state, epoch))
        }
        func track() {
            lock.lock(); defer { lock.unlock() }
            tracks += 1
        }
        func hasFailure(_ epoch: UInt64) -> Bool {
            lock.lock(); defer { lock.unlock() }
            return states.contains { pair in
                guard pair.1 == epoch else { return false }
                if case .failed = pair.0 { return true }
                return false
            }
        }
        func count() -> Int {
            lock.lock(); defer { lock.unlock() }
            return tracks
        }
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["APOLO_G0_B10_SUCCESSOR_TRANSACTION"] == "1")
    }

    private func fixture(_ name: String, _ ext: String) throws -> URL {
        try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: ext, subdirectory: "Fixtures/G0/B10MulticodecReopen"))
    }
    private func emit(_ name: String, _ fields: [String: Any]) throws {
        var row = fields
        row["schema"] = "apolo.b10.successor.v1"
        row["case"] = name
        let a = XCTAttachment(data: try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]), uniformTypeIdentifier: "public.json")
        a.name = "B10-Successor-\(name).json"
        a.lifetime = .keepAlways
        add(a)
    }

    func testSuccessorTransaction() throws {
        let a = try fixture("wav48", "wav")
        let b = try fixture("aac44", "m4a")
        let f = try fixture("flac48", "flac")
        for (pair, first, second, rate, gain, nextGain) in [
            ("wav-aac", a, b, Int32(44100), 1.0, 7.0),
            ("flac-wav", f, a, Int32(48000), -4.0, -9.0)
        ] {
            for mode in ["control", "missing", "late"] {
                let events = Events()
                let host = LibavcodecAudioHost(onState: { events.append($0,$1) }, onTime: { _,_ in }, onTrackChange: { _,_ in events.track() })
                defer { host.stop(); _ = host.g0AuditSnapshot() }
                host.configure(equalizer: .flat, limiterEnabled: false, trackGainDB: gain)
                host.load(url: first, httpHeaders: [:], epoch: 23)
                host.g0AuditSetTimeline(2)
                let before = host.g0AuditSnapshot()
                XCTAssertNotNil(before.id)
                XCTAssertEqual(before.gain, gain)
                XCTAssertEqual(before.decoderGain, gain)
                var preserved = true
                var consistent = true
                var failedGain = gain
                var reloadGain = gain
                var reloadCompared = 0
                var reloadDifferent = 0
                var reloadExact = true
                if mode != "control" {
                    var bad = ApoloTrack(url: mode == "missing" ? first.deletingLastPathComponent().appendingPathComponent("nonexistent-b10-successor.wav") : second)
                    bad.effectiveGainDB = nextGain
                    if mode == "late" { host.g0AuditArmFailure() }
                    XCTAssertFalse(host.g0AuditStartNext(bad))
                    let after = host.g0AuditSnapshot()
                    preserved = before.id == after.id && before.epoch == after.epoch &&
                        before.offset == after.offset && before.timeline == after.timeline &&
                        before.token == after.token && events.count() == 0 &&
                        after.decoderGain == gain
                    XCTAssertTrue(preserved)
                    failedGain = after.gain
                    consistent = after.gain == after.decoderGain
                    // Direct-host reload without configure: intentionally isolates
                    // the cached gain consumer, not a full ApoloEngine load.
                    host.load(url: first, httpHeaders: [:], epoch: 24)
                    let reload = host.g0AuditSnapshot()
                    XCTAssertNotNil(reload.id)
                    XCTAssertNotEqual(reload.id, before.id)
                    reloadGain = reload.decoderGain
                    let actual = try XCTUnwrap(host.g0AuditWithDecoder { try drain($0, rate: 48000, channels: 2) })
                    let expected = try reference(first, rate: 48000, gain: gain, offset: 0)
                    let comparison = compare(expected, actual)
                    reloadCompared = comparison.compared
                    reloadDifferent = comparison.different
                    reloadExact = comparison.exact
                    XCTAssertGreaterThan(reloadCompared, 0)
                    // Separately verify that the observed cached gain explains PCM.
                    let inherited = try reference(first, rate: 48000, gain: reloadGain, offset: 0)
                    XCTAssertTrue(compare(inherited, actual).exact)
                    host.g0AuditSetTimeline(2)
                }
                let preSuccess = host.g0AuditSnapshot()
                var next = ApoloTrack(url: second)
                next.effectiveGainDB = nextGain
                XCTAssertTrue(host.g0AuditStartNext(next))
                let final = host.g0AuditSnapshot()
                XCTAssertNotNil(final.id)
                XCTAssertNotEqual(final.id, preSuccess.id)
                XCTAssertEqual(final.epoch, preSuccess.epoch)
                XCTAssertEqual(final.gain, nextGain)
                XCTAssertEqual(final.decoderGain, nextGain)
                XCTAssertEqual(final.offset, 2)
                XCTAssertEqual(final.timeline, 2)
                XCTAssertEqual(final.token, preSuccess.token &+ 1)
                XCTAssertEqual(events.count(), 1)
                let actual = try XCTUnwrap(host.g0AuditWithDecoder { try drain($0, rate: rate, channels: 2) })
                let expected = try reference(second, rate: rate, gain: nextGain, offset: 2)
                let success = compare(expected, actual)
                XCTAssertTrue(success.exact)
                try emit(pair + "-" + mode, [
                    "pair": pair, "mode": mode, "priorGain": gain, "nextGain": nextGain,
                    "failureStatePreserved": preserved, "gainConsistent": consistent,
                    "failedGain": failedGain, "reloadGain": reloadGain, "reloadCompared": reloadCompared,
                    "reloadDifferent": reloadDifferent, "reloadExact": reloadExact,
                    "successCompared": success.compared, "successDifferent": success.different,
                    "successExact": success.exact, "successOffset": final.offset,
                    "successCallbacks": events.count()
                ])
            }
        }
    }

    private func reference(_ url: URL, rate: Int32, gain: Double, offset: Double) throws -> [Frame] {
        let d = AudioDecoder()
        defer { d.close() }
        d.limiterEnabled = false
        d.trackGainDB = gain
        d.startOffsetSeconds = offset
        try d.open(url: url, httpHeaders: [:])
        return try drain(d, rate: rate, channels: 2)
    }

    private func compare(_ expected: [Frame], _ actual: [Frame]) -> (compared: Int, different: Int, exact: Bool) {
        let x = expected.flatMap { $0.pcm }
        let y = actual.flatMap { $0.pcm }
        let n = min(x.count, y.count)
        let different = zip(x,y).reduce(0) { $0 + ($1.0.bitPattern == $1.1.bitPattern ? 0 : 1) }
        return (n, different, n > 0 && x.count == y.count && different == 0 &&
            expected.map(\.pts) == actual.map(\.pts) && expected.map(\.count) == actual.map(\.count))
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
