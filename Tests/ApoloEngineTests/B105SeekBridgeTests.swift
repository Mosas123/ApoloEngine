#if B105_SEEK_BRIDGE
import AVFoundation
import AudioToolbox
import CoreMedia
import Foundation
import XCTest
@testable import ApoloEngine

// Diagnostic-only: the original PlaybackStatePolicyAuditTests are unchanged.
final class B105SeekBridgeTests: XCTestCase {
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

    @MainActor func testDecoderBack() async throws { try await run(target:0.4, host:false) }
    @MainActor func testDecoderForward() async throws { try await run(target:2.5, host:false) }
    @MainActor func testHostBack() async throws { try await run(target:0.4, host:true) }
    @MainActor func testHostForward() async throws { try await run(target:2.5, host:true) }

    @MainActor private func run(target:Double, host:Bool) async throws {
        let trace = Trace()
        var noFlush = false
        #if B105_SEEK_NO_EXTRA_FLUSH
        noFlush = true
        #endif
        let scenario = (host ? "host" : "decoder") + (target == 0.4 ? "back" : "forward")
        defer {
            let payload:[String:Any] = ["schema":"B105SeekBridgeTrace.v1","scenario":scenario,
                "pid":Int(getpid()),"noFlush":noFlush,"target":target,"rows":trace.snapshot()]
            do {
                let data=try JSONSerialization.data(withJSONObject:payload,options:[.sortedKeys])
                let a=XCTAttachment(data:data,uniformTypeIdentifier:"public.json")
                a.name="B105SeekBridgeTrace"; a.lifetime = .keepAlways; add(a)
            } catch { XCTFail("Trace serialization: \(error)") }
        }
        let file=try Self.fixture()
        defer { try? FileManager.default.removeItem(at:file) }
        if !host {
            let decoder=AudioDecoder()
            defer { decoder.close() }
            try decoder.open(url:file,httpHeaders:[:])
            var initial=0
            for _ in 0..<1024 {
                guard let b=try decoder.readNextBuffer() else { break }
                initial += CMSampleBufferGetNumSamples(b)
            }
            XCTAssertEqual(initial,144000)
            XCTAssertNil(try decoder.readNextBuffer())
            trace.add("initialEOF",["frames":initial])
            decoder.b105SeekObserver = { event in trace.add("decoderEvent",["event":event]) }
            trace.add("seekEnter")
            try decoder.seek(to:target)
            trace.add("seekReturn")
            var total=0, ended=false
            for _ in 0..<1024 {
                guard let b=try decoder.readNextBuffer() else { ended=true; break }
                let frames=CMSampleBufferGetNumSamples(b)
                let pts=CMSampleBufferGetPresentationTimeStamp(b)
                trace.add("pcm",["ptsValue":pts.value,"ptsScale":pts.timescale,"frames":frames])
                total += frames
            }
            let repeatedEOF=try decoder.readNextBuffer() == nil
            trace.add("outcome",["frames":total,"eof":ended,"repeatedEOF":repeatedEOF])
            XCTAssertTrue(ended && repeatedEOF)
            return
        }
        let engine=ApoloEngine(managesSystemMediaControls:false,managesAudioSession:false)
        engine.setDiagnosticHandler { trace.add("diagnostic",["event":$0]) }
        defer { engine.stop(); engine.setDiagnosticHandler(nil) }
        func sample(_ kind:String) {
            let c=engine.currentTime
            trace.add(kind,["clock":c.isFinite ? c as Any : NSNull(),"epoch":engine.loadEpoch,
                "state":String(describing:engine.state),"route":String(describing:engine.diagnostics.route),
                "track":engine.currentTrack?.url == file])
        }
        func events(_ prefix:String, epoch:UInt64) -> [[String:Any]] {
            trace.snapshot().filter { row in
                guard let e=row["event"] as? String else { return false }
                return e.hasPrefix(prefix+" ") && e.split(separator:" ").contains { $0 == "epoch=\(epoch)" }
            }
        }
        try await engine.load(url:file)
        sample("loadReturn")
        let epoch=engine.loadEpoch
        XCTAssertEqual(engine.diagnostics.route,.libavcodec)
        let eof=try await waitUntil(seconds:10) { !events("renderer.decoderEOF",epoch:epoch).isEmpty }
        guard eof, engine.currentTime < 2.9, engine.state != .finished else { XCTFail("Post-EOF coverage missed"); return }
        sample("eofObserved")
        sample("pauseEnter"); engine.pause(); sample("pauseReturn")
        let paused=try await waitUntil { engine.state == .paused && !events("b105.engine.callbackApplied callbackEpoch=\(epoch) value=paused",epoch:epoch).isEmpty }
        guard paused else { XCTFail("Pause not applied"); return }
        sample("pauseObserved")
        let firstCount=events("renderer.firstPCM",epoch:epoch).count
        sample("seekEnter"); await engine.seek(to:target); sample("seekReturn")
        let reprime=try await waitUntil(seconds:8) { events("renderer.firstPCM",epoch:epoch).count > firstCount }
        sample("seekObserved")
        // Do not hide the expected original failure; continue to sample it
        // without adding Play until the same observation deadline.
        let end=ProcessInfo.processInfo.systemUptime+1.5
        repeat {
            sample("holdPoll")
            if ProcessInfo.processInfo.systemUptime>=end { break }
            try await Task.sleep(for:.milliseconds(20))
        } while true
        sample("holdEnd")
        let resumeNS=DispatchTime.now().uptimeNanoseconds
        sample("resumeEnter"); engine.play(); sample("resumeReturn")
        let finished=try await waitUntil(seconds:10) {
            sample("resumePoll")
            return engine.state == .finished && events("b105.engine.callbackApplied callbackEpoch=\(epoch) value=finished",epoch:epoch).contains { ($0["ns"] as? UInt64 ?? 0)>=resumeNS }
        }
        sample("final")
        trace.add("outcome",["epoch":epoch,"reprime":reprime,"finished":finished])
        // A successful diagnostic trace is not an assertion of seek correctness.
    }
}
#endif
