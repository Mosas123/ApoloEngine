import Foundation
import XCTest
@testable import ApoloEngine

/// Runner gates suspend preparation delivery, not decoding or the renderer.
final class B10AsyncReservationTests: XCTestCase {
    private final class Trace: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [String] = []
        func record(_ value: String) {
            guard value.hasPrefix("g0.b10o.") || value.hasPrefix("renderer.firstPCM ") else { return }
            lock.lock(); events.append(value); lock.unlock()
        }
        func all() -> [String] { lock.lock(); defer { lock.unlock() }; return events }
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["APOLO_G0_B10_ASYNC_RESERVATIONS"] == "1")
    }

    private func fixture(_ name: String) throws -> URL {
        try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "flac", subdirectory: "Fixtures/G0/B10MulticodecReopen"))
    }

    @MainActor private func wait(_ seconds: Double = 20, _ condition: () -> Bool) async -> Bool {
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
        let initial = try fixture("b10l-long")
        let good = try fixture("b10l-good")
        let other = try fixture("b10l-other")
        let replacement = try fixture("b10l-first")
        let directory = FileManager.default.temporaryDirectory
        let gate = directory.appendingPathComponent("apolo-b10o-gate")
        let duplicate = directory.appendingPathComponent("apolo-b10o-duplicate")
        let stale = directory.appendingPathComponent("apolo-b10o-stale")
        for file in [gate, duplicate, stale] { try? FileManager.default.removeItem(at: file) }
        defer { for file in [gate, duplicate, stale] { try? FileManager.default.removeItem(at: file) } }
        try Data().write(to: gate)
        if mode == "duplicateCallback" { try Data().write(to: duplicate) }
        if mode == "staleEpoch" { try Data().write(to: stale) }
        let trace = Trace()
        let engine = ApoloEngine(managesSystemMediaControls: false, managesAudioSession: false)
        engine.setDiagnosticHandler { trace.record($0) }
        defer { engine.stop(); engine.setDiagnosticHandler(nil) }
        engine.limiterEnabled = false
        engine.trackGainDB = 1
        try await engine.load(url: initial)
        let initialEpoch = engine.loadEpoch
        XCTAssertEqual(engine.diagnostics.route, .libavcodec)
        let firstPCM = await wait { trace.all().contains { $0.hasPrefix("renderer.firstPCM epoch=\(initialEpoch) ") } }
        XCTAssertTrue(firstPCM)
        let firstTask = Task { @MainActor in await engine.enqueueNext(ApoloTrack(url: good)) }
        let gated = await wait(5) { trace.all().contains { $0.hasPrefix("g0.b10o.gate ") } }
        XCTAssertTrue(gated)
        switch mode {
        case "reverse", "reverseDuplicate":
            await engine.enqueueNext(ApoloTrack(url: mode == "reverse" ? other : good))
        case "clear":
            engine.clearQueue()
        case "replace":
            engine.clearQueue()
            try await engine.load(url: replacement)
        case "duplicateCallback", "staleEpoch":
            break
        default:
            XCTFail("unknown scenario")
        }
        let pending = engine.nextTracks.map { $0.url.lastPathComponent }
        try FileManager.default.removeItem(at: gate)
        await firstTask.value
        let finalEpoch = engine.loadEpoch
        let expectedReservations = (mode == "reverse" || mode == "reverseDuplicate") ? 2 : 1
        let completionStart = ProcessInfo.processInfo.systemUptime
        let completed = await wait(60) {
            let events = trace.all()
            let dispatches = events.filter { $0.hasPrefix("g0.b10o.queued ") }
            let drops = events.filter { $0.hasPrefix("g0.b10o.drop ") }
            guard dispatches.count + drops.count == expectedReservations else { return false }
            let successes = events.filter { $0.hasPrefix("g0.b10o.success ") }
            guard successes.count == dispatches.count else { return false }
            let fires = events.filter { $0.hasPrefix("g0.b10o.fire ") && self.fields($0)["epoch"] == String(finalEpoch) }
            if let last = successes.last, let id = self.fields(last)["id"] {
                return fires.contains { self.fields($0)["id"] == id }
            }
            return !fires.isEmpty
        }
        let completionWaitSeconds = ProcessInfo.processInfo.systemUptime - completionStart
        XCTAssertTrue(completed)
        // Drain the callbacks dispatched to MainActor; record rather than assume acceptance.
        try? await Task.sleep(for: .milliseconds(300))
        let events = trace.all()
        func records(_ prefix: String) -> [[String: String]] {
            events.filter { $0.hasPrefix(prefix) }.map(fields)
        }
        let reserved = records("g0.b10o.reserve ")
        let ready = records("g0.b10o.ready ")
        let dispatches = records("g0.b10o.queued ")
        let successes = records("g0.b10o.success ")
        let attempts = records("g0.b10o.callback ")
        let accepted = records("g0.b10o.advance ")
        let rejected = records("g0.b10o.reject ")
        let dropped = records("g0.b10o.drop ")
        let injected = records("g0.b10o.inject ")
        let releases = records("g0.b10o.release ")
        let bufferRows = records("g0.b10o.buffer ")
        var framesByID: [String: Int] = [:]
        for row in bufferRows {
            guard let id = row["id"], let value = row["frames"], let n = Int(value) else { continue }
            framesByID[id, default: 0] += n
        }
        var successorFrames: [Int] = []
        for row in successes {
            if let id = row["id"] { successorFrames.append(framesByID[id, default: 0]) }
        }
        var row: [String: Any] = [:]
        row["schema"] = "apolo.b10.async.v1"
        row["case"] = mode
        row["gated"] = gated
        row["completed"] = completed
        row["completionWaitSeconds"] = completionWaitSeconds
        row["initialEpoch"] = initialEpoch
        row["finalEpoch"] = finalEpoch
        row["reservedIDs"] = reserved.compactMap { $0["reservation"] }
        row["readyIDs"] = ready.compactMap { $0["reservation"] }
        row["dispatchIDs"] = dispatches.compactMap { $0["reservation"] }
        row["playedIDs"] = successes.compactMap { $0["reservation"] }
        row["callbackIDs"] = attempts.compactMap { $0["reservation"] }
        row["acceptedIDs"] = accepted.compactMap { $0["reservation"] }
        row["rejectedIDs"] = rejected.compactMap { $0["reservation"] }
        row["droppedIDs"] = dropped.compactMap { $0["reservation"] }
        row["injected"] = injected.compactMap { $0["kind"] }
        row["releaseCount"] = releases.count
        row["successorFrames"] = successorFrames
        row["pendingBeforeRelease"] = pending
        row["remaining"] = engine.nextTracks.map { $0.url.lastPathComponent }
        row["current"] = engine.currentTrack?.url.lastPathComponent ?? "none"
        row["finalState"] = String(describing: engine.state)
        let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]), uniformTypeIdentifier: "public.json")
        attachment.name = "B10-Async-\(mode).json"; attachment.lifetime = .keepAlways; add(attachment)
        let log = XCTAttachment(string: events.joined(separator: "\n"))
        log.name = "B10-Async-\(mode)-trace"; log.lifetime = .keepAlways; add(log)
        XCTAssertEqual(releases.count, 1)
        XCTAssertEqual(reserved.count, (mode == "reverse" || mode == "reverseDuplicate") ? 2 : 1)
        XCTAssertTrue(successorFrames.allSatisfy { $0 == 48000 })
    }

    @MainActor func testReverse() async throws { try await run("reverse") }
    @MainActor func testReverseDuplicate() async throws { try await run("reverseDuplicate") }
    @MainActor func testClear() async throws { try await run("clear") }
    @MainActor func testReplace() async throws { try await run("replace") }
    @MainActor func testDuplicateCallback() async throws { try await run("duplicateCallback") }
    @MainActor func testStaleEpoch() async throws { try await run("staleEpoch") }
}
