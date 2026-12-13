# R6.2b — Advisory boundary emission at FFmpeg EOF

Status: compiled; feature flag off by default; no audio behavior change.

- `ApoloEngine` accepts `gaplessConfiguration` and a `boundaryRecordSink` (default inert).
- `LibavcodecAudioHost` receives both; PCM planner runs at finite FFmpeg EOF only when
  `pcmTransitionEnabled == true`.
- Emits one `BoundaryRecord` with sample indices, policy/fallback, rates, channels,
  FNV-1a identity, and reload flag.
- **Advisory only:** the actual handoff still uses G4. Emergency/crossfade DSP is not
  applied yet; `R6.2c` will consume the plan.
- Detector currently reports accepted (`detectorRejected=false`); real boundary
  detector is still R6.2c.

CI: `49050051941` — **233 tests, 0 failures**, TEST SUCCEEDED.
Branch: `r6/transition-scaffold-draft` = `1c97dee`.

Next: R6.2c — consume the plan for `albumExact`/`emergencyMicrofade` on the PCM
path, keeping G4 fallback for unsupported policies.
