#if B105_ORDER_TEST
import AVFoundation
import AudioToolbox
import CoreMedia
import Foundation
import XCTest
@testable import ApoloEngine

// Diagnostic-only: the original PlaybackStatePolicyAuditTests are unchanged.
final class B105EnqueueOrderTests: XCTestCase {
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

    @MainActor func testSingle() async throws { try await run(successor:false) }
    @MainActor func testSuccessor() async throws { try await run(successor:true) }
    @MainActor private func run(successor:Bool) async throws {
        let trace=Trace()
        var after=false, delay=false
        #if B105_RATE_AFTER_ENQUEUE
        after=true
        #endif
        #if B105_SYNTHETIC_DELAY
        delay=true
        #endif
        defer {
            let payload:[String:Any]=["schema":"B105EnqueueOrderTrace.v1","scenario":successor ? "successor":"single",
                "pid":Int(getpid()),"after":after,"delay":delay,"rows":trace.snapshot()]
            do {
                let data=try JSONSerialization.data(withJSONObject:payload,options:[.sortedKeys])
                let a=XCTAttachment(data:data,uniformTypeIdentifier:"public.json")
                a.name="B105EnqueueOrderTrace"; a.lifetime = .keepAlways; add(a)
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
        sample("loadEnter")
        try await engine.load(url:first)
        sample("loadReturn")
        let epoch=engine.loadEpoch
        XCTAssertEqual(engine.diagnostics.route,.libavcodec)
        XCTAssertEqual(engine.currentTrack?.url,first)
        if successor {
            sample("queueEnter")
            await engine.enqueueNext(ApoloTrack(url:second))
            sample("queueReturn")
        }
        let finished=try await waitUntil(seconds:25) {
            sample("poll")
            return engine.state == .finished && engine.currentTrack?.url == (successor ? second:first)
        }
        sample("final")
        trace.add("outcome",["epoch":epoch,"finished":finished])
        // Incomplete playback is an outcome, not evidence of success.
    }
}
#endif
