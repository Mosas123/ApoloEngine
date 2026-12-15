import XCTest
@testable import ApoloEngine

final class PCMBoundaryPlannerTests: XCTestCase {
    private let stereo = PCMTransitionFormat.stereo48k

    func testExactBoundary() {
        let decision = PCMBoundaryPlanner.decide(
            outgoing: stereo,
            incoming: stereo,
            deltaSamples: 0,
            detectorRejected: false,
            nextReady: true
        )
        XCTAssertEqual(decision.policy, .albumExact)
        XCTAssertEqual(decision.fallback, .none)
        XCTAssertFalse(decision.reloadRequired)
    }

    func testRejectedBoundaryUsesEmergencyMicrofade() {
        let decision = PCMBoundaryPlanner.decide(
            outgoing: stereo,
            incoming: stereo,
            deltaSamples: 12,
            detectorRejected: true,
            nextReady: true
        )
        XCTAssertEqual(decision.policy, .emergencyMicrofade)
        XCTAssertEqual(decision.fallback, .discontinuity)
        XCTAssertEqual(decision.gapSamples, 12)
        XCTAssertFalse(decision.reloadRequired)
    }

    func testNonZeroBoundaryIsNeverExact() {
        let decision = PCMBoundaryPlanner.decide(
            outgoing: stereo,
            incoming: stereo,
            deltaSamples: -8,
            detectorRejected: false,
            nextReady: true
        )
        XCTAssertEqual(decision.policy, .emergencyMicrofade)
        XCTAssertEqual(decision.overlapSamples, 8)
    }

    func testRateMismatchFallsBack() {
        let decision = PCMBoundaryPlanner.decide(
            outgoing: stereo,
            incoming: PCMTransitionFormat(sampleRate: 44_100, channels: 2),
            deltaSamples: 0,
            detectorRejected: false,
            nextReady: true
        )
        XCTAssertEqual(decision.policy, .fallbackReload)
        XCTAssertEqual(decision.fallback, .sampleRateSwitch)
        XCTAssertTrue(decision.reloadRequired)
    }

    func testChannelMismatchFallsBack() {
        let decision = PCMBoundaryPlanner.decide(
            outgoing: stereo,
            incoming: PCMTransitionFormat(sampleRate: 48_000, channels: 1),
            deltaSamples: 0,
            detectorRejected: false,
            nextReady: true
        )
        XCTAssertEqual(decision.fallback, .channelLayout)
        XCTAssertTrue(decision.reloadRequired)
    }

    func testNextNotReadyFallsBack() {
        let decision = PCMBoundaryPlanner.decide(
            outgoing: stereo,
            incoming: stereo,
            deltaSamples: 0,
            detectorRejected: false,
            nextReady: false
        )
        XCTAssertEqual(decision.fallback, .nextNotReady)
        XCTAssertTrue(decision.reloadRequired)
        XCTAssertEqual(decision.policy, .fallbackReload)
    }
}
