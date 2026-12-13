# R6.0 — Inert boundary scaffold

Status: compiled; no behavior change.

- `BoundaryRecord`: fixed-width schema 2 fields (sample indices, policy, fallback, rates, channels, NCC, gain reduction, true peak, flags).
- `BoundaryPolicy` / `BoundaryFallback` / `BoundaryFlags`.
- `BoundaryRecordRing`: fixed capacity, FIFO, drop counter. **R6.0 is single-threaded scaffold; not audio-thread safe. R6.1 replaces indices with SPSC atomics before realtime use.**
- `BoundaryRecordSink` + `InertBoundaryRecordSink`.
- `GaplessTransitionConfiguration.inert` with both flags false; nothing reads it yet.
- Tests: 5 new tests (default inert, gap/overlap arithmetic, bounded FIFO/drop, capacity >=1, inert sink).

CI: `49043146229` — **220 tests, 0 failures**, TEST SUCCEEDED.
Branch: `r6/transition-scaffold-draft` = `c4b71375` (local at time of writing).
