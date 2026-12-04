import AetherLibavformat
import CoreMedia
import CryptoKit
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

    // Decoder-level oracle: reopen from zero and discard the decoded prefix.
    // No seek (which applies a de-click ramp), no host recovery policy.
    func testFieldHTTP400DecoderReopenMatchesSequentialPCM() throws {
        let rate = 48_000
        let frames = 40 * rate
        let boundary = 6 << 20
        let wav = makeWAV(sampleRate: rate, seconds: 40, variableSignal: true)
        let url = try XCTUnwrap(URL(string: "https://mock.local/field-pcm.wav"))
        MockURLProtocol.supportsRange = true
        MockURLProtocol.payload = wav
        defer { MockURLProtocol.resetFailures() }

        let reference = try decodeFieldPCM(url: url)
        XCTAssertTrue(reference.eof)
        XCTAssertNil(reference.error)
        XCTAssertEqual(reference.pcm.count, frames * 2 * 4)

        MockURLProtocol.resetFailures()
        let failed = try decodeFieldPCM(url: url, failAtOrAfter: boundary)
        let rejected = MockURLProtocol.rejectedOffsets()
        print("G0_HTTP400_PCM failureOffset=\(rejected.first ?? -1) rejectionCount=\(rejected.count) prefixFrames=\(failed.pcm.count / 8) error=\(failed.error.map { String($0) } ?? "nil") eof=\(failed.eof)")
        XCTAssertEqual(rejected.count, 1)
        XCTAssertGreaterThanOrEqual(rejected.first ?? -1, boundary)
        XCTAssertEqual(failed.error, -5, "A rejected range must not become clean EOF")
        XCTAssertFalse(failed.eof)
        XCTAssertGreaterThan(failed.pcm.count, 0)
        XCTAssertLessThan(failed.pcm.count, reference.pcm.count)
        XCTAssertTrue(reference.pcm.prefix(failed.pcm.count).elementsEqual(failed.pcm))

        MockURLProtocol.resetFailures()
        let fresh = try decodeFieldPCM(url: url)
        XCTAssertTrue(fresh.eof)
        XCTAssertNil(fresh.error)
        XCTAssertEqual(fresh.pcm.count, reference.pcm.count)
        XCTAssertTrue(fresh.pcm.elementsEqual(reference.pcm))
        guard failed.pcm.count > 0, failed.pcm.count < reference.pcm.count,
              failed.pcm.count < fresh.pcm.count else {
            XCTFail("Cannot establish a nonempty recovery boundary")
            return
        }
        let recoveredTail = fresh.pcm.dropFirst(failed.pcm.count)
        XCTAssertTrue(recoveredTail.elementsEqual(reference.pcm.dropFirst(failed.pcm.count)))
        var stitched = failed.pcm
        stitched.append(contentsOf: recoveredTail)
        XCTAssertTrue(stitched.elementsEqual(reference.pcm), "No omitted or duplicated PCM")

        // Same URL and size, identical prefix, one changed late sample.
        // Known fixture bytes are a negative control, not a deployable validator.
        var changed = wav
        changed[changed.count - 4] ^= 1
        XCTAssertEqual(changed.count, wav.count)
        MockURLProtocol.resetFailures()
        MockURLProtocol.payload = changed
        let different = try decodeFieldPCM(url: url)
        XCTAssertTrue(different.eof)
        XCTAssertNil(different.error)
        XCTAssertEqual(different.pcm.count, reference.pcm.count)
        XCTAssertTrue(different.pcm.prefix(failed.pcm.count).elementsEqual(failed.pcm))
        XCTAssertFalse(different.pcm.elementsEqual(reference.pcm))
        XCTAssertFalse(different.pcm.dropFirst(failed.pcm.count).elementsEqual(recoveredTail))
        print("G0_HTTP400_PCM referenceFrames=\(reference.pcm.count / 8) recoveredFrames=\(recoveredTail.count / 8) changedSourceControl=1")
    }

    // Test-only conservative byte-identity oracle. The expected digest is
    // computed from a trusted synthetic/local fixture, never from the candidate
    // itself. It does not authorize subsequent requests to a mutable URL.
    private enum IdentityVerdict: String {
        case match, mismatch, missingDigest, sizeMismatch, overBudget, readFailure
    }

    private struct IdentityObservation {
        let verdict: IdentityVerdict
        let bytes: Int
        let snapshot: Data?

        init(verdict: IdentityVerdict, bytes: Int, snapshot: Data? = nil) {
            self.verdict = verdict
            self.bytes = bytes
            self.snapshot = snapshot
        }
    }

    private func observeIdentity(
        url: URL, expectedLength: Int, expectedDigest: Data?,
        byteBudget: Int = 16 << 20, captureSnapshot: Bool = false
    ) -> IdentityObservation {
        guard let expectedDigest, expectedDigest.count == 32 else {
            return .init(verdict: .missingDigest, bytes: 0)
        }
        guard expectedLength > 0, expectedLength <= byteBudget else {
            return .init(verdict: .overBudget, bytes: 0)
        }
        let stream = HTTPStream(url: url, headers: [:], configuration: makeConfiguration())
        let size = stream.seek(offset: 0, whence: 0x10000)
        guard !stream.hasError else { return .init(verdict: .readFailure, bytes: 0) }
        guard size == Int64(expectedLength) else {
            return .init(verdict: .sizeMismatch, bytes: 0)
        }
        var hash = SHA256()
        var snapshot = Data()
        if captureSnapshot { snapshot.reserveCapacity(expectedLength) }
        var bytes = [UInt8](repeating: 0, count: 1 << 20)
        var received = 0
        while received < expectedLength {
            let requested = min(bytes.count, expectedLength - received)
            let n = bytes.withUnsafeMutableBufferPointer {
                stream.read(into: $0.baseAddress!, count: requested)
            }
            guard n > 0, n <= requested, !stream.hasError else {
                return .init(verdict: .readFailure, bytes: received)
            }
            let chunk = Data(bytes.prefix(n))
            hash.update(data: chunk)
            if captureSnapshot { snapshot.append(chunk) }
            received += n
        }
        let end = bytes.withUnsafeMutableBufferPointer {
            stream.read(into: $0.baseAddress!, count: 1)
        }
        guard end == 0, !stream.hasError else {
            return .init(verdict: .readFailure, bytes: received)
        }
        let match = Data(hash.finalize()) == expectedDigest
        return .init(verdict: match ? .match : .mismatch, bytes: received,
                     snapshot: match && captureSnapshot ? snapshot : nil)
    }

    private func assertIdentity(
        _ name: String, original: Data, candidate: Data,
        verdict: IdentityVerdict, expectedBytes: Int, expectedRequests: Int,
        failureOffset: Int? = nil, hasDigest: Bool = true,
        byteBudget: Int = 16 << 20
    ) throws {
        let window = 1 << 20
        let originalURL = try XCTUnwrap(URL(string: "https://mock.local/original"))
        let freshURL = try XCTUnwrap(URL(string: "https://mock.local/renewed"))
        XCTAssertNotEqual(originalURL, freshURL)
        MockURLProtocol.resetFailures()
        defer { MockURLProtocol.resetFailures() }
        MockURLProtocol.supportsRange = true
        // The trusted source is independently read through HTTPStream.
        // This asserts that the reference fixture is the original bytes.
        MockURLProtocol.payload = original
        do {
            let stream = HTTPStream(url: originalURL, headers: [:], configuration: makeConfiguration())
            var prefix = [UInt8](repeating: 0, count: min(window, original.count))
            let count = prefix.withUnsafeMutableBufferPointer {
                stream.read(into: $0.baseAddress!, count: $0.count)
            }
            XCTAssertEqual(count, prefix.count)
            XCTAssertTrue(Data(prefix).elementsEqual(original.prefix(prefix.count)))
            XCTAssertEqual(stream.seek(offset: 0, whence: 0x10000), Int64(original.count))
        }
        MockURLProtocol.resetFailures()
        MockURLProtocol.payload = candidate
        if let failureOffset {
            MockURLProtocol.configureFailure(
                offset: failureOffset, remaining: 5, status: 400,
                body: Data(repeating: 0xee, count: 2250)
            )
        }
        let start = DispatchTime.now().uptimeNanoseconds
        let result = observeIdentity(
            url: freshURL, expectedLength: original.count,
            expectedDigest: hasDigest ? Data(SHA256.hash(data: original)) : nil,
            byteBudget: byteBudget
        )
        let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        let offsets = MockURLProtocol.observedOffsets()
        XCTAssertEqual(result.verdict, verdict)
        XCTAssertEqual(result.bytes, expectedBytes)
        XCTAssertEqual(offsets.count, expectedRequests)
        XCTAssertEqual(offsets, (0..<expectedRequests).map { $0 * window })
        XCTAssertEqual(MockURLProtocol.rejectedOffsets(), failureOffset.map { [$0] } ?? [])
        print("G0_FINITE_IDENTITY case=\(name) verdict=\(result.verdict.rawValue) originalBytes=\(original.count) candidateBytes=\(candidate.count) verifiedBytes=\(result.bytes) requests=\(offsets.count) rejections=\(MockURLProtocol.rejectedOffsets().count) ms=\(ms)")
    }

    private func identityFLAC() throws -> Data {
        let fixture = try XCTUnwrap(Bundle.module.url(
            forResource: "tone", withExtension: "flac", subdirectory: "Fixtures"
        ))
        return try Data(contentsOf: fixture)
    }

    func testG0FiniteIdentityFLACAcrossURLs() throws {
        let original = try identityFLAC()
        try assertIdentity("flac.match", original: original, candidate: original,
                           verdict: .match, expectedBytes: original.count, expectedRequests: 1)
    }

    func testG0FiniteIdentityFLACChangedTail() throws {
        let original = try identityFLAC()
        var changed = original
        changed[changed.count - 1] ^= 1
        XCTAssertEqual(changed.count, original.count)
        XCTAssertTrue(changed.dropLast().elementsEqual(original.dropLast()))
        try assertIdentity("flac.tail", original: original, candidate: changed,
                           verdict: .mismatch, expectedBytes: original.count, expectedRequests: 1)
    }

    func testG0FiniteIdentityLargeWAVAcrossURLs() throws {
        let original = makeWAV(sampleRate: 48_000, seconds: 70, variableSignal: true)
        XCTAssertGreaterThan(original.count, 13_190_336)
        try assertIdentity("wav.match", original: original, candidate: original,
                           verdict: .match, expectedBytes: original.count,
                           expectedRequests: (original.count + (1 << 20) - 1) / (1 << 20))
    }

    func testG0FiniteIdentityLargeWAVChangedLateSample() throws {
        let original = makeWAV(sampleRate: 48_000, seconds: 70, variableSignal: true)
        var changed = original
        changed[changed.count - 4] ^= 1
        XCTAssertEqual(changed.count, original.count)
        XCTAssertTrue(changed.prefix(13_190_336).elementsEqual(original.prefix(13_190_336)))
        try assertIdentity("wav.tail", original: original, candidate: changed,
                           verdict: .mismatch, expectedBytes: original.count,
                           expectedRequests: (original.count + (1 << 20) - 1) / (1 << 20))
    }

    func testG0FiniteIdentityRejectedCandidateAtTenMiB() throws {
        let original = makeWAV(sampleRate: 48_000, seconds: 70, variableSignal: true)
        let boundary = 10 << 20
        try assertIdentity("wav.http400", original: original, candidate: original,
                           verdict: .readFailure, expectedBytes: boundary,
                           expectedRequests: 11, failureOffset: boundary)
    }

    func testG0FiniteIdentitySizeMismatch() throws {
        let original = try identityFLAC()
        let changed = Data(original.dropLast())
        try assertIdentity("flac.size", original: original, candidate: changed,
                           verdict: .sizeMismatch, expectedBytes: 0, expectedRequests: 1)
    }

    func testG0FiniteIdentityMissingTrustedDigestAbstains() throws {
        let original = try identityFLAC()
        try assertIdentity("flac.noDigest", original: original, candidate: original,
                           verdict: .missingDigest, expectedBytes: 0, expectedRequests: 0,
                           hasDigest: false)
    }

    func testG0FiniteIdentityByteBudgetAbstains() throws {
        let original = try identityFLAC()
        try assertIdentity("flac.budget", original: original, candidate: original,
                           verdict: .overBudget, expectedBytes: 0, expectedRequests: 0,
                           byteBudget: original.count - 1)
    }

    // Experimental handoff only: the candidate is hashed while collecting the
    // same bytes. A successful immutable Data value is materialized in a
    // unique test-owned directory. The decoder reads the local file, not the
    // mutable remote URL. This models remote mutation, not hostile local writes.
    private func withVerifiedLocalFile<T>(
        _ observation: IdentityObservation, ext: String,
        _ body: (URL) throws -> T
    ) throws -> T {
        XCTAssertEqual(observation.verdict, .match)
        let bytes = try XCTUnwrap(observation.snapshot)
        XCTAssertEqual(bytes.count, observation.bytes)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("g0-verified-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("snapshot").appendingPathExtension(ext)
        try bytes.write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: file.path)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        return try body(file)
    }

    private struct HandoffPCM {
        let bytes: Data
        let frames: Int
        let rate: Int
        let channels: Int
    }

    private func decodeHandoffPCM(_ url: URL, prefetch: Bool = false) throws -> HandoffPCM {
        let source = try OpenedSource.open(url: url, sessionConfiguration: makeConfiguration(),
                                           g0EnablePrefetch: prefetch)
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

    func testG0VerifiedHandoffWAVSurvivesRemoteMutation() throws {
        let original = makeWAV(sampleRate: 48_000, seconds: 12, variableSignal: true)
        let url = try XCTUnwrap(URL(string: "https://mock.local/renewed.wav"))
        MockURLProtocol.supportsRange = true
        MockURLProtocol.payload = original
        defer { MockURLProtocol.resetFailures() }
        let reference = try decodeHandoffPCM(url)
        XCTAssertEqual(reference.frames, 576_000)
        XCTAssertEqual(reference.rate, 48_000)
        XCTAssertEqual(reference.channels, 2)
        MockURLProtocol.resetFailures()
        let start = DispatchTime.now().uptimeNanoseconds
        let result = observeIdentity(url: url, expectedLength: original.count,
                                     expectedDigest: Data(SHA256.hash(data: original)),
                                     captureSnapshot: true)
        let verifyMs = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        let verifiedRequests = MockURLProtocol.observedOffsets()
        XCTAssertEqual(verifiedRequests, [0, 1 << 20, 2 << 20])
        XCTAssertEqual(result.snapshot, original)

        // Deterministic TOCTOU control: same URL and length, changed late PCM.
        var changed = original
        changed[changed.count - 4] ^= 1
        MockURLProtocol.payload = changed
        MockURLProtocol.resetFailures()
        let decodeStart = DispatchTime.now().uptimeNanoseconds
        var localFile: URL?
        let recovered = try withVerifiedLocalFile(result, ext: "wav") { file in
            localFile = file
            return try decodeHandoffPCM(file)
        }
        let handoffMs = Double(DispatchTime.now().uptimeNanoseconds - decodeStart) / 1_000_000
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(localFile).path))
        XCTAssertTrue(MockURLProtocol.observedOffsets().isEmpty)
        XCTAssertEqual(recovered.frames, reference.frames)
        XCTAssertEqual(recovered.rate, reference.rate)
        XCTAssertEqual(recovered.channels, reference.channels)
        XCTAssertEqual(recovered.bytes, reference.bytes)
        let unsafe = try decodeHandoffPCM(url)
        XCTAssertEqual(unsafe.frames, reference.frames)
        XCTAssertNotEqual(unsafe.bytes, reference.bytes)
        XCTAssertFalse(MockURLProtocol.observedOffsets().isEmpty)
        print("G0_VERIFIED_HANDOFF case=wav.mutation bytes=\(result.bytes) verifiedRequests=\(verifiedRequests.count) handoffRequests=0 frames=\(recovered.frames) rate=\(recovered.rate) channels=\(recovered.channels) pcmExact=1 unsafeDifferent=1 cleanup=1 verifyMs=\(verifyMs) handoffMs=\(handoffMs)")
    }

    func testG0VerifiedHandoffFLACSurvivesRemoteRejection() throws {
        let original = try identityFLAC()
        let url = try XCTUnwrap(URL(string: "https://mock.local/renewed.flac"))
        MockURLProtocol.supportsRange = true
        MockURLProtocol.payload = original
        defer { MockURLProtocol.resetFailures() }
        let reference = try decodeHandoffPCM(url)
        MockURLProtocol.resetFailures()
        let start = DispatchTime.now().uptimeNanoseconds
        let result = observeIdentity(url: url, expectedLength: original.count,
                                     expectedDigest: Data(SHA256.hash(data: original)),
                                     captureSnapshot: true)
        let verifyMs = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        XCTAssertEqual(MockURLProtocol.observedOffsets(), [0])
        XCTAssertEqual(result.snapshot, original)
        MockURLProtocol.resetFailures()
        MockURLProtocol.configureFailure(offset: 0, remaining: 5, status: 400,
                                          body: Data(repeating: 0xee, count: 2250))
        var localFile: URL?
        let decodeStart = DispatchTime.now().uptimeNanoseconds
        let recovered = try withVerifiedLocalFile(result, ext: "flac") { file in
            localFile = file
            return try decodeHandoffPCM(file)
        }
        let handoffMs = Double(DispatchTime.now().uptimeNanoseconds - decodeStart) / 1_000_000
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(localFile).path))
        XCTAssertTrue(MockURLProtocol.observedOffsets().isEmpty)
        XCTAssertEqual(recovered.frames, reference.frames)
        XCTAssertEqual(recovered.rate, reference.rate)
        XCTAssertEqual(recovered.channels, reference.channels)
        XCTAssertEqual(recovered.bytes, reference.bytes)
        let unsafe = observeIdentity(url: url, expectedLength: original.count,
                                     expectedDigest: Data(SHA256.hash(data: original)),
                                     captureSnapshot: true)
        XCTAssertEqual(unsafe.verdict, .readFailure)
        XCTAssertNil(unsafe.snapshot)
        XCTAssertEqual(MockURLProtocol.rejectedOffsets(), [0])
        XCTAssertEqual(MockURLProtocol.observedOffsets(), [0])
        print("G0_VERIFIED_HANDOFF case=flac.rejection bytes=\(result.bytes) verifiedRequests=1 handoffRequests=0 frames=\(recovered.frames) rate=\(recovered.rate) channels=\(recovered.channels) pcmExact=1 unsafeRejected=1 cleanup=1 verifyMs=\(verifyMs) handoffMs=\(handoffMs)")
    }

    private func assertNoHandoff(_ name: String, original: Data, candidate: Data,
                                 verdict: IdentityVerdict, expectedBytes: Int,
                                 expectedRequests: Int, failureOffset: Int? = nil,
                                 hasDigest: Bool = true, byteBudget: Int = 16 << 20) throws {
        MockURLProtocol.resetFailures()
        defer { MockURLProtocol.resetFailures() }
        MockURLProtocol.supportsRange = true
        MockURLProtocol.payload = candidate
        if let failureOffset {
            MockURLProtocol.configureFailure(offset: failureOffset, remaining: 5, status: 400,
                                              body: Data(repeating: 0xee, count: 2250))
        }
        let url = try XCTUnwrap(URL(string: "https://mock.local/rejected"))
        let result = observeIdentity(url: url, expectedLength: original.count,
                                     expectedDigest: hasDigest ? Data(SHA256.hash(data: original)) : nil,
                                     byteBudget: byteBudget, captureSnapshot: true)
        XCTAssertEqual(result.verdict, verdict)
        XCTAssertEqual(result.bytes, expectedBytes)
        XCTAssertNil(result.snapshot, "A rejected or incomplete read cannot publish a snapshot")
        XCTAssertEqual(MockURLProtocol.observedOffsets(), (0..<expectedRequests).map { $0 << 20 })
        XCTAssertEqual(MockURLProtocol.rejectedOffsets(), failureOffset.map { [$0] } ?? [])
        print("G0_VERIFIED_HANDOFF case=\(name) verdict=\(result.verdict.rawValue) bytes=\(result.bytes) requests=\(expectedRequests) snapshotPublished=0")
    }

    func testG0VerifiedHandoffRejectsChangedFLAC() throws {
        let original = try identityFLAC()
        var changed = original
        changed[changed.count - 1] ^= 1
        try assertNoHandoff("flac.changed", original: original, candidate: changed,
                            verdict: .mismatch, expectedBytes: original.count, expectedRequests: 1)
    }

    func testG0VerifiedHandoffRejectsPartialWAV() throws {
        let original = makeWAV(sampleRate: 48_000, seconds: 12, variableSignal: true)
        try assertNoHandoff("wav.partial", original: original, candidate: original,
                            verdict: .readFailure, expectedBytes: 1 << 20, expectedRequests: 2,
                            failureOffset: 1 << 20)
    }

    func testG0VerifiedHandoffRejectsSizeMismatch() throws {
        let original = try identityFLAC()
        try assertNoHandoff("flac.size", original: original, candidate: Data(original.dropLast()),
                            verdict: .sizeMismatch, expectedBytes: 0, expectedRequests: 1)
    }

    func testG0VerifiedHandoffWithoutDigestAbstains() throws {
        let original = try identityFLAC()
        try assertNoHandoff("flac.noDigest", original: original, candidate: original,
                            verdict: .missingDigest, expectedBytes: 0, expectedRequests: 0,
                            hasDigest: false)
    }

    func testG0VerifiedHandoffOverBudgetAbstains() throws {
        let original = try identityFLAC()
        try assertNoHandoff("flac.budget", original: original, candidate: original,
                            verdict: .overBudget, expectedBytes: 0, expectedRequests: 0,
                            byteBudget: original.count - 1)
    }

    // Deterministic valid FLAC with verbatim stereo subframes, fixed 4096
    // sample blocks, header CRC8 and frame CRC16. STREAMINFO MD5 absent
    // (zero is permitted); independently known SHA256 binds recovery.
    // This intentionally tests lossless framing, not predictive compression.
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

    func testG0FiniteFLACMidstream44100() throws {
        try runG0FiniteFLACMidstream(rate: 44_100, boundary: 10 << 20)
    }

    func testG0FiniteFLACMidstream48000() throws {
        try runG0FiniteFLACMidstream(rate: 48_000, boundary: 12 << 20)
    }

    private func runG0FiniteFLACMidstream(rate: Int, boundary: Int) throws {
        let original = makeRecoveryFLAC(rate: rate)
        let frames = 832 * 4096
        XCTAssertEqual(original.count, 13_640_554)
        let originalURL = try XCTUnwrap(URL(string: "https://mock.local/interrupted.flac"))
        let freshURL = try XCTUnwrap(URL(string: "https://mock.local/renewed.flac"))
        let digest = Data(SHA256.hash(data: original))
        MockURLProtocol.supportsRange = true
        MockURLProtocol.payload = original
        defer { MockURLProtocol.resetFailures() }

        // Full sequential reference with actual FLAC decoding, not just bytes.
        let reference = try decodeHandoffPCM(originalURL)
        XCTAssertEqual(reference.frames, frames)
        XCTAssertEqual(reference.rate, rate)
        XCTAssertEqual(reference.channels, 2)
        XCTAssertEqual(reference.bytes.count, frames * 8)
        MockURLProtocol.resetFailures()

        // Arm the rejection only after the first PCM buffer was returned.
        let failed = try decodeFieldPCM(url: originalURL, failAtOrAfter: boundary,
                                       expectedRate: rate, armAfterFirstBuffer: true)
        let rejected = MockURLProtocol.rejectedOffsets()
        let prefixFrames = failed.pcm.count / 8
        print("G0_FLAC_MIDSTREAM case=prefix rate=\(rate) boundary=\(boundary) rejectedOffset=\(rejected.first ?? -1) rejectionCount=\(rejected.count) prefixFrames=\(prefixFrames) error=\(failed.error.map { String($0) } ?? "nil") eof=\(failed.eof)")
        XCTAssertEqual(rejected.count, 1)
        XCTAssertGreaterThanOrEqual(rejected.first ?? -1, boundary)
        XCTAssertEqual(failed.error, -5)
        XCTAssertFalse(failed.eof)
        XCTAssertGreaterThan(prefixFrames, 4096)
        XCTAssertLessThan(prefixFrames, frames)
        XCTAssertTrue(reference.bytes.prefix(failed.pcm.count).elementsEqual(failed.pcm))
        guard prefixFrames > 0, prefixFrames < frames,
              failed.pcm.count < reference.bytes.count else {
            XCTFail("No valid midstream boundary"); return
        }

        // New URL. Capture the exact bytes in the verification pass.
        MockURLProtocol.resetFailures()
        let verifyStart = DispatchTime.now().uptimeNanoseconds
        let verified = observeIdentity(url: freshURL, expectedLength: original.count,
                                       expectedDigest: digest, captureSnapshot: true)
        let verifyMs = Double(DispatchTime.now().uptimeNanoseconds - verifyStart) / 1_000_000
        XCTAssertEqual(verified.verdict, .match)
        XCTAssertEqual(verified.bytes, original.count)
        XCTAssertEqual(MockURLProtocol.observedOffsets(), (0..<14).map { $0 << 20 })
        XCTAssertTrue(try XCTUnwrap(verified.snapshot).elementsEqual(original))

        // Candidate endpoint is rejected after verification. Use only the
        // verified local copy. Reconstruct decoder state from frame zero;
        // discard decoded prefix in the oracle, not via a seek/ramp.
        MockURLProtocol.resetFailures()
        MockURLProtocol.configureFailure(offset: 0, remaining: 5, status: 400,
                                          body: Data(repeating: 0xee, count: 2250))
        let decodeStart = DispatchTime.now().uptimeNanoseconds
        var localFile: URL?
        let fresh = try withVerifiedLocalFile(verified, ext: "flac") { file in
            localFile = file
            return try decodeHandoffPCM(file)
        }
        let decodeMs = Double(DispatchTime.now().uptimeNanoseconds - decodeStart) / 1_000_000
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(localFile).path))
        XCTAssertTrue(MockURLProtocol.observedOffsets().isEmpty)
        XCTAssertEqual(fresh.rate, rate)
        XCTAssertEqual(fresh.channels, 2)
        XCTAssertEqual(fresh.frames, frames)
        XCTAssertTrue(fresh.bytes.elementsEqual(reference.bytes))
        let tail = fresh.bytes.dropFirst(failed.pcm.count)
        XCTAssertTrue(tail.elementsEqual(reference.bytes.dropFirst(failed.pcm.count)))
        var stitched = failed.pcm
        stitched.append(contentsOf: tail)
        XCTAssertTrue(stitched.elementsEqual(reference.bytes))
        XCTAssertEqual(stitched.count / 8, frames)
        print("G0_FLAC_MIDSTREAM case=recovered rate=\(rate) sourceBytes=\(original.count) referenceFrames=\(frames) prefixFrames=\(prefixFrames) tailFrames=\(tail.count / 8) pcmExact=1 verifiedRequests=14 handoffRequests=0 cleanup=1 verifyMs=\(verifyMs) decodeMs=\(decodeMs)")

        // A separately generated, valid FLAC with updated frame CRC and one
        // changed late sample is not the original, even with equal length.
        if rate == 48_000 {
            let changed = makeRecoveryFLAC(rate: rate, changed: true)
            XCTAssertEqual(changed.count, original.count)
            XCTAssertTrue(changed.prefix(13_190_336).elementsEqual(original.prefix(13_190_336)))
            try assertNoHandoff("flac.midstream.changed", original: original, candidate: changed,
                                verdict: .mismatch, expectedBytes: original.count, expectedRequests: 14)
            MockURLProtocol.payload = changed
            let changedPCM = try decodeHandoffPCM(freshURL)
            XCTAssertEqual(changedPCM.frames, frames)
            XCTAssertTrue(changedPCM.bytes.prefix(failed.pcm.count).elementsEqual(failed.pcm))
            XCTAssertFalse(changedPCM.bytes.elementsEqual(reference.bytes))
            print("G0_FLAC_MIDSTREAM case=changed rate=\(rate) frames=\(changedPCM.frames) samePrefix=1 pcmDifferent=1 snapshotPublished=0")
        }
    }

    // Renderer time is not a hardware acknowledgement. Preserve both bounds
    // of a fractional frame; abstain on invalid or out-of-range evidence.
    private struct G0ClockBounds {
        let lower: Int64
        let upper: Int64
        let enqueuedEnd: Int64
    }

    private func g0ClockBounds(clock: CMTime, start: CMTime, end: CMTime,
                               rate: Int32) -> G0ClockBounds? {
        guard rate > 0, clock.isNumeric, start.isNumeric, end.isNumeric,
              clock.epoch == start.epoch, end.epoch == start.epoch,
              CMTimeCompare(clock, start) >= 0, CMTimeCompare(clock, end) <= 0 else { return nil }
        let relative = CMTimeSubtract(clock, start)
        let relativeEnd = CMTimeSubtract(end, start)
        let lower = CMTimeConvertScale(relative, timescale: rate, method: .roundTowardZero)
        let upper = CMTimeConvertScale(relative, timescale: rate, method: .roundAwayFromZero)
        let limit = CMTimeConvertScale(relativeEnd, timescale: rate, method: .roundTowardZero)
        guard lower.isNumeric, upper.isNumeric, limit.isNumeric,
              CMTimeCompare(limit, relativeEnd) == 0,
              lower.value >= 0, upper.value >= lower.value,
              upper.value - lower.value <= 1, upper.value <= limit.value else { return nil }
        return .init(lower: lower.value, upper: upper.value, enqueuedEnd: limit.value)
    }

    func testG0FiniteClockFrontierRationalBounds() throws {
        var checked = 0
        for rate: Int32 in [44_100, 48_000, 96_000] {
            for origin: Int64 in [0, Int64(rate) * 137] {
                let start = CMTime(value: origin, timescale: rate)
                let end = CMTime(value: origin + 8192, timescale: rate)
                for frame: Int64 in [0, 1, 4095, 4096, 8191] {
                    for fraction: Int64 in 0...3 {
                        let clock = CMTime(value: (origin + frame) * 4 + fraction,
                                           timescale: rate * 4)
                        let bounds = try XCTUnwrap(g0ClockBounds(clock: clock, start: start,
                                                               end: end, rate: rate))
                        XCTAssertEqual(bounds.lower, frame)
                        XCTAssertEqual(bounds.upper, frame + (fraction == 0 ? 0 : 1))
                        XCTAssertEqual(bounds.enqueuedEnd, 8192)
                        checked += 1
                    }
                }
                let atEnd = try XCTUnwrap(g0ClockBounds(clock: end, start: start, end: end, rate: rate))
                XCTAssertEqual(atEnd.lower, 8192)
                XCTAssertEqual(atEnd.upper, 8192)
                checked += 1
                for clock in [CMTime.invalid, CMTime.indefinite,
                              CMTime(value: origin - 1, timescale: rate),
                              CMTime(value: origin + 8193, timescale: rate)] {
                    XCTAssertNil(g0ClockBounds(clock: clock, start: start, end: end, rate: rate))
                    checked += 1
                }
                XCTAssertNil(g0ClockBounds(clock: start, start: start,
                    end: CMTime(value: (origin + 8192) * 2 + 1, timescale: rate * 2), rate: rate))
                checked += 1
                XCTAssertNil(g0ClockBounds(clock: start, start: start, end: end, rate: 0))
                checked += 1
            }
        }
        print("G0_RENDER_FRONTIER case=rational checks=\(checked)")
    }

#if DEBUG
    @MainActor
    func testG0FiniteRendererFailureFrontier44100() async throws {
        try await runG0FiniteRendererFailureFrontier(rate: 44_100)
    }

    @MainActor
    func testG0FiniteRendererFailureFrontier48000() async throws {
        try await runG0FiniteRendererFailureFrontier(rate: 48_000)
    }

    @MainActor
    private func runG0FiniteRendererFailureFrontier(rate: Int) async throws {
        let original = makeRecoveryFLAC(rate: rate, blocks: 256)
        let totalFrames = 256 * 4096
        let boundary = 2 << 20
        let url = try XCTUnwrap(URL(string: "https://mock.local/frontier.flac"))
        MockURLProtocol.supportsRange = true
        MockURLProtocol.payload = original
        MockURLProtocol.resetFailures()
        defer { MockURLProtocol.resetFailures() }
        let reference = try decodeHandoffPCM(url)
        XCTAssertEqual(reference.frames, totalFrames)
        MockURLProtocol.resetFailures()
        let prefix = try decodeFieldPCM(url: url, failAtOrAfter: boundary,
                                        expectedRate: rate, armAfterFirstBuffer: true)
        XCTAssertEqual(prefix.error, -5)
        XCTAssertFalse(prefix.eof)
        XCTAssertEqual(MockURLProtocol.rejectedOffsets(), [boundary])
        let prefixFrames = prefix.pcm.count / 8
        XCTAssertGreaterThan(prefixFrames, 0)
        XCTAssertLessThan(prefixFrames, totalFrames)
        XCTAssertTrue(reference.bytes.prefix(prefix.pcm.count).elementsEqual(prefix.pcm))

        MockURLProtocol.resetFailures()
        let events = DiagnosticEvents()
        let diagnostics = AudioDiagnostics()
        diagnostics.setHandler { events.append($0) }
        let epoch: UInt64 = 301
        let host = LibavcodecAudioHost(
            onState: { state, e in
                switch state {
                case .failed(let message): events.append("test.failed epoch=\(e) \(message)")
                case .idle: events.append("test.idle epoch=\(e)")
                case .finished: events.append("test.finished epoch=\(e)")
                default: break
                }
            },
            onTime: { _, _ in }, onTrackChange: { _, _ in },
            diagnostics: diagnostics
        )
        var stopped = false
        defer { if !stopped { host.stop() }; diagnostics.setHandler(nil) }
        host.volume = 0
        host.configure(equalizer: .flat, limiterEnabled: false, trackGainDB: 0)
        let source = try OpenedSource.open(url: url, sessionConfiguration: makeConfiguration())
        XCTAssertTrue(MockURLProtocol.observedOffsets().allSatisfy { $0 < boundary })
        MockURLProtocol.configureFailure(offset: boundary, remaining: 5, status: 400,
                                          body: Data(repeating: 0xee, count: 2250), atOrAfter: true)
        host.load(source: source, epoch: epoch)
        let start = DispatchTime.now().uptimeNanoseconds
        while !events.snapshot().contains(where: { $0.hasPrefix("test.failed ") }),
              DispatchTime.now().uptimeNanoseconds - start < 25_000_000_000 {
            try await Task.sleep(for: .milliseconds(20))
        }
        let captured = events.snapshot()
        let failure = try XCTUnwrap(captured.firstIndex(where: { $0.hasPrefix("test.failed ") }))
        let first = try XCTUnwrap(captured.firstIndex(where: { $0.hasPrefix("renderer.firstPCM ") }))
        let marker = try XCTUnwrap(captured.firstIndex(where: { $0.hasPrefix("renderer.failureFrontier ") }))
        XCTAssertLessThan(first, marker)
        XCTAssertLessThan(marker, failure)
        XCTAssertTrue(captured[failure].contains("epoch=301"))
        XCTAssertTrue(captured[failure].contains("(-5)"))
        XCTAssertEqual(MockURLProtocol.rejectedOffsets(), [boundary])
        XCTAssertFalse(captured.contains(where: { $0.hasPrefix("test.finished ") }))
        let line = captured[marker]
        print("G0_RENDER_FRONTIER raw rate=\(rate) \(line)")
        var fields: [String: String] = [:]
        for token in line.split(separator: " ") {
            let pair = token.split(separator: "=", maxSplits: 1)
            if pair.count == 2 { fields[String(pair[0])] = String(pair[1]) }
        }
        func field(_ name: String) throws -> Int64 {
            try XCTUnwrap(fields[name].flatMap { Int64($0) }, "Missing \(name)")
        }
        XCTAssertEqual(try field("epoch"), 301)
        XCTAssertEqual(try field("freezeNumeric"), 1)
        XCTAssertEqual(try field("endNumeric"), 1)
        XCTAssertEqual(try field("freezeEpoch"), 0)
        XCTAssertEqual(try field("endEpoch"), 0)
        XCTAssertEqual(try field("sampleRate"), Int64(rate))
        XCTAssertEqual(try field("started"), 1)
        XCTAssertEqual(try field("wantsPlay"), 1)
        XCTAssertEqual(fields["trackStart"].flatMap { Double($0) }, 0)
        let clock = CMTime(value: try field("freezeValue"), timescale: Int32(try field("freezeScale")))
        let end = CMTime(value: try field("endValue"), timescale: Int32(try field("endScale")))

        host.stop()
        let stopStart = DispatchTime.now().uptimeNanoseconds
        while !events.snapshot().contains("test.idle epoch=301"),
              DispatchTime.now().uptimeNanoseconds - stopStart < 5_000_000_000 {
            try await Task.sleep(for: .milliseconds(20))
        }
        stopped = events.snapshot().contains("test.idle epoch=301")
        XCTAssertTrue(stopped)

        let bounds = try XCTUnwrap(g0ClockBounds(clock: clock, start: .zero,
                                                 end: end, rate: Int32(rate)))
        XCTAssertEqual(bounds.enqueuedEnd, Int64(prefixFrames))
        XCTAssertGreaterThan(bounds.lower, 0)
        XCTAssertLessThan(bounds.upper, bounds.enqueuedEnd)
        // The clock bounds are candidate cut points, NOT samples known to
        // have reached the speaker. Model a flushed queue at either bound.
        let low = Int(bounds.lower)
        let high = Int(bounds.upper)
        for cut in Set([low, high]) {
            var stitched = Data(prefix.pcm.prefix(cut * 8))
            stitched.append(contentsOf: reference.bytes.dropFirst(cut * 8))
            XCTAssertEqual(stitched, reference.bytes)
            // Incorrectly restarting at decoder end after flushing skips
            // exactly the still-pending PCM interval in this model.
            var wrong = Data(prefix.pcm.prefix(cut * 8))
            wrong.append(contentsOf: reference.bytes.dropFirst(prefixFrames * 8))
            XCTAssertNotEqual(wrong, reference.bytes)
            XCTAssertEqual(reference.bytes.count - wrong.count, (prefixFrames - cut) * 8)
        }
        print("G0_RENDER_FRONTIER case=host rate=\(rate) totalFrames=\(totalFrames) enqueuedEnd=\(bounds.enqueuedEnd) clockLower=\(bounds.lower) clockUpper=\(bounds.upper) pendingMin=\(bounds.enqueuedEnd - bounds.upper) pendingMax=\(bounds.enqueuedEnd - bounds.lower) clockAmbiguity=\(bounds.upper - bounds.lower) rejectedOffset=\(boundary) modelExact=1 wrongBoundaryDetected=1 idle=1")
    }
#endif

#if DEBUG
    @MainActor
    func testG0QueueHandoffPreservesFLAC44100() async throws {
        try await runG0QueueHandoff(rate: 44_100, mode: "recover")
    }

    @MainActor
    func testG0QueueHandoffPreservesFLAC48000() async throws {
        try await runG0QueueHandoff(rate: 48_000, mode: "recover")
    }

    @MainActor
    func testG0QueueHandoffStopInvalidatesPending() async throws {
        try await runG0QueueHandoff(rate: 48_000, mode: "stop")
    }

    @MainActor
    func testG0QueueHandoffPauseInvalidatesPending() async throws {
        try await runG0QueueHandoff(rate: 48_000, mode: "pause")
    }

    @MainActor
    func testG0QueueHandoffReplaceInvalidatesPending() async throws {
        try await runG0QueueHandoff(rate: 48_000, mode: "replace")
    }

    @MainActor
    func testG0WorkerHandoffPreservesFLAC44100() async throws {
        try await runG0QueueHandoff(rate: 44_100, mode: "recover", offHost: true)
    }

    @MainActor
    func testG0WorkerHandoffPreservesFLAC48000() async throws {
        try await runG0QueueHandoff(rate: 48_000, mode: "recover", offHost: true)
    }

    @MainActor
    func testG0WorkerHandoffStopDuringPreparation() async throws {
        try await runG0QueueHandoff(rate: 48_000, mode: "stop", offHost: true)
    }

    @MainActor
    func testG0WorkerHandoffPauseDuringPreparation() async throws {
        try await runG0QueueHandoff(rate: 48_000, mode: "pause", offHost: true)
    }

    @MainActor
    func testG0WorkerHandoffReplaceDuringPreparation() async throws {
        try await runG0QueueHandoff(rate: 48_000, mode: "replace", offHost: true)
    }

    @MainActor
    func testG0WorkerHandoffDeadlineRejectsLatePreparation() async throws {
        try await runG0QueueHandoff(rate: 48_000, mode: "expire", offHost: true)
    }

    // Explicit opposite-order control: the worker deadline must publish a
    // failure before Stop is submitted. This does not change the early tests.
    @MainActor
    func testG0WorkerHandoffStopAfterDeadline() async throws {
        try await runG0QueueHandoff(rate: 48_000, mode: "stop", offHost: true, lateStop: true)
    }

    @MainActor
    func testG0WorkerHandoffCausalStopDuringPreparation() async throws {
        try await runG0QueueHandoff(rate: 48_000, mode: "stop", offHost: true, causalStop: true)
    }

    @MainActor
    func testG0WorkerHandoffCausalStop44100() async throws {
        try await runG0QueueHandoff(rate: 44_100, mode: "stop", offHost: true, causalStop: true)
    }

    @MainActor
    func testG0WorkerHandoffContendedStop44100A() async throws {
        try await runG0QueueHandoff(rate: 44_100, mode: "stop", offHost: true, causalStop: true, contentionMs: 100)
    }

    @MainActor
    func testG0WorkerHandoffContendedStop44100B() async throws {
        try await runG0QueueHandoff(rate: 44_100, mode: "stop", offHost: true, causalStop: true, contentionMs: 100)
    }

    @MainActor
    func testG0WorkerHandoffContendedStop48000A() async throws {
        try await runG0QueueHandoff(rate: 48_000, mode: "stop", offHost: true, causalStop: true, contentionMs: 100)
    }

    @MainActor
    func testG0WorkerHandoffContendedStop48000B() async throws {
        try await runG0QueueHandoff(rate: 48_000, mode: "stop", offHost: true, causalStop: true, contentionMs: 100)
    }

    @MainActor
    func testG0WorkerRecovery44100ConcurrentRepeat() async throws {
        try await runG0QueueHandoff(rate: 44_100, mode: "recover", offHost: true)
    }

    @MainActor
    func testG0WorkerRecovery48000ConcurrentRepeat() async throws {
        try await runG0QueueHandoff(rate: 48_000, mode: "recover", offHost: true)
    }

    @MainActor
    func testG0WorkerRecovery44100DeferredA() async throws {
        try await runG0QueueHandoff(rate: 44_100, mode: "recover", offHost: true, deferPrefix: true)
    }

    @MainActor
    func testG0WorkerRecovery44100DeferredB() async throws {
        try await runG0QueueHandoff(rate: 44_100, mode: "recover", offHost: true, deferPrefix: true)
    }

    @MainActor
    func testG0WorkerRecovery48000DeferredA() async throws {
        try await runG0QueueHandoff(rate: 48_000, mode: "recover", offHost: true, deferPrefix: true)
    }

    @MainActor
    func testG0WorkerRecovery48000DeferredB() async throws {
        try await runG0QueueHandoff(rate: 48_000, mode: "recover", offHost: true, deferPrefix: true)
    }

    func testG0FiniteSessionInvalidationAfterReadAndFailure() throws {
        let url = try XCTUnwrap(URL(string: "https://mock.local/session-lifecycle"))
        for status in [206, 400, 503] {
            MockURLProtocol.resetFailures()
            defer { MockURLProtocol.resetFailures() }
            MockURLProtocol.supportsRange = true
            MockURLProtocol.payload = Data([1, 2, 3, 4, 5, 6, 7, 8])
            if status != 206 {
                MockURLProtocol.configureFailure(offset: 0, remaining: 100, status: status,
                                                  body: Data(repeating: 0xee, count: 2250))
            }
            let invalidated = expectation(description: "finite \(status) session invalidated")
            invalidated.assertForOverFulfill = true
            let delegate = G0FiniteSessionDelegate(invalidated: invalidated)
            var stream: HTTPStream? = HTTPStream(url: url, headers: [:],
                                                 configuration: makeConfiguration(),
                                                 g0SessionDelegate: delegate)
            weak var observedStream = stream
            var bytes = [UInt8](repeating: 0, count: 4)
            let count = bytes.withUnsafeMutableBufferPointer {
                stream!.read(into: $0.baseAddress!, count: $0.count)
            }
            XCTAssertEqual(count, status == 206 ? 4 : 0)
            XCTAssertEqual(stream?.hasError, status != 206)
            XCTAssertEqual(bytes, status == 206 ? [1, 2, 3, 4] : [0, 0, 0, 0])
            let requests = status == 503 ? 3 : 1
            XCTAssertEqual(MockURLProtocol.observedOffsets(), Array(repeating: 0, count: requests))
            XCTAssertEqual(delegate.snapshot().count, 0)
            let releaseNs = DispatchTime.now().uptimeNanoseconds
            stream = nil
            XCTAssertNil(observedStream)
            wait(for: [invalidated], timeout: 5)
            let result = delegate.snapshot()
            XCTAssertEqual(result.count, 1)
            XCTAssertNil(result.errorCode)
            let callbackNs = try XCTUnwrap(result.ns)
            XCTAssertGreaterThanOrEqual(callbackNs, releaseNs)
            if callbackNs >= releaseNs {
                XCTAssertLessThanOrEqual(callbackNs - releaseNs, 5_000_000_000)
            }
            XCTAssertEqual(MockURLProtocol.observedOffsets(), Array(repeating: 0, count: requests))
            print("G0_FINITE_SESSION status=\(status) requests=\(requests) bytes=\(count) invalidations=\(result.count) releaseNs=\(releaseNs) invalidatedNs=\(callbackNs) weakAlive=\(observedStream == nil ? 0 : 1)")
        }
    }

    func testG0NativeFailedLocalOpenThenRecovery() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("g0-failed-local-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let missing = dir.appendingPathComponent("missing.wav")
        let invalid = dir.appendingPathComponent("invalid.bin")
        let valid = dir.appendingPathComponent("valid.wav")
        try Data(repeating: 0, count: 256).write(to: invalid)
        try makeWAV(sampleRate: 48_000, seconds: 2, variableSignal: true).write(to: valid)
        let native = G0NativeResourceLedger.shared
        guard native.begin() else { XCTFail("Overlapping native capture"); return }
        defer { native.end() }
        for (name, url) in [("missing", missing), ("invalid", invalid)] {
            XCTAssertThrowsError(try OpenedSource.open(url: url))
            assertNativeOpenBalance(native, stage: name, format: 0, transports: 0)
        }
        let source = try OpenedSource.open(url: valid)
        source.close()
        assertNativeOpenBalance(native, stage: "localRecovery", format: 1, transports: 0)
    }

    func testG0NativeFailedFiniteOpenThenRecovery() throws {
        let native = G0NativeResourceLedger.shared
        guard native.begin() else { XCTFail("Overlapping native capture"); return }
        defer { native.end(); MockURLProtocol.resetFailures() }
        MockURLProtocol.supportsRange = true
        let url = try XCTUnwrap(URL(string: "https://mock.local/failed-open.wav"))
        let valid = makeWAV(sampleRate: 48_000, seconds: 2, variableSignal: true)
        for (index, status) in [401, 403, 404, 410, 503].enumerated() {
            MockURLProtocol.resetFailures()
            MockURLProtocol.payload = valid
            MockURLProtocol.configureFailure(offset: 0, remaining: 100, status: status, atOrAfter: true)
            XCTAssertThrowsError(try OpenedSource.open(url: url, sessionConfiguration: makeConfiguration()))
            XCTAssertFalse(MockURLProtocol.rejectedOffsets().isEmpty)
            XCTAssertEqual(MockURLProtocol.observedOffsets(), MockURLProtocol.rejectedOffsets())
            assertNativeOpenBalance(native, stage: "finite\(status)", format: index + 1, transports: index + 1)
        }
        MockURLProtocol.resetFailures()
        MockURLProtocol.payload = valid
        let source = try OpenedSource.open(url: url, sessionConfiguration: makeConfiguration())
        source.close()
        XCTAssertTrue(MockURLProtocol.rejectedOffsets().isEmpty)
        assertNativeOpenBalance(native, stage: "finiteRecovery", format: 6, transports: 6)
    }

    private func assertNativeOpenBalance(_ native: G0NativeResourceLedger, stage: String,
                                         format: Int, transports: Int) {
        let report = native.snapshot()
        XCTAssertEqual(report.duplicates, 0)
        XCTAssertEqual(report.unmatched, 0)
        for kind in G0NativeResourceLedger.Kind.allCases {
            let expected: Int
            switch kind {
            case .format: expected = format
            case .avio, .avioBuffer, .streamRetain: expected = transports
            default: expected = 0
            }
            let count = report.count(kind)
            XCTAssertEqual(count.acquired, expected, "\(stage) \(kind) acquired")
            XCTAssertEqual(count.released, expected, "\(stage) \(kind) released")
            XCTAssertTrue(count.live.isEmpty, "\(stage) \(kind) live")
        }
        print("G0_NATIVE_OPEN stage=\(stage) \(report.fields)")
    }

    func testG0NativeOwnershipTransferAndSeek() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("g0-native-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("fixture.wav")
        try makeWAV(sampleRate: 48_000, seconds: 2, variableSignal: true).write(to: local)
        let native = G0NativeResourceLedger.shared
        guard native.begin() else { XCTFail("Overlapping native capture"); return }
        defer { native.end() }

        func check(_ stage: String, _ kind: G0NativeResourceLedger.Kind,
                   acquired: Int, released: Int, live: Int) {
            let report = native.snapshot()
            let count = report.count(kind)
            XCTAssertEqual(count.acquired, acquired, "\(stage) \(kind) acquired")
            XCTAssertEqual(count.released, released, "\(stage) \(kind) released")
            XCTAssertEqual(count.live.count, live, "\(stage) \(kind) live")
            XCTAssertEqual(report.duplicates, 0)
            XCTAssertEqual(report.unmatched, 0)
        }

        // A source that was only probed must close without a decoder.
        let probe = try OpenedSource.open(url: local)
        check("probe", .format, acquired: 1, released: 0, live: 1)
        probe.close()
        probe.close()
        check("probeClose", .format, acquired: 1, released: 1, live: 0)

        // Adoption moves ownership, not an additional format acquisition.
        let source = try OpenedSource.open(url: local)
        let decoder = AudioDecoder()
        defer { decoder.close(); source.close() }
        try decoder.adopt(source)
        source.close()
        check("adopt", .format, acquired: 2, released: 1, live: 1)
        check("adopt", .codec, acquired: 1, released: 0, live: 1)
        XCTAssertNotNil(try decoder.readNextBuffer())
        check("firstRead", .resampler, acquired: 1, released: 0, live: 1)
        try decoder.seek(to: 0.5)
        check("seek", .resampler, acquired: 1, released: 1, live: 0)
        XCTAssertNotNil(try decoder.readNextBuffer())
        check("readAfterSeek", .resampler, acquired: 2, released: 1, live: 1)
        decoder.close()
        decoder.close()

        for kind in G0NativeResourceLedger.Kind.allCases {
            let expected: Int
            switch kind {
            case .format, .resampler: expected = 2
            case .codec, .packet, .frame: expected = 1
            case .avio, .avioBuffer, .streamRetain: expected = 0
            }
            check("close", kind, acquired: expected, released: expected, live: 0)
        }
        print("G0_NATIVE_TRANSFER_SEEK \(native.snapshot().fields)")
    }

    func testG0NativeLedgerNegativeControls() {
        let ledger = G0NativeResourceLedger()
        ledger.acquire(.codec, 1) // disabled capture does not record anything
        XCTAssertEqual(ledger.snapshot().count(.codec).acquired, 0)
        XCTAssertTrue(ledger.begin())
        XCTAssertFalse(ledger.begin())
        ledger.acquire(.codec, 1)
        ledger.acquire(.codec, 1)
        ledger.acquire(.frame, 1) // namespaces are independent
        ledger.rekey(.frame, from: 1, to: 3)
        XCTAssertEqual(ledger.snapshot().count(.frame).live, Set([UInt(3)]))
        XCTAssertEqual(ledger.snapshot().count(.frame).acquired, 1)
        ledger.release(.codec, 2)
        let held = ledger.snapshot()
        XCTAssertEqual(held.duplicates, 1)
        XCTAssertEqual(held.unmatched, 1)
        XCTAssertEqual(held.count(.codec).live.count, 1)
        XCTAssertEqual(held.count(.frame).live.count, 1)
        ledger.release(.codec, 1)
        ledger.release(.frame, 3)
        ledger.release(.frame, 3)
        let done = ledger.snapshot()
        XCTAssertEqual(done.count(.codec).acquired, 1)
        XCTAssertEqual(done.count(.codec).released, 1)
        XCTAssertTrue(done.count(.codec).live.isEmpty)
        XCTAssertTrue(done.count(.frame).live.isEmpty)
        XCTAssertEqual(done.unmatched, 2)
        ledger.end()
        XCTAssertTrue(ledger.begin())
        XCTAssertEqual(ledger.snapshot().duplicates, 0)
        XCTAssertEqual(ledger.snapshot().unmatched, 0)
        XCTAssertEqual(ledger.snapshot().count(.codec).acquired, 0)
        ledger.end()
    }

    @MainActor
    func testG0PersistentHostEpochs44100() async throws {
        try await runG0PersistentHostEpochs(rate: 44_100)
    }

    @MainActor
    func testG0PersistentHostEpochs48000() async throws {
        try await runG0PersistentHostEpochs(rate: 48_000)
    }

    @MainActor
    func testG0PersistentGateContrast44100() async throws {
        try await runG0PersistentHostEpochs(rate: 44_100, observerDelayMs: 400)
    }

    @MainActor
    func testG0PersistentGateContrast48000() async throws {
        try await runG0PersistentHostEpochs(rate: 48_000, observerDelayMs: 400)
    }

    @MainActor
    func testG0PersistentGatePreloadHold44100() async throws {
        try await runG0PersistentHostEpochs(rate: 44_100, observerDelayMs: 400, holdBeforeLoad: true)
    }

    @MainActor
    func testG0PersistentGatePreloadHold48000() async throws {
        try await runG0PersistentHostEpochs(rate: 48_000, observerDelayMs: 400, holdBeforeLoad: true)
    }

    // One renderer/host per test: recover, cancel a gated worker, load a
    // replacement before that worker returns, then recover again.
    @MainActor
    private func runG0PersistentHostEpochs(rate: Int, observerDelayMs: Int = 0,
                                           holdBeforeLoad: Bool = false) async throws {
        let original = makeRecoveryFLAC(rate: rate, blocks: 160)
        let boundary = 2 << 20
        let url = try XCTUnwrap(URL(string: "https://mock.local/persistent-original.flac"))
        let freshURL = try XCTUnwrap(URL(string: "https://mock.local/persistent-renewed.flac"))
        MockURLProtocol.supportsRange = true
        MockURLProtocol.payload = original
        MockURLProtocol.resetFailures()
        defer { MockURLProtocol.resetFailures() }
        let verified = observeIdentity(url: freshURL, expectedLength: original.count,
                                       expectedDigest: Data(SHA256.hash(data: original)),
                                       captureSnapshot: true)
        XCTAssertEqual(verified.verdict, .match)
        let snapshot = try XCTUnwrap(verified.snapshot)
        XCTAssertEqual(snapshot, original)
        XCTAssertEqual(MockURLProtocol.observedOffsets(), [0, 1 << 20, 2 << 20])
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("g0-persistent-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("verified.flac")
        try snapshot.write(to: local, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: local.path)
        let reference = try decodeHandoffPCM(local)
        XCTAssertEqual(reference.frames, 655_360)
        XCTAssertEqual(reference.rate, rate)
        XCTAssertEqual(reference.channels, 2)
        let replacement = dir.appendingPathComponent("replacement.wav")
        try makeWAV(sampleRate: rate, seconds: 2, variableSignal: true).write(to: replacement)
        let replacementReference = try decodeHandoffPCM(replacement)
        XCTAssertEqual(replacementReference.frames, 2 * rate)

        let events = DiagnosticEvents()
        let pcm = G0QueuePCMRecorder(rate: Int32(rate))
        let diagnostics = AudioDiagnostics()
        let host = LibavcodecAudioHost(
            onState: { state, epoch in events.append("test.state epoch=\(epoch) state=\(state)") },
            onTime: { _, _ in },
            onTrackChange: { _, epoch in events.append("test.track epoch=\(epoch)") },
            diagnostics: diagnostics
        )
        let cancelEpoch: UInt64 = 702
        // Counterbalance arm order across rates. Original tests still run
        // two unmodified polling rounds. Contrast tests use one independent
        // callback gate and one polling gate with the same observer delay.
        let callbackEpoch: UInt64 = rate == 44_100 ? 712 : 702
        let callbackGate = observerDelayMs > 0 ? DispatchSemaphore(value: 0) : nil
        let callbackMarker = "renderer.firstPCM epoch=\(callbackEpoch + 1) "
        // The gate notification runs on the host queue. Stop only enqueues
        // work; no synchronous wait or expensive observer work in this handler.
        diagnostics.setHandler { [weak host] event in
            // Timestamp receipt before appending the original event. The
            // observer can be delayed even after this diagnostic is emitted.
            if event.hasPrefix("renderer.firstPCM ") ||
                event.hasPrefix("renderer.g0HandoffStale ") {
                events.append("test.g0Persistent event=receipt ns=\(DispatchTime.now().uptimeNanoseconds) marker=\(event)")
            }
            events.append(event)
            if event == "renderer.g0WorkerGate epoch=702 decoded=1" ||
                event == "renderer.g0WorkerGate epoch=712 decoded=1" {
                host?.stop()
            }
            if let callbackGate, event.hasPrefix(callbackMarker) {
                // Runs on the host diagnostic callback, not MainActor.
                // No sleep, decoding, comparison or synchronous queue hop.
                events.append("test.g0Persistent event=gate.signal.begin ns=\(DispatchTime.now().uptimeNanoseconds) epoch=\(callbackEpoch) mode=callback")
                callbackGate.signal()
                events.append("test.g0Persistent event=gate.signal.return ns=\(DispatchTime.now().uptimeNanoseconds) epoch=\(callbackEpoch) mode=callback")
            }
        }
        var stopped = true
        defer {
            if !stopped { host.stop() }
            diagnostics.setHandler(nil)
            for line in events.snapshot() where line.hasPrefix("renderer.g0Timeline ") ||
                line.hasPrefix("renderer.g0Worker") || line.hasPrefix("renderer.g0Handoff") ||
                line.hasPrefix("test.state ") || line.hasPrefix("test.track ") ||
                line.hasPrefix("test.g0Persistent ") {
                print("G0_PERSISTENT_TRACE rate=\(rate) \(line)")
            }
        }
        host.volume = 0
        host.configure(equalizer: .flat, limiterEnabled: false, trackGainDB: 0)

        func require(_ prefix: String, contains: String? = nil, seconds: Double) async throws -> String {
            let start = DispatchTime.now().uptimeNanoseconds
            let limit = UInt64(seconds * 1_000_000_000)
            let instrument = prefix.hasPrefix("renderer.firstPCM ") || prefix.hasPrefix("renderer.g0HandoffStale ")
            if instrument {
                events.append("test.g0Persistent event=wait.begin ns=\(start) limitNs=\(limit) marker=\(prefix)")
            }
            var previous = start
            var largestGap: UInt64 = 0
            while true {
                let now = DispatchTime.now().uptimeNanoseconds
                largestGap = max(largestGap, now - previous)
                previous = now
                let found = events.snapshot().first(where: { line in
                    line.hasPrefix(prefix) && (contains.map { marker in line.contains(marker) } ?? true)
                })
                let checked = DispatchTime.now().uptimeNanoseconds
                if let found {
                    if instrument {
                        events.append("test.g0Persistent event=wait.found ns=\(checked) elapsedNs=\(checked-start) maxPollGapNs=\(largestGap) marker=\(prefix)")
                    }
                    return found
                }
                if checked - start >= limit {
                    if instrument {
                        events.append("test.g0Persistent event=wait.timeout ns=\(checked) elapsedNs=\(checked-start) maxPollGapNs=\(largestGap) marker=\(prefix)")
                    }
                    XCTFail("Missing persistent-host event: \(prefix) \(contains ?? "")")
                    throw ApoloError.playbackUnavailable
                }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        func ns(_ line: String, key: String) throws -> UInt64 {
            try XCTUnwrap(line.split(separator: " ").first { $0.hasPrefix("\(key)=") }
                .flatMap { UInt64($0.dropFirst(key.count + 1)) })
        }
        func verifyLifetime(_ probe: LibavcodecAudioHost.G0LifetimeProbe,
                            expected: Int, epoch: UInt64) async throws {
            let start = DispatchTime.now().uptimeNanoseconds
            var life = probe.snapshot()
            while life.alive != 0 && DispatchTime.now().uptimeNanoseconds - start < 5_000_000_000 {
                try await Task.sleep(for: .milliseconds(10))
                life = probe.snapshot()
            }
            XCTAssertEqual(life.seen, expected)
            XCTAssertEqual(life.alive, 0)
            print("G0_PERSISTENT_LIFETIME rate=\(rate) epoch=\(epoch) seen=\(life.seen) alive=\(life.alive)")
        }
        func sample(_ label: String) {
            print("G0_PERSISTENT_RESOURCE rate=\(rate) stage=\(label) \(G0DeviceResourceSnapshot.capture().fields)")
        }
        func finishRecord(_ epoch: UInt64, expected: Data, frames: Int) {
            let actual = pcm.snapshot(epoch: epoch)
            XCTAssertEqual(actual.frames, frames)
            XCTAssertEqual(actual.bad, 0)
            XCTAssertEqual(actual.bytes, expected)
            pcm.discard(epoch: epoch)
        }

        let native = G0NativeResourceLedger.shared
        guard native.begin() else {
            XCTFail("Another native ledger capture is active")
            return
        }
        defer {
            // Preserve the partial balance even if an earlier assertion
            // aborts the sequence. This is not an idle-balance assertion.
            print("G0_NATIVE_EXIT rate=\(rate) stopped=\(stopped ? 1 : 0) \(native.snapshot().fields)")
            native.end()
        }
        func assertNative(_ stage: String, decoders: Int, transports: Int) {
            let report = native.snapshot()
            XCTAssertEqual(report.duplicates, 0)
            XCTAssertEqual(report.unmatched, 0)
            for kind in G0NativeResourceLedger.Kind.allCases {
                let count = report.count(kind)
                let isTransport = kind == .avio || kind == .avioBuffer || kind == .streamRetain
                let expected = isTransport ? transports : decoders
                XCTAssertEqual(count.acquired, expected, "\(stage) \(kind) acquired")
                XCTAssertEqual(count.released, expected, "\(stage) \(kind) released")
                XCTAssertTrue(count.live.isEmpty, "\(stage) \(kind) live handles")
            }
            print("G0_NATIVE_BALANCE rate=\(rate) stage=\(stage) \(report.fields)")
        }
        assertNative("baseline", decoders: 0, transports: 0)
        sample("baseline")
        // Two full recover/cancel/recover sequences per host. Epochs never
        // repeat; fixtures and PCM observer are reused and records discarded.
        for round in 0..<2 {
            let offset = UInt64(round * 10)
            for epoch in [UInt64(701) + offset, cancelEpoch + offset, 704 + offset] {
                let cancelling = epoch == cancelEpoch + offset
                let replacementEpoch = UInt64(703) + offset
                // Preopen replacement outside the deadline-critical path.
                let replacementSource = cancelling ? try OpenedSource.open(url: replacement) : nil
                MockURLProtocol.resetFailures()
                let source = try OpenedSource.open(url: url, sessionConfiguration: makeConfiguration())
                XCTAssertTrue(MockURLProtocol.observedOffsets().allSatisfy { $0 < boundary })
                MockURLProtocol.configureFailure(offset: boundary, remaining: 5, status: 400,
                                                  body: Data(repeating: 0xee, count: 2250), atOrAfter: true)
                let life = LibavcodecAudioHost.G0LifetimeProbe()
                let callbackDriven = cancelling && callbackGate != nil && epoch == callbackEpoch
                let gate = cancelling ? (callbackDriven ? callbackGate : DispatchSemaphore(value: 0)) : nil
                defer {
                    if let gate {
                        events.append("test.g0Persistent event=gate.cleanupSignal.begin ns=\(DispatchTime.now().uptimeNanoseconds) epoch=\(epoch)")
                        gate.signal()
                        events.append("test.g0Persistent event=gate.cleanupSignal.return ns=\(DispatchTime.now().uptimeNanoseconds) epoch=\(epoch)")
                    }
                }
                host.g0ArmQueueHandoff(url: local, epoch: epoch, delay: 0, offHost: true,
                                       workerGate: gate, lifetime: life) { buffer, e in
                    pcm.append(buffer, epoch: e)
                }
                stopped = false
                host.load(source: source, epoch: epoch)
                let pending = try await require("renderer.g0HandoffPending epoch=\(epoch) ", seconds: 20)
                XCTAssertTrue(pending.contains("endFrame=520192 "))
                let offsets = MockURLProtocol.observedOffsets()
                XCTAssertEqual(MockURLProtocol.rejectedOffsets(), [boundary])
                if cancelling {
                    _ = try await require("renderer.g0WorkerGate epoch=\(epoch) decoded=1", seconds: 3)
                    _ = try await require("test.state epoch=\(epoch) state=idle", seconds: 2.5)
                    let due = try await require("renderer.g0Timeline event=deadline.scheduled ",
                                                contains: "epoch=\(epoch) ", seconds: 1)
                    let stop = try await require("renderer.g0Timeline event=stop.entry ",
                                                 contains: "epoch=\(epoch) ", seconds: 1)
                    let gateDelivered = try await require("renderer.g0Timeline event=gate.delivered ",
                                                          contains: "epoch=\(epoch) ", seconds: 1)
                    let submitted = try ns(stop, key: "submittedNs")
                    let entry = try ns(stop, key: "ns")
                    XCTAssertLessThanOrEqual(try ns(gateDelivered, key: "ns"), submitted)
                    XCTAssertLessThanOrEqual(submitted, entry)
                    XCTAssertLessThan(entry, try ns(due, key: "dueNs"))
                    XCTAssertFalse(events.snapshot().contains {
                        $0.hasPrefix("renderer.g0HandoffStale epoch=\(epoch) ")
                    })
                    // Begin the replacement while the cancelled worker still owns
                    // its decoder. Only then release the worker and require stale.
                    var holdBegin: UInt64 = 0
                    var holdEnd: UInt64 = 0
                    if holdBeforeLoad {
                        holdBegin = DispatchTime.now().uptimeNanoseconds
                        events.append("test.g0Persistent event=observer.hold.begin ns=\(holdBegin) epoch=\(epoch) position=preload")
                    }
                    let loadSubmit = DispatchTime.now().uptimeNanoseconds
                    events.append("test.g0Persistent event=replacement.load.submit ns=\(loadSubmit) epoch=\(replacementEpoch)")
                    host.load(source: try XCTUnwrap(replacementSource), epoch: replacementEpoch)
                    if holdBeforeLoad {
                        // No polling between submission and resumption.
                        try await Task.sleep(for: .milliseconds(observerDelayMs))
                        holdEnd = DispatchTime.now().uptimeNanoseconds
                        events.append("test.g0Persistent event=observer.hold.return ns=\(holdEnd) epoch=\(epoch) position=preload")
                    }
                    _ = try await require("renderer.firstPCM epoch=\(replacementEpoch) ", seconds: 2.5)
                    if !callbackDriven {
                        XCTAssertFalse(events.snapshot().contains {
                            $0.hasPrefix("renderer.g0HandoffStale epoch=\(epoch) ")
                        })
                    }
                    if !holdBeforeLoad {
                        holdBegin = DispatchTime.now().uptimeNanoseconds
                        if observerDelayMs > 0 {
                            events.append("test.g0Persistent event=observer.hold.begin ns=\(holdBegin) epoch=\(epoch)")
                            try await Task.sleep(for: .milliseconds(observerDelayMs))
                            events.append("test.g0Persistent event=observer.hold.return ns=\(DispatchTime.now().uptimeNanoseconds) epoch=\(epoch)")
                        }
                        holdEnd = DispatchTime.now().uptimeNanoseconds
                    }
                    let gateSignal: UInt64
                    if callbackDriven {
                        let mark = try await require("test.g0Persistent event=gate.signal.begin ",
                                                     contains: "epoch=\(epoch) mode=callback", seconds: 1)
                        gateSignal = try ns(mark, key: "ns")
                    } else {
                        if observerDelayMs > 0 {
                            XCTAssertFalse(events.snapshot().contains {
                                $0.hasPrefix("renderer.g0HandoffStale epoch=\(epoch) ")
                            }, "Polling arm must not release during the intentional observer hold")
                        }
                        gateSignal = DispatchTime.now().uptimeNanoseconds
                        events.append("test.g0Persistent event=gate.signal.begin ns=\(gateSignal) epoch=\(epoch) mode=poll")
                        gate?.signal()
                        events.append("test.g0Persistent event=gate.signal.return ns=\(DispatchTime.now().uptimeNanoseconds) epoch=\(epoch) mode=poll")
                    }
                    let staleMarker = "renderer.g0HandoffStale epoch=\(epoch) currentEpoch=\(replacementEpoch)"
                    var withinOriginalWait = true
                    do {
                        _ = try await require(staleMarker, seconds: 5)
                    } catch ApoloError.playbackUnavailable {
                        // The original 5-second wait has ALREADY failed via
                        // XCTFail. A bounded forensic tail allows us to finish
                        // PCM/ownership checks; it cannot turn the test green.
                        withinOriginalWait = false
                        _ = try await require(staleMarker, seconds: 15)
                    }
                    let receipt = try XCTUnwrap(events.snapshot().first {
                        $0.hasPrefix("test.g0Persistent event=receipt ") &&
                        $0.hasSuffix("marker=\(staleMarker)")
                    })
                    let staleNs = try ns(receipt, key: "ns")
                    XCTAssertGreaterThanOrEqual(staleNs, gateSignal)
                    if staleNs >= gateSignal {
                        XCTAssertLessThanOrEqual(staleNs - gateSignal, 5_000_000_000,
                                                 "Actual stale receipt exceeded the original 5-second budget")
                    }
                    print("G0_PERSISTENT_GATE rate=\(rate) epoch=\(epoch) signalNs=\(gateSignal) staleNs=\(staleNs) originalWait=\(withinOriginalWait ? 1 : 0)")
                    if observerDelayMs > 0 {
                        let firstReceipt = try XCTUnwrap(events.snapshot().first {
                            $0.hasPrefix("test.g0Persistent event=receipt ") &&
                            $0.contains("marker=renderer.firstPCM epoch=\(replacementEpoch) ")
                        })
                        let firstNs = try ns(firstReceipt, key: "ns")
                        XCTAssertGreaterThanOrEqual(gateSignal, firstNs)
                        XCTAssertGreaterThanOrEqual(holdEnd - holdBegin, UInt64(observerDelayMs) * 1_000_000)
                        let signals = events.snapshot().filter {
                            $0.hasPrefix("test.g0Persistent event=gate.signal.begin ") &&
                            $0.contains("epoch=\(epoch) ")
                        }
                        XCTAssertEqual(signals.count, 1)
                        let trace = events.snapshot()
                        let wake = try XCTUnwrap(trace.first {
                            $0.hasPrefix("renderer.g0WorkerLifecycle event=gate.wait.signaled ") &&
                            $0.contains("epoch=\(epoch) ")
                        })
                        XCTAssertGreaterThanOrEqual(try ns(wake, key: "ns"), gateSignal)
                        XCTAssertTrue(trace.contains {
                            $0.hasPrefix("renderer.g0WorkerLifecycle event=gate.cancelledOrExpired ") &&
                            $0.contains("epoch=\(epoch) ")
                        })
                        XCTAssertFalse(trace.contains {
                            $0.hasPrefix("renderer.g0WorkerLifecycle event=gate.wait.timedOut ") &&
                            $0.contains("epoch=\(epoch) ")
                        }, "A gate timeout is not a successful controlled release")
                        if callbackDriven {
                            XCTAssertLessThan(gateSignal, holdEnd, "Callback must release independently of the observer hold")
                        } else {
                            XCTAssertGreaterThanOrEqual(gateSignal, holdEnd)
                        }
                        let mode = callbackDriven ? "callback" : "poll"
                        if holdBeforeLoad {
                            XCTAssertLessThanOrEqual(holdBegin, loadSubmit)
                            XCTAssertGreaterThanOrEqual(firstNs, loadSubmit)
                            if firstNs >= loadSubmit {
                                XCTAssertLessThanOrEqual(firstNs - loadSubmit, 2_500_000_000)
                            }
                            XCTAssertLessThan(firstNs, holdEnd, "First PCM must arrive during the no-poll window")
                            if callbackDriven {
                                XCTAssertLessThan(staleNs, holdEnd, "Stale delivery must complete during the no-poll window")
                            } else {
                                XCTAssertGreaterThanOrEqual(staleNs, holdEnd)
                            }
                            print("G0_PRELOAD_HOLD rate=\(rate) epoch=\(epoch) mode=\(mode) loadSubmitNs=\(loadSubmit) firstNs=\(firstNs) holdBeginNs=\(holdBegin) holdEndNs=\(holdEnd) signalNs=\(gateSignal) staleNs=\(staleNs)")
                        }
                        print("G0_GATE_CONTRAST rate=\(rate) epoch=\(epoch) mode=\(mode) holdRequestedMs=\(observerDelayMs) firstNs=\(firstNs) holdBeginNs=\(holdBegin) holdEndNs=\(holdEnd) signalNs=\(gateSignal) staleNs=\(staleNs) staleBeforeHoldEnd=\(staleNs < holdEnd ? 1 : 0) originalWait=\(withinOriginalWait ? 1 : 0)")
                    }
                    // Old deadline must execute as a no-op with the new epoch.
                    let oldDeadline = try await require("renderer.g0Timeline event=deadline.entry ",
                                                        contains: "planEpoch=\(epoch)", seconds: 5)
                    XCTAssertTrue(oldDeadline.contains("epoch=\(replacementEpoch) "))
                    XCTAssertTrue(oldDeadline.contains("pending=0 "))
                    _ = try await require("test.state epoch=\(replacementEpoch) state=finished", seconds: 5)
                    host.stop()
                    _ = try await require("test.state epoch=\(replacementEpoch) state=idle", seconds: 5)
                    stopped = true
                    XCTAssertEqual(MockURLProtocol.observedOffsets(), offsets)
                    XCTAssertEqual(MockURLProtocol.rejectedOffsets(), [boundary])
                    finishRecord(epoch, expected: Data(reference.bytes.prefix(520_192 * 8)), frames: 520_192)
                    finishRecord(replacementEpoch, expected: replacementReference.bytes,
                                 frames: replacementReference.frames)
                    try await verifyLifetime(life, expected: 7, epoch: epoch)
                    print("G0_PERSISTENT_CYCLE rate=\(rate) epoch=\(epoch) cancelled=1 staleEpoch=\(replacementEpoch) oldFrames=520192 replacementFrames=\(replacementReference.frames) additionalHTTP=0")
                    assertNative("idle\(replacementEpoch)", decoders: round * 7 + 5, transports: round * 3 + 2)
                    sample("idle\(replacementEpoch)")
                } else {
                    let accepted = try await require("renderer.g0HandoffAccepted epoch=\(epoch) ", seconds: 5)
                    XCTAssertTrue(accepted.contains("boundary=520192 replayed=520192"))
                    XCTAssertTrue(accepted.contains("worker=1"))
                    let margin = try XCTUnwrap(accepted.split(separator: " ")
                        .first { $0.hasPrefix("remainingAtEnqueue=") }
                        .flatMap { Double($0.dropFirst("remainingAtEnqueue=".count)) })
                    XCTAssertGreaterThan(margin, 0)
                    _ = try await require("test.state epoch=\(epoch) state=finished", seconds: 12)
                    host.stop()
                    _ = try await require("test.state epoch=\(epoch) state=idle", seconds: 5)
                    stopped = true
                    XCTAssertEqual(MockURLProtocol.observedOffsets(), offsets)
                    XCTAssertEqual(MockURLProtocol.rejectedOffsets(), [boundary])
                    XCTAssertEqual(pcm.snapshot(epoch: epoch).buffers, 160)
                    finishRecord(epoch, expected: reference.bytes, frames: reference.frames)
                    try await verifyLifetime(life, expected: 15, epoch: epoch)
                    print("G0_PERSISTENT_CYCLE rate=\(rate) epoch=\(epoch) accepted=1 frames=655360 additionalHTTP=0 remaining=\(margin)")
                    let first = epoch == 701 + offset
                    assertNative("idle\(epoch)", decoders: round * 7 + (first ? 2 : 7),
                                 transports: round * 3 + (first ? 1 : 3))
                    sample("idle\(epoch)")
                }
            }
        }
        let log = events.snapshot()
        let expectedEpochs: [UInt64] = [701, 702, 703, 704, 711, 712, 713, 714]
        for epoch in expectedEpochs {
            XCTAssertEqual(log.filter { $0.hasPrefix("renderer.firstPCM epoch=\(epoch) ") }.count, 1)
            let finished = log.filter { $0 == "test.state epoch=\(epoch) state=finished" }.count
            XCTAssertEqual(finished, epoch == cancelEpoch || epoch == cancelEpoch + 10 ? 0 : 1)
            XCTAssertEqual(log.filter { $0 == "test.state epoch=\(epoch) state=idle" }.count, 1)
            // Discarded records must remain absent despite subsequent epochs.
            let late = pcm.snapshot(epoch: epoch)
            XCTAssertEqual(late.frames, 0)
            XCTAssertEqual(late.bad, 0)
        }
        let stateEpochs = log.filter { $0.hasPrefix("test.state epoch=") }.compactMap {
            $0.split(separator: " ").first { $0.hasPrefix("epoch=") }
                .flatMap { UInt64($0.dropFirst("epoch=".count)) }
        }
        XCTAssertEqual(Set(stateEpochs), Set(expectedEpochs))
        XCTAssertEqual(stateEpochs, stateEpochs.sorted(), "No old-epoch state callback after a new epoch")
        XCTAssertTrue(pcm.recordedEpochs().isEmpty, "No late or unexpected PCM epochs")
        XCTAssertFalse(log.contains { $0.hasPrefix("test.track ") || $0.contains(" state=failed") })
        XCTAssertFalse(log.contains { $0.hasPrefix("renderer.autoFlush ") })
        XCTAssertEqual(log.filter { $0.hasPrefix("renderer.g0HandoffAccepted ") }.count, 4)
        XCTAssertEqual(log.filter { $0.hasPrefix("renderer.g0HandoffCancelled ") }.count, 2)
        XCTAssertEqual(log.filter { $0.hasPrefix("renderer.g0HandoffStale ") }.count, 2)
        XCTAssertFalse(log.contains { $0.hasPrefix("renderer.g0HandoffRejected ") ||
                                      $0.hasPrefix("renderer.g0WorkerDeadline ") })
        print("G0_PERSISTENT_SUMMARY rate=\(rate) epochs=8 recoveries=4 cancelled=2 stale=2 replacement=2 observerDelayMs=\(observerDelayMs) holdBeforeLoad=\(holdBeforeLoad ? 1 : 0)")
    }

    @MainActor
    private func runG0QueueHandoff(rate: Int, mode: String, offHost: Bool = false,
                                   lateStop: Bool = false, causalStop: Bool = false, contentionMs: Int = 0,
                                   deferPrefix: Bool = false) async throws {
        let original = makeRecoveryFLAC(rate: rate, blocks: 160)
        let totalFrames = 160 * 4096
        let boundary = 2 << 20
        let url = try XCTUnwrap(URL(string: "https://mock.local/queue-original.flac"))
        let freshURL = try XCTUnwrap(URL(string: "https://mock.local/queue-renewed.flac"))
        MockURLProtocol.supportsRange = true
        MockURLProtocol.payload = original
        defer { MockURLProtocol.resetFailures() }
        let verified = observeIdentity(url: freshURL, expectedLength: original.count,
                                       expectedDigest: Data(SHA256.hash(data: original)),
                                       captureSnapshot: true)
        XCTAssertEqual(verified.verdict, .match)
        let snapshot = try XCTUnwrap(verified.snapshot)
        XCTAssertEqual(snapshot, original)
        XCTAssertEqual(MockURLProtocol.observedOffsets(), [0, 1 << 20, 2 << 20])
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("g0-queue-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("verified.flac")
        try snapshot.write(to: local, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: local.path)
        XCTAssertEqual(try Data(contentsOf: local), snapshot)
        let reference = try decodeHandoffPCM(local)
        XCTAssertEqual(reference.frames, totalFrames)
        XCTAssertEqual(reference.rate, rate)
        XCTAssertEqual(reference.channels, 2)

        let replacement = dir.appendingPathComponent("replacement.wav")
        try makeWAV(sampleRate: rate, seconds: 0.25).write(to: replacement)
        let replacementReference = try decodeHandoffPCM(replacement)
        MockURLProtocol.resetFailures()
        let source = try OpenedSource.open(url: url, sessionConfiguration: makeConfiguration())
        XCTAssertTrue(MockURLProtocol.observedOffsets().allSatisfy { $0 < boundary })
        MockURLProtocol.configureFailure(offset: boundary, remaining: 5, status: 400,
                                          body: Data(repeating: 0xee, count: 2250), atOrAfter: true)
        let events = DiagnosticEvents()
        let pcm = G0QueuePCMRecorder(rate: Int32(rate))
        let diagnostics = AudioDiagnostics()
        diagnostics.setHandler { events.append($0) }
        let causalEvidence = G0CausalStopEvidence()
        func observe(_ event: String) {
            events.append("test.g0Timeline event=\(event) ns=\(DispatchTime.now().uptimeNanoseconds)")
        }
        // Emit evidence even on an early guard return or failed assertion.
        defer {
            let log = events.snapshot()
            for line in log where line.hasPrefix("renderer.g0Timeline ") ||
                line.hasPrefix("test.g0Timeline ") ||
                line.hasPrefix("renderer.g0Handoff") ||
                line.hasPrefix("renderer.g0Worker") ||
                line.hasPrefix("test.failed ") || line.hasPrefix("test.idle ") ||
                line.hasPrefix("test.paused ") || line.hasPrefix("test.finished ") {
                print("G0_ORDER_TRACE mode=\(mode) rate=\(rate) offHost=\(offHost ? 1 : 0) lateStop=\(lateStop ? 1 : 0) causalStop=\(causalStop ? 1 : 0) \(line)")
            }
            print("G0_ORDER_COUNTS mode=\(mode) rate=\(rate) offHost=\(offHost ? 1 : 0) lateStop=\(lateStop ? 1 : 0) causalStop=\(causalStop ? 1 : 0) cancelled=\(log.filter { $0.hasPrefix("renderer.g0HandoffCancelled ") }.count) stale=\(log.filter { $0.hasPrefix("renderer.g0HandoffStale ") }.count) accepted=\(log.filter { $0.hasPrefix("renderer.g0HandoffAccepted ") }.count) rejected=\(log.filter { $0.hasPrefix("renderer.g0HandoffRejected ") }.count) deadline=\(log.filter { $0.hasPrefix("renderer.g0WorkerDeadline ") }.count) failed=\(log.filter { $0.hasPrefix("test.failed ") }.count)")
        }
        let host = LibavcodecAudioHost(
            onState: { state, epoch in
                switch state {
                case .failed(let message): events.append("test.failed epoch=\(epoch) \(message)")
                case .idle: events.append("test.idle epoch=\(epoch)")
                case .finished: events.append("test.finished epoch=\(epoch)")
                case .paused: events.append("test.paused epoch=\(epoch)")
                case .playing: events.append("test.playing epoch=\(epoch)")
                default: break
                }
            },
            onTime: { _, _ in }, onTrackChange: { _, _ in },
            diagnostics: diagnostics
        )
        var stopped = false
        defer {
            if !stopped { host.stop() }
            diagnostics.setHandler(nil)
        }
        let epoch: UInt64 = 401
        let replacementEpoch: UInt64 = 402
        if causalStop {
            let commandQueue = DispatchQueue(label: "g0.causal.stop", qos: .userInitiated)
            diagnostics.setHandler { [weak host] event in
                events.append(event)
                guard event == "renderer.g0WorkerGate epoch=401 decoded=1" else { return }
                if contentionMs > 0 {
                    events.append("test.g0Timeline event=contention.begin ns=\(DispatchTime.now().uptimeNanoseconds)")
                }
                commandQueue.async { [weak host] in
                    guard let host else { return }
                    let snapshotStart = DispatchTime.now().uptimeNanoseconds
                    let prefix = pcm.snapshot(epoch: epoch)
                    let offsets = MockURLProtocol.observedOffsets()
                    let rejected = MockURLProtocol.rejectedOffsets()
                    let start = DispatchTime.now().uptimeNanoseconds
                    causalEvidence.store(prefix: prefix, offsets: offsets, rejected: rejected, start: start)
                    events.append("test.g0Timeline event=causal.command.begin ns=\(start) snapshotStartNs=\(snapshotStart)")
                    host.stop()
                    events.append("test.g0Timeline event=causal.command.return ns=\(DispatchTime.now().uptimeNanoseconds)")
                }
                // This diagnostic is delivered on the host queue. Model a
                // bounded host stall while an independent caller submits Stop.
                // No worker dependency and no production blocking path.
                if contentionMs > 0 {
                    _ = DispatchSemaphore(value: 0).wait(timeout: .now() + .milliseconds(contentionMs))
                    events.append("test.g0Timeline event=contention.return ns=\(DispatchTime.now().uptimeNanoseconds)")
                }
            }
        }
        host.volume = 0
        host.configure(equalizer: .flat, limiterEnabled: false, trackGainDB: 0)
        let workerGate = offHost && mode != "recover" ? DispatchSemaphore(value: 0) : nil
        let lifetime = offHost ? LibavcodecAudioHost.G0LifetimeProbe() : nil
        defer { workerGate?.signal() }
        host.g0ArmQueueHandoff(url: local, epoch: epoch,
                               delay: offHost ? 0 : (mode == "recover" ? 0.12 : 1.5),
                               offHost: offHost, workerGate: workerGate, lifetime: lifetime) { buffer, e in
            pcm.append(buffer, epoch: e)
        }
        host.load(source: source, epoch: epoch)
        func waitFor(_ prefix: String, seconds: Double) async throws -> Bool {
            let start = DispatchTime.now().uptimeNanoseconds
            while DispatchTime.now().uptimeNanoseconds - start < UInt64(seconds * 1_000_000_000) {
                if events.snapshot().contains(where: { $0.hasPrefix(prefix) }) { return true }
                try await Task.sleep(for: .milliseconds(10))
            }
            return events.snapshot().contains(where: { $0.hasPrefix(prefix) })
        }
        let pending = try await waitFor("renderer.g0HandoffPending epoch=401 ", seconds: 20)
        observe("pending.observed")
        guard pending else {
            print("G0_QUEUE_HANDOFF case=missingPending mode=\(mode) rate=\(rate) \(events.snapshot().suffix(12))")
            XCTFail("Expected eligible pending handoff"); return
        }
        let pendingLine = try XCTUnwrap(events.snapshot().first { $0.hasPrefix("renderer.g0HandoffPending ") })
        print("G0_QUEUE_HANDOFF raw rate=\(rate) mode=\(mode) \(pendingLine)")
        if workerGate != nil {
            guard try await waitFor("renderer.g0WorkerGate epoch=401 decoded=1", seconds: 3) else {
                XCTFail("Worker did not decode before control"); return
            }
            observe("gate.observed")
            XCTAssertFalse(events.snapshot().contains { $0.hasPrefix("renderer.g0HandoffAccepted ") })
            if !lateStop {
                XCTAssertFalse(events.snapshot().contains { $0.hasPrefix("renderer.g0WorkerDeadline ") })
            }
        }
        if causalStop {
            guard try await waitFor("test.g0Timeline event=causal.command.return ", seconds: 2.5) else {
                XCTFail("Causal Stop was not submitted"); return
            }
        }
        observe("snapshot.begin")
        let causal = causalEvidence.snapshot()
        let prefix = causal?.prefix ?? pcm.snapshot(epoch: epoch)
        observe("snapshot.return")
        let oldOffsets = causal?.offsets ?? MockURLProtocol.observedOffsets()
        let rejected = causal?.rejected ?? MockURLProtocol.rejectedOffsets()
        // Keep all original checks, moving the expensive PCM comparison
        // out of the deadline-critical command submission path.
        func verifyPrefix() {
            observe("prefix.compare.begin")
            XCTAssertTrue(pendingLine.contains("endFrame=520192 "))
            XCTAssertGreaterThanOrEqual(prefix.frames, 520_192)
            if mode != "recover" { XCTAssertEqual(prefix.frames, 520_192) }
            XCTAssertEqual(prefix.bad, 0)
            XCTAssertTrue(reference.bytes.prefix(prefix.bytes.count).elementsEqual(prefix.bytes))
            XCTAssertEqual(rejected, [boundary])
            observe("prefix.compare.return")
        }
        if mode == "recover" {
            if !deferPrefix { verifyPrefix() }
            let accepted = try await waitFor("renderer.g0HandoffAccepted epoch=401 ", seconds: 5)
            guard accepted else {
                print("G0_QUEUE_HANDOFF case=missingAccepted rate=\(rate) \(events.snapshot().suffix(12))")
                XCTFail("Expected accepted handoff"); return
            }
            if deferPrefix { verifyPrefix() }
            let acceptedLine = try XCTUnwrap(events.snapshot().first { $0.hasPrefix("renderer.g0HandoffAccepted ") })
            print("G0_QUEUE_HANDOFF raw rate=\(rate) mode=\(mode) \(acceptedLine)")
            XCTAssertTrue(acceptedLine.contains("boundary=520192 replayed=520192"))
            if offHost { XCTAssertTrue(acceptedLine.contains("worker=1")) }
            let margin = try XCTUnwrap(acceptedLine.split(separator: " ")
                .first { $0.hasPrefix("remainingAtEnqueue=") }
                .flatMap { Double($0.dropFirst("remainingAtEnqueue=".count)) })
            XCTAssertGreaterThan(margin, 0, "Enqueue must precede the old PCM end in media time")
            let finished = try await waitFor("test.finished epoch=401", seconds: 12)
            XCTAssertTrue(finished)
            let all = pcm.snapshot(epoch: epoch)
            XCTAssertEqual(all.bad, 0)
            XCTAssertEqual(all.frames, totalFrames)
            XCTAssertEqual(all.bytes, reference.bytes)
            let log = events.snapshot()
            XCTAssertEqual(log.filter { $0.hasPrefix("renderer.firstPCM epoch=401 ") }.count, 1)
            XCTAssertEqual(log.filter { $0.hasPrefix("renderer.g0HandoffAccepted ") }.count, 1)
            XCTAssertEqual(log.filter { $0.hasPrefix("renderer.autoFlush ") }.count, 0)
            XCTAssertEqual(log.filter { $0.hasPrefix("test.failed ") }.count, 0)
            XCTAssertEqual(log.filter { $0.hasPrefix("test.finished ") }.count, 1)
            XCTAssertEqual(MockURLProtocol.observedOffsets(), oldOffsets)
            if offHost {
                func phase(_ event: String, prefix: String = "renderer.g0WorkerLifecycle",
                           key: String = "ns") throws -> UInt64 {
                    let lines = log.filter { $0.hasPrefix("\(prefix) event=\(event) ") }
                    XCTAssertEqual(lines.count, 1, "Expected exactly one \(event)")
                    let line = try XCTUnwrap(lines.first)
                    return try XCTUnwrap(line.split(separator: " ")
                        .first { $0.hasPrefix("\(key)=") }
                        .flatMap { UInt64($0.dropFirst(key.count + 1)) })
                }
                let hostPrefix = "renderer.g0Timeline"
                let testPrefix = "test.g0Timeline"
                let scheduled = try phase("worker.scheduled", prefix: hostPrefix, key: "dueNs")
                let workerEntry = try phase("worker.entry")
                let created = try phase("decoder.created")
                let openBegin = try phase("open.begin")
                let openEnd = try phase("open.return")
                let adoptBegin = try phase("adopt.begin")
                let adoptEnd = try phase("adopt.return")
                let replayBegin = try phase("replay.begin")
                let replayFirst = try phase("replay.first")
                let replayEnd = try phase("replay.boundary")
                let transfer = try phase("decoder.transfer")
                let sourceCloseBegin = try phase("source.close.begin")
                let sourceCloseEnd = try phase("source.close.return")
                let returned = try phase("worker.delivered", prefix: hostPrefix, key: "returnedNs")
                let delivered = try phase("worker.delivered", prefix: hostPrefix)
                let oldCloseBegin = try phase("swap.old.close.begin", prefix: hostPrefix)
                let oldCloseEnd = try phase("swap.old.close.return", prefix: hostPrefix)
                let enqueueBegin = try phase("swap.enqueue.begin", prefix: hostPrefix)
                let enqueueEnd = try phase("swap.enqueue.return", prefix: hostPrefix)
                let ordered = [scheduled, workerEntry, created, openBegin, openEnd, adoptBegin,
                               adoptEnd, replayBegin, replayFirst, replayEnd, transfer,
                               sourceCloseBegin, sourceCloseEnd, returned, delivered,
                               oldCloseBegin, oldCloseEnd, enqueueBegin, enqueueEnd]
                XCTAssertEqual(ordered, ordered.sorted())
                XCTAssertLessThan(enqueueEnd, try phase("deadline.scheduled", prefix: hostPrefix, key: "dueNs"))
                let compareBegin = try phase("prefix.compare.begin", prefix: testPrefix)
                let compareEnd = try phase("prefix.compare.return", prefix: testPrefix)
                XCTAssertLessThanOrEqual(compareBegin, compareEnd)
                if deferPrefix { XCTAssertLessThanOrEqual(enqueueEnd, compareBegin) }
                func ms(_ a: UInt64, _ b: UInt64) -> Double {
                    (Double(b) - Double(a)) / 1_000_000
                }
                let overlap = max(0, ms(max(compareBegin, workerEntry), min(compareEnd, returned)))
                print("G0_WORKER_PHASES rate=\(rate) deferred=\(deferPrefix ? 1 : 0) queueMs=\(ms(scheduled, workerEntry)) openMs=\(ms(openBegin, openEnd)) adoptMs=\(ms(adoptBegin, adoptEnd)) firstReadMs=\(ms(replayBegin, replayFirst)) replayMs=\(ms(replayBegin, replayEnd)) sourceCloseMs=\(ms(sourceCloseBegin, sourceCloseEnd)) prepareMs=\(ms(workerEntry, returned)) deliveryMs=\(ms(returned, delivered)) oldCloseMs=\(ms(oldCloseBegin, oldCloseEnd)) enqueueMs=\(ms(enqueueBegin, enqueueEnd)) compareMs=\(ms(compareBegin, compareEnd)) overlapMs=\(overlap)")
            }
            print("G0_QUEUE_HANDOFF case=recover rate=\(rate) prefixFrames=520192 tailFrames=\(all.frames - 520192) frames=\(all.frames) buffers=\(all.buffers) badPTS=\(all.bad) pcmExact=1 additionalHTTP=0 firstPCM=1 finished=1 offHost=\(offHost ? 1 : 0)")
        } else {
            if lateStop {
                guard try await waitFor("test.failed epoch=401 ", seconds: 2.5) else {
                    XCTFail("Expected deadline failure before late Stop"); return
                }
                XCTAssertEqual(events.snapshot().filter { $0.hasPrefix("renderer.g0WorkerDeadline ") }.count, 1)
                observe("deadline.observed.beforeStop")
            }
            let start = causal?.start ?? DispatchTime.now().uptimeNanoseconds
            observe("command.begin")
            if mode == "stop" {
                if !causalStop { host.stop() }
            }
            else if mode == "pause" { host.pause() }
            else if mode == "replace" {
                observe("replacement.open.begin")
                let replacementSource = try OpenedSource.open(url: replacement)
                observe("replacement.open.return")
                host.load(source: replacementSource, epoch: replacementEpoch)
            } else if mode != "expire" { XCTFail("Unknown mode"); return }
            observe("command.return")
            if offHost {
                // The worker owns a real decoder and has decoded at least one
                // buffer, but cannot continue until the test releases the gate.
                // Require a host-side effect BEFORE releasing it.
                let marker: String
                switch mode {
                case "stop": marker = "test.idle epoch=401"
                case "pause": marker = "test.paused epoch=401"
                case "replace": marker = "renderer.firstPCM epoch=402 "
                case "expire": marker = "test.failed epoch=401 "
                default: XCTFail("Unknown worker mode"); return
                }
                let completedWhileHeld = try await waitFor(marker, seconds: 2.5)
                let heldMs = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
                XCTAssertTrue(completedWhileHeld, "Host must respond while worker gate is held")
                let heldLog = events.snapshot()
                XCTAssertFalse(heldLog.contains { $0.hasPrefix("renderer.g0HandoffStale ") })
                if mode == "expire" || lateStop {
                    XCTAssertEqual(heldLog.filter { $0.hasPrefix("renderer.g0WorkerDeadline ") }.count, 1)
                } else {
                    XCTAssertFalse(heldLog.contains { $0.hasPrefix("renderer.g0WorkerDeadline ") })
                }
                print("G0_WORKER_CONTROL mode=\(mode) held=1 completed=\(completedWhileHeld ? 1 : 0) observedMs=\(heldMs)")
                observe("control.observed")
                observe("gate.release")
                workerGate?.signal()
            }
            let stale = try await waitFor("renderer.g0HandoffStale epoch=401 ", seconds: 5)
            observe("stale.poll.return")
            XCTAssertTrue(stale)
            let staleMs = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
            if mode == "replace" {
                let finished = try await waitFor("test.finished epoch=402", seconds: 5)
                XCTAssertTrue(finished)
                let newPCM = pcm.snapshot(epoch: replacementEpoch)
                XCTAssertEqual(newPCM.bad, 0)
                XCTAssertEqual(newPCM.frames, replacementReference.frames)
                XCTAssertEqual(newPCM.bytes, replacementReference.bytes)
            } else if mode != "expire" {
                let expected = mode == "stop" ? "test.idle epoch=401" : "test.paused epoch=401"
                let reached = try await waitFor(expected, seconds: 2)
                XCTAssertTrue(reached)
                if mode == "stop" { stopped = reached }
            }
            verifyPrefix()
            let after = pcm.snapshot(epoch: epoch)
            XCTAssertEqual(after.bytes, prefix.bytes)
            XCTAssertEqual(after.frames, prefix.frames)
            let log = events.snapshot()
            XCTAssertEqual(log.filter { $0.hasPrefix("renderer.g0HandoffCancelled ") }.count, mode == "expire" || lateStop ? 0 : 1)
            XCTAssertEqual(log.filter { $0.hasPrefix("renderer.g0HandoffStale ") }.count, 1)
            XCTAssertFalse(log.contains { $0.hasPrefix("renderer.g0HandoffAccepted ") })
            XCTAssertEqual(log.filter { $0.hasPrefix("test.failed ") }.count, mode == "expire" || lateStop ? 1 : 0)
            XCTAssertFalse(log.contains("test.finished epoch=401"))
            XCTAssertEqual(MockURLProtocol.observedOffsets(), oldOffsets)
            if causalStop {
                func field(_ event: String, _ key: String,
                           prefix: String = "renderer.g0Timeline") throws -> UInt64 {
                    let line = try XCTUnwrap(log.first { $0.hasPrefix("\(prefix) event=\(event) ") })
                    return try XCTUnwrap(line.split(separator: " ").first { $0.hasPrefix("\(key)=") }
                        .flatMap { UInt64($0.dropFirst(key.count + 1)) })
                }
                let gate = try field("gate.delivered", "ns")
                let due = try field("deadline.scheduled", "dueNs")
                let submitted = try field("stop.entry", "submittedNs")
                let entry = try field("stop.entry", "ns")
                XCTAssertLessThanOrEqual(gate, submitted)
                XCTAssertLessThanOrEqual(submitted, entry)
                XCTAssertLessThan(entry, due, "Causal Stop must enter before deadline")
                XCTAssertNotNil(causal)
                let release = try field("gate.release", "ns", prefix: "test.g0Timeline")
                let created = try field("decoder.created", "ns", prefix: "renderer.g0WorkerLifecycle")
                let closeBegin = try field("decoder.close.begin", "ns", prefix: "renderer.g0WorkerLifecycle")
                let closeReturn = try field("decoder.close.return", "ns", prefix: "renderer.g0WorkerLifecycle")
                let returned = try field("worker.delivered", "returnedNs")
                let delivered = try field("worker.delivered", "ns")
                // The first reset can belong to load, so select the old
                // decoder close after this Stop's actual host entry.
                let resetClose = log.filter { $0.hasPrefix("renderer.g0Timeline event=reset.decoder.close.") }
                func closeTime(_ event: String) throws -> UInt64 {
                    let times = resetClose.filter { $0.hasPrefix("renderer.g0Timeline event=\(event) ") }
                        .compactMap { line in
                            line.split(separator: " ").first { $0.hasPrefix("ns=") }
                                .flatMap { UInt64($0.dropFirst(3)) }
                        }.filter { $0 >= entry }
                    XCTAssertEqual(times.count, 1)
                    return try XCTUnwrap(times.first)
                }
                let oldCloseBegin = try closeTime("reset.decoder.close.begin")
                let oldCloseReturn = try closeTime("reset.decoder.close.return")
                XCTAssertLessThanOrEqual(entry, oldCloseBegin)
                XCTAssertLessThanOrEqual(oldCloseBegin, oldCloseReturn)
                XCTAssertLessThan(oldCloseReturn, release)
                XCTAssertLessThanOrEqual(created, gate)
                XCTAssertLessThanOrEqual(release, closeBegin)
                XCTAssertLessThanOrEqual(closeBegin, closeReturn)
                XCTAssertLessThanOrEqual(closeReturn, returned)
                XCTAssertLessThanOrEqual(returned, delivered)
                for event in ["decoder.created", "decoder.close.begin", "decoder.close.return"] {
                    XCTAssertEqual(log.filter { $0.hasPrefix("renderer.g0WorkerLifecycle event=\(event) ") }.count, 1)
                }
                XCTAssertFalse(log.contains { $0.hasPrefix("renderer.g0WorkerLifecycle event=decoder.transfer ") })
                if contentionMs > 0 {
                    let begin = try field("contention.begin", "ns", prefix: "test.g0Timeline")
                    let end = try field("contention.return", "ns", prefix: "test.g0Timeline")
                    XCTAssertLessThanOrEqual(begin, submitted)
                    XCTAssertLessThan(submitted, end, "Stop must be submitted while host is held")
                    XCTAssertLessThanOrEqual(end, entry)
                    XCTAssertGreaterThanOrEqual(Double(end - begin) / 1_000_000, Double(contentionMs))
                    print("G0_HOST_CONTENTION rate=\(rate) requestedMs=\(contentionMs) beginNs=\(begin) endNs=\(end) submitNs=\(submitted) entryNs=\(entry) dueNs=\(due)")
                }
                print("G0_CAUSAL_STOP rate=\(rate) contentionMs=\(contentionMs) gateNs=\(gate) submitNs=\(submitted) entryNs=\(entry) dueNs=\(due)")
                print("G0_TEARDOWN rate=\(rate) contentionMs=\(contentionMs) oldCloseBeginNs=\(oldCloseBegin) oldCloseReturnNs=\(oldCloseReturn) releaseNs=\(release) workerCloseBeginNs=\(closeBegin) workerCloseReturnNs=\(closeReturn) returnedNs=\(returned) deliveredNs=\(delivered)")
            }
            print("G0_QUEUE_HANDOFF case=\(mode) rate=\(rate) oldFrames=\(after.frames) replacementFrames=\(pcm.snapshot(epoch: replacementEpoch).frames) stale=\(log.filter { $0.hasPrefix("renderer.g0HandoffStale ") }.count) cancelled=\(log.filter { $0.hasPrefix("renderer.g0HandoffCancelled ") }.count) additionalHTTP=\(MockURLProtocol.observedOffsets().count - oldOffsets.count) staleMs=\(staleMs) offHost=\(offHost ? 1 : 0) lateStop=\(lateStop ? 1 : 0) causalStop=\(causalStop ? 1 : 0)")
        }
        if !stopped {
            host.stop()
            let idle = try await waitFor("test.idle epoch=\(mode == "replace" ? replacementEpoch : epoch)", seconds: 5)
            stopped = idle
            XCTAssertTrue(idle)
        }
        if let lifetime {
            // A closed decoder may still be retained by an executing closure.
            // Observe eventual weak-reference clearance after idle and delivery,
            // not a new deadline for FFmpeg or evidence of all native frees.
            let start = DispatchTime.now().uptimeNanoseconds
            let expectedSeen = mode == "recover" ? 15 : 7
            var life = lifetime.snapshot()
            while life.alive != 0 && DispatchTime.now().uptimeNanoseconds - start < 5_000_000_000 {
                try await Task.sleep(for: .milliseconds(10))
                life = lifetime.snapshot()
            }
            XCTAssertEqual(life.seen, expectedSeen)
            XCTAssertEqual(life.alive, 0, "Observed objects must no longer be retained")
            print("G0_WEAK_LIFETIME mode=\(mode) rate=\(rate) deferred=\(deferPrefix ? 1 : 0) contentionMs=\(contentionMs) seen=\(life.seen) alive=\(life.alive) observedMs=\(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)")
        }
        try FileManager.default.removeItem(at: dir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
    }
#endif

    private func decodeFieldPCM(
        url: URL, failAtOrAfter: Int? = nil, expectedRate: Int = 48_000,
        armAfterFirstBuffer: Bool = false
    ) throws -> (pcm: Data, error: Int32?, eof: Bool) {
        let source = try OpenedSource.open(url: url, sessionConfiguration: makeConfiguration())
        let decoder = AudioDecoder()
        decoder.limiterEnabled = false
        defer { decoder.close() }
        try decoder.adopt(source)
        if let boundary = failAtOrAfter, !armAfterFirstBuffer {
            MockURLProtocol.configureFailure(
                offset: boundary, remaining: 5, status: 400,
                body: Data(repeating: 0xee, count: 2250), atOrAfter: true
            )
        }
        var pcm = Data()
        for _ in 0..<10_000 {
            let next: CMSampleBuffer?
            do {
                next = try decoder.readNextBuffer()
            } catch ApoloError.readFailed(let code) {
                return (pcm, code, false)
            }
            guard let buffer = next else { return (pcm, nil, true) }
            let frames = CMSampleBufferGetNumSamples(buffer)
            XCTAssertGreaterThan(frames, 0)
            XCTAssertEqual(CMTimeCompare(
                CMSampleBufferGetPresentationTimeStamp(buffer),
                CMTime(value: Int64(pcm.count / 8), timescale: Int32(expectedRate))
            ), 0, "PCM timeline must be contiguous")
            let block = try XCTUnwrap(CMSampleBufferGetDataBuffer(buffer))
            let count = CMBlockBufferGetDataLength(block)
            XCTAssertEqual(count, frames * 2 * 4)
            guard count > 0 else { XCTFail("Empty PCM"); return (pcm, nil, false) }
            var bytes = Data(count: count)
            let status = bytes.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count, destination: raw.baseAddress!)
            }
            XCTAssertEqual(status, kCMBlockBufferNoErr)
            guard status == kCMBlockBufferNoErr else { return (pcm, nil, false) }
            if pcm.isEmpty, armAfterFirstBuffer, let boundary = failAtOrAfter {
                XCTAssertEqual(source.info.audioTracks.first?.codec, "flac")
                XCTAssertEqual(source.info.audioTracks.first?.sampleRate, expectedRate)
                XCTAssertTrue(MockURLProtocol.rejectedOffsets().isEmpty)
                MockURLProtocol.configureFailure(
                    offset: boundary, remaining: 5, status: 400,
                    body: Data(repeating: 0xee, count: 2250), atOrAfter: true
                )
            }
            pcm.append(bytes)
        }
        XCTFail("Decoder did not terminate within the buffer budget")
        return (pcm, nil, false)
    }

#if DEBUG
    @MainActor
    func testG0FiniteInFlightRangeNormal() async throws {
        try await runG0FiniteInFlightRange(mode: "normal")
    }

    @MainActor
    func testG0FiniteInFlightRangeStop() async throws {
        try await runG0FiniteInFlightRange(mode: "stop")
    }

    @MainActor
    func testG0FiniteInFlightRangeReplacement() async throws {
        try await runG0FiniteInFlightRange(mode: "replace")
    }

    @MainActor
    func testG0FiniteCancellationNormal() async throws {
        try await runG0FiniteInFlightRange(mode: "normal", candidate: true)
    }

    @MainActor
    func testG0FiniteCancellationStop() async throws {
        try await runG0FiniteInFlightRange(mode: "stop", candidate: true)
    }

    @MainActor
    func testG0FiniteCancellationReplacement() async throws {
        try await runG0FiniteInFlightRange(mode: "replace", candidate: true)
    }

    func testG0FiniteCancellationBeforeRead() {
        let token = G0FiniteCancellation()
        token.cancel()
        MockURLProtocol.supportsRange = true
        MockURLProtocol.payload = Data([1, 2, 3, 4])
        let stream = HTTPStream(url: URL(string: "https://mock.local/pre-cancel")!,
                                headers: [:], configuration: makeConfiguration(),
                                g0Cancellation: token)
        var bytes = [UInt8](repeating: 0xee, count: 4)
        XCTAssertEqual(bytes.withUnsafeMutableBufferPointer {
            stream.read(into: $0.baseAddress!, count: $0.count)
        }, 0)
        XCTAssertEqual(bytes, [0xee, 0xee, 0xee, 0xee])
        XCTAssertTrue(stream.hasError)
        XCTAssertTrue(MockURLProtocol.observedOffsets().isEmpty)
        print("G0_FINITE_CANCEL_CONTROL case=preRead requests=\(MockURLProtocol.observedOffsets().count) error=\(stream.hasError)")
    }

    func testG0FiniteCancellationAfterCacheFill() {
        let token = G0FiniteCancellation()
        MockURLProtocol.supportsRange = true
        MockURLProtocol.payload = Data([1, 2, 3, 4, 5, 6, 7, 8])
        let stream = HTTPStream(url: URL(string: "https://mock.local/cached-cancel")!,
                                headers: [:], configuration: makeConfiguration(),
                                g0Cancellation: token)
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
        XCTAssertEqual(MockURLProtocol.observedOffsets(), [0])
        print("G0_FINITE_CANCEL_CONTROL case=cached requests=\(MockURLProtocol.observedOffsets().count) error=\(stream.hasError)")
    }

    func testG0FiniteCancellationBeforeTaskRegistration() {
        let token = G0FiniteCancellation()
        MockURLProtocol.supportsRange = true
        MockURLProtocol.payload = Data([1, 2, 3, 4])
        let session = URLSession(configuration: makeConfiguration())
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: URL(string: "https://mock.local/pre-register")!)
        token.cancel()
        XCTAssertFalse(token.start(task))
        XCTAssertTrue(token.isCancelled)
        XCTAssertTrue(MockURLProtocol.observedOffsets().isEmpty)
        print("G0_FINITE_CANCEL_CONTROL case=preRegister accepted=0 requests=\(MockURLProtocol.observedOffsets().count)")
    }

    @MainActor
    private func runG0FiniteInFlightRange(mode: String, candidate: Bool = false) async throws {
        let rate = 48_000
        let epoch: UInt64 = 901
        let nextEpoch: UInt64 = 902
        let boundary = 2 << 20
        let original = makeRecoveryFLAC(rate: rate, blocks: 160)
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("g0-finite-inflight-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("original.flac")
        let replacement = dir.appendingPathComponent("replacement.wav")
        try original.write(to: local)
        try makeWAV(sampleRate: rate, seconds: 0.25, variableSignal: true).write(to: replacement)
        let reference = try decodeHandoffPCM(local)
        let nextReference = try decodeHandoffPCM(replacement)
        XCTAssertEqual(reference.frames, 655_360)
        XCTAssertEqual(nextReference.frames, 12_000)
        XCTAssertEqual(reference.rate, rate)
        let url = try XCTUnwrap(URL(string: "https://mock.local/inflight.flac"))
        MockURLProtocol.resetFailures()
        MockURLProtocol.supportsRange = true
        MockURLProtocol.payload = original
        defer { MockURLProtocol.resetFailures() }
        let events = DiagnosticEvents()
        let pcm = G0QueuePCMRecorder(rate: Int32(rate))
        let diagnostics = AudioDiagnostics()
        diagnostics.setHandler { event in
            events.append(event)
            if event.hasPrefix("http.range ") {
                events.append("test.range ns=\(DispatchTime.now().uptimeNanoseconds) \(event)")
            }
        }
        let host = LibavcodecAudioHost(
            onState: { state, e in
                events.append("test.state epoch=\(e) state=\(state)")
                events.append("test.stateTime ns=\(DispatchTime.now().uptimeNanoseconds) epoch=\(e) state=\(state)")
            },
            onTime: { _, _ in }, onTrackChange: { _, _ in },
            diagnostics: diagnostics
        )
        let native = G0NativeResourceLedger.shared
        guard native.begin() else { XCTFail("Overlapping native capture"); return }
        var idle = false
        let gate = G0FiniteRangeGate(offset: boundary)
        let token = candidate ? G0FiniteCancellation() : nil
        defer {
            if !idle { token?.cancel(); host.stop() }
            diagnostics.setHandler(nil)
            for event in events.snapshot() where event.hasPrefix("test.") ||
                event.hasPrefix("renderer.firstPCM ") || event.hasPrefix("renderer.g0Timeline ") ||
                event.hasPrefix("renderer.g0Handoff") || event.hasPrefix("renderer.g0FiniteCancelled ") {
                print("G0_FINITE_INFLIGHT_TRACE mode=\(mode) candidate=\(candidate ? 1 : 0) \(event)")
            }
            let g = gate.snapshot()
            print("G0_FINITE_INFLIGHT_EXIT mode=\(mode) candidate=\(candidate ? 1 : 0) idle=\(idle ? 1 : 0) startNs=\(g.start ?? 0) releaseNs=\(g.release ?? 0) stopLoadingNs=\(g.stop ?? 0) offsets=\(MockURLProtocol.observedOffsets()) \(native.snapshot().fields)")
            native.end()
        }
        let source = try OpenedSource.open(url: url, sessionConfiguration: makeConfiguration(),
                                           diagnostics: diagnostics, g0FiniteCancellation: token)
        XCTAssertTrue(MockURLProtocol.observedOffsets().allSatisfy { $0 < boundary })
        let nextSource: OpenedSource? = mode == "replace" ? try OpenedSource.open(url: replacement) : nil
        // Existing DEBUG observer only: epoch zero cannot match either host epoch.
        host.volume = 0
        host.configure(equalizer: .flat, limiterEnabled: false, trackGainDB: 0)
        host.g0ArmQueueHandoff(url: local, epoch: 0, delay: 0) { buffer, e in
            pcm.append(buffer, epoch: e)
        }
        if let token { host.g0ObserveFiniteCancellation(token, epoch: epoch) }
        MockURLProtocol.armFiniteGate(gate)
        host.load(source: source, epoch: epoch)
        func waitUntil(_ seconds: Double, _ predicate: () -> Bool) async throws -> Bool {
            let start = DispatchTime.now().uptimeNanoseconds
            while !predicate() && DispatchTime.now().uptimeNanoseconds - start < UInt64(seconds * 1_000_000_000) {
                try await Task.sleep(for: .milliseconds(10))
            }
            return predicate()
        }
        guard try await waitUntil(20, { gate.snapshot().start != nil }) else {
            XCTFail("Incremental range not reached"); return
        }
        let arrived = try XCTUnwrap(gate.snapshot().start)
        XCTAssertTrue(events.snapshot().contains { $0.hasPrefix("renderer.firstPCM epoch=901 ") })
        let beforeCancel = candidate ? pcm.snapshot(epoch: epoch) : nil
        let command = DispatchTime.now().uptimeNanoseconds
        XCTAssertNil(gate.snapshot().release, "Command must be submitted while request is retained")
        if mode != "normal" { token?.cancel() }
        switch mode {
        case "stop": host.stop()
        case "replace": host.load(source: try XCTUnwrap(nextSource), epoch: nextEpoch)
        default: break
        }
        let returned = DispatchTime.now().uptimeNanoseconds
        events.append("test.command mode=\(mode) beginNs=\(command) returnNs=\(returned) requestStartNs=\(arrived)")
        let atCommand = beforeCancel ?? pcm.snapshot(epoch: epoch)
        XCTAssertGreaterThan(atCommand.frames, 0)
        XCTAssertLessThan(atCommand.frames, reference.frames)
        let terminal = mode == "stop" ? "test.state epoch=901 state=idle" :
            (mode == "replace" ? "test.state epoch=902 state=finished" : "test.state epoch=901 state=finished")
        guard try await waitUntil(25, { events.snapshot().contains(terminal) }) else {
            XCTFail("Missing terminal state \(terminal)"); return
        }
        let old = pcm.snapshot(epoch: epoch)
        XCTAssertEqual(old.bad, 0)
        XCTAssertTrue(reference.bytes.prefix(old.bytes.count).elementsEqual(old.bytes))
        if mode == "normal" {
            XCTAssertEqual(old.frames, reference.frames)
            XCTAssertEqual(old.bytes, reference.bytes)
        } else if mode == "replace" {
            let next = pcm.snapshot(epoch: nextEpoch)
            XCTAssertEqual(next.bad, 0)
            XCTAssertEqual(next.frames, nextReference.frames)
            XCTAssertEqual(next.bytes, nextReference.bytes)
        }
        if mode != "stop" {
            host.stop()
            let idleEvent = "test.state epoch=\(mode == "replace" ? nextEpoch : epoch) state=idle"
            guard try await waitUntil(5, { events.snapshot().contains(idleEvent) }) else {
                XCTFail("Cleanup did not reach idle"); return
            }
        }
        idle = true
        try await Task.sleep(for: .milliseconds(100))
        if candidate && mode != "normal" {
            // Require the original delayed delivery callback to run and be
            // rejected, rather than declaring success merely on early idle.
            let attempted = try await waitUntil(5, { gate.snapshot().attempt != nil })
            XCTAssertTrue(attempted, "Delayed delivery must actually be attempted")
        }
        XCTAssertEqual(pcm.snapshot(epoch: epoch).frames, old.frames)
        let log = events.snapshot()
        XCTAssertFalse(log.contains { $0.hasPrefix("test.state ") && $0.contains("state=failed") })
        XCTAssertFalse(log.contains { $0.hasPrefix("renderer.g0HandoffAccepted ") })
        XCTAssertEqual(log.filter { $0 == terminal }.count, 1)
        let state = gate.snapshot()
        if let released = state.release {
            XCTAssertGreaterThanOrEqual(released, command)
        }
        if mode == "normal" {
            XCTAssertNotNil(state.release)
            XCTAssertEqual(MockURLProtocol.observedOffsets().filter { $0 == boundary }.count, 1)
        }
        if candidate && mode != "normal" {
            let stopNs = try XCTUnwrap(state.stop)
            let attemptedNs = try XCTUnwrap(state.attempt)
            XCTAssertNil(state.release, "Cancelled response must never be delivered")
            XCTAssertGreaterThanOrEqual(stopNs, command)
            XCTAssertLessThanOrEqual(Double(stopNs) - Double(command), 1_000_000_000)
            XCTAssertGreaterThan(attemptedNs, stopNs)
            XCTAssertEqual(old.frames, atCommand.frames, "No old PCM after cancel intent")
            XCTAssertEqual(old.bytes, atCommand.bytes)
            XCTAssertEqual(MockURLProtocol.observedOffsets(), [0, 1 << 20, boundary])
            XCTAssertEqual(log.filter {
                $0.hasPrefix("test.range ") &&
                $0.contains("start=2097152 status=networkError errorCode=-999 bytes=0 attempt=1 ")
            }.count, 1)
            XCTAssertTrue(log.contains("renderer.g0FiniteCancelled epoch=901"))
            XCTAssertFalse(log.contains("test.state epoch=901 state=finished"))
            let target = mode == "stop" ? "epoch=901 state=idle" : "epoch=902 state=loading"
            let entry = try XCTUnwrap(log.first {
                $0.hasPrefix("test.stateTime ") && $0.hasSuffix(target)
            })
            let effectiveNs = try XCTUnwrap(entry.split(separator: " ").first {
                $0.hasPrefix("ns=")
            }.flatMap { UInt64($0.dropFirst(3)) })
            XCTAssertGreaterThanOrEqual(effectiveNs, command)
            XCTAssertLessThanOrEqual(Double(effectiveNs) - Double(command), 1_000_000_000)
            print("G0_FINITE_CANCEL mode=\(mode) commandNs=\(command) stopNs=\(stopNs) effectiveNs=\(effectiveNs) delayedAttemptNs=\(attemptedNs) oldDelta=\(old.frames-atCommand.frames) delivered=0")
        }
        let report = native.snapshot()
        XCTAssertEqual(report.duplicates, 0)
        XCTAssertEqual(report.unmatched, 0)
        for kind in G0NativeResourceLedger.Kind.allCases {
            let count = report.count(kind)
            XCTAssertEqual(count.acquired, count.released, "\(kind)")
            XCTAssertTrue(count.live.isEmpty, "\(kind)")
        }
        // Post-submit old PCM is observational, not a claim of cancellation success.
        print("G0_FINITE_INFLIGHT mode=\(mode) candidate=\(candidate ? 1 : 0) requestStartNs=\(arrived) commandNs=\(command) commandReturnNs=\(returned) releaseNs=\(state.release ?? 0) stopLoadingNs=\(state.stop ?? 0) commandSnapshotFrames=\(atCommand.frames) finalOldFrames=\(old.frames) nextFrames=\(pcm.snapshot(epoch: nextEpoch).frames) exactPrefix=1 idle=1 \(report.fields)")
    }
#endif

#if DEBUG
    func testG0PrefetchLatency1200() throws {
        try runG0PrefetchLatency(delayMs: 1200, dwellMs: 1500)
    }

    func testG0PrefetchLatency1350() throws {
        try runG0PrefetchLatency(delayMs: 1350, dwellMs: 1500)
    }

    func testG0PrefetchLatency2687() throws {
        try runG0PrefetchLatency(delayMs: 2687, dwellMs: 1500)
    }

    private func runG0PrefetchLatency(delayMs: Int, dwellMs: Int) throws {
        let window = 1 << 20
        // Distinct windows and a non-aligned final tail detect wrong offsets.
        let payload = Data(repeating: 0x11, count: window) +
            Data(repeating: 0x82, count: window) + Data(repeating: 0x35, count: 4097)
        let url = try XCTUnwrap(URL(string: "https://mock.local/prefetch-latency"))
        for enabled in [false, true] {
            MockURLProtocol.resetFailures()
            defer { MockURLProtocol.resetFailures() }
            MockURLProtocol.supportsRange = true
            MockURLProtocol.payload = payload
            let gate = G0FiniteRangeGate(offset: window, delayMs: delayMs)
            MockURLProtocol.armFiniteGate(gate)
            let stream = HTTPStream(url: url, headers: [:], configuration: makeConfiguration(),
                                    g0EnablePrefetch: enabled)
            let first = g0ReadWindow(stream, count: window)
            XCTAssertEqual(first, Data(payload.prefix(window)))
            if enabled {
                XCTAssertTrue(stream.g0PrefetchFields().contains("launches=1 "))
            }
            Thread.sleep(forTimeInterval: Double(dwellMs) / 1000)
            let before = DispatchTime.now().uptimeNanoseconds
            let second = g0ReadWindow(stream, count: window)
            let after = DispatchTime.now().uptimeNanoseconds
            let tail = g0ReadWindow(stream, count: 4097)
            XCTAssertEqual(second, payload.subdata(in: window..<(2 * window)))
            XCTAssertEqual(tail, Data(payload.suffix(4097)))
            XCTAssertEqual(g0ReadWindow(stream, count: 1), Data())
            XCTAssertFalse(stream.hasError)
            XCTAssertEqual(MockURLProtocol.observedOffsets(), [0, window, 2 * window])
            let timeline = gate.snapshot()
            let start = try XCTUnwrap(timeline.start)
            let release = try XCTUnwrap(timeline.release)
            if enabled {
                XCTAssertLessThan(start, before, "Speculation must begin before demand")
                XCTAssertTrue(stream.g0PrefetchFields().contains("launches=2 hits=2 fallbacks=0 discards=0"))
                XCTAssertTrue(stream.g0PrefetchFields().contains("maxPromotedBytes=1048576 pending=0"))
            } else {
                XCTAssertGreaterThanOrEqual(start, before)
            }
            print("G0_PREFETCH_LATENCY delayMs=\(delayMs) dwellMs=\(dwellMs) candidate=\(enabled ? 1 : 0) waitMs=\(Double(after-before)/1e6) requestStartNs=\(start) responseNs=\(release) demandNs=\(before) bytes=\(payload.count) exact=1 requests=3 \(stream.g0PrefetchFields())")
        }
    }

    func testG0PrefetchFailureDoesNotPoisonDemand() throws {
        let window = 1 << 20
        let payload = Data(repeating: 0x11, count: window) + Data(repeating: 0x82, count: window)
        MockURLProtocol.supportsRange = true
        MockURLProtocol.payload = payload
        MockURLProtocol.configureFailure(offset: window, remaining: 1, status: 400,
                                          body: Data(repeating: 0xee, count: 2250))
        defer { MockURLProtocol.resetFailures() }
        let stream = HTTPStream(url: try XCTUnwrap(URL(string: "https://mock.local/prefetch-error")),
                                headers: [:], configuration: makeConfiguration(), g0EnablePrefetch: true)
        XCTAssertEqual(g0ReadWindow(stream, count: window), Data(payload.prefix(window)))
        XCTAssertEqual(g0ReadWindow(stream, count: window), Data(payload.suffix(window)))
        XCTAssertFalse(stream.hasError)
        XCTAssertEqual(MockURLProtocol.observedOffsets(), [0, window, window])
        XCTAssertEqual(MockURLProtocol.rejectedOffsets(), [window])
        XCTAssertTrue(stream.g0PrefetchFields().contains("launches=1 hits=0 fallbacks=1 discards=0"))
        print("G0_PREFETCH_CONTROL case=failed400 exact=1 requests=3 \(stream.g0PrefetchFields())")
    }

    func testG0PrefetchSeekDiscardsOldWindow() throws {
        let window = 1 << 20
        let payload = Data(repeating: 0x11, count: window) +
            Data(repeating: 0x82, count: window) + Data(repeating: 0x35, count: window)
        MockURLProtocol.supportsRange = true
        MockURLProtocol.payload = payload
        let gate = G0FiniteRangeGate(offset: window, delayMs: 1200)
        MockURLProtocol.armFiniteGate(gate)
        defer { MockURLProtocol.resetFailures() }
        let stream = HTTPStream(url: try XCTUnwrap(URL(string: "https://mock.local/prefetch-seek")),
                                headers: [:], configuration: makeConfiguration(), g0EnablePrefetch: true)
        XCTAssertEqual(g0ReadWindow(stream, count: window), Data(payload.prefix(window)))
        let deadline = DispatchTime.now().uptimeNanoseconds + 1_000_000_000
        while gate.snapshot().start == nil && DispatchTime.now().uptimeNanoseconds < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertNotNil(gate.snapshot().start)
        XCTAssertEqual(stream.seek(offset: Int64(2 * window), whence: 0), Int64(2 * window))
        XCTAssertEqual(g0ReadWindow(stream, count: window), Data(payload.suffix(window)))
        XCTAssertEqual(g0ReadWindow(stream, count: 1), Data())
        let until = DispatchTime.now().uptimeNanoseconds + 3_000_000_000
        while gate.snapshot().attempt == nil && DispatchTime.now().uptimeNanoseconds < until {
            Thread.sleep(forTimeInterval: 0.01)
        }
        let result = gate.snapshot()
        XCTAssertNotNil(result.attempt)
        XCTAssertNotNil(result.stop)
        XCTAssertNil(result.release)
        XCTAssertFalse(stream.hasError)
        XCTAssertEqual(MockURLProtocol.observedOffsets(), [0, window, 2 * window])
        XCTAssertTrue(stream.g0PrefetchFields().contains("launches=1 hits=0 fallbacks=0 discards=1"))
        print("G0_PREFETCH_CONTROL case=seek exact=1 requests=3 lateAttempt=\(result.attempt ?? 0) delivered=0 \(stream.g0PrefetchFields())")
    }

    func testG0PrefetchFLACPCMExact() throws {
        let payload = makeRecoveryFLAC(rate: 48_000, blocks: 160)
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("g0-prefetch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("reference.flac")
        try payload.write(to: local)
        let reference = try decodeHandoffPCM(local)
        MockURLProtocol.supportsRange = true
        MockURLProtocol.payload = payload
        defer { MockURLProtocol.resetFailures() }
        let url = try XCTUnwrap(URL(string: "https://mock.local/prefetch.flac"))
        let candidate = try decodeHandoffPCM(url, prefetch: true)
        XCTAssertEqual(reference.frames, 655_360)
        XCTAssertEqual(candidate.frames, reference.frames)
        XCTAssertEqual(candidate.rate, reference.rate)
        XCTAssertEqual(candidate.channels, reference.channels)
        XCTAssertEqual(candidate.bytes, reference.bytes)
        print("G0_PREFETCH_CONTROL case=flac rate=48000 frames=\(candidate.frames) pcmExact=1 offsets=\(MockURLProtocol.observedOffsets())")
    }

    private func g0ReadWindow(_ stream: HTTPStream, count: Int) -> Data {
        var buffer = [UInt8](repeating: 0, count: count)
        let n = buffer.withUnsafeMutableBufferPointer {
            stream.read(into: $0.baseAddress!, count: $0.count)
        }
        XCTAssertGreaterThanOrEqual(n, 0)
        XCTAssertLessThanOrEqual(n, count)
        return Data(buffer.prefix(max(0, min(n, count))))
    }
#endif

    private func makeConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        return configuration
    }

    private func makeWAV(
        sampleRate: Int = 44_100,
        seconds: Double = 0.25,
        channels: Int = 2,
        variableSignal: Bool = false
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
        if variableSignal {
            var state: UInt32 = 0x13579bdf
            var samples = [Int16](repeating: 0, count: frames * channels)
            for i in samples.indices {
                state ^= state << 13
                state ^= state >> 17
                state ^= state << 5
                samples[i] = Int16(Int(state & 0x1fff) - 4096).littleEndian
            }
            samples.withUnsafeBytes { data.append(contentsOf: $0) }
        } else {
            for _ in 0..<(frames * channels) {
                var sample = Int16(1_000).littleEndian
                data.append(Data(bytes: &sample, count: 2))
            }
        }
        return data
    }
}

#if DEBUG
private final class G0CausalStopEvidence: @unchecked Sendable {
    struct Record {
        let prefix: G0QueuePCMRecorder.Record
        let offsets: [Int]
        let rejected: [Int]
        let start: UInt64
    }
    private let lock = NSLock()
    private var record: Record?

    func store(prefix: G0QueuePCMRecorder.Record, offsets: [Int], rejected: [Int], start: UInt64) {
        lock.lock()
        record = Record(prefix: prefix, offsets: offsets, rejected: rejected, start: start)
        lock.unlock()
    }

    func snapshot() -> Record? {
        lock.lock()
        defer { lock.unlock() }
        return record
    }
}

// Observe actual submitted buffers synchronously on the host queue.
// Copies are test-only; no buffer or decoder ownership crosses queues.
private final class G0QueuePCMRecorder: @unchecked Sendable {
    struct Record {
        var bytes = Data()
        var frames = 0
        var buffers = 0
        var bad = 0
    }
    private let lock = NSLock()
    private let rate: Int32
    private var byEpoch: [UInt64: Record] = [:]

    init(rate: Int32) { self.rate = rate }

    func append(_ buffer: CMSampleBuffer, epoch: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        var r = byEpoch.removeValue(forKey: epoch) ?? Record()
        defer { byEpoch[epoch] = r }
        let frames = CMSampleBufferGetNumSamples(buffer)
        guard frames > 0, let block = CMSampleBufferGetDataBuffer(buffer),
              CMBlockBufferGetDataLength(block) == frames * 8,
              CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(buffer),
                            CMTime(value: Int64(r.frames), timescale: rate)) == 0 else {
            r.bad += 1
            return
        }
        var data = Data(count: frames * 8)
        let status = data.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: frames * 8,
                                       destination: raw.baseAddress!)
        }
        guard status == kCMBlockBufferNoErr else { r.bad += 1; return }
        r.bytes.append(data)
        r.frames += frames
        r.buffers += 1
    }

    func snapshot(epoch: UInt64) -> Record {
        lock.lock()
        defer { lock.unlock() }
        return byEpoch[epoch] ?? Record()
    }

    func discard(epoch: UInt64) {
        lock.lock()
        byEpoch.removeValue(forKey: epoch)
        lock.unlock()
    }

    func recordedEpochs() -> [UInt64] {
        lock.lock()
        defer { lock.unlock() }
        return Array(byEpoch.keys)
    }
}
#endif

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

// One retained finite range per test. A delayed callback does not block
// URLProtocol.startLoading; stopLoading can independently mark cancellation.
private final class G0FiniteRangeGate: @unchecked Sendable {
    let offset: Int
    let delayMs: Int
    private let lock = NSLock()
    private var start: UInt64?
    private var release: UInt64?
    private var stop: UInt64?
    private var attempt: UInt64?

    init(offset: Int, delayMs: Int = 3000) { self.offset = offset; self.delayMs = delayMs }

    func claim(_ requested: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard requested == offset, start == nil else { return false }
        start = DispatchTime.now().uptimeNanoseconds
        return true
    }

    func beginDelivery() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        attempt = DispatchTime.now().uptimeNanoseconds
        guard stop == nil, release == nil else { return false }
        release = attempt
        return true
    }

    func didStop() {
        lock.lock()
        if stop == nil { stop = DispatchTime.now().uptimeNanoseconds }
        lock.unlock()
    }

    func snapshot() -> (start: UInt64?, release: UInt64?, stop: UInt64?, attempt: UInt64?) {
        lock.lock()
        defer { lock.unlock() }
        return (start, release, stop, attempt)
    }
}

private final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var payload = Data()
    nonisolated(unsafe) static var supportsRange = true
    private static let failureLock = NSLock()
    nonisolated(unsafe) private static var failureOffset: Int?
    nonisolated(unsafe) private static var failuresRemaining = 0
    nonisolated(unsafe) private static var failureStatus: Int?
    nonisolated(unsafe) private static var failureBody = Data()
    nonisolated(unsafe) private static var failureAtOrAfter = false
    nonisolated(unsafe) private static var rejectedRequestOffsets: [Int] = []
    nonisolated(unsafe) private static var requestOffsets: [Int] = []
    nonisolated(unsafe) private static var finiteGate: G0FiniteRangeGate?
    private let gateLock = NSLock()
    private var activeGate: G0FiniteRangeGate?

    static func armFiniteGate(_ gate: G0FiniteRangeGate) {
        failureLock.lock()
        finiteGate = gate
        failureLock.unlock()
    }

    static func resetFailures() {
        failureLock.lock()
        failureOffset = nil
        failuresRemaining = 0
        failureStatus = nil
        failureBody = Data()
        failureAtOrAfter = false
        rejectedRequestOffsets = []
        requestOffsets = []
        finiteGate = nil
        failureLock.unlock()
    }

    static func configureFailure(offset: Int, remaining: Int, status: Int?, body: Data = Data(), atOrAfter: Bool = false) {
        failureLock.lock()
        failureOffset = offset
        failuresRemaining = remaining
        failureStatus = status
        failureBody = body
        failureAtOrAfter = atOrAfter
        failureLock.unlock()
    }

    static func observedOffsets() -> [Int] {
        failureLock.lock()
        defer { failureLock.unlock() }
        return requestOffsets
    }

    static func rejectedOffsets() -> [Int] {
        failureLock.lock()
        defer { failureLock.unlock() }
        return rejectedRequestOffsets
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
        let matches = Self.failureOffset.map {
            Self.failureAtOrAfter ? requestedOffset >= $0 : requestedOffset == $0
        } ?? false
        let shouldFail = matches && Self.failuresRemaining > 0
        if shouldFail {
            Self.failuresRemaining -= 1
            Self.rejectedRequestOffsets.append(requestedOffset)
        }
        let injectedStatus = Self.failureStatus
        let injectedBody = Self.failureBody
        let candidateGate = Self.finiteGate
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
        if let gate = candidateGate, gate.claim(requestedOffset) {
            gateLock.lock()
            activeGate = gate
            gateLock.unlock()
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(gate.delayMs)) { [self, gate, response, body] in
                guard gate.beginDelivery() else { return }
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: body)
                client?.urlProtocolDidFinishLoading(self)
            }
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

    override func stopLoading() {
        gateLock.lock()
        let gate = activeGate
        gateLock.unlock()
        gate?.didStop()
    }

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


#if DEBUG
private final class G0FiniteSessionDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let invalidated: XCTestExpectation
    private var count = 0
    private var ns: UInt64?
    private var errorCode: Int?

    init(invalidated: XCTestExpectation) {
        self.invalidated = invalidated
    }

    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        count += 1
        ns = now
        errorCode = (error as NSError?)?.code
        lock.unlock()
        invalidated.fulfill()
    }

    func snapshot() -> (count: Int, ns: UInt64?, errorCode: Int?) {
        lock.lock()
        defer { lock.unlock() }
        return (count, ns, errorCode)
    }
}
#endif
