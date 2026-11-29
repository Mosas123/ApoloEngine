import Foundation
import XCTest
@testable import ApoloEngine

/// Diagnostic counts of staging bookkeeping; not a native heap measurement.
final class B10ReservationLifecycleTests: XCTestCase {
    private final class Trace: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String] = []
        func record(_ event: String) {
            guard event.hasPrefix("g0.b10p.") || event.hasPrefix("renderer.firstPCM ") else { return }
            lock.lock(); entries.append(event); lock.unlock()
        }
        func all() -> [String] { lock.lock(); defer { lock.unlock() }; return entries }
    }
    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["APOLO_G0_B10_RESERVATION_LIFECYCLE"] == "1")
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
    @MainActor private func run(_ mode: String) async throws {
        let long = try fixture("b10l-long")
        let first = try fixture("b10l-first")
        let good = try fixture("b10l-good")
        let other = try fixture("b10l-other")
        let gate = FileManager.default.temporaryDirectory.appendingPathComponent("apolo-b10p-gate")
        try? FileManager.default.removeItem(at: gate)
        defer { try? FileManager.default.removeItem(at: gate) }
        let trace = Trace()
        let engine = ApoloEngine(managesSystemMediaControls: false, managesAudioSession: false)
        engine.setDiagnosticHandler { trace.record($0) }
        defer { engine.stop(); engine.setDiagnosticHandler(nil) }
        engine.limiterEnabled = false
        try await engine.load(url: mode == "consume" ? first : long)
        let epoch = engine.loadEpoch
        XCTAssertEqual(engine.diagnostics.route, .libavcodec)
        let initialPCM = await wait { trace.all().contains { $0.hasPrefix("renderer.firstPCM epoch=\(epoch) ") } }
        XCTAssertTrue(initialPCM)
        if mode == "consume" {
            for _ in 0..<12 {
                await engine.enqueueNext(ApoloTrack(url: good))
            }
            let consumed = await wait {
                trace.all().filter { $0.hasPrefix("g0.b10p.advance ") }.count == 12
            }
            XCTAssertTrue(consumed)
            let finished = await wait {
                let events = trace.all()
                guard let last = events.last(where: { $0.hasPrefix("g0.b10p.success ") }),
                      let id = self.fields(last)["id"] else { return false }
                return events.contains { $0.hasPrefix("g0.b10p.fire ") && self.fields($0)["id"] == id }
            }
            XCTAssertTrue(finished)
        } else {
            // First reservation stays suspended, second is prepared but cannot be delivered.
            try Data().write(to: gate)
            let task = Task { @MainActor in await engine.enqueueNext(ApoloTrack(url: good)) }
            let gated = await wait(5) { trace.all().contains { $0.hasPrefix("g0.b10p.gate ") } }
            XCTAssertTrue(gated)
            await engine.enqueueNext(ApoloTrack(url: other))
            switch mode {
            case "clear": engine.clearQueue()
            case "stop": engine.stop()
            case "load": try await engine.load(url: first)
            default: XCTFail("unknown scenario")
            }
            try FileManager.default.removeItem(at: gate)
            await task.value
            // Reopen after stop so a new reservation must not be blocked by stale staging.
            if mode == "stop" { try await engine.load(url: first) }
            let recoveryEpoch = engine.loadEpoch
            let recoveryPCM = await wait {
                trace.all().contains { $0.hasPrefix("renderer.firstPCM epoch=\(recoveryEpoch) ") }
            }
            XCTAssertTrue(recoveryPCM)
            // Clear/load semantics are separately observed before explicit cleanup.
            engine.clearQueue()
            await engine.enqueueNext(ApoloTrack(url: good))
            let recovered = await wait {
                trace.all().contains { $0.hasPrefix("g0.b10p.advance ") && self.fields($0)["reservation"] == "3" }
            }
            XCTAssertTrue(recovered)
            let finished = await wait {
                let events = trace.all()
                guard let last = events.last(where: { $0.hasPrefix("g0.b10p.success ") }),
                      self.fields(last)["reservation"] == "3",
                      let id = self.fields(last)["id"] else { return false }
                return events.contains { $0.hasPrefix("g0.b10p.fire ") && self.fields($0)["id"] == id }
            }
            XCTAssertTrue(finished)
        }
        try? await Task.sleep(for: .milliseconds(300))
        let events = trace.all()
        func records(_ prefix: String) -> [[String: String]] {
            events.filter { $0.hasPrefix(prefix) }.map(fields)
        }
        let snapshots = records("g0.b10p.bookkeeping ")
        let accepted = records("g0.b10p.advance ").compactMap { $0["reservation"] }
        let dispatched = records("g0.b10p.queued ").compactMap { $0["reservation"] }
        let dropped = records("g0.b10p.drop ").compactMap { $0["reservation"] }
        let successes = records("g0.b10p.success ")
        let buffers = records("g0.b10p.buffer ")
        var frames: [String: Int] = [:]
        for buffer in buffers {
            guard let id = buffer["id"], let raw = buffer["frames"], let count = Int(raw) else { continue }
            frames[id, default: 0] += count
        }
        let successorFrames = successes.compactMap { $0["id"] }.map { frames[$0, default: 0] }
        let acceptedSamples = snapshots.filter { $0["reason"] == "consume" }
        let resets = snapshots.filter { $0["reason"] == "epoch" || $0["reason"] == "clear" }
        var row: [String: Any] = [:]
        row["schema"] = "apolo.b10.lifecycle.v1"
        row["case"] = mode
        row["initialPCM"] = initialPCM
        row["acceptedIDs"] = accepted
        row["dispatchedIDs"] = dispatched
        row["droppedIDs"] = dropped
        row["successorFrames"] = successorFrames
        row["snapshots"] = snapshots
        row["consumeSent"] = acceptedSamples.compactMap { $0["sent"].flatMap(Int.init) }
        row["resetPrepared"] = resets.compactMap { $0["prepared"].flatMap(Int.init) }
        row["resetSent"] = resets.compactMap { $0["sent"].flatMap(Int.init) }
        row["finalPrepared"] = snapshots.last?["prepared"].flatMap(Int.init) ?? -1
        row["finalSent"] = snapshots.last?["sent"].flatMap(Int.init) ?? -1
        row["remaining"] = engine.nextTracks.map { $0.url.lastPathComponent }
        row["finalState"] = String(describing: engine.state)
        let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]), uniformTypeIdentifier: "public.json")
        attachment.name = "B10-Lifecycle-\(mode).json"; attachment.lifetime = .keepAlways; add(attachment)
        let log = XCTAttachment(string: events.joined(separator: "\n"))
        log.name = "B10-Lifecycle-\(mode)-trace"; log.lifetime = .keepAlways; add(log)
        XCTAssertFalse(snapshots.isEmpty)
        XCTAssertEqual(successorFrames.count, mode == "consume" ? 12 : 1)
        XCTAssertTrue(successorFrames.allSatisfy { $0 == 48000 })
        XCTAssertEqual(accepted, mode == "consume" ? (1...12).map(String.init) : ["3"])
    }
    @MainActor func testConsume() async throws { try await run("consume") }
    @MainActor func testClear() async throws { try await run("clear") }
    @MainActor func testStop() async throws { try await run("stop") }
    @MainActor func testLoad() async throws { try await run("load") }
}
