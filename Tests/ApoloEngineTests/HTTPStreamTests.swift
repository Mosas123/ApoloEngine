import AetherLibavformat
import CoreMedia
import Foundation
import XCTest
@testable import ApoloEngine

final class HTTPStreamTests: XCTestCase {
    override func setUp() {
        super.setUp()
        MockURLProtocol.resetFailures()
    }

    func testHTTPStreamReadsAndSeeks() {
        MockURLProtocol.supportsRange = true
        MockURLProtocol.payload = Data([0, 1, 2, 3, 4, 5, 6, 7])
        let stream = HTTPStream(
            url: URL(string: "https://mock.local/bytes")!,
            headers: [:],
            configuration: makeConfiguration()
        )

        var first = [UInt8](repeating: 0, count: 4)
        let read = first.withUnsafeMutableBufferPointer { buffer in
            stream.read(into: buffer.baseAddress!, count: 4)
        }
        XCTAssertEqual(read, 4)
        XCTAssertEqual(first, [0, 1, 2, 3])

        XCTAssertEqual(stream.seek(offset: 2, whence: 0), 2)
        var second = [UInt8](repeating: 0, count: 2)
        let readAgain = second.withUnsafeMutableBufferPointer { buffer in
            stream.read(into: buffer.baseAddress!, count: 2)
        }
        XCTAssertEqual(readAgain, 2)
        XCTAssertEqual(second, [2, 3])

        XCTAssertEqual(stream.seek(offset: 0, whence: 0x10000), 8)
        XCTAssertEqual(stream.seek(offset: -2, whence: 2), 6)
    }

    func testHTTPStreamFallsBackWhenRangeIsIgnored() {
        MockURLProtocol.supportsRange = false
        MockURLProtocol.payload = Data([9, 8, 7, 6])
        let stream = HTTPStream(
            url: URL(string: "https://mock.local/full")!,
            headers: [:],
            configuration: makeConfiguration()
        )

        var buffer = [UInt8](repeating: 0, count: 4)
        let read = buffer.withUnsafeMutableBufferPointer {
            stream.read(into: $0.baseAddress!, count: 4)
        }
        XCTAssertEqual(read, 4)
        XCTAssertEqual(buffer, [9, 8, 7, 6])
    }

    func testHTTPAVIOProbesAndDecodesAWAV() throws {
        MockURLProtocol.supportsRange = true
        MockURLProtocol.payload = makeWAV()
        let url = URL(string: "https://mock.local/tone.wav")!
        let source = try OpenedSource.open(
            url: url,
            sessionConfiguration: makeConfiguration()
        )
        XCTAssertEqual(source.info.audioTracks.first?.channels, 2)

        let decoder = AudioDecoder()
        try decoder.adopt(source)
        defer { decoder.close() }

        var samples = 0
        var buffers = 0
        while let buffer = try decoder.readNextBuffer() {
            samples += CMSampleBufferGetNumSamples(buffer)
            buffers += 1
            if buffers > 2_000 {
                XCTFail("the decoder never signalled EOF")
                break
            }
        }
        XCTAssertGreaterThan(samples, 0)
    }

    func testHTTPAVIODecodesAFLAC() throws {
        MockURLProtocol.supportsRange = true
        let fixture = try XCTUnwrap(
            Bundle.module.url(
                forResource: "tone",
                withExtension: "flac",
                subdirectory: "Fixtures"
            )
        )
        MockURLProtocol.payload = try Data(contentsOf: fixture)

        let url = URL(string: "https://mock.local/tone.flac")!
        let source = try OpenedSource.open(
            url: url,
            sessionConfiguration: makeConfiguration()
        )
        XCTAssertTrue(source.info.container.contains("flac"))
        XCTAssertEqual(source.info.audioTracks.first?.codec, "flac")

        let decoder = AudioDecoder()
        try decoder.adopt(source)
        defer { decoder.close() }

        var samples = 0
        while let buffer = try decoder.readNextBuffer() {
            samples += CMSampleBufferGetNumSamples(buffer)
        }
        XCTAssertGreaterThan(samples, 0)
    }

    func testTransientConnectionLossResumesAtExactByte() {
        let boundary = 1 << 20
        MockURLProtocol.supportsRange = true
        MockURLProtocol.payload = Data(repeating: 7, count: boundary)
            + Data([11, 12, 13, 14, 15])
        MockURLProtocol.configureFailure(
            offset: boundary,
            remaining: 2,
            status: nil
        )
        let stream = HTTPStream(
            url: URL(string: "https://mock.local/stream")!,
            headers: [:],
            configuration: makeConfiguration()
        )

        var prefix = [UInt8](repeating: 0, count: 2)
        XCTAssertEqual(prefix.withUnsafeMutableBufferPointer {
            stream.read(into: $0.baseAddress!, count: 2)
        }, 2)
        XCTAssertEqual(stream.seek(offset: Int64(boundary), whence: 0), Int64(boundary))

        var tail = [UInt8](repeating: 0, count: 5)
        let count = tail.withUnsafeMutableBufferPointer {
            stream.read(into: $0.baseAddress!, count: 5)
        }
        XCTAssertEqual(count, 5)
        XCTAssertEqual(tail, [11, 12, 13, 14, 15])
        XCTAssertFalse(stream.hasError)
        XCTAssertEqual(
            MockURLProtocol.requests(at: boundary), 3,
            "two failures plus one successful Range request"
        )
    }

    func testTransient503RetriesRangeWithoutSkipping() {
        MockURLProtocol.supportsRange = true
        MockURLProtocol.payload = Data([42, 43, 44, 45])
        MockURLProtocol.configureFailure(offset: 0, remaining: 1, status: 503)
        let stream = HTTPStream(
            url: URL(string: "https://mock.local/stream")!,
            headers: [:],
            configuration: makeConfiguration()
        )

        var buffer = [UInt8](repeating: 0, count: 4)
        XCTAssertEqual(buffer.withUnsafeMutableBufferPointer {
            stream.read(into: $0.baseAddress!, count: 4)
        }, 4)
        XCTAssertEqual(buffer, [42, 43, 44, 45])
        XCTAssertFalse(stream.hasError)
        XCTAssertEqual(MockURLProtocol.requests(at: 0), 2)
    }

    func testForbiddenStreamDoesNotRetry() {
        MockURLProtocol.supportsRange = true
        MockURLProtocol.payload = Data([1, 2, 3])
        MockURLProtocol.configureFailure(offset: 0, remaining: 5, status: 403)
        let stream = HTTPStream(
            url: URL(string: "https://mock.local/expired")!,
            headers: [:],
            configuration: makeConfiguration()
        )

        var bytes = [UInt8](repeating: 0, count: 3)
        XCTAssertEqual(bytes.withUnsafeMutableBufferPointer {
            stream.read(into: $0.baseAddress!, count: 3)
        }, 0)
        XCTAssertTrue(stream.hasError)
        XCTAssertEqual(MockURLProtocol.requests(at: 0), 1)
    }

    func testRepeated503StopsAfterBoundedAttempts() {
        MockURLProtocol.supportsRange = true
        MockURLProtocol.payload = Data([1, 2, 3])
        MockURLProtocol.configureFailure(offset: 0, remaining: 5, status: 503)
        let stream = HTTPStream(
            url: URL(string: "https://mock.local/down")!,
            headers: [:],
            configuration: makeConfiguration()
        )

        var bytes = [UInt8](repeating: 0, count: 3)
        XCTAssertEqual(bytes.withUnsafeMutableBufferPointer {
            stream.read(into: $0.baseAddress!, count: 3)
        }, 0)
        XCTAssertTrue(stream.hasError)
        XCTAssertEqual(MockURLProtocol.requests(at: 0), 3)
    }

    func testRangeTelemetryIsNumericAndNeverLeaksSignedURLsOrHeaders() {
        MockURLProtocol.supportsRange = true
        MockURLProtocol.payload = Data([1, 2, 3, 4])
        let captured = DiagnosticEvents()
        let diagnostics = AudioDiagnostics()
        diagnostics.setHandler { [captured] message in
            captured.append(message)
        }
        let stream = HTTPStream(
            url: URL(string: "https://mock.local/track?token=PRIVATE_TOKEN")!,
            headers: ["Authorization": "Bearer PRIVATE_AUTH"],
            configuration: makeConfiguration(),
            diagnostics: diagnostics
        )
        var bytes = [UInt8](repeating: 0, count: 4)
        XCTAssertEqual(bytes.withUnsafeMutableBufferPointer {
            stream.read(into: $0.baseAddress!, count: 4)
        }, 4)
        XCTAssertEqual(bytes, [1, 2, 3, 4])
        let logged = captured.snapshot().joined(separator: "\n")
        XCTAssertTrue(logged.contains("http.range start=0 status=206 bytes=4"))
        XCTAssertFalse(logged.contains("PRIVATE_TOKEN"))
        XCTAssertFalse(logged.contains("PRIVATE_AUTH"))
        XCTAssertFalse(logged.contains("mock.local"))
    }

    // Field replay: six valid 1 MiB windows followed by a rejected Range.
    // Synthetic bytes only; no media, external service, or host recovery policy.
    func testFieldHTTP400AfterSixWindowsIsEIONotEOFAndFreshStreamCanRead() throws {
        let window = 1 << 20
        let boundary = 6 * window
        let block = 32 * 1024
        var payload = Data()
        for i in 0..<6 {
            payload.append(Data(repeating: UInt8(i + 1), count: window))
        }
        payload.append(Data(repeating: 0x7b, count: 2 * block))
        MockURLProtocol.payload = payload
        MockURLProtocol.supportsRange = true
        MockURLProtocol.configureFailure(
            offset: boundary, remaining: 5, status: 400,
            body: Data(repeating: 0xee, count: 2250)
        )
        let url = try XCTUnwrap(URL(string: "https://mock.local/field-replay"))
        let stream = HTTPStream(url: url, headers: [:], configuration: makeConfiguration())
        let transport = try XCTUnwrap(HTTPTransport(stream: stream))
        defer { transport.close() }
        let context = try XCTUnwrap(transport.context)
        var bytes = [UInt8](repeating: 0, count: block)
        for offset in stride(from: 0, to: boundary, by: block) {
            let n = bytes.withUnsafeMutableBufferPointer {
                avio_read(context, $0.baseAddress!, Int32(block))
            }
            XCTAssertEqual(n, Int32(block), "offset \(offset)")
            XCTAssertEqual(Data(bytes), payload.subdata(in: offset..<(offset + block)))
        }
        for i in 0..<6 {
            XCTAssertEqual(MockURLProtocol.requests(at: i * window), 1)
        }
        bytes = [UInt8](repeating: 0xa5, count: block)
        let error = bytes.withUnsafeMutableBufferPointer {
            avio_read(context, $0.baseAddress!, Int32(block))
        }
        XCTAssertEqual(error, -5)
        XCTAssertEqual(context.pointee.error, -5)
        XCTAssertTrue(stream.hasError)
        XCTAssertEqual(MockURLProtocol.requests(at: boundary), 1)
        XCTAssertTrue(bytes.allSatisfy { $0 == 0xa5 }, "Rejected body must not reach caller")

        // The old stream is poisoned. Removing the synthetic rejection does
        // not make it reusable. A fresh stream is a byte-level control only.
        MockURLProtocol.resetFailures()
        let oldRead = bytes.withUnsafeMutableBufferPointer {
            stream.read(into: $0.baseAddress!, count: block)
        }
        XCTAssertEqual(oldRead, 0)
        XCTAssertTrue(stream.hasError)
        XCTAssertEqual(MockURLProtocol.requests(at: boundary), 0)
        transport.close()
        XCTAssertNil(transport.context)

        let fresh = HTTPStream(url: url, headers: [:], configuration: makeConfiguration())
        XCTAssertEqual(fresh.seek(offset: Int64(boundary), whence: 0), Int64(boundary))
        let freshTransport = try XCTUnwrap(HTTPTransport(stream: fresh))
        defer { freshTransport.close() }
        let freshContext = try XCTUnwrap(freshTransport.context)
        for offset in stride(from: boundary, to: payload.count, by: block) {
            let n = bytes.withUnsafeMutableBufferPointer {
                avio_read(freshContext, $0.baseAddress!, Int32(block))
            }
            XCTAssertEqual(n, Int32(block))
            XCTAssertEqual(Data(bytes), payload.subdata(in: offset..<(offset + block)))
        }
        let eof = bytes.withUnsafeMutableBufferPointer {
            avio_read(freshContext, $0.baseAddress!, Int32(block))
        }
        XCTAssertEqual(eof, -541_478_725)
        XCTAssertFalse(fresh.hasError)
        XCTAssertEqual(MockURLProtocol.requests(at: boundary), 1)
        print("G0_HTTP400_REPLAY prefixBytes=6291456 rejectionBodyBytes=2250 error=\(error) freshTailBytes=65536 eof=\(eof)")
    }

    private func makeConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        return configuration
    }

    private func makeWAV(
        sampleRate: Int = 44_100,
        seconds: Double = 0.25,
        channels: Int = 2
    ) -> Data {
        let frames = Int(Double(sampleRate) * seconds)
        let blockAlign = channels * 2
        let byteRate = sampleRate * blockAlign
        let dataSize = frames * blockAlign

        var data = Data()
        func u32(_ value: UInt32) {
            var little = value.littleEndian
            data.append(Data(bytes: &little, count: 4))
        }
        func u16(_ value: UInt16) {
            var little = value.littleEndian
            data.append(Data(bytes: &little, count: 2))
        }

        data.append(contentsOf: Array("RIFF".utf8))
        u32(UInt32(36 + dataSize))
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8))
        u32(16)
        u16(1)
        u16(UInt16(channels))
        u32(UInt32(sampleRate))
        u32(UInt32(byteRate))
        u16(UInt16(blockAlign))
        u16(16)
        data.append(contentsOf: Array("data".utf8))
        u32(UInt32(dataSize))
        for _ in 0..<(frames * channels) {
            var sample = Int16(1_000).littleEndian
            data.append(Data(bytes: &sample, count: 2))
        }
        return data
    }
}

private final class DiagnosticEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [String] = []

    func append(_ event: String) {
        lock.lock()
        events.append(event)
        lock.unlock()
    }

    func snapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }
}

private final class MockURLProtocol: URLProtocol {
    nonisolated(unsafe) static var payload = Data()
    nonisolated(unsafe) static var supportsRange = true
    private static let failureLock = NSLock()
    nonisolated(unsafe) private static var failureOffset: Int?
    nonisolated(unsafe) private static var failuresRemaining = 0
    nonisolated(unsafe) private static var failureStatus: Int?
    nonisolated(unsafe) private static var failureBody = Data()
    nonisolated(unsafe) private static var requestOffsets: [Int] = []

    static func resetFailures() {
        failureLock.lock()
        failureOffset = nil
        failuresRemaining = 0
        failureStatus = nil
        failureBody = Data()
        requestOffsets = []
        failureLock.unlock()
    }

    static func configureFailure(offset: Int, remaining: Int, status: Int?, body: Data = Data()) {
        failureLock.lock()
        failureOffset = offset
        failuresRemaining = remaining
        failureStatus = status
        failureBody = body
        failureLock.unlock()
    }

    static func requests(at offset: Int) -> Int {
        failureLock.lock()
        defer { failureLock.unlock() }
        return requestOffsets.filter { $0 == offset }.count
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "mock.local"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }

        let full = Self.payload
        let requestedOffset = request.value(forHTTPHeaderField: "Range")
            .flatMap { Self.parseRange($0, total: full.count) }?
            .lowerBound ?? 0
        Self.failureLock.lock()
        Self.requestOffsets.append(requestedOffset)
        let shouldFail = Self.failureOffset == requestedOffset
            && Self.failuresRemaining > 0
        if shouldFail { Self.failuresRemaining -= 1 }
        let injectedStatus = Self.failureStatus
        let injectedBody = Self.failureBody
        Self.failureLock.unlock()

        if shouldFail {
            if let injectedStatus {
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: injectedStatus,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Length": "\(injectedBody.count)"]
                )!
                client?.urlProtocol(
                    self,
                    didReceive: response,
                    cacheStoragePolicy: .notAllowed
                )
                if !injectedBody.isEmpty { client?.urlProtocol(self, didLoad: injectedBody) }
                client?.urlProtocolDidFinishLoading(self)
            } else {
                client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            }
            return
        }

        var body = full
        var status = 200
        var headers = [
            "Content-Length": "\(full.count)",
            "Accept-Ranges": Self.supportsRange ? "bytes" : "none",
        ]

        if Self.supportsRange,
           let header = request.value(forHTTPHeaderField: "Range"),
           let requested = Self.parseRange(header, total: full.count) {
            status = 206
            body = full.subdata(in: requested.lowerBound..<requested.upperBound)
            headers["Content-Length"] = "\(body.count)"
            headers["Content-Range"] =
                "bytes \(requested.lowerBound)-\(requested.upperBound - 1)/\(full.count)"
        }

        guard let response = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client?.urlProtocol(
            self,
            didReceive: response,
            cacheStoragePolicy: .notAllowed
        )
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func parseRange(
        _ header: String,
        total: Int
    ) -> Range<Int>? {
        guard header.hasPrefix("bytes=") else { return nil }
        let parts = header.dropFirst("bytes=".count).split(separator: "-")
        guard parts.count == 2,
              let start = Int(parts[0]),
              let end = Int(parts[1])
        else { return nil }
        let lower = max(0, min(start, total))
        let upper = max(lower, min(end + 1, total))
        return lower..<upper
    }
}
