import Foundation
import XCTest
@testable import ApoloEngine

final class B10OpenInvalidationTests: XCTestCase {
    private final class Trace: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String] = []
        func record(_ event: String) {
            guard event.hasPrefix("g0.b10t.") || event.hasPrefix("renderer.firstPCM ") else { return }
            lock.lock(); entries.append(event); lock.unlock()
        }
        func all() -> [String] { lock.lock(); defer { lock.unlock() }; return entries }
    }
    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["APOLO_G0_B10_OPEN_INVALIDATION"] == "1")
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
        #if APOLO_G0_OPEN_INVALIDATION_OVERLAY
        let first = try fixture("b10l-first")
        let good = try fixture("b10l-good")
        let gate = FileManager.default.temporaryDirectory.appendingPathComponent("apolo-b10t-open-gate")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: gate)
        defer {
            try? FileManager.default.removeItem(at: gate)
            try? FileManager.default.removeItem(at: dir)
        }
        let missing = dir.appendingPathComponent("missing.flac")
        let trace = Trace()
        let engine = ApoloEngine(managesSystemMediaControls: false, managesAudioSession: false)
        engine.setDiagnosticHandler { trace.record($0) }
        defer {
            try? FileManager.default.removeItem(at: gate)
            engine.stop()
            engine.setDiagnosticHandler(nil)
        }
        engine.limiterEnabled = false
        engine.trackGainDB = 1
        try await engine.load(url: first)
        let epoch = engine.loadEpoch
        XCTAssertEqual(engine.diagnostics.route, .libavcodec)
        let initialPCM = await wait { trace.all().contains { $0.hasPrefix("renderer.firstPCM epoch=\(epoch) ") } }
        XCTAssertTrue(initialPCM)
        if mode == "retryClear" {
            await engine.enqueueNext(ApoloTrack(url: missing))
            let failed = await wait {
                let events = trace.all()
                guard let i = events.firstIndex(where: { $0.hasPrefix("g0.b10t.failure ") }) else { return false }
                return events.dropFirst(i + 1).contains { $0.hasPrefix("g0.b10t.fire ") }
            }
            XCTAssertTrue(failed)
            try FileManager.default.copyItem(at: good, to: missing)
        }
        try Data().write(to: gate)
        if mode == "retryClear" {
            engine.g0RetryHead(epoch: epoch, reservation: 1)
        } else {
            await engine.enqueueNext(ApoloTrack(url: good))
        }
        let opened = await wait {
            trace.all().contains { $0.hasPrefix("g0.b10t.opened ") }
        }
        XCTAssertTrue(opened)
        let openedLine = try XCTUnwrap(trace.all().first { $0.hasPrefix("g0.b10t.opened ") })
        let openedFields = fields(openedLine)
        let gatedID = try XCTUnwrap(openedFields["id"])
        let boundariesBefore = trace.all().filter { $0.hasPrefix("g0.b10t.boundary ") }.count
        // While the host serial queue is stopped at post-open/pre-commit,
        // invalidate on the MainActor, then let the host proceed.
        switch mode {
        case "control": break
        case "clear", "retryClear": engine.clearQueue()
        case "stop": engine.stop()
        case "replace":
            engine.clearQueue()
            try await engine.load(url: first)
        default: XCTFail("unknown mode")
        }
        let boundaryCount = trace.all().filter { $0.hasPrefix("g0.b10t.boundary ") }.count - boundariesBefore
        let finalEpoch = engine.loadEpoch
        try FileManager.default.removeItem(at: gate)
        let released = await wait { trace.all().contains { $0.hasPrefix("g0.b10t.releaseOpen ") && self.fields($0)["id"] == gatedID } }
        XCTAssertTrue(released)
        let settled = await wait {
            let events = trace.all()
            guard let release = events.firstIndex(where: { $0.hasPrefix("g0.b10t.releaseOpen ") && self.fields($0)["id"] == gatedID }) else { return false }
            let later = events.dropFirst(release + 1)
            switch mode {
            case "control": return later.contains { $0.hasPrefix("g0.b10t.fire ") && self.fields($0)["id"] == gatedID }
            case "clear", "retryClear": return later.contains { $0 == "g0.b10t.clear" }
            case "stop": return later.contains { $0.hasPrefix("g0.b10t.reset ") }
            case "replace": return later.contains { $0.hasPrefix("renderer.firstPCM epoch=\(finalEpoch) ") }
            default: return false
            }
        }
        XCTAssertTrue(settled)
        try? await Task.sleep(for: .milliseconds(300))
        let events = trace.all()
        let release = try XCTUnwrap(events.first { $0.hasPrefix("g0.b10t.releaseOpen ") && fields($0)["id"] == gatedID })
        let successes = events.filter { $0.hasPrefix("g0.b10t.success ") && fields($0)["id"] == gatedID }
        let discards = events.filter { $0.hasPrefix("g0.b10t.discardOpen ") && fields($0)["id"] == gatedID }
        let closed = events.filter { $0.hasPrefix("g0.b10t.close ") && fields($0)["id"] == gatedID }
        let buffers = events.filter { $0.hasPrefix("g0.b10t.buffer ") && fields($0)["id"] == gatedID }
        var frames = 0
        for buffer in buffers { frames += fields(buffer)["frames"].flatMap(Int.init) ?? 0 }
        var row: [String: Any] = [:]
        row["schema"] = "apolo.b10.openInvalidation.v1"
        row["case"] = mode
        row["initialPCM"] = initialPCM
        row["opened"] = opened
        row["released"] = released
        row["settled"] = settled
        row["gateExpired"] = fields(release)["gateStillPresent"] == "true"
        row["generationChanged"] = fields(release)["changed"] == "true"
        row["boundaryCount"] = boundaryCount
        row["commitCount"] = successes.count
        row["discardCount"] = discards.count
        row["closeCount"] = closed.count
        row["gatedFrames"] = frames
        row["acceptedIDs"] = events.filter { $0.hasPrefix("g0.b10t.advance ") }.compactMap { fields($0)["reservation"] }
        row["rejectedIDs"] = events.filter { $0.hasPrefix("g0.b10t.reject ") }.compactMap { fields($0)["reservation"] }
        row["discardGainBefore"] = discards.compactMap { fields($0)["before"].flatMap(Double.init) }
        row["discardGainAfter"] = discards.compactMap { fields($0)["after"].flatMap(Double.init) }
        row["remaining"] = engine.nextTracks.map { $0.url.lastPathComponent }
        row["finalState"] = String(describing: engine.state)
        let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]), uniformTypeIdentifier: "public.json")
        attachment.name = "B10-OpenInvalidation-\(mode).json"; attachment.lifetime = .keepAlways; add(attachment)
        let log = XCTAttachment(string: events.joined(separator: "\n"))
        log.name = "B10-OpenInvalidation-\(mode)-trace"; log.lifetime = .keepAlways; add(log)
        XCTAssertEqual(fields(release)["gateStillPresent"], "false")
        XCTAssertEqual(fields(release)["changed"], mode == "control" ? "false" : "true")
        XCTAssertTrue(engine.nextTracks.isEmpty)
        #endif
    }
    @MainActor func testControl() async throws { try await run("control") }
    @MainActor func testClear() async throws { try await run("clear") }
    @MainActor func testStop() async throws { try await run("stop") }
    @MainActor func testReplace() async throws { try await run("replace") }
    @MainActor func testRetryClear() async throws { try await run("retryClear") }
}
