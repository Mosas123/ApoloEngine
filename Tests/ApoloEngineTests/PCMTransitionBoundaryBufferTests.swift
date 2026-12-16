import XCTest
@testable import ApoloEngine

final class PCMTransitionBoundaryBufferTests: XCTestCase {
    func testBufferConservesAllFrames() {
        let buffer = PCMTransitionBoundaryBuffer(format: .stereo48k, tailMilliseconds: 1)
        let samples = [Float](repeating: 0.25, count: 300 * 2)
        let first = samples.withUnsafeBufferPointer { buffer.pushOutgoing($0) }
        let second = samples.withUnsafeBufferPointer { buffer.pushOutgoing($0) }
        let tail = buffer.takeTail()
        XCTAssertEqual(first.count + second.count + tail.count, samples.count * 2)
        XCTAssertEqual(buffer.heldFrames, 0)
    }

    func testAlbumExactPassesTailAndHeadUntouched() {
        let buffer = PCMTransitionBoundaryBuffer(format: .stereo48k)
        let tail: [Float] = [0.1, 0.2, 0.3, 0.4]
        let head: [Float] = [0.5, 0.6, 0.7, 0.8]
        let result = buffer.apply(tail: tail, incomingHead: head, policy: .albumExact)
        XCTAssertEqual(result?.outgoingTail, tail)
        XCTAssertEqual(result?.incomingHead, head)
    }

    func testEmergencyFadesTailEndAndHeadStart() throws {
        let buffer = PCMTransitionBoundaryBuffer(format: .stereo48k)
        let tail = [Float](repeating: 0.8, count: 240 * 2)
        let head = [Float](repeating: 0.8, count: 240 * 2)
        let result = try XCTUnwrap(buffer.apply(
            tail: tail, incomingHead: head, policy: .emergencyMicrofade
        ))
        XCTAssertEqual(result.outgoingTail.count, tail.count)
        XCTAssertEqual(result.incomingHead.count, head.count)
        XCTAssertEqual(abs(result.outgoingTail[tail.count - 1]), 0, accuracy: 0.02)
        XCTAssertEqual(abs(result.incomingHead[0]), 0, accuracy: 0.001)
    }

    func testRepeatedBoundariesNeverLoseFrames() {
        let buffer = PCMTransitionBoundaryBuffer(format: .stereo48k, tailMilliseconds: 1)
        var totalIn = 0
        var totalOut = 0
        for cycle in 0 ..< 50 {
            let samples = (0 ..< 240).flatMap { _ in
                [Float(cycle) * 0.001, Float(cycle) * -0.001]
            }
            let safe = samples.withUnsafeBufferPointer { buffer.pushOutgoing($0) }
            totalIn += samples.count
            totalOut += safe.count
            let tail = buffer.takeTail()
            totalOut += tail.count
            let head = [Float](repeating: 0.25, count: tail.count)
            let applied = buffer.apply(
                tail: tail,
                incomingHead: head,
                policy: cycle % 2 == 0 ? .albumExact : .emergencyMicrofade
            )
            XCTAssertNotNil(applied)
            totalOut += applied?.incomingHead.count ?? 0
            totalIn += head.count
        }
        XCTAssertEqual(totalOut, totalIn)
    }
}
