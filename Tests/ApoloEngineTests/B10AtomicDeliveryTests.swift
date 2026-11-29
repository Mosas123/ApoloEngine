import Foundation
import XCTest
@testable import ApoloEngine

final class B10AtomicDeliveryTests: XCTestCase {
    private final class Trace: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String] = []
        func record(_ event: String) {
            guard event.hasPrefix("g0.b10u.") || event.hasPrefix("renderer.firstPCM ") else { return }
            lock.lock(); entries.append(event); lock.unlock()
        }
        func all() -> [String] { lock.lock(); defer { lock.unlock() }; return entries }
    }
    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["APOLO_G0_B10_ATOMIC_DELIVERY"] == "1")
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
        #if APOLO_G0_ATOMIC_DELIVERY_OVERLAY
        let first = try fixture("b10l-first")
        let good = try fixture("b10l-good")
        let pcmPhase = mode.hasPrefix("pcm")
        let gate = FileManager.default.temporaryDirectory.appendingPathComponent(pcmPhase ? "apolo-b10u-pcm-gate" : "apolo-b10u-open-gate")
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
                guard let i = events.firstIndex(where: { $0.hasPrefix("g0.b10u.failure ") }) else { return false }
                return events.dropFirst(i + 1).contains { $0.hasPrefix("g0.b10u.fire ") }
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
            trace.all().contains { $0.hasPrefix("g0.b10u.opened ") }
        }
        XCTAssertTrue(opened)
        let openedLine = try XCTUnwrap(trace.all().first { $0.hasPrefix("g0.b10u.opened ") })
        let openedFields = fields(openedLine)
        let gatedID = try XCTUnwrap(openedFields["id"])
        var acceptedBefore = false
        if pcmPhase {
            acceptedBefore = await wait {
                trace.all().contains { $0.hasPrefix("g0.b10u.advance ") && self.fields($0)["reservation"] == "1" }
            }
            XCTAssertTrue(acceptedBefore)
        }
        let boundariesBefore = trace.all().filter { $0.hasPrefix("g0.b10u.boundary ") }.count
        // Gate after the first generation check or after commit, before PCM delivery.
        // No test gate is held inside the candidate lock.
        switch mode {
        case "control", "pcmControl": break
        case "clear", "retryClear", "pcmClear": engine.clearQueue()
        case "stop", "pcmStop": engine.stop()
        default: XCTFail("unknown mode")
        }
        let boundaryCount = trace.all().filter { $0.hasPrefix("g0.b10u.boundary ") }.count - boundariesBefore
        try FileManager.default.removeItem(at: gate)
        let released = await wait { trace.all().contains { $0.hasPrefix("g0.b10u.releaseOpen ") && self.fields($0)["id"] == gatedID } }
        XCTAssertTrue(released)
        let settled = await wait {
            let events = trace.all()
            guard let release = events.firstIndex(where: { $0.hasPrefix("g0.b10u.releaseOpen ") && self.fields($0)["id"] == gatedID }) else { return false }
            let later = events.dropFirst(release + 1)
            switch mode {
            case "control", "pcmControl", "pcmClear": return later.contains { $0.hasPrefix("g0.b10u.fire ") && self.fields($0)["id"] == gatedID }
            case "clear", "retryClear": return later.contains { $0 == "g0.b10u.clear" }
            case "stop", "pcmStop": return later.contains { $0.hasPrefix("g0.b10u.reset ") }
            default: return false
            }
        }
        XCTAssertTrue(settled)
        try? await Task.sleep(for: .milliseconds(300))
        let events = trace.all()
        let release = try XCTUnwrap(events.first { $0.hasPrefix("g0.b10u.releaseOpen ") && fields($0)["id"] == gatedID })
        let successes = events.filter { $0.hasPrefix("g0.b10u.success ") && fields($0)["id"] == gatedID }
        let discards = events.filter { $0.hasPrefix("g0.b10u.discardOpen ") && fields($0)["id"] == gatedID }
        let closed = events.filter { $0.hasPrefix("g0.b10u.close ") && fields($0)["id"] == gatedID }
        let buffers = events.filter { $0.hasPrefix("g0.b10u.buffer ") && fields($0)["id"] == gatedID }
        var frames = 0
        for buffer in buffers { frames += fields(buffer)["frames"].flatMap(Int.init) ?? 0 }
        var row: [String: Any] = [:]
        row["schema"] = "apolo.b10.atomicDelivery.v1"
        row["case"] = mode
        row["initialPCM"] = initialPCM
        row["opened"] = opened
        row["released"] = released
        row["settled"] = settled
        row["gateExpired"] = fields(release)["gateStillPresent"] == "true"
        row["generationChanged"] = fields(release)["changed"] == "true"
        row["phase"] = openedFields["phase"]
        row["acceptedBeforeBoundary"] = acceptedBefore
        row["sessionChanged"] = fields(release)["sessionChanged"] == "true"
        row["pcmDiscardCount"] = events.filter { $0.hasPrefix("g0.b10u.discardPCM ") && fields($0)["id"] == gatedID }.count
        row["boundaryCount"] = boundaryCount
        row["commitCount"] = successes.count
        row["discardCount"] = discards.count
        row["closeCount"] = closed.count
        row["gatedFrames"] = frames
        row["acceptedIDs"] = events.filter { $0.hasPrefix("g0.b10u.advance ") }.compactMap { fields($0)["reservation"] }
        row["rejectedIDs"] = events.filter { $0.hasPrefix("g0.b10u.reject ") }.compactMap { fields($0)["reservation"] }
        row["discardGainBefore"] = discards.compactMap { fields($0)["before"].flatMap(Double.init) }
        row["discardGainAfter"] = discards.compactMap { fields($0)["after"].flatMap(Double.init) }
        row["remaining"] = engine.nextTracks.map { $0.url.lastPathComponent }
        row["finalState"] = String(describing: engine.state)
        let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]), uniformTypeIdentifier: "public.json")
        attachment.name = "B10-AtomicDelivery-\(mode).json"; attachment.lifetime = .keepAlways; add(attachment)
        let log = XCTAttachment(string: events.joined(separator: "\n"))
        log.name = "B10-AtomicDelivery-\(mode)-trace"; log.lifetime = .keepAlways; add(log)
        XCTAssertEqual(fields(release)["gateStillPresent"], "false")
        XCTAssertEqual(fields(release)["changed"], (mode == "control" || mode == "pcmControl") ? "false" : "true")
        XCTAssertTrue(engine.nextTracks.isEmpty)
        #endif
    }
    @MainActor func testControl() async throws { try await run("control") }
    @MainActor func testClear() async throws { try await run("clear") }
    @MainActor func testStop() async throws { try await run("stop") }
    @MainActor func testPCMControl() async throws { try await run("pcmControl") }
    @MainActor func testPCMStop() async throws { try await run("pcmStop") }
    @MainActor func testPCMClear() async throws { try await run("pcmClear") }
    @MainActor func testRetryClear() async throws { try await run("retryClear") }
}
