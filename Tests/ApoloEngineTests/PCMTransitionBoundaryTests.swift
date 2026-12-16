import XCTest
@testable import ApoloEngine

final class PCMTransitionBoundaryTests: XCTestCase {
    private let format = PCMTransitionFormat.stereo48k

    func testAlbumExactDoesNotEditSamples() throws {
        let outgoing: [Float] = [0.1, 0.1, 0.2, 0.2]
        let incoming: [Float] = [0.3, 0.3, 0.4, 0.4]
        let joined = try XCTUnwrap(PCMTransitionBoundary.albumExact(
            outgoing: outgoing,
            incoming: incoming,
            format: format
        ))
        XCTAssertEqual(joined, outgoing + incoming)
    }

    func testEmergencyFadesTailAndHead() throws {
        let frames = 480 // 10 ms at 48 kHz
        let outgoing = [Float](repeating: 0.8, count: frames * 2)
        let incoming = [Float](repeating: 0.8, count: frames * 2)
        let joined = try XCTUnwrap(PCMTransitionBoundary.emergencyMicrofade(
            outgoing: outgoing,
            incoming: incoming,
            format: format,
            fadeMilliseconds: 8
        ))
        XCTAssertEqual(joined.count, (frames * 2) * 2)
        // Last sample of the outgoing part is faded to ~zero.
        XCTAssertEqual(abs(joined[(frames * 2 - 1) * 2]), 0, accuracy: 0.02)
        // First sample of incoming is faded from zero.
        XCTAssertEqual(abs(joined[frames * 2 * 2]), 0, accuracy: 0.001)
    }

    func testEmergencyRejectsOutOfRangeFade() {
        XCTAssertNil(PCMTransitionBoundary.emergencyMicrofade(
            outgoing: [0, 0], incoming: [0, 0], format: format, fadeMilliseconds: 11
        ))
        XCTAssertNil(PCMTransitionBoundary.emergencyMicrofade(
            outgoing: [0, 0], incoming: [0, 0], format: format, fadeMilliseconds: 1
        ))
    }
}
