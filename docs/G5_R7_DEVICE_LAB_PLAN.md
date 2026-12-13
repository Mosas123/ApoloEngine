# G5 R7 — Device lab plan (existing paths only)

Status: planning only. No build, CI, IPA or production edit.

## Scope
Validate the paths that actually exist after G4 + R6 interim:
- G4 sample-exact handoff and prepared successor.
- `albumExact` via G4.
- Advisory `BoundaryRecord` with `emergencyDSPUnavailable`/`advisoryOnly`.
- **Not** emergency micro-fade or crossfade; those require the future PCM renderer.

## Configurations
- A: ApoloEngine `c5dd088` + ApoloFFmpeg A2 `1888b40e`.
- B: same engine + FFmpegBuild `c12701eb` (rollback/regression).
- App QA control: build 1075 (does not pin R6; flag is inert).
- Device: iPhone wired, Bluetooth, built-in speaker; iOS current; low-power off.

## Scenarios
1. Album exact, 5 transitions: AAC/M4A light and FLAC/ALAC heavy.
2. Short next track (Empty Spaces 18.3 s) after a long track.
3. Mixed sources: JioSaavn cached upgrade, YouTube, addon FLAC.
4. High→Lossless upgrade during playback; `preparedNext` survives.
5. Seek/scrub, pause/resume, manual skip, clear queue.
6. Calls, route changes, Bluetooth connect/disconnect, background 10 min.
7. Atmos via AVPlayer; FFmpeg forced route for comparison.
8. Soak: 60–90 min, repeated loads/seeks/cancels.
9. A/B: A2 vs FFmpegBuild on the same scenarios.

## Metrics and gates
- Transition gap at EOF: no `PLAYBACK_END` when a successor is prepared; `GAPLESS_ADVANCE` and first audio within the measured target.
- `BoundaryRecord`: one per boundary, `advisoryOnly` on unapplied policies, no stale generation.
- No active-track underrun caused by preload; playback clock never runs past duration without `.finished`.
- RSS: no sustained growth after warmup; ledger zero for prepared resources.
- CPU/energy/thermal: no runaway after 60 min; no thermal throttling.
- Route/call recovery: resumes; no silent stop; no timer past duration.
- Atmos: AVPlayer path unchanged; FFmpeg limit documented.

## Instrumentation
- App/engine logs: `GAPLESS_*`, `PLAYBACK_END`, `nativeEOF`, `autoFlush`, `BoundaryRecord` fields.
- Instruments: Allocations, Leaks, Time Profiler, System Trace; device only.
- Capture: log per scenario, device model/iOS, route, source, format.

## Prerequisites and blockers
- No emergency/crossfade DSP yet; do not mark those gates as passed.
- App Apollo fixes (ApolloTube/proxy/calls) are parked; source failures may block scenarios 3/6.
- Diff E (`autoFlush` end-of-track) is a known engine bug; it must be fixed or explicitly excluded from R7 pass.
- A2 release promotion is still deferred.

## Exit
- Matrix run on A and B with pass/fail per scenario.
- No unexplained true-peak overshoot, underrun, stale PCM, route loss or Atmos degradation.
- Any failure gets a deterministic repro and a named owner before R8.
