#!/usr/bin/env python3
"""Independent R1 oracle for the G5 v3.1 transition contract.

This file is intentionally outside the Swift package target. It validates only
pure arithmetic and state rules. It must never import ApoloEngine or exercise
the renderer, network, decoder, or Apple frameworks.
"""

from __future__ import annotations

import json
import math
import pathlib
import statistics
import sys


INT64_MIN = -(1 << 63)
INT64_MAX = (1 << 63) - 1
VALID_LIFECYCLE_TRANSITIONS = {
    ("idle", "preparing"),
    ("preparing", "ready"),
    ("ready", "promoted"),
    ("promoted", "consumed"),
    ("preparing", "cancelled"),
    ("preparing", "failed"),
    ("preparing", "expired"),
    ("ready", "cancelled"),
    ("ready", "expired"),
}


def checked_int64(value: int) -> int:
    if isinstance(value, bool) or not isinstance(value, int):
        raise ValueError("sample index must be an integer")
    if not INT64_MIN <= value <= INT64_MAX:
        raise OverflowError("sample index is outside signed Int64")
    return value


def sample_boundary(outgoing_end_exclusive: int, incoming_start: int) -> dict[str, int]:
    outgoing = checked_int64(outgoing_end_exclusive)
    incoming = checked_int64(incoming_start)
    delta = incoming - outgoing
    checked_int64(delta)
    if delta == INT64_MIN:
        raise OverflowError("overlap magnitude is outside signed Int64")
    return {
        "deltaSamples": delta,
        "gapSamples": max(delta, 0),
        "overlapSamples": max(-delta, 0),
    }


def correlation_weights(u: float, correlation: float, epsilon: float = 1e-15) -> dict[str, float]:
    if not math.isfinite(u) or not 0.0 <= u <= 1.0:
        raise ValueError("u must be finite and inside [0, 1]")
    if not math.isfinite(correlation):
        raise ValueError("correlation must be finite")
    if not math.isfinite(epsilon) or epsilon <= 0.0:
        raise ValueError("epsilon must be finite and positive")

    rho = min(max(abs(correlation), 0.0), 1.0)
    a = math.cos(math.pi * u / 2.0)
    b = math.sin(math.pi * u / 2.0)
    denominator = math.sqrt(max(a * a + b * b + 2.0 * rho * a * b, epsilon))
    return {"gA": a / denominator, "gB": b / denominator}


def first_differences(samples: list[float]) -> list[float]:
    return [samples[index] - samples[index - 1] for index in range(1, len(samples))]


def discontinuity_measurement(
    outgoing_tail: list[float], incoming_head: list[float], policy: dict[str, float]
) -> dict[str, float | bool]:
    if len(outgoing_tail) < 2 or len(incoming_head) < 2:
        raise ValueError("each side needs at least two samples")
    samples = outgoing_tail + incoming_head
    if not all(math.isfinite(sample) for sample in samples):
        raise ValueError("detector samples must be finite")
    policy_values = (
        policy["numericFloor"],
        policy["valueJumpMultiplier"],
        policy["slopeJumpMultiplier"],
        policy["valueFloor"],
        policy["slopeFloor"],
    )
    if not all(math.isfinite(value) and value >= 0.0 for value in policy_values):
        raise ValueError("detector policy values must be finite and nonnegative")

    differences = first_differences(outgoing_tail) + first_differences(incoming_head)
    center = statistics.median(differences)
    mad = statistics.median(abs(value - center) for value in differences)
    numeric_floor = policy["numericFloor"]
    sigma_d = max(1.4826 * mad, numeric_floor)
    j0 = abs(incoming_head[0] - outgoing_tail[-1])
    outgoing_slope = outgoing_tail[-1] - outgoing_tail[-2]
    incoming_slope = incoming_head[1] - incoming_head[0]
    j1 = abs(incoming_slope - outgoing_slope)
    value_threshold = max(
        policy["valueFloor"], policy["valueJumpMultiplier"] * sigma_d
    )
    slope_threshold = max(
        policy["slopeFloor"], policy["slopeJumpMultiplier"] * sigma_d
    )
    rejected = j0 > value_threshold or j1 > slope_threshold
    return {
        "j0": j0,
        "j1": j1,
        "mad": mad,
        "sigmaD": sigma_d,
        "valueThreshold": value_threshold,
        "slopeThreshold": slope_threshold,
        "rejected": rejected,
    }


def assert_close(actual: float, expected: float, tolerance: float, label: str) -> None:
    if not math.isclose(actual, expected, rel_tol=0.0, abs_tol=tolerance):
        raise AssertionError(f"{label}: expected {expected!r}, got {actual!r}")


def validate_vectors(document: dict) -> int:
    if document.get("schemaVersion") != 2 or document.get("contractVersion") != "3.1":
        raise AssertionError("unsupported vector schema or contract version")
    observations = 0
    for vector in document["sampleBoundaryVectors"]:
        actual = sample_boundary(
            vector["outgoingEndExclusiveSample"], vector["incomingStartSample"]
        )
        for key in ("DeltaSamples", "GapSamples", "OverlapSamples"):
            expected_key = f"expected{key}"
            actual_key = key[0].lower() + key[1:]
            if actual[actual_key] != vector[expected_key]:
                raise AssertionError(f"{vector['name']}:{actual_key}")
            observations += 1

    for vector in document["invalidBoundaryVectors"]:
        try:
            sample_boundary(
                vector["outgoingEndExclusiveSample"], vector["incomingStartSample"]
            )
        except (OverflowError, ValueError):
            observations += 1
        else:
            raise AssertionError(f"{vector['name']}: expected rejection")

    for vector in document["correlationWeightVectors"]:
        actual = correlation_weights(vector["u"], vector["correlation"])
        tolerance = vector["tolerance"]
        assert_close(actual["gA"], vector["expectedGA"], tolerance, vector["name"] + ":gA")
        assert_close(actual["gB"], vector["expectedGB"], tolerance, vector["name"] + ":gB")
        observations += 2

    for vector in document["invalidCorrelationVectors"]:
        try:
            correlation_weights(
                vector["u"], vector["correlation"], vector.get("epsilon", 1e-15)
            )
        except ValueError:
            observations += 1
        else:
            raise AssertionError(f"{vector['name']}: expected rejection")

    for vector in document["discontinuityVectors"]:
        actual = discontinuity_measurement(
            vector["outgoingTail"], vector["incomingHead"], vector["policy"]
        )
        tolerance = vector["tolerance"]
        for key in ("j0", "j1", "mad", "sigmaD", "valueThreshold", "slopeThreshold"):
            assert_close(actual[key], vector["expected"][key], tolerance, vector["name"] + ":" + key)
            observations += 1
        if actual["rejected"] is not vector["expected"]["rejected"]:
            raise AssertionError(f"{vector['name']}:rejected")
        observations += 1

    for vector in document["invalidDiscontinuityVectors"]:
        try:
            discontinuity_measurement(
                vector["outgoingTail"], vector["incomingHead"], vector["policy"]
            )
        except ValueError:
            observations += 1
        else:
            raise AssertionError(f"{vector['name']}: expected rejection")

    successor_guards = {
        "engineLoadEpoch",
        "engineUpcomingGeneration",
        "avLoadGeneration",
        "avUpcomingGeneration",
        "libavNextTrackGeneration",
        "libavLifetime",
        "selectedHostGeneration",
        "oppositeHostGeneration",
        "routeReservation",
    }
    for vector in document["g4InvalidationVectors"]:
        invalidates = vector["invalidatesPreparedSuccessor"]
        preserves = vector["preservesPreparedSuccessor"]
        changed = set(vector["changedGuards"])
        mechanisms = set(vector["rejectionMechanisms"])
        if invalidates == preserves:
            raise AssertionError(f"{vector['name']}: contradictory successor result")
        if invalidates and not (changed & successor_guards or mechanisms):
            raise AssertionError(f"{vector['name']}: invalidation has no guard")
        if preserves and changed & successor_guards:
            raise AssertionError(f"{vector['name']}: preservation changes successor guard")
        if vector["name"] == "seek-same-current-item":
            if not vector["invalidatesBoundaryPlan"] or not preserves:
                raise AssertionError("seek must invalidate only the boundary plan")
        observations += 4

    prepared_owners = {
        "idle": ("none", 0),
        "preparing": ("DecoderPreload", 1),
        "ready": ("PreparedNext", 1),
        "promoted": ("boundedPromotionTransfer", 1),
        "consumed": ("activeHost", 0),
        "cancelled": ("none", 0),
        "failed": ("none", 0),
        "expired": ("none", 0),
    }
    seen_ownership_states = set()
    for vector in document["preparedOwnershipVectors"]:
        state = vector["state"]
        if state in seen_ownership_states:
            raise AssertionError(f"duplicate ownership state: {state}")
        seen_ownership_states.add(state)
        expected_owner, expected_ledger = prepared_owners[state]
        if vector["concreteOwner"] != expected_owner:
            raise AssertionError(f"{state}: unexpected owner")
        if vector["expectedPreparedLedger"] != expected_ledger:
            raise AssertionError(f"{state}: unexpected prepared ledger")
        observations += 3
    if seen_ownership_states != set(prepared_owners):
        raise AssertionError("ownership vectors do not cover every lifecycle state")
    observations += 1

    for source, destination in document["validLifecycleTransitions"]:
        if (source, destination) not in VALID_LIFECYCLE_TRANSITIONS:
            raise AssertionError(f"valid lifecycle vector rejected: {source}->{destination}")
        observations += 1
    for source, destination in document["forbiddenLifecycleTransitions"]:
        if (source, destination) in VALID_LIFECYCLE_TRANSITIONS:
            raise AssertionError(f"forbidden lifecycle vector accepted: {source}->{destination}")
        observations += 1
    if observations != document.get("expectedObservationCount"):
        raise AssertionError(
            f"expected {document.get('expectedObservationCount')} observations, got {observations}"
        )
    return observations


def main() -> int:
    default_path = pathlib.Path(__file__).parents[1] / "ReferenceVectors" / "gapless_handoff_v3_1.json"
    vector_path = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else default_path
    with vector_path.open("r", encoding="utf-8") as handle:
        document = json.load(handle)
    observations = validate_vectors(document)
    print(f"G5 R1 reference oracle: PASS ({observations} observations)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
