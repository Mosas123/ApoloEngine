import XCTest
@testable import ApoloEngine

final class PCMHostAudioOutputTests: XCTestCase {
    func testPCMHostOutputStartsWithSupportedFormat() {
        let output = PCMHostAudioOutput(format: .stereo48k)
        XCTAssertEqual(output.format, .stereo48k)
        XCTAssertTrue(output.isReadyForMoreMediaData)
        XCTAssertEqual(output.rate, 0)
        XCTAssertNil(output.observeAutomaticFlushes { _ in })
    }
}
