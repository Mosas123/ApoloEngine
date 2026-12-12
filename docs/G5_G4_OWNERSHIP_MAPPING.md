# G4 successor ownership mapping

Canonical source: `g4/gapless-preload-draft@c5dd088af873360940cd688786742384c463a652`.

## Decoder ownership path

| Contract state | Concrete G4 owner | Prepared ledger | Required rule |
| --- | --- | ---: | --- |
| `idle` | No successor decoder | 0 | Nothing can promote. |
| `preparing` | `DecoderPreload` on `preloadQueue` | 1 | Only this box may open the decoder; failure closes it. |
| `ready` | `PreparedNext` on the serialized host queue | 1 | Generation, lifetime and pending token remain valid. |
| `promoted` | Bounded local transfer inside `start(next:reservation:)` | 1 | First buffer validates before token promotion and active-host mutation. |
| `consumed` | Active `LibavcodecAudioHost.decoder` | 0 | Prepared ownership is gone; active-host ownership is tracked separately. |
| terminal | No prepared owner | 0 | Decoder closed and pending token cancelled/discarded exactly once. |

## Existing linearization points

- `FiniteSuccessorLifetime.reserve()` replaces and cancels an older pending token.
- `nextTrackGeneration` rejects a late decoder-open completion.
- `FiniteSuccessorLifetime.promote()` atomically replaces the active token with the pending token.
- `PreparedNext` is removed before active-host installation, preventing two registry owners.
- `closePreparedNext()` clears the registry slot before closing the decoder.
- `takeRetiredTokens()` invalidates identity and removes both tokens under the lock; cancellation occurs outside the lock.
- `FinitePublicationStamp.isCurrent` fences PCM and callbacks after promotion.

## Failure-path invariants

1. Decoder open failure: close decoder, discard token, prepared ledger returns to zero.
2. Generation/lifetime/token mismatch after open: close decoder, discard token, no publication.
3. First-buffer validation failure: close decoder, discard reservation, active decoder remains untouched.
4. Promotion failure: close decoder, discard reservation, no active-host mutation.
5. Clear/reset while opening: late completion observes invalid generation or lifetime, then closes.
6. Successful promotion: old active token is cancelled, prepared decoder transfers once, and prepared ledger becomes zero.

The token registry and prepared-resource ledger are related but distinct. A current active token may remain after the prepared ledger reaches zero; this is not a prepared-resource leak.
