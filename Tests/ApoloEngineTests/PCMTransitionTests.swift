import XCTest
@testable import ApoloEngine

final class PCMTransitionTests: XCTestCase {
    func testRingReadsAndWritesWholeFrames() {
        let ring = PCMTransitionRing(format: .stereo48k, capacityFrames: 2)
        let input: [Float] = [1, 2, 3, 4, 5, 6]
        let written = input.withUnsafeBufferPointer { ring.tryWrite($0) }
        XCTAssertEqual(written, 2)
        XCTAssertEqual(ring.countFrames, 2)

        var output = [Float](repeating: 0, count: 4)
        let read = output.withUnsafeMutableBufferPointer {
            ring.tryRead(into: $0, maxFrames: 2)
        }
        XCTAssertEqual(read, 2)
        XCTAssertEqual(Array(output[0 ..< 4]), [1, 2, 3, 4])
        XCTAssertTrue(ring.isEmpty)
    }

    func testRingWrapsAndKeepsFrameBoundaries() {
        let ring = PCMTransitionRing(format: .stereo48k, capacityFrames: 2)
        var first = [Float](repeating: 0, count: 4)
        [1, 2, 3, 4].withUnsafeBufferPointer { _ = ring.tryWrite($0) }
        first.withUnsafeMutableBufferPointer { _ = ring.tryRead(into: $0, maxFrames: 1) }
        XCTAssertEqual(Array(first[0 ..< 4]), [1, 2, 0, 0])

        var second = [Float](repeating: 0, count: 4)
        [5, 6, 7, 8].withUnsafeBufferPointer { _ = ring.tryWrite($0) }
        second.withUnsafeMutableBufferPointer { _ = ring.tryRead(into: $0, maxFrames: 2) }
        XCTAssertEqual(Array(second[0 ..< 4]), [3, 4, 5, 6])
    }

    func testRingRejectsPartialFrame() {
        let ring = PCMTransitionRing(format: .stereo48k, capacityFrames: 2)
        let input: [Float] = [1, 2, 3]
        let written = input.withUnsafeBufferPointer { ring.tryWrite($0) }
        XCTAssertEqual(written, 0)
        XCTAssertTrue(ring.isEmpty)
    }

    func testNormalizedGainsAvoidThreeDB() throws {
        let center = try XCTUnwrap(
            PCMTransitionMixer.normalizedGains(progress: 0.5, correlation: 1)
        )
        XCTAssertEqual(center.a, 0.5, accuracy: 1e-6)
        XCTAssertEqual(center.b, 0.5, accuracy: 1e-6)
        XCTAssertEqual(center.a + center.b, 1.0, accuracy: 1e-6)

        let equalPower = try XCTUnwrap(
            PCMTransitionMixer.normalizedGains(progress: 0.5, correlation: 0)
        )
        XCTAssertEqual(
            equalPower.a * equalPower.a + equalPower.b * equalPower.b,
            1.0,
            accuracy: 1e-6
        )
    }

    func testMixerInPhaseDoesNotAddGain() {
        let outgoing: [Float] = [0.4, -0.4, 0.4, -0.4]
        let incoming = outgoing
        var output = [Float](repeating: 0, count: 4)
        let ok = outgoing.withUnsafeBufferPointer { go in
            incoming.withUnsafeBufferPointer { incomingBuffer in
                output.withUnsafeMutableBufferPointer { outputBuffer in
                    PCMTransitionMixer.mix(
                        outgoing: go,
                        incoming: incomingBuffer,
                        into: outputBuffer,
                        format: .stereo48k,
                        progress: 0.5,
                        correlation: 1
                    )
                }
            }
        }
        XCTAssertTrue(ok)
        XCTAssertEqual(output, outgoing)
    }

    func testMixerRejectsInvalidProgressWithoutWriting() {
        var output: [Float] = [9, 9]
        let ok = [1.0 as Float].withUnsafeBufferPointer { buffer in
            output.withUnsafeMutableBufferPointer { outputBuffer in
                PCMTransitionMixer.mix(
                    outgoing: buffer,
                    incoming: buffer,
                    into: outputBuffer,
                    format: .stereo48k,
                    progress: 1.5,
                    correlation: 0
                )
            }
        }
        XCTAssertFalse(ok)
        XCTAssertEqual(output, [9, 9])
    }
}
