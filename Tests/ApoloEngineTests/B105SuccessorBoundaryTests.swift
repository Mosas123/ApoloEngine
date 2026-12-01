#if B105_SUCCESSOR_TEST
import AVFoundation
import AudioToolbox
import CoreMedia
import Foundation
import XCTest
@testable import ApoloEngine

// Diagnostic-only: the original PlaybackStatePolicyAuditTests are unchanged.
final class B105SuccessorBoundaryTests: XCTestCase {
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

    @MainActor func testEarly() async throws { try await run("early") }
    @MainActor func testLate() async throws { try await run("late") }
    @MainActor func testLatePaused() async throws { try await run("latepaused") }
    @MainActor func testStopPending() async throws { try await run("stoppending") }

    @MainActor private func run(_ scenario:String) async throws {
        let trace=Trace()
        var noJump=false, clockBoundary=false
        #if B105_SUCCESSOR_NO_JUMP
        noJump=true
        #endif
        #if B105_SUCCESSOR_CLOCK
        clockBoundary=true
        #endif
        defer {
            let payload:[String:Any]=["schema":"B105SuccessorTrace.v1","scenario":scenario,"pid":Int(getpid()),
                "noJump":noJump,"clockBoundary":clockBoundary,"rows":trace.snapshot()]
            do {
                let data=try JSONSerialization.data(withJSONObject:payload,options:[.sortedKeys])
                let a=XCTAttachment(data:data,uniformTypeIdentifier:"public.json")
                a.name="B105SuccessorTrace"; a.lifetime = .keepAlways; add(a)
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
                "track":engine.currentTrack?.url == first ? "first" : (engine.currentTrack?.url == second ? "second" : "other")])
        }
        func seen(_ prefix:String, epoch:UInt64) -> Bool {
            trace.snapshot().contains { row in
                guard let e=row["event"] as? String else { return false }
                return e.hasPrefix(prefix+" ") && e.split(separator:" ").contains { $0 == "epoch=\(epoch)" }
            }
        }
        try await engine.load(url:first)
        sample("loadReturn")
        let epoch=engine.loadEpoch
        XCTAssertEqual(engine.currentTrack?.url,first)
        XCTAssertEqual(engine.diagnostics.route,.libavcodec)
        if scenario != "early" {
            let eof=try await waitUntil(seconds:10) { seen("renderer.decoderEOF",epoch:epoch) }
            guard eof,engine.currentTime<2.9,engine.state != .finished else { XCTFail("Late enqueue coverage missed"); return }
            sample("eofObserved")
            if scenario != "late" {
                sample("pauseEnter"); engine.pause(); sample("pauseReturn")
                let paused=try await waitUntil { engine.state == .paused && seen("b105.engine.callbackApplied callbackEpoch=\(epoch) value=paused",epoch:epoch) }
                guard paused else { XCTFail("Pause callback absent"); return }
                sample("pauseObserved")
            }
        }
        sample("queueEnter"); await engine.enqueueNext(ApoloTrack(url:second)); sample("queueReturn")
        let prepared=try await waitUntil(seconds:10) { seen("b105.host.successorPrepared",epoch:epoch) }
        guard prepared else { XCTFail("Successor preparation absent"); return }
        sample("preparedObserved")
        if scenario == "stoppending" {
            sample("stopEnter"); engine.stop(); sample("stopReturn")
            let end=ProcessInfo.processInfo.systemUptime+2.0
            repeat {
                sample("stopPoll")
                if ProcessInfo.processInfo.systemUptime>=end { break }
                try await Task.sleep(for:.milliseconds(20))
            } while true
            sample("final")
            trace.add("outcome",["epoch":epoch,"finalEpoch":engine.loadEpoch,"idle":engine.state == .idle])
            return
        }
        if scenario == "latepaused" {
            let end=ProcessInfo.processInfo.systemUptime+1.5
            repeat {
                sample("holdPoll")
                if ProcessInfo.processInfo.systemUptime>=end { break }
                try await Task.sleep(for:.milliseconds(20))
            } while true
            sample("holdEnd"); sample("resumeEnter"); engine.play(); sample("resumeReturn")
        }
        let advanced=try await waitUntil(seconds:12) {
            sample("advancePoll")
            return engine.currentTrack?.url == second
        }
        sample("advanceObserved")
        let finished=try await waitUntil(seconds:12) {
            sample("finishPoll")
            return engine.currentTrack?.url == second && engine.state == .finished
        }
        sample("final")
        trace.add("outcome",["epoch":epoch,"advanced":advanced,"finished":finished])
    }
}
#endif
