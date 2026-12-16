import CoreMedia
import XCTest
@testable import ApoloEngine

final class PCMTransitionOutputTests: XCTestCase {
    private final class FakeRenderer: PCMTransitionRendering, @unchecked Sendable {
        let format: PCMTransitionFormat
        var isPlaying = false
        var enqueued: [Float] = []
        var refused = false
        var canAccept: Bool { !refused }

        init(format: PCMTransitionFormat = .stereo48k) { self.format = format }

        func prepare() throws {}
        func enqueue(_ samples: UnsafeBufferPointer<Float>) -> Bool {
            if refused { return false }
            enqueued.append(contentsOf: samples)
            return true
        }
        func play() { isPlaying = true }
        func pause() { isPlaying = false }
        func stop() { isPlaying = false }
        func currentTimeSeconds() -> TimeInterval { 1.5 }
    }

    func testOutputMovesDecodedSamplesIntoRenderer() throws {
        let samples: [Float] = [0.25, -0.25, 0.5, -0.5]
        let buffer = try makePCMBuffer(samples: samples)
        let renderer = FakeRenderer()
        let output = PCMTransitionOutput(renderer: renderer)
        XCTAssertEqual(output.accept(buffer), 2)
        XCTAssertEqual(renderer.enqueued, samples)
        XCTAssertEqual(output.ring.countFrames, 0)
        output.play()
        XCTAssertTrue(renderer.isPlaying)
        XCTAssertEqual(output.currentTimeSeconds, 1.5)
    }

    func testOutputSoakRepeatedBuffersLeavesNoResidue() throws {
        let renderer = FakeRenderer()
        let output = PCMTransitionOutput(renderer: renderer)
        let samples: [Float] = [0.25, -0.25, 0.5, -0.5]
        let buffer = try makePCMBuffer(samples: samples)
        for _ in 0 ..< 200 {
            XCTAssertEqual(output.accept(buffer), 2)
            XCTAssertEqual(output.ring.countFrames, 0)
        }
        XCTAssertEqual(renderer.enqueued.count, 200 * samples.count)
    }

    func testRefusedRendererLeavesRingBounded() throws {
        let renderer = FakeRenderer()
        renderer.refused = true
        let output = PCMTransitionOutput(renderer: renderer)
        let samples: [Float] = [0.1, 0.2, 0.3, 0.4]
        let buffer = try makePCMBuffer(samples: samples)
        XCTAssertEqual(output.accept(buffer), 2)
        XCTAssertEqual(output.ring.countFrames, 2)
    }

    private func makePCMBuffer(samples: [Float]) throws -> CMSampleBuffer {
        var asbd = AudioStreamBasicDescription(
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
        var description: CMAudioFormatDescription?
        XCTAssertEqual(
            CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                asbd: &asbd,
                layoutSize: 0,
                layout: nil,
                magicCookieSize: 0,
                magicCookie: nil,
                extensions: nil,
                formatDescriptionOut: &description
            ),
            noErr
        )
        var block: CMBlockBuffer?
        let data = samples
        let byteCount = samples.count * MemoryLayout<Float>.size
        let raw = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: MemoryLayout<Float>.alignment)
        data.withUnsafeBytes { raw.copyMemory(from: $0.baseAddress!, byteCount: byteCount) }
        XCTAssertEqual(
            CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: raw,
                blockLength: byteCount,
                blockAllocator: kCFAllocatorNull,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: byteCount,
                flags: 0,
                blockBufferOut: &block
            ),
            kCMBlockBufferNoErr
        )
        var sampleBuffer: CMSampleBuffer?
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 48_000),
            presentationTimeStamp: .zero,
            decodeTimeStamp: .invalid
        )
        XCTAssertEqual(
            CMSampleBufferCreate(
                allocator: kCFAllocatorDefault,
                dataBuffer: block,
                dataReady: true,
                makeDataReadyCallback: nil,
                refcon: nil,
                formatDescription: description,
                sampleCount: samples.count / 2,
                sampleTimingEntryCount: 1,
                sampleTimingArray: &timing,
                sampleSizeEntryCount: 0,
                sampleSizeArray: nil,
                sampleBufferOut: &sampleBuffer
            ),
            noErr
        )
        return try XCTUnwrap(sampleBuffer)
    }
}
