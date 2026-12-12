"""R4 reference-only boundary planner for G5 v3.1.

This module selects a transition policy from authorized, already-measured
inputs and renders a deterministic plan plus one telemetry record. It does not
touch the renderer, allocate PCM, or call production code.

Run: python3 Tests/ReferenceModels/g5_boundary_planner_reference.py
"""

from __future__ import annotations

from dataclasses import dataclass, asdict
from enum import Enum
from typing import Optional


class Mode(str, Enum):
    SMOOTH = "smooth"
    BIT_PERFECT = "bitPerfect"


class Continuity(str, Enum):
    ALBUM = "album"
    STANDARD = "standard"


class Route(str, Enum):
    PCM = "pcm"
    PASSTHROUGH = "passthrough"
    UNKNOWN = "unknown"


class Policy(str, Enum):
    ALBUM_EXACT = "albumExact"
    EMERGENCY_MICROFADE = "emergencyMicrofade"
    SMART_CROSSFADE = "smartCrossfade"
    CORRELATED_UPGRADE = "correlatedUpgrade"
    BIT_PERFECT_SWITCH = "bitPerfectSwitch"
    ATMOS_FRAME_SWITCH = "atmosFrameSwitch"
    FALLBACK_RELOAD = "fallbackReload"


class FallbackReason(str, Enum):
    NONE = "none"
    DISCONTINUITY = "discontinuity"
    NEXT_NOT_READY = "nextNotReady"
    SAMPLE_RATE_SWITCH = "sampleRateSwitch"
    CODEC_SWITCH = "codecSwitch"
    CHANNEL_LAYOUT = "channelLayout"
    LOW_CORRELATION = "lowCorrelation"
    ATMOS_PASSTHROUGH = "atmosPassthrough"


@dataclass(frozen=True)
class Format:
    codec: str
    sample_rate: int
    channels: int
    layout: str

    def same_timing(self, other: "Format") -> bool:
        return self.sample_rate == other.sample_rate

    def same_pcm(self, other: "Format") -> bool:
        return (
            self.codec == other.codec
            and self.sample_rate == other.sample_rate
            and self.channels == other.channels
            and self.layout == other.layout
        )


@dataclass(frozen=True)
class NCC:
    """Measured on the same recording, off the audio thread."""

    confidence: float
    rho: float
    sign: int
    tau_samples: int
    expected_tau_samples: int
    window_samples: int

    def usable(self, min_confidence: float = 0.80) -> bool:
        if not (0.0 <= self.confidence <= 1.0):
            return False
        if not (-1.0 <= self.rho <= 1.0):
            return False
        if self.sign not in (-1, 1):
            return False
        if self.window_samples <= 0:
            return False
        if abs(self.tau_samples) > self.window_samples:
            return False
        if abs(self.tau_samples - self.expected_tau_samples) > self.window_samples:
            return False
        return self.confidence >= min_confidence


@dataclass(frozen=True)
class PlannerInput:
    mode: Mode
    continuity: Continuity
    route: Route
    same_recording: bool
    is_upgrade: bool
    outgoing: Format
    incoming: Format
    delta_samples: int
    detector_rejected: bool
    next_ready: bool
    same_physical_route: bool
    frame_aligned: bool
    ncc: Optional[NCC] = None
    channel_map_available: bool = True


@dataclass(frozen=True)
class Plan:
    policy: Policy
    fallback_reason: FallbackReason
    overlap_samples: int = 0
    gap_samples: int = 0
    micro_fade_ms: float = 0.0
    crossfade_ms: float = 0.0
    target_sample_rate: int = 0
    use_ncc: bool = False
    ncc_sign: int = 1
    ncc_tau_samples: int = 0
    true_peak_required: bool = False
    reload_required: bool = False


@dataclass(frozen=True)
class Telemetry:
    """One record per boundary; fields are stable and reproducible."""

    policy: str
    fallback_reason: str
    outgoing_codec: str
    incoming_codec: str
    outgoing_rate: int
    incoming_rate: int
    delta_samples: int
    c0: int
    c1: int
    overlap_samples: int
    gap_samples: int
    ncc_confidence: Optional[float]
    ncc_rho: Optional[float]
    ncc_sign: int
    ncc_tau_samples: int
    true_peak_required: bool
    reload_required: bool


def plan_transition(x: PlannerInput) -> Plan:
    """Priority order is normative; later branches must not override earlier."""

    # 0. No successor: never fabricate a gapless plan.
    if not x.next_ready:
        return Plan(
            policy=Policy.FALLBACK_RELOAD,
            fallback_reason=FallbackReason.NEXT_NOT_READY,
            reload_required=True,
        )

    # 1. Passthrough / Atmos: frame-boundary switch, never PCM crossfade.
    if x.route == Route.PASSTHROUGH:
        if x.same_physical_route and x.frame_aligned:
            return Plan(
                policy=Policy.ATMOS_FRAME_SWITCH,
                fallback_reason=FallbackReason.NONE,
                target_sample_rate=x.incoming.sample_rate,
            )
        return Plan(
            policy=Policy.FALLBACK_RELOAD,
            fallback_reason=FallbackReason.ATMOS_PASSTHROUGH,
            reload_required=True,
        )

    # 2. Bit-perfect: deliver native samples or report a controlled switch.
    if x.mode == Mode.BIT_PERFECT:
        if x.outgoing.same_pcm(x.incoming):
            return Plan(
                policy=Policy.BIT_PERFECT_SWITCH,
                fallback_reason=FallbackReason.NONE,
                target_sample_rate=x.incoming.sample_rate,
            )
        reason = (
            FallbackReason.SAMPLE_RATE_SWITCH
            if not x.outgoing.same_timing(x.incoming)
            else FallbackReason.CODEC_SWITCH
        )
        return Plan(
            policy=Policy.FALLBACK_RELOAD,
            fallback_reason=reason,
            reload_required=True,
        )

    # 3. Explicit layout mismatch requires a map before any transition.
    if x.outgoing.channels != x.incoming.channels or x.outgoing.layout != x.incoming.layout:
        if not x.channel_map_available:
            return Plan(
                policy=Policy.FALLBACK_RELOAD,
                fallback_reason=FallbackReason.CHANNEL_LAYOUT,
                reload_required=True,
            )

    # 4. Same recording High -> Lossless: NCC when trustworthy; safe fade else.
    if x.same_recording or x.is_upgrade:
        if x.ncc is not None and x.ncc.usable():
            return Plan(
                policy=Policy.CORRELATED_UPGRADE,
                fallback_reason=FallbackReason.NONE,
                overlap_samples=0,
                gap_samples=max(x.delta_samples, 0),
                crossfade_ms=50.0,
                target_sample_rate=x.incoming.sample_rate,
                use_ncc=True,
                ncc_sign=x.ncc.sign,
                ncc_tau_samples=x.ncc.tau_samples,
                true_peak_required=True,
            )
        return Plan(
            policy=Policy.SMART_CROSSFADE,
            fallback_reason=FallbackReason.LOW_CORRELATION,
            overlap_samples=max(-x.delta_samples, 0),
            gap_samples=max(x.delta_samples, 0),
            crossfade_ms=200.0,
            target_sample_rate=x.incoming.sample_rate,
            true_peak_required=True,
        )

    # 5. Album continuity: exact only when the boundary is continuous.
    if x.continuity == Continuity.ALBUM:
        if x.detector_rejected:
            return Plan(
                policy=Policy.EMERGENCY_MICROFADE,
                fallback_reason=FallbackReason.DISCONTINUITY,
                overlap_samples=max(-x.delta_samples, 0),
                gap_samples=max(x.delta_samples, 0),
                micro_fade_ms=8.0,
                target_sample_rate=x.incoming.sample_rate,
                true_peak_required=True,
            )
        if x.delta_samples == 0:
            return Plan(
                policy=Policy.ALBUM_EXACT,
                fallback_reason=FallbackReason.NONE,
                target_sample_rate=x.outgoing.sample_rate,
            )
        # A non-zero boundary is not album-exact: use a bounded safe fade.
        return Plan(
            policy=Policy.EMERGENCY_MICROFADE,
            fallback_reason=FallbackReason.DISCONTINUITY,
            overlap_samples=max(-x.delta_samples, 0),
            gap_samples=max(x.delta_samples, 0),
            micro_fade_ms=8.0,
            target_sample_rate=x.incoming.sample_rate,
            true_peak_required=True,
        )

    # 6. Independent tracks: bounded smart crossfade.
    return Plan(
        policy=Policy.SMART_CROSSFADE,
        fallback_reason=FallbackReason.NONE,
        overlap_samples=max(-x.delta_samples, 0),
        gap_samples=max(x.delta_samples, 0),
        crossfade_ms=200.0,
        target_sample_rate=x.incoming.sample_rate,
        true_peak_required=True,
    )


def telemetry_for(x: PlannerInput, plan: Plan) -> Telemetry:
    return Telemetry(
        policy=plan.policy.value,
        fallback_reason=plan.fallback_reason.value,
        outgoing_codec=x.outgoing.codec,
        incoming_codec=x.incoming.codec,
        outgoing_rate=x.outgoing.sample_rate,
        incoming_rate=x.incoming.sample_rate,
        delta_samples=x.delta_samples,
        c0=0,
        c1=max(1, x.incoming.channels),
        overlap_samples=plan.overlap_samples,
        gap_samples=plan.gap_samples,
        ncc_confidence=None if x.ncc is None else x.ncc.confidence,
        ncc_rho=None if x.ncc is None else x.ncc.rho,
        ncc_sign=plan.ncc_sign,
        ncc_tau_samples=plan.ncc_tau_samples,
        true_peak_required=plan.true_peak_required,
        reload_required=plan.reload_required,
    )


def _format(codec="flac", rate=48000, channels=2, layout="stereo") -> Format:
    return Format(codec=codec, sample_rate=rate, channels=channels, layout=layout)


def _ncc(confidence=0.95, rho=0.98, sign=1, tau=0) -> NCC:
    return NCC(
        confidence=confidence,
        rho=rho,
        sign=sign,
        tau_samples=tau,
        expected_tau_samples=0,
        window_samples=64,
    )


def _check(name: str, cond: bool, detail: str = "") -> None:
    if not cond:
        raise AssertionError(f"{name}: {detail}")


def self_test() -> None:
    album = _format()
    piano = _format(codec="m4a", rate=44100)
    base = dict(
        mode=Mode.SMOOTH,
        continuity=Continuity.ALBUM,
        route=Route.PCM,
        same_recording=False,
        is_upgrade=False,
        outgoing=album,
        incoming=album,
        delta_samples=0,
        detector_rejected=False,
        next_ready=True,
        same_physical_route=True,
        frame_aligned=True,
    )

    p = plan_transition(PlannerInput(**base))
    _check("album exact", p.policy == Policy.ALBUM_EXACT, str(p))

    p = plan_transition(PlannerInput(**{**base, "detector_rejected": True}))
    _check("album emergency", p.policy == Policy.EMERGENCY_MICROFADE, str(p))
    _check("micro bounds", 2.0 <= p.micro_fade_ms <= 10.0, str(p))

    p = plan_transition(PlannerInput(**{
        **base,
        "same_recording": True,
        "is_upgrade": True,
        "ncc": _ncc(),
    }))
    _check("correlated upgrade", p.policy == Policy.CORRELATED_UPGRADE, str(p))
    _check("ncc sign", p.ncc_sign == 1, str(p))
    _check("true peak", p.true_peak_required, str(p))

    p = plan_transition(PlannerInput(**{
        **base,
        "same_recording": True,
        "is_upgrade": True,
        "ncc": _ncc(confidence=0.4),
    }))
    _check("low ncc", p.policy == Policy.SMART_CROSSFADE, str(p))
    _check("low ncc reason", p.fallback_reason == FallbackReason.LOW_CORRELATION, str(p))

    p = plan_transition(PlannerInput(**{
        **base,
        "mode": Mode.BIT_PERFECT,
    }))
    _check("bit perfect", p.policy == Policy.BIT_PERFECT_SWITCH, str(p))

    p = plan_transition(PlannerInput(**{
        **base,
        "mode": Mode.BIT_PERFECT,
        "incoming": piano,
    }))
    _check("bit perfect rate", p.policy == Policy.FALLBACK_RELOAD, str(p))
    _check("bit perfect reason", p.fallback_reason == FallbackReason.SAMPLE_RATE_SWITCH, str(p))

    p = plan_transition(PlannerInput(**{
        **base,
        "route": Route.PASSTHROUGH,
    }))
    _check("atmos frame", p.policy == Policy.ATMOS_FRAME_SWITCH, str(p))

    p = plan_transition(PlannerInput(**{
        **base,
        "route": Route.PASSTHROUGH,
        "frame_aligned": False,
    }))
    _check("atmos fallback", p.policy == Policy.FALLBACK_RELOAD, str(p))
    _check("atmos reason", p.fallback_reason == FallbackReason.ATMOS_PASSTHROUGH, str(p))

    p = plan_transition(PlannerInput(**{**base, "next_ready": False}))
    _check("not ready", p.policy == Policy.FALLBACK_RELOAD, str(p))
    _check("not ready reason", p.fallback_reason == FallbackReason.NEXT_NOT_READY, str(p))

    p = plan_transition(PlannerInput(**{
        **base,
        "continuity": Continuity.STANDARD,
        "delta_samples": 480,
    }))
    _check("standard smart", p.policy == Policy.SMART_CROSSFADE, str(p))
    _check("smart bounds", 100.0 <= p.crossfade_ms <= 250.0, str(p))

    p = plan_transition(PlannerInput(**{
        **base,
        "incoming": _format(channels=6, layout="5.1"),
        "channel_map_available": False,
    }))
    _check("layout fallback", p.policy == Policy.FALLBACK_RELOAD, str(p))
    _check("layout reason", p.fallback_reason == FallbackReason.CHANNEL_LAYOUT, str(p))

    print("G5 R4 boundary planner reference: PASS (12 cases)")


if __name__ == "__main__":
    self_test()
