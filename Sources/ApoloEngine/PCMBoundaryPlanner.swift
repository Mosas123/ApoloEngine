import Foundation

/// R6.2a: production-side policy for the single supported PCM format.
/// It is pure and not wired to the renderer; the feature flag remains off.
public struct PCMBoundaryDecision: Sendable, Equatable {
    public let policy: BoundaryPolicy
    public let fallback: BoundaryFallback
    public let overlapSamples: Int
    public let gapSamples: Int
    public let reloadRequired: Bool
}

public enum PCMBoundaryPlanner {
    public static func decide(
        outgoing: PCMTransitionFormat,
        incoming: PCMTransitionFormat,
        deltaSamples: Int,
        detectorRejected: Bool,
        nextReady: Bool
    ) -> PCMBoundaryDecision {
        guard nextReady else {
            return PCMBoundaryDecision(
                policy: .fallbackReload,
                fallback: .nextNotReady,
                overlapSamples: 0,
                gapSamples: max(deltaSamples, 0),
                reloadRequired: true
            )
        }
        guard outgoing.sampleRate == incoming.sampleRate else {
            return PCMBoundaryDecision(
                policy: .fallbackReload,
                fallback: .sampleRateSwitch,
                overlapSamples: 0,
                gapSamples: max(deltaSamples, 0),
                reloadRequired: true
            )
        }
        guard outgoing.channels == incoming.channels else {
            return PCMBoundaryDecision(
                policy: .fallbackReload,
                fallback: .channelLayout,
                overlapSamples: 0,
                gapSamples: max(deltaSamples, 0),
                reloadRequired: true
            )
        }
        if !detectorRejected, deltaSamples == 0 {
            return PCMBoundaryDecision(
                policy: .albumExact,
                fallback: .none,
                overlapSamples: 0,
                gapSamples: 0,
                reloadRequired: false
            )
        }
        return PCMBoundaryDecision(
            policy: .emergencyMicrofade,
            fallback: .discontinuity,
            overlapSamples: max(-deltaSamples, 0),
            gapSamples: max(deltaSamples, 0),
            reloadRequired: false
        )
    }
}
