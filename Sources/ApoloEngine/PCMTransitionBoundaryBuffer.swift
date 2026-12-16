import Foundation

/// R6.2c reference boundary buffer: keeps the last 8 ms of outgoing PCM
/// unscheduled so a transition decision can fade or pass it without losing
/// samples. Not wired into PCMHostAudioOutput yet.
final class PCMTransitionBoundaryBuffer {
    let format: PCMTransitionFormat
    private let tailFrames: Int
    private var held: [Float] = []

    init(format: PCMTransitionFormat = .stereo48k, tailMilliseconds: Double = 8.0) {
        self.format = format
        self.tailFrames = max(
            1,
            Int((Double(format.sampleRate) * tailMilliseconds / 1000.0).rounded())
        )
    }

    var heldFrames: Int {
        format.channels > 0 ? held.count / format.channels : 0
    }

    /// Returns PCM that is safe to schedule immediately while retaining the
    /// final tail for a possible boundary operation.
    @discardableResult
    func pushOutgoing(_ samples: UnsafeBufferPointer<Float>) -> [Float] {
        guard format.isValid, samples.count % format.channels == 0 else { return [] }
        let combined = held + Array(samples)
        let keep = min(tailFrames * format.channels, combined.count)
        let emitCount = combined.count - keep
        held = keep > 0 ? Array(combined.suffix(keep)) : []
        return Array(combined.prefix(emitCount))
    }

    func takeTail() -> [Float] {
        let tail = held
        held = []
        return tail
    }

    func clear() {
        held = []
    }

    /// Applies the selected boundary operation to the held tail and the first
    /// input head. Returns the outgoing tail and incoming head after edits.
    func apply(
        tail: [Float],
        incomingHead: [Float],
        policy: BoundaryPolicy
    ) -> (outgoingTail: [Float], incomingHead: [Float])? {
        switch policy {
        case .albumExact:
            return (tail, incomingHead)
        case .emergencyMicrofade:
            guard let joined = PCMTransitionBoundary.emergencyMicrofade(
                outgoing: tail,
                incoming: incomingHead,
                format: format
            ) else { return nil }
            return (
                Array(joined.prefix(tail.count)),
                Array(joined.dropFirst(tail.count))
            )
        default:
            return nil
        }
    }
}
