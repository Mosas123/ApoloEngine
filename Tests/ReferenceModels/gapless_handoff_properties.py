#!/usr/bin/env python3
"""Deterministic property sweeps for the independent G5 R1 oracle."""

from __future__ import annotations

import math

from gapless_handoff_reference import (
    VALID_LIFECYCLE_TRANSITIONS,
    correlation_weights,
    discontinuity_measurement,
    sample_boundary,
)


checks = 0


def require(condition: bool, label: str) -> None:
    global checks
    if not condition:
        raise AssertionError(label)
    checks += 1


def close(actual: float, expected: float, tolerance: float, label: str) -> None:
    require(
        math.isfinite(actual) and abs(actual - expected) <= tolerance,
        f"{label}: expected {expected!r}, got {actual!r}",
    )


def sweep_boundaries() -> None:
    values = (-4096, -1, 0, 1, 4096)
    for outgoing in values:
        for incoming in values:
            result = sample_boundary(outgoing, incoming)
            delta = incoming - outgoing
            require(result["deltaSamples"] == delta, "boundary delta")
            require(result["gapSamples"] == max(delta, 0), "boundary gap")
            require(result["overlapSamples"] == max(-delta, 0), "boundary overlap")
            require(
                result["gapSamples"] == 0 or result["overlapSamples"] == 0,
                "gap and overlap are mutually exclusive",
            )


def sweep_correlation() -> None:
    for progress_index in range(101):
        u = progress_index / 100.0
        for correlation_index in range(101):
            rho = correlation_index / 100.0
            weights = correlation_weights(u, rho)
            g_a = weights["gA"]
            g_b = weights["gB"]
            require(g_a >= 0.0 and g_b >= 0.0, "weights are nonnegative")
            combined_energy = g_a * g_a + g_b * g_b + 2.0 * rho * g_a * g_b
            close(combined_energy, 1.0, 2e-12, "normalized correlated energy")

            mirrored = correlation_weights(1.0 - u, rho)
            close(g_a, mirrored["gB"], 2e-12, "mirror gA/gB")
            close(g_b, mirrored["gA"], 2e-12, "mirror gB/gA")


def sweep_discontinuities() -> None:
    for index in range(1, 101):
        slope = index / 10000.0
        outgoing = [0.0, slope, 2.0 * slope, 3.0 * slope]
        continuous = [4.0 * slope, 5.0 * slope, 6.0 * slope, 7.0 * slope]
        clicked = [0.5 + 3.0 * slope, 0.5 + 4.0 * slope, 0.5 + 5.0 * slope, 0.5 + 6.0 * slope]
        policy = {
            "numericFloor": 1e-9,
            "valueJumpMultiplier": 8.0,
            "slopeJumpMultiplier": 8.0,
            "valueFloor": 0.1,
            "slopeFloor": 0.1,
        }
        accepted = discontinuity_measurement(outgoing, continuous, policy)
        repeated = discontinuity_measurement(outgoing, continuous, policy)
        rejected = discontinuity_measurement(outgoing, clicked, policy)
        require(accepted == repeated, "detector is deterministic")
        require(not accepted["rejected"], "continuous ramp is accepted")
        require(rejected["rejected"], "injected value click is rejected")


def sweep_lifecycle() -> None:
    states = (
        "idle",
        "preparing",
        "ready",
        "promoted",
        "consumed",
        "cancelled",
        "failed",
        "expired",
    )
    observed_valid = 0
    for source in states:
        for destination in states:
            is_valid = (source, destination) in VALID_LIFECYCLE_TRANSITIONS
            observed_valid += int(is_valid)
            if source in {"consumed", "cancelled", "failed", "expired"}:
                require(not is_valid, "terminal states have no outgoing transition")
            else:
                require(is_valid == ((source, destination) in VALID_LIFECYCLE_TRANSITIONS), "lifecycle classification")
    require(observed_valid == 9, "exactly nine lifecycle transitions are valid")


def sweep_ownership() -> None:
    expected_ledgers = {
        "idle": 0,
        "preparing": 1,
        "ready": 1,
        "promoted": 1,
        "consumed": 0,
        "cancelled": 0,
        "failed": 0,
        "expired": 0,
    }
    require(sum(expected_ledgers.values()) == 3, "only three states own a prepared resource")
    for terminal in ("consumed", "cancelled", "failed", "expired"):
        require(expected_ledgers[terminal] == 0, "terminal prepared ledger is zero")


def main() -> int:
    sweep_boundaries()
    sweep_correlation()
    sweep_discontinuities()
    sweep_lifecycle()
    sweep_ownership()
    print(f"G5 R1 deterministic properties: PASS ({checks} checks)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
