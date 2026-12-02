import AudioToolbox
import CoreMedia
import CryptoKit
import Foundation
import XCTest
@testable import ApoloEngine

// Differential regression only: retain historical PCM observations rather
// than treating pre-existing seek/padding/history behavior as corrected.
final class B10PCMSeekRegressionTests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["APOLO_G0_B10_PCM_SEEK"] == "1")
    }

    func testStereoEC3() throws { try audit("Audio_ID_2ch_128kbps_ddp", "ec3") }
    func testStereoMP4() throws { try audit("Audio_ID_2ch_128kbps_ddp", "mp4") }
    func testStereoTS() throws { try audit("Audio_ID_2ch_128kbps_ddp", "ts") }
    func testSurroundEC3() throws { try audit("Audio_ID_6ch_256kbps_ddp", "ec3") }
    func testSurroundMP4() throws { try audit("Audio_ID_6ch_256kbps_ddp", "mp4") }
    func testSurroundTS() throws { try audit("Audio_ID_6ch_256kbps_ddp", "ts") }

    private func pcmBytes(_ sample: CMSampleBuffer) throws -> Data {
        let format = try XCTUnwrap(CMSampleBufferGetFormatDescription(sample))
        let asbd = try XCTUnwrap(CMAudioFormatDescriptionGetStreamBasicDescription(format)).pointee
        XCTAssertEqual(asbd.mFormatID, kAudioFormatLinearPCM)
        XCTAssertEqual(asbd.mSampleRate, 48_000)
        let block = try XCTUnwrap(CMSampleBufferGetDataBuffer(sample))
        let n = CMBlockBufferGetDataLength(block)
        guard n > 0 else { throw ApoloError.unsupportedFormat }
        var data = Data(count: n)
        let code = data.withUnsafeMutableBytes { raw in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: n, destination: raw.baseAddress!)
        }
        guard code == kCMBlockBufferNoErr else { throw ApoloError.unsupportedFormat }
        return data
    }

    private func stamp(_ time: CMTime) -> String {
        "\(time.value)/\(time.timescale)/\(time.flags.rawValue)"
    }

    private func audit(_ name: String, _ ext: String) throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: ext, subdirectory: "Fixtures/G0Dolby"))
        let decoder = AudioDecoder()
        decoder.limiterEnabled = false
        try decoder.open(url: url, httpHeaders: [:])
        defer { decoder.close() }
        let warm = try XCTUnwrap(decoder.readNextBuffer())
        let warmData = try pcmBytes(warm)
        XCTAssertGreaterThan(warmData.count, 0)
        let origin = CMSampleBufferGetPresentationTimeStamp(warm).seconds
        XCTAssertTrue(origin.isFinite)
        let warmHash = SHA256.hash(data: warmData).map { String(format: "%02x", $0) }.joined()
        print("G0_B10_PCM_WARM name=\(name) ext=\(ext) pts=\(stamp(CMSampleBufferGetPresentationTimeStamp(warm))) frames=\(CMSampleBufferGetNumSamples(warm)) hash=\(warmHash)")
        let phases: [(String, Double)] = [("forward", 8.777), ("backward", 0.517), ("origin", 0), ("tail", 31.80), ("restart", 3.217)]
        for (phase, target) in phases {
            var digest = SHA256()
            var buffers = 0, frames = 0, bytes = 0
            var first = "none", last = "none", eof = false, failure = "none"
            do {
                try decoder.seek(to: origin + target)
                while buffers < 16 {
                    guard let sample = try decoder.readNextBuffer() else { eof = true; break }
                    let data = try pcmBytes(sample)
                    let pts = stamp(CMSampleBufferGetPresentationTimeStamp(sample))
                    let duration = stamp(CMSampleBufferGetDuration(sample))
                    let n = CMSampleBufferGetNumSamples(sample)
                    if buffers == 0 { first = pts }
                    last = pts
                    digest.update(data: Data("\(pts)|\(duration)|\(n)|\(data.count)|".utf8))
                    digest.update(data: data)
                    buffers += 1
                    frames += n
                    bytes += data.count
                }
            } catch {
                failure = String(describing: error).replacingOccurrences(of: " ", with: "_")
            }
            let hash = digest.finalize().map { String(format: "%02x", $0) }.joined()
            print("G0_B10_PCM_SEEK name=\(name) ext=\(ext) phase=\(phase) count=\(buffers) frames=\(frames) bytes=\(bytes) first=\(first) last=\(last) eof=\(eof) error=\(failure) hash=\(hash)")
        }
    }
}
