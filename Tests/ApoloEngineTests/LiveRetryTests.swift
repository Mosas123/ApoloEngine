import Foundation
import XCTest
@testable import ApoloEngine

final class LiveRetryTests: XCTestCase {
    func testRetryPolicyHasBoundedBackoff() {
        XCTAssertNil(LiveRetryPolicy.delay(forAttempt: 0))
        XCTAssertEqual(LiveRetryPolicy.delay(forAttempt: 1), 1)
        XCTAssertEqual(LiveRetryPolicy.delay(forAttempt: 2), 2)
        XCTAssertEqual(LiveRetryPolicy.delay(forAttempt: 3), 4)
        XCTAssertNil(LiveRetryPolicy.delay(forAttempt: 4))
        XCTAssertNil(LiveRetryPolicy.delay(forAttempt: 100))
    }

    func testCancelledTokenStopsLateRegistration() {
        let token = LiveStreamCancellation()
        token.cancel()

        let stream = LiveHTTPStream(
            url: URL(string: "https://station.example/stream")!,
            headers: [:]
        )
        token.register(stream)
        stream.start()

        var bytes = [UInt8](repeating: 0, count: 4)
        let start = Date()
        let read = bytes.withUnsafeMutableBufferPointer {
            stream.read(into: $0.baseAddress!, count: 4)
        }
        XCTAssertEqual(read, 0)
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
    }

    func testCancelWakesReadWithoutWaitingForNetworkTimeout() {
        let token = LiveStreamCancellation()
        let stream = LiveHTTPStream(
            url: URL(string: "https://station.example/stream")!,
            headers: [:]
        )
        token.register(stream)

        let started = expectation(description: "reader started")
        let finished = expectation(description: "reader woke")
        let results = ReadResult()
        let trace = CancellationTrace()
        defer { trace.emit("original") }
        DispatchQueue.global(qos: .userInitiated).async {
            trace.mark("reader.started")
            started.fulfill()
            var bytes = [UInt8](repeating: 0, count: 4)
            trace.mark("read.entry")
            let count = bytes.withUnsafeMutableBufferPointer {
                stream.read(into: $0.baseAddress!, count: 4)
            }
            trace.mark("read.return")
            results.store(count)
            trace.mark("finished.beforeFulfill")
            finished.fulfill()
            trace.mark("finished.afterFulfill")
        }

        wait(for: [started], timeout: 1)
        trace.mark("started.waitReturn")
        Thread.sleep(forTimeInterval: 0.05)
        let start = Date()
        trace.mark("cancel.entry")
        token.cancel()
        trace.mark("cancel.return")
        // CI simulators can briefly deschedule the blocked reader due to
        // QoS contention. The important invariant is waking well before the
        // 20-second network read timeout, not a strict 1-second wall clock.
        trace.mark("finished.waitEntry")
        wait(for: [finished], timeout: 8)
        trace.mark("finished.waitReturn")
        let elapsed = Date().timeIntervalSince(start)
        print("G0_LIVE_CANCEL_ORIGINAL wallSeconds=\(elapsed)")
        XCTAssertEqual(results.count, 0)
        XCTAssertLessThan(elapsed, 8)
    }

    // Controls use the same default QoS for reader and closer. No network
    // task is started. A pre-read marker is not proof of condition wait entry.
    func testG0DirectRingCloseTimeline() {
        let ring = LiveAudioBuffer(capacity: 16)
        runCancellationControl(
            name: "ring",
            read: { destination in ring.read(into: destination, count: 4) },
            cancel: { ring.close() },
            failed: { ring.hasFailed }
        )
    }

    func testG0DirectStreamCloseTimeline() {
        let stream = LiveHTTPStream(
            url: URL(string: "https://station.example/stream")!, headers: [:]
        )
        runCancellationControl(
            name: "stream",
            read: { destination in stream.read(into: destination, count: 4) },
            cancel: { stream.close() },
            failed: { stream.hasError }
        )
    }

    func testG0TokenCancelTimeline() {
        let stream = LiveHTTPStream(
            url: URL(string: "https://station.example/stream")!, headers: [:]
        )
        let token = LiveStreamCancellation()
        token.register(stream)
        runCancellationControl(
            name: "token",
            read: { destination in stream.read(into: destination, count: 4) },
            cancel: { token.cancel() },
            failed: { stream.hasError }
        )
    }

    // Paired differential: the only deliberately varied parameter is the
    // reader queue's requested QoS. Fresh token and stream for every trial.
    // Alternate pair order to reduce systematic warm-up/order bias.
    func testG0PairedCancellationReaderQoS() {
        for pair in 1...10 {
            let order: [Bool] = pair.isMultiple(of: 2) ? [true, false] : [false, true]
            for elevated in order {
                let mode = elevated ? "elevated" : "matched"
                let stream = LiveHTTPStream(
                    url: URL(string: "https://station.example/stream")!, headers: [:]
                )
                let token = LiveStreamCancellation()
                token.register(stream)
                runCancellationControl(
                    name: "qos.\(pair).\(mode)",
                    readerQoS: elevated ? .userInitiated : .default,
                    read: { destination in stream.read(into: destination, count: 4) },
                    cancel: { token.cancel() },
                    failed: { stream.hasError }
                )
            }
        }
        print("G0_LIVE_QOS plannedPairs=10 plannedTrials=20 loopReturned=1")
    }

    // Balanced 2x2 factorial: each four-trial block contains every cell.
    // Williams orders balance ordinal position and immediate carryover.
    // Repeat all four orders three times; no success-dependent repetition.
    func testG0CancellationQoSMatrix() {
        let cells: [(String, DispatchQoS, DispatchQoS)] = [
            ("DD", .default, .default),
            ("HD", .userInitiated, .default),
            ("DH", .default, .userInitiated),
            ("HH", .userInitiated, .userInitiated)
        ]
        let orders = [[0, 1, 3, 2], [1, 2, 0, 3], [2, 3, 1, 0], [3, 0, 2, 1]]
        for block in 0..<12 {
            for (position, index) in orders[block % orders.count].enumerated() {
                let (cell, readerQoS, closerQoS) = cells[index]
                let stream = LiveHTTPStream(
                    url: URL(string: "https://station.example/stream")!, headers: [:]
                )
                let token = LiveStreamCancellation()
                token.register(stream)
                runCancellationControl(
                    name: "matrix.\(block + 1).\(position + 1).\(cell)",
                    readerQoS: readerQoS,
                    closerQoS: closerQoS,
                    observeThreadQoS: true,
                    read: { destination in stream.read(into: destination, count: 4) },
                    cancel: { token.cancel() },
                    failed: { stream.hasError }
                )
            }
        }
        print("G0_LIVE_QOS_MATRIX plannedBlocks=12 plannedTrials=48 loopReturned=1")
    }

    private func runCancellationControl(
        name: String,
        readerQoS: DispatchQoS = .default,
        closerQoS: DispatchQoS = .default,
        observeThreadQoS: Bool = false,
        read: @escaping @Sendable (UnsafeMutablePointer<UInt8>) -> Int,
        cancel: @escaping @Sendable () -> Void,
        failed: @escaping @Sendable () -> Bool
    ) {
        let trace = CancellationTrace()
        defer { trace.emit(name) }
        let started = expectation(description: "\(name) reader about to read")
        let finished = expectation(description: "\(name) reader returned")
        let cancelled = expectation(description: "\(name) cancel returned")
        let results = ReadResult()
        let reader = DispatchQueue(label: "g0.reader.\(name)", qos: readerQoS)
        let closer = DispatchQueue(label: "g0.closer.\(name)", qos: closerQoS)
        reader.async {
            if observeThreadQoS {
                trace.recordQoS("reader", Thread.current.qualityOfService.rawValue)
            }
            var bytes = [UInt8](repeating: 0, count: 4)
            trace.mark("reader.started")
            started.fulfill()
            trace.mark("read.entry")
            let count = bytes.withUnsafeMutableBufferPointer {
                read($0.baseAddress!)
            }
            trace.mark("read.return")
            results.store(count)
            trace.mark("finished.beforeFulfill")
            finished.fulfill()
            trace.mark("finished.afterFulfill")
        }
        wait(for: [started], timeout: 1)
        trace.mark("started.waitReturn")
        Thread.sleep(forTimeInterval: 0.05)
        trace.mark("cancel.enqueue")
        closer.async {
            if observeThreadQoS {
                trace.recordQoS("closer", Thread.current.qualityOfService.rawValue)
            }
            trace.mark("cancel.entry")
            cancel()
            trace.mark("cancel.return")
            cancelled.fulfill()
        }
        trace.mark("finished.waitEntry")
        wait(for: [cancelled, finished], timeout: 8)
        trace.mark("finished.waitReturn")
        XCTAssertEqual(results.count, 0)
        XCTAssertFalse(failed(), "Cancellation must not be a network timeout")
        guard let elapsed = trace.seconds(from: "cancel.enqueue", to: "finished.waitReturn"),
              let wake = trace.seconds(from: "cancel.entry", to: "read.return"),
              let close = trace.seconds(from: "cancel.entry", to: "cancel.return") else {
            XCTFail("Missing timeline events")
            return
        }
        XCTAssertGreaterThanOrEqual(wake, 0, "Reader returned before cancellation")
        XCTAssertGreaterThanOrEqual(close, 0)
        XCTAssertLessThan(elapsed, 8)
        XCTAssertLessThan(wake, 8)
        XCTAssertLessThan(close, 8)
    }

    #if DEBUG
    // A gate immediately before NSCondition.wait, while holding the same
    // condition lock, replaces guessing wait entry from a fixed sleep.
    // The closer cannot acquire that lock until the reader releases it.
    // Fresh streams, no URLSession task, no external network.
    func testG0ConditionWakeTimeline() {
        let cells: [(String, DispatchQoS, DispatchQoS)] = [
            ("DD", .default, .default),
            ("HD", .userInitiated, .default),
            ("DH", .default, .userInitiated),
            ("HH", .userInitiated, .userInitiated)
        ]
        let orders = [[0, 1, 3, 2], [1, 2, 0, 3], [2, 3, 1, 0], [3, 0, 2, 1]]
        for block in 0..<8 {
            for index in orders[block % orders.count] {
                let (cell, readerQoS, closerQoS) = cells[index]
                let name = "\(block + 1).\(cell)"
                let gate = DispatchSemaphore(value: 0)
                let stream = LiveHTTPStream(
                    url: URL(string: "https://station.example/stream")!, headers: [:]
                )
                let token = LiveStreamCancellation()
                token.register(stream)
                stream.g0EnableWaitTrace(gate: gate)
                let reader = DispatchQueue(label: "g0.wait.reader.\(name)", qos: readerQoS)
                let closer = DispatchQueue(label: "g0.wait.closer.\(name)", qos: closerQoS)
                let trace = CancellationTrace()
                let group = DispatchGroup()
                let result = ReadResult()
                reader.async(group: group) {
                    trace.recordQoS("reader", Thread.current.qualityOfService.rawValue)
                    var bytes = [UInt8](repeating: 0, count: 4)
                    trace.mark("read.entry")
                    let count = bytes.withUnsafeMutableBufferPointer {
                        stream.read(into: $0.baseAddress!, count: 4)
                    }
                    trace.mark("read.return")
                    result.store(count)
                }
                guard gate.wait(timeout: .now() + .seconds(2)) == .success else {
                    closer.async { token.cancel() }
                    XCTFail("\(name) reader did not reach condition wait gate")
                    return
                }
                trace.mark("cancel.enqueue")
                closer.async(group: group) {
                    trace.recordQoS("closer", Thread.current.qualityOfService.rawValue)
                    trace.mark("cancel.entry")
                    token.cancel()
                    trace.mark("cancel.return")
                }
                guard group.wait(timeout: .now() + .seconds(8)) == .success else {
                    trace.emit("condition.\(name).timeout")
                    XCTFail("\(name) cancellation did not complete in 8s")
                    return
                }
                trace.emit("condition.\(name)")
                XCTAssertEqual(result.count, 0, name)
                XCTAssertFalse(stream.hasError, name)
                guard let t = stream.g0WaitTraceSnapshot() else {
                    XCTFail("\(name) missing condition trace")
                    return
                }
                guard let outerReadReturn = trace.instant("read.return"),
                      let outerCancelEntry = trace.instant("cancel.entry"),
                      let outerCancelReturn = trace.instant("cancel.return") else {
                    XCTFail("\(name) missing absolute outer timestamps")
                    return
                }
                let ordered = [
                    t.readLockEntry, t.readLockAcquired, t.firstWaitEntry,
                    t.closeLockAcquired, t.broadcastEntry, t.broadcastReturn,
                    t.closeUnlockEntry, t.lastWaitReturn, t.readUnlockEntry
                ]
                func ms(_ a: UInt64, _ b: UInt64) -> Double {
                    (Double(b) - Double(a)) / 1_000_000
                }
                let orderingOK = ordered.allSatisfy { $0 > 0 }
                    && zip(ordered, ordered.dropFirst()).allSatisfy { $0.0 <= $0.1 }
                    && t.closeLockEntry > 0 && t.closeLockEntry <= t.closeLockAcquired
                    && outerCancelEntry <= t.closeLockEntry
                    && t.closeUnlockEntry <= outerCancelReturn
                    && t.readUnlockEntry <= outerReadReturn
                print("G0_LIVE_CONDITION case=\(name) waits=\(t.waits) returns=\(t.returns) timedOut=\(t.timedOut ? 1 : 0) closed=\(t.closedAtReadExit ? 1 : 0) failed=\(t.failedAtReadExit ? 1 : 0) ordered=\(orderingOK ? 1 : 0) readLockMs=\(ms(t.readLockEntry,t.readLockAcquired)) closeLockMs=\(ms(t.closeLockEntry,t.closeLockAcquired)) broadcastMs=\(ms(t.broadcastEntry,t.broadcastReturn)) unlockToWaitReturnMs=\(ms(t.closeUnlockEntry,t.lastWaitReturn)) waitReturnToReadUnlockMs=\(ms(t.lastWaitReturn,t.readUnlockEntry)) closeLockToReadUnlockMs=\(ms(t.closeLockEntry,t.readUnlockEntry)) ringExitNs=\(t.readUnlockEntry) closeUnlockEntryNs=\(t.closeUnlockEntry) outerCancelToRingCloseMs=\(ms(outerCancelEntry,t.closeLockEntry)) ringCloseUnlockToCancelReturnMs=\(ms(t.closeUnlockEntry,outerCancelReturn)) ringReadUnlockToOuterReturnMs=\(ms(t.readUnlockEntry,outerReadReturn))")
                XCTAssertTrue(orderingOK, name)
                XCTAssertGreaterThanOrEqual(t.waits, 1, name)
                XCTAssertEqual(t.waits, t.returns, name)
                XCTAssertFalse(t.timedOut, name)
                XCTAssertTrue(t.closedAtReadExit, name)
                XCTAssertFalse(t.failedAtReadExit, name)
                XCTAssertLessThan(ms(t.closeLockEntry,t.readUnlockEntry), 8_000, name)
                guard let wake = trace.seconds(from: "cancel.entry", to: "read.return"),
                      let close = trace.seconds(from: "cancel.entry", to: "cancel.return") else {
                    XCTFail("\(name) missing outer trace")
                    return
                }
                XCTAssertGreaterThanOrEqual(wake, 0, name)
                XCTAssertLessThan(wake, 8, name)
                XCTAssertGreaterThanOrEqual(close, 0, name)
                XCTAssertLessThan(close, 8, name)
            }
        }
        print("G0_LIVE_CONDITION_SUMMARY plannedTrials=32 cells=4 repetitionsPerCell=8 loopReturned=1")
    }
    #endif

    func testTerminalHTTPStatusIsRecordedWithoutSourceURL() {
        let token = LiveStreamCancellation()
        token.recordHTTPStatus(503)
        XCTAssertNil(token.terminalHTTPStatus)
        token.recordHTTPStatus(403)
        XCTAssertEqual(token.terminalHTTPStatus, 403)
        token.recordHTTPStatus(401)
        XCTAssertEqual(token.terminalHTTPStatus, 401)
        token.recordHTTPStatus(200)
        XCTAssertNil(token.terminalHTTPStatus)
    }
}

private final class ReadResult: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int?

    func store(_ count: Int) {
        lock.lock()
        value = count
        lock.unlock()
    }

    var count: Int? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}


/// Monotonic markers only; no logging from the read or close hot path.
/// The timestamp precedes taking the trace lock; print once from the test.
private final class CancellationTrace: @unchecked Sendable {
    private let origin = DispatchTime.now().uptimeNanoseconds
    private let lock = NSLock()
    private var events: [String: UInt64] = [:]
    private var observedQoS: [String: Int] = [:]

    // Foundation reports thread QoS, not necessarily transient scheduler boosts.
    func recordQoS(_ role: String, _ rawValue: Int) {
        lock.lock()
        observedQoS[role] = rawValue
        lock.unlock()
    }

    func mark(_ name: String) {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        events[name] = now
        lock.unlock()
    }

    #if DEBUG
    func instant(_ name: String) -> UInt64? {
        lock.lock()
        defer { lock.unlock() }
        return events[name]
    }
    #endif

    func seconds(from start: String, to end: String) -> Double? {
        lock.lock()
        defer { lock.unlock() }
        guard let a = events[start], let b = events[end] else { return nil }
        return (Double(b) - Double(a)) / 1_000_000_000
    }

    func emit(_ name: String) {
        lock.lock()
        let snapshot = events
        let qosSnapshot = observedQoS
        lock.unlock()
        let fields = snapshot.keys.sorted().map { key in
            let ms = (Double(snapshot[key]!) - Double(origin)) / 1_000_000
            return "\(key)Ms=\(ms)"
        }.joined(separator: " ")
        let qosFields = qosSnapshot.keys.sorted().map { key in
            "\(key)ThreadQoS=\(qosSnapshot[key]!)"
        }.joined(separator: " ")
        print("G0_LIVE_CANCEL case=\(name) \(fields) \(qosFields)")
    }
}
