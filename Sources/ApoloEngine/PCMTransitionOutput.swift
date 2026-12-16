import CoreMedia
import Foundation

/// R6.1c: bounded output pipeline from decoded CMSampleBuffers to a PCM
/// renderer. Scratch storage is allocated once; `accept`/`pump` do not allocate.
final class PCMTransitionOutput: @unchecked Sendable {
    let format: PCMTransitionFormat
    let ring: PCMTransitionRing
    let renderer: any PCMTransitionRendering
    private let scratch: UnsafeMutableBufferPointer<Float>
    private let maxPumpFrames: Int

    init(
        format: PCMTransitionFormat = .stereo48k,
        capacityFrames: Int = 4096,
        renderer: any PCMTransitionRendering
    ) {
        precondition(format.isValid, "invalid PCM format")
        self.format = format
        self.renderer = renderer
        self.maxPumpFrames = max(1, capacityFrames)
        self.ring = PCMTransitionRing(format: format, capacityFrames: maxPumpFrames)
        scratch = UnsafeMutableBufferPointer<Float>.allocate(
            capacity: maxPumpFrames * format.channels
        )
        scratch.initialize(repeating: 0)
    }

    deinit {
        scratch.deinitialize()
        scratch.deallocate()
    }

    @discardableResult
    func accept(_ buffer: CMSampleBuffer) -> Int {
        let written = PCMTransitionSampleBridge.copy(from: buffer, into: ring)
        if written > 0 { pump() }
        return written
    }

    @discardableResult
    func accept(samples: [Float]) -> Int {
        let written = samples.withUnsafeBufferPointer { ring.tryWrite($0) }
        if written > 0 { pump() }
        return written
    }

    /// Moves as many whole frames as the renderer accepts. Returns frames
    /// actually handed to the renderer.
    @discardableResult
    func pump() -> Int {
        var total = 0
        while ring.countFrames > 0 {
            guard renderer.canAccept else { break }
            let frames = ring.tryRead(into: scratch, maxFrames: maxPumpFrames)
            guard frames > 0 else { break }
            let samples = UnsafeBufferPointer(
                start: scratch.baseAddress!,
                count: frames * format.channels
            )
            guard renderer.enqueue(samples) else {
                // The renderer refused the chunk. Keep the data in the ring?
                // tryRead already consumed it; this path is a hard failure for
                // R6.1c and must be replaced by a ready-check before enabling.
                break
            }
            total += frames
        }
        return total
    }

    func flush() {
        while ring.countFrames > 0 {
            let frames = ring.tryRead(into: scratch, maxFrames: maxPumpFrames)
            if frames <= 0 { break }
        }
    }

    func play() { renderer.play() }
    func pause() { renderer.pause() }
    func stop() { renderer.stop() }
    var currentTimeSeconds: TimeInterval { renderer.currentTimeSeconds() }
}
