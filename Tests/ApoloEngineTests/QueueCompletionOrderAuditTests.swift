#if G0_QUEUE_COMPLETION
import Foundation
import XCTest
@testable import ApoloEngine

/// Gate is injected into disposable CI sources, never into production.
final class QueueCompletionOrderAuditTests: XCTestCase {
    @MainActor private final class Gate {
        var entered = [Int]()
        var successful = [Bool]()
        var released = Set<Int>()
        var releaseAll = false
        var expired = false
        func hold(_ index: Int, _ success: Bool) async {
            entered.append(index)
            successful.append(success)
            let deadline = ProcessInfo.processInfo.systemUptime + 55
            while !releaseAll && !released.contains(index) {
                if Task.isCancelled || ProcessInfo.processInfo.systemUptime >= deadline {
                    expired = true
                    return
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
    }
    private final class Trace: @unchecked Sendable {
        private let lock = NSLock()
        private var firstPCM = false
        func record(_ line: String) {
            lock.lock()
            if line.hasPrefix("renderer.firstPCM ") { firstPCM = true }
            lock.unlock()
        }
        func ready() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return firstPCM
        }
    }
    private func fixture(seconds: Int, marker: Int16) throws -> URL {
        let rate = 44100
        let count = rate * seconds
        var data = Data()
        func ascii(_ s: String) { data.append(contentsOf: s.utf8) }
        func integer<T: FixedWidthInteger>(_ value: T) {
            var v = value.littleEndian
            withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
        }
        ascii("RIFF"); integer(UInt32(36 + count * 4)); ascii("WAVEfmt ")
        integer(UInt32(16)); integer(UInt16(1)); integer(UInt16(2))
        integer(UInt32(rate)); integer(UInt32(rate * 4))
        integer(UInt16(4)); integer(UInt16(16)); ascii("data")
        integer(UInt32(count * 4))
        for i in 0..<count {
            integer(Int16(i % 127) * 16 - marker)
            integer(Int16(i % 97) * 16 - marker)
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        try data.write(to: url)
        return url
    }
    @MainActor private func wait(_ seconds: Double, _ condition: () -> Bool) async -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        while !condition() && ProcessInfo.processInfo.systemUptime < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }
    @MainActor private func run(firstRelease: Int) async throws {
        let current = try fixture(seconds: 8, marker: 500)
        let a = try fixture(seconds: 3, marker: 250)
        let b = try fixture(seconds: 3, marker: 750)
        defer { for url in [current, a, b] { try? FileManager.default.removeItem(at: url) } }
        let engine = ApoloEngine(managesSystemMediaControls: false, managesAudioSession: false)
        let gate = Gate()
        let trace = Trace()
        engine.setDiagnosticHandler { trace.record($0) }
        var tasks = [Task<Void, Never>]()
        defer {
            gate.releaseAll = true
            for task in tasks { task.cancel() }
            engine.g0CompletionGate = nil
            engine.stop()
        }
        try await engine.load(url: current)
        XCTAssertEqual(engine.diagnostics.route, .libavcodec)
        engine.pause()
        guard await wait(20, { trace.ready() && engine.state == .paused }) else {
            XCTFail("No first PCM / pause prerequisite"); return
        }
        let epoch = engine.loadEpoch
        let urls = [a, b, a]
        let tags: [Double] = [1, 2, 3]
        let original = ApoloTrack(url: a)
        var tagged = original
        tagged.effectiveGainDB = 3
        XCTAssertEqual(original, tagged, "Tags must not change value-level identity")
        engine.g0CompletionGate = { index, succeeded in
            await gate.hold(index, succeeded)
        }
        // Serial reservation, concurrent suspended preparations. Unique gain
        // tags identify occurrences without changing track equality.
        for index in urls.indices {
            engine.trackGainDB = tags[index]
            var track = ApoloTrack(url: urls[index])
            track.effectiveGainDB = tags[index]
            let reservedTrack = track
            tasks.append(Task { @MainActor in await engine.enqueueNext(reservedTrack) })
            guard await wait(8, { gate.entered.count == index + 1 }) else {
                XCTFail("Preparation did not reach gate \(index)"); return
            }
        }
        XCTAssertEqual(gate.entered, [0, 1, 2])
        XCTAssertEqual(gate.successful, [true, true, true])
        XCTAssertEqual(engine.nextTracks.map(\.url), urls)
        XCTAssertEqual(engine.currentTrack?.url, current)
        XCTAssertEqual(engine.loadEpoch, epoch)
        guard !gate.expired, gate.successful == [true, true, true],
              engine.currentTrack?.url == current else {
            XCTFail("Invalid gate / queue prerequisite"); return
        }
        // Release exactly one prepared occurrence; other two cannot dispatch.
        gate.released.insert(firstRelease)
        await tasks[firstRelease].value
        engine.play()
        let advanced = await wait(15, { engine.currentTrack?.url != current })
        guard advanced, let actual = engine.currentTrack, !gate.expired else {
            XCTFail("No real host transition under controlled completion order"); return
        }
        let expectedRemainder = Array(urls.dropFirst())
        let observedRemainder = engine.nextTracks.map(\.url)
        let observedTags = engine.nextTracks.map(\.effectiveGainDB)
        let fifo = actual.url == urls[0]
        let occurrenceFIFO = fifo && abs(actual.effectiveGainDB - tags[0]) < 0.001
        let selectedTagMatches = abs(actual.effectiveGainDB - tags[firstRelease]) < 0.001
        XCTAssertEqual(actual.url, urls[firstRelease], "Only released preparation may reach host")
        XCTAssertTrue(selectedTagMatches, "Host callback must identify released occurrence")
        XCTAssertEqual(engine.loadEpoch, epoch)
        print("G0_QUEUE_COMPLETION release=\(firstRelease) advanced=true fifo=\(fifo) occurrenceFIFO=\(occurrenceFIFO) selectedTagMatches=\(selectedTagMatches) remainderFIFO=\(observedRemainder == expectedRemainder) currentTag=\(actual.effectiveGainDB) remainderTags=\(observedTags.map(String.init(describing:)).joined(separator: ",")) remaining=\(observedRemainder.count) sameEpoch=true")
        // Drain all pending tasks in the same isolated test before Stop.
        gate.releaseAll = true
        for task in tasks { await task.value }
        engine.g0CompletionGate = nil
        engine.stop()
        XCTAssertNil(engine.currentTrack)
        XCTAssertTrue(engine.nextTracks.isEmpty)
    }
    @MainActor func testReleaseHead() async throws { try await run(firstRelease: 0) }
    @MainActor func testReleaseDistinctNonHead() async throws { try await run(firstRelease: 1) }
    @MainActor func testReleaseSecondDuplicate() async throws { try await run(firstRelease: 2) }
}
#endif
