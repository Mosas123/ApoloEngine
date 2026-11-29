import Foundation
import XCTest
@testable import ApoloEngine

final class B10ReservationRetryTests: XCTestCase {
    private final class Trace: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String] = []
        func record(_ event: String) {
            guard event.hasPrefix("g0.b10r.") || event.hasPrefix("renderer.firstPCM ") else { return }
            lock.lock(); entries.append(event); lock.unlock()
        }
        func all() -> [String] { lock.lock(); defer { lock.unlock() }; return entries }
    }
    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["APOLO_G0_B10_RESERVATION_RETRY"] == "1")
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
        let late = try fixture("b10l-late")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let missing = dir.appendingPathComponent("missing.flac")
        let failed = mode == "late" ? late : missing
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
        await engine.enqueueNext(ApoloTrack(url: failed))
        let initialFailure = await wait {
            let events = trace.all()
            guard let failure = events.firstIndex(where: { $0.hasPrefix("g0.b10r.failure ") }) else { return false }
            return events.dropFirst(failure + 1).contains { $0.hasPrefix("g0.b10r.fire ") }
        }
        XCTAssertTrue(initialFailure)
        if mode == "restored" { try FileManager.default.copyItem(at: good, to: missing) }
        let appendCount = mode == "restored" ? 1 : 3
        var appendCoverage: [Bool] = []
        for _ in 0..<appendCount {
            let failures = rows(trace, "g0.b10r.failure ").count
            let suppressions = rows(trace, "g0.b10r.suppressed ").count
            let fires = rows(trace, "g0.b10r.fire ").count
            await engine.enqueueNext(ApoloTrack(url: good))
            let observed = await wait {
                if self.rows(trace, "g0.b10r.suppressed ").count > suppressions { return true }
                let newFires = self.rows(trace, "g0.b10r.fire ")
                if self.rows(trace, "g0.b10r.failure ").count > failures {
                    return newFires.count > fires
                }
                if mode == "restored" {
                    let successes = self.rows(trace, "g0.b10r.success ")
                    guard successes.count == 2, let id = successes.last?["id"] else { return false }
                    return newFires.contains { $0["id"] == id }
                }
                return false
            }
            appendCoverage.append(observed)
            XCTAssertTrue(observed)
        }
        try? await Task.sleep(for: .milliseconds(300))
        let beforeFailures = rows(trace, "g0.b10r.failure ")
        let beforeSuppression = rows(trace, "g0.b10r.suppressed ")
        let beforeAccepted = rows(trace, "g0.b10r.advance ").compactMap { $0["reservation"] }
        let beforePending = engine.nextTracks.map { $0.url.lastPathComponent }
        let beforeAttempts = rows(trace, "g0.b10r.attempt ").compactMap { $0["reservation"] }
        // Explicit recovery: clear the queue; enqueue a known-good source (or the restored source).
        // No automatic skip or same-ID public retry API is proposed by this experiment.
        engine.clearQueue()
        let cleared = await wait { trace.all().contains { $0 == "g0.b10r.clear" } }
        XCTAssertTrue(cleared)
        let recoveryID = String(appendCount + 2)
        await engine.enqueueNext(ApoloTrack(url: mode == "restored" ? missing : good))
        let recovered = await wait {
            let successes = self.rows(trace, "g0.b10r.success ")
            guard let last = successes.last, last["reservation"] == recoveryID, let id = last["id"] else { return false }
            return self.rows(trace, "g0.b10r.fire ").contains { $0["id"] == id }
                && self.rows(trace, "g0.b10r.advance ").contains { $0["reservation"] == recoveryID }
        }
        XCTAssertTrue(recovered)
        try? await Task.sleep(for: .milliseconds(300))
        var framesByID: [String: Int] = [:]
        for buffer in rows(trace, "g0.b10r.buffer ") {
            guard let id = buffer["id"], let raw = buffer["frames"], let count = Int(raw) else { continue }
            framesByID[id, default: 0] += count
        }
        let successes = rows(trace, "g0.b10r.success ")
        let frames = successes.compactMap { $0["id"] }.map { framesByID[$0, default: 0] }
        let accepted = rows(trace, "g0.b10r.advance ").compactMap { $0["reservation"] }
        var row: [String: Any] = [:]
        row["schema"] = "apolo.b10.retry.v1"
        row["case"] = mode
        row["initialPCM"] = initialPCM
        row["initialFailure"] = initialFailure
        row["appendCoverage"] = appendCoverage
        row["attemptIDsBeforeClear"] = beforeAttempts
        row["failureIDsBeforeClear"] = beforeFailures.compactMap { $0["reservation"] }
        row["failureGainBefore"] = beforeFailures.compactMap { $0["before"].flatMap(Double.init) }
        row["failureGainAfter"] = beforeFailures.compactMap { $0["after"].flatMap(Double.init) }
        row["suppressedIDsBeforeClear"] = beforeSuppression.compactMap { $0["reservation"] }
        row["acceptedBeforeClear"] = beforeAccepted
        row["pendingBeforeClear"] = beforePending
        row["cleared"] = cleared
        row["recovered"] = recovered
        row["recoveryID"] = recoveryID
        row["acceptedIDs"] = accepted
        row["playedIDs"] = successes.compactMap { $0["reservation"] }
        row["successorFrames"] = frames
        row["remaining"] = engine.nextTracks.map { $0.url.lastPathComponent }
        row["finalState"] = String(describing: engine.state)
        let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]), uniformTypeIdentifier: "public.json")
        attachment.name = "B10-Retry-\(mode).json"; attachment.lifetime = .keepAlways; add(attachment)
        let log = XCTAttachment(string: trace.all().joined(separator: "\n"))
        log.name = "B10-Retry-\(mode)-trace"; log.lifetime = .keepAlways; add(log)
        XCTAssertEqual(accepted.last, recoveryID)
        XCTAssertTrue(frames.allSatisfy { $0 == 48000 })
        XCTAssertTrue(engine.nextTracks.isEmpty)
    }
    @MainActor func testMissing() async throws { try await run("missing") }
    @MainActor func testLate() async throws { try await run("late") }
    @MainActor func testRestored() async throws { try await run("restored") }
}
