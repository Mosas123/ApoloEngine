import AudioToolbox
import CoreMedia
import Foundation
import XCTest
@testable import ApoloEngine

/// B10.4a: sequential PCM oracle and repeated seeks for conventional Dolby.
/// No JOC, no renderer, and no claim of sample-exact seek.
final class B10DolbyPCMSeekAuditTests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["APOLO_G0_B10_DOLBY_SEEK"] == "1")
    }

    private struct Frame {
        let pts: Int64
        let count: Int
        let pcm: [Float]
    }

    func testMP4() throws { try auditContainer("mp4") }
    func testMatroska() throws { try auditContainer("mkv") }

    private func auditContainer(_ ext: String) throws {
        for (file, codec, channels) in [
            ("eac3-stereo", "eac3", 2),
            ("eac3-surround", "eac3", 6),
            ("ac3-surround", "ac3", 6)
        ] {
            let url = try XCTUnwrap(Bundle.module.url(forResource: file, withExtension: ext, subdirectory: "Fixtures/G0/B10DolbySeek"))
            let stream = try XCTUnwrap(try MediaProbe.probe(url: url).audioTracks.first)
            XCTAssertEqual(stream.codec, codec)
            XCTAssertEqual(stream.channels, channels)
            XCTAssertEqual(stream.sampleRate, 48000)
            XCTAssertFalse(stream.isAtmos)

            let linear = AudioDecoder()
            defer { linear.close() }
            linear.limiterEnabled = false
            try linear.open(url: url, httpHeaders: [:])
            let reference = try drain(linear, channels: channels)
            XCTAssertFalse(reference.isEmpty)
            var byPTS: [Int64: Frame] = [:]
            for frame in reference {
                XCTAssertNil(byPTS.updateValue(frame, forKey: frame.pts), "Duplicate reference timestamp")
            }
            try record([
                "schema": "apolo.b10.dolbyseek.v1", "kind": "linear",
                "file": file, "container": ext, "channels": channels,
                "buffers": reference.count, "samples": reference.reduce(0) { $0 + $1.count },
                "firstPTS": try XCTUnwrap(reference.first).pts,
                "endPTS": try XCTUnwrap(reference.last).pts + Int64(try XCTUnwrap(reference.last).count),
                "maxGapSamples": maxGap(reference)
            ], name: "\(ext)-\(file)-linear")

            let decoder = AudioDecoder()
            defer { decoder.close() }
            decoder.limiterEnabled = false
            try decoder.open(url: url, httpHeaders: [:])
            // Resolve conventional EAC3's initial undecided mode before seek.
            _ = try XCTUnwrap(decoder.readNextBuffer())
            // Deliberately non-monotonic targets, draining to EOF each time.
            for (index, target) in [0.517, 8.777, 0.0, 9.95, 3.217].enumerated() {
                let targetPTS = Int64((target * 48000).rounded())
                let start = DispatchTime.now().uptimeNanoseconds
                do {
                    try decoder.seek(to: target)
                } catch {
                    try record([
                        "schema": "apolo.b10.dolbyseek.v1", "kind": "seek",
                        "file": file, "container": ext, "channels": channels,
                        "index": index, "targetPTS": targetPTS, "seekOK": false,
                        "error": String(describing: error)
                    ], name: "\(ext)-\(file)-\(index)")
                    continue
                }
                let seekMs = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
                let actual = try drain(decoder, channels: channels)
                let expected = reference.filter { $0.pts >= targetPTS }
                var matched = 0
                var unmatched = 0
                var compared = 0
                var exact = 0
                var maxError = Array(repeating: 0.0, count: channels)
                var sumSquares = Array(repeating: 0.0, count: channels)
                var frameCounts = Array(repeating: 0, count: channels)
                var firstMax = 0.0
                for (i, frame) in actual.enumerated() {
                    guard let ref = byPTS[frame.pts], ref.count == frame.count else {
                        unmatched += 1
                        continue
                    }
                    matched += 1
                    // Exclude first 3ms of intentional seek de-click ramp.
                    let skip = i == 0 ? min(144, frame.count) * channels : 0
                    for n in skip..<frame.pcm.count {
                        let error = abs(Double(frame.pcm[n]) - Double(ref.pcm[n]))
                        let channel = n % channels
                        maxError[channel] = max(maxError[channel], error)
                        sumSquares[channel] += error * error
                        frameCounts[channel] += 1
                        compared += 1
                        if error == 0 { exact += 1 }
                        if i == 0 { firstMax = max(firstMax, error) }
                    }
                }
                let rms = (0..<channels).map { c in
                    frameCounts[c] > 0 ? sqrt(sumSquares[c] / Double(frameCounts[c])) : 0
                }
                let endPTS = actual.last.map { $0.pts + Int64($0.count) } ?? -1
                let expectedEnd = expected.last.map { $0.pts + Int64($0.count) } ?? -1
                try record([
                    "schema": "apolo.b10.dolbyseek.v1", "kind": "seek",
                    "file": file, "container": ext, "channels": channels,
                    "index": index, "targetPTS": targetPTS, "seekOK": true, "seekMs": seekMs,
                    "firstPTS": actual.first?.pts ?? -1, "expectedFirstPTS": expected.first?.pts ?? -1,
                    "endPTS": endPTS, "expectedEndPTS": expectedEnd,
                    "buffers": actual.count, "expectedBuffers": expected.count,
                    "samples": actual.reduce(0) { $0 + $1.count },
                    "expectedSamples": expected.reduce(0) { $0 + $1.count },
                    "matchedBuffers": matched, "unmatchedBuffers": unmatched,
                    "maxGapSamples": maxGap(actual), "comparedValues": compared,
                    "exactValues": exact, "maxErrorByChannel": maxError,
                    "rmsByChannel": rms, "firstMaxAfterRamp": firstMax,
                    "exactTimeline": actual.map { $0.pts } == expected.map { $0.pts } && actual.map { $0.count } == expected.map { $0.count }
                ], name: "\(ext)-\(file)-\(index)")
            }
        }
    }

    private func maxGap(_ frames: [Frame]) -> Int64 {
        zip(frames, frames.dropFirst()).map { abs($1.pts - $0.pts - Int64($0.count)) }.max() ?? 0
    }

    private func drain(_ decoder: AudioDecoder, channels: Int) throws -> [Frame] {
        var result: [Frame] = []
        while let sample = try decoder.readNextBuffer() {
            let desc = try XCTUnwrap(CMSampleBufferGetFormatDescription(sample))
            let asbd = try XCTUnwrap(CMAudioFormatDescriptionGetStreamBasicDescription(desc)).pointee
            XCTAssertEqual(asbd.mFormatID, kAudioFormatLinearPCM)
            XCTAssertEqual(asbd.mSampleRate, 48000)
            XCTAssertEqual(Int(asbd.mChannelsPerFrame), channels)
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            XCTAssertTrue(pts.isNumeric)
            let count = CMSampleBufferGetNumSamples(sample)
            XCTAssertGreaterThan(count, 0)
            let block = try XCTUnwrap(CMSampleBufferGetDataBuffer(sample))
            var pcm = [Float](repeating: 0, count: count * channels)
            XCTAssertEqual(CMBlockBufferGetDataLength(block), pcm.count * MemoryLayout<Float>.size)
            let status = pcm.withUnsafeMutableBytes { raw in
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: raw.count, destination: raw.baseAddress!)
            }
            XCTAssertEqual(status, kCMBlockBufferNoErr)
            XCTAssertTrue(pcm.allSatisfy { $0.isFinite })
            result.append(Frame(pts: CMTimeConvertScale(pts, timescale: 48000, method: .roundHalfAwayFromZero).value, count: count, pcm: pcm))
            guard result.count < 1000 else { throw NSError(domain: "B10Unbounded", code: 1) }
        }
        return result
    }

    private func record(_ row: [String: Any], name: String) throws {
        let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]), uniformTypeIdentifier: "public.json")
        attachment.name = "B10-\(name).json"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
