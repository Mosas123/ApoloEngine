import Foundation

// R4 reference-only boundary planner. Mirrors
// Tests/ReferenceModels/g5_boundary_planner_reference.py.
// Test-only: no renderer, PCM, network, or production source changes.

enum G5PlanMode: String {
    case smooth
    case bitPerfect
}

enum G5PlanContinuity: String {
    case album
    case standard
}

enum G5PlanRoute: String {
    case pcm
    case passthrough
    case unknown
}

enum G5PlanPolicy: String {
    case albumExact
    case emergencyMicrofade
    case smartCrossfade
    case correlatedUpgrade
    case bitPerfectSwitch
    case atmosFrameSwitch
    case fallbackReload
}

enum G5PlanFallback: String {
    case none
    case discontinuity
    case nextNotReady
    case sampleRateSwitch
    case codecSwitch
    case channelLayout
    case lowCorrelation
    case atmosPassthrough
}

struct G5PlanFormat: Equatable {
    let codec: String
    let sampleRate: Int
    let channels: Int
    let layout: String

    func sameTiming(as other: G5PlanFormat) -> Bool {
        sampleRate == other.sampleRate
    }

    func samePCM(as other: G5PlanFormat) -> Bool {
        codec == other.codec
            && sampleRate == other.sampleRate
            && channels == other.channels
            && layout == other.layout
    }
}

struct G5PlanNCC: Equatable {
    let confidence: Double
    let rho: Double
    let sign: Int
    let tauSamples: Int
    let expectedTauSamples: Int
    let windowSamples: Int

    func usable(minConfidence: Double = 0.80) -> Bool {
        guard (0.0 ... 1.0).contains(confidence),
              (-1.0 ... 1.0).contains(rho),
              sign == 1 || sign == -1,
              windowSamples > 0,
              abs(tauSamples) <= windowSamples,
              abs(tauSamples - expectedTauSamples) <= windowSamples
        else { return false }
        return confidence >= minConfidence
    }
}

struct G5PlannerInput {
    let mode: G5PlanMode
    let continuity: G5PlanContinuity
    let route: G5PlanRoute
    let sameRecording: Bool
    let isUpgrade: Bool
    let outgoing: G5PlanFormat
    let incoming: G5PlanFormat
    let deltaSamples: Int
    let detectorRejected: Bool
    let nextReady: Bool
    let samePhysicalRoute: Bool
    let frameAligned: Bool
    let ncc: G5PlanNCC?
    let channelMapAvailable: Bool
}

struct G5BoundaryPlan: Equatable {
    let policy: G5PlanPolicy
    let fallbackReason: G5PlanFallback
    var overlapSamples: Int = 0
    var gapSamples: Int = 0
    var microFadeMs: Double = 0
    var crossfadeMs: Double = 0
    var targetSampleRate: Int = 0
    var useNCC: Bool = false
    var nccSign: Int = 1
    var nccTauSamples: Int = 0
    var truePeakRequired: Bool = false
    var reloadRequired: Bool = false
}

enum G5BoundaryPlannerReference {
    static func plan(_ x: G5PlannerInput) -> G5BoundaryPlan {
        if !x.nextReady {
            return G5BoundaryPlan(
                policy: .fallbackReload,
                fallbackReason: .nextNotReady,
                reloadRequired: true
            )
        }

        if x.route == .passthrough {
            if x.samePhysicalRoute && x.frameAligned {
                return G5BoundaryPlan(
                    policy: .atmosFrameSwitch,
                    fallbackReason: .none,
                    targetSampleRate: x.incoming.sampleRate
                )
            }
            return G5BoundaryPlan(
                policy: .fallbackReload,
                fallbackReason: .atmosPassthrough,
                reloadRequired: true
            )
        }

        if x.mode == .bitPerfect {
            if x.outgoing.samePCM(as: x.incoming) {
                return G5BoundaryPlan(
                    policy: .bitPerfectSwitch,
                    fallbackReason: .none,
                    targetSampleRate: x.incoming.sampleRate
                )
            }
            let reason: G5PlanFallback = x.outgoing.sameTiming(as: x.incoming)
                ? .codecSwitch
                : .sampleRateSwitch
            return G5BoundaryPlan(
                policy: .fallbackReload,
                fallbackReason: reason,
                reloadRequired: true
            )
        }

        if x.outgoing.channels != x.incoming.channels
            || x.outgoing.layout != x.incoming.layout {
            if !x.channelMapAvailable {
                return G5BoundaryPlan(
                    policy: .fallbackReload,
                    fallbackReason: .channelLayout,
                    reloadRequired: true
                )
            }
        }

        if x.sameRecording || x.isUpgrade {
            if let ncc = x.ncc, ncc.usable() {
                return G5BoundaryPlan(
                    policy: .correlatedUpgrade,
                    fallbackReason: .none,
                    overlapSamples: 0,
                    gapSamples: max(x.deltaSamples, 0),
                    crossfadeMs: 50,
                    targetSampleRate: x.incoming.sampleRate,
                    useNCC: true,
                    nccSign: ncc.sign,
                    nccTauSamples: ncc.tauSamples,
                    truePeakRequired: true
                )
            }
            return G5BoundaryPlan(
                policy: .smartCrossfade,
                fallbackReason: .lowCorrelation,
                overlapSamples: max(-x.deltaSamples, 0),
                gapSamples: max(x.deltaSamples, 0),
                crossfadeMs: 200,
                targetSampleRate: x.incoming.sampleRate,
                truePeakRequired: true
            )
        }

        if x.continuity == .album {
            if x.detectorRejected {
                return microFade(x)
            }
            if x.deltaSamples == 0 {
                return G5BoundaryPlan(
                    policy: .albumExact,
                    fallbackReason: .none,
                    targetSampleRate: x.outgoing.sampleRate
                )
            }
            return microFade(x)
        }

        return G5BoundaryPlan(
            policy: .smartCrossfade,
            fallbackReason: .none,
            overlapSamples: max(-x.deltaSamples, 0),
            gapSamples: max(x.deltaSamples, 0),
            crossfadeMs: 200,
            targetSampleRate: x.incoming.sampleRate,
            truePeakRequired: true
        )
    }

    private static func microFade(_ x: G5PlannerInput) -> G5BoundaryPlan {
        G5BoundaryPlan(
            policy: .emergencyMicrofade,
            fallbackReason: .discontinuity,
            overlapSamples: max(-x.deltaSamples, 0),
            gapSamples: max(x.deltaSamples, 0),
            microFadeMs: 8,
            targetSampleRate: x.incoming.sampleRate,
            truePeakRequired: true
        )
    }
}
