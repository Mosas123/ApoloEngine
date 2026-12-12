import AudioToolbox
import CoreMedia
import CryptoKit
import Foundation
import XCTest
@testable import ApoloEngine

// Dependency-only A/B. Observe known seek limitations; do not change decoder policy.
final class A2ConsumerABTests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["APOLO_G0_A2_CONSUMER"] == "1")
    }

    func testVorbisMono48() throws { try audit("vorbis-mono48", "ogg", 48000, 1) }
    func testVorbisStereo44() throws { try audit("vorbis-stereo44", "ogg", 44100, 2) }
    func testFLAC() throws { try audit("flac-stereo48", "flac", 48000, 2) }
    func testAAC() throws { try audit("aac-stereo44", "m4a", 44100, 2) }
    func testEC3PCM() throws { try audit("Audio_ID_2ch_128kbps_ddp", "ec3", 48000, 2) }
    func testJOCElementary() throws { try audit("Audio_ID_special_6ch_640kbps_ddp_joc", "ec3", 48000, 6, joc: true) }
    func testJOCMP4() throws { try audit("Audio_ID_special_6ch_640kbps_ddp_joc", "mp4", 48000, 6, joc: true) }

    private func hex<D: Sequence>(_ data: D) -> String where D.Element == UInt8 {
        data.map { String(format: "%02x", $0) }.joined()
    }

    private func stamp(_ time: CMTime) -> String {
        "\(time.value)/\(time.timescale)/\(time.flags.rawValue)"
    }

    private func audit(_ name: String, _ ext: String, _ rate: Double, _ channels: UInt32, joc: Bool = false) throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: ext, subdirectory: "Fixtures/A2Consumer"))
        let decoder = AudioDecoder()
        decoder.limiterEnabled = false
        try decoder.open(url: url, httpHeaders: [:])
        defer { decoder.close() }
        let phases: [(String, Double?, Int)] = [
            ("sequential", nil, 20000), ("forward", 1.2, 16),
            ("backward", 0.3, 16), ("origin", 0, 16)
        ]
        for (phase, target, limit) in phases {
            var hash = SHA256()
            var packetHash = SHA256()
            var buffers = 0, frames = 0, bytes = 0
            var first = "none", last = "none", eof = false, failure = "none"
            do {
                if let target { try decoder.seek(to: target) }
                while buffers < limit {
                    guard let sample = try decoder.readNextBuffer() else { eof = true; break }
                    let format = try XCTUnwrap(CMSampleBufferGetFormatDescription(sample))
                    let asbd = try XCTUnwrap(CMAudioFormatDescriptionGetStreamBasicDescription(format)).pointee
                    XCTAssertEqual(asbd.mFormatID, joc ? kAudioFormatEnhancedAC3 : kAudioFormatLinearPCM)
                    XCTAssertEqual(asbd.mSampleRate, rate)
                    XCTAssertEqual(asbd.mChannelsPerFrame, channels)
                    let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                    let duration = CMSampleBufferGetDuration(sample)
                    XCTAssertTrue(pts.isNumeric)
                    let count = CMSampleBufferGetNumSamples(sample)
                    XCTAssertGreaterThan(count, 0)
                    let block = try XCTUnwrap(CMSampleBufferGetDataBuffer(sample))
                    let length = CMBlockBufferGetDataLength(block)
                    guard length > 0 else { throw ApoloError.unsupportedFormat }
                    var data = Data(count: length)
                    let status = data.withUnsafeMutableBytes { raw in
                        CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: raw.baseAddress!)
                    }
                    guard status == kCMBlockBufferNoErr else { throw ApoloError.unsupportedFormat }
                    var cookie = "none"
                    if joc {
                        XCTAssertEqual(count, 1)
                        var size = 0
                        let pointer = try XCTUnwrap(CMAudioFormatDescriptionGetMagicCookie(format, sizeOut: &size))
                        guard size >= 8 else { throw ApoloError.unsupportedFormat }
                        let box = Data(bytes: pointer, count: size)
                        XCTAssertEqual(box.subdata(in: 4..<8), Data("dec3".utf8))
                        XCTAssertEqual(hex(box.dropFirst(8)), "1400200f000107")
                        cookie = hex(box)
                        var n = UInt32(length).bigEndian
                        withUnsafeBytes(of: &n) { packetHash.update(data: Data($0)) }
                        packetHash.update(data: Data(SHA256.hash(data: data)))
                    }
                    let time = stamp(pts)
                    if buffers == 0 { first = time }
                    last = time
                    hash.update(data: Data("\(time)|\(stamp(duration))|\(count)|\(length)|\(asbd.mFormatID)|\(asbd.mFormatFlags)|\(cookie)|".utf8))
                    hash.update(data: data)
                    buffers += 1
                    frames += count
                    bytes += length
                }
            } catch {
                failure = String(describing: error).replacingOccurrences(of: " ", with: "_")
            }
            let digest = hex(hash.finalize())
            let payload = joc ? hex(packetHash.finalize()) : "none"
            print("A2_CONSUMER name=\(name) ext=\(ext) phase=\(phase) buffers=\(buffers) frames=\(frames) bytes=\(bytes) first=\(first) last=\(last) eof=\(eof) error=\(failure) hash=\(digest) payload=\(payload)")
            if phase == "sequential" {
                XCTAssertTrue(eof)
                XCTAssertEqual(failure, "none")
                XCTAssertGreaterThan(frames, 0)
                if joc {
                    XCTAssertEqual(buffers, 627)
                    XCTAssertEqual(payload, "3a27b8533526610795d34200a16c3fdd373f1ce662eda89e3ba1281399eee066")
                }
            }
        }
    }
}
