"""Validate R4 golden vectors against the Python planner reference."""

import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
import g5_boundary_planner_reference as r


def fmt(d):
    return r.Format(d["codec"], d["sample_rate"], d["channels"], d["layout"])


def ncc(d):
    if d is None:
        return None
    return r.NCC(
        d["confidence"], d["rho"], d["sign"],
        d["tau_samples"], d["expected_tau_samples"], d["window_samples"]
    )


def inp(d):
    return r.PlannerInput(
        mode=r.Mode(d["mode"]),
        continuity=r.Continuity(d["continuity"]),
        route=r.Route(d["route"]),
        same_recording=d["same_recording"],
        is_upgrade=d["is_upgrade"],
        outgoing=fmt(d["outgoing"]),
        incoming=fmt(d["incoming"]),
        delta_samples=d["delta_samples"],
        detector_rejected=d["detector_rejected"],
        next_ready=d["next_ready"],
        same_physical_route=d["same_physical_route"],
        frame_aligned=d["frame_aligned"],
        ncc=ncc(d.get("ncc")),
        channel_map_available=d.get("channel_map_available", True),
    )


def plan_dict(p):
    return {
        "policy": p.policy.value,
        "fallback_reason": p.fallback_reason.value,
        "overlap_samples": p.overlap_samples,
        "gap_samples": p.gap_samples,
        "micro_fade_ms": p.micro_fade_ms,
        "crossfade_ms": p.crossfade_ms,
        "target_sample_rate": p.target_sample_rate,
        "use_ncc": p.use_ncc,
        "ncc_sign": p.ncc_sign,
        "ncc_tau_samples": p.ncc_tau_samples,
        "true_peak_required": p.true_peak_required,
        "reload_required": p.reload_required,
    }


def main() -> int:
    path = Path(__file__).parent.parent / "ReferenceVectors" / "gapless_boundary_plan_v1.json"
    vectors = json.loads(path.read_text())
    failures = []
    for case in vectors["cases"]:
        x = inp(case["input"])
        got = plan_dict(r.plan_transition(x))
        if got != case["expected"]:
            failures.append((case["name"], got, case["expected"]))
        tele = r.telemetry_for(x, r.plan_transition(x))
        for key, value in case["telemetry"].items():
            if getattr(tele, key) != value:
                failures.append((case["name"], key, getattr(tele, key), value))
    if failures:
        for failure in failures:
            print("FAIL", failure)
        return 1
    print(f"G5 R4 golden plan vectors: PASS ({len(vectors['cases'])} cases)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
