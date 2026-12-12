import CoreMedia
import XCTest
@testable import ApoloEngine

final class G3FixtureMatrixTests: XCTestCase {
    private struct Fixture {
        let file: String
        let ext: String
        let codec: String
    }

    private let fixtures = [
        Fixture(file: "tone", ext: "flac", codec: "flac"),
        Fixture(file: "tone", ext: "ape", codec: "ape"),
        Fixture(file: "tone", ext: "tta", codec: "tta"),
        Fixture(file: "tone_alac", ext: "m4a", codec: "alac"),
        Fixture(file: "tone_aac", ext: "m4a", codec: "aac"),
        Fixture(file: "tone_opus", ext: "opus", codec: "opus"),
        Fixture(file: "tone_wav", ext: "wav", codec: "pcm_s16le"),
        Fixture(file: "tone_mp3", ext: "mp3", codec: "mp3"),
        Fixture(file: "tone_wma", ext: "wma", codec: "wmav2")
    ]

    func testFixtureMatrixDecodesPTS() throws {
        for fixture in fixtures {
            let ext = fixture.ext
            let url = try fixtureURL(fixture.file, ext: ext)
            let source = try OpenedSource.open(url: url)
            let track = try XCTUnwrap(source.info.audioTracks.first, "\(ext): no track")
            XCTAssertEqual(track.codec, fixture.codec)
            XCTAssertGreaterThan(track.channels, 0)
            XCTAssertGreaterThan(track.sampleRate, 0)
            XCTAssertGreaterThan(source.info.duration, 0)

            let decoder = AudioDecoder()
            try decoder.adopt(source)
            var lastPTS = -Double.infinity
            var samples = 0
            var ptsValues: [Double] = []
            while let buffer = try decoder.readNextBuffer() {
                let pts = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
                ptsValues.append(pts)
                XCTAssertTrue(pts.isFinite, "\(ext): non-finite PTS")
                XCTAssertGreaterThanOrEqual(pts, lastPTS - 0.001, "\(ext): PTS backwards")
                lastPTS = pts
                samples += CMSampleBufferGetNumSamples(buffer)
            }
            if ext == "wma" { print("G3_WMA_PTS \(ptsValues)") }
            decoder.close()
            XCTAssertGreaterThan(samples, 0, "\(ext): no samples")
            let seconds = Double(samples) / Double(track.sampleRate)
            XCTAssertEqual(seconds, source.info.duration, accuracy: 0.5, "\(ext): sample count")
        }
    }

    func testCommonFormatsSeek() throws {
        for fixture in fixtures where fixture.ext != "tta" {
            let ext = fixture.ext
            let url = try fixtureURL(fixture.file, ext: ext)
            let source = try OpenedSource.open(url: url)
            let decoder = AudioDecoder()
            try decoder.adopt(source)
            let target = source.info.duration * 0.5
            try decoder.seek(to: target)
            let first = try XCTUnwrap(try decoder.readNextBuffer(), "\(ext): no buffer after seek")
            let pts = CMSampleBufferGetPresentationTimeStamp(first).seconds
            XCTAssertEqual(pts, target, accuracy: 0.5, "\(ext): seek PTS")
            decoder.close()
        }
    }

    func testGaplessTimelineContinuesAcrossDecoders() throws {
        let gapless = fixtures.filter {
            ["flac", "alac", "wav", "ape", "tta"].contains($0.ext)
        }
        for fixture in gapless {
            let url = try fixtureURL(fixture.file, ext: fixture.ext)
            let firstSource = try OpenedSource.open(url: url)
            let firstTrack = try XCTUnwrap(firstSource.info.audioTracks.first)
            let firstDecoder = AudioDecoder()
            try firstDecoder.adopt(firstSource)
            var firstSamples = 0
            while let buffer = try firstDecoder.readNextBuffer() {
                firstSamples += CMSampleBufferGetNumSamples(buffer)
            }
            firstDecoder.close()
            XCTAssertGreaterThan(firstSamples, 0, "\(fixture.ext): no samples")
            let end = Double(firstSamples) / Double(firstTrack.sampleRate)

            let secondSource = try OpenedSource.open(url: url)
            let secondDecoder = AudioDecoder()
            secondDecoder.startOffsetSeconds = end
            try secondDecoder.adopt(secondSource)
            let first = try XCTUnwrap(
                try secondDecoder.readNextBuffer(),
                "\(fixture.ext): no buffer for gapless follow-up"
            )
            let pts = CMSampleBufferGetPresentationTimeStamp(first).seconds
            XCTAssertEqual(pts, end, accuracy: 0.05, "\(fixture.ext): gapless PTS")
            secondDecoder.close()
        }
    }

    func testTTASeek() throws {
        let url = try fixtureURL("tone", ext: "tta")
        let source = try OpenedSource.open(url: url)
        let decoder = AudioDecoder()
        try decoder.adopt(source)
        let target = source.info.duration * 0.5
        try decoder.seek(to: target)
        let first = try XCTUnwrap(try decoder.readNextBuffer(), "TTA seek")
        let pts = CMSampleBufferGetPresentationTimeStamp(first).seconds
        XCTAssertEqual(pts, target, accuracy: 0.5, "TTA seek PTS")
        decoder.close()
    }

    private func fixtureURL(_ file: String, ext: String) throws -> URL {
        try XCTUnwrap(
            Bundle.module.url(forResource: file, withExtension: ext, subdirectory: "Fixtures"),
            "missing \(file).\(ext)"
        )
    }
}
