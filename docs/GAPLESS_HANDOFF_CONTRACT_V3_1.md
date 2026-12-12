# Gapless and handoff contract v3.1

Status: frozen candidate for reference tests. This document defines invariants only; it does not authorize renderer integration, CI, or an IPA.

## Scope

G4 prepares, owns, validates, and cancels transition material. G5 makes a deterministic boundary decision and renders already-prepared samples. Network access, demuxing, decoding, correlation analysis, heap allocation, blocking synchronization, and formatted logging are forbidden on the real-time render path.

## Sample-domain boundary

All authoritative positions are signed 64-bit sample indices in one declared timeline timescale.

- `outgoingEndExclusiveSample` is the first timeline position after the final valid outgoing sample.
- `incomingStartSample` is the first timeline position occupied by the incoming signal.
- `deltaSamples = incomingStartSample - outgoingEndExclusiveSample`.
- `gapSamples = max(deltaSamples, 0)`.
- `overlapSamples = max(-deltaSamples, 0)`.

Exact album continuity requires `deltaSamples == 0`, `gapSamples == 0`, and `overlapSamples == 0`. Seconds are derived for display only.

## Prepared segment lifecycle

The only valid forward path is:

`idle -> preparing -> ready -> promoted -> consumed`

`consumed` means that the prepared payload has been transferred out of the prepared-resource ledger into the active host. It does not mean that the promoted track has finished playback. The `promoted` state is the bounded ownership-transfer transaction between successful final validation and installation by the active host.

Terminal alternatives are `cancelled(reason)`, `failed(reason)`, and `expired(reason)`. Terminal states cannot be promoted. A segment may be promoted once. Cleanup is idempotent and the prepared-resource ownership ledger must reach zero on `consumed` or any terminal state. Active-host ownership is accounted separately.

Every segment carries an immutable `queueEntryID`, `epoch`, `generation`, `lifetimeToken`, negotiated destination format, resource byte count, and frozen prepared payload. State is owned by one serialized controller or changed with an equivalent single-writer primitive.

Immediately before promotion, G5 must revalidate identity, epoch, generation, lifetime, route, and destination format. Stop, replacement with a different identity, Clear Queue, or output-route replacement invalidates affected prepared successors. A discontinuous seek within the same current item invalidates the boundary plan and any current-track alignment, but preserves a ready successor when queue identity, successor identity, route, lifetime, and destination format remain valid. Metadata/gain replacement for the same identity also preserves the successor. A late callback from an invalid generation cannot publish PCM or UI state.

An upgrade of the current track must not invalidate a ready successor. This invariant is reported as `preparedNextSurvivedUpgrade`.

## Discontinuity detector

For each channel:

- `J0 = abs(B[0] - A[-1])`.
- `J1 = abs((B[1] - B[0]) - (A[-1] - A[-2]))`.
- `S` is the concatenation of local first differences from the outgoing tail and incoming head.
- `MAD = median(abs(S - median(S)))`.
- `sigmaD = max(1.4826 * MAD, numericFloor)`.

The decision uses a versioned policy containing `valueJumpMultiplier`, `slopeJumpMultiplier`, `valueFloor`, and `slopeFloor`. Effective values and per-channel measurements are emitted in boundary telemetry. Threshold values remain experimental until calibrated against authorized click/no-click fixtures.

`albumExactZero` performs no fade when the detector accepts the seam. `emergencyMicrofade` is allowed only when the versioned detector rejects it. `smartCrossfade` is a separate user/product policy for independent tracks and is never silently substituted for album-exact playback.

## Correlated same-track handoff

NCC is permitted only for two representations of the same recording and runs outside real time. Integer lag search is sample-accurate, not sub-sample. Fractional alignment requires an explicit fractional-delay stage.

The confidence policy is versioned and records minimum correlation, best-to-second-peak margin, expected-offset tolerance, channel-coherence result, and energy floor. An untrusted match applies no speculative offset.

After any verified polarity correction:

- `rho = clamp(abs(R), 0, 1)`.
- `a = cos(pi * u / 2)`.
- `b = sin(pi * u / 2)`.
- `D = sqrt(max(a*a + b*b + 2*rho*a*b, epsilon))`.
- `gA = a / D`.
- `gB = b / D`.

This yields equal-power weights at `rho == 0` and unit-sum weights for identical in-phase signals at `rho == 1`.

## DSP ordering and true peak

The smooth path is:

`certified trim -> rate/layout conversion -> per-track gain -> transition mix -> global EQ -> true-peak measurement -> headroom/limiter -> renderer`

True peak is validated against an ITU-R BS.1770/EBU reference and measured on the final post-EQ transition signal. A correlated upgrade must remain at or below `-1.0 dBTP` after its attack/release envelope. Bit-perfect mode disables resampling, fades, EQ, gain changes, and limiting; hardware reconfiguration latency is reported honestly.

## Preload policy

Once the queue is stable, G4 begins resolving offset 1 at low priority. It escalates inside the adaptive lead-time window. Short tracks begin at once. Active-track buffer health always outranks successor work. If target quality misses the deadline, the first valid playable representation is prepared and quality upgrade is deferred.

Readiness is conditional on at least one provider returning a valid source within its deadline. Total staged memory is limited by `maxPreparedBytes`, covering decoder, network, metadata, and PCM—not only the PCM ring.

## Multichannel and passthrough

PCM with different channel layouts requires an explicit, tested mapping before mixing. E-AC-3/JOC remains outside the PCM mixer and may switch only on a validated frame boundary and physical route. AC-4 and TrueHD are not claimed. PCM/passthrough route changes report measured physical latency and do not promise sample-exact continuity.

## Real-time telemetry transport

The render path writes one fixed-size, preallocated `BoundaryRecord` into a nonblocking SPSC ring. A non-real-time consumer formats and persists `BOUNDARY_DIAG`. Ring exhaustion increments a counter and never blocks audio.

The record includes identities, generation, boundary sample indices, gap/overlap, hardware boundary sample time, formats, detector inputs and thresholds, selected policy, fallback reason, NCC result/confidence, applied offset, true peak, gain reduction, resource bytes, preload lead, and successor-survival result.

## Freeze gates

The contract may advance to renderer implementation only after pure reference tests prove boundary arithmetic, lifecycle legality, stale-generation rejection, correlation-normalized weights, detector determinism, and telemetry schema stability. No production renderer change, CI run, or IPA is part of this phase.
