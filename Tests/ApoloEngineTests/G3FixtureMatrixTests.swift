import CoreMedia
import XCTest
@testable import ApoloEngine

final class G3FixtureMatrixTests: XCTestCase {
    private let fixtures = ["flac", "ape", "tta"]

    func testFixtureMatrixDecodesPTS() throws {
        for ext in fixtures {
            let url = try fixtureURL(ext)
            let source = try OpenedSource.open(url: url)
            let track = try XCTUnwrap(source.info.audioTracks.first, "\(ext): no track")
            XCTAssertEqual(track.codec, ext)
            XCTAssertGreaterThan(track.channels, 0)
            XCTAssertGreaterThan(track.sampleRate, 0)
            XCTAssertGreaterThan(source.info.duration, 0)

            let decoder = AudioDecoder()
            try decoder.adopt(source)
            var lastPTS = -Double.infinity
            var samples = 0
            while let buffer = try decoder.readNextBuffer() {
                let pts = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
                XCTAssertTrue(pts.isFinite, "\(ext): non-finite PTS")
                XCTAssertGreaterThanOrEqual(pts, lastPTS - 0.001, "\(ext): PTS backwards")
                lastPTS = pts
                samples += CMSampleBufferGetNumSamples(buffer)
            }
            decoder.close()
            XCTAssertGreaterThan(samples, 0, "\(ext): no samples")
            let seconds = Double(samples) / Double(track.sampleRate)
            XCTAssertEqual(seconds, source.info.duration, accuracy: 0.5, "\(ext): sample count")
        }
    }

    func testFLACAndAPESeek() throws {
        for ext in ["flac", "ape"] {
            let url = try fixtureURL(ext)
            let source = try OpenedSource.open(url: url)
            let decoder = AudioDecoder()
            try decoder.adopt(source)
            let target = source.info.duration * 0.5
            try decoder.seek(to: target)
            let first = try XCTUnwrap(try decoder.readNextBuffer(), "\(ext): no buffer after seek")
            let pts = CMSampleBufferGetPresentationTimeStamp(first).seconds
            XCTAssertEqual(pts, target, accuracy: 1.0, "\(ext): seek PTS")
            decoder.close()
        }
    }

    func testTTASeekKnownGap() throws {
        let url = try fixtureURL("tta")
        let source = try OpenedSource.open(url: url)
        let decoder = AudioDecoder()
        try decoder.adopt(source)
        try decoder.seek(to: source.info.duration * 0.5)
        XCTExpectFailure("B03: TTA seek reports success but yields no PCM") {
            do {
                XCTAssertNotNil(try decoder.readNextBuffer(), "TTA seek")
            } catch {
                XCTFail("TTA seek threw: \(error)")
            }
        }
        decoder.close()
    }

    private func fixtureURL(_ ext: String) throws -> URL {
        try XCTUnwrap(
            Bundle.module.url(forResource: "tone", withExtension: ext, subdirectory: "Fixtures"),
            "missing tone.\(ext)"
        )
    }
}
