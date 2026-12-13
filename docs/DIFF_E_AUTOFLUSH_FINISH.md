# Diff E — End-boundary automatic flush finishes the track

Bug: a route/auto flush within 0.5 s of the final sample was ignored
(`renderer.autoFlush ignoredAtEnd`). The renderer had already discarded its
tail, `decoderEOF` might never arrive, and the app timer continued past the
duration without advancing.

Fix:
- `RendererFlushPolicy.shouldFinishAtEnd` identifies a flush at/after the final
  scheduled sample.
- `handleAutomaticFlush` calls `finishFiniteAtEnd(reason: "autoFlush")` instead
  of returning, unless a prepared successor is pending.
- With a successor pending, the flush is left to the normal decoder EOF/start
  path (`autoFlushFinishDeferred reason=successorPending`).
- Extracted the existing decoder-EOF finish scheduler into
  `finishFiniteAtEnd`; both paths publish `.finished` after the remaining tail
  plus 0.3 s, with token/epoch/cancellation guards.
- Diagnostics: `autoFlushFinishScheduled`, `finishScheduled reason=autoFlush`,
  `finishFired reason=autoFlush`, `autoFlushFinishDeferred`.

Tests:
- final-boundary flush => finish, not reprime;
- before margin => reprime, no finish;
- finished/invalid timeline => no finish;
- existing flush-policy tests preserved.

CI: `49053353959` — **237 tests, 0 failures**, TEST SUCCEEDED.
Branch: `r6/transition-scaffold-draft` = `2ede61e`.
