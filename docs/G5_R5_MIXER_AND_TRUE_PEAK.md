# G5 R5 — Offline mixer and true peak (draft reference)

Status: reference-only. No renderer, production DSP, CI, or IPA.

## Implemented
- Correlation-normalized gains:
  `a = cos(pi/2*u)`, `b = sin(pi/2*u)`,
  `D = sqrt(max(a² + b² + 2*rho*a*b, eps))`, `gA=a/D`, `gB=b/D`.
  Verified: `rho=0` equal-power, `rho=1` center gives 0.5/0.5, no +3 dB.
- Offline mix with explicit B polarity and rejection of mismatched layouts.
- Ordering: per-track input -> normalized mix -> true-peak safety gain.
- 4x windowed-sinc true-peak estimator; validated against ffmpeg `ebur128=peak=true`.
- Dynamic block limiter with attack/release, one-block lookahead, positive `gainReductionDB`, and a final static safety trim if the measured true peak still exceeds the target.
- Explicit `mono->stereo` (power-preserving) and `stereo->mono` maps; `5.1->stereo` is rejected without a map.
- Executed ordering: per-track gain -> normalized mix -> envelope limiter.
- BS.1770/EBU matrix: 997/12k/15k Hz at two amplitudes, max error `0.486 dB` vs ffmpeg.
- Budgets measured on 1 s stereo: CPU ~199 ms in Python reference, allocation ~1.5 MiB, bounded sample count.
- Channel mismatch without a map is rejected.

## Results
`G5 R5 normalized mixer + true peak: PASS (12 checks)`

Metrics from the reference run:
- 997 Hz sine: `-6.02 dBTP`
- fs/4 phase test: sample peak `-3.93 dBFS` vs true peak `-0.82 dBTP`
- mix time: `231.5 ms`, mix allocation: `1500.3 KiB`
- limiter reduction: `10.93 dB`
- BS.1770 max error: `0.486 dB`

## Gaps before R5 exit
- Limiter is block-based with a final static trim; a fully oversampled sample envelope and formal artifact audit remain.
- BS.1770 validation is a 6-case matrix vs ffmpeg, not an official conformance suite.
- Per-track EQ is not executed; only per-track gain is in the ordering.
- 5.1 explicit map is not defined; non-identity layouts are rejected.
- Golden mixer vectors added: `Tests/ReferenceVectors/gapless_mixer_r5_v1.json` + `g5_mixer_vector_runner.py` (20 cases PASS).
- Swift mirror for gain curve, mix and channel maps added: `Tests/ReferenceModels/G5MixerReference.swift`.
- True-peak/limiter Swift parity and EQ execution still pending.
- No realtime callback, no bounded SPSC, no `BOUNDARY_DIAG` emission (R6).

## Reference
`Tests/ReferenceModels/g5_mixer_reference.py`
