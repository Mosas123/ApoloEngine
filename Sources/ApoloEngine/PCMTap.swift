import AudioToolbox
import CoreMedia
import Foundation

/// The layout of the samples handed to a PCM handler.
public struct ApoloPCMFormat: Sendable, Equatable {
    /// Interleaved channels in the buffer (1 when only the first channel of
    /// planar audio is handed over).
    public let channels: Int
    public let sampleRate: Double

    public init(channels: Int, sampleRate: Double) {
        self.channels = channels
        self.sampleRate = sampleRate
    }
}

/// Read-only access to the decoded audio of what plays, for analysis (a
/// genre or energy model). Called with a borrowed view of Float32 samples:
/// copy what you need before returning; the pointer is invalid afterwards.
/// `source` is the URL of the track the samples belong to.
///
/// It may run on the decoder queue or on AVPlayer's audio processing
/// thread: it must be thread-safe, never block and return quickly. It never
/// changes what plays.
public typealias ApoloPCMHandler = @Sendable (
    _ samples: UnsafeBufferPointer<Float>,
    _ format: ApoloPCMFormat,
    _ source: URL?
) -> Void

/// Holds the app's PCM handler and hands it the decoded audio of both
/// routes. With no handler set it costs one lock per buffer.
final class PCMTap: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: ApoloPCMHandler?

    func setHandler(_ newHandler: ApoloPCMHandler?) {
        lock.lock()
        handler = newHandler
        lock.unlock()
    }

    var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return handler != nil
    }

    func deliver(_ samples: UnsafeBufferPointer<Float>, format: ApoloPCMFormat, source: URL?) {
        lock.lock()
        let callback = handler
        lock.unlock()
        guard let callback, !samples.isEmpty, format.channels > 0, format.sampleRate > 0 else { return }
        callback(samples, format, source)
    }

    /// An interleaved Float32 sample buffer, as the libavcodec route
    /// enqueues it. Anything else is skipped.
    func deliver(_ buffer: CMSampleBuffer, source: URL?) {
        guard isActive,
              let description = CMSampleBufferGetFormatDescription(buffer),
              let format = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
              let block = CMSampleBufferGetDataBuffer(buffer) else { return }
        guard let pcmFormat = Self.interleavedFloatFormat(format) else { return }

        let length = CMBlockBufferGetDataLength(block)
        guard length > 0, CMBlockBufferIsRangeContiguous(block, atOffset: 0, length: length) else { return }
        var pointer: UnsafeMutablePointer<CChar>?
        let status = CMBlockBufferGetDataPointer(
            block,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: nil,
            dataPointerOut: &pointer
        )
        guard status == kCMBlockBufferNoErr, let pointer else { return }
        let count = length / MemoryLayout<Float>.size
        pointer.withMemoryRebound(to: Float.self, capacity: count) { floats in
            deliver(UnsafeBufferPointer(start: floats, count: count), format: pcmFormat, source: source)
        }
    }

    /// The format of interleaved 32-bit float audio, or nil for anything else.
    static func interleavedFloatFormat(_ format: AudioStreamBasicDescription) -> ApoloPCMFormat? {
        let isFloat = (format.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isPlanar = (format.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        guard format.mFormatID == kAudioFormatLinearPCM, isFloat, !isPlanar,
              format.mBitsPerChannel == 32, format.mChannelsPerFrame > 0, format.mSampleRate > 0 else {
            return nil
        }
        return ApoloPCMFormat(channels: Int(format.mChannelsPerFrame), sampleRate: format.mSampleRate)
    }
}
