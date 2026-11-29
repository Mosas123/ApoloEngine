import Foundation
import XCTest
@testable import ApoloEngine

/// Tests pending queue preservation across manual session changes without clearQueue.
final class B10ReservationRebuildTests: XCTestCase {
    private final class Trace: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String] = []
        func record(_ event: String) {
            guard event.hasPrefix("g0.b10q.") || event.hasPrefix("renderer.firstPCM ") else { return }
            lock.lock(); entries.append(event); lock.unlock()
        }
        func all() -> [String] { lock.lock(); defer { lock.unlock() }; return entries }
    }
    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["APOLO_G0_B10_RESERVATION_REBUILD"] == "1")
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
    private func rows(_ trace: Trace, _ prefix: String, epoch: UInt64? = nil) -> [[String: String]] {
        let matching = trace.all().filter { $0.hasPrefix(prefix) }.map(fields)
        guard let epoch else { return matching }
        return matching.filter { $0["epoch"] == String(epoch) }
    }
    @MainActor private func run(_ mode: String) async throws {
        let long = try fixture("b10l-long")
        let first = try fixture("b10l-first")
        let good = try fixture("b10l-good")
        let other = try fixture("b10l-other")
        let gate = FileManager.default.temporaryDirectory.appendingPathComponent("apolo-b10q-gate")
        try? FileManager.default.removeItem(at: gate)
        defer { try? FileManager.default.removeItem(at: gate) }
        let trace = Trace()
        let engine = ApoloEngine(managesSystemMediaControls: false, managesAudioSession: false)
        engine.setDiagnosticHandler { trace.record($0) }
        defer { engine.stop(); engine.setDiagnosticHandler(nil) }
        engine.limiterEnabled = false
        engine.trackGainDB = 1
        try await engine.load(url: long)
        let initialEpoch = engine.loadEpoch
        XCTAssertEqual(engine.diagnostics.route, .libavcodec)
        let initialPCM = await wait { trace.all().contains { $0.hasPrefix("renderer.firstPCM epoch=\(initialEpoch) ") } }
        XCTAssertTrue(initialPCM)

        var expected: [String] = []
        var expectedFrames: [Int] = []
        var pendingTask: Task<Void, Never>?
        if mode == "loadPending" {
            try Data().write(to: gate)
            pendingTask = Task { @MainActor in await engine.enqueueNext(ApoloTrack(url: good)) }
            let gated = await wait(5) { trace.all().contains { $0.hasPrefix("g0.b10q.gate ") } }
            XCTAssertTrue(gated)
            await engine.enqueueNext(ApoloTrack(url: other))
            let staged = rows(trace, "g0.b10q.bookkeeping ").contains { $0["reason"] == "dispatch" && $0["prepared"] == "1" && $0["sent"] == "0" }
            XCTAssertTrue(staged)
        } else {
            let targets: [URL] = mode == "next" ? [first, good, other] : (mode == "previous" ? [long, good] : [good, other])
            for target in targets { await engine.enqueueNext(ApoloTrack(url: target)) }
            let delivered = await wait(5) { self.rows(trace, "g0.b10q.queued ", epoch: initialEpoch).count == targets.count }
            XCTAssertTrue(delivered)
        }

        // Never infer coverage from the public queue alone: old host must not have advanced.
        let oldSuccessesBeforeChange = rows(trace, "g0.b10q.success ", epoch: initialEpoch)
        XCTAssertTrue(oldSuccessesBeforeChange.isEmpty)
        let before = engine.nextTracks.map { $0.url.lastPathComponent }
        var intermediateEpoch: UInt64?
        switch mode {
        case "next":
            try await engine.skipToNext()
            expected = ["2", "3"]; expectedFrames = [48000, 48000]
        case "previous":
            try await engine.skipToNext()
            intermediateEpoch = engine.loadEpoch
            try await engine.skipToPrevious()
            expected = ["1", "2"]; expectedFrames = [384000, 48000]
        case "load", "loadPending":
            try await engine.load(url: first)
            expected = ["1", "2"]; expectedFrames = [48000, 48000]
        default:
            XCTFail("unknown scenario")
        }
        let finalEpoch = engine.loadEpoch
        let after = engine.nextTracks.map { $0.url.lastPathComponent }
        if let pendingTask {
            try FileManager.default.removeItem(at: gate)
            await pendingTask.value
        }
        let finalPCM = await wait {
            trace.all().contains { $0.hasPrefix("renderer.firstPCM epoch=\(finalEpoch) ") }
        }
        XCTAssertTrue(finalPCM)
        // In the control arm a legitimate finish of the new primary is evidence too.
        let completed = await wait {
            let events = trace.all()
            let fires = self.rows(trace, "g0.b10q.fire ", epoch: finalEpoch)
            let successes = self.rows(trace, "g0.b10q.success ", epoch: finalEpoch)
            let dispatches = self.rows(trace, "g0.b10q.queued ", epoch: finalEpoch)
            if dispatches.isEmpty {
                return !fires.isEmpty
            }
            guard successes.count == dispatches.count, let id = successes.last?["id"] else { return false }
            return fires.contains { $0["id"] == id } && !events.isEmpty
        }
        XCTAssertTrue(completed)
        try? await Task.sleep(for: .milliseconds(300))
        let dispatched = rows(trace, "g0.b10q.queued ", epoch: finalEpoch).compactMap { $0["reservation"] }
        let successes = rows(trace, "g0.b10q.success ", epoch: finalEpoch)
        let played = successes.compactMap { $0["reservation"] }
        let accepted = rows(trace, "g0.b10q.advance ", epoch: finalEpoch).compactMap { $0["reservation"] }
        let drops = rows(trace, "g0.b10q.drop ").compactMap { $0["reservation"] }
        var framesByID: [String: Int] = [:]
        for buffer in rows(trace, "g0.b10q.buffer ", epoch: finalEpoch) {
            guard let id = buffer["id"], let raw = buffer["frames"], let count = Int(raw) else { continue }
            framesByID[id, default: 0] += count
        }
        let successorFrames = successes.compactMap { $0["id"] }.map { framesByID[$0, default: 0] }
        let snapshots = rows(trace, "g0.b10q.bookkeeping ", epoch: finalEpoch)
        let priorSuccessCount = rows(trace, "g0.b10q.success ", epoch: initialEpoch).count
        let intermediateSuccessCount = intermediateEpoch.map { rows(trace, "g0.b10q.success ", epoch: $0).count } ?? 0
        var row: [String: Any] = [:]
        row["schema"] = "apolo.b10.rebuild.v1"
        row["case"] = mode
        row["initialPCM"] = initialPCM
        row["finalPCM"] = finalPCM
        row["completed"] = completed
        row["initialEpoch"] = initialEpoch
        row["finalEpoch"] = finalEpoch
        row["beforeChange"] = before
        row["afterChange"] = after
        row["expectedIDs"] = expected
        row["expectedFrames"] = expectedFrames
        row["dispatchIDs"] = dispatched
        row["playedIDs"] = played
        row["acceptedIDs"] = accepted
        row["droppedIDs"] = drops
        row["successorFrames"] = successorFrames
        row["remaining"] = engine.nextTracks.map { $0.url.lastPathComponent }
        row["priorSuccessCount"] = priorSuccessCount
        row["intermediateSuccessCount"] = intermediateSuccessCount
        row["finalPrepared"] = snapshots.last?["prepared"].flatMap(Int.init) ?? -1
        row["finalSent"] = snapshots.last?["sent"].flatMap(Int.init) ?? -1
        row["finalState"] = String(describing: engine.state)
        let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]), uniformTypeIdentifier: "public.json")
        attachment.name = "B10-Rebuild-\(mode).json"; attachment.lifetime = .keepAlways; add(attachment)
        let log = XCTAttachment(string: trace.all().joined(separator: "\n"))
        log.name = "B10-Rebuild-\(mode)-trace"; log.lifetime = .keepAlways; add(log)
        XCTAssertEqual(priorSuccessCount, 0)
        XCTAssertEqual(intermediateSuccessCount, 0)
        XCTAssertEqual(played, accepted)
        if mode == "loadPending" { XCTAssertEqual(drops, ["1"]) }
    }
    @MainActor func testNext() async throws { try await run("next") }
    @MainActor func testPrevious() async throws { try await run("previous") }
    @MainActor func testLoad() async throws { try await run("load") }
    @MainActor func testLoadPending() async throws { try await run("loadPending") }
}
