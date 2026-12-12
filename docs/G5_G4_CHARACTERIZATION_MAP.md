# G4 characterization map for G5

Canonical baseline: `g4/gapless-preload-draft@c5dd088af873360940cd688786742384c463a652`.

This map records what G4 already owns. It is a non-reimplementation rule: G5 may characterize and consume these behaviors, but must not create a competing queue, preload controller, epoch system, or successor lifetime.

## Existing G4 surfaces

| Contract concern | Canonical implementation | Characterization obligation |
| --- | --- | --- |
| App queue and identity | `PlayQueue`, `currentExternalID`, `preparedNextExternalID` | Preserve ordering and reject stale EOF/identity events. |
| Enqueue reservation | `ApoloEngine.enqueueNext` captures `loadEpoch`, `upcomingGeneration`, and route | Prove late probe/preload completion cannot publish after invalidation. |
| Queue invalidation | `clearQueue` advances `upcomingGeneration` and clears both hosts | Prove Clear Queue makes every outstanding successor unpromotable. |
| Route-specific readiness | `PreparedGaplessPolicy.hasPreparedNext` | Keep AVPlayer and libavcodec readiness independent and explicit. |
| Libav prepared decoder | `LibavcodecAudioHost.PreparedNext` and `enqueueNext` | Reuse the opened decoder and token; do not add a second prepared-decoder owner. |
| Successor lifetime | `FiniteSuccessorLifetime`, publication stamp, playback epoch, generation | Map v3.1 lifecycle names onto the existing single-owner state rather than replacing it. |
| Promotion at EOF | `start(next:reservation:)` | Characterize commit, first successor PCM, failure cleanup, and stale-token rejection. |
| Prepared cleanup | `closePreparedNext`, `clearNext`, generation invalidation | Prove cleanup is idempotent and late preload cannot republish. |
| Existing diagnostics | `finitePCMPrepared`, `finiteSuccessorCommitted`, `finiteSuccessorFirstPCM`, invalidation/reset events | Extend at the boundary only; preserve existing evidence. |

## Known contract deltas to test before changing code

These are questions, not assumed defects:

1. Whether every Stop, Replace, discontinuous seek, and route replacement invalidates the same successor surfaces as Clear Queue.
2. Whether the current-track High-to-Lossless upgrade changes `loadEpoch` or route in a way that incorrectly destroys a valid successor.
3. Whether G4 exposes enough immutable identity and format information for G5 to revalidate immediately before promotion.
4. Whether all prepared decoder, token, network, metadata, and PCM allocations can be accounted under one `maxPreparedBytes` ledger.
5. Whether promotion telemetry can produce one stable boundary record without blocking the renderer.

No production edit is authorized by this map. Each delta requires a deterministic failing characterization first.
