import Foundation
import XCTest
@testable import ApoloEngine

/// Real public load/enqueue/stop + actual renderer callbacks on simulator.
/// The runner observes enqueue boundaries, not acoustic output.
final class B10RendererSuccessorTests: XCTestCase {
    private final class Trace: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String] = []
        func record(_ event: String) {
            guard event.hasPrefix("g0.b10l.") || event.hasPrefix("renderer.finish") ||
                event.hasPrefix("renderer.firstPCM ") || event.hasPrefix("renderer.decodeFailure ") else { return }
            lock.lock(); entries.append(event); lock.unlock()
        }
        func all() -> [String] {
            lock.lock(); defer { lock.unlock() }
            return entries
        }
        func contains(_ prefix: String, after: Int = 0) -> Bool {
            all().dropFirst(after).contains { $0.hasPrefix(prefix) }
        }
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["APOLO_G0_B10_RENDERER_SUCCESSORS"] == "1")
    }

    private func fixture(_ name: String, _ ext: String = "flac") throws -> URL {
        try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: ext, subdirectory: "Fixtures/G0/B10MulticodecReopen"))
    }

    @MainActor private func wait(_ seconds: Double = 15, _ condition: () -> Bool) async -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        repeat {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        } while ProcessInfo.processInfo.systemUptime < deadline
        return condition()
    }

    private func emit(_ row: [String: Any], trace: [String]) throws {
        let name = try XCTUnwrap(row["case"] as? String)
        let a = XCTAttachment(data: try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]), uniformTypeIdentifier: "public.json")
        a.name = "B10-Renderer-\(name).json"; a.lifetime = .keepAlways; add(a)
        let log = XCTAttachment(string: trace.joined(separator: "\n"))
        log.name = "B10-Renderer-\(name)-trace"; log.lifetime = .keepAlways; add(log)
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
        let first = try fixture(mode == "multi" ? "b10l-long" : "b10l-first")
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
        let initialEpoch = engine.loadEpoch
        XCTAssertEqual(engine.diagnostics.route, .libavcodec)
        let initialPCM = await wait { trace.contains("renderer.firstPCM epoch=\(initialEpoch) ") }
        XCTAssertTrue(initialPCM, "real renderer callback must enqueue initial PCM")
        var queued: [String] = []
        var exercised = true
        var recovered = false
        var beforeStopTrack = ""
        var beforeStopQueue: [String] = []
        if mode == "multi" {
            await engine.enqueueNext(ApoloTrack(url: good))
            await engine.enqueueNext(ApoloTrack(url: other))
            queued = engine.nextTracks.map { $0.url.lastPathComponent }
            exercised = await wait(20) {
                let events = trace.all()
                guard let index = events.lastIndex(where: { $0.hasPrefix("g0.b10l.success epoch=\(initialEpoch) ") }) else { return false }
                return events.dropFirst(index+1).contains { $0.hasPrefix("renderer.finishFired epoch=\(initialEpoch) ") }
            }
        } else {
            let initialEOF = await wait { trace.contains("renderer.finishScheduled epoch=\(initialEpoch) ") }
            XCTAssertTrue(initialEOF, "renderer must reach first decoder EOF")
            let mark = trace.all().count
            switch mode {
            case "control":
                await engine.enqueueNext(ApoloTrack(url: good))
                exercised = await wait { engine.currentTrack?.url == good }
                recovered = exercised
                XCTAssertTrue(exercised)
                let finished = await wait { trace.contains("renderer.finishScheduled epoch=\(initialEpoch) ", after: mark) }
                XCTAssertTrue(finished)
            case "missing", "late":
                await engine.enqueueNext(ApoloTrack(url: mode == "missing" ? missing : late))
                exercised = await wait { trace.contains("g0.b10l.failure epoch=\(initialEpoch) ", after: mark) }
                XCTAssertTrue(exercised)
                XCTAssertEqual(engine.currentTrack?.url, first)
                queued = engine.nextTracks.map { $0.url.lastPathComponent }
                await engine.enqueueNext(ApoloTrack(url: good))
                recovered = await wait { engine.currentTrack?.url == good }
                XCTAssertTrue(recovered)
                let finished = await wait {
                    let events = trace.all()
                    guard let index = events.lastIndex(where: { $0.hasPrefix("g0.b10l.success epoch=\(initialEpoch) ") }) else { return false }
                    return events.dropFirst(index+1).contains { $0.hasPrefix("renderer.finishScheduled epoch=\(initialEpoch) ") }
                }
                XCTAssertTrue(finished)
            case "stop":
                engine.stop()
                exercised = await wait { trace.contains("g0.b10l.reset epoch=\(initialEpoch) ", after: mark) }
                XCTAssertTrue(exercised)
                try? await Task.sleep(for: .seconds(3))
                XCTAssertEqual(engine.state, .idle)
                XCTAssertNil(engine.currentTrack)
            case "replace":
                try await engine.load(url: good)
                let newEpoch = engine.loadEpoch
                exercised = await wait { trace.contains("renderer.firstPCM epoch=\(newEpoch) ", after: mark) }
                XCTAssertTrue(exercised)
                recovered = exercised
                XCTAssertEqual(engine.currentTrack?.url, good)
                let finished = await wait { trace.contains("renderer.finishFired epoch=\(newEpoch) ", after: mark) }
                XCTAssertTrue(finished)
                try? await Task.sleep(for: .seconds(3))
            default:
                XCTFail("unknown scenario")
            }
        }
        beforeStopTrack = engine.currentTrack?.url.lastPathComponent ?? "none"
        beforeStopQueue = engine.nextTracks.map { $0.url.lastPathComponent }
        let finalEpoch = engine.loadEpoch
        let snapshot = trace.all()
        let successes = snapshot.filter { $0.hasPrefix("g0.b10l.success ") }.map(fields)
        let failures = snapshot.filter { $0.hasPrefix("g0.b10l.failure ") }.map(fields)
        let accepted = snapshot.filter { $0.hasPrefix("g0.b10l.advance ") }.map(fields)
        let buffers = snapshot.filter { $0.hasPrefix("g0.b10l.buffer ") }.map(fields)
        var lastEnd: [String: Double] = [:]
        var boundaries: [[String: Any]] = []
        var previousID: [String: String] = [:]
        var frameCounts: [String: Int] = [:]
        var sameTrackDiscontinuities = 0
        for b in buffers {
            guard let epoch = b["epoch"], let id = b["id"], let pts = b["pts"].flatMap(Double.init),
                  let end = b["end"].flatMap(Double.init), let n = b["frames"].flatMap(Int.init),
                  pts.isFinite, end.isFinite else { XCTFail("invalid buffer telemetry"); continue }
            frameCounts[id, default: 0] += n
            if let prior = lastEnd[epoch] {
                if previousID[epoch] != id {
                    boundaries.append(["epoch": epoch, "gapSeconds": pts-prior])
                } else if abs(pts-prior) > 0.000025 {
                    sameTrackDiscontinuities += 1
                }
            }
            lastEnd[epoch] = end
            previousID[epoch] = id
        }
        XCTAssertFalse(buffers.isEmpty)
        if mode == "control" {
            XCTAssertEqual(successes.count, 1)
            XCTAssertEqual(accepted.count, 1)
            XCTAssertEqual(failures.count, 0)
            XCTAssertEqual(boundaries.count, 1)
        }
        if mode == "missing" || mode == "late" {
            XCTAssertEqual(failures.count, 1)
            XCTAssertEqual(successes.count, 1)
            XCTAssertEqual(accepted.count, 1)
        }
        var staleFinish = false
        var invalidationExercised = false
        if mode == "stop" || mode == "replace" {
            if let scheduleIndex = snapshot.firstIndex(where: { $0.hasPrefix("renderer.finishScheduled epoch=\(initialEpoch) ") }),
               let token = fields(snapshot[scheduleIndex])["token"],
               let resetIndex = snapshot.indices.dropFirst(scheduleIndex+1).first(where: { snapshot[$0].hasPrefix("g0.b10l.reset ") }) {
                let alreadyFired = snapshot[(scheduleIndex+1)..<resetIndex].contains {
                    $0.hasPrefix("renderer.finishFired ") && fields($0)["token"] == token
                }
                invalidationExercised = !alreadyFired
                staleFinish = snapshot.dropFirst(resetIndex+1).contains {
                    $0.hasPrefix("renderer.finishFired ") && fields($0)["token"] == token
                }
            }
            XCTAssertFalse(staleFinish)
        }
        let row: [String: Any] = [
            "schema": "apolo.b10.renderer.v1", "case": mode, "initialPCM": initialPCM,
            "exercised": exercised, "recovered": recovered, "initialEpoch": initialEpoch, "finalEpoch": finalEpoch,
            "queueAfterEnqueue": queued, "currentBeforeStop": beforeStopTrack, "queueBeforeStop": beforeStopQueue,
            "successTracks": successes.compactMap { $0["track"] }, "failureTracks": failures.compactMap { $0["track"] },
            "acceptedTracks": accepted.compactMap { $0["track"] },
            "hostEnqueues": snapshot.filter { $0.hasPrefix("g0.b10l.queued ") }.map(fields),
            "failureGainBefore": failures.compactMap { $0["before"].flatMap(Double.init) },
            "failureGainAfter": failures.compactMap { $0["after"].flatMap(Double.init) },
            "failureDecoderGain": failures.compactMap { $0["decoderGain"].flatMap(Double.init) },
            "frameCounts": frameCounts.values.sorted(), "boundaries": boundaries,
            "sameTrackDiscontinuities": sameTrackDiscontinuities, "staleFinish": staleFinish, "invalidationExercised": invalidationExercised,
            "closeEvents": snapshot.filter { $0.hasPrefix("g0.b10l.close ") }.count
        ]
        try emit(row, trace: snapshot)
    }
    @MainActor func testControl() async throws { try await run("control") }
    @MainActor func testMissing() async throws { try await run("missing") }
    @MainActor func testLate() async throws { try await run("late") }
    @MainActor func testMulti() async throws { try await run("multi") }
    @MainActor func testStop() async throws { try await run("stop") }
    @MainActor func testReplace() async throws { try await run("replace") }
}
