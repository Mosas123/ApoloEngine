# G5 R4 — Offline boundary planner (reference-only)

Status: draft reference; no renderer integration, no production edit, no CI.

## Priority (normative)
1. `nextNotReady` → reload; never invent a gapless plan.
2. Passthrough/Atmos → `atmosFrameSwitch` only on the same physical route and a valid frame boundary; otherwise `atmosPassthrough` reload.
3. Bit-perfect → native switch only if codec/rate/channels/layout match; otherwise controlled reload with `sampleRateSwitch` or `codecSwitch`.
4. Layout mismatch without an explicit channel map → reload (`channelLayout`).
5. Same recording / High→Lossless → `correlatedUpgrade` if NCC confidence is usable; else `smartCrossfade` + `lowCorrelation`.
6. Album continuity → `albumExact` only for `deltaSamples == 0` and a continuous detector; a rejected boundary or nonzero delta becomes `emergencyMicrofade` (8 ms, bounded 2–10 ms).
7. Standard independent tracks → `smartCrossfade` (200 ms, bounded 100–250 ms).

## Outputs
- One `Plan`: policy, fallback reason, overlap/gap samples, fade windows, target rate, NCC sign/tau, true-peak required, reload required.
- One `Telemetry` record per boundary with stable fields; no allocated buffers.

## Reference
`Tests/ReferenceModels/g5_boundary_planner_reference.py` implements the table and 12 self-test cases; run with `python3`.

Current result:
`G5 R4 boundary planner reference: PASS (12 cases)`

## Open R4 items
- Port the same table to Swift reference for parity with `G5GaplessReference`.
- Add golden JSON cases (policy + plan + telemetry) for later R1-style parity.
- Decide whether `albumExact` may accept a signed overlap when the detector passes; current reference only accepts `delta == 0`.
- True-peak limiter parameters stay in R5; R4 only marks `truePeakRequired`.
