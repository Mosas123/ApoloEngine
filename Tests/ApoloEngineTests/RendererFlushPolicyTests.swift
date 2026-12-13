import XCTest
@testable import ApoloEngine

final class RendererFlushPolicyTests: XCTestCase {
    func testMidTrackReprimes() {
        XCTAssertTrue(RendererFlushPolicy.shouldReprime(
            clock: 10, timelineEnd: 100, didFinish: false
        ))
        XCTAssertTrue(RendererFlushPolicy.shouldReprime(
            clock: 99.0, timelineEnd: 100, didFinish: false
        ))
    }

    func testNearEndDoesNotReprime() {
        XCTAssertFalse(RendererFlushPolicy.shouldReprime(
            clock: 99.6, timelineEnd: 100, didFinish: false
        ))
        XCTAssertFalse(RendererFlushPolicy.shouldReprime(
            clock: 100, timelineEnd: 100, didFinish: false
        ))
    }

    func testFinishedDoesNotReprime() {
        XCTAssertFalse(RendererFlushPolicy.shouldReprime(
            clock: 10, timelineEnd: 100, didFinish: true
        ))
    }

    func testUnknownEndStillReprimes() {
        XCTAssertTrue(RendererFlushPolicy.shouldReprime(
            clock: 10, timelineEnd: 0, didFinish: false
        ))
    }

    func testFlushAtFinalBoundaryIsFinishNotReprime() {
        XCTAssertFalse(RendererFlushPolicy.shouldReprime(
            clock: 99.8, timelineEnd: 100, didFinish: false
        ))
        XCTAssertTrue(RendererFlushPolicy.shouldFinishAtEnd(
            clock: 99.8, timelineEnd: 100, didFinish: false
        ))
    }

    func testFlushBeforeMarginStillReprimes() {
        XCTAssertTrue(RendererFlushPolicy.shouldReprime(
            clock: 99.0, timelineEnd: 100, didFinish: false
        ))
        XCTAssertFalse(RendererFlushPolicy.shouldFinishAtEnd(
            clock: 99.0, timelineEnd: 100, didFinish: false
        ))
    }

    func testFinishedOrInvalidTimelineNeverSchedulesFinish() {
        XCTAssertFalse(RendererFlushPolicy.shouldFinishAtEnd(
            clock: 100, timelineEnd: 100, didFinish: true
        ))
        XCTAssertFalse(RendererFlushPolicy.shouldFinishAtEnd(
            clock: 0, timelineEnd: 0, didFinish: false
        ))
        XCTAssertFalse(RendererFlushPolicy.shouldFinishAtEnd(
            clock: .nan, timelineEnd: 100, didFinish: false
        ))
    }
}
