#if G0_QUEUE_GAIN
import Foundation
import CryptoKit
import XCTest
@testable import ApoloEngine

final class G0QueueGainTests: XCTestCase {
    private final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var rows: [String] = []
        func add(_ s: String) { lock.lock(); rows.append(s); lock.unlock() }
        func firstPCM(_ epoch: UInt64) -> Bool {
            lock.lock(); defer { lock.unlock() }
            return rows.contains { $0.hasPrefix("renderer.firstPCM epoch=\(epoch) ") }
        }
    }
    @MainActor private func waitFor(_ predicate: () -> Bool, seconds: Double = 15) async throws -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        while !predicate() && ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(for:.milliseconds(20))
        }
        return predicate()
    }
    @MainActor func testQueueGain() async throws {
        let block = ProcessInfo.processInfo.environment["APOLO_G0_GAIN_BLOCK"] ?? ""
        XCTAssertTrue(block == "1" || block == "2")
        let names = ["tagged.flac","plain.flac","tagged.m4a","plain.m4a"]
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:root) }
        var urls:[String:URL] = [:]
        for (i,name) in names.enumerated() {
            let encoded = try XCTUnwrap(ProcessInfo.processInfo.environment["APOLO_G0_GAIN_FIXTURE_\(i)"])
            let data = try XCTUnwrap(Data(base64Encoded:encoded))
            let url = root.appendingPathComponent(name)
            try data.write(to:url)
            urls[name] = url
            let sha = SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined()
            print("G0_QUEUE_GAIN_FIXTURE name=\(name) sha256=\(sha)")
            let info = try MediaProbe.probe(url:url)
            let expected:Double? = name == "tagged.flac" ? 6 : (name == "tagged.m4a" ? -6 : nil)
            XCTAssertEqual(info.trackGainDB,expected,name)
        }
        let scenarios = ["LibavTagged","LibavPlain","NativeTagged"]
        for name in (block == "1" ? scenarios : Array(scenarios.reversed())) {
            let native = name == "NativeTagged"
            let from = try XCTUnwrap(urls[native ? "plain.m4a" : (name == "LibavTagged" ? "plain.flac" : "tagged.flac")])
            let to = try XCTUnwrap(urls[native ? "tagged.m4a" : (name == "LibavTagged" ? "tagged.flac" : "plain.flac")])
            let tag:Double? = native ? -6 : (name == "LibavTagged" ? 6 : nil)
            let snapshot = (tag ?? 0)+2
            let latest = (tag ?? 0)+4
            print("G0_QUEUE_GAIN_BEGIN scenario=\(name)")
            let engine = ApoloEngine(managesSystemMediaControls:false,managesAudioSession:false)
            let events = Events()
            engine.setDiagnosticHandler { events.add($0) }
            defer { engine.stop(); engine.setDiagnosticHandler(nil) }
            engine.equalizer = EqualizerSettings(preampDB:1)
            engine.limiterEnabled = false
            engine.trackGainDB = 2
            if !native { await engine.g0GainHold(true) }
            try await engine.load(url:from)
            XCTAssertEqual(engine.diagnostics.route,native ? .avPlayer : .libavcodec)
            XCTAssertEqual(engine.currentTrack?.url,from)
            let epoch = engine.loadEpoch
            if !native {
                let ready = try await waitFor { events.firstPCM(epoch) }
                guard ready else { XCTFail("initial decoder PCM missing"); return }
            }
            await engine.enqueueNext(ApoloTrack(url:to))
            let queued = try XCTUnwrap(engine.nextTracks.first)
            XCTAssertEqual(queued.url,to)
            XCTAssertEqual(queued.replayGainDB,tag)
            XCTAssertEqual(queued.effectiveGainDB,snapshot)
            print("G0_QUEUE_GAIN_PREPARED scenario=\(name) snapshot=\(snapshot) latestExpected=\(latest)")
            engine.trackGainDB = 4
            // Serial queue barrier ensures the user update is delivered before
            // releasing the libav successor. No audio or clock policy changed.
            if !native { await engine.g0GainHold(false) }
            let advanced = try await waitFor { engine.currentTrack?.url == to }
            guard advanced else { XCTFail("successor did not advance \(name)"); return }
            XCTAssertEqual(engine.loadEpoch,epoch)
            XCTAssertEqual(engine.currentTrack?.replayGainDB,tag)
            XCTAssertEqual(engine.currentTrack?.effectiveGainDB,snapshot)
            XCTAssertTrue(engine.nextTracks.isEmpty)
            if !native { await engine.g0GainHold(false) }
            print("G0_QUEUE_GAIN_END scenario=\(name) advanced=true epoch=\(epoch) snapshot=\(snapshot) latest=\(latest)")
            engine.stop()
            await engine.g0GainHold(false)
        }
        print("G0_QUEUE_GAIN_SUMMARY transitions=3")
    }
}
#endif
