import XCTest
@testable import ApoloEngine

final class PreparedGaplessPolicyTests: XCTestCase {
    func testAVPlayerRequiresPreparedItem() {
        XCTAssertTrue(PreparedGaplessPolicy.hasPreparedNext(
            route: .avPlayer,
            isLive: false,
            hasUpcoming: true,
            avPlayerPrepared: true,
            libavPrepared: false
        ))
        XCTAssertFalse(PreparedGaplessPolicy.hasPreparedNext(
            route: .avPlayer,
            isLive: false,
            hasUpcoming: true,
            avPlayerPrepared: false,
            libavPrepared: true
        ))
    }

    func testLibavRequiresPreparedSuccessor() {
        XCTAssertTrue(PreparedGaplessPolicy.hasPreparedNext(
            route: .libavcodec,
            isLive: false,
            hasUpcoming: true,
            avPlayerPrepared: false,
            libavPrepared: true
        ))
        XCTAssertFalse(PreparedGaplessPolicy.hasPreparedNext(
            route: .libavcodec,
            isLive: false,
            hasUpcoming: true,
            avPlayerPrepared: true,
            libavPrepared: false
        ))
    }

    func testNoUpcomingOrLiveNeverAdvances() {
        XCTAssertFalse(PreparedGaplessPolicy.hasPreparedNext(
            route: .avPlayer,
            isLive: false,
            hasUpcoming: false,
            avPlayerPrepared: true,
            libavPrepared: true
        ))
        XCTAssertFalse(PreparedGaplessPolicy.hasPreparedNext(
            route: .libavcodec,
            isLive: true,
            hasUpcoming: true,
            avPlayerPrepared: true,
            libavPrepared: true
        ))
    }
}
