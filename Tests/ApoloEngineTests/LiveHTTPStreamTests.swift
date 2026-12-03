import AetherLibavformat
import Foundation
import XCTest
@testable import ApoloEngine

final class LiveHTTPStreamTests: XCTestCase {
    func testLiveNetworkStripsICYAndDeliversAudio() {
        MockLiveURLProtocol.payload = [
            Data("abcd".utf8),
            Data([1]) + Data("StreamTitle='A';".utf8),
            Data("efgh".utf8)
        ]
        MockLiveURLProtocol.headers = [
            "Content-Type": "audio/ogg",
            "icy-metaint": "4",
        ]
        MockLiveURLProtocol.statusCode = 200

        let titles = LiveTitleRecorder()
        let stream = LiveHTTPStream(
            url: URL(string: "https://radio.mock/stream")!,
            headers: [:],
            capacity: 128,
            configuration: configuration(),
            onICYTitle: { titles.record($0) }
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
        XCTAssertEqual(count, 8)
        XCTAssertEqual(bytes, Array("abcdefgh".utf8))
        XCTAssertEqual(titles.values, ["A"])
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
        // OpenedSource's error return occurs after its error-path transport
        // close. This is not an independent count of allocations/deallocations.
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
