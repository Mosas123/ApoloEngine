# R6.2a — Production PCM boundary policy

Status: compiled; pure planner only; not wired to the renderer.

- `PCMBoundaryPlanner.decide` for the single supported PCM format.
- `albumExact` only when formats match, `nextReady`, detector accepts and delta == 0.
- Non-zero/rejected boundary -> `emergencyMicrofade` decision (DSP not wired yet).
- Rate/channel mismatch -> fallback reload with the specific reason.
- `nextNotReady` -> fallback reload; never fabricate a seam.

CI: `49049156389` — **233 tests, 0 failures**, TEST SUCCEEDED.
Branch: `r6/transition-scaffold-draft` = `983bd91`.

Next (R6.2b): wire this decision into the finite FFmpeg EOF path behind the
flag, emit `BoundaryRecord`, and keep the old G4 handoff as the fallback for
unsupported policies.
