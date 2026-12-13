# R6.2c — Renderer blocker for emergency micro-fade

Status: stopped before production edit. This is a roadmap stop condition, not a
threshold relaxation.

## Why the current wiring cannot apply emergencyMicrofade
`LibavcodecAudioHost` decodes PCM into `CMSampleBuffer`s and enqueues them
immediately into `AVSampleBufferAudioRenderer`. By the time EOF is known:

- the outgoing tail has already been handed to the renderer;
- the renderer exposes only a global `volume`, with no per-buffer fade or audio
  mix for a gapless tail;
- holding the last buffer to fade it would remove timing ownership and risk an
  active-track underrun, which is an explicit stop condition.

Therefore `albumExact` can keep using G4 (already sample-exact), but
`emergencyMicrofade`/crossfade cannot be applied safely on this renderer.

## Options
A. Interim R6.2c-a: use G4 for `albumExact`; for `emergencyMicrofade` keep G4 and
   emit the advisory record (no DSP). Honest, no audio change, does not satisfy
   the v3.1 emergency requirement.
B. True PCM path: add an opt-in `AVAudioEngine`/`AVAudioPlayerNode` (or equivalent)
   transition renderer with dual players, preallocated ring, normalized mix,
   true-peak limiter, and explicit clock/state integration behind the flag.
   Large, device-tested, and should be its own roadmap increment.
C. Tail-hold hack on the current renderer: rejected (underrun, timestamp, route
   recovery, and Atmos risks).

## Recommendation
Do not modify production DSP yet. Either ship A as an explicit interim with the
emergency requirement marked unmet, or schedule B as the real R6.2c/ R6.3 PCM
renderer spike. R6 telemetry and the PCM ring/mixer remain valid inputs.

## Stop conditions honored
- No stale PCM.
- No nonzero ledger.
- No active-track underrun caused by preload.
- No silent claim that emergencyMicrofade is implemented.
