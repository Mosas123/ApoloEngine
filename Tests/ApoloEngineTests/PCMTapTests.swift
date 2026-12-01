import AudioToolbox
import CoreMedia
import XCTest
@testable import ApoloEngine

final class PCMTapTests: XCTestCase {
    /// What a handler received, behind a lock (the handler is @Sendable).
    private final class Received: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var samples: [Float] = []
        private(set) var format: ApoloPCMFormat?
        private(set) var source: URL?
        private(set) var calls = 0

        func record(_ buffer: UnsafeBufferPointer<Float>, _ format: ApoloPCMFormat, _ source: URL?) {
            lock.lock()
            samples.append(contentsOf: buffer)
            self.format = format
            self.source = source
            calls += 1
            lock.unlock()
        }
    }

    func testInterleavedFloatBufferReachesTheHandler() throws {
        let tap = PCMTap()
        let received = Received()
        tap.setHandler { buffer, format, source in received.record(buffer, format, source) }
        XCTAssertTrue(tap.isActive)

        let values: [Float] = [0.1, -0.1, 0.2, -0.2, 0.3, -0.3, 0.4, -0.4]
        let buffer = try XCTUnwrap(Self.sampleBuffer(values, channels: 2, sampleRate: 44_100))
        let source = URL(string: "https://example.com/song.webm")
        tap.deliver(buffer, source: source)

        XCTAssertEqual(received.calls, 1)
        XCTAssertEqual(received.samples, values)
        XCTAssertEqual(received.format, ApoloPCMFormat(channels: 2, sampleRate: 44_100))
        XCTAssertEqual(received.source, source)
    }

    func testNoHandlerCostsNothingAndDeliversNothing() throws {
        let tap = PCMTap()
        XCTAssertFalse(tap.isActive)
        let buffer = try XCTUnwrap(Self.sampleBuffer([0.5, 0.5], channels: 1, sampleRate: 48_000))
        tap.deliver(buffer, source: nil)

        let received = Received()
        tap.setHandler { buffer, format, source in received.record(buffer, format, source) }
        tap.setHandler(nil)
        tap.deliver(buffer, source: nil)
        XCTAssertEqual(received.calls, 0)
    }

    func testOnlyInterleavedFloat32IsHandedOver() {
        var format = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        XCTAssertEqual(PCMTap.interleavedFloatFormat(format), ApoloPCMFormat(channels: 2, sampleRate: 48_000))

        format.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsNonInterleaved
        XCTAssertNil(PCMTap.interleavedFloatFormat(format), "planar")

        format.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked
        format.mBitsPerChannel = 16
        XCTAssertNil(PCMTap.interleavedFloatFormat(format), "integer")
    }

    /// An interleaved Float32 sample buffer, like the decoder enqueues.
    private static func sampleBuffer(_ values: [Float], channels: Int, sampleRate: Double) -> CMSampleBuffer? {
        let bytesPerFrame = UInt32(channels * MemoryLayout<Float>.size)
        var format = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: bytesPerFrame,
            mFramesPerPacket: 1,
            mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var description: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &format,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &description
        ) == noErr, let description else { return nil }

        let byteCount = values.count * MemoryLayout<Float>.size
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block
        ) == kCMBlockBufferNoErr, let block else { return nil }
        let copied = values.withUnsafeBytes { bytes -> OSStatus in
            guard let base = bytes.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: block,
                offsetIntoDestination: 0,
                dataLength: byteCount
            )
        }
        guard copied == kCMBlockBufferNoErr else { return nil }

        var buffer: CMSampleBuffer?
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: description,
            sampleCount: values.count / channels,
            presentationTimeStamp: .zero,
            packetDescriptions: nil,
            sampleBufferOut: &buffer
        ) == noErr else { return nil }
        return buffer
    }
}
