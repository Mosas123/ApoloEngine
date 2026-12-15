import XCTest
@testable import ApoloEngine

final class DecodeQueueSupportTests: XCTestCase {
    func testConfigurationDefaultsToDedicatedAndInertRollsBack() {
        let config = PlaybackStabilityConfiguration()
        XCTAssertTrue(config.dedicatedDecodeQueueEnabled)
        XCTAssertEqual(config, .standard)
        XCTAssertFalse(PlaybackStabilityConfiguration.inert.dedicatedDecodeQueueEnabled)
    }

    func testRingIsBoundedFIFOAndCountsRejectedPushes() {
        let ring = DecodedBufferRing<Int>(capacity: 2)
        XCTAssertTrue(ring.tryEnqueue(1))
        XCTAssertTrue(ring.tryEnqueue(2))
        XCTAssertFalse(ring.tryEnqueue(3))
        XCTAssertEqual(ring.dropped, 1)
        XCTAssertEqual(ring.count, 2)
        XCTAssertEqual(ring.tryDequeue(), 1)
        XCTAssertEqual(ring.tryDequeue(), 2)
        XCTAssertNil(ring.tryDequeue())
        XCTAssertTrue(ring.isEmpty)
    }

    func testRingWrapsWithoutLosingOrder() {
        let ring = DecodedBufferRing<Int>(capacity: 2)
        XCTAssertTrue(ring.tryEnqueue(10))
        XCTAssertEqual(ring.tryDequeue(), 10)
        XCTAssertTrue(ring.tryEnqueue(11))
        XCTAssertTrue(ring.tryEnqueue(12))
        XCTAssertEqual(ring.tryDequeue(), 11)
        XCTAssertEqual(ring.tryDequeue(), 12)
    }

    func testRingCapacityIsAtLeastOne() {
        let ring = DecodedBufferRing<Int>(capacity: 0)
        XCTAssertEqual(ring.capacity, 1)
        XCTAssertTrue(ring.tryEnqueue(7))
        XCTAssertFalse(ring.tryEnqueue(8))
        XCTAssertEqual(ring.tryDequeue(), 7)
    }
}
