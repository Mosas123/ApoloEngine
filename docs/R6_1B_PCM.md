# R6.1b — One-format PCM transition scaffold

Status: compiled; feature still inert/off.

- `PCMTransitionFormat.stereo48k` (48 kHz, 2 ch, interleaved Float32).
- `PCMTransitionRing`: lock-free SPSC ring, whole-frame writes/reads, fixed
  capacity, no allocation after `init`; rejects partial frames.
- `PCMTransitionMixer`: correlation-normalized gains and preallocated interleaved
  mix; rejects invalid progress/sizes without writing.
- Nothing in the playback path constructs or reads these types yet.
- Tests: ring read/write/wrap/full/partial, gain curve (no +3 dB), in-phase mix,
  invalid-progress no-write.

CI: `49047862853` — **227 tests, 0 failures**, TEST SUCCEEDED.
Branch: `r6/transition-scaffold-draft` = `a05b044`.

Next: R6.2 — wire the opt-in PCM transition into the finite FFmpeg path for one
format, keeping the feature flag false by default and AVPlayer/Atmos untouched.
