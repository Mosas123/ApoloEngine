#if B105_DRAIN_INTERACTIONS
import AVFoundation
import AudioToolbox
import Foundation
import XCTest
@testable import ApoloEngine

// Diagnostic-only: the original PlaybackStatePolicyAuditTests are unchanged.
final class B105DrainInteractionTests: XCTestCase {
    private final class Trace: @unchecked Sendable {
        private let lock = NSLock()
        private var rows: [[String: Any]] = []
        func add(_ kind: String, _ fields: [String: Any] = [:]) {
            lock.lock()
            defer { lock.unlock() }
            var row = fields
            row["kind"] = kind
            row["ns"] = DispatchTime.now().uptimeNanoseconds
            rows.append(row)
        }
        func snapshot() -> [[String: Any]] {
            lock.lock()
            defer { lock.unlock() }
            return rows
        }
    }

    @MainActor func testSeekBack() async throws { try await run(action: "seekback") }
    @MainActor func testSeekForward() async throws { try await run(action: "seekforward") }
    @MainActor func testRepeatedPause() async throws { try await run(action: "repeatedpause") }
    @MainActor func testQueuePaused() async throws { try await run(action: "queuepaused") }
    @MainActor func testQueueEarly() async throws { try await run(action: "queueearly") }
    @MainActor func testNativePause() async throws { try await run(action: "nativepause") }

    private static func fixture(short: Bool = false) throws -> URL {
        let rate = 48000, n = short ? 12000 : rate * 3
        var data = Data()
        func ascii(_ s: String) { data.append(contentsOf: s.utf8) }
        func integer<T: FixedWidthInteger>(_ x: T) {
            var v = x.littleEndian
            withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
        }
        ascii("RIFF"); integer(UInt32(36+n*4)); ascii("WAVEfmt ")
        integer(UInt32(16)); integer(UInt16(1)); integer(UInt16(2))
        integer(UInt32(rate)); integer(UInt32(rate*4)); integer(UInt16(4)); integer(UInt16(16))
        ascii("data"); integer(UInt32(n*4))
        for i in 0..<n {
            integer(Int16(i%127)*16-375); integer(Int16(i%97)*16-375)
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+".wav")
        try data.write(to: url)
        return url
    }

    @MainActor private func waitUntil(seconds: Double = 5, _ predicate: () -> Bool) async throws -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        while !predicate() && ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        return predicate()
    }

    private static func nativeFixture() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48000.0,
            AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 128000
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 48000))
        buffer.frameLength = 48000
        let channels = try XCTUnwrap(buffer.floatChannelData)
        for ch in 0..<2 {
            for i in 0..<48000 { channels[ch][i] = Float(i % 127) / 1000 - 0.063 }
        }
        for _ in 0..<5 { try file.write(from: buffer) }
        return url
    }

    @MainActor private func run(action: String) async throws {
        let trace = Trace()
        var clockFix = false
        #if B105_FINISH_CLOCK
        clockFix = true
        #endif
        defer {
            let payload: [String: Any] = ["schema":"B105DrainInteractionTrace.v1", "scenario":action,
                "pid":Int(getpid()), "clockFix":clockFix, "rows":trace.snapshot()]
            do {
                let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
                let a = XCTAttachment(data:data, uniformTypeIdentifier:"public.json")
                a.name = "B105DrainInteractionTrace"; a.lifetime = .keepAlways; add(a)
            } catch { XCTFail("Trace serialization: \(error)") }
        }
        let native = action == "nativepause"
        let first = try (native ? Self.nativeFixture() : Self.fixture())
        let second = try Self.fixture()
        defer { try? FileManager.default.removeItem(at:first); try? FileManager.default.removeItem(at:second) }
        let engine = ApoloEngine(managesSystemMediaControls:false, managesAudioSession:false)
        engine.setDiagnosticHandler { trace.add("diagnostic", ["event":$0]) }
        defer { engine.stop(); engine.setDiagnosticHandler(nil) }
        func sample(_ kind: String) {
            let clock = engine.currentTime
            let track = engine.currentTrack?.url == first ? "first" : (engine.currentTrack?.url == second ? "second" : "other")
            trace.add(kind, ["epoch":engine.loadEpoch, "state":String(describing:engine.state),
                "route":String(describing:engine.diagnostics.route), "track":track,
                "clock":clock.isFinite ? clock as Any : NSNull()])
        }
        func count(_ prefix:String, epoch:UInt64) -> Int {
            trace.snapshot().filter { row in
                guard let s = row["event"] as? String else { return false }
                return s.hasPrefix(prefix + " ") && s.split(separator:" ").contains { $0 == "epoch=\(epoch)" }
            }.count
        }
        func hold(_ kind:String, seconds:Double) async throws {
            let end = ProcessInfo.processInfo.systemUptime + seconds
            repeat {
                sample(kind)
                if ProcessInfo.processInfo.systemUptime >= end { break }
                try await Task.sleep(for:.milliseconds(20))
            } while true
        }
        sample("loadEnter")
        try await engine.load(url:first)
        sample("loadReturn")
        let epoch = engine.loadEpoch
        XCTAssertEqual(engine.currentTrack?.url,first)
        XCTAssertEqual(engine.diagnostics.route,native ? .avPlayer : .libavcodec)
        if native {
            let started = try await waitUntil(seconds:10) { engine.state == .playing && engine.currentTime >= 0.1 }
            sample("nativeStartObserved")
            if started {
                sample("pauseEnter"); engine.pause(); sample("pauseReturn")
                let paused = try await waitUntil { engine.state == .paused }
                sample("pauseObserved")
                try await hold("holdPoll",seconds:1.0)
                sample("resumeEnter"); engine.play(); sample("resumeReturn")
                let finished = try await waitUntil(seconds:10) { engine.state == .finished }
                sample("final")
                trace.add("outcome",["epoch":epoch,"started":started,"paused":paused,"finished":finished])
            } else {
                sample("final")
                trace.add("outcome",["epoch":epoch,"started":false,"paused":false,"finished":false])
            }
            return
        }
        if action == "queueearly" {
            sample("queueEnter")
            await engine.enqueueNext(ApoloTrack(url:second))
            sample("queueReturn")
            let advanced = try await waitUntil(seconds:12) { engine.currentTrack?.url == second }
            sample("advanceObserved")
            let finished = try await waitUntil(seconds:12) { engine.currentTrack?.url == second && engine.state == .finished }
            sample("final")
            trace.add("outcome",["epoch":epoch,"advanced":advanced,"finished":finished])
            return
        }
        let eof = try await waitUntil(seconds:10) { count("renderer.decoderEOF",epoch:epoch)>0 }
        guard eof, engine.currentTime < 2.9, engine.state != .finished else { XCTFail("Post-EOF coverage missed"); return }
        sample("eofObserved")
        let pausePrefix = "b105.engine.callbackApplied callbackEpoch=\(epoch) value=paused"
        let initialPauseCount = count(pausePrefix,epoch:epoch)
        sample("pauseEnter"); engine.pause(); sample("pauseReturn")
        let paused = try await waitUntil { count(pausePrefix,epoch:epoch)>initialPauseCount && engine.state == .paused }
        guard paused else { XCTFail("Pause callback not observed"); return }
        sample("pauseObserved")
        if action == "seekback" || action == "seekforward" {
            let target = action == "seekback" ? 0.4 : 2.5
            let firstCount = count("renderer.firstPCM",epoch:epoch)
            sample("seekEnter"); await engine.seek(to:target); sample("seekReturn")
            let reprime = try await waitUntil(seconds:8) { count("renderer.firstPCM",epoch:epoch)>firstCount }
            sample("seekObserved")
            trace.add("seekOutcome",["target":target,"reprime":reprime])
            guard reprime else { XCTFail("Seek did not produce new PCM"); return }
        }
        if action == "queuepaused" {
            sample("queueEnter"); await engine.enqueueNext(ApoloTrack(url:second)); sample("queueReturn")
        }
        if action == "repeatedpause" {
            for _ in 0..<2 {
                let n = count(pausePrefix,epoch:epoch)
                sample("cyclePlayEnter"); engine.play(); sample("cyclePlayReturn")
                try await Task.sleep(for:.milliseconds(100))
                sample("cyclePauseEnter"); engine.pause(); sample("cyclePauseReturn")
                let applied = try await waitUntil { count(pausePrefix,epoch:epoch)>n && engine.state == .paused }
                guard applied else { XCTFail("Cycle pause not applied"); return }
                sample("cyclePauseObserved")
            }
        }
        try await hold("holdPoll",seconds:3.0)
        sample("holdEnd")
        let advancedBefore = engine.currentTrack?.url == second
        let resumeNS = DispatchTime.now().uptimeNanoseconds
        sample("resumeEnter"); engine.play(); sample("resumeReturn")
        let advanced = action == "queuepaused" ? try await waitUntil(seconds:12) { engine.currentTrack?.url == second } : false
        let finished = try await waitUntil(seconds:12) {
            sample("resumePoll")
            let applied = trace.snapshot().contains { row in
                guard let ns = row["ns"] as? UInt64, ns >= resumeNS, let e = row["event"] as? String else { return false }
                return e.hasPrefix("b105.engine.callbackApplied callbackEpoch=\(epoch) value=finished ")
            }
            return engine.state == .finished && applied && (action != "queuepaused" || engine.currentTrack?.url == second)
        }
        sample("final")
        trace.add("outcome",["epoch":epoch,"advancedBeforeResume":advancedBefore,"advanced":advanced,"finished":finished])
    }
}

#endif
