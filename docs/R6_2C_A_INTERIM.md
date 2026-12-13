# R6.2c-a — Interim close (albumExact + advisory emergency)

Status: compiled; feature flag off by default; no audio behavior change.

Decision: option A from `R6_2C_RENDERER_BLOCKER.md`.

- `albumExact` continues to use the existing G4 handoff (sample-exact).
- `emergencyMicrofade` is **not applied** on the AVSampleBuffer renderer.
  The advisory `BoundaryRecord` carries `emergencyDSPUnavailable`.
- `fallbackReload` decisions are recorded but still use G4; reload semantics are
  not changed in this interim.
- Real emergency/crossfade DSP is deferred to a future PCM renderer increment.
- The v3.1 emergency-fade requirement remains **unmet by design**; this is
  recorded, not hidden.

Next roadmap after accepting A: R7 device lab for the paths that exist, or open
the PCM renderer project separately. No silent claim of emergencyMicrofade.
