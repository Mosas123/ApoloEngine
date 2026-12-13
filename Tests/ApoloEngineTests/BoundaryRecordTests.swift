import XCTest
@testable import ApoloEngine

final class BoundaryRecordTests: XCTestCase {
    func testConfigurationDefaultsToInert() {
        let config = GaplessTransitionConfiguration()
        XCTAssertFalse(config.pcmTransitionEnabled)
        XCTAssertFalse(config.boundaryTelemetryEnabled)
        XCTAssertEqual(config, .inert)
    }

    func testRecordComputesGapAndOverlapFromSamples() {
        let gap = makeRecord(end: 1_000, start: 1_240)
        XCTAssertEqual(gap.gapSamples, 240)
        XCTAssertEqual(gap.overlapSamples, 0)

        let overlap = makeRecord(end: 1_000, start: 880)
        XCTAssertEqual(overlap.gapSamples, -120)
        XCTAssertEqual(overlap.overlapSamples, 120)
    }

    func testRingIsFIFOAndBounded() {
        let ring = BoundaryRecordRing(capacity: 2)
        let first = makeRecord(end: 1_000, start: 1_240)
        let second = makeRecord(end: 2_000, start: 2_240)
        let third = makeRecord(end: 3_000, start: 3_240)

        XCTAssertTrue(ring.tryPush(first))
        XCTAssertTrue(ring.tryPush(second))
        XCTAssertFalse(ring.tryPush(third))
        XCTAssertEqual(ring.dropped, 1)
        XCTAssertEqual(ring.count, 2)

        XCTAssertEqual(ring.tryPop(), first)
        XCTAssertEqual(ring.tryPop(), second)
        XCTAssertNil(ring.tryPop())
        XCTAssertTrue(ring.isEmpty)
    }

    func testRingCapacityIsAtLeastOne() {
        let ring = BoundaryRecordRing(capacity: 0)
        XCTAssertEqual(ring.capacity, 1)
        XCTAssertTrue(ring.tryPush(makeRecord(end: 0, start: 0)))
        XCTAssertFalse(ring.tryPush(makeRecord(end: 0, start: 0)))
    }

    func testEmergencyDSPUnavailableFlag() {
        var flags: BoundaryFlags = []
        flags.insert(.emergencyDSPUnavailable)
        XCTAssertTrue(flags.contains(.emergencyDSPUnavailable))
        XCTAssertFalse(flags.contains(.reloadRequired))
        flags.insert(.advisoryOnly)
        XCTAssertTrue(flags.contains(.advisoryOnly))
    }

    func testInertSinkAcceptsRecordWithoutSideEffects() {
        let sink = InertBoundaryRecordSink()
        sink.record(makeRecord(end: 10, start: 20))
    }

    func testSPSCConcurrentPushPop() {
        let ring = BoundaryRecordRing(capacity: 64)
        let total = 2_000
        let popped = Counter()
        let group = DispatchGroup()

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            for _ in 0 ..< total {
                while !ring.tryPush(self.makeRecord(end: 1, start: 1)) {}
            }
            group.leave()
        }

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            while popped.value < total {
                if ring.tryPop() != nil {
                    popped.value += 1
                }
            }
            group.leave()
        }

        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(popped.value, total)
        XCTAssertTrue(ring.isEmpty)
        // Producer retries full pushes, so `dropped` counts rejected attempts,
        // not lost records. A retry that later succeeds is not a lost record.
    }

    private final class Counter: @unchecked Sendable {
        var value = 0
    }

    private func makeRecord(end: Int64, start: Int64) -> BoundaryRecord {
        BoundaryRecord(
            epoch: 3,
            queueEntryID: 7,
            outgoingID: 11,
            incomingID: 12,
            outgoingEndSample: end,
            incomingStartSample: start,
            policy: .albumExact,
            fallback: .none,
            outgoingRate: 48_000,
            incomingRate: 48_000,
            outgoingChannels: 2,
            incomingChannels: 2
        )
    }
}
