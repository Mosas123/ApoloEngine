#if B05_CHECKED_PACKET_TEST
import Foundation
import CoreMedia
import CryptoKit
import XCTest
@testable import ApoloEngine

final class B05CheckedPacketTests: XCTestCase {
    private static func fixture(short: Bool = false) throws -> URL {
        let rate = 48000, n = short ? 12000 : rate * 3
        var data = Data()
        func ascii(_ s: String) { data.append(contentsOf: s.utf8) }
        func integer<T: FixedWidthInteger>(_ x: T) {
            var v = x.littleEndian
            withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
        }
        ascii("RIFF"); integer(UInt32(36+n*4)); ascii("WAVEfmt ")
        integer(UInt32(16)); integer(UInt16(1)); integer(UInt16(2))
        integer(UInt32(rate)); integer(UInt32(rate*4)); integer(UInt16(4)); integer(UInt16(16))
        ascii("data"); integer(UInt32(n*4))
        for i in 0..<n {
            integer(Int16(i%127)*16-375); integer(Int16(i%97)*16-375)
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+".wav")
        try data.write(to: url)
        return url
    }


    func testControl() throws { try run("Control") }
    func testSendAgainOnce() throws { try run("SendAgainOnce") }
    func testSendAgainTwice() throws { try run("SendAgainTwice") }
    func testSendFatalOnce() throws { try run("SendFatalOnce") }
    func testReceiveFatal() throws { try run("ReceiveFatal") }
    func testReceiveEOF() throws { try run("ReceiveEOF") }
    func testFlushAgain() throws { try run("FlushAgain") }
    func testFlushAgainTwice() throws { try run("FlushAgainTwice") }
    func testFlushReceiveFatal() throws { try run("FlushReceiveFatal") }
    func testFlushReceiveAgain() throws { try run("FlushReceiveAgain") }
    func testFlushFatal() throws { try run("FlushFatal") }
    private func run(_ mode: String) throws {
        let url = try Self.fixture(short: true)
        defer { try? FileManager.default.removeItem(at: url) }
        B05PacketSeam.shared.configure(mode)
        let decoder = AudioDecoder()
        decoder.limiterEnabled = false
        try decoder.open(url: url, httpHeaders: [:])
        defer { decoder.close() }
        var frames = 0
        var buffers: [[String: Any]] = []
        var pcm = Data()
        var terminal = "limit"
        var errorText = ""
        do {
            for _ in 0..<1000 {
                guard let buffer = try decoder.readNextBuffer() else { terminal = "eof"; break }
                let n = CMSampleBufferGetNumSamples(buffer)
                let block = try XCTUnwrap(CMSampleBufferGetDataBuffer(buffer))
                let length = CMBlockBufferGetDataLength(block)
                var bytes = Data(count: length)
                let status = bytes.withUnsafeMutableBytes { ptr in
                    CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: ptr.baseAddress!)
                }
                XCTAssertEqual(status, noErr)
                pcm.append(bytes)
                frames += n
                let pts = CMSampleBufferGetPresentationTimeStamp(buffer)
                buffers.append(["frames":n,"ptsValue":pts.value,"ptsScale":pts.timescale,"bytes":length,
                    "sha256":SHA256.hash(data:bytes).map { String(format:"%02x",Int($0)) }.joined()])
            }
        } catch {
            terminal = "throw"; errorText = String(describing:error)
        }
        let beforeRepeat = B05PacketSeam.shared.snapshot().count
        var repeatTerminal = "buffer"
        var repeatError = ""
        do {
            if try decoder.readNextBuffer() == nil { repeatTerminal = "eof" }
        } catch { repeatTerminal = "throw"; repeatError = String(describing:error) }
        let afterRepeat = B05PacketSeam.shared.snapshot().count
        let payload: [String: Any] = ["schema":"B05CheckedPacketTrace.v1","mode":mode,"pid":Int(getpid()),
            "terminal":terminal,"error":errorText,"repeatTerminal":repeatTerminal,"repeatError":repeatError,"repeatEventDelta":afterRepeat-beforeRepeat,"frames":frames,"buffers":buffers,
            "pcmSHA256":SHA256.hash(data:pcm).map { String(format:"%02x",Int($0)) }.joined(),
            "events":B05PacketSeam.shared.snapshot()]
        let data = try JSONSerialization.data(withJSONObject:payload,options:[.sortedKeys])
        let attachment = XCTAttachment(data:data,uniformTypeIdentifier:"public.json")
        attachment.name = "B05CheckedPacketTrace"; attachment.lifetime = .keepAlways; add(attachment)
        XCTAssertNotEqual(terminal,"limit","Diagnostic safety limit reached")
        XCTAssertGreaterThan(frames,0)
    }
}
#endif
