import CoreMedia
import XCTest
@testable import ApoloEngine

final class G3FixtureMatrixTests: XCTestCase {
    private let fixtures: [(String, String)] = [
        ("tone", "flac"),
        ("tone", "ape"),
        ("tone", "tta")
    ]

    func testFixtureMatrixDecodesPTSAndSeeks() throws {
        for (name, ext) in fixtures {
            let url = try XCTUnwrap(
                Bundle.module.url(forResource: name, withExtension: ext, subdirectory: "Fixtures"),
                "missing fixture \(name).\(ext)"
            )
            let source = try OpenedSource.open(url: url)
            let track = try XCTUnwrap(source.info.audioTracks.first, "\(ext): no audio track")
            XCTAssertEqual(track.codec, ext, "\(ext): codec")
            XCTAssertGreaterThan(track.channels, 0, "\(ext): channels")
            XCTAssertGreaterThan(track.sampleRate, 0, "\(ext): sample rate")
            XCTAssertGreaterThan(source.info.duration, 0, "\(ext): duration")

            let decoder = AudioDecoder()
            try decoder.adopt(source)
            var lastPTS = -Double.infinity
            var samples = 0
            while let buffer = try decoder.readNextBuffer() {
                let pts = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
                XCTAssertTrue(pts.isFinite, "\(ext): non-finite PTS")
                XCTAssertGreaterThanOrEqual(pts, lastPTS - 0.001, "\(ext): PTS went backwards")
                lastPTS = pts
                samples += CMSampleBufferGetNumSamples(buffer)
                if samples > track.sampleRate * 30 { break }
            }
            decoder.close()
            XCTAssertGreaterThan(samples, 0, "\(ext): no samples")
            let decodedSeconds = Double(samples) / Double(track.sampleRate)
            XCTAssertEqual(decodedSeconds, source.info.duration, accuracy: 0.5, "\(ext): sample count")

            let seekSource = try OpenedSource.open(url: url)
            let seekDecoder = AudioDecoder()
            try seekDecoder.adopt(seekSource)
            let target = source.info.duration * 0.5
            try seekDecoder.seek(to: target)
            let first = try XCTUnwrap(try seekDecoder.readNextBuffer(), "\(ext): no buffer after seek")
            let seekPTS = CMSampleBufferGetPresentationTimeStamp(first).seconds
            XCTAssertEqual(seekPTS, target, accuracy: 1.0, "\(ext): seek PTS")
            seekDecoder.close()
        }
    }
}
