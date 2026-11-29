import Foundation
import XCTest
@testable import ApoloEngine

final class B10AcceptanceWindowTests: XCTestCase {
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
        try XCTSkipUnless(ProcessInfo.processInfo.environment["APOLO_G0_B10_ACCEPTANCE_WINDOW"] == "1")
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
        #if APOLO_G0_ATOMIC_DELIVERY_OVERLAY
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
        try Data().write(to: acceptGate)
        try Data().write(to: pcmGate)
        await engine.enqueueNext(ApoloTrack(url: good))
        let callbackEntered = await wait {
            trace.all().contains { $0.hasPrefix("g0.b10u.callback ") && self.fields($0)["reservation"] == "1" }
        }
        let pcmGated = await wait {
            trace.all().contains { $0.hasPrefix("g0.b10u.opened ") && self.fields($0)["phase"] == "pcm" }
        }
        XCTAssertTrue(callbackEntered)
        XCTAssertTrue(pcmGated)
        let before = trace.all()
        let opened = try XCTUnwrap(before.first { $0.hasPrefix("g0.b10u.opened ") && fields($0)["phase"] == "pcm" })
        let id = try XCTUnwrap(fields(opened)["id"])
        let committed = before.contains { $0.hasPrefix("g0.b10u.success ") && fields($0)["id"] == id }
        let accepted = before.contains { $0.hasPrefix("g0.b10u.advance ") }
        let currentBefore = engine.currentTrack?.url.lastPathComponent ?? "none"
        let framesBefore = frames(before, id: id)
        XCTAssertTrue(committed)
        XCTAssertFalse(accepted)
        XCTAssertEqual(framesBefore, 0)
        switch mode {
        case "control": break
        case "clear": engine.clearQueue()
        case "stop": engine.stop()
        default: XCTFail("unknown case")
        }
        let currentAtBoundary = engine.currentTrack?.url.lastPathComponent ?? "none"
        try FileManager.default.removeItem(at: acceptGate)
        let callbackReleased = await wait {
            trace.all().contains { $0.hasPrefix("g0.b10u.acceptRelease ") } &&
            trace.all().contains { $0.hasPrefix("g0.b10u.advance ") || $0.hasPrefix("g0.b10u.reject ") }
        }
        XCTAssertTrue(callbackReleased)
        try FileManager.default.removeItem(at: pcmGate)
        let pcmReleased = await wait {
            trace.all().contains { $0.hasPrefix("g0.b10u.releaseOpen ") && self.fields($0)["id"] == id }
        }
        let settled = await wait {
            let events = trace.all()
            switch mode {
            case "control": return events.contains { $0.hasPrefix("g0.b10u.fire ") && self.fields($0)["id"] == id }
            case "clear": return events.contains { $0 == "g0.b10u.clear" }
            case "stop":
                // The host retains its last playback epoch during Stop; the
                // public epoch is invalidated independently. Require closure
                // of this exact decoder and reset after releasing the PCM gate.
                guard let release = events.firstIndex(where: {
                    $0.hasPrefix("g0.b10u.releaseOpen ") && self.fields($0)["id"] == id
                }), let close = events.indices.dropFirst(release + 1).first(where: {
                    events[$0].hasPrefix("g0.b10u.close ") && self.fields(events[$0])["id"] == id
                }) else { return false }
                return events.dropFirst(close + 1).contains { $0.hasPrefix("g0.b10u.reset ") }
                    && engine.loadEpoch != epoch && engine.currentTrack == nil
            default: return false
            }
        }
        XCTAssertTrue(pcmReleased)
        XCTAssertTrue(settled)
        try? await Task.sleep(for: .milliseconds(500))
        let events = trace.all()
        let release = try XCTUnwrap(events.first { $0.hasPrefix("g0.b10u.releaseOpen ") && fields($0)["id"] == id })
        let acceptRelease = try XCTUnwrap(events.first { $0.hasPrefix("g0.b10u.acceptRelease ") })
        var row: [String: Any] = [:]
        row["schema"] = "apolo.b10.acceptanceWindow.v1"
        row["case"] = mode
        row["initialPCM"] = initialPCM
        row["callbackEntered"] = callbackEntered
        row["pcmGated"] = pcmGated
        row["committedBeforeBoundary"] = committed
        row["acceptedBeforeBoundary"] = accepted
        row["framesBeforeBoundary"] = framesBefore
        row["currentBefore"] = currentBefore
        row["currentAtBoundary"] = currentAtBoundary
        row["callbackReleased"] = callbackReleased
        row["callbackExpired"] = fields(acceptRelease)["expired"] != "false"
        row["pcmReleased"] = pcmReleased
        row["pcmExpired"] = fields(release)["gateStillPresent"] != "false"
        row["settled"] = settled
        row["generationChanged"] = fields(release)["changed"] == "true"
        row["sessionChanged"] = fields(release)["sessionChanged"] == "true"
        row["commitCount"] = events.filter { $0.hasPrefix("g0.b10u.success ") && fields($0)["id"] == id }.count
        row["gatedFrames"] = frames(events, id: id)
        row["pcmDiscardCount"] = events.filter { $0.hasPrefix("g0.b10u.discardPCM ") && fields($0)["id"] == id }.count
        row["acceptedIDs"] = events.filter { $0.hasPrefix("g0.b10u.advance ") }.compactMap { fields($0)["reservation"] }
        row["rejectedIDs"] = events.filter { $0.hasPrefix("g0.b10u.reject ") }.compactMap { fields($0)["reservation"] }
        row["currentAfter"] = engine.currentTrack?.url.lastPathComponent ?? "none"
        row["remaining"] = engine.nextTracks.map { $0.url.lastPathComponent }
        row["finalState"] = String(describing: engine.state)
        let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]), uniformTypeIdentifier: "public.json")
        attachment.name = "B10-AcceptanceWindow-\(mode).json"; attachment.lifetime = .keepAlways; add(attachment)
        let log = XCTAttachment(string: events.joined(separator: "\n"))
        log.name = "B10-AcceptanceWindow-\(mode)-trace"; log.lifetime = .keepAlways; add(log)
        #endif
    }
    @MainActor func testControl() async throws { try await run("control") }
    @MainActor func testClear() async throws { try await run("clear") }
    @MainActor func testStop() async throws { try await run("stop") }
}
