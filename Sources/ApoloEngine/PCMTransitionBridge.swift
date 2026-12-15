import CoreMedia
import Foundation

/// R6.1b bridge: copy one decoded Float32 interleaved PCM sample buffer into
/// the fixed PCM transition ring without allocating. Decoder buffers produced
/// by AudioDecoder use packed Float32 with channels*4 bytes per frame.
enum PCMTransitionSampleBridge {
    @discardableResult
    static func copy(from buffer: CMSampleBuffer, into ring: PCMTransitionRing) -> Int {
        guard CMSampleBufferDataIsReady(buffer),
              let block = CMSampleBufferGetDataBuffer(buffer) else { return 0 }
        let length = CMBlockBufferGetDataLength(block)
        guard length > 0, length % MemoryLayout<Float>.size == 0 else { return 0 }
        var lengthAtOffset = 0
        var totalLength = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        let status = CMBlockBufferGetDataPointer(
            block,
            atOffset: 0,
            lengthAtOffsetOut: &lengthAtOffset,
            totalLengthOut: &totalLength,
            dataPointerOut: &dataPointer
        )
        guard status == kCMBlockBufferNoErr,
              let dataPointer,
              totalLength == length,
              lengthAtOffset == length else { return 0 }
        let raw = UnsafeRawPointer(dataPointer)
        guard Int(bitPattern: raw) % MemoryLayout<Float>.alignment == 0 else { return 0 }
        let floats = UnsafeBufferPointer(
            start: raw.assumingMemoryBound(to: Float.self),
            count: length / MemoryLayout<Float>.size
        )
        return ring.tryWrite(floats)
    }
}
