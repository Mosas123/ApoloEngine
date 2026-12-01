#if B105_CLOCK_FINISH_TEST
import AVFoundation
import Foundation
import XCTest
@testable import ApoloEngine

// Diagnostic-only: the original PlaybackStatePolicyAuditTests are unchanged.
final class B105ClockFinishTests: XCTestCase {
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

    @MainActor func testShortPause() async throws { try await run(action: "shortpause") }
    @MainActor func testNearEOF() async throws { try await run(action: "neareof") }
    @MainActor func testResumeEarly() async throws { try await run(action: "resumeearly") }
    @MainActor func testStop() async throws { try await run(action: "stop") }
    @MainActor func testReplace() async throws { try await run(action: "replace") }
    @MainActor func testAutoplay() async throws { try await run(action: "autoplay") }
    @MainActor func testShortAutoplay() async throws { try await run(action: "shortautoplay") }
    @MainActor func testLocalPause() async throws { try await run(action: "localpause") }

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

    @MainActor private func run(action: String) async throws {
        let trace = Trace()
        var clockFix = false
        #if B105_FINISH_CLOCK
        clockFix = true
        #endif
        defer {
            let payload: [String: Any] = ["schema": "B105ClockFinishTrace.v1",
                "scenario": action, "pid": Int(getpid()), "clockFix": clockFix, "rows": trace.snapshot()]
            do {
                let bytes = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
                let attachment = XCTAttachment(data: bytes, uniformTypeIdentifier: "public.json")
                attachment.name = "B105ClockFinishTrace"
                attachment.lifetime = .keepAlways
                add(attachment)
            } catch { XCTFail("Cannot serialize clock-finish trace: \(error)") }
        }
        let short = action == "shortpause" || action == "shortautoplay"
        let file = try Self.fixture(short: short)
        defer { try? FileManager.default.removeItem(at: file) }
        let endpoint = G0R15EndpointState()
        endpoint.configure(payload: try Data(contentsOf: file), range: false)
        let server = try G0R15LoopbackServer(endpoint: endpoint, delayMS: 1000)
        defer { server.stop() }
        let target = action == "localpause" ? file : server.url
        let engine = ApoloEngine(managesSystemMediaControls: false, managesAudioSession: false)
        engine.setDiagnosticHandler { event in trace.add("diagnostic", ["event": event]) }
        defer { engine.stop(); engine.setDiagnosticHandler(nil) }
        func sample(_ kind: String) {
            let clock = engine.currentTime
            trace.add(kind, ["epoch": engine.loadEpoch, "state": String(describing: engine.state),
                "route": String(describing: engine.diagnostics.route),
                "clock": clock.isFinite ? clock as Any : NSNull(),
                "target": engine.currentTrack?.url == target])
        }
        func event(_ prefix: String, epoch: UInt64) -> Bool {
            trace.snapshot().contains { r in
                guard let s = r["event"] as? String else { return false }
                return s.hasPrefix(prefix + " ") && s.split(separator: " ").contains { $0 == "epoch=\(epoch)" }
            }
        }
        let load = Task { @MainActor in
            sample("loadEnter")
            try await engine.load(url: target)
            sample("loadReturn")
        }
        defer { load.cancel() }
        if action == "shortpause" {
            let requested = try await waitUntil { !endpoint.snapshot().isEmpty }
            guard requested else { server.stop(); _ = try? await load.value; XCTFail("No pending probe"); return }
            sample("pauseEnter")
            engine.pause()
            sample("pauseReturn")
        }
        try await load.value
        let epoch = engine.loadEpoch
        XCTAssertEqual(engine.currentTrack?.url, target)
        XCTAssertEqual(engine.diagnostics.route, .libavcodec)
        let eof = try await waitUntil(seconds: 10) { event("renderer.decoderEOF", epoch: epoch) }
        guard eof else { XCTFail("No target EOF"); return }
        sample("eofObserved")
        if action == "autoplay" || action == "shortautoplay" {
            let finished = try await waitUntil(seconds: 10) { engine.state == .finished }
            sample("final")
            trace.add("outcome", ["epoch": epoch, "finished": finished, "invalidated": false])
            XCTAssertTrue(finished)
            return
        }
        if action != "shortpause" {
            // Require a real post-EOF, pre-finish pause; do not count late commands.
            guard engine.currentTime < 2.9, engine.state != .finished else {
                XCTFail("EOF pause coverage missed"); return
            }
            sample("pauseEnter")
            engine.pause()
            sample("pauseReturn")
        }
        let paused = try await waitUntil { event("b105.engine.callbackApplied callbackEpoch=\(epoch) value=paused", epoch: epoch) }
        guard paused else { XCTFail("No applied pause callback"); return }
        sample("pauseObserved")
        if action == "stop" || action == "replace" {
            sample("invalidateEnter")
            if action == "stop" { engine.stop() }
            else {
                let next = try Self.fixture()
                defer { try? FileManager.default.removeItem(at: next) }
                try await engine.load(url: next)
                XCTAssertEqual(engine.currentTrack?.url, next)
                // Keep replacement paused, and file alive through observation.
                engine.pause()
                sample("invalidateReturn")
                try await Task.sleep(for: .milliseconds(2700))
                sample("final")
                XCTAssertGreaterThan(engine.loadEpoch, epoch)
                XCTAssertNotEqual(engine.currentTrack?.url, target)
                trace.add("outcome", ["epoch": epoch, "invalidated": true, "finalEpoch": engine.loadEpoch])
                return
            }
            sample("invalidateReturn")
            try await Task.sleep(for: .milliseconds(2700))
            sample("final")
            XCTAssertGreaterThan(engine.loadEpoch, epoch)
            XCTAssertEqual(engine.state, .idle)
            trace.add("outcome", ["epoch": epoch, "invalidated": true, "finalEpoch": engine.loadEpoch])
            return
        }
        let hold = action == "resumeearly" ? 0.10 : (short ? 1.5 : 2.7)
        let deadline = ProcessInfo.processInfo.systemUptime + hold
        repeat {
            sample("pausedPoll")
            if ProcessInfo.processInfo.systemUptime >= deadline { break }
            try await Task.sleep(for: .milliseconds(20))
        } while true
        sample("holdEnd")
        sample("resumeEnter")
        let resumeNS = DispatchTime.now().uptimeNanoseconds
        engine.play()
        sample("resumeReturn")
        let finished = try await waitUntil(seconds: 12) {
            sample("resumePoll")
            let delivered = trace.snapshot().contains { r in
                guard let ns = r["ns"] as? UInt64, ns >= resumeNS,
                      let value = r["event"] as? String else { return false }
                return value.hasPrefix("b105.engine.callbackApplied callbackEpoch=\(epoch) value=finished ")
            }
            return engine.state == .finished && delivered
        }
        sample("final")
        trace.add("outcome", ["epoch": epoch, "finished": finished, "invalidated": false])
        // Policy mismatches remain observable; the validator distinguishes pre/post-resume fire.
    }
}

#endif
