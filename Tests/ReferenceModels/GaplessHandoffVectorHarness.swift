import Foundation

// R1 vector harness for the isolated Swift reference model.
// This file is intentionally outside every SwiftPM target and has no entrypoint.

struct G5HarnessReport: Equatable {
    let schemaVersion: Int
    let contractVersion: String
    let observations: Int
}

enum G5HarnessFailure: Error, CustomStringConvertible {
    case unsupportedVersion(schema: Int, contract: String)
    case mismatch(label: String, expected: String, actual: String)
    case expectedRejection(label: String)
    case malformedTransition(label: String)
    case contradictoryInvalidation(label: String)
    case invalidationWithoutGuard(label: String)
    case preservationChangedGuard(label: String)
    case incompleteOwnershipCoverage
    case unexpectedObservationCount(expected: Int, actual: Int)

    var description: String {
        switch self {
        case let .unsupportedVersion(schema, contract):
            return "unsupported schema=\(schema) contract=\(contract)"
        case let .mismatch(label, expected, actual):
            return "\(label): expected \(expected), got \(actual)"
        case let .expectedRejection(label):
            return "\(label): expected rejection"
        case let .malformedTransition(label):
            return "\(label): transition must contain exactly two states"
        case let .contradictoryInvalidation(label):
            return "\(label): successor cannot be both invalidated and preserved"
        case let .invalidationWithoutGuard(label):
            return "\(label): invalidation has no guard or rejection mechanism"
        case let .preservationChangedGuard(label):
            return "\(label): preservation changed a successor guard"
        case .incompleteOwnershipCoverage:
            return "ownership vectors do not cover every lifecycle state"
        case let .unexpectedObservationCount(expected, actual):
            return "expected \(expected) observations, got \(actual)"
        }
    }
}

enum G5VectorHarness {
    static func validate(data: Data) throws -> G5HarnessReport {
        let document = try JSONDecoder().decode(Document.self, from: data)
        guard document.schemaVersion == 2, document.contractVersion == "3.1" else {
            throw G5HarnessFailure.unsupportedVersion(
                schema: document.schemaVersion,
                contract: document.contractVersion
            )
        }

        var observations = 0

        for vector in document.sampleBoundaryVectors {
            let actual = try G5GaplessReference.sampleBoundary(
                outgoingEndExclusiveSample: vector.outgoingEndExclusiveSample,
                incomingStartSample: vector.incomingStartSample
            )
            try equal(
                actual.deltaSamples,
                vector.expectedDeltaSamples,
                vector.name + ":deltaSamples"
            )
            try equal(actual.gapSamples, vector.expectedGapSamples, vector.name + ":gapSamples")
            try equal(
                actual.overlapSamples,
                vector.expectedOverlapSamples,
                vector.name + ":overlapSamples"
            )
            observations += 3
        }

        for vector in document.invalidBoundaryVectors {
            try expectRejection(vector.name) {
                _ = try G5GaplessReference.sampleBoundary(
                    outgoingEndExclusiveSample: vector.outgoingEndExclusiveSample,
                    incomingStartSample: vector.incomingStartSample
                )
            }
            observations += 1
        }

        for vector in document.correlationWeightVectors {
            let actual = try G5GaplessReference.correlationWeights(
                u: vector.u,
                correlation: vector.correlation
            )
            try close(
                actual.gA,
                vector.expectedGA,
                vector.tolerance,
                vector.name + ":gA"
            )
            try close(
                actual.gB,
                vector.expectedGB,
                vector.tolerance,
                vector.name + ":gB"
            )
            observations += 2
        }

        for vector in document.invalidCorrelationVectors {
            try expectRejection(vector.name) {
                _ = try G5GaplessReference.correlationWeights(
                    u: vector.u,
                    correlation: vector.correlation,
                    epsilon: vector.epsilon ?? 1e-15
                )
            }
            observations += 1
        }

        for vector in document.discontinuityVectors {
            let actual = try G5GaplessReference.discontinuityMeasurement(
                outgoingTail: vector.outgoingTail,
                incomingHead: vector.incomingHead,
                policy: vector.policy.referenceValue
            )
            let expected = vector.expected
            try close(actual.j0, expected.j0, vector.tolerance, vector.name + ":j0")
            try close(actual.j1, expected.j1, vector.tolerance, vector.name + ":j1")
            try close(actual.mad, expected.mad, vector.tolerance, vector.name + ":mad")
            try close(actual.sigmaD, expected.sigmaD, vector.tolerance, vector.name + ":sigmaD")
            try close(
                actual.valueThreshold,
                expected.valueThreshold,
                vector.tolerance,
                vector.name + ":valueThreshold"
            )
            try close(
                actual.slopeThreshold,
                expected.slopeThreshold,
                vector.tolerance,
                vector.name + ":slopeThreshold"
            )
            try equal(actual.rejected, expected.rejected, vector.name + ":rejected")
            observations += 7
        }

        for vector in document.invalidDiscontinuityVectors {
            try expectRejection(vector.name) {
                _ = try G5GaplessReference.discontinuityMeasurement(
                    outgoingTail: vector.outgoingTail,
                    incomingHead: vector.incomingHead,
                    policy: vector.policy.referenceValue
                )
            }
            observations += 1
        }

        let successorGuards: Set<String> = [
            "engineLoadEpoch",
            "engineUpcomingGeneration",
            "avLoadGeneration",
            "avUpcomingGeneration",
            "libavNextTrackGeneration",
            "libavLifetime",
            "selectedHostGeneration",
            "oppositeHostGeneration",
            "routeReservation",
        ]
        for vector in document.g4InvalidationVectors {
            let changed = Set(vector.changedGuards)
            if vector.invalidatesPreparedSuccessor == vector.preservesPreparedSuccessor {
                throw G5HarnessFailure.contradictoryInvalidation(label: vector.name)
            }
            if vector.invalidatesPreparedSuccessor,
               changed.isDisjoint(with: successorGuards),
               vector.rejectionMechanisms.isEmpty {
                throw G5HarnessFailure.invalidationWithoutGuard(label: vector.name)
            }
            if vector.preservesPreparedSuccessor,
               !changed.isDisjoint(with: successorGuards) {
                throw G5HarnessFailure.preservationChangedGuard(label: vector.name)
            }
            if vector.name == "seek-same-current-item" {
                try equal(vector.invalidatesBoundaryPlan, true, vector.name + ":boundaryPlan")
                try equal(vector.preservesPreparedSuccessor, true, vector.name + ":successor")
            }
            observations += 4
        }

        var ownershipStates = Set<G5PreparedState>()
        for vector in document.preparedOwnershipVectors {
            guard let state = G5PreparedState(rawValue: vector.state) else {
                throw G5HarnessFailure.mismatch(
                    label: vector.state,
                    expected: "known lifecycle state",
                    actual: "unknown state"
                )
            }
            guard ownershipStates.insert(state).inserted else {
                throw G5HarnessFailure.mismatch(
                    label: vector.state,
                    expected: "unique ownership state",
                    actual: "duplicate"
                )
            }
            let actual = G5GaplessReference.ownershipExpectation(for: state)
            try equal(
                actual.concreteOwner,
                vector.concreteOwner,
                vector.state + ":concreteOwner"
            )
            try equal(
                actual.preparedLedger,
                vector.expectedPreparedLedger,
                vector.state + ":preparedLedger"
            )
            observations += 3
        }
        guard ownershipStates == Set(G5PreparedState.allCases) else {
            throw G5HarnessFailure.incompleteOwnershipCoverage
        }
        observations += 1

        for pair in document.validLifecycleTransitions {
            let transition = try decodeTransition(pair, label: "valid")
            try equal(
                G5GaplessReference.mayTransition(from: transition.0, to: transition.1),
                true,
                transition.0.rawValue + "->" + transition.1.rawValue
            )
            observations += 1
        }
        for pair in document.forbiddenLifecycleTransitions {
            let transition = try decodeTransition(pair, label: "forbidden")
            try equal(
                G5GaplessReference.mayTransition(from: transition.0, to: transition.1),
                false,
                transition.0.rawValue + "->" + transition.1.rawValue
            )
            observations += 1
        }

        guard observations == document.expectedObservationCount else {
            throw G5HarnessFailure.unexpectedObservationCount(
                expected: document.expectedObservationCount,
                actual: observations
            )
        }
        return G5HarnessReport(
            schemaVersion: document.schemaVersion,
            contractVersion: document.contractVersion,
            observations: observations
        )
    }

    private static func expectRejection(
        _ label: String,
        operation: () throws -> Void
    ) throws {
        do {
            try operation()
        } catch is G5ReferenceError {
            return
        }
        throw G5HarnessFailure.expectedRejection(label: label)
    }

    private static func decodeTransition(
        _ pair: [String],
        label: String
    ) throws -> (G5PreparedState, G5PreparedState) {
        guard pair.count == 2,
              let source = G5PreparedState(rawValue: pair[0]),
              let destination = G5PreparedState(rawValue: pair[1]) else {
            throw G5HarnessFailure.malformedTransition(label: label)
        }
        return (source, destination)
    }

    private static func close(
        _ actual: Double,
        _ expected: Double,
        _ tolerance: Double,
        _ label: String
    ) throws {
        guard actual.isFinite, expected.isFinite,
              tolerance.isFinite, tolerance >= 0,
              abs(actual - expected) <= tolerance else {
            throw G5HarnessFailure.mismatch(
                label: label,
                expected: String(expected),
                actual: String(actual)
            )
        }
    }

    private static func equal<T: Equatable>(
        _ actual: T,
        _ expected: T,
        _ label: String
    ) throws {
        guard actual == expected else {
            throw G5HarnessFailure.mismatch(
                label: label,
                expected: String(describing: expected),
                actual: String(describing: actual)
            )
        }
    }
}

private struct Document: Decodable {
    let schemaVersion: Int
    let contractVersion: String
    let expectedObservationCount: Int
    let sampleBoundaryVectors: [BoundaryVector]
    let invalidBoundaryVectors: [InvalidBoundaryVector]
    let correlationWeightVectors: [CorrelationVector]
    let invalidCorrelationVectors: [InvalidCorrelationVector]
    let discontinuityVectors: [DiscontinuityVector]
    let invalidDiscontinuityVectors: [InvalidDiscontinuityVector]
    let g4InvalidationVectors: [InvalidationVector]
    let preparedOwnershipVectors: [OwnershipVector]
    let validLifecycleTransitions: [[String]]
    let forbiddenLifecycleTransitions: [[String]]
}

private struct BoundaryVector: Decodable {
    let name: String
    let outgoingEndExclusiveSample: Int64
    let incomingStartSample: Int64
    let expectedDeltaSamples: Int64
    let expectedGapSamples: Int64
    let expectedOverlapSamples: Int64
}

private struct InvalidBoundaryVector: Decodable {
    let name: String
    let outgoingEndExclusiveSample: Int64
    let incomingStartSample: Int64
}

private struct CorrelationVector: Decodable {
    let name: String
    let u: Double
    let correlation: Double
    let expectedGA: Double
    let expectedGB: Double
    let tolerance: Double
}

private struct InvalidCorrelationVector: Decodable {
    let name: String
    let u: Double
    let correlation: Double
    let epsilon: Double?
}

private struct DetectorPolicyVector: Decodable {
    let numericFloor: Double
    let valueJumpMultiplier: Double
    let slopeJumpMultiplier: Double
    let valueFloor: Double
    let slopeFloor: Double

    var referenceValue: G5DiscontinuityPolicy {
        G5DiscontinuityPolicy(
            numericFloor: numericFloor,
            valueJumpMultiplier: valueJumpMultiplier,
            slopeJumpMultiplier: slopeJumpMultiplier,
            valueFloor: valueFloor,
            slopeFloor: slopeFloor
        )
    }
}

private struct DiscontinuityExpectedVector: Decodable {
    let j0: Double
    let j1: Double
    let mad: Double
    let sigmaD: Double
    let valueThreshold: Double
    let slopeThreshold: Double
    let rejected: Bool
}

private struct DiscontinuityVector: Decodable {
    let name: String
    let outgoingTail: [Double]
    let incomingHead: [Double]
    let policy: DetectorPolicyVector
    let expected: DiscontinuityExpectedVector
    let tolerance: Double
}

private struct InvalidDiscontinuityVector: Decodable {
    let name: String
    let outgoingTail: [Double]
    let incomingHead: [Double]
    let policy: DetectorPolicyVector
}

private struct InvalidationVector: Decodable {
    let name: String
    let invalidatesPreparedSuccessor: Bool
    let invalidatesBoundaryPlan: Bool
    let preservesPreparedSuccessor: Bool
    let changedGuards: [String]
    let rejectionMechanisms: [String]
}

private struct OwnershipVector: Decodable {
    let state: String
    let concreteOwner: String
    let expectedPreparedLedger: Int
}
