import Foundation
import XCTest
@testable import ApoloEngine

/// Observe intent, first PCM, public state and clock separately.
final class FiniteStateMatrixAuditTests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["APOLO_G0_FINITE_STATE"] == "1")
    }

    private final class Trace: @unchecked Sendable {
        private let lock = NSLock()
        private var events = [String]()
        func record(_ line: String) {
            guard line.hasPrefix("renderer.firstPCM ") else { return }
            lock.lock()
            events.append(line)
            print("G0_FINITE_STATE_PCM ns=\(DispatchTime.now().uptimeNanoseconds) \(line)")
            lock.unlock()
        }
        func first(_ epoch: UInt64) -> String? {
            lock.lock()
            defer { lock.unlock() }
            return events.first { $0.hasPrefix("renderer.firstPCM epoch=\(epoch) ") }
        }
    }

    @MainActor private func wait(_ seconds: Double, _ predicate: () -> Bool) async throws -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        while !predicate() && ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        return predicate()
    }

    @MainActor private func run(_ scenario: String) async throws {
        let local = try XCTUnwrap(Bundle.module.url(
            forResource: "seek_1000_no_table", withExtension: "flac",
            subdirectory: "Fixtures/G0/RealSeek"))
        let endpoint = G0R15EndpointState()
        endpoint.configure(payload: try Data(contentsOf: local), range: false)
        let server = try G0R15LoopbackServer(endpoint: endpoint, delayMS: 3000)
        defer { server.stop() }
        let engine = ApoloEngine(managesSystemMediaControls: false, managesAudioSession: false)
        let trace = Trace()
        engine.setDiagnosticHandler { trace.record($0) }
        defer { engine.setDiagnosticHandler(nil); engine.stop() }
        func phase(_ name: String) {
            print("G0_FINITE_STATE_PHASE scenario=\(scenario) phase=\(name) ns=\(DispatchTime.now().uptimeNanoseconds) epoch=\(engine.loadEpoch) state=\(engine.state) clock=\(engine.currentTime) elapsed=\(engine.elapsed)")
        }
        let pending = Task { @MainActor in try await engine.load(url: server.url) }
        defer { pending.cancel() }
        guard try await wait(10, { !endpoint.snapshot().isEmpty }),
              engine.state == .loading, engine.currentTrack?.url == server.url else {
            XCTFail("Pending load prerequisite"); return
        }
        let originalEpoch = engine.loadEpoch
        phase("probePending")
        let expectsPause = scenario == "pause" || scenario == "playPause"
        switch scenario {
        case "autoplay": break
        case "pause": engine.pause(); phase("pause")
        case "pausePlay": engine.pause(); phase("pause"); engine.play(); phase("play")
        case "playPause": engine.play(); phase("play"); engine.pause(); phase("pause")
        case "stop": engine.stop(); phase("stop")
        case "replace": try await engine.load(url: local); phase("replace")
        default: XCTFail("Unknown scenario"); return
        }
        let commandEpoch = engine.loadEpoch
        try await pending.value
        phase("oldLoadReturned")
        if scenario == "stop" {
            try await Task.sleep(for: .milliseconds(500))
            phase("settled")
            XCTAssertNotEqual(commandEpoch, originalEpoch)
            XCTAssertEqual(engine.loadEpoch, commandEpoch)
            XCTAssertNil(engine.currentTrack)
            XCTAssertEqual(engine.state, .idle)
            XCTAssertEqual(engine.elapsed, 0)
            XCTAssertNil(trace.first(originalEpoch))
            print("G0_FINITE_STATE_RESULT scenario=stop expected=idle state=\(engine.state) stalePCM=\(trace.first(originalEpoch) != nil) sameEpoch=\(engine.loadEpoch == commandEpoch) identityOK=\(engine.currentTrack == nil)")
            return
        }
        let expectedURL = scenario == "replace" ? local : server.url
        XCTAssertEqual(engine.currentTrack?.url, expectedURL)
        XCTAssertEqual(engine.loadEpoch, commandEpoch)
        XCTAssertEqual(engine.diagnostics.route, .libavcodec)
        XCTAssertEqual(originalEpoch != commandEpoch, scenario == "replace")
        let firstPCM = try await wait(20, { trace.first(commandEpoch) != nil })
        guard firstPCM else { XCTFail("First PCM prerequisite not observed"); return }
        phase("firstPCMObserved")
        let start = engine.currentTime
        var lastState = engine.state
        let observationEnd = ProcessInfo.processInfo.systemUptime + 1.0
        while ProcessInfo.processInfo.systemUptime < observationEnd {
            if engine.state != lastState {
                phase("stateObserved")
                lastState = engine.state
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        phase("beforeExplicitPlay")
        let beforeState = engine.state
        let beforeClock = engine.currentTime
        let clockDelta = beforeClock - start
        let advanced = clockDelta >= 0.1
        let pausedClock = abs(clockDelta) <= 0.05 && beforeClock <= 0.05
        let matches = expectsPause ? beforeState == .paused && pausedClock : beforeState == .playing && advanced
        let firstWantsPlay = trace.first(commandEpoch)?.contains("wantsPlay=true") == true
        let stalePCM = scenario == "replace" && trace.first(originalEpoch) != nil
        XCTAssertFalse(stalePCM)
        guard beforeState != .finished else {
            XCTFail("Track finished before explicit Play control"); return
        }
        engine.play()
        phase("explicitPlay")
        let explicitPlaying = try await wait(15, { engine.state == .playing && engine.currentTime >= 0.1 })
        XCTAssertTrue(explicitPlaying)
        phase("playingObserved")
        let finished = try await wait(25, { engine.state == .finished })
        XCTAssertTrue(finished)
        phase("finishedObserved")
        XCTAssertEqual(engine.loadEpoch, commandEpoch)
        XCTAssertEqual(engine.currentTrack?.url, expectedURL)
        print("G0_FINITE_STATE_RESULT scenario=\(scenario) expected=\(expectsPause ? "paused" : "playing") firstWantsPlay=\(firstWantsPlay) beforeState=\(beforeState) beforeClock=\(beforeClock) clockDelta=\(clockDelta) advanced=\(advanced) intentMatches=\(matches) explicitPlaying=\(explicitPlaying) finished=\(finished) stalePCM=\(stalePCM) sameEpoch=\(engine.loadEpoch == commandEpoch) identityOK=\(engine.currentTrack?.url == expectedURL)")
    }

    @MainActor func testAutoplay() async throws { try await run("autoplay") }
    @MainActor func testPause() async throws { try await run("pause") }
    @MainActor func testPausePlay() async throws { try await run("pausePlay") }
    @MainActor func testPlayPause() async throws { try await run("playPause") }
    @MainActor func testStop() async throws { try await run("stop") }
    @MainActor func testReplace() async throws { try await run("replace") }
}
