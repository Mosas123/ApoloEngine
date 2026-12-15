import XCTest
@testable import ApoloEngine

final class PCMTransitionRendererTests: XCTestCase {
    func testRendererUsesTheSupportedFormat() {
        let renderer = AVAudioEnginePCMRenderer(format: .stereo48k)
        XCTAssertEqual(renderer.format, .stereo48k)
        XCTAssertFalse(renderer.isPlaying)
        XCTAssertEqual(renderer.currentTimeSeconds(), 0)
    }

    func testRendererRejectsPartialFrames() {
        let renderer = AVAudioEnginePCMRenderer(format: .stereo48k)
        let samples: [Float] = [1, 2, 3]
        let accepted = samples.withUnsafeBufferPointer { renderer.enqueue($0) }
        XCTAssertFalse(accepted)
    }
}
