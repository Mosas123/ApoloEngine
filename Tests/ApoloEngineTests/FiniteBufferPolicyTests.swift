import XCTest
@testable import ApoloEngine

final class FiniteBufferPolicyTests: XCTestCase {
    func testTargetsScaleWithObservedReadLatencyAndRemainBounded() {
        XCTAssertEqual(LibavcodecAudioHost.initialTarget(observedRead: 0), 0.65)
        XCTAssertEqual(LibavcodecAudioHost.initialTarget(observedRead: 6), 2.5)

        XCTAssertEqual(LibavcodecAudioHost.refillTrigger(observedRead: 0), 0.25)
        XCTAssertEqual(LibavcodecAudioHost.refillTrigger(observedRead: 6), 1.5)

        XCTAssertEqual(LibavcodecAudioHost.refillTarget(observedRead: 0), 1.5)
        XCTAssertEqual(LibavcodecAudioHost.refillTarget(observedRead: 1.8), 4.31, accuracy: 0.0001)
        XCTAssertEqual(LibavcodecAudioHost.refillTarget(observedRead: 6), 8.0)
    }

    func testTargetsAreMonotonicAcrossRepresentativeLatencies() {
        let latencies: [TimeInterval] = [0, 0.05, 0.2, 0.8, 1.8, 3, 6, 20]
        let initial = latencies.map(LibavcodecAudioHost.initialTarget)
        let trigger = latencies.map(LibavcodecAudioHost.refillTrigger)
        let refill = latencies.map(LibavcodecAudioHost.refillTarget)

        XCTAssertEqual(initial, initial.sorted())
        XCTAssertEqual(trigger, trigger.sorted())
        XCTAssertEqual(refill, refill.sorted())
    }
}
