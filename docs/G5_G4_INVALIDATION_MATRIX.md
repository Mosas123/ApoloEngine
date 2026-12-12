# G4 invalidation characterization matrix

Canonical source: `g4/gapless-preload-draft@c5dd088af873360940cd688786742384c463a652`.

Status: source-level characterization candidate. It records existing behavior and the v3.1 expectation; it does not authorize a production edit.

| Event | Current G4 guards | Prepared successor | Boundary plan | Required characterization |
| --- | --- | --- | --- | --- |
| Clear Queue | Engine `upcomingGeneration`; AV `upcomingGeneration`; libav `nextTrackGeneration` plus pending-token clear | Invalidated | Invalidated | Late AV asset load and late libav decoder open must not publish. |
| Stop | Engine `loadEpoch`; AV `loadGeneration` plus item reset; libav reset/lifetime retirement plus `nextTrackGeneration`; queue clear | Invalidated | Invalidated | No callback, PCM, UI state, or decoder survives Stop. |
| New manual load / different identity | Engine `loadEpoch`; selected host load/stop/reset | Invalidated | Invalidated | Previous successor cannot promote into the newly selected queue context. |
| Output-route replacement | Opposite host `stop`; selected host load; route captured by engine reservation | Invalidated | Invalidated | A reservation created for the old route cannot publish on the new route. |
| Seek in the same current item | Engine epoch and successor generations remain stable; AV invalidates clock baseline | Preserved when identity/route/format/lifetime remain valid | Invalidated and recomputed | Seeking must not force successor re-download or decoder reopen. |
| Same-identity metadata/gain replacement | `PlayQueue.replace` updates the matched value | Preserved | Recomputed only if DSP parameters change | Identity must remain stable; no duplicate queue entry. |
| Pause/resume | Playback intent only | Preserved | Retimed if required | Pause must not discard already-prepared successor work. |
| Late engine probe after epoch change | `reservationEpoch == loadEpoch` | Rejected | Not published | Queue/UI must not receive the stale result. |
| Late AV preparation after Clear Queue | load and upcoming generations must both match | Rejected | Not published | Item must never be inserted. |
| Late libav preload after Clear Queue/reset | lifetime, reservation token, generation, finite owner and session mode must match | Rejected; decoder closed and token discarded | Not published | Ownership ledger must return to zero. |

## Contract correction established by this matrix

A discontinuous seek is not equivalent to replacing the queue. It invalidates time-dependent transition planning and same-track upgrade alignment, but it does not invalidate a prepared next track that is still the same queue entry on the same valid route and destination format.

This distinction preserves the completed G4 preload work and prevents unnecessary network, probe, and decoder repetition after scrubbing.
