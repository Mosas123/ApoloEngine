import Foundation
import XCTest
@testable import ApoloEngine

/// Correlates real EOF timers with decoder IDs; no physical output assertion.
final class B10FinishCorrelationTests: XCTestCase {
    private final class Trace: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String] = []
        func record(_ event: String) {
            guard event.hasPrefix("g0.b10n.") || event.hasPrefix("renderer.firstPCM ") ||
                event.hasPrefix("renderer.decodeFailure ") else { return }
            lock.lock(); entries.append(event); lock.unlock()
        }
        func all() -> [String] { lock.lock(); defer { lock.unlock() }; return entries }
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["APOLO_G0_B10_FINISH_CORRELATION"] == "1")
    }

    private func fixture(_ name: String) throws -> URL {
        try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "flac", subdirectory: "Fixtures/G0/B10MulticodecReopen"))
    }

    @MainActor private func wait(_ seconds: Double = 15, _ condition: () -> Bool) async -> Bool {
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

    private func first(_ trace: Trace, prefix: String, after: Int = 0) -> String? {
        trace.all().dropFirst(after).first { $0.hasPrefix(prefix) }
    }

    @MainActor private func run(_ failure: String, afterFinish: Bool) async throws {
        let name = failure + (afterFinish ? "After" : "Before")
        let initial = try fixture("b10l-first")
        let good = try fixture("b10l-good")
        let late = try fixture("b10l-late")
        let missing = initial.deletingLastPathComponent().appendingPathComponent("b10l-missing.flac")
        let engine = ApoloEngine(managesSystemMediaControls: false, managesAudioSession: false)
        let trace = Trace()
        engine.setDiagnosticHandler { trace.record($0) }
        defer { engine.stop(); engine.setDiagnosticHandler(nil) }
        engine.limiterEnabled = false
        engine.trackGainDB = 1
        try await engine.load(url: initial)
        let epoch = engine.loadEpoch
        XCTAssertEqual(engine.diagnostics.route, .libavcodec)
        let firstReady = await wait { self.first(trace, prefix: "g0.b10n.schedule ") != nil }
        XCTAssertTrue(firstReady)
        let firstSchedule = try XCTUnwrap(self.first(trace, prefix: "g0.b10n.schedule "))
        let firstID = try XCTUnwrap(fields(firstSchedule)["id"])
        var oldSchedule = firstSchedule
        if failure != "control" {
            let mark = trace.all().count
            await engine.enqueueNext(ApoloTrack(url: failure == "missing" ? missing : late))
            let observed = await wait {
                let events = trace.all()
                guard let index = events.indices.dropFirst(mark).first(where: { events[$0].hasPrefix("g0.b10n.failure ") }) else { return false }
                return events.dropFirst(index+1).contains { $0.hasPrefix("g0.b10n.schedule ") }
            }
            XCTAssertTrue(observed)
            let events = trace.all()
            let failedIndex = try XCTUnwrap(events.indices.dropFirst(mark).first { events[$0].hasPrefix("g0.b10n.failure ") })
            oldSchedule = try XCTUnwrap(events.dropFirst(failedIndex+1).first { $0.hasPrefix("g0.b10n.schedule ") })
        }
        let oldToken = try XCTUnwrap(fields(oldSchedule)["token"])
        func oldFired() -> Bool {
            trace.all().contains { $0.hasPrefix("g0.b10n.fire ") && fields($0)["token"] == oldToken }
        }
        if afterFinish {
            let fired = await wait { oldFired() }
            XCTAssertTrue(fired)
        }
        let mark = trace.all().count
        let firedBeforeRequest = oldFired()
        let stateBeforeRequest = String(describing: engine.state)
        engine.clearQueue()
        await engine.enqueueNext(ApoloTrack(url: good))
        let started = await wait { self.first(trace, prefix: "g0.b10n.success ", after: mark) != nil }
        XCTAssertTrue(started)
        let success = try XCTUnwrap(self.first(trace, prefix: "g0.b10n.success ", after: mark))
        let sf = fields(success)
        let successorID = try XCTUnwrap(sf["id"])
        let successorReservation = try XCTUnwrap(sf["reservation"])
        let successorFired = await wait {
            trace.all().contains { $0.hasPrefix("g0.b10n.fire ") && fields($0)["id"] == successorID }
        }
        // Allow the main actor's public callbacks to drain after the correlated timer.
        let publicFinished = await wait(3) { engine.currentTrack?.url == good && engine.state == .finished }
        let events = trace.all()
        let firstSuccessIndex = try XCTUnwrap(events.firstIndex(of: success))
        let firstSuccessorEnqueue = try XCTUnwrap(events.indices.dropFirst(mark).first {
            events[$0].hasPrefix("g0.b10n.queued ") && fields(events[$0])["reservation"] == successorReservation
        })
        let oldFireIndex = events.firstIndex { $0.hasPrefix("g0.b10n.fire ") && fields($0)["token"] == oldToken }
        let cancelIndex = events.firstIndex { $0.hasPrefix("g0.b10n.cancel ") && fields($0)["token"] == oldToken }
        let beforeCovered = oldFireIndex.map { $0 > firstSuccessorEnqueue } ?? true
        let phaseCovered = afterFinish ? (oldFireIndex.map { $0 < firstSuccessorEnqueue } ?? false) : beforeCovered
        let firstAnyFire = events.firstIndex { $0.hasPrefix("g0.b10n.fire ") }
        let buffers = events.filter { $0.hasPrefix("g0.b10n.buffer ") }.map(fields)
        func frames(_ id: String) -> Int {
            buffers.filter { $0["id"] == id }.compactMap { $0["frames"].flatMap(Int.init) }.reduce(0,+)
        }
        let fullFrames = frames(successorID)
        let earlyLimit = (firstAnyFire ?? (events.count - 1)) + 1
        var earlyFrames = 0
        for event in events.prefix(earlyLimit) {
            guard event.hasPrefix("g0.b10n.buffer ") else { continue }
            let parsed = fields(event)
            guard parsed["id"] == successorID, let rawFrames = parsed["frames"],
                  let count = Int(rawFrames) else { continue }
            earlyFrames += count
        }
        let fires = events.filter { $0.hasPrefix("g0.b10n.fire ") }.map(fields)
        let schedules = events.filter { $0.hasPrefix("g0.b10n.schedule ") }.map(fields)
        let stale = fires.filter { $0["id"] != $0["currentID"] || $0["token"] != $0["currentToken"] }
        let successorFires = fires.filter { $0["id"] == successorID }
        let successorSchedules = schedules.filter { $0["id"] == successorID }
        let accepted = events.filter { $0.hasPrefix("g0.b10n.advance ") }.map(fields)
        let failureEvents = events.filter { $0.hasPrefix("g0.b10n.failure ") }.map(fields)
        var row: [String: Any] = [:]
        row["schema"] = "apolo.b10.finish.v1"
        row["case"] = name
        row["epoch"] = epoch
        row["phaseCovered"] = phaseCovered
        row["requestedAfterFinish"] = afterFinish
        row["firedBeforeRequest"] = firedBeforeRequest
        row["stateBeforeRequest"] = stateBeforeRequest
        row["oldTokenFired"] = oldFireIndex != nil
        row["oldTokenCancelled"] = cancelIndex != nil
        row["oldFiredAfterSuccess"] = oldFireIndex.map { $0 > firstSuccessIndex } ?? false
        row["successorFired"] = successorFired
        row["publicFinished"] = publicFinished
        row["initialFrames"] = frames(firstID)
        row["successorFrames"] = fullFrames
        row["framesAtFirstAnyFire"] = earlyFrames
        row["successorFireCount"] = successorFires.count
        row["successorScheduleCount"] = successorSchedules.count
        row["staleFireCount"] = stale.count
        row["acceptedIDs"] = accepted.compactMap { $0["reservation"] }
        row["successorReservation"] = successorReservation
        row["failureCount"] = failureEvents.count
        row["failureGainBefore"] = failureEvents.compactMap { $0["before"].flatMap(Double.init) }
        row["failureGainAfter"] = failureEvents.compactMap { $0["after"].flatMap(Double.init) }
        row["offset"] = sf["offset"].flatMap(Double.init) ?? -1
        row["priorEnd"] = sf["priorEnd"].flatMap(Double.init) ?? -1
        row["clockAtOpen"] = sf["clock"].flatMap(Double.init) ?? -1
        row["remaining"] = engine.nextTracks.map { $0.url.lastPathComponent }
        row["finalState"] = String(describing: engine.state)
        let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]), uniformTypeIdentifier: "public.json")
        attachment.name = "B10-Finish-\(name).json"; attachment.lifetime = .keepAlways; add(attachment)
        let log = XCTAttachment(string: events.joined(separator: "\n"))
        log.name = "B10-Finish-\(name)-trace"; log.lifetime = .keepAlways; add(log)
        XCTAssertTrue(successorFired)
        XCTAssertTrue(publicFinished)
        XCTAssertEqual(frames(firstID), 96000)
        XCTAssertEqual(fullFrames, 48000, "wait for the actual successor, not a previous finish")
        XCTAssertEqual(successorFires.count, 1)
        XCTAssertEqual(successorSchedules.count, 1)
        XCTAssertTrue(stale.isEmpty)
        XCTAssertEqual(accepted.compactMap { $0["reservation"] }, [successorReservation])
        XCTAssertTrue(engine.nextTracks.isEmpty)
        XCTAssertEqual(failureEvents.count, failure == "control" ? 0 : 1)
        XCTAssertEqual(row["failureGainBefore"] as? [Double], row["failureGainAfter"] as? [Double])
        if afterFinish { XCTAssertTrue(phaseCovered) }
    }

    @MainActor func testControlBefore() async throws { try await run("control", afterFinish: false) }
    @MainActor func testControlAfter() async throws { try await run("control", afterFinish: true) }
    @MainActor func testMissingBefore() async throws { try await run("missing", afterFinish: false) }
    @MainActor func testMissingAfter() async throws { try await run("missing", afterFinish: true) }
    @MainActor func testLateBefore() async throws { try await run("late", afterFinish: false) }
    @MainActor func testLateAfter() async throws { try await run("late", afterFinish: true) }
}
