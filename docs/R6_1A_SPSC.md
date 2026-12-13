# R6.1a — Lock-free SPSC boundary ring

Status: compiled; no behavior change.

- `BoundaryRecordRing` is now a final class with `Synchronization.Atomic<UInt64>`
  head/tail indices, fixed `UnsafeMutableBufferPointer<BoundaryRecord>` storage,
  no locks, and no allocation after `init`.
- Producer/consumer contract: exactly one of each; `tryPush`/`tryPop` never block.
- `dropped` counts rejected push attempts while the ring is full. A producer that
  retries a rejected record is not losing it; a sink that does not retry does.
- Added a concurrent producer/consumer test (`testSPSCConcurrentPushPop`).

CI: `49046112531` — **221 tests, 0 failures**, TEST SUCCEEDED.
Branch: `r6/transition-scaffold-draft` = `8d1686a`.

Next: R6.1b — finite PCM transition ring for one format, feature flag off by default.
