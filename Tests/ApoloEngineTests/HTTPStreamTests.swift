import CoreMedia
import AudioToolbox
import Darwin
import CryptoKit
import AetherLibavformat
import Foundation
import XCTest
@testable import ApoloEngine

final class HTTPStreamTests: XCTestCase {
    private let expectsTailFix = true
    private let expectsBoundedRange = true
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


    // The two arms use identical assertions except for the explicit expected
    // baseline observation. This is a synthetic byte fixture, not user audio.
    func testLabExactTailAtObservedOffsets() throws {
        let lastStart = 24_117_248
        let rejectedStart = 24_379_392
        let total = 24_404_220
        let pattern = Data((0..<256).map { UInt8($0) })
        var payload = Data(capacity: total)
        for _ in 0..<(total / 256) { payload.append(pattern) }
        payload.append(pattern.prefix(total % 256))
        MockURLProtocol.supportsRange = true
        MockURLProtocol.payload = payload
        MockURLProtocol.configureFailure(offset: rejectedStart, remaining: 5, status: 400)
        let stream = HTTPStream(url: URL(string: "https://mock.local/tail")!,
                                headers: [:], configuration: makeConfiguration())
        XCTAssertEqual(stream.seek(offset: Int64(lastStart), whence: 0), Int64(lastStart))
        var one = [UInt8](repeating: 0, count: 1)
        XCTAssertEqual(one.withUnsafeMutableBufferPointer {
            stream.read(into: $0.baseAddress!, count: 1)
        }, 1)
        XCTAssertEqual(one[0], payload[lastStart])
        XCTAssertEqual(stream.seek(offset: Int64(rejectedStart), whence: 0), Int64(rejectedStart))
        let transport = try XCTUnwrap(HTTPTransport(stream: stream))
        defer { transport.close() }
        let context = try XCTUnwrap(transport.context)
        let callback = try XCTUnwrap(context.pointee.read_packet)
        let opaque = try XCTUnwrap(context.pointee.opaque)
        var bytes = [UInt8](repeating: 0xA5, count: 32_768)
        let n = bytes.withUnsafeMutableBufferPointer {
            callback(opaque, $0.baseAddress!, Int32($0.count))
        }
        if expectsTailFix {
            XCTAssertEqual(n, 24_828)
            XCTAssertEqual(Data(bytes.prefix(24_828)), payload.subdata(in: rejectedStart..<total))
            XCTAssertTrue(bytes.dropFirst(24_828).allSatisfy { $0 == 0xA5 })
            XCTAssertEqual(stream.seek(offset: 0, whence: 1), Int64(total))
            XCTAssertEqual(bytes.withUnsafeMutableBufferPointer {
                callback(opaque, $0.baseAddress!, Int32($0.count))
            }, -541_478_725)
            XCTAssertFalse(stream.hasError)
            XCTAssertEqual(MockURLProtocol.requests(at: rejectedStart), 0)
        } else {
            XCTAssertEqual(n, -5)
            XCTAssertTrue(stream.hasError)
            XCTAssertEqual(stream.seek(offset: 0, whence: 1), Int64(rejectedStart))
            XCTAssertEqual(MockURLProtocol.requests(at: rejectedStart), 1)
        }
        XCTAssertEqual(MockURLProtocol.requests(at: lastStart), 1)
        print("HTTP_TAIL_LAB exactTail fixed=\(expectsTailFix) bytes=\(n) redundant=\(MockURLProtocol.requests(at: rejectedStart)) error=\(stream.hasError)")
    }

    func testLabInteriorBoundaryShortReadPreservesBytes() {
        let boundary = 1 << 20
        let payload = Data(repeating: 0x42, count: boundary) + Data((0..<80).map { UInt8($0) })
        MockURLProtocol.supportsRange = true
        MockURLProtocol.payload = payload
        let stream = HTTPStream(url: URL(string: "https://mock.local/interior")!,
                                headers: [:], configuration: makeConfiguration())
        var one = [UInt8](repeating: 0, count: 1)
        XCTAssertEqual(one.withUnsafeMutableBufferPointer { stream.read(into: $0.baseAddress!, count: 1) }, 1)
        let start = boundary - 17
        XCTAssertEqual(stream.seek(offset: Int64(start), whence: 0), Int64(start))
        var received = Data()
        for _ in 0..<4 {
            let remaining = 64 - received.count
            if remaining == 0 { break }
            var bytes = [UInt8](repeating: 0, count: remaining)
            let n = bytes.withUnsafeMutableBufferPointer {
                stream.read(into: $0.baseAddress!, count: remaining)
            }
            XCTAssertGreaterThan(n, 0)
            guard n > 0, n <= remaining else { break }
            if received.isEmpty { XCTAssertEqual(n, expectsTailFix ? 17 : 64) }
            received.append(contentsOf: bytes.prefix(n))
        }
        XCTAssertEqual(received, payload.subdata(in: start..<(start + 64)))
        XCTAssertEqual(stream.seek(offset: 0, whence: 1), Int64(start + 64))
        XCTAssertEqual(MockURLProtocol.requests(at: start), expectsTailFix ? 0 : 1)
        XCTAssertEqual(MockURLProtocol.requests(at: boundary), expectsTailFix ? 1 : 0)
        XCTAssertFalse(stream.hasError)
    }

    func testLabRealRefusalIsStillEIO() throws {
        let boundary = 1 << 20
        for status in [400, 401, 403, 404, 410, 416, 503] {
            MockURLProtocol.resetFailures()
            MockURLProtocol.supportsRange = true
            MockURLProtocol.payload = Data(repeating: 0x52, count: boundary + 128)
            MockURLProtocol.configureFailure(offset: boundary, remaining: 5, status: status)
            let stream = HTTPStream(url: URL(string: "https://mock.local/refusal")!,
                                    headers: [:], configuration: makeConfiguration())
            let transport = try XCTUnwrap(HTTPTransport(stream: stream))
            defer { transport.close() }
            let context = try XCTUnwrap(transport.context)
            let callback = try XCTUnwrap(context.pointee.read_packet)
            let opaque = try XCTUnwrap(context.pointee.opaque)
            var bytes = [UInt8](repeating: 0, count: 32)
            XCTAssertEqual(bytes.withUnsafeMutableBufferPointer {
                callback(opaque, $0.baseAddress!, Int32($0.count))
            }, 32)
            XCTAssertEqual(stream.seek(offset: Int64(boundary), whence: 0), Int64(boundary))
            XCTAssertEqual(bytes.withUnsafeMutableBufferPointer {
                callback(opaque, $0.baseAddress!, Int32($0.count))
            }, -5)
            XCTAssertTrue(stream.hasError)
            XCTAssertEqual(stream.seek(offset: 0, whence: 1), Int64(boundary))
            XCTAssertEqual(MockURLProtocol.requests(at: boundary), status == 503 ? 3 : 1)
        }
    }

    func testLabSmallFileAndKnownEOF() {
        let payload = Data([4, 8, 15, 16, 23, 42])
        for supportsRange in [true, false] {
            MockURLProtocol.resetFailures()
            MockURLProtocol.supportsRange = supportsRange
            MockURLProtocol.payload = payload
            let stream = HTTPStream(url: URL(string: "https://mock.local/small")!,
                                    headers: [:], configuration: makeConfiguration())
            var bytes = [UInt8](repeating: 0, count: 32)
            XCTAssertEqual(bytes.withUnsafeMutableBufferPointer {
                stream.read(into: $0.baseAddress!, count: $0.count)
            }, payload.count)
            XCTAssertEqual(Data(bytes.prefix(payload.count)), payload)
            XCTAssertEqual(bytes.withUnsafeMutableBufferPointer {
                stream.read(into: $0.baseAddress!, count: $0.count)
            }, 0)
            XCTAssertFalse(stream.hasError)
            XCTAssertEqual(MockURLProtocol.requests(at: 0), 1)
            XCTAssertEqual(MockURLProtocol.requests(at: payload.count), 0)
            XCTAssertEqual(stream.seek(offset: -2, whence: 2), 4)
            XCTAssertEqual(bytes.withUnsafeMutableBufferPointer {
                stream.read(into: $0.baseAddress!, count: $0.count)
            }, 2)
            XCTAssertEqual(Array(bytes.prefix(2)), [23, 42])
            XCTAssertEqual(stream.seek(offset: 1, whence: 2), -1)
            XCTAssertEqual(MockURLProtocol.requests(at: 4), supportsRange && !expectsTailFix ? 1 : 0)
        }
    }

    func testLabFLACLocalRemotePCMEquality() throws {
        let fixture = try XCTUnwrap(Bundle.module.url(forResource: "tone", withExtension: "flac", subdirectory: "Fixtures"))
        MockURLProtocol.supportsRange = true
        MockURLProtocol.payload = try Data(contentsOf: fixture)
        func decode(_ source: OpenedSource) throws -> (Int, Data) {
            let decoder = AudioDecoder()
            try decoder.adopt(source)
            defer { decoder.close() }
            var samples = 0
            var pcm = Data()
            var buffers = 0
            while let buffer = try decoder.readNextBuffer() {
                buffers += 1
                if buffers > 2_000 { XCTFail("missing EOF"); break }
                samples += CMSampleBufferGetNumSamples(buffer)
                let block = try XCTUnwrap(CMSampleBufferGetDataBuffer(buffer))
                let length = CMBlockBufferGetDataLength(block)
                var bytes = Data(count: length)
                let status = bytes.withUnsafeMutableBytes {
                    CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!)
                }
                XCTAssertEqual(status, 0)
                pcm.append(bytes)
            }
            return (samples, pcm)
        }
        let local = try decode(OpenedSource.open(url: fixture))
        let remote = try decode(OpenedSource.open(url: URL(string: "https://mock.local/tone.flac")!,
                                                 sessionConfiguration: makeConfiguration()))
        XCTAssertGreaterThan(local.0, 0)
        XCTAssertFalse(local.1.isEmpty)
        XCTAssertEqual(local.0, remote.0)
        XCTAssertEqual(local.1, remote.1)
        print("HTTP_TAIL_LAB flac samples=\(remote.0) pcmBytes=\(remote.1.count) equal=\(local.1 == remote.1)")
    }

    // A strict simulated server accepts the initial request, but rejects a
    // later Range extending beyond the already advertised resource size.
    func testLabKnownSizeClampsFinalRequest() throws {
        let boundary = 1 << 20
        let tail = Data((0..<129).map { UInt8($0) })
        let payload = Data(repeating: 0x41, count: boundary) + tail
        MockURLProtocol.supportsRange = true
        MockURLProtocol.payload = payload
        MockURLProtocol.rejectOvershoot = true
        let captured = DiagnosticEvents()
        let diagnostics = AudioDiagnostics()
        diagnostics.setHandler { [captured] message in captured.append(message) }
        let stream = HTTPStream(url: URL(string: "https://mock.local/strict?token=PRIVATE_TOKEN")!,
                                headers: ["Authorization": "Bearer PRIVATE_AUTH"],
                                configuration: makeConfiguration(), diagnostics: diagnostics)
        var bytes = [UInt8](repeating: 0xA5, count: 256)
        XCTAssertEqual(bytes.withUnsafeMutableBufferPointer {
            stream.read(into: $0.baseAddress!, count: $0.count)
        }, 256)
        XCTAssertEqual(stream.seek(offset: Int64(boundary), whence: 0), Int64(boundary))
        let n = bytes.withUnsafeMutableBufferPointer {
            stream.read(into: $0.baseAddress!, count: $0.count)
        }
        if expectsBoundedRange {
            XCTAssertEqual(n, tail.count)
            XCTAssertEqual(Data(bytes.prefix(tail.count)), tail)
            XCTAssertEqual(stream.seek(offset: 0, whence: 1), Int64(payload.count))
            XCTAssertEqual(bytes.withUnsafeMutableBufferPointer {
                stream.read(into: $0.baseAddress!, count: $0.count)
            }, 0)
            XCTAssertFalse(stream.hasError)
            XCTAssertEqual(MockURLProtocol.ends(at: boundary), [payload.count - 1])
            let log = captured.snapshot().joined(separator: "\n")
            XCTAssertTrue(log.contains("http.range.bounds start=\(boundary) end=\(payload.count - 1) knownTotal=\(payload.count)"))
            XCTAssertTrue(log.contains("responseEnd=\(payload.count - 1) responseTotal=\(payload.count) status=206"))
            for secret in ["PRIVATE_TOKEN", "PRIVATE_AUTH", "mock.local"] { XCTAssertFalse(log.contains(secret)) }
        } else {
            XCTAssertEqual(n, 0)
            XCTAssertTrue(stream.hasError)
            XCTAssertEqual(stream.seek(offset: 0, whence: 1), Int64(boundary))
            XCTAssertEqual(MockURLProtocol.ends(at: boundary), [boundary * 2 - 1])
        }
        XCTAssertEqual(MockURLProtocol.requests(at: boundary), 1)
        print("HTTP_RANGE_LAB strict fixed=\(expectsBoundedRange) bytes=\(n) error=\(stream.hasError)")
    }

    // A genuine 400 must remain an error. A new source instance may resume
    // at the exact rejected byte when the resolver supplies a usable source.
    // This fixture does not model Apollo's source identity or time seek.
    func testLabMidstream400ThenFreshSourceExactResume() {
        let boundary = 16 * (1 << 20)
        let tail = Data((0..<251).map { UInt8($0) })
        MockURLProtocol.supportsRange = true
        MockURLProtocol.payload = Data(repeating: 0x63, count: boundary) + tail
        MockURLProtocol.configureFailure(offset: boundary, remaining: 1, status: 400)
        let first = HTTPStream(url: URL(string: "https://mock.local/first")!,
                               headers: [:], configuration: makeConfiguration())
        var bytes = [UInt8](repeating: 0xA5, count: 512)
        XCTAssertEqual(bytes.withUnsafeMutableBufferPointer { first.read(into: $0.baseAddress!, count: $0.count) }, 512)
        XCTAssertEqual(first.seek(offset: Int64(boundary), whence: 0), Int64(boundary))
        XCTAssertEqual(bytes.withUnsafeMutableBufferPointer { first.read(into: $0.baseAddress!, count: $0.count) }, 0)
        XCTAssertTrue(first.hasError)
        XCTAssertEqual(first.seek(offset: 0, whence: 1), Int64(boundary))
        XCTAssertEqual(bytes.withUnsafeMutableBufferPointer { first.read(into: $0.baseAddress!, count: $0.count) }, 0)
        XCTAssertEqual(MockURLProtocol.requests(at: boundary), 1)
        let fresh = HTTPStream(url: URL(string: "https://mock.local/fresh")!,
                               headers: [:], configuration: makeConfiguration())
        XCTAssertEqual(fresh.seek(offset: 0, whence: 0x10000), Int64(boundary + tail.count))
        XCTAssertEqual(fresh.seek(offset: Int64(boundary), whence: 0), Int64(boundary))
        XCTAssertEqual(bytes.withUnsafeMutableBufferPointer { fresh.read(into: $0.baseAddress!, count: $0.count) }, tail.count)
        XCTAssertEqual(Data(bytes.prefix(tail.count)), tail)
        XCTAssertEqual(fresh.seek(offset: 0, whence: 1), Int64(boundary + tail.count))
        XCTAssertEqual(bytes.withUnsafeMutableBufferPointer { fresh.read(into: $0.baseAddress!, count: $0.count) }, 0)
        XCTAssertFalse(fresh.hasError)
        XCTAssertEqual(MockURLProtocol.requests(at: boundary), 2)
        print("HTTP_RANGE_LAB freshSource resumed=\(tail.count) oldError=\(first.hasError) newError=\(fresh.hasError)")
    }

    func testLabContentRangeGrammar() {
        XCTAssertEqual(HTTPStream.parseContentRange("bytes 0-3/4")?.total, 4)
        XCTAssertEqual(HTTPStream.parseContentRange("bytes 0-3/*")?.end, 3)
        XCTAssertNil(HTTPStream.parseContentRange("bytes 3-2/4"))
        for value in ["items 0-3/4", "bytes 0-3/garbage", "bytes 0-3/-1", "bytes 0-3/3"] {
            XCTAssertEqual(HTTPStream.parseContentRange(value) == nil, expectsBoundedRange, value)
        }
    }

    func testRefusalDiagnosticsDoNotExposeCredentials() {
        MockURLProtocol.supportsRange = true
        MockURLProtocol.payload = Data([1, 2, 3])
        MockURLProtocol.configureFailure(offset: 0, remaining: 5, status: 400)
        let captured = DiagnosticEvents()
        let diagnostics = AudioDiagnostics()
        diagnostics.setHandler { [captured] message in captured.append(message) }
        let stream = HTTPStream(url: URL(string: "https://mock.local/refused?token=PRIVATE_TOKEN")!,
                                headers: ["Authorization": "Bearer PRIVATE_AUTH"],
                                configuration: makeConfiguration(), diagnostics: diagnostics)
        var bytes = [UInt8](repeating: 0, count: 3)
        XCTAssertEqual(bytes.withUnsafeMutableBufferPointer {
            stream.read(into: $0.baseAddress!, count: $0.count)
        }, 0)
        XCTAssertTrue(stream.hasError)
        XCTAssertEqual(MockURLProtocol.requests(at: 0), 1)
        let logged = captured.snapshot().joined(separator: "\n")
        XCTAssertTrue(logged.contains("http.range.refused mime=other sampled=0 sha256=e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"))
        XCTAssertTrue(logged.contains("http.range.identity samePrevious=false redirected=false"))
        for secret in ["PRIVATE_TOKEN", "PRIVATE_AUTH", "mock.local"] {
            XCTAssertFalse(logged.contains(secret))
        }
    }

    // Port the #320 transport controls to the frozen S5.3d source.
    func testFiniteCancellationBeforeRead() {
        let token = FiniteReadCancellation()
        token.cancel()
        MockURLProtocol.supportsRange = true
        MockURLProtocol.payload = Data([1, 2, 3, 4])
        let stream = HTTPStream(url: URL(string: "https://mock.local/pre-cancel")!,
                                headers: [:], configuration: makeConfiguration(),
                                cancellation: token)
        var bytes = [UInt8](repeating: 0xee, count: 4)
        XCTAssertEqual(bytes.withUnsafeMutableBufferPointer {
            stream.read(into: $0.baseAddress!, count: $0.count)
        }, 0)
        XCTAssertEqual(bytes, [0xee, 0xee, 0xee, 0xee])
        XCTAssertTrue(stream.hasError)
        XCTAssertEqual(stream.seek(offset: 0, whence: 0x10000), -1)
        XCTAssertEqual(MockURLProtocol.requests(at: 0), 0)
    }

    func testFiniteCancellationAfterCacheFill() {
        let token = FiniteReadCancellation()
        MockURLProtocol.supportsRange = true
        MockURLProtocol.payload = Data([1, 2, 3, 4, 5, 6, 7, 8])
        let stream = HTTPStream(url: URL(string: "https://mock.local/cache-cancel")!,
                                headers: [:], configuration: makeConfiguration(),
                                cancellation: token)
        var bytes = [UInt8](repeating: 0xee, count: 4)
        XCTAssertEqual(bytes.withUnsafeMutableBufferPointer {
            stream.read(into: $0.baseAddress!, count: $0.count)
        }, 4)
        XCTAssertEqual(bytes, [1, 2, 3, 4])
        token.cancel()
        token.cancel()
        bytes = [UInt8](repeating: 0xee, count: 4)
        XCTAssertEqual(bytes.withUnsafeMutableBufferPointer {
            stream.read(into: $0.baseAddress!, count: $0.count)
        }, 0)
        XCTAssertEqual(bytes, [0xee, 0xee, 0xee, 0xee])
        XCTAssertTrue(stream.hasError)
        XCTAssertEqual(stream.seek(offset: 0, whence: 1), -1)
        XCTAssertEqual(MockURLProtocol.requests(at: 0), 1)
    }

    func testFiniteCancellationBeforeTaskRegistration() {
        let token = FiniteReadCancellation()
        let session = URLSession(configuration: makeCancellationConfiguration())
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: URL(string: "https://cancel.local/pre-register")!)
        token.cancel()
        XCTAssertFalse(token.start(task, waiter: DispatchSemaphore(value: 0)))
        XCTAssertTrue(token.isCancelled)
        XCTAssertEqual(MockURLProtocol.requests(at: 0), 0)
    }

    // The task has no completion handler that signals this semaphore.
    // This tests the new independent wake-up, not Foundation's callback timing.
    func testFiniteCancellationWakesRegisteredWaiterWithoutCompletion() {
        let token = FiniteReadCancellation()
        let session = URLSession(configuration: makeCancellationConfiguration())
        defer { session.invalidateAndCancel() }
        let waiter = DispatchSemaphore(value: 0)
        let task = session.dataTask(with: URL(string: "https://cancel.local/token-waiter")!)
        XCTAssertTrue(token.start(task, waiter: waiter))
        token.cancel()
        XCTAssertEqual(waiter.wait(timeout: .now() + 1), .success)
        token.finish(task)
        token.cancel()
        XCTAssertEqual(waiter.wait(timeout: .now()), .timedOut)
    }

    // Stop a real synchronous read while the URLProtocol withholds delivery.
    func testFiniteCancellationDuringBlockedRange() async {
        let gate = CancellationReadGate()
        let token = FiniteReadCancellation(trace: { phase, ns in
            gate.trace(phase, ns: ns)
        })
        defer { print("G21A_PHASE_TRACE " + gate.traceReport()) }
        CancellationURLProtocol.install(gate)
        defer { CancellationURLProtocol.remove(gate) }
        let stream = HTTPStream(url: URL(string: "https://cancel.local/blocked")!,
                                headers: [:], configuration: makeCancellationConfiguration(),
                                cancellation: token)
        // Match the production host: an owned serial user-initiated queue.
        // The test coordinator suspends rather than blocking an XCTest thread.
        let reader = DispatchQueue(label: "g21a.finite-reader", qos: .userInitiated)
        // Paired, independent scheduler/waiter control: same runner and QoS,
        // no URLSession, token, decoder or stream lock. Keep the HTTP gate red
        // if its original deadline fails, regardless of the control outcome.
        let control = CancellationWakeControl()
        let controlQueue = DispatchQueue(label: "g21a.plain-waiter", qos: .userInitiated)
        controlQueue.async { control.run() }
        defer { control.signal() }
        guard await Self.awaitCancellationGate(seconds: 5, ready: { control.isReady() }) else {
            XCTFail("Independent waiter did not enter its control")
            return
        }
        reader.async {
            gate.trace("worker.enter")
            var bytes = [UInt8](repeating: 0xee, count: 4)
            let count = bytes.withUnsafeMutableBufferPointer {
                stream.read(into: $0.baseAddress!, count: $0.count)
            }
            let returned = DispatchTime.now().uptimeNanoseconds
            gate.trace("worker.readReturned", ns: returned)
            gate.record(count: count, bytes: bytes, error: stream.hasError, returned: returned)
        }
        defer { token.cancel() }
        guard await Self.awaitCancellationGate(seconds: 5, ready: { gate.requests() > 0 }) else {
            token.cancel()
            _ = await Self.awaitCancellationGate(seconds: 5, ready: { gate.result() != nil })
            XCTFail("Blocked Range did not reach the isolated URLProtocol")
            return
        }
        let controlCommand = DispatchTime.now().uptimeNanoseconds
        control.signal()
        let controlSignalReturned = DispatchTime.now().uptimeNanoseconds
        let command = DispatchTime.now().uptimeNanoseconds
        gate.trace("test.command", ns: command)
        token.cancel()
        let cancelReturned = DispatchTime.now().uptimeNanoseconds
        gate.trace("test.cancelReturned", ns: cancelReturned)
        // Allow cleanup/reporting time, but enforce the original 1 s read
        // deadline against the recorded return instant, not XCTest scheduling.
        guard await Self.awaitCancellationGate(seconds: 5, ready: { gate.result() != nil }),
              let result = gate.result() else {
            XCTFail("Read did not return after cancellation")
            return
        }
        let readMs = Double(result.returned - min(command, result.returned)) / 1_000_000
        let cancelMs = Double(cancelReturned - command) / 1_000_000
        print("G21A_BLOCKED_RANGE readMs=\(readMs) cancelMs=\(cancelMs) requests=\(gate.requests())")
        XCTAssertGreaterThanOrEqual(result.returned, command)
        XCTAssertLessThanOrEqual(readMs, 1_000, "Read return exceeds the original budget")
        XCTAssertLessThanOrEqual(cancelMs, 1_000, "Cancel call exceeds the budget")
        XCTAssertEqual(result.count, 0)
        XCTAssertEqual(result.bytes, [0xee, 0xee, 0xee, 0xee])
        XCTAssertTrue(result.error)
        XCTAssertEqual(gate.requests(), 1)

        guard await Self.awaitCancellationGate(seconds: 5, ready: { control.result() != nil }),
              let observation = control.result() else {
            XCTFail("Independent waiter did not return")
            return
        }
        let controlMs = Double(observation.returned - min(controlCommand, observation.returned)) / 1_000_000
        let controlSignalMs = Double(controlSignalReturned - controlCommand) / 1_000_000
        print("G21A_PAIRED_WAKE controlMs=\(controlMs) controlSignalMs=\(controlSignalMs) httpReadMs=\(readMs) controlBeforeWaitNs=\(observation.beforeWait) controlCommandNs=\(controlCommand) controlSignalReturnedNs=\(controlSignalReturned) controlReturnedNs=\(observation.returned) httpCommandNs=\(command) signalled=\(observation.signalled)")
        XCTAssertTrue(observation.signalled)
        XCTAssertLessThanOrEqual(observation.beforeWait, controlCommand)
        XCTAssertGreaterThanOrEqual(observation.returned, controlCommand)
        // The plain waiter's latency is diagnostic, not an exemption or a
        // replacement for the absolute HTTP deadline above.
    }

    @MainActor
    func testFiniteEngineStopDuringColdProbe() async throws {
        try await exerciseFiniteEngineCancellation(cached: false, replace: false)
    }

    @MainActor
    func testFiniteEngineReplaceDuringColdProbe() async throws {
        try await exerciseFiniteEngineCancellation(cached: false, replace: true)
    }

    @MainActor
    func testFiniteEngineStopDuringCachedReopen() async throws {
        try await exerciseFiniteEngineCancellation(cached: true, replace: false)
    }

    @MainActor
    func testFiniteEngineReplaceDuringCachedReopen() async throws {
        try await exerciseFiniteEngineCancellation(cached: true, replace: true)
    }

    @MainActor
    private func exerciseFiniteEngineCancellation(cached: Bool, replace: Bool) async throws {
        let gate = CancellationReadGate()
        let events = DiagnosticEvents()
        let url = URL(string: "https://cancel.local/blocked?case=\(UUID().uuidString)")!
        CancellationURLProtocol.install(gate, expectedURL: url)
        defer { CancellationURLProtocol.remove(gate) }
        let engine = ApoloEngine(managesSystemMediaControls: false, managesAudioSession: false)
        engine.finiteHTTPConfiguration = makeCancellationConfiguration()
        engine.volume = 0
        engine.setDiagnosticHandler { events.append($0) }
        if cached {
            MediaProbe.remember(MediaInfo(container: "flac", duration: 1,
                audioTracks: [AudioTrackInfo(index: 0, codec: "flac",
                    sampleRate: 48000, channels: 2, isAtmos: false)]), url: url)
        }
        let original = Task { @MainActor in
            do {
                try await engine.load(url: url, sourceMIMEType: "audio/flac")
                events.append("test.load.returned")
            } catch is CancellationError {
                events.append("test.load.cancelled")
            } catch {
                events.append("test.load.unexpectedError")
            }
        }
        defer {
            engine.stop()
            original.cancel()
            engine.setDiagnosticHandler(nil)
        }
        guard await Self.awaitCancellationGate(seconds: 10, ready: { gate.requests() > 0 }) else {
            XCTFail("Finite engine did not reach blocked Range")
            return
        }
        let replacement = FileManager.default.temporaryDirectory
            .appendingPathComponent("g21b-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: replacement) }
        if replace {
            try makeWAV(sampleRate: 48000, seconds: 1).write(to: replacement)
            try await engine.load(url: replacement)
        } else {
            engine.stop()
        }
        let expected = cached ? "test.load.returned" : "test.load.cancelled"
        guard await Self.awaitCancellationGate(seconds: 10, ready: {
            let snapshot = events.snapshot()
            return snapshot.contains("probe.finiteCancelled") && snapshot.contains(expected)
        }) else {
            XCTFail("Cancellation not observed at both probe and engine boundary: \(events.snapshot())")
            return
        }
        await original.value
        let snapshot = events.snapshot()
        XCTAssertFalse(snapshot.contains("test.load.unexpectedError"))
        XCTAssertEqual(gate.requests(), 1)
        if replace {
            XCTAssertEqual(engine.currentTrack?.url, replacement)
            XCTAssertFalse(engine.state == .failed("Could not open the source"))
        } else {
            XCTAssertNil(engine.currentTrack)
            XCTAssertEqual(engine.state, .idle)
        }
        if !cached { XCTAssertNil(MediaProbe.cachedInfo(url: url)) }
        print("G21B_ENGINE_CANCEL cached=\(cached) replace=\(replace) requests=\(gate.requests()) cancelledProbe=true")
        // Functional completion only. The original 1000 ms paired transport
        // test is unchanged; integrated absolute latency remains G2.1d.
    }

    @MainActor
    func testFinitePCMCommitRejectsCancellationBetweenPrepareAndEnqueue() async throws {
        MockURLProtocol.supportsRange = true
        MockURLProtocol.payload = makeWAV(sampleRate: 48000, seconds: 1)
        let events = DiagnosticEvents()
        let cancelled = FiniteReadCancellation()
        let replacement = FiniteReadCancellation()
        let diagnostics = AudioDiagnostics()
        diagnostics.setHandler { event in
            events.append(event)
            if event == "renderer.finitePCMPrepared epoch=901" {
                cancelled.cancel()
            }
        }
        let host = LibavcodecAudioHost(
            onState: { state, epoch in events.append("test.state epoch=\(epoch) state=\(state)") },
            onTime: { _, _ in },
            onTrackChange: { _, _ in },
            diagnostics: diagnostics
        )
        host.volume = 0
        defer {
            cancelled.cancel()
            replacement.cancel()
            host.stop()
            diagnostics.setHandler(nil)
        }
        host.load(url: URL(string: "https://mock.local/g21c-old.wav")!,
            httpHeaders: [:], epoch: 901, finiteCancellation: cancelled,
            sessionConfiguration: makeConfiguration())
        guard await Self.awaitCancellationGate(seconds: 10, ready: {
            events.snapshot().contains("renderer.finitePCMRejected epoch=901")
        }) else {
            XCTFail("Did not observe cancellation at PCM commit: \(events.snapshot())")
            return
        }
        XCTAssertTrue(cancelled.isCancelled)
        XCTAssertFalse(events.snapshot().contains { $0.hasPrefix("renderer.firstPCM epoch=901 ") })
        host.load(url: URL(string: "https://mock.local/g21c-new.wav")!,
            httpHeaders: [:], epoch: 902, finiteCancellation: replacement,
            sessionConfiguration: makeConfiguration())
        guard await Self.awaitCancellationGate(seconds: 10, ready: {
            events.snapshot().contains { $0.hasPrefix("renderer.firstPCM epoch=902 ") }
        }) else {
            XCTFail("Replacement did not commit PCM: \(events.snapshot())")
            return
        }
        let snapshot = events.snapshot()
        XCTAssertFalse(snapshot.contains { $0.hasPrefix("renderer.firstPCM epoch=901 ") })
        XCTAssertFalse(snapshot.contains { $0.hasPrefix("renderer.decoderEOF epoch=901 ") })
        XCTAssertFalse(snapshot.contains { $0.hasPrefix("renderer.decodeFailure epoch=901 ") })
        XCTAssertFalse(snapshot.contains { $0.hasPrefix("renderer.finishFired epoch=901 ") })
        XCTAssertFalse(replacement.isCancelled)
        reportFiniteCommitTiming(snapshot, scenario: "replacement", epoch: 902, minimum: 1)
        reportFiniteCommitTiming(snapshot, scenario: "rejected", epoch: 901, minimum: 0, maximum: 0)
        print("G21C_PCM_FENCE oldEpoch=901 rejected=true newEpoch=902 committed=true")
    }

    func testFiniteSuccessorLifetimeRejectsRetiredIdentity() throws {
        let first = FiniteReadCancellation()
        let lifetime = FiniteSuccessorLifetime(initial: first)
        let oldStamp = FinitePublicationStamp(lifetime: lifetime, token: first)
        let discarded = try XCTUnwrap(lifetime.reserve())
        let next = try XCTUnwrap(lifetime.reserve())
        XCTAssertTrue(discarded.isCancelled)
        XCTAssertFalse(lifetime.promote(discarded))
        XCTAssertTrue(oldStamp.isCurrent)
        XCTAssertTrue(lifetime.promote(next))
        let nextStamp = FinitePublicationStamp(lifetime: lifetime, token: next)
        XCTAssertTrue(first.isCancelled)
        XCTAssertFalse(oldStamp.isCurrent)
        XCTAssertTrue(nextStamp.isCurrent)
        let pending = try XCTUnwrap(lifetime.reserve())
        lifetime.clearPending()
        XCTAssertTrue(pending.isCancelled)
        XCTAssertTrue(nextStamp.isCurrent)
        let last = try XCTUnwrap(lifetime.reserve())
        lifetime.invalidate()
        XCTAssertTrue(next.isCancelled)
        XCTAssertTrue(last.isCancelled)
        XCTAssertFalse(nextStamp.isCurrent)
        XCTAssertFalse(lifetime.promote(last))
        XCTAssertNil(lifetime.reserve())
        print("G21C2_LIFETIME retiredRejected=true clearPreservedActive=true invalidateBoth=true")
    }

    @MainActor
    func testFiniteSuccessorPromotesAndCommitsPCM() async throws {
        MockURLProtocol.supportsRange = true
        MockURLProtocol.payload = makeWAV(sampleRate: 48000, seconds: 0.25)
        let events = DiagnosticEvents()
        let engine = ApoloEngine(managesSystemMediaControls: false, managesAudioSession: false)
        engine.finiteHTTPConfiguration = makeConfiguration()
        engine.volume = 0
        engine.setDiagnosticHandler { events.append($0) }
        defer { engine.stop(); engine.setDiagnosticHandler(nil) }
        let first = URL(string: "https://mock.local/first-\(UUID().uuidString).flac")!
        let next = URL(string: "https://mock.local/next-\(UUID().uuidString).flac")!
        try await engine.load(url: first, sourceMIMEType: "audio/flac")
        let epoch = engine.loadEpoch
        await engine.enqueueNext(ApoloTrack(url: next, sourceMIMEType: "audio/flac"))
        guard await Self.awaitCancellationGate(seconds: 10, ready: {
            events.snapshot().contains("renderer.finiteSuccessorFirstPCM epoch=\(epoch)")
        }) else {
            XCTFail("Successor never committed PCM: \(events.snapshot())")
            return
        }
        let deadline = DispatchTime.now().uptimeNanoseconds + 10_000_000_000
        while engine.currentTrack?.url != next && DispatchTime.now().uptimeNanoseconds < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(engine.currentTrack?.url, next)
        XCTAssertEqual(engine.loadEpoch, epoch)
        XCTAssertTrue(events.snapshot().contains("renderer.finiteSuccessorCommitted epoch=\(epoch)"))
        reportFiniteCommitTiming(events.snapshot(), scenario: "successor", epoch: epoch, minimum: 2)
        print("G21C2_SUCCESSOR sameEpoch=true promoted=true pcmCommitted=true")
    }

    @MainActor
    func testFiniteSuccessorStopDuringBlockedOpen() async throws {
        try await exerciseBlockedSuccessor(replace: false)
    }

    @MainActor
    func testFiniteSuccessorReplaceDuringBlockedOpen() async throws {
        try await exerciseBlockedSuccessor(replace: true)
    }

    @MainActor
    private func exerciseBlockedSuccessor(replace: Bool) async throws {
        let gate = CancellationReadGate()
        let events = DiagnosticEvents()
        let blocked = URL(string: "https://cancel.local/blocked?successor=\(UUID().uuidString)")!
        CancellationURLProtocol.install(gate, expectedURL: blocked)
        defer { CancellationURLProtocol.remove(gate) }
        MockURLProtocol.supportsRange = true
        MockURLProtocol.payload = makeWAV(sampleRate: 48000, seconds: 0.25)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CancellationURLProtocol.self, MockURLProtocol.self]
        let engine = ApoloEngine(managesSystemMediaControls: false, managesAudioSession: false)
        engine.finiteHTTPConfiguration = config
        engine.volume = 0
        engine.setDiagnosticHandler { events.append($0) }
        defer { engine.stop(); engine.setDiagnosticHandler(nil) }
        let first = URL(string: "https://mock.local/first-\(UUID().uuidString).flac")!
        try await engine.load(url: first, sourceMIMEType: "audio/flac")
        let epoch = engine.loadEpoch
        await engine.enqueueNext(ApoloTrack(url: blocked, sourceMIMEType: "audio/flac"))
        guard await Self.awaitCancellationGate(seconds: 10, ready: { gate.requests() > 0 }) else {
            XCTFail("Successor did not reach blocked Range: \(events.snapshot())")
            return
        }
        let replacement = URL(string: "https://mock.local/replacement-\(UUID().uuidString).flac")!
        if replace {
            try await engine.load(url: replacement, sourceMIMEType: "audio/flac")
        } else {
            engine.stop()
        }
        guard await Self.awaitCancellationGate(seconds: 10, ready: {
            events.snapshot().contains("probe.finiteCancelled")
        }) else {
            XCTFail("Blocked successor did not observe cancellation: \(events.snapshot())")
            return
        }
        if replace {
            let newEpoch = engine.loadEpoch
            guard await Self.awaitCancellationGate(seconds: 10, ready: {
                events.snapshot().contains { $0.hasPrefix("renderer.firstPCM epoch=\(newEpoch) ") }
            }) else {
                XCTFail("Replacement did not commit PCM: \(events.snapshot())")
                return
            }
            XCTAssertEqual(engine.currentTrack?.url, replacement)
        } else {
            XCTAssertNil(engine.currentTrack)
            XCTAssertEqual(engine.state, .idle)
        }
        XCTAssertEqual(gate.requests(), 1)
        XCTAssertFalse(events.snapshot().contains("renderer.finiteSuccessorCommitted epoch=\(epoch)"))
        print("G21C2_BLOCKED_SUCCESSOR replace=\(replace) requests=\(gate.requests()) cancelled=true")
    }

    @MainActor
    func testFiniteSuccessorClearQueueDuringBlockedOpen() async throws {
        let gate = CancellationReadGate()
        let events = DiagnosticEvents()
        let blocked = URL(string: "https://cancel.local/blocked?clear=\(UUID().uuidString)")!
        CancellationURLProtocol.install(gate, expectedURL: blocked)
        defer { CancellationURLProtocol.remove(gate) }
        MockURLProtocol.supportsRange = true
        MockURLProtocol.payload = makeWAV(sampleRate: 48000, seconds: 0.25)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CancellationURLProtocol.self, MockURLProtocol.self]
        let engine = ApoloEngine(managesSystemMediaControls: false, managesAudioSession: false)
        engine.finiteHTTPConfiguration = config
        engine.volume = 0
        engine.setDiagnosticHandler { events.append($0) }
        defer { engine.stop(); engine.setDiagnosticHandler(nil) }
        let first = URL(string: "https://mock.local/clear-first-\(UUID().uuidString).flac")!
        let next = URL(string: "https://mock.local/clear-next-\(UUID().uuidString).flac")!
        try await engine.load(url: first, sourceMIMEType: "audio/flac")
        let epoch = engine.loadEpoch
        await engine.enqueueNext(ApoloTrack(url: blocked, sourceMIMEType: "audio/flac"))
        guard await Self.awaitCancellationGate(seconds: 10, ready: { gate.requests() > 0 }) else {
            XCTFail("Successor did not reach blocked Range: \(events.snapshot())")
            return
        }
        engine.clearQueue()
        guard await Self.awaitCancellationGate(seconds: 10, ready: {
            events.snapshot().contains("probe.finiteCancelled")
                && events.snapshot().contains { $0.hasPrefix("renderer.decoderEOF epoch=\(epoch) ") }
        }) else {
            XCTFail("Clear Queue did not return to active EOF: \(events.snapshot())")
            return
        }
        XCTAssertEqual(engine.currentTrack?.url, first)
        XCTAssertEqual(engine.loadEpoch, epoch)
        XCTAssertFalse(events.snapshot().contains("renderer.finiteSuccessorCommitted epoch=\(epoch)"))
        XCTAssertEqual(gate.requests(), 1)
        await engine.enqueueNext(ApoloTrack(url: next, sourceMIMEType: "audio/flac"))
        guard await Self.awaitCancellationGate(seconds: 10, ready: {
            events.snapshot().contains("renderer.finiteSuccessorFirstPCM epoch=\(epoch)")
        }) else {
            XCTFail("Fresh reservation failed after Clear Queue: \(events.snapshot())")
            return
        }
        let deadline = DispatchTime.now().uptimeNanoseconds + 10_000_000_000
        while engine.currentTrack?.url != next && DispatchTime.now().uptimeNanoseconds < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(engine.currentTrack?.url, next)
        XCTAssertEqual(engine.loadEpoch, epoch)
        XCTAssertEqual(gate.requests(), 1)
        reportFiniteCommitTiming(events.snapshot(), scenario: "clearQueue", epoch: epoch, minimum: 2)
        print("G21C3_CLEAR_QUEUE oldPreserved=true cancelledRequest=1 freshPCM=true")
    }

    @MainActor
    func testFinitePauseSeekPlayKeepsSourceTokenReusable() async throws {
        MockURLProtocol.supportsRange = true
        MockURLProtocol.payload = makeWAV(sampleRate: 48000, seconds: 2)
        let events = DiagnosticEvents()
        let token = FiniteReadCancellation()
        let diagnostics = AudioDiagnostics()
        diagnostics.setHandler { events.append($0) }
        let host = LibavcodecAudioHost(
            onState: { state, epoch in events.append("test.control epoch=\(epoch) state=\(state)") },
            onTime: { _, _ in }, onTrackChange: { _, _ in }, diagnostics: diagnostics)
        host.volume = 0
        defer { host.stop(); diagnostics.setHandler(nil) }
        host.load(url: URL(string: "https://mock.local/control.wav")!, httpHeaders: [:],
                  epoch: 903, finiteCancellation: token, sessionConfiguration: makeConfiguration())
        guard await Self.awaitCancellationGate(seconds: 10, ready: {
            events.snapshot().contains { $0.hasPrefix("renderer.firstPCM epoch=903 ") }
        }) else { XCTFail("Initial PCM not observed"); return }
        host.pause()
        host.seek(to: 0.5)
        guard await Self.awaitCancellationGate(seconds: 10, ready: {
            let snapshot = events.snapshot()
            return snapshot.contains("test.control epoch=903 state=paused")
                && snapshot.contains { $0.hasPrefix("renderer.seek epoch=903 ") && $0.contains("wantsPlay=false") }
                && snapshot.filter { $0.hasPrefix("renderer.firstPCM epoch=903 ") }.count >= 2
        }) else { XCTFail("Paused seek did not commit new PCM: \(events.snapshot())"); return }
        XCTAssertFalse(token.isCancelled)
        host.play()
        guard await Self.awaitCancellationGate(seconds: 10, ready: {
            events.snapshot().contains("test.control epoch=903 state=playing")
        }) else { XCTFail("Play did not resume control path"); return }
        XCTAssertFalse(token.isCancelled)
        XCTAssertFalse(events.snapshot().contains { $0.hasPrefix("renderer.finitePCMRejected epoch=903") })
        reportFiniteCommitTiming(events.snapshot(), scenario: "pauseSeekPlay", epoch: 903, minimum: 2)
        print("G21C3_REUSABLE_CONTROL pause=true seekPCM=true play=true tokenActive=true")
    }

    // A deterministic ordering control for the exact token primitive used
    // by the PCM commit. No Apple API, real PCM, network, or client callback
    // inside this synthetic critical section. The announcement is before
    // cancel(), so it does not prove the worker has reached the OS mutex.
    func testFiniteCommitCancellationOrderingControl() {
        let token = FiniteReadCancellation()
        let attempt = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        let events = DiagnosticEvents()
        guard token.beginActive() else { XCTFail("Fresh token not active"); return }
        let heldFrom = DispatchTime.now().uptimeNanoseconds
        let worker = DispatchQueue(label: "g21c5.cancel-control", qos: .userInitiated)
        worker.async {
            events.append("attempt=\(DispatchTime.now().uptimeNanoseconds)")
            attempt.signal()
            token.cancel()
            events.append("returned=\(DispatchTime.now().uptimeNanoseconds)")
            done.signal()
        }
        // Always release on the acquiring thread, even on timeout. Never
        // assert from the worker, and never call isCancelled while locked.
        let announced = attempt.wait(timeout: .now() + 10) == .success
        let prematureReturn = done.wait(timeout: .now()) == .success
        let releaseBoundary = DispatchTime.now().uptimeNanoseconds
        token.endActive()
        let finished = prematureReturn || done.wait(timeout: .now() + 10) == .success
        XCTAssertTrue(announced)
        XCTAssertFalse(prematureReturn)
        guard finished else { XCTFail("Cancellation did not return after release"); return }
        let rows = events.snapshot()
        guard let startRow = rows.first(where: { $0.hasPrefix("attempt=") }),
              let endRow = rows.first(where: { $0.hasPrefix("returned=") }),
              let started = UInt64(startRow.dropFirst("attempt=".count)),
              let returned = UInt64(endRow.dropFirst("returned=".count)),
              started >= heldFrom, returned >= started else {
            XCTFail("Missing or invalid ordering timestamps"); return
        }
        XCTAssertLessThanOrEqual(started, releaseBoundary)
        XCTAssertGreaterThanOrEqual(returned, releaseBoundary)
        XCTAssertTrue(token.isCancelled)
        let laterCommit = token.beginActive()
        if laterCommit { token.endActive() }
        XCTAssertFalse(laterCommit)
        print("G21C5_TOKEN_ORDER announcedWhileHeld=\(announced && started <= releaseBoundary) returnedBeforeRelease=\(prematureReturn) laterCommit=\(laterCommit) attemptNs=\(started) releaseBoundaryNs=\(releaseBoundary) returnedNs=\(returned) cancelElapsedNs=\(returned - started)")
    }

    // Test-only architecture study: retirement request and renderer drain
    // acknowledgement are distinct. Never wire this model into playback
    // until the public API/owner queue contract has been independently proven.
    func testFiniteRetirementModelRejectsNewAdmissionAndEarlyAck() throws {
        let retiredFirst = FiniteRetirementModel()
        XCTAssertTrue(retiredFirst.requestRetirement())
        XCTAssertNil(retiredFirst.admit())
        XCTAssertFalse(retiredFirst.isAcknowledged)
        XCTAssertTrue(retiredFirst.ownerDidFlush())
        XCTAssertTrue(retiredFirst.isAcknowledged)
        XCTAssertFalse(retiredFirst.requestRetirement())
        XCTAssertNil(retiredFirst.admit())

        let inFlight = FiniteRetirementModel()
        let ticket = try XCTUnwrap(inFlight.admit())
        XCTAssertNil(inFlight.admit())
        XCTAssertTrue(inFlight.requestRetirement())
        XCTAssertNil(inFlight.admit())
        XCTAssertFalse(inFlight.ownerDidFlush())
        XCTAssertFalse(inFlight.isAcknowledged)
        XCTAssertFalse(inFlight.finish(ticket + 1))
        XCTAssertTrue(inFlight.finish(ticket))
        XCTAssertFalse(inFlight.finish(ticket))
        XCTAssertFalse(inFlight.isAcknowledged)
        XCTAssertTrue(inFlight.ownerDidFlush())
        XCTAssertTrue(inFlight.isAcknowledged)
        XCTAssertNil(inFlight.admit())
        print("G21C6_MODEL_ORDER retireFirst=true singleAdmission=true lateAdmissionRejected=true earlyAckRejected=true staleTicketRejected=true flushRequired=true")
    }

    func testFiniteRetirementModelRequestReturnsBeforeAdmittedWorkDrains() {
        let model = FiniteRetirementModel()
        let admitted = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        let events = DiagnosticEvents()
        let owner = DispatchQueue(label: "g21c6.synthetic-owner", qos: .userInitiated)
        owner.async {
            defer { done.signal() }
            guard let ticket = model.admit() else { return }
            events.append("admitted")
            admitted.signal()
            // Stand-in for a slow external operation, outside model lock.
            guard release.wait(timeout: .now() + 10) == .success else {
                events.append("ownerTimeout")
                _ = model.finish(ticket)
                return
            }
            // Explicit counterexample to treating request return as drain:
            // an already admitted operation can execute AFTER retirement.
            events.append("syntheticExternalCall")
            if model.finish(ticket) { events.append("finished") }
            if model.ownerDidFlush() { events.append("flushedAndAcknowledged") }
        }
        guard admitted.wait(timeout: .now() + 10) == .success else {
            release.signal()
            _ = done.wait(timeout: .now() + 10)
            XCTFail("Owner did not acquire synthetic admission"); return
        }
        let start = DispatchTime.now().uptimeNanoseconds
        let requested = model.requestRetirement()
        let requestNs = DispatchTime.now().uptimeNanoseconds - start
        let acknowledgedBeforeRelease = model.isAcknowledged
        let laterAdmission = model.admit()
        let earlyFlush = model.ownerDidFlush()
        events.append("requestReturned")
        release.signal()
        guard done.wait(timeout: .now() + 10) == .success else {
            XCTFail("Synthetic owner did not drain"); return
        }
        XCTAssertTrue(requested)
        XCTAssertFalse(acknowledgedBeforeRelease)
        XCTAssertNil(laterAdmission)
        XCTAssertFalse(earlyFlush)
        XCTAssertEqual(events.snapshot(), ["admitted", "requestReturned", "syntheticExternalCall", "finished", "flushedAndAcknowledged"])
        XCTAssertTrue(model.isAcknowledged)
        XCTAssertNil(model.admit())
        print("G21C6_MODEL_OVERLAP requestNs=\(requestNs) admittedCallAfterRequest=true ackBeforeDrain=\(acknowledgedBeforeRelease) ackAfterFlush=\(model.isAcknowledged) lateAdmissionRejected=\(laterAdmission == nil)")
    }

    @MainActor
    func testFiniteStopAroundPCMCommitReportsRetirement() async throws {
        try await exercisePCMRetirement(replace: false)
    }

    @MainActor
    func testFiniteReplaceAroundPCMCommitReportsRetirement() async throws {
        try await exercisePCMRetirement(replace: true)
    }

    // Real public API and real renderer; the prepared event only schedules
    // an independent MainActor command. No injected wait inside the gate.
    // Classify observed overlap rather than claiming deterministic contention.
    @MainActor
    private func exercisePCMRetirement(replace: Bool) async throws {
        MockURLProtocol.supportsRange = true
        MockURLProtocol.payload = makeWAV(sampleRate: 48000, seconds: 2)
        let engine = ApoloEngine(managesSystemMediaControls: false, managesAudioSession: false)
        engine.finiteHTTPConfiguration = makeConfiguration()
        let events = DiagnosticEvents()
        let epoch = engine.loadEpoch &+ 1
        let original = URL(string: "https://mock.local/g21c7-old-\(UUID().uuidString).flac")!
        let replacement = URL(string: "https://mock.local/g21c7-new-\(UUID().uuidString).flac")!
        let prepared = "renderer.finitePCMPrepared epoch=\(epoch)"
        engine.setDiagnosticHandler { [weak engine] event in
            events.append(event)
            guard event == prepared, events.claimOnce() else { return }
            let scheduled = DispatchTime.now().uptimeNanoseconds
            events.append("g21c7.scheduled ns=\(scheduled)")
            DispatchQueue.global(qos: .userInitiated).async {
                events.append("g21c7.control ns=\(DispatchTime.now().uptimeNanoseconds)")
            }
            Task { @MainActor [weak engine] in
                guard let engine else { return }
                events.append("g21c7.commandBegin ns=\(DispatchTime.now().uptimeNanoseconds)")
                do {
                    if replace {
                        try await engine.load(url: replacement, sourceMIMEType: "audio/flac")
                    } else {
                        engine.stop()
                    }
                    events.append("g21c7.commandEnd ns=\(DispatchTime.now().uptimeNanoseconds)")
                } catch {
                    events.append("g21c7.commandFailed")
                }
            }
        }
        defer { engine.setDiagnosticHandler(nil); engine.stop() }
        try await engine.load(url: original, sourceMIMEType: "audio/flac")
        let newEpoch = epoch &+ 1
        guard await Self.awaitCancellationGate(seconds: 15, ready: {
            let rows = events.snapshot()
            return rows.contains { $0.hasPrefix("g21c7.commandEnd ") || $0 == "g21c7.commandFailed" }
                && rows.contains { $0.hasPrefix("renderer.finiteReset epoch=\(epoch) ") }
                && rows.contains { $0.hasPrefix("g21c7.control ") }
                && (!replace || rows.contains { $0.hasPrefix("renderer.firstPCM epoch=\(newEpoch) ") })
        }) else {
            XCTFail("Missing public retirement evidence: \(events.snapshot())")
            return
        }
        let rows = events.snapshot()
        XCTAssertFalse(rows.contains("g21c7.commandFailed"))
        XCTAssertEqual(engine.loadEpoch, newEpoch)
        if replace {
            XCTAssertEqual(engine.currentTrack?.url, replacement)
        } else {
            XCTAssertNil(engine.currentTrack)
            XCTAssertEqual(engine.state, .idle)
        }
        func fields(_ prefix: String) throws -> [String: UInt64] {
            let row = try XCTUnwrap(rows.first { $0.hasPrefix(prefix) }, "Missing \(prefix)")
            var values: [String: UInt64] = [:]
            for field in row.split(separator: " ") {
                let pair = field.split(separator: "=", maxSplits: 1)
                if pair.count == 2, let value = UInt64(pair[1]) { values[String(pair[0])] = value }
            }
            return values
        }
        let scheduled = try XCTUnwrap(fields("g21c7.scheduled ")["ns"])
        let begin = try XCTUnwrap(fields("g21c7.commandBegin ")["ns"])
        let end = try XCTUnwrap(fields("g21c7.commandEnd ")["ns"])
        let control = try XCTUnwrap(fields("g21c7.control ")["ns"])
        let invalidation = try fields("renderer.finiteInvalidation epoch=\(epoch) ")
        let invalidBegin = try XCTUnwrap(invalidation["beginNs"])
        let invalidEnd = try XCTUnwrap(invalidation["endNs"])
        let reset = try fields("renderer.finiteReset epoch=\(epoch) ")
        let resetBegin = try XCTUnwrap(reset["beginNs"])
        let flush = try XCTUnwrap(reset["flushReturnedNs"])
        let close = try XCTUnwrap(reset["closeReturnedNs"])
        let resetEnd = try XCTUnwrap(reset["endNs"])
        guard scheduled <= begin, scheduled <= control, begin <= invalidBegin,
              invalidBegin <= invalidEnd, invalidEnd <= end,
              invalidEnd <= resetBegin, resetBegin <= flush,
              flush <= close, close <= resetEnd else {
            XCTFail("Nonmonotonic retirement timestamps: \(rows)")
            return
        }
        XCTAssertEqual(reset["hadDecoder"], 1)
        let windows = rows.filter { $0.hasPrefix("renderer.finiteCommitWindow epoch=\(epoch) ") }
        XCTAssertLessThanOrEqual(windows.count, 1)
        var overlap = "notAdmitted"
        if !windows.isEmpty {
            let window = try fields("renderer.finiteCommitWindow epoch=\(epoch) ")
            let acquired = try XCTUnwrap(window["acquiredNs"])
            let committed = try XCTUnwrap(window["committedNs"])
            let released = try XCTUnwrap(window["releasedNs"])
            XCTAssertLessThanOrEqual(acquired, committed)
            XCTAssertLessThanOrEqual(committed, released)
            // A diagnostic may be delivered late; compare actual clock
            // boundaries, not append ordering. Released timestamp may be
            // delayed after unlock, so committed is the conservative bound.
            XCTAssertLessThanOrEqual(committed, invalidEnd)
            overlap = invalidBegin < acquired ? "cancelStartedBeforeAdmission"
                : (invalidBegin < committed ? "insideCommitWindow" : "afterCommitWindow")
            print("G21C7_PCM_WINDOW replace=\(replace) epoch=\(epoch) acquiredNs=\(acquired) committedNs=\(committed) releasedNs=\(released)")
        } else {
            XCTAssertTrue(rows.contains("renderer.finitePCMRejected epoch=\(epoch)"))
        }
        XCTAssertFalse(rows.contains { $0.hasPrefix("renderer.decodeFailure epoch=\(epoch) ") })
        print("G21C7_RETIRE replace=\(replace) epoch=\(epoch) overlap=\(overlap) scheduledNs=\(scheduled) commandBeginNs=\(begin) commandEndNs=\(end) invalidBeginNs=\(invalidBegin) invalidEndNs=\(invalidEnd) resetBeginNs=\(resetBegin) flushReturnedNs=\(flush) closeReturnedNs=\(close) resetEndNs=\(resetEnd) controlNs=\(control) dispatchNs=\(begin - scheduled) commandElapsedNs=\(end - begin) invalidateNs=\(invalidEnd - invalidBegin) resetNs=\(resetEnd - resetBegin) controlDispatchNs=\(control - scheduled)")
    }

    @MainActor
    func testFiniteAsyncRetirementKeepsMainActorResponsive() async throws {
        try await exerciseAsyncRetirement(supersede: false)
    }

    @MainActor
    func testFiniteAsyncRetirementDoesNotResetSupersedingSource() async throws {
        try await exerciseAsyncRetirement(supersede: true)
    }

    // The actual host and its exact cancellation token are used. A test
    // worker holds the token as a controlled stand-in for contention, not
    // an injected delay inside AVFoundation. The heartbeat releases the
    // holder only after the async cancellation worker announces its start.
    @MainActor
    private func exerciseAsyncRetirement(supersede: Bool) async throws {
        MockURLProtocol.supportsRange = true
        MockURLProtocol.payload = makeWAV(sampleRate: 48000, seconds: 2)
        let configuration = makeConfiguration()
        let events = DiagnosticEvents()
        let diagnostics = AudioDiagnostics()
        let original = FiniteReadCancellation()
        let replacement = FiniteReadCancellation()
        let release = DispatchSemaphore(value: 0)
        diagnostics.setHandler { event in
            events.append(event)
            // Identity is already detached here. The synchronous setup
            // rendezvous is deliberately outside the measured heartbeat
            // and outside the actual renderer/PCM commit lock.
            guard event == "renderer.finiteAsyncRetirementStarted epoch=904" else { return }
            let held = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInitiated).async {
                guard original.beginActive() else {
                    events.append("g21c8.holderRejected")
                    held.signal()
                    return
                }
                events.append("g21c8.holderAcquired")
                held.signal()
                let released = release.wait(timeout: .now() + 10) == .success
                original.endActive()
                events.append(released ? "g21c8.holderReleased" : "g21c8.holderTimeout")
            }
            if held.wait(timeout: .now() + 10) != .success {
                events.append("g21c8.setupTimeout")
            }
        }
        let host = LibavcodecAudioHost(
            onState: { _, _ in }, onTime: { _, _ in },
            onTrackChange: { _, _ in }, diagnostics: diagnostics)
        host.volume = 0
        defer {
            release.signal()
            diagnostics.setHandler(nil)
            host.stop()
        }
        host.load(url: URL(string: "https://mock.local/g21c8-old.wav")!,
                  httpHeaders: [:], epoch: 904, finiteCancellation: original,
                  sessionConfiguration: configuration)
        guard await Self.awaitCancellationGate(seconds: 10, ready: {
            events.snapshot().contains { $0.hasPrefix("renderer.firstPCM epoch=904 ") }
        }) else { XCTFail("Initial PCM missing"); return }
        let heartbeat = Task { @MainActor in
            let ready = await Self.awaitCancellationGate(seconds: 5, ready: {
                events.snapshot().contains("renderer.finiteAsyncCancelStarted epoch=904")
            })
            let beforeReturn = !events.snapshot().contains("renderer.finiteAsyncCancelReturned epoch=904")
            if ready && beforeReturn {
                events.append("g21c8.mainProgress")
                if supersede {
                    host.load(url: URL(string: "https://mock.local/g21c8-new.wav")!,
                              httpHeaders: [:], epoch: 905, finiteCancellation: replacement,
                              sessionConfiguration: configuration)
                    events.append("g21c8.newSubmitted")
                }
            }
            release.signal()
            return ready && beforeReturn
        }
        let acknowledged = await host.retireFiniteSourceAndWait()
        let progressed = await heartbeat.value
        XCTAssertTrue(progressed)
        let holderFinished = await Self.awaitCancellationGate(seconds: 10, ready: {
            let snapshot = events.snapshot()
            return snapshot.contains("g21c8.holderReleased")
                || snapshot.contains("g21c8.holderTimeout")
                || snapshot.contains("g21c8.holderRejected")
        })
        XCTAssertTrue(holderFinished)
        XCTAssertTrue(original.isCancelled)
        XCTAssertTrue(events.snapshot().contains("g21c8.holderAcquired"))
        XCTAssertTrue(events.snapshot().contains("g21c8.holderReleased"))
        XCTAssertFalse(events.snapshot().contains("g21c8.holderTimeout"))
        XCTAssertFalse(events.snapshot().contains("g21c8.setupTimeout"))
        XCTAssertFalse(events.snapshot().contains("g21c8.holderRejected"))
        XCTAssertEqual(acknowledged, !supersede)
        if supersede {
            guard await Self.awaitCancellationGate(seconds: 10, ready: {
                events.snapshot().contains { $0.hasPrefix("renderer.firstPCM epoch=905 ") }
            }) else { XCTFail("Superseding PCM missing: \(events.snapshot())"); return }
            XCTAssertFalse(replacement.isCancelled)
            XCTAssertFalse(events.snapshot().contains { $0.hasPrefix("renderer.finiteReset epoch=905 ") })
        }
        let snapshot = events.snapshot()
        XCTAssertEqual(snapshot.filter { $0.hasPrefix("renderer.finiteReset epoch=904 ") }.count, 1)
        let progress = try XCTUnwrap(snapshot.firstIndex(of: "g21c8.mainProgress"))
        let cancelled = try XCTUnwrap(snapshot.firstIndex(of: "renderer.finiteAsyncCancelReturned epoch=904"))
        XCTAssertLessThan(progress, cancelled)
        print("G21C8_ASYNC_RETIRE supersede=\(supersede) mainProgressBeforeCancelReturn=\(progressed) oldCancelled=\(original.isCancelled) ownerAcknowledged=\(acknowledged) replacementPreserved=\(supersede && !replacement.isCancelled)")
    }

    @MainActor
    func testConsolidatedFiniteAsyncReplaceFLACPCMParity() async throws {
        let fixture = try XCTUnwrap(Bundle.module.url(forResource: "tone", withExtension: "flac", subdirectory: "Fixtures"))
        let source = try OpenedSource.open(url: fixture)
        let reference = AudioDecoder()
        reference.limiterEnabled = false
        reference.trackGainDB = source.info.trackGainDB ?? 0
        try reference.adopt(source)
        defer { reference.close() }
        var expected = Data()
        var expectedFrames = 0
        var count = 0
        while let buffer = try reference.readNextBuffer() {
            count += 1
            guard count <= 2000, let bytes = FiniteAcceptanceCapture.bytes(buffer),
                  bytes.count <= (8 << 20) - expected.count else {
                XCTFail("Reference PCM exceeds acceptance bound"); return
            }
            expected.append(bytes)
            expectedFrames += CMSampleBufferGetNumSamples(buffer)
        }
        XCTAssertGreaterThan(expectedFrames, 0)
        XCTAssertFalse(expected.isEmpty)

        MockURLProtocol.supportsRange = true
        let original = URL(string: "https://mock.local/g21d-old-\(UUID().uuidString).flac")!
        let replacement = URL(string: "https://mock.local/g21d-new-\(UUID().uuidString).flac")!
        MockURLProtocol.setScopedPayload(makeWAV(sampleRate: 48000, seconds: 2), for: original)
        MockURLProtocol.setScopedPayload(try Data(contentsOf: fixture), for: replacement)
        defer {
            MockURLProtocol.removeScopedPayload(for: original)
            MockURLProtocol.removeScopedPayload(for: replacement)
        }
        let engine = ApoloEngine(managesSystemMediaControls: false, managesAudioSession: false)
        engine.finiteHTTPConfiguration = makeConfiguration()
        engine.finiteAsyncReplacementEnabled = true
        engine.limiterEnabled = false
        engine.volume = 0
        let oldEpoch = engine.loadEpoch &+ 1
        let newEpoch = oldEpoch &+ 1
        let events = DiagnosticEvents()
        let capture = FiniteAcceptanceCapture(oldEpoch: oldEpoch, newEpoch: newEpoch)
        engine.setFiniteCommitObserver { buffer, epoch in capture.record(buffer, epoch: epoch) }
        engine.setDiagnosticHandler { event in
            if event.hasPrefix("renderer.finiteReset epoch=\(oldEpoch) ") { capture.markRetired() }
            events.append(event)
        }
        defer {
            engine.setFiniteCommitObserver(nil)
            engine.setDiagnosticHandler(nil)
            engine.stop()
        }
        try await engine.load(url: original, sourceMIMEType: "audio/flac")
        guard await Self.awaitCancellationGate(seconds: 15, ready: {
            events.snapshot().contains { $0.hasPrefix("renderer.firstPCM epoch=\(oldEpoch) ") }
        }) else { XCTFail("Old source never committed PCM"); return }
        try await engine.load(url: replacement, sourceMIMEType: "audio/flac")
        guard await Self.awaitCancellationGate(seconds: 15, ready: {
            events.snapshot().contains { $0.hasPrefix("renderer.decoderEOF epoch=\(newEpoch) ") }
        }) else { XCTFail("Replacement did not decode to EOF: \(events.snapshot())"); return }
        let snapshot = events.snapshot()
        let result = capture.snapshot()
        XCTAssertEqual(engine.loadEpoch, newEpoch)
        XCTAssertEqual(engine.currentTrack?.url, replacement)
        XCTAssertTrue(snapshot.contains("renderer.finiteAsyncCancelReturned epoch=\(oldEpoch)"))
        XCTAssertEqual(snapshot.filter { $0.hasPrefix("renderer.finiteReset epoch=\(oldEpoch) ") }.count, 1)
        XCTAssertTrue(result.retired)
        XCTAssertGreaterThan(result.oldFrames, 0)
        XCTAssertEqual(result.stale, 0)
        XCTAssertFalse(result.invalid)
        XCTAssertEqual(result.frames, expectedFrames)
        XCTAssertEqual(result.pcm.count, expected.count)
        XCTAssertTrue(result.pcm == expected, "Actual replacement enqueue PCM differs from local sequential reference")
        XCTAssertFalse(snapshot.contains { $0.hasPrefix("renderer.decodeFailure epoch=\(newEpoch) ") })
        print("G21D_PCM oldEpoch=\(oldEpoch) newEpoch=\(newEpoch) oldFrames=\(result.oldFrames) referenceFrames=\(expectedFrames) committedFrames=\(result.frames) pcmBytes=\(result.pcm.count) exact=\(result.pcm == expected) staleAfterReset=\(result.stale)")
    }

    @MainActor
    func testConsolidatedFiniteAsyncStopAcknowledgesReset() async throws {
        let fixture = try XCTUnwrap(Bundle.module.url(forResource: "tone", withExtension: "flac", subdirectory: "Fixtures"))
        MockURLProtocol.supportsRange = true
        let url = URL(string: "https://mock.local/g21d-stop-\(UUID().uuidString).flac")!
        MockURLProtocol.setScopedPayload(try Data(contentsOf: fixture), for: url)
        defer { MockURLProtocol.removeScopedPayload(for: url) }
        let engine = ApoloEngine(managesSystemMediaControls: false, managesAudioSession: false)
        engine.finiteHTTPConfiguration = makeConfiguration()
        engine.finiteAsyncReplacementEnabled = true
        engine.volume = 0
        let events = DiagnosticEvents()
        let epoch = engine.loadEpoch &+ 1
        engine.setDiagnosticHandler { events.append($0) }
        defer { engine.setDiagnosticHandler(nil); engine.stop() }
        try await engine.load(url: url, sourceMIMEType: "audio/flac")
        guard await Self.awaitCancellationGate(seconds: 15, ready: {
            events.snapshot().contains { $0.hasPrefix("renderer.firstPCM epoch=\(epoch) ") }
        }) else { XCTFail("Initial FLAC PCM missing"); return }
        let acknowledged = await engine.stopFiniteAndWaitForAcceptance()
        XCTAssertTrue(acknowledged)
        XCTAssertEqual(engine.loadEpoch, epoch &+ 1)
        XCTAssertEqual(engine.state, .idle)
        XCTAssertNil(engine.currentTrack)
        let snapshot = events.snapshot()
        XCTAssertTrue(snapshot.contains("renderer.finiteAsyncCancelReturned epoch=\(epoch)"))
        XCTAssertEqual(snapshot.filter { $0.hasPrefix("renderer.finiteReset epoch=\(epoch) ") }.count, 1)
        XCTAssertTrue(snapshot.contains { $0.hasPrefix("renderer.finiteReset epoch=\(epoch) ") && $0.hasSuffix("hadDecoder=1") })
        let released = await engine.finiteOwnerReleasedForAcceptance()
        XCTAssertTrue(released)
        print("G21D_STOP epoch=\(epoch) acknowledged=\(acknowledged) idle=\(engine.state == .idle) cleared=\(engine.currentTrack == nil) ownerReleased=\(released)")
    }

    @MainActor
    func testConsolidatedAsyncStopSupersededByNewLoad() async throws {
        try await exerciseConsolidatedRetirementSupersession(stop: true)
    }

    @MainActor
    func testConsolidatedAsyncReplaceSupersededByNewLoad() async throws {
        try await exerciseConsolidatedRetirementSupersession(stop: false)
    }

    @MainActor
    private func exerciseConsolidatedRetirementSupersession(stop: Bool) async throws {
        let fixture = try XCTUnwrap(Bundle.module.url(forResource: "tone", withExtension: "flac", subdirectory: "Fixtures"))
        MockURLProtocol.supportsRange = true
        let original = URL(string: "https://mock.local/g21d-owner-old-\(UUID().uuidString).flac")!
        let intermediate = URL(string: "https://mock.local/g21d-owner-intermediate-\(UUID().uuidString).flac")!
        let newest = URL(string: "https://mock.local/g21d-owner-new-\(UUID().uuidString).flac")!
        MockURLProtocol.setScopedPayload(makeWAV(sampleRate: 48000, seconds: 2), for: original)
        let flac = try Data(contentsOf: fixture)
        MockURLProtocol.setScopedPayload(flac, for: intermediate)
        MockURLProtocol.setScopedPayload(flac, for: newest)
        let engine = ApoloEngine(managesSystemMediaControls: false, managesAudioSession: false)
        engine.finiteHTTPConfiguration = makeConfiguration()
        engine.finiteAsyncReplacementEnabled = true
        engine.volume = 0
        let events = DiagnosticEvents()
        let release = DispatchSemaphore(value: 0)
        let epoch = engine.loadEpoch &+ 1
        let cancelStarted = "renderer.finiteAsyncCancelStarted epoch=\(epoch)"
        let cancelReturned = "renderer.finiteAsyncCancelReturned epoch=\(epoch)"
        engine.setDiagnosticHandler { event in
            events.append(event)
            // Hold the cancellation worker, not MainActor or the renderer
            // owner, to force a newer public command before the old ack.
            if event == cancelStarted {
                if release.wait(timeout: .now() + 10) != .success {
                    events.append("g21d.ownerGateTimeout")
                }
            }
        }
        defer {
            release.signal()
            engine.setDiagnosticHandler(nil)
            engine.stop()
            MockURLProtocol.removeScopedPayload(for: original)
            MockURLProtocol.removeScopedPayload(for: intermediate)
            MockURLProtocol.removeScopedPayload(for: newest)
        }
        try await engine.load(url: original, sourceMIMEType: "audio/flac")
        guard await Self.awaitCancellationGate(seconds: 15, ready: {
            events.snapshot().contains { $0.hasPrefix("renderer.firstPCM epoch=\(epoch) ") }
        }) else { XCTFail("Initial PCM missing"); return }
        let retiring = Task { @MainActor in
            if stop {
                return await engine.stopFiniteAndWaitForAcceptance()
            }
            try await engine.load(url: intermediate, sourceMIMEType: "audio/flac")
            return false
        }
        let entered = await Self.awaitCancellationGate(seconds: 5, ready: {
            events.snapshot().contains(cancelStarted)
        })
        guard entered else {
            release.signal()
            _ = try await retiring.value
            XCTFail("Retirement worker did not enter"); return
        }
        let elapsedBefore = engine.elapsed
        await engine.seek(to: 123)
        let seekIgnored = engine.elapsed == elapsedBefore
        let newEpoch = engine.loadEpoch &+ 1
        do {
            try await engine.load(url: newest, sourceMIMEType: "audio/flac")
        } catch {
            release.signal()
            _ = try? await retiring.value
            throw error
        }
        let newPCM = await Self.awaitCancellationGate(seconds: 5, ready: {
            events.snapshot().contains { $0.hasPrefix("renderer.firstPCM epoch=\(newEpoch) ") }
        })
        let progressedBeforeReturn = !events.snapshot().contains(cancelReturned)
        release.signal()
        let ack = try await retiring.value
        let snapshot = events.snapshot()
        XCTAssertTrue(seekIgnored)
        XCTAssertTrue(newPCM)
        XCTAssertTrue(progressedBeforeReturn)
        XCTAssertFalse(ack)
        XCTAssertEqual(engine.loadEpoch, newEpoch)
        XCTAssertEqual(engine.currentTrack?.url, newest)
        XCTAssertFalse(snapshot.contains("g21d.ownerGateTimeout"))
        XCTAssertFalse(snapshot.contains { $0.hasPrefix("renderer.finiteReset epoch=\(newEpoch) ") })
        XCTAssertEqual(snapshot.filter { $0.hasPrefix("renderer.finiteReset epoch=\(epoch) ") }.count, 1)
        if !stop {
            XCTAssertFalse(snapshot.contains { $0.hasPrefix("renderer.firstPCM epoch=\(epoch &+ 1) ") })
        }
        engine.stop()
        let released = await engine.finiteOwnerReleasedForAcceptance()
        XCTAssertTrue(released)
        XCTAssertEqual(engine.state, .idle)
        print("G21D_OWNER stop=\(stop) newPCM=\(newPCM) beforeOldCancelReturn=\(progressedBeforeReturn) seekIgnored=\(seekIgnored) obsoleteAck=\(ack) ownerReleased=\(released)")
    }

    // Export only sanitized, immutable snapshots from the test coordinator.
    // The renderer callback never prints or performs I/O under the token lock.
    private func reportFiniteCommitTiming(
        _ events: [String], scenario: String, epoch: UInt64,
        minimum: Int, maximum: Int? = nil,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let prefix = "renderer.finiteCommitTiming epoch=\(epoch) "
        let rows = events.filter { $0.hasPrefix(prefix) }
        var valid = 0
        for (index, row) in rows.enumerated() {
            let fields = row.dropFirst(prefix.count).split(separator: " ")
            guard fields.count == 6,
                  fields[0].hasPrefix("waitNs="),
                  fields[1].hasPrefix("holdNs="),
                  fields[2].hasPrefix("rateNs="),
                  fields[3].hasPrefix("enqueueNs="),
                  let wait = UInt64(fields[0].dropFirst("waitNs=".count)),
                  let hold = UInt64(fields[1].dropFirst("holdNs=".count)),
                  let rate = UInt64(fields[2].dropFirst("rateNs=".count)),
                  let enqueue = UInt64(fields[3].dropFirst("enqueueNs=".count)),
                  fields[4] == "first=0" || fields[4] == "first=1",
                  fields[5] == "successor=0" || fields[5] == "successor=1",
                  fields[4] == "first=1" || fields[5] == "successor=1",
                  rate <= hold, enqueue <= hold - rate,
                  fields[4] == "first=1" || rate == 0 else {
                XCTFail("Malformed or inconsistent finite commit timing", file: file, line: line)
                continue
            }
            valid += 1
            print("G21C4_COMMIT_TIMING scenario=\(scenario) epoch=\(epoch) sample=\(index + 1) waitNs=\(wait) holdNs=\(hold)")
            print("G21C5_COMMIT_BREAKDOWN scenario=\(scenario) epoch=\(epoch) sample=\(index + 1) holdNs=\(hold) rateNs=\(rate) enqueueNs=\(enqueue) otherNs=\(hold - rate - enqueue) \(fields[4]) \(fields[5])")
        }
        XCTAssertEqual(valid, rows.count, file: file, line: line)
        XCTAssertGreaterThanOrEqual(valid, minimum, file: file, line: line)
        if let maximum {
            XCTAssertLessThanOrEqual(valid, maximum, file: file, line: line)
        }
        print("G21C4_COMMIT_COUNT scenario=\(scenario) epoch=\(epoch) observed=\(valid) minimum=\(minimum) maximum=\(maximum.map { String($0) } ?? "none")")
    }

    // Nonblocking coordination only. The measured read-return timestamp is
    // still taken inside the synchronous reader, and the 1 s budget is intact.
    private nonisolated static func awaitCancellationGate(seconds: Double, ready: @Sendable () -> Bool) async -> Bool {
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(seconds * 1_000_000_000)
        while DispatchTime.now().uptimeNanoseconds < deadline {
            if ready() { return true }
            do {
                try await Task.sleep(nanoseconds: 5_000_000)
            } catch {
                return false
            }
        }
        return ready()
    }

    private func makeCancellationConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CancellationURLProtocol.self]
        return configuration
    }

    private func makeRecoveryFLAC(rate: Int, blocks: Int = 832, changed: Bool = false) -> Data {
        let block = 4096
        let crc8Table = (0..<256).map { n -> UInt8 in
            var x = UInt8(n)
            for _ in 0..<8 { x = (x & 0x80) != 0 ? (x << 1) ^ 0x07 : x << 1 }
            return x
        }
        let crc16Table = (0..<256).map { n -> UInt16 in
            var x = UInt16(n) << 8
            for _ in 0..<8 { x = (x & 0x8000) != 0 ? (x << 1) ^ 0x8005 : x << 1 }
            return x
        }
        var data = Data([0x66,0x4c,0x61,0x43,0x80,0,0,34,0x10,0,0x10,0,0,0,0,0,0,0])
        let packed = (UInt64(rate) << 44) | (UInt64(1) << 41) | (UInt64(15) << 36) | UInt64(block * blocks)
        for shift in stride(from: 56, through: 0, by: -8) {
            data.append(UInt8(truncatingIfNeeded: packed >> shift))
        }
        data.append(Data(repeating: 0, count: 16))
        var state: UInt32 = 0x13579bdf
        var samples = [UInt16](repeating: 0, count: block * 2)
        for number in 0..<blocks {
            for i in samples.indices {
                state ^= state << 13; state ^= state >> 17; state ^= state << 5
                samples[i] = UInt16(bitPattern: Int16(Int(state & 0x1fff) - 4096))
            }
            if changed && number == blocks - 1 { samples[samples.count - 2] ^= 1 }
            var frame: [UInt8] = [0xff,0xf8,0xc0,0x18]
            if number < 128 { frame.append(UInt8(number)) }
            else {
                frame.append(UInt8(0xc0 | (number >> 6)))
                frame.append(UInt8(0x80 | (number & 63)))
            }
            var crc8: UInt8 = 0
            for b in frame { crc8 = crc8Table[Int(crc8 ^ b)] }
            frame.append(crc8)
            frame.reserveCapacity(block * 4 + 10)
            for channel in 0..<2 {
                frame.append(0x02)
                for i in 0..<block {
                    let v = samples[i * 2 + channel]
                    frame.append(UInt8(v >> 8))
                    frame.append(UInt8(truncatingIfNeeded: v))
                }
            }
            var crc: UInt16 = 0
            for b in frame { crc = (crc << 8) ^ crc16Table[Int(UInt8(crc >> 8) ^ b)] }
            frame.append(UInt8(crc >> 8))
            frame.append(UInt8(truncatingIfNeeded: crc))
            data.append(contentsOf: frame)
        }
        return data
    }

    // Reuse the exact #321 FLAC generator, not another fixture factorial.
    @MainActor
    func testIntegratedPrefetchRendererPCMParity() async throws {
        try await exerciseIntegratedPrefetchRendererPCMParity(bounded: false)
    }

    @MainActor
    func testBoundedReceivePrefetchRendererPCMParity() async throws {
        try await exerciseIntegratedPrefetchRendererPCMParity(bounded: true)
    }

    @MainActor
    private func exerciseIntegratedPrefetchRendererPCMParity(bounded: Bool) async throws {
        let payload = makeRecoveryFLAC(rate: 48_000, blocks: 160)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("reference.flac")
        try payload.write(to: file)
        let reference = AudioDecoder()
        reference.limiterEnabled = false
        try reference.adopt(OpenedSource.open(url: file))
        defer { reference.close() }
        var expected = Data()
        var frames = 0
        while let buffer = try reference.readNextBuffer() {
            let data = try XCTUnwrap(FiniteAcceptanceCapture.bytes(buffer))
            guard data.count <= (8 << 20) - expected.count else { XCTFail("PCM bound"); return }
            expected.append(data)
            frames += CMSampleBufferGetNumSamples(buffer)
        }
        XCTAssertEqual(frames, 655_360)
        let url = URL(string: "https://mock.local/g22-\(UUID().uuidString).flac")!
        MockURLProtocol.supportsRange = true
        MockURLProtocol.setScopedPayload(payload, for: url)
        defer { MockURLProtocol.removeScopedPayload(for: url) }
        let engine = ApoloEngine(managesSystemMediaControls: false, managesAudioSession: false)
        engine.finiteHTTPConfiguration = makeConfiguration()
        engine.finiteAsyncReplacementEnabled = true
        engine.finitePrefetchEnabled = true
        engine.finiteBoundedReceiveEnabled = bounded
        engine.limiterEnabled = false
        engine.volume = 0
        let epoch = engine.loadEpoch &+ 1
        let events = DiagnosticEvents()
        let capture = FiniteAcceptanceCapture(oldEpoch: epoch &- 1, newEpoch: epoch)
        engine.setDiagnosticHandler { events.append($0) }
        engine.setFiniteCommitObserver { buffer, epoch in capture.record(buffer, epoch: epoch) }
        defer { engine.setFiniteCommitObserver(nil); engine.setDiagnosticHandler(nil); engine.stop() }
        try await engine.load(url: url, sourceMIMEType: "audio/flac")
        guard await Self.awaitCancellationGate(seconds: 25, ready: {
            events.snapshot().contains { $0.hasPrefix("renderer.decoderEOF epoch=\(epoch) ") }
        }) else { XCTFail("Missing decoder EOF"); return }
        let got = capture.snapshot()
        let log = events.snapshot()
        let hits = log.filter { $0.hasPrefix("http.prefetch.hit ") }.count
        XCTAssertGreaterThan(hits, 0)
        XCTAssertEqual(got.frames, frames)
        XCTAssertEqual(got.pcm, expected)
        XCTAssertFalse(got.invalid)
        XCTAssertFalse(log.contains { $0.hasPrefix("renderer.decodeFailure") })
        let ack = await engine.stopFiniteAndWaitForAcceptance()
        XCTAssertTrue(ack)
        let released = await engine.finiteOwnerReleasedForAcceptance()
        XCTAssertTrue(released)
        print("G22_PREFETCH_PCM frames=\(got.frames) bytes=\(got.pcm.count) hits=\(hits) exact=\(got.pcm == expected) released=\(released)")
    }

    func testIntegratedPrefetch400FallsBackToDemand() throws {
        let window = 1 << 20
        let payload = Data(repeating: 0x11, count: window) + Data(repeating: 0x82, count: window)
        MockURLProtocol.supportsRange = true
        MockURLProtocol.payload = payload
        MockURLProtocol.configureFailure(offset: window, remaining: 1, status: 400)
        let token = FiniteReadCancellation(prefetchEnabled: true)
        let events = DiagnosticEvents()
        let diagnostics = AudioDiagnostics()
        diagnostics.setHandler { events.append($0) }
        let stream = HTTPStream(url: URL(string: "https://mock.local/g22-fallback")!, headers: [:],
                                configuration: makeConfiguration(), diagnostics: diagnostics, cancellation: token)
        defer { token.cancel() }
        var bytes = [UInt8](repeating: 0, count: window)
        let first = bytes.withUnsafeMutableBufferPointer { stream.read(into: $0.baseAddress!, count: $0.count) }
        XCTAssertEqual(first, window)
        XCTAssertEqual(Data(bytes), Data(payload.prefix(window)))
        let second = bytes.withUnsafeMutableBufferPointer { stream.read(into: $0.baseAddress!, count: $0.count) }
        XCTAssertEqual(second, window)
        XCTAssertEqual(Data(bytes), Data(payload.suffix(window)))
        XCTAssertEqual(MockURLProtocol.requests(at: window), 2)
        XCTAssertTrue(events.snapshot().contains("http.prefetch.fallback start=\(window)"))
        XCTAssertFalse(stream.hasError)
        print("G22_PREFETCH_400 exact=true requests=\(MockURLProtocol.requests(at: window))")
    }

    func testOneShotSpeculativeWakeAdmissionAndCancellation() {
        let early = B06SpeculativeWake()
        early.signal()
        early.signal()
        XCTAssertTrue(early.wait(timeout: .now(), cancelled: { false }) == .success)
        XCTAssertTrue(early.wait(timeout: .now(), cancelled: { false }) == .timedOut)

        let cancelled = B06SpeculativeWake()
        cancelled.signal()
        XCTAssertTrue(cancelled.wait(timeout: .now(), cancelled: { true }) == .timedOut)

        let expired = B06SpeculativeWake()
        XCTAssertTrue(expired.wait(timeout: .now(), cancelled: { false }) == .timedOut)
        expired.signal()
        XCTAssertTrue(expired.wait(timeout: .now(), cancelled: { false }) == .timedOut)
        print("G22_ONE_SHOT_WAKE admission=true duplicate=true cancellation=true timeout=true")
    }

    func testIntegratedPrefetchCancellationWakesDemand() async {
        await exerciseIntegratedPrefetchCancellation(bounded: false)
    }

    private func exerciseIntegratedPrefetchCancellation(bounded: Bool) async {
        let gate = CancellationReadGate()
        defer { print("G22_PREFETCH_PHASE_TRACE bounded=\(bounded) " + gate.traceReport()) }
        let token = FiniteReadCancellation(prefetchEnabled: true, boundedReceiveEnabled: bounded,
                                           trace: { phase, ns in gate.trace(phase, ns: ns) })
        let url = URL(string: "https://cancel.local/prefetch")!
        CancellationURLProtocol.install(gate, expectedURL: url)
        defer { token.cancel(); CancellationURLProtocol.remove(gate) }
        let stream = HTTPStream(url: url, headers: [:], configuration: makeCancellationConfiguration(), cancellation: token)
        let reader = DispatchQueue(label: "g22.prefetch-reader", qos: .userInitiated)
        let plain = CancellationWakeControl()
        let sticky = CancellationWakeControl(sticky: true)
        DispatchQueue(label: "g22.control.semaphore", qos: .userInitiated).async { plain.run() }
        DispatchQueue(label: "g22.control.sticky", qos: .userInitiated).async { sticky.run() }
        defer { plain.signal(); sticky.signal() }
        guard await Self.awaitCancellationGate(seconds: 5, ready: { plain.isReady() && sticky.isReady() }) else {
            XCTFail("Paired wake controls not ready"); return
        }
        reader.async {
            gate.trace("worker.enter")
            var first = [UInt8](repeating: 0, count: 1 << 20)
            let n = first.withUnsafeMutableBufferPointer { stream.read(into: $0.baseAddress!, count: $0.count) }
            gate.trace(n == (1 << 20) ? "prefetch.firstWindowExact" : "prefetch.firstWindowFailed")
            var next = [UInt8](repeating: 0xee, count: 4)
            let count = next.withUnsafeMutableBufferPointer { stream.read(into: $0.baseAddress!, count: $0.count) }
            let returned = DispatchTime.now().uptimeNanoseconds
            gate.trace("worker.readReturned", ns: returned)
            gate.record(count: count, bytes: next, error: stream.hasError, returned: returned)
        }
        guard await Self.awaitCancellationGate(seconds: 5, ready: {
            gate.requests() == 1 && gate.traceReport().contains("prefetch.beforeWait=")
        }) else {
            token.cancel()
            _ = await Self.awaitCancellationGate(seconds: 5, ready: { gate.result() != nil })
            XCTFail("Speculative waiter not registered"); return
        }
        let controlCommand = DispatchTime.now().uptimeNanoseconds
        plain.signal()
        sticky.signal()
        let controlSignalReturned = DispatchTime.now().uptimeNanoseconds
        defer {
            for (name, control) in [("semaphore", plain), ("sticky", sticky)] {
                if let observation = control.result() {
                    let ms = Double(observation.returned - min(controlCommand, observation.returned)) / 1e6
                    print("G22_PAIRED_WAKE bounded=\(bounded) kind=\(name) ms=\(ms) beforeWait=\(observation.beforeWait) command=\(controlCommand) signalReturned=\(controlSignalReturned) returned=\(observation.returned) signalled=\(observation.signalled)")
                } else {
                    print("G22_PAIRED_WAKE bounded=\(bounded) kind=\(name) censored=true command=\(controlCommand) signalReturned=\(controlSignalReturned)")
                }
            }
        }
        let command = DispatchTime.now().uptimeNanoseconds
        gate.trace("test.command", ns: command)
        token.cancel()
        let cancelReturned = DispatchTime.now().uptimeNanoseconds
        gate.trace("test.cancelReturned", ns: cancelReturned)
        guard await Self.awaitCancellationGate(seconds: 5, ready: { gate.result() != nil }),
              let result = gate.result() else { XCTFail("Speculative waiter not released"); return }
        let ms = Double(result.returned - min(command, result.returned)) / 1e6
        XCTAssertLessThanOrEqual(ms, 1000)
        let cancelMs = Double(cancelReturned - command) / 1e6
        XCTAssertLessThanOrEqual(cancelMs, 1000)
        XCTAssertGreaterThanOrEqual(result.returned, command)
        XCTAssertEqual(result.count, 0)
        XCTAssertEqual(result.bytes, [0xee, 0xee, 0xee, 0xee])
        XCTAssertTrue(result.error)
        XCTAssertEqual(gate.requests(), 1)
        XCTAssertTrue(gate.traceReport().contains("prefetch.firstWindowExact="))
        print("G22_PREFETCH_CANCEL readMs=\(ms) speculativeRequests=\(gate.requests()) bounded=\(bounded) cancelMs=\(cancelMs)")
    }

    // Reuse #257/#258's 8 MiB+137 fixture and 12 MiB shared budget.
    // URLProtocol supplies body bytes, not a physical wire/RSS measurement.
    func testBoundedReceiveDiskSpoolBudgetAndReuse() {
        let count = (8 << 20) + 137
        let budget = B06SpoolBudget(limit: 12 << 20)
        let payload = Data(repeating: 0x5a, count: count - 137) + Data((0..<137).map { UInt8($0) })
        MockURLProtocol.supportsRange = false
        MockURLProtocol.payload = payload
        func make(_ name: String) -> HTTPStream {
            HTTPStream(url: URL(string: "https://mock.local/\(name)")!, headers: [:],
                       configuration: makeConfiguration(),
                       cancellation: FiniteReadCancellation(boundedReceiveEnabled: true),
                       spoolBudget: budget)
        }
        var first: HTTPStream? = make("spool1")
        var bytes = [UInt8](repeating: 0, count: 137)
        XCTAssertEqual(first?.seek(offset: 0, whence: 0x10000), Int64(count))
        XCTAssertEqual(budget.snapshot().used, count)
        XCTAssertEqual(first?.seek(offset: Int64(count - 137), whence: 0), Int64(count - 137))
        XCTAssertEqual(bytes.withUnsafeMutableBufferPointer { first?.read(into: $0.baseAddress!, count: $0.count) }, 137)
        XCTAssertEqual(Data(bytes), Data(payload.suffix(137)))
        XCTAssertEqual(bytes.withUnsafeMutableBufferPointer { first?.read(into: $0.baseAddress!, count: $0.count) }, 0)
        XCTAssertEqual(first?.hasError, false)
        var second: HTTPStream? = make("spool2")
        XCTAssertEqual(bytes.withUnsafeMutableBufferPointer { second?.read(into: $0.baseAddress!, count: $0.count) }, 0)
        XCTAssertEqual(second?.hasError, true)
        XCTAssertEqual(budget.snapshot().used, count)
        XCTAssertGreaterThan(budget.snapshot().denied, 0)
        second = nil
        first = nil
        XCTAssertEqual(budget.snapshot().used, 0)
        var third: HTTPStream? = make("spool3")
        XCTAssertEqual(bytes.withUnsafeMutableBufferPointer { third?.read(into: $0.baseAddress!, count: $0.count) }, 137)
        XCTAssertEqual(Data(bytes), Data(payload.prefix(137)))
        third = nil
        let final = budget.snapshot()
        XCTAssertEqual(final.used, 0)
        XCTAssertLessThanOrEqual(final.peak, budget.limit)
        XCTAssertEqual(final.cleanupFailures, 0)
        XCTAssertEqual(final.retired, 0)
        print("G22_BOUNDED_SPOOL bytes=\(count) peak=\(final.peak) used=\(final.used) denied=\(final.denied) cleanup=\(final.cleanupFailures)")
    }

    func testBoundedReceiveRejectsOversizedFullBody() {
        let budget = B06SpoolBudget(limit: 12 << 20)
        MockURLProtocol.supportsRange = false
        MockURLProtocol.payload = Data(repeating: 0x5a, count: (16 << 20) + 1)
        let stream = HTTPStream(url: URL(string: "https://mock.local/oversize")!, headers: [:],
                                configuration: makeConfiguration(),
                                cancellation: FiniteReadCancellation(boundedReceiveEnabled: true),
                                spoolBudget: budget)
        var bytes = [UInt8](repeating: 0xee, count: 4)
        XCTAssertEqual(bytes.withUnsafeMutableBufferPointer { stream.read(into: $0.baseAddress!, count: $0.count) }, 0)
        XCTAssertTrue(stream.hasError)
        XCTAssertEqual(bytes, [0xee, 0xee, 0xee, 0xee])
        XCTAssertEqual(budget.snapshot().peak, 0)
        XCTAssertEqual(budget.snapshot().used, 0)
        XCTAssertEqual(MockURLProtocol.requests(at: 0), 1)
        print("G22_BOUNDED_REJECT declared=\((16 << 20) + 1) peak=\(budget.snapshot().peak) error=\(stream.hasError)")
    }

    func testBoundedReceivePrefetchCancellationWakesDemand() async {
        await exerciseIntegratedPrefetchCancellation(bounded: true)
    }

    // Composition only: #299 identity/snapshot through #337 bounded transport.
    func testIntegratedVerifiedSnapshotAcrossRanges() throws {
        let original = makeWAV(sampleRate: 48_000, seconds: 12)
        let url = try XCTUnwrap(URL(string: "https://mock.local/g22-verified.wav"))
        MockURLProtocol.supportsRange = true
        MockURLProtocol.payload = original
        let token = FiniteReadCancellation(boundedReceiveEnabled: true)
        let result = FiniteSourceIdentity.observeIdentity(
            url: url, configuration: makeConfiguration(), cancellation: token,
            expectedLength: original.count, expectedDigest: Data(SHA256.hash(data: original)))
        XCTAssertEqual(result.verdict, .match)
        XCTAssertEqual(result.bytes, original.count)
        XCTAssertEqual(result.snapshot, original)
        for offset in [0, 1 << 20, 2 << 20] {
            XCTAssertEqual(MockURLProtocol.requests(at: offset), 1)
        }
        // Same URL, same length mutation: the published value stays verified.
        var changed = original
        changed[changed.count - 4] ^= 1
        MockURLProtocol.payload = changed
        XCTAssertEqual(result.snapshot, original)
        XCTAssertNotEqual(result.snapshot, changed)
        print("G22_VERIFIED_SNAPSHOT bytes=\(result.bytes) exact=\(result.snapshot == original)")
    }

    func testIntegratedVerifiedSnapshotRejectsPartialAndChanged() throws {
        let original = makeWAV(sampleRate: 48_000, seconds: 12)
        let url = try XCTUnwrap(URL(string: "https://mock.local/g22-rejected.wav"))
        let digest = Data(SHA256.hash(data: original))
        MockURLProtocol.supportsRange = true
        MockURLProtocol.payload = original
        MockURLProtocol.configureFailure(offset: 1 << 20, remaining: 5, status: 400)
        let partial = FiniteSourceIdentity.observeIdentity(
            url: url, configuration: makeConfiguration(),
            cancellation: FiniteReadCancellation(boundedReceiveEnabled: true),
            expectedLength: original.count, expectedDigest: digest)
        XCTAssertEqual(partial.verdict, .readFailure)
        XCTAssertEqual(partial.bytes, 1 << 20)
        XCTAssertNil(partial.snapshot)
        XCTAssertEqual(MockURLProtocol.requests(at: 1 << 20), 1)
        MockURLProtocol.resetFailures()
        var changed = original
        changed[changed.count - 4] ^= 1
        MockURLProtocol.payload = changed
        let mismatch = FiniteSourceIdentity.observeIdentity(
            url: url, configuration: makeConfiguration(),
            cancellation: FiniteReadCancellation(boundedReceiveEnabled: true),
            expectedLength: original.count, expectedDigest: digest)
        XCTAssertEqual(mismatch.verdict, .mismatch)
        XCTAssertEqual(mismatch.bytes, original.count)
        XCTAssertNil(mismatch.snapshot)
        print("G22_VERIFIED_REJECT partial=\(partial.bytes) mismatch=\(mismatch.bytes) published=0")
    }

    func testIntegratedVerifiedSnapshotPreflightAbstains() throws {
        let url = try XCTUnwrap(URL(string: "https://mock.local/g22-abstain"))
        let digest = Data(repeating: 1, count: 32)
        let token = FiniteReadCancellation(boundedReceiveEnabled: true)
        let missing = FiniteSourceIdentity.observeIdentity(
            url: url, configuration: makeConfiguration(), cancellation: token,
            expectedLength: 1, expectedDigest: nil)
        XCTAssertEqual(missing.verdict, .missingDigest)
        let budget = FiniteSourceIdentity.observeIdentity(
            url: url, configuration: makeConfiguration(), cancellation: token,
            expectedLength: (16 << 20) + 1, expectedDigest: digest, byteBudget: Int.max)
        XCTAssertEqual(budget.verdict, .overBudget)
        token.cancel()
        let retired = FiniteSourceIdentity.observeIdentity(
            url: url, configuration: makeConfiguration(), cancellation: token,
            expectedLength: 1, expectedDigest: digest)
        XCTAssertEqual(retired.verdict, .readFailure)
        XCTAssertNil(missing.snapshot)
        XCTAssertNil(budget.snapshot)
        XCTAssertNil(retired.snapshot)
        XCTAssertEqual(MockURLProtocol.requests(at: 0), 0)
        print("G22_VERIFIED_ABSTAIN requests=0 published=0")
    }

    private struct HandoffPCM {
        let bytes: Data
        let frames: Int
        let rate: Int
        let channels: Int
    }

    private func decodeIntegratedHandoffPCM(_ url: URL) throws -> HandoffPCM {
        let source = try OpenedSource.open(url: url, sessionConfiguration: makeConfiguration())
        let decoder = AudioDecoder()
        decoder.limiterEnabled = false
        defer { decoder.close(); source.close() }
        let track = try XCTUnwrap(source.info.audioTracks.first)
        let rate = track.sampleRate
        let channels = track.channels
        XCTAssertGreaterThan(rate, 0)
        XCTAssertGreaterThan(channels, 0)
        try decoder.adopt(source)
        var pcm = Data()
        var total = 0
        for _ in 0..<10_000 {
            guard let buffer = try decoder.readNextBuffer() else {
                XCTAssertGreaterThan(total, 0)
                return .init(bytes: pcm, frames: total, rate: rate, channels: channels)
            }
            let frames = CMSampleBufferGetNumSamples(buffer)
            XCTAssertGreaterThan(frames, 0)
            XCTAssertEqual(CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(buffer),
                                        CMTime(value: Int64(total), timescale: Int32(rate))), 0)
            let block = try XCTUnwrap(CMSampleBufferGetDataBuffer(buffer))
            let count = CMBlockBufferGetDataLength(block)
            XCTAssertEqual(count, frames * channels * 4)
            guard count > 0 else { throw ApoloError.readFailed(code: -5) }
            var bytes = Data(count: count)
            let code = bytes.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count,
                                           destination: raw.baseAddress!)
            }
            XCTAssertEqual(code, kCMBlockBufferNoErr)
            guard code == kCMBlockBufferNoErr else { throw ApoloError.readFailed(code: -5) }
            pcm.append(bytes)
            total += frames
        }
        XCTFail("Handoff decoder did not reach EOF")
        throw ApoloError.readFailed(code: -5)
    }

    func testIntegratedVerifiedFLACHandoffAfterRemoteRejection() throws {
        // Reuse #300's generator and #337's compact 160-block fixture.
        let original = makeRecoveryFLAC(rate: 48_000, blocks: 160)
        let url = try XCTUnwrap(URL(string: "https://mock.local/g22-handoff.flac"))
        MockURLProtocol.supportsRange = true
        MockURLProtocol.payload = original
        defer { MockURLProtocol.resetFailures() }
        let reference = try decodeIntegratedHandoffPCM(url)
        XCTAssertEqual(reference.frames, 655_360)
        XCTAssertEqual(reference.rate, 48_000)
        XCTAssertEqual(reference.channels, 2)
        MockURLProtocol.resetFailures()
        let token = FiniteReadCancellation(boundedReceiveEnabled: true)
        let verified = FiniteSourceIdentity.observeIdentity(
            url: url, configuration: makeConfiguration(), cancellation: token,
            expectedLength: original.count, expectedDigest: Data(SHA256.hash(data: original)))
        XCTAssertEqual(verified.verdict, .match)
        XCTAssertEqual(verified.snapshot, original)
        XCTAssertEqual(MockURLProtocol.observedOffsets(), [0, 1 << 20, 2 << 20])
        MockURLProtocol.resetFailures()
        MockURLProtocol.configureFailure(offset: 0, remaining: 5, status: 400)
        var local: URL?
        let recovered = try FiniteSourceIdentity.withVerifiedLocalFile(verified, ext: "flac", cancellation: token) { file in
            local = file
            return try decodeIntegratedHandoffPCM(file)
        }
        XCTAssertEqual(recovered.frames, reference.frames)
        XCTAssertEqual(recovered.rate, reference.rate)
        XCTAssertEqual(recovered.channels, reference.channels)
        XCTAssertEqual(recovered.bytes, reference.bytes)
        XCTAssertTrue(MockURLProtocol.observedOffsets().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(local).deletingLastPathComponent().path))
        let refused = FiniteSourceIdentity.observeIdentity(
            url: url, configuration: makeConfiguration(),
            cancellation: FiniteReadCancellation(boundedReceiveEnabled: true),
            expectedLength: original.count, expectedDigest: Data(SHA256.hash(data: original)))
        XCTAssertEqual(refused.verdict, .readFailure)
        XCTAssertNil(refused.snapshot)
        XCTAssertEqual(MockURLProtocol.observedOffsets(), [0])
        print("G22_VERIFIED_HANDOFF frames=\(recovered.frames) pcmBytes=\(recovered.bytes.count) exact=\(recovered.bytes == reference.bytes) handoffRequests=0 cleanup=true")
    }

    func testIntegratedVerifiedHandoffCleanupAndCancellation() throws {
        let original = makeWAV(sampleRate: 48_000, seconds: 0.25)
        let url = try XCTUnwrap(URL(string: "https://mock.local/g22-handoff-cleanup.wav"))
        MockURLProtocol.supportsRange = true
        MockURLProtocol.payload = original
        let token = FiniteReadCancellation(boundedReceiveEnabled: true)
        let verified = FiniteSourceIdentity.observeIdentity(
            url: url, configuration: makeConfiguration(), cancellation: token,
            expectedLength: original.count, expectedDigest: Data(SHA256.hash(data: original)))
        XCTAssertEqual(verified.verdict, .match)
        var local: URL?
        XCTAssertThrowsError(try FiniteSourceIdentity.withVerifiedLocalFile(verified, ext: "wav", cancellation: token) { file in
            local = file
            throw ApoloError.readFailed(code: -5)
        } as Void)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(local).deletingLastPathComponent().path))
        local = nil
        XCTAssertThrowsError(try FiniteSourceIdentity.withVerifiedLocalFile(verified, ext: "wav", cancellation: token) { file in
            local = file
            token.cancel()
        }) { error in XCTAssertTrue(error is CancellationError) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(local).deletingLastPathComponent().path))
        var invoked = false
        XCTAssertThrowsError(try FiniteSourceIdentity.withVerifiedLocalFile(verified, ext: "wav", cancellation: token) { _ in invoked = true })
        XCTAssertFalse(invoked)
        print("G22_VERIFIED_HANDOFF_CLEANUP thrown=true cancelled=true retiredBody=false")
    }

    // Exact parcel policy without decoder, CoreMedia, HTTP, sleeps or scheduling.
    func testDeterministicReplayParcelGateIdentityAndDeadline() throws {
        let token = FiniteReadCancellation()
        let lifetime = FiniteSuccessorLifetime(initial: token)
        let stamp = FinitePublicationStamp(lifetime: lifetime, token: token)
        let foreignToken = FiniteReadCancellation()
        let foreign = FinitePublicationStamp(lifetime: FiniteSuccessorLifetime(initial: foreignToken),
                                              token: foreignToken)
        let alias = FinitePublicationStamp(lifetime: FiniteSuccessorLifetime(initial: token), token: token)
        let pendingToken = try XCTUnwrap(lifetime.reserve())
        let pending = FinitePublicationStamp(lifetime: lifetime, token: pendingToken)
        // Record the old fixture's effective instants before using a
        // representable, widely separated synthetic monotonic timeline.
        let oldBefore = DispatchTime(uptimeNanoseconds: 99)
        let oldExpires = DispatchTime(uptimeNanoseconds: 100)
        let oldLater = DispatchTime(uptimeNanoseconds: 200)
        print("G22_PARCEL_CLOCK_OLD before=\(oldBefore.uptimeNanoseconds) expires=\(oldExpires.uptimeNanoseconds) later=\(oldLater.uptimeNanoseconds) ordered=\(oldBefore < oldExpires && oldExpires < oldLater)")
        let before = DispatchTime(uptimeNanoseconds: 1_000_000_000)
        let expires = before + .seconds(1)
        let later = expires + .seconds(1)
        print("G22_PARCEL_CLOCK before=\(before.uptimeNanoseconds) expires=\(expires.uptimeNanoseconds) later=\(later.uptimeNanoseconds)")
        guard before < expires, expires < later else {
            XCTFail("Synthetic monotonic instants must be strictly ordered")
            return
        }
        guard stamp.isCurrent, foreign.isCurrent, alias.isCurrent, !pending.isCurrent else {
            XCTFail("Unexpected initial publication identity")
            return
        }
        typealias Gate = FiniteReplayPreparation.ParcelGate<Int>
        func make() -> Gate {
            Gate(first: 42, boundary: 4096, rate: 44_100, stamp: stamp, epoch: 7, expires: expires)
        }
        func take(_ gate: Gate, _ consumer: FinitePublicationStamp? = nil,
                  epoch: UInt64 = 7, boundary: Int64 = 4096, rate: Int32 = 44_100,
                  deadline: DispatchTime? = nil, instant: DispatchTime? = nil) -> Int? {
            gate.take(stamp: consumer ?? stamp, epoch: epoch, expectedBoundary: boundary,
                      expectedRate: rate, deadline: deadline ?? later, now: { instant ?? before })
        }
        var passed = 0
        var total = 0
        func check(_ name: String, _ actual: Int?, _ expected: Int? = nil) {
            total += 1
            let ok = actual == expected
            if ok { passed += 1 }
            XCTAssertEqual(actual, expected, name)
            print("G22_PARCEL_CASE name=\(name) pass=\(ok) actual=\(String(describing: actual)) expected=\(String(describing: expected))")
        }
        let valid = make()
        check("valid", take(valid), 42)
        check("oneShot", take(valid))
        for (name, consumer) in [("foreign", foreign), ("alias", alias), ("pending", pending)] {
            let gate = make()
            check(name, take(gate, consumer))
            check(name + ".consumed", take(gate))
        }
        let wrongEpoch = make()
        check("epoch", take(wrongEpoch, epoch: 8))
        check("epoch.consumed", take(wrongEpoch))
        let wrongBoundary = make()
        check("boundary", take(wrongBoundary, boundary: 4097))
        check("boundary.consumed", take(wrongBoundary))
        let wrongRate = make()
        check("rate", take(wrongRate, rate: 48_000))
        check("rate.consumed", take(wrongRate))
        let originalExpiry = make()
        check("originalExpiry", take(originalExpiry, deadline: later, instant: expires))
        check("originalExpiry.consumed", take(originalExpiry))
        let callerExpiry = make()
        check("callerExpiry", take(callerExpiry, deadline: before, instant: before))
        check("callerExpiry.consumed", take(callerExpiry))
        let expired = make()
        check("expired", take(expired, instant: later))
        check("expired.consumed", take(expired))
        let retired = make()
        let wrongSuccessor = make()
        guard lifetime.promote(pendingToken) else {
            XCTFail("Expected successor promotion")
            return
        }
        check("retired", take(retired))
        check("successor", take(wrongSuccessor, pending))
        let current = Gate(first: 43, boundary: 4096, rate: 44_100,
                           stamp: pending, epoch: 8, expires: expires)
        check("currentSuccessor", take(current, pending, epoch: 8), 43)
        lifetime.invalidate()
        let invalidated = Gate(first: 44, boundary: 4096, rate: 44_100,
                               stamp: pending, epoch: 8, expires: expires)
        check("invalidated", take(invalidated, pending, epoch: 8))
        XCTAssertEqual(total, 24)
        print("G22_DETERMINISTIC_PARCEL passed=\(passed) total=\(total) allPassed=\(passed == total && total == 24)")
    }

    // Independent CoreMedia contrast: no decoder, HTTP, or engine DSP.
    // The isolated invocation reduces but cannot rule out framework warmup.
    func testIndependentCoreMediaFirstAndRepeatedFormatCreation() throws {
        func cpuNs() -> UInt64? {
            var value = timespec()
            guard clock_gettime(CLOCK_THREAD_CPUTIME_ID, &value) == 0 else { return nil }
            return UInt64(value.tv_sec) * 1_000_000_000 + UInt64(value.tv_nsec)
        }
        for index in 0..<16 {
            let rate: Float64 = index < 8 ? 44_100 : 48_000
            var asbd = AudioStreamBasicDescription(
                mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8,
                mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
            var layout = AudioChannelLayout(
                mChannelLayoutTag: kAudioChannelLayoutTag_Stereo,
                mChannelBitmap: [], mNumberChannelDescriptions: 0,
                mChannelDescriptions: AudioChannelDescription())
            var description: CMAudioFormatDescription?
            let scheduled = DispatchTime.now().uptimeNanoseconds
            let done = DispatchSemaphore(value: 0)
            let controlQueue = DispatchQueue(label: "com.apolo.g22.format.control", qos: .userInitiated)
            controlQueue.async {
                let elapsed = Double(DispatchTime.now().uptimeNanoseconds - scheduled) / 1_000_000
                print("G22_FORMAT_CONTROL index=\(index) dispatchMs=\(elapsed)")
                done.signal()
            }
            let start = DispatchTime.now().uptimeNanoseconds
            let cpuStart = cpuNs()
            let status = CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault, asbd: &asbd,
                layoutSize: MemoryLayout<AudioChannelLayout>.size, layout: &layout,
                magicCookieSize: 0, magicCookie: nil, extensions: nil,
                formatDescriptionOut: &description)
            let cpuEnd = cpuNs()
            let end = DispatchTime.now().uptimeNanoseconds
            let cpu = cpuStart.flatMap { a in cpuEnd.map { b in String(Double(b - a) / 1_000_000) } } ?? "unavailable"
            print("G22_FORMAT_CONTRAST index=\(index) rate=\(rate) wallMs=\(Double(end-start)/1_000_000) threadCpuMs=\(cpu) status=\(status)")
            XCTAssertEqual(status, noErr)
            let format = try XCTUnwrap(description)
            let actual = try XCTUnwrap(CMAudioFormatDescriptionGetStreamBasicDescription(format))
            XCTAssertEqual(actual.pointee.mSampleRate, rate)
            XCTAssertEqual(actual.pointee.mChannelsPerFrame, 2)
            XCTAssertEqual(actual.pointee.mBytesPerFrame, 8)
            XCTAssertEqual(actual.pointee.mFormatID, kAudioFormatLinearPCM)
            let observed = done.wait(timeout: .now() + 2) == .success
            print("G22_FORMAT_CONTROL_OBSERVED index=\(index) observed=\(observed)")
        }
    }

    func testReplayFormatAvailabilityAdmissionAndRetirement() async throws {
        let availability = FiniteReplayPreparation.FormatAvailability()
        let original = makeRecoveryFLAC(rate: 44_100, blocks: 4)
        let url = try XCTUnwrap(URL(string: "https://mock.local/g22-availability.flac"))
        MockURLProtocol.supportsRange = true
        MockURLProtocol.payload = original
        let token = FiniteReadCancellation(boundedReceiveEnabled: true)
        let lifetime = FiniteSuccessorLifetime(initial: token)
        let stamp = FinitePublicationStamp(lifetime: lifetime, token: token)
        let verified = FiniteSourceIdentity.observeIdentity(
            url: url, configuration: makeConfiguration(), cancellation: token,
            expectedLength: original.count, expectedDigest: Data(SHA256.hash(data: original)))
        XCTAssertEqual(verified.verdict, .match)
        MockURLProtocol.resetFailures()
        let worker = FiniteReplayPreparation()
        XCTAssertNil(availability.readyFormat(rate: 44_100))
        XCTAssertFalse(worker.prepare(verified: verified, rate: 44_100, boundary: 4096,
            stamp: stamp, epoch: 7, deadline: .now() + 2, formatAvailability: availability,
            observe: { observation in
                XCTAssertEqual(observation.outcome.rawValue, "formatUnavailable")
                XCTAssertEqual(observation.reads, 0)
            }) { _ in XCTFail("Missing format must not start replay") })
        let ready: Bool = await withCheckedContinuation { continuation in
            if !availability.start(completion: { continuation.resume(returning: $0) }) {
                continuation.resume(returning: false)
            }
        }
        XCTAssertTrue(ready)
        let first = try XCTUnwrap(availability.readyFormat(rate: 44_100))
        let second = try XCTUnwrap(availability.readyFormat(rate: 48_000))
        XCTAssertEqual(first.rate, 44_100)
        XCTAssertEqual(second.rate, 48_000)
        XCTAssertTrue(first === availability.readyFormat(rate: 44_100))
        XCTAssertNil(availability.readyFormat(rate: 96_000))
        XCTAssertFalse(availability.start { _ in XCTFail("Duplicate warmup must not start") })
        let deadline = DispatchTime.now() + 2
        let parcel: FiniteReplayPreparation.Parcel? = await withCheckedContinuation { continuation in
            if !worker.prepare(verified: verified, rate: 44_100, boundary: 4096,
                stamp: stamp, epoch: 7, deadline: deadline, formatAvailability: availability,
                observe: Self.workerObserver("availability-ready"),
                completion: { continuation.resume(returning: $0) }) {
                continuation.resume(returning: nil)
            }
        }
        let prepared = try XCTUnwrap(parcel)
        let buffer = try XCTUnwrap(prepared.take(stamp: stamp, epoch: 7, expectedBoundary: 4096,
                                                 expectedRate: 44_100, deadline: deadline))
        XCTAssertEqual(CMSampleBufferGetNumSamples(buffer), 4096)
        XCTAssertEqual(CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(buffer),
                                     CMTime(value: 4096, timescale: 44_100)), 0)
        XCTAssertFalse(worker.prepare(verified: verified, rate: 44_100, boundary: 4096,
            stamp: stamp, epoch: 7, deadline: .now() + 2, precreatedFormat: first,
            formatAvailability: availability) { _ in XCTFail("Ambiguous mode") })
        availability.retire()
        XCTAssertNil(availability.readyFormat(rate: 44_100))
        XCTAssertNil(availability.readyFormat(rate: 48_000))
        XCTAssertFalse(availability.start { _ in XCTFail("Retired warmup must not restart") })
        XCTAssertFalse(worker.prepare(verified: verified, rate: 44_100, boundary: 4096,
            stamp: stamp, epoch: 7, deadline: .now() + 2, formatAvailability: availability,
            observe: { observation in
                XCTAssertEqual(observation.outcome.rawValue, "formatUnavailable")
                XCTAssertEqual(observation.reads, 0)
            }) { _ in XCTFail("Retired availability must not start replay") })
        XCTAssertTrue(MockURLProtocol.observedOffsets().isEmpty)
    }

    func testExperimentalPrecreatedReplayPCMFormatParity() async throws {
        let formats: [AudioDecoder.ReplayPCMFormat] = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue(label: "com.apolo.g22.precreate", qos: .userInitiated).async {
                let start = DispatchTime.now()
                do {
                    let first = try AudioDecoder.ReplayPCMFormat(rate: 44_100)
                    let middle = DispatchTime.now()
                    let second = try AudioDecoder.ReplayPCMFormat(rate: 48_000)
                    let end = DispatchTime.now()
                    print("G22_PCM_PRECREATE rate=44100 wallMs=\(Double(middle.uptimeNanoseconds-start.uptimeNanoseconds)/1_000_000)")
                    print("G22_PCM_PRECREATE rate=48000 wallMs=\(Double(end.uptimeNanoseconds-middle.uptimeNanoseconds)/1_000_000)")
                    continuation.resume(returning: [first, second])
                } catch { continuation.resume(throwing: error) }
            }
        }
        XCTAssertThrowsError(try AudioDecoder.ReplayPCMFormat(rate: 96_000))
        for (index, format) in formats.enumerated() {
            let rate = format.rate
            let original = makeRecoveryFLAC(rate: Int(rate), blocks: 4)
            let url = try XCTUnwrap(URL(string: "https://mock.local/g22-format-\(rate).flac"))
            MockURLProtocol.supportsRange = true
            MockURLProtocol.payload = original
            let reference = try decodeIntegratedHandoffPCM(url)
            MockURLProtocol.resetFailures()
            let token = FiniteReadCancellation(boundedReceiveEnabled: true)
            let lifetime = FiniteSuccessorLifetime(initial: token)
            let stamp = FinitePublicationStamp(lifetime: lifetime, token: token)
            let verified = FiniteSourceIdentity.observeIdentity(
                url: url, configuration: makeConfiguration(), cancellation: token,
                expectedLength: original.count, expectedDigest: Data(SHA256.hash(data: original)))
            XCTAssertEqual(verified.verdict, .match)
            MockURLProtocol.resetFailures()
            let worker = FiniteReplayPreparation()
            XCTAssertFalse(worker.prepare(verified: verified, rate: rate, boundary: 4096,
                stamp: stamp, epoch: 7, deadline: .now() + 2,
                precreatedFormat: formats[1-index], observe: Self.workerObserver("format-wrong-\(rate)")) { _ in
                    XCTFail("Invalid format must not start replay")
                })
            // Both modes retain the original submission deadline and exact frontier.
            for (label, supplied) in [("baseline", nil), ("precreated", Optional(format)), ("reuse", Optional(format))] as [(String, AudioDecoder.ReplayPCMFormat?)] {
                let deadline = DispatchTime.now() + 2
                let parcel: FiniteReplayPreparation.Parcel? = await withCheckedContinuation { continuation in
                    if !worker.prepare(verified: verified, rate: rate, boundary: 4096,
                        stamp: stamp, epoch: 7, deadline: deadline, precreatedFormat: supplied,
                        observe: Self.workerObserver("format-\(label)-\(rate)"),
                        completion: { continuation.resume(returning: $0) }) {
                        continuation.resume(returning: nil)
                    }
                }
                let prepared = try XCTUnwrap(parcel)
                let buffer = try XCTUnwrap(prepared.take(stamp: stamp, epoch: 7, expectedBoundary: 4096,
                                                         expectedRate: rate, deadline: deadline))
                let frames = CMSampleBufferGetNumSamples(buffer)
                XCTAssertEqual(frames, 4096)
                XCTAssertEqual(CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(buffer),
                                             CMTime(value: 4096, timescale: rate)), 0)
                let bytes = try XCTUnwrap(FiniteAcceptanceCapture.bytes(buffer))
                XCTAssertEqual(bytes, reference.bytes.subdata(in: (4096*8)..<((4096+frames)*8)))
                let description = try XCTUnwrap(CMSampleBufferGetFormatDescription(buffer))
                let asbd = try XCTUnwrap(CMAudioFormatDescriptionGetStreamBasicDescription(description))
                XCTAssertEqual(asbd.pointee.mSampleRate, Float64(rate))
                XCTAssertEqual(asbd.pointee.mChannelsPerFrame, 2)
                XCTAssertEqual(asbd.pointee.mBytesPerFrame, 8)
                XCTAssertEqual(asbd.pointee.mFormatFlags, kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked)
                XCTAssertNil(prepared.take(stamp: stamp, epoch: 7, expectedBoundary: 4096,
                                            expectedRate: rate, deadline: deadline))
                print("G22_PCM_FORMAT_PARITY mode=\(label) rate=\(rate) frames=\(frames) bytes=\(bytes.count)")
            }
            XCTAssertTrue(MockURLProtocol.observedOffsets().isEmpty)
        }
    }

    private static func workerObserver(_ label: String) -> @Sendable (FiniteReplayPreparation.Observation) -> Void {
        { o in
            func value(_ n: Double?) -> String { n.map { String($0) } ?? "none" }
            print("G22_WORKER_OBSERVATION label=\(label) outcome=\(o.outcome.rawValue) phase=\(o.phase) elapsedMs=\(o.elapsedMs) queueMs=\(o.queueMs) materializedMs=\(value(o.materializedMs)) openedMs=\(value(o.openedMs)) adoptedMs=\(value(o.adoptedMs)) decodedMs=\(value(o.decodedMs)) cleanupMs=\(value(o.cleanupMs)) reads=\(o.reads) errorType=\(o.errorType ?? "none")")
        }
    }

    func testIntegratedWorkerReplayExactFrontierAndOneShot() async throws {
        let original = makeRecoveryFLAC(rate: 48_000, blocks: 160)
        let url = try XCTUnwrap(URL(string: "https://mock.local/g22-worker.flac"))
        MockURLProtocol.supportsRange = true
        MockURLProtocol.payload = original
        let reference = try decodeIntegratedHandoffPCM(url)
        MockURLProtocol.resetFailures()
        let token = FiniteReadCancellation(boundedReceiveEnabled: true)
        let verified = FiniteSourceIdentity.observeIdentity(
            url: url, configuration: makeConfiguration(), cancellation: token,
            expectedLength: original.count, expectedDigest: Data(SHA256.hash(data: original)))
        XCTAssertEqual(verified.verdict, .match)
        MockURLProtocol.resetFailures()
        MockURLProtocol.configureFailure(offset: 0, remaining: 5, status: 400)
        let worker = FiniteReplayPreparation()
        let lifetime = FiniteSuccessorLifetime(initial: token)
        let stamp = FinitePublicationStamp(lifetime: lifetime, token: token)
        let boundary: Int64 = 520_192
        let deadline = DispatchTime.now() + 2
        let parcel: FiniteReplayPreparation.Parcel? = await withCheckedContinuation { continuation in
            let started = worker.prepare(verified: verified, rate: 48_000,
                boundary: boundary, stamp: stamp, epoch: 7, deadline: deadline, observe: Self.workerObserver("exact")) {
                    continuation.resume(returning: $0)
                }
            if !started { continuation.resume(returning: nil) }
        }
        let prepared = try XCTUnwrap(parcel)
        let buffer = try XCTUnwrap(prepared.take(stamp: stamp, epoch: 7, expectedBoundary: boundary,
                                                  expectedRate: 48_000, deadline: deadline))
        let frames = CMSampleBufferGetNumSamples(buffer)
        XCTAssertEqual(frames, 4096)
        XCTAssertEqual(CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(buffer),
                                    CMTime(value: boundary, timescale: 48_000)), 0)
        let bytes = try XCTUnwrap(FiniteAcceptanceCapture.bytes(buffer))
        let start = Int(boundary) * 8
        XCTAssertEqual(bytes, reference.bytes.subdata(in: start..<(start + frames * 8)))
        XCTAssertNil(prepared.take(stamp: stamp, epoch: 7, expectedBoundary: boundary,
                                   expectedRate: 48_000, deadline: deadline))
        XCTAssertTrue(MockURLProtocol.observedOffsets().isEmpty)
        print("G22_WORKER_REPLAY boundary=\(boundary) frames=\(frames) bytes=\(bytes.count) exact=true oneShot=true requests=0")
    }

    func testIntegratedWorkerReplayRejectsRetiredAndUnaligned() async throws {
        let original = makeRecoveryFLAC(rate: 44_100, blocks: 4)
        let url = try XCTUnwrap(URL(string: "https://mock.local/g22-worker-control.flac"))
        MockURLProtocol.supportsRange = true
        MockURLProtocol.payload = original
        let token = FiniteReadCancellation(boundedReceiveEnabled: true)
        let verified = FiniteSourceIdentity.observeIdentity(
            url: url, configuration: makeConfiguration(), cancellation: token,
            expectedLength: original.count, expectedDigest: Data(SHA256.hash(data: original)))
        XCTAssertEqual(verified.verdict, .match)
        MockURLProtocol.resetFailures()
        let worker = FiniteReplayPreparation()
        let lifetime = FiniteSuccessorLifetime(initial: token)
        let stamp = FinitePublicationStamp(lifetime: lifetime, token: token)
        let deadline = DispatchTime.now() + 2
        let unaligned: FiniteReplayPreparation.Parcel? = await withCheckedContinuation { continuation in
            if !worker.prepare(verified: verified, rate: 44_100, boundary: 1,
                               stamp: stamp, epoch: 7, deadline: deadline,
                               observe: Self.workerObserver("unaligned"), completion: { continuation.resume(returning: $0) }) {
                continuation.resume(returning: nil)
            }
        }
        XCTAssertNil(unaligned)
        let secondDeadline = DispatchTime.now() + 2
        let parcel: FiniteReplayPreparation.Parcel? = await withCheckedContinuation { continuation in
            if !worker.prepare(verified: verified, rate: 44_100, boundary: 4096,
                               stamp: stamp, epoch: 7, deadline: secondDeadline,
                               observe: Self.workerObserver("retired-prepare"), completion: { continuation.resume(returning: $0) }) {
                continuation.resume(returning: nil)
            }
        }
        let prepared = try XCTUnwrap(parcel)
        lifetime.invalidate()
        XCTAssertNil(prepared.take(stamp: stamp, epoch: 7, expectedBoundary: 4096,
                                   expectedRate: 44_100, deadline: secondDeadline))
        XCTAssertFalse(worker.prepare(verified: verified, rate: 44_100, boundary: 4096,
                                      stamp: stamp, epoch: 7, deadline: secondDeadline, observe: Self.workerObserver("retired-admission")) { _ in })
        XCTAssertTrue(MockURLProtocol.observedOffsets().isEmpty)
        print("G22_WORKER_REJECT unaligned=true retired=true requests=0")
    }

    func testIntegratedWorkerParcelRejectsForeignIdentityAndEpoch() async throws {
        let original = makeRecoveryFLAC(rate: 44_100, blocks: 4)
        let url = try XCTUnwrap(URL(string: "https://mock.local/g22-parcel-identity.flac"))
        MockURLProtocol.supportsRange = true
        MockURLProtocol.payload = original
        let token = FiniteReadCancellation(boundedReceiveEnabled: true)
        let lifetime = FiniteSuccessorLifetime(initial: token)
        let stamp = FinitePublicationStamp(lifetime: lifetime, token: token)
        let verified = FiniteSourceIdentity.observeIdentity(
            url: url, configuration: makeConfiguration(), cancellation: token,
            expectedLength: original.count, expectedDigest: Data(SHA256.hash(data: original)))
        XCTAssertEqual(verified.verdict, .match)
        MockURLProtocol.resetFailures()
        let worker = FiniteReplayPreparation()
        let otherToken = FiniteReadCancellation()
        let otherLifetime = FiniteSuccessorLifetime(initial: otherToken)
        let otherStamp = FinitePublicationStamp(lifetime: otherLifetime, token: otherToken)
        let aliasLifetime = FiniteSuccessorLifetime(initial: token)
        let aliasStamp = FinitePublicationStamp(lifetime: aliasLifetime, token: token)
        let mismatches: [(FinitePublicationStamp, UInt64)] = [(otherStamp, 7), (aliasStamp, 7), (stamp, 8)]
        for (index, mismatch) in mismatches.enumerated() {
            let (consumer, epoch) = mismatch
            let deadline = DispatchTime.now() + 2
            let parcel: FiniteReplayPreparation.Parcel? = await withCheckedContinuation { continuation in
                if !worker.prepare(verified: verified, rate: 44_100, boundary: 4096,
                                   stamp: stamp, epoch: 7, deadline: deadline,
                                   observe: Self.workerObserver("mismatch-\(index)"), completion: { continuation.resume(returning: $0) }) {
                    continuation.resume(returning: nil)
                }
            }
            let prepared = try XCTUnwrap(parcel)
            XCTAssertTrue(consumer.isCurrent)
            XCTAssertNil(prepared.take(stamp: consumer, epoch: epoch, expectedBoundary: 4096,
                                       expectedRate: 44_100, deadline: deadline))
            XCTAssertNil(prepared.take(stamp: stamp, epoch: 7, expectedBoundary: 4096,
                                       expectedRate: 44_100, deadline: deadline))
        }
        let successor = try XCTUnwrap(lifetime.reserve())
        let successorStamp = FinitePublicationStamp(lifetime: lifetime, token: successor)
        XCTAssertFalse(worker.prepare(verified: verified, rate: 44_100, boundary: 4096,
                                      stamp: successorStamp, epoch: 7, deadline: .now() + 2, observe: Self.workerObserver("pending")) { _ in })
        let deadline = DispatchTime.now() + 2
        let parcel: FiniteReplayPreparation.Parcel? = await withCheckedContinuation { continuation in
            if !worker.prepare(verified: verified, rate: 44_100, boundary: 4096,
                               stamp: stamp, epoch: 7, deadline: deadline,
                               observe: Self.workerObserver("successor"), completion: { continuation.resume(returning: $0) }) {
                continuation.resume(returning: nil)
            }
        }
        let prepared = try XCTUnwrap(parcel)
        XCTAssertTrue(lifetime.promote(successor))
        XCTAssertTrue(successorStamp.isCurrent)
        XCTAssertNil(prepared.take(stamp: successorStamp, epoch: 7, expectedBoundary: 4096,
                                   expectedRate: 44_100, deadline: deadline))
        XCTAssertTrue(MockURLProtocol.observedOffsets().isEmpty)
        print("G22_PARCEL_IDENTITY foreign=true alias=true epoch=true pending=true successor=true consumed=true requests=0")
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

// Dedicated protocol for token tests. Late URLSession activity cannot affect
// the ordinary HTTP fixture's counters or consume the blocked-range gate.
private final class CancellationURLProtocol: URLProtocol {
    private static let gateLock = NSLock()
    nonisolated(unsafe) private static var gate: CancellationReadGate?
    nonisolated(unsafe) private static var expectedURL: URL?

    static func install(_ value: CancellationReadGate, expectedURL: URL? = nil) {
        gateLock.lock()
        gate = value
        self.expectedURL = expectedURL
        gateLock.unlock()
    }

    static func remove(_ value: CancellationReadGate) {
        gateLock.lock()
        if gate === value { gate = nil; expectedURL = nil }
        gateLock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "cancel.local"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let path = request.url?.path
        guard path == "/blocked" || path == "/prefetch" else { return }
        if path == "/prefetch", request.value(forHTTPHeaderField: "Range")?.hasPrefix("bytes=0-") == true,
           let url = request.url {
            let window = 1 << 20
            let response = HTTPURLResponse(url: url, statusCode: 206, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Range": "bytes 0-1048575/2097152"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(repeating: 0x11, count: window))
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        Self.gateLock.lock()
        let current = Self.expectedURL == nil || Self.expectedURL == request.url ? Self.gate : nil
        Self.gateLock.unlock()
        current?.requestStarted()
        // Intentionally withhold the response. No delayed delivery touches
        // XCTest or another test's shared fixture.
    }

    override func stopLoading() {}
}

private final class CancellationWakeControl: @unchecked Sendable {
    private let lock = NSLock()
    private let waiter = DispatchSemaphore(value: 0)
    private let stickyWake: B06SpeculativeWake?
    init(sticky: Bool = false) { stickyWake = sticky ? B06SpeculativeWake() : nil }
    private var beforeWait: UInt64?
    private var observation: (beforeWait: UInt64, returned: UInt64, signalled: Bool)?

    func run() {
        let entered = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        beforeWait = entered
        lock.unlock()
        let deadline = DispatchTime.now() + 15
        let signalled = (stickyWake?.wait(timeout: deadline, cancelled: { false }) ?? waiter.wait(timeout: deadline)) == .success
        let returned = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        observation = (entered, returned, signalled)
        lock.unlock()
    }

    func signal() {
        if let stickyWake { stickyWake.signal() } else { waiter.signal() }
    }

    func isReady() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return beforeWait != nil
    }

    func result() -> (beforeWait: UInt64, returned: UInt64, signalled: Bool)? {
        lock.lock()
        defer { lock.unlock() }
        return observation
    }
}

private final class CancellationReadGate: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var observation: (count: Int, bytes: [UInt8], error: Bool, returned: UInt64)?
    private var phases: [(String, UInt64)] = []

    func trace(_ phase: String, ns: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        lock.lock()
        phases.append((phase, ns))
        lock.unlock()
    }

    func traceReport() -> String {
        lock.lock()
        let snapshot = phases.sorted { $0.1 < $1.1 }
        lock.unlock()
        return snapshot.map { "\($0.0)=\($0.1)" }.joined(separator: " ")
    }

    func requestStarted() {
        trace("protocol.started")
        lock.lock()
        count += 1
        lock.unlock()
    }

    func requests() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func record(count: Int, bytes: [UInt8], error: Bool, returned: UInt64) {
        lock.lock()
        observation = (count, bytes, error, returned)
        lock.unlock()
    }

    func result() -> (count: Int, bytes: [UInt8], error: Bool, returned: UInt64)? {
        lock.lock()
        defer { lock.unlock() }
        return observation
    }
}

// Laboratory-only single-owner admission model. No real renderer, PCM,
// token replacement, callbacks or I/O. Acknowledgement here means only that
// the synthetic owner reported cleanup after completing its admitted work.
private final class FiniteRetirementModel: @unchecked Sendable {
    private let lock = NSLock()
    private var retired = false
    private var inFlight: UInt64?
    private var sequence: UInt64 = 0
    private var acknowledged = false

    func admit() -> UInt64? {
        lock.lock()
        defer { lock.unlock() }
        guard !retired, inFlight == nil else { return nil }
        sequence += 1
        inFlight = sequence
        return sequence
    }

    func requestRetirement() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !retired else { return false }
        retired = true
        return true
    }

    func finish(_ ticket: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard inFlight == ticket else { return false }
        inFlight = nil
        return true
    }

    func ownerDidFlush() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard retired, inFlight == nil, !acknowledged else { return false }
        acknowledged = true
        return true
    }

    var isAcknowledged: Bool {
        lock.lock()
        defer { lock.unlock() }
        return acknowledged
    }
}

// Bounded test-only capture of the actual enqueued PCM, not of speaker
// output. No audio bytes are logged. All shared state is lock-protected.
private final class FiniteAcceptanceCapture: @unchecked Sendable {
    private let lock = NSLock()
    private let oldEpoch: UInt64
    private let newEpoch: UInt64
    private var pcm = Data()
    private var frames = 0
    private var oldFrames = 0
    private var retired = false
    private var stale = 0
    private var invalid = false

    init(oldEpoch: UInt64, newEpoch: UInt64) {
        self.oldEpoch = oldEpoch
        self.newEpoch = newEpoch
    }

    static func bytes(_ buffer: CMSampleBuffer) -> Data? {
        guard let block = CMSampleBufferGetDataBuffer(buffer) else { return nil }
        let length = CMBlockBufferGetDataLength(block)
        guard length > 0, length <= 8 << 20 else { return nil }
        var data = Data(count: length)
        let status = data.withUnsafeMutableBytes {
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!)
        }
        return status == 0 ? data : nil
    }

    func record(_ buffer: CMSampleBuffer, epoch: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        if epoch == oldEpoch {
            oldFrames += CMSampleBufferGetNumSamples(buffer)
            if retired { stale += 1 }
        } else if epoch == newEpoch {
            guard let bytes = Self.bytes(buffer), bytes.count <= (8 << 20) - pcm.count else {
                invalid = true; return
            }
            frames += CMSampleBufferGetNumSamples(buffer)
            pcm.append(bytes)
        } else {
            invalid = true
        }
    }

    func markRetired() {
        lock.lock()
        retired = true
        lock.unlock()
    }

    func snapshot() -> (pcm: Data, frames: Int, oldFrames: Int, retired: Bool, stale: Int, invalid: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (pcm, frames, oldFrames, retired, stale, invalid)
    }
}

private final class DiagnosticEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [String] = []
    private var claimed = false

    func claimOnce() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !claimed else { return false }
        claimed = true
        return true
    }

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
    nonisolated(unsafe) static var rejectOvershoot = false
    private static let failureLock = NSLock()
    nonisolated(unsafe) private static var failureOffset: Int?
    nonisolated(unsafe) private static var failuresRemaining = 0
    nonisolated(unsafe) private static var failureStatus: Int?
    nonisolated(unsafe) private static var requestOffsets: [Int] = []
    nonisolated(unsafe) private static var requestEnds: [(Int, Int)] = []
    nonisolated(unsafe) private static var scopedPayloads: [URL: Data] = [:]

    static func setScopedPayload(_ payload: Data, for url: URL) {
        failureLock.lock()
        scopedPayloads[url] = payload
        failureLock.unlock()
    }

    static func removeScopedPayload(for url: URL) {
        failureLock.lock()
        scopedPayloads.removeValue(forKey: url)
        failureLock.unlock()
    }

    static func resetFailures() {
        failureLock.lock()
        failureOffset = nil
        failuresRemaining = 0
        failureStatus = nil
        requestOffsets = []
        requestEnds = []
        rejectOvershoot = false
        failureLock.unlock()
    }

    static func configureFailure(offset: Int, remaining: Int, status: Int?) {
        failureLock.lock()
        failureOffset = offset
        failuresRemaining = remaining
        failureStatus = status
        failureLock.unlock()
    }

    static func observedOffsets() -> [Int] {
        failureLock.lock()
        defer { failureLock.unlock() }
        return requestOffsets
    }

    static func requests(at offset: Int) -> Int {
        failureLock.lock()
        defer { failureLock.unlock() }
        return requestOffsets.filter { $0 == offset }.count
    }

    static func ends(at offset: Int) -> [Int] {
        failureLock.lock()
        defer { failureLock.unlock() }
        return requestEnds.filter { $0.0 == offset }.map { $0.1 }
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

        Self.failureLock.lock()
        let full = Self.scopedPayloads[url] ?? Self.payload
        Self.failureLock.unlock()
        let requestedOffset = request.value(forHTTPHeaderField: "Range")
            .flatMap { Self.parseRange($0, total: full.count) }?
            .lowerBound ?? 0
        let rawEnd = request.value(forHTTPHeaderField: "Range")?.split(separator: "-").last.flatMap { Int($0) } ?? -1
        Self.failureLock.lock()
        Self.requestOffsets.append(requestedOffset)
        Self.requestEnds.append((requestedOffset, rawEnd))
        let shouldFail = Self.failureOffset == requestedOffset
            && Self.failuresRemaining > 0
        if shouldFail { Self.failuresRemaining -= 1 }
        let injectedStatus = Self.failureStatus
        Self.failureLock.unlock()

        if Self.rejectOvershoot && rawEnd >= full.count {
            let response = HTTPURLResponse(url: url, statusCode: 400, httpVersion: "HTTP/1.1", headerFields: [:])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        if shouldFail {
            if let injectedStatus {
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: injectedStatus,
                    httpVersion: "HTTP/1.1",
                    headerFields: [:]
                )!
                client?.urlProtocol(
                    self,
                    didReceive: response,
                    cacheStoragePolicy: .notAllowed
                )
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
