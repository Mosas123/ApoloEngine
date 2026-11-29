import AVFoundation
import Foundation
import XCTest
@testable import ApoloEngine

// Experimental test-only coordinator. No player or audio-session API in warmup.
@MainActor
private final class B10Warmup {
    private(set) var state = "idle"
    private(set) var starts = 0
    private(set) var completions = 0
    private(set) var staleCompletions = 0
    private var generation = 0
    private var task: Task<Void, Never>?
    var pending: Bool { task != nil }

    @discardableResult
    func start(_ operation: @escaping @MainActor () async throws -> Void) -> Bool {
        guard task == nil, state != "ready" else { return false }
        generation += 1
        let token = generation
        starts += 1
        state = "warming"
        task = Task { [weak self] in
            let result: String
            do {
                try await operation()
                result = "ready"
            } catch {
                result = "failed"
            }
            guard let self else { return }
            // A cancelled operation may return late. Keep the slot occupied
            // until it actually exits, and never publish its result.
            self.task = nil
            if self.generation == token {
                self.completions += 1
                self.state = result
            } else {
                self.staleCompletions += 1
            }
        }
        return true
    }

    func cancel() {
        guard task != nil, state == "warming" else { return }
        generation += 1
        state = "cancelled"
        task?.cancel()
    }

    func join() async { await task?.value }
}

// Deliberately ignores cancellation until released; models late completion.
@MainActor
private final class B10WarmupGate {
    private var continuation: CheckedContinuation<Void, Never>?
    var entered: Bool { continuation != nil }
    func wait() async {
        await withCheckedContinuation { continuation = $0 }
    }
    func release() {
        let c = continuation
        continuation = nil
        c?.resume()
    }
}

final class B10AsyncPrewarmAuditTests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["APOLO_G0_B10_ASYNC_WARM"] == "1")
    }

    @MainActor
    private func waitForGate(_ gate: B10WarmupGate) async throws {
        for _ in 0..<200 {
            if gate.entered { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Warmup did not reach the gate")
        throw NSError(domain: "B10Gate", code: 1)
    }

    @MainActor
    private func record(_ name: String, _ warm: B10Warmup, _ extra: [String: Any] = [:]) throws {
        var row: [String: Any] = [
            "schema": "apolo.b10.asyncwarm.v1", "case": name,
            "state": warm.state, "starts": warm.starts,
            "completions": warm.completions, "staleCompletions": warm.staleCompletions,
            "pending": warm.pending
        ]
        for (key, value) in extra { row[key] = value }
        let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]), uniformTypeIdentifier: "public.json")
        attachment.name = "B10-\(name).json"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    func testDeduplicationAndProgress() async throws {
        let warm = B10Warmup()
        let gate = B10WarmupGate()
        defer { gate.release(); warm.cancel() }
        let start = DispatchTime.now().uptimeNanoseconds
        XCTAssertTrue(warm.start { await gate.wait() })
        let submitMs = elapsed(start)
        XCTAssertEqual(warm.state, "warming")
        for _ in 0..<16 { XCTAssertFalse(warm.start { XCTFail("duplicate") }) }
        try await waitForGate(gate)
        // Main actor can execute this work while the warmup is suspended.
        var ticks = 0
        for _ in 0..<5 { await Task.yield(); ticks += 1 }
        XCTAssertTrue(warm.pending)
        XCTAssertEqual(ticks, 5)
        gate.release()
        await warm.join()
        XCTAssertEqual(warm.state, "ready")
        XCTAssertEqual(warm.starts, 1)
        XCTAssertEqual(warm.completions, 1)
        XCTAssertFalse(warm.start { XCTFail("ready duplicate") })
        try record("dedupe", warm, ["ticks": ticks, "duplicatesRejected": 17, "submitMs": submitMs])
    }

    @MainActor
    func testFailureAndRetry() async throws {
        let warm = B10Warmup()
        XCTAssertTrue(warm.start { throw NSError(domain: "B10Injected", code: 1) })
        await warm.join()
        XCTAssertEqual(warm.state, "failed")
        XCTAssertTrue(warm.start {})
        await warm.join()
        XCTAssertEqual(warm.state, "ready")
        XCTAssertEqual(warm.starts, 2)
        XCTAssertEqual(warm.completions, 2)
        try record("retry", warm)
    }

    @MainActor
    func testCancelLateCompletion() async throws {
        let warm = B10Warmup()
        let gate = B10WarmupGate()
        defer { gate.release(); warm.cancel() }
        XCTAssertTrue(warm.start { await gate.wait() })
        try await waitForGate(gate)
        warm.cancel()
        XCTAssertEqual(warm.state, "cancelled")
        XCTAssertTrue(warm.pending)
        XCTAssertFalse(warm.start { XCTFail("overlapping restart") })
        gate.release()
        await warm.join()
        XCTAssertEqual(warm.state, "cancelled")
        XCTAssertEqual(warm.completions, 0)
        XCTAssertEqual(warm.staleCompletions, 1)
        XCTAssertTrue(warm.start {})
        await warm.join()
        XCTAssertEqual(warm.state, "ready")
        XCTAssertEqual(warm.starts, 2)
        XCTAssertEqual(warm.completions, 1)
        try record("cancel", warm, ["lateDiscarded": true, "restartWhilePendingRejected": true])
    }

    @MainActor
    func testHostIndependentOfPendingWarmup() async throws {
        let warm = B10Warmup()
        let gate = B10WarmupGate()
        let host = AVPlayerHost()
        defer { gate.release(); warm.cancel(); host.stop() }
        let player = try XCTUnwrap(Mirror(reflecting: host).children.first { $0.label == "player" }?.value as? AVQueuePlayer)
        let url = try fixture("aac-stereo")
        XCTAssertTrue(warm.start { await gate.wait() })
        try await waitForGate(gate)
        XCTAssertTrue(player.items().isEmpty)
        let generation = host.loadGeneration
        let start = DispatchTime.now().uptimeNanoseconds
        await host.load(track: ApoloTrack(url: url))
        let loadMs = elapsed(start)
        XCTAssertTrue(warm.pending)
        XCTAssertEqual(player.items().count, 1)
        let item = try XCTUnwrap(player.currentItem)
        XCTAssertEqual((item.asset as? AVURLAsset)?.url, url)
        XCTAssertEqual(host.loadGeneration, generation &+ 1)
        host.play()
        host.pause()
        host.stop()
        let stoppedGeneration = host.loadGeneration
        XCTAssertTrue(player.items().isEmpty)
        XCTAssertTrue(warm.pending)
        warm.cancel()
        gate.release()
        await warm.join()
        XCTAssertEqual(warm.state, "cancelled")
        XCTAssertEqual(warm.staleCompletions, 1)
        XCTAssertEqual(host.loadGeneration, stoppedGeneration)
        XCTAssertTrue(player.items().isEmpty)
        try record("hostPending", warm, ["loadMs": loadMs, "loadBeforeRelease": true, "itemsAfterStop": player.items().count, "generationUnchanged": true])
    }

    @MainActor
    func testRealLookupOverlapsHost() async throws {
        let warm = B10Warmup()
        let url = try fixture("alac-stereo")
        let target = try fixture("eac3-surround")
        let host = AVPlayerHost()
        defer { warm.cancel(); host.stop() }
        let player = try XCTUnwrap(Mirror(reflecting: host).children.first { $0.label == "player" }?.value as? AVQueuePlayer)
        var queryMs: Double = -1
        let submit = DispatchTime.now().uptimeNanoseconds
        XCTAssertTrue(warm.start {
            let start = DispatchTime.now().uptimeNanoseconds
            let asset = AVURLAsset(url: url)
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            guard tracks.count == 1 else { throw NSError(domain: "B10Warmup", code: 2) }
            queryMs = self.elapsed(start)
        })
        let submitMs = elapsed(submit)
        let start = DispatchTime.now().uptimeNanoseconds
        await host.load(track: ApoloTrack(url: target, sourceMIMEType: "audio/eac3"))
        let hostMs = elapsed(start)
        let pendingAtHostReturn = warm.pending
        host.pause()
        XCTAssertEqual(player.items().count, 1)
        XCTAssertEqual((player.currentItem?.asset as? AVURLAsset)?.url, target)
        let generation = host.loadGeneration
        await warm.join()
        XCTAssertEqual(warm.state, "ready")
        XCTAssertTrue(queryMs.isFinite && queryMs >= 0)
        XCTAssertEqual(host.loadGeneration, generation)
        XCTAssertEqual(player.items().count, 1)
        try record("realOverlap", warm, ["submitMs": submitMs, "queryMs": queryMs, "hostMs": hostMs, "pendingAtHostReturn": pendingAtHostReturn, "items": player.items().count, "generationUnchanged": true])
    }

    private func fixture(_ name: String) throws -> URL {
        try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "mp4", subdirectory: "Fixtures/G0/B10Resilience"))
    }

    private func elapsed(_ start: UInt64) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
    }
}
