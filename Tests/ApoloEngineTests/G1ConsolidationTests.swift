import XCTest
@testable import ApoloEngine

@MainActor
final class G1ConsolidationTests: XCTestCase {
    func testPrefetchOptionsRemainOptIn() {
        let base = ApoloEngine(
            managesSystemMediaControls: false,
            managesAudioSession: false
        )
        XCTAssertFalse(base.finitePrefetchEnabled)
        XCTAssertFalse(base.finiteBoundedReceiveEnabled)

        let prefetchOnly = ApoloEngine(
            managesSystemMediaControls: false,
            managesAudioSession: false,
            prefetchRemoteRanges: true
        )
        XCTAssertTrue(prefetchOnly.finitePrefetchEnabled)
        XCTAssertFalse(prefetchOnly.finiteBoundedReceiveEnabled)

        let expandedAlone = ApoloEngine(
            managesSystemMediaControls: false,
            managesAudioSession: false,
            expandedRemotePrefetch: true
        )
        XCTAssertFalse(expandedAlone.finitePrefetchEnabled)
        XCTAssertFalse(expandedAlone.finiteBoundedReceiveEnabled)

        let expanded = ApoloEngine(
            managesSystemMediaControls: false,
            managesAudioSession: false,
            prefetchRemoteRanges: true,
            expandedRemotePrefetch: true
        )
        XCTAssertTrue(expanded.finitePrefetchEnabled)
        XCTAssertTrue(expanded.finiteBoundedReceiveEnabled)
    }
}
