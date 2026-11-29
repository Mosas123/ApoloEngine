#if APOLO_G0_HOST_ADOPT_OVERLAY
import AudioToolbox
import CoreMedia
import Foundation
import XCTest
@testable import ApoloEngine

final class B10HostAdoptLifecycleTests: XCTestCase {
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
        try XCTSkipUnless(ProcessInfo.processInfo.environment["APOLO_G0_B10_HOST_ADOPT"] == "1")
    }

    private func fixture(_ name: String, _ ext: String) throws -> URL {
        try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: ext, subdirectory: "Fixtures/G0/B10MulticodecReopen"))
    }
    private func emit(_ name: String, _ fields: [String: Any]) throws {
        var row = fields
        row["schema"] = "apolo.b10.hostadopt.v1"
        row["case"] = name
        let a = XCTAttachment(data: try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]), uniformTypeIdentifier: "public.json")
        a.name = "B10-HostAdopt-\(name).json"
        a.lifetime = .keepAlways
        add(a)
    }

    func testLateAdoptRecovery() throws {
        let a = try fixture("wav48", "wav")
        let b = try fixture("aac44", "m4a")
        for reused in [false, true] {
            let d = AudioDecoder()
            let fresh = AudioDecoder()
            d.limiterEnabled = false
            fresh.limiterEnabled = false
            defer { d.close(); fresh.close() }
            if reused {
                try d.open(url: a, httpHeaders: [:])
                XCTAssertFalse(try drain(d, rate: 48000, channels: 2).isEmpty)
                d.close()
            }
            let source = try OpenedSource.open(url: b)
            XCTAssertTrue(source.g0AuditOwnsFormat)
            d.g0AuditFailConfigure = true
            var rejected = false
            do { try d.adopt(source) }
            catch { rejected = true }
            let transferred = !source.g0AuditOwnsFormat
            let clean = d.g0AuditResourcesClosed
            XCTAssertTrue(rejected && transferred && clean)
            XCTAssertNil(try d.readNextBuffer())
            source.close()
            source.close()
            d.close()
            d.g0AuditFailConfigure = false
            try d.open(url: b, httpHeaders: [:])
            try fresh.open(url: b, httpHeaders: [:])
            let expected = try drain(fresh, rate: 44100, channels: 2)
            let actual = try drain(d, rate: 44100, channels: 2)
            XCTAssertFalse(expected.isEmpty)
            let x = expected.flatMap { $0.pcm }
            let y = actual.flatMap { $0.pcm }
            let compared = min(x.count,y.count)
            let different = zip(x,y).reduce(0) { $0 + ($1.0.bitPattern == $1.1.bitPattern ? 0 : 1) }
            let exact = x.count == y.count && compared > 0 && different == 0 &&
                expected.map(\.pts) == actual.map(\.pts) && expected.map(\.count) == actual.map(\.count)
            if !reused { XCTAssertTrue(exact) }
            try emit(reused ? "directEOF" : "directFresh", [
                "rejected": rejected, "transferred": transferred, "resourcesClosed": clean,
                "referenceSamples": x.count / 2, "actualSamples": y.count / 2,
                "compared": compared, "different": different, "exact": exact
            ])
        }
    }

    func testHostLifecycle() throws {
        let a = try fixture("wav48", "wav")
        let b = try fixture("aac44", "m4a")
        let events = Events()
        let host = LibavcodecAudioHost(onState: { events.append($0,$1) }, onTime: { _,_ in }, onTrackChange: { _,_ in events.track() })
        defer { host.stop(); _ = host.g0AuditSnapshot() }
        host.g0AuditArmFailure()
        host.load(url: a, httpHeaders: [:], epoch: 10)
        let urlFailure = host.g0AuditSnapshot()
        XCTAssertNil(urlFailure.id)
        XCTAssertEqual(urlFailure.epoch, 10)
        XCTAssertTrue(events.hasFailure(10))
        host.load(url: a, httpHeaders: [:], epoch: 11)
        let urlSuccess = host.g0AuditSnapshot()
        XCTAssertNotNil(urlSuccess.id)
        XCTAssertEqual(urlSuccess.epoch, 11)
        try emit("hostURL", ["failed": events.hasFailure(10), "emptyAfterFailure": urlFailure.id == nil, "recovered": urlSuccess.id != nil, "epochOK": urlFailure.epoch == 10 && urlSuccess.epoch == 11])

        let bad = try OpenedSource.open(url: b)
        host.g0AuditArmFailure()
        host.load(source: bad, epoch: 12)
        let adoptFailure = host.g0AuditSnapshot()
        XCTAssertNil(adoptFailure.id)
        XCTAssertEqual(adoptFailure.epoch, 12)
        XCTAssertTrue(events.hasFailure(12))
        XCTAssertFalse(bad.g0AuditOwnsFormat)
        bad.close()
        let good = try OpenedSource.open(url: a)
        host.load(source: good, epoch: 13)
        let adoptSuccess = host.g0AuditSnapshot()
        XCTAssertNotNil(adoptSuccess.id)
        XCTAssertNotEqual(adoptSuccess.id, urlSuccess.id)
        XCTAssertEqual(adoptSuccess.epoch, 13)
        XCTAssertFalse(good.g0AuditOwnsFormat)
        try emit("hostAdopt", ["failed": events.hasFailure(12), "emptyAfterFailure": adoptFailure.id == nil, "recovered": adoptSuccess.id != nil, "newInstance": adoptSuccess.id != urlSuccess.id, "sourceConsumed": !bad.g0AuditOwnsFormat && !good.g0AuditOwnsFormat, "epochOK": adoptFailure.epoch == 12 && adoptSuccess.epoch == 13])

        host.configure(equalizer: .flat, limiterEnabled: false, trackGainDB: 1)
        let before = host.g0AuditSnapshot()
        var track = ApoloTrack(url: b)
        track.effectiveGainDB = 7
        host.g0AuditArmFailure()
        let failed = host.g0AuditStartNext(track)
        let after = host.g0AuditSnapshot()
        let countAfterFailure = events.count()
        XCTAssertFalse(failed)
        XCTAssertEqual(before.id, after.id)
        XCTAssertEqual(before.epoch, after.epoch)
        XCTAssertEqual(countAfterFailure, 0)
        let recovered = host.g0AuditStartNext(track)
        let final = host.g0AuditSnapshot()
        XCTAssertTrue(recovered)
        XCTAssertNotNil(final.id)
        XCTAssertNotEqual(final.id, before.id)
        XCTAssertEqual(final.epoch, before.epoch)
        XCTAssertEqual(events.count(), 1)
        try emit("hostNext", ["failed": !failed, "oldInstanceKept": before.id == after.id, "epochOK": before.epoch == after.epoch && final.epoch == before.epoch, "recovered": recovered, "newInstance": final.id != before.id, "callbacksAfterFailure": countAfterFailure, "callbacksAfterSuccess": events.count(), "gainBefore": before.gain, "gainAfterFailure": after.gain, "decoderGainAfterFailure": after.decoderGain, "gainAfterSuccess": final.gain])
        host.stop()
        let stopped = host.g0AuditSnapshot()
        XCTAssertNil(stopped.id)
        try emit("hostStop", ["empty": stopped.id == nil, "epochOK": stopped.epoch == 13])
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
