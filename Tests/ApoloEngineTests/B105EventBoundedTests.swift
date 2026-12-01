#if B105_EVENT_BOUNDED
import AVFoundation
import Foundation
import XCTest
@testable import ApoloEngine

// Diagnostic-only: the original PlaybackStatePolicyAuditTests are unchanged.
final class B105EventBoundedTests: XCTestCase {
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

    @MainActor func testFreshDefault() async throws { try await run(warm: false, action: "default") }
    @MainActor func testFreshPause() async throws { try await run(warm: false, action: "pause") }
    @MainActor func testWarmDefault() async throws { try await run(warm: true, action: "default") }
    @MainActor func testWarmPause() async throws { try await run(warm: true, action: "pause") }
    @MainActor func testFreshPausePlay() async throws { try await run(warm: false, action: "pauseplay") }
    @MainActor func testWarmPausePlay() async throws { try await run(warm: true, action: "pauseplay") }
    @MainActor func testFreshStop() async throws { try await run(warm: false, action: "stop") }
    @MainActor func testWarmReplace() async throws { try await run(warm: true, action: "replace") }

    @MainActor func testFreshShortPause() async throws { try await run(warm: false, action: "shortpause") }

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

    @MainActor private func run(warm: Bool, action: String) async throws {
        let trace = Trace()
        let scenario = (warm ? "warm" : "fresh") + "-" + action
        var intentFix = false
        var stateFix = false
        #if B105_FIX_INTENT
        intentFix = true
        #endif
        #if B105_FIX_STATE
        stateFix = true
        #endif
        defer {
            let payload: [String: Any] = ["schema": "B105EventBoundedTrace.v1", "scenario": scenario,
                "pid": Int(getpid()), "rows": trace.snapshot(), "intentFix": intentFix, "stateFix": stateFix]
            do {
                let bytes = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
                let attachment = XCTAttachment(data: bytes, uniformTypeIdentifier: "public.json")
                attachment.name = "B105EventBoundedTrace"
                attachment.lifetime = .keepAlways
                add(attachment)
            } catch {
                XCTFail("Cannot serialize intent trace: \(error)")
            }
        }
        let file = try Self.fixture(short: action == "shortpause")
        defer { try? FileManager.default.removeItem(at: file) }
        let endpoint = G0R15EndpointState()
        endpoint.configure(payload: try Data(contentsOf: file), range: false)
        let server = try G0R15LoopbackServer(endpoint: endpoint, delayMS: 1000)
        defer { server.stop() }
        let engine = ApoloEngine(managesSystemMediaControls: false, managesAudioSession: false)
        engine.setDiagnosticHandler { event in trace.add("diagnostic", ["event": event]) }
        defer { engine.stop(); engine.setDiagnosticHandler(nil) }
        func sample(_ kind: String) {
            let clock = engine.currentTime
            trace.add(kind, ["epoch": engine.loadEpoch, "state": String(describing: engine.state),
                "route": String(describing: engine.diagnostics.route), "clock": clock.isFinite ? clock as Any : NSNull(),
                "target": engine.currentTrack?.url == server.url])
        }
        if warm {
            try await engine.load(url: file)
            let oldEpoch = engine.loadEpoch
            let oldReady = try await waitUntil {
                trace.snapshot().contains { r in
                    (r["event"] as? String)?.hasPrefix("renderer.firstPCM epoch=\(oldEpoch) ") == true
                }
            }
            XCTAssertTrue(oldReady)
            XCTAssertEqual(engine.diagnostics.route, .libavcodec)
            guard oldReady, engine.diagnostics.route == .libavcodec else { return }
            engine.pause()
            let oldPaused = try await waitUntil { engine.state == .paused }
            XCTAssertTrue(oldPaused)
            guard oldPaused else { return }
            sample("warmPaused")
        }
        sample("beforeLoad")
        let load = Task { @MainActor in
            sample("loadEnter")
            try await engine.load(url: server.url)
            sample("loadReturn")
        }
        defer { load.cancel() }
        let requested = try await waitUntil { !endpoint.snapshot().isEmpty }
        guard requested else {
            server.stop()
            _ = try? await load.value
            XCTFail("Expected pending finite probe")
            return
        }
        sample("probeRequested")
        XCTAssertEqual(engine.state, .loading)
        XCTAssertEqual(engine.currentTrack?.url, server.url)
        let targetEpoch = engine.loadEpoch
        if action == "pause" || action == "pauseplay" || action == "shortpause" {
            sample("pauseEnter")
            engine.pause()
            sample("pauseReturn")
            if action == "pauseplay" {
                sample("probePlayEnter")
                engine.play()
                sample("probePlayReturn")
            }
        }
        if action == "stop" || action == "replace" {
            sample("invalidateEnter")
            let replacement = action == "replace" ? try Self.fixture() : nil
            defer { if let replacement { try? FileManager.default.removeItem(at: replacement) } }
            if let replacement {
                try await engine.load(url: replacement)
                XCTAssertEqual(engine.currentTrack?.url, replacement)
                XCTAssertEqual(engine.diagnostics.route, .libavcodec)
            } else {
                engine.stop()
            }
            sample("invalidateReturn")
            try await load.value
            sample("final")
            XCTAssertGreaterThan(engine.loadEpoch, targetEpoch)
            XCTAssertNotEqual(engine.currentTrack?.url, server.url)
            if action == "stop" { XCTAssertEqual(engine.state, .idle) }
            trace.add("outcome", ["epoch": targetEpoch, "finalEpoch": engine.loadEpoch,
                "invalidated": true, "explicitPlay": false, "finished": false])
            return
        }
        try await load.value
        XCTAssertEqual(engine.diagnostics.route, .libavcodec)
        XCTAssertEqual(engine.currentTrack?.url, server.url)
        XCTAssertEqual(engine.loadEpoch, targetEpoch)
        // Observe autonomous behavior before any recovery Play. Keep deadline misses.
        let expectsPause = action == "pause" || action == "shortpause"
        let deadline = ProcessInfo.processInfo.systemUptime + 8
        var enqueueObservedAt: Double?
        var reason = "deadline"
        repeat {
            sample("beforePlayPoll")
            let now = ProcessInfo.processInfo.systemUptime
            if enqueueObservedAt == nil && trace.snapshot().contains(where: {
                ($0["event"] as? String)?.hasPrefix("b105.host.firstEnqueueReturn epoch=\(targetEpoch) ") == true
            }) { enqueueObservedAt = now; sample("enqueueObserved") }
            if expectsPause, let seen = enqueueObservedAt, now - seen >= 1.5 {
                reason = "postEnqueueHold"; break
            }
            if !expectsPause && engine.state == .finished {
                reason = "autonomousFinished"; break
            }
            if now >= deadline { break }
            try await Task.sleep(for: .milliseconds(20))
        } while true
        sample("autonomousEnd")
        let autonomousFinished = engine.state == .finished
        let recoveryIssued = expectsPause || !autonomousFinished
        var explicit = false
        if recoveryIssued {
            sample("playEnter")
            engine.play()
            sample("playReturn")
            explicit = try await waitUntil {
                sample("afterPlayPoll")
                return engine.state == .playing && engine.currentTime >= 0.1
            }
        }
        let finished = try await waitUntil {
            sample("finishPoll")
            return engine.state == .finished
        }
        sample("final")
        trace.add("outcome", ["epoch": targetEpoch, "explicitPlay": explicit, "finished": finished,
            "autonomousFinished": autonomousFinished, "recoveryIssued": recoveryIssued,
            "observationReason": reason, "expectsPause": expectsPause])
        // Outcomes remain diagnostic, not a relaxation of the existing strict CI.
    }
}

#endif
