import AetherLibavformat
import AetherLibavutil
import CoreMedia
import Foundation
import Network
import XCTest
@testable import ApoloEngine

final class LiveHTTPStreamTests: XCTestCase {
    func testLiveNetworkStripsICYAndDeliversAudio() {
        runG0ICYTitleDelivery(name: "original", coalesced: false)
    }

    func testG0ICYTitleDeliveryAcrossChunkSchedules() {
        for trial in 0..<24 {
            runG0ICYTitleDelivery(
                name: "repeat.\(trial + 1)",
                coalesced: trial.isMultiple(of: 2)
            )
        }
    }

    private func runG0ICYTitleDelivery(name: String, coalesced: Bool) {
        let parts = [
            Data("abcd".utf8),
            Data([1]) + Data("StreamTitle='A';".utf8),
            Data("efgh".utf8)
        ]
        MockLiveURLProtocol.payload = coalesced
            ? [parts.reduce(into: Data()) { $0.append($1) }] : parts
        MockLiveURLProtocol.headers = [
            "Content-Type": "audio/ogg",
            "icy-metaint": "4",
        ]
        MockLiveURLProtocol.statusCode = 200

        let trace = G0LiveAVIOTrace()
        trace.record("coalesced", coalesced ? 1 : 0)
        defer { trace.emit(name, marker: "G0_ICY_TITLE") }
        let titled = expectation(description: "\(name) title delivered")
        titled.assertForOverFulfill = true
        let titles = LiveTitleRecorder()
        let stream = LiveHTTPStream(
            url: URL(string: "https://radio.mock/stream")!,
            headers: [:],
            capacity: 128,
            configuration: configuration(),
            onICYTitle: { title in
                trace.mark("callback.entry")
                titles.record(title)
                trace.increment("callbacks")
                trace.mark("callback.stored")
                titled.fulfill()
            }
        )
        stream.start()
        defer { stream.close() }

        var bytes = [UInt8](repeating: 0, count: 8)
        var count = 0
        while count < 8 {
            let next = bytes.withUnsafeMutableBufferPointer {
                stream.read(
                    into: $0.baseAddress!.advanced(by: count),
                    count: 8 - count
                )
            }
            if next == 0 { break }
            count += next
        }
        trace.mark("audio.return")
        let immediate = titles.values
        trace.mark("snapshot.return")
        trace.record("immediateCount", immediate.count)
        trace.record("audioBytes", count)
        trace.record("audioExact", bytes == Array("abcdefgh".utf8) ? 1 : 0)
        XCTAssertEqual(count, 8)
        XCTAssertEqual(bytes, Array("abcdefgh".utf8))
        // Reading the audio does not guarantee that the delegate has
        // completed the independent title callback. Keep the old snapshot
        // as evidence, not as the synchronization mechanism.
        wait(for: [titled], timeout: 5)
        trace.mark("title.waitReturn")
        let final = titles.values
        trace.record("finalCount", final.count)
        trace.record("titleExact", final == ["A"] ? 1 : 0)
        XCTAssertEqual(final, ["A"])
        XCTAssertEqual(trace.value("callbacks"), 1)
        if let stored = trace.timestamp("callback.stored"),
           let read = trace.timestamp("audio.return") {
            trace.record("callbackAfterRead", stored > read ? 1 : 0)
        }
    }

    // Deterministic scheduling control: invoke the production delegate with
    // one coalesced packet, but hold only the test's title consumer before it
    // stores the value. The reader must be able to consume the full audio
    // while that consumer is pending. No real network request is started.
    func testG0ICYAudioCanReturnBeforeTitleConsumerStores() throws {
        let trace = G0LiveAVIOTrace()
        defer { trace.emit("controlled", marker: "G0_ICY_TITLE") }
        let entered = expectation(description: "title callback entered")
        let finished = expectation(description: "delegate returned")
        let gate = DispatchSemaphore(value: 0)
        let titles = LiveTitleRecorder()
        let url = try XCTUnwrap(URL(string: "https://radio.mock/controlled"))
        let stream = LiveHTTPStream(
            url: url, headers: [:], capacity: 128,
            onICYTitle: { title in
                trace.mark("callback.entry")
                entered.fulfill()
                let released = gate.wait(timeout: .now() + 5) == .success
                trace.record("gateReleased", released ? 1 : 0)
                titles.record(title)
                trace.increment("callbacks")
                trace.mark("callback.stored")
            }
        )
        let session = URLSession(configuration: .ephemeral)
        let task = session.dataTask(with: url)
        defer { task.cancel(); session.invalidateAndCancel(); stream.close() }
        let response = try XCTUnwrap(HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "audio/ogg", "icy-metaint": "4"]
        ))
        stream.urlSession(session, dataTask: task, didReceive: response) { disposition in
            trace.record("responseAllowed", disposition == .allow ? 1 : 0)
        }
        let payload = Data("abcd".utf8) + Data([1])
            + Data("StreamTitle='A';".utf8) + Data("efgh".utf8)
        DispatchQueue(label: "g0.icy.controlled").async {
            stream.urlSession(session, dataTask: task, didReceive: payload)
            trace.mark("delegate.return")
            finished.fulfill()
        }
        wait(for: [entered], timeout: 3)
        // Avoid a blocking read on a failed setup; release the gate on all
        // paths so the worker can finish and resources can be closed.
        let buffered = stream.bufferedBytes
        trace.record("beforeReadBuffered", buffered)
        XCTAssertEqual(buffered, 8)
        var bytes = [UInt8](repeating: 0, count: 8)
        let count = buffered == 8 ? bytes.withUnsafeMutableBufferPointer {
            stream.read(into: $0.baseAddress!, count: 8)
        } : 0
        trace.mark("audio.return")
        trace.record("audioBytes", count)
        trace.record("audioExact", bytes == Array("abcdefgh".utf8) ? 1 : 0)
        let immediate = titles.values
        trace.record("immediateCount", immediate.count)
        XCTAssertEqual(count, 8)
        XCTAssertEqual(bytes, Array("abcdefgh".utf8))
        XCTAssertTrue(immediate.isEmpty)
        trace.mark("gate.release")
        gate.signal()
        wait(for: [finished], timeout: 5)
        trace.mark("title.waitReturn")
        let final = titles.values
        trace.record("finalCount", final.count)
        trace.record("titleExact", final == ["A"] ? 1 : 0)
        XCTAssertEqual(trace.value("responseAllowed"), 1)
        XCTAssertEqual(trace.value("gateReleased"), 1)
        XCTAssertEqual(trace.value("callbacks"), 1)
        XCTAssertEqual(final, ["A"])
        XCTAssertFalse(stream.hasError)
        let delay = try XCTUnwrap(trace.seconds(from: "audio.return", to: "callback.stored"))
        XCTAssertGreaterThanOrEqual(delay, 0)
    }

    func testRejectedRadioResponseFailsWithoutBufferGrowth() {
        MockLiveURLProtocol.payload = [Data([1, 2, 3])]
        MockLiveURLProtocol.headers = ["Content-Type": "text/html"]
        MockLiveURLProtocol.statusCode = 200

        let stream = LiveHTTPStream(
            url: URL(string: "https://radio.mock/login")!,
            headers: [:],
            capacity: 32,
            configuration: configuration()
        )
        stream.start()
        defer { stream.close() }

        var bytes = [UInt8](repeating: 0, count: 8)
        XCTAssertEqual(bytes.withUnsafeMutableBufferPointer {
            stream.read(into: $0.baseAddress!, count: 8)
        }, 0)
        XCTAssertTrue(stream.hasError)
        XCTAssertEqual(stream.bufferedBytes, 0)
    }

    func test403MarksCancellationTokenAsTerminal() {
        MockLiveURLProtocol.payload = [Data()]
        MockLiveURLProtocol.headers = ["Content-Type": "audio/ogg"]
        MockLiveURLProtocol.statusCode = 403

        let token = LiveStreamCancellation()
        let stream = LiveHTTPStream(
            url: URL(string: "https://radio.mock/restricted")!,
            headers: [:],
            capacity: 32,
            configuration: configuration(),
            onHTTPStatus: { token.recordHTTPStatus($0) }
        )
        token.register(stream)
        stream.start()
        defer { token.cancel() }

        var bytes = [UInt8](repeating: 0, count: 8)
        XCTAssertEqual(bytes.withUnsafeMutableBufferPointer {
            stream.read(into: $0.baseAddress!, count: 8)
        }, 0)
        XCTAssertEqual(token.terminalHTTPStatus, 403)
        XCTAssertTrue(stream.hasError)
    }

#if DEBUG
    private func assertNativeLiveBalance(_ native: G0NativeResourceLedger,
                                         stage: String, format: Int, decoder: Int) {
        let report = native.snapshot()
        XCTAssertEqual(report.duplicates, 0)
        XCTAssertEqual(report.unmatched, 0)
        for kind in G0NativeResourceLedger.Kind.allCases {
            let expected: Int
            switch kind {
            case .format: expected = format
            case .avio, .avioBuffer, .streamRetain: expected = 1
            default: expected = decoder
            }
            let c = report.count(kind)
            XCTAssertEqual(c.acquired, expected, "\(stage) \(kind) acquired")
            XCTAssertEqual(c.released, expected, "\(stage) \(kind) released")
            XCTAssertTrue(c.live.isEmpty, "\(stage) \(kind) live")
        }
        print("G0_NATIVE_LIVE stage=\(stage) \(report.fields)")
    }
#endif

    #if DEBUG
    @MainActor
    func testG0LiveSessionInvalidationAfterStalledTask() throws {
        let trace = G0LiveAVIOTrace()
        defer { trace.emit("stalled", marker: "G0_LIVE_SESSION") }
        let path = "/session/\(UUID().uuidString)"
        let url = try XCTUnwrap(URL(string: "https://g0-probe.mock\(path)"))
        let ready = expectation(description: "stalled response")
        let invalidated = expectation(description: "live session invalidated")
        invalidated.assertForOverFulfill = true
        let fixture = G0ProbeFixture(trace: trace, ready: { ready.fulfill() }, payload: Data())
        G0StalledProbeURLProtocol.registry.insert(fixture, path: path)
        defer { G0StalledProbeURLProtocol.registry.remove(path: path) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [G0StalledProbeURLProtocol.self]
        var stream: LiveHTTPStream? = LiveHTTPStream(url: url, headers: [:], configuration: config)
        weak var observedStream = stream
        stream?.g0ObserveSessionLifecycle { event, error in
            trace.increment(event + ".count")
            trace.mark(event)
            trace.record(event + ".error", error ?? 0)
            if event == "invalidated" { invalidated.fulfill() }
        }
        defer { stream?.close() }
        stream?.start()
        wait(for: [ready], timeout: 5)
        XCTAssertEqual(trace.value("requestCount"), 1)
        XCTAssertNil(trace.timestamp("task.complete"))
        XCTAssertNil(trace.timestamp("invalidated"))
        trace.mark("close.entry")
        stream?.close()
        stream?.close()
        trace.mark("close.return")
        stream = nil
        wait(for: [invalidated], timeout: 5)
        let start = DispatchTime.now().uptimeNanoseconds
        while (observedStream != nil || trace.timestamp("fixture.stopLoading") == nil) &&
                DispatchTime.now().uptimeNanoseconds - start < 5_000_000_000 {
            Thread.sleep(forTimeInterval: 0.01)
        }
        trace.mark("observation.return")
        trace.record("weakAlive", observedStream == nil ? 0 : 1)
        XCTAssertNil(observedStream)
        XCTAssertEqual(trace.value("task.complete.count"), 1)
        XCTAssertEqual(trace.value("task.complete.error"), NSURLErrorCancelled)
        XCTAssertEqual(trace.value("invalidated.count"), 1)
        XCTAssertEqual(trace.value("invalidated.error"), 0)
        XCTAssertEqual(trace.value("stopLoadingCount"), 1)
        XCTAssertEqual(trace.value("requestCount"), 1)
        let close = try XCTUnwrap(trace.timestamp("close.entry"))
        let complete = try XCTUnwrap(trace.timestamp("task.complete"))
        let invalid = try XCTUnwrap(trace.timestamp("invalidated"))
        XCTAssertLessThanOrEqual(close, complete)
        XCTAssertLessThanOrEqual(complete, invalid)
        XCTAssertLessThanOrEqual(try XCTUnwrap(trace.seconds(from: "close.entry", to: "invalidated")), 5)
    }

    @MainActor
    func testG0LiveSessionInvalidationWithSynchronousDeinitObserver() throws {
        let trace = G0LiveAVIOTrace()
        defer { trace.emit("sync-deinit-only", marker: "G0_LIVE_RETENTION") }
        let path = "/session-sync-deinit/\(UUID().uuidString)"
        let url = try XCTUnwrap(URL(string: "https://g0-probe.mock\(path)"))
        let ready = expectation(description: "stalled response")
        let invalidated = expectation(description: "live session invalidated")
        invalidated.assertForOverFulfill = true
        let fixture = G0ProbeFixture(trace: trace, ready: { ready.fulfill() }, payload: Data())
        G0StalledProbeURLProtocol.registry.insert(fixture, path: path)
        defer { G0StalledProbeURLProtocol.registry.remove(path: path) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [G0StalledProbeURLProtocol.self]
        var stream: LiveHTTPStream? = LiveHTTPStream(url: url, headers: [:], configuration: config)
        weak var observedStream = stream
        stream?.g0ObserveSessionLifecycle { event, error in
            trace.increment(event + ".count")
            trace.mark(event)
            trace.record(event + ".error", error ?? 0)
            if event == "invalidated" { invalidated.fulfill() }
        }
        defer { stream?.close() }
        stream?.start()
        wait(for: [ready], timeout: 5)
        XCTAssertEqual(trace.value("requestCount"), 1)
        XCTAssertNil(trace.timestamp("task.complete"))
        XCTAssertNil(trace.timestamp("invalidated"))
        trace.mark("close.entry")
        stream?.close()
        stream?.close()
        trace.mark("close.return")
        stream = nil
        wait(for: [invalidated], timeout: 5)
        let start = DispatchTime.now().uptimeNanoseconds
        trace.mark("observation.begin")
        // Keep the synchronous wait, close/drop scope and sleep interval.
        // Only the loop predicate changes: never promote the weak reference here.
        while (trace.timestamp("stream.deinit") == nil || trace.timestamp("fixture.stopLoading") == nil) &&
                DispatchTime.now().uptimeNanoseconds - start < 5_000_000_000 {
            Thread.sleep(forTimeInterval: 0.01)
        }
        trace.mark("observation.return")
        trace.record("weakAlive", observedStream == nil ? 0 : 1)
        XCTAssertNil(observedStream)
        XCTAssertEqual(trace.value("stream.deinit.count"), 1)
        XCTAssertEqual(trace.value("task.complete.count"), 1)
        XCTAssertEqual(trace.value("task.complete.error"), NSURLErrorCancelled)
        XCTAssertEqual(trace.value("invalidated.count"), 1)
        XCTAssertEqual(trace.value("invalidated.error"), 0)
        XCTAssertEqual(trace.value("stopLoadingCount"), 1)
        XCTAssertEqual(trace.value("requestCount"), 1)
        let close = try XCTUnwrap(trace.timestamp("close.entry"))
        let complete = try XCTUnwrap(trace.timestamp("task.complete"))
        let invalid = try XCTUnwrap(trace.timestamp("invalidated"))
        XCTAssertLessThanOrEqual(close, complete)
        XCTAssertLessThanOrEqual(complete, invalid)
        XCTAssertLessThanOrEqual(try XCTUnwrap(trace.seconds(from: "close.entry", to: "invalidated")), 5)
        let destroyed = try XCTUnwrap(trace.timestamp("stream.deinit"))
        XCTAssertGreaterThanOrEqual(destroyed, close)
        if destroyed >= start {
            XCTAssertLessThanOrEqual(destroyed - start, 5_000_000_000)
        }
    }

    @MainActor
    func testG0LiveSessionInvalidationWithSynchronousScopedPool() throws {
        let trace = G0LiveAVIOTrace()
        defer { trace.emit("sync-scoped-pool", marker: "G0_LIVE_RETENTION") }
        let path = "/session-sync-pool/\(UUID().uuidString)"
        let url = try XCTUnwrap(URL(string: "https://g0-probe.mock\(path)"))
        let ready = expectation(description: "stalled response")
        let invalidated = expectation(description: "live session invalidated")
        invalidated.assertForOverFulfill = true
        let fixture = G0ProbeFixture(trace: trace, ready: { ready.fulfill() }, payload: Data())
        G0StalledProbeURLProtocol.registry.insert(fixture, path: path)
        defer { G0StalledProbeURLProtocol.registry.remove(path: path) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [G0StalledProbeURLProtocol.self]
        var stream: LiveHTTPStream? = LiveHTTPStream(url: url, headers: [:], configuration: config)
        weak var observedStream = stream
        stream?.g0ObserveSessionLifecycle { event, error in
            trace.increment(event + ".count")
            trace.mark(event)
            trace.record(event + ".error", error ?? 0)
            if event == "invalidated" { invalidated.fulfill() }
        }
        defer { stream?.close() }
        stream?.start()
        wait(for: [ready], timeout: 5)
        XCTAssertEqual(trace.value("requestCount"), 1)
        XCTAssertNil(trace.timestamp("task.complete"))
        XCTAssertNil(trace.timestamp("invalidated"))
        trace.mark("close.entry")
        autoreleasepool {
            stream?.close()
            stream?.close()
            trace.mark("close.return")
            stream = nil
        }
        wait(for: [invalidated], timeout: 5)
        let start = DispatchTime.now().uptimeNanoseconds
        trace.mark("observation.begin")
        // Match the synchronous deinit-only arm, changing only the close/drop pool.
        // Never promote the weak reference in the observation loop.
        while (trace.timestamp("stream.deinit") == nil || trace.timestamp("fixture.stopLoading") == nil) &&
                DispatchTime.now().uptimeNanoseconds - start < 5_000_000_000 {
            Thread.sleep(forTimeInterval: 0.01)
        }
        trace.mark("observation.return")
        trace.record("weakAlive", observedStream == nil ? 0 : 1)
        XCTAssertNil(observedStream)
        XCTAssertEqual(trace.value("stream.deinit.count"), 1)
        XCTAssertEqual(trace.value("task.complete.count"), 1)
        XCTAssertEqual(trace.value("task.complete.error"), NSURLErrorCancelled)
        XCTAssertEqual(trace.value("invalidated.count"), 1)
        XCTAssertEqual(trace.value("invalidated.error"), 0)
        XCTAssertEqual(trace.value("stopLoadingCount"), 1)
        XCTAssertEqual(trace.value("requestCount"), 1)
        let close = try XCTUnwrap(trace.timestamp("close.entry"))
        let complete = try XCTUnwrap(trace.timestamp("task.complete"))
        let invalid = try XCTUnwrap(trace.timestamp("invalidated"))
        XCTAssertLessThanOrEqual(close, complete)
        XCTAssertLessThanOrEqual(complete, invalid)
        XCTAssertLessThanOrEqual(try XCTUnwrap(trace.seconds(from: "close.entry", to: "invalidated")), 5)
        let destroyed = try XCTUnwrap(trace.timestamp("stream.deinit"))
        XCTAssertGreaterThanOrEqual(destroyed, close)
        if destroyed >= start {
            XCTAssertLessThanOrEqual(destroyed - start, 5_000_000_000)
        }
    }

    @MainActor
    func testG0LiveSessionInvalidationWithoutBlockingObserver() async throws {
        let trace = G0LiveAVIOTrace()
        defer { trace.emit("async", marker: "G0_LIVE_RETENTION") }
        let path = "/session-async/\(UUID().uuidString)"
        let url = try XCTUnwrap(URL(string: "https://g0-probe.mock\(path)"))
        let ready = expectation(description: "async stalled response")
        let invalidated = expectation(description: "async invalidation")
        invalidated.assertForOverFulfill = true
        let fixture = G0ProbeFixture(trace: trace, ready: { ready.fulfill() }, payload: Data())
        G0StalledProbeURLProtocol.registry.insert(fixture, path: path)
        defer { G0StalledProbeURLProtocol.registry.remove(path: path) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [G0StalledProbeURLProtocol.self]
        var stream: LiveHTTPStream? = LiveHTTPStream(url: url, headers: [:], configuration: config)
        weak var observedStream = stream
        weak var observedSession: URLSession?
        weak var observedTask: URLSessionDataTask?
        stream?.g0ObserveSessionLifecycle { event, error in
            trace.increment(event + ".count")
            trace.mark(event)
            trace.record(event + ".error", error ?? 0)
            if event == "invalidated" { invalidated.fulfill() }
        }
        defer { stream?.close() }
        stream?.start()
        await fulfillment(of: [ready], timeout: 5)
        autoreleasepool {
            let objects = stream?.g0SessionObjects()
            observedSession = objects?.0
            observedTask = objects?.1
            XCTAssertNotNil(observedSession)
            XCTAssertNotNil(observedTask)
        }
        XCTAssertEqual(trace.value("requestCount"), 1)
        XCTAssertNil(trace.timestamp("task.complete"))
        XCTAssertNil(trace.timestamp("invalidated"))
        trace.mark("close.entry")
        autoreleasepool {
            stream?.close()
            stream?.close()
            trace.mark("close.return")
            stream = nil
        }
        await fulfillment(of: [invalidated], timeout: 5)
        let observationStart = DispatchTime.now().uptimeNanoseconds
        trace.mark("observation.begin")
        // Do not repeatedly promote a weak reference while waiting for destruction.
        // The deinit hook is independent of the weak reads below.
        while (trace.timestamp("stream.deinit") == nil || trace.timestamp("fixture.stopLoading") == nil) &&
                DispatchTime.now().uptimeNanoseconds - observationStart < 5_000_000_000 {
            try await Task.sleep(for: .milliseconds(10))
        }
        trace.mark("observation.return")
        let weakState = autoreleasepool {
            (observedStream == nil ? 0 : 1, observedSession == nil ? 0 : 1, observedTask == nil ? 0 : 1)
        }
        trace.record("weakAlive", weakState.0)
        trace.record("sessionAlive", weakState.1)
        trace.record("taskAlive", weakState.2)
        XCTAssertEqual(weakState.0, 0)
        XCTAssertEqual(trace.value("stream.deinit.count"), 1)
        XCTAssertEqual(trace.value("task.complete.count"), 1)
        XCTAssertEqual(trace.value("task.complete.error"), NSURLErrorCancelled)
        XCTAssertEqual(trace.value("invalidated.count"), 1)
        XCTAssertEqual(trace.value("invalidated.error"), 0)
        XCTAssertEqual(trace.value("stopLoadingCount"), 1)
        XCTAssertEqual(trace.value("requestCount"), 1)
        let close = try XCTUnwrap(trace.timestamp("close.entry"))
        let complete = try XCTUnwrap(trace.timestamp("task.complete"))
        let invalid = try XCTUnwrap(trace.timestamp("invalidated"))
        XCTAssertLessThanOrEqual(close, complete)
        XCTAssertLessThanOrEqual(complete, invalid)
        XCTAssertLessThanOrEqual(try XCTUnwrap(trace.seconds(from: "close.entry", to: "invalidated")), 5)
        let destroyed = try XCTUnwrap(trace.timestamp("stream.deinit"))
        XCTAssertGreaterThanOrEqual(destroyed, close)
        if destroyed >= observationStart {
            XCTAssertLessThanOrEqual(destroyed - observationStart, 5_000_000_000)
        }
        // Session/task weak values are observations, not Foundation deallocation guarantees.
    }

    func testG0LiveDeinitProbeRetentionControl() {
        let trace = G0LiveAVIOTrace()
        defer { trace.emit("retention-control", marker: "G0_LIVE_RETENTION") }
        var owner: LiveHTTPStream? = LiveHTTPStream(
            url: URL(string: "https://g0-probe.mock/retention-control")!,
            headers: [:]
        )
        weak var observed = owner
        owner?.g0ObserveSessionLifecycle { event, _ in
            trace.increment(event + ".count")
            trace.mark(event)
        }
        var deliberateRetain = owner
        owner?.close()
        owner = nil
        XCTAssertNotNil(deliberateRetain)
        XCTAssertTrue(autoreleasepool { observed != nil })
        XCTAssertNil(trace.timestamp("stream.deinit"))
        trace.mark("retain.release")
        autoreleasepool { deliberateRetain = nil }
        XCTAssertTrue(autoreleasepool { observed == nil })
        XCTAssertEqual(trace.value("stream.deinit.count"), 1)
        trace.record("weakAlive", autoreleasepool { observed == nil ? 0 : 1 })
    }

    func testG0LiveSessionPreclosedDoesNotStart() throws {
        let trace = G0LiveAVIOTrace()
        defer { trace.emit("preclosed", marker: "G0_LIVE_SESSION") }
        let path = "/session-preclosed/\(UUID().uuidString)"
        let url = try XCTUnwrap(URL(string: "https://g0-probe.mock\(path)"))
        let fixture = G0ProbeFixture(trace: trace, ready: {}, payload: Data())
        G0StalledProbeURLProtocol.registry.insert(fixture, path: path)
        defer { G0StalledProbeURLProtocol.registry.remove(path: path) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [G0StalledProbeURLProtocol.self]
        var stream: LiveHTTPStream? = LiveHTTPStream(url: url, headers: [:], configuration: config)
        weak var observedStream = stream
        stream?.g0ObserveSessionLifecycle { event, error in
            trace.increment(event + ".count")
            trace.mark(event)
        }
        stream?.close()
        stream?.start()
        stream?.close()
        stream = nil
        XCTAssertNil(observedStream)
        // A bounded negative-control observation, not a global assertion
        // about all Foundation activity.
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertNil(trace.timestamp("fixture.sent"))
        XCTAssertNil(trace.timestamp("task.complete"))
        XCTAssertNil(trace.timestamp("invalidated"))
        XCTAssertEqual(trace.value("requestCount") ?? 0, 0)
        trace.record("weakAlive", observedStream == nil ? 0 : 1)
        trace.record("requests", trace.value("requestCount") ?? 0)
        trace.record("completions", trace.value("task.complete.count") ?? 0)
        trace.record("invalidations", trace.value("invalidated.count") ?? 0)
    }
    #endif

    // Real FFmpeg AVIO, but deterministic URLProtocol rather than external TCP.
    // The fixture never finishes or sends a transport error on its own.
    @MainActor
    func testG0CancelEmptyLiveAVIOFromMainActor() {
        runG0StalledAVIO(prefix: false)
    }

    @MainActor
    func testG0CancelLiveAVIOAfterExactPrefixFromMainActor() {
        runG0StalledAVIO(prefix: true)
    }

    @MainActor
    private func runG0StalledAVIO(prefix: Bool) {
        let name = prefix ? "prefix" : "empty"
#if DEBUG
        let native = G0NativeResourceLedger.shared
        guard native.begin() else { XCTFail("Overlapping native capture"); return }
        defer { native.end() }
#endif
        let trace = G0LiveAVIOTrace()
        defer { trace.emit(name) }
        let response = expectation(description: "\(name) HTTP response")
        let entering = expectation(description: "\(name) AVIO read entry")
        let finished = expectation(description: "\(name) owner teardown")
        let token = LiveStreamCancellation()
        let stream = LiveHTTPStream(
            url: URL(string: "https://g0-live.mock/\(name)")!,
            headers: [:],
            configuration: g0Configuration(),
            onHTTPStatus: { status in
                trace.record("status", status)
                response.fulfill()
            }
        )
        token.register(stream)
        defer { token.cancel() }
        let reader = DispatchQueue(label: "g0.live.avio.\(name)", qos: .userInitiated)
        reader.async {
            trace.record("readerQoS", Thread.current.qualityOfService.rawValue)
            guard let transport = LiveHTTPTransport(stream: stream),
                  let context = transport.context else {
                trace.record("setup", 0)
                entering.fulfill()
                finished.fulfill()
                return
            }
            trace.record("setup", 1)
            defer {
                trace.mark("teardown.entry")
                transport.close()
                trace.record("contextNil", transport.context == nil ? 1 : 0)
                trace.mark("teardown.return")
                finished.fulfill()
            }
            if prefix {
                let expected = G0StalledLiveURLProtocol.prefixBytes
                var bytes = [UInt8](repeating: 0, count: expected.count)
                let count = bytes.withUnsafeMutableBufferPointer {
                    avio_read(context, $0.baseAddress!, Int32(expected.count))
                }
                trace.record("prefixRead", Int(count))
                trace.record("prefixExact", Data(bytes) == expected ? 1 : 0)
            }
            trace.record("beforeReadBuffered", stream.bufferedBytes)
            trace.mark("read.entry")
            entering.fulfill()
            var bytes = [UInt8](repeating: 0, count: 4)
            let code = bytes.withUnsafeMutableBufferPointer {
                avio_read(context, $0.baseAddress!, 4)
            }
            trace.mark("read.return")
            trace.record("code", Int(code))
            trace.record("avioError", Int(context.pointee.error))
            trace.record("streamFailed", stream.hasError ? 1 : 0)
        }

        wait(for: [response, entering], timeout: 5)
        Thread.sleep(forTimeInterval: 0.05)
        // Independent evidence that no return has been recorded yet; this
        // is NOT direct observation of NSCondition.wait entry.
        XCTAssertNil(trace.timestamp("read.return"))
        XCTAssertEqual(trace.value("status"), 200)
        XCTAssertEqual(trace.value("setup"), 1)
        XCTAssertEqual(trace.value("beforeReadBuffered"), 0)
        if prefix {
            XCTAssertEqual(trace.value("prefixRead"), G0StalledLiveURLProtocol.prefixBytes.count)
            XCTAssertEqual(trace.value("prefixExact"), 1)
        }
        trace.record("cancelOnMain", Thread.isMainThread ? 1 : 0)
        trace.record("cancelQoS", Thread.current.qualityOfService.rawValue)
        trace.mark("cancel.entry")
        token.cancel()
        trace.mark("cancel.return")
        wait(for: [finished], timeout: 8)
        trace.mark("wait.return")

        XCTAssertEqual(trace.value("cancelOnMain"), 1)
        XCTAssertEqual(trace.value("code"), -5)
        XCTAssertEqual(trace.value("avioError"), -5)
        XCTAssertEqual(trace.value("streamFailed"), 0)
        XCTAssertEqual(trace.value("contextNil"), 1)
#if DEBUG
        assertNativeLiveBalance(native, stage: "avio.\(name)", format: 0, decoder: 0)
#endif
        for endpoint in ["cancel.return", "read.return", "teardown.return", "wait.return"] {
            guard let elapsed = trace.seconds(from: "cancel.entry", to: endpoint) else {
                XCTFail("Missing \(endpoint)")
                continue
            }
            XCTAssertGreaterThanOrEqual(elapsed, 0, endpoint)
            XCTAssertLessThan(elapsed, 8, endpoint)
        }
    }

    @MainActor
    func testG0ClosedLiveAVIODrainsBufferedPrefixThenEIO() throws {
        let trace = G0LiveAVIOTrace()
        defer { trace.emit("buffered") }
        let response = expectation(description: "buffered HTTP response")
        let token = LiveStreamCancellation()
        let stream = LiveHTTPStream(
            url: URL(string: "https://g0-live.mock/buffered")!,
            headers: [:],
            configuration: g0Configuration(),
            onHTTPStatus: { status in
                trace.record("status", status)
                response.fulfill()
            }
        )
        token.register(stream)
        defer { token.cancel() }
        let transport = try XCTUnwrap(LiveHTTPTransport(stream: stream))
        defer { transport.close() }
        let context = try XCTUnwrap(transport.context)
        wait(for: [response], timeout: 5)
        let expected = G0StalledLiveURLProtocol.prefixBytes
        let deadline = DispatchTime.now().uptimeNanoseconds + 5_000_000_000
        while stream.bufferedBytes < expected.count,
              DispatchTime.now().uptimeNanoseconds < deadline {
            Thread.sleep(forTimeInterval: 0.005)
        }
        trace.record("beforeCancelBuffered", stream.bufferedBytes)
        XCTAssertEqual(trace.value("status"), 200)
        XCTAssertEqual(stream.bufferedBytes, expected.count)
        trace.mark("cancel.entry")
        token.cancel()
        trace.mark("cancel.return")
        var bytes = [UInt8](repeating: 0, count: expected.count)
        let count = bytes.withUnsafeMutableBufferPointer {
            avio_read(context, $0.baseAddress!, Int32(expected.count))
        }
        trace.record("prefixRead", Int(count))
        trace.record("prefixExact", Data(bytes) == expected ? 1 : 0)
        XCTAssertEqual(Int(count), expected.count)
        XCTAssertEqual(Data(bytes), expected)
        XCTAssertEqual(stream.bufferedBytes, 0)
        let code = bytes.withUnsafeMutableBufferPointer {
            avio_read(context, $0.baseAddress!, 4)
        }
        trace.mark("read.return")
        trace.record("code", Int(code))
        trace.record("avioError", Int(context.pointee.error))
        trace.record("streamFailed", stream.hasError ? 1 : 0)
        XCTAssertEqual(code, -5)
        XCTAssertEqual(context.pointee.error, -5)
        XCTAssertFalse(stream.hasError)
        transport.close()
        trace.mark("teardown.return")
        trace.record("contextNil", transport.context == nil ? 1 : 0)
        XCTAssertNil(transport.context)
        for endpoint in ["cancel.return", "read.return", "teardown.return"] {
            guard let elapsed = trace.seconds(from: "cancel.entry", to: endpoint) else {
                XCTFail("Missing \(endpoint)")
                continue
            }
            XCTAssertGreaterThanOrEqual(elapsed, 0, endpoint)
            XCTAssertLessThan(elapsed, 8, endpoint)
        }
    }

    @MainActor
    func testG0CancelLiveProbeWithNoBytes() throws {
        try runG0StalledProbe(mode: "empty", preCancelled: false)
    }

    @MainActor
    func testG0CancelLiveProbeWithTruncatedWAVHeader() throws {
        try runG0StalledProbe(mode: "truncated", preCancelled: false)
    }

    @MainActor
    func testG0PreCancelledLiveProbeDoesNotStartRequest() throws {
        try runG0StalledProbe(mode: "preCancelled", preCancelled: true)
    }

    @MainActor
    private func runG0StalledProbe(mode: String, preCancelled: Bool) throws {
#if DEBUG
        let native = G0NativeResourceLedger.shared
        guard native.begin() else { XCTFail("Overlapping native capture"); return }
        defer { native.end() }
#endif
        let trace = G0LiveAVIOTrace()
        defer { trace.emit(mode, marker: "G0_LIVE_PROBE") }
        let fixtureReady = preCancelled ? nil : expectation(description: "\(mode) mock response sent")
        let finished = expectation(description: "\(mode) probe returned")
        let path = "/\(mode)/\(UUID().uuidString)"
        let url = try XCTUnwrap(URL(string: "https://g0-probe.mock\(path)"))
        let fixture = G0ProbeFixture(
            trace: trace,
            ready: { fixtureReady?.fulfill() },
            payload: mode == "truncated" ? G0ProbeFixture.truncatedWAV : Data()
        )
        G0StalledProbeURLProtocol.registry.insert(fixture, path: path)
        defer { G0StalledProbeURLProtocol.registry.remove(path: path) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [G0StalledProbeURLProtocol.self]
        let token = LiveStreamCancellation()
        defer { token.cancel() }
        let diagnostics = AudioDiagnostics()
        diagnostics.setHandler { event in
            if event.hasPrefix("probe.open ") {
                trace.mark("ffmpeg.open.return")
                if let field = event.split(separator: " ").first(where: { $0.hasPrefix("code=") }),
                   let code = Int(field.dropFirst(5)) {
                    trace.record("openCode", code)
                }
            } else if event.hasPrefix("probe.streamInfo ") {
                trace.mark("ffmpeg.streamInfo.return")
            }
        }
        trace.record("cancelOnMain", Thread.isMainThread ? 1 : 0)
        trace.record("cancelQoS", Thread.current.qualityOfService.rawValue)
        if preCancelled {
            trace.mark("cancel.entry")
            token.cancel()
            trace.mark("cancel.return")
        }
        let queue = DispatchQueue(label: "g0.live.probe.\(mode)", qos: .userInitiated)
        queue.async {
            trace.record("probeQoS", Thread.current.qualityOfService.rawValue)
            trace.mark("probe.entry")
            do {
                let source = try OpenedSource.open(
                    url: url,
                    sessionConfiguration: config,
                    isLive: true,
                    liveCancellation: token,
                    diagnostics: diagnostics
                )
                // Unexpected success is still disposed on the probe owner.
                trace.record("opened", 1)
                source.close()
            } catch ApoloError.openFailed(let code) {
                trace.record("opened", 0)
                trace.record("caughtOpenCode", Int(code))
            } catch {
                trace.record("opened", 0)
                trace.record("unexpectedError", 1)
            }
            trace.mark("probe.return")
            finished.fulfill()
        }
        if let fixtureReady {
            wait(for: [fixtureReady], timeout: 5)
            Thread.sleep(forTimeInterval: 0.05)
            XCTAssertNotNil(trace.timestamp("probe.entry"))
            XCTAssertNotNil(trace.timestamp("fixture.sent"))
            XCTAssertNil(trace.timestamp("probe.return"))
            XCTAssertNil(trace.timestamp("ffmpeg.open.return"))
            trace.mark("cancel.entry")
            token.cancel()
            trace.mark("cancel.return")
        }
        wait(for: [finished], timeout: 8)
        trace.mark("wait.return")

        XCTAssertEqual(trace.value("cancelOnMain"), 1)
        XCTAssertEqual(trace.value("opened"), 0)
        XCTAssertNil(trace.value("unexpectedError"))
        let openCode = try XCTUnwrap(trace.value("openCode"))
        XCTAssertLessThan(openCode, 0)
        XCTAssertEqual(trace.value("caughtOpenCode"), openCode)
        XCTAssertNil(trace.timestamp("ffmpeg.streamInfo.return"))
        XCTAssertNil(token.terminalHTTPStatus)
        XCTAssertEqual(trace.value("requestCount") ?? 0, preCancelled ? 0 : 1)
        if !preCancelled {
            XCTAssertEqual(trace.value("fixtureBytes"), fixture.payload.count)
            XCTAssertEqual(trace.value("fixtureStatus"), 200)
        } else {
            XCTAssertNil(trace.timestamp("fixture.sent"))
        }
        for endpoint in ["cancel.return", "ffmpeg.open.return", "probe.return", "wait.return"] {
            let seconds = try XCTUnwrap(trace.seconds(from: "cancel.entry", to: endpoint), endpoint)
            XCTAssertGreaterThanOrEqual(seconds, 0, endpoint)
            XCTAssertLessThan(seconds, 8, endpoint)
        }
#if DEBUG
        assertNativeLiveBalance(native, stage: "probe.\(mode)", format: 1, decoder: 0)
#endif
        // Cancellation can finish its owner before URLProtocol.stopLoading.
        // Observe separately; do not equate this with URLSession invalidation
        // completion. The pre-cancelled control must never issue a request.
        if !preCancelled {
            let start = DispatchTime.now().uptimeNanoseconds
            while trace.timestamp("fixture.stopLoading") == nil &&
                    DispatchTime.now().uptimeNanoseconds - start < 5_000_000_000 {
                Thread.sleep(forTimeInterval: 0.01)
            }
            XCTAssertEqual(trace.value("stopLoadingCount"), 1)
        } else {
            XCTAssertNil(trace.timestamp("fixture.stopLoading"))
        }
    }

    // The two paths separate the raw libavformat result from OpenedSource's
    // mapping. A successful identification after cancellation is observable,
    // not automatically a bug: FFmpeg may have enough cached parameters.
    @MainActor
    func testG0CancelLiveStreamInfoDirect() throws {
        try runG0StalledStreamInfo(direct: true)
    }

    @MainActor
    func testG0CancelLiveStreamInfoThroughOpenedSource() throws {
        try runG0StalledStreamInfo(direct: false)
    }

    @MainActor
    private func runG0StalledStreamInfo(direct: Bool) throws {
        let name = direct ? "direct" : "openedSource"
#if DEBUG
        let native = G0NativeResourceLedger.shared
        guard native.begin() else { XCTFail("Overlapping native capture"); return }
        defer { native.end() }
#endif
        let trace = G0LiveAVIOTrace()
        defer { trace.emit(name, marker: "G0_LIVE_STREAMINFO") }
        let fixtureReady = expectation(description: "\(name) HTTP payload sent")
        let openReady = expectation(description: "\(name) open returned")
        let finished = expectation(description: "\(name) owner returned")
        let path = "/streamInfo/\(UUID().uuidString)"
        let url = try XCTUnwrap(URL(string: "https://g0-probe.mock\(path)"))
        let fixture = G0ProbeFixture(
            trace: trace,
            ready: { fixtureReady.fulfill() },
            payload: G0ProbeFixture.streamInfoWAV
        )
        G0StalledProbeURLProtocol.registry.insert(fixture, path: path)
        defer { G0StalledProbeURLProtocol.registry.remove(path: path) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [G0StalledProbeURLProtocol.self]
        let token = LiveStreamCancellation()
        defer { token.cancel() }
        let diagnostics = AudioDiagnostics()
        diagnostics.setHandler { event in
            if event.hasPrefix("probe.open ") {
                if let field = event.split(separator: " ").first(where: { $0.hasPrefix("code=") }),
                   let code = Int(field.dropFirst(5)) {
                    trace.record("openCode", code)
                }
                trace.mark("open.return")
                openReady.fulfill()
            } else if event.hasPrefix("probe.streamInfo ") {
                trace.mark("streamInfo.successDiagnostic")
            }
        }
        let queue = DispatchQueue(label: "g0.live.streaminfo.\(name)", qos: .userInitiated)
        queue.async {
            trace.record("probeQoS", Thread.current.qualityOfService.rawValue)
            trace.mark("owner.entry")
            defer {
                trace.mark("owner.return")
                finished.fulfill()
            }
            if direct {
                let stream = LiveHTTPStream(
                    url: url, headers: [:], configuration: config,
                    onHTTPStatus: { status in trace.record("status", status) }
                )
                token.register(stream)
                guard let transport = LiveHTTPTransport(stream: stream),
                      let allocated = avformat_alloc_context() else {
                    trace.record("setupFailed", 1)
                    openReady.fulfill()
                    return
                }
                allocated.pointee.pb = transport.context
                var context: UnsafeMutablePointer<AVFormatContext>? = allocated
                defer {
                    if context != nil { avformat_close_input(&context) }
                    transport.close()
                    trace.record("formatNil", context == nil ? 1 : 0)
                    trace.record("avioNil", transport.context == nil ? 1 : 0)
                }
                var options: OpaquePointer?
                _ = av_dict_set(&options, "probesize", "2000000", 0)
                _ = av_dict_set(&options, "analyzeduration", "2000000", 0)
                let openCode = avformat_open_input(&context, nil, nil, &options)
                av_dict_free(&options)
                trace.record("openCode", Int(openCode))
                trace.mark("open.return")
                guard openCode == 0, let opened = context else {
                    openReady.fulfill()
                    return
                }
                trace.mark("streamInfo.entry")
                openReady.fulfill()
                let code = avformat_find_stream_info(opened, nil)
                trace.mark("streamInfo.return")
                trace.record("streamInfoCode", Int(code))
                trace.record("streamCount", Int(opened.pointee.nb_streams))
                trace.record("streamFailed", stream.hasError ? 1 : 0)
            } else {
                do {
                    let source = try OpenedSource.open(
                        url: url, sessionConfiguration: config, isLive: true,
                        liveCancellation: token, diagnostics: diagnostics
                    )
                    trace.mark("source.return")
                    trace.record("outcome", 1)
                    trace.record("audioTracks", source.info.audioTracks.count)
                    source.close()
                    trace.mark("source.close.return")
                } catch ApoloError.unsupportedFormat {
                    trace.mark("source.return")
                    trace.record("outcome", 2)
                } catch ApoloError.noAudioTrack {
                    trace.mark("source.return")
                    trace.record("outcome", 3)
                } catch {
                    trace.mark("source.return")
                    trace.record("outcome", -1)
                }
            }
        }
        wait(for: [fixtureReady, openReady], timeout: 5)
        Thread.sleep(forTimeInterval: 0.05)
        // Both cases must actually have reached a successful open, and remain
        // pending. Early completion is a coverage failure, not a passing stall.
        XCTAssertEqual(trace.value("openCode"), 0)
        XCTAssertNotNil(trace.timestamp("open.return"))
        XCTAssertNil(trace.timestamp("owner.return"))
        if direct {
            XCTAssertNotNil(trace.timestamp("streamInfo.entry"))
            XCTAssertNil(trace.timestamp("streamInfo.return"))
        } else {
            XCTAssertNil(trace.timestamp("source.return"))
            XCTAssertNil(trace.timestamp("streamInfo.successDiagnostic"))
        }
        trace.record("cancelOnMain", Thread.isMainThread ? 1 : 0)
        trace.record("cancelQoS", Thread.current.qualityOfService.rawValue)
        trace.mark("cancel.entry")
        token.cancel()
        trace.mark("cancel.return")
        wait(for: [finished], timeout: 8)
        trace.mark("wait.return")

        XCTAssertEqual(trace.value("cancelOnMain"), 1)
        XCTAssertEqual(trace.value("fixtureStatus"), 200)
        XCTAssertEqual(trace.value("fixtureBytes"), fixture.payload.count)
        XCTAssertEqual(trace.value("requestCount"), 1)
        XCTAssertNil(token.terminalHTTPStatus)
        let beforeCancel = try XCTUnwrap(trace.seconds(from: "open.return", to: "cancel.entry"))
        XCTAssertGreaterThanOrEqual(beforeCancel, 0)
        var endpoints = ["cancel.return", "owner.return", "wait.return"]
        if direct {
            XCTAssertNil(trace.value("setupFailed"))
            XCTAssertEqual(trace.value("status"), 200)
            XCTAssertEqual(trace.value("formatNil"), 1)
            XCTAssertEqual(trace.value("avioNil"), 1)
            XCTAssertEqual(trace.value("streamFailed"), 0)
            let code = try XCTUnwrap(trace.value("streamInfoCode"))
            if code >= 0 {
                XCTAssertGreaterThan(try XCTUnwrap(trace.value("streamCount")), 0)
            }
            endpoints.append("streamInfo.return")
        } else {
            let outcome = try XCTUnwrap(trace.value("outcome"))
            XCTAssertTrue([1, 2, 3].contains(outcome))
            if outcome == 1 {
                XCTAssertGreaterThan(try XCTUnwrap(trace.value("audioTracks")), 0)
                endpoints.append("source.close.return")
            }
            endpoints.append("source.return")
        }
        for endpoint in endpoints {
            let seconds = try XCTUnwrap(trace.seconds(from: "cancel.entry", to: endpoint), endpoint)
            XCTAssertGreaterThanOrEqual(seconds, 0, endpoint)
            XCTAssertLessThan(seconds, 8, endpoint)
        }
#if DEBUG
        // Direct FFmpeg allocation belongs to the test fixture, not Apolo.
        assertNativeLiveBalance(native, stage: "streamInfo.\(name)", format: direct ? 0 : 1, decoder: 0)
#endif
        // The direct pre-call marker and the integrated successful-open
        // diagnostic delimit stages, not the exact NSCondition wait entry.
    }

    // Exercise the public engine, not a reconstructed epoch guard. A normal
    // return from the stale load (rather than openFailed) is required.
    @MainActor
    func testG0StoppedLiveProbeCannotPublishLateSuccess() async throws {
        try await runG0EngineEpoch(replace: false)
    }

    @MainActor
    func testG0ReplacedLiveProbeCannotPublishLateSuccess() async throws {
        try await runG0EngineEpoch(replace: true)
    }

    @MainActor
    private func runG0EngineEpoch(replace: Bool) async throws {
        let name = replace ? "replace" : "stop"
        let trace = G0LiveAVIOTrace()
        defer { trace.emit(name, marker: "G0_LIVE_ENGINE_EPOCH") }
        let station = try G0EpochLoopbackStation(trace: trace)
        let engine = ApoloEngine(
            managesSystemMediaControls: false,
            managesAudioSession: false
        )
        defer {
            engine.setDiagnosticHandler(nil)
            engine.stop()
            station.close()
        }
        engine.setDiagnosticHandler { event in
            if event.hasPrefix("renderer.firstPCM ") {
                trace.increment("firstPCM")
            }
            if event.hasPrefix("lifecycle ") {
                if event.contains(" action=state.playing ") {
                    trace.increment("playingEvents")
                }
                if event.contains(" action=state.failed ") {
                    trace.increment("failedEvents")
                }
            }
        }
        let listening = await g0Until(seconds: 5) {
            trace.timestamp("listener.ready") != nil
        }
        guard listening else {
            XCTFail("Loopback listener did not become ready")
            return
        }
        let port = try XCTUnwrap(station.port)
        let first = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/first.wav"))
        let second = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/second.wav"))
        // Explicit compatibility hint selects the production FFmpeg route,
        // while the HTTP server itself returns normal audio/wav.
        let hint = "audio/x-icy"
        XCTAssertTrue(ApoloEngine.supportsFFmpegLive(first, hint: hint))
        XCTAssertFalse(ApoloEngine.supportsNativeLive(first, hint: hint))
        XCTAssertTrue(ApoloEngine.supportsFFmpegLive(second, hint: hint))
        XCTAssertFalse(ApoloEngine.supportsNativeLive(second, hint: hint))
        let initialEpoch = engine.loadEpoch
        let firstEpoch = initialEpoch &+ 1
        trace.record("initialEpoch", Int(truncatingIfNeeded: initialEpoch))
        let firstTask = Task { @MainActor in
            trace.mark("first.load.entry")
            do {
                try await engine.loadLive(url: first, sourceMIMEType: hint)
                trace.record("first.normalReturn", 1)
            } catch {
                trace.record("first.normalReturn", 0)
            }
            trace.mark("first.load.return")
        }
        defer { firstTask.cancel() }
        let firstSent = await g0Until(seconds: 5) {
            trace.timestamp("first.sent") != nil
        }
        guard firstSent else {
            XCTFail("First HTTP prefix was not sent")
            return
        }
        // A bounded observation window, not an assertion of exact
        // avformat_find_stream_info entry inside the public engine.
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(trace.value("first.bytes"), G0ProbeFixture.streamInfoWAV.count)
        XCTAssertEqual(engine.state, .loading)
        XCTAssertEqual(engine.currentTrack?.url, first)
        XCTAssertEqual(engine.loadEpoch, firstEpoch)
        XCTAssertNil(engine.media)
        XCTAssertNil(trace.timestamp("first.load.return"))
        trace.record("firstPending", trace.timestamp("first.load.return") == nil ? 1 : 0)
        trace.record("firstEpoch", Int(truncatingIfNeeded: firstEpoch))

        if replace {
            trace.mark("invalidate.entry")
            let secondTask = Task { @MainActor in
                trace.mark("second.load.entry")
                do {
                    try await engine.loadLive(url: second, sourceMIMEType: hint)
                    trace.record("second.normalReturn", 1)
                } catch {
                    trace.record("second.normalReturn", 0)
                }
                trace.mark("second.load.return")
            }
            defer { secondTask.cancel() }
            let secondSent = await g0Until(seconds: 5) {
                trace.timestamp("second.sent") != nil
            }
            guard secondSent else {
                XCTFail("Replacement HTTP prefix was not sent")
                return
            }
            try await Task.sleep(for: .milliseconds(250))
            XCTAssertEqual(trace.value("second.bytes"), G0ProbeFixture.streamInfoWAV.count)
            let firstReturned = await g0Until(seconds: 8) {
                trace.timestamp("first.load.return") != nil
            }
            XCTAssertTrue(firstReturned)
            XCTAssertEqual(trace.value("first.normalReturn"), 1)
            XCTAssertEqual(engine.loadEpoch, firstEpoch &+ 1)
            XCTAssertEqual(engine.currentTrack?.url, second)
            XCTAssertEqual(engine.state, .loading)
            XCTAssertNil(engine.media)
            XCTAssertNil(trace.timestamp("second.load.return"))
            trace.record("replacementPreserved", engine.currentTrack?.url == second
                         && engine.state == .loading && engine.media == nil ? 1 : 0)
            trace.record("replacementEpoch", Int(truncatingIfNeeded: engine.loadEpoch))
            trace.mark("stop.entry")
            engine.stop()
            trace.mark("stop.return")
            let secondReturned = await g0Until(seconds: 8) {
                trace.timestamp("second.load.return") != nil
            }
            XCTAssertTrue(secondReturned)
            XCTAssertEqual(trace.value("second.normalReturn"), 1)
            let secondElapsed = try XCTUnwrap(trace.seconds(from: "stop.entry", to: "second.load.return"))
            XCTAssertGreaterThanOrEqual(secondElapsed, 0)
            XCTAssertLessThan(secondElapsed, 8)
        } else {
            trace.mark("invalidate.entry")
            trace.mark("stop.entry")
            engine.stop()
            trace.mark("stop.return")
            let firstReturned = await g0Until(seconds: 8) {
                trace.timestamp("first.load.return") != nil
            }
            XCTAssertTrue(firstReturned)
            XCTAssertEqual(trace.value("first.normalReturn"), 1)
        }

        let invalidationElapsed = try XCTUnwrap(trace.seconds(from: "invalidate.entry", to: "first.load.return"))
        XCTAssertGreaterThanOrEqual(invalidationElapsed, 0)
        XCTAssertLessThan(invalidationElapsed, 8)
        let stopElapsed = try XCTUnwrap(trace.seconds(from: "stop.entry", to: "stop.return"))
        XCTAssertGreaterThanOrEqual(stopElapsed, 0)
        XCTAssertLessThan(stopElapsed, 8)
        let expectedEpoch = firstEpoch &+ (replace ? 2 : 1)
        XCTAssertEqual(engine.loadEpoch, expectedEpoch)
        XCTAssertEqual(engine.state, .idle)
        XCTAssertNil(engine.currentTrack)
        XCTAssertNil(engine.media)
        XCTAssertNil(engine.liveTitle)
        XCTAssertEqual(engine.diagnostics.route, .avPlayer)

        // Observe beyond the first configured live reconnect delay (1s).
        // Sample state continuously rather than relying on a final snapshot.
        let observationStart = DispatchTime.now().uptimeNanoseconds
        var nonIdle = 0
        while DispatchTime.now().uptimeNanoseconds - observationStart < 1_250_000_000 {
            if engine.state != .idle || engine.media != nil || engine.currentTrack != nil
                || engine.loadEpoch != expectedEpoch || engine.liveTitle != nil {
                nonIdle += 1
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        trace.record("nonIdleSamples", nonIdle)
        trace.record("finalEpoch", Int(truncatingIfNeeded: engine.loadEpoch))
        trace.record("idle", engine.state == .idle ? 1 : 0)
        trace.record("mediaNil", engine.media == nil ? 1 : 0)
        trace.record("trackNil", engine.currentTrack == nil ? 1 : 0)
        trace.record("playingEvents", trace.value("playingEvents") ?? 0)
        trace.record("failedEvents", trace.value("failedEvents") ?? 0)
        trace.record("firstPCM", trace.value("firstPCM") ?? 0)
        trace.mark("observation.return")
        XCTAssertEqual(nonIdle, 0)
        XCTAssertEqual(engine.loadEpoch, expectedEpoch)
        XCTAssertEqual(engine.state, .idle)
        XCTAssertNil(engine.media)
        XCTAssertNil(engine.currentTrack)
        XCTAssertNil(engine.liveTitle)
        XCTAssertEqual(trace.value("playingEvents"), 0)
        XCTAssertEqual(trace.value("failedEvents"), 0)
        XCTAssertEqual(trace.value("firstPCM"), 0)
        XCTAssertEqual(trace.value("first.requests"), 1)
        XCTAssertEqual(trace.value("second.requests") ?? 0, replace ? 1 : 0)
        XCTAssertEqual(trace.value("requests"), replace ? 2 : 1)
        XCTAssertNil(trace.value("serverError"))
    }

    @MainActor
    private func g0Until(seconds: Double, _ condition: () -> Bool) async -> Bool {
        let start = DispatchTime.now().uptimeNanoseconds
        while !condition() {
            if Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000 >= seconds {
                return false
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    // Real TCP loopback with paced PCM and a fixed, incomplete prefix.
    // Probe readiness must be observed before cancellation, not assumed.
    @MainActor
    func testG0CancelActiveLiveDecoderAfterExactPCM() async throws {
#if DEBUG
        let native = G0NativeResourceLedger.shared
        guard native.begin() else { XCTFail("Overlapping native capture"); return }
        defer { native.end() }
#endif
        let trace = G0LiveAVIOTrace()
        defer { trace.emit("decoder", marker: "G0_LIVE_ACTIVE") }
        let station = try G0EpochLoopbackStation(
            trace: trace, payload: G0ProbeFixture.activeWAV, paced: true
        )
        let token = LiveStreamCancellation()
        defer { token.cancel(); station.close() }
        let ready = await g0Until(seconds: 5) {
            trace.timestamp("listener.ready") != nil
        }
        guard ready else { XCTFail("Listener not ready"); return }
        let port = try XCTUnwrap(station.port)
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/first.wav"))
        let expectedFrames = G0ProbeFixture.activePCMBytes / 4
        let diagnostics = AudioDiagnostics()
        diagnostics.setHandler { event in
            if event.hasPrefix("probe.open ") && event.contains("code=0") {
                trace.mark("open.success")
            }
            if event.hasPrefix("probe.streamInfo ") {
                trace.mark("streamInfo.success")
            }
        }
        DispatchQueue(label: "g0.active.decoder", qos: .userInitiated).async {
            defer { trace.mark("owner.return") }
            let decoder = AudioDecoder()
            decoder.limiterEnabled = false
            defer {
                decoder.close()
                trace.mark("decoder.close.return")
                do {
                    let next = try decoder.readNextBuffer()
                    trace.record("postCloseNil", next == nil ? 1 : 0)
                } catch {
                    trace.record("postCloseNil", 0)
                }
            }
            do {
                let source = try OpenedSource.open(
                    url: url, isLive: true,
                    liveCancellation: token, diagnostics: diagnostics
                )
                try decoder.adopt(source)
                trace.mark("adopt.return")
                var frames = 0
                var buffers = 0
                var exact = true
                while frames < expectedFrames && buffers < 4096 {
                    guard let buffer = try decoder.readNextBuffer() else {
                        trace.record("earlyEOF", 1)
                        return
                    }
                    let n = CMSampleBufferGetNumSamples(buffer)
                    guard n > 0 else { trace.record("emptyPCM", 1); return }
                    if buffers == 0 { trace.mark("firstPCM") }
                    let pts = CMSampleBufferGetPresentationTimeStamp(buffer)
                    if CMTimeCompare(pts, CMTime(value: Int64(frames), timescale: 48_000)) != 0 {
                        exact = false
                    }
                    guard let block = CMSampleBufferGetDataBuffer(buffer) else {
                        trace.record("missingPCM", 1)
                        return
                    }
                    let size = CMBlockBufferGetDataLength(block)
                    guard size == n * 8 else {
                        trace.record("wrongPCMSize", 1)
                        return
                    }
                    var data = Data(count: size)
                    let copied = data.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
                        CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: size, destination: raw.baseAddress!)
                    }
                    if copied != kCMBlockBufferNoErr || data.contains(where: { $0 != 0 }) {
                        exact = false
                    }
                    frames += n
                    buffers += 1
                }
                trace.record("frames", frames)
                trace.record("buffers", buffers)
                trace.record("pcmExact", exact ? 1 : 0)
                trace.mark("stalledRead.entry")
                do {
                    let next = try decoder.readNextBuffer()
                    trace.record("unexpectedRead", next == nil ? 0 : 1)
                } catch ApoloError.readFailed(let code) {
                    trace.record("readCode", Int(code))
                } catch {
                    trace.record("unexpectedError", 1)
                }
                trace.mark("stalledRead.return")
            } catch {
                trace.record("setupError", 1)
            }
        }

        let pending = await g0Until(seconds: 8) {
            trace.timestamp("stalledRead.entry") != nil || trace.timestamp("owner.return") != nil
        }
        guard pending, trace.timestamp("open.success") != nil,
              trace.timestamp("streamInfo.success") != nil,
              trace.timestamp("firstPCM") != nil,
              trace.timestamp("stalledRead.entry") != nil,
              trace.value("frames") == expectedFrames,
              trace.value("pcmExact") == 1 else {
            trace.record("readinessFailed", 1)
            XCTFail("Active PCM/stalled-read readiness missing before cancellation")
            token.cancel()
            _ = await g0Until(seconds: 8) { trace.timestamp("owner.return") != nil }
            return
        }
        let sent = await g0Until(seconds: 5) {
            trace.timestamp("first.sent") != nil
        }
        guard sent else {
            trace.record("readinessFailed", 2)
            XCTFail("Paced prefix not fully sent")
            token.cancel()
            _ = await g0Until(seconds: 8) { trace.timestamp("owner.return") != nil }
            return
        }
        try await Task.sleep(for: .milliseconds(100))
        guard trace.timestamp("stalledRead.return") == nil,
              trace.timestamp("owner.return") == nil else {
            trace.record("readinessFailed", 3)
            XCTFail("Decoder returned before cancellation")
            return
        }
        let probeSeconds = try XCTUnwrap(trace.seconds(from: "open.success", to: "streamInfo.success"))
        XCTAssertGreaterThanOrEqual(probeSeconds, 0)
        XCTAssertLessThan(probeSeconds, 8)
        trace.record("activeReady", 1)
        trace.record("cancelOnMain", g0IsOnMainThread() ? 1 : 0)
        trace.mark("cancel.entry")
        token.cancel()
        trace.mark("cancel.return")
        let returned = await g0Until(seconds: 8) {
            trace.timestamp("owner.return") != nil
        }
        XCTAssertTrue(returned)
        XCTAssertEqual(trace.value("cancelOnMain"), 1)
        XCTAssertEqual(trace.value("readCode"), -5)
        XCTAssertNil(trace.value("unexpectedRead"))
        XCTAssertNil(trace.value("unexpectedError"))
        XCTAssertNil(trace.value("setupError"))
        XCTAssertEqual(trace.value("postCloseNil"), 1)
#if DEBUG
        assertNativeLiveBalance(native, stage: "active.decoder", format: 1, decoder: 1)
#endif
        XCTAssertEqual(trace.value("requests"), 1)
        XCTAssertEqual(trace.value("first.bytes"), G0ProbeFixture.activeWAV.count)
        XCTAssertEqual(trace.value("first.chunks"), 40)
        XCTAssertNil(trace.value("serverError"))
        for endpoint in ["cancel.return", "stalledRead.return", "decoder.close.return", "owner.return"] {
            let elapsed = try XCTUnwrap(trace.seconds(from: "cancel.entry", to: endpoint))
            XCTAssertGreaterThanOrEqual(elapsed, 0, endpoint)
            XCTAssertLessThan(elapsed, 8, endpoint)
        }
    }

    @MainActor
    func testG0CancelActiveLiveHostAndObserveReset() async throws {
        let trace = G0LiveAVIOTrace()
        defer { trace.emit("host", marker: "G0_LIVE_ACTIVE") }
        let station = try G0EpochLoopbackStation(
            trace: trace, payload: G0ProbeFixture.activeWAV, paced: true
        )
        let token = LiveStreamCancellation()
        let diagnostics = AudioDiagnostics()
        let epoch: UInt64 = 71
        diagnostics.setHandler { event in
            if event.hasPrefix("probe.open ") && event.contains("code=0") {
                trace.mark("open.success")
            } else if event.hasPrefix("probe.streamInfo ") {
                trace.mark("streamInfo.success")
            } else if event.hasPrefix("renderer.decodeFailure ") {
                trace.mark("decodeFailure")
                if let field = event.split(separator: " ").first(where: { $0.hasPrefix("readMs=") }),
                   let ms = Int(field.dropFirst(7)) {
                    trace.record("failedReadMs", ms)
                }
            }
        }
        let host = LibavcodecAudioHost(
            onState: { state, callbackEpoch in
                if callbackEpoch != epoch {
                    trace.increment("wrongEpoch")
                }
                switch state {
                case .loading: trace.mark("host.loading")
                case .playing:
                    trace.increment("playing")
                    trace.mark("host.playing")
                case .failed(let message):
                    trace.increment("failed")
                    trace.record("failedEIO", message.contains("(-5)") ? 1 : 0)
                    trace.mark("host.failed")
                case .idle:
                    trace.increment("idle")
                    trace.markFirst("host.idle")
                case .finished: trace.increment("finished")
                case .paused: trace.increment("paused")
                }
            },
            onTime: { _, _ in },
            onTrackChange: { _, _ in trace.increment("trackChanges") },
            diagnostics: diagnostics
        )
        var resetObserved = false
        defer {
            trace.mark("cleanup.entry")
            token.cancel()
            // Do not enqueue a redundant second reset after the measured
            // reset completed. Preserve fallback cleanup on failure paths.
            if !resetObserved {
                trace.record("cleanupStop", 1)
                host.stop()
            } else {
                trace.record("cleanupStop", 0)
            }
            station.close()
            trace.mark("cleanup.return")
        }
        host.volume = 0
        host.configure(equalizer: .flat, limiterEnabled: false, trackGainDB: 0)
        let ready = await g0Until(seconds: 5) {
            trace.timestamp("listener.ready") != nil
        }
        guard ready else { XCTFail("Listener not ready"); return }
        let port = try XCTUnwrap(station.port)
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/first.wav"))
        let source = try await Task.detached(priority: .userInitiated) {
            try OpenedSource.open(
                url: url, isLive: true, liveCancellation: token, diagnostics: diagnostics
            )
        }.value
        XCTAssertEqual(source.info.audioTracks.count, 1)
        let probeSeconds = try XCTUnwrap(trace.seconds(from: "open.success", to: "streamInfo.success"))
        guard probeSeconds >= 0, probeSeconds < 8 else {
            trace.record("readinessFailed", 1)
            XCTFail("Probe did not complete within 8s without cancellation")
            source.close()
            return
        }
        host.load(source: source, isLive: true, epoch: epoch)
        let playing = await g0Until(seconds: 8) {
            trace.timestamp("host.playing") != nil || trace.timestamp("host.failed") != nil
        }
        guard playing, trace.timestamp("host.playing") != nil else {
            XCTFail("Host did not reach live PCM/playing")
            return
        }
        // Wait for the server to stop sending, then allow the full
        // 3.413s PCM prefix to drain. No natural timeout is acceptable.
        let sent = await g0Until(seconds: 5) {
            trace.timestamp("first.sent") != nil || trace.timestamp("host.failed") != nil
        }
        guard sent, trace.timestamp("first.sent") != nil,
              trace.timestamp("host.failed") == nil else {
            trace.record("readinessFailed", 2)
            XCTFail("Paced prefix not fully sent before host failure")
            return
        }
        try await Task.sleep(for: .milliseconds(4400))
        guard trace.timestamp("host.failed") == nil,
              trace.timestamp("decodeFailure") == nil,
              trace.timestamp("host.idle") == nil else {
            trace.record("readinessFailed", 3)
            XCTFail("Host failed before cancellation")
            return
        }
        let sinceSent = try XCTUnwrap(trace.seconds(from: "first.sent", to: "host.playing"))
        trace.record("playingAfterSend", sinceSent >= 0 ? 1 : 0)
        trace.record("activeReady", 1)
        trace.record("cancelOnMain", g0IsOnMainThread() ? 1 : 0)
        trace.mark("cancel.entry")
        token.cancel()
        trace.mark("cancel.return")
        host.stop()
        trace.mark("stop.enqueueReturn")
        let stopped = await g0Until(seconds: 8) {
            trace.timestamp("host.idle") != nil
        }
        XCTAssertTrue(stopped)
        resetObserved = stopped
        XCTAssertEqual(trace.value("cancelOnMain"), 1)
        XCTAssertNotNil(trace.timestamp("open.success"))
        XCTAssertNotNil(trace.timestamp("streamInfo.success"))
        XCTAssertEqual(trace.value("playing"), 1)
        XCTAssertEqual(trace.value("failed"), 1)
        XCTAssertEqual(trace.value("failedEIO"), 1)
        XCTAssertGreaterThanOrEqual(trace.value("failedReadMs") ?? 0, 100)
        XCTAssertEqual(trace.value("idle"), 1)
        XCTAssertEqual(trace.value("wrongEpoch") ?? 0, 0)
        XCTAssertEqual(trace.value("finished") ?? 0, 0)
        XCTAssertEqual(trace.value("trackChanges") ?? 0, 0)
        XCTAssertEqual(trace.value("requests"), 1)
        XCTAssertEqual(trace.value("first.bytes"), G0ProbeFixture.activeWAV.count)
        XCTAssertEqual(trace.value("first.chunks"), 40)
        XCTAssertNil(trace.value("serverError"))
        for endpoint in ["cancel.return", "decodeFailure", "host.failed", "stop.enqueueReturn", "host.idle"] {
            let elapsed = try XCTUnwrap(trace.seconds(from: "cancel.entry", to: endpoint))
            XCTAssertGreaterThanOrEqual(elapsed, 0, endpoint)
            XCTAssertLessThan(elapsed, 8, endpoint)
        }
        let failureToIdle = try XCTUnwrap(trace.seconds(from: "host.failed", to: "host.idle"))
        XCTAssertGreaterThanOrEqual(failureToIdle, 0)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(trace.value("playing"), 1)
        XCTAssertEqual(trace.value("failed"), 1)
        XCTAssertEqual(trace.value("idle"), 1)
        // idle is emitted after reset/decoder.close on the owner queue,
        // not an independent count of freed allocations or physical silence.
        trace.mark("observation.return")
    }

    @MainActor
    func testG0PublicStopActiveLiveWithICYAndLateDecoderFailure() async throws {
        try await runG0PublicActiveLive(replace: false)
    }

    @MainActor
    func testG0PublicReplaceActiveLiveWithICYAndLateDecoderFailure() async throws {
        try await runG0PublicActiveLive(replace: true)
    }

    @MainActor
    private func runG0PublicActiveLive(replace: Bool) async throws {
        let trace = G0LiveAVIOTrace()
        defer { trace.emit(replace ? "replace" : "stop", marker: "G0_LIVE_PUBLIC_ACTIVE") }
        let station = try G0EpochLoopbackStation(
            trace: trace, payload: G0ProbeFixture.activeWAV,
            paced: true, icyTitles: true
        )
        let engine = ApoloEngine(
            managesSystemMediaControls: false, managesAudioSession: false
        )
        engine.limiterEnabled = false
        defer {
            engine.setDiagnosticHandler(nil)
            engine.stop()
            station.close()
        }
        engine.setDiagnosticHandler { event in
            let fields = event.split(separator: " ")
            guard let field = fields.first(where: { $0.hasPrefix("epoch=") }),
                  let epoch = UInt64(field.dropFirst(6)) else { return }
            if event.hasPrefix("renderer.decodeFailure ") {
                trace.increment("decodeFailure.\(epoch).count")
                trace.mark("decodeFailure.\(epoch)")
                if let readField = fields.first(where: { $0.hasPrefix("readMs=") }),
                   let readMs = Int(readField.dropFirst(7)) {
                    trace.record("decodeFailure.\(epoch).readMs", readMs)
                }
            } else if event.hasPrefix("lifecycle "),
                      let actionField = fields.first(where: { $0.hasPrefix("action=") }) {
                let action = String(actionField.dropFirst(7))
                trace.increment("lifecycle.\(action).\(epoch)")
                trace.mark("lifecycle.\(action).\(epoch)")
                if action == "state.failed" || action == "state.finished" {
                    trace.increment("unexpectedPublishedState")
                }
                if action == "state.playing" {
                    trace.increment("playingEvents")
                }
            }
        }
        let listening = await g0Until(seconds: 5) {
            trace.timestamp("listener.ready") != nil
        }
        guard listening else { XCTFail("Loopback listener not ready"); return }
        let port = try XCTUnwrap(station.port)
        let first = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/first.wav"))
        let second = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/second.wav"))
        let hint = "audio/x-icy"
        XCTAssertTrue(ApoloEngine.supportsFFmpegLive(first, hint: hint))
        XCTAssertFalse(ApoloEngine.supportsNativeLive(first, hint: hint))
        let firstEpoch = engine.loadEpoch &+ 1
        let firstTask = Task { @MainActor in
            trace.mark("first.load.entry")
            do {
                try await engine.loadLive(url: first, sourceMIMEType: hint)
                trace.record("first.normalReturn", 1)
            } catch {
                trace.record("first.normalReturn", 0)
            }
            trace.mark("first.load.return")
        }
        defer { firstTask.cancel() }
        let firstReady = await g0Until(seconds: 8) {
            trace.timestamp("first.sent") != nil
                && trace.value("first.normalReturn") == 1
                && engine.state == .playing && engine.liveTitle == "A"
        }
        guard firstReady else {
            XCTFail("A did not reach actual playing with ICY title")
            return
        }
        XCTAssertEqual(engine.loadEpoch, firstEpoch)
        XCTAssertEqual(engine.currentTrack?.url, first)
        XCTAssertEqual(engine.diagnostics.route, .libavcodec)
        XCTAssertEqual(engine.media?.audioTracks.count, 1)
        XCTAssertEqual(trace.value("first.bytes"), G0ProbeFixture.activeWAV.count)
        XCTAssertEqual(trace.value("first.chunks"), 40)
        trace.record("firstReady", 1)
        // Same validated host observation as #292. Wait until all sent
        // audio could drain, without waiting for the 20-second timeout.
        try await Task.sleep(for: .milliseconds(4400))
        guard engine.state == .playing, engine.liveTitle == "A",
              engine.loadEpoch == firstEpoch,
              trace.timestamp("decodeFailure.\(firstEpoch)") == nil else {
            XCTFail("A failed or changed before explicit invalidation")
            return
        }

        trace.record("cancelOnMain", g0IsOnMainThread() ? 1 : 0)
        trace.mark("first.invalidate.entry")
        var finalEpoch = firstEpoch &+ 1
        if replace {
            XCTAssertTrue(ApoloEngine.supportsFFmpegLive(second, hint: hint))
            XCTAssertFalse(ApoloEngine.supportsNativeLive(second, hint: hint))
            let secondEpoch = firstEpoch &+ 1
            let secondTask = Task { @MainActor in
                trace.mark("second.load.entry")
                do {
                    try await engine.loadLive(url: second, sourceMIMEType: hint)
                    trace.record("second.normalReturn", 1)
                } catch {
                    trace.record("second.normalReturn", 0)
                }
                trace.mark("second.load.return")
            }
            defer { secondTask.cancel() }
            var badReplacementSamples = 0
            let secondReady = await g0Until(seconds: 8) {
                if engine.loadEpoch == secondEpoch {
                    if engine.currentTrack?.url != second
                        || engine.liveTitle == "A"
                        || (engine.state != .loading && engine.state != .playing) {
                        badReplacementSamples += 1
                    }
                } else if engine.loadEpoch != firstEpoch {
                    badReplacementSamples += 1
                }
                return trace.timestamp("second.sent") != nil
                    && trace.value("second.normalReturn") == 1
                    && engine.state == .playing && engine.liveTitle == "B"
            }
            trace.record("badReplacementSamples", badReplacementSamples)
            XCTAssertEqual(badReplacementSamples, 0)
            guard secondReady else {
                XCTFail("B did not reach actual playing with its own ICY title")
                return
            }
            XCTAssertEqual(engine.loadEpoch, secondEpoch)
            XCTAssertEqual(engine.currentTrack?.url, second)
            XCTAssertEqual(engine.media?.audioTracks.count, 1)
            XCTAssertEqual(engine.diagnostics.route, .libavcodec)
            XCTAssertEqual(trace.value("second.bytes"), G0ProbeFixture.activeWAV.count)
            XCTAssertEqual(trace.value("second.chunks"), 40)
            trace.record("secondReady", 1)
            trace.mark("second.ready")
            let oldFailure = try XCTUnwrap(trace.seconds(
                from: "lifecycle.load.\(secondEpoch)", to: "decodeFailure.\(firstEpoch)"
            ))
            XCTAssertGreaterThanOrEqual(oldFailure, 0)
            XCTAssertLessThan(oldFailure, 8)
            XCTAssertGreaterThanOrEqual(trace.value("decodeFailure.\(firstEpoch).readMs") ?? 0, 100)
            XCTAssertEqual(trace.value("decodeFailure.\(firstEpoch).count"), 1)
            let oldFailureToB = try XCTUnwrap(trace.seconds(
                from: "decodeFailure.\(firstEpoch)", to: "lifecycle.state.playing.\(secondEpoch)"
            ))
            XCTAssertGreaterThanOrEqual(oldFailureToB, 0)
            // Observe B beyond A's first retry delay, and allow B's PCM to drain.
            try await Task.sleep(for: .milliseconds(4400))
            guard engine.state == .playing, engine.liveTitle == "B",
                  engine.currentTrack?.url == second, engine.loadEpoch == secondEpoch,
                  trace.timestamp("decodeFailure.\(secondEpoch)") == nil else {
                XCTFail("B not preserved before explicit stop")
                return
            }
            trace.record("replacementPreserved", 1)
            finalEpoch = secondEpoch &+ 1
        }
        let stoppedEpoch = finalEpoch &- 1
        trace.mark("stop.entry")
        engine.stop()
        trace.mark("stop.return")
        XCTAssertEqual(engine.loadEpoch, finalEpoch)
        XCTAssertEqual(engine.state, .idle)
        XCTAssertNil(engine.currentTrack)
        XCTAssertNil(engine.media)
        XCTAssertNil(engine.liveTitle)
        XCTAssertEqual(engine.elapsed, 0)
        XCTAssertEqual(engine.diagnostics.route, .avPlayer)
        let stopSeconds = try XCTUnwrap(trace.seconds(from: "stop.entry", to: "stop.return"))
        XCTAssertGreaterThanOrEqual(stopSeconds, 0)
        XCTAssertLessThan(stopSeconds, 8)

        // Raw host failure is required after generation invalidation.
        // The public engine must not publish it as a new failed state.
        let failureSeen = await g0Until(seconds: 8) {
            trace.timestamp("decodeFailure.\(stoppedEpoch)") != nil
        }
        XCTAssertTrue(failureSeen)
        let failureDelay = try XCTUnwrap(trace.seconds(
            from: "lifecycle.stop.\(finalEpoch)", to: "decodeFailure.\(stoppedEpoch)"
        ))
        XCTAssertGreaterThanOrEqual(failureDelay, 0)
        XCTAssertLessThan(failureDelay, 8)
        XCTAssertGreaterThanOrEqual(trace.value("decodeFailure.\(stoppedEpoch).readMs") ?? 0, 100)
        XCTAssertEqual(trace.value("decodeFailure.\(stoppedEpoch).count"), 1)

        // 8 seconds covers the configured nominal 1+2+4s retry delays,
        // not arbitrary scheduler delays or an unbounded retry lifetime.
        let observationStart = DispatchTime.now().uptimeNanoseconds
        var badIdleSamples = 0
        var samples = 0
        while DispatchTime.now().uptimeNanoseconds - observationStart < 8_000_000_000 {
            samples += 1
            if engine.state != .idle || engine.currentTrack != nil
                || engine.media != nil || engine.liveTitle != nil
                || engine.elapsed != 0 || engine.loadEpoch != finalEpoch
                || engine.diagnostics.route != .avPlayer {
                badIdleSamples += 1
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        trace.record("idleSamples", samples)
        trace.record("badIdleSamples", badIdleSamples)
        trace.record("finalEpoch", Int(truncatingIfNeeded: engine.loadEpoch))
        trace.record("idle", engine.state == .idle ? 1 : 0)
        trace.record("titleNil", engine.liveTitle == nil ? 1 : 0)
        trace.record("unexpectedPublishedState", trace.value("unexpectedPublishedState") ?? 0)
        trace.mark("observation.return")
        XCTAssertEqual(trace.value("cancelOnMain"), 1)
        XCTAssertEqual(badIdleSamples, 0)
        XCTAssertEqual(trace.value("unexpectedPublishedState"), 0)
        XCTAssertEqual(trace.value("playingEvents"), replace ? 2 : 1)
        XCTAssertEqual(trace.value("lifecycle.state.playing.\(firstEpoch)"), 1)
        if replace {
            XCTAssertEqual(trace.value("lifecycle.state.playing.\(firstEpoch &+ 1)"), 1)
        }
        XCTAssertEqual(trace.value("first.requests"), 1)
        XCTAssertEqual(trace.value("second.requests") ?? 0, replace ? 1 : 0)
        XCTAssertEqual(trace.value("requests"), replace ? 2 : 1)
        XCTAssertNil(trace.value("serverError"))
        XCTAssertEqual(engine.loadEpoch, finalEpoch)
        XCTAssertEqual(engine.state, .idle)
        XCTAssertNil(engine.currentTrack)
        XCTAssertNil(engine.media)
        XCTAssertNil(engine.liveTitle)
    }

    @MainActor
    func testG0PublicLiveReconnectAfterTransientDisconnect() async throws {
        try await runG0PublicRetryControl(allowRetry: true)
    }

    @MainActor
    func testG0PublicStopCancelsScheduledLiveReconnect() async throws {
        try await runG0PublicRetryControl(allowRetry: false)
    }

    @MainActor
    private func runG0PublicRetryControl(allowRetry: Bool) async throws {
        let trace = G0LiveAVIOTrace()
        defer { trace.emit(allowRetry ? "recover" : "cancel", marker: "G0_LIVE_RETRY_CONTROL") }
        let station = try G0EpochLoopbackStation(
            trace: trace, payload: G0ProbeFixture.activeWAV,
            paced: true, icyTitles: true, retryTracking: true
        )
        let engine = ApoloEngine(
            managesSystemMediaControls: false, managesAudioSession: false
        )
        engine.volume = 0
        engine.limiterEnabled = false
        var didStop = false
        defer {
            engine.setDiagnosticHandler(nil)
            if !didStop { engine.stop() }
            station.close()
        }
        engine.setDiagnosticHandler { event in
            let fields = event.split(separator: " ")
            guard let epochField = fields.first(where: { $0.hasPrefix("epoch=") }),
                  let epoch = UInt64(epochField.dropFirst(6)) else { return }
            if event.hasPrefix("renderer.decodeFailure ") {
                trace.increment("rawFailure.\(epoch)")
                trace.markFirst("rawFailure.\(epoch)")
            } else if event.hasPrefix("lifecycle "),
                      let actionField = fields.first(where: { $0.hasPrefix("action=") }) {
                let action = String(actionField.dropFirst(7))
                trace.increment("lifecycle.\(action).\(epoch)")
                trace.markFirst("lifecycle.\(action).\(epoch)")
                if action == "state.failed" { trace.increment("publishedFailed") }
                if action == "state.playing" { trace.increment("publishedPlaying") }
                if action == "state.finished" { trace.increment("publishedFinished") }
            }
        }
        let listening = await g0Until(seconds: 5) {
            trace.timestamp("listener.ready") != nil
        }
        guard listening else { XCTFail("Listener not ready"); return }
        let port = try XCTUnwrap(station.port)
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/first.wav"))
        let firstEpoch = engine.loadEpoch &+ 1
        let retryEpoch = firstEpoch &+ 1
        let hint = "audio/x-icy"
        XCTAssertTrue(ApoloEngine.supportsFFmpegLive(url, hint: hint))
        XCTAssertFalse(ApoloEngine.supportsNativeLive(url, hint: hint))
        let initialLoad = Task { @MainActor in
            do {
                try await engine.loadLive(url: url, sourceMIMEType: hint)
                trace.record("loadNormal", 1)
            } catch {
                trace.record("loadNormal", 0)
            }
            trace.mark("load.return")
        }
        defer { initialLoad.cancel() }
        let ready = await g0Until(seconds: 8) {
            trace.value("loadNormal") == 1 && trace.timestamp("first.sent") != nil
                && engine.state == .playing && engine.liveTitle == "A"
        }
        guard ready else { XCTFail("Initial active station not ready"); return }
        XCTAssertEqual(engine.loadEpoch, firstEpoch)
        XCTAssertEqual(engine.currentTrack?.url, url)
        XCTAssertEqual(engine.diagnostics.route, .libavcodec)
        XCTAssertEqual(engine.media?.audioTracks.count, 1)
        XCTAssertEqual(trace.value("first.chunks"), 40)
        XCTAssertEqual(trace.value("first.bytes"), G0ProbeFixture.activeWAV.count)
        XCTAssertEqual(trace.value("requests"), 1)
        trace.mark("initial.ready")
        // The server cuts only the accepted connection, not the listener.
        // The incomplete declared HTTP body creates a real transport failure.
        station.disconnectFirst()
        let failed = await g0Until(seconds: 8) {
            if case .failed = engine.state {
                return engine.loadEpoch == firstEpoch
                    && trace.timestamp("lifecycle.state.failed.\(firstEpoch)") != nil
            }
            return false
        }
        guard failed else { XCTFail("No current-generation failure after disconnect"); return }
        trace.mark("failed.observed")
        XCTAssertEqual(engine.currentTrack?.url, url)
        XCTAssertEqual(trace.value("requests"), 1)
        XCTAssertEqual(trace.value("rawFailure.\(firstEpoch)"), 1)
        XCTAssertEqual(trace.value("publishedFailed"), 1)
        let disconnectToFailure = try XCTUnwrap(trace.seconds(
            from: "server.disconnect", to: "lifecycle.state.failed.\(firstEpoch)"
        ))
        XCTAssertGreaterThanOrEqual(disconnectToFailure, 0)
        XCTAssertLessThan(disconnectToFailure, 8)
        // apply(.failed) synchronously schedules the retry before yielding
        // the MainActor. The positive case verifies the observable effect.
        trace.record("failedObserved", 1)
        if allowRetry {
            let recovered = await g0Until(seconds: 8) {
                engine.loadEpoch == retryEpoch
                    && engine.state == .playing
                    && engine.liveTitle == "R"
                    && trace.timestamp("retry.sent") != nil
            }
            guard recovered else { XCTFail("Retry did not recover actual playback"); return }
            trace.mark("recovered")
            XCTAssertEqual(engine.currentTrack?.url, url)
            XCTAssertEqual(engine.diagnostics.route, .libavcodec)
            XCTAssertEqual(engine.media?.audioTracks.count, 1)
            XCTAssertEqual(trace.value("requests"), 2)
            XCTAssertEqual(trace.value("first.requests"), 2)
            XCTAssertEqual(trace.value("retry.chunks"), 40)
            XCTAssertEqual(trace.value("retry.bytes"), G0ProbeFixture.activeWAV.count)
            XCTAssertEqual(trace.value("publishedPlaying"), 2)
            XCTAssertEqual(trace.value("lifecycle.load.\(retryEpoch)") ?? 0, 0)
            let retryDelay = try XCTUnwrap(trace.seconds(
                from: "lifecycle.state.failed.\(firstEpoch)", to: "retry.request"
            ))
            // The nominal delay is 1s; allow scheduling/network overhead,
            // but forbid an immediate URLSession retry from passing.
            XCTAssertGreaterThanOrEqual(retryDelay, 0.95)
            XCTAssertLessThan(retryDelay, 8)
            let playingDelay = try XCTUnwrap(trace.seconds(
                from: "retry.request", to: "lifecycle.state.playing.\(retryEpoch)"
            ))
            XCTAssertGreaterThanOrEqual(playingDelay, 0)
            XCTAssertLessThan(playingDelay, 8)
            trace.record("recoveredPlaying", 1)
        } else {
            XCTAssertEqual(engine.loadEpoch, firstEpoch)
            XCTAssertNil(trace.timestamp("retry.request"))
        }

        let finalEpoch = (allowRetry ? retryEpoch : firstEpoch) &+ 1
        trace.mark("stop.entry")
        if !allowRetry {
            let failedToStop = try XCTUnwrap(trace.seconds(
                from: "lifecycle.state.failed.\(firstEpoch)", to: "stop.entry"
            ))
            XCTAssertGreaterThanOrEqual(failedToStop, 0)
            XCTAssertLessThan(failedToStop, 1)
        }
        engine.stop()
        didStop = true
        trace.mark("stop.return")
        let stopSeconds = try XCTUnwrap(trace.seconds(from: "stop.entry", to: "stop.return"))
        XCTAssertGreaterThanOrEqual(stopSeconds, 0)
        XCTAssertLessThan(stopSeconds, 8)
        let start = DispatchTime.now().uptimeNanoseconds
        var samples = 0
        var bad = 0
        while DispatchTime.now().uptimeNanoseconds - start < 8_000_000_000 {
            samples += 1
            if engine.state != .idle || engine.currentTrack != nil
                || engine.media != nil || engine.liveTitle != nil
                || engine.elapsed != 0 || engine.loadEpoch != finalEpoch
                || engine.diagnostics.route != .avPlayer {
                bad += 1
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        trace.mark("observation.return")
        trace.record("idleSamples", samples)
        trace.record("badIdleSamples", bad)
        trace.record("finalEpoch", Int(truncatingIfNeeded: engine.loadEpoch))
        XCTAssertEqual(bad, 0)
        XCTAssertEqual(engine.loadEpoch, finalEpoch)
        XCTAssertEqual(engine.state, .idle)
        XCTAssertNil(engine.currentTrack)
        XCTAssertNil(engine.media)
        XCTAssertNil(engine.liveTitle)
        XCTAssertEqual(trace.value("requests"), allowRetry ? 2 : 1)
        XCTAssertEqual(trace.value("publishedFailed"), 1)
        XCTAssertEqual(trace.value("publishedPlaying"), allowRetry ? 2 : 1)
        XCTAssertEqual(trace.value("publishedFinished") ?? 0, 0)
        XCTAssertNil(trace.value("serverError"))
    }

    #if DEBUG
    @MainActor
    func testG0LateICYCallbackCannotRestoreStoppedStation() async throws {
        try await runG0LateICYFence(replace: false)
    }

    @MainActor
    func testG0LateICYCallbackCannotOverwriteReplacementTitle() async throws {
        try await runG0LateICYFence(replace: true)
    }

    @MainActor
    private func runG0LateICYFence(replace: Bool) async throws {
        let trace = G0LiveAVIOTrace()
        defer { trace.emit(replace ? "replace" : "stop", marker: "G0_ICY_LATE_FENCE") }
        let gate = DispatchSemaphore(value: 0)
        let station = try G0EpochLoopbackStation(
            trace: trace, payload: G0ProbeFixture.activeWAV,
            paced: true, icyTitles: true, lateFirstTitle: true
        )
        let engine = ApoloEngine(
            managesSystemMediaControls: false, managesAudioSession: false
        )
        engine.limiterEnabled = false
        let firstEpoch = engine.loadEpoch &+ 1
        let newEpoch = firstEpoch &+ 1
        var didStop = false
        defer {
            // Release a held delegate on all exits, including failed setup.
            gate.signal()
            engine.setDiagnosticHandler(nil)
            if !didStop { engine.stop() }
            station.close()
        }
        engine.setDiagnosticHandler { event in
            let fields = event.split(separator: " ")
            guard let field = fields.first(where: { $0.hasPrefix("epoch=") }),
                  let epoch = UInt64(field.dropFirst(6)) else { return }
            if event.hasPrefix("icy.callback.received ") {
                trace.increment("received.\(epoch)")
                if epoch == firstEpoch && trace.value("received.\(epoch)") == 2 {
                    trace.mark("late.received")
                    let released = gate.wait(timeout: .now() + 12) == .success
                    trace.record("gateReleased", released ? 1 : 0)
                    trace.mark("gate.return")
                }
            } else if event.hasPrefix("icy.callback.applied ") {
                trace.increment("applied.\(epoch)")
                trace.markFirst("applied.\(epoch)")
            } else if event.hasPrefix("icy.callback.discarded ") {
                trace.increment("discarded.\(epoch)")
                trace.markFirst("discarded.\(epoch)")
                if let current = fields.first(where: { $0.hasPrefix("engineEpoch=") }),
                   let value = Int(current.dropFirst(12)) {
                    trace.record("discardedAt.\(epoch)", value)
                }
            } else if event.hasPrefix("lifecycle ") {
                if event.contains("action=state.failed ") || event.contains("action=state.finished ") {
                    trace.increment("unexpectedState")
                }
                if event.contains("action=state.playing ") {
                    trace.increment("playing.\(epoch)")
                }
            }
        }
        let listening = await g0Until(seconds: 5) {
            trace.timestamp("listener.ready") != nil
        }
        guard listening else { XCTFail("Listener not ready"); return }
        let port = try XCTUnwrap(station.port)
        let first = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/first.wav"))
        let second = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/second.wav"))
        let hint = "audio/x-icy"
        let firstLoad = Task { @MainActor in
            do {
                try await engine.loadLive(url: first, sourceMIMEType: hint)
                trace.record("first.normalReturn", 1)
            } catch {
                trace.record("first.normalReturn", 0)
            }
        }
        defer { firstLoad.cancel() }
        let firstReady = await g0Until(seconds: 8) {
            trace.value("first.normalReturn") == 1
                && trace.timestamp("first.sent") != nil
                && trace.timestamp("late.received") != nil
                && engine.state == .playing && engine.liveTitle == "A"
        }
        guard firstReady, trace.timestamp("gate.return") == nil else {
            XCTFail("A not playing with a real second ICY callback held")
            return
        }
        XCTAssertEqual(engine.loadEpoch, firstEpoch)
        XCTAssertEqual(engine.currentTrack?.url, first)
        XCTAssertEqual(engine.diagnostics.route, .libavcodec)
        XCTAssertEqual(trace.value("received.\(firstEpoch)"), 2)
        XCTAssertEqual(trace.value("applied.\(firstEpoch)"), 1)
        XCTAssertNil(trace.value("discarded.\(firstEpoch)"))
        XCTAssertEqual(trace.value("first.chunks"), 40)
        XCTAssertEqual(trace.value("first.bytes"), G0ProbeFixture.activeWAV.count)
        trace.mark("first.ready")
        trace.mark("invalidate.entry")
        if replace {
            let secondLoad = Task { @MainActor in
                do {
                    try await engine.loadLive(url: second, sourceMIMEType: hint)
                    trace.record("second.normalReturn", 1)
                } catch {
                    trace.record("second.normalReturn", 0)
                }
            }
            defer { secondLoad.cancel() }
            let ready = await g0Until(seconds: 8) {
                trace.value("second.normalReturn") == 1
                    && trace.timestamp("second.sent") != nil
                    && engine.loadEpoch == newEpoch
                    && engine.state == .playing && engine.liveTitle == "B"
            }
            guard ready, trace.timestamp("gate.return") == nil else {
                XCTFail("B did not reach playing/title B while old callback held")
                return
            }
            XCTAssertEqual(engine.currentTrack?.url, second)
            XCTAssertEqual(trace.value("received.\(newEpoch)"), 1)
            XCTAssertEqual(trace.value("applied.\(newEpoch)"), 1)
            trace.record("replacementReady", 1)
        } else {
            engine.stop()
            didStop = true
            XCTAssertEqual(engine.state, .idle)
            XCTAssertNil(engine.liveTitle)
            XCTAssertNil(engine.currentTrack)
            XCTAssertNil(engine.media)
        }
        XCTAssertEqual(engine.loadEpoch, newEpoch)
        trace.mark("invalidate.return")
        guard trace.timestamp("gate.return") == nil else {
            XCTFail("Callback was not held until invalidation")
            return
        }
        trace.mark("gate.release")
        gate.signal()
        let discarded = await g0Until(seconds: 5) {
            trace.value("discarded.\(firstEpoch)") == 1
        }
        guard discarded else { XCTFail("No actual old callback discard observed"); return }
        XCTAssertEqual(trace.value("gateReleased"), 1)
        XCTAssertEqual(trace.value("discardedAt.\(firstEpoch)"), Int(newEpoch))
        XCTAssertEqual(trace.value("applied.\(firstEpoch)"), 1)
        XCTAssertEqual(trace.value("received.\(firstEpoch)"), 2)
        let delay = try XCTUnwrap(trace.seconds(from: "gate.release", to: "discarded.\(firstEpoch)"))
        XCTAssertGreaterThanOrEqual(delay, 0)
        XCTAssertLessThan(delay, 5)

        // Observe the actual accepted title (or nil) after the stale delivery.
        var bad = 0
        var samples = 0
        let start = DispatchTime.now().uptimeNanoseconds
        while DispatchTime.now().uptimeNanoseconds - start < 1_000_000_000 {
            samples += 1
            if engine.loadEpoch != newEpoch
                || (replace
                    ? (engine.state != .playing || engine.liveTitle != "B" || engine.currentTrack?.url != second)
                    : (engine.state != .idle || engine.liveTitle != nil || engine.currentTrack != nil || engine.media != nil)) {
                bad += 1
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        trace.record("samples", samples)
        trace.record("badSamples", bad)
        trace.record("titlePreserved", engine.liveTitle == (replace ? "B" : nil) ? 1 : 0)
        XCTAssertEqual(bad, 0)
        XCTAssertEqual(trace.value("titlePreserved"), 1)
        XCTAssertEqual(trace.value("discarded.\(firstEpoch)"), 1)
        XCTAssertEqual(trace.value("applied.\(firstEpoch)"), 1)
        XCTAssertEqual(trace.value("unexpectedState") ?? 0, 0)
        XCTAssertEqual(trace.value("playing.\(firstEpoch)"), 1)
        XCTAssertEqual(trace.value("requests"), replace ? 2 : 1)
        XCTAssertNil(trace.value("serverError"))
        if replace {
            XCTAssertEqual(trace.value("playing.\(newEpoch)"), 1)
            XCTAssertEqual(trace.value("second.chunks"), 40)
            XCTAssertEqual(trace.value("second.bytes"), G0ProbeFixture.activeWAV.count)
            engine.stop()
            didStop = true
        }
        XCTAssertEqual(engine.state, .idle)
        XCTAssertNil(engine.liveTitle)
        XCTAssertNil(engine.currentTrack)
        XCTAssertNil(engine.media)
        trace.mark("observation.return")
    }
    #endif

    @MainActor
    func testG0InitialLiveHTTP401() async throws {
        try await runG0InitialHTTPStatus(401)
    }

    @MainActor
    func testG0ActiveLiveRetryHTTP401() async throws {
        try await runG0ActiveRetryBudget(status: 401)
    }

    @MainActor
    func testG0InitialLiveHTTP403() async throws {
        try await runG0InitialHTTPStatus(403)
    }

    @MainActor
    func testG0ActiveLiveRetryHTTP403() async throws {
        try await runG0ActiveRetryBudget(status: 403)
    }

    @MainActor
    func testG0InitialLiveHTTP404() async throws {
        try await runG0InitialHTTPStatus(404)
    }

    @MainActor
    func testG0ActiveLiveRetryHTTP404() async throws {
        try await runG0ActiveRetryBudget(status: 404)
    }

    @MainActor
    func testG0InitialLiveHTTP410() async throws {
        try await runG0InitialHTTPStatus(410)
    }

    @MainActor
    func testG0ActiveLiveRetryHTTP410() async throws {
        try await runG0ActiveRetryBudget(status: 410)
    }

    @MainActor
    func testG0InitialLiveHTTP503() async throws {
        try await runG0InitialHTTPStatus(503)
    }

    @MainActor
    func testG0ActiveLiveRetryHTTP503() async throws {
        try await runG0ActiveRetryBudget(status: 503)
    }

    // The initial direct OpenedSource failure currently throws and assigns
    // .failed without calling apply(.failed). Characterize this separately
    // from retries initiated by an accepted active decoder failure.
    @MainActor
    private func runG0InitialHTTPStatus(_ status: Int) async throws {
        let trace = G0LiveAVIOTrace()
        defer { trace.emit("initial.\(status)", marker: "G0_LIVE_RETRY_BUDGET") }
        let station = try G0EpochLoopbackStation(trace: trace, initialStatus: status)
        let token = LiveStreamCancellation()
        let engine = ApoloEngine(managesSystemMediaControls: false, managesAudioSession: false)
        defer { token.cancel(); engine.setDiagnosticHandler(nil); engine.stop(); station.close() }
        installG0BudgetDiagnostics(engine, trace: trace)
        let listening = await g0Until(seconds: 5) { trace.timestamp("listener.ready") != nil }
        guard listening else { XCTFail("Listener not ready"); return }
        let port = try XCTUnwrap(station.port)
        let probeURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/second.wav"))
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/first.wav"))

        // Independent real transport control: prove the status reaches the
        // cancellation token (not just a server-side status assumption).
        let probeCode = await Task.detached(priority: .userInitiated) {
            do {
                let source = try OpenedSource.open(
                    url: probeURL, isLive: true, liveCancellation: token
                )
                source.close()
                return Int32(0)
            } catch ApoloError.openFailed(let code) {
                return code
            } catch {
                return Int32(1)
            }
        }.value
        trace.record("probeCode", Int(probeCode))
        XCTAssertLessThan(probeCode, 0)
        XCTAssertEqual(token.terminalHTTPStatus, status == 503 ? nil : status)
        trace.record("terminalStatus", token.terminalHTTPStatus ?? 0)
        token.cancel()
        XCTAssertEqual(trace.value("second.status"), status)
        XCTAssertEqual(trace.value("second.requests"), 1)

        let epoch = engine.loadEpoch &+ 1
        trace.mark("load.entry")
        do {
            try await engine.loadLive(url: url, sourceMIMEType: "audio/x-icy")
            XCTFail("HTTP rejection unexpectedly opened")
        } catch ApoloError.openFailed(let code) {
            XCTAssertLessThan(code, 0)
            trace.record("initialOpenCode", Int(code))
        } catch {
            XCTFail("Unexpected initial open error: \(error)")
        }
        trace.mark("load.return")
        guard case .failed = engine.state else { XCTFail("Expected failed state"); return }
        XCTAssertEqual(engine.loadEpoch, epoch)
        XCTAssertEqual(engine.currentTrack?.url, url)
        XCTAssertNil(engine.media)
        XCTAssertNil(engine.liveTitle)
        XCTAssertEqual(trace.value("first.status"), status)
        XCTAssertEqual(trace.value("first.requests"), 1)
        // In particular, HTTP 503 also does not trigger an initial direct
        // retry today. This is a characterization, not a desired policy.
        try await observeG0BudgetFailure(engine, trace: trace, epoch: epoch,
                                         url: url, expectedRequests: 2)
        XCTAssertEqual(trace.value("publishedFailed") ?? 0, 0)
        XCTAssertEqual(trace.value("publishedPlaying") ?? 0, 0)
        XCTAssertEqual(trace.value("first.requests"), 1)
        XCTAssertEqual(trace.value("second.requests"), 1)
        XCTAssertNil(trace.value("serverError"))
    }

    @MainActor
    private func runG0ActiveRetryBudget(status: Int) async throws {
        let trace = G0LiveAVIOTrace()
        defer { trace.emit("active.\(status)", marker: "G0_LIVE_RETRY_BUDGET") }
        let station = try G0EpochLoopbackStation(
            trace: trace, payload: G0ProbeFixture.activeWAV,
            paced: true, icyTitles: true, retryTracking: true, retryStatus: status
        )
        let engine = ApoloEngine(managesSystemMediaControls: false, managesAudioSession: false)
        engine.limiterEnabled = false
        defer { engine.setDiagnosticHandler(nil); engine.stop(); station.close() }
        installG0BudgetDiagnostics(engine, trace: trace)
        trace.mark("listener.wait.begin")
        let listening = await g0Until(seconds: 5) { trace.timestamp("listener.ready") != nil }
        trace.mark("listener.wait.return")
        trace.record("listener.wait.result", listening ? 1 : 0)
        trace.record("listener.readyAtReturn", trace.timestamp("listener.ready") == nil ? 0 : 1)
        guard listening else { XCTFail("Listener not ready"); return }
        let port = try XCTUnwrap(station.port)
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/first.wav"))
        let firstEpoch = engine.loadEpoch &+ 1
        try await engine.loadLive(url: url, sourceMIMEType: "audio/x-icy")
        let ready = await g0Until(seconds: 8) {
            engine.state == .playing && engine.liveTitle == "A"
                && trace.timestamp("first.sent") != nil
        }
        guard ready else { XCTFail("No initial active playback"); return }
        XCTAssertEqual(engine.loadEpoch, firstEpoch)
        XCTAssertEqual(engine.currentTrack?.url, url)
        XCTAssertEqual(engine.diagnostics.route, .libavcodec)
        XCTAssertEqual(engine.media?.audioTracks.count, 1)
        XCTAssertEqual(trace.value("first.chunks"), 40)
        XCTAssertEqual(trace.value("first.bytes"), G0ProbeFixture.activeWAV.count)
        XCTAssertEqual(trace.value("first.requests"), 1)
        trace.mark("initial.ready")
        station.disconnectFirst()
        let expectedRetries = status == 503 ? 3 : 1
        let finalEpoch = firstEpoch &+ UInt64(expectedRetries)
        let finished = await g0Until(seconds: 25) {
            if case .failed = engine.state {
                return engine.loadEpoch == finalEpoch
                    && trace.timestamp("lifecycle.state.failed.\(finalEpoch)") != nil
            }
            return false
        }
        guard finished else { XCTFail("Expected final failed generation not reached"); return }
        trace.mark("final.failed")
        XCTAssertEqual(trace.value("rawFailure.\(firstEpoch)"), 1)
        let initialFailureDelay = try XCTUnwrap(trace.seconds(
            from: "server.disconnect", to: "lifecycle.state.failed.\(firstEpoch)"
        ))
        XCTAssertGreaterThanOrEqual(initialFailureDelay, 0)
        XCTAssertLessThan(initialFailureDelay, 8)
        for attempt in 1...expectedRetries {
            let previous = firstEpoch &+ UInt64(attempt - 1)
            let current = previous &+ 1
            let requestName = attempt == 1 ? "retry" : "retry.\(attempt + 1)"
            XCTAssertEqual(trace.value("\(requestName).status"), status)
            XCTAssertEqual(trace.value("lifecycle.state.failed.\(current)"), 1)
            XCTAssertEqual(trace.value("lifecycle.load.\(current)") ?? 0, 0)
            let delay = try XCTUnwrap(trace.seconds(
                from: "lifecycle.state.failed.\(previous)", to: "\(requestName).request"
            ))
            let nominal = Double(1 << (attempt - 1))
            XCTAssertGreaterThanOrEqual(delay, nominal - 0.05)
            XCTAssertLessThan(delay, nominal + 7)
            let responseToFailure = try XCTUnwrap(trace.seconds(
                from: "\(requestName).request", to: "lifecycle.state.failed.\(current)"
            ))
            XCTAssertGreaterThanOrEqual(responseToFailure, 0)
            XCTAssertLessThan(responseToFailure, 8)
        }
        XCTAssertEqual(trace.value("requests"), expectedRetries + 1)
        XCTAssertEqual(trace.value("publishedFailed"), expectedRetries + 1)
        XCTAssertEqual(trace.value("publishedPlaying"), 1)
        // Do not stop until after a full observation window. Otherwise
        // public stop could mask an incorrectly scheduled fourth retry.
        try await observeG0BudgetFailure(engine, trace: trace, epoch: finalEpoch,
                                         url: url, expectedRequests: expectedRetries + 1)
        XCTAssertEqual(trace.value("publishedFailed"), expectedRetries + 1)
        XCTAssertEqual(trace.value("publishedPlaying"), 1)
        XCTAssertEqual(trace.value("first.requests"), expectedRetries + 1)
        XCTAssertNil(trace.value("serverError"))
        trace.record("expectedRetries", expectedRetries)
    }

    @MainActor
    private func installG0BudgetDiagnostics(_ engine: ApoloEngine, trace: G0LiveAVIOTrace) {
        engine.setDiagnosticHandler { event in
            let fields = event.split(separator: " ")
            guard let field = fields.first(where: { $0.hasPrefix("epoch=") }),
                  let epoch = UInt64(field.dropFirst(6)) else { return }
            if event.hasPrefix("renderer.decodeFailure ") {
                trace.increment("rawFailure.\(epoch)")
                trace.markFirst("rawFailure.\(epoch)")
            } else if event.hasPrefix("lifecycle "),
                      let actionField = fields.first(where: { $0.hasPrefix("action=") }) {
                let action = String(actionField.dropFirst(7))
                trace.increment("lifecycle.\(action).\(epoch)")
                trace.markFirst("lifecycle.\(action).\(epoch)")
                if action == "state.failed" { trace.increment("publishedFailed") }
                if action == "state.playing" { trace.increment("publishedPlaying") }
                if action == "state.finished" { trace.increment("publishedFinished") }
            }
        }
    }

    @MainActor
    private func observeG0BudgetFailure(
        _ engine: ApoloEngine, trace: G0LiveAVIOTrace, epoch: UInt64,
        url: URL, expectedRequests: Int
    ) async throws {
        trace.mark("observation.entry")
        let start = DispatchTime.now().uptimeNanoseconds
        var samples = 0
        var bad = 0
        while DispatchTime.now().uptimeNanoseconds - start < 9_000_000_000 {
            samples += 1
            let failed: Bool
            if case .failed = engine.state { failed = true } else { failed = false }
            if !failed || engine.loadEpoch != epoch || engine.currentTrack?.url != url
                || engine.media != nil || engine.liveTitle != nil
                || trace.value("requests") != expectedRequests {
                bad += 1
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        trace.mark("observation.return")
        trace.record("failedSamples", samples)
        trace.record("badFailedSamples", bad)
        trace.record("finalEpoch", Int(epoch))
        XCTAssertGreaterThan(samples, 0)
        XCTAssertEqual(bad, 0)
        XCTAssertEqual(trace.value("requests"), expectedRequests)
        XCTAssertEqual(trace.value("publishedFinished") ?? 0, 0)
        XCTAssertEqual(engine.loadEpoch, epoch)
    }

    @MainActor
    func testG0InitialExplicitRecoveryRecover() async throws {
        try await runG0InitialExplicitRecovery(status: 503, mode: "recover")
    }

    @MainActor
    func testG0InitialExplicitRecoveryExhaust() async throws {
        try await runG0InitialExplicitRecovery(status: 503, mode: "exhaust")
    }

    @MainActor
    func testG0InitialExplicitRecoveryStop() async throws {
        try await runG0InitialExplicitRecovery(status: 503, mode: "stop")
    }

    @MainActor
    func testG0InitialExplicitRecoveryReplace() async throws {
        try await runG0InitialExplicitRecovery(status: 503, mode: "replace")
    }

    @MainActor
    func testG0InitialExplicitRecoveryTerminal401() async throws {
        try await runG0InitialExplicitRecovery(status: 401, mode: "terminal")
    }

    @MainActor
    func testG0InitialExplicitRecoveryTerminal403() async throws {
        try await runG0InitialExplicitRecovery(status: 403, mode: "terminal")
    }

    @MainActor
    func testG0InitialExplicitRecoveryTerminal404() async throws {
        try await runG0InitialExplicitRecovery(status: 404, mode: "terminal")
    }

    @MainActor
    func testG0InitialExplicitRecoveryTerminal410() async throws {
        try await runG0InitialExplicitRecovery(status: 410, mode: "terminal")
    }

    // Do not change the throwing loadLive contract: the caller explicitly
    // elects to retain this engine and requests recovery via play().
    @MainActor
    private func runG0InitialExplicitRecovery(status: Int, mode: String) async throws {
        let trace = G0LiveAVIOTrace()
        defer { trace.emit("\(mode).\(status)", marker: "G0_LIVE_INITIAL_RECOVERY") }
        let station = try G0EpochLoopbackStation(
            trace: trace, payload: G0ProbeFixture.activeWAV,
            paced: true, icyTitles: true, retryTracking: true,
            retryStatus: mode == "exhaust" ? 503 : nil, firstRequestStatus: status
        )
        let engine = ApoloEngine(managesSystemMediaControls: false, managesAudioSession: false)
        engine.limiterEnabled = false
        var didStop = false
        defer {
            engine.setDiagnosticHandler(nil)
            if !didStop { engine.stop() }
            station.close()
        }
        installG0BudgetDiagnostics(engine, trace: trace)
        let listening = await g0Until(seconds: 5) { trace.timestamp("listener.ready") != nil }
        guard listening else { XCTFail("Listener not ready"); return }
        let port = try XCTUnwrap(station.port)
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/first.wav"))
        let second = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/second.wav"))
        let firstEpoch = engine.loadEpoch &+ 1
        trace.mark("load.entry")
        do {
            try await engine.loadLive(url: url, sourceMIMEType: "audio/x-icy")
            XCTFail("Initial rejection unexpectedly opened")
            return
        } catch ApoloError.openFailed(let code) {
            XCTAssertLessThan(code, 0)
            trace.record("initialOpenCode", Int(code))
        } catch {
            XCTFail("Unexpected initial open error: \(error)")
            return
        }
        trace.mark("load.return")
        guard case .failed = engine.state else { XCTFail("Expected initial failed state"); return }
        XCTAssertEqual(engine.loadEpoch, firstEpoch)
        XCTAssertEqual(engine.currentTrack?.url, url)
        XCTAssertNil(engine.media)
        XCTAssertNil(engine.liveTitle)
        XCTAssertEqual(trace.value("first.status"), status)
        XCTAssertEqual(trace.value("requests"), 1)
        XCTAssertEqual(trace.value("publishedFailed") ?? 0, 0)
        XCTAssertEqual(trace.value("publishedPlaying") ?? 0, 0)
        XCTAssertNil(trace.timestamp("retry.request"))

        // This action is a real public API call, not direct invocation of
        // the private reconnect scheduler or mutation of its state.
        trace.mark("play.entry")
        engine.play()
        trace.mark("play.return")
        XCTAssertEqual(trace.value("lifecycle.play.\(firstEpoch)"), 1)
        XCTAssertEqual(engine.loadEpoch, firstEpoch)
        XCTAssertEqual(trace.value("requests"), 1)
        let nextEpoch = firstEpoch &+ 1

        switch mode {
        case "terminal":
            // The next server response would be valid audio if the engine
            // mistakenly retried, so no request is the relevant evidence.
            try await observeG0BudgetFailure(engine, trace: trace, epoch: firstEpoch,
                                             url: url, expectedRequests: 1)
            XCTAssertEqual(trace.value("publishedFailed") ?? 0, 0)
            XCTAssertEqual(trace.value("publishedPlaying") ?? 0, 0)
            XCTAssertNil(trace.timestamp("retry.request"))
        case "exhaust":
            let finalEpoch = firstEpoch &+ 3
            let finished = await g0Until(seconds: 25) {
                if case .failed = engine.state {
                    return engine.loadEpoch == finalEpoch
                        && trace.timestamp("lifecycle.state.failed.\(finalEpoch)") != nil
                }
                return false
            }
            guard finished else { XCTFail("Expected exhausted initial recovery"); return }
            trace.mark("final.failed")
            for attempt in 1...3 {
                let epoch = firstEpoch &+ UInt64(attempt)
                let from = attempt == 1 ? "play.entry" : "lifecycle.state.failed.\(epoch - 1)"
                let request = attempt == 1 ? "retry" : "retry.\(attempt + 1)"
                let delay = try XCTUnwrap(trace.seconds(from: from, to: "\(request).request"))
                let nominal = Double(1 << (attempt - 1))
                XCTAssertGreaterThanOrEqual(delay, nominal - 0.05)
                XCTAssertLessThan(delay, nominal + 7)
                XCTAssertEqual(trace.value("\(request).status"), 503)
                XCTAssertEqual(trace.value("lifecycle.state.failed.\(epoch)"), 1)
                XCTAssertNil(trace.value("lifecycle.load.\(epoch)"))
            }
            try await observeG0BudgetFailure(engine, trace: trace, epoch: finalEpoch,
                                             url: url, expectedRequests: 4)
            XCTAssertEqual(trace.value("publishedFailed"), 3)
            XCTAssertEqual(trace.value("publishedPlaying") ?? 0, 0)
            XCTAssertEqual(trace.value("first.requests"), 4)
        case "recover":
            let ready = await g0Until(seconds: 10) {
                engine.loadEpoch == nextEpoch && engine.state == .playing
                    && engine.liveTitle == "R" && trace.timestamp("retry.sent") != nil
            }
            guard ready else { XCTFail("Explicit recovery never reached Playing"); return }
            trace.mark("recovered")
            let delay = try XCTUnwrap(trace.seconds(from: "play.entry", to: "retry.request"))
            XCTAssertGreaterThanOrEqual(delay, 0.95)
            XCTAssertLessThan(delay, 8)
            XCTAssertEqual(engine.currentTrack?.url, url)
            XCTAssertEqual(engine.diagnostics.route, .libavcodec)
            XCTAssertEqual(engine.media?.audioTracks.count, 1)
            XCTAssertEqual(trace.value("retry.chunks"), 40)
            XCTAssertEqual(trace.value("retry.bytes"), G0ProbeFixture.activeWAV.count)
            XCTAssertEqual(trace.value("requests"), 2)
            XCTAssertEqual(trace.value("first.requests"), 2)
            XCTAssertEqual(trace.value("publishedPlaying"), 1)
            XCTAssertEqual(trace.value("publishedFailed") ?? 0, 0)
            XCTAssertNil(trace.value("lifecycle.load.\(nextEpoch)"))
            trace.record("recoveredPlaying", 1)
            trace.mark("stop.entry")
            engine.stop()
            trace.mark("stop.return")
            didStop = true
            try await observeG0InitialRecoveryIdle(engine, trace: trace,
                                                   epoch: nextEpoch &+ 1, requests: 2)
        case "stop":
            trace.mark("stop.entry")
            engine.stop()
            trace.mark("stop.return")
            didStop = true
            XCTAssertLessThan(try XCTUnwrap(trace.seconds(from: "play.entry", to: "stop.entry")), 1)
            try await observeG0InitialRecoveryIdle(engine, trace: trace, epoch: nextEpoch, requests: 1)
            XCTAssertNil(trace.timestamp("retry.request"))
            XCTAssertEqual(trace.value("publishedPlaying") ?? 0, 0)
            XCTAssertEqual(trace.value("publishedFailed") ?? 0, 0)
        case "replace":
            trace.mark("replace.entry")
            XCTAssertLessThan(try XCTUnwrap(trace.seconds(from: "play.entry", to: "replace.entry")), 1)
            try await engine.loadLive(url: second, sourceMIMEType: "audio/x-icy")
            trace.mark("replace.return")
            let ready = await g0Until(seconds: 8) {
                engine.loadEpoch == nextEpoch && engine.state == .playing
                    && engine.liveTitle == "B" && trace.timestamp("second.sent") != nil
            }
            guard ready else { XCTFail("Replacement did not reach Playing"); return }
            trace.mark("replacement.ready")
            let start = DispatchTime.now().uptimeNanoseconds
            var samples = 0
            var bad = 0
            while DispatchTime.now().uptimeNanoseconds - start < 2_000_000_000 {
                samples += 1
                if engine.loadEpoch != nextEpoch || engine.state != .playing
                    || engine.liveTitle != "B" || engine.currentTrack?.url != second
                    || trace.value("requests") != 2 { bad += 1 }
                try await Task.sleep(for: .milliseconds(10))
            }
            trace.record("replacementSamples", samples)
            trace.record("badReplacementSamples", bad)
            XCTAssertGreaterThan(samples, 0)
            XCTAssertEqual(bad, 0)
            XCTAssertEqual(trace.value("first.requests"), 1)
            XCTAssertEqual(trace.value("second.requests"), 1)
            XCTAssertEqual(trace.value("second.bytes"), G0ProbeFixture.activeWAV.count)
            XCTAssertEqual(trace.value("second.chunks"), 40)
            XCTAssertEqual(trace.value("publishedPlaying"), 1)
            XCTAssertEqual(trace.value("publishedFailed") ?? 0, 0)
            XCTAssertNil(trace.timestamp("retry.request"))
            trace.mark("stop.entry")
            engine.stop()
            trace.mark("stop.return")
            didStop = true
            try await observeG0InitialRecoveryIdle(engine, trace: trace,
                                                   epoch: nextEpoch &+ 1, requests: 2)
            XCTAssertEqual(trace.value("first.requests"), 1)
            XCTAssertNil(trace.timestamp("retry.request"))
        default:
            XCTFail("Unknown recovery mode")
        }
        XCTAssertEqual(trace.value("publishedFinished") ?? 0, 0)
        XCTAssertNil(trace.value("serverError"))
        XCTAssertEqual(trace.value("lifecycle.play.\(firstEpoch)"), 1)
    }

    @MainActor
    private func observeG0InitialRecoveryIdle(
        _ engine: ApoloEngine, trace: G0LiveAVIOTrace, epoch: UInt64, requests: Int
    ) async throws {
        trace.mark("idle.entry")
        let start = DispatchTime.now().uptimeNanoseconds
        var samples = 0
        var bad = 0
        let playing = trace.value("publishedPlaying") ?? 0
        let failed = trace.value("publishedFailed") ?? 0
        while DispatchTime.now().uptimeNanoseconds - start < 8_000_000_000 {
            samples += 1
            if engine.state != .idle || engine.loadEpoch != epoch || engine.currentTrack != nil
                || engine.media != nil || engine.liveTitle != nil || engine.elapsed != 0
                || trace.value("requests") != requests
                || (trace.value("publishedPlaying") ?? 0) != playing
                || (trace.value("publishedFailed") ?? 0) != failed { bad += 1 }
            try await Task.sleep(for: .milliseconds(10))
        }
        trace.mark("idle.return")
        trace.record("idleSamples", samples)
        trace.record("badIdleSamples", bad)
        trace.record("finalEpoch", Int(epoch))
        XCTAssertGreaterThan(samples, 0)
        XCTAssertEqual(bad, 0)
        XCTAssertEqual(trace.value("requests"), requests)
        XCTAssertEqual(engine.state, .idle)
        XCTAssertEqual(engine.loadEpoch, epoch)
    }

    // Foundation marks Thread.isMainThread unavailable directly in async contexts.
    @MainActor
    private func g0IsOnMainThread() -> Bool {
        Thread.isMainThread
    }

    private func g0Configuration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [G0StalledLiveURLProtocol.self]
        return config
    }

    private func configuration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockLiveURLProtocol.self]
        return config
    }
}

private final class LiveTitleRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []

    func record(_ value: String) {
        lock.lock()
        stored.append(value)
        lock.unlock()
    }

    var values: [String] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

private final class MockLiveURLProtocol: URLProtocol {
    nonisolated(unsafe) static var payload: [Data] = []
    nonisolated(unsafe) static var headers: [String: String] = [:]
    nonisolated(unsafe) static var statusCode = 200

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "radio.mock"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url,
              let response = HTTPURLResponse(
                url: url,
                statusCode: Self.statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: Self.headers
              ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }

        client?.urlProtocol(
            self,
            didReceive: response,
            cacheStoragePolicy: .notAllowed
        )
        for part in Self.payload {
            client?.urlProtocol(self, didLoad: part)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}


private final class G0StalledLiveURLProtocol: URLProtocol {
    static let prefixBytes = Data((0..<32_768).map { UInt8(truncatingIfNeeded: $0 &* 37 &+ 11) })

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "g0-live.mock"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
              let response = HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "audio/ogg"]
              ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if url.path != "/empty" {
            client?.urlProtocol(self, didLoad: Self.prefixBytes)
        }
        // Deliberately leave the request outstanding until cancellation.
    }

    override func stopLoading() {}
}

private final class G0LiveAVIOTrace: @unchecked Sendable {
    private let origin = DispatchTime.now().uptimeNanoseconds
    private let lock = NSLock()
    private var times: [String: UInt64] = [:]
    private var values: [String: Int] = [:]

    func mark(_ name: String) {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        times[name] = now
        lock.unlock()
    }

    func markFirst(_ name: String) {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        if times[name] == nil { times[name] = now }
        lock.unlock()
    }

    func record(_ name: String, _ value: Int) {
        lock.lock()
        values[name] = value
        lock.unlock()
    }

    func timestamp(_ name: String) -> UInt64? {
        lock.lock()
        defer { lock.unlock() }
        return times[name]
    }

    func value(_ name: String) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        return values[name]
    }

    func seconds(from a: String, to b: String) -> Double? {
        lock.lock()
        defer { lock.unlock() }
        guard let start = times[a], let end = times[b] else { return nil }
        return (Double(end) - Double(start)) / 1_000_000_000
    }

    func increment(_ name: String) {
        lock.lock()
        values[name, default: 0] += 1
        lock.unlock()
    }

    func emit(_ name: String, marker: String = "G0_LIVE_AVIO") {
        lock.lock()
        let t = times
        let v = values
        lock.unlock()
        let timestamps = t.keys.sorted().map {
            "\($0)Ms=\((Double(t[$0]!) - Double(origin)) / 1_000_000)"
        }
        let metrics = v.keys.sorted().map { "\($0)=\(v[$0]!)" }
        print("\(marker) case=\(name) \((timestamps + metrics).joined(separator: " "))")
    }
}


// Per-URL registry isolates fixtures without mutable unsynchronized globals.
private struct G0ProbeFixture: Sendable {
    let trace: G0LiveAVIOTrace
    let ready: @Sendable () -> Void
    let payload: Data

    // Valid PCM WAV header advertising 2 MiB of data, but send only a
    // deterministic 128 KiB PCM prefix. The probe can identify the format
    // while further reads remain pending on the never-finishing transport.
    static let streamInfoWAV: Data = {
        let advertised: UInt32 = 2_097_152
        var data = Data("RIFF".utf8)
        func le16(_ value: UInt16) {
            var value = value.littleEndian
            withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
        }
        func le32(_ value: UInt32) {
            var value = value.littleEndian
            withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
        }
        le32(36 + advertised)
        data.append(contentsOf: "WAVEfmt ".utf8)
        le32(16)
        le16(1)
        le16(2)
        le32(48_000)
        le32(192_000)
        le16(4)
        le16(16)
        data.append(contentsOf: "data".utf8)
        le32(advertised)
        data.append(contentsOf: (0..<131_072).map {
            UInt8(truncatingIfNeeded: $0 &* 37 &+ 11)
        })
        return data
    }()

    // 640 KiB = 163840 stereo PCM16 frames (3.413333 s at 48 kHz).
    // 40 paced 16 KiB chunks; total exceeds ring capacity, but the
    // consumer drains concurrently. Never deliver the whole prefix at once.
    // Upstream ffprobe 7.1.5 needed 512 KiB PCM in three local pipe trials.
    static let activePCMBytes = 640 * 1024
    static let activeWAV: Data = {
        var data = Data(streamInfoWAV.prefix(44))
        data.append(Data(repeating: 0, count: activePCMBytes))
        return data
    }()

    // RIFF/WAVE signature and length only, deliberately no fmt/data chunks.
    static let truncatedWAV = Data([
        0x52, 0x49, 0x46, 0x46, 0x24, 0x00, 0x10, 0x00,
        0x57, 0x41, 0x56, 0x45
    ])
}

private final class G0ProbeRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var fixtures: [String: G0ProbeFixture] = [:]

    func insert(_ fixture: G0ProbeFixture, path: String) {
        lock.lock()
        fixtures[path] = fixture
        lock.unlock()
    }

    func lookup(path: String) -> G0ProbeFixture? {
        lock.lock()
        defer { lock.unlock() }
        return fixtures[path]
    }

    func remove(path: String) {
        lock.lock()
        fixtures.removeValue(forKey: path)
        lock.unlock()
    }
}

private final class G0StalledProbeURLProtocol: URLProtocol {
    static let registry = G0ProbeRegistry()

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "g0-probe.mock"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
              let fixture = Self.registry.lookup(path: url.path),
              let response = HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "audio/wav"]
              ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        fixture.trace.increment("requestCount")
        fixture.trace.record("fixtureStatus", 200)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !fixture.payload.isEmpty {
            client?.urlProtocol(self, didLoad: fixture.payload)
        }
        fixture.trace.record("fixtureBytes", fixture.payload.count)
        fixture.trace.mark("fixture.sent")
        fixture.ready()
        // No completion and no unsolicited failure.
    }

    override func stopLoading() {
        if let path = request.url?.path,
           let fixture = Self.registry.lookup(path: path) {
            fixture.trace.increment("stopLoadingCount")
            fixture.trace.mark("fixture.stopLoading")
        }
    }
}


// Real HTTP loopback; no global URLProtocol registration or injection into
// production. Send the validated #289 WAV prefix, leave the body incomplete.
private final class G0EpochLoopbackStation: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "g0.epoch.loopback")
    private let trace: G0LiveAVIOTrace
    private let lock = NSLock()
    private var connections: [NWConnection] = []
    private var closed = false
    private let payload: Data
    private let paced: Bool
    private let icyTitles: Bool
    private let retryTracking: Bool
    private let lateFirstTitle: Bool
    private let initialStatus: Int?
    private let retryStatus: Int?
    private let firstRequestStatus: Int?

    var port: UInt16? { listener.port?.rawValue }

    init(trace: G0LiveAVIOTrace, payload: Data = G0ProbeFixture.streamInfoWAV, paced: Bool = false, icyTitles: Bool = false, retryTracking: Bool = false, lateFirstTitle: Bool = false, initialStatus: Int? = nil, retryStatus: Int? = nil, firstRequestStatus: Int? = nil) throws {
        self.trace = trace
        self.payload = payload
        self.paced = paced
        self.icyTitles = icyTitles
        self.retryTracking = retryTracking
        self.lateFirstTitle = lateFirstTitle
        self.initialStatus = initialStatus
        self.retryStatus = retryStatus
        self.firstRequestStatus = firstRequestStatus
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        listener = try NWListener(using: parameters, on: .any)
        listener.stateUpdateHandler = { state in
            trace.markFirst("listener.callback.first")
            switch state {
            case .setup: trace.markFirst("listener.setup")
            case .waiting: trace.markFirst("listener.waiting"); trace.increment("listener.waiting.count")
            case .ready: trace.mark("listener.ready")
            case .failed: trace.markFirst("listener.failed"); trace.record("serverError", 1)
            case .cancelled: trace.markFirst("listener.cancelled")
            @unknown default: trace.increment("listener.unknown")
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            self.accept(connection)
        }
        trace.mark("listener.start.begin")
        listener.start(queue: queue)
        trace.mark("listener.start.return")
    }

    private func accept(_ connection: NWConnection) {
        lock.lock()
        guard !closed else { lock.unlock(); connection.cancel(); return }
        connections.append(connection)
        lock.unlock()
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard case .ready = state, let self, let connection else { return }
            self.receiveRequest(connection, accumulated: Data())
        }
        connection.start(queue: queue)
    }

    private func receiveRequest(_ connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) {
            [weak self, weak connection] data, _, complete, error in
            guard let self, let connection else { return }
            guard error == nil, let data else { return }
            let request = accumulated + data
            guard request.count <= 16384 else {
                self.trace.record("serverError", 2)
                connection.cancel()
                return
            }
            guard let text = String(data: request, encoding: .utf8),
                  text.contains("\r\n\r\n") else {
                if !complete { self.receiveRequest(connection, accumulated: request) }
                return
            }
            self.trace.increment("requests")
            let pathName: String
            if text.hasPrefix("GET /first.wav ") {
                pathName = "first"
            } else if text.hasPrefix("GET /second.wav ") {
                pathName = "second"
            } else {
                self.trace.record("serverError", 3)
                connection.cancel()
                return
            }
            self.trace.increment("\(pathName).requests")
            let ordinal = self.trace.value("\(pathName).requests") ?? 0
            let name = self.retryTracking && pathName == "first" && ordinal > 1
                ? (ordinal == 2 ? "retry" : "retry.\(ordinal)") : pathName
            self.trace.markFirst("\(name).request")
            let firstRejection = pathName == "first" && ordinal == 1 ? self.firstRequestStatus : nil
            if let status = self.initialStatus ?? firstRejection ?? (ordinal > 1 ? self.retryStatus : nil) {
                self.trace.record("\(name).status", status)
                let reason: String
                switch status {
                case 401: reason = "Unauthorized"
                case 403: reason = "Forbidden"
                case 404: reason = "Not Found"
                case 410: reason = "Gone"
                default: reason = "Service Unavailable"
                }
                let rejection = Data(
                    ("HTTP/1.1 \(status) \(reason)\r\nContent-Length: 0\r\n"
                     + "Cache-Control: no-store\r\nConnection: close\r\n\r\n").utf8
                )
                connection.send(content: rejection, completion: .contentProcessed { error in
                    if error != nil { self.trace.record("serverError", 7) }
                    else { self.trace.markFirst("\(name).response.sent") }
                    connection.cancel()
                })
                return
            }
            let icyLength = self.lateFirstTitle && name == "first" ? 2097356 : 2097340
            let lengthHeader = self.icyTitles
                ? "Content-Length: \(icyLength)\r\nicy-metaint: 16384\r\n"
                : "Content-Length: 2097196\r\n"
            let header = Data(
                ("HTTP/1.1 200 OK\r\nContent-Type: audio/wav\r\n"
                 + lengthHeader + "Cache-Control: no-store\r\n"
                 + "Connection: close\r\n\r\n").utf8
            )
            let body = self.payload
            if self.paced {
                connection.send(content: header + body.prefix(44), completion: .contentProcessed { error in
                    if error != nil {
                        self.trace.record("serverError", 4)
                    } else {
                        self.sendPaced(connection, name: name, offset: 44)
                    }
                })
                return
            }
            connection.send(content: header + body, completion: .contentProcessed { error in
                if error != nil {
                    self.trace.record("serverError", 4)
                } else {
                    self.trace.record("\(name).bytes", body.count)
                    self.trace.mark("\(name).sent")
                }
            })
            // Keep the socket open, with the remaining body unsent.
        }
    }

    // One outstanding send at a time. 16 KiB per 25ms is bounded and
    // permits concurrent probe reads; not a guarantee of ring occupancy.
    private func sendPaced(_ connection: NWConnection, name: String, offset: Int) {
        lock.lock()
        let stopped = closed
        lock.unlock()
        guard !stopped else { return }
        guard offset < payload.count else {
            trace.record("\(name).bytes", offset)
            trace.mark("\(name).sent")
            return
        }
        let end = min(offset + 16 * 1024, payload.count)
        var chunk = Data(payload[offset..<end])
        if icyTitles {
            // ICY interval counts all audio bytes, including the WAV header.
            // Each paced PCM chunk crosses one interval boundary.
            let boundary = ((offset / 16384) + 1) * 16384
            if boundary <= end {
                let title = name == "first" ? "A" : (name == "second" ? "B" : "R")
                let metadata: Data
                if boundary == 16384 {
                    metadata = Data([1]) + Data("StreamTitle='\(title)';".utf8)
                } else if lateFirstTitle && name == "first" && boundary == 40 * 16384 {
                    metadata = Data([1]) + Data("StreamTitle='L';".utf8)
                } else {
                    metadata = Data([0])
                }
                chunk.insert(contentsOf: metadata, at: boundary - offset)
            }
        }
        connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            if error != nil {
                self.trace.record("serverError", 5)
                return
            }
            self.trace.increment("\(name).chunks")
            self.trace.record("\(name).progressBytes", end)
            if end == self.payload.count {
                self.trace.record("\(name).bytes", end)
                self.trace.mark("\(name).sent")
                // Leave the socket open. No EOF or explicit error.
                return
            }
            self.queue.asyncAfter(deadline: .now() + .milliseconds(25)) { [weak self] in
                self?.sendPaced(connection, name: name, offset: end)
            }
        })
    }

    func disconnectFirst() {
        queue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let connection = self.connections.first
            self.lock.unlock()
            guard let connection else {
                self.trace.record("serverError", 6)
                return
            }
            self.trace.mark("server.disconnect")
            connection.cancel()
        }
    }

    func close() {
        lock.lock()
        closed = true
        let existing = connections
        connections.removeAll()
        lock.unlock()
        listener.cancel()
        for connection in existing { connection.cancel() }
    }
}
