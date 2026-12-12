# G5 R6 — Renderer integration plan (opt-in)

Status: design only. No production edit, no CI, no IPA.

## Scope
- Add a G5 transition path **behind an opt-in flag**; default playback remains exactly G4.
- Start with finite PCM/FFmpeg tracks (LibavcodecAudioHost), where the engine owns PCM.
- Keep AVPlayer native/queue handoff and Atmos/passthrough untouched in this phase.

## Components
1. `GaplessTransitionFeature` flag and A/B switch; default off.
2. `BoundaryRecord` fixed-size telemetry struct + nonblocking SPSC ring (no allocation/locks in the audio callback).
3. `PreparedTransition` handle from G4: queue identity, epoch/generation, format, decoder lease, first-buffer readiness.
4. `PCMTransitionRenderer` for finite PCM: bounded ring, plan from R4, normalized mix, envelope limiter, exact album seam.
5. Fallback controller: if the prepared payload/format/route is not valid at promotion, publish `BoundaryRecord` with the R4 fallback reason and keep G4 behavior.

## Non-goals
- Do not replace AVPlayerHost for native/Atmos.
- Do not crossfade encoded E-AC-3/JOC/AC-4/TrueHD bitstreams.
- Do not change the default path before simulator/sanitizer gates.
- Do not duplicate G4 queue/epoch/ownership/cancellation.

## Gates
- `feature flag = false` produces byte-identical behavior to G4 in regression.
- `feature flag = true`: exact album seams, no underrun, ledger zero, no stale PCM.
- BoundaryRecord: one record per boundary, fixed fields, no blocking.
- ASan/TSan + soak on simulator; only then may CI be authorized.

## Risks
- Two clock/render paths can diverge; keep one active at a time and reuse G4 promotion.
- Sample-rate/layout changes must fall back, not silently mix.
- Route changes invalidate prepared payloads; R2 matrix applies.
- Any active-track underrun caused by preload is a stop condition.

## Sequence
- R6.0: interfaces + flag + inert BoundaryRecord ring (no behavior change).
- R6.1: finite PCM ring/transition for one format, off by default.
- R6.2: album-exact and emergency policies from R4; fallbacks.
- R6.3: telemetry and ledger accounting.
- R6.4: simulator/sanitizer lab, then request CI.
