#if G0_GAIN_FLOW
import Foundation
import CryptoKit
import XCTest
@testable import ApoloEngine

final class G0GainFlowTests: XCTestCase {
    private final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var rows: [String] = []
        func add(_ value: String) { lock.lock(); rows.append(value); lock.unlock() }
        func firstPCM(_ epoch: UInt64) -> Bool {
            lock.lock(); defer { lock.unlock() }
            return rows.contains { $0.hasPrefix("renderer.firstPCM epoch=\(epoch) ") }
        }
    }
    @MainActor func testPropagation() async throws {
        let names = ["tagged.flac","plain.flac","native.m4a","extreme.flac"]
        let block = ProcessInfo.processInfo.environment["APOLO_G0_GAIN_BLOCK"] ?? ""
        XCTAssertTrue(block == "1" || block == "2")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        var urls: [String:URL] = [:]
        for (i,name) in names.enumerated() {
            let text = try XCTUnwrap(ProcessInfo.processInfo.environment["APOLO_G0_GAIN_FIXTURE_\(i)"])
            let bytes = try XCTUnwrap(Data(base64Encoded:text))
            let url = root.appendingPathComponent(name)
            try bytes.write(to:url)
            urls[name] = url
            let hash = SHA256.hash(data:bytes).map { String(format:"%02x",$0) }.joined()
            print("G0_GAIN_FIXTURE name=\(name) sha256=\(hash)")
        }
        let expected: [String:Double] = ["tagged.flac":6,"native.m4a":-6,"extreme.flac":800]
        for name in (block == "1" ? names : Array(names.reversed())) {
            let info = try MediaProbe.probe(url:try XCTUnwrap(urls[name]))
            let actual = info.trackGainDB
            print("G0_GAIN_PROBE name=\(name) tag=\(actual.map { String($0) } ?? "nil") codec=\(info.audioTracks.first?.codec ?? "none")")
            XCTAssertEqual(actual,expected[name],name)
        }
        let engine = ApoloEngine(managesSystemMediaControls:false,managesAudioSession:false)
        let events = Events()
        engine.setDiagnosticHandler { events.add($0) }
        defer { engine.stop(); engine.setDiagnosticHandler(nil) }
        engine.equalizer = EqualizerSettings(preampDB:1)
        engine.limiterEnabled = false
        engine.trackGainDB = 2
        // All three playback fixtures use bounded gains. The extreme tag is
        // probed only; never pass it into an active renderer.
        for name in ["tagged.flac","plain.flac","native.m4a"] {
            let url = try XCTUnwrap(urls[name])
            print("G0_GAIN_LOAD_BEGIN name=\(name)")
            try await engine.load(url:url)
            let epoch = engine.loadEpoch
            let native = name == "native.m4a"
            XCTAssertEqual(engine.diagnostics.route,native ? .avPlayer : .libavcodec)
            XCTAssertEqual(engine.currentTrack?.url,url)
            XCTAssertEqual(engine.media?.trackGainDB,native ? nil : expected[name])
            if !native {
                let deadline = ProcessInfo.processInfo.systemUptime + 12
                while !events.firstPCM(epoch) && ProcessInfo.processInfo.systemUptime < deadline {
                    try await Task.sleep(for:.milliseconds(20))
                }
                XCTAssertTrue(events.firstPCM(epoch),"first PCM \(name)")
            }
            print("G0_GAIN_LOAD_END name=\(name) epoch=\(epoch) route=\(engine.diagnostics.route) firstPCM=\(events.firstPCM(epoch))")
            // Deliberate Stop/reload; not a gapless transition test.
            engine.stop()
        }
        print("G0_GAIN_FLOW_SUMMARY probes=4 loads=3")
    }
}
#endif
