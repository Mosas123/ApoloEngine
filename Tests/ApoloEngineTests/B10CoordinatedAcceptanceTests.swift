import Foundation
import XCTest
@testable import ApoloEngine

final class B10CoordinatedAcceptanceTests: XCTestCase {
    private final class Trace: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String] = []
        func record(_ event: String) {
            guard event.hasPrefix("g0.b10u.") || event.hasPrefix("g0.b10w.") || event.hasPrefix("renderer.firstPCM ") else { return }
            lock.lock(); entries.append(event); lock.unlock()
        }
        func all() -> [String] { lock.lock(); defer { lock.unlock() }; return entries }
    }
    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["APOLO_G0_B10_COORDINATED_ACCEPTANCE"] == "1")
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
    private func frames(_ events: [String], id: String) -> Int {
        events.filter { $0.hasPrefix("g0.b10u.buffer ") && fields($0)["id"] == id }
            .reduce(0) { $0 + (fields($1)["frames"].flatMap(Int.init) ?? 0) }
    }
    @MainActor private func run(_ mode: String) async throws {
        #if APOLO_G0_COORDINATED_ACCEPTANCE_OVERLAY
        let first = try fixture("b10l-first")
        let good = try fixture("b10l-good")
        let tmp = FileManager.default.temporaryDirectory
        let acceptGate = tmp.appendingPathComponent("apolo-b10v-accept-gate")
        let pcmGate = tmp.appendingPathComponent("apolo-b10u-pcm-gate")
        for gate in [acceptGate, pcmGate] { try? FileManager.default.removeItem(at: gate) }
        let trace = Trace()
        let engine = ApoloEngine(managesSystemMediaControls: false, managesAudioSession: false)
        engine.setDiagnosticHandler { trace.record($0) }
        defer {
            for gate in [acceptGate, pcmGate] { try? FileManager.default.removeItem(at: gate) }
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
        let pre = mode == "clearBefore" || mode == "stopBefore"
        let stopping = mode == "stopBefore" || mode == "stopAfter"
        let rejecting = pre
        try Data().write(to: acceptGate)
        if !pre { try Data().write(to: pcmGate) }
        await engine.enqueueNext(ApoloTrack(url: good))
        let prepared = await wait {
            trace.all().contains { $0.hasPrefix("g0.b10w.prepared ") } &&
            trace.all().contains { $0.hasPrefix("g0.b10u.callback ") }
        }
        XCTAssertTrue(prepared)
        let before = trace.all()
        let preparation = try XCTUnwrap(before.first { $0.hasPrefix("g0.b10w.prepared ") })
        let id = try XCTUnwrap(fields(preparation)["id"])
        let firstID = try XCTUnwrap(before.first { $0.hasPrefix("g0.b10u.buffer ") }.flatMap { fields($0)["id"] })
        let noCommitBeforeAcceptance = !before.contains { $0.hasPrefix("g0.b10u.success ") }
        let noAcceptanceBeforeRelease = !before.contains { $0.hasPrefix("g0.b10u.advance ") }
        let noPriorClose = !before.contains { $0.hasPrefix("g0.b10u.close ") && fields($0)["id"] == firstID }
        let framesBefore = frames(before, id: id)
        XCTAssertTrue(noCommitBeforeAcceptance)
        XCTAssertTrue(noAcceptanceBeforeRelease)
        XCTAssertTrue(noPriorClose)
        XCTAssertEqual(framesBefore, 0)
        XCTAssertEqual(engine.currentTrack?.url.lastPathComponent, "b10l-first.flac")
        if mode == "clearBefore" { engine.clearQueue() }
        if mode == "stopBefore" { engine.stop() }
        try FileManager.default.removeItem(at: acceptGate)
        let callbackReleased = await wait {
            trace.all().contains { $0.hasPrefix("g0.b10u.acceptRelease ") } &&
            trace.all().contains { $0.hasPrefix("g0.b10u.advance ") || $0.hasPrefix("g0.b10u.reject ") }
        }
        XCTAssertTrue(callbackReleased)
        var pcmGated = false
        if !pre {
            pcmGated = await wait {
                trace.all().contains { $0.hasPrefix("g0.b10u.opened ") && self.fields($0)["id"] == id && self.fields($0)["phase"] == "pcm" }
            }
            XCTAssertTrue(pcmGated)
            XCTAssertEqual(frames(trace.all(), id: id), 0)
            XCTAssertEqual(engine.currentTrack?.url.lastPathComponent, "b10l-good.flac")
            if mode == "clearAfter" { engine.clearQueue() }
            if mode == "stopAfter" { engine.stop() }
            try FileManager.default.removeItem(at: pcmGate)
        }
        let settled = await wait {
            let events = trace.all()
            if stopping {
                guard let close = events.lastIndex(where: { $0.hasPrefix("g0.b10u.close ") && self.fields($0)["id"] == id }) else { return false }
                return events.dropFirst(close + 1).contains { $0.hasPrefix("g0.b10u.reset ") }
                    && engine.loadEpoch != epoch && engine.currentTrack == nil
            }
            let finishID = rejecting ? firstID : id
            return events.contains { $0.hasPrefix("g0.b10u.fire ") && self.fields($0)["id"] == finishID }
                && engine.state == .finished
        }
        XCTAssertTrue(settled)
        try? await Task.sleep(for: .milliseconds(300))
        let events = trace.all()
        let acceptRelease = try XCTUnwrap(events.first { $0.hasPrefix("g0.b10u.acceptRelease ") })
        let pcmRelease = events.first { $0.hasPrefix("g0.b10u.releaseOpen ") && fields($0)["id"] == id && fields($0)["gateStillPresent"] != nil }
        let successor = events.filter { $0.hasPrefix("g0.b10u.buffer ") && fields($0)["id"] == id }
        let initial = events.filter { $0.hasPrefix("g0.b10u.buffer ") && fields($0)["id"] == firstID }
        let commitIndex = events.firstIndex { $0.hasPrefix("g0.b10u.success ") && fields($0)["id"] == id }
        let acceptIndex = events.firstIndex { $0.hasPrefix("g0.b10u.advance ") && fields($0)["reservation"] == "1" }
        let commitAfterAcceptance = commitIndex.map { c in acceptIndex.map { $0 < c } ?? false } ?? false
        let firstSuccessor = successor.first.flatMap { fields($0)["pts"].flatMap(Double.init) }
        let lastPrimary = initial.last.flatMap { fields($0)["end"].flatMap(Double.init) }
        let gapFrames = firstSuccessor.flatMap { a in lastPrimary.map { (a - $0) * 48000 } }
        var internalGap = 0.0
        for (a,b) in zip(successor, successor.dropFirst()) {
            if let end = fields(a)["end"].flatMap(Double.init), let start = fields(b)["pts"].flatMap(Double.init) {
                internalGap = max(internalGap, abs(start - end) * 48000)
            }
        }
        var row: [String: Any] = [:]
        row["schema"] = "apolo.b10.coordinatedAcceptance.v1"
        row["case"] = mode
        row["initialPCM"] = initialPCM
        row["prepared"] = prepared
        row["noCommitBeforeAcceptance"] = noCommitBeforeAcceptance
        row["noAcceptanceBeforeRelease"] = noAcceptanceBeforeRelease
        row["noPriorClose"] = noPriorClose
        row["framesBeforeAcceptance"] = framesBefore
        row["callbackReleased"] = callbackReleased
        row["callbackExpired"] = fields(acceptRelease)["expired"] != "false"
        row["pcmGated"] = pcmGated
        row["pcmExpired"] = pcmRelease.map { fields($0)["gateStillPresent"] != "false" } ?? false
        row["settled"] = settled
        row["commitCount"] = events.filter { $0.hasPrefix("g0.b10u.success ") && fields($0)["id"] == id }.count
        row["commitAfterAcceptance"] = commitAfterAcceptance
        row["candidateCloseCount"] = events.filter { $0.hasPrefix("g0.b10u.close ") && fields($0)["id"] == id }.count
        row["initialFrames"] = frames(events, id: firstID)
        row["successorFrames"] = frames(events, id: id)
        row["discardPCMCount"] = events.filter { $0.hasPrefix("g0.b10u.discardPCM ") && fields($0)["id"] == id }.count
        row["acceptedIDs"] = events.filter { $0.hasPrefix("g0.b10u.advance ") }.compactMap { fields($0)["reservation"] }
        row["rejectedIDs"] = events.filter { $0.hasPrefix("g0.b10u.reject ") }.compactMap { fields($0)["reservation"] }
        row["currentAfter"] = engine.currentTrack?.url.lastPathComponent ?? "none"
        row["remaining"] = engine.nextTracks.map { $0.url.lastPathComponent }
        row["finalState"] = String(describing: engine.state)
        row["joinGapFrames"] = gapFrames.map { $0 as Any } ?? NSNull()
        row["maxInternalGapFrames"] = internalGap
        let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]), uniformTypeIdentifier: "public.json")
        attachment.name = "B10-CoordinatedAcceptance-\(mode).json"; attachment.lifetime = .keepAlways; add(attachment)
        let log = XCTAttachment(string: events.joined(separator: "\n"))
        log.name = "B10-CoordinatedAcceptance-\(mode)-trace"; log.lifetime = .keepAlways; add(log)
        #endif
    }
    @MainActor func testControl() async throws { try await run("control") }
    @MainActor func testClearBefore() async throws { try await run("clearBefore") }
    @MainActor func testStopBefore() async throws { try await run("stopBefore") }
    @MainActor func testClearAfter() async throws { try await run("clearAfter") }
    @MainActor func testStopAfter() async throws { try await run("stopAfter") }
}
