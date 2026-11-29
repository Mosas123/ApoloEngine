import Foundation
import XCTest
@testable import ApoloEngine

final class B10ExplicitRetryTests: XCTestCase {
    private final class Trace: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String] = []
        func record(_ event: String) {
            guard event.hasPrefix("g0.b10s.") || event.hasPrefix("renderer.firstPCM ") else { return }
            lock.lock(); entries.append(event); lock.unlock()
        }
        func all() -> [String] { lock.lock(); defer { lock.unlock() }; return entries }
    }
    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["APOLO_G0_B10_EXPLICIT_RETRY"] == "1")
    }
    private func fixture(_ name: String) throws -> URL {
        try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "flac", subdirectory: "Fixtures/G0/B10MulticodecReopen"))
    }
    @MainActor private func wait(_ seconds: Double = 60, _ condition: () -> Bool) async -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        repeat {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        } while ProcessInfo.processInfo.systemUptime < deadline
        return condition()
    }
    private func fields(_ line: String) -> [String: String] {
        var result: [String: String] = [:]
        for item in line.split(separator: " ") {
            let pair = item.split(separator: "=", maxSplits: 1)
            if pair.count == 2 { result[String(pair[0])] = String(pair[1]) }
        }
        return result
    }
    private func rows(_ trace: Trace, _ prefix: String) -> [[String: String]] {
        trace.all().filter { $0.hasPrefix(prefix) }.map(fields)
    }

    @MainActor private func run(_ mode: String) async throws {
        let first = try fixture("b10l-first")
        let good = try fixture("b10l-good")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let missing = dir.appendingPathComponent("missing.flac")
        let trace = Trace()
        let engine = ApoloEngine(managesSystemMediaControls: false, managesAudioSession: false)
        engine.setDiagnosticHandler { trace.record($0) }
        defer { engine.stop(); engine.setDiagnosticHandler(nil) }
        engine.limiterEnabled = false
        engine.trackGainDB = 1
        try await engine.load(url: first)
        let epoch = engine.loadEpoch
        XCTAssertEqual(engine.diagnostics.route, .libavcodec)
        let initialPCM = await wait { trace.all().contains { $0.hasPrefix("renderer.firstPCM epoch=\(epoch) ") } }
        XCTAssertTrue(initialPCM)
        await engine.enqueueNext(ApoloTrack(url: missing))
        let initialFailure = await wait {
            let events = trace.all()
            guard let failure = events.firstIndex(where: { $0.hasPrefix("g0.b10s.failure ") }) else { return false }
            return events.dropFirst(failure + 1).contains { $0.hasPrefix("g0.b10s.fire ") }
        }
        XCTAssertTrue(initialFailure)
        await engine.enqueueNext(ApoloTrack(url: good))
        let appended = await wait { self.rows(trace, "g0.b10s.suppressed ").count == 1 }
        XCTAssertTrue(appended)
        let pendingBefore = engine.nextTracks.map { $0.url.lastPathComponent }

        // Runner-only API: no shipping API is changed.
        #if APOLO_G0_EXPLICIT_RETRY_OVERLAY
        if mode == "restored" { try FileManager.default.copyItem(at: good, to: missing) }
        let commands: [(UInt64, UInt64)]
        switch mode {
        case "restored": commands = [(epoch, 1)]
        case "limit": commands = [(epoch, 1), (epoch, 1), (epoch, 1)]
        case "wrongIdentity": commands = [(epoch, 2), (epoch, 1)]
        case "staleEpoch": commands = [(epoch &- 1, 1), (epoch, 1)]
        case "clear": engine.clearQueue(); commands = [(epoch, 1)]
        case "stop": engine.stop(); commands = [(epoch, 1)]
        default: XCTFail("unknown mode"); commands = []
        }
        var commandCoverage: [Bool] = []
        for (requestedEpoch, id) in commands {
            let decisions = rows(trace, "g0.b10s.retry ").count
            let failures = rows(trace, "g0.b10s.failure ").count
            let fires = rows(trace, "g0.b10s.fire ").count
            engine.g0RetryHead(epoch: requestedEpoch, reservation: id)
            let observed = await wait {
                let entries = self.rows(trace, "g0.b10s.retry ")
                guard entries.count > decisions, let last = entries.last else { return false }
                if last["decision"] != "admit" { return true }
                let newFires = self.rows(trace, "g0.b10s.fire ")
                if self.rows(trace, "g0.b10s.failure ").count > failures { return newFires.count > fires }
                let successes = self.rows(trace, "g0.b10s.success ")
                guard successes.count == 2, let id = successes.last?["id"] else { return false }
                return newFires.contains { $0["id"] == id }
            }
            commandCoverage.append(observed)
            XCTAssertTrue(observed)
        }
        try? await Task.sleep(for: .milliseconds(300))
        let decisions = rows(trace, "g0.b10s.retry ")
        let failures = rows(trace, "g0.b10s.failure ")
        let successes = rows(trace, "g0.b10s.success ")
        let accepted = rows(trace, "g0.b10s.advance ").compactMap { $0["reservation"] }
        var framesByID: [String: Int] = [:]
        for buffer in rows(trace, "g0.b10s.buffer ") {
            guard let id = buffer["id"], let raw = buffer["frames"], let count = Int(raw) else { continue }
            framesByID[id, default: 0] += count
        }
        let frames = successes.compactMap { $0["id"] }.map { framesByID[$0, default: 0] }
        var row: [String: Any] = [:]
        row["schema"] = "apolo.b10.explicitRetry.v1"
        row["case"] = mode
        row["initialPCM"] = initialPCM
        row["initialFailure"] = initialFailure
        row["appended"] = appended
        row["commandCoverage"] = commandCoverage
        row["decisions"] = decisions.compactMap { $0["decision"] }
        row["requestedIDs"] = decisions.compactMap { $0["reservation"] }
        row["attemptIDs"] = rows(trace, "g0.b10s.attempt ").compactMap { $0["reservation"] }
        row["failureIDs"] = failures.compactMap { $0["reservation"] }
        row["failureGainBefore"] = failures.compactMap { $0["before"].flatMap(Double.init) }
        row["failureGainAfter"] = failures.compactMap { $0["after"].flatMap(Double.init) }
        row["pendingBefore"] = pendingBefore
        row["acceptedIDs"] = accepted
        row["playedIDs"] = successes.compactMap { $0["reservation"] }
        row["successorFrames"] = frames
        row["remaining"] = engine.nextTracks.map { $0.url.lastPathComponent }
        row["finalState"] = String(describing: engine.state)
        let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]), uniformTypeIdentifier: "public.json")
        attachment.name = "B10-ExplicitRetry-\(mode).json"; attachment.lifetime = .keepAlways; add(attachment)
        let log = XCTAttachment(string: trace.all().joined(separator: "\n"))
        log.name = "B10-ExplicitRetry-\(mode)-trace"; log.lifetime = .keepAlways; add(log)
        XCTAssertEqual(accepted, successes.compactMap { $0["reservation"] })
        XCTAssertTrue(frames.allSatisfy { $0 == 48000 })
        #endif
    }
    @MainActor func testRestored() async throws { try await run("restored") }
    @MainActor func testLimit() async throws { try await run("limit") }
    @MainActor func testWrongIdentity() async throws { try await run("wrongIdentity") }
    @MainActor func testStaleEpoch() async throws { try await run("staleEpoch") }
    @MainActor func testClear() async throws { try await run("clear") }
    @MainActor func testStop() async throws { try await run("stop") }
}
