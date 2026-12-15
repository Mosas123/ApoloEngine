# APL-002 — Dedicated decode queue design

Status: design only. No production edit yet.

## Current defect
`LibavcodecAudioHost` runs decoder reads and `HTTPStream.requestRange` on the
same serial queue that processes pause/seek/load/state. A blocked range read
(observed 18.9 s for 1 MiB) prevents seek/stop/load from running.

The APL-002 immediate-pause patch already stops the acoustic clock from the
caller and makes pause immediate. Seek still waits behind the blocked read.

## Target ownership
- **Host queue**: renderer enqueue, clock/state, publication stamps, pause/seek
  commands, EOF/finish, route recovery. Never blocks on network or FFmpeg read.
- **Decode queue**: sole owner of `AudioDecoder` (open/read/seek/close).
- **Bounded decoded buffer queue** (capacity 4–8 CMSampleBuffers): decodeQueue
  produces, host queue consumes; no unbounded growth.
- **Per-read cancellation** (separate from finite lifetime cancellation):
  cancellable HTTP task + semaphore wake; seek/stop/load cancels only the
  in-flight read, never the lifetime token.

## Invariants
1. No decoder method is called from two queues concurrently.
2. Every decoded buffer carries epoch/publication stamp; host discards stale.
3. A cancelled read is not an error/EOF; it is discarded by generation.
4. Pause sets wantsPlay/rate=0 immediately; decode may fill the bounded queue
   but cannot start playback.
5. Seek increments seekGeneration, cancels in-flight read, then performs
   decoder.seek on decodeQueue; stale read results never enqueue.
6. Stop/load/finish invalidates generation; late PCM is dropped; cleanup
   remains idempotent.
7. No active-track underrun caused by queue handoff; bounded backpressure.

## Required HTTP/decoder API
- `HTTPStream.cancelInFlightRequest()`: cancel active URLSessionDataTask and
  signal the range semaphore; does not mark the stream/lifetime failed.
- `AudioTransport.cancelPendingRead()`: HTTP implementation calls the above;
  live/no-op implementations explicit.
- `AudioDecoder.cancelPendingRead()`: thread-safe handoff to the transport's
  in-flight cancel; no decoder state mutation from the caller.

## Migration phases
1. Add per-read cancellation API and deterministic tests with a mock transport
   (blocked read wakes, returns cancelled, stream remains usable). No host
   behavior change.
2. Add decodeQueue + bounded buffer for reads only, behind an internal flag;
   host queue consumes; default remains old path for A/B.
3. Move seek/open/close to decodeQueue with generation handshake; remove the
   serial blocking read path after tests.
4. Enable by default only after simulator/sanitizer soak and phone QA.

## Test gates
- Blocked read + pause: acoustic stop immediate, state paused.
- Blocked read + seek: read wakes, stale PCM not enqueued, seek executes.
- Stop/load during read: no stale enqueue, decoder closed once.
- Existing 218 tests plus cancellation race tests; ASan/TSan.
- No new underrun on albumExact/gapless path.

## Stop conditions
Stale PCM, nonzero ledger, concurrent decoder access, active-track underrun
caused by preload, or paused state not published.
