import Foundation
import XCTest
@testable import ApoloEngine

/// Observational finite-source probe cancellation, using real loopback HTTP.
final class FiniteProbeCancellationAuditTests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["APOLO_G0_FINITE_PROBE"] == "1")
    }
    @MainActor private func run(_ command: String, delayMS: Int) async throws {
        let local = try XCTUnwrap(Bundle.module.url(
            forResource: "seek_1000_no_table", withExtension: "flac",
            subdirectory: "Fixtures/G0/RealSeek"))
        let endpoint = G0R15EndpointState()
        endpoint.configure(payload: try Data(contentsOf: local), range: false)
        let server = try G0R15LoopbackServer(endpoint: endpoint, delayMS: delayMS)
        defer { server.stop() }
        let engine = ApoloEngine(managesSystemMediaControls: false, managesAudioSession: false)
        defer { engine.stop() }
        let old = Task { @MainActor in
            do {
                try await engine.load(url: server.url)
                return (true, ProcessInfo.processInfo.systemUptime)
            } catch {
                return (false, ProcessInfo.processInfo.systemUptime)
            }
        }
        defer { old.cancel() }
        let deadline = ProcessInfo.processInfo.systemUptime + 10
        while endpoint.snapshot().isEmpty && ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard !endpoint.snapshot().isEmpty,
              engine.state == .loading, engine.currentTrack?.url == server.url else {
            XCTFail("Expected pending finite probe before command")
            return
        }
        let epoch = engine.loadEpoch
        let started = ProcessInfo.processInfo.systemUptime
        switch command {
        case "cancelOnly": old.cancel()
        case "stopOnly": engine.stop()
        case "replaceOnly": try await engine.load(url: local)
        case "cancelStop": old.cancel(); engine.stop()
        case "normal": break
        default: XCTFail("Unknown command"); return
        }
        let commandEpoch = engine.loadEpoch
        let (normal, ended) = await old.value
        let settleMS = (ended - started) * 1000
        let identity = engine.currentTrack?.url
        let stalePublished = (command == "stopOnly" || command == "cancelStop" || command == "replaceOnly") && identity == server.url
        XCTAssertGreaterThanOrEqual(settleMS, 0)
        XCTAssertEqual(engine.loadEpoch, commandEpoch)
        switch command {
        case "stopOnly", "cancelStop":
            XCTAssertNotEqual(epoch, commandEpoch)
            XCTAssertNil(identity)
            XCTAssertEqual(engine.state, .idle)
            XCTAssertTrue(engine.nextTracks.isEmpty)
        case "replaceOnly":
            XCTAssertNotEqual(epoch, commandEpoch)
            XCTAssertEqual(identity, local)
        case "normal":
            XCTAssertTrue(normal)
            XCTAssertEqual(epoch, commandEpoch)
            XCTAssertEqual(identity, server.url)
            XCTAssertEqual(engine.diagnostics.route, .libavcodec)
        default:
            XCTAssertEqual(epoch, commandEpoch)
        }
        print("G0_FINITE_PROBE command=\(command) delayMS=\(delayMS) normalReturn=\(normal) settleMS=\(settleMS) sameEpoch=\(epoch == commandEpoch) stalePublished=\(stalePublished) remoteCurrent=\(identity == server.url) state=\(engine.state) requests=\(endpoint.snapshot().count)")
    }
    @MainActor func testNormal() async throws { try await run("normal", delayMS: 3000) }
    @MainActor func testCancelOnly() async throws { try await run("cancelOnly", delayMS: 3000) }
    @MainActor func testStopOnly() async throws { try await run("stopOnly", delayMS: 3000) }
    @MainActor func testReplaceOnly() async throws { try await run("replaceOnly", delayMS: 3000) }
    @MainActor func testCancelStop() async throws { try await run("cancelStop", delayMS: 3000) }
}
