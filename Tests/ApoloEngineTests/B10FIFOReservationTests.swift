import Foundation
import XCTest
@testable import ApoloEngine

/// Real renderer, sequential public enqueues. Reservation IDs in runner only.
final class B10FIFOReservationTests: XCTestCase {
    private final class Trace: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String] = []
        func record(_ event: String) {
            guard event.hasPrefix("g0.b10m.") || event.hasPrefix("renderer.finish") ||
                event.hasPrefix("renderer.firstPCM ") else { return }
            lock.lock(); entries.append(event); lock.unlock()
        }
        func all() -> [String] { lock.lock(); defer { lock.unlock() }; return entries }
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["APOLO_G0_B10_FIFO_RESERVATIONS"] == "1")
    }

    private func fixture(_ name: String) throws -> URL {
        try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "flac", subdirectory: "Fixtures/G0/B10MulticodecReopen"))
    }

    @MainActor private func wait(_ seconds: Double = 25, _ condition: () -> Bool) async -> Bool {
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
        let first = try fixture("b10l-long")
        let good = try fixture("b10l-good")
        let other = try fixture("b10l-other")
        let late = try fixture("b10l-late")
        let missing = first.deletingLastPathComponent().appendingPathComponent("b10l-missing.flac")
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
        let targets: [URL]
        switch mode {
        case "single": targets = [good]
        case "distinct": targets = [good, other, good]
        case "duplicate": targets = [good, good, other]
        case "missingHead": targets = [missing, good]
        case "lateHead": targets = [late, good]
        case "clear": targets = [good, other]
        default: throw NSError(domain: "B10FIFOScenario", code: 1)
        }
        for target in targets { await engine.enqueueNext(ApoloTrack(url: target)) }
        let queued = engine.nextTracks.map { $0.url.lastPathComponent }
        let allQueued = await wait(3) {
            trace.all().filter { $0.hasPrefix("g0.b10m.queued ") }.count == targets.count
        }
        XCTAssertTrue(allQueued)
        if mode == "clear" {
            engine.clearQueue()
            let cleared = await wait(3) { trace.all().contains { $0 == "g0.b10m.clear" } }
            XCTAssertTrue(cleared)
        }
        let finished = await wait {
            trace.all().contains { $0.hasPrefix("renderer.finishFired epoch=\(epoch) ") }
        }
        XCTAssertTrue(finished)
        let snapshot = trace.all()
        let enqueued = snapshot.filter { $0.hasPrefix("g0.b10m.queued ") }.map(fields)
        let successes = snapshot.filter { $0.hasPrefix("g0.b10m.success ") }.map(fields)
        let failed = snapshot.filter { $0.hasPrefix("g0.b10m.failure ") }.map(fields)
        let accepted = snapshot.filter { $0.hasPrefix("g0.b10m.advance ") }.map(fields)
        let buffers = snapshot.filter { $0.hasPrefix("g0.b10m.buffer ") }.map(fields)
        let reservations = enqueued.compactMap { $0["reservation"] }
        let played = successes.compactMap { $0["reservation"] }
        let acceptedIDs = accepted.compactMap { $0["reservation"] }
        let beforeFirstAttempt = snapshot.firstIndex { $0.hasPrefix("g0.b10m.attempt ") }
        let queuedBeforeAttempt = beforeFirstAttempt.map { index in
            snapshot.prefix(index).filter { $0.hasPrefix("g0.b10m.queued ") }.count
        } ?? enqueued.count
        let frames = Dictionary(grouping: buffers, by: { $0["id"] ?? "none" }).values.map {
            $0.compactMap { $0["frames"].flatMap(Int.init) }.reduce(0,+)
        }.sorted()
        XCTAssertFalse(frames.isEmpty)
        let row: [String: Any] = [
            "schema": "apolo.b10.fifo.v1", "case": mode, "initialPCM": initialPCM,
            "finished": finished, "allQueued": allQueued, "queuedBeforeAttempt": queuedBeforeAttempt,
            "expectedTracks": targets.map { $0.lastPathComponent }, "queueAfterEnqueue": queued,
            "enqueuedIDs": reservations, "playedIDs": played, "acceptedIDs": acceptedIDs,
            "playedTracks": successes.compactMap { $0["track"] },
            "failedIDs": failed.compactMap { $0["reservation"] },
            "failureTracks": failed.compactMap { $0["track"] },
            "failureGainBefore": failed.compactMap { $0["before"].flatMap(Double.init) },
            "failureGainAfter": failed.compactMap { $0["after"].flatMap(Double.init) },
            "current": engine.currentTrack?.url.lastPathComponent ?? "none",
            "remaining": engine.nextTracks.map { $0.url.lastPathComponent },
            "frameCounts": frames, "offsets": successes.compactMap { $0["offset"].flatMap(Double.init) },
            "clockAtOpen": successes.compactMap { $0["clock"].flatMap(Double.init) },
            "priorTimeline": successes.compactMap { $0["priorEnd"].flatMap(Double.init) }
        ]
        XCTAssertEqual(reservations.count, targets.count)
        XCTAssertEqual(Set(reservations).count, targets.count)
        XCTAssertEqual(played, acceptedIDs)
        if mode == "single" { XCTAssertEqual(played, reservations) }
        if mode == "clear" {
            XCTAssertTrue(played.isEmpty)
            XCTAssertTrue(acceptedIDs.isEmpty)
            XCTAssertTrue(failed.isEmpty)
            XCTAssertTrue(engine.nextTracks.isEmpty)
            XCTAssertEqual(engine.currentTrack?.url, first)
            XCTAssertEqual(frames, [384000])
        }
        let a = XCTAttachment(data: try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]), uniformTypeIdentifier: "public.json")
        a.name = "B10-FIFO-\(mode).json"; a.lifetime = .keepAlways; add(a)
        let log = XCTAttachment(string: snapshot.joined(separator: "\n"))
        log.name = "B10-FIFO-\(mode)-trace"; log.lifetime = .keepAlways; add(log)
    }

    @MainActor func testSingle() async throws { try await run("single") }
    @MainActor func testDistinct() async throws { try await run("distinct") }
    @MainActor func testDuplicate() async throws { try await run("duplicate") }
    @MainActor func testMissingHead() async throws { try await run("missingHead") }
    @MainActor func testLateHead() async throws { try await run("lateHead") }
    @MainActor func testClear() async throws { try await run("clear") }
}
