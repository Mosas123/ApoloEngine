import Foundation

/// R6.2b reference boundary renderer for the one supported PCM format.
/// It performs only the boundary operation selected by the R4 planner; it is
/// not wired to the host yet.
enum PCMTransitionBoundary {
    /// Album exact: no edits, no overlap, no gap.
    static func albumExact(
        outgoing: [Float],
        incoming: [Float],
        format: PCMTransitionFormat = .stereo48k
    ) -> [Float]? {
        guard format.isValid,
              outgoing.count % format.channels == 0,
              incoming.count % format.channels == 0 else { return nil }
        return outgoing + incoming
    }

    /// Emergency 2–10 ms micro-fade. Outgoing tail fades out to silence and
    /// incoming head fades in; no samples are invented and the result keeps
    /// the incoming start aligned.
    static func emergencyMicrofade(
        outgoing: [Float],
        incoming: [Float],
        format: PCMTransitionFormat = .stereo48k,
        fadeMilliseconds: Double = 8.0
    ) -> [Float]? {
        guard format.isValid,
              outgoing.count % format.channels == 0,
              incoming.count % format.channels == 0 else { return nil }
        guard fadeMilliseconds >= 2, fadeMilliseconds <= 10 else { return nil }
        let fadeFrames = min(
            Int((Double(format.sampleRate) * fadeMilliseconds / 1000.0).rounded()),
            outgoing.count / format.channels,
            incoming.count / format.channels
        )
        guard fadeFrames >= 2 else { return outlet(outgoing, incoming, format) }
        var out = outgoing
        var inc = incoming
        let channels = format.channels
        for frame in 0 ..< fadeFrames {
            let t = Double(frame) / Double(fadeFrames - 1)
            let fadeOut = Float(cos(t * Double.pi / 2))
            let fadeIn = Float(sin(t * Double.pi / 2))
            let outBase = (outgoing.count / channels - fadeFrames + frame) * channels
            let inBase = frame * channels
            for channel in 0 ..< channels {
                out[outBase + channel] *= fadeOut
                inc[inBase + channel] *= fadeIn
            }
        }
        return out + inc
    }

    private static func outlet(
        _ outgoing: [Float],
        _ incoming: [Float],
        _ format: PCMTransitionFormat
    ) -> [Float]? {
        guard format.isValid else { return nil }
        return outgoing + incoming
    }
}
