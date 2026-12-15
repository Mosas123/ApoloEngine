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

extension PreparedGaplessPolicyTests {
    func testCrossHostSuccessorIsDeclinedForAVPlayer() {
        XCTAssertTrue(PreparedGaplessPolicy.canPrepareInActiveHost(
            route: .avPlayer, requiresFFmpeg: false, isRemote: true, isExoticRemote: false
        ))
        XCTAssertFalse(PreparedGaplessPolicy.canPrepareInActiveHost(
            route: .avPlayer, requiresFFmpeg: false, isRemote: true, isExoticRemote: true
        ))
        XCTAssertFalse(PreparedGaplessPolicy.canPrepareInActiveHost(
            route: .avPlayer, requiresFFmpeg: true, isRemote: false, isExoticRemote: false
        ))
        XCTAssertTrue(PreparedGaplessPolicy.canPrepareInActiveHost(
            route: .libavcodec, requiresFFmpeg: false, isRemote: true, isExoticRemote: true
        ))
    }
}
