import Foundation

// R1 reference-only translation of GAPLESS_HANDOFF_CONTRACT_V3_1.
// This directory is outside the SwiftPM test target. Do not move this file
// into Sources or connect it to the renderer before the R1 parity gate closes.

enum G5ReferenceError: Error, Equatable {
    case sampleArithmeticOverflow
    case invalidProgress
    case invalidCorrelation
    case invalidEpsilon
    case insufficientDetectorSamples
    case nonFiniteDetectorSample
    case invalidDetectorPolicy
}

struct G5SampleBoundary: Equatable {
    let deltaSamples: Int64
    let gapSamples: Int64
    let overlapSamples: Int64
}

struct G5CorrelationWeights: Equatable {
    let gA: Double
    let gB: Double
}

struct G5DiscontinuityPolicy: Equatable {
    let numericFloor: Double
    let valueJumpMultiplier: Double
    let slopeJumpMultiplier: Double
    let valueFloor: Double
    let slopeFloor: Double
}

struct G5DiscontinuityMeasurement: Equatable {
    let j0: Double
    let j1: Double
    let mad: Double
    let sigmaD: Double
    let valueThreshold: Double
    let slopeThreshold: Double
    let rejected: Bool
}

enum G5PreparedState: String, CaseIterable, Hashable {
    case idle
    case preparing
    case ready
    case promoted
    case consumed
    case cancelled
    case failed
    case expired
}

struct G5PreparedOwnershipExpectation: Equatable {
    let concreteOwner: String
    let preparedLedger: Int
}

enum G5GaplessReference {
    static func sampleBoundary(
        outgoingEndExclusiveSample outgoing: Int64,
        incomingStartSample incoming: Int64
    ) throws -> G5SampleBoundary {
        let subtraction = incoming.subtractingReportingOverflow(outgoing)
        guard !subtraction.overflow, subtraction.partialValue != .min else {
            throw G5ReferenceError.sampleArithmeticOverflow
        }
        let delta = subtraction.partialValue
        return G5SampleBoundary(
            deltaSamples: delta,
            gapSamples: max(delta, 0),
            overlapSamples: delta < 0 ? -delta : 0
        )
    }

    static func correlationWeights(
        u: Double,
        correlation: Double,
        epsilon: Double = 1e-15
    ) throws -> G5CorrelationWeights {
        guard u.isFinite, (0.0 ... 1.0).contains(u) else {
            throw G5ReferenceError.invalidProgress
        }
        guard correlation.isFinite else {
            throw G5ReferenceError.invalidCorrelation
        }
        guard epsilon.isFinite, epsilon > 0 else {
            throw G5ReferenceError.invalidEpsilon
        }

        let rho = min(max(abs(correlation), 0.0), 1.0)
        let a = cos(Double.pi * u / 2.0)
        let b = sin(Double.pi * u / 2.0)
        let energy = a * a + b * b + 2.0 * rho * a * b
        let denominator = sqrt(max(energy, epsilon))
        return G5CorrelationWeights(gA: a / denominator, gB: b / denominator)
    }

    static func discontinuityMeasurement(
        outgoingTail: [Double],
        incomingHead: [Double],
        policy: G5DiscontinuityPolicy
    ) throws -> G5DiscontinuityMeasurement {
        guard outgoingTail.count >= 2, incomingHead.count >= 2 else {
            throw G5ReferenceError.insufficientDetectorSamples
        }
        guard (outgoingTail + incomingHead).allSatisfy({ $0.isFinite }) else {
            throw G5ReferenceError.nonFiniteDetectorSample
        }
        let policyValues = [
            policy.numericFloor,
            policy.valueJumpMultiplier,
            policy.slopeJumpMultiplier,
            policy.valueFloor,
            policy.slopeFloor,
        ]
        guard policyValues.allSatisfy({ $0.isFinite && $0 >= 0 }) else {
            throw G5ReferenceError.invalidDetectorPolicy
        }

        let localDifferences = firstDifferences(outgoingTail) + firstDifferences(incomingHead)
        let center = median(localDifferences)
        let mad = median(localDifferences.map { abs($0 - center) })
        let sigmaD = max(1.4826 * mad, policy.numericFloor)
        let j0 = abs(incomingHead[0] - outgoingTail[outgoingTail.count - 1])
        let outgoingSlope = outgoingTail[outgoingTail.count - 1] - outgoingTail[outgoingTail.count - 2]
        let incomingSlope = incomingHead[1] - incomingHead[0]
        let j1 = abs(incomingSlope - outgoingSlope)
        let valueThreshold = max(
            policy.valueFloor,
            policy.valueJumpMultiplier * sigmaD
        )
        let slopeThreshold = max(
            policy.slopeFloor,
            policy.slopeJumpMultiplier * sigmaD
        )
        return G5DiscontinuityMeasurement(
            j0: j0,
            j1: j1,
            mad: mad,
            sigmaD: sigmaD,
            valueThreshold: valueThreshold,
            slopeThreshold: slopeThreshold,
            rejected: j0 > valueThreshold || j1 > slopeThreshold
        )
    }

    static func mayTransition(from: G5PreparedState, to: G5PreparedState) -> Bool {
        switch (from, to) {
        case (.idle, .preparing),
             (.preparing, .ready),
             (.ready, .promoted),
             (.promoted, .consumed),
             (.preparing, .cancelled),
             (.preparing, .failed),
             (.preparing, .expired),
             (.ready, .cancelled),
             (.ready, .expired):
            return true
        default:
            return false
        }
    }

    static func ownershipExpectation(
        for state: G5PreparedState
    ) -> G5PreparedOwnershipExpectation {
        switch state {
        case .idle, .cancelled, .failed, .expired:
            return G5PreparedOwnershipExpectation(concreteOwner: "none", preparedLedger: 0)
        case .preparing:
            return G5PreparedOwnershipExpectation(concreteOwner: "DecoderPreload", preparedLedger: 1)
        case .ready:
            return G5PreparedOwnershipExpectation(concreteOwner: "PreparedNext", preparedLedger: 1)
        case .promoted:
            return G5PreparedOwnershipExpectation(concreteOwner: "boundedPromotionTransfer", preparedLedger: 1)
        case .consumed:
            return G5PreparedOwnershipExpectation(concreteOwner: "activeHost", preparedLedger: 0)
        }
    }

    private static func firstDifferences(_ samples: [Double]) -> [Double] {
        var result: [Double] = []
        result.reserveCapacity(max(samples.count - 1, 0))
        for index in 1 ..< samples.count {
            result.append(samples[index] - samples[index - 1])
        }
        return result
    }

    private static func median(_ values: [Double]) -> Double {
        precondition(!values.isEmpty)
        let sorted = values.sorted()
        let middle = sorted.count / 2
        if sorted.count.isMultiple(of: 2) {
            return (sorted[middle - 1] + sorted[middle]) / 2.0
        }
        return sorted[middle]
    }
}
