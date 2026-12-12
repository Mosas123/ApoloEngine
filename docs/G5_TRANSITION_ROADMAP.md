# G5 transition roadmap

Base candidate: ApoloEngine `c5dd088af873360940cd688786742384c463a652` with ApoloFFmpeg A2 `1888b40e32b236b471a87d82595c14e7a9c96287`.

## R0 — Contract freeze (current)

- Add the v3.1 invariant contract.
- Add machine-readable golden vectors.
- Review terminology, off-by-one behavior, lifecycle, and failure semantics.
- No production source changes, compilation, CI, PR, or IPA.

Exit: contract reviewed with no ambiguous sample indexing or ownership transition.

## R1 — Pure reference model

- Implement boundary arithmetic and correlation-weight functions in test-only/reference code.
- Add deterministic detector-policy inputs and multichannel vectors.
- Compare against an independent high-precision reference.

Exit: all vectors exact within declared floating-point tolerance. Still no renderer integration.

## R2 — Lifecycle and cancellation model

- Model `PreparedTransitionSegment` states and single-owner transitions.
- Cover Stop, Replace, Clear Queue, discontinuous seek, route change, late completion, duplicate completion, and cleanup.
- Prove ledger zero and stale-generation non-publication.

Exit: exhaustive state-transition table reviewed and deterministic.

## R3 — G4 prepared payload

- Prepare a frozen PCM prefix or validated encoded-frame payload outside the audio queue.
- Add byte budgeting and active-track priority/preemption.
- Preserve prepared successor across High-to-Lossless current-track upgrades.
- Add non-real-time preparation diagnostics.

Exit: synthetic hostile-network tests show no active-track regression and no stale promotion.

## R4 — Offline G5 boundary planner

- Select album-exact, emergency, smart, correlated-upgrade, bit-perfect, or passthrough policy.
- Produce a preallocated transition plan without touching the renderer.
- Validate discontinuity and NCC confidence policies with authorized fixtures.

Exit: every decision is reproducible and explained by one telemetry record.

## R5 — Offline mixer and true peak

- Implement correlation-normalized mixing and per-track/global DSP ordering.
- Validate true peak against an independent BS.1770/EBU reference.
- Measure CPU, memory, numerical error, headroom, and channel mapping.

Exit: no clipping, no unbounded allocation, and all numerical/error budgets are documented.

## R6 — Renderer integration behind an opt-in flag

- Connect prepared payloads to the shared renderer without changing the default path.
- Emit `BoundaryRecord` through a nonblocking SPSC transport.
- Preserve exact album seams and controlled fallbacks.

Exit: simulator laboratory and sanitizers pass. Only here may CI be authorized.

## R7 — Device laboratory

- Test albums, shuffle/radio, short interludes, seeks, manual skip, background/foreground, route changes, stereo, multichannel, and verified JOC routes.
- Measure actual hardware gaps, CPU, RSS, energy, thermal state, true peak, and audible artifacts.

Exit: evidence meets the contract on physical iPhone. Only here may a dedicated QA IPA be authorized.

## R8 — Adoption and rollback

- Fix WMA output-timeline units before integration.
- Recreate rollback evidence from the exact canonical candidate.
- Remove MPVKit/libmpv and legacy FFmpegKit from the final product when parity gates pass.
- Merge only reviewed commits; retain an immediate rollback path.

Exit: canonical main pins, licenses, packaging, rollback, and QA evidence are complete.

## Stop conditions

Stop and investigate rather than relaxing thresholds when any of the following occurs: stale PCM, nonzero ledger, invalid epoch promotion, active-track underrun caused by preload, unexplained true-peak overshoot, route metadata loss, Atmos degradation, or a test that passes only after increasing a timeout.
