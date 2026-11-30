#if B105_INTENT_AUDIT
import AVFoundation
import Foundation
import XCTest
@testable import ApoloEngine

// Diagnostic-only: the original PlaybackStatePolicyAuditTests are unchanged.
final class B105IntentTimelineTests: XCTestCase {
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

    @MainActor func testFreshDefault() async throws { try await run(warm: false, pause: false) }
    @MainActor func testFreshPause() async throws { try await run(warm: false, pause: true) }
    @MainActor func testWarmDefault() async throws { try await run(warm: true, pause: false) }
    @MainActor func testWarmPause() async throws { try await run(warm: true, pause: true) }

    private static func fixture() throws -> URL {
        let rate = 48000, n = rate * 3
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

    @MainActor private func run(warm: Bool, pause: Bool) async throws {
        let trace = Trace()
        let scenario = (warm ? "warm" : "fresh") + (pause ? "-pause" : "-default")
        defer {
            let payload: [String: Any] = ["schema": "B105IntentTrace.v1", "scenario": scenario,
                "pid": Int(getpid()), "rows": trace.snapshot()]
            do {
                let bytes = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
                let attachment = XCTAttachment(data: bytes, uniformTypeIdentifier: "public.json")
                attachment.name = "B105IntentTrace"
                attachment.lifetime = .keepAlways
                add(attachment)
            } catch {
                XCTFail("Cannot serialize intent trace: \(error)")
            }
        }
        let file = try Self.fixture()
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
        if pause {
            sample("pauseEnter")
            engine.pause()
            sample("pauseReturn")
        }
        try await load.value
        XCTAssertEqual(engine.diagnostics.route, .libavcodec)
        XCTAssertEqual(engine.currentTrack?.url, server.url)
        XCTAssertEqual(engine.loadEpoch, targetEpoch)
        // Fixed wall-clock observation window; do not stop at first advancing clock.
        let deadline = ProcessInfo.processInfo.systemUptime + 0.8
        repeat {
            sample("beforePlayPoll")
            if ProcessInfo.processInfo.systemUptime >= deadline { break }
            try await Task.sleep(for: .milliseconds(20))
        } while true
        sample("playEnter")
        engine.play()
        sample("playReturn")
        let explicit = try await waitUntil {
            sample("afterPlayPoll")
            return engine.state == .playing && engine.currentTime >= 0.1
        }
        let finished = try await waitUntil {
            sample("finishPoll")
            return engine.state == .finished
        }
        sample("final")
        trace.add("outcome", ["epoch": targetEpoch, "explicitPlay": explicit, "finished": finished])
        // Outcomes remain diagnostic, not a relaxation of the existing strict CI.
    }
}

#endif
