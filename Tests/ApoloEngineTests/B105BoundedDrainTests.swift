#if B105_BOUNDED_DRAIN_TEST
import AVFoundation
import AudioToolbox
import CoreMedia
import Foundation
import XCTest
@testable import ApoloEngine

// Diagnostic-only: the original PlaybackStatePolicyAuditTests are unchanged.
final class B105BoundedDrainTests: XCTestCase {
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

    @MainActor func testHealthy() async throws { try await run("Healthy") }
    @MainActor func testTransient() async throws { try await run("Transient") }
    @MainActor func testNaNPersist() async throws { try await run("NaNPersist") }
    @MainActor func testPosInfPersist() async throws { try await run("PosInfPersist") }
    @MainActor func testNegInfPersist() async throws { try await run("NegInfPersist") }
    @MainActor func testStallPersist() async throws { try await run("StallPersist") }
    @MainActor func testProgress() async throws { try await run("Progress") }
    @MainActor func testPauseResume() async throws { try await run("PauseResume") }
    @MainActor func testStop() async throws { try await run("Stop") }
    @MainActor func testReplace() async throws { try await run("Replace") }
    @MainActor private func run(_ mode:String) async throws {
        let trace=Trace()
        B105DrainClockSeam.shared.configure(mode)
        defer {
            let payload:[String:Any]=["schema":"B105BoundedDrainTrace.v1","scenario":mode,
                "pid":Int(getpid()),"rows":trace.snapshot()]
            do {
                let data=try JSONSerialization.data(withJSONObject:payload,options:[.sortedKeys])
                let a=XCTAttachment(data:data,uniformTypeIdentifier:"public.json")
                a.name="B105BoundedDrainTrace"; a.lifetime = .keepAlways; add(a)
            } catch { XCTFail("Trace serialization: \(error)") }
        }
        let first=try Self.fixture(), second=try Self.fixture()
        defer { try? FileManager.default.removeItem(at:first); try? FileManager.default.removeItem(at:second) }
        let engine=ApoloEngine(managesSystemMediaControls:false,managesAudioSession:false)
        engine.setDiagnosticHandler { trace.add("diagnostic",["event":$0]) }
        defer { engine.stop(); engine.setDiagnosticHandler(nil) }
        func sample(_ kind:String) {
            let c=engine.currentTime
            trace.add(kind,["clock":c.isFinite ? c as Any : NSNull(),"epoch":engine.loadEpoch,
                "state":String(describing:engine.state),"route":String(describing:engine.diagnostics.route),
                "track":engine.currentTrack?.url == first ? "first" : (engine.currentTrack?.url == second ? "second":"other")])
        }
        func terminal() -> Bool {
            if case .failed = engine.state { return true }
            return engine.state == .finished
        }
        sample("loadEnter")
        try await engine.load(url:first)
        sample("loadReturn")
        let epoch=engine.loadEpoch
        XCTAssertEqual(engine.diagnostics.route,.libavcodec)
        XCTAssertEqual(engine.currentTrack?.url,first)
        func eventCount(_ prefix:String) -> Int {
            trace.snapshot().filter {
                guard let e=$0["event"] as? String else { return false }
                let identity = prefix == "b105.host.drainDiscard" ? "targetEpoch=\(epoch)" : "epoch=\(epoch)"
                return e.hasPrefix(prefix+" ") && e.split(separator:" ").contains { String($0) == identity }
            }.count
        }
        let covered=try await waitUntil(seconds:25) {
            sample("poll")
            return eventCount("b105.host.drainSeam") >= 1
        }
        XCTAssertTrue(covered,"Required seam observation absent")
        sample("covered")
        if mode == "Stop" {
            engine.stop()
            sample("stopReturn")
            _=try await waitUntil(seconds:4) {
                sample("postStopPoll")
                return eventCount("b105.host.drainDiscard") > 0
            }
        } else if mode == "Replace" {
            sample("replaceEnter")
            try await engine.load(url:second)
            sample("replaceReturn")
            _=try await waitUntil(seconds:18) {
                sample("poll")
                return terminal()
            }
        } else if mode == "PauseResume" {
            engine.pause()
            sample("pauseReturn")
            _=try await waitUntil(seconds:3) {
                sample("poll")
                return engine.state == .paused
            }
            sample("paused")
            try await Task.sleep(for: .seconds(2))
            sample("pauseHeld")
            B105DrainClockSeam.shared.configure("Healthy")
            engine.play()
            sample("playReturn")
            _=try await waitUntil(seconds:18) {
                sample("poll")
                return terminal()
            }
        } else {
            _=try await waitUntil(seconds:18) {
                sample("poll")
                return terminal()
            }
        }
        sample("final")
        trace.add("outcome",["epoch":epoch,"covered":covered,"finished":engine.state == .finished])
    }
}
#endif
