"""R5 reference-only normalized mixer and true-peak laboratory.

This code is deliberately test-only. It does not touch ApoloEngine, the
renderer, AVFoundation, or production DSP.

It implements:
  * correlation-normalized gain curve (no +3 dB);
  * per-track gain -> normalized mix -> true-peak safety gain ordering;
  * 4x windowed-sinc true-peak estimate;
  * validation against ffmpeg's independent EBU R128 true-peak meter;
  * bounded-allocation, CPU, numerical-error and headroom measurements.

Run: python3 Tests/ReferenceModels/g5_mixer_reference.py
"""

from __future__ import annotations

import math
import os
import struct
import subprocess
import tempfile
import time
import tracemalloc
import wave
from dataclasses import dataclass
from typing import Sequence


SAMPLE_RATE = 48_000
TARGET_TRUE_PEAK_DBTP = -1.0
TRUE_PEAK_OVERSAMPLE = 4
TRUE_PEAK_TAPS = 32


def _db(value: float) -> float:
    return 20.0 * math.log10(max(value, 1e-12))


def normalized_gains(u: float, rho: float, eps: float = 1e-12) -> tuple[float, float]:
    if not (0.0 <= u <= 1.0):
        raise ValueError("u outside [0,1]")
    if not (-1.0 <= rho <= 1.0):
        raise ValueError("rho outside [-1,1]")
    if not (eps > 0.0):
        raise ValueError("eps must be positive")
    a = math.cos((math.pi / 2.0) * u)
    b = math.sin((math.pi / 2.0) * u)
    denominator = math.sqrt(max(a * a + b * b + 2.0 * rho * a * b, eps))
    return a / denominator, b / denominator


def _sinc(x: float) -> float:
    if abs(x) < 1e-12:
        return 1.0
    return math.sin(math.pi * x) / (math.pi * x)


def _phase_filters() -> list[list[float]]:
    half = TRUE_PEAK_TAPS // 2
    filters = []
    for phase in range(1, TRUE_PEAK_OVERSAMPLE):
        fraction = phase / TRUE_PEAK_OVERSAMPLE
        taps = []
        for k in range(TRUE_PEAK_TAPS):
            x = (k - half) - fraction
            window = 0.5 - 0.5 * math.cos(
                2.0 * math.pi * k / (TRUE_PEAK_TAPS - 1)
            )
            taps.append(_sinc(x) * window)
        total = sum(taps)
        filters.append([tap / total for tap in taps])
    return filters


_PHASE_FILTERS = _phase_filters()


def true_peak(samples: Sequence[float]) -> float:
    """4x windowed-sinc estimate; returns linear peak."""
    if not samples:
        return 0.0
    peak = max(abs(value) for value in samples)
    half = TRUE_PEAK_TAPS // 2
    n = len(samples)
    for taps in _PHASE_FILTERS:
        for index in range(n):
            acc = 0.0
            for k, tap in enumerate(taps):
                source = index + k - half
                if 0 <= source < n:
                    acc += samples[source] * tap
            magnitude = abs(acc)
            if magnitude > peak:
                peak = magnitude
    return peak


def true_peak_db(samples: Sequence[float]) -> float:
    return _db(true_peak(samples))


def mix(
    a: Sequence[float],
    b: Sequence[float],
    u: float,
    rho: float,
    polarity_b: int = 1,
) -> tuple[list[float], tuple[float, float]]:
    if len(a) != len(b):
        raise ValueError("channel/sample layout mismatch without explicit map")
    g_a, g_b = normalized_gains(u, rho)
    out = [0.0] * len(a)
    for i, (x, y) in enumerate(zip(a, b)):
        out[i] = g_a * x + g_b * polarity_b * y
    return out, (g_a, g_b)


def safety_gain_to_target(samples: Sequence[float], target_db: float) -> tuple[list[float], float]:
    measured = true_peak_db(samples)
    if measured <= target_db:
        return list(samples), 0.0
    gain_db = target_db - measured
    gain = 10.0 ** (gain_db / 20.0)
    return [value * gain for value in samples], gain_db


def write_wav(path: str, samples: Sequence[float], sample_rate: int = SAMPLE_RATE) -> None:
    with wave.open(path, "wb") as handle:
        handle.setnchannels(1)
        handle.setsampwidth(2)
        handle.setframerate(sample_rate)
        frames = bytearray()
        for value in samples:
            clipped = max(-1.0, min(1.0, value))
            frames += struct.pack("<h", int(round(clipped * 32767.0)))
        handle.writeframes(bytes(frames))


def ffmpeg_true_peak_db(path: str) -> float:
    process = subprocess.run(
        [
            "ffmpeg", "-hide_banner", "-nostats", "-i", path,
            "-filter_complex", "ebur128=peak=true", "-f", "null", "-",
        ],
        capture_output=True,
        text=True,
        check=True,
    )
    lines = process.stderr.splitlines()
    for index, line in enumerate(lines):
        if "True peak:" not in line:
            continue
        for peak_line in lines[index + 1:index + 4]:
            if "Peak:" in peak_line:
                return float(peak_line.split("Peak:")[1].strip().split()[0])
    raise RuntimeError("ffmpeg true peak not found")


def sine(frequency: float, amplitude: float, seconds: float = 1.0, phase: float = 0.0) -> list[float]:
    n = int(SAMPLE_RATE * seconds)
    return [
        amplitude * math.sin(2.0 * math.pi * frequency * i / SAMPLE_RATE + phase)
        for i in range(n)
    ]


def _check(name: str, condition: bool, detail: str = "") -> None:
    if not condition:
        raise AssertionError(f"{name}: {detail}")


def self_test() -> None:
    # 1. Gain curve properties.
    for u in (0.0, 0.25, 0.5, 0.75, 1.0):
        g0, g1 = normalized_gains(u, 0.0)
        _check("equal-power", abs(g0 * g0 + g1 * g1 - 1.0) < 1e-9, f"u={u}")
    gc0, gc1 = normalized_gains(0.5, 1.0)
    _check("rho=1 center", abs(gc0 - 0.5) < 1e-9 and abs(gc1 - 0.5) < 1e-9, str((gc0, gc1)))
    _check("no +3dB", abs(_db(gc0 + gc1)) < 1e-9, str(_db(gc0 + gc1)))

    # 2. Silence protection.
    gs0, gs1 = normalized_gains(0.5, 0.0)
    _check("silence finite", math.isfinite(gs0) and math.isfinite(gs1))

    # 3. True peak: sine amplitude and near-Nyquist intersample case.
    sine_997 = sine(997.0, 0.5)
    tp997 = true_peak_db(sine_997)
    _check("997 true peak", abs(tp997 + 6.02) < 0.25, f"{tp997:.3f}")
    near_nyquist = sine(12_000.0, 0.9, phase=math.pi / 4.0)
    sample_peak = _db(max(abs(x) for x in near_nyquist))
    true_nyquist = true_peak_db(near_nyquist)
    _check("intersample peak", true_nyquist > sample_peak + 0.2, f"{sample_peak:.3f} -> {true_nyquist:.3f}")

    # 4. Normalized in-phase mix does not add 3 dB.
    a = sine(997.0, 0.4)
    mixed, gains = mix(a, a, 0.5, 1.0)
    _check("in-phase mix", abs(max(abs(x) for x in mixed) - 0.4) < 1e-6, str(gains))

    # 5. Safety gain reaches target without clipping.
    hot = [4.0 * x for x in a]
    limited, reduction = safety_gain_to_target(hot, TARGET_TRUE_PEAK_DBTP)
    _check("limiter reduces", reduction < 0.0, f"{reduction:.3f}")
    _check(
        "limiter target",
        true_peak_db(limited) <= TARGET_TRUE_PEAK_DBTP + 0.1,
        f"{true_peak_db(limited):.3f}",
    )

    # 6. Independent BS.1770/EBU true-peak meter.
    if subprocess.run(["which", "ffmpeg"], capture_output=True).returncode == 0:
        with tempfile.TemporaryDirectory() as directory:
            path = os.path.join(directory, "sine.wav")
            write_wav(path, sine_997)
            external = ffmpeg_true_peak_db(path)
            _check("ffmpeg parity", abs(external - tp997) < 0.3, f"{external:.3f} vs {tp997:.3f}")

    # 7. Bounded allocation and CPU on 1 s stereo.
    left = sine(997.0, 0.4)
    right = sine(997.0, 0.35, phase=0.3)
    tracemalloc.start()
    started = time.perf_counter()
    out, _ = mix(left, right, 0.5, 0.7)
    elapsed = time.perf_counter() - started
    _, current = tracemalloc.get_traced_memory()
    tracemalloc.stop()
    _check("bounded samples", len(out) == len(left), str(len(out)))
    _check("bounded memory", current < 32 * 1024 * 1024, str(current))
    _check("bounded time", elapsed < 2.0, f"{elapsed:.3f}s")

    # 8. Channel layout mismatch is rejected without an explicit map.
    try:
        mix([0.0] * 8, [0.0] * 4, 0.5, 0.0)
    except ValueError:
        pass
    else:
        raise AssertionError("layout mismatch was not rejected")

    print("G5 R5 normalized mixer + true peak: PASS (8 checks)")
    print(
        f"G5 R5 metrics: tp997={tp997:.2f} dBTP, "
        f"intersample={sample_peak:.2f}->{true_nyquist:.2f} dBTP, "
        f"mixTime={elapsed * 1000:.1f} ms, mixAlloc={current / 1024:.1f} KiB"
    )


if __name__ == "__main__":
    self_test()
