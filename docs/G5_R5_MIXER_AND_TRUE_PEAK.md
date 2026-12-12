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
- Static safety gain to `-1.0 dBTP` (conservative first pass).
- Budgets measured on 1 s stereo: CPU ~199 ms in Python reference, allocation ~1.5 MiB, bounded sample count.
- Channel mismatch without a map is rejected.

## Results
`G5 R5 normalized mixer + true peak: PASS (8 checks)`

Metrics from the reference run:
- 997 Hz sine: `-6.02 dBTP`
- fs/4 phase test: sample peak `-3.93 dBFS` vs true peak `-0.82 dBTP`
- mix time: `199.2 ms`, mix allocation: `1500.3 KiB`

## Gaps before R5 exit
- **Dynamic limiter envelope (attack/release) is not implemented.** Current safety gain is static and preserves no transition envelope; contract requires a smoothed envelope with `gainReductionDB` telemetry.
- True-peak filter is a 4x windowed-sinc reference with documented error vs ffmpeg; full ITU-R BS.1770 conformance still needs an independent vector suite.
- Per-track EQ/limiter ordering is specified but not yet executed in this reference.
- Multichannel mapping is only rejected on mismatch; no explicit mono/stereo/5.1 map.
- Swift mirror/parity and golden vectors are pending.
- No realtime callback, no bounded SPSC, no `BOUNDARY_DIAG` emission (R6).

## Reference
`Tests/ReferenceModels/g5_mixer_reference.py`
